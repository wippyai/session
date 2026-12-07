local uuid = require("uuid")
local json = require("json")
local security = require("security")
local details_policy = require("details_policy")
local details_masks = require("details_masks")
local details_thinking = require("details_thinking")
local limited_log = require("limited_log")
local logger = require("logger"):named("session.writer")

type WriteResult = {
    success: boolean,
    error: string?,
}

local session_writer = {
    _checkpoint_repo = require("checkpoint_repo"),
    _session_repo = require("session_repo"),
    _message_repo = require("message_repo"),
    _artifact_repo = require("artifact_repo"),
    _context_repo = require("context_repo"),
    _session_contexts_repo = require("session_contexts_repo"),
    _approval_repo = require("approval_repo"),
    session_id = nil :: string?,
    user_id = nil :: string?,
    actor = nil :: any,
    _session_data = nil :: any,
    _meta_lock = nil :: any,
}
session_writer.__index = session_writer

function session_writer.new(session_id)
    if not session_id or session_id == "" then
        return nil, "Session ID is required"
    end

    local actor = security.actor()
    if not actor then
        return nil, "No security actor available - writer requires authenticated context"
    end

    local user_id = actor:id()
    if not user_id or user_id == "" then
        return nil, "Actor ID is required for writer"
    end

    local allowed = security.can("write", "session:" .. session_id)
    if not allowed then
        return nil, "Permission denied for session access"
    end

    local session_data, err = session_writer._session_repo.get(session_id, user_id)
    if err then
        return nil, "Failed to get session: " .. err
    end

    if not session_data then
        return nil, "Session not found"
    end

    local self = setmetatable({}, session_writer)
    self.session_id = session_id
    self.user_id = user_id
    self.actor = actor
    self._session_data = session_data
    self._meta_lock = channel.new(1)
    self._meta_lock:send(true)
    return self, nil
end

-- SESSION OPERATIONS

function session_writer:update_meta(updates)
    if not updates or type(updates) ~= "table" then
        return nil, "Updates must be a table"
    end

    self._meta_lock:receive()
    local prepared = {}
    for key, value in pairs(updates) do prepared[key] = value end
    local replaces_config = type(updates.config) == "table"
    if updates.meta ~= nil or replaces_config then
        local current, read_err = session_writer._session_repo.get(self.session_id, self.user_id)
        if not current then
            self._meta_lock:send(true)
            return nil, read_err or "Failed to read current session metadata"
        end
        if updates.meta ~= nil then
            prepared.meta = current.meta or {}
            for key, value in pairs(updates.meta) do prepared.meta[key] = value end
        end
        if replaces_config then
            -- Only update_tool_approval writes config.tool_approval
            -- (sticky activation). A whole-config writer keeps the
            -- stored value, also when its copy of the config is older or
            -- names another one. The caller's table is updated too, because
            -- callers then adopt it as ctx.config.
            updates.config.tool_approval = (current.config or {}).tool_approval
            updates.config.attention_announced = (current.config or {}).attention_announced
        end
    end
    local result, err = session_writer._session_repo.update_session_meta(self.session_id, prepared)
    self._meta_lock:send(true)
    if err or not result then
        return nil, "Failed to update session metadata: " .. tostring(err or "No result")
    end

    if replaces_config then
        self._session_data = self._session_data or {}
        self._session_data.config = prepared.config
        local ok, sent = pcall(require("upstream").notify_external, self.session_id, result, self.user_id)
        if not ok or not sent then
            -- The write is committed. A later config publish carries the update;
            -- reporting a write failure here would roll back only runtime state.
            limited_log.emit(logger, "warn", "committed session config notification failed",
                "config_publish", "config_notification_failed",
                { session_id = self.session_id, config = prepared.config }, nil, nil, nil, nil, "delivery")
        end
    end
    return true
end

-- Changes config.tool_approval, the stored tool approval activation, in one
-- transaction with the session row locked (approval_repo.update_tool_approval;
-- mutate gets the committed value and returns the new one, or nil to keep
-- it). Takes the metadata lock before the transaction, so it never
-- interleaves with update_meta in this process. Returns the value in force.
function session_writer:update_tool_approval(mutate)
    self._meta_lock:receive()
    local ok, value, err = pcall(session_writer._approval_repo.update_tool_approval, self.session_id, mutate)
    self._meta_lock:send(true)
    if not ok then return nil, "Failed to store the tool approval activation: " .. tostring(value) end
    return value, err
end

function session_writer:update_attention_announced(groups)
    local message_id, id_err = uuid.v7()
    if not message_id then return nil, id_err end
    self._meta_lock:receive()
    local ok, result, err = pcall(session_writer._approval_repo.update_attention_announced, self.session_id, groups, message_id)
    self._meta_lock:send(true)
    if not ok then return nil, "Failed to store Attention availability: " .. tostring(result) end
    if err then return nil, err end
    return result and result.row, nil
end

function session_writer:update_title(title)
    if not title or title == "" then
        return nil, "Title cannot be empty"
    end

    return self:update_meta({ title = title })
end

function session_writer:commit_checkpoint(op, summary, metadata)
    local summary_id, id_err = uuid.v7()
    if not summary_id then return nil, id_err end
    self._meta_lock:receive()
    local result, err = session_writer._checkpoint_repo.commit(self.session_id, self.user_id,
        op, summary, metadata, summary_id)
    self._meta_lock:send(true)
    return result, err
end

function session_writer:update_initial_title(title)
    self._meta_lock:receive()
    local updated, err = session_writer._session_repo.update_initial_title(self.session_id, title)
    self._meta_lock:send(true)
    return updated, err
end

-- Only a stored message moves last_message_date, which orders the session
-- list, so a status write keeps the session's place in that list.
function session_writer:update_status(status, error_message)
    local updates = { status = status }

    if error_message then
        updates.meta = { error = error_message }
    end

    return self:update_meta(updates)
end

-- MESSAGE OPERATIONS

function session_writer:get_message_by_request_id(request_id)
    local actor = security.actor()
    if not actor or actor:id() ~= self.user_id or not security.can('write', 'session:' .. self.session_id) then
        return nil, 'CONTEXT_SESSION_UNAVAILABLE'
    end
    local session, session_err = self._session_repo.get(self.session_id, self.user_id)
    if not session or session_err then return nil, 'CONTEXT_SESSION_UNAVAILABLE' end
    local message, err = self._message_repo.get_by_request_id(self.session_id, request_id)
    if err == 'Message request not found' then return nil end
    return message, err
end

-- Returns the message id, nil, whether the request was a duplicate of a stored
-- one, and the stored row ({ message_id, date, ... }) for callers that need
-- its date. opts.tx (optional) writes on a caller-supplied transaction.
function session_writer:add_message(msg_type, content, metadata, request_id, request_hash, context_receipt, opts)
    if not msg_type or msg_type == "" then
        return nil, "Message type is required"
    end

    if content == nil then
        return nil, "Message content is required"
    end

    metadata = metadata or {}

    local message_id
    if metadata.message_id then
        message_id = metadata.message_id
        local clean = {}
        for k, v in pairs(metadata) do
            if k ~= "message_id" then
                clean[k] = v
            end
        end
        metadata = clean
    else
        local err
        message_id, err = uuid.v7()
        if err then
            return nil, "Failed to generate message ID: " .. err
        end
    end

    local result, err = session_writer._message_repo.create(
        message_id,
        self.session_id,
        msg_type,
        content,
        metadata,
        request_id,
        request_hash,
        context_receipt,
        opts
    )
    if err or not result then
        if err == 'CONTEXT_REFERENCE_UNAVAILABLE' or err == 'INVALID_CONTEXT_REFERENCE'
            or err == 'CONTEXT_SESSION_UNAVAILABLE' then
            return nil, err
        end
        if err == "Request ID conflict" then
            return nil, err
        end
        return nil, "Failed to create message: " .. tostring(err or "No result")
    end

    return result.message_id, nil, result.duplicate == true, result
end

function session_writer:admit_message(msg_type, content, metadata, session_updates,
    request_id, request_hash, context_receipt)
    if not msg_type or msg_type == "" then return nil, "Message type is required" end
    if content == nil then return nil, "Message content is required" end
    local message_id, id_err = uuid.v7()
    if not message_id then return nil, "Failed to generate message ID: " .. tostring(id_err) end
    local result, err = session_writer._message_repo.admit(
        message_id, self.session_id, msg_type, content, metadata or {}, session_updates,
        request_id, request_hash, context_receipt)
    if err or not result then
        if err == 'CONTEXT_REFERENCE_UNAVAILABLE' or err == 'INVALID_CONTEXT_REFERENCE'
            or err == 'CONTEXT_SESSION_UNAVAILABLE' or err == "Request ID conflict" then
            return nil, err
        end
        return nil, "Failed to admit message: " .. tostring(err or "No result")
    end
    return result.message_id, nil, result.duplicate == true
end

function session_writer:apply_inputs(updates, expected_revision)
    -- Stop and pending-input application share the session metadata revision. Keep
    -- both repository transactions behind the same writer lock so Stop cannot
    -- observe an input between its apply and rollback boundaries.
    self._meta_lock:receive()
    local result, err = session_writer._message_repo.apply_inputs(
        self.session_id, updates, expected_revision)
    self._meta_lock:send(true)
    return result, err
end

function session_writer:stop_with_input_rollback(updates, session_updates, boundary)
    self._meta_lock:receive()
    local result, err = session_writer._message_repo.stop_with_input_rollback(
        self.session_id, updates, session_updates, boundary)
    self._meta_lock:send(true)
    return result, err
end

local function append_note_rows(rows: {any}, notes: {any}?): any
    for _, note in ipairs(notes or {}) do
        local note_id, note_err = uuid.v7()
        if note_err then return note_err end
        table.insert(rows, { message_id = note_id, type = note.type, data = note.content, metadata = note.metadata })
    end
    return nil
end

-- Commits notes that outlive any one step, in order and all at once.
function session_writer:add_notes(notes)
    local rows = {}
    local note_err = append_note_rows(rows, notes)
    if note_err then return nil, note_err end
    return session_writer._message_repo.create_batch(self.session_id, rows)
end

-- Commits one step atomically: the notes the request sent, in order, then the
-- assistant row, its pending calls, and any rows that follow the output.
function session_writer:add_response(content, metadata, calls, notes, trailing, options)
    calls = calls or {}
    local seen_call_ids = {}
    for _, call in ipairs(calls) do
        if type(call.id) ~= "string" or not string.find(call.id, "%S")
            or not call.name or call.arguments == nil then
            return nil, nil, "Tool call ID, name, and arguments are required"
        end
        if seen_call_ids[call.id] then
            return nil, nil, "Duplicate tool call ID: " .. tostring(call.id)
        end
        seen_call_ids[call.id] = true
    end

    local rows = {}
    local notes_err = append_note_rows(rows, notes)
    if notes_err then return nil, nil, notes_err end
    local assistant_id, id_err = uuid.v7()
    if id_err then return nil, nil, id_err end
    metadata = metadata or {}
    local call_ids = {}
    local details_session
    local assistant_stamp = details_policy.thinking_stamp({}, metadata.agent_id)
    if #calls > 0 or assistant_stamp.thinking ~= "none" then
        local details_err
        details_session, details_err = session_writer._session_repo.get(self.session_id, self.user_id)
        if not details_session then return nil, nil, details_err or "Failed to read call details policy" end
        assistant_stamp = details_policy.thinking_stamp(details_session.config, metadata.agent_id)
    end
    metadata.details = assistant_stamp
    metadata.reasoning = details_thinking.reasoning(metadata)
    metadata.thinking_kind = metadata.reasoning.kind
    table.insert(rows, { message_id = assistant_id, type = "assistant", data = content, metadata = metadata })
    for _, call in ipairs(calls) do
        local row_id, row_err = uuid.v7()
        if row_err then return nil, nil, row_err end
        local arguments = call.arguments
        if type(arguments) == "table" then
            local encoded, encode_err = json.encode(arguments)
            if encode_err then return nil, nil, encode_err end
            arguments = encoded
        end
        call_ids[call.id] = row_id
        table.insert(rows, {
            message_id = row_id,
            type = call.type,
            data = arguments,
            metadata = {
                call_id = call.id,
                function_name = call.name,
                registry_id = call.registry_id,
                status = "pending",
                provider_metadata = call.provider_metadata,
                agent_id = metadata and metadata.agent_id,
                details = details_policy.stamp(details_session.config,
                    metadata and metadata.agent_id, call.registry_id,
                    type(call.arguments) == "string" and details_masks.decode(call.arguments) or call.arguments)
            }
        })
    end
    local trailing_err = append_note_rows(rows, trailing)
    if trailing_err then return nil, nil, trailing_err end
    if metadata and metadata.behavior_control_state == "pending" then metadata.behavior_call_message_ids = call_ids end
    -- A protected response with calls (options.approval_batch = { turn_id },
    -- the approval gate enforces): the batch record is stored in the same
    -- transaction as the rows, its ID is the assistant row ID and its members
    -- are the call rows in model order.
    local batch_descriptor = nil
    local approval_batch = type(options) == "table" and options.approval_batch or nil
    if type(approval_batch) == "table" and #calls > 0 then
        local members = {}
        for _, call in ipairs(calls) do members[#members + 1] = call_ids[call.id] end
        batch_descriptor = { batch_id = assistant_id, members = members, turn_id = approval_batch.turn_id }
    end
    local _, err, dates: any, batch: any = session_writer._message_repo.create_batch(self.session_id, rows,
        batch_descriptor)
    if err then return nil, nil, err end
    -- The fourth value is the assistant row's stored date: a live update of
    -- the reply carries it, so the chat shows the time the history keeps.
    -- The fifth is the stored approval batch record, or nil.
    return assistant_id, call_ids, nil, type(dates) == "table" and dates[assistant_id] or nil, batch
end

function session_writer:update_message_meta(message_id, metadata)
    if not message_id or message_id == "" then
        return nil, "Message ID is required"
    end

    if not metadata or type(metadata) ~= "table" then
        return nil, "Metadata must be a table"
    end

    local result, err, stage = session_writer._message_repo.update_metadata(message_id, metadata, self.session_id or "")
    if stage == "read" or stage == "ownership" then return nil, err end
    if err or not result then
        return nil, "Failed to update message metadata: " .. tostring(err or "No result")
    end

    return true
end

function session_writer:add_function_call(function_name, arguments, metadata)
    if not function_name or function_name == "" then
        return nil, "Function name is required"
    end

    metadata = metadata or {}
    metadata.function_name = function_name
    metadata.status = "pending"

    if type(arguments) == "table" then
        local encoded, err = json.encode(arguments)
        if err then
            return nil, "Failed to encode arguments: " .. err
        end
        arguments = encoded
    end

    return self:add_message("function", arguments, metadata)
end

function session_writer:update_function_result(message_id, result, success, additional_metadata)
    if not message_id or message_id == "" then
        return nil, "Message ID is required"
    end

    if result == nil then
        return nil, "Function result is required"
    end

    local metadata = {result = result, status = success and "success" or "error"}

    if additional_metadata and type(additional_metadata) == "table" then
        for k, v in pairs(additional_metadata) do
            metadata[k] = v
        end
    end

    return self:update_message_meta(message_id, metadata)
end

-- ARTIFACT OPERATIONS

-- opts.tx (optional): write on a caller-supplied transaction.
function session_writer:create_artifact(artifact_id, kind, title, content, meta, opts)
    if not artifact_id or artifact_id == "" then
        return nil, "Artifact ID is required"
    end

    if not kind or kind == "" then
        return nil, "Artifact kind is required"
    end

    local result, err = session_writer._artifact_repo.create(artifact_id, self.session_id, kind, title, content, meta, opts)
    if err then
        return nil, "Failed to create artifact: " .. err
    end

    return artifact_id
end

-- Returns artifact_repo.update's result table ({ artifact_id, updated,
-- content_version }). opts (optional) is passed on to artifact_repo:
-- opts.tx runs the ownership check and the update on that transaction,
-- opts.expected_version makes the update conditional. A CONFLICT or
-- NOT_FOUND error from the update is returned as it is, so callers can check
-- err:kind().
function session_writer:update_artifact(artifact_id, updates, opts)
    if not artifact_id or artifact_id == "" then
        return nil, "Artifact ID is required"
    end

    if not updates or type(updates) ~= "table" then
        return nil, "Updates must be a table"
    end

    -- Session ownership check stays unconditional, even when opts carries a
    -- caller-supplied transaction: this ensures a writer can only ever touch
    -- artifacts belonging to its own session. It reads on that same
    -- transaction, so it sees the caller's uncommitted rows.
    local artifact, err = session_writer._artifact_repo.get(artifact_id, opts)
    if err then
        return nil, "Failed to get artifact: " .. err
    end

    if not artifact then
        return nil, "Artifact not found"
    end

    if artifact.session_id ~= self.session_id then
        return nil, "Artifact belongs to different session"
    end

    local result, update_err = session_writer._artifact_repo.update(artifact_id, updates, opts)
    if update_err then
        if type(update_err) ~= "string" then
            return nil, update_err
        end
        return nil, "Failed to update artifact: " .. update_err
    end

    return result
end

-- PRIMARY CONTEXT OPERATIONS (JSON key-value storage)

function session_writer:set_context(key, value)
    if not key then
        return nil, "Context key is required"
    end

    local context, err = session_writer._context_repo.get(self._session_data.primary_context_id)
    if err then
        return nil, "Failed to get context: " .. err
    end

    local data = {}
    if context and context.data then
        if type(context.data) == "string" then
            local decoded, parse_err = json.decode(context.data)
            if not parse_err and type(decoded) == "table" then
                data = decoded
            end
        elseif type(context.data) == "table" then
            data = context.data
        end
    end

    data[key] = value

    local encoded_data, encode_err = json.encode(data)
    if encode_err then
        return nil, "Failed to encode context data: " .. encode_err
    end

    local result, err = session_writer._context_repo.update(self._session_data.primary_context_id, encoded_data)
    if err then
        return nil, "Failed to update context: " .. err
    end

    return true
end

function session_writer:delete_context(key)
    if not key then
        return nil, "Context key is required"
    end

    local context, err = session_writer._context_repo.get(self._session_data.primary_context_id)
    if err then
        return nil, "Failed to get context: " .. err
    end

    if not context or not context.data then
        return true
    end

    local data = {}
    if type(context.data) == "string" then
        local decoded, parse_err = json.decode(context.data)
        if not parse_err and type(decoded) == "table" then
            data = decoded
        end
    elseif type(context.data) == "table" then
        data = context.data
    end

    data[key] = nil

    local encoded_data, encode_err = json.encode(data)
    if encode_err then
        return nil, "Failed to encode context data: " .. encode_err
    end

    local result, err = session_writer._context_repo.update(self._session_data.primary_context_id, encoded_data)
    if err then
        return nil, "Failed to update context: " .. err
    end

    return true
end

-- SESSION CONTEXT OPERATIONS (session_contexts table - type + text)

function session_writer:add_session_context(context_type, text, timestamp)
    if not context_type or context_type == "" then
        return nil, "Context type is required"
    end

    if not text or text == "" then
        return nil, "Context text is required"
    end

    local context_id, err = uuid.v7()
    if err then
        return nil, "Failed to generate context ID: " .. err
    end

    local result, err = session_writer._session_contexts_repo.create(context_id, self.session_id, context_type, text, timestamp)
    if err then
        return nil, "Failed to create session context: " .. err
    end

    return context_id
end

function session_writer:delete_session_context(context_id)
    if not context_id or context_id == "" then
        return nil, "Context ID is required"
    end

    local context, err = session_writer._session_contexts_repo.get(context_id)
    if err then
        return nil, "Failed to get session context: " .. err
    end

    if not context then
        return nil, "Session context not found"
    end

    if context.session_id ~= self.session_id then
        return nil, "Context belongs to different session"
    end

    local result, err = session_writer._session_contexts_repo.delete(context_id)
    if err then
        return nil, "Failed to delete session context: " .. err
    end

    return true
end

function session_writer:delete_session_contexts_by_type(context_type)
    if not context_type or context_type == "" then
        return nil, "Context type is required"
    end

    local contexts, err = session_writer._session_contexts_repo.list_by_type(self.session_id, context_type)
    if err then
        return nil, "Failed to list session contexts: " .. err
    end

    local deleted_count = 0
    for _, context in ipairs(contexts) do
        local success, del_err = session_writer._session_contexts_repo.delete(context.id)
        if success then
            deleted_count = deleted_count + 1
        end
    end

    return { deleted_count = deleted_count }
end

return session_writer

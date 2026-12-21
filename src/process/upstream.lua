local consts = require("consts")
local owner_events = require("owner_events")
local details_projection = require("details_projection")
local details_policy = require("details_policy")
local message_repo = require("message_repo")
local limited_log = require("limited_log")
local logger = require("logger"):named("session.upstream")

type UpstreamPayload = {
    type: string?,
    session_id: string?,
}

local session_upstream = { _session_repo = require("session_repo"), _logger = nil :: any }
session_upstream.__index = session_upstream

-- `follower_id`: the owner whose open windows also get every update, for a
-- session process the owner's session plugin did not start and so does not relay.
function session_upstream.new(session_id: any, conn_pid: any?, parent_pid: any?, follower_id: any?)
    local self = setmetatable({}, session_upstream)
    self.follower_id = follower_id
    self.session_id = session_id
    self.conn_pid = conn_pid
    self.parent_pid = parent_pid
    -- Response starts held until the step shows visible output (FR-007).
    self.pending_responses = {}
    return self
end

function session_upstream.notify_external(session_id, changes, user_id)
    if type(session_id) ~= "string" or session_id == "" then
        return nil, "Session ID is required"
    end
    if type(changes) ~= "table" then
        return nil, "Session changes are required"
    end

    local session_pid, lookup_err = process.registry.lookup("session." .. session_id)
    if lookup_err and not owner_events.is_not_found(lookup_err) then return nil, lookup_err end
    if session_pid then
        local sent, send_err = process.send(session_pid, consts.TOPICS.SESSION_UPDATED, changes)
        if sent then return true end
        local current, current_err = process.registry.lookup("session." .. session_id)
        if current or (current_err and not owner_events.is_not_found(current_err)) then return nil, send_err end
    end

    if not user_id then return true end
    -- Inactive sessions have no mailbox to order field updates. Invalidate just
    -- this row so receivers read the current committed value.
    return owner_events.send(user_id, consts.TOPIC_PREFIXES.SESSION .. session_id, {
        type = consts.UPSTREAM_TYPES.UPDATE,
        session_id = session_id,
        deleted = changes.deleted or nil,
        refresh = not changes.deleted or nil,
        details_revision = changes.config and details_policy.revision(changes.config) or nil,
    })
end

-- Called only by the session owner. Notifications invalidate fields; their
-- values may already be stale by the time this mailbox message is handled.
function session_upstream:refresh_external(changes)
    local current, err = session_upstream._session_repo.get(self.session_id)
    if not current then
        if err == "Session not found" then
            self:update_session({ deleted = true })
            return true, nil, true
        end
        return nil, err or "Failed to reload session"
    end
    local update = {}
    for _, key in ipairs({ "title", "status", "kind", "public_meta", "last_message_date" }) do
        if changes[key] ~= nil then update[key] = current[key] end
    end
    if changes.meta ~= nil or changes.config ~= nil then update.refresh = true end
    if changes.config ~= nil then update.details_revision = details_policy.revision(current.config) end
    -- Never forward private metadata, config or caller-supplied row contents.
    update.session_id = self.session_id
    self:_send_session_update(consts.UPSTREAM_TYPES.UPDATE, update)
    return true
end

-- Topic generation methods --

-- Get session-level topic
function session_upstream:get_session_topic()
    return consts.TOPIC_PREFIXES.SESSION .. self.session_id
end

-- Get message-level topic
function session_upstream:get_message_topic(message_id)
    return consts.TOPIC_PREFIXES.SESSION .. self.session_id .. consts.TOPIC_PREFIXES.MESSAGE .. message_id
end

-- SESSION-LEVEL UPDATES --

-- Update session state (status, agent, model, etc.). Returns true, or nil
-- and an error when the update was not delivered.
function session_upstream:update_session(changes)
    -- Title writes can originate in the command-bus coroutine or an API.
    -- Only the owner's inbox loop publishes their authoritative stored value.
    if changes.title ~= nil then
        return session_upstream.notify_external(self.session_id, changes)
    end
    changes["session_id"] = self.session_id
    return self:_send_session_update(consts.UPSTREAM_TYPES.UPDATE, changes)
end

-- Report session-level error
function session_upstream:session_error(code, message)
    self:_send_session_update(consts.UPSTREAM_TYPES.ERROR, {
        code = code,
        message = message
    })
end

-- MESSAGE-LEVEL UPDATES --

-- Announce new assistant response beginning
function session_upstream:response_beginning(response_id, message_id, options)
    -- Only one model step generates at a time. Drop any unannounced earlier
    -- step, including one that exited before its normal cleanup.
    self.pending_responses = {}
    if options and options.defer then
        local response = { message_id = message_id, visible = false }
        self.pending_responses[response_id] = response
        return response
    end
    return self:send_message_update(response_id, consts.UPSTREAM_TYPES.RESPONSE_STARTED, {
        response_id = response_id,
        message_id = message_id,
        timestamp = os.time()
    })
end

function session_upstream:flush_response(response_id)
    local response = self.pending_responses and self.pending_responses[response_id]
    if not response then return true end
    local sent, err = self:send_message_update(response_id, consts.UPSTREAM_TYPES.RESPONSE_STARTED, {
        response_id = response_id,
        message_id = response.message_id,
        timestamp = os.time()
    })
    if sent then
        response.visible = true
        self.pending_responses[response_id] = nil
    end
    return sent, err
end

function session_upstream:discard_response(response_id)
    if self.pending_responses then self.pending_responses[response_id] = nil end
end

-- Confirm message reception
function session_upstream:message_received(message_id, text, file_uuids, input, request_id, context_attachments)
    self:send_message_update(message_id, consts.UPSTREAM_TYPES.RECEIVED, {
        message_id = message_id,
        request_id = request_id,
        text = text,
        timestamp = os.time(),
        file_uuids = file_uuids,
        input = input,
        context_attachments = context_attachments
    })
end

-- Report message-level error
function session_upstream:message_error(message_id, code, message, details)
    self:send_message_update(message_id, consts.UPSTREAM_TYPES.ERROR, {
        message_id = message_id,
        code = code,
        message = message,
        details = details
    })
end

-- Invalidate message
function session_upstream:invalidate_message(message_id, reason)
    self:send_message_update(message_id, consts.UPSTREAM_TYPES.INVALIDATE, {
        response_id = message_id,
        reason = reason
    })
end

-- Report command success with request_id
function session_upstream:command_success(request_id, details)
    local payload = {
        request_id = request_id,
        success = true
    }
    for key, value in pairs(details or {}) do
        payload[key] = value
    end
    self:_send_session_update(consts.UPSTREAM_TYPES.COMMAND_RESPONSE, payload)
end

-- Report command error with request_id. Tool approval errors may carry the
-- committed records in `approval`, `approvals` and `grant`; no other extra
-- key passes.
function session_upstream:command_error(request_id, code, message, payload)
    payload = payload or {}
    self:_send_session_update(consts.UPSTREAM_TYPES.ERROR, {
        request_id = request_id,
        code = code,
        message = message,
        message_id = payload.message_id,
        input = payload.input,
        approval = payload.approval,
        approvals = payload.approvals,
        grant = payload.grant
    })
end

-- PRIVATE METHODS --

-- Send session-level update. Returns what _send_message returns.
function session_upstream:_send_session_update(type, payload)
    local topic = self:get_session_topic()
    local message = { type = type, session_id = self.session_id }

    -- Merge payload fields into message
    for k, v in pairs(payload or {}) do
        message[k] = v
    end

    return self:_send_message(topic, message)
end

-- Send message-level update
function session_upstream:_projection_inputs(message_id: string?): (any, any)
    for _ = 1, 2 do
        local row_ok, row = pcall(message_repo.get, message_id)
        if row_ok and row then
            local session_ok, session = pcall(session_upstream._session_repo.get, self.session_id)
            if session_ok and session then return row, session end
        end
    end
    limited_log.emit(session_upstream._logger or logger, "warn", "call event was not delivered",
        "call_details_delivery", "projection_read_failed", { session_id = self.session_id },
        nil, nil, nil, nil, "storage")
    return nil, nil
end

function session_upstream:send_message_update(message_id, type, payload)
    local response_id = payload and payload.response_id or message_id
    if type == consts.UPSTREAM_TYPES.INVALIDATE and self.pending_responses
        and self.pending_responses[response_id] then
        self:discard_response(response_id)
        return true
    end
    if type == consts.UPSTREAM_TYPES.FUNCTION_CALL or type == consts.UPSTREAM_TYPES.FUNCTION_SUCCESS
        or type == consts.UPSTREAM_TYPES.FUNCTION_ERROR then
        local row, session = self:_projection_inputs(payload and payload.message_id)
        if not row then return nil, "Call projection unavailable" end
        local existing = payload
        payload = details_projection.event(type, row, session.config)
        if not payload then return true end
        if _G.type(existing.approval) == "table" and _G.type(payload.approval) == "table" then
            local filtered = {}
            for key in pairs(existing.approval) do filtered[key] = payload.approval[key] end
            payload.approval = filtered
        else
            payload.approval = nil
        end
    end
    if type == "tool_approval" then
        local row, session = self:_projection_inputs(payload and payload.message_id)
        if not row or not session then return nil, "Approval projection unavailable" end
        local public = details_projection.live(details_projection.row(row, session.config))
        if not public or not public.metadata.approval then return nil, "Approval projection unavailable" end
        if payload.approval and payload.approval.call_id == nil then public.metadata.approval.call_id = nil end
        payload.approval = public.metadata.approval
    end
    if type == consts.UPSTREAM_TYPES.CONTENT or type == "thinking"
        or type == consts.UPSTREAM_TYPES.FUNCTION_CALL or type == "tool_approval"
        or type == consts.UPSTREAM_TYPES.FUNCTION_ERROR or type == consts.UPSTREAM_TYPES.FUNCTION_SUCCESS then
        local sent, err = self:flush_response(response_id)
        if not sent then return nil, err end
    end
    local topic = self:get_message_topic(message_id)
    local message = { type = type, session_id = self.session_id }

    -- Merge payload fields into message
    for k, v in pairs(payload or {}) do
        message[k] = v
    end

    return self:_send_message(topic, message)
end

-- Send message to appropriate recipients. Returns true, or nil and an error
-- when the send raised or process.send did not deliver.
function session_upstream:_send_message(topic, message)
    if self.follower_id then
        local ok, sent = pcall(owner_events.send, self.follower_id, topic, message)
        if not ok or not sent then
            limited_log.emit(session_upstream._logger or logger, "warn", "session update did not reach the owner's windows",
                "owner_follow", "owner_not_reached", { session_id = self.session_id }, nil, nil, nil, nil, "delivery")
        end
    end
    -- Send to parent process (which can relay to all connections)
    if self.parent_pid then
        local ok, sent, send_err = pcall(process.send, self.parent_pid :: string, topic, message)
        if not ok then return nil, tostring(sent) end
        if not sent then return nil, tostring(send_err or "process.send did not deliver") end
    end
    return true
end

return session_upstream

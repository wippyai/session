local sql = require("sql")
local json = require("json")
local consts = require("consts")
local tx = require("tx")
local message_date = require("message_date")
local input_metadata = require("input_metadata")
local form_meta = require("form_meta")
local message_order = require("message_order")

type Message = {
    message_id: string,
    session_id: string,
    date: string,
    type: string,
    data: string,
    metadata: {[string]: any}?,
    request_id: string?,
    request_hash: string?,
}

type MessageList = {
    messages: {Message},
    has_more: boolean,
    next_cursor: string?,
    prev_cursor: string?,
}

local message_repo = {}
local context_staging = require('context_staging_repo')
local approval_repo = require('approval_repo')

local function encode_metadata(metadata, encode_scalars)
    if type(metadata) == "string" then
        local decoded, decode_err = json.decode(metadata)
        if not decode_err then return json.encode(decoded) end
    end
    if type(metadata) == "table" or encode_scalars then
        return json.encode(metadata)
    end
    return metadata
end

local function same_receipt(stored, incoming)
    if type(stored) ~= 'table' or type(incoming) ~= 'table'
        or stored.actor_id ~= incoming.actor_id
        or not context_staging.valid_reference(stored.reference)
        or not context_staging.valid_reference(incoming.reference) then return false end
    for _, key in ipairs({ 'version', 'id', 'content_hash', 'content_bytes' }) do
        if stored.reference[key] ~= incoming.reference[key] then return false end
    end
    return true
end
local get_db

local function is_form_answer(row)
    return row.type == consts.MSG_TYPE.USER and type(row.metadata) == "table"
        and type(row.metadata[form_meta.ANSWER_KEY]) == "table"
end

local function is_pending_answer(row)
    return is_form_answer(row) and row.metadata[form_meta.ANSWER_KEY].pending == true
end

-- User input accepted during a turn that waits for its end: a form answer or
-- a message.
local function is_waiting_input(row)
    return is_pending_answer(row) or input_metadata.is_waiting(row)
end

-- Replaces the JSON text in row.metadata with the table it decodes to. A
-- missing, empty or malformed value stays as it is.
local details_masks = require("details_masks")

local function decode_json_metadata(row: any): any
    if type(row.metadata) == "string" and row.metadata ~= "" then
        local decoded, err = details_masks.decode(row.metadata :: string)
        if not err then row.metadata = decoded end
    end
    return row
end

-- Reads and decodes the session's meta on `conn` (a transaction holding the
-- session lock). Returns the table (empty when unset), or nil and an error.
local function session_meta_of(conn, session_id)
    local rows, read_err = sql.builder.select("meta"):from("sessions")
        :where("session_id = ?", session_id):run_with(conn):query()
    if read_err or not rows or #rows ~= 1 then return nil, read_err or "Session not found" end
    if not rows[1].meta or rows[1].meta == "" then return {} end
    local decoded, decode_err = json.decode(tostring(rows[1].meta))
    if decode_err or type(decoded) ~= "table" then return nil, decode_err or "Invalid session metadata" end
    return decoded
end

-- Inserts rows (each { message_id, type, data, metadata }) in one
-- transaction, dated in array order. Returns true and, as the third value,
-- each row's stored date keyed by message_id, so callers can announce the
-- same date the history will show.
--
-- batch (optional): a server-owned tool approval batch descriptor
-- { batch_id, members, turn_id } for a protected response with calls. The
-- same transaction stamps metadata.batch_id on every member row and stores
-- the batch record (approval_repo.create_batch_record), which is created
-- already closed when an earlier Stop, finish or steering closure applies.
-- The batch record is the fourth return value. Without it, nothing changes.
function message_repo.create_batch(session_id, rows, batch)
    local members = nil
    if batch ~= nil then
        local row_ids = {}
        for _, row in ipairs(rows) do row_ids[row.message_id] = true end
        local valid, invalid = approval_repo.validate_descriptor(batch, row_ids)
        if not valid then return nil, invalid end
        members = {}
        for _, member in ipairs(batch.members) do members[member] = true end
    end

    local dates = {}
    local batch_record: any = nil
    local result, err = tx.run(function(dbtx)
        local _, lock_err = message_date.lock_session(dbtx, session_id)
        if lock_err then return nil, lock_err end

        -- Each row's date is taken after the previous row is inserted, so the
        -- batch sorts in array order even inside one clock tick.
        local last_date = nil
        for _, row in ipairs(rows) do
            local row_metadata = row.metadata or {}
            if members and members[row.message_id] then
                -- A copy: the caller's table stays as it passed it.
                local stamped = {}
                if type(row_metadata) == "table" then
                    for key, value in pairs(row_metadata) do stamped[key] = value end
                end
                stamped.batch_id = batch.batch_id
                row_metadata = stamped
            end
            local metadata, encode_err = encode_metadata(row_metadata, true)
            if encode_err then return nil, encode_err end
            local date, date_err = message_date.next(dbtx, session_id)
            if date_err then return nil, date_err end
            local _, insert_err = sql.builder.insert("messages"):set_map({
                message_id = row.message_id, session_id = session_id, date = date,
                type = row.type, data = row.data, metadata = metadata
            }):run_with(dbtx):exec()
            if insert_err then return nil, insert_err end
            -- A private call row or a private-only model step never moves the
            -- session's date: its time would show a hidden step (FR-007).
            local hidden = row.type == consts.MSG_TYPE.PRIVATE_FUNCTION
                or (row.type == consts.MSG_TYPE.ASSISTANT and type(row_metadata) == "table"
                    and row_metadata.private_step == true)
            if not hidden then last_date = date end
            dates[row.message_id] = date
        end

        if #rows == 0 then return true end

        if last_date ~= nil then
            local update_result, update_err = sql.builder.update("sessions"):set("last_message_date", last_date)
                :where("session_id = ?", session_id):run_with(dbtx):exec()
            if update_err then return nil, update_err end
            if update_result.rows_affected == 0 then
                return nil, "Session not found"
            end
        end
        for _, row in ipairs(rows) do
            if row.type == consts.MSG_TYPE.ASSISTANT and row.metadata and row.metadata.behavior_control_state == "pending" then
                local meta, meta_err = session_meta_of(dbtx, session_id)
                if not meta then return nil, meta_err end
                meta.behavior_controls_pending = true
                local encoded, encode_err = json.encode(meta)
                if encode_err then return nil, encode_err end
                local _, write_err = sql.builder.update("sessions"):set("meta", encoded)
                    :where("session_id = ?", session_id):run_with(dbtx):exec()
                if write_err then return nil, write_err end
                break
            end
        end
        if batch ~= nil then
            local record, batch_err = approval_repo.create_batch_record(dbtx, session_id, batch)
            if not record then return nil, batch_err end
            batch_record = record
        end
        return true
    end)

    if err then return nil, err end
    return result, nil, dates, batch_record
end

-- The session metadata flag gates this query; apps without behavior proposals
-- do not scan history at startup or on ordinary turns.
function message_repo.list_behavior_rounds(session_id)
    local db, err = get_db()
    if not db then return nil, err end
    local rows, read_err = sql.builder.select("message_id", "metadata"):from("messages")
        :where("session_id = ?", session_id):where("type = ?", consts.MSG_TYPE.ASSISTANT)
        :where("metadata LIKE ?", '%"behavior_control_state":"pending"%')
        :order_by(message_order.date(tx.type_of(db)) .. " ASC, message_id ASC"):run_with(db):query()
    db:release()
    if read_err then return nil, read_err end
    local pending = {}
    for _, row in ipairs(rows or {}) do
        local metadata, decode_err = json.decode(row.metadata)
        if decode_err then return nil, decode_err end
        if type(metadata) ~= "table" then return nil, "Invalid behavior round metadata" end
        if metadata.behavior_control_state == "pending" then
            row.metadata = metadata
            pending[#pending + 1] = row
        end
    end
    return pending
end

-- The session's call rows (function, private function, delegation) whose
-- status is still pending, metadata decoded, on `conn` (a transaction or a
-- connection). Recovery reads them to find the approval batches an
-- interruption cut off.
function message_repo.list_pending_calls(conn: any, session_id: string): ({any}?, string?)
    local rows, read_err = sql.builder.select("message_id", "type", "metadata"):from("messages")
        :where("session_id = ?", session_id)
        :where(sql.builder.expr("type IN (?, ?, ?)", consts.MSG_TYPE.FUNCTION,
            consts.MSG_TYPE.PRIVATE_FUNCTION, consts.MSG_TYPE.DELEGATION))
        :where("metadata LIKE ?", '%"status":"pending"%')
        :run_with(conn):query()
    if read_err then return nil, tostring(read_err) end
    local pending = {}
    for _, row in ipairs(rows or {}) do
        decode_json_metadata(row)
        if type(row.metadata) == "table" and row.metadata.status == consts.FUNC_STATUS.PENDING then
            pending[#pending + 1] = row
        end
    end
    return pending, nil
end

-- The result of a call recovery settled without knowing its outcome.
message_repo.INTERRUPTED_RESULT = "interrupted, outcome unknown"

-- Settles the calls an interrupted turn left pending, in the session's rows
-- after `anchor_id` (every row when it is nil). Returns how many it settled.
--
-- settle (optional): settle(row) is asked first about each pending call row
-- and returns the metadata that settles it when the call's effect is known
-- to have completed, nil when it is not, or nil and an error, which stops
-- recovery so that it runs again later. A third return value `written` says
-- that settle already wrote the row itself (approval_recovery writes
-- approval-bearing rows in a locked transaction), so it is not written
-- again. A call nothing settles is reported as interrupted with an unknown
-- outcome.
function message_repo.recover_pending(session_id, anchor_id, settle)
    local recovered = 0
    local function recover_rows(rows)
        for _, row in ipairs(rows or {}) do
            if (row.type == consts.MSG_TYPE.FUNCTION or row.type == consts.MSG_TYPE.PRIVATE_FUNCTION
                or row.type == consts.MSG_TYPE.DELEGATION)
                and type(row.metadata) == "table" and row.metadata.status == consts.FUNC_STATUS.PENDING then
                local update, written = nil, false
                if settle then
                    local settle_err
                    update, settle_err, written = settle(row)
                    if settle_err then return nil, settle_err end
                end
                if not written then
                    local _, update_err = message_repo.update_metadata(row.message_id, update or {
                        status = consts.FUNC_STATUS.ERROR,
                        result = message_repo.INTERRUPTED_RESULT,
                        outcome = "unknown"
                    })
                    if update_err then return nil, update_err end
                end
                recovered = recovered + 1
            end
        end
        return true
    end

    if anchor_id then
        local window, err = message_repo.list_after_message(session_id, anchor_id)
        if err then return nil, err end
        if not window then return nil, "Failed to list messages for recovery" end
        local _, recovery_err = recover_rows(window)
        if recovery_err then return nil, recovery_err end
    else
        local cursor = nil
        while true do
            local page, err = message_repo.list_by_session(session_id, 500, cursor, "before")
            if err then return nil, err end
            if not page then return nil, "Failed to list messages for recovery" end
            local _, recovery_err = recover_rows(page.messages)
            if recovery_err then return nil, recovery_err end
            if not page.has_more then break end
            cursor = page.next_cursor
        end
    end
    return recovered
end

-- Get a database connection (refused inside tx.run; see tx.connect)
get_db = function()
    return tx.connect()
end

local function validate_request(request_id, request_hash)
    if request_id ~= nil and (type(request_id) ~= "string" or request_id == "" or #request_id > 160) then
        return nil, "Request ID is invalid"
    end
    if (request_id == nil) ~= (request_hash == nil) then
        return nil, "Request ID and hash must be provided together"
    end
    if request_hash ~= nil and (type(request_hash) ~= "string"
        or string.match(request_hash, "^sha256:[a-f0-9]+$") == nil
        or #request_hash ~= 71) then
        return nil, "Request hash is invalid"
    end
    return true
end

-- Checks a staged context receipt inside the insert transaction. Returns the
-- receipt JSON to store, or the prior message when this is an exact retry. The
-- caller rolls back in the error case. Only receipt-bearing inserts take the
-- global staging lock; plain messages never wait on staging.
local function stage_receipt(conn, session_id, request_id, request_hash, context_receipt)
    if not context_receipt then return nil end
    if type(context_receipt) ~= 'table' or type(context_receipt.actor_id) ~= 'string'
        or not context_staging.valid_reference(context_receipt.reference) then
        return nil, nil, 'INVALID_CONTEXT_REFERENCE'
    end
    local locked, lock_err = context_staging.lock(conn)
    if not locked then return nil, nil, lock_err end
    local owners, owner_err = sql.builder.select('user_id'):from('sessions')
        :where('session_id = ?', session_id):limit(1):run_with(conn):query()
    local existing, lookup_err = sql.builder.select('message_id', 'request_hash', 'context_receipt'):from('messages')
        :where('session_id = ?', session_id):where('request_id = ?', request_id):limit(1):run_with(conn):query()
    if owner_err or lookup_err or not owners[1] or owners[1].user_id ~= context_receipt.actor_id then
        return nil, nil, (owner_err or lookup_err) and 'CONTEXT_STAGING_UNAVAILABLE' or 'CONTEXT_SESSION_UNAVAILABLE'
    end
    if existing[1] then
        local prior = existing[1]
        local stored = type(prior.context_receipt) == 'string' and json.decode(prior.context_receipt) or nil
        if prior.request_hash ~= request_hash then return nil, nil, 'Request ID conflict' end
        if not same_receipt(stored, context_receipt) then return nil, nil, 'INVALID_CONTEXT_REFERENCE' end
        prior.duplicate = true
        return nil, prior
    end
    local stage, stage_err = context_staging.check_in_transaction(conn, context_receipt, session_id, request_id)
    if not stage then return nil, nil, stage_err end
    return json.encode(context_receipt)
end

-- After a failed insert, an exact retry of a stored request is a duplicate
-- rather than an error.
local function replay_request(session_id, request_id, request_hash, context_receipt)
    if not request_id then return nil end
    local existing, lookup_err = message_repo.get_by_request_id(session_id, request_id)
    if not existing or lookup_err then return nil end
    if existing.request_hash ~= request_hash then return nil, "Request ID conflict" end
    if context_receipt and not same_receipt(existing.context_receipt, context_receipt) then
        return nil, 'INVALID_CONTEXT_REFERENCE'
    end
    existing.duplicate = true
    return existing
end

-- Create a new message. An exact retry of a stored request returns the prior
-- message with duplicate = true and changes nothing.
--
-- opts.tx (optional): run the insert and the sessions.last_message_date
-- update on this caller-supplied transaction; do not begin, commit or
-- release. Lets a caller combine message creation with other writes (e.g. an
-- artifact update) atomically.
function message_repo.create(message_id, session_id, msg_type, data, metadata,
    request_id, request_hash, context_receipt, opts)
    local valid, validation_err = input_metadata.validate({ type = msg_type, metadata = metadata })
    if not valid then return nil, validation_err end
    if not message_id or message_id == "" then
        return nil, "Message ID is required"
    end

    if not session_id or session_id == "" then
        return nil, "Session ID is required"
    end

    if not msg_type or msg_type == "" then
        return nil, "Message type is required"
    end

    if not data then
        return nil, "Message data is required"
    end
    local request_ok, request_err = validate_request(request_id, request_hash)
    if not request_ok then return nil, request_err end

    local metadata_json = nil
    if metadata then
        local encoded, err = encode_metadata(metadata)
        if err then
            return nil, "Failed to encode metadata: " .. err
        end
        metadata_json = encoded
    end

    local insert_failed = false
    local function do_create(dbtx)
        local receipt_json, prior, receipt_err = stage_receipt(dbtx, session_id, request_id, request_hash,
            context_receipt)
        if prior then return prior end
        if receipt_err then return nil, receipt_err end

        -- Lock the session row first, then take a date the store orders
        -- after every row of the session (see message_date).
        local _, lock_err = message_date.lock_session(dbtx, session_id)
        if lock_err then return nil, lock_err end
        local date, date_err = message_date.next(dbtx, session_id)
        if date_err then return nil, date_err end

        -- Build the INSERT query
        local insert_query = sql.builder.insert("messages")
            :set_map({
                message_id = message_id,
                session_id = session_id,
                date = date,
                type = msg_type,
                data = data,
                metadata = metadata_json or sql.as.null(),
                request_id = request_id or sql.as.null(),
                request_hash = request_hash or sql.as.null(),
                context_receipt = receipt_json or sql.as.null(),
            })

        -- Execute the query within transaction
        local _, insert_err = insert_query:run_with(dbtx):exec()
        if insert_err then
            insert_failed = true
            return nil, "Failed to create message: " .. insert_err
        end

        -- Build the UPDATE query for session's last message date
        local update_query = sql.builder.update("sessions")
            :set("last_message_date", date)
            :where("session_id = ?", session_id)

        -- Execute the update within transaction
        local update_result, update_err = update_query:run_with(dbtx):exec()
        if update_err then
            return nil, "Failed to update session last message date: " .. update_err
        end

        -- Check if session was found
        if update_result.rows_affected == 0 then
            return nil, "Session not found"
        end

        return {
            message_id = message_id,
            session_id = session_id,
            date = date,
            type = msg_type,
            request_id = request_id,
            request_hash = request_hash,
            duplicate = false,
        }
    end

    if opts and opts.tx then
        return do_create(opts.tx)
    end

    local result, err = tx.run(do_create)
    if err and insert_failed then
        local existing, replay_err = replay_request(session_id, request_id, request_hash, context_receipt)
        if existing or replay_err then return existing, replay_err end
    end
    return result, err
end

-- Create the first user message of a turn together with the RUNNING session
-- state. A failed write leaves neither half committed. The message date comes
-- from message_date under the session lock, like every other session row. An
-- exact retry of a stored request returns the prior message with
-- duplicate = true and changes nothing.
function message_repo.admit(message_id, session_id, msg_type, data, metadata, session_updates,
    request_id, request_hash, context_receipt)
    local valid, validation_err = input_metadata.validate({ type = msg_type, metadata = metadata })
    if not valid then return nil, validation_err end
    if not message_id or message_id == "" then return nil, "Message ID is required" end
    if not session_id or session_id == "" then return nil, "Session ID is required" end
    if not msg_type or msg_type == "" then return nil, "Message type is required" end
    if data == nil then return nil, "Message data is required" end
    if type(session_updates) ~= "table" then return nil, "Session updates are required" end
    local request_ok, request_err = validate_request(request_id, request_hash)
    if not request_ok then return nil, request_err end

    local metadata_json = nil
    if metadata ~= nil then
        metadata_json = encode_metadata(metadata)
        if not metadata_json then return nil, "Failed to encode metadata" end
    end

    local insert_failed = false
    local result, err = tx.run(function(dbtx)
        local receipt_json, prior, receipt_err = stage_receipt(dbtx, session_id, request_id, request_hash,
            context_receipt)
        if prior then return prior end
        if receipt_err then return nil, receipt_err end

        -- The lock also proves the session exists, without relying on
        -- rows_affected, which some drivers report as 0 for a no-op update.
        local _, lock_err = message_date.lock_session(dbtx, session_id)
        if lock_err then return nil, lock_err end
        local date, date_err = message_date.next(dbtx, session_id)
        if date_err then return nil, date_err end

        local _, insert_err = sql.builder.insert("messages"):set_map({
            message_id = message_id,
            session_id = session_id,
            date = date,
            type = msg_type,
            data = data,
            metadata = metadata_json or sql.as.null(),
            request_id = request_id or sql.as.null(),
            request_hash = request_hash or sql.as.null(),
            context_receipt = receipt_json or sql.as.null(),
        }):run_with(dbtx):exec()
        if insert_err then
            insert_failed = true
            return nil, "Failed to create message: " .. tostring(insert_err)
        end

        local current_meta, meta_err = session_meta_of(dbtx, session_id)
        if not current_meta then return nil, meta_err end
        for key, value in pairs(session_updates.meta or {}) do current_meta[key] = value end
        local encoded_meta, encode_err = json.encode(current_meta)
        if encode_err then return nil, "Failed to encode session metadata: " .. encode_err end

        local update = sql.builder.update("sessions")
            :set("last_message_date", date)
            :set("meta", encoded_meta)
        if session_updates.status ~= nil then update = update:set("status", session_updates.status) end
        local _, update_err = update:where("session_id = ?", session_id):run_with(dbtx):exec()
        if update_err then return nil, "Failed to update session state: " .. tostring(update_err) end

        return {
            message_id = message_id, session_id = session_id, date = date, type = msg_type,
            request_id = request_id, request_hash = request_hash, duplicate = false,
        }
    end)
    if err and insert_failed then
        local existing, replay_err = replay_request(session_id, request_id, request_hash, context_receipt)
        if existing or replay_err then return existing, replay_err end
    end
    return result, err
end

-- The message `message_id` with its metadata decoded, or nil without an
-- error when there is none. opts.tx reads on the caller's transaction.
function message_repo.find(message_id, opts)
    if not message_id or message_id == "" then
        return nil, "Message ID is required"
    end

    local db = opts and opts.tx
    if not db then
        local err
        db, err = get_db()
        if err then return nil, err end
    end

    -- Build the SELECT query
    local query = sql.builder.select("message_id", "session_id", message_order.select_date(tx.type_of(db)), "type", "data", "metadata")
        :from("messages")
        :where("message_id = ?", message_id)
        :limit(1)

    -- Execute the query
    local executor = query:run_with(db)
    local messages, err = executor:query()

    if not (opts and opts.tx) then db:release() end

    if err then
        return nil, "Failed to get message: " .. err
    end

    if #messages == 0 then
        return nil, nil
    end

    return decode_json_metadata(messages[1])
end

function message_repo.get(message_id, opts)
    local message, err = message_repo.find(message_id, opts)
    if err then
        return nil, err
    end
    if not message then
        return nil, "Message not found"
    end
    return message
end

function message_repo.get_by_request_id(session_id, request_id)
    if not session_id or session_id == "" then
        return nil, "Session ID is required"
    end
    if not request_id or request_id == "" then
        return nil, "Request ID is required"
    end

    local db, err = get_db()
    if err then
        return nil, err
    end
    local query = sql.builder.select(
        "message_id",
        "session_id",
        message_order.select_date(tx.type_of(db)),
        "type",
        "data",
        "metadata",
        "request_id",
        "request_hash"
    )
        :from("messages")
        :where(sql.builder.and_({
            sql.builder.expr("session_id = ?", session_id),
            sql.builder.expr("request_id = ?", request_id),
        }))
        :limit(1)
    local messages, query_err = query:run_with(db):query()
    if not query_err and messages[1] then
        local receipts, receipt_err = sql.builder.select('context_receipt'):from('messages')
            :where('session_id = ?', session_id):where('request_id = ?', request_id):limit(1):run_with(db):query()
        if receipt_err then db:release(); return nil, 'CONTEXT_STAGING_UNAVAILABLE' end
        if receipts[1] and type(receipts[1].context_receipt) == 'string' then
            local decoded, decode_err = json.decode(receipts[1].context_receipt)
            if decode_err then db:release(); return nil, 'INVALID_CONTEXT_RECEIPT' end
            messages[1].context_receipt = decoded
        end
    end
    db:release()
    if query_err then
        return nil, "Failed to get message by request ID: " .. query_err
    end
    if #messages == 0 then
        return nil, "Message request not found"
    end
    local message = messages[1]
    if message.metadata and message.metadata ~= "" then
        local decoded, decode_err = json.decode(message.metadata :: string)
        if not decode_err then
            message.metadata = decoded
        end
    end
    return message
end

function message_repo.list_all_by_session(session_id)
    if not session_id or session_id == "" then
        return nil, "Session ID is required"
    end
    local db, err = get_db()
    if err then
        return nil, err
    end
    local query = sql.builder.select("message_id", "session_id", message_order.select_date(tx.type_of(db)), "type", "data", "metadata")
        :from("messages")
        :where("session_id = ?", session_id)
        :order_by(message_order.date(tx.type_of(db)) .. " ASC, message_id ASC")
    local executor = query:run_with(db)
    local messages, query_err = executor:query()
    db:release()
    if query_err then
        return nil, "Failed to list all messages: " .. query_err
    end
    for _, message in ipairs(messages or {}) do
        if message.metadata and message.metadata ~= "" then
            local decoded, decode_err = json.decode(message.metadata :: string)
            if decode_err then return nil, "Failed to decode message metadata: " .. decode_err end
            message.metadata = decoded
        end
    end
    return messages or {}
end

-- The time notes of one user turn, chronological. The patterns keep the turn's other
-- rows and their payloads in the database; the decoded row decides the match.
function message_repo.list_turn_notes(session_id: string?, source_id: string?): ({any}?, string?)
    if not session_id or session_id == "" or not source_id or source_id == "" then
        return nil, "Session ID and source ID are required"
    end
    local db, err = get_db()
    if not db then return nil, err end
    local candidates, query_err = sql.builder.select("message_id", "session_id", message_order.select_date(tx.type_of(db)), "type", "data", "metadata")
        :from("messages")
        :where("session_id = ?", session_id)
        :where("type = ?", consts.MSG_TYPE.SYSTEM)
        :where("metadata LIKE ?", '%"' .. consts.SYSTEM_ACTIONS.TURN_CONTEXT .. '"%')
        :where("metadata LIKE ?", '%"' .. source_id .. '"%')
        :order_by(message_order.date(tx.type_of(db)) .. " ASC, message_id ASC")
        :run_with(db):query()
    db:release()
    if query_err then return nil, "Failed to find turn note: " .. query_err end
    local notes = {}
    for _, message in ipairs(candidates or {}) do
        local metadata, decode_err = json.decode(message.metadata :: string)
        if decode_err then return nil, "Failed to decode message metadata: " .. decode_err end
        if type(metadata) == "table" and metadata.source_id == source_id
            and metadata.system_action == consts.SYSTEM_ACTIONS.TURN_CONTEXT then
            message.metadata = metadata
            notes[#notes + 1] = message
        end
    end
    return notes, nil
end

local STEERING_BATCH = 200
local NEWEST_ROW_PAGE = 20

-- Candidate columns only, so nothing here pulls a row's data. Top-level steering is
-- only valid on user rows, so tool rows that nest an "input" key are never selected.
-- The date ordering keeps the planner on the session index, not the type index that
-- spans every session.
local function steering_candidates(db: any, session_id: string): ({any}?, string?)
    local candidates, query_err = sql.builder.select("message_id", "session_id", message_order.select_date(tx.type_of(db)), "type", "metadata")
        :from("messages")
        :where("session_id = ?", session_id)
        :where("type = ?", consts.MSG_TYPE.USER)
        :where("metadata LIKE ?", '%"input"%')
        :order_by(message_order.date(tx.type_of(db)) .. " ASC, message_id ASC")
        :run_with(db):query()
    if query_err then return nil, "Failed to list steering inputs: " .. query_err end
    local rows = {}
    for _, message in ipairs(candidates or {}) do
        local metadata, decode_err = json.decode(message.metadata :: string)
        if decode_err then return nil, "Failed to decode message metadata: " .. decode_err end
        message.metadata = metadata
        if type(metadata) == "table" and metadata.input ~= nil then
            if not input_metadata.validate(message) then
                return nil, "Malformed steering metadata on message " .. tostring(message.message_id)
            end
            rows[#rows + 1] = message
        end
    end
    return rows, nil
end

local function in_batches(ids: {string}, visit: ({string}, string) -> string?): string?
    for first = 1, #ids, STEERING_BATCH do
        local batch, marks = {}, {}
        for index = first, math.min(first + STEERING_BATCH - 1, #ids) do
            batch[#batch + 1] = ids[index]
            marks[#marks + 1] = "?"
        end
        local visit_err = visit(batch, table.concat(marks, ", "))
        if visit_err then return visit_err end
    end
    return nil
end

local function existing_anchors(db: any, session_id: string, rows: {any}): ({[string]: boolean}?, string?)
    local anchors = {}
    for _, message in ipairs(rows) do
        local anchor = message.metadata.input.after_message_id
        if anchor then anchors[#anchors + 1] = anchor end
    end
    local existing = {}
    local err = in_batches(anchors, function(batch, marks)
        local found, query_err = sql.builder.select("message_id"):from("messages")
            :where("session_id = ?", session_id)
            :where("message_id IN (" .. marks .. ")", table.unpack(batch))
            :run_with(db):query()
        if query_err then return "Failed to read steering anchors: " .. query_err end
        for _, row in ipairs(found or {}) do existing[row.message_id] = true end
        return nil
    end)
    if err then return nil, err end
    return existing, nil
end

-- Fetches the text of the rows a caller kept, a batch at a time.
local function hydrate(db: any, session_id: string, rows: {any}): string?
    local by_id, ids = {}, {}
    for _, message in ipairs(rows) do
        by_id[message.message_id] = message
        ids[#ids + 1] = message.message_id
    end
    return in_batches(ids, function(batch, marks)
        local found, query_err = sql.builder.select("message_id", "data"):from("messages")
            :where("session_id = ?", session_id)
            :where("message_id IN (" .. marks .. ")", table.unpack(batch))
            :run_with(db):query()
        if query_err then return "Failed to read steering inputs: " .. query_err end
        for _, row in ipairs(found or {}) do by_id[row.message_id].data = row.data end
        return nil
    end)
end

-- Steering rows without their text. Candidates only; a caller decides what to load.
function message_repo.list_steering_candidates(session_id: string?): ({any}?, string?)
    if not session_id or session_id == "" then return nil, "Session ID is required" end
    local db, err = get_db()
    if not db then return nil, err end
    local rows, rows_err = steering_candidates(db, session_id)
    db:release()
    return rows, rows_err
end

-- The steering rows relevant(message, existing_anchors) keeps, chronological, with
-- their text. Rows it rejects never load their data.
function message_repo.list_steering_inputs(session_id: string?, relevant: (any, {[string]: boolean}) -> boolean): ({any}?, string?)
    if not session_id or session_id == "" then return nil, "Session ID is required" end
    local db, err = get_db()
    if not db then return nil, err end
    local rows, rows_err = steering_candidates(db, session_id)
    if not rows then db:release(); return nil, rows_err end
    local existing, anchors_err = existing_anchors(db, session_id, rows)
    if not existing then db:release(); return nil, anchors_err end
    local kept = {}
    for _, message in ipairs(rows) do
        if relevant(message, existing) then kept[#kept + 1] = message end
    end
    local hydrate_err = hydrate(db, session_id, kept)
    db:release()
    if hydrate_err then return nil, hydrate_err end
    return kept, nil
end

-- Whether the session has a steering input stored as pending, read on
-- `conn` (a transaction) or on a pooled connection when it is nil. A message
-- that waits for the next turn is not steering.
function message_repo.has_pending_input(conn: any, session_id: string): (boolean?, string?)
    local db = conn
    if not db then
        local opened, err = get_db()
        if not opened then return nil, err end
        db = opened
    end
    local rows, err = steering_candidates(db, session_id)
    if not conn then db:release() end
    if not rows then return nil, err end
    for _, message in ipairs(rows) do
        if message.metadata.input.state == "pending" and not input_metadata.is_waiting(message) then
            return true, nil
        end
    end
    return false, nil
end

-- The stored inputs of a running turn no prompt holds yet: steering and
-- messages that wait for the next turn (input_metadata.is_waiting).
function message_repo.list_pending_inputs(session_id)
    local rows, err = message_repo.list_steering_candidates(session_id)
    if not rows then return nil, err end
    local pending = {}
    for _, message in ipairs(rows) do
        if message.metadata.input.state == "pending" then pending[#pending + 1] = message end
    end
    local db, db_err = get_db()
    if not db then return nil, db_err end
    local hydrate_err = hydrate(db, session_id, pending)
    db:release()
    if hydrate_err then return nil, hydrate_err end
    return pending
end

-- Apply a pending batch atomically before the next provider operation.
function message_repo.apply_inputs(session_id, updates, expected_revision)
    if type(expected_revision) ~= "number" then
        return nil, "Expected interaction revision is required"
    end
    return tx.run(function(dbtx)
        -- Serializes with Stop and every other writer of the session row.
        local _, lock_err = message_date.lock_session(dbtx, session_id)
        if lock_err then return nil, lock_err end
        local session_meta, meta_err = session_meta_of(dbtx, session_id)
        if not session_meta then return nil, meta_err end
        local interaction = type(session_meta.interaction) == "table" and session_meta.interaction or {}
        if (tonumber(interaction.revision) or 0) ~= expected_revision then
            return nil, "Interaction revision changed before input application"
        end
        for _, update in ipairs(updates) do
            local next_input = type(update.metadata) == "table" and update.metadata.input
            if not input_metadata.validate({ type = consts.MSG_TYPE.USER, metadata = update.metadata })
                or type(next_input) ~= "table" or next_input.state ~= "applied" then
                return nil, "Invalid applied input metadata"
            end
            local rows, read_err = sql.builder.select("metadata"):from("messages")
                :where("session_id = ?", session_id):where("message_id = ?", update.message_id)
                :run_with(dbtx):query()
            if read_err or not rows or #rows ~= 1 then return nil, read_err or "Pending message not found in session" end
            local metadata, decode_err = json.decode(tostring(rows[1].metadata or ""))
            if decode_err then return nil, decode_err end
            if not input_metadata.validate({ type = consts.MSG_TYPE.USER, metadata = metadata })
                or type(metadata) ~= "table" or type(metadata.input) ~= "table" or metadata.input.state ~= "pending" then
                return nil, "Input is no longer pending"
            end
            for key, value in pairs(update.metadata) do metadata[key] = value end
            local encoded, encode_err = json.encode(metadata)
            if encode_err then return nil, encode_err end
            local result, write_err = sql.builder.update("messages"):set("metadata", encoded)
                :where("session_id = ?", session_id):where("message_id = ?", update.message_id)
                :run_with(dbtx):exec()
            if write_err or not result or result.rows_affected ~= 1 then
                return nil, write_err or "Failed to apply pending input"
            end
        end
        return true
    end)
end

local function needs_interruption_boundary(dbtx, session_id)
    local date_key = message_order.date(tx.type_of(dbtx))
    local offset = 0
    while true do
        local rows, err = sql.builder.select("type", "metadata"):from("messages")
            :where("session_id = ?", session_id)
            :where("type IN (?, ?)", consts.MSG_TYPE.USER, consts.MSG_TYPE.DEVELOPER)
            :order_by(date_key .. " DESC, message_id DESC"):limit(100):offset(offset):run_with(dbtx):query()
        if err then return nil, err end
        for _, row in ipairs(rows) do
            local metadata = {}
            if row.metadata and row.metadata ~= "" then
                local decoded, decode_err = json.decode(tostring(row.metadata))
                if decode_err then return nil, decode_err end
                if type(decoded) == "table" then metadata = decoded end
            end
            local valid, validation_err = input_metadata.validate({ type = row.type, metadata = metadata })
            if not valid then return nil, validation_err end
            if row.type == consts.MSG_TYPE.DEVELOPER and type(metadata.interruption) == "table" then return false end
            if row.type == consts.MSG_TYPE.USER and not (metadata.input and metadata.input.state == "pending")
                and not is_pending_answer({ type = row.type, metadata = metadata }) then
                return true
            end
        end
        if #rows < 100 then return true end
        offset = offset + #rows
    end
end

-- Commit Stop together with restoring an in-flight input batch. This closes the
-- interval where pending rows may already be applied but have not entered a
-- provider prompt.
function message_repo.stop_with_input_rollback(session_id, updates, session_updates, boundary)
    if type(session_updates) ~= "table" then return nil, "Session updates are required" end
    return tx.run(function(dbtx)
        local _, lock_err = message_date.lock_session(dbtx, session_id)
        if lock_err then return nil, lock_err end
        for _, update in ipairs(updates) do
            local expected = type(update.metadata) == "table" and update.metadata.input
            if type(expected) ~= "table" or expected.state ~= "applied" then
                return nil, "Invalid applied input metadata"
            end
            local rows, read_err = sql.builder.select("metadata"):from("messages")
                :where("session_id = ?", session_id):where("message_id = ?", update.message_id)
                :run_with(dbtx):query()
            if read_err or not rows or #rows ~= 1 then return nil, read_err or "Applied message not found in session" end
            local metadata, decode_err = json.decode(tostring(rows[1].metadata or ""))
            if decode_err then return nil, decode_err end
            local current = type(metadata) == "table" and metadata.input
            if type(current) ~= "table" or (current.state ~= "pending" and current.state ~= "applied") then
                return nil, "Malformed steering metadata"
            end
            if current.state == "applied" then
                if current.after_message_id ~= expected.after_message_id then
                    return nil, "Input application changed before Stop"
                end
                metadata.input = { state = "pending" }
                local encoded, encode_err = json.encode(metadata)
                if encode_err then return nil, encode_err end
                local result, write_err = sql.builder.update("messages"):set("metadata", encoded)
                    :where("session_id = ?", session_id):where("message_id = ?", update.message_id)
                    :run_with(dbtx):exec()
                if write_err or not result or result.rows_affected ~= 1 then
                    return nil, write_err or "Failed to restore pending input"
                end
            end
        end
        local boundary_date = nil
        if boundary then
            local needed, boundary_err = needs_interruption_boundary(dbtx, session_id)
            if boundary_err then return nil, boundary_err end
            if needed then
                local metadata, encode_err = encode_metadata(boundary.metadata, true)
                if encode_err then return nil, encode_err end
                local date, date_err = message_date.next(dbtx, session_id)
                if date_err then return nil, date_err end
                local _, insert_err = sql.builder.insert("messages"):set_map({
                    message_id = boundary.message_id, session_id = session_id, date = date,
                    type = consts.MSG_TYPE.DEVELOPER, data = boundary.data, metadata = metadata,
                }):run_with(dbtx):exec()
                if insert_err then return nil, insert_err end
                boundary_date = date
            end
        end
        -- A protected session's Stop: the turn fence and the closure of the
        -- turn's approval batches commit with the Stop itself, so no batch of
        -- the turn is released or created open after it.
        if session_updates.approval_turn_id ~= nil then
            local _, fence_err = approval_repo.fence_turn(dbtx, session_id, session_updates.approval_turn_id, "stop")
            if fence_err then return nil, fence_err end
        end
        local current_meta, meta_err = session_meta_of(dbtx, session_id)
        if not current_meta then return nil, meta_err end
        for key, value in pairs(session_updates.meta or {}) do current_meta[key] = value end
        local encoded_meta, encode_meta_err = json.encode(current_meta)
        if encode_meta_err then return nil, encode_meta_err end
        local session_update = sql.builder.update("sessions"):set("meta", encoded_meta)
        if session_updates.status ~= nil then session_update = session_update:set("status", session_updates.status) end
        if boundary_date then session_update = session_update:set("last_message_date", boundary_date) end
        local _, update_err = session_update:where("session_id = ?", session_id):run_with(dbtx):exec()
        if update_err then return nil, update_err end
        return true
    end)
end

-- Reads the row with `read` (message_repo.get, or a read on the caller's
-- transaction), merges `metadata` (top-level keys) into a stored object (any
-- other value is replaced), and writes it back with `exec` (the update query
-- on a pooled connection or on the transaction). With
-- expected_session_id the row must belong to that session; the third return
-- value then names a failure: "read" or "ownership".
local function merge_metadata(read, exec, message_id, metadata, expected_session_id, if_pending)
    local row, read_err = read(message_id)
    if not row or read_err then
        if expected_session_id ~= nil then
            return nil, read_err and ("Failed to get message: " .. read_err) or "Message not found", "read"
        end
        return nil, "Message not found"
    end
    if expected_session_id ~= nil and row.session_id ~= expected_session_id then
        return nil, "Message belongs to different session", "ownership"
    end
    if if_pending and not (type(row.metadata) == "table" and row.metadata.status == consts.FUNC_STATUS.PENDING) then
        return { message_id = message_id, updated = false }
    end

    if type(row.metadata) == "table" and type(metadata) == "table" then
        for k, v in pairs(metadata) do row.metadata[k] = v end
        metadata = row.metadata
    end
    local metadata_json, encode_err = encode_metadata(metadata)
    if encode_err then return nil, "Failed to encode metadata: " .. encode_err end

    local update_query = sql.builder.update("messages"):set("metadata", metadata_json)
        :where("message_id = ?", message_id)
    if expected_session_id ~= nil then
        update_query = update_query:where("session_id = ?", expected_session_id)
    end
    -- A third value from `exec` marks a connection failure, returned as it is.
    local result, err, connection_failed = exec(update_query)
    if err then
        if connection_failed then return nil, err end
        return nil, "Failed to update message metadata: " .. err
    end
    if not result or result.rows_affected == 0 then
        if expected_session_id ~= nil then
            return nil, "Message not found or belongs to different session", "ownership"
        end
        return nil, "Message not found"
    end
    return { message_id = message_id, updated = true }
end

-- Merges `metadata` into the row's metadata. opts.tx (optional): run on this
-- caller-supplied transaction, whose session row lock keeps the read and the
-- write together; otherwise on a pooled connection. opts.if_pending (with
-- opts.tx): write only while the row's status is still pending; otherwise
-- nothing is written and the result has updated = false. A call row then
-- never gets a second terminal result.
function message_repo.update_metadata(message_id, metadata, expected_session_id, opts)
    if not message_id or message_id == "" then
        return nil, "Message ID is required"
    end
    if not metadata then
        return nil, "Metadata is required"
    end
    if opts and opts.if_pending and not opts.tx then
        return nil, "A pending-only metadata write needs a transaction"
    end
    if opts and opts.tx then
        local function read_in_tx(id)
            local rows, read_err = sql.builder.select("session_id", "metadata"):from("messages")
                :where("message_id = ?", id):limit(1):run_with(opts.tx):query()
            if read_err then return nil, tostring(read_err) end
            if not rows or not rows[1] then return nil, "Message not found" end
            return decode_json_metadata(rows[1]), nil
        end
        local function exec_in_tx(query) return query:run_with(opts.tx):exec() end
        return merge_metadata(read_in_tx, exec_in_tx, message_id, metadata, expected_session_id, opts.if_pending)
    end
    local function exec_pooled(query)
        local db, err = get_db()
        if err then return nil, err, true end
        local result, exec_err = query:run_with(db):exec()
        db:release()
        return result, exec_err
    end
    return merge_metadata(message_repo.get, exec_pooled, message_id, metadata, expected_session_id)
end

-- Keep remembered paths and concurrent tool results under the same lock.
function message_repo.remember_thinking_masks(session_id: string, message_id: string, paths: any): (boolean?, string?)
    return tx.run(function(dbtx)
        local _, lock_err = message_date.lock_session(dbtx, session_id)
        if lock_err then return nil, lock_err end
        local row, read_err = message_repo.get(message_id, { tx = dbtx })
        if not row then return nil, read_err end
        if row.session_id ~= session_id then return nil, "Message belongs to different session" end
        local meta = type(row.metadata) == "table" and row.metadata or {}
        local saved = type(meta.thinking_masks) == "table" and meta.thinking_masks or {}
        local merged: any = {}
        local changed = false
        for _, part in ipairs({ "arguments", "result" }) do
            local old = details_masks.valid(saved[part]) and saved[part] or {}
            merged[part] = details_masks.union(old, paths[part])
            if #merged[part] ~= #old then changed = true end
        end
        if not changed then return true end
        local updated, update_err = message_repo.update_metadata(message_id, { thinking_masks = merged }, session_id, { tx = dbtx })
        if not updated then return nil, update_err end
        return true
    end)
end

-- Checks that `message_id` is a row of the session. Returns true, or nil and
-- an error.
local function anchor_exists(db, session_id, message_id)
    local rows, err = sql.builder.select("message_id")
        :from("messages")
        :where("session_id = ? AND message_id = ?", session_id, message_id)
        :limit(1):run_with(db):query()
    if err then return nil, err end
    if #rows == 0 then return nil, "Message anchor not found: " .. tostring(message_id) end
    return true
end

-- Rows positioned after (or before) the row `anchor_id` in (date,
-- message_id) order, where date compares as message_order.date(db_type)
-- does. The anchor's key is read by a subquery, so the store compares its
-- own values and nothing depends on how a date reads back. `prefix`
-- qualifies the outer columns (e.g. "m."); `inclusive` keeps the anchor row
-- itself.
local function position_filter(db_type: string, anchor_id, direction, inclusive: boolean?, prefix: string?)
    prefix = prefix or ""
    local cmp = direction == "before" and "<" or ">"
    local key = message_order.date(db_type, prefix .. "date")
    local anchor = "(SELECT " .. message_order.date(db_type, "a.date") .. " FROM messages a WHERE a.message_id = ?)"
    return sql.builder.expr(string.format("(%s %s %s OR (%s = %s AND %smessage_id %s ?))",
        key, cmp, anchor, key, anchor, prefix, inclusive and (cmp .. "=") or cmp),
        anchor_id, anchor_id, anchor_id)
end

-- List messages by session ID with cursor-based pagination
function message_repo.list_by_session(session_id, limit: number?, cursor: string?, direction: string?, privacy_only: boolean?)
    if not session_id or session_id == "" then
        return nil, "Session ID is required"
    end

    if not direction then
        direction = "after"
    end

    local db, err = get_db()
    if err then
        return nil, err
    end

    local date_key = message_order.date(tx.type_of(db))

    -- Default limit if not provided
    limit = limit or 500
    if limit < 1 then
        limit = 1
    end

    -- Build the SELECT query
    local query = sql.builder.select("message_id", "session_id", message_order.select_date(tx.type_of(db)), "type", "data", "metadata")
        :from("messages")
        :where("session_id = ?", session_id)

    -- Add cursor-based condition if cursor is provided
    if cursor and cursor ~= "" then
        local _, anchor_err = anchor_exists(db, session_id, cursor)
        if anchor_err then db:release(); return nil, anchor_err end
        if direction == "after" then
            -- Get messages after the cursor (newer messages)
            query = query:where(position_filter(tx.type_of(db), cursor, "after", false))
            query = query:order_by(date_key .. " ASC, message_id ASC")
        else
            -- Default to "before" (older messages)
            query = query:where(position_filter(tx.type_of(db), cursor, "before", false))
            query = query:order_by(date_key .. " DESC, message_id DESC")
        end
    else
        -- No cursor, get latest messages
        query = query:order_by(date_key .. " DESC, message_id DESC")
    end

    -- Add limit
    query = query:limit(limit + 1) -- Fetch one extra to determine if there are more results

    -- Execute the query
    local executor = query:run_with(db)
    local messages, err = executor:query()

    db:release()

    if err then
        return nil, "Failed to list messages: " .. err
    end

    -- Determine if there are more results
    local has_more = #messages > limit
    if has_more then
        -- Remove the extra item we fetched
        table.remove(messages)
    end

    for _, message in ipairs(messages) do
        if privacy_only and type(message.metadata) == "string" and message.metadata ~= "" then
            message.metadata_json = message.metadata
            message.metadata = nil
        else
            decode_json_metadata(message)
        end
    end

    -- Reverse to chronological ASC order when query used DESC
    if not (cursor and direction == "after") then
        local reversed = {}
        for i = #messages, 1, -1 do
            table.insert(reversed, messages[i])
        end
        messages = reversed
    end

    -- Cursors from chronological (ASC) order
    local next_cursor = nil
    local prev_cursor = nil

    if #messages > 0 then
        next_cursor = messages[1].message_id       -- oldest in batch, for paging backwards
        prev_cursor = messages[#messages].message_id -- newest in batch, for paging forwards
    end

    return {
        messages = messages,
        has_more = has_more,
        next_cursor = next_cursor,
        prev_cursor = prev_cursor
    }
end

-- The newest row without steering metadata, other than excluded_id and any
-- pending form answer. Admission re-dates a pending answer to the end of the
-- history, so steering never anchors to one. Reads newest pages until one qualifies. A pattern cannot decide this in SQL: nested tool results
-- may hold an "input" key, so the top-level key is checked on the decoded row.
function message_repo.newest_non_input_id(session_id: string?, excluded_id: string?): (string?, string?)
    local cursor = nil
    while true do
        local page, err = message_repo.list_by_session(session_id, NEWEST_ROW_PAGE, cursor, "before")
        if not page then return nil, err end
        for index = #page.messages, 1, -1 do
            local message = page.messages[index]
            local metadata = message.metadata
            if type(metadata) == "string" and metadata ~= "" then
                return nil, "Failed to decode metadata of message " .. tostring(message.message_id)
            end
            if not input_metadata.is_placed_later(message) and message.message_id ~= excluded_id
                and not is_pending_answer(message) then
                return message.message_id, nil
            end
        end
        if not page.has_more then return nil, nil end
        cursor = page.next_cursor
    end
end

function message_repo.list_after_message(session_id, after_message_id, limit: number?, exclude_anchor: boolean?)
    if not session_id or session_id == "" then
        return nil, "Session ID is required"
    end

    if not after_message_id or after_message_id == "" then
        return nil, "After message ID is required"
    end

    local db, err = get_db()
    if err then
        return nil, err
    end

    local _, anchor_err = anchor_exists(db, session_id, after_message_id)
    if anchor_err then db:release(); return nil, anchor_err end
    local date_key = message_order.date(tx.type_of(db))

    -- Build the SELECT query
    local query = sql.builder.select("message_id", "session_id", message_order.select_date(tx.type_of(db)), "type", "data", "metadata")
        :from("messages")
        :where(sql.builder.and_({
            sql.builder.expr("session_id = ?", session_id),
            position_filter(tx.type_of(db), after_message_id, "after", exclude_anchor ~= true)
        }))

    local bounded = false
    if limit ~= nil and limit > 0 then
        -- Newest rows first; flipped back to chronological order below.
        bounded = true
        query = query:order_by(date_key .. " DESC, message_id DESC"):limit(limit)
    else
        query = query:order_by(date_key .. " ASC, message_id ASC")
    end

    -- Execute the query
    local executor = query:run_with(db)
    local messages, err = executor:query()

    db:release()

    if err then
        return nil, "Failed to list messages after message ID: " .. err
    end

    -- Prompt replay retains the ordinary decoder used by Session 0.7.4.
    -- Null-preserving decoding belongs to public call-detail projection.
    for _, message in ipairs(messages) do
        if type(message.metadata) == "string" and message.metadata ~= "" then
            local decoded, decode_err = json.decode(message.metadata)
            if decode_err then return nil, "Failed to decode message metadata: " .. decode_err end
            message.metadata = decoded
        end
    end

    if bounded then
        local chronological = {}
        for i = #messages, 1, -1 do
            table.insert(chronological, messages[i])
        end
        messages = chronological
    end

    return messages
end

-- List messages by type within a session
-- When limit and offset are specified, messages are retrieved from the end of chat
function message_repo.list_by_type(session_id, msg_type, limit, offset)
    if not session_id or session_id == "" then
        return nil, "Session ID is required"
    end

    if not msg_type or msg_type == "" then
        return nil, "Message type is required"
    end

    local db, err = get_db()
    if err then
        return nil, err
    end

    -- Build the SELECT query
    local query = sql.builder.select("message_id", "session_id", message_order.select_date(tx.type_of(db)), "type", "data", "metadata")
        :from("messages")
        :where(sql.builder.and_({
            sql.builder.expr("session_id = ?", session_id),
            sql.builder.expr("type = ?", msg_type)
        }))
        :order_by(message_order.date(tx.type_of(db)) .. " DESC, message_id DESC")

    -- Add limit and offset if provided
    if limit and limit > 0 then
        query = query:limit(limit)
        if offset and offset > 0 then
            query = query:offset(offset)
        end
    end

    -- Execute the query
    local executor = query:run_with(db)
    local messages, err = executor:query()

    db:release()

    if err then
        return nil, "Failed to list messages by type: " .. err
    end

    for _, message in ipairs(messages) do decode_json_metadata(message) end

    -- Reverse the order to maintain chronological order in the result
    local reversed = {}
    for i = #messages, 1, -1 do
        table.insert(reversed, messages[i])
    end

    return reversed
end

-- Get the latest message in a session
function message_repo.get_latest(session_id)
    if not session_id or session_id == "" then
        return nil, "Session ID is required"
    end

    local db, err = get_db()
    if err then
        return nil, err
    end

    -- Build the SELECT query
    local query = sql.builder.select("message_id", "session_id", message_order.select_date(tx.type_of(db)), "type", "data", "metadata")
        :from("messages")
        :where("session_id = ?", session_id)
        :order_by(message_order.date(tx.type_of(db)) .. " DESC, message_id DESC")
        :limit(1)

    -- Execute the query
    local executor = query:run_with(db)
    local messages, err = executor:query()

    db:release()

    if err then
        return nil, "Failed to get latest message: " .. err
    end

    if #messages == 0 then
        return nil, "No messages found for this session"
    end

    return decode_json_metadata(messages[1])
end

-- Delete a message
function message_repo.delete(message_id)
    if not message_id or message_id == "" then
        return nil, "Message ID is required"
    end

    local db, err = get_db()
    if err then
        return nil, err
    end

    -- Check if message exists
    local check_query = sql.builder.select("message_id")
        :from("messages")
        :where("message_id = ?", message_id)

    local check_executor = check_query:run_with(db)
    local messages, err = check_executor:query()

    if err then
        db:release()
        return nil, "Failed to check if message exists: " .. err
    end

    if #messages == 0 then
        db:release()
        return nil, "Message not found"
    end

    -- Build the DELETE query
    local delete_query = sql.builder.delete("messages")
        :where("message_id = ?", message_id)

    -- Execute the query
    local delete_executor = delete_query:run_with(db)
    local result, err = delete_executor:exec()

    db:release()

    if err then
        return nil, "Failed to delete message: " .. err
    end

    return { deleted = true }
end

-- SESSION FORM ANSWERS
--
-- An accepted form answer is committed as a user row whose
-- metadata.session_form.pending is true (see wippy.session.forms). The row
-- stays out of prompts until the session process admits it; admission moves
-- the row to the end of the history and clears the marker.

-- Only the server writes top-level metadata keys of a user row; a client
-- supplies values under file_uuids at most. So a form answer is recognised by
-- a decoded top-level session_form table, never by text alone: the LIKE
-- patterns below only narrow the rows that are decoded and checked. They
-- match whatever the key order, because "pending":true sits inside the
-- session_form object.
local PENDING_CANDIDATE_PATTERN = '%"' .. form_meta.ANSWER_KEY .. '":{%"pending":true%'
local WAITING_CANDIDATE_PATTERNS = { '%"next_turn":true%', '%"state":"pending"%' }
local SUBMITTED_PATTERN = '%"submitted_at":%'

-- Rows fetched per page by the scans below.
local SCAN_PAGE = 100

-- A row's metadata as a table: the decoded JSON, or an empty table when it
-- has none or cannot be decoded.
local function decode_metadata(row: any): any
    decode_json_metadata(row)
    if type(row.metadata) ~= "table" then row.metadata = {} end
    return row
end

-- Whether a history row (metadata decoded) is a form answer that the
-- session has not admitted yet. Prompt builders and summarizers skip these:
-- the active turn must not see input accepted after it started.
message_repo.is_pending_answer = is_pending_answer

-- Whether a history row (metadata decoded) waits for the end of the running
-- turn: a pending form answer or a waiting message. Admission moves it to the
-- end of the history.
message_repo.is_waiting_input = is_waiting_input

-- Whether a history row (metadata decoded) is a server-written form answer,
-- admitted or not. Only these carry a real answer record.
message_repo.is_form_answer = is_form_answer

-- The id of the form a form answer row answers, or nil for any other row.
function message_repo.answer_form_id(row)
    if not is_form_answer(row) then return nil end
    local form_id = row.metadata[form_meta.ANSWER_KEY].artifact_id
    return type(form_id) == "string" and form_id or nil
end

-- Runs `build()` (a select that includes `<prefix>message_id`) page by page
-- in (date, message_id) order and calls visit(row) for each row until it
-- returns true. Returns true when visit stopped the scan, false when the rows
-- ran out, or nil and an error. Each page starts after the previous page's
-- last row; if that row is re-dated meanwhile (admission), the scan can skip
-- rows, which the next scan finds.
local function scan(conn, build, prefix: string?, visit)
    prefix = prefix or ""
    local db_type = tx.type_of(conn)
    local date_key = message_order.date(db_type, prefix .. "date")
    local last_id = nil
    while true do
        local query = build()
        if last_id then query = query:where(position_filter(db_type, last_id, "after", false, prefix)) end
        local rows, err = query
            :order_by(date_key .. " ASC, " .. prefix .. "message_id ASC")
            :limit(SCAN_PAGE)
            :run_with(conn):query()
        if err then return nil, err end
        for _, row in ipairs(rows) do
            if visit(row) then return true end
        end
        if #rows < SCAN_PAGE then return false end
        last_id = rows[#rows].message_id
    end
end

-- Selects the rows that can be waiting input; is_waiting_input decides.
local function waiting_candidates(prefix: string?): any
    local column = (prefix or "") .. "metadata LIKE ?"
    return sql.builder.or_({
        sql.builder.expr(column, PENDING_CANDIDATE_PATTERN),
        sql.builder.and_({
            sql.builder.expr(column, WAITING_CANDIDATE_PATTERNS[1]),
            sql.builder.expr(column, WAITING_CANDIDATE_PATTERNS[2]),
        }),
    })
end

-- The input of a session that waits for the end of a turn (pending form
-- answers and waiting messages) in history order, at most `limit`.
function message_repo.list_pending_answers(session_id, limit)
    if not session_id or session_id == "" then
        return nil, "Session ID is required"
    end
    limit = limit or 50
    local db, err = get_db()
    if err then return nil, err end

    local pending = {}
    local _, scan_err = scan(db, function()
        return sql.builder.select("message_id", "session_id", message_order.select_date(tx.type_of(db)), "type", "data", "metadata")
            :from("messages")
            :where(sql.builder.and_({
                sql.builder.expr("session_id = ?", session_id),
                sql.builder.expr("type = ?", consts.MSG_TYPE.USER),
                waiting_candidates()
            }))
    end, nil, function(row)
        decode_metadata(row)
        if is_waiting_input(row) then table.insert(pending, row) end
        return #pending >= limit
    end)
    db:release()
    if scan_err then return nil, "Failed to list pending answers: " .. tostring(scan_err) end
    return pending
end

-- Ids of the user's sessions that hold waiting input (list_pending_answers),
-- at most `limit`, ordered by their oldest waiting row. opts.exclude: session ids to skip,
-- such as sessions that failed to start and wait before the next try, so they
-- cannot fill the result and starve the others. Lets the session plugin start
-- sessions whose wake-up was lost, for example after a runtime restart, and
-- ask running sessions to look again. The rows are found by a LIKE on the
-- metadata with no index, so the cost grows with the number of user messages
-- in the whole table (about 80 ms at 200,000 messages on SQLite).
function message_repo.list_sessions_with_pending_answers(user_id, limit, opts)
    if not user_id or user_id == "" then return nil, "User ID is required" end
    limit = limit or 5
    local exclude = opts and type(opts.exclude) == "table" and opts.exclude or {}
    local db, err = get_db()
    if err then return nil, err end

    local ids, seen = {}, {}
    for _, id in ipairs(exclude) do seen[id] = true end
    local _, scan_err = scan(db, function()
        local filters = {
            sql.builder.expr("s.user_id = ?", user_id),
            sql.builder.expr("m.type = ?", consts.MSG_TYPE.USER),
            waiting_candidates("m."),
        }
        for _, id in ipairs(exclude) do
            table.insert(filters, sql.builder.expr("m.session_id <> ?", id))
        end
        return sql.builder.select("m.message_id", "m.session_id", "m.type", "m.metadata")
            :from("messages m")
            :join("sessions s ON s.session_id = m.session_id")
            :where(sql.builder.and_(filters))
    end, "m.", function(row)
        if seen[row.session_id] then return false end
        decode_metadata(row)
        if is_waiting_input(row) then
            seen[row.session_id] = true
            table.insert(ids, row.session_id)
        end
        return #ids >= limit
    end)
    db:release()
    if scan_err then return nil, "Failed to list sessions with pending answers: " .. tostring(scan_err) end
    return ids
end

-- Admits one waiting row in a single transaction: with the session row
-- locked, the row gets a date the store orders after everything already in
-- the session (message_date.next), its pending marker is cleared, and the
-- session's last_message_date follows. A message becomes applied after
-- `anchor_id`, the row it follows, and keeps the date it was accepted.
-- Returns the admitted row, or nil without an error when the row is not
-- waiting input of this session (already admitted, or foreign), so a repeated
-- admission is a no-op.
function message_repo.admit_pending_answer(session_id, message_id, anchor_id: string?)
    if not session_id or session_id == "" then return nil, "Session ID is required" end
    if not message_id or message_id == "" then return nil, "Message ID is required" end

    local result, err = tx.run(function(dbtx)
        -- Lock first: a concurrent writer of this session must not take a
        -- date between this read and this write.
        local _, lock_err = message_date.lock_session(dbtx, session_id)
        if lock_err then return nil, lock_err end

        local rows, select_err = sql.builder.select("message_id", "session_id", message_order.select_date(tx.type_of(dbtx)), "type", "data", "metadata")
            :from("messages")
            :where("message_id = ?", message_id)
            :limit(1):run_with(dbtx):query()
        if select_err then return nil, "Failed to read answer: " .. select_err end
        if #rows == 0 then return false end
        local row = decode_metadata(rows[1])
        if row.session_id ~= session_id or not is_waiting_input(row) then return false end

        local date, date_err = message_date.next(dbtx, session_id)
        if date_err then return nil, date_err end
        if is_pending_answer(row) then
            row.metadata[form_meta.ANSWER_KEY].pending = nil
        else
            row.metadata.input = { state = "applied", next_turn = true,
                after_message_id = anchor_id, accepted_at = row.date }
        end
        local metadata_json, encode_err = json.encode(row.metadata)
        if encode_err then return nil, "Failed to encode metadata: " .. encode_err end

        local _, update_err = sql.builder.update("messages")
            :set("date", date)
            :set("metadata", metadata_json)
            :where("message_id = ?", message_id)
            :run_with(dbtx):exec()
        if update_err then return nil, "Failed to admit answer: " .. update_err end

        local _, session_update_err = sql.builder.update("sessions")
            :set("last_message_date", date)
            :where("session_id = ?", session_id)
            :run_with(dbtx):exec()
        if session_update_err then
            return nil, "Failed to update session last message date: " .. session_update_err
        end

        row.date = date
        return row
    end)
    if err then return nil, err end
    if not result then return nil, nil end
    return result
end

-- Whether `value` (an acceptance time) is later than `after` (a message
-- date). Both come from the clock, possibly with different offsets and in
-- any layout a stored date comes back in, so they are compared as instants;
-- as text only when one does not parse.
local function accepted_after(value, after)
    local value_at, after_at = message_date.parse_stored(value), message_date.parse_stored(after)
    if value_at and after_at then return value_at:after(after_at) end
    return value > after
end

-- Whether user input other than the answer to `exclude_artifact_id` was
-- accepted after `after_date` - the "conversation moved on" test for a form.
-- Typed user rows count by their date, compared in the store, and a message
-- that waited for its turn by the date it was accepted. Form answers count by
-- their acceptance time (the form artifact's submission.submitted_at), not by
-- the answer row's date, because admission
-- moves that row to the end of the history: an answer accepted before a form
-- was created must not make it stale once admitted. opts.tx: run on a
-- caller-supplied transaction.
function message_repo.has_user_input_after(session_id, after_date, exclude_artifact_id, opts)
    if not session_id or session_id == "" then return nil, "Session ID is required" end
    if not after_date or after_date == "" then return nil, "Date is required" end

    local conn = opts and opts.tx
    local db = nil
    if not conn then
        local get_err
        db, get_err = get_db()
        if get_err then return nil, get_err end
        conn = db
    end

    -- Every later user row that is not a server-written form answer is typed
    -- input, whatever its client data contains.
    local db_type = tx.type_of(conn)
    local typed, typed_err = scan(conn, function()
        return sql.builder.select("message_id", "type", "metadata")
            :from("messages")
            :where(sql.builder.and_({
                sql.builder.expr("session_id = ?", session_id),
                sql.builder.expr("type = ?", consts.MSG_TYPE.USER),
                sql.builder.expr(message_order.date(db_type) .. " > ?", message_order.bind(db_type, after_date))
            }))
    end, nil, function(row)
        if is_form_answer(decode_metadata(row)) then return false end
        local input = row.metadata.input
        if type(input) == "table" and type(input.accepted_at) == "string" then
            return accepted_after(input.accepted_at, after_date)
        end
        return true
    end)
    if typed_err then
        if db then db:release() end
        return nil, "Failed to check later user input: " .. tostring(typed_err)
    end
    if typed then
        if db then db:release() end
        return true
    end

    local answered, answered_err = sql.builder.select("artifact_id", "meta")
        :from("artifacts")
        :where(sql.builder.and_({
            sql.builder.expr("session_id = ?", session_id),
            sql.builder.expr("meta LIKE ?", SUBMITTED_PATTERN)
        }))
        :run_with(conn):query()
    if db then db:release() end
    if answered_err then return nil, "Failed to check later form answers: " .. answered_err end

    for _, row in ipairs(answered) do
        if row.artifact_id ~= exclude_artifact_id then
            local meta = row.meta
            if type(meta) == "string" then meta = json.decode(meta :: string) end
            local submission = form_meta.submission(form_meta.of(meta))
            if submission and type(submission.submitted_at) == "string"
                and accepted_after(submission.submitted_at, after_date) then
                return true
            end
        end
    end
    return false
end

-- Count messages in a session
function message_repo.count_by_session(session_id)
    if not session_id or session_id == "" then
        return nil, "Session ID is required"
    end

    local db, err = get_db()
    if err then
        return nil, err
    end

    local query = sql.builder.select("COUNT(*) as count")
        :from("messages")
        :where("session_id = ?", session_id)

    -- Execute the query
    local executor = query:run_with(db)
    local result, err = executor:query()

    db:release()

    if err then
        return nil, "Failed to count messages: " .. err
    end

    return result[1].count
end

-- Count messages by type in a session
function message_repo.count_by_type(session_id, msg_type)
    if not session_id or session_id == "" then
        return nil, "Session ID is required"
    end

    if not msg_type or msg_type == "" then
        return nil, "Message type is required"
    end

    local db, err = get_db()
    if err then
        return nil, err
    end

    local query = sql.builder.select("COUNT(*) as count")
        :from("messages")
        :where(sql.builder.and_({
            sql.builder.expr("session_id = ?", session_id),
            sql.builder.expr("type = ?", msg_type)
        }))

    -- Execute the query
    local executor = query:run_with(db)
    local result, err = executor:query()

    db:release()

    if err then
        return nil, "Failed to count messages by type: " .. err
    end

    return result[1].count
end

return message_repo

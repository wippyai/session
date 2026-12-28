local sql = require("sql")
local json = require("json")
local time = require("time")
local tx = require("tx")
local message_order = require("message_order")

type Session = {
    session_id: string,
    user_id: string,
    status: string?,
    primary_context_id: string,
    title: string,
    kind: string,
    meta: {[string]: any},
    config: {[string]: any},
    public_meta: {[string]: any},
    start_date: string,
    last_message_date: string,
    attention_context: {[string]: any},
    activity: {[string]: any}?,
    activity_revision: number?,
}

type SessionUpdates = {
    title: string?,
    status: string?,
    kind: string?,
    meta: {[string]: any}?,
    config: {[string]: any}?,
    public_meta: {[string]: any}?,
    last_message_date: number?,
}

local session_repo = {}

local function attention_context(enabled, revision, updated_at, updated_by)
    return {
        schema = 'wippy.attention.session.v1',
        enabled = enabled == true or enabled == 1 or enabled == '1' or enabled == 'true',
        revision = tonumber(revision) or 0,
        -- Sessions that predate the column store '' and have no change time.
        updated_at = updated_at ~= '' and updated_at or nil,
        updated_by = updated_by or 'system',
    }
end

local function attention_context_from_row(session: any): any
    session.attention_context = attention_context(
        session.attention_enabled,
        tonumber(session.attention_revision) or 0,
        session.attention_updated_at,
        session.attention_updated_by
    )
    session.attention_enabled = nil
    session.attention_revision = nil
    session.attention_updated_at = nil
    session.attention_updated_by = nil
    return session
end

-- Projects the tool approval activity columns: `activity` (the decoded
-- object, nil when nothing waits) and `activity_revision` (0 for sessions
-- that never had one).
local function activity_from_row(session: any): any
    local activity = nil
    if type(session.activity) == "string" and session.activity ~= "" then
        local decoded, decode_err = json.decode(session.activity :: string)
        if not decode_err and type(decoded) == "table" then activity = decoded end
    end
    session.activity = activity
    session.activity_revision = tonumber(session.activity_revision) or 0
    return session
end

-- Get a database connection (refused inside tx.run; see tx.connect)
local function get_db()
    return tx.connect()
end

-- Decodes a session row's JSON fields in place; a missing or malformed value
-- reads as an empty table.
local function decode_json_fields(session: any): any
    for _, field in ipairs({ "meta", "config", "public_meta" }) do
        local value = session[field]
        local decoded = nil
        if type(value) == "string" and value ~= "" then
            local parsed, decode_err = json.decode(value)
            if not decode_err then decoded = parsed end
        end
        session[field] = decoded or {}
    end
    return session
end

-- Count sessions by user ID
function session_repo.count_by_user(user_id)
    if not user_id or user_id == "" then
        return nil, "User ID is required"
    end

    local db, err = get_db()
    if err then
        return nil, err
    end

    local query = sql.builder.select("COUNT(*) as total")
        :from("sessions")
        :where("user_id = ?", user_id)

    local executor = query:run_with(db)
    local result, err = executor:query()

    db:release()

    if err then
        return nil, "Failed to count sessions: " .. err
    end

    if #result == 0 then
        return 0, nil
    end

    return result[1].total, nil
end

-- Create a new session
function session_repo.create(session_id, user_id, primary_context_id, title, kind, meta, config)
    if not session_id or session_id == "" then
        return nil, "Session ID is required"
    end

    if not user_id or user_id == "" then
        return nil, "User ID is required"
    end

    if not primary_context_id or primary_context_id == "" then
        return nil, "Primary context ID is required"
    end

    -- Default values
    title = title or ""
    kind = kind or "default"
    meta = meta or {}
    config = config or {}

    local initial_attention_enabled = false
    local initial_attention_revision = 0
    local initial_attention_updated_by = 'system'
    if type(config.attention_context) == 'table' and config.attention_context.enabled ~= nil then
        if type(config.attention_context.enabled) ~= 'boolean' then
            return nil, 'INVALID_ATTENTION_CONTEXT_ENABLED'
        end
        initial_attention_enabled = config.attention_context.enabled
        initial_attention_revision = 1
        initial_attention_updated_by = 'application'
    end

    -- Encode JSON fields
    local encoded_meta, err = json.encode(meta)
    if err then
        return nil, "Failed to encode meta: " .. err
    end

    local encoded_config, err = json.encode(config)
    if err then
        return nil, "Failed to encode config: " .. err
    end

    local db, err = get_db()
    if err then
        return nil, err
    end

    local now = time.now():utc():format(time.RFC3339)

    local query = sql.builder.insert("sessions")
        :set_map({
            session_id = session_id,
            user_id = user_id,
            primary_context_id = primary_context_id,
            title = title,
            kind = kind,
            meta = encoded_meta,
            config = encoded_config,
            public_meta = '{}',
            attention_enabled = initial_attention_enabled,
            attention_revision = initial_attention_revision,
            attention_updated_at = now,
            attention_updated_by = initial_attention_updated_by,
            start_date = now,
            last_message_date = now
        })

    local executor = query:run_with(db)
    local result, err = executor:exec()

    db:release()

    if err then
        return nil, "Failed to create session: " .. err
    end

    return {
        session_id = session_id,
        user_id = user_id,
        primary_context_id = primary_context_id,
        title = title,
        kind = kind,
        meta = meta,
        config = config,
        public_meta = {},
        attention_context = attention_context(initial_attention_enabled, initial_attention_revision, now, initial_attention_updated_by),
        start_date = now,
        last_message_date = now
    }
end

-- Get a session by ID filtered by user_id
function session_repo.get(session_id, user_id)
    if not session_id or session_id == "" then
        return nil, "Session ID is required"
    end

    local db, err = get_db()
    if err then
        return nil, err
    end

    local query = sql.builder.select(
            "session_id", "user_id", "status", "primary_context_id",
            "title", "kind", "meta", "config", "public_meta", "start_date", "last_message_date"
            , "attention_enabled", "attention_revision", "attention_updated_at", "attention_updated_by"
            , "activity", "activity_revision"
        )
        :from("sessions")
        :where("session_id = ?", session_id)
        :limit(1)

    local executor = query:run_with(db)
    local sessions, err = executor:query()

    db:release()

    if err then
        return nil, "Failed to get session: " .. err
    end

    if #sessions == 0 then
        return nil, "Session not found"
    end

    local session = sessions[1]

    if user_id and session.user_id ~= user_id then
        return nil, "Session not found"
    end

    return activity_from_row(attention_context_from_row(decode_json_fields(session)))
end

-- List sessions by user ID
function session_repo.list_by_user(user_id, limit, offset)
    if not user_id or user_id == "" then
        return nil, "User ID is required"
    end

    local db, err = get_db()
    if err then
        return nil, err
    end

    local query = sql.builder.select(
            "session_id", "user_id", "status", "primary_context_id",
            "title", "kind", "meta", "config", "public_meta", "start_date", "last_message_date"
            , "attention_enabled", "attention_revision", "attention_updated_at", "attention_updated_by"
            , "activity", "activity_revision"
        )
        :from("sessions")
        :where("user_id = ?", user_id)
        :order_by(message_order.date(tx.type_of(db), "last_message_date") .. " DESC")

    if limit and limit > 0 then
        query = query:limit(limit)
        if offset and offset > 0 then
            query = query:offset(offset)
        end
    end

    local executor = query:run_with(db)
    local sessions, err = executor:query()

    db:release()

    if err then
        return nil, "Failed to list sessions: " .. err
    end

    -- Parse JSON fields for each session
    for i, session in ipairs(sessions) do
        decode_json_fields(session)
        attention_context_from_row(session)
        activity_from_row(session)
    end

    return sessions
end

-- One page of a user's sessions whose status equals `status`, in session_id
-- order. Lets a caller visit every session in a state (for example every
-- stale "running" one after a restart), not only the most recently active.
--
-- limit: page size, default 50. opts.after: the next_cursor of the previous
-- page. Returns { sessions, has_more, next_cursor }; next_cursor is nil on
-- the last page. Sessions have meta, config and public_meta decoded, as in
-- list_by_user.
function session_repo.list_by_user_status(user_id, status, limit, opts)
    if not user_id or user_id == "" then
        return nil, "User ID is required"
    end
    if not status or status == "" then
        return nil, "Status is required"
    end
    limit = limit or 50
    if limit < 1 then
        limit = 1
    end

    local db, err = get_db()
    if err then
        return nil, err
    end

    local filters = {
        sql.builder.expr("user_id = ?", user_id),
        sql.builder.expr("status = ?", status),
    }
    local after = opts and opts.after
    if type(after) == "string" and after ~= "" then
        -- Keyset on the primary key: rows that change status or are added
        -- between pages do not shift the rows of later pages.
        table.insert(filters, sql.builder.expr("session_id > ?", after))
    end

    local sessions, query_err = sql.builder.select(
            "session_id", "user_id", "status", "primary_context_id",
            "title", "kind", "meta", "config", "public_meta", "start_date", "last_message_date",
            "activity", "activity_revision"
        )
        :from("sessions")
        :where(sql.builder.and_(filters))
        :order_by("session_id ASC")
        :limit(limit + 1)
        :run_with(db):query()

    db:release()

    if query_err then
        return nil, "Failed to list sessions by status: " .. query_err
    end

    local has_more = #sessions > limit
    if has_more then
        table.remove(sessions)
    end
    for _, session in ipairs(sessions) do
        decode_json_fields(session)
        activity_from_row(session)
    end

    return {
        sessions = sessions,
        has_more = has_more,
        next_cursor = has_more and sessions[#sessions].session_id or nil,
    }
end

-- owner_id, when given, limits the change to that user's session; another
-- user's session reads as SESSION_NOT_FOUND.
function session_repo.update_attention_context(session_id, enabled, expected_revision, updated_by, owner_id, can_commit, committed)
    if not session_id or session_id == '' then
        return nil, 'INVALID_SESSION_ID'
    end
    if type(enabled) ~= 'boolean' then
        return nil, 'INVALID_ATTENTION_CONTEXT_ENABLED'
    end
    if expected_revision ~= nil and (type(expected_revision) ~= 'number' or expected_revision < 0 or expected_revision % 1 ~= 0) then
        return nil, 'INVALID_ATTENTION_CONTEXT_REVISION'
    end
    if type(updated_by) ~= 'string' or updated_by == '' then
        return nil, 'INVALID_ATTENTION_CONTEXT_UPDATED_BY'
    end
    if owner_id ~= nil and (type(owner_id) ~= 'string' or owner_id == '') then
        return nil, 'INVALID_ATTENTION_CONTEXT_OWNER'
    end

    local db, err = get_db()
    if err then return nil, err end
    local dbtx, tx_err = db:begin()
    if tx_err then
        db:release()
        return nil, 'ATTENTION_CONTEXT_STORAGE_UNAVAILABLE'
    end

    local current_query = sql.builder.select(
        'attention_enabled', 'attention_revision', 'attention_updated_at', 'attention_updated_by'
    ):from('sessions'):where('session_id = ?', session_id)
    if owner_id then current_query = current_query:where('user_id = ?', owner_id) end
    local current_rows, read_err = current_query:limit(1):run_with(dbtx):query()
    if read_err then
        dbtx:rollback()
        db:release()
        return nil, 'ATTENTION_CONTEXT_STORAGE_UNAVAILABLE'
    end
    if #current_rows == 0 then
        dbtx:rollback()
        db:release()
        return nil, 'SESSION_NOT_FOUND'
    end

    local current = current_rows[1]
    local current_revision = tonumber(current.attention_revision) or 0
    local current_state = attention_context(current.attention_enabled, current_revision,
        current.attention_updated_at, current.attention_updated_by)
    if expected_revision ~= nil and expected_revision ~= current_revision then
        dbtx:rollback()
        db:release()
        return nil, 'ATTENTION_CONTEXT_REVISION_CONFLICT', current_state
    end
    if current_state.enabled == enabled then
        dbtx:rollback()
        db:release()
        return current_state
    end

    local now = time.now():utc():format(time.RFC3339)
    local next_revision = current_revision + 1
    local update = sql.builder.update('sessions'):set_map({
        attention_enabled = enabled,
        attention_revision = next_revision,
        attention_updated_at = now,
        attention_updated_by = updated_by,
    }):where('session_id = ?', session_id):where('attention_revision = ?', current_revision)
    if owner_id then update = update:where('user_id = ?', owner_id) end
    local result, update_err = update:run_with(dbtx):exec()
    if update_err or not result or result.rows_affected ~= 1 then
        dbtx:rollback()
        if update_err or not result then
            db:release()
            return nil, 'ATTENTION_CONTEXT_STORAGE_UNAVAILABLE'
        end
        -- PostgreSQL can read the previous revision before a competing writer
        -- commits. After losing the conditional update, return the committed
        -- state rather than the snapshot read before that race.
        local latest_rows, latest_err = current_query:limit(1):run_with(db):query()
        db:release()
        if latest_err then return nil, 'ATTENTION_CONTEXT_STORAGE_UNAVAILABLE' end
        if #latest_rows == 0 then return nil, 'SESSION_NOT_FOUND' end
        local latest = latest_rows[1]
        return nil, 'ATTENTION_CONTEXT_REVISION_CONFLICT', attention_context(
            latest.attention_enabled, tonumber(latest.attention_revision) or 0,
            latest.attention_updated_at, latest.attention_updated_by)
    end

    -- This callback also reserves the caller's outcome before commit can
    -- yield. A later availability loss must wait for the storage result.
    if can_commit and not can_commit() then
        dbtx:rollback()
        db:release()
        return nil, 'ATTENTION_CONTEXT_UNAVAILABLE'
    end
    local commit_ok, commit_err = dbtx:commit()
    if commit_err then
        dbtx:rollback()
        db:release()
        return nil, 'ATTENTION_CONTEXT_STORAGE_UNAVAILABLE'
    end
    if committed then committed() end
    db:release()
    return attention_context(enabled, next_revision, now, updated_by)
end

function session_repo.update_initial_title(session_id, title)
    if not session_id or session_id == "" then
        return nil, "Session ID is required"
    end
    if not title or title == "" then
        return nil, "Title cannot be empty"
    end

    local db, err = get_db()
    if err then return nil, err end
    local result
    result, err = sql.builder.update("sessions")
        :set("title", title)
        :where("session_id = ?", session_id)
        :where("(title IS NULL OR title = '')")
        :run_with(db):exec()
    db:release()
    if err then return nil, "Failed to update initial title: " .. err end
    if not result or type(result.rows_affected) ~= "number" then
        return nil, "Missing initial title update result"
    end
    return result.rows_affected > 0
end

-- Update session metadata (title, meta, config, public_meta, status, last_message_date)
local function update_session_meta(session_id, updates, connection)
    if not session_id or session_id == "" then
        return nil, "Session ID is required"
    end

    if not updates or type(updates) ~= "table" then
        return nil, "Updates table is required"
    end

    local db, err = connection, nil
    if not db then db, err = get_db() end
    if err then
        return nil, err
    end

    -- Build update query
    local update_query = sql.builder.update("sessions")
    local result = { session_id = session_id, updated = true }

    -- Handle individual field updates
    if updates.title ~= nil then
        update_query = update_query:set("title", updates.title)
        result.title = updates.title
    end

    if updates.status ~= nil then
        update_query = update_query:set("status", updates.status)
        result.status = updates.status
    end

    if updates.kind ~= nil then
        update_query = update_query:set("kind", updates.kind)
        result.kind = updates.kind
    end

    if updates.meta ~= nil then
        local encoded_meta, err = json.encode(updates.meta)
        if err then
            if not connection then db:release() end
            return nil, "Failed to encode meta: " .. err
        end
        update_query = update_query:set("meta", encoded_meta)
        result.meta = updates.meta
    end

    if updates.config ~= nil then
        local encoded_config, err = json.encode(updates.config)
        if err then
            if not connection then db:release() end
            return nil, "Failed to encode config: " .. err
        end
        update_query = update_query:set("config", encoded_config)
        result.config = updates.config
    end

    if updates.public_meta ~= nil then
        local encoded_public_meta, err = json.encode(updates.public_meta)
        if err then
            if not connection then db:release() end
            return nil, "Failed to encode public_meta: " .. err
        end
        update_query = update_query:set("public_meta", encoded_public_meta)
        result.public_meta = updates.public_meta
    end

    -- Message persistence owns implicit recency updates. Metadata edits only
    -- change the date when the caller supplies one explicitly.
    if updates.last_message_date ~= nil then
        local date = time.unix(updates.last_message_date, 0):utc():format(time.RFC3339)
        update_query = update_query:set("last_message_date", date)
        result.last_message_date = date
    elseif updates.title == nil and updates.status == nil and updates.kind == nil
        and updates.meta == nil and updates.config == nil and updates.public_meta == nil then
        -- Preserve successful no-op updates without generating an empty SET
        -- clause or manufacturing message activity. Missing sessions still fail.
        local rows, read_err = db:query("SELECT session_id FROM sessions WHERE session_id = $1", { session_id })
        if not connection then db:release() end
        if read_err then return nil, "Failed to update session metadata: " .. read_err end
        if not rows or #rows == 0 then return nil, "Session not found" end
        return result
    end

    -- Add WHERE clause
    update_query = update_query:where("session_id = ?", session_id)

    -- Execute the query
    local update_executor = update_query:run_with(db)
    local update_result, err = update_executor:exec()

    if not connection then db:release() end

    if err then
        return nil, "Failed to update session metadata: " .. err
    end
    if not update_result or update_result.rows_affected == 0 then
        return nil, "Session not found"
    end

    return result
end

local CALL_DETAILS_TRAIT_ID = "wippy.session.traits:call_details"

local function same_value(left: any, right: any): boolean
    if type(left) ~= type(right) then return false end
    if type(left) ~= "table" then return left == right end
    for key, value in pairs(left) do
        if not same_value(value, right[key]) then return false end
    end
    for key in pairs(right) do
        if left[key] == nil then return false end
    end
    return true
end

-- Extract only the visibility-relevant slice of active_traits: nil and false
-- both normalize to no overlay in details policy, any other non-table fails
-- closed, and otherwise only wippy.session.traits:call_details entries (in
-- order, including duplicates or malformed entries) can affect visibility.
local function call_details_trait_state(traits: any): any
    if traits == nil or traits == false then return {} end
    if type(traits) ~= "table" then return { invalid = true, value = traits } end
    local matches = {}
    for _, entry in ipairs(traits) do
        local id = type(entry) == "table" and entry.id or entry
        if id == CALL_DETAILS_TRAIT_ID then
            matches[#matches + 1] = entry
        end
    end
    return matches
end

-- Only session.config fields read by wippy.session.details:policy.current
-- (agent_id, call_details, and call_details entries / validity of
-- active_traits) affect call-details or thinking visibility.
local function same_visibility_config(left: any, right: any): boolean
    if type(left) ~= "table" or type(right) ~= "table" then
        return same_value(left, right)
    end
    if not same_value(left.agent_id, right.agent_id) then return false end
    if not same_value(left.call_details, right.call_details) then return false end
    return same_value(
        call_details_trait_state(left.active_traits),
        call_details_trait_state(right.active_traits)
    )
end

-- Config revisions are assigned under the session write lock. A caller
-- cannot select, reset or replay an older details revision.
function session_repo.update_session_meta(session_id, updates)
    if type(updates) ~= "table" or updates.config == nil then
        return update_session_meta(session_id, updates, nil)
    end
    if type(updates.config) ~= "table" then return nil, "Config must be a table" end
    return tx.run(function(dbtx)
        local _, lock_err = sql.builder.update("sessions")
            :set("last_message_date", sql.builder.expr("last_message_date"))
            :where("session_id = ?", session_id):run_with(dbtx):exec()
        if lock_err then return nil, tostring(lock_err) end
        local rows, read_err = sql.builder.select("config"):from("sessions")
            :where("session_id = ?", session_id):limit(1):run_with(dbtx):query()
        if read_err then return nil, tostring(read_err) end
        if not rows or not rows[1] then return nil, "Session not found" end
        local current = {}
        if type(rows[1].config) == "string" and rows[1].config ~= "" then
            local decoded, decode_err = json.decode(rows[1].config)
            if decode_err or type(decoded) ~= "table" then return nil, "Stored session config is invalid" end
            current = decoded
        end
        local revision = tonumber(current.details_revision) or 0
        updates.config.attention_announced = current.attention_announced
        if revision < 0 or revision % 1 ~= 0 then revision = 0 end
        updates.config.details_revision = revision + (same_visibility_config(current, updates.config) and 0 or 1)
        local result, err = update_session_meta(session_id, updates, dbtx)
        if result then result.details_revision = updates.config.details_revision end
        return result, err
    end)
end

-- Delete a session and all its relationships
function session_repo.delete(session_id)
    if not session_id or session_id == "" then
        return nil, "Session ID is required"
    end

    local result, err = tx.run(function(dbtx)
        -- Lock order: the staging guard, then the session row, then the
        -- rows that belong to the session. Every other path that locks a
        -- session takes the session row before it touches an artifact (a form
        -- answer, a form creation) and a receipt takes the guard before the
        -- session row, so no pair of transactions can wait on each other.
        -- Deleting the artifacts first made a delete that raced a form answer
        -- for the same form a deadlock on PostgreSQL.

        -- Serialize deletion against stage creation/cancellation and release private bytes atomically.
        local _, stage_lock_err = dbtx:execute('UPDATE context_stage_guard SET serial = serial WHERE id = 1')
        if stage_lock_err then return nil, 'CONTEXT_STAGING_UNAVAILABLE' end

        local _, session_lock_err = sql.builder.update("sessions")
            :set("last_message_date", sql.builder.expr("last_message_date"))
            :where("session_id = ?", session_id)
            :run_with(dbtx):exec()
        if session_lock_err then return nil, "Failed to lock session: " .. tostring(session_lock_err) end

        -- Delete artifacts
        local artifacts_delete_query = sql.builder.delete("artifacts")
            :where("session_id = ?", session_id)

        local _, artifacts_err = artifacts_delete_query:run_with(dbtx):exec()
        if artifacts_err then
            return nil, "Failed to delete session artifacts: " .. artifacts_err
        end

        local _, stage_delete_err = sql.builder.delete('context_stages'):where('session_id = ?', session_id)
            :run_with(dbtx):exec()
        if stage_delete_err then return nil, 'CONTEXT_STAGING_UNAVAILABLE' end

        -- Delete session contexts
        local contexts_delete_query = sql.builder.delete("session_contexts")
            :where("session_id = ?", session_id)

        local _, contexts_err = contexts_delete_query:run_with(dbtx):exec()
        if contexts_err then
            return nil, "Failed to delete session contexts: " .. contexts_err
        end

        -- Delete the tool approval store: requests, batch fences, grants and
        -- command receipts. Grants end with the session.
        for _, approval_table in ipairs({
            "session_tool_approvals", "session_tool_approval_batches",
            "session_tool_approval_grants", "session_command_receipts",
        }) do
            local _, approval_err = sql.builder.delete(approval_table)
                :where("session_id = ?", session_id)
                :run_with(dbtx):exec()
            if approval_err then
                return nil, "Failed to delete " .. approval_table .. ": " .. approval_err
            end
        end

        -- Delete messages
        local msg_delete_query = sql.builder.delete("messages")
            :where("session_id = ?", session_id)

        local _, msg_err = msg_delete_query:run_with(dbtx):exec()
        if msg_err then
            return nil, "Failed to delete session messages: " .. msg_err
        end

        -- Delete the session
        local session_delete_query = sql.builder.delete("sessions")
            :where("session_id = ?", session_id)

        local session_result, session_err = session_delete_query:run_with(dbtx):exec()
        if session_err then
            return nil, "Failed to delete session: " .. session_err
        end

        if session_result.rows_affected == 0 then
            return nil, "Session not found"
        end

        return { deleted = true }
    end)

    if err then return nil, err end
    return result
end

return session_repo

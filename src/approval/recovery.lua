local consts = require("consts")
local approval_repo = require("approval_repo")
local message_repo = require("message_repo")
local form_recovery = require("form_recovery")
local events = require("approval_events")
local approval_projection = require("approval_projection")
local tool_meta = require("tool_meta")
local approval_meta = require("approval_meta")
local private_tools = require("private_tools")
local logger = require("logger"):named("session.approval.recovery")

-- Recovery of the calls an interrupted turn left pending, for every entry
-- point: session start, bus failure and process exit (command_bus:fail), the
-- plugin's failure paths, an enforced Stop and the stale-running scan. Two
-- phases, in this order:
--
-- 1. reconcile: in one transaction with the session row locked, every open
--    batch and every batch with a call row still pending is closed as
--    `exit` (approval_repo.close_batch): pending requests become
--    `interrupted`, calls that did not run get a not-run disposition, the
--    controls of an open batch and of a batch released before the
--    interruption become `cancelled`, released dispositions stay. The
--    session activity is cleared. Each record the closure changed gets its
--    row projection (metadata.approval) rewritten in the same transaction,
--    also on a call row that is already terminal (its status and result
--    stay), so REST history never keeps a pending card. Only for a
--    protected session; an unprotected one only settles legacy private
--    requests. With an upstream to the clients (the recovering process has
--    one), the changed records and the cleared activity are published after
--    the commit; otherwise clients read them through REST.
-- 2. recover_pending settles the pending call rows. form_recovery is asked
--    first. A row of a batch (metadata.batch_id) is written here, in a
--    locked transaction and only while it is still pending, so it never
--    gets a second terminal result: a call of a closed batch that a person
--    did not approve gets the model's not-run result (events.model_result);
--    an approved call, and every call of a released batch, keep "outcome
--    unknown" (message_repo.INTERRUPTED_RESULT), because it may have run.
--
-- message_handlers.recover_behavior_controls runs after both phases and does
-- not replay the controls of a batch whose `controls` is `cancelled`.
local recovery = {}
recovery._logger = nil :: any

local function private_record(record: any, dbtx: any?): (boolean?, any, any)
    local row, err = message_repo.find(record.tool_message_id, { tx = dbtx })
    if err then return nil, err, nil end
    local meta = row and row.metadata or {}
    if record.row_type == consts.MSG_TYPE.DELEGATION then return false, nil, row end
    local is_private = tool_meta.private(record.row_type, record.registry_id, meta)
        or tool_meta.private(row and row.type, nil)
    return is_private, nil, row
end

-- Pending legacy private requests need no public decision. A dispatched
-- disposition is preserved because execution may already have happened.
local function recover_private(dbtx: any, session_id: string): (number?, any, boolean?)
    local pending, err = approval_repo.list_pending(dbtx, session_id)
    if not pending then return nil, err end
    local settled = 0
    local changed = false
    for _, record in ipairs(pending) do
        local is_private, read_err, row = private_record(record, dbtx)
        if read_err then return nil, read_err end
        if is_private then
            changed = true
            local decided, decide_err = approval_repo.decide(dbtx, session_id, record.approval_id, record.revision,
                { state = approval_repo.STATE.INTERRUPTED, decided_via = "system" })
            if not decided then return nil, decide_err end
            if decided.disposition == nil then
                decided, decide_err = approval_repo.set_disposition(dbtx, session_id, decided.approval_id,
                    approval_repo.DISPOSITION.NOT_RUN, "interrupted", decided.revision)
                if not decided then return nil, decide_err end
            end
            local metadata = events.not_run_settlement(events.REASON.INTERRUPTED)
            if decided.disposition == approval_repo.DISPOSITION.DISPATCHED then
                metadata = { status = consts.FUNC_STATUS.ERROR, outcome = "unknown", result = message_repo.INTERRUPTED_RESULT }
            end
            metadata.approval = approval_repo.projection(decided)
            if row then
                local updated, row_err = message_repo.update_metadata(record.tool_message_id, metadata, session_id,
                    { tx = dbtx, if_pending = true })
                if row_err then return nil, row_err end
                if updated and updated.updated then settled = settled + 1 end
            end
            local stored, stored_err = approval_repo.read_activation(dbtx, session_id)
            if stored_err then return nil, stored_err end
            local entry = tool_meta.entry(record.registry_id)
            if not approval_meta.read(entry and entry.meta).tool_asks_user then private_tools.log("recovery", private_tools.REQUIRED,
                { session_id = session_id, config = { agent_id = row and row.metadata and row.metadata.agent_id } },
                record.registry_id, record.call_id,
                { require = stored and stored.require, enforcement = consts.tool_approval_enforcement() }) end
        end
    end
    return settled, nil, changed
end

local function session_gone(err: any): boolean
    return errors.is(err, errors.NOT_FOUND) and approval_repo.conflict_code(err) == "session"
end

-- Writes `metadata` to the call row `message_id` in a transaction with the
-- session row locked, only while the row is still pending. `metadata` may be
-- a function of the transaction that returns the metadata (or nil and an
-- error). opts.correction: the caller settled this row itself and corrects
-- it, so the pending check is skipped. Returns true when it wrote, false
-- when the row was no longer pending or the session is gone, or nil and an
-- error.
function recovery.write_call(session_id: string, message_id: string, metadata: any, opts: any?): (boolean?, string?)
    local if_pending = not (type(opts) == "table" and opts.correction == true)
    local result, err = approval_repo.transact(session_id, function(dbtx)
        local value, build_err = metadata, nil
        if type(metadata) == "function" then value, build_err = metadata(dbtx) end
        if build_err ~= nil then return nil, build_err end
        return message_repo.update_metadata(message_id, value, session_id, { tx = dbtx, if_pending = if_pending })
    end)
    if result == nil then
        if session_gone(err) then return false, nil end
        return nil, tostring(err)
    end
    return result.updated == true, nil
end

-- Closes the batch `batch_id` with `reason` in `dbtx`
-- (approval_repo.close_batch) and rewrites the row projection of every
-- record the closure changed, so it commits with the closure. A deleted call
-- row is skipped. Recovery, a stop denial and the decision fence close
-- batches this way. Returns the changed records, which the caller publishes
-- after the commit (recovery.publish), or nil and an error.
function recovery.close_batch(dbtx: any, session_id: string, batch_id: string, reason: string): ({any}?, any)
    local before, before_err = approval_repo.list_by_batch(dbtx, session_id, batch_id)
    if not before then return nil, before_err end
    local closed, close_err = approval_repo.close_batch(dbtx, batch_id, reason)
    if not closed then
        if errors.is(close_err, errors.NOT_FOUND) then return {}, nil end
        return nil, close_err
    end
    local after, after_err = approval_repo.list_by_batch(dbtx, session_id, batch_id)
    if not after then return nil, after_err end
    local revisions = {}
    for _, record in ipairs(before) do revisions[record.approval_id] = record.revision end
    local changed = {}
    for _, record in ipairs(after) do
        if record.revision ~= revisions[record.approval_id] then
            local _, row_err = message_repo.update_metadata(record.tool_message_id,
                { approval = approval_repo.projection(record) }, session_id, { tx = dbtx })
            -- A deleted row reads as "Failed to get message: Message not found".
            if row_err and not tostring(row_err):find("Message not found", 1, true) then return nil, row_err end
            changed[#changed + 1] = record
        end
    end
    return changed, nil
end

-- Supersedes the requests of the batch `batch_id` that still wait for a
-- decision (approval_repo.supersede_pending) and rewrites their row
-- projections in `dbtx`. A pending steering message does this in the
-- decision command and in the gate's release. Returns the changed records,
-- which the caller publishes after the commit, or nil and an error.
function recovery.supersede_pending(dbtx: any, session_id: string, batch_id: string): ({any}?, any)
    local changed, supersede_err = approval_repo.supersede_pending(dbtx, session_id, batch_id)
    if not changed then return nil, supersede_err end
    for _, record in ipairs(changed) do
        local _, row_err = message_repo.update_metadata(record.tool_message_id,
            { approval = approval_repo.projection(record) }, session_id, { tx = dbtx })
        if row_err and not tostring(row_err):find("Message not found", 1, true) then return nil, row_err end
    end
    return changed, nil
end

-- Clears the session activity in `dbtx` when it is set. Returns the cleared
-- activity row (nil when nothing was set), or nil and an error.
local function clear_activity(dbtx: any, session_id: string): (any, any)
    local current, read_err = approval_repo.read_activity(dbtx, session_id)
    if not current then return nil, read_err end
    if current.activity == nil then return nil, nil end
    return approval_repo.write_activity(dbtx, session_id, nil)
end

-- Publishes, after the commit, the tool_approval event of every changed
-- record (a public call a grant allowed has none, as in the gate) and the
-- cleared activity (if any), when `upstream` reaches the clients.
function recovery.publish(upstream: any, records: {any}, activity: any)
    if type(upstream) ~= "table" then return end
    upstream.approval_recovery_pending = upstream.approval_recovery_pending or {}
    upstream.approval_recovery_published = upstream.approval_recovery_published or {}
    local pending, published = upstream.approval_recovery_pending, upstream.approval_recovery_published
    for _, record in ipairs(records) do
        local previous = pending[record.approval_id]
        if not previous or record.revision > previous.revision then pending[record.approval_id] = record end
    end
    local server_now = approval_repo.now()
    for id, record in pairs(pending) do
        local public_grant = record.decided_via == "grant" and record.row_type == consts.MSG_TYPE.FUNCTION
        local is_private, read_err = private_record(record)
        if read_err then
            (recovery._logger or logger):warn("tool approval row could not be read", { approval_id = id,
                session_id = record.session_id, reason = "read_failed" })
        elseif public_grant or is_private or (published[id] and published[id] >= record.revision) then
            pending[id] = nil
        else
            local sent = events.publish_record(upstream, record, approval_projection.function_name(record), server_now)
            if sent then
                published[id], pending[id] = record.revision, nil
            else
                (recovery._logger or logger):warn("tool approval record was not delivered", { approval_id = id,
                    session_id = record.session_id, reason = "send_failed" })
            end
        end
    end
    events.publish_activity(upstream, activity)
end

-- The live path of a tool round that fails before its calls are settled
-- (process_tools fail_remaining): the batch closes as `exit`
-- (approval_repo.close_batch) in one transaction. An open batch closes with
-- its row projections and the activity cleared; a released batch keeps its
-- dispositions and gets controls `cancelled`, so recovery never replays the
-- behavior controls of a round that failed after its release; a closed batch
-- keeps its state. The changes are published to `upstream`. Returns true, or
-- nil and an error.
function recovery.close_failed_batch(session_id: string, batch_id: string, upstream: any): (boolean?, string?)
    local outcome, err = approval_repo.transact(session_id, function(dbtx)
        local changed, close_err = recovery.close_batch(dbtx, session_id, batch_id, "exit")
        if not changed then return nil, close_err end
        local activity, clear_err = clear_activity(dbtx, session_id)
        if clear_err ~= nil then return nil, clear_err end
        return { records = changed, activity = activity }
    end)
    if not outcome then
        if errors.is(err, errors.NOT_FOUND) then return true, nil end
        return nil, tostring(err)
    end
    recovery.publish(upstream, outcome.records, outcome.activity)
    return true, nil
end

-- Phase 1. Returns true, or nil and an error. A deleted session has nothing
-- to reconcile. `upstream` (optional) reaches the user's clients.
function recovery.reconcile(session_id: string, protected: boolean?, upstream: any?): (boolean?, string?, number?)
    local outcome, err = approval_repo.transact(session_id, function(dbtx)
        local repaired, repair_err, changed_private = recover_private(dbtx, session_id)
        if not repaired then return nil, repair_err end
        if not protected then
            if not changed_private then return { records = {}, settled_private = 0 }, nil end
            local pending, pending_err = approval_repo.list_pending(dbtx, session_id)
            if not pending then return nil, pending_err end
            local ids = {}
            for _, record in ipairs(pending) do ids[#ids + 1] = record.approval_id end
            local activity, activity_err = approval_repo.write_activity(dbtx, session_id,
                #ids > 0 and { kind = "awaiting_tool_approval", approval_ids = ids } or nil)
            if activity_err then return nil, activity_err end
            return { records = {}, activity = activity, settled_private = repaired }, nil
        end
        local ids, seen = {}, {}
        local function add(batch_id: any)
            if type(batch_id) == "string" and batch_id ~= "" and not seen[batch_id] then
                seen[batch_id] = true
                ids[#ids + 1] = batch_id
            end
        end
        local open, open_err = approval_repo.list_batches(dbtx, session_id, { approval_repo.BATCH_STATE.OPEN })
        if not open then return nil, open_err end
        for _, batch in ipairs(open) do add(batch.batch_id) end
        local rows, rows_err = message_repo.list_pending_calls(dbtx, session_id)
        if not rows then return nil, rows_err end
        for _, row in ipairs(rows) do add(row.metadata.batch_id) end
        local changed = {}
        for _, batch_id in ipairs(ids) do
            local records, close_err = recovery.close_batch(dbtx, session_id, batch_id, "exit")
            if not records then return nil, close_err end
            for _, record in ipairs(records) do changed[#changed + 1] = record end
        end
        local activity, clear_err = clear_activity(dbtx, session_id)
        if clear_err ~= nil then return nil, clear_err end
        return { records = changed, activity = activity, settled_private = repaired }
    end)
    if err ~= nil and not session_gone(err) then return nil, tostring(err) end
    if outcome then recovery.publish(upstream, outcome.records, outcome.activity) end
    return true, nil, outcome and outcome.settled_private or 0
end

-- The metadata that settles `row`, a pending call row of a batch, after
-- phase 1, read in `dbtx`.
local function batch_settlement(dbtx: any, session_id: string, row: any): (any, string?)
    local batch, batch_err = approval_repo.get_batch(dbtx, row.metadata.batch_id)
    if not batch and not errors.is(batch_err, errors.NOT_FOUND) then return nil, tostring(batch_err) end
    local record = nil
    if batch then
        local records, list_err = approval_repo.list_by_batch(dbtx, session_id, batch.batch_id)
        if not records then return nil, tostring(list_err) end
        for _, candidate in ipairs(records) do
            if candidate.tool_message_id == row.message_id then record = candidate end
        end
    end
    local metadata: any
    if batch and batch.state == approval_repo.BATCH_STATE.CLOSED
        and not (record and record.state == approval_repo.STATE.APPROVED) then
        -- The batch was never released: the call did not run.
        local reason, feedback = events.closed_reason(batch.close_reason, record)
        local close = events.CLOSE[batch.close_reason]
        metadata = events.not_run_settlement(reason, feedback, close and close.cancelled == true)
    else
        metadata = { status = consts.FUNC_STATUS.ERROR, result = message_repo.INTERRUPTED_RESULT, outcome = "unknown" }
    end
    if record then metadata.approval = approval_repo.projection(record) end
    return metadata, nil
end

-- Phase 2: the settle function recover_pending asks about each pending call
-- row of `session_id` (see message_repo.recover_pending, which takes the
-- third return value `written`).
local function settle_for(session_id: string): any
    return function(row: any): (any, string?, boolean?)
        local update, form_err = form_recovery.settle_call(row)
        if form_err then return nil, form_err, nil end
        if type(row.metadata) ~= "table" or type(row.metadata.batch_id) ~= "string" then return update, nil, nil end
        local _, write_err = recovery.write_call(session_id, row.message_id, function(dbtx)
            if update ~= nil then return update, nil end
            return batch_settlement(dbtx, session_id, row)
        end)
        if write_err then return nil, write_err, nil end
        return nil, nil, true
    end
end

-- Both phases for the session's rows after `anchor_id` (every row when nil).
-- `protected`: the session has a stored tool approval activation
-- (config.tool_approval). `upstream` (optional): the recovering process's
-- upstream to the user's clients, for the live updates of phase 1. Returns
-- how many calls it settled, or nil and an error; recovery then runs again
-- later.
function recovery.recover_calls(session_id: string, anchor_id: string?, protected: boolean?,
                                upstream: any?): (number?, string?)
    local reconciled, reconcile_err, settled_private = recovery.reconcile(session_id, protected, upstream)
    if not reconciled then return nil, reconcile_err end
    local count, err = message_repo.recover_pending(session_id, anchor_id, settle_for(session_id))
    if err then return nil, err end
    return count + (settled_private or 0), nil
end

-- Whether the batch `batch_id` has its controls cancelled (a fenced batch, or
-- one interrupted after its release). false for an unknown batch. Returns
-- the answer, or nil and an error.
function recovery.controls_cancelled(batch_id: string): (boolean?, string?)
    local batch, err = approval_repo.get_batch(nil, batch_id)
    if not batch then
        if errors.is(err, errors.NOT_FOUND) then return false, nil end
        return nil, tostring(err)
    end
    return batch.controls == approval_repo.CONTROLS.CANCELLED, nil
end

return recovery

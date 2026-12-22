local json = require("json")
local uuid = require("uuid")
local consts = require("consts")
local approval_repo = require("approval_repo")
local message_repo = require("message_repo")
local fingerprint = require("fingerprint")
local policy = require("policy")
local tool_meta = require("tool_meta")
local details_policy = require("details_policy")
local activation = require("activation")
local approval_gate = require("approval_gate")
local events = require("approval_events")
local approval_projection = require("approval_projection")
local approval_recovery = require("approval_recovery")
local wake = require("wake")
local logger = require("logger"):named("session.approval.commands")
local limited_log = require("limited_log")

-- The tool approval commands of the session inbox: a decision
-- (`tool_approval`) and a grant revocation (`tool_approval_grant_revoke`).
-- Wire contract: docs/tool-approval-protocol.md sections 5 to 7.
--
-- They are handled here, in the inbox, and never queued on the command bus,
-- where the approval gate waits. Validation order: body size, the sender
-- (the parent plugin process, with the session owner stamped as
-- sender_user_id by the plugin), then in one transaction with the session
-- row locked: the stored owner, the receipt for request_id, the request or
-- grant, its state, the deadline, the decision fields, the digest and the
-- revision, the batch fence and the current policy, and the writes with the
-- receipt. Only after the commit are the events published, the reply sent
-- and the waiting gate woken.
local commands = {}

-- The cap on the client fields of a command (body_of), encoded as JSON. A
-- maximal valid body fits: a reason of MAX_REASON_CHARS characters that the
-- encoder escapes to six bytes each (`\u0001`, or `<` when it escapes HTML;
-- 12,000 bytes) plus the other client fields. Transport fields do not count.
commands.MAX_BODY_BYTES = 16384
commands.MAX_REASON_CHARS = 2000

commands.CODE = {
    NOT_FOUND = "approval_not_found",
    NOT_PENDING = "approval_not_pending",
    STALE = "approval_stale",
    EXPIRED = "approval_expired",
    INVALID = "invalid_decision",
    GRANT_NOT_FOUND = "grant_not_found",
    REQUEST_CONFLICT = "request_conflict",
    FORBIDDEN = "forbidden",
}
local CODE = commands.CODE

commands.MESSAGE = {
    [CODE.NOT_FOUND] = "No such approval request in this session.",
    [CODE.NOT_PENDING] = "This approval was already decided.",
    [CODE.STALE] = "The approval request changed. Review it again.",
    [CODE.EXPIRED] = "The approval request expired.",
    [CODE.INVALID] = "The decision is not valid for this request.",
    [CODE.GRANT_NOT_FOUND] = "No such grant in this session.",
    [CODE.REQUEST_CONFLICT] = "This request_id was used with a different command.",
    [CODE.FORBIDDEN] = "Only the session owner can send this command.",
    [consts.ERROR_CODES.STORAGE_ERROR] = "The command could not be stored. Try again.",
}

local MESSAGE = commands.MESSAGE

local DECISION = consts.COMMANDS.TOOL_APPROVAL
local REVOKE = consts.COMMANDS.TOOL_APPROVAL_GRANT_REVOKE

-- The client fields of each command. The receipt's body hash covers exactly
-- these, so the transport fields (conn_pid, request_id, sender_user_id) never
-- make a retry differ.
local FIELDS = {
    [DECISION] = { "command", "approval_id", "decision", "approve_all_scope", "then", "reason",
        "intent_digest", "expected_revision" },
    [REVOKE] = { "command", "grant_id", "expected_revision" },
}

local STATE = approval_repo.STATE
local SCOPE = policy.SCOPE

function commands.body_of(payload: any): any
    local body = {}
    for _, key in ipairs(FIELDS[payload.command]) do body[key] = payload[key] end
    return body
end

-- Characters of a UTF-8 string (bytes that do not continue a character).
local function char_count(text: string): number
    local _, count = text:gsub("[^\128-\191]", "")
    return count
end

-- Whether the decision fields fit the request's offer (step 7).
local function valid_fields(data: any, record: any): boolean
    if tool_meta.private(record.row_type, record.registry_id) then return false end
    local offered = type(record.offered) == "table" and record.offered or {}
    local decision = data.decision
    local listed = false
    for _, name in ipairs(offered.decisions or {}) do
        if name == decision then listed = true end
    end
    if not listed then return false end
    local reason, after = data.reason, data["then"]
    if decision == "deny" then
        if data.approve_all_scope ~= nil then return false end
        if after == "stop" then return reason == nil end
        if after ~= "continue" or type(reason) ~= "string" then return false end
        local count = char_count(reason)
        return count >= 1 and count <= commands.MAX_REASON_CHARS
    end
    if after ~= nil or reason ~= nil then return false end
    if decision == "approve_all" then
        if details_policy.private_scope(record.display and record.display.approve_all_scope) then
            logger:warn("stored approval disclosure was rejected", { approval_id = record.approval_id,
                session_id = record.session_id, reason = "private_or_malformed_scope" })
            return false
        end
        return type(offered.approve_all) == "table" and data.approve_all_scope == offered.approve_all.scope
    end
    return data.approve_all_scope == nil
end

local function grant_reply(grant: any, dbtx: any?): any
    return approval_projection.grant(grant, dbtx)
end

-- Receipts retain their original public values, but visibility is checked
-- against stored identities on every retry, including receipts from 0.7.x.
function commands.replay_reply(dbtx: any, session_id: string, stored: any): (any, any)
    local grants, approvals = {}, {}
    local function read_approval(id)
        if approvals[id] then return approvals[id] end
        local record, err = approval_repo.get(dbtx, id)
        if not record then return nil, err or "Receipt approval not found" end
        approvals[id] = record
        return record
    end
    local function private_record(record)
        return record.session_id ~= session_id or tool_meta.private(record.row_type, record.registry_id, record)
    end
    local function public_grant(id)
        if grants[id] ~= nil then return grants[id] end
        local grant, err = approval_repo.get_grant(dbtx, id)
        if not grant then return nil, err or "Receipt grant not found" end
        local public = grant.session_id == session_id and grant_reply(grant, dbtx) ~= nil
        if grant.source_approval_id then
            local source, source_err = read_approval(grant.source_approval_id)
            if not source then return nil, source_err end
            if private_record(source) then public = false end
        end
        grants[id] = public
        return public
    end
    local function public_approval(value)
        local record, err = read_approval(value.approval_id)
        if not record then return nil, err end
        if private_record(record) then return false end
        local out = {}
        for key, child in pairs(value) do out[key] = child end
        if value.grant_id then
            local public, grant_err = public_grant(value.grant_id)
            if public == nil then return nil, grant_err end
            if not public then out.grant_id = nil end
        end
        return out
    end
    local out = {}
    for key, value in pairs(stored) do
        if key == "approval" then
            local public, err = public_approval(value)
            if public == nil then return nil, err end
            if public then out.approval = public end
        elseif key == "approvals" then
            out.approvals = {}
            for _, item in ipairs(value) do
                local public, err = public_approval(item)
                if public == nil then return nil, err end
                if public then out.approvals[#out.approvals + 1] = public end
            end
        elseif key == "grant" then
            local public, err = public_grant(value.grant_id)
            if public == nil then return nil, err end
            if public then out.grant = value end
        else out[key] = value end
    end
    return out
end

-- The grant an Approve all of scope tool or session creates. A tool grant
-- takes the request's grant identity; a session grant's manifest is the tool
-- list the card disclosed (display.approve_all_scope.tools).
local function new_grant(owner: any, record: any, scope: string, sender: string): (any, string?)
    local grant_id, id_err = uuid.v7()
    if not grant_id then return nil, "Failed to generate a grant ID: " .. tostring(id_err) end
    local grant: any = {
        grant_id = grant_id, session_id = owner.session_id, owner_id = owner.owner_id, epoch = owner.epoch,
        scope = scope, source_approval_id = record.approval_id, created_by = sender,
    }
    if scope == SCOPE.TOOL then
        grant.registry_id = record.registry_id
        grant.fingerprint = record.fingerprint
        grant.target_agent_id = record.target_agent_id
    else
        local disclosed = type(record.display) == "table" and record.display.approve_all_scope or nil
        local manifest = {}
        for _, tool in ipairs(type(disclosed) == "table" and disclosed.tools or {}) do
            manifest[#manifest + 1] = { registry_id = tool.registry_id, fingerprint = tool.fingerprint,
                target_agent_id = tool.target_agent_id }
        end
        grant.manifest = manifest
    end
    return grant, nil
end

-- A decision on a request of `session_id` by `sender`, in the caller's
-- transaction (session row locked). One path for the chat's decision command
-- and for wippy.session.approval:decide. `opts`:
--   allow_approve_all   whether Approve all may be chosen (only the chat's command)
--   by_deliverer        the deliverer decides and closes what it delivered;
--                       the gate then does not tell it
--   require_delivered   only a request the gate handed to approval_delivery
--   policy              the session's current effective policy (for an Approve all grant)
--   grant_scope         { session_id, owner_id, epoch } of a grant (for an Approve all grant)
-- Returns { error, approval } for a refusal, { response, records, activity }
-- after the writes, or nil and an error (and the committed record of a
-- conflict).
function commands.decide_tx(dbtx: any, session_id: string, data: any, sender: string, opts: any): (any, any, any)
    opts = opts or {}
    if type(data.approval_id) ~= "string" or data.approval_id == "" then return { error = CODE.NOT_FOUND } end
    local record, read_err = approval_repo.get(dbtx, data.approval_id)
    if not record then
        if errors.is(read_err, errors.NOT_FOUND) then return { error = CODE.NOT_FOUND } end
        return nil, read_err
    end
    if record.session_id ~= session_id then return { error = CODE.NOT_FOUND } end
    if record.state ~= STATE.PENDING then return { error = CODE.NOT_PENDING, approval = record } end
    if type(record.expires_at) ~= "string"
        or approval_repo.timestamp(activation.now()) >= record.expires_at then
        return { error = CODE.EXPIRED, approval = record }
    end
    if not valid_fields(data, record) then return { error = CODE.INVALID } end
    if data.decision == "approve_all" and opts.allow_approve_all ~= true then return { error = CODE.INVALID } end
    if opts.require_delivered and not (type(record.display) == "table" and record.display.delivered == true) then
        return { error = CODE.FORBIDDEN }
    end
    if data.intent_digest ~= record.intent_digest or data.expected_revision ~= record.revision then
        return { error = CODE.STALE }
    end

    -- The batch fence. A Stop, finish or stop denial closed the batch in its
    -- own transaction; a turn fence closes it here. A stored steering message
    -- supersedes the batch's waiting requests here. Either way the decision
    -- (and any grant) is refused with the committed state, and the waiting
    -- gate settles the batch.
    local batch, batch_err = approval_repo.get_batch(dbtx, record.batch_id)
    if not batch then return nil, batch_err end
    if batch.state ~= approval_repo.BATCH_STATE.OPEN then return { error = CODE.NOT_PENDING, approval = record } end
    local fence, fence_err = approval_repo.close_reason(dbtx, session_id, batch.turn_id, nil)
    if fence_err then return nil, fence_err end
    local ended = nil
    if fence then
        local closed, close_err = approval_recovery.close_batch(dbtx, session_id, batch.batch_id, fence)
        if not closed then return nil, close_err end
        ended = closed
    else
        local steering, steering_err = message_repo.has_pending_input(dbtx, session_id)
        if steering == nil then return nil, steering_err end
        if steering then
            local superseded, supersede_err = approval_recovery.supersede_pending(dbtx, session_id,
                batch.batch_id)
            if not superseded then return nil, supersede_err end
            ended = superseded
        end
    end
    if ended then
        local current, current_err = approval_repo.get(dbtx, record.approval_id)
        if not current then return nil, current_err end
        return { error = CODE.NOT_PENDING, approval = current, closed = true, closed_records = ended }
    end

    -- The current policy must still allow a grant of the offered scope.
    local scope = data.decision == "approve_all" and record.offered.approve_all.scope or nil
    if scope == SCOPE.TOOL or scope == SCOPE.SESSION then
        local effective = opts.policy
        local entry, entry_err = tool_meta.entry(record.registry_id)
        if entry_err then return nil, entry_err end
        if type(effective) ~= "table" or effective.enforcement ~= "enforce"
            or policy.grant_suspension(effective, { scope = scope }, tool_meta.approve_all(entry)) ~= nil then
            return { error = CODE.INVALID }
        end
    end

    local now = approval_repo.now()
    local changed, grant, closed_records = {}, nil, {}
    if data.decision == "approve_all" then
        if scope == SCOPE.TOOL or scope == SCOPE.SESSION then
            local built, build_err = new_grant(opts.grant_scope, record, scope, sender)
            if not built then return nil, build_err end
            local created, create_err = approval_repo.create_grant(dbtx, built)
            if not created then return nil, create_err end
            grant = created
        end
        -- Only the offer's immutable covered list, and only its members that
        -- are still pending.
        for _, approval_id in ipairs(record.offered.approve_all.covers or {}) do
            local covered = record
            if approval_id ~= record.approval_id then
                local found, found_err = approval_repo.get(dbtx, approval_id)
                if not found and not errors.is(found_err, errors.NOT_FOUND) then return nil, found_err end
                covered = found
            end
            if covered and covered.session_id == session_id and covered.state == STATE.PENDING then
                local decided, decide_err, current = approval_repo.decide(dbtx, session_id, covered.approval_id,
                    covered.revision, { state = STATE.APPROVED, decided_via = "approve_all",
                        grant_id = grant and grant.grant_id or nil, decided_at = now, decided_by = sender })
                if not decided then return nil, decide_err, current end
                changed[#changed + 1] = decided.approval_id
            end
        end
    else
        local denial = data.decision == "deny"
        local decided, decide_err, current = approval_repo.decide(dbtx, session_id, record.approval_id,
            record.revision, {
                state = denial and STATE.DENIED or STATE.APPROVED, decided_via = "user",
                ["then"] = denial and data["then"] or nil,
                reason = denial and data["then"] == "continue" and data.reason or nil,
                decided_at = now, decided_by = sender,
                deliverer_closed = opts.by_deliverer == true,
            })
        if not decided then return nil, decide_err, current end
        changed[1] = decided.approval_id
        -- A stop denial closes the batch in the same transaction: no call of
        -- it runs. The other requests it closed get their row projection in
        -- this commit and their event from this command.
        if denial and data["then"] == "stop" then
            local closed, close_err = approval_recovery.close_batch(dbtx, session_id, batch.batch_id,
                "stop_denial")
            if not closed then return nil, close_err end
            for _, other in ipairs(closed) do
                if other.approval_id ~= decided.approval_id then closed_records[#closed_records + 1] = other end
            end
        end
    end

    -- The committed records, their row projections and the activity.
    local records, reply_records, latest_clicked = {}, {}, nil
    for _, approval_id in ipairs(changed) do
        local latest, latest_err = approval_repo.get(dbtx, approval_id)
        if not latest then return nil, latest_err end
        local _, row_err = message_repo.update_metadata(latest.tool_message_id,
            { approval = approval_repo.projection(latest) }, session_id, { tx = dbtx })
        if row_err then return nil, row_err end
        records[#records + 1] = latest
        reply_records[#reply_records + 1] = events.command_record(latest)
        if approval_id == record.approval_id then latest_clicked = latest end
    end
    local batch_records, list_err = approval_repo.list_by_batch(dbtx, session_id, batch.batch_id)
    if not batch_records then return nil, list_err end
    local activity, activity_err = approval_repo.write_activity(dbtx, session_id,
        events.awaiting_activity(batch_records))
    if not activity then return nil, activity_err end
    return {
        response = {
            approval = events.command_record(latest_clicked or record),
            approvals = reply_records,
            grant = grant_reply(grant, dbtx),
        },
        records = records,
        closed_records = closed_records,
        activity = activity,
        grant_changed = grant ~= nil,
    }
end

-- A grant revocation, in the caller's transaction. The release transaction
-- rechecks every grant under the same session lock, so a revocation that
-- commits first keeps the calls it covered from running, and one that
-- commits after a release never reverses it.
local function revoke(dbtx: any, ctx: any, data: any, sender: string): (any, any, any)
    if type(data.grant_id) ~= "string" or data.grant_id == "" then return { error = CODE.GRANT_NOT_FOUND } end
    local grant, read_err = approval_repo.get_grant(dbtx, data.grant_id)
    if not grant then
        if errors.is(read_err, errors.NOT_FOUND) then return { error = CODE.GRANT_NOT_FOUND } end
        return nil, read_err
    end
    if grant.session_id ~= ctx.session_id then return { error = CODE.GRANT_NOT_FOUND } end
    if grant.status == consts.GRANT_STATUS.REVOKED then return { error = CODE.GRANT_NOT_FOUND, grant = grant } end
    if data.expected_revision ~= grant.revision then return { error = CODE.STALE, grant = grant } end
    local revoked, revoke_err, current = approval_repo.revoke_grant(dbtx, ctx.session_id, grant.grant_id,
        grant.revision, sender)
    if not revoked then return nil, revoke_err, current end
    return { response = { grant = grant_reply(revoked, dbtx) }, grant_changed = true }
end

-- Replies with an error code and the committed records that go with it.
local function refuse(ctx: any, request_id: any, code: string, outcome: any?)
    local extra = nil
    if type(outcome) == "table" and (outcome.approval or outcome.grant) then
        extra = {
            approval = outcome.approval and not tool_meta.private(outcome.approval.row_type,
                outcome.approval.registry_id, outcome.approval) and events.command_record(outcome.approval) or nil,
            grant = grant_reply(outcome.grant),
        }
    end
    ctx.upstream:command_error(request_id, code, MESSAGE[code] or code, extra)
end

-- One command in one transaction: the stored owner, the receipt for
-- request_id, then `apply`, whose response is stored as the receipt. Every
-- decision runs through it: a chat window's (handle, handle_held) and the
-- deliverer's (wippy.session.approval:decide). `replay` answers a repeated
-- command from its stored receipt.
function commands.transact(session_id: string, sender: string, request_id: string, body_hash: string,
                           apply: any, replay: any?): (any, any, any)
    return approval_repo.transact(session_id, function(dbtx)
        local owner, owner_err = approval_repo.session_owner(dbtx, session_id)
        if owner_err then return nil, owner_err end
        if owner ~= sender then return { error = CODE.FORBIDDEN } end
        local stored, receipt_err = approval_repo.lookup_receipt(dbtx, sender, session_id, request_id, body_hash)
        if receipt_err then
            if errors.is(receipt_err, errors.CONFLICT) then return { error = CODE.REQUEST_CONFLICT } end
            return nil, receipt_err
        end
        if stored then
            if replay then return replay(dbtx, stored) end
            local reply, replay_err = commands.replay_reply(dbtx, session_id, stored)
            if not reply then return nil, replay_err end
            return { replay = reply }
        end
        local result, apply_err, apply_current = apply(dbtx)
        if not result then return nil, apply_err, apply_current end
        if result.response then
            local _, store_err = approval_repo.store_receipt(dbtx, { owner_id = sender, session_id = session_id,
                request_id = request_id, body_hash = body_hash, response = result.response })
            if store_err then return nil, store_err end
        end
        return result
    end)
end

-- Whether the client fields fit; refused otherwise.
local function body_fits(ctx: any, payload: any): boolean
    local encoded = json.encode(commands.body_of(payload))
    if type(encoded) == "string" and #encoded <= commands.MAX_BODY_BYTES then return true end
    refuse(ctx, payload.request_id, CODE.INVALID)
    return false
end

-- The digest of the client fields, or nil after the refusal was sent.
local function accepted_body(ctx: any, payload: any): string?
    local request_id = payload.request_id
    if type(request_id) ~= "string" or request_id == "" or #request_id > approval_repo.MAX_REQUEST_ID then
        refuse(ctx, request_id, CODE.INVALID)
        return nil
    end
    local body_hash = fingerprint.digest(commands.body_of(payload))
    if not body_hash then refuse(ctx, request_id, CODE.INVALID) end
    return body_hash
end

-- Refuses a command whose transaction did not commit.
local function refuse_uncommitted(ctx: any, request_id: any, err: any, current: any)
    local code = approval_repo.conflict_code(err)
    if errors.is(err, errors.NOT_FOUND) and code == "session" then
        refuse(ctx, request_id, CODE.FORBIDDEN)
    elseif errors.is(err, errors.CONFLICT) and code == approval_repo.CONFLICT.NOT_PENDING then
        refuse(ctx, request_id, CODE.NOT_PENDING, { approval = current })
    elseif errors.is(err, errors.CONFLICT) then
        refuse(ctx, request_id, CODE.STALE)
    else
        limited_log.emit(logger, "warn", "tool approval command failed", "command", "command_not_stored",
            ctx, nil, nil, nil, nil, "storage")
        refuse(ctx, request_id, consts.ERROR_CODES.STORAGE_ERROR)
    end
end

-- Decides a request of a session that another live process runs (a channel or
-- automation bridge), for the owner's chat window. The caller is the session
-- plugin: `payload.sender_user_id` is the user of its authenticated relay and
-- `ctx.upstream` answers the window. Returns true when the process that runs
-- the session is to be woken; its gate rereads the committed state and
-- publishes it. Approve all and grants need the policy of that process and
-- are refused.
function commands.handle_held(ctx: any, payload: any): boolean
    local sender, request_id = payload.sender_user_id, payload.request_id
    local body_hash = body_fits(ctx, payload) and accepted_body(ctx, payload) or nil
    if not body_hash then return false end
    local outcome, err, current = commands.transact(ctx.session_id, sender, request_id, body_hash, function(dbtx)
        return commands.decide_tx(dbtx, ctx.session_id, payload, sender, {})
    end)
    if not outcome then
        refuse_uncommitted(ctx, request_id, err, current)
        return false
    end
    if outcome.error then
        refuse(ctx, request_id, outcome.error, outcome)
        return outcome.closed == true
    end
    ctx.upstream:command_success(request_id, outcome.replay or outcome.response)
    return true
end

-- Handles a tool approval command that reached the session inbox from
-- `from`. Returns false when `payload` is not one, so the caller routes it as
-- before; true when it was handled (answered, or refused).
function commands.handle(ctx: any, from: any, payload: any): boolean
    if type(payload) ~= "table" or FIELDS[payload.command] == nil then return false end
    local request_id = payload.request_id

    -- 1. Body size, of the client fields only.
    if not body_fits(ctx, payload) then return true end
    -- 2. The sender: only the parent plugin, which stamps the user of its
    -- authenticated relay as sender_user_id, and only the session owner.
    -- Nothing in the client payload counts as identity.
    local sender = payload.sender_user_id
    if from == nil or from ~= ctx.parent_pid or type(sender) ~= "string" or sender == ""
        or sender ~= ctx.user_id then
        logger:warn("tool approval command refused: not from the session owner",
            { session_id = ctx.session_id, from = tostring(from), command = tostring(payload.command) })
        refuse(ctx, request_id, CODE.FORBIDDEN)
        return true
    end
    local body_hash = accepted_body(ctx, payload)
    if not body_hash then return true end

    local function decide(dbtx: any, _ctx: any, data: any, decider: string): (any, any, any)
        return commands.decide_tx(dbtx, ctx.session_id, data, decider, { allow_approve_all = true,
            policy = ctx.tool_approval_policy, grant_scope = approval_gate.grant_scope(ctx) })
    end
    local apply = payload.command == DECISION and decide or revoke
    -- 3. The owner, the receipt and the command itself.
    local completed, outcome, err, current = pcall(commands.transact, ctx.session_id, sender, request_id, body_hash,
        function(dbtx) return apply(dbtx, ctx, payload, sender) end)
    if not completed then
        limited_log.emit(logger, "warn", "tool approval command failed", "command", "command_not_stored",
            ctx, nil, nil, nil, nil, "storage")
        error(outcome, 0)
    end

    if not outcome then
        refuse_uncommitted(ctx, request_id, err, current)
        return true
    end
    if outcome.replay then
        ctx.upstream:command_success(request_id, outcome.replay)
        return true
    end
    if outcome.error then
        -- A fence closure was committed: its records are published before
        -- the reply, and the waiting gate settles the batch.
        if outcome.closed_records then approval_recovery.publish(ctx.upstream, outcome.closed_records, nil) end
        refuse(ctx, request_id, outcome.error, outcome)
        if outcome.closed then ctx.approval_wake:notify(wake.KIND.DECISION) end
        return true
    end

    local server_now = approval_repo.now()
    for _, record in ipairs(outcome.records or {}) do
        events.publish_record(ctx.upstream, record, approval_projection.function_name(record), server_now)
    end
    -- Every other request a stop denial closed.
    approval_recovery.publish(ctx.upstream, outcome.closed_records or {}, nil)
    events.publish_activity(ctx.upstream, outcome.activity)
    -- A grant was created or revoked: the grants chip reads the new list
    -- from the session's tool_approval field.
    if outcome.grant_changed then approval_projection.publish(ctx) end
    ctx.upstream:command_success(request_id, outcome.response)
    ctx.approval_wake:notify(payload.command == DECISION and wake.KIND.DECISION or wake.KIND.REVOKED)
    return true
end

return commands

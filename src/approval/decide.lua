local security = require("security")
local consts = require("consts")
local approval_repo = require("approval_repo")
local fingerprint = require("fingerprint")
local commands = require("approval_commands")

-- wippy.session.approval:decide: decides one pending tool approval request
-- from outside a chat window, for example from the Inbox item a bound
-- approval_delivery function created. The decider is the caller's actor; only
-- the session owner may decide. It shares the chat's decision path
-- (commands.decide_tx: receipt, pending, deadline, digest, revision, batch
-- fence), without Approve all, and only for a request the gate delivered
-- through approval_delivery (a request a chat window shows is decided there).
-- Deny stops the batch, as "Deny" does in the chat.
--
-- Input: { session_id, approval_id, decision = "approve" | "deny",
--          intent_digest, expected_revision, request_id }
-- Returns { approval } (the committed record as a command reply shows it), or
-- nil and an error whose details.code is one of commands.CODE (for example
-- approval_expired or approval_not_pending) with the chat's message.
--
-- After the commit it wakes the session process (topic
-- session_approval_changed); the waiting gate rereads the committed state, so
-- the message carries no authority.
local decide = {}

local DECISION = consts.COMMANDS.TOOL_APPROVAL
local CODE = commands.CODE

local KIND = {
    [CODE.NOT_FOUND] = errors.NOT_FOUND,
    [CODE.GRANT_NOT_FOUND] = errors.NOT_FOUND,
    [CODE.FORBIDDEN] = errors.PERMISSION_DENIED,
    [CODE.INVALID] = errors.INVALID,
    [CODE.NOT_PENDING] = errors.CONFLICT,
    [CODE.STALE] = errors.CONFLICT,
    [CODE.EXPIRED] = errors.CONFLICT,
    [CODE.REQUEST_CONFLICT] = errors.CONFLICT,
}

local function refusal(code: string): any
    return errors.new({
        message = commands.MESSAGE[code] or code,
        kind = KIND[code] or errors.INTERNAL,
        retryable = false,
        details = { code = code },
    })
end

local function non_empty(value: any): boolean
    return type(value) == "string" and value ~= ""
end

-- The pid of the running session process, or nil.
local function session_pid(session_id: string): any
    local pid, lookup_err = process.registry.lookup(consts.REGISTRY.SESSION .. session_id)
    if lookup_err or not pid then return nil end
    return pid
end

-- Wakes the session process when it runs. A session that does not run has
-- no gate waiting; its recovery settles the batch.
local function wake(session_id: string, approval_id: string)
    local pid = session_pid(session_id)
    if not pid then return end
    process.send(pid, consts.TOPICS.APPROVAL_CHANGED, { approval_id = approval_id })
end

function decide.run(input: any): (any, any)
    if type(input) ~= "table" then return nil, refusal(CODE.INVALID) end
    local actor = security.actor()
    local actor_id = actor and actor:id() or nil
    if type(actor_id) ~= "string" or actor_id == "" then return nil, refusal(CODE.FORBIDDEN) end
    local sender: string = actor_id
    local session_id, request_id = input.session_id, input.request_id
    if not non_empty(session_id) or not non_empty(input.approval_id) then return nil, refusal(CODE.NOT_FOUND) end
    if not non_empty(request_id) or #request_id > approval_repo.MAX_REQUEST_ID then
        return nil, refusal(CODE.INVALID)
    end
    if input.decision ~= "approve" and input.decision ~= "deny" then return nil, refusal(CODE.INVALID) end

    local payload = {
        command = DECISION,
        approval_id = input.approval_id,
        decision = input.decision,
        ["then"] = input.decision == "deny" and "stop" or nil,
        intent_digest = input.intent_digest,
        expected_revision = input.expected_revision,
    }
    local body_hash = fingerprint.digest(commands.body_of(payload))
    if not body_hash then return nil, refusal(CODE.INVALID) end
    -- Only a running session can run an approved call; a session that stopped
    -- settles its open requests in recovery when it opens again.
    if not session_pid(session_id) then return nil, refusal(CODE.NOT_PENDING) end

    local outcome, err = approval_repo.transact(session_id, function(dbtx)
        local owner, owner_err = approval_repo.session_owner(dbtx, session_id)
        if owner_err then return nil, owner_err end
        if owner ~= sender then return { error = CODE.FORBIDDEN } end
        local stored, receipt_err = approval_repo.lookup_receipt(dbtx, sender, session_id, request_id, body_hash)
        if receipt_err then
            if errors.is(receipt_err, errors.CONFLICT) then return { error = CODE.REQUEST_CONFLICT } end
            return nil, receipt_err
        end
        if stored then
            -- A retry after the call was kept from running is no longer an approval.
            local current, current_err = approval_repo.get(dbtx, input.approval_id)
            if not current then return nil, current_err end
            if current.disposition == approval_repo.DISPOSITION.NOT_RUN then return { error = CODE.NOT_PENDING, approval = current } end
            local reply, replay_err = commands.replay_reply(dbtx, session_id, stored)
            if not reply then return nil, replay_err end
            return { replay = reply }
        end
        local result, apply_err, apply_current = commands.decide_tx(dbtx, session_id, payload, sender,
            { allow_approve_all = false, require_delivered = true })
        if not result then return nil, apply_err, apply_current end
        if result.response then
            local _, store_err = approval_repo.store_receipt(dbtx, { owner_id = sender, session_id = session_id,
                request_id = request_id, body_hash = body_hash, response = result.response })
            if store_err then return nil, store_err end
        end
        return result
    end)
    if not outcome then
        local code = approval_repo.conflict_code(err)
        if errors.is(err, errors.NOT_FOUND) and code == "session" then return nil, refusal(CODE.NOT_FOUND) end
        if errors.is(err, errors.CONFLICT) and code == approval_repo.CONFLICT.NOT_PENDING then
            return nil, refusal(CODE.NOT_PENDING)
        end
        if errors.is(err, errors.CONFLICT) then return nil, refusal(CODE.STALE) end
        return nil, errors.new({ message = "The decision could not be stored. Try again.", kind = errors.INTERNAL,
            retryable = true, details = { code = consts.ERROR_CODES.STORAGE_ERROR, cause = tostring(err) } })
    end
    if outcome.replay then
        wake(session_id, input.approval_id)
        return { approval = outcome.replay.approval }, nil
    end
    if outcome.error then
        -- A fence closure committed here: the waiting gate settles the batch.
        if outcome.closed then wake(session_id, input.approval_id) end
        -- A request the deadline closed reads as expired, not as decided.
        local state = type(outcome.approval) == "table" and outcome.approval.state or nil
        if outcome.error == CODE.NOT_PENDING and state == approval_repo.STATE.EXPIRED then
            return nil, refusal(CODE.EXPIRED)
        end
        return nil, refusal(outcome.error)
    end
    wake(session_id, input.approval_id)
    return { approval = outcome.response.approval }, nil
end

return decide

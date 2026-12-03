local uuid = require('uuid')
local time = require('time')

local intents = {}
intents.__index = intents

function intents.new(broker, broker_pid, availability)
    return setmetatable({ broker = broker, broker_pid = broker_pid, pending = {}, by_request = {},
        activated = {}, count = 0, availability = availability, now = function() return time.now():unix() end }, intents)
end

function intents:stage(intent)
    local request_key = intent.request_id or uuid.v7()
    if type(request_key) ~= 'string' then return nil end
    local key = intent.session_id .. ':' .. request_key
    local prior = self.by_request[key] and self.pending[self.by_request[key]]
    if prior and prior.expires_at > self.now() then
        return { deferred_action_nonce = prior.nonce, browser_connection = prior.value.conn_pid }
    end
    local expired = {}
    for nonce, record in pairs(self.pending) do if record.expires_at <= self.now() then expired[#expired + 1] = nonce end end
    for _, nonce in ipairs(expired) do
        local record = self.pending[nonce]
        self.pending[nonce], self.by_request[record.key] = nil, nil
        self.count = self.count - 1
    end
    if self.count >= 128 then return nil end
    local nonce = uuid.v7()
    if not nonce then return nil end
    self.pending[nonce] = { nonce = nonce, key = key, value = intent, expires_at = self.now() + 120 }
    self.by_request[key] = nonce
    self.count = self.count + 1
    return { deferred_action_nonce = nonce, browser_connection = intent.conn_pid }
end

-- Only the plugin's queued authenticated request can rebind its staged data.
-- No active capability or pending UI action moves to the replacement process.
function intents:rebind(session_id, request_id, runtime, session_pid)
    local record = type(runtime) == 'table' and self.pending[runtime.deferred_action_nonce]
    if not record or record.expires_at <= self.now() then return false end
    local intent = record.value
    if intent.session_id ~= session_id or intent.request_id ~= request_id
        or intent.conn_pid ~= runtime.browser_connection or not session_pid then return false end
    intent.session_pid = session_pid
    return true
end

function intents:activate(sender, accepted, request)
    if type(accepted) ~= 'table' or accepted.type ~= 'user'
        or accepted.session_id ~= request.session_id or accepted.message_id ~= request.message_id
        or accepted.request_id ~= request.request_id then return nil, 'invalid_message' end
    local prior = self.activated[accepted.session_id]
    if prior and prior.message_id == accepted.message_id then return prior.runtime end
    local record = request.intent_nonce and self.pending[request.intent_nonce]
    local bound
    if record then
        self.pending[record.nonce], self.by_request[record.key] = nil, nil
        self.count = self.count - 1
        local intent = record.value
        if record.expires_at > self.now() and intent.session_pid == sender
            and intent.session_id == accepted.session_id and intent.request_id == accepted.request_id then
            local snapshot = self.availability and self.availability:snapshot(accepted.session_id, intent.conn_pid, true)
            if snapshot then
                intent.agent_actions_enabled = snapshot.groups.ui_actions.available
                intent.attention_snapshot = snapshot
            end
            bound = self.broker:bind_turn(intent)
            if bound then bound.broker_pid = self.broker_pid end
            if self.availability then
                local selected = self.availability:snapshot(accepted.session_id, intent.conn_pid, bound ~= nil)
                bound = bound or {}
                bound.attention_snapshot = selected
            end
        end
    end
    if self.availability and not bound and request.intent_nonce and request.browser_connection then
        bound = { attention_snapshot = self.availability:snapshot(accepted.session_id, request.browser_connection, false) }
    end
    if not bound or not bound.delivery_handle then self.broker:cancel_session(accepted.session_id, 'unavailable', 'Agent actions unavailable for this turn') end
    self.activated[accepted.session_id] = { message_id = accepted.message_id, runtime = bound }
    return bound
end

function intents:finish(session_id)
    self.activated[session_id] = nil
    self.broker:cancel_session(session_id, 'cancelled', 'Agent turn finished')
    return true
end

function intents:forget(session_id)
    self.activated[session_id] = nil
    local forgotten = {}
    for nonce, record in pairs(self.pending) do if record.value.session_id == session_id then forgotten[#forgotten + 1] = nonce end end
    for _, nonce in ipairs(forgotten) do
        local record = self.pending[nonce]
        self.pending[nonce], self.by_request[record.key] = nil, nil
        self.count = self.count - 1
    end
end

return intents

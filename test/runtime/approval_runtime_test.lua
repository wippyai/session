local test = require("test")
local consts = require("consts")
local session_repo = require("session_repo")
local context_repo = require("context_repo")
local message_repo = require("message_repo")
local approval_repo = require("approval_repo")
local session_service = require("session_service")
local wait_for_boot = require("wait_for_boot")
local security = require("security")
local store = require("store")
local uuid = require("uuid")
local time = require("time")
local json = require("json")
local sql = require("sql")

-- Tool approval with real Session processes (EE2-2710 AC 4, 21, 22, 24, 25
-- and 30). The unit suites in test/approval drive process_tools and the
-- inbox handlers directly; these start the Session process
-- (approval_session_worker, the real session.run with a scripted model) and,
-- where the plugin matters, the real session plugin (approval_plugin_worker),
-- with this test process as the user's relay hub. A tool records every launch
-- (approval_fixtures.tool), so "no tool ran" is read from the store, not
-- inferred from events.

local AGENT = "app.runtime:approval_agent"
local SESSION_WORKER = "app.runtime:approval_session_worker"
local PLUGIN_WORKER = "app.runtime:approval_plugin_worker"
local CONNECTION = "app.runtime:approval_connection"
local STATE = "app.runtime:approval_state"
local MARKED, PLAIN, GRANTED = "approval_marked_tool", "approval_plain_tool", "approval_granted_tool"
-- Only a hang reaches this: every wait ends on its event.
local EVENT_DEADLINE = "30s"
-- AC 21: a wait ends and tears down within 10 s.
local TEARDOWN_SECONDS = 10
local STATUS = consts.STATUS
local TYPES = consts.UPSTREAM_TYPES

local STRESS_FAST = false

local function storage(): any
    return assert(store.get(STATE))
end

-- Everything this process received, in order: { topic, data }. Exit events
-- of monitored processes are logged with topic "exit".
local log: {any} = {}
local cleanup_items: {any} = {}
-- The primary context ID of each session a test created.
local contexts: {[string]: string} = {}

local function recent(): string
    local out = {}
    for index = math.max(1, #log - 40), #log do
        local entry = log[index]
        local data = type(entry.data) == "table" and entry.data or {}
        local result = type(data.result) == "table" and data.result or {}
        out[#out + 1] = string.format("%s:%s:%s:%s", tostring(entry.topic), tostring(data.type or data.kind),
            tostring(data.call_id or data.request_id or data.point),
            tostring(data.message or data.status or data.code or result.error))
    end
    return table.concat(out, " | ")
end

local function receive_one(timer: any): any
    local inbox, events = process.inbox(), process.events()
    local selected = channel.select({ inbox:case_receive(), events:case_receive(), timer:channel():case_receive() })
    if selected.channel == timer:channel() then return nil end
    local entry
    if selected.channel == events then
        entry = { topic = "exit", data = selected.value }
    else
        entry = { topic = selected.value:topic(), data = selected.value:payload():data() }
        if STRESS_FAST and entry.topic == "session_attention_activate" then
            process.send(selected.value:from(), "session_attention_activated",
                { nonce = entry.data.nonce, request_id = entry.data.request_id })
        end
    end
    log[#log + 1] = entry
    return entry
end

-- Waits for the first logged message after index `since` (default: all)
-- that matches. Returns its data and log index.
local function await(predicate: any, description: string, since: number?, timeout: string?): (any, number)
    for index = (since or 0) + 1, #log do
        if predicate(log[index].topic, log[index].data) then return log[index].data, index end
    end
    local timer = time.timer(timeout or EVENT_DEADLINE)
    while true do
        local entry = receive_one(timer)
        if not entry then error("Deadline waiting for " .. description .. "; last: " .. recent()) end
        if predicate(entry.topic, entry.data) then
            timer:stop()
            return entry.data, #log
        end
    end
end

-- Receives for `duration` and fails when a message after `since` matches.
local function absent(predicate: any, description: string, since: number, duration: string)
    for index = since + 1, #log do
        if predicate(log[index].topic, log[index].data) then error("Unexpected " .. description) end
    end
    local timer = time.timer(duration)
    while true do
        local entry = receive_one(timer)
        if not entry then return end
        if predicate(entry.topic, entry.data) then
            timer:stop()
            error("Unexpected " .. description .. "; last: " .. recent())
        end
    end
end

local function mark(): number
    return #log
end

local function now(): number
    return time.now():unix_nano() / 1000000000
end

local function is_type(data: any, kind: string, call_id: string?): boolean
    return type(data) == "table" and data.type == kind and (call_id == nil or data.call_id == call_id)
end

local function approval_event(state: string, call_id: string, session_id: string?): any
    return function(_topic: any, data: any)
        return is_type(data, "tool_approval", call_id) and type(data.approval) == "table"
            and data.approval.state == state and (session_id == nil or data.session_id == session_id)
    end
end

local function status_of(session_id: string, status: string): any
    return function(topic: any, data: any)
        return topic == "session:" .. session_id and type(data) == "table" and data.status == status
    end
end

local function reply_to(request_id: string): any
    return function(_topic: any, data: any)
        return type(data) == "table" and data.request_id == request_id
            and (data.type == TYPES.COMMAND_RESPONSE or data.type == TYPES.ERROR)
    end
end

local function exit_of(pid: any): any
    return function(topic: any, data: any) return topic == "exit" and data.from == pid end
end

local function paused(point: string): any
    return function(topic: any, data: any) return topic == "approval:paused" and data.point == point end
end

local function count_logged(predicate: any, since: number?): number
    local n = 0
    for index = (since or 0) + 1, #log do
        if predicate(log[index].topic, log[index].data) then n = n + 1 end
    end
    return n
end

-- A user of its own, so a plugin's stale scan and registry name see only
-- this test's sessions.
local function new_user(): string
    local user_id = uuid.v7()
    local db = assert(sql.get(consts.get_db_resource()))
    local _, err = db:execute("INSERT INTO app_users (user_id) VALUES ($1)", { user_id })
    db:release()
    assert(not err, tostring(err))
    table.insert(cleanup_items, { user_id = user_id })
    return user_id
end

local DEFAULT_SCRIPT = {
    { calls = { { id = "call-a", tool = MARKED, n = 1 }, { id = "call-c", tool = PLAIN, n = 3 } } },
}

-- A protected session (the approval agent) of `owner` with its model
-- script. Returns the session ID.
local function new_session(owner: string, script: any?): string
    local session_id, context_id = uuid.v7(), uuid.v7()
    assert(context_repo.create(context_id, "primary", "{}"))
    assert(session_repo.create(session_id, owner, context_id, "Approval runtime", "test", {}, { agent_id = AGENT }))
    local state = storage()
    state:set("reply:" .. session_id, process.pid())
    state:set("script:" .. session_id, script or DEFAULT_SCRIPT)
    contexts[session_id] = context_id
    table.insert(cleanup_items, { session_id = session_id, context_id = context_id })
    return session_id
end

local function track(pid: any): any
    table.insert(cleanup_items, { pid = pid })
    return pid
end

-- The tool calls that started, by their `n` argument: each one's launch
-- snapshot { call_id, state, disposition } (approval_fixtures.tool).
local function launches(session_id: string): {[number]: any}
    local state, out = storage(), {}
    for n = 1, 9 do
        local snapshot = state:get("launch:" .. session_id .. ":" .. tostring(n))
        if snapshot then out[n] = snapshot end
    end
    return out
end

local function launch_count(session_id: string): number
    local n = 0
    for _ in pairs(launches(session_id)) do n = n + 1 end
    return n
end

local function model_calls(session_id: string): number
    local calls = storage():get("calls:" .. session_id)
    return tonumber(calls) or 0
end

-- Waits for the live result of each call, then for the idle status after the
-- last of them: the end of the turn, whatever closed or released the batch.
local function settled_then_idle(session_id: string, call_ids: {string}, since: number)
    local last = since
    for _, call_id in ipairs(call_ids) do
        local _, index = await(function(_topic: any, data: any)
            return type(data) == "table" and data.session_id == session_id and data.call_id == call_id
                and (data.type == TYPES.FUNCTION_SUCCESS or data.type == TYPES.FUNCTION_ERROR)
        end, "the result of " .. call_id, since)
        if index > last then last = index end
    end
    await(function(topic: any, data: any)
        return topic == "session:" .. session_id and type(data) == "table" and data.status == STATUS.IDLE
    end, "idle after the results", last)
end

-- Waits for model call `number` of the session, then for the idle status
-- published after it: the end of the turn that call answered.
local function turn_end(session_id: string, number: number, since: number)
    local _, index = await(function(topic: any, data: any)
        return topic == "approval:provider_call" and data.session_id == session_id and data.call_number == number
    end, "model call " .. tostring(number), since)
    await(function(topic: any, data: any)
        return topic == "session:" .. session_id and type(data) == "table" and data.status == STATUS.IDLE
    end, "idle after model call " .. tostring(number), index)
end

local function primary_context(session_id: string): any
    local context: any = assert(context_repo.get(contexts[session_id]))
    return json.decode(context.data) or {}
end

-- The tool call rows of a session by call ID (a list each, to count them).
local function call_rows(session_id: string): any
    local page: any = assert(message_repo.list_by_session(session_id))
    local rows = {}
    for _, message in ipairs(page.messages) do
        local call_id = type(message.metadata) == "table" and message.metadata.call_id or nil
        if message.type == consts.MSG_TYPE.FUNCTION and call_id then
            rows[call_id] = rows[call_id] or {}
            table.insert(rows[call_id], message)
        end
    end
    return rows
end

-- The behavior control state of the first assistant row that holds one: the
-- tool round's model step.
local function round_controls(session_id: string): string
    local page: any = assert(message_repo.list_by_session(session_id))
    for _, message in ipairs(page.messages) do
        local state = type(message.metadata) == "table" and message.metadata.behavior_control_state or nil
        if state then return tostring(state) end
    end
    return "none"
end

-- The approval records of a session by call ID.
local function records(session_id: string): any
    local db = assert(sql.get(consts.get_db_resource()))
    local rows, err = db:query("SELECT approval_id, call_id FROM session_tool_approvals WHERE session_id = $1",
        { session_id })
    db:release()
    assert(not err, tostring(err))
    local out = {}
    for _, item in ipairs(rows or {}) do out[item.call_id] = assert(approval_repo.get(nil, item.approval_id)) end
    return out
end

local function record_of(session_id: string, call_id: string): any
    return assert(records(session_id)[call_id], "no approval record for " .. call_id)
end

-- What a session's calls and the batch of `call_ids[1]` read as: per call
-- "<call>=<record state or ->/<row status>/<outcome>" (outcome
-- not_run:<reason>, unknown for "interrupted, outcome unknown", ran, or the
-- result text), then "batch=<state>:<close reason>:<controls>" and the
-- activity kind. Same form as the unit suites' recovery_summary.
local function summary(session_id: string, call_ids: {string}): string
    local rows, by_call = call_rows(session_id), records(session_id)
    local parts, batch_id = {}, nil
    for _, call_id in ipairs(call_ids) do
        local row = rows[call_id] and rows[call_id][1]
        local metadata = row and row.metadata or {}
        local result = metadata.result
        local outcome = tostring(result)
        if type(result) == "table" then
            outcome = result.executed == false and ("not_run:" .. tostring(result.reason)) or "ran"
        elseif result == message_repo.INTERRUPTED_RESULT then
            outcome = "unknown"
        end
        local record = by_call[call_id]
        batch_id = batch_id or metadata.batch_id or (record and record.batch_id)
        parts[#parts + 1] = string.format("%s=%s/%s/%s", call_id, record and record.state or "-",
            tostring(metadata.status), outcome)
    end
    if batch_id then
        local batch: any = assert(approval_repo.get_batch(nil, batch_id))
        parts[#parts + 1] = string.format("batch=%s:%s:%s", batch.state, tostring(batch.close_reason), batch.controls)
    end
    local activity: any = assert(approval_repo.read_activity(nil, session_id))
    parts[#parts + 1] = "activity=" .. tostring(type(activity.activity) == "table" and activity.activity.kind or nil)
    return table.concat(parts, " ")
end

-- Moves every message already in the inbox into the log, without waiting:
-- after an exit event (events channel) the process's last messages may still
-- sit in the inbox.
local function drain()
    local inbox = process.inbox()
    while true do
        local selected = channel.select({ inbox:case_receive(), default = true })
        if selected.default then return end
        log[#log + 1] = { topic = selected.value:topic(), data = selected.value:payload():data() }
    end
end

-- AC 30: every call has exactly one stored result and at most one live
-- terminal event, and every gated call that started had, at its launch, a
-- committed approved record with disposition dispatched (the tool's own
-- snapshot, approval_fixtures.tool). A dispatched call is never reported as
-- not run.
local function assert_one_result_each(session_id: string, calls: {any}, label: string)
    drain()
    local rows, by_call, ran = call_rows(session_id), records(session_id), launches(session_id)
    for _, call in ipairs(calls) do
        local list = rows[call.id] or {}
        test.eq(#list, 1, label .. ": one row for " .. call.id)
        local metadata = list[1] and list[1].metadata or {}
        test.is_true(metadata.status ~= nil and metadata.status ~= consts.FUNC_STATUS.PENDING,
            label .. ": " .. call.id .. " has its result")
        local terminal = {}
        for _, entry in ipairs(log) do
            local data = entry.data
            if type(data) == "table" and data.session_id == session_id
                and (is_type(data, TYPES.FUNCTION_SUCCESS, call.id) or is_type(data, TYPES.FUNCTION_ERROR, call.id)) then
                terminal[#terminal + 1] = string.format("%s %s(%s, %s, %s)", tostring(entry.topic), data.type,
                    tostring(data.outcome), tostring(data.error), tostring(json.encode(data.approval)))
            end
        end
        test.is_true(#terminal <= 1, label .. ": at most one terminal event for " .. call.id .. ": "
            .. table.concat(terminal, "; "))
        local record = by_call[call.id]
        local launched = ran[call.n]
        if launched and call.gated then
            test.eq(launched.call_id, call.id, label .. ": the launch snapshot names its call")
            test.eq(tostring(launched.state) .. ":" .. tostring(launched.disposition), "approved:dispatched",
                label .. ": " .. call.id .. " started only after its approval and its release had committed")
        end
        if record and record.disposition == "dispatched" then
            test.is_false(type(metadata.result) == "table" and metadata.result.executed == false,
                label .. ": a dispatched call is never reported as not run")
        end
    end
end

-------------------------------------------------------------------------------
-- Session handles. `direct` starts the Session process with this test as its
-- parent (the plugin's place); `via_plugin` talks to a real plugin as its
-- relay hub, for a client connection `conn`.

local function user_scope(): any
    return security.new_scope():with(assert(security.policy("wippy.security:general")) :: security.Policy)
end

local function decision_fields(record: any, decision: string, extra: any?): any
    local data: any = { command = "tool_approval", approval_id = record.approval_id, decision = decision,
        intent_digest = record.intent_digest, expected_revision = record.revision }
    for key, value in pairs(extra or {}) do data[key] = value end
    return data
end

local function direct(session_id: string, owner: string, fixture: any?, create: boolean?): any
    local handle: any = { session_id = session_id, owner = owner }
    -- The Session process runs as its owner, as the plugin starts it.
    local pid, err = process.with_context({}):with_actor(security.new_actor(owner, {})):with_scope(user_scope())
        :spawn_monitored(SESSION_WORKER, "app:processes", {
        session_id = session_id, user_id = owner, parent_pid = process.pid(), create = create == true,
        conn_pid = not (fixture and fixture.no_connection) and process.pid() or nil, user_metadata = fixture or {},
    })
    test.is_nil(err)
    handle.pid = track(pid)
    function handle:send(topic: string, payload: any)
        assert(process.send(self.pid, topic, payload))
    end
    function handle:command(data: any): string
        local request_id = "cmd-" .. uuid.v7()
        data.request_id = request_id
        data.sender_user_id = self.owner
        self:send(consts.TOPICS.COMMAND, data)
        return request_id
    end
    function handle:message(text: string): string
        local request_id = "msg-" .. uuid.v7()
        self:send(consts.TOPICS.MESSAGE, { request_id = request_id, data = { text = text } })
        return request_id
    end
    function handle:surfaces(live: number, revision: number)
        self:send(consts.TOPICS.APPROVAL_SURFACES, { session_id = self.session_id, live = live, revision = revision })
    end
    function handle:finish()
        self:send(consts.TOPICS.FINISH_AND_EXIT, {})
    end
    -- Ingress answers a command only after the start-up (recovery included).
    local ready = handle:command({ command = "context_transport_capabilities", capabilities_version = 1 })
    local is_reply, is_exit = reply_to(ready), exit_of(handle.pid)
    local answer = await(function(topic: any, data: any) return is_reply(topic, data) or is_exit(topic, data) end,
        "session readiness")
    if answer.from == handle.pid then
        error("The Session process exited at start: " .. tostring(answer.result and answer.result.error))
    end
    return handle
end

local function start_plugin(user_id: string, fixture: any?): any
    local pid = assert(process.with_context({}):with_actor(security.new_actor(user_id, {})):with_scope(user_scope())
        :spawn_monitored(PLUGIN_WORKER, "app:processes", {
            user_id = user_id, user_hub_pid = process.pid(), user_metadata = fixture or {},
        }))
    return track(pid)
end

local function new_connection(): any
    return track(assert(process.spawn_monitored(CONNECTION, "app:processes", { forward_to = process.pid() })))
end

local function via_plugin(plugin_pid: any, session_id: string, owner: string, conn: any): any
    local handle: any = { session_id = session_id, owner = owner, plugin = plugin_pid, conn = conn }
    function handle:command(data: any, conn_pid: any?): string
        local request_id = "cmd-" .. uuid.v7()
        assert(process.send(self.plugin, consts.PLUGIN_TOPICS.COMMAND, { session_id = self.session_id,
            conn_pid = conn_pid or self.conn, request_id = request_id, data = data }))
        return request_id
    end
    function handle:message(text: string): string
        local request_id = "msg-" .. uuid.v7()
        assert(process.send(self.plugin, consts.PLUGIN_TOPICS.MESSAGE, { session_id = self.session_id,
            conn_pid = self.conn, request_id = request_id, data = { text = text } }))
        return request_id
    end
    function handle:open(conn_pid: any?)
        local since = mark()
        assert(process.send(self.plugin, consts.PLUGIN_TOPICS.OPEN, { session_id = self.session_id,
            conn_pid = conn_pid or self.conn }))
        await(function(topic: any) return topic == consts.TOPICS.SESSION_OPENED end, "session opened", since)
    end
    -- tool_approval_surface from connection `conn_pid` (default the handle's).
    function handle:surface(enabled: boolean, conn_pid: any?)
        local target = conn_pid or self.conn
        local request_id = self:command({ command = consts.COMMANDS.TOOL_APPROVAL_SURFACE, enabled = enabled }, target)
        await(function(topic: any, data: any)
            return topic == "approval:conn" and data.conn == target and type(data.data) == "table"
                and data.data.request_id == request_id
        end, "surface command reply")
    end
    function handle:session_pid(): any
        local pid, err = process.registry.lookup("session." .. self.session_id)
        if not pid then error("no Session process: " .. tostring(err) .. "; last: " .. recent()) end
        return pid
    end
    return handle
end

-- Waits for the pending request of `call_id`. Returns its stored record.
local function pending(session_id: string, call_id: string, since: number?): any
    local data = await(approval_event("pending", call_id, session_id), "pending request of " .. call_id, since)
    return assert(approval_repo.get(nil, data.approval.approval_id))
end

-- Waits for the gate's wait pass after index `since` (approval_session_worker
-- reports it): a signal sent after it reaches a gate that is waiting, not
-- one still in its first read.
local function parked(session_id: string, since: number)
    await(function(topic: any, data: any)
        return topic == "approval:parked" and data.session_id == session_id
    end, "the waiting gate", since)
end

-- Sends a decision and waits for its reply. Returns the reply.
local function decide(handle: any, record: any, decision: string, extra: any?): any
    local request_id = handle:command(decision_fields(record, decision, extra))
    return await(reply_to(request_id), "reply to " .. decision)
end

local function stop(handle: any)
    local request_id = handle:command({ command = consts.COMMANDS.STOP })
    -- A committed Stop answers with a session update that names the request.
    await(function(_topic: any, data: any)
        return type(data) == "table" and data.request_id == request_id
    end, "committed Stop")
end

-- Ends a direct handle's process and waits for its exit.
local function close(handle: any)
    handle:finish()
    await(exit_of(handle.pid), "session exit")
end

local function cleanup()
    local state = storage()
    for index = #cleanup_items, 1, -1 do
        local item = cleanup_items[index]
        if item.pid then
            process.terminate(item.pid)
        elseif item.session_id then
            session_repo.delete(item.session_id)
            context_repo.delete(item.context_id)
            for _, key in ipairs({ "reply:", "script:", "calls:", "clock:", "armed:" }) do
                state:delete(key .. item.session_id)
            end
            for n = 1, 9 do state:delete("launch:" .. item.session_id .. ":" .. tostring(n)) end
        elseif item.user_id then
            local db = assert(sql.get(consts.get_db_resource()))
            db:execute("DELETE FROM app_users WHERE user_id = $1", { item.user_id })
            db:release()
        end
    end
    cleanup_items = {}
    log = {}
end

-------------------------------------------------------------------------------
-- AC 4, 21, 22: the wait of a real Session process.

local function define_wait_tests()
    describe("Tool approval wait in a real Session process", function()
        before_all(function() wait_for_boot.run() end)
        after_each(function() cleanup() end)

        it("FR-007 a real private-only step then an answer sends one response_started and no empty history row", function()
            local owner = new_user()
            local session_id = new_session(owner, {
                { calls = { { id = "private-step-call", tool = "private_step_tool", n = 1 } } },
                { content = "The answer." },
            })
            assert(session_repo.update_session_meta(session_id, { config = { agent_id = "app.runtime:private_step_agent" } }))
            local handle = direct(session_id, owner, nil, true)
            local since = mark()
            local request_id = handle:message("Answer after the private step.")
            turn_end(session_id, 2, since)
            drain()
            test.eq(model_calls(session_id), 2)
            test.eq(launch_count(session_id), 1, "the private tool really ran")
            local receipt = await(function(_, data)
                return is_type(data, TYPES.RECEIVED) and data.session_id == session_id and data.request_id == request_id
            end, "user message receipt", since)
            local starts, answer_index, start_index = 0, nil, nil
            for index = since + 1, #log do
                local data = log[index].data
                if type(data) == "table" and data.session_id == session_id then
                    if data.type == TYPES.RESPONSE_STARTED then
                        starts = starts + 1
                        start_index = index
                        test.eq(data.message_id, receipt.message_id)
                    elseif data.type == TYPES.CONTENT and data.content == "The answer." then answer_index = index end
                    test.is_false(data.call_id == "private-step-call")
                end
            end
            test.eq(starts, 1)
            test.not_nil(answer_index)
            test.is_true(start_index < answer_index)
            local raw = assert(message_repo.list_by_session(session_id))
            local marked = 0
            for _, row in ipairs(raw.messages) do
                if row.type == "assistant" and row.data == "" then
                    test.is_true(row.metadata.private_step)
                    marked = marked + 1
                end
            end
            test.eq(marked, 1, "the step stays stored for model replay")
            local history = require("session_messages")
            local old_http, old_security = history._http, history._security
            local body
            history._http = {
                -- Like a real request, an absent parameter is a nil value, not no value.
                request = function() return { query = function(_, key) if key == "session_id" then return session_id end return nil end } end,
                response = function() return {
                    set_header = function() end, set_status = function() end, set_content_type = function() end,
                    write_json = function(_, value) body = value end,
                } end,
            }
            history._security = { actor = function() return { id = function() return owner end } end }
            local ok, err = pcall(history.handler)
            history._http, history._security = old_http, old_security
            assert(ok, err)
            test.is_true(body.success)
            local answers = 0
            for _, row in ipairs(body.messages) do
                test.is_false(row.type == "assistant" and row.data == "")
                if row.type == "assistant" and row.data == "The answer." then answers = answers + 1 end
            end
            test.eq(answers, 1)
            test.is_nil((json.encode(body):find("private_step_tool", 1, true)))
            close(handle)
        end)

        it("settles malformed arguments in live events and REST and continues the model turn", function()
            local policy = require("details_policy")
            local history = require("session_messages")
            local old_app = policy._app
            policy._app = function() return "full" end
            local ok, failure = pcall(function()
                for _, level in ipairs({ "none", "summary", "full" }) do
                    local owner = new_user()
                    local raw = '{"n":BROKEN-ARGUMENTS'
                    local session_id = new_session(owner, { { calls = {
                        { id = "raw", tool = PLAIN, arguments = raw },
                        { id = "signalled", tool = PLAIN, arguments = raw, raw_arguments = raw,
                            arguments_error = "invalid JSON" },
                        -- The current caller does not enforce input_schema. Keep
                        -- this behavior until schema enforcement is authorized.
                        { id = "schema", tool = PLAIN, arguments = '{"n":"schema-invalid"}' },
                    } }, { content = "Recovered from tool error." } })
                    assert(session_repo.update_session_meta(session_id, { config = { agent_id = AGENT, call_details = { error = level } } }))
                    local handle = direct(session_id, owner, { details_full = true }, true)
                    local since = mark()
                    handle:message("Exercise argument decoding.")
                    await(function(_topic: any, data: any)
                        if type(data) == "table" and data.session_id == session_id and data.code == "agent_error" then
                            error("Session agent error: " .. tostring(data.message))
                        end
                        return is_type(data, TYPES.FUNCTION_ERROR, "raw") and data.session_id == session_id
                    end, "malformed argument settlement", since)
                    settled_then_idle(session_id, { "raw", "signalled", "schema" }, since)
                    local second = await(function(topic: any, data: any)
                        return topic == "approval:provider_call" and data.session_id == session_id and data.call_number == 2
                    end, "model continuation after malformed arguments", since)
                    test.contains(json.encode(second.messages), "Failed to parse arguments:")
                    local stored = call_rows(session_id)
                    for _, id in ipairs({ "raw", "signalled" }) do
                        test.eq(stored[id][1].metadata.outcome, "invalid_arguments")
                        test.is_nil(stored[id][1].metadata.duration_ms)
                        local live = await(function(_topic: any, data: any)
                            return is_type(data, TYPES.FUNCTION_ERROR, id) and data.session_id == session_id
                        end, "invalid arguments event", since)
                        test.eq(live.outcome, "invalid_arguments")
                        test.eq(live.details.arguments.availability, "not_captured")
                        test.eq(live.details.timing.availability, "not_captured")
                        test.eq(count_logged(function(_topic: any, data: any)
                            return is_type(data, TYPES.FUNCTION_CALL, id) and data.session_id == session_id
                        end, since), 0, "no dispatch announcement")
                        if level == "none" then test.is_nil(live.error)
                        elseif level == "summary" then test.eq(live.error, "The tool failed")
                        else test.contains(live.error, "Failed to parse arguments:") end
                    end
                    test.eq(stored.schema[1].metadata.status, "success", "schema enforcement remains a separate decision")
                    test.not_nil(storage():get("launch:" .. session_id .. ":schema-invalid"))
                    test.is_nil(storage():get("launch:" .. session_id .. ":nil"), "undecodable calls never launched")
                    local old_http, old_security = history._http, history._security
                    local body
                    history._http = {
                        request = function() return { query = function(_, key) if key == "session_id" then return session_id end; return nil end } end,
                        response = function() return {
                            set_header = function() end, set_status = function() end, set_content_type = function() end,
                            write_json = function(_, value) body = value end,
                        } end,
                    }
                    history._security = { actor = function() return { id = function() return owner end } end }
                    local read_ok, read_err = pcall(history.handler)
                    history._http, history._security = old_http, old_security
                    assert(read_ok, read_err)
                    local found = 0
                    for _, row in ipairs(body.messages) do
                        if row.metadata.call_id == "raw" or row.metadata.call_id == "signalled" then
                            found = found + 1
                            test.eq(row.metadata.status, "error")
                            test.eq(row.metadata.outcome, "invalid_arguments")
                            test.eq(row.details.arguments.availability, "not_captured")
                            test.eq(row.details.timing.availability, "not_captured")
                            if level == "full" then test.contains(row.metadata.result, "Failed to parse arguments:")
                            else test.is_true(row.metadata.result == nil or row.metadata.result == json.null) end
                        end
                    end
                    test.eq(found, 2)
                    close(handle)
                end
            end)
            policy._app = old_app
            assert(ok, failure)
        end)

        -- AC 4, and the positive control for every "no tool ran" below.
        it("runs an approved call after tool_approval pending and approved, function_call, then function_success", function()
            local owner = new_user()
            local session_id = new_session(owner)
            local handle = direct(session_id, owner, nil, true)
            handle:surfaces(1, 1)
            local since = mark()
            handle:message("Delete record 1.")
            local record = pending(session_id, "call-a", since)
            test.eq(launch_count(session_id), 0, "nothing runs while the request waits")
            local reply = decide(handle, record, "approve")
            test.is_true(reply.success)
            turn_end(session_id, 2, since)
            -- The states in order. The release publishes the approved record
            -- again with its disposition (protocol section 4: `disposition`
            -- once known), so repeats of one state count once.
            local order, dispositions = {}, {}
            local function add(item: string)
                if order[#order] ~= item then order[#order + 1] = item end
            end
            for index = since + 1, #log do
                local data = log[index].data
                if is_type(data, "tool_approval", "call-a") then
                    add("tool_approval:" .. data.approval.state)
                    dispositions[#dispositions + 1] = tostring(data.approval.disposition)
                end
                if is_type(data, TYPES.FUNCTION_CALL, "call-a") or (is_type(data, TYPES.FUNCTION_CALL)
                    and data.message_id == record.tool_message_id) then
                    order[#order + 1] = "function_call:" .. tostring(type(data.approval) == "table" and data.approval.state)
                end
                if is_type(data, TYPES.FUNCTION_SUCCESS, "call-a") then order[#order + 1] = "function_success" end
            end
            test.eq(table.concat(order, " "),
                "tool_approval:pending tool_approval:approved function_call:approved function_success")
            test.eq(dispositions[#dispositions], "dispatched", "the last approval event carries the disposition")
            local ran = launches(session_id)
            test.is_true(ran[1] ~= nil and ran[3] ~= nil, "the approved call and its peer ran")
            test.eq(tostring(ran[1].state) .. ":" .. tostring(ran[1].disposition), "approved:dispatched",
                "the approved call started after its release committed")
            test.eq(summary(session_id, { "call-a", "call-c" }),
                "call-a=approved/success/ran call-c=-/success/ran batch=released:nil:kept activity=nil")
            test.eq(round_controls(session_id), "applied")
            test.is_true(primary_context(session_id).native_behavior_applied == true,
                "the round's behavior control applies after an approved round")
            close(handle)
        end)

        it("ends the wait on a Stop that commits first within 10 s and refuses a later approval", function()
            local owner = new_user()
            local session_id = new_session(owner)
            local handle = direct(session_id, owner, nil, true)
            handle:surfaces(1, 1)
            local since = mark()
            handle:message("Delete record 1.")
            local record = pending(session_id, "call-a", since)
            parked(session_id, since)
            local started = now()
            stop(handle)
            -- The wait has ended and the turn is torn down when the stopped
            -- turn reaches idle after the call's settlement.
            local _, settled = await(function(_topic: any, data: any)
                return is_type(data, TYPES.FUNCTION_ERROR, "call-a")
            end, "the settlement of call-a", since)
            await(status_of(session_id, STATUS.IDLE), "stopped turn", settled)
            test.is_true(now() - started < TEARDOWN_SECONDS, "the wait ended and the turn is idle within 10 s")
            local late = decide(handle, record, "approve")
            test.eq(late.code, "approval_not_pending")
            test.eq(late.approval.state, "cancelled")
            test.eq(launch_count(session_id), 0)
            test.eq(summary(session_id, { "call-a", "call-c" }),
                "call-a=cancelled/cancelled/not_run:stopped call-c=-/cancelled/not_run:stopped"
                    .. " batch=closed:stop:cancelled activity=nil")
            close(handle)
        end)

        it("ends the wait on finish, supervisor cancel and deletion within 10 s, with no tool run", function()
            for _, case in ipairs({ "finish", "cancel", "delete" }) do
                local owner = new_user()
                local session_id = new_session(owner)
                local handle = direct(session_id, owner, nil, true)
                handle:surfaces(1, 1)
                local since = mark()
                handle:message("Delete record 1.")
                pending(session_id, "call-a", since)
                parked(session_id, since)
                local started = now()
                if case == "finish" then
                    handle:finish()
                elseif case == "cancel" then
                    process.cancel(handle.pid)
                else
                    assert(session_service.delete({ session_id = session_id, user_id = owner }))
                end
                local exit = await(exit_of(handle.pid), case .. " exit", since)
                test.is_true(now() - started < TEARDOWN_SECONDS, case .. ": the wait ended within 10 s")
                test.eq(launch_count(session_id), 0, case .. ": no tool ran")
                if case == "delete" then
                    -- The gate writes nothing for a deleted session
                    -- (deleted_result). The exit result is not checked: the
                    -- process exits with "Session not found" once the rows
                    -- are gone, and the plugin settles a deleted session
                    -- without recovery.
                    test.is_nil((session_repo.get(session_id)), "the session is gone")
                    test.eq(next(records(session_id)), nil, "its approval records are gone")
                else
                    test.is_nil(exit.result and exit.result.error, case .. ": a clean exit")
                    -- A process exit while waiting: every call has exactly one
                    -- terminal result after the exit recovery.
                    assert_one_result_each(session_id, { { id = "call-a", n = 1, gated = true },
                        { id = "call-c", n = 3 } }, case)
                    test.eq(summary(session_id, { "call-a", "call-c" }), case == "finish"
                        and "call-a=interrupted/error/not_run:interrupted call-c=-/error/not_run:interrupted"
                            .. " batch=closed:finish:cancelled activity=nil"
                        or "call-a=interrupted/error/not_run:interrupted call-c=-/error/not_run:interrupted"
                            .. " batch=closed:exit:cancelled activity=nil", case)
                end
            end
        end)

        it("tears down within 10 s when the session rows were deleted under the waiting process", function()
            local owner = new_user()
            local session_id = new_session(owner)
            local handle = direct(session_id, owner, nil, true)
            handle:surfaces(1, 1)
            local since = mark()
            handle:message("Delete record 1.")
            pending(session_id, "call-a", since)
            parked(session_id, since)
            -- The rows go without the deletion signal; the finish then wakes
            -- the gate, whose teardown finds nothing to write.
            assert(session_repo.delete(session_id))
            local started = now()
            handle:finish()
            await(exit_of(handle.pid), "exit after the rows were deleted", since)
            test.is_true(now() - started < TEARDOWN_SECONDS, "the process ends within 10 s")
            test.eq(launch_count(session_id), 0, "no tool ran")
            -- The gate's teardown writes nothing for a session that is gone
            -- (deleted_result); the exit then fails on the missing session
            -- row, as in the deletion case above.
        end)

        -- AC 22: the next model step sees the steering message after the
        -- results, in both orders.
        it("supersedes the waiting batch on steering, in both orders, and the next step reads the results first", function()
            for _, case in ipairs({ "steering first", "peer approved first" }) do
                local owner = new_user()
                local session_id = new_session(owner, { { calls = {
                    { id = "call-a", tool = MARKED, n = 1 }, { id = "call-b", tool = MARKED, n = 2 } } } })
                local handle = direct(session_id, owner, nil, true)
                handle:surfaces(1, 1)
                local since = mark()
                handle:message("Delete records 1 and 2.")
                pending(session_id, "call-a", since)
                local peer = pending(session_id, "call-b", since)
                parked(session_id, since)
                if case == "peer approved first" then
                    local decided = mark()
                    test.is_true(decide(handle, peer, "approve").success, case)
                    -- The decision woke the gate; call-a still waits.
                    parked(session_id, decided)
                end
                handle:message("Use record 9 instead.")
                local second = await(function(topic: any, data: any)
                    return topic == "approval:provider_call" and data.session_id == session_id and data.call_number == 2
                end, "the next model step", since)
                turn_end(session_id, 2, since)
                test.eq(launch_count(session_id), 0, case .. ": nothing of the batch ran")
                test.eq(summary(session_id, { "call-a", "call-b" }), string.format(
                    "call-a=superseded/error/not_run:superseded_by_user_message call-b=%s/error/not_run:superseded_by_user_message"
                        .. " batch=released:nil:kept activity=nil",
                    case == "peer approved first" and "approved" or "superseded"), case)
                -- Exactly one superseded result per call ID, each before the
                -- steering message.
                local results, steering_at = { ["call-a"] = {}, ["call-b"] = {} }, nil
                for index, message in ipairs(second.messages) do
                    local text = tostring(json.encode(message.content))
                    local call_id = message.function_call_id
                    if call_id ~= nil and message.function_call == nil then
                        results[call_id] = results[call_id] or {}
                        table.insert(results[call_id], index)
                        test.contains(text, "because the user sent a new message",
                            case .. ": " .. tostring(call_id) .. " gets the superseded result")
                    elseif text:find("Use record 9 instead.", 1, true) then
                        steering_at = steering_at or index
                    end
                end
                test.not_nil(steering_at, case .. ": the model gets the steering message")
                for _, call_id in ipairs({ "call-a", "call-b" }) do
                    test.eq(#results[call_id], 1, case .. ": one result for " .. call_id)
                    test.is_true(results[call_id][1] < steering_at,
                        case .. ": the result of " .. call_id .. " comes before the steering message")
                end
                close(handle)
            end
        end)
    end)
end

-------------------------------------------------------------------------------
-- AC 24: a crash while waiting, through each of the six recovery entry
-- points. The crashed state: call-a pending, call-b approved (no
-- disposition), call-c needs no approval; the assistant row holds the
-- round's pending behavior control (app:native_behavior_trait).

local CRASH_SCRIPT = { { calls = { { id = "call-a", tool = MARKED, n = 1 }, { id = "call-b", tool = MARKED, n = 2 },
    { id = "call-c", tool = PLAIN, n = 3 } } } }
local CRASH_CALLS = { "call-a", "call-b", "call-c" }
local CRASHED = "call-a=interrupted/error/not_run:interrupted call-b=approved/error/unknown"
    .. " call-c=-/error/not_run:interrupted batch=closed:exit:cancelled activity=nil"

-- Starts a turn and brings it to the crashed state. Returns the session ID.
local function crash_ready(handle: any, session_id: string, since: number)
    handle:message("Delete records 1 and 2.")
    pending(session_id, "call-a", since)
    local approved = pending(session_id, "call-b", since)
    test.is_true(decide(handle, approved, "approve").success)
    await(approval_event("approved", "call-b", session_id), "approved call-b", since)
end

-- After recovery: the stored state, then a new Session process (whose start
-- recovers the behavior controls) cancels the round's control on the
-- assistant row without applying it, and no tool ran. `at_start`: the entry
-- point is that start itself, so nothing is checked before it.
local function assert_recovered(session_id: string, owner: string, expected: string, label: string,
                                at_start: boolean?)
    if not at_start then test.eq(summary(session_id, CRASH_CALLS), expected, label) end
    local restarted = direct(session_id, owner, nil, false)
    test.eq(summary(session_id, CRASH_CALLS), expected, label .. ": after the restart")
    test.eq(round_controls(session_id), "cancelled",
        label .. ": the assistant row's behavior control is cancelled, not replayed")
    test.is_nil(primary_context(session_id).native_behavior_applied, label .. ": the control was never applied")
    test.eq(launch_count(session_id), 0, label .. ": no tool ran, also after the restart")
    close(restarted)
end

local function define_recovery_tests()
    describe("Tool approval recovery of a real Session process", function()
        before_all(function() wait_for_boot.run() end)
        after_each(function() cleanup() end)

        it("recovers at the next session start after the process was killed while waiting", function()
            local owner = new_user()
            local session_id = new_session(owner, CRASH_SCRIPT)
            local handle = direct(session_id, owner, nil, true)
            handle:surfaces(1, 1)
            local since = mark()
            crash_ready(handle, session_id, since)
            process.terminate(handle.pid)
            await(exit_of(handle.pid), "killed session", since)
            test.eq((session_repo.get(session_id) :: any).status, STATUS.RUNNING, "nothing settled the turn yet")
            test.eq(summary(session_id, CRASH_CALLS), "call-a=pending/pending/nil call-b=approved/pending/nil"
                .. " call-c=-/pending/nil batch=open:nil:kept activity=awaiting_tool_approval", "the crashed state")
            assert_recovered(session_id, owner, CRASHED, "session start", true)
        end)

        it("settles the waiting batch in the live gate at a process exit after a supervisor cancel", function()
            local owner = new_user()
            local session_id = new_session(owner, CRASH_SCRIPT)
            local handle = direct(session_id, owner, nil, true)
            handle:surfaces(1, 1)
            local since = mark()
            crash_ready(handle, session_id, since)
            process.cancel(handle.pid)
            await(exit_of(handle.pid), "cancelled session", since)
            -- The waiting gate still owns its calls at the exit and settles
            -- them itself: it knows the approved call-b never ran.
            assert_recovered(session_id, owner, "call-a=interrupted/error/not_run:interrupted"
                .. " call-b=approved/error/not_run:interrupted call-c=-/error/not_run:interrupted"
                .. " batch=closed:exit:cancelled activity=nil", "process exit")
        end)

        it("settles the calls of a failed approval check in the live round before the bus fails", function()
            local owner = new_user()
            local session_id = new_session(owner, CRASH_SCRIPT)
            local handle = direct(session_id, owner, { inject = "fail_wait" }, true)
            handle:surfaces(1, 1)
            local since = mark()
            handle:message("Delete records 1 and 2.")
            pending(session_id, "call-a", since)
            local approved = pending(session_id, "call-b", since)
            await(paused("fail_wait"), "the wait started", since)
            -- The decision wakes the gate, whose wait then fails.
            test.is_true(decide(handle, approved, "approve").success)
            local exit = await(exit_of(handle.pid), "failed session", since)
            test.not_nil(exit.result and exit.result.error, "the bus failure ends the process")
            assert_recovered(session_id, owner,
                "call-a=interrupted/error/Tool approval check failed: Injected approval wait failure"
                    .. " call-b=approved/error/Tool approval check failed: Injected approval wait failure"
                    .. " call-c=-/error/Tool approval check failed: Injected approval wait failure"
                    .. " batch=closed:exit:cancelled activity=nil", "bus failure")
        end)

        it("recovers through the command bus failure when the failed round cannot settle its own calls", function()
            -- The round's own settlement fails (worker seam), so the batch
            -- and the rows are still open when command_bus:fail runs the
            -- session's recovery hooks (reconcile_batches, settle_intents).
            local owner = new_user()
            local session_id = new_session(owner, CRASH_SCRIPT)
            local handle = direct(session_id, owner, { inject = "fail_wait", fail_live_settlement = true }, true)
            handle:surfaces(1, 1)
            local since = mark()
            handle:message("Delete records 1 and 2.")
            pending(session_id, "call-a", since)
            local approved = pending(session_id, "call-b", since)
            await(paused("fail_wait"), "the wait started", since)
            test.is_true(decide(handle, approved, "approve").success)
            local exit = await(exit_of(handle.pid), "failed session", since)
            test.not_nil(exit.result and exit.result.error, "the bus failure ends the process")
            assert_recovered(session_id, owner, CRASHED, "bus failure recovery")
        end)

        it("recovers on the plugin's failure path when the Session process dies while waiting", function()
            local owner = new_user()
            local session_id = new_session(owner, CRASH_SCRIPT)
            local plugin = start_plugin(owner)
            local handle = via_plugin(plugin, session_id, owner, new_connection())
            handle:open()
            handle:surface(true)
            local since = mark()
            crash_ready(handle, session_id, since)
            local session_pid = assert(handle:session_pid())
            process.terminate(session_pid)
            await(status_of(session_id, STATUS.FAILED), "failed status from the plugin", since)
            assert_recovered(session_id, owner, CRASHED, "plugin failure path")
        end)

        it("recovers after a Stop the plugin had to enforce on a stuck turn", function()
            local owner = new_user()
            local session_id = new_session(owner, CRASH_SCRIPT)
            local plugin = start_plugin(owner, { inject = "hang" })
            local handle = via_plugin(plugin, session_id, owner, new_connection())
            handle:open()
            handle:surface(true)
            local since = mark()
            crash_ready(handle, session_id, since)
            await(paused("hang"), "the stuck wait", since)
            local session_pid = assert(handle:session_pid())
            process.monitor(session_pid)
            stop(handle)
            -- The stuck process publishes nothing more; the next idle status
            -- is the plugin's, after it cancelled (10 s) and then
            -- terminated (10 s later) the process.
            local stopped = mark()
            await(exit_of(session_pid), "the plugin ends the stuck process", since, "40s")
            await(status_of(session_id, STATUS.IDLE), "the enforced Stop's idle status", stopped)
            -- The Stop committed before the crash closed the batch: its
            -- pending request reads cancelled (not interrupted) and the calls
            -- the Stop settled say so; the approved call without a
            -- disposition keeps "outcome unknown".
            assert_recovered(session_id, owner,
                "call-a=cancelled/cancelled/not_run:stopped call-b=approved/error/unknown"
                    .. " call-c=-/cancelled/not_run:stopped batch=closed:stop:cancelled activity=nil", "enforced Stop")
        end)

        it("recovers in the plugin's stale-running scan after the runtime lost the process", function()
            local owner = new_user()
            local session_id = new_session(owner, CRASH_SCRIPT)
            local handle = direct(session_id, owner, nil, true)
            handle:surfaces(1, 1)
            local since = mark()
            crash_ready(handle, session_id, since)
            process.terminate(handle.pid)
            await(exit_of(handle.pid), "killed session", since)
            local scan_since = mark()
            start_plugin(owner)
            await(status_of(session_id, STATUS.IDLE), "the stale scan's idle status", scan_since)
            assert_recovered(session_id, owner, CRASHED, "stale-running scan")
        end)
    end)
end

-------------------------------------------------------------------------------
-- AC 25: approval UI surfaces through the real plugin and connection
-- processes. The 120 s grace period runs through its seam
-- (approval_gate.GRACE_SECONDS, set in the Session process by the worker).

local GRACE = 2

local function unavailable_settled(session_id: string): any
    return function(_topic: any, data: any)
        return is_type(data, TYPES.FUNCTION_ERROR, "call-a") and data.session_id == session_id
    end
end

local function notices(session_id: string, since: number): number
    return count_logged(function(_topic: any, data: any)
        return type(data) == "table" and data.session_id == session_id and data.type == TYPES.ERROR
            and data.code == "tool_approval_unavailable"
    end, since)
end

local function define_surface_tests()
    describe("Tool approval UI surfaces through the session plugin", function()
        before_all(function() wait_for_boot.run() end)
        after_each(function() cleanup() end)

        it("settles at once as approval_ui_unavailable with one notice when no client ever declared a surface", function()
            local owner = new_user()
            local session_id = new_session(owner)
            local handle = via_plugin(start_plugin(owner, { grace_seconds = GRACE }), session_id, owner, new_connection())
            handle:open()
            local since = mark()
            handle:message("Delete record 1.")
            turn_end(session_id, 1, since)
            test.eq(count_logged(approval_event("pending", "call-a", session_id), since), 0, "no request waits")
            test.eq(notices(session_id, since), 1, "one notice for the turn")
            test.eq(model_calls(session_id), 1, "no further model call")
            test.eq(launch_count(session_id), 0)
            test.eq(summary(session_id, { "call-a", "call-c" }),
                "call-a=unavailable/error/not_run:approval_ui_unavailable"
                    .. " call-c=-/error/not_run:not_run_batch_stopped batch=closed:unavailable:cancelled activity=nil")
        end)

        it("waits the grace period after a withdrawal or a close, then settles the same way", function()
            for _, case in ipairs({ "withdrawal", "close" }) do
                local owner = new_user()
                local session_id = new_session(owner)
                local handle = via_plugin(start_plugin(owner, { grace_seconds = GRACE }), session_id, owner,
                    new_connection())
                handle:open()
                handle:surface(true)
                local since = mark()
                handle:message("Delete record 1.")
                pending(session_id, "call-a", since)
                local started = now()
                if case == "withdrawal" then
                    handle:surface(false)
                else
                    process.terminate(handle.conn)
                end
                await(unavailable_settled(session_id), case .. ": settlement", since)
                local waited = now() - started
                test.is_true(waited >= GRACE - 0.5, case .. ": not before the grace period, waited " .. tostring(waited))
                test.is_true(waited < GRACE + 5, case .. ": soon after the grace period, waited " .. tostring(waited))
                turn_end(session_id, 1, since)
                test.eq(notices(session_id, since), 1, case .. ": one notice")
                test.eq(model_calls(session_id), 1, case .. ": no further model call")
                test.eq(launch_count(session_id), 0, case)
                test.eq(summary(session_id, { "call-a" }),
                    "call-a=unavailable/error/not_run:approval_ui_unavailable batch=closed:grace:cancelled activity=nil",
                    case)
            end
        end)

        it("keeps the request pending when a reload declares a new connection within the grace period", function()
            local owner = new_user()
            local session_id = new_session(owner)
            local handle = via_plugin(start_plugin(owner, { grace_seconds = GRACE }), session_id, owner,
                new_connection())
            handle:open()
            handle:surface(true)
            local since = mark()
            handle:message("Delete record 1.")
            local record = pending(session_id, "call-a", since)
            parked(session_id, since)
            -- The gate waits and nothing else signals it, so its next pass is
            -- the wake-up for the live set the plugin pushes when it drops
            -- the closed connection. That pass reads 0 live surfaces, which
            -- starts the grace period; the reload comes after it.
            local dropped = mark()
            process.terminate(handle.conn)
            parked(session_id, dropped)
            await(function(topic: any, data: any)
                return topic == "approval:live" and data.session_id == session_id and data.live == 0
            end, "the gate reads no live surface", dropped)
            local reloaded = new_connection()
            handle.conn = reloaded
            handle:open(reloaded)
            handle:surface(true, reloaded)
            absent(unavailable_settled(session_id), "settlement after a reload", since,
                tostring((GRACE + 2) * 1000) .. "ms")
            test.eq(record_of(session_id, "call-a").state, "pending")
            test.is_true(decide(handle, record, "approve").success)
            turn_end(session_id, 2, since)
            test.is_true(launches(session_id)[1] ~= nil, "the approved call ran")
        end)

        it("gives a restarted Session process the plugin's live set", function()
            local owner = new_user()
            local session_id = new_session(owner, { { content = "Ready." }, DEFAULT_SCRIPT[1] })
            local plugin = start_plugin(owner, { grace_seconds = GRACE })
            local handle = via_plugin(plugin, session_id, owner, new_connection())
            -- A second open session keeps the plugin running while the first
            -- one's process is gone (a plugin with no session exits).
            via_plugin(plugin, new_session(owner, {}), owner, handle.conn):open()
            handle:open()
            handle:surface(true)
            local first = mark()
            handle:message("Hello.")
            turn_end(session_id, 1, first)
            local old_pid = assert(handle:session_pid())
            process.terminate(old_pid)
            await(status_of(session_id, STATUS.FAILED), "the plugin settled the dead process", first)
            -- The connection stays open; the restarted process gets its surface.
            handle:open()
            test.is_true(handle:session_pid() ~= old_pid, "a new Session process")
            local since = mark()
            handle:message("Delete record 1.")
            local record = pending(session_id, "call-a", since)
            absent(unavailable_settled(session_id), "settlement while the surface is live", since,
                tostring((GRACE + 2) * 1000) .. "ms")
            test.is_true(decide(handle, record, "approve").success)
            turn_end(session_id, 3, since)
            test.is_true(launches(session_id)[1] ~= nil, "the approved call ran")
        end)

        it("runs a batch covered entirely by grants with no surface", function()
            local owner = new_user()
            local session_id = new_session(owner, { { calls = { { id = "call-g1", tool = GRANTED, n = 7 } } },
                { content = "Sent." }, { calls = { { id = "call-g2", tool = GRANTED, n = 8 } } } })
            local handle = via_plugin(start_plugin(owner, { grace_seconds = GRACE }), session_id, owner,
                new_connection())
            handle:open()
            handle:surface(true)
            local since = mark()
            handle:message("Send invoice 7.")
            local record = pending(session_id, "call-g1", since)
            test.eq(record.offered.approve_all.scope, "tool")
            local reply = decide(handle, record, "approve_all", { approve_all_scope = "tool" })
            test.not_nil(reply.grant, "a tool grant")
            turn_end(session_id, 2, since)
            -- No surface from here on: the withdrawal reaches the session before
            -- the next message (same sender), and the connection closes.
            handle:surface(false)
            process.terminate(handle.conn)
            local second = mark()
            handle:message("Send invoice 8.")
            turn_end(session_id, 4, second)
            test.is_true(launches(session_id)[8] ~= nil, "the grant-covered call ran")
            test.eq(count_logged(approval_event("pending", "call-g2", session_id), second), 0, "no request")
            test.eq(notices(session_id, second), 0, "no notice")
            local audit = record_of(session_id, "call-g2")
            test.eq(audit.decided_via .. ":" .. tostring(audit.disposition), "grant:dispatched")
        end)
    end)
end

-------------------------------------------------------------------------------
-- AC 30: failure injection between the decision commit, its projection, the
-- acknowledgement, the gate's wake-up and dispatch. The Session process stops
-- once at the point (approval_session_worker `inject`), the test fires one
-- signal, then lets it go on. At the inbox points (commit, projection, ack)
-- the inbox is held, so the signal is handled after the command, in either
-- order with the gate; at wake and dispatch the command bus is held and the
-- inbox handles the signal at once.

local POINTS = { "commit", "projection", "ack", "wake", "dispatch" }
local SIGNALS = { "stop", "revoke", "steering", "finish", "cancel", "deadline" }

-- Calls that must run (true) or not (false) for a point and signal; nil:
-- only the invariant holds (either order is correct). "peer": steering
-- supersedes the call that asked, and the call that needed no approval runs.
local EXPECTED_RUNS: {[string]: {[string]: any}} = {
    wake = { stop = false, steering = "peer", finish = false, cancel = false, deadline = true, revoke = true },
    -- Stop commits after the release and before caller:execute: the real tool
    -- caller gets the closed cancellation channel and launches nothing.
    dispatch = { stop = false, steering = true, finish = true, deadline = true, revoke = true },
    commit = { deadline = true }, projection = { deadline = true }, ack = { deadline = true },
}

local function fire(handle: any, signal: string, grant: any)
    -- Stop and the revocation are answered after the held command at an inbox
    -- point, so their replies are awaited after the resume.
    if signal == "stop" then
        return handle:command({ command = consts.COMMANDS.STOP })
    elseif signal == "revoke" then
        return handle:command({ command = "tool_approval_grant_revoke", grant_id = grant.grant_id,
            expected_revision = grant.revision })
    elseif signal == "steering" then
        handle:message("Use record 9 instead.")
    elseif signal == "finish" then
        handle:finish()
    elseif signal == "cancel" then
        process.cancel(handle.pid)
    elseif signal == "deadline" then
        storage():set("clock:" .. handle.session_id, 1000)
    end
    return nil
end

local function run_injection(point: string, signal: string)
    local label = point .. "/" .. signal
    local owner = new_user()
    local revoke = signal == "revoke"
    local script = revoke and {
        { calls = { { id = "call-g1", tool = GRANTED, n = 7 } } }, { content = "Sent." },
        { calls = { { id = "call-a", tool = MARKED, n = 1 }, { id = "call-g", tool = GRANTED, n = 8 } } },
    } or DEFAULT_SCRIPT
    local session_id = new_session(owner, script)
    local handle = direct(session_id, owner, { inject = point, clock = true }, true)
    handle:surfaces(1, 1)
    local grant = nil
    if revoke then
        local first = mark()
        handle:message("Send invoice 7.")
        local record = pending(session_id, "call-g1", first)
        grant = decide(handle, record, "approve_all", { approve_all_scope = "tool" }).grant
        turn_end(session_id, 2, first)
    end
    -- The injection point is armed from here on.
    storage():set("armed:" .. session_id, true)
    local since = mark()
    handle:message("Delete record 1.")
    local record = pending(session_id, "call-a", since)
    local decision_id = handle:command(decision_fields(record, "approve"))
    local stopped = await(paused(point), label .. ": the injected pause", since)
    local function replied(request_id: string): any
        return function(_topic: any, data: any) return type(data) == "table" and data.request_id == request_id end
    end
    local signal_id = fire(handle, signal, grant)
    if point == "wake" or point == "dispatch" then
        -- The inbox is free: the signal is committed before the bus goes on.
        -- A barrier command after it (same sender, in order) proves the
        -- inbox handled it; after a cancel only the exit path answers
        -- (SESSION_FINISHING), so that answer proves the cancel was taken.
        if signal_id then await(replied(signal_id), label .. ": the signal's reply", since) end
        for attempt = 1, 20 do
            local barrier = handle:command({ command = "context_transport_capabilities", capabilities_version = 1 })
            local answer = await(replied(barrier), label .. ": the barrier", since)
            if signal ~= "cancel" or answer.code == "SESSION_FINISHING" then break end
            test.is_true(attempt < 20, label .. ": the cancel was taken")
        end
    end
    assert(process.send(stopped.pid, "approval:resume", true))
    if signal_id then await(replied(signal_id), label .. ": the signal's reply", since) end
    local calls = { { id = "call-a", n = 1, gated = true } }
    calls[2] = revoke and { id = "call-g", n = 8, gated = true } or { id = "call-c", n = 3 }
    if signal == "cancel" or signal == "finish" then
        await(exit_of(handle.pid), label .. ": exit", since)
    else
        await(reply_to(decision_id), label .. ": decision reply", since)
        settled_then_idle(session_id, { calls[1].id, calls[2].id }, since)
        close(handle)
    end
    assert_one_result_each(session_id, calls, label)
    local expected = EXPECTED_RUNS[point] and EXPECTED_RUNS[point][signal]
    local ran = launches(session_id)
    if expected == true then
        test.is_true(ran[1] ~= nil, label .. ": the approved call runs; "
            .. summary(session_id, { calls[1].id, calls[2].id }))
        if revoke and point == "wake" then
            test.is_nil(ran[8], label .. ": a grant revoked before the release allows nothing")
            test.eq(record_of(session_id, "call-g").disposition_reason, "revoked", label)
        elseif revoke then
            test.is_true(ran[8] ~= nil, label .. ": a revocation after the release does not reverse it")
        end
    elseif expected == false then
        test.eq(launch_count(session_id), 0, label .. ": no call of the batch runs")
    elseif expected == "peer" then
        test.is_nil(ran[1], label .. ": the call that asked is superseded")
        test.is_true(ran[3] ~= nil, label .. ": the call that needed no approval runs")
        test.eq(record_of(session_id, "call-a").disposition_reason, "superseded", label)
    end
end

local function define_attention_tests()
    local attention_fixtures = require("availability_test")
    local hash = require("hash")
    local funcs = require("funcs")
    local function attention_session(script, fixture)
        local owner = new_user()
        local session_id = new_session(owner, script)
        assert(session_repo.update_session_meta(session_id, { config = { agent_id = "app.runtime:attention_full_agent" } }))
        if fixture and fixture.b10_context_during_read then
            assert(session_repo.update_attention_context(session_id, true, nil, "test"))
        end
        local handle = via_plugin(start_plugin(owner, fixture), session_id, owner, new_connection())
        local since = mark()
        handle:open()
        await(status_of(session_id, STATUS.IDLE), "Attention startup idle", since)
        return handle
    end
    local function send_attention(handle, text)
        local since = mark()
        assert(process.send(handle.plugin, consts.PLUGIN_TOPICS.MESSAGE, { session_id = handle.session_id,
            conn_pid = handle.conn, request_id = uuid.v7(), data = { text = text, runtime_context = { attention = {
                host_instance_id = "host-1", agent_actions_enabled = true,
                availability = attention_fixtures.fixture("declaration_full.json"),
            } } } }))
        return since
    end
    local function provider_call(session_id, number, since)
        return await(function(topic, data)
            return topic == "approval:provider_call" and data.session_id == session_id and data.call_number == number
        end, "Attention provider call " .. number, since)
    end
    local function provider_ids(called)
        local ids = {}
        for _, tool in ipairs(called.tools or {}) do
            test.not_nil(tool.registry_id, "provider tool must retain its registry identity")
            ids[#ids + 1] = tool.registry_id
        end
        table.sort(ids)
        return ids
    end
    local function read_row(session_id)
        local rows = {}
        for _, row in ipairs(assert(message_repo.list_by_session(session_id)).messages) do
            if row.metadata and row.metadata.call_id == "b10-read" then rows[#rows + 1] = row end
        end
        test.eq(#rows, 1, "one stored read call")
        test.eq(rows[1].metadata.registry_id, "wippy.agent.tools:attention_get_tree")
        return rows[1]
    end
    local function pending_read(handle, since)
        local forwarded = await(function(topic, data)
            return topic == "approval:conn" and data.conn == handle.conn and data.topic == "session_ui_action_request"
                and data.data.request_id == "b10-read"
        end, "pending Attention read", since)
        test.eq(forwarded.data.mode, "inspect")
        test.eq(forwarded.data.session_id, handle.session_id)
        test.eq(forwarded.data.host_instance_id, "host-1")
        test.eq(forwarded.data.query.operation, "tree")
        test.eq(read_row(handle.session_id).metadata.status, "pending")
        return forwarded.data
    end
    local function answer_read(handle, action, sentinel)
        local stamp = time.now():utc():format(time.RFC3339)
        assert(process.send(handle.plugin, consts.PLUGIN_TOPICS.UI_ACTION_RESULT, {
            session_id = handle.session_id, conn_pid = handle.conn, request_id = uuid.v7(), data = {
                schema = "wippy.ui-action.v1", message_type = "result", result_id = uuid.v7(),
                in_reply_to_action_id = action.action_id, request_id = action.request_id,
                session_id = handle.session_id, host_instance_id = "host-1", completed_at = stamp,
                status = "inspected", targets = {}, inspection = {
                    request_id = "b10-query", host_instance_id = "host-1", measured_at = stamp, outcome = "ok",
                    revisions = { tree = 1, observation = 1, geometry = 1 }, omissions = {}, data = { nodes = { {
                        ref = { node_id = "b10-node", host_instance_id = "host-1", mount_id = "b10-mount", generation = 1 },
                        kind = "semantic", state = "mounted", summary = { name = sentinel },
                        path = { { kind = "host", mount_id = "b10-mount", generation = 1 } },
                    } } },
                },
            },
        }))
    end
    local function connection_reply(handle, request_id, since)
        return await(function(topic, data)
            return topic == "approval:conn" and data.conn == handle.conn and type(data.data) == "table"
                and data.data.request_id == request_id
        end, "Attention command reply", since).data
    end
    local function read_call()
        return { id = "b10-read", tool = "attention_get_tree", registry_id = "wippy.agent.tools:attention_get_tree",
            -- Providers return decoded arguments before the Attention trait guard runs.
            arguments = {} }
    end
    describe("Attention model requests through the Session plugin", function()
        before_all(function() wait_for_boot.run() end)
        after_each(function() cleanup() end)

        it("FR-023 offers the exact Attention tool ids to the provider without the read receipt", function()
            local handle = attention_session({})
            local since = send_attention(handle, "List the available tools.")
            local called = provider_call(handle.session_id, 1, since)
            local expected = {
                "wippy.agent.tools:attention_context_set", "wippy.agent.tools:attention_find_css",
                "wippy.agent.tools:attention_find_semantic", "wippy.agent.tools:attention_get_cursor",
                "wippy.agent.tools:attention_get_focus", "wippy.agent.tools:attention_get_geometry",
                "wippy.agent.tools:attention_get_node", "wippy.agent.tools:attention_get_selection",
                "wippy.agent.tools:attention_get_tree", "wippy.agent.tools:attention_hit_test",
                "wippy.agent.tools:ui_action_capture_visual", "wippy.agent.tools:ui_action_confirm",
                "wippy.agent.tools:ui_action_highlight", "wippy.agent.tools:ui_action_select",
            }
            table.sort(expected)
            test.eq(json.encode(provider_ids(called)), json.encode(expected), "scan the entire provider list")
            test.is_nil((json.encode(called.tools):find("attention_read_receipt", 1, true)))
            turn_end(handle.session_id, 1, since)
        end)

        it("E18 retains a stored Attention read in the model request after availability loss with a separate note", function()
            local handle = attention_session({ { calls = { read_call() } } }, { b10_pause_after_read = true })
            local since = send_attention(handle, "Read the interface, then continue.")
            local action = pending_read(handle, since)
            local sentinel = "B10_OBSERVATION_BEFORE_LOSS"
            answer_read(handle, action, sentinel)
            local paused_read = await(function(topic, data)
                return topic == "b10:read-stored" and data.session_id == handle.session_id
            end, "stored Attention observation", since)
            local stored = read_row(handle.session_id)
            test.eq(stored.metadata.status, "success")
            test.eq(stored.metadata.result.schema, "wippy.attention.model.v1")
            test.eq(stored.metadata.result.status, "inspected")
            test.eq(stored.metadata.result.outcome, "ok")
            local observation = json.encode(stored.metadata.result)
            test.contains(observation, sentinel)
            local off = attention_fixtures.fixture("declaration_config_off.json")
            off.revision = 2
            local request_id = handle:command({ command = "attention_availability", availability = off })
            test.is_true(connection_reply(handle, request_id, since).success)
            -- The plugin sends the update to the Session before its reply, and then
            -- forwards this command after it. The Session answers the command
            -- through the relay hub (this process), not through the connection.
            local barrier = handle:command({ command = "context_transport_capabilities", capabilities_version = 1 })
            test.is_true(await(reply_to(barrier), "Session barrier reply", since).success)
            assert(process.send(paused_read.pid, "b10:read-resume", true))
            local called = provider_call(handle.session_id, 2, since)
            test.eq(#provider_ids(called), 0)
            test.contains(json.encode(called.messages), sentinel)
            local notes = {}
            for _, message in ipairs(called.messages) do
                for _, part in ipairs(message.content or {}) do
                    if part.text and part.text:find("Attention is unavailable:", 1, true) then
                        notes[#notes + 1] = part.text
                        test.is_nil((part.text:find(sentinel, 1, true)), "the observation is separate from the note")
                    end
                end
            end
            test.eq(#notes, 1)
            test.eq(notes[1], "Attention is unavailable: reads, ui_actions, visual_capture, context_control. Continue with the conversation and the other tools. Earlier interface observations do not show the current interface. Do not claim to see the interface.")
            turn_end(handle.session_id, 2, since)
            test.eq(json.encode(read_row(handle.session_id).metadata.result), observation)
        end)

        it("FR-030 attention_context_set false preserves a pending read and later read tools without automatic context", function()
            local handle = attention_session({ { calls = { read_call() } } }, { b10_context_during_read = true })
            test.is_true(session_repo.get(handle.session_id).attention_context.enabled)
            local since = send_attention(handle, "Read once and turn off automatic context.")
            local action = pending_read(handle, since)
            local ready = await(function(topic, data)
                return topic == "b10:context-ready" and data.session_id == handle.session_id
            end, "Session-issued context control authority", since)
            test.eq(read_row(handle.session_id).metadata.status, "pending")
            local changed, err = funcs.new():with_context({ call_id = "b10-context",
                attention_context_runtime = ready.runtime }):call("wippy.agent.tools:attention_context_set", { enabled = false })
            test.is_nil(err)
            test.is_false(changed.attention_context.enabled)
            local announced = await(function(_, data)
                return type(data) == "table" and data.session_id == handle.session_id
                    and type(data.attention_context) == "table" and data.attention_context.enabled == false
            end, "automatic context setting sent to the client", since)
            test.eq(announced.attention_context.revision, changed.attention_context.revision)
            test.eq(read_row(handle.session_id).metadata.status, "pending", "disabling context did not settle the read")
            local sentinel = "B10_READ_ACCEPTED_WITH_CONTEXT_OFF"
            answer_read(handle, action, sentinel)
            local called = provider_call(handle.session_id, 2, since)
            local ids = provider_ids(called)
            for _, id in ipairs({ "attention_find_semantic", "attention_find_css", "attention_get_node", "attention_get_tree",
                "attention_get_geometry", "attention_get_cursor", "attention_get_focus", "attention_get_selection", "attention_hit_test" }) do
                local found = 0
                for _, offered in ipairs(ids) do if offered == "wippy.agent.tools:" .. id then found = found + 1 end end
                test.eq(found, 1, id .. " remains offered after context is disabled")
            end
            local result = read_row(handle.session_id).metadata.result
            test.eq(result.status, "inspected")
            test.eq(result.outcome, "ok")
            test.contains(json.encode(result), sentinel)
            test.contains(json.encode(called.messages), sentinel)
            turn_end(handle.session_id, 2, since)
            local later = send_attention(handle, "Continue with automatic context off.")
            local next_call = provider_call(handle.session_id, 3, later)
            test.is_false(session_repo.get(handle.session_id).attention_context.enabled)
            for _, message in ipairs(next_call.messages) do
                if message.role == "user" then
                    test.is_nil((json.encode(message):find('"kind":"wippy.attention"', 1, true)))
                end
            end
            turn_end(handle.session_id, 3, later)
            local users = 0
            for _, row in ipairs(assert(message_repo.list_by_session(handle.session_id)).messages) do
                if row.type == "user" then
                    users = users + 1
                    test.eq(#((row.metadata or {}).context_attachments or {}), 0, "no automatic context was added")
                end
            end
            test.eq(users, 2)
        end)

        it("M2 S7 refuses attention_context_set when the turn context control is unavailable", function()
            local owner = new_user()
            local session_id = new_session(owner, {})
            local initial = assert(session_repo.update_attention_context(session_id, true, nil, "test"))
            local handle = direct(session_id, owner, { m2_context = "refuse" })
            local since = mark()
            handle:message("Check unavailable context control.")
            local response = await(function(topic) return topic == "m2:context-refused" end,
                "the unavailable context result", since)
            test.is_nil(response.state)
            test.eq(response.error, "ATTENTION_CONTEXT_UNAVAILABLE")
            local current = assert(session_repo.get(session_id)).attention_context
            test.is_true(current.enabled)
            test.eq(current.revision, initial.revision)
        end)

        it("M2 S7 FR-029 settles context control on forced loss before commit exactly once", function()
            local owner = new_user()
            local session_id = new_session(owner, {})
            local initial = assert(session_repo.update_attention_context(session_id, true, nil, "test"))
            local handle = direct(session_id, owner, { m2_context = "loss" })
            local since = mark()
            handle:message("Hold the context write before commit.")
            local ready = await(function(topic) return topic == "m2:context-ready" end, "context authority", since)
            local reply_topic = "session_attention_context_result:" .. hash.sha256("m2-context")
            handle:send("session_attention_context_request", {
                request_id = "m2-context", reply_topic = reply_topic, capability = ready.capability,
                session_id = session_id, agent_id = ready.agent_id, enabled = false,
            })
            await(function(topic) return topic == "m2:context-precommit" end, "the context precommit pause", since)
            local loss = {}
            for _, group in ipairs({ "reads", "ui_actions", "visual_capture", "context_control" }) do
                loss[group] = { available = false, reason = "config_off" }
            end
            local loss_since = mark()
            handle:send("attention_availability", {
                session_id = session_id, conn_pid = process.pid(), revision = 2, groups = loss,
            })
            -- A missing settlement becomes a named assertion, after both pauses are released.
            local early = nil
            local timer = time.timer("1s")
            while not early do
                local entry = receive_one(timer)
                if not entry then break end
                if entry.topic == reply_topic then early = entry.data end
            end
            timer:stop()
            handle:send("m2:write-resume", true)
            local written = await(function(topic) return topic == "m2:context-write-done" end,
                "the rolled back context write", loss_since)
            handle:send("m2:turn-resume", true)
            absent(function(topic) return topic == reply_topic end, "a duplicate context result", mark(), "100ms")
            test.not_nil(early, "forced loss must settle the request while precommit is paused")
            if early then
                test.eq(early.error, "ATTENTION_CONTEXT_UNAVAILABLE")
                test.eq(early.forced_reason, "config_off")
            end
            test.eq(count_logged(function(topic) return topic == reply_topic end, loss_since), 1)
            test.is_nil(written.state)
            test.eq(written.error, "ATTENTION_CONTEXT_UNAVAILABLE")
            local current = assert(session_repo.get(session_id)).attention_context
            test.is_true(current.enabled)
            test.eq(current.revision, initial.revision)
        end)

        it("FR-006 public own UI launch loses its originating surface with approval inactive", function()
            local owner = new_user()
            local session_id = new_session(owner, { { calls = {
                { id = "own", tool = "approval_public_own_ui_tool", n = 1 },
                { id = "other", tool = PLAIN, n = 2 },
            } } })
            assert(session_repo.update_session_meta(session_id, { config = {
                agent_id = "app.runtime:own_ui_agent", active_traits = {},
            } }))
            local plugin = start_plugin(owner, { launch_guard = true })
            local handle = via_plugin(plugin, session_id, owner, new_connection())
            handle:open()
            handle:surface(true)
            handle:surface(true, new_connection())
            local since = mark()
            handle:message("Ask in your own UI and run the unrelated tool.")
            await(function(topic, data)
                return topic == "approval:launch_ready" and data.session_id == session_id
            end, "the call after its batch check", since)
            handle:surface(false)
            turn_end(session_id, 2, since)
            test.eq(launch_count(session_id), 1, "only the unrelated tool runs")
            test.is_nil(storage():get("launch:" .. session_id .. ":1"))
            test.not_nil(storage():get("launch:" .. session_id .. ":2"))
            test.eq(count_logged(function(topic) return topic == "approval:own_ui" end, since), 0)
            test.eq(count_logged(approval_event("pending", "own", session_id), since), 0)
            test.eq(#assert(approval_repo.list_pending(nil, session_id)), 0)
            test.eq(#assert(approval_repo.list_grants(nil, session_id)), 0)
            local page = assert(message_repo.list_by_session(session_id, 100))
            local settled = false
            for _, row in ipairs(page.messages) do
                if row.metadata and row.metadata.call_id == "own" then
                    test.eq(row.metadata.outcome, "unavailable")
                    settled = true
                end
            end
            test.is_true(settled, "the unavailable call was stored")
        end)

        it("S5.1 S5.2 FR-006 private tool_asks_user waits on its own UI without native cards at every level", function()
            for _, level in ipairs({ "marked", "all", "all_strict" }) do
                local owner = new_user()
                local session_id = new_session(owner, { { calls = { { id = "own", tool = "approval_own_ui_tool", n = 1 } } } })
                assert(session_repo.update_session_meta(session_id, { config = {
                    agent_id = "app.runtime:own_ui_agent", active_traits = { { id = "wippy.session.traits:tool_approval",
                        context = { require = level, approve_all = "session" } } },
                } }))
                local handle = via_plugin(start_plugin(owner), session_id, owner, new_connection())
                local opened = mark()
                handle:open()
                -- The session publishes opened before its startup idle. Wait for that
                -- idle here, so a late one cannot pass as the idle after model call 2.
                await(function(topic: any, data: any)
                    return topic == "session:" .. session_id and type(data) == "table" and data.status == STATUS.IDLE
                end, "the startup idle", opened)
                handle:surface(true)
                local since = mark()
                handle:message("Ask in your own UI.")
                local question = await(function(topic, data)
                    return topic == "approval:own_ui" and data.session_id == session_id
                end, "the tool's own question", since)
                test.eq(count_logged(approval_event("pending", "own", session_id), since), 0)
                test.eq(launch_count(session_id), 0, "the own UI still waits")
                assert(process.send(question.pid, "own_ui_answer", true))
                turn_end(session_id, 2, since)
                test.eq(launch_count(session_id), 1)
                local pending = assert(approval_repo.list_pending(nil, session_id))
                test.eq(#pending, 0)
                local grants = assert(approval_repo.list_grants(nil, session_id))
                test.eq(#grants, 0)
                cleanup()
            end
        end)

        it("S7.1 S7.2 S7.3 S7.4 S7.5 S7.9 FR-031 filters tools and persists transitions for the sending surface", function()
            local owner = new_user()
            local session_id = new_session(owner, {})
            assert(session_repo.update_session_meta(session_id, { config = { agent_id = "app.runtime:attention_agent" } }))
            local plugin = start_plugin(owner, { attention_observe = true })
            local conn = new_connection()
            local handle = via_plugin(plugin, session_id, owner, conn)
            handle:open()
            local function send(declaration, expected_tools, expected_note)
                local since, request_id = mark(), uuid.v7()
                assert(process.send(plugin, consts.PLUGIN_TOPICS.MESSAGE, { session_id = session_id, conn_pid = conn,
                    request_id = request_id, data = { text = "Continue.", runtime_context = { attention = {
                        host_instance_id = "host-1", agent_actions_enabled = true, availability = declaration,
                    } } } }))
                local called, called_at = await(function(topic, data)
                    return topic == "approval:provider_call" and data.session_id == session_id
                end, "Attention model request", since)
                local offered = await(function(topic, data)
                    return topic == "attention:offered_tools" and data.session_id == session_id
                end, "Session offered tools", since)
                test.eq(#offered.tools, expected_tools)
                local encoded = json.encode(called.messages)
                test.eq(encoded:find("Attention is unavailable:", 1, true) ~= nil, expected_note)
                -- An idle before the model call belongs to the start or to an earlier turn.
                await(status_of(session_id, STATUS.IDLE), "Attention turn idle", called_at)
                return since
            end
            local full = attention_fixtures.fixture("declaration_full.json")
            send(full, 2, false)
            test.eq(count_logged(function(_, data) return is_type(data, "attention_availability") end), 0)
            local off = attention_fixtures.fixture("command_live.json").data.availability
            send(off, 0, true)
            local announced = assert(session_repo.get(session_id)).config.attention_announced.message_id
            test.not_nil(announced)
            test.eq(message_repo.get(announced).metadata.system_action, "attention_availability")
            send(off, 0, true)
            test.eq(session_repo.get(session_id).config.attention_announced.message_id, announced)
            local hidden = attention_fixtures.fixture("declaration_chat_hidden.json"); hidden.revision = 3
            send(hidden, 1, true)
            conn = new_connection()
            send(full, 2, false)
            local before = session_repo.get(session_id).config.attention_announced.message_id
            local since = mark()
            assert(process.send(handle:session_pid(), consts.TOPICS.MESSAGE, { request_id = uuid.v7(),
                data = { type = "user", text = "Continue without a browser." } }))
            local called, called_at = await(function(topic, data) return topic == "approval:provider_call" and data.session_id == session_id end,
                "non-browser model request", since)
            local offered = await(function(topic, data)
                return topic == "attention:offered_tools" and data.session_id == session_id
            end, "non-browser Session tools", since)
            test.eq(#offered.tools, 0)
            test.contains(json.encode(called.messages), "Attention is unavailable:")
            await(status_of(session_id, STATUS.IDLE), "non-browser turn idle", called_at)
            test.eq(session_repo.get(session_id).config.attention_announced.message_id, before)
        end)
    end)
end

-------------------------------------------------------------------------------
-- The live output of a real Session process, for the connections that show the
-- session (a declared surface) and the one that sent the message.

local function text(content: string): any return { type = "chunk", content = content } end
local function thought(content: string): any return { type = "thinking", content = content, kind = "text" } end

-- The live output `conn` got for `session_id` after index `since`, in order: the
-- text of each chunk, thinking text in brackets and thinking markers by name.
-- A probe through the connection's own mailbox comes back behind every event
-- the Session sent before it.
local function live_output(conn: any, session_id: string, since: number): string
    local probe = uuid.v7()
    assert(process.send(conn, "approval:probe", { probe = probe }))
    local _, last = await(function(topic: any, data: any)
        return topic == "approval:conn" and data.conn == conn and type(data.data) == "table" and data.data.probe == probe
    end, "the probe of a connection", since)
    local out = {}
    for index = since + 1, last do
        local data = log[index].data
        local event = log[index].topic == "approval:conn" and data.conn == conn and data.data or nil
        if type(event) == "table" and tostring(data.topic):find("^session:" .. session_id:gsub("%-", "%%-") .. ":message:") then
            if event.type == "chunk" then out[#out + 1] = event.content
            elseif event.type == "thinking" then
                out[#out + 1] = event.state and "<" .. event.state .. ">" or "[" .. tostring(event.content) .. "]"
            end
        end
    end
    return table.concat(out, "|")
end

local function paused_stream(point: string, since: number): any
    return await(function(topic: any, data: any)
        return topic == "approval:stream_paused" and data.point == point
    end, "the model paused at " .. point, since).pid
end

local function resume_stream(model_pid: any)
    assert(process.send(model_pid, "approval:stream_resume", true))
end

-- Waits until the Session has sent `content` to `conn`: the model's pause is
-- reported directly and can overtake the text before it.
local function forwarded(conn: any, content: string, since: number)
    await(function(topic: any, data: any)
        return topic == "approval:conn" and data.conn == conn and type(data.data) == "table" and data.data.content == content
    end, "the live text " .. content, since)
end

-- Declares or withdraws the surface of `conn` during a turn and waits until the
-- Session process has it: its inbox answers the command that follows.
local function change_surface(handle: any, enabled: boolean, conn: any)
    handle:surface(enabled, conn)
    await(reply_to(handle:command({ command = "context_transport_capabilities", capabilities_version = 1 })),
        "the Session's answer behind the surface change")
end

local ANSWER = { stream = { text("One "), "middle", text("two "), text("three.") }, content = "One two three." }
local THOUGHTFUL = { stream = { thought("First "), "thinking", thought("then."), text("One "), text("two.") },
    content = "One two." }

local function define_live_output_tests()
    describe("Live output of a real Session process", function()
        before_all(function() wait_for_boot.run() end)
        after_each(function() cleanup() end)

        it("reaches the sender and every connection that shows the session, in order and once", function()
            local owner = new_user()
            local session_id = new_session(owner, { THOUGHTFUL, { content = "Other." }, THOUGHTFUL })
            local other_session = new_session(owner, {})
            local plugin = start_plugin(owner, { thinking_live = true })
            local sender, window, phone, elsewhere, stranger = new_connection(), new_connection(), new_connection(),
                new_connection(), new_connection()
            local handle = via_plugin(plugin, session_id, owner, sender)
            handle:open()
            handle:surface(true, window)
            handle:surface(true, phone)
            local other = via_plugin(plugin, other_session, owner, elsewhere)
            other:open()
            other:surface(true)
            -- Another user's plugin takes the declaration but does not run the session.
            local foreign_user = new_user()
            local foreign = via_plugin(start_plugin(foreign_user), session_id, foreign_user, stranger)
            foreign:surface(true)

            local expected = "<started>|[First ]|[then.]|<finished>|One |two."
            local since = mark()
            handle:message("Which one?")
            resume_stream(paused_stream("thinking", since))
            turn_end(session_id, 1, since)
            for name, conn in pairs({ sender = sender, window = window, phone = phone }) do
                test.eq(live_output(conn, session_id, since), expected, name)
            end
            test.eq(live_output(elsewhere, session_id, since), "", "a window with another session")
            test.eq(live_output(stranger, session_id, since), "", "another user")

            -- The sender is a surface itself: one copy.
            local ended = mark()
            handle.conn = window
            handle:message("And now?")
            turn_end(session_id, 2, ended)
            local again = mark()
            handle:message("Once more?")
            resume_stream(paused_stream("thinking", again))
            turn_end(session_id, 3, again)
            test.eq(live_output(window, session_id, again), expected, "a sender that shows the session")
            test.eq(live_output(phone, session_id, again), expected, "the other window")
        end)

        it("goes on for the other connection when the sender's connection closes", function()
            local owner = new_user()
            local session_id = new_session(owner, { ANSWER })
            local handle = via_plugin(start_plugin(owner), session_id, owner, new_connection())
            local window = new_connection()
            handle:open()
            handle:surface(true)
            handle:surface(true, window)
            local since = mark()
            handle:message("Which one?")
            local model = paused_stream("middle", since)
            process.terminate(handle.conn)
            await(exit_of(handle.conn), "the sender's exit", since)
            resume_stream(model)
            turn_end(session_id, 1, since)
            test.eq(live_output(window, session_id, since), "One |two |three.")
        end)

        it("gives a connection that joins during an answer the next answer, never a torn one", function()
            local owner = new_user()
            local session_id = new_session(owner, { ANSWER, ANSWER })
            local handle = via_plugin(start_plugin(owner), session_id, owner, new_connection())
            local late = new_connection()
            handle:open()
            local since = mark()
            handle:message("Which one?")
            local model = paused_stream("middle", since)
            forwarded(handle.conn, "One ", since)
            change_surface(handle, true, late)
            resume_stream(model)
            turn_end(session_id, 1, since)
            test.eq(live_output(handle.conn, session_id, since), "One |two |three.")
            test.eq(live_output(late, session_id, since), "")
            test.eq(await(function(_: any, data: any)
                return is_type(data, TYPES.CONTENT) and data.session_id == session_id
            end, "the complete answer for every window", since).content, "One two three.")

            local second = mark()
            handle:message("And now?")
            resume_stream(paused_stream("middle", second))
            turn_end(session_id, 2, second)
            test.eq(live_output(late, session_id, second), "One |two |three.")
        end)

        it("gives a connection that joins while the model thinks the whole answer", function()
            local owner = new_user()
            local session_id = new_session(owner, { THOUGHTFUL })
            local handle = via_plugin(start_plugin(owner, { thinking_live = true }), session_id, owner, new_connection())
            local late = new_connection()
            handle:open()
            local since = mark()
            handle:message("Which one?")
            local model = paused_stream("thinking", since)
            forwarded(handle.conn, "First ", since)
            change_surface(handle, true, late)
            resume_stream(model)
            turn_end(session_id, 1, since)
            test.eq(live_output(late, session_id, since), "One |two.")
        end)

        it("ends for a connection that stops showing the session", function()
            local owner = new_user()
            local session_id = new_session(owner, { ANSWER })
            local handle = via_plugin(start_plugin(owner), session_id, owner, new_connection())
            local window = new_connection()
            handle:open()
            handle:surface(true, window)
            local since = mark()
            handle:message("Which one?")
            local model = paused_stream("middle", since)
            forwarded(window, "One ", since)
            change_surface(handle, false, window)
            resume_stream(model)
            turn_end(session_id, 1, since)
            test.eq(live_output(window, session_id, since), "One ")
            test.eq(live_output(handle.conn, session_id, since), "One |two |three.")
        end)

        it("closes the thinking of a connection that comes back during it, and streams its answer", function()
            local owner = new_user()
            local session_id = new_session(owner, { { content = "One.", stream = { thought("First "), "left",
                thought("then "), "back", thought("last."), text("One.") } } })
            local handle = via_plugin(start_plugin(owner, { thinking_live = true }), session_id, owner, new_connection())
            local window = new_connection()
            handle:open()
            handle:surface(true, window)
            local since = mark()
            handle:message("Which one?")
            local model = paused_stream("left", since)
            forwarded(window, "First ", since)
            change_surface(handle, false, window)
            resume_stream(model)
            paused_stream("back", since)
            forwarded(handle.conn, "then ", since)
            change_surface(handle, true, window)
            resume_stream(model)
            turn_end(session_id, 1, since)
            test.eq(live_output(window, session_id, since), "<started>|[First ]|<finished>|One.")
        end)

        it("ends for a connection that leaves and comes back between two chunks", function()
            local owner = new_user()
            local session_id = new_session(owner, { ANSWER, ANSWER })
            local handle = via_plugin(start_plugin(owner), session_id, owner, new_connection())
            local window = new_connection()
            handle:open()
            handle:surface(true, window)
            local since = mark()
            handle:message("Which one?")
            local model = paused_stream("middle", since)
            forwarded(window, "One ", since)
            change_surface(handle, false, window)
            change_surface(handle, true, window)
            resume_stream(model)
            turn_end(session_id, 1, since)
            test.eq(live_output(window, session_id, since), "One ")
            test.eq(live_output(handle.conn, session_id, since), "One |two |three.")

            local second = mark()
            handle:message("And now?")
            resume_stream(paused_stream("middle", second))
            turn_end(session_id, 2, second)
            test.eq(live_output(window, session_id, second), "One |two |three.")
        end)

        it("stays with the sender of the turn when another connection sends a command during it", function()
            local owner = new_user()
            local session_id = new_session(owner, { DEFAULT_SCRIPT[1],
                { stream = { text("Deleted "), text("it.") }, content = "Deleted it." } })
            -- The sender declares no surface, so only being the sender gives it the live text.
            local handle = via_plugin(start_plugin(owner), session_id, owner, new_connection())
            local window = new_connection()
            handle:open()
            handle:surface(true, window)
            local since = mark()
            handle:message("Delete record 1.")
            local record = pending(session_id, "call-a", since)
            local sender = handle.conn
            handle.conn = window
            test.is_true(decide(handle, record, "approve").success)
            turn_end(session_id, 2, since)
            test.eq(live_output(sender, session_id, since), "Deleted |it.")
            test.eq(live_output(window, session_id, since), "Deleted |it.")
        end)

        it("stays with the sender of the turn when messages of another connection are refused during it", function()
            local owner = new_user()
            local session_id = new_session(owner, { DEFAULT_SCRIPT[1],
                { stream = { text("Deleted "), text("it.") }, content = "Deleted it." } })
            -- Neither the sender nor the other connection declares a surface.
            local handle = via_plugin(start_plugin(owner), session_id, owner, new_connection())
            local window, other = new_connection(), new_connection()
            handle:open()
            handle:surface(true, window)
            local since = mark()
            handle:message("Delete record 1.")
            local record = pending(session_id, "call-a", since)
            parked(session_id, since)
            for code, data in pairs({
                [consts.ERROR_CODES.EMPTY_MESSAGE] = { text = "" },
                [consts.ERROR_CODES.INVALID_FILE_REFERENCES] = { text = "Read this.", file_uuids = { "" } },
            }) do
                local request_id = "msg-" .. uuid.v7()
                assert(process.send(handle.plugin, consts.PLUGIN_TOPICS.MESSAGE, { session_id = session_id,
                    conn_pid = other, request_id = request_id, data = data }))
                test.eq(await(reply_to(request_id), "the refusal " .. code, since).code, code)
            end
            test.is_true(decide(handle, record, "approve").success)
            turn_end(session_id, 2, since)
            test.eq(live_output(handle.conn, session_id, since), "Deleted |it.")
            test.eq(live_output(other, session_id, since), "")
        end)

        it("moves to the connection whose message steers the turn", function()
            local owner = new_user()
            local session_id = new_session(owner, { DEFAULT_SCRIPT[1],
                { stream = { text("Kept "), text("it.") }, content = "Kept it." } })
            local handle = via_plugin(start_plugin(owner), session_id, owner, new_connection())
            local window, sender = new_connection(), handle.conn
            handle:open()
            handle:surface(true, window)
            local since = mark()
            handle:message("Delete record 1.")
            pending(session_id, "call-a", since)
            parked(session_id, since)
            handle.conn = new_connection()
            handle:message("Keep it.")
            turn_end(session_id, 2, since)
            test.eq(live_output(handle.conn, session_id, since), "Kept |it.")
            test.eq(live_output(sender, session_id, since), "")
        end)

        it("stays with the sender of the turn while the message of another connection waits for the next one", function()
            local owner = new_user()
            local session_id = new_session(owner, { DEFAULT_SCRIPT[1],
                { stream = { text("Deleted "), text("it.") }, content = "Deleted it." },
                { stream = { text("Kept "), text("the rest.") }, content = "Kept the rest." } })
            assert(session_repo.update_session_meta(session_id, { config = { agent_id = AGENT,
                input_policy = { while_running = "block" } } }))
            local handle = via_plugin(start_plugin(owner), session_id, owner, new_connection())
            local window, sender, other = new_connection(), handle.conn, new_connection()
            handle:open()
            handle:surface(true, window)
            local since = mark()
            handle:message("Delete record 1.")
            local record = pending(session_id, "call-a", since)
            parked(session_id, since)
            handle.conn = other
            local request_id = handle:message("Keep the rest.")
            local receipt = await(function(_: any, data: any)
                return is_type(data, TYPES.RECEIVED) and data.request_id == request_id
            end, "the receipt of the waiting message", since)
            test.is_true(receipt.input.next_turn)
            test.is_true(decide(handle, record, "approve").success)
            turn_end(session_id, 3, since)
            test.eq(live_output(sender, session_id, since), "Deleted |it.")
            test.eq(live_output(other, session_id, since), "Kept |the rest.")
        end)

        it("streams a turn without a sender only when a connection shows the session", function()
            local owner = new_user()
            local session_id = new_session(owner, { { content = "Unseen." }, ANSWER })
            local handle = direct(session_id, owner, { no_connection = true })
            local function streams(number: number, since: number): boolean
                return await(function(topic: any, data: any)
                    return topic == "approval:provider_streams" and data.call_number == number
                end, "the request of model call " .. tostring(number), since).streams
            end
            local since = mark()
            handle:message("Nobody watches.")
            test.is_false(streams(1, since))
            turn_end(session_id, 1, since)
            local window = new_connection()
            handle:send(consts.TOPICS.APPROVAL_SURFACES, { session_id = session_id, live = 1, revision = 1,
                connections = { [window] = true } })
            local watched = mark()
            handle:message("Somebody watches.")
            resume_stream(paused_stream("middle", watched))
            test.is_true(streams(2, watched))
            turn_end(session_id, 2, watched)
            test.eq(live_output(window, session_id, watched), "One |two |three.")
        end)
    end)
end

local function define_injection_tests()
    describe("Tool approval failure injection in a real Session process", function()
        before_all(function() wait_for_boot.run() end)
        after_each(function() cleanup() end)

        for _, point in ipairs(POINTS) do
            it("holds every call to one result and runs none without a committed approval: " .. point, function()
                for _, signal in ipairs(SIGNALS) do
                    run_injection(point, signal)
                    cleanup()
                end
            end)
        end
    end)
end

local function define_stress_tests()
    describe("stress", function()
        before_all(function() wait_for_boot.run() end)
        after_each(function() cleanup() end)
        for index = 1, 900 do
            it("round " .. index, function()
                STRESS_FAST = index % 6 ~= 0
                local owner = new_user()
                local session_id = new_session(owner, CRASH_SCRIPT)
                local handle = direct(session_id, owner, nil, true)
                handle:surfaces(1, 1)
                local since = mark()
                crash_ready(handle, session_id, since)
                process.cancel(handle.pid)
                await(exit_of(handle.pid), "cancelled session", since)
            end)
        end
    end)
end

return {
    stress = test.run_cases(define_stress_tests),
    wait = test.run_cases(define_wait_tests),
    recovery = test.run_cases(define_recovery_tests),
    surfaces = test.run_cases(define_surface_tests),
    live_output = test.run_cases(define_live_output_tests),
    injection = test.run_cases(define_injection_tests),
    attention = test.run_cases(define_attention_tests),
}

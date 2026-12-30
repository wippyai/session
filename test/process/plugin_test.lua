local test = require("test")
local plugin = require("plugin")
local session = require("session")
local message_handlers = require("message_handlers")
local answer_admission = require("answer_admission")
local agent_context = require("agent_context")
local writer = require("writer")
local uuid = require("uuid")
local json = require("json")
local hash = require("hash")
local security = require("security")
local consts = require("consts")
local context_repo = require("context_repo")
local session_repo = require("session_repo")
local message_repo = require("message_repo")
local wait_for_boot = require("wait_for_boot")
local start_tokens = require("start_tokens")
local control_handlers = require("control_handlers")
local definition = require("definition")
local state_service = require("state_service")
local approval_repo = require("approval_repo")
local fx = require("gate_fixtures")
local ui_action_broker = require("ui_action_broker")
local limited_log = require("limited_log")
local attention_availability = require("attention_availability")

local function plugin_message(topic, data, sender)
    return {
        topic = function() return topic end,
        payload = function() return { data = function() return data end } end,
        from = function() return sender end
    }
end

-- The plugin registers its own name at start; registry mocks pass it through.
local function is_plugin_name(name)
    return string.sub(name, 1, #consts.REGISTRY.PLUGIN) == consts.REGISTRY.PLUGIN
end

local function run_plugin_lifecycle(actor, session_id, hub_pid, messages, exit_result, options)
    options = options or {}
    local session_pid = options.session_pid or "plugin-lifecycle-session"
    local sent = {}
    local trace = {}
    local scheduled = {}
    local spawned_init = nil :: table?
    local cancelled = 0
    local terminated = 0
    local inputs = {}
    if options.open ~= false then
        table.insert(inputs, { topic = consts.PLUGIN_TOPICS.OPEN,
            data = options.open_data or { session_id = session_id } })
    end
    for _, input in ipairs(messages or {}) do table.insert(inputs, input) end
    mock("process.with_context", function()
        return { spawn_linked_monitored = function(_self, _id, _host, init)
            spawned_init = init
            local spawned_pid = options.pid_for and options.pid_for(init) or session_pid
            if options.on_spawn then options.on_spawn(init) end
            if options.confirm_start ~= false then
                table.insert(inputs, { topic = consts.TOPICS.SESSION_OPENED,
                    data = { session_id = init.session_id, from_pid = spawned_pid } })
                for _, input in ipairs(options.after_open or {}) do table.insert(inputs, input) end
            end
            return spawned_pid, nil
        end }
    end)
    mock("process.send", function(pid, topic, payload)
        local sent_item = { pid = pid, topic = topic, payload = payload }
        table.insert(sent, sent_item)
        table.insert(trace, { kind = "send", item = sent_item })
        return true, nil
    end)
    mock("process.cancel", function() cancelled = cancelled + 1; return true, nil end)
    mock("process.terminate", function() terminated = terminated + 1; return true, nil end)
    mock("coroutine.spawn", function(fn) table.insert(scheduled, fn) end)
    local inbox = process.inbox()
    local events = process.events()
    local step = 0
    mock("channel.select", function(cases)
        if cases.default then
            local pending_queue = (options.pending_on_exit or {}) :: {any}
            local pending = table.remove(pending_queue, 1)
            if pending then
                return { ok = true, channel = inbox,
                    value = plugin_message(pending.topic, pending.data) }
            end
            return { ok = true, default = true }
        end
        step = step + 1
        if step <= #inputs then
            local input = inputs[step]
            if input.event then
                return { ok = true, channel = events, value = input.event }
            end
            table.insert(trace, { kind = "input", topic = input.topic })
            return { ok = true, channel = inbox,
                value = plugin_message(input.topic,
                    type(input.data) == "function" and input.data(sent) or input.data, input.sender) }
        end
        local event = { kind = options.cancel_plugin and process.event.CANCEL or process.event.EXIT,
            from = session_pid }
        if exit_result then
            event.result = exit_result.status and { value = exit_result }
                or { error = exit_result.error }
        end
        return { ok = true, channel = events, value = event }
    end)

    local result, run_err = plugin.run({ user_id = actor:id(), user_hub_pid = hub_pid })
    restore_mock("channel.select")
    restore_mock("coroutine.spawn")
    restore_mock("process.terminate")
    restore_mock("process.cancel")
    restore_mock("process.send")
    restore_mock("process.with_context")

    return {
        result = result, error = run_err, sent = sent, trace = trace, scheduled = scheduled,
        spawned_init = spawned_init, cancelled = cancelled, terminated = terminated,
        session_pid = session_pid
    }
end

local function run_start_through_session(actor, session_id, registry, session_pid, session_behavior, options)
    options = options or {}
    local sent = {}
    local scheduled = {}
    local spawned_init = nil :: table?
    local session_result = nil :: any
    local plugin_step = 0
    local plugin_pending = {}
    local session_step = 0
    local in_session = false
    local plugin_inbox = { case_receive = function(self) return self end }
    local plugin_events = { case_receive = function(self) return self end }
    local session_inbox = { case_receive = function(self) return self end }
    local session_events = { case_receive = function(self) return self end }
    local bus_done = {
        case_receive = function(self) return self end,
        send = function() return true end,
        receive = function() return nil end
    }

    local original_channel_new = channel.new

    mock("process.with_context", function()
        return { spawn_linked_monitored = function(_self, _id, _host, init)
            spawned_init = init
            if options.force_create then init.create = true end
            in_session = true
            local ok, result = pcall(session.run, init)
            in_session = false
            session_result = ok and result or { error = tostring(result) }
            return session_pid, nil
        end }
    end)
    mock("process.send", function(pid, topic, payload)
        table.insert(sent, { pid = pid, topic = topic, payload = payload })
        if topic == consts.TOPICS.SESSION_OPENED and pid == spawned_init.parent_pid then
            table.insert(plugin_pending, plugin_message(topic, payload))
        elseif options.deliver_upstream and in_session and pid == spawned_init.parent_pid
            and string.sub(topic, 1, #consts.TOPIC_PREFIXES.SESSION) == consts.TOPIC_PREFIXES.SESSION then
            table.insert(plugin_pending, plugin_message(topic, payload, session_pid))
        end
        return true, nil
    end)
    mock("process.registry", {
        register = function(name)
            if is_plugin_name(name) then return true, nil end
            test.eq(name, "session." .. session_id)
            if registry.owner then return nil, registry.duplicate_error end
            registry.owner = session_pid
            if options.on_register then options.on_register() end
            return true, nil
        end,
        -- The holder of the session's name, for a start that waits for it.
        lookup = function(name)
            if name == "session." .. session_id then return registry.owner end
            return nil
        end,
    })
    mock("process.monitor", function() return true end)
    mock("process.unmonitor", function() return true end)
    local exit_delivered = false
    mock("process.inbox", function() return in_session and session_inbox or plugin_inbox end)
    mock("process.events", function() return in_session and session_events or plugin_events end)
    local bus_done_issued = false
    mock("channel.new", function(capacity)
        -- session.run creates bus_done once; a running turn creates its cancel channel.
        if capacity == nil and not bus_done_issued then
            bus_done_issued = true
            return bus_done
        end
        return original_channel_new(capacity)
    end)
    mock("coroutine.spawn", function(fn)
        if not in_session then table.insert(scheduled, fn) end
    end)
    mock("channel.select", function(cases)
        if cases.default then return { ok = true, default = true } end
        if in_session then
            session_step = session_step + 1
            if session_behavior == "finish" then
                if session_step == 1 then
                    return { ok = true, channel = session_inbox,
                        value = plugin_message(consts.TOPICS.FINISH_AND_EXIT, {}, spawned_init.parent_pid) }
                end
                return { ok = true, channel = bus_done, value = { error = nil } }
            end
            if session_step == 1 then
                return { ok = true, channel = session_events, value = { kind = process.event.CANCEL } }
            end
            return { ok = true, channel = bus_done, value = { error = nil } }
        end

        plugin_step = plugin_step + 1
        if plugin_step == 1 then
            return { ok = true, channel = plugin_inbox, value = plugin_message(consts.PLUGIN_TOPICS.OPEN, {
                session_id = session_id, conn_pid = "start-caller", request_id = "start-request"
            }) }
        end
        if options.pending_after_start and #options.pending_after_start > 0 then
            local pending = table.remove(options.pending_after_start, 1)
            return { ok = true, channel = plugin_inbox,
                value = plugin_message(pending.topic, pending.data) }
        end
        if #plugin_pending > 0 then
            return { ok = true, channel = plugin_inbox, value = table.remove(plugin_pending, 1) }
        end
        if exit_delivered and session_result and session_result.status == "refused" then
            -- The refused start waits for the owner; with the owner still
            -- running, the plugin's own deadline ends the wait.
            return { ok = true, channel = plugin_inbox, value = plugin_message(
                consts.PLUGIN_TOPICS.SESSION_HANDOVER_DEADLINE,
                { session_id = session_id, generation = 1 }, process.pid()) }
        end
        exit_delivered = true
        return { ok = true, channel = plugin_events, value = {
            kind = process.event.EXIT, from = session_pid,
            result = session_result.status and { value = session_result }
                or { error = session_result.error }
        } }
    end)

    local result, run_err = plugin.run({ user_id = actor:id(), user_hub_pid = "start-hub" })

    restore_mock("channel.select")
    restore_mock("coroutine.spawn")
    restore_mock("channel.new")
    restore_mock("process.events")
    restore_mock("process.inbox")
    restore_mock("process.unmonitor")
    restore_mock("process.monitor")
    restore_mock("process.registry")
    restore_mock("process.send")
    restore_mock("process.with_context")

    return {
        result = result, error = run_err, sent = sent, scheduled = scheduled,
        spawned_init = spawned_init, session_result = session_result
    }
end

local add_pending_call: any

-- The real plugin and the real session process, in coroutines, on the real
-- database. `scenario` scripts what the user's clients do to the plugin:
--   idle, completed, stop   the last client disconnects and stays away: the
--                           grace period ends and the sessions are finished
--   reload                  mid-turn the last client disconnects and a new
--                           one connects at once (a page reload); the turn
--                           has steering sent during it
--   reload_answer           the same, with a form answer accepted during the
--                           turn instead of steering
--   disconnect              mid-turn the last client disconnects and the
--                           grace period ends with none back
--   disconnect_answer       the same, with a form answer accepted during
--                           the turn
-- The mid-turn scenarios park the turn's first agent step (a model call or
-- tool that outlives the disconnect) until the plugin has handled the
-- disconnect, then let it finish.
local function run_graceful_shutdown(actor, session_id, scenario)
    local plugin_pid = "shutdown-plugin"
    local session_pid = "shutdown-session"
    local current_pid = plugin_pid
    local sent = {}
    local plugin_inbox = {}
    local session_inbox = {}
    local bus_done_values = {}
    local session_result = nil :: any
    local session_process = nil :: any
    local bus_process = nil :: any
    local bus_started = false
    local session_started = false
    local finished = false
    local pending_call_id = nil :: string?
    local agent_steps = 0
    local step_parked = false
    local answer_id = nil :: string?
    local reloads = scenario == "reload" or scenario == "reload_answer"
    local mid_turn = reloads or scenario == "disconnect" or scenario == "disconnect_answer"
    local with_answer = scenario == "reload_answer" or scenario == "disconnect_answer"
    local pump_resumes = 0
    local last_sent_topic = "none"
    local plugin_channel = { case_receive = function(self) return self end }
    local plugin_events = { case_receive = function(self) return self end }
    local session_channel = { case_receive = function(self) return self end }
    local session_events = { case_receive = function(self) return self end }
    local bus_done = {
        case_receive = function(self) return self end,
        send = function(_self, value) table.insert(bus_done_values, value); return true end,
        receive = function() return table.remove(bus_done_values, 1) end
    }
    local original_channel_new = channel.new
    local fifo_channels = {}
    local original_agent_step = message_handlers.agent_step
    local scripted = {
        { topic = consts.PLUGIN_TOPICS.OPEN, data = { session_id = session_id } }
    } :: {any}
    if scenario ~= "idle" then
        table.insert(scripted, { topic = consts.PLUGIN_TOPICS.MESSAGE,
            data = { session_id = session_id, data = { text = "completed input" },
                request_id = "turn-request" } })
    end
    if scenario == "stop" then
        table.insert(scripted, { topic = consts.PLUGIN_TOPICS.MESSAGE,
            data = { session_id = session_id, data = { text = "held input" },
                request_id = "held-request" } })
        table.insert(scripted, { topic = consts.PLUGIN_TOPICS.COMMAND,
            data = { session_id = session_id, data = { command = consts.COMMANDS.STOP },
                request_id = "stop-request" } })
    end
    if mid_turn then
        -- The turn starts and its first step parks; what follows arrives
        -- while the step runs.
        table.insert(scripted, { action = "drain" })
        if with_answer then
            -- The state API commits the answer row, then wakes the plugin.
            local wake = { session_id = session_id }
            table.insert(scripted, { action = function()
                local row_id = uuid.v7()
                local _, create_err = message_repo.create(row_id, session_id, consts.MSG_TYPE.USER,
                    "Answers to form", { session_form = { artifact_id = uuid.v7(), pending = true } })
                if create_err then error(create_err) end
                answer_id = row_id
                wake.message_id = row_id
            end })
            table.insert(scripted, { topic = consts.PLUGIN_TOPICS.WAKE, data = wake })
        else
            table.insert(scripted, { topic = consts.PLUGIN_TOPICS.MESSAGE,
                data = { session_id = session_id, data = { text = "steer during turn" },
                    request_id = "steer-request" } })
        end
        table.insert(scripted, { action = "drain" })
    end
    table.insert(scripted, { topic = consts.PLUGIN_TOPICS.SHUTDOWN, data = {} })
    if reloads then
        table.insert(scripted, { topic = consts.PLUGIN_TOPICS.RESUME, data = {} })
    else
        -- Nobody came back: the grace period the plugin started ends.
        table.insert(scripted, { topic = consts.PLUGIN_TOPICS.SHUTDOWN_DEADLINE, data = { generation = 1 } })
    end
    if mid_turn then
        -- Whatever the plugin sent the session reaches it mid-turn; then the
        -- parked step finishes.
        table.insert(scripted, { action = "drain" })
        table.insert(scripted, { action = "release" })
    end

    if scenario == "stop" or mid_turn then
        local stored = session_repo.get(session_id, actor:id())
        local config = stored.config or {}
        config.input_policy = { while_running = "steer" }
        local configured, config_err = session_repo.update_session_meta(session_id, { config = config })
        if not configured then error(config_err or "Failed to configure steering for Stop scenario") end
    end

    local function resume_process(thread, value)
        if thread == bus_process then bus_started = true end
        pump_resumes = pump_resumes + 1
        if pump_resumes > 100 then
            local fifo_sizes = {}
            for index, fifo in ipairs(fifo_channels) do
                table.insert(fifo_sizes, tostring(index) .. ":" .. tostring(#fifo.values))
            end
            error("Graceful shutdown pump exceeded 100 resumes for " .. scenario
                .. "; session=" .. tostring(session_process and coroutine.status(session_process))
                .. "; bus=" .. tostring(bus_process and coroutine.status(bus_process))
                .. "; fifo=" .. table.concat(fifo_sizes, ",")
                .. "; last_topic=" .. last_sent_topic)
        end
        current_pid = session_pid
        local ok, err = coroutine.resume(thread, value)
        current_pid = plugin_pid
        if not ok then error(err) end
    end

    local function drain_session()
        local progressed = true
        while progressed and not finished do
            progressed = false
            while #session_inbox > 0 and coroutine.status(session_process) == "suspended" do
                resume_process(session_process, { ok = true, channel = session_channel,
                    value = table.remove(session_inbox, 1) })
                progressed = true
            end
            local bus_ready = not bus_started
            for _, fifo in ipairs(fifo_channels) do
                if #fifo.values > 0 and fifo.waiting_thread == bus_process then
                    bus_ready = true
                    break
                end
            end
            if bus_ready and bus_process and coroutine.status(bus_process) == "suspended" then
                resume_process(bus_process)
                progressed = true
            end
            while #session_inbox > 0 and coroutine.status(session_process) == "suspended" do
                resume_process(session_process, { ok = true, channel = session_channel,
                    value = table.remove(session_inbox, 1) })
                progressed = true
            end
            if #bus_done_values > 0 and coroutine.status(session_process) == "suspended" then
                resume_process(session_process, { ok = true, channel = bus_done,
                    value = table.remove(bus_done_values, 1) })
                progressed = true
            end
            finished = coroutine.status(session_process) == "dead"
        end
    end

    mock("process.pid", function() return current_pid end)
    mock("process.inbox", function()
        return current_pid == session_pid and session_channel or plugin_channel
    end)
    mock("process.events", function()
        return current_pid == session_pid and session_events or plugin_events
    end)
    mock("process.registry", {
        register = function(name)
            if is_plugin_name(name) then return true end
            test.eq(name, "session." .. session_id)
            return true
        end,
        -- The plugin's startup scan settles "running" sessions with no live
        -- process. Other suites' sessions of this user read as live here, so
        -- the scan leaves them alone.
        lookup = function() return "live-pid" end,
    })
    mock("process.send", function(pid, topic, payload)
        last_sent_topic = topic
        table.insert(sent, { pid = pid, topic = topic, payload = payload })
        if pid == plugin_pid then
            table.insert(plugin_inbox, plugin_message(topic, payload, current_pid))
        elseif pid == session_pid then
            table.insert(session_inbox, plugin_message(topic, payload, current_pid))
        end
        return true, nil
    end)
    mock("process.with_context", function()
        return { spawn_linked_monitored = function(_self, _id, _host, init)
            session_process = coroutine.create(function()
                current_pid = session_pid
                local ok, result = pcall(session.run, init)
                session_result = ok and result or { error = tostring(result) }
                current_pid = plugin_pid
            end)
            resume_process(session_process)
            return session_pid, nil
        end }
    end)
    local bus_done_issued = false
    mock("channel.new", function(capacity)
        -- session.run creates bus_done once; a running turn creates its cancel channel.
        if current_pid == session_pid and capacity == nil and not bus_done_issued then
            bus_done_issued = true
            return bus_done
        end
        if current_pid == session_pid and capacity == 1 then
            local fifo = { values = {} }
            function fifo:send(value)
                table.insert(self.values, value)
                return true
            end
            function fifo:receive()
                while #self.values == 0 do
                    self.waiting_thread = coroutine.running()
                    coroutine.yield()
                end
                self.waiting_thread = nil
                return table.remove(self.values, 1)
            end
            table.insert(fifo_channels, fifo)
            return fifo
        end
        return original_channel_new(capacity)
    end)
    mock("coroutine.spawn", function(fn)
        if current_pid == session_pid then bus_process = coroutine.create(fn) end
    end)
    message_handlers.agent_step = function(ctx, op)
        agent_steps = agent_steps + 1
        if mid_turn then
            -- A real step builds its prompt first: steering that arrives
            -- while the model works is applied by the next step.
            local _, apply_err = answer_admission.apply_pending_inputs(ctx, op.from_user and op.message_id or nil)
            if apply_err then error(apply_err) end
            if agent_steps == 1 then
                step_parked = true
                coroutine.yield()
            end
        end
        return { completed = true }
    end
    mock("channel.select", function(cases)
        if cases.default then return { ok = true, default = true } end
        if current_pid == session_pid then return coroutine.yield() end
        if not session_started and #plugin_inbox > 0 then
            local input = table.remove(plugin_inbox, 1)
            session_started = input:topic() == consts.TOPICS.SESSION_OPENED
            return { ok = true, channel = plugin_channel,
                value = input }
        end
        while #scripted > 0 and scripted[1].action do
            local item: any = table.remove(scripted, 1)
            if item.action == "drain" then
                drain_session()
            elseif item.action == "release" then
                if step_parked then
                    step_parked = false
                    resume_process(bus_process)
                end
                drain_session()
            else
                item.action()
            end
        end
        if #scripted > 0 and scripted[1].topic == consts.PLUGIN_TOPICS.SHUTDOWN
            and scenario ~= "idle" and scenario ~= "active" then
            if scenario == "stop" and not pending_call_id then
                pending_call_id = add_pending_call(session_id)
            end
            drain_session()
        end
        if #scripted > 0 then
            local input = table.remove(scripted, 1)
            return { ok = true, channel = plugin_channel,
                value = plugin_message(input.topic, input.data) }
        end
        if #session_inbox > 0 and not finished then
            drain_session()
        end
        if #plugin_inbox > 0 then
            return { ok = true, channel = plugin_channel,
                value = table.remove(plugin_inbox, 1) }
        end
        if finished then
            return { ok = true, channel = plugin_events, value = {
                kind = process.event.EXIT, from = session_pid,
                result = { value = session_result }
            } }
        end
        -- A reload leaves the session running: the test ends the plugin.
        if reloads then
            return { ok = true, channel = plugin_events, value = { kind = process.event.CANCEL } }
        end
        error("Shutdown path did not finish")
    end)

    local result, run_err = plugin.run({ user_id = actor:id(), user_hub_pid = "shutdown-hub" })

    message_handlers.agent_step = original_agent_step
    restore_mock("channel.select")
    restore_mock("coroutine.spawn")
    restore_mock("channel.new")
    restore_mock("process.with_context")
    restore_mock("process.send")
    restore_mock("process.registry")
    restore_mock("process.events")
    restore_mock("process.inbox")
    restore_mock("process.pid")
    return { result = result, error = run_err, sent = sent,
        session_result = session_result, pending_call_id = pending_call_id,
        agent_steps = agent_steps, answer_id = answer_id, finished = finished }
end

local function run_live_owner_through_plugin(actor, session_id, owner_pid)
    local sent = {}
    local plugin_pid = "live-owner-plugin"
    local current_pid = plugin_pid
    local plugin_step = 0
    local owner_inbox = {}
    local plugin_inbox = {}
    local owner_result = nil :: any
    local owner_process = nil :: any
    local owner_exit_delivered = false
    local owner_registry = {
        owner = nil :: string?,
        duplicate_error = setmetatable({ kind = function() return "AlreadyExists" end }, {
            __tostring = function() return "name already registered" end
        })
    }
    local original_channel_new = channel.new
    local plugin_inbox_channel = { case_receive = function(self) return self end }
    local plugin_events_channel = { case_receive = function(self) return self end }
    local owner_inbox_channel = { case_receive = function(self) return self end }
    local owner_events_channel = { case_receive = function(self) return self end }
    local bus_done = {
        case_receive = function(self) return self end,
        send = function() return true end,
        receive = function() return nil end
    }

    mock("process.pid", function() return current_pid end)
    mock("process.inbox", function()
        return current_pid == owner_pid and owner_inbox_channel or plugin_inbox_channel
    end)
    mock("process.events", function()
        return current_pid == owner_pid and owner_events_channel or plugin_events_channel
    end)
    mock("process.registry", {
        register = function(name)
            if is_plugin_name(name) then return true, nil end
            test.eq(name, "session." .. session_id)
            if owner_registry.owner then
                return nil, setmetatable({ kind = function() return "AlreadyExists" end }, {
                    __tostring = function() return "name already registered" end
                })
            end
            owner_registry.owner = owner_pid
            return true, nil
        end
    })
    mock("process.send", function(pid, topic, payload)
        table.insert(sent, { pid = pid, topic = topic, payload = payload })
        if pid == plugin_pid and topic == consts.TOPICS.SESSION_OPENED then
            table.insert(plugin_inbox, plugin_message(topic, payload))
        elseif pid == owner_pid then
            table.insert(owner_inbox, plugin_message(topic, payload))
        end
        return true, nil
    end)
    mock("process.with_context", function()
        return { spawn_linked_monitored = function(_self, _id, _host, init)
            owner_process = {
                coroutine = coroutine.create(function()
                    current_pid = owner_pid
                    local ok, result = pcall(session.run, init)
                    owner_result = ok and result or { error = tostring(result) }
                    if owner_registry.owner == owner_pid then owner_registry.owner = nil end
                    current_pid = plugin_pid
                end)
            }
            current_pid = owner_pid
            local ok, resume_err = coroutine.resume(owner_process.coroutine)
            current_pid = plugin_pid
            if not ok then error(resume_err) end
            return owner_pid, nil
        end }
    end)
    local bus_done_issued = false
    mock("channel.new", function(capacity)
        -- session.run creates bus_done once; a running turn creates its cancel channel.
        if capacity == nil and not bus_done_issued then
            bus_done_issued = true
            return bus_done
        end
        return original_channel_new(capacity)
    end)
    mock("coroutine.spawn", function() end)
    mock("channel.select", function()
        if current_pid == owner_pid then
            local value = table.remove(owner_inbox, 1)
            if value then
                return { ok = true, channel = owner_inbox_channel, value = value }
            end
            if owner_exit_delivered then
                return { ok = true, channel = bus_done, value = { error = nil } }
            end
            return coroutine.yield()
        end

        plugin_step = plugin_step + 1
        if plugin_step == 1 then
            return { ok = true, channel = plugin_inbox_channel,
                value = plugin_message(consts.PLUGIN_TOPICS.OPEN, {
                    session_id = session_id, conn_pid = "owner-caller", request_id = "owner-open"
                }) }
        elseif #plugin_inbox > 0 then
            return { ok = true, channel = plugin_inbox_channel, value = table.remove(plugin_inbox, 1) }
        elseif plugin_step == 3 then
            return { ok = true, channel = plugin_inbox_channel,
                value = plugin_message(consts.PLUGIN_TOPICS.MESSAGE, {
                    session_id = session_id, conn_pid = "owner-message-caller",
                    data = { text = "owner keeps working" }, request_id = "owner-message"
                }) }
        end

        if owner_process and coroutine.status(owner_process.coroutine) == "suspended" and #owner_inbox > 0 then
            local input = table.remove(owner_inbox, 1)
            current_pid = owner_pid
            local ok, resume_err = coroutine.resume(owner_process.coroutine, {
                ok = true, channel = owner_inbox_channel, value = input
            })
            current_pid = plugin_pid
            if not ok then error(resume_err) end
        end
        return { ok = true, channel = plugin_events_channel, value = { kind = process.event.CANCEL } }
    end)

    local result, run_err = plugin.run({ user_id = actor:id(), user_hub_pid = "owner-hub" })

    local function exit_owner()
        owner_exit_delivered = true
        current_pid = owner_pid
        -- A nested fixture restores channel.select to the test runner while this
        -- owner coroutine remains suspended. Supply the shutdown drain response
        -- explicitly while resuming the old owner.
        local previous_select = channel.select
        channel.select = function(cases)
            if cases.default then return { ok = true, default = true } end
            return { ok = true, channel = bus_done, value = { error = nil } }
        end
        local ok, resume_err = coroutine.resume(owner_process.coroutine, {
            ok = true, channel = owner_events_channel, value = { kind = process.event.CANCEL }
        })
        channel.select = previous_select
        current_pid = plugin_pid
        if not ok then error(resume_err) end
    end

    local function restore()
        restore_mock("channel.select")
        restore_mock("coroutine.spawn")
        restore_mock("channel.new")
        restore_mock("process.with_context")
        restore_mock("process.send")
        restore_mock("process.registry")
        restore_mock("process.events")
        restore_mock("process.inbox")
        restore_mock("process.pid")
    end

    return {
        result = result, error = run_err, sent = sent, registry = owner_registry,
        owner_process = owner_process, owner_result = function() return owner_result end,
        exit_owner = exit_owner, restore = restore
    }
end

local function create_session_fixture(actor, title, status)
    wait_for_boot.run()
    local session_id = uuid.v7()
    local context_id = uuid.v7()
    context_repo.create(context_id, "primary", "{}")
    session_repo.create(session_id, actor:id(), context_id, title, "test")
    if status then session_repo.update_session_meta(session_id, { status = status }) end
    return session_id, context_id
end

local function cleanup_session_fixture(session_id, context_id)
    session_repo.delete(session_id)
    context_repo.delete(context_id)
end

add_pending_call = function(session_id)
    local assistant_id = uuid.v7()
    local call_id = uuid.v7()
    local created, err = message_repo.create_batch(session_id, {
        { message_id = assistant_id, type = consts.MSG_TYPE.ASSISTANT, data = "", metadata = {} },
        { message_id = call_id, type = consts.MSG_TYPE.FUNCTION, data = "{}", metadata = {
            call_id = "lookup", function_name = "lookup", status = consts.FUNC_STATUS.PENDING
        } }
    })
    test.is_nil(err)
    test.is_true(created)
    return call_id
end

-- An actor of its own, so scans by user (pending answers, stale statuses)
-- see only this test's sessions and none of another suite's.
local function isolated_actor()
    local user_id = "plugin-test-" .. uuid.v7()
    return { id = function() return user_id end }
end

-- An answered form in `session_id`, admitted, for reading its delivery.
local function admitted_form(actor, session_id)
    local session_writer = assert(writer.new(session_id))
    local ctx = {
        session_id = session_id,
        writer = session_writer,
        reader = {
            list_pending_inputs = function() return message_repo.list_pending_inputs(session_id) end,
            list_pending_answers = function(_, limit) return message_repo.list_pending_answers(session_id, limit) end,
            newest_non_input_id = function(_, excluded) return message_repo.newest_non_input_id(session_id, excluded) end,
        },
        upstream = {
            send_message_update = function() end,
            update_session = function() end,
            message_received = function() end,
        },
    }
    local artifact_id = uuid.v7()
    local def = definition.normalize({ title = "Delivery", fields = {
        { id = "delivery", type = "choice", label = "How?", required = true, options = { "Courier", "Locker" } },
    } })
    local _, form_err = control_handlers.control_forms(ctx, {
        forms = { { artifact_id = artifact_id, definition = def } },
        turn_id = "turn-" .. uuid.v7(), call_id = "call-1", tool_message_id = "tool-row-1",
    })
    test.is_nil(form_err)
    local status = state_service.submit(actor:id(), artifact_id, json.encode({
        form_version = 1, request_id = uuid.v7(), answers = { delivery = "Courier" },
    }))
    test.eq(status, 200)
    answer_admission.admit_in_order(ctx, nil)
    return artifact_id, session_writer
end

local function delivery_of(actor, artifact_id)
    local status, body = state_service.get_state(actor:id(), artifact_id)
    test.eq(status, 200)
    return json.decode(tostring(body)).delivery
end

local function recovery_boundaries(session_id)
    local page: any = message_repo.list_by_session(session_id, 500)
    local count = 0
    for _, row in ipairs(page.messages) do
        if row.type == consts.MSG_TYPE.DEVELOPER and type(row.metadata.interruption) == "table"
            and row.metadata.interruption.reason == "recovery" then
            count = count + 1
        end
    end
    return count
end

-- Runs session.run for `session_id` until a supervisor cancel, with the
-- command bus never started, as "repairs pending calls before reopening
-- without starting agent work" does. `before_cancel`, when given, runs in
-- the session process after the start and before the cancel arrives.
local function run_session_until_cancel(actor, session_id, before_cancel, parent_pid)
    local cancel_events = channel.new(1)
    local bus_done = {
        case_receive = function(self) return self end,
        send = function() return true end,
        receive = function() return nil end,
    }
    local original_channel_new = channel.new
    cancel_events:send({ kind = process.event.CANCEL })
    mock("process.events", function() return cancel_events end)
    local bus_done_issued = false
    mock("channel.new", function(capacity)
        -- session.run creates bus_done once; later unbuffered channels are real.
        if capacity == nil and not bus_done_issued then
            bus_done_issued = true
            return bus_done
        end
        return original_channel_new(capacity)
    end)
    mock("coroutine.spawn", function() end)
    local selection = 0
    mock("channel.select", function()
        selection = selection + 1
        if selection == 1 then
            if before_cancel then before_cancel() end
            return { ok = true, channel = cancel_events, value = { kind = process.event.CANCEL } }
        end
        return { ok = true, channel = bus_done, value = { error = nil } }
    end)
    local ok, result = pcall(session.run, { session_id = session_id, user_id = actor:id(), parent_pid = parent_pid })
    restore_mock("channel.select")
    restore_mock("coroutine.spawn")
    restore_mock("channel.new")
    restore_mock("process.events")
    if not ok then error(result) end
    return result
end

-- What recovery leaves of gate_fixtures.crashed_batch (AC 24): the waiting
-- request interrupted and its call not run, the approved call with outcome
-- unknown, the unmarked call not run, the batch closed with its controls
-- cancelled, no activity.
local APPROVAL_CRASHED = "call-a=interrupted/error/not_run:interrupted call-b=approved/error/unknown"
    .. " call-c=-/error/not_run:interrupted batch=closed:exit:cancelled activity=nil"

-- One stale scan by a plugin that sees only `session_id`.
local function scan_for_stale_session(actor, session_id)
    local original_list = session_repo.list_by_user_status
    session_repo.list_by_user_status = function(user_id, status, limit, opts)
        local page, err = original_list(user_id, status, limit, opts)
        if not page then return nil, err end
        local mine = {}
        for _, session in ipairs(page.sessions) do
            if session.session_id == session_id then table.insert(mine, session) end
        end
        return { sessions = mine, has_more = page.has_more, next_cursor = page.next_cursor }
    end
    local original_pending = message_repo.list_sessions_with_pending_answers
    message_repo.list_sessions_with_pending_answers = function() return {} end
    mock("process.registry", {
        register = function() return true, nil end,
        lookup = function() return nil end,
    })
    local run = run_plugin_lifecycle(actor, session_id, "stale-hub", {
        { topic = consts.PLUGIN_TOPICS.SCAN_ANSWERS, data = {} },
    }, nil, { open = false, cancel_plugin = true })
    restore_mock("process.registry")
    session_repo.list_by_user_status = original_list
    message_repo.list_sessions_with_pending_answers = original_pending
    test.is_nil(run.error)
end

-- Runs the session plugin over `script`, then cancels it. Items:
--   { topic, data, from }   an inbox message; data and from may be functions
--                           of the run, for pids known only at run time
--   { exit = session_id }   the session's process failed to start
--   { event = { ... } }     a process event; values may be functions of the run
-- opts.confirm_starts confirms every spawn with SESSION_OPENED from the new
-- pid; opts.monitor_error makes process.monitor fail.
local function run_plugin_script(actor, hub_pid, script, opts)
    opts = opts or {}
    local run = { sent = {} :: {any}, spawned = {} :: {any}, monitors = {}, unmonitors = {} }
    local pids = {} :: {[string]: string}
    local queue = {}
    for _, item in ipairs(script) do table.insert(queue, item) end
    local function value(item)
        if type(item) == "function" then return item(run) end
        return item
    end
    mock("process.with_context", function()
        return { spawn_linked_monitored = function(_self, _id, _host, init)
            local pid = "script-pid-" .. tostring(#run.spawned + 1)
            table.insert(run.spawned, { session_id = init.session_id, pid = pid })
            pids[init.session_id] = pid
            if opts.on_spawn then opts.on_spawn(init, pid) end
            if opts.confirm_starts then
                table.insert(queue, 1, { topic = consts.TOPICS.SESSION_OPENED,
                    data = { session_id = init.session_id, from_pid = pid }, from = pid })
            end
            return pid, nil
        end }
    end)
    mock("process.send", function(pid, topic, payload)
        test.not_nil(pid, "plugin must not send to a nil destination")
        table.insert(run.sent, { pid = pid, topic = topic, payload = payload })
        return true, nil
    end)
    mock("process.monitor", function(pid)
        if opts.monitor_error then return false, opts.monitor_error end
        run.monitors[pid] = (run.monitors[pid] or 0) + 1
        return true, nil
    end)
    mock("process.unmonitor", function(pid)
        run.unmonitors[pid] = (run.unmonitors[pid] or 0) + 1
        return true, nil
    end)
    mock("process.cancel", function() return true, nil end)
    mock("process.terminate", function() return true, nil end)
    mock("coroutine.spawn", function(fn) if opts.run_coroutines then fn() end end)
    local inbox = process.inbox()
    local events = process.events()
    mock("channel.select", function(cases)
        if cases.default then return { ok = true, default = true } end
        local item = table.remove(queue, 1)
        if not item then
            return { ok = true, channel = events, value = { kind = process.event.CANCEL } }
        end
        if item.exit then
            return { ok = true, channel = events, value = { kind = process.event.EXIT,
                from = pids[item.exit], result = { error = "start failed" } } }
        end
        if item.event then
            local event = {}
            for key, field in pairs(item.event) do event[key] = value(field) end
            return { ok = true, channel = events, value = event }
        end
        return { ok = true, channel = inbox, value = plugin_message(item.topic, value(item.data), value(item.from)) }
    end)
    local ok, result, run_err = pcall(plugin.run, { user_id = actor:id(), user_hub_pid = hub_pid })
    run.result, run.error = result, run_err
    restore_mock("channel.select")
    restore_mock("coroutine.spawn")
    restore_mock("process.terminate")
    restore_mock("process.cancel")
    restore_mock("process.unmonitor")
    restore_mock("process.monitor")
    restore_mock("process.send")
    restore_mock("process.with_context")
    if not ok then error(result) end
    return run
end

-- Approval UI surface helpers: the relay hub, the live sets the plugin sent and
-- the messages a client sends.
local SURFACE_HUB = "relay-hub-1"
local SURFACES = consts.TOPICS.APPROVAL_SURFACES

-- The live sets the plugin sent, in order, as "pid:live".
local function pushes(run: any, session_id: string?): {string}
    local out = {}
    for _, item in ipairs(run.sent) do
        if item.topic == SURFACES and (session_id == nil or item.payload.session_id == session_id) then
            table.insert(out, tostring(item.pid) .. ":" .. tostring(item.payload.live))
        end
    end
    return out
end

local function sent_to(run: any, pid: string, topic: string): {any}
    local out = {}
    for _, item in ipairs(run.sent) do
        if item.pid == pid and item.topic == topic then table.insert(out, item.payload) end
    end
    return out
end

-- `legacy_declare` puts the pre-v4 field tool_approval_ui on session_open,
-- which the relay never forwards; the plugin must ignore it.
local function open(session_id: string, conn: string, legacy_declare: boolean?, from: any?): any
    return { topic = consts.PLUGIN_TOPICS.OPEN, from = from or SURFACE_HUB,
        data = { session_id = session_id, conn_pid = conn, tool_approval_ui = legacy_declare and 1 or nil } }
end

local function surface_command(session_id: string, conn: string, enabled: any, from: any?, request_id: string?): any
    return { topic = consts.PLUGIN_TOPICS.COMMAND, from = from or SURFACE_HUB,
        data = { session_id = session_id, conn_pid = conn, request_id = request_id,
            data = { command = "tool_approval_surface", enabled = enabled } } }
end

local function declare(session_id: string, conn: string, from: any?): any
    return surface_command(session_id, conn, true, from, "req-declare")
end

local function withdraw(session_id: string, conn: string, from: any?): any
    return surface_command(session_id, conn, false, from, "req-withdraw")
end

local function message_with(session_id: string, conn: string, runtime_context: any): any
    return { topic = consts.PLUGIN_TOPICS.MESSAGE, from = SURFACE_HUB,
        data = { session_id = session_id, conn_pid = conn, request_id = "req-msg",
            data = { text = "hello", runtime_context = runtime_context } } }
end

local function session_exit(index: number): any
    return { event = { kind = process.event.EXIT,
        from = function(run) return run.spawned[index].pid end,
        result = { value = { status = "shutdown", intentional_exit = true } } } }
end

-- The plugin over a surface script, with every start confirmed.
local function run_surfaces(script: {any}, monitor_error: string?): any
    return run_plugin_script(security.actor(), SURFACE_HUB, script,
        { confirm_starts = true, monitor_error = monitor_error })
end

local function add_pending_answer(session_id)
    local message_id = uuid.v7()
    local _, create_err = message_repo.create(message_id, session_id, consts.MSG_TYPE.USER,
        "Answers to form", { session_form = { artifact_id = uuid.v7(), pending = true } })
    test.is_nil(create_err)
    return message_id
end

local function add_waiting_message(session_id)
    local message_id = uuid.v7()
    local _, create_err = message_repo.create(message_id, session_id, consts.MSG_TYPE.USER,
        "And the invoices?", { input = { state = "pending", next_turn = true } })
    test.is_nil(create_err)
    return message_id
end

local function upstream_error(run, hub_pid)
    for _, sent in ipairs(run.sent) do
        if sent.pid == hub_pid and sent.payload.type == consts.UPSTREAM_TYPES.ERROR then
            return sent.payload
        end
    end
    return nil
end

-- Where in a run_plugin_lifecycle trace the plugin told the session to
-- finish (FINISH_AND_EXIT), and where its `nth` input of `topic` arrived.
local function finish_positions(run)
    local positions = {}
    for index, entry in ipairs(run.trace) do
        if entry.kind == "send" and entry.item.pid == run.session_pid
            and entry.item.topic == consts.TOPICS.FINISH_AND_EXIT then
            table.insert(positions, index)
        end
    end
    return positions
end

local function input_position(run, topic, nth)
    local seen = 0
    for index, entry in ipairs(run.trace) do
        if entry.kind == "input" and entry.topic == topic then
            seen = seen + 1
            if seen == nth then return index end
        end
    end
    return nil
end

-- How many times the plugin told the session of a run_graceful_shutdown run to
-- finish. The session also sends itself finish checks (they carry a
-- generation, not a reason), which are not counted.
local function finish_sent(run)
    local count = 0
    for _, sent in ipairs(run.sent) do
        if sent.topic == consts.TOPICS.FINISH_AND_EXIT and type(sent.payload) == "table"
            and sent.payload.reason ~= nil then
            count = count + 1
        end
    end
    return count
end

local function message_with_text(session_id, text)
    local history: any = message_repo.list_by_session(session_id, 50)
    for _, message in ipairs(history.messages) do
        if message.data == text then return message end
    end
    return nil
end

local function define_tests()

    describe("Plugin availability cleanup wiring", function()
        for _, scenario in ipairs({
            { path = "connection", name = "prunes an inactive session when its connection exits" },
            { path = "connection", late = true, name = "ignores a late relay declaration after the session was pruned" },
            { path = "handover", name = "prunes a disconnected session when its handover wait expires" },
            { path = "refusal", name = "prunes a disconnected session when its start is refused" },
            { path = "exit", name = "prunes a disconnected session when its process exits" },
        }) do
            it(scenario.name, function()
                local actor = isolated_actor()
                local sid, cid = create_session_fixture(actor, "Availability cleanup")
                local hub, conn = "cleanup-hub", "cleanup-connection"
                local tracked: any = nil
                local original_new = attention_availability.new
                attention_availability.new = function()
                    tracked = original_new()
                    return tracked
                end
                local function declaration(id, revision)
                    local groups = {}
                    for _, group in ipairs(attention_availability.GROUPS) do
                        groups[group] = { available = true }
                    end
                    return { topic = consts.PLUGIN_TOPICS.COMMAND, from = hub, data = {
                        session_id = sid, conn_pid = conn, request_id = id,
                        data = { command = "attention_availability", availability = {
                            surface_id = "cleanup-surface", revision = revision, groups = groups,
                        } },
                    } }
                end
                local script = {}
                if scenario.path ~= "connection" then script[#script + 1] = open(sid, conn, false, hub) end
                script[#script + 1] = declaration("initial", 1)
                script[#script + 1] = { event = { kind = process.event.EXIT, from = conn } }
                if scenario.path ~= "connection" then
                    -- Connection exit must retain the surface until the active
                    -- session settles. The later lifecycle path must remove it.
                    script[#script + 1] = { topic = consts.PLUGIN_TOPICS.RESUME, data = function()
                        test.is_true(tracked.sessions[sid][conn].disconnected)
                        return {}
                    end }
                    script[#script + 1] = { event = { kind = process.event.EXIT, from = "script-pid-1",
                        result = { value = { status = scenario.path == "exit" and "shutdown" or "refused",
                            error = scenario.path == "handover" and "name already registered"
                                or scenario.path == "refusal" and "invalid initial config" or nil } } } }
                    if scenario.path == "handover" then
                        script[#script + 1] = { topic = consts.PLUGIN_TOPICS.SESSION_HANDOVER_DEADLINE,
                            from = process.pid(), data = { session_id = sid, generation = 1 } }
                    end
                elseif scenario.late then
                    script[#script + 1] = { topic = consts.PLUGIN_TOPICS.RESUME, data = function()
                        test.is_nil(tracked.sessions[sid], "the late declaration must arrive after pruning")
                        return {}
                    end }
                    script[#script + 1] = declaration("late", 2)
                end
                mock("process.registry", { register = function() return true end,
                    lookup = function()
                        if scenario.path == "handover" then return "old-holder" end
                        return nil
                    end })
                local ok, run = pcall(run_plugin_script, actor, hub, script)
                restore_mock("process.registry")
                attention_availability.new = original_new
                cleanup_session_fixture(sid, cid)

                test.is_true(ok, tostring(run))
                test.is_nil(run.error)
                test.not_nil(tracked.disconnected[conn], "retain the connection tombstone")
                -- Mutations: drop plugin.lua's prune at 458, 878, 1777,
                -- or 1789 for connection, handover, refusal, or exit respectively.
                test.is_nil(tracked.sessions[sid], "the lifecycle path must prune the disconnected session bucket")
                if scenario.late then
                    -- Mutation: remove record_availability's nil guard.
                    local replies = sent_to(run, conn, "session:" .. sid)
                    test.eq(#replies, 2)
                    test.is_true(replies[1].success)
                    test.eq(replies[2].request_id, "late")
                    test.is_false(replies[2].success)
                    test.eq(replies[2].code, "invalid_attention_availability")
                    test.eq(run.monitors[conn], 1, "a late declaration must not reacquire a monitor")
                end
            end)
        end
    end)

    describe("Waiting session lifecycle", function()
        for _, scenario in ipairs({ "resume", "reopen", "answers" }) do
            it("keeps a waiting start and handles queued input once after " .. scenario, function()
                local actor = isolated_actor()
                local sid, context_id = create_session_fixture(actor, "Waiting holder", consts.STATUS.IDLE)
                local other, other_context = create_session_fixture(actor, "Other active session", consts.STATUS.IDLE)
                local answer = scenario == "answers" and add_pending_answer(sid) or nil
                local hub, conn = "waiting-hub", "waiting-client"
                local script = {
                    { topic = consts.PLUGIN_TOPICS.OPEN, from = hub,
                        data = { session_id = sid, conn_pid = conn, request_id = "initial-open" } },
                    { topic = consts.PLUGIN_TOPICS.OPEN, from = hub,
                        data = { session_id = other, conn_pid = conn } },
                    { event = { kind = process.event.EXIT, from = "script-pid-1", result = {
                        value = { status = "refused", error = "name already registered" } } } },
                }
                if scenario == "resume" then
                    script[#script + 1] = { topic = consts.PLUGIN_TOPICS.SHUTDOWN, data = {} }
                    script[#script + 1] = { topic = consts.PLUGIN_TOPICS.SHUTDOWN_DEADLINE, data = { generation = 1 } }
                    script[#script + 1] = { topic = consts.PLUGIN_TOPICS.RESUME, data = {} }
                elseif scenario == "reopen" then
                    script[#script + 1] = { topic = consts.PLUGIN_TOPICS.CLOSE,
                        data = { session_id = sid, conn_pid = conn } }
                    script[#script + 1] = { topic = consts.PLUGIN_TOPICS.OPEN, from = hub,
                        data = { session_id = sid, conn_pid = conn, request_id = "reopen" } }
                else
                    script[#script + 1] = { topic = consts.PLUGIN_TOPICS.WAKE, data = { session_id = sid, message_id = answer } }
                    script[#script + 1] = { topic = consts.PLUGIN_TOPICS.SCAN_ANSWERS, data = {} }
                end
                script[#script + 1] = { topic = consts.PLUGIN_TOPICS.MESSAGE, from = hub,
                    data = { session_id = sid, conn_pid = conn, request_id = "queued-once", data = { text = "waiting" } } }
                script[#script + 1] = { event = { kind = process.event.EXIT, from = "old-holder" } }
                script[#script + 1] = { topic = consts.TOPICS.SESSION_OPENED, from = "script-pid-3",
                    data = { session_id = sid, from_pid = "script-pid-3" } }
                local admissions = 0
                mock("process.registry", { register = function() return true end,
                    lookup = function(name) if name == "session." .. sid then return "old-holder" end end })
                local ok, run = pcall(run_plugin_script, actor, hub, script, { on_spawn = function(init, pid)
                    if pid == "script-pid-3" and answer then
                        -- Replacement startup admits persisted answers, as in
                        -- the session startup path; no wake was forwarded.
                        local admitted = assert(message_repo.admit_pending_answer(init.session_id, answer))
                        if admitted.message_id == answer then admissions = admissions + 1 end
                    end
                end })
                restore_mock("process.registry")
                local pending = answer and assert(message_repo.list_pending_answers(sid)) or {}
                cleanup_session_fixture(sid, context_id); cleanup_session_fixture(other, other_context)
                test.is_true(ok, tostring(run))
                test.eq(#run.spawned, 3)
                local forwarded, opened, wakes = 0, 0, 0
                for _, item in ipairs(run.sent) do
                    if item.topic == consts.TOPICS.MESSAGE and item.payload.request_id == "queued-once" then
                        forwarded = forwarded + 1; test.eq(item.pid, "script-pid-3")
                    end
                    if item.topic == consts.TOPICS.SESSION_OPENED and item.payload.session_id == sid then opened = opened + 1 end
                    if item.topic == consts.TOPICS.FORM_ANSWER then wakes = wakes + 1 end
                end
                test.eq(forwarded, 1)
                test.eq(opened, scenario == "reopen" and 2 or 1)
                test.eq(wakes, 0)
                if answer then test.eq(admissions, 1); test.eq(#pending, 0) end
            end)
        end
    end)

    -- A bridge (a bot, a channel) runs the conversation's only session process;
    -- the owner's chat window shows the card of the request that waits there.
    describe("Tool approval in a conversation another process holds", function()
        local HUB, CONN, HOLDER = "window-hub", "window-1", "bridge-session"
        local fixture = nil :: any

        -- One request that waits, of a tool that asks (`registry_id`).
        local function waiting(registry_id: string, session_id: string?)
            local ctx, op, batch = fx.crashed_batch({ no_controls = true, session_id = session_id, calls = {
                { id = "call-a", registry_id = registry_id, args = { n = 1 } } },
                requests = { ["call-a"] = "pending" }, offered = { decisions = { "approve", "deny" } } })
            fixture = { ctx = ctx, op = op, batch = batch,
                request = fx.records_by_call(ctx.session_id, batch.batch_id)["call-a"] }
        end
        before_each(function() waiting(fx.MARKED) end)
        after_all(function() fx.cleanup() end)

        local function decision(request_id: string, fields: any): any
            local data: any = { command = "tool_approval", approval_id = fixture.request.approval_id,
                intent_digest = fixture.request.intent_digest, expected_revision = fixture.request.revision }
            for key, value in pairs(fields) do data[key] = value end
            return { topic = consts.PLUGIN_TOPICS.COMMAND, from = HUB, data = { session_id = fixture.ctx.session_id,
                conn_pid = CONN, request_id = request_id, data = data } }
        end

        -- Runs the plugin of `user_id` (default the owner) while `holder` runs the session.
        local function window(script: any, holder: string?, user_id: string?): any
            local actor = { id = function() return user_id or fixture.ctx.user_id end }
            mock("process.registry", { register = function() return true end, lookup = function(name)
                if name == consts.REGISTRY.SESSION .. fixture.ctx.session_id then return holder end
            end })
            local ok, run = pcall(run_plugin_script, actor, HUB, script, { run_coroutines = holder ~= nil })
            restore_mock("process.registry")
            assert(ok, tostring(run))
            return run
        end

        -- The answers to the window, in the shapes the session process sends:
        -- command_response for a success, error for a refusal.
        local function replies(run: any): {any}
            local out = {}
            for _, item in ipairs(run.sent) do
                local kind = item.topic == consts.TOPIC_PREFIXES.SESSION .. fixture.ctx.session_id and item.payload.type
                if kind == consts.UPSTREAM_TYPES.COMMAND_RESPONSE or kind == consts.UPSTREAM_TYPES.ERROR then
                    out[#out + 1] = item
                end
            end
            return out
        end

        local function stored(): any
            return fx.records_by_call(fixture.ctx.session_id, fixture.batch.batch_id)["call-a"]
        end

        it("approves the waiting call, answers the window and wakes the process that waits, without starting a session", function()
            local run = window({ decision("approve-1", { decision = "approve" }) }, HOLDER)
            test.eq(#run.spawned, 0, "a decision needs no session process of its own")
            test.eq(stored().state, "approved")
            test.eq(stored().decided_by, fixture.ctx.user_id)
            local answered = replies(run)
            test.eq(#answered, 1)
            test.eq(answered[1].pid, CONN)
            test.is_true(answered[1].payload.success)
            test.eq(answered[1].payload.request_id, "approve-1")
            test.eq(answered[1].payload.approval.state, "approved")
            local woken = 0
            for _, item in ipairs(run.sent) do
                if item.pid == HOLDER and item.topic == consts.TOPICS.APPROVAL_CHANGED then woken = woken + 1 end
            end
            test.eq(woken, 1)
        end)

        it("carries a denial that tells the assistant what to do instead", function()
            local run = window({ decision("deny-1", { decision = "deny", ["then"] = "continue", reason = "Ask Ann first" }) }, HOLDER)
            test.eq(#run.spawned, 0)
            test.eq(stored().state, "denied")
            test.eq(stored()["then"], "continue")
            test.eq(stored().reason, "Ask Ann first")
        end)

        it("lets the first of two decisions win and shows the second what was decided", function()
            local run = window({ decision("first", { decision = "deny", ["then"] = "stop" }),
                decision("second", { decision = "approve" }) }, HOLDER)
            test.eq(stored().state, "denied")
            local answered = replies(run)
            test.eq(#answered, 2)
            test.eq(answered[2].payload.type, consts.UPSTREAM_TYPES.ERROR)
            test.eq(answered[2].payload.request_id, "second")
            test.eq(answered[2].payload.code, "approval_not_pending")
            test.eq(answered[2].payload.approval.state, "denied")
        end)

        it("refuses anyone but the owner of the conversation", function()
            local run = window({ decision("foreign", { decision = "approve" }) }, HOLDER, "somebody-else")
            test.eq(#run.spawned, 0)
            test.eq(stored().state, "pending")
            local answered = replies(run)
            test.eq(#answered, 1)
            test.eq(answered[1].payload.code, "forbidden")
            test.is_nil(answered[1].payload.approval, "a refused person learns nothing about the request")
        end)

        it("answers a private tool's request without a word about it", function()
            waiting(fx.PRIVATE)
            local run = window({ decision("private", { decision = "approve" }) }, HOLDER)
            test.eq(stored().state, "pending")
            local answered = replies(run)
            test.eq(#answered, 1)
            test.eq(answered[1].payload.type, consts.UPSTREAM_TYPES.ERROR)
            test.is_nil(answered[1].payload.approval)
            waiting(fx.PRIVATE)
            assert(approval_repo.transact(fixture.ctx.session_id, function(dbtx)
                return approval_repo.decide(dbtx, fixture.ctx.session_id, fixture.request.approval_id,
                    fixture.request.revision, { state = "denied", decided_via = "user", ["then"] = "stop" })
            end))
            local late = replies(window({ decision("late-private", { decision = "approve" }) }, HOLDER))
            test.eq(late[1].payload.code, "approval_not_pending")
            test.is_nil(late[1].payload.approval, "the outcome of a private call stays hidden")
        end)

        it("refuses Approve all, which needs the policy of the process that waits", function()
            local run = window({ decision("all", { decision = "approve_all", approve_all_scope = "batch" }) }, HOLDER)
            test.eq(stored().state, "pending")
            test.eq(replies(run)[1].payload.code, "invalid_decision")
        end)

        it("decides also while the window's own start still waits for the holder", function()
            local run = window({ { topic = consts.PLUGIN_TOPICS.OPEN, from = HUB,
                data = { session_id = fixture.ctx.session_id, conn_pid = CONN } },
                decision("after-open", { decision = "approve" }) }, HOLDER)
            test.eq(stored().state, "approved")
            test.eq(replies(run)[1].payload.request_id, "after-open")
        end)

        it("keeps a click back until the window's own session has recovered its calls", function()
            -- The new session process holds the name before its recovery ran.
            local own = "script-pid-1"
            local before = nil :: any
            local run = window({
                { topic = consts.PLUGIN_TOPICS.OPEN, from = HUB,
                    data = { session_id = fixture.ctx.session_id, conn_pid = CONN } },
                decision("early", { decision = "approve" }),
                { topic = consts.TOPICS.SESSION_OPENED, from = own, data = function(so_far)
                    before = { state = stored().state, replies = #replies(so_far) }
                    return { session_id = fixture.ctx.session_id, from_pid = own }
                end },
            }, own)
            test.eq(before.state, "pending", "a dead turn's request is not approved")
            test.eq(before.replies, 0)
            test.eq(stored().state, "pending", "the session process decides, after its recovery")
            local forwarded = 0
            for _, item in ipairs(run.sent) do
                if item.pid == own and item.topic == consts.TOPICS.COMMAND and item.payload.request_id == "early" then
                    forwarded = forwarded + 1
                    test.eq(item.payload.sender_user_id, fixture.ctx.user_id)
                end
            end
            test.eq(forwarded, 1)
        end)

        it("runs nothing when the holder ends between the decision and the run", function()
            waiting(fx.MARKED, fx.new_session({ config = {} }))
            window({ decision("last", { decision = "approve" }) }, HOLDER)
            test.eq(stored().state, "approved")
            -- The holder is gone; the conversation opens again.
            local result = run_session_until_cancel(security.actor(), fixture.ctx.session_id)
            test.eq(result.status, "shutdown")
            test.eq(fx.launches(fixture.op.caller), 0)
            test.eq(fx.recovery_summary(fixture.ctx, fixture.op, fixture.batch),
                "call-a=approved/error/unknown batch=closed:exit:cancelled activity=nil",
                "the person reads that the outcome is not known")
        end)

        it("starts the session as before when no process holds it, so its recovery settles the call", function()
            local run = window({ decision("late", { decision = "approve" }) }, nil)
            test.eq(#run.spawned, 1)
            test.eq(stored().state, "pending")
        end)
    end)

    describe("Quick reopen after the holder already exited", function()
        for _, outcome in ipairs({ "absent", "not_found", "lookup_error", "deadline" }) do
            it("handles a duplicate refusal with holder lookup " .. outcome, function()
                local actor = security.actor()
                local sid, context_id = create_session_fixture(actor, "Holder already gone")
                local spawned, lookups = 0, 0
                local _, not_found = process.registry.lookup("session." .. uuid.v7())
                test.is_true(errors.is(not_found, errors.NOT_FOUND))
                local inputs = {
                    { topic = consts.PLUGIN_TOPICS.OPEN, data = { session_id = sid,
                        conn_pid = "open-caller", request_id = "second-open" } },
                    { topic = consts.PLUGIN_TOPICS.MESSAGE, data = { session_id = sid,
                        conn_pid = "message-caller", request_id = "queued-message", data = { text = "waiting" } } },
                    { topic = consts.PLUGIN_TOPICS.COMMAND, data = { session_id = sid,
                        conn_pid = "command-caller", request_id = "queued-command", data = { command = "custom" } } },
                    { event = { kind = process.event.EXIT, from = "refused", result = {
                        value = { status = "refused", error = "name already registered" } } } },
                }
                if outcome == "deadline" then
                    inputs[#inputs + 1] = { topic = consts.PLUGIN_TOPICS.SESSION_HANDOVER_DEADLINE,
                        sender = process.pid(), data = { session_id = sid, generation = 1 } }
                    inputs[#inputs + 1] = { event = { kind = process.event.EXIT, from = "replacement", result = {
                        value = { status = "refused", error = "name already registered" } } } }
                else
                    inputs[#inputs + 1] = { topic = consts.TOPICS.SESSION_OPENED,
                        data = { session_id = sid, from_pid = "replacement" } }
                end
                mock("process.registry", { register = function() return true end, lookup = function(name)
                    if name ~= "session." .. sid then return nil end
                    lookups = lookups + 1
                    if outcome == "lookup_error" then return nil, "injected lookup failure" end
                    return nil, outcome == "not_found" and not_found or nil
                end })
                local ok, run = pcall(run_plugin_lifecycle, actor, sid, "reopen-hub", inputs,
                    { status = "shutdown", intentional_exit = true }, {
                        session_pid = "replacement", confirm_start = false,
                        open_data = { session_id = sid, conn_pid = "first-caller", request_id = "first-open" },
                        pid_for = function() spawned = spawned + 1; return spawned == 1 and "refused" or "replacement" end,
                    })
                restore_mock("process.registry")
                cleanup_session_fixture(sid, context_id)
                test.is_true(ok, tostring(run))
                test.is_nil(run.error)
                test.eq(lookups, 1, "an expired handover does not look up or retry again")
                test.eq(spawned, outcome == "lookup_error" and 1 or 2)
                local counts = {}
                for _, item in ipairs(run.sent) do
                    local id = item.payload.request_id
                    if id and (item.topic == consts.TOPICS.SESSION_OPENED or item.topic == consts.TOPICS.MESSAGE
                        or item.topic == consts.TOPICS.COMMAND or item.topic == consts.TOPICS.ERROR) then
                        counts[id] = (counts[id] or 0) + 1
                        if outcome == "lookup_error" or outcome == "deadline" then
                            test.eq(item.topic, consts.TOPICS.ERROR)
                        elseif item.topic == consts.TOPICS.MESSAGE or item.topic == consts.TOPICS.COMMAND then
                            test.eq(item.pid, "replacement")
                        end
                    end
                    test.is_false(item.pid == "refused", "queued requests never go to the refused child")
                end
                for _, id in ipairs({ "first-open", "second-open", "queued-message", "queued-command" }) do
                    test.eq(counts[id], 1, id .. " is handled exactly once")
                end
            end)
        end

        it("stops starting again after five refusals of a name with no holder", function()
            local actor = security.actor()
            local sid, context_id = create_session_fixture(actor, "Name stays taken")
            local spawned, lookups = 0, 0
            local inputs = {
                { topic = consts.PLUGIN_TOPICS.OPEN, data = { session_id = sid,
                    conn_pid = "open-caller", request_id = "second-open" } },
                { topic = consts.PLUGIN_TOPICS.MESSAGE, data = { session_id = sid,
                    conn_pid = "message-caller", request_id = "queued-message", data = { text = "waiting" } } },
            }
            -- The first child and five new starts are all refused, and the
            -- registry never shows a holder.
            for child = 1, 6 do
                inputs[#inputs + 1] = { event = { kind = process.event.EXIT, from = "child-" .. child, result = {
                    value = { status = "refused", error = "name already registered" } } } }
            end
            mock("process.registry", { register = function() return true end, lookup = function(name)
                if name == "session." .. sid then lookups = lookups + 1 end
                return nil
            end })
            local ok, run = pcall(run_plugin_lifecycle, actor, sid, "reopen-hub", inputs,
                { status = "shutdown", intentional_exit = true }, {
                    session_pid = "child-1", confirm_start = false,
                    open_data = { session_id = sid, conn_pid = "first-caller", request_id = "first-open" },
                    pid_for = function()
                        spawned = spawned + 1
                        -- Without the cap the plugin would start a seventh child
                        -- and wait for it; fail at once instead of hanging.
                        if spawned > 6 then error("a seventh session process was started") end
                        return "child-" .. spawned
                    end,
                })
            restore_mock("process.registry")
            cleanup_session_fixture(sid, context_id)
            test.is_true(ok, tostring(run))
            test.is_nil(run.error)
            test.eq(spawned, 6, "the first start and five new starts, then no more")
            test.eq(lookups, 6)
            local counts = {}
            for _, item in ipairs(run.sent) do
                local id = item.payload.request_id
                if id and (item.topic == consts.TOPICS.SESSION_OPENED or item.topic == consts.TOPICS.MESSAGE
                    or item.topic == consts.TOPICS.ERROR) then
                    counts[id] = (counts[id] or 0) + 1
                    test.eq(item.topic, consts.TOPICS.ERROR)
                end
            end
            for _, id in ipairs({ "first-open", "second-open", "queued-message" }) do
                test.eq(counts[id], 1, id .. " fails exactly once")
            end
        end)
    end)

    describe("Attention intents during quick reopen", function()
        for _, delivery_fails in ipairs({ false, true }) do
            it("settles a live read on config loss immediately and scopes settlement warnings to its connection " .. tostring(delivery_fails), function()
                local actor = security.actor()
                local sid, context_id = create_session_fixture(actor, "Attention forced loss")
                local hub, conn = "attention-hub", "tab-A"
                local saved_new, saved_logger = ui_action_broker.new, plugin._logger
                local broker: any = nil
                local action_id, warnings = nil, {}
                local terminal_attempts = 0
                local function count(message)
                    local n = 0
                    for _, warning in ipairs(warnings) do if warning == message then n = n + 1 end end
                    return n
                end
                -- The delivery WARN goes through the shared limiter; start from an empty one.
                limited_log.reset()
                ui_action_broker.new = function(deps)
                    deps.now = function() return 1000 end
                    broker = saved_new(deps)
                    return broker
                end
                plugin._logger = { warn = function(_, message) warnings[#warnings + 1] = message end }
                local function command(tab, revision, enabled)
                    return { topic = consts.PLUGIN_TOPICS.COMMAND, sender = hub, data = {
                        session_id = sid, conn_pid = tab, request_id = tab .. revision, data = {
                            command = "attention_availability", availability = { surface_id = "chat-" .. tab,
                                revision = revision, groups = {
                                    reads = { available = enabled, reason = not enabled and "config_off" or nil },
                                    ui_actions = { available = true }, visual_capture = { available = true }, context_control = { available = true },
                                } },
                        },
                    } }
                end
                local function probe(check)
                    return { topic = "test-probe", data = function() check(); return {} end }
                end
                mock("process.registry", { register = function() return true end, lookup = function() return nil end })
                mock("process.monitor", function() return true end)
                mock("process.unmonitor", function() return true end)
                local ok, run = pcall(run_plugin_lifecycle, actor, sid, hub, {
                    command("tab-B", 1, true), command(conn, 1, true),
                    probe(function()
                        local runtime = assert(broker:bind_turn({ user_id = actor:id(), session_id = sid,
                            session_pid = "plugin-lifecycle-session", ingress_pid = hub, conn_pid = conn,
                            host_instance_id = "host-A", agent_actions_enabled = true, request_id = "turn-A" }))
                        local send = broker.deps.send
                        broker.deps.send = function(pid, topic, payload)
                            if pid == "read-worker" and payload.message_type == "result" then
                                terminal_attempts = terminal_attempts + 1
                                test.eq(payload.status, "unavailable")
                                test.eq(payload.reason, "config_off")
                                if delivery_fails then return false, "delivery failed" end
                            end
                            return send(pid, topic, payload)
                        end
                        broker.deps.terminate_receiver = function() return false end
                        local accepted
                        accepted, action_id = broker:request("read-worker", { delivery_handle = runtime.delivery_handle,
                            registry_id = "wippy.agent.tools:attention_get_tree", call_id = "read-call",
                            reply_topic = "session_ui_action_result:" .. hash.sha256("read-call"), session_id = sid, host_instance_id = "host-A",
                            args = { operation = "tree" } })
                        test.is_true(accepted, tostring(action_id))
                        test.not_nil(broker.pending[sid .. "\0" .. action_id])
                    end),
                    command("tab-B", 2, false),
                    { event = { kind = process.event.EXIT, from = "tab-B" } },
                    probe(function()
                        test.eq(#warnings, 0, "updating or disconnecting tab B must not warn about tab A")
                        test.eq(terminal_attempts, 0)
                        test.not_nil(broker.pending[sid .. "\0" .. action_id])
                    end),
                    command(conn, 2, false),
                    probe(function()
                        test.is_true(terminal_attempts > 0, "config loss settles before any expiry tick")
                        if delivery_fails then
                            test.eq(#warnings, 2)
                            test.eq(count("Attention terminal settlement awaits receiver death"), 1)
                            test.eq(count("Attention terminal result delivery failed"), 1)
                            test.not_nil(broker.pending[sid .. "\0" .. action_id])
                        else
                            test.eq(#warnings, 0)
                            test.is_nil(broker.pending[sid .. "\0" .. action_id])
                            test.eq(broker.completed[action_id].result.status, "unavailable")
                            test.eq(broker.completed[action_id].result.reason, "config_off")
                        end
                    end),
                }, { status = "shutdown", intentional_exit = true })
                ui_action_broker.new, plugin._logger = saved_new, saved_logger
                restore_mock("process.unmonitor"); restore_mock("process.monitor"); restore_mock("process.registry")
                cleanup_session_fixture(sid, context_id)
                test.is_true(ok, tostring(run))
                test.is_nil(run.error)
            end)
        end

        for _, loss in ipairs({ "none", "disconnected", "config_off" }) do
            it("rebinds queued authenticated intents after the refused child with " .. loss, function()
                local actor = security.actor()
                local sid, context_id = create_session_fixture(actor, "Queued Attention")
                local hub, conn = "handover-hub", "handover-conn"
                local old_get = message_repo.get_by_request_id
                local spawned = 0
                local groups = {}
                for _, group in ipairs({ "reads", "ui_actions", "visual_capture", "context_control" }) do
                    groups[group] = { available = true }
                end
                local function command(value)
                    return { topic = consts.PLUGIN_TOPICS.COMMAND, sender = hub, data = {
                        session_id = sid, conn_pid = conn, request_id = "declaration-" .. value.revision,
                        data = { command = "attention_availability", availability = value },
                    } }
                end
                local function message(id)
                    return { topic = consts.PLUGIN_TOPICS.MESSAGE, sender = hub, data = {
                        session_id = sid, conn_pid = conn, request_id = id, data = { text = id,
                            runtime_context = { attention = { host_instance_id = "host-1", agent_actions_enabled = true } } },
                    } }
                end
                local function activate(id, sender)
                    return { topic = "session_attention_activate", sender = sender, data = function(sent)
                        for _, item in ipairs(sent) do
                            if item.topic == consts.TOPICS.MESSAGE and item.payload.request_id == id then
                                return { session_id = sid, message_id = "message-" .. id, request_id = id,
                                    nonce = id, intent_nonce = item.payload.ui_action_runtime.deferred_action_nonce,
                                    browser_connection = conn }
                            end
                        end
                        error("queued message was not forwarded: " .. id)
                    end }
                end
                local inputs = {
                    command({ surface_id = "host-chat-1", revision = 1, groups = groups }),
                    message("before"),
                    { event = { kind = process.event.EXIT, from = "refused", result = {
                        value = { status = "refused", error = "name already registered" } } } },
                    message("during"),
                }
                if loss == "disconnected" then
                    inputs[#inputs + 1] = { event = { kind = process.event.EXIT, from = conn } }
                elseif loss == "config_off" then
                    local off = {}
                    for group in pairs(groups) do off[group] = { available = false, reason = "config_off" } end
                    inputs[#inputs + 1] = command({ surface_id = "host-chat-1", revision = 2, groups = off })
                end
                inputs[#inputs + 1] = { event = { kind = process.event.EXIT, from = "holder" } }
                inputs[#inputs + 1] = { topic = consts.TOPICS.SESSION_OPENED,
                    data = { session_id = sid, from_pid = "replacement" } }
                inputs[#inputs + 1] = activate("before", "refused")
                inputs[#inputs + 1] = activate("before", "holder")
                inputs[#inputs + 1] = activate("before", "replacement")
                inputs[#inputs + 1] = activate("during", "replacement")
                mock("process.registry", { register = function() return true end,
                    lookup = function(name) if name == "session." .. sid then return "holder" end end })
                mock("process.monitor", function() return true end)
                mock("process.unmonitor", function() return true end)
                message_repo.get_by_request_id = function(id, request)
                    return { type = "user", session_id = id, message_id = "message-" .. request, request_id = request }
                end
                local ok, run = pcall(run_plugin_lifecycle, actor, sid, hub, inputs,
                    { status = "shutdown", intentional_exit = true }, {
                        session_pid = "replacement", confirm_start = false,
                        pid_for = function() spawned = spawned + 1; return spawned == 1 and "refused" or "replacement" end,
                    })
                message_repo.get_by_request_id = old_get
                restore_mock("process.unmonitor"); restore_mock("process.monitor"); restore_mock("process.registry")
                cleanup_session_fixture(sid, context_id)
                test.is_true(ok, tostring(run)); test.is_nil(run.error)
                test.eq(spawned, 2)
                local activated = 0
                for _, item in ipairs(run.sent) do
                    if item.topic == "session_attention_activated" then
                        activated = activated + 1
                        test.eq(item.pid, "replacement", "late activation from either old process is ignored")
                        local snapshot = item.payload.runtime.attention_snapshot
                        test.eq(snapshot.conn_pid, conn)
                        test.eq(snapshot.groups.reads.available, loss == "none")
                        if loss ~= "none" then test.eq(snapshot.groups.reads.reason, loss) end
                    end
                end
                test.eq(activated, 2, "both queued requests retain their authenticated intent")
            end)
        end
    end)

    describe("reported disconnect regression", function()
        it("exits an empty plugin on shutdown instead of retaining its tickers", function()
            local run = run_plugin_lifecycle(security.actor(), "unused", nil, {
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN, data = {} },
            }, nil, { open = false })
            test.is_nil(run.error)
            test.eq(run.result.status, "shutdown")
            test.is_nil(run.spawned_init)
            test.eq(#run.scheduled, 0)
        end)
        it("counts retiring children toward capacity and still permits their reopen", function()
            local actor = security.actor()
            local first, first_context = create_session_fixture(actor, "Capacity active")
            local second, second_context = create_session_fixture(actor, "Capacity refused")
            local old_limit = consts.LIMITS.MAX_SESSIONS_PER_USER
            consts.LIMITS.MAX_SESSIONS_PER_USER = 1
            local ok, run = pcall(run_plugin_lifecycle, actor, first, "limit-hub", {
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN, data = {} },
                { topic = consts.PLUGIN_TOPICS.OPEN, data = {
                    session_id = second, conn_pid = "capacity-client", request_id = "capacity-new",
                } },
                { topic = consts.PLUGIN_TOPICS.OPEN, data = {
                    session_id = first, conn_pid = "capacity-client", request_id = "capacity-reopen",
                } },
            }, { status = "shutdown", intentional_exit = true })
            consts.LIMITS.MAX_SESSIONS_PER_USER = old_limit
            cleanup_session_fixture(first, first_context)
            cleanup_session_fixture(second, second_context)
            test.is_true(ok, tostring(run))
            test.eq(run.spawned_init.session_id, first, "retiring child still occupies its live slot")
            local rejected, resumed = false, false
            for _, sent in ipairs(run.sent) do
                if sent.payload.request_id == "capacity-new" and sent.payload.error == consts.ERROR_CODES.SESSION_LIMIT then
                    rejected = true
                end
                if sent.topic == "cancel_finish" then resumed = true end
            end
            test.is_true(rejected)
            test.is_true(resumed, "reopening an existing child must not need a new slot")
        end)
        it("completes accepted agent work when shutdown arrives before the turn drains", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Disconnect audit")
            local run = run_graceful_shutdown(actor, session_id, "active")
            cleanup_session_fixture(session_id, context_id)
            test.is_nil(run.error)
            test.is_nil(run.session_result.error)
            test.eq(run.agent_steps, 1, "transport shutdown must complete accepted agent work")
        end)

        it("forwards Stop after reconnect while lifecycle finish is pending", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Reconnect audit")
            local run = run_plugin_lifecycle(actor, session_id, "reconnect-hub", {},
                { status = "shutdown", intentional_exit = true }, { after_open = {
                    { topic = consts.PLUGIN_TOPICS.SHUTDOWN, data = {} },
                    { topic = consts.PLUGIN_TOPICS.RESUME, data = {} },
                    { topic = consts.PLUGIN_TOPICS.COMMAND, data = {
                        session_id = session_id, conn_pid = "reconnect-client", request_id = "explicit-stop",
                        data = { command = consts.COMMANDS.STOP },
                    } },
                } })
            cleanup_session_fixture(session_id, context_id)
            local forwarded = false
            for _, event in ipairs(run.sent) do
                if event.pid == run.session_pid and event.topic == consts.TOPICS.COMMAND
                    and event.payload.request_id == "explicit-stop" then forwarded = true end
            end
            test.is_true(forwarded, "reconnect must not leave Stop blocked by terminating=true")
        end)
    end)
    describe("plugin on_session_end hook", function()
        it("schedules the hook with provenance params when configured", function()
            local spawned = nil
            local called = nil :: table?

            local scheduled = plugin.fire_session_end_hook(
                "app:on_end",
                {
                    session_id = "sess-1",
                    user_id = "user-1",
                    status = "idle",
                    reason = "terminated",
                },
                function(fn)
                    spawned = fn
                end,
                function(func_id, params)
                    called = { func_id = func_id, params = params }
                end
            )

            test.is_true(scheduled)
            test.not_nil(spawned)
            test.is_nil(called)

            -- The hook runs only when the spawned coroutine body executes.
            spawned()

            test.not_nil(called)
            test.eq((called or {}).func_id, "app:on_end")
            test.eq(((called or {}).params or {}).session_id, "sess-1")
            test.eq(((called or {}).params or {}).user_id, "user-1")
            test.eq(((called or {}).params or {}).status, "idle")
            test.eq(((called or {}).params or {}).reason, "terminated")
        end)

        it("does not schedule when func_id is nil", function()
            local spawn_count = 0

            local scheduled = plugin.fire_session_end_hook(
                (nil :: string),
                {
                    session_id = "sess-1",
                    user_id = "user-1",
                    status = "idle",
                    reason = "disabled",
                },
                function(_fn)
                    spawn_count = spawn_count + 1
                end,
                function(_name, ...)
                    return nil, nil
                end
            )

            test.is_false(scheduled)
            test.eq(spawn_count, 0)
        end)

        it("does not schedule when func_id is empty string", function()
            local spawn_count = 0

            local scheduled = plugin.fire_session_end_hook(
                "",
                {
                    session_id = "sess-1",
                    user_id = "user-1",
                    status = "idle",
                    reason = "disabled",
                },
                function(_fn)
                    spawn_count = spawn_count + 1
                end,
                function(_name, ...)
                    return nil, nil
                end
            )

            test.is_false(scheduled)
            test.eq(spawn_count, 0)
        end)
    end)
    describe("plugin exit and recovery", function()
        -- The approval sessions of gate_fixtures.
        after_all(function() fx.cleanup() end)

        it("answers requests already in the inbox when the last start is refused", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Inbox refusal")
            local pending = {
                { topic = consts.PLUGIN_TOPICS.OPEN, data = { session_id = session_id,
                    conn_pid = "queued-open-caller", request_id = "queued-open" } },
                { topic = consts.PLUGIN_TOPICS.MESSAGE, data = { session_id = session_id,
                    conn_pid = "queued-message-caller", request_id = "queued-message",
                    data = { text = "waiting" } } }
            }
            local run = run_plugin_lifecycle(actor, session_id, nil, {},
                { status = "refused", error = "duplicate session" }, {
                    confirm_start = false, pending_on_exit = pending,
                    open_data = { session_id = session_id,
                        conn_pid = "first-caller", request_id = "first-open" }
                })
            local errors = {}
            for _, sent in ipairs(run.sent) do
                if sent.topic == consts.TOPICS.ERROR then errors[sent.payload.request_id] = sent end
            end
            test.eq(errors["first-open"].pid, "first-caller")
            test.eq(errors["queued-open"].pid, "queued-open-caller")
            test.eq(errors["queued-message"].pid, "queued-message-caller")
            test.eq(#pending, 0)
            cleanup_session_fixture(session_id, context_id)
        end)

        it("answers requests already in the inbox when the last session exits", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Inbox exit")
            local pending = {
                { topic = consts.PLUGIN_TOPICS.OPEN, data = { session_id = session_id,
                    conn_pid = "exit-open-caller", request_id = "exit-open" } },
                { topic = consts.PLUGIN_TOPICS.MESSAGE, data = { session_id = session_id,
                    conn_pid = "exit-message-caller", request_id = "exit-message",
                    data = { text = "waiting" } } }
            }
            local run = run_plugin_lifecycle(actor, session_id, nil, {},
                { status = "shutdown", intentional_exit = true }, {
                    pending_on_exit = pending,
                    open_data = { session_id = session_id,
                        conn_pid = "first-caller", request_id = "first-open" }
                })
            local errors = {}
            for _, sent in ipairs(run.sent) do
                if sent.topic == consts.TOPICS.ERROR then errors[sent.payload.request_id] = sent end
            end
            test.eq(errors["exit-open"].pid, "exit-open-caller")
            test.eq(errors["exit-message"].pid, "exit-message-caller")
            test.eq(#pending, 0)
            cleanup_session_fixture(session_id, context_id)
        end)

        it("announces SESSION_OPENED before the first upstream event", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Opened first")
            local run = run_start_through_session(actor, session_id, {}, "opened-first", "cancel")
            test.is_nil(run.error)
            local parent_pid = run.spawned_init.parent_pid
            local opened_at = nil
            local first_upstream_at = nil
            for index, sent in ipairs(run.sent) do
                if sent.pid == parent_pid then
                    if sent.topic == consts.TOPICS.SESSION_OPENED then
                        opened_at = opened_at or index
                    elseif string.sub(sent.topic, 1, #consts.TOPIC_PREFIXES.SESSION)
                        == consts.TOPIC_PREFIXES.SESSION then
                        first_upstream_at = first_upstream_at or index
                    end
                end
            end
            test.not_nil(opened_at)
            test.not_nil(first_upstream_at)
            test.is_true(opened_at < first_upstream_at)
            cleanup_session_fixture(session_id, context_id)
        end)

        it("confirms a session started by a message and reports its generated ID", function()
            local actor = security.actor()
            local token, token_err = start_tokens.pack({ agent = "test:agent" })
            test.is_nil(token_err)
            local run = run_plugin_lifecycle(actor, "unused", "message-start-hub", {
                { topic = consts.PLUGIN_TOPICS.MESSAGE, data = {
                    conn_pid = "message-start-caller", request_id = "message-start",
                    start_token = token, data = { text = "hello" }
                } }
            }, { status = "shutdown", intentional_exit = true }, { open = false })
            local opened = nil :: any
            for _, sent in ipairs(run.sent) do
                if sent.pid == "message-start-hub" and sent.topic == consts.TOPICS.SESSION_OPENED then
                    opened = sent.payload
                end
            end
            test.not_nil(opened)
            test.eq(opened.request_id, "message-start")
            test.eq(opened.session_id, run.spawned_init.session_id)
            test.eq(opened.active_session_ids[1], opened.session_id)
            local stored = session_repo.get(opened.session_id, actor:id())
            test.not_nil(stored)
            session_repo.delete(opened.session_id)
            context_repo.delete(stored.primary_context_id)
        end)

        it("does not confirm failed initialization and rejects queued requests", function()
            local actor = security.actor()
            for _, failure in ipairs({ "writer", "recovery" }) do
                local session_id, context_id = create_session_fixture(actor, "Start failure")
                if failure == "recovery" then
                    local session_writer, writer_err = writer.new(session_id)
                    test.is_nil(writer_err)
                    local set_ok, set_err = session_writer:set_context(
                        consts.CONTEXT_KEYS.CURRENT_CHECKPOINT_ID, uuid.v7())
                    test.is_nil(set_err)
                    test.is_true(set_ok)
                end
                local run = run_start_through_session(actor, session_id, {}, "failed-start-" .. failure,
                    "cancel", { pending_after_start = {
                        { topic = consts.PLUGIN_TOPICS.OPEN, data = { session_id = session_id,
                            conn_pid = "second-open-caller", request_id = "second-open" } },
                        { topic = consts.PLUGIN_TOPICS.MESSAGE, data = { session_id = session_id,
                            conn_pid = "waiting-caller", request_id = "waiting-message",
                            data = { text = "waiting" } } }
                    }, on_register = failure == "writer" and function()
                        session_repo.delete(session_id)
                    end or nil })
                local errors = {}
                for _, sent in ipairs(run.sent) do
                    if sent.topic == consts.TOPICS.SESSION_OPENED then
                        error("Failed initialization announced SESSION_OPENED")
                    end
                    if sent.topic == consts.TOPICS.ERROR then errors[sent.payload.request_id] = sent end
                end
                test.not_nil(errors["start-request"])
                test.not_nil(errors["second-open"])
                test.not_nil(errors["waiting-message"])
                test.eq(errors["start-request"].pid, "start-caller")
                test.eq(errors["second-open"].pid, "second-open-caller")
                test.eq(errors["waiting-message"].pid, "waiting-caller")
                test.contains(errors["start-request"].payload.message,
                    failure == "writer" and "Failed to create session writer"
                        or "Failed to recover pending calls")
                cleanup_session_fixture(session_id, context_id)
            end
        end)
        it("reports an initial agent load failure to session subscribers once as a start failure", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Initial agent failure")
            local _, config_err = session_repo.update_session_meta(session_id, { config = {
                agent_id = "app.process:initial_agent",
            } })
            test.is_nil(config_err)
            local reason = "Agent capability context is invalid: notes.scope expected declared context field, got extra"
            local original_agent_new = agent_context.new
            agent_context.new = function(agent_options)
                local ctx = original_agent_new(agent_options)
                ctx.load_agent = function() return nil, reason end
                return ctx
            end
            local ok, run = pcall(run_start_through_session, actor, session_id, {}, "failed-initial-agent",
                "cancel", { deliver_upstream = true })
            agent_context.new = original_agent_new
            cleanup_session_fixture(session_id, context_id)
            test.is_true(ok, tostring(run))

            local expected = "Failed to create session: Failed to load initial agent: " .. reason
            local session_topic = consts.TOPIC_PREFIXES.SESSION .. session_id
            local subscriber_errors = {}
            local start_error = nil :: any
            for _, sent in ipairs(run.sent) do
                test.is_false(sent.topic == consts.TOPICS.SESSION_OPENED)
                if sent.pid == "start-hub" and sent.topic == session_topic
                    and sent.payload.type == consts.UPSTREAM_TYPES.ERROR then
                    table.insert(subscriber_errors, sent.payload)
                elseif sent.topic == consts.TOPICS.ERROR and sent.payload.request_id == "start-request" then
                    start_error = sent
                end
            end
            test.eq(#subscriber_errors, 1, "session subscribers must receive exactly one error")
            test.eq(subscriber_errors[1].session_id, session_id)
            test.eq(subscriber_errors[1].code, consts.ERROR_CODES.SESSION_SPAWN)
            local subscriber_message = tostring(subscriber_errors[1].message)
            test.eq(subscriber_message, expected)
            test.is_nil((string.find(subscriber_message, "Send a new message to continue", 1, true)))
            test.not_nil(start_error)
            test.eq(start_error.pid, "start-caller")
            test.eq(start_error.payload.error, consts.ERROR_CODES.SESSION_SPAWN)
            test.eq(start_error.payload.message, expected)
        end)
        it("rejects queued requests when the initial status write fails", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Initial status failure")
            local original_update_meta = writer.update_meta
            writer.update_meta = function() return nil, "startup disk unavailable" end
            local run = run_start_through_session(actor, session_id, {}, "failed-initial-status",
                "cancel", { force_create = true, pending_after_start = {
                    { topic = consts.PLUGIN_TOPICS.OPEN, data = { session_id = session_id,
                        conn_pid = "second-open-caller", request_id = "second-open" } },
                    { topic = consts.PLUGIN_TOPICS.MESSAGE, data = { session_id = session_id,
                        conn_pid = "waiting-caller", request_id = "waiting-message",
                        data = { text = "waiting" } } }
                } })
            writer.update_meta = original_update_meta

            local errors = {}
            for _, sent in ipairs(run.sent) do
                test.is_false(sent.topic == consts.TOPICS.SESSION_OPENED)
                if sent.topic == consts.TOPICS.ERROR then errors[sent.payload.request_id] = sent end
            end
            test.not_nil(errors["start-request"])
            test.not_nil(errors["second-open"])
            test.not_nil(errors["waiting-message"])
            test.contains(errors["start-request"].payload.message, "startup disk unavailable")
            test.not_nil(run.spawned_init)
            test.eq(errors["start-request"].payload.error, consts.ERROR_CODES.SESSION_SPAWN)
            cleanup_session_fixture(session_id, context_id)
        end)

        it("answers every request queued before a refused start and never forwards to that pid", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Refused start", consts.STATUS.IDLE)
            local loser_pid = "refused-window-loser"
            local run = run_plugin_lifecycle(actor, session_id, "refused-window-hub", {
                { topic = consts.PLUGIN_TOPICS.OPEN, data = { session_id = session_id,
                    conn_pid = "second-open-caller", request_id = "second-open" } },
                { topic = consts.PLUGIN_TOPICS.MESSAGE, data = { session_id = session_id,
                    conn_pid = "message-caller", data = { text = "waiting" }, request_id = "waiting-message" } }
            }, { status = "refused", error = "duplicate session" }, {
                session_pid = loser_pid,
                confirm_start = false,
                open_data = { session_id = session_id, conn_pid = "first-open-caller", request_id = "first-open" }
            })

            local errors = {}
            local forwarded = {}
            for _, sent in ipairs(run.sent) do
                if sent.topic == consts.TOPICS.ERROR then
                    errors[sent.payload.request_id] = sent
                elseif sent.pid == loser_pid then
                    table.insert(forwarded, sent)
                end
            end
            test.not_nil(errors["first-open"])
            test.not_nil(errors["second-open"])
            test.not_nil(errors["waiting-message"])
            test.eq(errors["first-open"].pid, "first-open-caller")
            test.eq(errors["second-open"].pid, "second-open-caller")
            test.eq(errors["waiting-message"].pid, "message-caller")
            test.eq(#forwarded, 0)
            cleanup_session_fixture(session_id, context_id)
        end)

        it("routes requests queued during startup in arrival order after confirmation", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Queued start", consts.STATUS.IDLE)
            local session_pid = "queued-start-session"
            local run = run_plugin_lifecycle(actor, session_id, "queued-start-hub", {
                { topic = consts.PLUGIN_TOPICS.OPEN, data = { session_id = session_id,
                    conn_pid = "second-open-caller", request_id = "second-open" } },
                { topic = consts.PLUGIN_TOPICS.MESSAGE, data = { session_id = session_id,
                    conn_pid = "first-caller", data = { text = "first" }, request_id = "first-message" } },
                { topic = consts.PLUGIN_TOPICS.MESSAGE, data = { session_id = session_id,
                    conn_pid = "second-caller", data = { text = "second" }, request_id = "second-message" } },
                { topic = consts.TOPICS.SESSION_OPENED, data = { session_id = session_id, from_pid = session_pid } }
            }, { status = "shutdown", intentional_exit = true }, {
                session_pid = session_pid, confirm_start = false
            })

            local routed = {}
            for _, sent in ipairs(run.sent) do
                if sent.pid == session_pid and sent.topic == consts.TOPICS.MESSAGE then
                    table.insert(routed, sent.payload.data.text)
                end
            end
            test.eq(#routed, 2)
            test.eq(routed[1], "first")
            test.eq(routed[2], "second")
            local second_open_ack = nil :: any
            for _, sent in ipairs(run.sent) do
                if sent.pid == "queued-start-hub" and sent.topic == consts.TOPICS.SESSION_OPENED
                    and sent.payload.request_id == "second-open" then
                    second_open_ack = sent
                end
            end
            test.not_nil(second_open_ack)
            local confirmation_index = nil
            local first_route_index = nil
            for index, event in ipairs(run.trace) do
                if event.kind == "input" and event.topic == consts.TOPICS.SESSION_OPENED then
                    confirmation_index = index
                elseif event.kind == "send" and event.item.pid == session_pid
                    and event.item.topic == consts.TOPICS.MESSAGE and not first_route_index then
                    first_route_index = index
                end
            end
            test.not_nil(confirmation_index)
            test.not_nil(first_route_index)
            test.is_true((first_route_index or 0) > (confirmation_index or 0))
            cleanup_session_fixture(session_id, context_id)
        end)

        it("routes input to the active session process", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Single process", consts.STATUS.IDLE)
            local owner_pid = "single-session-owner"
            local owner = run_plugin_lifecycle(actor, session_id, "owner-hub", {
                { topic = consts.PLUGIN_TOPICS.MESSAGE, data = { session_id = session_id,
                    data = { text = "owner input" }, request_id = "owner-input" } }
            }, nil, { session_pid = owner_pid, cancel_plugin = true })
            test.is_nil(owner.error)
            local owner_input = nil :: any
            for _, sent in ipairs(owner.sent) do
                if sent.pid == owner_pid and sent.topic == consts.TOPICS.MESSAGE then
                    owner_input = sent.payload
                end
            end
            test.not_nil(owner_input)
            test.eq(owner_input.data.text, "owner input")
            cleanup_session_fixture(session_id, context_id)
        end)

        it("waits for a running owner, refuses the duplicate start at the deadline, and restarts after owner exit", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Single process", consts.STATUS.IDLE)
            local owner_pid = "live-session-owner"
            local live_owner = run_live_owner_through_plugin(actor, session_id, owner_pid)
            local status_before_loser = session_repo.get(session_id, actor:id()).status
            local owner_registered_before_loser = live_owner.registry.owner
            local owner_state_before_loser = coroutine.status(live_owner.owner_process.coroutine)
            local loser = run_start_through_session(actor, session_id, live_owner.registry,
                "single-session-loser", "cancel")
            local loser_status = loser.session_result and loser.session_result.status
            local owner_registered_after_loser = live_owner.registry.owner
            local owner_state_after_loser = coroutine.status(live_owner.owner_process.coroutine)
            local status_after_loser = session_repo.get(session_id, actor:id()).status

            local start_error = nil :: any
            local closed_event = false
            local opened_event = false
            local owner_touched = false
            for _, sent in ipairs(loser.sent) do
                if sent.pid == "start-caller" and sent.topic == consts.TOPICS.ERROR then
                    start_error = sent.payload
                elseif sent.pid == "start-hub" and sent.topic == consts.TOPICS.SESSION_OPENED then
                    opened_event = true
                elseif sent.pid == "start-hub" and sent.topic == consts.TOPICS.SESSION_CLOSED then
                    closed_event = true
                elseif sent.pid == owner_pid then
                    owner_touched = true
                end
            end
            local owner_received_input = false
            for _, sent in ipairs(live_owner.sent) do
                if sent.pid == owner_pid and sent.topic == consts.TOPICS.MESSAGE
                    and sent.payload.data.text == "owner keeps working" then
                    owner_received_input = true
                end
            end
            local owner_exit_ok = false
            if live_owner.owner_process and coroutine.status(live_owner.owner_process.coroutine) == "suspended" then
                owner_exit_ok = pcall(live_owner.exit_owner)
            end
            local owner_result = live_owner.owner_result()
            local owner_registry_after_exit = live_owner.registry.owner

            local restarted = run_start_through_session(actor, session_id, live_owner.registry,
                "single-session-restart", "finish")
            local restarted_status = restarted.session_result and restarted.session_result.status
            local restarted_intentional = restarted.session_result
                and restarted.session_result.intentional_exit
            live_owner.registry.owner = nil
            live_owner.restore()
            cleanup_session_fixture(session_id, context_id)

            test.eq(owner_registered_before_loser, owner_pid)
            test.eq(owner_state_before_loser, "suspended")
            test.eq(status_before_loser, consts.STATUS.RUNNING)
            test.eq(loser_status, "refused")
            test.eq(owner_registered_after_loser, owner_pid)
            test.eq(owner_state_after_loser, "suspended")
            test.eq(status_after_loser, status_before_loser)
            test.not_nil(start_error)
            test.eq(start_error.error, consts.ERROR_CODES.SESSION_SPAWN)
            test.eq(start_error.request_id, "start-request")
            test.contains(start_error.message, "already registered")
            test.is_false(opened_event)
            test.is_false(closed_event)
            test.is_false(owner_touched)
            -- The only scheduled work is the deadline of the wait for the owner.
            test.eq(#loser.scheduled, 1)
            test.is_true(owner_received_input)
            test.is_true(owner_exit_ok)
            test.eq((owner_result or {}).status, "shutdown")
            test.is_true((owner_result or {}).interrupted)
            test.is_nil(owner_registry_after_exit)
            test.is_nil(restarted.error)
            test.eq(restarted_status, "shutdown")
            test.is_true(restarted_intentional)
        end)

        it("reports non-duplicate registry failures with their actual error", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Registry error", consts.STATUS.IDLE)
            for _, failure in ipairs({
                { kind = "Internal", message = "registry unavailable" },
                { kind = "AlreadyExists", message = "pid already registered" }
            }) do
                local registry_error = setmetatable({
                    kind = function() return failure.kind end
                }, { __tostring = function() return failure.message end })
                mock("process.registry", {
                    register = function() return nil, registry_error end
                })
                local ok, err = pcall(session.run, { session_id = session_id, user_id = actor:id() })
                restore_mock("process.registry")
                test.is_false(ok)
                test.contains(tostring(err), failure.message)
                test.is_false(string.find(tostring(err), "already running", 1, true) ~= nil)
            end
            cleanup_session_fixture(session_id, context_id)
        end)

        it("announces idle then committed running state before receipt", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Startup order")
            local hub_pid = "startup-order-hub"
            local sent = {}
            local inbox = { case_receive = function(self) return self end }
            local events = { case_receive = function(self) return self end }
            local bus_done = {
                case_receive = function(self) return self end,
                send = function() return true end,
                receive = function() return nil end
            }
            local original_inbox = process.inbox
            local original_events = process.events
            local original_send = process.send
            local original_channel_new = channel.new
            local original_channel_select = channel.select
            local original_spawn = coroutine.spawn
            local selection = 0

            mock("process.inbox", function() return inbox end)
            mock("process.events", function() return events end)
            local bus_done_issued = false
            mock("channel.new", function(capacity)
                -- session.run creates bus_done once; a running turn creates its cancel channel.
                if capacity == nil and not bus_done_issued then
                    bus_done_issued = true
                    return bus_done
                end
                return original_channel_new(capacity)
            end)
            mock("coroutine.spawn", function(_fn) end)
            mock("process.send", function(pid, topic, payload)
                if pid == hub_pid then table.insert(sent, { topic = topic, payload = payload }) end
                return true, nil
            end)
            mock("channel.select", function()
                selection = selection + 1
                if selection == 1 then
                    return { ok = true, channel = inbox, value = plugin_message(consts.TOPICS.MESSAGE, {
                        data = { text = "first" }, request_id = "first"
                    }) }
                elseif selection == 2 then
                    return { ok = true, channel = events, value = { kind = process.event.CANCEL } }
                end
                return { ok = true, channel = bus_done, value = { error = nil } }
            end)

            local ok, result = pcall(session.run, { session_id = session_id, user_id = actor:id(),
                parent_pid = hub_pid, create = true })
            mock("process.inbox", original_inbox)
            mock("process.events", original_events)
            mock("process.send", original_send)
            mock("channel.new", original_channel_new)
            mock("channel.select", original_channel_select)
            mock("coroutine.spawn", original_spawn)

            cleanup_session_fixture(session_id, context_id)
            test.is_true(ok, tostring(result))
            test.eq(result.status, "shutdown")
            local session_topic = consts.TOPIC_PREFIXES.SESSION .. session_id
            local order = {}
            for _, event in ipairs(sent) do
                if event.topic == session_topic and event.payload.status then
                    table.insert(order, event.payload.status)
                elseif event.payload.type == consts.UPSTREAM_TYPES.RECEIVED then
                    table.insert(order, "received")
                end
            end
            test.eq(table.concat(order, ","), "idle,running,received")
        end)

        it("forwards the first input after creating a new session", function()
            local actor = security.actor()
            local first_id, first_context = create_session_fixture(actor, "Initial input")
            local initial = run_plugin_lifecycle(actor, first_id, nil, {
                { topic = consts.PLUGIN_TOPICS.MESSAGE,
                    data = { session_id = first_id, data = { text = "first" }, request_id = "first" } }
            }, { status = "shutdown", intentional_exit = true }, { open = false })
            test.is_nil(initial.error)
            test.is_nil(initial.spawned_init.initial_message)
            local first_message = nil :: any
            for _, sent in ipairs(initial.sent) do
                if sent.pid == initial.session_pid and sent.topic == consts.TOPICS.MESSAGE then
                    first_message = sent.payload
                end
            end
            test.not_nil(first_message)
            test.eq(first_message.data.text, "first")
            test.eq(first_message.request_id, "first")

            local second_id, second_context = create_session_fixture(actor, "Later input")
            local forwarded = run_plugin_lifecycle(actor, second_id, nil, {
                { topic = consts.PLUGIN_TOPICS.MESSAGE,
                    data = { session_id = second_id, data = { text = "second" }, request_id = "second" } }
            }, { status = "shutdown", intentional_exit = true })
            local message = nil :: any
            for _, sent in ipairs(forwarded.sent) do
                if sent.topic == consts.TOPICS.MESSAGE then message = sent.payload end
            end
            test.not_nil(message)
            test.eq(message.data.text, "second")
            test.eq(message.request_id, "second")
            cleanup_session_fixture(first_id, first_context)
            cleanup_session_fixture(second_id, second_context)
        end)

        it("starts a stopped session for a form answer without a client connection", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Wake stopped", consts.STATUS.IDLE)
            local run = run_plugin_lifecycle(actor, session_id, "wake-hub", {
                { topic = consts.PLUGIN_TOPICS.WAKE, data = { session_id = session_id, message_id = "answer-1" } }
            }, { status = "shutdown", intentional_exit = true }, { open = false })
            test.is_nil(run.error)
            test.not_nil(run.spawned_init)
            test.eq(run.spawned_init.session_id, session_id)
            test.is_nil(run.spawned_init.conn_pid)
            test.is_nil(run.spawned_init.create)
            for _, sent in ipairs(run.sent) do
                test.is_false(sent.pid == "wake-hub" and sent.topic == consts.TOPICS.ERROR)
            end
            cleanup_session_fixture(session_id, context_id)
        end)

        it("passes a form answer wake to a running session", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Wake running", consts.STATUS.IDLE)
            local run = run_plugin_lifecycle(actor, session_id, "wake-hub", {}, nil, {
                cancel_plugin = true,
                after_open = {
                    { topic = consts.PLUGIN_TOPICS.WAKE, data = { session_id = session_id, message_id = "answer-2" } }
                },
            })
            test.is_nil(run.error)
            local forwarded = nil :: any
            for _, sent in ipairs(run.sent) do
                if sent.pid == run.session_pid and sent.topic == consts.TOPICS.FORM_ANSWER then forwarded = sent.payload end
            end
            test.not_nil(forwarded)
            test.eq(forwarded.message_id, "answer-2")
            cleanup_session_fixture(session_id, context_id)
        end)

        it("starts a stopped session that still holds an unadmitted form answer", function()
            local actor = isolated_actor()
            local session_id, context_id = create_session_fixture(actor, "Resume answers", consts.STATUS.IDLE)
            add_pending_answer(session_id)
            local started = {}
            local run = run_plugin_lifecycle(actor, session_id, "resume-hub", {
                { topic = consts.PLUGIN_TOPICS.SCAN_ANSWERS, data = {} }
            }, nil, { open = false, cancel_plugin = true, on_spawn = function(init)
                table.insert(started, init.session_id)
            end })
            cleanup_session_fixture(session_id, context_id)
            test.is_nil(run.error)
            local found = false
            for _, id in ipairs(started) do
                if id == session_id then found = true end
            end
            test.is_true(found, "the session with the pending answer was started")
            test.is_nil(run.spawned_init.conn_pid)
        end)

        it("asks a running session that holds a pending answer to admit it again", function()
            local actor = isolated_actor()
            local session_id, context_id = create_session_fixture(actor, "Nudge running", consts.STATUS.IDLE)
            add_pending_answer(session_id)
            local run = run_plugin_lifecycle(actor, session_id, "nudge-hub", {}, nil, {
                cancel_plugin = true,
                after_open = { { topic = consts.PLUGIN_TOPICS.SCAN_ANSWERS, data = {} } },
            })
            cleanup_session_fixture(session_id, context_id)
            test.is_nil(run.error)
            local nudges = {} :: {any}
            for _, sent in ipairs(run.sent) do
                if sent.pid == run.session_pid and sent.topic == consts.TOPICS.FORM_ANSWER then
                    table.insert(nudges, sent.payload)
                end
            end
            test.eq(#nudges, 1)
            test.is_nil(nudges[1].message_id, "no id: the session looks for its pending answers")
        end)

        it("waits longer before restarting a session whose start with pending answers failed", function()
            local actor = isolated_actor()
            local keeper_id, keeper_context = create_session_fixture(actor, "Keeps the plugin", consts.STATUS.IDLE)
            local failing_id, failing_context = create_session_fixture(actor, "Fails to start", consts.STATUS.IDLE)
            add_pending_answer(failing_id)
            local resume = { topic = consts.PLUGIN_TOPICS.SCAN_ANSWERS, data = {} }
            local run = run_plugin_script(actor, "backoff-hub", {
                { topic = consts.PLUGIN_TOPICS.OPEN, data = { session_id = keeper_id } },
                resume,
                { exit = failing_id },
                resume,
                resume,
            })
            cleanup_session_fixture(keeper_id, keeper_context)
            cleanup_session_fixture(failing_id, failing_context)
            test.is_nil(run.error)
            local starts = 0
            for _, spawn in ipairs(run.spawned) do
                if spawn.session_id == failing_id then starts = starts + 1 end
            end
            test.eq(starts, 2, "skipped by the scan right after the failure, retried by the next")
        end)

        it("settles every session a stopped runtime left running, across pages, once, when it starts", function()
            -- The test's own actor (the call repair opens the session as it).
            -- The scan reads this test's sessions only, two per page, so
            -- more than one page of running sessions has to be settled.
            local actor = security.actor()
            local fixtures = {} :: {any}
            local stale_ids = {} :: {string}
            for index = 1, 5 do
                local session_id, context_id = create_session_fixture(actor, "Left running " .. index,
                    consts.STATUS.RUNNING)
                table.insert(fixtures, { session_id = session_id, context_id = context_id })
                table.insert(stale_ids, session_id)
            end
            local call_id = add_pending_call(stale_ids[1])
            local live_id, live_context = create_session_fixture(actor, "Still running", consts.STATUS.RUNNING)
            local idle_id, idle_context = create_session_fixture(actor, "Idle", consts.STATUS.IDLE)
            table.insert(fixtures, { session_id = live_id, context_id = live_context })
            table.insert(fixtures, { session_id = idle_id, context_id = idle_context })
            local own = {}
            for _, fixture in ipairs(fixtures) do own[fixture.session_id] = true end

            local original_list = session_repo.list_by_user_status
            local pages = {} :: {any}
            session_repo.list_by_user_status = function(user_id, status, _limit, opts)
                table.insert(pages, { status = status, after = opts and opts.after })
                local page, err = original_list(user_id, status, 2, opts)
                if not page then return nil, err end
                local mine = {}
                for _, session in ipairs(page.sessions) do
                    if own[session.session_id] then table.insert(mine, session) end
                end
                return { sessions = mine, has_more = page.has_more, next_cursor = page.next_cursor }
            end
            local original_pending = message_repo.list_sessions_with_pending_answers
            message_repo.list_sessions_with_pending_answers = function() return {} end
            mock("process.registry", {
                register = function() return true, nil end,
                lookup = function(name)
                    if name == consts.REGISTRY.SESSION .. live_id then return "live-pid" end
                    return nil
                end,
            })
            local run = run_plugin_lifecycle(actor, stale_ids[1], "stale-hub", {
                { topic = consts.PLUGIN_TOPICS.SCAN_ANSWERS, data = {} },
                { topic = consts.PLUGIN_TOPICS.SCAN_ANSWERS, data = {} },
            }, nil, { open = false, cancel_plugin = true })
            restore_mock("process.registry")
            session_repo.list_by_user_status = original_list
            message_repo.list_sessions_with_pending_answers = original_pending
            local stale_statuses = {} :: {any}
            local stale_interactions = {} :: {any}
            for _, session_id in ipairs(stale_ids) do
                local stored: any = session_repo.get(session_id)
                table.insert(stale_statuses, stored.status)
                table.insert(stale_interactions, stored.meta and stored.meta.interaction)
            end
            local call_status = message_repo.get(call_id).metadata.status
            local live_status = session_repo.get(live_id).status
            local idle_status = session_repo.get(idle_id).status
            for _, fixture in ipairs(fixtures) do
                cleanup_session_fixture(fixture.session_id, fixture.context_id)
            end

            test.is_nil(run.error)
            test.is_true(#pages >= 3, "five of this test's running sessions need three pages or more")
            test.eq(pages[1].status, consts.STATUS.RUNNING)
            test.is_nil(pages[1].after)
            test.not_nil(pages[2].after, "the next page starts after the last one")
            -- Idle, not failed: in the interaction model a failed session
            -- takes no input, and nothing would reopen it for the user.
            for index, status in ipairs(stale_statuses) do
                test.eq(status, consts.STATUS.IDLE, "Send works again in session " .. index)
                local interaction = stale_interactions[index]
                test.not_nil(interaction, "session " .. index .. " stores its interaction")
                test.is_true(interaction.can_send, "session " .. index .. " takes a message")
            end
            test.eq(call_status, consts.FUNC_STATUS.ERROR, "the interrupted call is settled")
            test.eq(live_status, consts.STATUS.RUNNING, "a live process still holds it")
            test.eq(idle_status, consts.STATUS.IDLE)

            -- Each stale session is reported once: the second scan does not
            -- settle again.
            local updates, errors = {}, {}
            for _, sent in ipairs(run.sent) do
                local payload = type(sent.payload) == "table" and sent.payload or {}
                if sent.pid == "stale-hub" and payload.session_id and own[payload.session_id]
                    and sent.topic == consts.TOPIC_PREFIXES.SESSION .. payload.session_id then
                    if payload.type == consts.UPSTREAM_TYPES.UPDATE then
                        updates[payload.session_id] = (updates[payload.session_id] or 0) + 1
                        test.eq(payload.status, consts.STATUS.IDLE)
                        test.is_true(payload.interaction.can_send)
                    elseif payload.type == consts.UPSTREAM_TYPES.ERROR then
                        errors[payload.session_id] = (errors[payload.session_id] or 0) + 1
                    end
                end
            end
            for _, session_id in ipairs(stale_ids) do
                test.eq(updates[session_id], 1, "once, not on every scan")
                test.eq(errors[session_id], 1)
            end
            test.is_nil(updates[live_id])
            test.is_nil(updates[idle_id])
        end)

        it("closes a turn a stopped runtime cut off with one boundary, which a later start does not repeat", function()
            local actor = security.actor()
            local original_lookup, original_plugin = state_service._lookup_session, state_service._lookup_plugin
            state_service._lookup_session = function() return nil end
            state_service._lookup_plugin = function() return nil end
            local session_id, context_id = create_session_fixture(actor, "Cut off", consts.STATUS.RUNNING)
            local artifact_id, session_writer = admitted_form(actor, session_id)
            -- Text and no call: only the boundary can show the turn did not finish.
            session_writer:add_message(consts.MSG_TYPE.ASSISTANT, "Let me check.")

            scan_for_stale_session(actor, session_id)
            test.eq(session_repo.get(session_id).status, consts.STATUS.IDLE)
            test.eq(recovery_boundaries(session_id), 1, "the scan closes the turn")
            test.eq(delivery_of(actor, artifact_id), "interrupted")

            run_start_through_session(actor, session_id, {}, "reopened-after-scan", "finish")
            test.eq(recovery_boundaries(session_id), 1, "the reopen adds none")
            test.eq(delivery_of(actor, artifact_id), "interrupted")

            state_service._lookup_session, state_service._lookup_plugin = original_lookup, original_plugin
            cleanup_session_fixture(session_id, context_id)
        end)

        it("keeps a stale session running when its boundary fails, so the next start writes it", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Boundary failed", consts.STATUS.RUNNING)
            local original_stop = message_repo.stop_with_input_rollback
            message_repo.stop_with_input_rollback = function() return nil, "disk full" end
            scan_for_stale_session(actor, session_id)
            message_repo.stop_with_input_rollback = original_stop
            test.eq(session_repo.get(session_id).status, consts.STATUS.RUNNING, "no idle status ahead of the boundary")
            test.eq(recovery_boundaries(session_id), 0)

            run_start_through_session(actor, session_id, {}, "start-writes-boundary", "finish")
            test.eq(recovery_boundaries(session_id), 1)
            cleanup_session_fixture(session_id, context_id)
        end)

        it("ignores a wake for a session this user does not have", function()
            local actor = security.actor()
            local unknown_id = uuid.v7()
            local run = run_plugin_lifecycle(actor, unknown_id, "wake-hub", {
                { topic = consts.PLUGIN_TOPICS.WAKE, data = { session_id = unknown_id, message_id = "answer-3" } }
            }, nil, { open = false, cancel_plugin = true })
            test.is_nil(run.error)
            test.is_nil(run.spawned_init)
        end)

        it("surfaces cancellation as failure and permits restart", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Cancelled", "running")
            local stop_messages = {
                { topic = consts.TOPICS.STOP_ESCALATION, data = { session_id = session_id,
                    from_pid = "plugin-lifecycle-session", stop_request_id = "cancel-stop" } },
                { topic = consts.TOPICS.STOP_ESCALATION, data = { session_id = session_id,
                    from_pid = "plugin-lifecycle-session", stop_request_id = "cancel-stop" } }
            }
            local run = run_plugin_lifecycle(actor, session_id, "test-hub", stop_messages,
                { error = "cancelled" })
            test.is_nil(run.error)
            test.eq(session_repo.get(session_id, actor:id()).status, consts.STATUS.FAILED)
            test.eq(run.cancelled, 0)
            test.not_nil(upstream_error(run, "test-hub"))

            local restarted = run_plugin_lifecycle(actor, session_id, "test-hub", {},
                { status = "shutdown", intentional_exit = true })
            test.is_nil(restarted.error)
            test.not_nil(restarted.spawned_init)
            cleanup_session_fixture(session_id, context_id)
        end)

        it("uses the persisted status column when resetting an inactive session", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Persisted status", "running")
            local run = run_plugin_lifecycle(actor, session_id, nil, {}, { status = "shutdown", intentional_exit = true })
            test.is_nil(run.error)
            test.not_nil(run.spawned_init.recovery_notice)
            test.eq(session_repo.get(session_id, actor:id()).status, consts.STATUS.IDLE)
            cleanup_session_fixture(session_id, context_id)
        end)

        it("escalates repeated stops only when their deadlines fire", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Escalation", "running")
            local stop_messages = {}
            for _ = 1, 3 do
                table.insert(stop_messages, { topic = consts.TOPICS.STOP_ESCALATION,
                    data = { session_id = session_id, from_pid = "plugin-lifecycle-session",
                        stop_request_id = "blocked-stop" } })
            end
            table.insert(stop_messages, { topic = consts.TOPICS.STOP_DEADLINE,
                data = { session_id = session_id, session_pid = "plugin-lifecycle-session",
                    stop_request_id = "blocked-stop", level = 1 } })
            table.insert(stop_messages, { topic = consts.TOPICS.STOP_DEADLINE,
                data = { session_id = session_id, session_pid = "plugin-lifecycle-session",
                    stop_request_id = "blocked-stop", level = 2 } })
            local run = run_plugin_lifecycle(actor, session_id, nil, stop_messages,
                { error = "terminated" })
            test.is_nil(run.error)
            test.eq(run.cancelled, 1)
            test.eq(run.terminated, 1)
            -- Terminated to enforce the user's Stop: stopped, not failed.
            test.eq(session_repo.get(session_id, actor:id()).status, consts.STATUS.IDLE)
            cleanup_session_fixture(session_id, context_id)
        end)

        it("recovers an interrupted approval batch at session start and does not replay its controls", function()
            local actor = security.actor()
            -- No stored agent: session.run then loads none.
            local ctx, op, batch = fx.crashed_batch({ session_id = fx.new_session({ config = {} }) })
            local result = run_session_until_cancel(actor, ctx.session_id)
            test.eq(result.status, "shutdown")
            test.eq(fx.recovery_summary(ctx, op, batch), APPROVAL_CRASHED)
            test.eq(fx.round_controls(ctx, op), "cancelled replayed=nil", "the start recovered the round without it")
        end)

        it("publishes what start recovery changed, then announces tool_approval and activity on open", function()
            -- The first session payload carries tool_approval (EE2-2712) and
            -- the cleared activity; recovery's updates reach the clients first.
            local actor = security.actor()
            local ctx = fx.crashed_batch({ session_id = fx.new_session({ config = {} }) })
            local sent = {}
            mock("process.send", function(pid, topic, payload)
                table.insert(sent, { pid = pid, topic = topic, payload = payload })
                return true, nil
            end)
            local ok, err = pcall(run_session_until_cancel, actor, ctx.session_id, nil, "approval-parent")
            restore_mock("process.send")
            if not ok then error(err) end
            local announced_at, recovered_at = nil, nil
            local announcement: any, recovered_payload: any = nil, nil
            for index, item in ipairs(sent) do
                local payload = item.payload
                if type(payload) == "table" and payload.type == "update" and payload.status == consts.STATUS.IDLE
                    and announced_at == nil then announced_at, announcement = index, payload end
                if type(payload) == "table" and payload.type == "tool_approval" and payload.call_id == "call-a"
                    and recovered_at == nil then recovered_at, recovered_payload = index, payload end
            end
            local announced = assert(announced_at, "the open announcement")
            local recovered = assert(recovered_at, "the recovered request is published")
            test.is_true(recovered < announced, "recovery's update first")
            test.eq(recovered_payload.approval.state, "interrupted")
            test.is_true(announcement.tool_approval.active)
            test.eq(#announcement.tool_approval.grants, 0)
            test.eq(announcement.activity, json.null, "nothing waits after recovery")
            test.is_true(announcement.activity_revision > 0)
        end)

        it("recovers an approval batch interrupted by a process exit after the start", function()
            local actor = security.actor()
            local base = fx.new_ctx({ live = 1, session_id = fx.new_session({ config = {} }) })
            assert(approval_repo.update_tool_approval(base.session_id, function() return base.config.tool_approval end))
            local ctx, op, batch
            run_session_until_cancel(actor, base.session_id, function()
                ctx, op, batch = fx.crashed_batch({ session_id = base.session_id })
            end)
            test.eq(fx.recovery_summary(ctx, op, batch), APPROVAL_CRASHED, "exit settlement recovered it")
            test.eq(fx.round_controls(ctx, op, true), "cancelled replayed=nil")
        end)

        it("recovers an interrupted approval batch on the plugin's failure path", function()
            local actor = security.actor()
            local ctx, op, batch = fx.crashed_batch()
            local run = run_plugin_lifecycle(actor, ctx.session_id, "approval-hub", {}, { error = "tool crashed" })
            test.is_nil(run.error)
            test.eq(session_repo.get(ctx.session_id, actor:id()).status, consts.STATUS.FAILED)
            test.eq(fx.recovery_summary(ctx, op, batch), APPROVAL_CRASHED)
            test.eq(fx.round_controls(ctx, op, true), "cancelled replayed=nil")
        end)

        it("recovers an interrupted approval batch after a Stop the plugin had to enforce", function()
            local actor = security.actor()
            local ctx, op, batch = fx.crashed_batch()
            local run = run_plugin_lifecycle(actor, ctx.session_id, "approval-stop-hub", {
                { topic = consts.TOPICS.STOP_ESCALATION, data = { session_id = ctx.session_id,
                    from_pid = "plugin-lifecycle-session", stop_request_id = "approval-stop" } },
                { topic = consts.TOPICS.STOP_DEADLINE, data = { session_id = ctx.session_id,
                    session_pid = "plugin-lifecycle-session", stop_request_id = "approval-stop", level = 1 } },
            }, { status = "shutdown", session_id = ctx.session_id, interrupted = true, intentional_exit = false })
            test.is_nil(run.error)
            test.eq(run.cancelled, 1, "the plugin enforced the Stop")
            test.eq(session_repo.get(ctx.session_id, actor:id()).status, consts.STATUS.IDLE)
            test.eq(fx.recovery_summary(ctx, op, batch), APPROVAL_CRASHED)
            test.eq(fx.round_controls(ctx, op, true), "cancelled replayed=nil")
        end)

        it("recovers an interrupted approval batch in the stale-running scan", function()
            local actor = security.actor()
            local ctx, op, batch = fx.crashed_batch()
            scan_for_stale_session(actor, ctx.session_id)
            test.eq(session_repo.get(ctx.session_id, actor:id()).status, consts.STATUS.IDLE)
            test.eq(fx.recovery_summary(ctx, op, batch), APPROVAL_CRASHED)
            test.eq(fx.round_controls(ctx, op, true), "cancelled replayed=nil")
        end)

        it("settles a Stop it had to enforce as idle with input, not as failed", function()
            -- The user stopped a turn whose model call outlives the stop
            -- deadline, so the plugin cancels the session process, which
            -- exits the way session.lua does on a cancel.
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Enforced Stop", "running")
            local call_id = add_pending_call(session_id)
            local stop_messages = {
                { topic = consts.TOPICS.STOP_ESCALATION, data = { session_id = session_id,
                    from_pid = "plugin-lifecycle-session", stop_request_id = "slow-stop" } },
                { topic = consts.TOPICS.STOP_DEADLINE, data = { session_id = session_id,
                    session_pid = "plugin-lifecycle-session", stop_request_id = "slow-stop", level = 1 } },
            }
            local run = run_plugin_lifecycle(actor, session_id, "stop-hub", stop_messages,
                { status = "shutdown", session_id = session_id, interrupted = true, intentional_exit = false })
            test.is_nil(run.error)
            test.eq(run.cancelled, 1)

            local stored: any = session_repo.get(session_id, actor:id())
            test.eq(stored.status, consts.STATUS.IDLE, "a user Stop is not a failure")
            test.is_true(stored.meta.interaction.can_send, "the next message is accepted")
            test.eq(message_repo.get(call_id).metadata.status, consts.FUNC_STATUS.ERROR,
                "the call the Stop cut off is settled")
            local update = nil :: any
            for _, sent in ipairs(run.sent) do
                local payload = type(sent.payload) == "table" and sent.payload or {}
                if sent.pid == "stop-hub" and payload.type == consts.UPSTREAM_TYPES.UPDATE and payload.status then
                    update = payload
                end
            end
            test.not_nil(update)
            test.eq(update.status, consts.STATUS.IDLE)
            test.is_true(update.interaction.can_send)
            test.is_nil(upstream_error(run, "stop-hub"), "a user Stop is not reported as an error")
            test.eq(recovery_boundaries(session_id), 0, "the boundary of a Stop is the one the Stop committed")
            cleanup_session_fixture(session_id, context_id)
        end)

        it("admits the answers of a Stop it had to enforce without starting a turn, then or later", function()
            -- An answer accepted during the stopped turn is still pending
            -- when the cancelled process exits (command_bus:fail flushes
            -- held input with phase "exit"). A Stop the session honours
            -- admits such answers with no turn, and so must this one.
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Enforced Stop answer", "running")
            local steering_id = uuid.v7()
            local _, steering_err = message_repo.create(steering_id, session_id, consts.MSG_TYPE.USER,
                "Also check the dates", { input = { state = "pending" } })
            test.is_nil(steering_err)
            local answer_id = add_pending_answer(session_id)
            local stop_messages = {
                { topic = consts.TOPICS.STOP_ESCALATION, data = { session_id = session_id,
                    from_pid = "plugin-lifecycle-session", stop_request_id = "answer-stop" } },
                { topic = consts.TOPICS.STOP_DEADLINE, data = { session_id = session_id,
                    session_pid = "plugin-lifecycle-session", stop_request_id = "answer-stop", level = 1 } },
            }
            local run = run_plugin_lifecycle(actor, session_id, "answer-stop-hub", stop_messages,
                { status = "shutdown", session_id = session_id, interrupted = true, intentional_exit = false })
            test.is_nil(run.error)
            test.eq(run.cancelled, 1)

            local pending_after: any = message_repo.list_pending_answers(session_id, 50)
            local answer: any = message_repo.get(answer_id)
            local steering: any = message_repo.get(steering_id)
            local stored: any = session_repo.get(session_id, actor:id())
            test.eq(#pending_after, 0, "nothing is left for a later session start to admit with a turn")
            test.is_nil(answer.metadata.session_form.pending, "the answer is admitted")
            test.eq(steering.metadata.input.state, "applied",
                "steering accepted before the answer stays ahead of it")
            test.eq(stored.status, consts.STATUS.IDLE)

            -- Clients see the answer received before the idle status, and no
            -- error: this is the Stop the user asked for.
            local received_at, idle_at = nil :: number?, nil :: number?
            for index, sent in ipairs(run.sent) do
                local payload = type(sent.payload) == "table" and sent.payload or {}
                if sent.pid == "answer-stop-hub" and payload.type == consts.UPSTREAM_TYPES.RECEIVED
                    and payload.message_id == answer_id then
                    received_at = received_at or index
                elseif sent.pid == "answer-stop-hub" and payload.type == consts.UPSTREAM_TYPES.UPDATE
                    and payload.status == consts.STATUS.IDLE then
                    idle_at = idle_at or index
                end
            end
            test.not_nil(received_at, "the answer is announced as received")
            test.not_nil(idle_at)
            test.is_true((received_at :: number) < (idle_at :: number))
            test.is_nil(upstream_error(run, "answer-stop-hub"))

            -- The plugin's next scan finds nothing to start the session for.
            local original_pending = message_repo.list_sessions_with_pending_answers
            message_repo.list_sessions_with_pending_answers = function(user_id, _limit, opts)
                local ids, err = original_pending(user_id, 1000, opts)
                if not ids then return nil, err end
                local mine = {}
                for _, id in ipairs(ids) do
                    if id == session_id then table.insert(mine, id) end
                end
                return mine
            end
            local original_list = session_repo.list_by_user_status
            session_repo.list_by_user_status = function() return { sessions = {} } end
            local started = {} :: {string}
            local later = run_plugin_lifecycle(actor, session_id, "answer-stop-hub", {
                { topic = consts.PLUGIN_TOPICS.SCAN_ANSWERS, data = {} }
            }, nil, { open = false, cancel_plugin = true, on_spawn = function(init)
                table.insert(started, init.session_id)
            end })
            message_repo.list_sessions_with_pending_answers = original_pending
            session_repo.list_by_user_status = original_list
            cleanup_session_fixture(session_id, context_id)

            test.is_nil(later.error)
            test.eq(#started, 0, "no unattended turn starts for the stopped turn's answer")
        end)

        it("invalidates resolved and superseded stop deadlines by request identity", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Stop identity", "running")
            local stop_messages = {
                { topic = consts.TOPICS.STOP_ESCALATION, data = { session_id = session_id,
                    from_pid = "plugin-lifecycle-session", stop_request_id = "stop-1" } },
                { topic = consts.TOPICS.STOP_ESCALATION, data = { session_id = session_id,
                    from_pid = "plugin-lifecycle-session", stop_request_id = "stop-2" } },
                { topic = consts.TOPICS.STOP_RESOLVED, data = { session_id = session_id,
                    from_pid = "plugin-lifecycle-session", stop_request_id = "stop-2" } },
                { topic = consts.TOPICS.STOP_DEADLINE, data = { session_id = session_id,
                    session_pid = "plugin-lifecycle-session", stop_request_id = "stop-1", level = 1 } }
            }
            local run = run_plugin_lifecycle(actor, session_id, nil, stop_messages,
                { status = "shutdown", intentional_exit = true })
            test.is_nil(run.error)
            test.eq(run.cancelled, 0)
            test.eq(run.terminated, 0)
            cleanup_session_fixture(session_id, context_id)
        end)

        it("does not start Stop supervision before the child commits Stop", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Uncommitted Stop", "running")
            local run = run_plugin_lifecycle(actor, session_id, nil, {}, { error = "cancelled" }, {
                after_open = {
                    { topic = consts.PLUGIN_TOPICS.COMMAND,
                        data = { session_id = session_id, data = { command = consts.COMMANDS.STOP } } }
                }
            })
            test.is_nil(run.error)
            test.eq(consts.get_config().on_session_end_func_id, "app:end_hook_capture")
            -- The test environment schedules one end hook; any extra coroutine is Stop supervision.
            test.eq(#run.scheduled - 1, 0)
            test.eq(run.cancelled, 0)
            test.eq(run.terminated, 0)
            cleanup_session_fixture(session_id, context_id)
        end)

        it("keeps Stop identity until resolution and ignores stale resolutions", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Stop identity", "running")
            local stop_ids = {}
            local function stop_id(sent, ordinal)
                local count = 0
                for _, item in ipairs(sent) do
                    if item.topic == consts.TOPICS.COMMAND
                        and item.payload.command == consts.COMMANDS.STOP then
                        count = count + 1
                        if count == ordinal then return item.payload.stop_request_id end
                    end
                end
                return nil
            end
            local after_open = {
                { topic = consts.PLUGIN_TOPICS.COMMAND,
                    data = { session_id = session_id, data = { command = consts.COMMANDS.STOP } } },
                { topic = consts.PLUGIN_TOPICS.COMMAND,
                    data = { session_id = session_id, data = { command = consts.COMMANDS.STOP } } },
                { topic = consts.TOPICS.STOP_ESCALATION, data = function(sent)
                    stop_ids[1], stop_ids[2] = stop_id(sent, 1), stop_id(sent, 2)
                    return { session_id = session_id, from_pid = "plugin-lifecycle-session",
                        stop_request_id = stop_ids[1], supervised = true }
                end },
                { topic = consts.PLUGIN_TOPICS.COMMAND,
                    data = { session_id = session_id, data = { command = consts.COMMANDS.STOP } } },
                { topic = consts.TOPICS.STOP_ESCALATION, data = function(sent)
                    stop_ids[3] = stop_id(sent, 3)
                    return { session_id = session_id, from_pid = "plugin-lifecycle-session",
                        stop_request_id = stop_ids[1], supervised = true }
                end },
                { topic = consts.TOPICS.STOP_RESOLVED, data = function()
                    return { session_id = session_id, from_pid = "plugin-lifecycle-session",
                        stop_request_id = stop_ids[1] }
                end },
                { topic = consts.PLUGIN_TOPICS.COMMAND,
                    data = { session_id = session_id, data = { command = consts.COMMANDS.STOP } } },
                { topic = consts.TOPICS.STOP_ESCALATION, data = function(sent)
                    stop_ids[4] = stop_id(sent, 4)
                    return { session_id = session_id, from_pid = "plugin-lifecycle-session",
                        stop_request_id = stop_ids[4], supervised = true }
                end },
                { topic = consts.TOPICS.STOP_RESOLVED, data = function()
                    return { session_id = session_id, from_pid = "plugin-lifecycle-session",
                        stop_request_id = stop_ids[1] }
                end },
                { topic = consts.TOPICS.STOP_DEADLINE, data = function()
                    return { session_id = session_id, session_pid = "plugin-lifecycle-session",
                        stop_request_id = stop_ids[4], level = 1 }
                end }
            }
            local run = run_plugin_lifecycle(actor, session_id, nil, {}, { error = "cancelled" },
                { after_open = after_open })
            test.is_nil(run.error)
            test.not_nil(stop_ids[1])
            test.eq(stop_ids[1], stop_ids[2])
            test.eq(stop_ids[1], stop_ids[3])
            test.not_nil(stop_ids[4])
            test.is_false(stop_ids[1] == stop_ids[4])
            test.eq(consts.get_config().on_session_end_func_id, "app:end_hook_capture")
            -- The test environment schedules one end hook; the other three are Stop deadlines.
            test.eq(#run.scheduled - 1, 3)
            test.eq(run.cancelled, 1)
            test.eq(run.terminated, 0)
            cleanup_session_fixture(session_id, context_id)
        end)

        it("rejects startup requests after the 256 pending slots fill", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Startup queue", "running")
            local requests = {}
            for index = 1, 256 do
                table.insert(requests, { topic = consts.PLUGIN_TOPICS.MESSAGE,
                    data = { session_id = session_id, conn_pid = "queue-caller",
                        request_id = "queued-" .. index, data = { text = "waiting" } } })
            end
            local run = run_plugin_lifecycle(actor, session_id, nil, requests,
                { status = "shutdown", intentional_exit = true }, { confirm_start = false })
            local full_error = nil
            for _, sent in ipairs(run.sent) do
                if sent.topic == consts.TOPICS.ERROR and sent.payload.request_id == "queued-256" then
                    full_error = sent
                end
            end
            test.is_nil(run.error)
            test.not_nil(full_error)
            test.eq(full_error.pid, "queue-caller")
            test.eq(full_error.payload.error, "SESSION_BUSY")
            test.contains(string.lower(full_error.payload.message), "full")
            cleanup_session_fixture(session_id, context_id)
        end)

        it("emits an error only for failed exits", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Failed exit", "running")
            local run = run_plugin_lifecycle(actor, session_id, "test-hub", {},
                { error = "tool crashed" })
            test.is_nil(run.error)
            local update = upstream_error(run, "test-hub")
            test.not_nil(update)
            test.eq(update.session_id, session_id)
            test.eq(update.code, "recovery_incomplete")
            test.contains(update.message, "tool crashed")
            test.contains(update.message, "Send a new message to continue")
            test.eq(session_repo.get(session_id, actor:id()).status, consts.STATUS.FAILED)
            cleanup_session_fixture(session_id, context_id)
        end)

        it("repairs calls on abnormal exit but skips a clean shutdown", function()
            local actor = security.actor()
            local clean_id, clean_context = create_session_fixture(actor, "Clean exit", "running")
            local clean_call = add_pending_call(clean_id)
            run_plugin_lifecycle(actor, clean_id, nil, {}, { status = "shutdown", intentional_exit = true })
            test.eq(message_repo.get(clean_call).metadata.status, consts.FUNC_STATUS.PENDING)

            local crashed_id, crashed_context = create_session_fixture(actor, "Abnormal exit", "running")
            local crashed_call = add_pending_call(crashed_id)
            run_plugin_lifecycle(actor, crashed_id, "test-hub", {}, nil)
            test.eq(message_repo.get(crashed_call).metadata.status, consts.FUNC_STATUS.ERROR)
            cleanup_session_fixture(clean_id, clean_context)
            cleanup_session_fixture(crashed_id, crashed_context)
        end)

        it("repairs pending calls before reopening without starting agent work", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Startup recovery", "running")
            local call_id = add_pending_call(session_id)
            local before = message_repo.count_by_session(session_id)
            local cancel_events = channel.new(1)
            local bus_done = {
                case_receive = function(self) return self end,
                send = function() return true end,
                receive = function() return nil end
            }
            local original_channel_new = channel.new
            local original_channel_select = channel.select
            local original_spawn = coroutine.spawn
            local selection = 0

            cancel_events:send({ kind = process.event.CANCEL })
            mock("process.events", function() return cancel_events end)
            local bus_done_issued = false
            mock("channel.new", function(capacity)
                -- session.run creates bus_done once; a running turn creates its cancel channel.
                if capacity == nil and not bus_done_issued then
                    bus_done_issued = true
                    return bus_done
                end
                return original_channel_new(capacity)
            end)
            mock("coroutine.spawn", function() end)
            mock("channel.select", function()
                selection = selection + 1
                if selection == 1 then
                    return { ok = true, channel = cancel_events,
                        value = { kind = process.event.CANCEL } }
                end
                return { ok = true, channel = bus_done, value = { error = nil } }
            end)
            local result = session.run({ session_id = session_id, user_id = actor:id() })
            mock("channel.select", original_channel_select)
            mock("coroutine.spawn", original_spawn)
            mock("channel.new", original_channel_new)
            test.eq(result.status, "shutdown")
            test.is_true(result.interrupted)
            test.eq(message_repo.count_by_session(session_id), before + 1, "recovery persists one interruption boundary")
            test.eq(message_repo.get(call_id).metadata.status, consts.FUNC_STATUS.ERROR)
            cleanup_session_fixture(session_id, context_id)
        end)

        it("recovers the unfinished tool call after a crash between persisted results", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Tool result crash", consts.STATUS.IDLE)
            local session_writer, writer_err = writer.new(session_id)
            test.is_nil(writer_err)
            local calls = {
                { id = "crash-call-one", type = consts.MSG_TYPE.FUNCTION, name = "one",
                    registry_id = "app:one", arguments = "{}" },
                { id = "crash-call-two", type = consts.MSG_TYPE.FUNCTION, name = "two",
                    registry_id = "app:two", arguments = "{}" }
            }
            local _, call_ids, add_err = session_writer:add_response("", {}, calls)
            test.is_nil(add_err)
            local ids = call_ids or {}
            local validated = {
                ["crash-call-one"] = { valid = true, name = "one", args = {}, registry_id = "app:one" },
                ["crash-call-two"] = { valid = true, name = "two", args = {}, registry_id = "app:two" }
            }
            local caller = {
                set_strategy = function() end,
                execute = function(_self, _context, tools)
                    return {
                        ["crash-call-one"] = { result = "first result", tool_call = tools["crash-call-one"] },
                        ["crash-call-two"] = { result = "second result", tool_call = tools["crash-call-two"] }
                    }
                end
            }
            local original_update = session_writer.update_message_meta :: any
            local result_updates = 0
            session_writer.update_message_meta = function(self, message_id, metadata)
                if metadata.status == consts.FUNC_STATUS.SUCCESS then
                    result_updates = result_updates + 1
                    if result_updates == 2 then error("simulated process crash") end
                end
                return original_update(self, message_id, metadata)
            end

            local ok, crash = pcall(message_handlers.process_tools, {
                session_id = session_id,
                config = {},
                writer = session_writer,
                reader = { get_full_context = function() return {}, nil end },
                upstream = { send_message_update = function() end }
            }, {
                tool_calls = calls,
                call_message_ids = ids,
                caller = caller,
                validated_tools = validated,
                message_id = "crash-user",
                agent = { id = "agent:test" }
            })

            test.is_false(ok)
            test.contains(tostring(crash), "simulated process crash")
            local first_before = message_repo.get(ids["crash-call-one"]).metadata.status
            local second_before = message_repo.get(ids["crash-call-two"]).metadata.status
            test.is_true((first_before == consts.FUNC_STATUS.SUCCESS
                and second_before == consts.FUNC_STATUS.PENDING)
                or (second_before == consts.FUNC_STATUS.SUCCESS
                and first_before == consts.FUNC_STATUS.PENDING))

            local restarted = run_start_through_session(actor, session_id, {}, "tool-crash-recovery", "cancel")
            test.is_nil(restarted.error)
            local first_after = message_repo.get(ids["crash-call-one"]).metadata
            local second_after = message_repo.get(ids["crash-call-two"]).metadata
            local outcomes = { first_after.status, second_after.status }
            test.is_true((outcomes[1] == consts.FUNC_STATUS.SUCCESS and outcomes[2] == consts.FUNC_STATUS.ERROR)
                or (outcomes[2] == consts.FUNC_STATUS.SUCCESS and outcomes[1] == consts.FUNC_STATUS.ERROR))
            local kept = first_after.status == consts.FUNC_STATUS.SUCCESS and first_after or second_after
            local recovered = first_after.status == consts.FUNC_STATUS.ERROR and first_after or second_after
            test.is_true(kept.result == "first result" or kept.result == "second result")
            test.eq(recovered.result, "interrupted, outcome unknown")
            cleanup_session_fixture(session_id, context_id)
        end)

        for _, scenario in ipairs({ "a crash", "a Stop it had to enforce" }) do
            it("starts the session at once for a message left waiting by " .. scenario, function()
                local actor = isolated_actor()
                local session_id, context_id = create_session_fixture(actor, "Waiting message", "running")
                local waiting_id = add_waiting_message(session_id)
                local enforced = scenario ~= "a crash"
                local script = enforced and {
                    { topic = consts.TOPICS.STOP_ESCALATION, data = { session_id = session_id,
                        from_pid = "plugin-lifecycle-session", stop_request_id = "slow-stop" } },
                    { topic = consts.TOPICS.STOP_DEADLINE, data = { session_id = session_id,
                        session_pid = "plugin-lifecycle-session", stop_request_id = "slow-stop", level = 1 } },
                } or {}
                local starts = {} :: {any}
                local at_restart = nil :: any
                local run = run_plugin_lifecycle(actor, session_id, "waiting-hub", script,
                    enforced and { status = "shutdown", interrupted = true, intentional_exit = false } or nil,
                    { on_spawn = function(init)
                        table.insert(starts, init)
                        if #starts == 2 then
                            at_restart = message_repo.get(waiting_id)
                            message_repo.admit_pending_answer(session_id, waiting_id)
                        end
                    end })
                cleanup_session_fixture(session_id, context_id)
                test.is_nil(run.error)
                test.eq(#starts, 2)
                test.eq(starts[2].session_id, session_id)
                test.eq(at_restart.metadata.input.state, "pending", "the started session admits it, with a turn")
            end)
        end

        it("surfaces a resultless crash and keeps the session recoverable", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Crash", "running")
            local run = run_plugin_lifecycle(actor, session_id, "test-hub", {}, nil)
            test.is_nil(run.error)
            test.eq(session_repo.get(session_id, actor:id()).status, consts.STATUS.FAILED)
            local error_update = upstream_error(run, "test-hub")
            test.not_nil(error_update)
            test.eq(error_update.session_id, session_id)
            local restarted = run_plugin_lifecycle(actor, session_id, nil, {
                { topic = consts.PLUGIN_TOPICS.MESSAGE,
                    data = { session_id = session_id, data = { text = "continue" },
                        request_id = "next-message" } }
            }, { status = "shutdown", intentional_exit = true }, { open = false })
            test.is_nil(restarted.error)
            test.not_nil(restarted.spawned_init.recovery_notice)
            test.is_nil(restarted.spawned_init.initial_message)
            local forwarded = nil :: any
            for _, sent in ipairs(restarted.sent) do
                if sent.pid == restarted.session_pid and sent.topic == consts.TOPICS.MESSAGE then
                    forwarded = sent.payload
                end
            end
            test.not_nil(forwarded)
            test.eq(forwarded.data.text, "continue")
            cleanup_session_fixture(session_id, context_id)
        end)

        for _, outcome in ipairs({ { status = "shutdown", intentional_exit = true }, { error = "write after deletion" } }) do
            it("releases a deleted owner's slot without a recovery notice after " .. (outcome.error or "finish"), function()
                local actor = security.actor()
                local session_id, context_id = create_session_fixture(actor, "Deleted session", "running")
                local run = run_plugin_lifecycle(actor, session_id, "test-hub", {{
                    topic = consts.PLUGIN_TOPICS.SHUTDOWN,
                    data = function() assert(session_repo.delete(session_id)); return {} end,
                }}, outcome)
                test.is_nil(run.error)
                test.is_nil(upstream_error(run, "test-hub"))
                local closed
                for _, sent in ipairs(run.sent) do
                    if sent.topic == consts.TOPICS.SESSION_CLOSED then closed = sent.payload end
                    test.is_true(not (sent.topic == consts.TOPIC_PREFIXES.SESSION .. session_id
                        and sent.payload.status == consts.STATUS.IDLE), "must not announce a deleted session as idle")
                end
                test.not_nil(closed)
                test.eq(closed.reason, "deleted")
                test.eq(#closed.active_session_ids, 0)
                cleanup_session_fixture(session_id, context_id)
            end)
        end

        it("leaves an intentional finish idle without an error", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Intentional finish", "running")
            local run = run_plugin_lifecycle(actor, session_id, "test-hub", {},
                { status = "shutdown", intentional_exit = true })
            test.is_nil(run.error)
            test.eq(session_repo.get(session_id, actor:id()).status, consts.STATUS.IDLE)
            test.is_nil(upstream_error(run, "test-hub"))
            cleanup_session_fixture(session_id, context_id)
        end)

        -- A client that leaves ends its sessions, and each exit stores a
        -- status. The session list orders by last_message_date, so the exit
        -- must not move it when no message is stored.
        for _, case in ipairs({
            { name = "an intentional finish", result = { status = "shutdown", intentional_exit = true },
                status = consts.STATUS.IDLE },
            { name = "a failed exit", result = { error = "crashed" }, status = consts.STATUS.FAILED },
        }) do
            it("keeps last_message_date when " .. case.name .. " stores the exit status", function()
                local actor = security.actor()
                local session_id, context_id = create_session_fixture(actor, "Exit recency", "running")
                assert(session_repo.update_session_meta(session_id, { last_message_date = 946684800 }))
                local before = assert(session_repo.get(session_id, actor:id()))
                local run = run_plugin_lifecycle(actor, session_id, "test-hub", {}, case.result)
                local after = assert(session_repo.get(session_id, actor:id()))
                cleanup_session_fixture(session_id, context_id)
                test.is_nil(run.error)
                test.eq(after.status, case.status)
                test.eq(after.last_message_date, before.last_message_date)
            end)
        end

        for _, scenario in ipairs({ "idle", "completed", "stop" }) do
            it("ends a gracefully shut down " .. scenario .. " session idle", function()
                local actor = security.actor()
                local session_id, context_id = create_session_fixture(actor,
                    "Graceful shutdown " .. scenario, consts.STATUS.IDLE)
                local run = run_graceful_shutdown(actor, session_id, scenario)
                test.is_nil(run.error)
                test.eq(run.session_result.status, "shutdown")
                test.is_true(run.session_result.intentional_exit)
                test.is_false(run.session_result.interrupted)
                test.eq(run.agent_steps, scenario == "completed" and 1 or 0)
                test.eq(session_repo.get(session_id, actor:id()).status, consts.STATUS.IDLE)
                test.is_nil(upstream_error(run, "shutdown-hub"))
                local closed = nil
                local stop_resolved = false
                for _, sent in ipairs(run.sent) do
                    if sent.topic == consts.TOPICS.SESSION_CLOSED then closed = sent.payload end
                    if sent.topic == consts.TOPICS.STOP_RESOLVED then stop_resolved = true end
                end
                test.eq(closed.reason, "completed")
                if scenario == "stop" then test.is_true(stop_resolved) end
                local history = message_repo.list_by_session(session_id, 20)
                local user_messages = {}
                for _, message in ipairs(history.messages) do
                    if message.type == consts.MSG_TYPE.USER then
                        user_messages[message.data] = true
                    end
                end
                if scenario ~= "idle" and not user_messages["completed input"] then
                    error("missing completed input: " .. json.encode(history.messages))
                end
                if scenario == "stop" then
                    test.is_true(user_messages["held input"])
                    local held_input = nil :: any
                    for _, message in ipairs(history.messages) do
                        if message.data == "held input" then held_input = message end
                    end
                    test.not_nil(held_input)
                    test.eq(held_input.metadata.input.state, "pending")
                end
                if scenario == "stop" then
                    test.eq(message_repo.get(run.pending_call_id).metadata.status,
                        consts.FUNC_STATUS.ERROR)
                end
                cleanup_session_fixture(session_id, context_id)
            end)
        end

        -- A page reload closes the user's last socket a fraction of a second
        -- before the new one opens, so the user hub tells the plugin
        -- "shutdown" and then "resume". Finishing a session is a Stop for its
        -- turn (the turn ends at the next boundary, unused steering stays
        -- pending, form answers wait for the next session start), so the
        -- plugin waits out a grace period for a client to return before it
        -- finishes anything.
        it("waits out a grace period before it finishes the sessions of a user with no client", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Disconnect grace", consts.STATUS.IDLE)
            local run = run_plugin_lifecycle(actor, session_id, "grace-hub", {
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN, data = {} },
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN_DEADLINE, data = { generation = 1 } },
            }, nil, { cancel_plugin = true })
            cleanup_session_fixture(session_id, context_id)
            test.is_nil(run.error)
            local finishes = finish_positions(run)
            test.eq(#finishes, 1)
            local deadline_at = input_position(run, consts.PLUGIN_TOPICS.SHUTDOWN_DEADLINE, 1)
            test.is_true(finishes[1] > deadline_at,
                "the session is finished when the grace period ends, not when the client leaves")
        end)

        it("does not finish a session when a client comes back within the grace period", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Reload grace", consts.STATUS.IDLE)
            local run = run_plugin_lifecycle(actor, session_id, "reload-hub", {
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN, data = {} },
                { topic = consts.PLUGIN_TOPICS.RESUME, data = {} },
                -- The deadline of the cancelled grace period may still arrive.
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN_DEADLINE, data = { generation = 1 } },
            }, nil, { cancel_plugin = true })
            cleanup_session_fixture(session_id, context_id)
            test.is_nil(run.error)
            test.eq(#finish_positions(run), 0, "a reload does not stop the session's turn")
        end)

        it("lets only the latest disconnect's grace period finish the sessions", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Two disconnects", consts.STATUS.IDLE)
            local run = run_plugin_lifecycle(actor, session_id, "twice-hub", {
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN, data = {} },
                { topic = consts.PLUGIN_TOPICS.RESUME, data = {} },
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN, data = {} },
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN_DEADLINE, data = { generation = 1 } },
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN_DEADLINE, data = { generation = 2 } },
            }, nil, { cancel_plugin = true })
            cleanup_session_fixture(session_id, context_id)
            test.is_nil(run.error)
            local finishes = finish_positions(run)
            test.eq(#finishes, 1)
            test.is_true(finishes[1] > input_position(run, consts.PLUGIN_TOPICS.SHUTDOWN_DEADLINE, 2),
                "the first disconnect's deadline is stale")
        end)

        it("ignores a grace period deadline that carries no matching generation", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Forged deadline", consts.STATUS.IDLE)
            local run = run_plugin_lifecycle(actor, session_id, "forged-hub", {
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN, data = {} },
                -- What a client could send through the relay carries no
                -- top-level generation.
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN_DEADLINE, data = { data = { generation = 1 } } },
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN_DEADLINE, data = { generation = 7 } },
            }, nil, { cancel_plugin = true })
            cleanup_session_fixture(session_id, context_id)
            test.is_nil(run.error)
            test.eq(#finish_positions(run), 0)
        end)

        it("still passes a form answer wake to a running session during the grace period", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Wake in grace", consts.STATUS.IDLE)
            local run = run_plugin_lifecycle(actor, session_id, "grace-wake-hub", {
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN, data = {} },
                { topic = consts.PLUGIN_TOPICS.WAKE, data = { session_id = session_id, message_id = "answer-grace" } },
            }, nil, { cancel_plugin = true })
            cleanup_session_fixture(session_id, context_id)
            test.is_nil(run.error)
            local forwarded = nil :: any
            for _, sent in ipairs(run.sent) do
                if sent.pid == run.session_pid and sent.topic == consts.TOPICS.FORM_ANSWER then forwarded = sent.payload end
            end
            test.not_nil(forwarded, "the session is still running and gets the wake-up")
            test.eq(forwarded.message_id, "answer-grace")
        end)

        -- The client of a disconnect whose grace period ran out connects
        -- again while the session is still finishing its turn. When it
        -- exits, a form answer it left pending is admitted at once instead of
        -- at the next periodic scan or session start.
        local function late_return_run(actor, session_id, messages, on_second_start)
            local starts = {} :: {any}
            local run = run_plugin_lifecycle(actor, session_id, "late-hub", messages,
                { status = "shutdown", intentional_exit = true }, { on_spawn = function(init)
                    table.insert(starts, init)
                    if #starts == 2 and on_second_start then on_second_start() end
                end })
            return run, starts
        end

        it("starts a session at once for the form answer it left pending when a client returned meanwhile", function()
            local actor = isolated_actor()
            local session_id, context_id = create_session_fixture(actor, "Late return", consts.STATUS.IDLE)
            local answer_id = add_pending_answer(session_id)
            local run, starts = late_return_run(actor, session_id, {
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN, data = {} },
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN_DEADLINE, data = { generation = 1 } },
                { topic = consts.PLUGIN_TOPICS.RESUME, data = {} },
            }, function()
                -- The restarted session admits the answer.
                message_repo.admit_pending_answer(session_id, answer_id)
            end)
            cleanup_session_fixture(session_id, context_id)
            test.is_nil(run.error)
            test.eq(#starts, 2, "the session is started again for the pending answer")
            test.eq(starts[2].session_id, session_id)
            test.is_nil(starts[2].conn_pid, "no client asked for it")
            test.is_nil(starts[2].create)
        end)

        it("starts no session for steering alone when a client returned meanwhile", function()
            local actor = isolated_actor()
            local session_id, context_id = create_session_fixture(actor, "Late return steering", consts.STATUS.IDLE)
            local _, steering_err = message_repo.create(uuid.v7(), session_id, consts.MSG_TYPE.USER,
                "Also check the dates", { input = { state = "pending" } })
            test.is_nil(steering_err)
            local run, starts = late_return_run(actor, session_id, {
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN, data = {} },
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN_DEADLINE, data = { generation = 1 } },
                { topic = consts.PLUGIN_TOPICS.RESUME, data = {} },
            })
            cleanup_session_fixture(session_id, context_id)
            test.is_nil(run.error)
            test.eq(#starts, 1, "unused steering stays pending, as after a Stop")
        end)

        it("starts no session for a pending answer while no client has returned", function()
            local actor = isolated_actor()
            local session_id, context_id = create_session_fixture(actor, "Still away", consts.STATUS.IDLE)
            add_pending_answer(session_id)
            local run, starts = late_return_run(actor, session_id, {
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN, data = {} },
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN_DEADLINE, data = { generation = 1 } },
            })
            cleanup_session_fixture(session_id, context_id)
            test.is_nil(run.error)
            test.eq(#starts, 1, "the next session start admits it")
        end)

        it("applies steering sent during a turn at the end of that turn when the page reloads mid-turn", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Reload steering", consts.STATUS.IDLE)
            local run = run_graceful_shutdown(actor, session_id, "reload")
            local steer: any = message_with_text(session_id, "steer during turn")
            local pending_inputs: any = message_repo.list_pending_inputs(session_id)
            local stored: any = session_repo.get(session_id, actor:id())
            cleanup_session_fixture(session_id, context_id)

            test.is_nil(run.error)
            test.not_nil(steer)
            test.eq(steer.metadata.input.state, "applied", "the steering is applied when the turn ends")
            test.eq(run.agent_steps, 2, "the turn continues for the steering")
            test.eq(#(pending_inputs or {}), 0)
            test.eq(stored.status, consts.STATUS.IDLE)
            test.is_true(stored.meta.interaction.can_send)
            test.eq(finish_sent(run), 0, "the session is not told to finish")
            test.is_false(run.finished, "the session process keeps running")
        end)

        it("admits a form answer accepted during a turn at the end of that turn when the page reloads mid-turn", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Reload answer", consts.STATUS.IDLE)
            local run = run_graceful_shutdown(actor, session_id, "reload_answer")
            local answer: any = message_repo.get(run.answer_id :: string)
            local pending_answers: any = message_repo.list_pending_answers(session_id, 10)
            local stored: any = session_repo.get(session_id, actor:id())
            cleanup_session_fixture(session_id, context_id)

            test.is_nil(run.error)
            test.is_nil(answer.metadata.session_form.pending, "the answer is admitted when the turn ends")
            test.eq(#pending_answers, 0)
            test.eq(run.agent_steps, 2, "a turn answers the answer")
            test.eq(stored.status, consts.STATUS.IDLE)
            test.eq(finish_sent(run), 0, "the session is not told to finish")
            test.is_false(run.finished, "the session process keeps running")
        end)

        it("lets the turn drain, steering included, before it finishes the session when no client returns", function()
            -- Retirement lets accepted work finish: the turn the plugin
            -- finishes applies the steering sent during it, then the session exits.
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Disconnect steering", consts.STATUS.IDLE)
            local run = run_graceful_shutdown(actor, session_id, "disconnect")
            local steer: any = message_with_text(session_id, "steer during turn")
            local stored: any = session_repo.get(session_id, actor:id())
            cleanup_session_fixture(session_id, context_id)

            test.is_nil(run.error)
            test.eq(finish_sent(run), 1)
            test.is_true(run.finished)
            test.is_true(run.session_result.intentional_exit)
            test.eq(run.agent_steps, 2, "the turn continues for the steering")
            test.eq(steer.metadata.input.state, "applied")
            test.eq(stored.status, consts.STATUS.IDLE)
        end)

        it("admits a form answer accepted during the turn before it finishes the session when no client returns", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Disconnect answer", consts.STATUS.IDLE)
            local run = run_graceful_shutdown(actor, session_id, "disconnect_answer")
            local answer: any = message_repo.get(run.answer_id :: string)
            local pending_answers: any = message_repo.list_pending_answers(session_id, 10)
            cleanup_session_fixture(session_id, context_id)

            test.is_nil(run.error)
            test.eq(finish_sent(run), 1)
            test.is_true(run.finished)
            test.eq(run.agent_steps, 2, "a turn answers the answer before the session exits")
            test.is_nil(answer.metadata.session_form.pending, "the answer is admitted")
            test.eq(#pending_answers, 0)
        end)

        -- A disconnect that outlasts the grace period finishes the session; a
        -- client that returns afterwards takes the finish back, and a session
        -- opened after the resume is not finished.
        it("finishes sessions on shutdown but not a session opened after resume", function()
            local actor = security.actor()
            local first_id, first_context = create_session_fixture(actor, "Before shutdown")
            local second_id, second_context = create_session_fixture(actor, "After resume")
            local pids = { [first_id] = "pre-shutdown-session", [second_id] = "post-resume-session" }
            local run = run_plugin_lifecycle(actor, first_id, nil, {
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN, data = {} },
                { topic = consts.PLUGIN_TOPICS.SHUTDOWN_DEADLINE, data = { generation = 1 } },
                { topic = consts.PLUGIN_TOPICS.RESUME, data = {} },
                { topic = consts.PLUGIN_TOPICS.OPEN, data = { session_id = second_id } },
            }, nil, {
                cancel_plugin = true,
                pid_for = function(init) return pids[init.session_id] end,
            })
            test.is_nil(run.error)
            test.eq((run.spawned_init :: any).session_id, second_id)
            local finished = {} :: {[string]: number}
            for _, sent in ipairs(run.sent) do
                if sent.topic == consts.TOPICS.FINISH_AND_EXIT then
                    finished[sent.pid] = (finished[sent.pid] or 0) + 1
                end
            end
            test.eq(finished["pre-shutdown-session"], 1)
            test.is_nil(finished["post-resume-session"])
            cleanup_session_fixture(first_id, first_context)
            cleanup_session_fixture(second_id, second_context)
        end)
    end)
    describe("plugin on_session_end hook", function()
        it("schedules the hook with provenance params when configured", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "End hook")
            local run = run_plugin_lifecycle(actor, session_id, nil, {},
                { status = "shutdown", intentional_exit = true })

            test.is_nil(run.error)
            test.eq(#run.scheduled, 1)
            local hook_task = run.scheduled[1]
            if type(hook_task) ~= "function" then error("session end hook was not scheduled") end
            hook_task()
            local history = message_repo.list_by_session(session_id, 10)
            local hook_payload = nil :: any
            for _, message in ipairs(history.messages) do
                if message.metadata and message.metadata.test_end_hook then
                    hook_payload = json.decode(message.data :: string)
                end
            end
            test.not_nil(hook_payload)
            test.eq(hook_payload.session_id, session_id)
            test.eq(hook_payload.user_id, actor:id())
            test.eq(hook_payload.status, consts.STATUS.IDLE)
            test.eq(hook_payload.reason, "completed")
            cleanup_session_fixture(session_id, context_id)
        end)

        it("sends the final status before the closed event", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Closed event")
            local run = run_plugin_lifecycle(actor, session_id, "test-hub", {},
                { status = "shutdown", intentional_exit = true })
            test.is_nil(run.error)
            local status_index = nil
            local closed_index = nil
            for index, sent in ipairs(run.sent) do
                if sent.pid == "test-hub" and sent.topic == consts.TOPIC_PREFIXES.SESSION .. session_id then
                    status_index = index
                    test.eq(sent.payload.status, consts.STATUS.IDLE)
                elseif sent.pid == "test-hub" and sent.topic == consts.TOPICS.SESSION_CLOSED then
                    closed_index = index
                end
            end
            test.not_nil(status_index)
            test.not_nil(closed_index)
            test.lt(status_index, closed_index)
            cleanup_session_fixture(session_id, context_id)
        end)

        it("repairs pending calls before reporting an unintentional exit", function()
            local actor = security.actor()
            local session_id, context_id = create_session_fixture(actor, "Failed hook exit", "running")
            local call_id = add_pending_call(session_id)
            local run = run_plugin_lifecycle(actor, session_id, nil, {},
                nil)
            test.is_nil(run.error)
            test.eq(message_repo.get(call_id).metadata.status, consts.FUNC_STATUS.ERROR)
            test.eq(session_repo.get(session_id, actor:id()).status, consts.STATUS.FAILED)
            cleanup_session_fixture(session_id, context_id)
        end)
    end)

    describe("Approval UI surfaces in the session plugin", function()
        local first, second
        local fixtures = {}
        before_all(function()
            wait_for_boot.run()
            first, second = uuid.v7(), uuid.v7()
            for _, session_id in ipairs({ first, second }) do
                local context_id = uuid.v7()
                assert(context_repo.create(context_id, "primary", "{}"))
                assert(session_repo.create(session_id, security.actor():id(), context_id, "Surfaces", "test", {}, {}))
                table.insert(fixtures, { session_id = session_id, context_id = context_id })
            end
        end)
        after_all(function()
            for _, fixture in ipairs(fixtures) do
                session_repo.delete(fixture.session_id)
                context_repo.delete(fixture.context_id)
            end
        end)

        it("records an enabled: true declaration after the open and replies on the session topic", function()
            local run = run_surfaces({ open(first, "conn-1"), declare(first, "conn-1") })
            local list = pushes(run, first)
            test.eq(#list, 1)
            test.eq(list[1], "script-pid-1:1")
            test.eq(run.monitors["conn-1"], 1)
            test.eq(#sent_to(run, "script-pid-1", consts.TOPICS.COMMAND), 0, "not forwarded")
            local replies = sent_to(run, "conn-1", consts.TOPIC_PREFIXES.SESSION .. first)
            test.eq(#replies, 1)
            test.eq(replies[1].type, consts.UPSTREAM_TYPES.COMMAND_RESPONSE)
            test.eq(replies[1].request_id, "req-declare")
            test.is_true(replies[1].success)
        end)

        it("answers a declaration whose connection can't be monitored as failed and records nothing", function()
            local run = run_surfaces({ open(first, "conn-1"), declare(first, "conn-1") }, "monitor failed")
            test.eq(#pushes(run, first), 0, "no surface is counted as live")
            local replies = sent_to(run, "conn-1", consts.TOPIC_PREFIXES.SESSION .. first)
            test.eq(#replies, 1)
            test.is_false(replies[1].success)
            test.eq(replies[1].code, "surface_unavailable")
        end)

        it("answers an attention declaration whose connection can't be monitored with its own code", function()
            local groups = {}
            for _, group in ipairs(attention_availability.GROUPS) do groups[group] = { available = true } end
            local attention = { topic = consts.PLUGIN_TOPICS.COMMAND, from = SURFACE_HUB, data = {
                session_id = first, conn_pid = "conn-1", request_id = "req-attention",
                data = { command = "attention_availability", availability = {
                    surface_id = "surface-1", revision = 1, groups = groups,
                } },
            } }
            local run = run_surfaces({ open(first, "conn-1"), attention }, "not allowed to monitor")
            local replies = sent_to(run, "conn-1", consts.TOPIC_PREFIXES.SESSION .. first)
            test.eq(#replies, 1)
            test.is_false(replies[1].success)
            test.eq(replies[1].code, "attention_connection_unmonitorable")
        end)

        it("records a declaration sent after a reopen of a live session", function()
            local run = run_surfaces({ open(first, "conn-1"), open(first, "conn-2"), declare(first, "conn-2") })
            test.eq(#run.spawned, 1, "the live session is reopened, not started again")
            local list = pushes(run, first)
            test.eq(#list, 1)
            test.eq(list[1], "script-pid-1:1")
        end)

        it("ignores tool_approval_ui on session_open, which the relay never forwards", function()
            local run = run_surfaces({ open(first, "conn-1", true), open(first, "conn-2", true) })
            test.eq(#pushes(run, first), 0, "no surface is declared by an open")
            test.is_nil(run.monitors["conn-1"])
            test.is_nil(run.monitors["conn-2"])
        end)

        it("refuses a surface command whose enabled is not a boolean and changes nothing", function()
            local run = run_surfaces({ open(first, "conn-1"), declare(first, "conn-1"),
                surface_command(first, "conn-1", 1, nil, "req-bad"),
                surface_command(first, "conn-1", "false", nil, "req-bad-2"),
                surface_command(first, "conn-1", nil, nil, "req-bad-3") })
            local list = pushes(run, first)
            test.eq(#list, 1, "only the valid declaration changed the set")
            test.eq(list[1], "script-pid-1:1")
            local replies = sent_to(run, "conn-1", consts.TOPIC_PREFIXES.SESSION .. first)
            test.eq(#replies, 4)
            for index = 2, 4 do
                test.is_false(replies[index].success)
                test.eq(replies[index].code, "invalid_surface_command")
            end
            test.is_nil(run.unmonitors["conn-1"])
        end)

        it("records a declaration from session_message runtime_context before stripping it", function()
            local run = run_surfaces({ open(first, "conn-1"),
                message_with(first, "conn-3", { tool_approval_ui = 1 }) })
            local list = pushes(run, first)
            test.eq(#list, 1)
            test.eq(list[1], "script-pid-1:1")
            local forwarded = sent_to(run, "script-pid-1", consts.TOPICS.MESSAGE)
            test.eq(#forwarded, 1)
            test.is_nil(forwarded[1].data.runtime_context, "runtime_context is still stripped")
            local order = {}
            for _, item in ipairs(run.sent) do
                if item.pid == "script-pid-1" then table.insert(order, item.topic) end
            end
            test.eq(order[1], SURFACES, "the set reaches the session before the message")
            test.eq(order[2], consts.TOPICS.MESSAGE)
        end)

        it("handles the withdrawal in the plugin and never forwards it", function()
            local run = run_surfaces({ open(first, "conn-1"), declare(first, "conn-1"), withdraw(first, "conn-1") })
            local list = pushes(run, first)
            test.eq(#list, 2)
            test.eq(list[2], "script-pid-1:0")
            test.eq(#sent_to(run, "script-pid-1", consts.TOPICS.COMMAND), 0, "not forwarded")
            test.eq(run.unmonitors["conn-1"], 1, "the monitor reference is released")
            local replies = sent_to(run, "conn-1", consts.TOPIC_PREFIXES.SESSION .. first)
            test.eq(#replies, 2)
            test.eq(replies[2].type, consts.UPSTREAM_TYPES.COMMAND_RESPONSE)
            test.eq(replies[2].request_id, "req-withdraw")
            test.is_true(replies[2].success)
        end)

        it("does not restore a withdrawn declaration on reopen, a later message or a process restart", function()
            local run = run_surfaces({
                open(second, "conn-keep"),
                open(first, "conn-1"),
                declare(first, "conn-1"),
                withdraw(first, "conn-1"),
                open(first, "conn-1"),
                message_with(first, "conn-1", { attention = { host_instance_id = "h" } }),
                session_exit(2),
                open(first, "conn-1"),
            })
            local list = pushes(run, first)
            test.eq(list[1], "script-pid-2:1")
            test.eq(list[2], "script-pid-2:0")
            test.eq(list[3], "script-pid-3:0", "the restarted process gets the set without it")
            test.eq(#list, 3, "the reopen and the message change nothing")
        end)

        it("restores a surface only through a new declaration", function()
            local run = run_surfaces({ open(first, "conn-1"), declare(first, "conn-1"), withdraw(first, "conn-1"),
                open(first, "conn-1"), declare(first, "conn-1") })
            local list = pushes(run, first)
            test.eq(list[#list], "script-pid-1:1")
        end)

        it("refuses a surface command and declarations from a process that is not the relay", function()
            local run = run_surfaces({
                open(first, "conn-1"),
                declare(first, "conn-1"),
                withdraw(first, "conn-1", "intruder-pid"),
                declare(first, "conn-2", "intruder-pid"),
                message_with(first, "conn-3", { tool_approval_ui = 1 }),
            })
            -- conn-3 came from the relay; the two intruder messages changed nothing.
            local list = pushes(run, first)
            test.eq(#list, 2)
            test.eq(list[1], "script-pid-1:1")
            test.eq(list[2], "script-pid-1:2")
            test.is_nil(run.unmonitors["conn-1"], "nothing was released")
            test.is_nil(run.monitors["conn-2"], "the intruder's connection is not tracked")
            test.eq(#sent_to(run, "conn-1", consts.TOPIC_PREFIXES.SESSION .. first), 1,
                "only the relay's declaration is answered; no reply to the intruder")
            test.eq(#sent_to(run, "conn-2", consts.TOPIC_PREFIXES.SESSION .. first), 0)
            test.eq(#sent_to(run, "script-pid-1", consts.TOPICS.COMMAND), 0)
        end)

        it("forwards approval decisions and revocations from the relay with its own user as sender_user_id", function()
            local run = run_surfaces({
                open(first, "conn-1"),
                { topic = consts.PLUGIN_TOPICS.COMMAND, from = SURFACE_HUB, data = { session_id = first,
                    conn_pid = "conn-1", request_id = "req-decide", data = { command = "tool_approval",
                        approval_id = "a1", decision = "approve", sender_user_id = "forged-user" } } },
                { topic = consts.PLUGIN_TOPICS.COMMAND, from = SURFACE_HUB, data = { session_id = first,
                    conn_pid = "conn-1", request_id = "req-revoke", data = { command = "tool_approval_grant_revoke",
                        grant_id = "g1", expected_revision = 1 } } },
            })
            local forwarded = sent_to(run, "script-pid-1", consts.TOPICS.COMMAND)
            test.eq(#forwarded, 2)
            for _, command in ipairs(forwarded) do
                test.eq(command.sender_user_id, security.actor():id(), command.command .. ": stamped, never the client value")
                test.eq(command.conn_pid, "conn-1")
            end
            test.eq(forwarded[1].request_id, "req-decide")
            test.eq(forwarded[2].request_id, "req-revoke")
        end)

        it("refuses approval decisions and revocations from a process that is not the relay and changes nothing", function()
            local run = run_surfaces({
                open(first, "conn-1"),
                { topic = consts.PLUGIN_TOPICS.COMMAND, from = "intruder-pid", data = { session_id = first,
                    conn_pid = "conn-1", request_id = "req-decide", data = { command = "tool_approval",
                        approval_id = "a1", decision = "approve" } } },
                { topic = consts.PLUGIN_TOPICS.COMMAND, from = "intruder-pid", data = { session_id = first,
                    conn_pid = "conn-1", request_id = "req-revoke", data = { command = "tool_approval_grant_revoke",
                        grant_id = "g1", expected_revision = 1 } } },
                -- Positive control: another command from the same process is
                -- forwarded as before.
                { topic = consts.PLUGIN_TOPICS.COMMAND, from = "intruder-pid", data = { session_id = first,
                    conn_pid = "conn-1", request_id = "req-model", data = { command = "model", name = "m" } } },
            })
            local forwarded = sent_to(run, "script-pid-1", consts.TOPICS.COMMAND)
            test.eq(#forwarded, 1, "only the control command reaches the session")
            test.eq(forwarded[1].command, "model")
            test.eq(#sent_to(run, "conn-1", consts.TOPIC_PREFIXES.SESSION .. first), 0, "no reply to the intruder")
        end)

        it("stamps sender_user_id only on commands the relay sent, also on those queued for the session start", function()
            local function agent_command(from: string, request_id: string, sender_user_id: string?): any
                return { topic = consts.PLUGIN_TOPICS.COMMAND, from = from, data = { session_id = first,
                    conn_pid = "conn-1", request_id = request_id,
                    data = { command = "agent", name = "app:other_agent", sender_user_id = sender_user_id } } }
            end
            local actor = assert(security.actor(), "the test needs a security actor")
            local actor_id = actor:id()
            local run = run_plugin_script(actor, SURFACE_HUB, {
                open(first, "conn-1"),
                agent_command(SURFACE_HUB, "queued-relay", "forged-user"),
                agent_command("intruder-pid", "queued-intruder", actor_id),
                { topic = consts.TOPICS.SESSION_OPENED, from = "script-pid-1",
                    data = { session_id = first, from_pid = "script-pid-1" } },
                agent_command(SURFACE_HUB, "live-relay", nil),
                agent_command("intruder-pid", "live-intruder", actor_id),
            })
            local stamped = {}
            for _, command in ipairs(sent_to(run, "script-pid-1", consts.TOPICS.COMMAND)) do
                stamped[#stamped + 1] = command.request_id .. "=" .. tostring(command.sender_user_id)
            end
            test.eq(table.concat(stamped, " "), string.format(
                "queued-relay=%s queued-intruder=nil live-relay=%s live-intruder=nil", actor_id, actor_id),
                "the relay's commands carry the plugin's user; other senders' carry none, not even a forged one")
        end)

        it("keeps the live set across a Session process restart while the connection stays open", function()
            local run = run_surfaces({
                open(second, "conn-keep"),
                open(first, "conn-1"),
                declare(first, "conn-1"),
                session_exit(2),
                open(first, "conn-other"),
            })
            local list = pushes(run, first)
            test.eq(list[1], "script-pid-2:1")
            test.eq(list[#list], "script-pid-3:1", "the new process gets the open connection's surface")
        end)

        it("drops the surfaces of a closed connection and shares its monitor with the broker count", function()
            local run = run_surfaces({
                open(second, "conn-keep"),
                open(first, "conn-1"),
                declare(first, "conn-1"),
                message_with(second, "conn-1", { tool_approval_ui = 1 }),
                withdraw(second, "conn-1"),
                { event = { kind = process.event.EXIT, from = "conn-1" } },
            })
            test.eq(run.monitors["conn-1"], 1, "one monitor for two declarations")
            test.eq(run.unmonitors["conn-1"], 1, "released once, when the last reference goes")
            local list = pushes(run, first)
            test.eq(list[#list], "script-pid-2:0")
        end)
    end)
end

return test.run_cases(define_tests)

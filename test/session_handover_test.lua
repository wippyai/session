local test = require('test')
local sql = require('sql')
local time = require('time')
local uuid = require('uuid')
local security = require('security')
local contexts = require('context_repo')
local sessions = require('session_repo')
local consts = require('consts')
local boot = require('wait_for_boot')

-- Only a hang reaches this: every wait ends on its condition.
local EVENT_DEADLINE = '30s'
-- Each plugin of these tests finishes its sessions soon after "shutdown".
local QUICK_GRACE = '200ms'

-- A new sign-in makes the relay replace the user hub. The old hub's Session
-- plugin keeps its sessions through the shutdown grace, and the new hub's
-- plugin may open one of them in that time.
local function define_tests()
    describe('Opening a session that another plugin still holds', function()
        local actor_id, session_id, context_id
        local plugins: {string} = {}
        local exited: {[string]: any} = {}

        local function receive(predicate, timeout, description): any
            local inbox, events, deadline = process.inbox(), process.events(), time.after(timeout)
            while true do
                local selected = channel.select({ inbox:case_receive(), events:case_receive(), deadline:case_receive() })
                assert(selected.ok and selected.channel ~= deadline, 'handover event deadline: ' .. tostring(description))
                if selected.channel == events then
                    exited[selected.value.from] = selected.value
                    if predicate('exit', selected.value) then return { topic = 'exit', data = selected.value } end
                else
                    local message = selected.value
                    local data = message:payload():data()
                    if predicate(message:topic(), data) then return { topic = message:topic(), data = data } end
                end
            end
        end

        local function start_plugin(timing): string
            local actor = security.new_actor(actor_id, {})
            local scope = security.new_scope():with(assert(security.policy('wippy.security:general')) :: security.Policy)
            local pid = assert(process.with_context({}):with_actor(actor):with_scope(scope)
                :spawn_monitored('app:handover_plugin_worker', 'app:processes', {
                    user_id = actor_id, user_hub_pid = process.pid(),
                    user_metadata = { reply_pid = process.pid(), timing = timing },
                }))
            table.insert(plugins, pid)
            return pid
        end

        -- Opens the session through a plugin and returns the outcome: the
        -- session-opened event or the start error, whichever comes first.
        local function open(plugin_pid: string, request_id: string, before_outcome: (() -> ())?): any
            assert(process.send(plugin_pid, consts.PLUGIN_TOPICS.OPEN,
                { session_id = session_id, conn_pid = process.pid(), request_id = request_id }))
            if before_outcome then before_outcome() end
            return receive(function(topic, data)
                return type(data) == 'table' and data.request_id == request_id
                    and (topic == consts.TOPICS.SESSION_OPENED or topic == consts.TOPICS.ERROR)
            end, EVENT_DEADLINE, 'open outcome ' .. request_id)
        end

        before_all(function() boot.run() end)
        before_each(function()
            actor_id, session_id, context_id = uuid.v7(), uuid.v7(), uuid.v7()
            plugins = {}
            local db = assert(sql.get('app:db'))
            local _, err = db:execute('INSERT INTO app_users (user_id) VALUES ($1)', {actor_id})
            db:release()
            assert(not err, tostring(err))
            assert(contexts.create(context_id, 'primary', '{}'))
            assert(sessions.create(session_id, actor_id, context_id, 'Session handover', 'test', {},
                { agent_id = 'app.process:initial_agent' }))
        end)
        after_each(function()
            for _, pid in ipairs(plugins) do
                if not exited[pid] then
                    assert(process.send(pid, consts.PLUGIN_TOPICS.SHUTDOWN, {}))
                    receive(function(topic, event) return topic == 'exit' and event.from == pid end,
                        EVENT_DEADLINE, 'plugin exit')
                end
            end
            local _, delete_err = sessions.delete(session_id)
            assert(not delete_err or delete_err == 'Session not found', tostring(delete_err))
            local _, context_err = contexts.delete(context_id)
            assert(not context_err or context_err == 'Context not found', tostring(context_err))
            local db = assert(sql.get('app:db'))
            local _, err = db:execute('DELETE FROM app_users WHERE user_id = $1', {actor_id})
            db:release()
            assert(not err, tostring(err))
        end)

        it('starts the session once the previous plugin lets it go', function()
            local previous = start_plugin({ shutdown_grace = '1s' })
            test.eq(open(previous, 'first-open').topic, consts.TOPICS.SESSION_OPENED)
            local current = start_plugin({ shutdown_grace = QUICK_GRACE })
            -- The previous plugin finishes the session when its grace ends, as
            -- the plugin of a replaced user hub does; the new start is refused
            -- before that and waits.
            local reopened = open(current, 'second-open', function()
                assert(process.send(previous, consts.PLUGIN_TOPICS.SHUTDOWN, {}))
            end)
            test.eq(reopened.topic, consts.TOPICS.SESSION_OPENED, tostring(reopened.data.message))
            test.eq(reopened.data.session_id, session_id)
        end)

        it('fails the start when the holder keeps the session past the wait', function()
            local previous = start_plugin({ shutdown_grace = QUICK_GRACE })
            test.eq(open(previous, 'first-open').topic, consts.TOPICS.SESSION_OPENED)
            local current = start_plugin({ shutdown_grace = QUICK_GRACE, handover = '300ms' })
            local started = time.now():unix_nano()
            local failed = open(current, 'second-open')
            local waited_ms = (time.now():unix_nano() - started) / 1000000
            test.eq(failed.topic, consts.TOPICS.ERROR)
            test.is_true(string.find(tostring(failed.data.message), 'already registered', 1, true) ~= nil,
                tostring(failed.data.message))
            -- The start waited for the holder before it failed.
            test.is_true(waited_ms >= 300, 'failed after ' .. tostring(waited_ms) .. ' ms, before the 300 ms wait')
        end)

        -- Each case queues one message: a second message for the same session
        -- would join the first one's running turn as steering, and a steering
        -- input does not start a turn of its own.
        for _, case in ipairs({
            { queued = 'before', loss = 'none' }, { queued = 'before', loss = 'config_off' },
            { queued = 'during', loss = 'none' }, { queued = 'during', loss = 'config_off' },
        }) do
            local queued, loss = case.queued, case.loss
            it('activates a message queued ' .. queued .. ' the wait with ' .. loss, function()
                local previous = start_plugin({ shutdown_grace = QUICK_GRACE })
                test.eq(open(previous, 'first-open').topic, consts.TOPICS.SESSION_OPENED)
                local current = start_plugin({ shutdown_grace = QUICK_GRACE, attention = true })
                assert(process.send(current, consts.PLUGIN_TOPICS.OPEN,
                    { session_id = session_id, conn_pid = process.pid(), request_id = 'reopen' }))
                local child = receive(function(topic) return topic == 'handover:child_ready' end,
                    EVENT_DEADLINE, 'refused child ready').data.pid
                local groups = {}
                for _, group in ipairs({ 'reads', 'ui_actions', 'visual_capture', 'context_control' }) do
                    groups[group] = { available = true }
                end
                local function declaration(revision)
                    return { surface_id = 'host-chat-1', revision = revision, groups = groups }
                end
                local function send_message(id)
                    assert(process.send(current, consts.PLUGIN_TOPICS.MESSAGE, {
                        session_id = session_id, conn_pid = process.pid(), request_id = id,
                        data = { text = id, runtime_context = { attention = {
                            host_instance_id = 'host-1', agent_actions_enabled = true, availability = declaration(1),
                        } } },
                    }))
                end
                local function barrier(id, revision)
                    assert(process.send(current, consts.PLUGIN_TOPICS.COMMAND, {
                        session_id = session_id, conn_pid = process.pid(), request_id = id,
                        data = { command = 'attention_availability', availability = declaration(revision) },
                    }))
                    local reply = receive(function(_, data) return type(data) == 'table' and data.request_id == id end,
                        EVENT_DEADLINE, 'declaration barrier').data
                    test.is_true(reply.success)
                end
                if queued == 'before' then
                    send_message(queued)
                    barrier('queued-before', 2)
                end
                assert(process.send(child, 'handover:start', {}))
                receive(function(topic) return topic == 'handover:waiting' end, EVENT_DEADLINE, 'handover wait')
                if queued == 'during' then send_message(queued) end
                -- The declaration changes after the message was queued; the
                -- replacement must activate it with the latest one.
                if loss == 'config_off' then
                    for group in pairs(groups) do groups[group] = { available = false, reason = 'config_off' } end
                end
                barrier('queued-during', 3)
                assert(process.send(previous, consts.PLUGIN_TOPICS.SHUTDOWN, {}))
                local replacement = receive(function(topic) return topic == 'handover:child_ready' end,
                    EVENT_DEADLINE, 'replacement child ready').data.pid
                test.is_true(replacement ~= child)
                assert(process.send(replacement, 'handover:start', {}))
                local activated = receive(function(topic, data)
                    return topic == 'handover:activated' and data.request_id == queued
                end, EVENT_DEADLINE, 'activation of ' .. queued).data
                test.not_nil(activated.snapshot)
                test.eq(activated.snapshot.conn_pid, (process.pid()))
                test.eq(activated.snapshot.groups.reads.available, loss == 'none')
                if loss ~= 'none' then test.eq(activated.snapshot.groups.reads.reason, loss) end
            end)
        end
    end)
end

return { run = test.run_cases(define_tests) }

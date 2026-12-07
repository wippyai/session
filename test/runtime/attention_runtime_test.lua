local test = require("test")
local uuid = require("uuid")
local time = require("time")
local hash = require("hash")
local consts = require("consts")
local fixtures = require("availability_test")
local wait_for_boot = require("wait_for_boot")

local workers = {}
local function spawn(entry, args)
    local pid = assert(process.spawn_monitored(entry, "app:processes", args))
    workers[#workers + 1] = pid
    return pid
end

local function receive(topic)
    local inbox, deadline = process.inbox(), time.after("10s")
    while true do
        local item = channel.select({ inbox:case_receive(), deadline:case_receive() })
        assert(item.channel ~= deadline, "Timed out waiting for " .. topic)
        if item.value:topic() == topic then return item.value:payload():data() end
    end
end

local function define_tests()
    describe("Attention with live processes", function()
        before_all(function() wait_for_boot.run() end)
        after_each(function()
            for _, pid in ipairs(workers) do process.terminate(pid) end
            workers = {}
        end)

        it("FR-024 FR-031 live command is relay-only and rejects stale revisions", function()
            local plugin = spawn("wippy.session.process:plugin", { user_id = uuid.v7(), user_hub_pid = process.pid() })
            local live, stale = fixtures.fixture("command_live.json"), fixtures.fixture("command_stale.json")
            local session_id = uuid.v7()
            local function command(value)
                local request_id = uuid.v7()
                assert(process.send(plugin, consts.PLUGIN_TOPICS.COMMAND, { session_id = session_id,
                    conn_pid = process.pid(), request_id = request_id, data = value.data }))
                local response = receive("session:" .. session_id)
                test.eq(response.request_id, request_id)
                return response
            end
            test.is_true(command(live).success)
            local response = command(stale)
            test.is_false(response.success)
            test.eq(response.code, "stale_attention_availability")
            test.eq(response.message, "Attention availability revision must increase")
            local invalid = { data = { command = "attention_availability", availability = { surface_id = "host-chat-1" } } }
            test.eq(command(invalid).code, "invalid_attention_availability")
            test.eq(command(stale).code, "stale_attention_availability")
            local attacker = spawn("app.runtime:attention_worker", { reply = process.pid() })
            local forged = fixtures.fixture("command_live.json").data
            forged.availability.revision = 100
            assert(process.send(attacker, "forge", { plugin = plugin, topic = consts.PLUGIN_TOPICS.COMMAND,
                payload = { session_id = session_id, conn_pid = process.pid(), request_id = uuid.v7(), data = forged } }))
            receive("forged")
            live.data.availability.revision = 3
            test.is_true(command(live).success, "non-relay revision 100 never replaced the relay's revision 2")
        end)

        for _, reason in ipairs({ "config_off", "actions_off", "capture_off", "disconnected" }) do
            it("S7.10 FR-029 settles once without timeout after " .. reason .. " and ignores late answers", function()
                local worker = spawn("app.runtime:attention_worker", { reply = process.pid(), fail_first = true })
                assert(process.send(worker, "bind", fixtures.fixture("declaration_full.json")))
                local runtime = receive("bound")
                local call_id = "call-1"
                local target = { snapshot_id = "snapshot", target_id = "target", host_instance_id = "host", mount_id = "mount",
                    generation = 1, path_digest = "sha256:" .. string.rep("a", 64), rect = { x = 1, y = 2, width = 3, height = 4 } }
                local args = { targets = { target } }
                if reason == "capture_off" then args.capture = { scope = "target", format = "image/png" } end
                local reply_topic = "session_ui_action_result:" .. hash.sha256(call_id)
                assert(process.send(worker, "request", { delivery_handle = runtime.delivery_handle,
                    registry_id = reason == "capture_off" and "wippy.agent.tools:ui_action_capture_visual" or "wippy.agent.tools:ui_action_confirm",
                    call_id = call_id, reply_topic = reply_topic, session_id = "s", host_instance_id = "host", args = args }))
                local action = receive("session_ui_action_request")
                test.eq(action.message_type, "request")
                test.is_true(receive("requested").success)
                local off = fixtures.fixture("declaration_full.json")
                for group, state in pairs(off.groups) do
                    if reason == "config_off" or reason == "disconnected" or group == "visual_capture"
                        or reason == "actions_off" and group == "ui_actions" then
                        state.available, state.reason = false, reason
                    end
                end
                if reason == "actions_off" then
                    off = fixtures.fixture("sequence_forced_loss_waiting_action.json").steps[6].availability
                end
                assert(process.send(worker, "loss", off))
                local result = receive(reply_topic)
                test.eq(result.status, "unavailable")
                test.eq(result.reason, reason)
                test.eq(result.in_reply_to_action_id, action.action_id)
                local lost = receive("lost")
                test.eq(lost.attempts, 2)
                test.eq(lost.ids[1], lost.ids[2])
                test.is_true(lost.retained)
                test.is_false(lost.pending)
                test.not_nil(lost.note)
                if reason == "actions_off" then
                    test.eq(lost.note, fixtures.fixture("sequence_forced_loss_waiting_action.json").expect.model_note)
                end
                assert(process.send(worker, "answer", { schema = "wippy.ui-action.v1", message_type = "result",
                    result_id = uuid.v7(), in_reply_to_action_id = action.action_id, request_id = call_id,
                    session_id = "s", host_instance_id = "host", completed_at = time.now():utc():format(time.RFC3339), status = "cancelled" }))
                local answer = receive("answered")
                test.is_true(answer.success)
                test.eq(answer.reason, "duplicate")
                test.eq(answer.attempts, 2)
            end)
        end
    end)
end

return test.run_cases(define_tests)

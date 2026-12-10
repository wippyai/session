local test = require("test")
local session = require("session")
local command_bus = require("command_bus")
local session_repo = require("session_repo")
local context_repo = require("context_repo")
local attention_availability = require("attention_availability")
local wait_for_boot = require("wait_for_boot")
local security = require("security")
local uuid = require("uuid")
local hash = require("hash")

local function message(topic, data, sender)
    return {
        topic = function() return topic end,
        payload = function() return { data = function() return data end } end,
        from = function() return sender end,
    }
end

local function run_control_race(sid, user_id, loss_at)
    local parent, worker, conn = "attention-parent", "attention-worker", "attention-connection"
    local call_id = "attention-control-race"
    local reply_topic = "session_attention_context_result:" .. hash.sha256(call_id)
    local ctx: any = nil
    local scheduled = {}
    local replies = {}
    local control: any = nil
    local done: any = nil
    local guard_result: any = nil
    local guard_calls, committed_calls, update_calls = 0, 0, 0
    local replies_at_loss: any = nil
    local inbox = { case_receive = function(self) return self end }
    local events = { case_receive = function(self) return self end }
    local bus_done = {
        case_receive = function(self) return self end,
        send = function(_, value) done = value; return true end,
        receive = function() return done end,
    }
    local original_bus_new = command_bus.new
    local original_channel_new = channel.new
    local original_update = session_repo.update_attention_context
    command_bus.new = function(context)
        ctx = context
        return original_bus_new(context)
    end
    -- Keep the real transaction and the callbacks installed by session.run.
    -- Only pause at the last check before commit to deliver an inbox event.
    session_repo.update_attention_context = function(id, enabled, revision, updated_by, owner_id, can_commit, committed)
        update_calls = update_calls + 1
        return original_update(id, enabled, revision, updated_by, owner_id, function()
            if loss_at == "before guard" then coroutine.yield(loss_at) end
            guard_calls = guard_calls + 1
            guard_result = can_commit()
            if loss_at == "after guard" then coroutine.yield(loss_at) end
            return guard_result
        end, function()
            committed_calls = committed_calls + 1
            committed()
        end)
    end
    mock("process.registry", { register = function() return true end })
    mock("process.inbox", function() return inbox end)
    mock("process.events", function() return events end)
    mock("process.send", function(pid, topic, payload)
        if pid == worker and topic == reply_topic then replies[#replies + 1] = payload end
        return true
    end)
    mock("channel.new", function(capacity)
        if capacity == nil then return bus_done end
        return original_channel_new(capacity)
    end)
    mock("coroutine.spawn", function(fn) scheduled[#scheduled + 1] = fn end)
    local selection = 0
    mock("channel.select", function()
        selection = selection + 1
        if selection == 1 then
            test.not_nil(ctx)
            -- The command bus context is the existing process-test fixture
            -- boundary. Install a browser turn without running a model call.
            ctx.config.agent_id = "attention-agent"
            local groups = {}
            for _, group in ipairs(attention_availability.GROUPS) do groups[group] = { available = true } end
            ctx.turn_state = { active = false, ui_action_runtime = { attention_snapshot = {
                browser = true, conn_pid = conn, revision = 1, groups = groups,
            } } }
            return { ok = true, channel = inbox, value = message("session_attention_context_request", {
                request_id = call_id, reply_topic = reply_topic,
                capability = assert(ctx.issue_attention_control("attention-agent", call_id)),
                session_id = sid, agent_id = "attention-agent", enabled = false, expected_revision = 1,
            }, worker) }
        elseif selection == 2 then
            test.eq(#scheduled, 2, "session.run schedules its bus and the control request")
            control = coroutine.create(scheduled[2])
            local ok, paused = coroutine.resume(control)
            test.is_true(ok, tostring(paused))
            test.eq(paused, loss_at, "the request must reach the real transaction's commit guard")
            return { ok = true, channel = inbox, value = message("attention_availability", {
                session_id = sid, conn_pid = conn, revision = 2,
                groups = attention_availability.off("config_off"),
            }, parent) }
        elseif selection == 3 then
            replies_at_loss = #replies
            local ok, err = coroutine.resume(control)
            test.is_true(ok, tostring(err))
            test.eq(coroutine.status(control), "dead")
            return { ok = true, channel = events, value = { kind = process.event.CANCEL } }
        end
        return { ok = true, channel = bus_done, value = { error = nil } }
    end)

    local ok, result = pcall(session.run, {
        session_id = sid, user_id = user_id, parent_pid = parent, create = true,
    })
    restore_mock("channel.select")
    restore_mock("coroutine.spawn")
    restore_mock("channel.new")
    restore_mock("process.send")
    restore_mock("process.events")
    restore_mock("process.inbox")
    restore_mock("process.registry")
    command_bus.new = original_bus_new
    session_repo.update_attention_context = original_update

    test.is_true(ok, tostring(result))
    return { replies = replies, replies_at_loss = replies_at_loss, guard_result = guard_result,
        guard_calls = guard_calls, committed_calls = committed_calls, update_calls = update_calls }
end

local function define_tests()
    describe("Session Attention control commit wiring", function()
        for _, loss_at in ipairs({ "before guard", "after guard" }) do
            it("settles an inbox availability loss " .. loss_at .. " against the real commit", function()
                wait_for_boot.run()
                local actor = security.actor()
                local sid, cid = uuid.v7(), uuid.v7()
                test.is_nil(select(2, context_repo.create(cid, "primary", "{}")))
                test.is_nil(select(2, session_repo.create(sid, actor:id(), cid, "Attention wiring", "test",
                    {}, { attention_context = { enabled = true } })))
                local ok, err = pcall(function()
                    local run = run_control_race(sid, actor:id(), loss_at)
                    local stored = assert(session_repo.get(sid, actor:id())).attention_context
                    test.eq(run.update_calls, 1)
                    test.eq(run.guard_calls, 1)
                    test.eq(#run.replies, 1, "exactly one terminal reply must settle the request")
                    local reply = run.replies[1]
                    test.eq(reply.request_id, "attention-control-race")
                    test.eq(reply.session_id, sid)
                    -- Mutation for both cases: replace the can_commit lambda
                    -- in session.run with function() return true end.
                    if loss_at == "before guard" then
                        test.is_false(run.guard_result)
                        test.eq(run.replies_at_loss, 1, "the inbox must settle the pending request before storage resumes")
                        test.eq(run.committed_calls, 0)
                        test.eq(reply.error, "ATTENTION_CONTEXT_UNAVAILABLE")
                        test.eq(reply.forced_reason, "config_off")
                        test.is_true(stored.enabled)
                        test.eq(stored.revision, 1)
                    else
                        test.is_true(run.guard_result)
                        test.eq(run.replies_at_loss, 0, "a reserved commit must settle with its storage result")
                        test.eq(run.committed_calls, 1)
                        test.is_nil(reply.error)
                        test.is_false(stored.enabled)
                        test.eq(stored.revision, 2)
                        test.eq(reply.attention_context.revision, stored.revision)
                        test.eq(stored.updated_by, "agent:attention-agent")
                    end
                end)
                session_repo.delete(sid)
                context_repo.delete(cid)
                test.is_true(ok, tostring(err))
            end)
        end
    end)
end

return { run_tests = test.run_cases(define_tests) }

local test = require("test")
local attention_control_runtime = require("attention_control_runtime")
local session = require("session")
local session_repo = require("session_repo")
local context_repo = require("context_repo")
local availability = require("attention_availability")
local wait_for_boot = require("wait_for_boot")
local security = require("security")
local uuid = require("uuid")

local function harness()
    local now = 1000
    local sequence = 0
    local updates = 0
    local runtime = attention_control_runtime.new({
        connection_id = "conn-1",
        new_id = function()
            sequence = sequence + 1
            return "grant-" .. sequence
        end,
        now = function()
            return now
        end,
    })
    local function update(enabled, expected_revision, agent_id)
        updates = updates + 1
        return {
            enabled = enabled,
            revision = expected_revision + 1,
            updated_at = "fixture-time",
            updated_by = "agent:" .. agent_id,
        }
    end
    return runtime, update, function(value)
        now = value
    end, function()
        return updates
    end
end

local function request(capability, overrides)
    local value = {
        request_id = "call-1",
        reply_topic = "session_attention_context_result:fixture",
        capability = capability,
        session_id = "session-1",
        agent_id = "agent-1",
        enabled = true,
        expected_revision = 0,
    }
    for key, item in pairs(overrides or {}) do
        value[key] = item
    end
    return value
end

local function expected(overrides)
    local value = {
        schema = "wippy.attention.session-control.v1",
        session_id = "session-1",
        agent_id = "agent-1",
        reply_topic = "session_attention_context_result:fixture",
    }
    for key, item in pairs(overrides or {}) do
        value[key] = item
    end
    return value
end

local function define_tests()
    describe("Attention Session control authority", function()
        for _, loss_at in ipairs({ "before guard", "after guard" }) do
            it("keeps availability loss " .. loss_at .. " consistent with the committed setting", function()
                wait_for_boot.run()
                local actor = security.actor()
                local sid, cid = uuid.v7(), uuid.v7()
                test.is_nil(select(2, context_repo.create(cid, "primary", "{}")))
                test.is_nil(select(2, session_repo.create(sid, actor:id(), cid, "Attention commit race", "test",
                    {}, { attention_context = { enabled = true } })))
                local ok, err = pcall(function()
                    local pending = { sender = "worker", reply_topic = "reply", request_id = "call",
                        snapshot = { conn_pid = "conn", groups = {} } }
                    for _, group in ipairs(availability.GROUPS) do pending.snapshot.groups[group] = { available = true } end
                    local replies, guard_called = {}, false
                    local function send(_, _, response) replies[#replies + 1] = response end
                    local function withdraw()
                        availability.reduce(pending.snapshot, "conn", availability.off("config_off"))
                        session.withdraw_attention_controls({ pending }, sid, send)
                    end
                    if loss_at == "before guard" then withdraw() end
                    local value, update_err = session_repo.update_attention_context(sid, false, 1, "agent:agent", nil,
                        function()
                            guard_called = true
                            local allowed = session.reserve_attention_control(pending)
                            -- Inject the inbox event after its final check, before
                            -- the real commit and the committed callback.
                            if loss_at == "after guard" then withdraw() end
                            return allowed
                        end,
                        function() pending.committed = true end)
                    if not pending.terminal then
                        pending.terminal = true
                        send(nil, nil, { attention_context = value, error = update_err })
                    end
                    test.is_true(guard_called)
                    test.eq(#replies, 1)
                    local stored = assert(session_repo.get(sid, actor:id()))
                    if loss_at == "before guard" then
                        test.eq(replies[1].error, "ATTENTION_CONTEXT_UNAVAILABLE")
                        test.is_true(stored.attention_context.enabled)
                        test.eq(stored.attention_context.revision, 1)
                        test.is_nil(pending.committed)
                    else
                        test.is_false(stored.attention_context.enabled)
                        test.eq(stored.attention_context.revision, 2)
                        test.is_nil(replies[1].error)
                        test.eq(replies[1].attention_context.revision, 2)
                        test.is_true(pending.committed)
                    end
                end)
                session_repo.delete(sid)
                context_repo.delete(cid)
                test.is_true(ok, tostring(err))
            end)
        end
        it("consumes one grant and replays an exact duplicate once without another update", function()
            local runtime, update, _, update_count = harness()
            local capability = attention_control_runtime.issue(runtime, {
                session_id = "session-1",
                agent_id = "agent-1",
                request_id = "call-1",
            })
            local first = attention_control_runtime.handle(runtime, request(capability), "worker-1", expected(), update)
            local repeated = attention_control_runtime.handle(runtime, request(capability), "worker-1", expected(), update)

            test.eq(first.attention_context.revision, 1)
            test.eq(repeated.attention_context.revision, 1)
            test.eq(update_count(), 1)
        end)

        it("rejects a changed duplicate and a replay from another sender", function()
            local runtime, update, _, update_count = harness()
            local capability = attention_control_runtime.issue(runtime, {
                session_id = "session-1",
                agent_id = "agent-1",
                request_id = "call-1",
            })
            attention_control_runtime.handle(runtime, request(capability), "worker-1", expected(), update)

            local changed = attention_control_runtime.handle(runtime,
                request(capability, { enabled = false }), "worker-1", expected(), update)
            local wrong_sender = attention_control_runtime.handle(runtime,
                request(capability), "worker-2", expected(), update)

            test.eq(changed.error, "ATTENTION_CONTEXT_REQUEST_CONFLICT")
            test.eq(wrong_sender.error, "ATTENTION_CONTEXT_REQUEST_CONFLICT")
            test.eq(update_count(), 1)
        end)

        it("rejects wrong Session, stale agent, expiry, and connection replacement", function()
            local runtime, update, set_now, update_count = harness()
            local capability = attention_control_runtime.issue(runtime, {
                session_id = "session-1",
                agent_id = "agent-1",
                request_id = "call-1",
            })
            test.eq(attention_control_runtime.handle(runtime,
                request(capability), "worker-1", expected({ session_id = "other" }), update).error,
                "ATTENTION_CONTEXT_SESSION_STALE")
            test.eq(attention_control_runtime.handle(runtime,
                request(capability), "worker-1", expected({ agent_id = "other" }), update).error,
                "ATTENTION_CONTEXT_AGENT_STALE")

            set_now(1030)
            test.eq(attention_control_runtime.handle(runtime,
                request(capability), "worker-1", expected(), update).error,
                "ATTENTION_CONTEXT_AUTHORITY_STALE")

            local fresh = attention_control_runtime.issue(runtime, {
                session_id = "session-1",
                agent_id = "agent-1",
                request_id = "call-1",
            })
            attention_control_runtime.set_connection(runtime, "conn-2")
            test.eq(attention_control_runtime.handle(runtime,
                request(fresh), "worker-1", expected(), update).error,
                "ATTENTION_CONTEXT_AUTHORITY_STALE")
            test.eq(update_count(), 0)
        end)
    end)
end

return test.run_cases(define_tests)

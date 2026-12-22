local test = require("test")
local time = require("time")
local json = require("json")
local funcs = require("funcs")
local security = require("security")
local process = require("process")
local consts = require("consts")
local approval_gate = require("approval_gate")
local approval_repo = require("approval_repo")
local approval_events = require("approval_events")
local approval_commands = require("approval_commands")
local activation = require("activation")
local wait_for_boot = require("wait_for_boot")
local fx = require("gate_fixtures")

-- A request no chat window can show goes to the bound approval_delivery
-- function; wippy.session.approval:decide decides it as the session owner;
-- the gate tells the deliverer how each delivered request settled.

local MARKED, PLAIN = fx.MARKED, fx.PLAIN
local ACTION = "app.approval:action_tool"
local DELIVERY = "app.approval:delivery_target"
local DECIDE = "wippy.session.approval:decide"
local new_ctx, round, row = fx.new_ctx, fx.round, fx.row
local launches, has_continue, records_by_call = fx.launches, fx.has_continue, fx.records_by_call
local start, finish, pending = fx.start, fx.finish, fx.pending

-- Records every delivery call and answers with `answer` (default delivered).
local function deliveries(answer: any?): any
    local calls = {}
    approval_gate._deliver_call = function(func_id, payload)
        calls[#calls + 1] = { func_id = func_id, payload = payload }
        if type(answer) == "function" then return answer(payload) end
        return answer or { delivered = true }, nil
    end
    return calls
end

local function events_of(calls: any, event: string): {any}
    local out = {}
    for _, call in ipairs(calls) do
        if call.payload.event == event then out[#out + 1] = call.payload end
    end
    return out
end

-- Calls the public decide function as `actor_id` (default the test actor),
-- then plays the session inbox: the topic it sends wakes the gate.
-- The test process stands in for the running session process, which
-- decide requires and wakes.
local function as_running_session(ctx: any)
    process.registry.register(consts.REGISTRY.SESSION .. ctx.session_id)
end

local function decide(ctx: any, requested: any, decision: string, actor_id: string?, request_id: string?): (any, any)
    if not ctx.registered then
        as_running_session(ctx)
        ctx.registered = true
    end
    local executor = funcs.new()
    if actor_id then executor = assert(executor:with_actor(security.new_actor(actor_id))) end
    local result, err = executor:call(DECIDE, {
        session_id = ctx.session_id,
        approval_id = requested.approval_id,
        decision = decision,
        intent_digest = requested.intent_digest,
        expected_revision = requested.revision,
        request_id = request_id or ("inbox-" .. requested.approval_id),
    })
    ctx.approval_wake:notify("decision")
    return result, err
end

local function code_of(err: any): any
    test.not_nil(err, "the decision is refused")
    local details = err:details()
    return type(details) == "table" and details.code or nil
end

local function requested_for(calls: any, n: number): {any}
    for _ = 1, 200 do
        local found = events_of(calls, "requested")
        if #found >= n then return found end
        time.sleep("20ms")
    end
    error("the gate delivered no request")
end

local function define_tests()
    describe("Tool approval delivery when no chat window can show the card", function()
        local saved = {}
        before_all(function()
            wait_for_boot.run()
            saved.delivery = consts._approval_delivery
            saved.now = activation._now
        end)
        before_each(function()
            consts._approval_delivery = function() return DELIVERY end
        end)
        after_each(function()
            consts._approval_delivery = saved.delivery
            approval_gate._deliver_call = nil
            activation._now = saved.now
        end)
        after_all(function() fx.cleanup() end)

        it("keeps today's behaviour when no delivery function is bound", function()
            consts._approval_delivery = function() return "" end
            local calls = deliveries()
            local ctx, captured = new_ctx({ live = 0 })
            local op, batch = round(ctx, { { id = "call-1", registry_id = MARKED, args = { customer_id = "c_1" } } })
            local result, err = finish(start(ctx, op))
            test.is_nil(err)
            test.eq(#calls, 0, "nothing is delivered")
            test.eq(launches(op.caller), 0)
            test.eq(records_by_call(ctx.session_id, batch.batch_id)["call-1"].state, "unavailable")
            test.eq(captured.notices[1].code, "tool_approval_unavailable")
            test.eq(captured.notices[1].message, approval_events.NOTICE.UNAVAILABLE.message)
            test.is_false(has_continue(result))
        end)

        it("delivers the request with its card and deadline, and an owner's approval runs the call", function()
            local calls = deliveries()
            local ctx, captured = new_ctx({ live = 0 })
            local op, batch = round(ctx, {
                { id = "call-1", registry_id = ACTION, name = "manage_issues", args = { action = "delete_issue", id = "7" } },
            })
            local handle = start(ctx, op)
            local requested = requested_for(calls, 1)[1]
            test.eq(requested.session_id, ctx.session_id)
            test.not_nil(requested.expires_at)
            test.eq(requested.display.summary, "Delete issue 7")
            test.eq(requested.display.description, "Deleting an issue cannot be undone.")
            test.is_nil(requested.display.summary_template)
            local activity = captured.session_updates[1].activity
            test.eq(activity.kind, "awaiting_tool_approval")
            test.eq(activity.expires_at, requested.expires_at, "the activity names the deadline")

            local decided, decide_err = decide(ctx, requested, "approve")
            test.is_nil(decide_err)
            test.eq(decided.approval.state, "approved")
            local result, err = finish(handle)
            test.is_nil(err)
            test.is_true(op.caller.launches["call-1"], "the call runs after the owner's approval")
            test.is_true(has_continue(result))
            test.eq(records_by_call(ctx.session_id, batch.batch_id)["call-1"].disposition, "dispatched")
            test.eq(#events_of(calls, "settled"), 0, "a decision from the delivery path closes its own item")
        end)

        it("names the arguments of a 1 MB call without carrying their values", function()
            local calls = deliveries()
            local ctx = new_ctx({ live = 0 })
            local note = string.rep("0123456789abcde\n", 65536)
            local op = round(ctx, {
                { id = "call-1", registry_id = ACTION, name = "manage_issues",
                    args = { action = "delete_issue", id = "7", note = note } },
            })
            local handle = start(ctx, op)
            local requested = requested_for(calls, 1)[1]
            local names = {}
            for index, argument in ipairs(requested.arguments) do names[index] = argument.name end
            test.eq(table.concat(names, ","), "id,action,note", "the sentence's argument comes first")
            test.is_true(#json.encode(requested) < 16384, "the request stays small")
            assert(decide(ctx, requested, "deny"))
            finish(handle)
        end)

        it("keeps delivered requests bounded and escaped against hostile argument keys and agent titles", function()
            local calls = deliveries()
            local ctx = new_ctx({ live = 0 })
            local bidi_key = "note\u{202E}txt"
            local huge_key = string.rep("k", 100000)
            local args: any = { action = "delete_issue", id = "7", [bidi_key] = "v", [huge_key] = "v" }
            for i = 1, 120 do
                args[string.format("k_%03d", i)] = i
            end
            local op = round(ctx, {
                { id = "call-1", registry_id = ACTION, name = "manage_issues", args = args },
            })
            op.agent = { id = "app.agents:custom_bidi", name = "Ops\u{202E}Bot\nAdmin" }
            local handle = start(ctx, op)
            local requested = requested_for(calls, 1)[1]

            test.is_true(#json.encode(requested) < 16384, "huge keys and many keys cannot bloat the delivery request")
            local first_arg = assert(requested.arguments[1]) :: any
            test.eq(first_arg.name, "id", "template argument still comes first")
            test.eq(requested.display.agent, "Ops\\u202eBot\\nAdmin", "display.agent escapes bidi and newlines")

            local bidi_display = approval_gate.display_for({
                call_id = "c-1",
                registry_id = MARKED,
                name = "delegate",
                row_type = consts.MSG_TYPE.DELEGATION,
                frozen = {
                    title = "Delegate",
                    description = "Delegate",
                    display_args = {},
                    identity = { registry_id = MARKED },
                    delegate_target = { agent_id = "app.agents:target" },
                },
                target_entry = { meta = { title = "Billing\u{202E}Agent\nLine" } },
            }, {}, "Caller\u{202E}Agent")
            test.eq(bidi_display.agent, "Caller\\u202eAgent")
            test.eq(bidi_display.target_agent, "Billing\\u202eAgent\\nLine")

            assert(decide(ctx, requested, "deny"))
            finish(handle)
        end)

        it("refuses a decision by anyone but the session owner and runs nothing", function()
            local calls = deliveries()
            local ctx = new_ctx({ live = 0, policy = { timeout_seconds = 30 } })
            local op, batch = round(ctx, { { id = "call-1", registry_id = MARKED, args = { customer_id = "c_1" } } })
            local handle = start(ctx, op)
            local requested = requested_for(calls, 1)[1]
            local _, err = decide(ctx, requested, "approve", "someone-else")
            test.eq(code_of(err), approval_commands.CODE.FORBIDDEN)
            test.eq(records_by_call(ctx.session_id, batch.batch_id)["call-1"].state, "pending")
            local denied, deny_err = decide(ctx, requested, "deny")
            test.is_nil(deny_err)
            test.eq(denied.approval.state, "denied")
            local result = finish(handle)
            test.eq(launches(op.caller), 0, "neither the stranger's approval nor the denial runs it")
            test.is_false(has_continue(result))
        end)

        it("stops the batch on a denial from the delivery path and says so plainly", function()
            local calls = deliveries()
            local ctx, captured = new_ctx({ live = 0 })
            local op, batch = round(ctx, {
                { id = "call-1", registry_id = MARKED, args = { customer_id = "c_1" } },
                { id = "call-2", registry_id = PLAIN, args = {} },
            })
            local handle = start(ctx, op)
            local requested = requested_for(calls, 1)[1]
            assert(decide(ctx, requested, "deny"))
            finish(handle)
            test.eq(launches(op.caller), 0)
            test.eq(assert(approval_repo.get_batch(nil, batch.batch_id)).close_reason, "stop_denial")
            test.eq(captured.notices[#captured.notices].code, "tool_approval_denied")
            test.eq(captured.notices[#captured.notices].message, "Delete customer was not approved, so it did not run.")
            test.eq(#events_of(calls, "settled"), 0)
        end)

        it("expires at the deadline without the grace period, tells the deliverer and refuses a late decision", function()
            local calls = deliveries()
            local ctx, captured = new_ctx({ live = 0, policy = { timeout_seconds = 30 } })
            local base = time.now():unix()
            local reads = 0
            activation._now = function()
                reads = reads + 1
                if reads == 1 then return base end
                return base + 31
            end
            local op, batch = round(ctx, { { id = "call-1", registry_id = MARKED, args = { customer_id = "c_1" } } })
            local result = finish(start(ctx, op))
            test.eq(launches(op.caller), 0)
            local record = records_by_call(ctx.session_id, batch.batch_id)["call-1"]
            test.eq(record.state, "expired", "closed by the deadline, never as approved")
            local settled = events_of(calls, "settled")
            test.eq(#settled, 1)
            test.eq(settled[1].approval_id, record.approval_id)
            test.eq(settled[1].state, "expired")
            test.eq(captured.notices[#captured.notices].code, "tool_approval_expired")
            test.eq(captured.notices[#captured.notices].message, "No one approved Delete customer in time, so it did not run.")
            test.is_false(has_continue(result))
            local _, late = decide(ctx, events_of(calls, "requested")[1], "approve")
            test.eq(code_of(late), approval_commands.CODE.EXPIRED, "a late decision reads as expired")
            test.eq(late:message(), "The approval request expired.")
        end)

        it("settles as unavailable with a plain message when the request cannot be delivered", function()
            local calls = deliveries({ delivered = false })
            local ctx, captured = new_ctx({ live = 0 })
            local op, batch = round(ctx, { { id = "call-1", registry_id = MARKED, args = { customer_id = "c_1" } } })
            local result = finish(start(ctx, op))
            test.eq(#events_of(calls, "requested"), 1)
            test.eq(launches(op.caller), 0)
            test.eq(records_by_call(ctx.session_id, batch.batch_id)["call-1"].state, "unavailable")
            test.eq(captured.notices[#captured.notices].code, "tool_approval_unavailable")
            test.eq(captured.notices[#captured.notices].message, "No one can approve Delete customer for this run.")
            test.is_false(has_continue(result))
        end)

        it("tells the deliverer when a chat window decided a delivered request", function()
            local calls = deliveries()
            local ctx = new_ctx({ live = 0 })
            local op, batch = round(ctx, { { id = "call-1", registry_id = MARKED, args = { customer_id = "c_1" } } })
            local handle = start(ctx, op)
            local requested = requested_for(calls, 1)[1]
            local record = records_by_call(ctx.session_id, batch.batch_id)["call-1"]
            -- A chat window opened meanwhile: its decision command, as the plugin relays it.
            local handled = approval_commands.handle(ctx, ctx.parent_pid, {
                command = consts.COMMANDS.TOOL_APPROVAL, approval_id = requested.approval_id, decision = "approve",
                intent_digest = record.intent_digest, expected_revision = record.revision,
                request_id = "chat-" .. requested.approval_id, sender_user_id = ctx.user_id,
            })
            test.is_true(handled)
            finish(handle)
            test.is_true(op.caller.launches["call-1"])
            local settled = events_of(calls, "settled")
            test.eq(#settled, 1)
            test.eq(settled[1].state, "approved")
        end)

        it("lets one of two simultaneous decisions win, from the chat window and from the deliverer", function()
            for attempt = 1, 6 do
                local calls = deliveries()
                local ctx = new_ctx({ live = 0 })
                local op, batch = round(ctx, { { id = "call-1", registry_id = MARKED, args = { customer_id = "c_1" } } })
                local handle = start(ctx, op)
                local requested = requested_for(calls, 1)[1]
                as_running_session(ctx)
                ctx.registered = true
                local answers = {}
                local window: any = { command_success = function() answers.chat = "decided" end,
                    command_error = function(_self, _request_id, code) answers.chat = code end }
                local done = channel.new(2)
                local function from_chat()
                    approval_commands.handle_held({ session_id = ctx.session_id, upstream = window }, {
                        command = consts.COMMANDS.TOOL_APPROVAL, approval_id = requested.approval_id, decision = "deny",
                        ["then"] = "stop", intent_digest = requested.intent_digest, expected_revision = requested.revision,
                        request_id = "chat-" .. requested.approval_id, sender_user_id = ctx.user_id })
                    done:send(true)
                end
                local function from_inbox()
                    local _, err = decide(ctx, requested, "approve")
                    answers.inbox = err and code_of(err) or "decided"
                    done:send(true)
                end
                local first, second = from_chat, from_inbox
                if attempt % 2 == 0 then first, second = second, first end
                coroutine.spawn(first)
                coroutine.spawn(second)
                done:receive()
                done:receive()
                ctx.approval_wake:notify("decision")
                finish(handle)
                local state = records_by_call(ctx.session_id, batch.batch_id)["call-1"].state
                local settled = events_of(calls, "settled")
                if state == "denied" then
                    test.eq(answers.chat, "decided")
                    test.eq(answers.inbox, approval_commands.CODE.NOT_PENDING)
                    test.eq(launches(op.caller), 0)
                    test.eq(#settled, 1, "the deliverer closes its item")
                    test.eq(settled[1].state, "denied")
                else
                    test.eq(state, "approved")
                    test.eq(answers.inbox, "decided")
                    test.eq(answers.chat, approval_commands.CODE.NOT_PENDING)
                    test.eq(launches(op.caller), 1)
                    test.eq(#settled, 0, "the deliverer closed its item itself")
                end
            end
        end)

        it("offers no Approve all on a delivered request", function()
            local calls = deliveries()
            local ctx = new_ctx({ live = 0, policy = { approve_all = "tool" } })
            local op, batch = round(ctx, { { id = "call-1", registry_id = "app.approval:named_tool", name = "manage_flows",
                args = { action = "delete", id = "flow-1" } } })
            local handle = start(ctx, op)
            local requested = requested_for(calls, 1)[1]
            local record = records_by_call(ctx.session_id, batch.batch_id)["call-1"]
            test.eq(record.display.title, "Delete flow", "without Approve all the request is for the one action")
            test.eq(table.concat(record.offered.decisions, ","), "approve,deny")
            test.is_nil(record.offered.approve_all)
            test.is_nil(record.display.approve_all_scope)
            assert(decide(ctx, requested, "deny"))
            finish(handle)
        end)

        it("refuses a decision while the session does not run", function()
            local calls = deliveries()
            local ctx = new_ctx({ live = 0 })
            local op, batch = round(ctx, { { id = "call-1", registry_id = MARKED, args = { customer_id = "c_1" } } })
            local handle = start(ctx, op)
            local requested = requested_for(calls, 1)[1]
            local result, stopped = funcs.new():call(DECIDE, { session_id = ctx.session_id,
                approval_id = requested.approval_id, decision = "approve", intent_digest = requested.intent_digest,
                expected_revision = requested.revision, request_id = "no-process" })
            test.is_nil(result)
            test.eq(code_of(stopped), approval_commands.CODE.NOT_PENDING, "nothing runs an approval without the session")
            test.eq(records_by_call(ctx.session_id, batch.batch_id)["call-1"].state, "pending")
            assert(decide(ctx, requested, "deny"))
            finish(handle)
            test.eq(launches(op.caller), 0)
        end)

        it("decides only a delivered request: a card a chat window shows is decided there", function()
            deliveries()
            local ctx = new_ctx({ live = 1 })
            local op, batch = round(ctx, { { id = "call-1", registry_id = MARKED, args = { customer_id = "c_1" } } })
            local handle = start(ctx, op)
            fx.pending(ctx, batch.batch_id, 1)
            local record = records_by_call(ctx.session_id, batch.batch_id)["call-1"]
            test.is_nil(record.display.delivered)
            local _, refused = decide(ctx, { approval_id = record.approval_id, intent_digest = record.intent_digest,
                revision = record.revision }, "approve")
            test.eq(code_of(refused), approval_commands.CODE.FORBIDDEN)
            test.eq(records_by_call(ctx.session_id, batch.batch_id)["call-1"].state, "pending")
            fx.stop(ctx)
            finish(handle)
            test.eq(launches(op.caller), 0)
        end)

        it("replays a repeated decision with the same request id and refuses another body under it", function()
            local calls = deliveries()
            local ctx = new_ctx({ live = 0 })
            local op = round(ctx, { { id = "call-1", registry_id = MARKED, args = { customer_id = "c_1" } } })
            local handle = start(ctx, op)
            local requested = requested_for(calls, 1)[1]
            local first = assert(decide(ctx, requested, "approve", nil, "inbox-retry"))
            local again, again_err = decide(ctx, requested, "approve", nil, "inbox-retry")
            test.is_nil(again_err)
            test.eq(again.approval.state, first.approval.state)
            local _, conflict = decide(ctx, requested, "deny", nil, "inbox-retry")
            test.eq(code_of(conflict), approval_commands.CODE.REQUEST_CONFLICT)
            finish(handle)
            test.eq(launches(op.caller), 1, "the call runs once")
        end)
    end)
end

return test.run_cases(define_tests)

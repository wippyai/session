local test = require("test")
local sql = require("sql")
local uuid = require("uuid")
local json = require("json")
local time = require("time")
local consts = require("consts")
local tx = require("tx")
local approval_gate = require("approval_gate")
local approval_events = require("approval_events")
local approval_repo = require("approval_repo")
local message_handlers = require("message_handlers")
local policy = require("policy")
local tool_caller = require("tool_caller")
local activation = require("activation")
local tool_meta = require("tool_meta")
local wait_for_boot = require("wait_for_boot")
local fx = require("gate_fixtures")

-- The approval gate up to the wait: process_tools with the real gate, the
-- real store and a fake tool caller that records every launch. The wait is
-- replaced by a closure as finish; gate_wait_test covers the wait itself.

local MARKED, GRANTED, PLAIN, PRIVATE = fx.MARKED, fx.GRANTED, fx.PLAIN, fx.PRIVATE
local DELEGATE, TARGET, TABLES = fx.DELEGATE, fx.TARGET, fx.TABLES
local count, new_ctx, round, row = fx.count, fx.new_ctx, fx.round, fx.row
local updates_of, has_continue, launches = fx.updates_of, fx.has_continue, fx.launches
local records_by_call, create_tool_grant, entry_meta = fx.records_by_call, fx.create_tool_grant, fx.entry_meta
local function define_tests()
    describe("Tool approval gate up to the wait", function()
        local saved_wait = nil
        before_all(function()
            wait_for_boot.run()
            saved_wait = approval_gate._wait
        end)
        before_each(function()
            approval_gate._wait = function() return { close_reason = "finish" } end
        end)
        after_each(function()
            approval_gate._wait = saved_wait
        end)
        after_all(function()
            fx.cleanup()
        end)

        it("does not call the evaluator or touch the approval tables for an unprotected session", function()
            local ctx, captured = new_ctx({ protected = false })
            local calls = { evaluate = 0, evaluate_batch = 0, repo = {} }
            local saved_policy = { evaluate = policy.evaluate, evaluate_batch = policy.evaluate_batch }
            local saved_repo = {}
            policy.evaluate = function(...) calls.evaluate = calls.evaluate + 1; return saved_policy.evaluate(...) end
            policy.evaluate_batch = function(...)
                calls.evaluate_batch = calls.evaluate_batch + 1
                return saved_policy.evaluate_batch(...)
            end
            for name, fn in pairs(approval_repo) do
                if type(fn) == "function" then
                    saved_repo[name] = fn
                    approval_repo[name] = function(...)
                        calls.repo[#calls.repo + 1] = name
                        return fn(...)
                    end
                end
            end
            local unprotected: any, control: any = nil, nil
            local ok, err = pcall(function()
                local op = round(ctx, {
                    { id = "call-1", registry_id = MARKED, args = { customer_id = "c_1" } },
                    { id = "call-2", registry_id = PLAIN, args = {} },
                })
                test.is_nil(op.approval, "an unprotected round carries no approval binding")
                local result, process_err = message_handlers.process_tools(ctx, op)
                test.is_nil(process_err)
                test.eq(launches(op.caller), 2, "both calls run as before")
                test.eq(row(op.call_message_ids["call-1"]).metadata.status, consts.FUNC_STATUS.SUCCESS)
                test.is_nil(row(op.call_message_ids["call-1"]).metadata.approval)
                test.is_nil(row(op.call_message_ids["call-1"]).metadata.batch_id)
                test.is_true(has_continue(result))
                unprotected = { evaluate = calls.evaluate, evaluate_batch = calls.evaluate_batch,
                    repo = table.concat(calls.repo, ", ") }
                -- Positive control: the same spies see a protected round.
                local protected_ctx = new_ctx({ live = 1 })
                local protected_op = round(protected_ctx, { { id = "call-1", registry_id = PLAIN, args = {} } })
                assert(message_handlers.process_tools(protected_ctx, protected_op))
                control = { evaluate = calls.evaluate - unprotected.evaluate, repo = #calls.repo }
            end)
            policy.evaluate, policy.evaluate_batch = saved_policy.evaluate, saved_policy.evaluate_batch
            for name, fn in pairs(saved_repo) do approval_repo[name] = fn end
            if not ok then error(err) end
            test.is_true(control.evaluate > 0, "positive control: the spy sees the evaluator")
            test.is_true(control.repo > 0, "positive control: the spy sees the store")
            test.eq(unprotected.evaluate, 0, "the evaluator is not called")
            test.eq(unprotected.evaluate_batch, 0, "the evaluator is not called")
            test.eq(unprotected.repo, "", "no approval store call")
            for _, table_name in ipairs(TABLES) do test.eq(count(table_name, ctx.session_id), 0, table_name) end
            test.eq(#updates_of(captured, approval_events.TOOL_APPROVAL), 0)
        end)

        it("runs the round as before with the operator switch off and writes no batch", function()
            local ctx = new_ctx({ policy = { enforcement = "off" } })
            local op = round(ctx, { { id = "call-1", registry_id = MARKED, args = { customer_id = "c_1" } } })
            test.not_nil(op.approval)
            test.is_nil(op.approval.batch_id, "no batch while enforcement is off")
            local _, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.eq(launches(op.caller), 1)
            for _, table_name in ipairs(TABLES) do test.eq(count(table_name, ctx.session_id), 0, table_name) end
        end)

        it("names an agent the app's resolver supplies by its own name, not by its id", function()
            local ctx, captured = new_ctx({ live = 1 })
            local op = round(ctx, { { id = "call-1", registry_id = MARKED, args = { customer_id = "c_1042" } } })
            op.agent = { id = "user_agent:0199aaaa-0000-7000-8000-000000000001", name = "Billing agent" }
            local _, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            local pending = updates_of(captured, approval_events.TOOL_APPROVAL)[1]
            test.eq(pending.payload.approval.display.agent, "Billing agent")
        end)

        it("require marked: asks for a marked call and never runs it or its peers", function()
            local ctx, captured = new_ctx({ live = 1 })
            local op, batch = round(ctx, {
                { id = "call-1", registry_id = MARKED, name = "delete_customer", args = { customer_id = "c_1042", hard = true } },
                { id = "call-2", registry_id = PLAIN, name = "lookup_customer", args = { customer_id = "c_1042" } },
            })
            test.eq(batch.state, "open")
            test.eq(row(op.call_message_ids["call-1"]).metadata.batch_id, batch.batch_id)
            local result, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.eq(op.caller.runs, 0, "caller:execute is never called")
            test.eq(launches(op.caller), 0, "no call runs")
            test.is_false(has_continue(result), "the turn ends without another model call")
            test.eq(#updates_of(captured, consts.UPSTREAM_TYPES.FUNCTION_CALL), 0, "no call is announced as running")

            local approvals = updates_of(captured, approval_events.TOOL_APPROVAL)
            test.eq(#approvals, 2, "one pending event and one state event")
            local pending = approvals[1]
            test.eq(pending.id, "call-1", "the per-call topic")
            test.eq(pending.payload.message_id, op.call_message_ids["call-1"])
            test.eq(pending.payload.row_type, "function")
            test.eq(pending.payload.function_name, "delete_customer")
            test.not_nil(pending.payload.server_now)
            test.is_nil(pending.payload.request_id)
            test.eq(pending.payload.approval.state, "pending")
            test.eq(pending.payload.approval.revision, 1)
            test.eq(pending.payload.approval.batch_id, batch.batch_id)
            test.eq(table.concat(pending.payload.approval.offered.decisions, ","), "approve,deny")
            test.eq(pending.payload.approval.display.title, "Delete customer")
            test.eq(pending.payload.approval.display.agent, "Ops assistant")
            test.eq(pending.payload.approval.display.batch_peers[1], "lookup_customer")
            test.not_nil(pending.payload.approval.expires_at)
            test.eq(approvals[2].payload.approval.state, "interrupted")
            test.eq(approvals[2].payload.approval.disposition, "not_run")

            local records = records_by_call(ctx.session_id, batch.batch_id)
            test.eq(records["call-1"].state, "interrupted")
            test.eq(records["call-1"].disposition, "not_run")
            test.is_nil(records["call-2"], "an unmarked call gets no request")
            for _, call_id in ipairs({ "call-1", "call-2" }) do
                local stored = row(op.call_message_ids[call_id]).metadata
                test.eq(stored.status, consts.FUNC_STATUS.ERROR, call_id)
                test.is_false(stored.result.executed, call_id)
                test.eq(stored.result.reason, "interrupted", call_id)
                test.is_nil(stored.stale, "no top-level stale")
            end
            test.eq(row(op.call_message_ids["call-1"]).metadata.approval.state, "interrupted")
            local errors = updates_of(captured, consts.UPSTREAM_TYPES.FUNCTION_ERROR)
            test.eq(#errors, 2)
            test.eq(errors[1].payload.outcome, "not_approved")
            test.eq(errors[1].payload.approval.disposition, "not_run")
            local stored_batch = assert(approval_repo.get_batch(nil, batch.batch_id))
            test.eq(stored_batch.state, "closed")
            test.eq(stored_batch.controls, "cancelled")
            -- The activity is set while the request waits, then cleared.
            test.eq(#captured.session_updates, 2)
            test.eq(captured.session_updates[1].activity.kind, "awaiting_tool_approval")
            test.eq(captured.session_updates[2].activity, json.null, "cleared with an explicit null")
            test.is_true(captured.session_updates[2].activity_revision > captured.session_updates[1].activity_revision)
        end)

        it("require marked: a batch without marked calls runs as today", function()
            local ctx, captured = new_ctx({ live = 1 })
            local op = round(ctx, {
                { id = "call-1", registry_id = PLAIN, name = "lookup_customer", args = { customer_id = "c_1" } },
                { id = "call-2", registry_id = PRIVATE, type = consts.MSG_TYPE.PRIVATE_FUNCTION, args = {} },
            })
            local result, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.eq(launches(op.caller), 2)
            test.is_true(has_continue(result))
            test.eq(row(op.call_message_ids["call-1"]).metadata.status, consts.FUNC_STATUS.SUCCESS)
            test.eq(row(op.call_message_ids["call-2"]).metadata.status, consts.FUNC_STATUS.SUCCESS)
            test.eq(#updates_of(captured, consts.UPSTREAM_TYPES.FUNCTION_CALL), 1, "the public call is announced")
            test.eq(#updates_of(captured, approval_events.TOOL_APPROVAL), 0)
            test.eq(count("session_tool_approvals", ctx.session_id), 0)
        end)

        it("require marked: an action tool asks only for its listed action, with its sentence and note", function()
            local action_tool = "app.approval:action_tool"
            local ctx, captured = new_ctx({ live = 1 })
            local op = round(ctx, {
                { id = "call-1", registry_id = action_tool, name = "manage_issues", args = { action = "list_issues" } },
            })
            local result, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.eq(launches(op.caller), 1, "an unlisted declared action runs")
            test.is_true(has_continue(result))
            test.eq(#updates_of(captured, approval_events.TOOL_APPROVAL), 0)

            local asking_ctx, asking = new_ctx({ live = 1 })
            local asking_op = round(asking_ctx, {
                { id = "call-2", registry_id = action_tool, name = "manage_issues",
                    args = { action = "delete_issue", id = "<b>7</b>" } },
            })
            local _, asking_err = message_handlers.process_tools(asking_ctx, asking_op)
            test.is_nil(asking_err)
            test.eq(launches(asking_op.caller), 0, "the listed action does not run without approval")
            local approvals = updates_of(asking, approval_events.TOOL_APPROVAL)
            test.eq(approvals[1].payload.approval.state, "pending")
            local display = approvals[1].payload.approval.display
            test.eq(display.title, "Manage issues")
            test.eq(display.summary, "Delete issue <b>7</b>")
            test.eq(display.description, "Deleting an issue cannot be undone.")
            test.is_nil(display.summary_template)

            local padded_ctx, padded = new_ctx({ live = 1 })
            local padded_op = round(padded_ctx, {
                { id = "call-3", registry_id = action_tool, name = "manage_issues", args = { action = "list_issues " } },
            })
            assert(message_handlers.process_tools(padded_ctx, padded_op))
            test.eq(launches(padded_op.caller), 0, "a value that is not exactly a declared action asks")
            local padded_display = updates_of(padded, approval_events.TOOL_APPROVAL)[1].payload.approval.display
            test.contains(padded_display.summary, "list_issues", "no sentence for an unlisted value: the automatic line")
        end)

        it("asks for an action by its title and names its object; the stored card survives a rename", function()
            local ctx, captured = new_ctx({ live = 1 })
            local op, batch = round(ctx, {
                { id = "call-1", registry_id = "app.approval:named_tool", name = "manage_flows",
                    args = { action = "delete", id = "flow-1" } },
            })
            local _, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            local display = updates_of(captured, approval_events.TOOL_APPROVAL)[1].payload.approval.display
            test.eq(display.title, "Delete flow")
            test.eq(display.summary, "Delete \u{201C}Weekly invoice run\u{201D}")
            test.eq(display.description, "This cannot be undone.")
            test.eq(display.arguments.id, "flow-1", "the arguments keep the id")
            test.is_nil(display.names)
            local record = records_by_call(ctx.session_id, batch.batch_id)["call-1"]
            test.eq(record.display.names.id, "Weekly invoice run")
        end)

        it("offers Approve all for the tool, not for the one action", function()
            local ctx = new_ctx({ live = 1, policy = { approve_all = "tool" } })
            local op, batch = round(ctx, {
                { id = "call-1", registry_id = "app.approval:named_tool", name = "manage_flows",
                    args = { action = "delete", id = "flow-1" } },
            })
            local _, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            local display = records_by_call(ctx.session_id, batch.batch_id)["call-1"].display
            local scope = display.approve_all_scope
            test.eq(display.title, "Manage flows", "a grant for the tool is not asked for in the action's name")
            test.eq(display.summary, "Delete \u{201C}Weekly invoice run\u{201D}", "the sentence still says what this call does")
            test.eq(scope.tools[1].title, "Manage flows")
            test.eq(scope.covered[1].title, "Delete flow")
        end)

        it("keeps the action's title when Approve all covers only the pending calls", function()
            local ctx = new_ctx({ live = 1, policy = { approve_all = "batch" } })
            local op, batch = round(ctx, {
                { id = "call-1", registry_id = "app.approval:named_tool", name = "manage_flows",
                    args = { action = "delete", id = "flow-1" } },
                { id = "call-2", registry_id = MARKED, args = { n = 1 } },
            })
            local _, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            local record = records_by_call(ctx.session_id, batch.batch_id)["call-1"]
            test.eq(record.offered.approve_all.scope, "batch")
            test.eq(record.display.title, "Delete flow")
        end)

        it("require all asks only public and delegation calls and never publishes private peers", function()
            local ctx, captured = new_ctx({ live = 1, policy = { require = "all" } })
            local op, batch = round(ctx, {
                { id = "call-1", registry_id = PLAIN, name = "lookup_customer", args = { customer_id = "c_1" } },
                { id = "call-2", registry_id = PRIVATE, name = "private_lookup", type = consts.MSG_TYPE.PRIVATE_FUNCTION,
                    args = { q = 1 } },
                { id = "call-3", registry_id = DELEGATE, name = "delegate", type = consts.MSG_TYPE.DELEGATION,
                    args = { task = "Refund order 7" }, context = { to_agent_id = TARGET } },
            })
            local _, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.eq(launches(op.caller), 0, "nothing runs")
            local pending = {}
            for _, update in ipairs(updates_of(captured, approval_events.TOOL_APPROVAL)) do
                if update.payload.approval.state == "pending" then pending[update.id] = update.payload end
            end
            test.eq(pending["call-1"].row_type, "function")
            test.is_nil(pending["call-2"])
            test.eq(pending["call-3"].row_type, "delegation")
            test.eq(pending["call-3"].approval.display.target_agent, "Billing agent")
            local records = records_by_call(ctx.session_id, batch.batch_id)
            test.eq(records["call-3"].target_agent_id, TARGET)
            test.is_nil(records["call-2"])
            for _, call_id in ipairs({ "call-1", "call-3" }) do
                test.eq(records[call_id].state, "interrupted", call_id)
                test.eq(records[call_id].disposition, "not_run", call_id)
            end
            test.eq(#updates_of(captured, consts.UPSTREAM_TYPES.FUNCTION_ERROR), 2)
        end)

        it("runs a call a grant allows only through the release transaction, with an audit record", function()
            local ctx, captured = new_ctx({ live = 1 })
            local grant = create_tool_grant(ctx, GRANTED)
            local op, batch = round(ctx, {
                { id = "call-1", registry_id = GRANTED, name = "send_invoice", args = { invoice = 7 } },
                { id = "call-2", registry_id = PLAIN, name = "lookup_customer", args = {} },
            })
            local result, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.eq(launches(op.caller), 2)
            test.is_true(has_continue(result))
            local record = records_by_call(ctx.session_id, batch.batch_id)["call-1"]
            test.eq(record.state, "approved")
            test.eq(record.decided_via, "grant")
            test.eq(record.grant_id, grant.grant_id)
            test.eq(record.disposition, "dispatched")
            test.is_nil(record.expires_at, "an audit record is never pending")
            test.eq(assert(approval_repo.get_batch(nil, batch.batch_id)).state, "released")
            test.eq(#updates_of(captured, approval_events.TOOL_APPROVAL), 0,
                "a public call a grant allows gets no tool_approval event")
            local started = {}
            for _, update in ipairs(updates_of(captured, consts.UPSTREAM_TYPES.FUNCTION_CALL)) do
                started[update.id] = update.payload
            end
            test.eq(started["call-1"].approval.decided_via, "grant")
            test.eq(started["call-1"].approval.grant_id, grant.grant_id)
            test.is_nil(started["call-2"].approval)
        end)

        it("settles a grant-allowed call as revoked when the grant is revoked before the release", function()
            local ctx = new_ctx({ live = 1 })
            local grant = create_tool_grant(ctx, GRANTED)
            -- process_tools reads the context once before the gate; the
            -- release reads it again, after evaluation and before its
            -- transaction: the revocation commits there.
            local reads = 0
            ctx.reader.get_full_context = function()
                reads = reads + 1
                if reads == 2 then
                    assert(tx.run(function(dbtx)
                        return approval_repo.revoke_grant(dbtx, ctx.session_id, grant.grant_id, nil, ctx.user_id)
                    end))
                end
                return {}, nil
            end
            local op, batch = round(ctx, { { id = "call-1", registry_id = GRANTED, args = { invoice = 7 } } })
            local result, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.eq(reads, 2)
            test.eq(launches(op.caller), 0)
            local record = records_by_call(ctx.session_id, batch.batch_id)["call-1"]
            test.eq(record.disposition, "not_run")
            test.eq(record.disposition_reason, "revoked")
            test.eq(row(op.call_message_ids["call-1"]).metadata.result.reason, "revoked")
            test.is_true(has_continue(result), "the turn continues")
        end)

        it("settles a repeated denial at once, creates no request and checks it before grants", function()
            local ctx, captured = new_ctx({ live = 1 })
            local args = { customer_id = "c_9" }
            -- First batch of the turn: the user denies the call while it waits.
            approval_gate._wait = function(gate_ctx, run)
                local record = assert(approval_repo.list_by_batch(nil, gate_ctx.session_id, run.binding.batch_id))[1]
                assert(approval_repo.transact(gate_ctx.session_id, function(dbtx)
                    return approval_repo.decide(dbtx, gate_ctx.session_id, record.approval_id, record.revision,
                        { state = "denied", decided_via = "user", ["then"] = "continue", reason = "Use c_10" })
                end))
                return { close_reason = "finish" }
            end
            local first = round(ctx, { { id = "call-a", registry_id = MARKED, args = args } })
            assert(message_handlers.process_tools(ctx, first))
            approval_gate._wait = function() return { close_reason = "finish" } end
            -- A grant for the same tool exists now; the denial still wins.
            local grant = create_tool_grant(ctx, MARKED)
            local before = count("session_tool_approvals", ctx.session_id)
            local op, batch = round(ctx, {
                { id = "call-b", registry_id = MARKED, args = { customer_id = "c_9" } },
                { id = "call-c", registry_id = PLAIN, args = {} },
            })
            local result, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.eq(count("session_tool_approvals", ctx.session_id), before, "no request and no grant audit")
            local stored = row(op.call_message_ids["call-b"]).metadata
            test.eq(stored.status, consts.FUNC_STATUS.ERROR)
            test.eq(stored.result.reason, "repeated_denied_call")
            test.is_nil(stored.approval)
            test.is_nil(op.caller.launches["call-b"], "the repeated call never runs")
            test.is_true(op.caller.launches["call-c"], "its peer runs")
            test.is_true(has_continue(result), "the turn continues")
            test.eq(assert(approval_repo.get_grant(nil, grant.grant_id)).status, "active")
            test.eq(#assert(approval_repo.list_by_batch(nil, ctx.session_id, batch.batch_id)), 0)
            local errors = updates_of(captured, consts.UPSTREAM_TYPES.FUNCTION_ERROR)
            test.eq(errors[#errors].id, "call-b")
            test.eq(errors[#errors].payload.outcome, "not_approved")
        end)

        it("settles every member as limit, publishes one notice and ends the turn", function()
            local ctx, captured = new_ctx({ live = 1, policy = { max_requests_per_turn = 2 } })
            local op, batch = round(ctx, {
                { id = "call-1", registry_id = MARKED, args = { n = 1 } },
                { id = "call-2", registry_id = MARKED, args = { n = 2 } },
                { id = "call-3", registry_id = MARKED, args = { n = 3 } },
                { id = "call-4", registry_id = PLAIN, args = {} },
            })
            local result, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.eq(launches(op.caller), 0)
            test.is_false(has_continue(result))
            local records = records_by_call(ctx.session_id, batch.batch_id)
            for _, call_id in ipairs({ "call-1", "call-2", "call-3" }) do
                test.eq(records[call_id].state, "limited", call_id)
                test.is_nil(records[call_id].expires_at, call_id)
                test.eq(records[call_id].disposition, "not_run", call_id)
            end
            for _, call_id in ipairs({ "call-1", "call-2", "call-3", "call-4" }) do
                test.eq(row(op.call_message_ids[call_id]).metadata.result.reason, "limit", call_id)
            end
            test.eq(assert(approval_repo.get_batch(nil, batch.batch_id)).close_reason, "limit")
            test.eq(#captured.notices, 1)
            test.eq(captured.notices[1].code, "tool_approval_limit")
            for _, update in ipairs(updates_of(captured, approval_events.TOOL_APPROVAL)) do
                test.eq(update.payload.approval.state, "limited", "no request is ever pending")
            end
        end)

        it("counts only new pending requests toward the cap, not grant audit records", function()
            local ctx = new_ctx({ live = 1, policy = { max_requests_per_turn = 3 } })
            create_tool_grant(ctx, GRANTED)
            -- One request earlier in the turn.
            assert(message_handlers.process_tools(ctx, round(ctx, { { id = "call-1", registry_id = MARKED, args = { n = 1 } } })))
            -- One more request and two grant audit records: within the cap.
            local op, batch = round(ctx, {
                { id = "call-2", registry_id = MARKED, args = { n = 2 } },
                { id = "call-3", registry_id = GRANTED, args = { n = 3 } },
                { id = "call-4", registry_id = GRANTED, args = { n = 4 } },
            })
            assert(message_handlers.process_tools(ctx, op))
            local records = records_by_call(ctx.session_id, batch.batch_id)
            test.not_nil(records["call-2"].expires_at, "created pending")
            test.eq(records["call-2"].state, "interrupted")
            test.eq(records["call-3"].decided_via, "grant")
            test.eq(records["call-4"].decided_via, "grant")
            -- The third request still fits: the two audit records don't count.
            local third, third_batch = round(ctx, { { id = "call-5", registry_id = MARKED, args = { n = 5 } } })
            assert(message_handlers.process_tools(ctx, third))
            test.eq(records_by_call(ctx.session_id, third_batch.batch_id)["call-5"].state, "interrupted")
            -- A fourth request passes the cap.
            local over, over_batch = round(ctx, { { id = "call-7", registry_id = MARKED, args = { n = 7 } } })
            assert(message_handlers.process_tools(ctx, over))
            test.eq(records_by_call(ctx.session_id, over_batch.batch_id)["call-7"].state, "limited")
            -- A new turn starts a new count.
            ctx.turn_state = { message_id = "turn-" .. uuid.v7(), active = true, steps = 1, repeated_calls = 0 }
            local fresh, fresh_batch = round(ctx, { { id = "call-6", registry_id = MARKED, args = { n = 6 } } })
            assert(message_handlers.process_tools(ctx, fresh))
            test.eq(records_by_call(ctx.session_id, fresh_batch.batch_id)["call-6"].state, "interrupted")
        end)

        it("settles at once as approval_ui_unavailable when no client ever declared a surface", function()
            local ctx, captured = new_ctx()
            local op, batch = round(ctx, {
                { id = "call-1", registry_id = MARKED, args = { n = 1 } },
                { id = "call-2", registry_id = PLAIN, args = {} },
            })
            local result, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.eq(launches(op.caller), 0)
            test.is_false(has_continue(result))
            local record = records_by_call(ctx.session_id, batch.batch_id)["call-1"]
            test.eq(record.state, "unavailable")
            test.is_nil(record.expires_at)
            test.eq(row(op.call_message_ids["call-1"]).metadata.result.reason, "approval_ui_unavailable")
            test.eq(row(op.call_message_ids["call-2"]).metadata.result.reason, "not_run_batch_stopped")
            test.eq(#captured.notices, 1)
            test.eq(captured.notices[1].code, "tool_approval_unavailable")
            test.eq(#captured.session_updates, 0, "no activity: nothing waited")
        end)

        it("gives the caller only the calls the gate released", function()
            local ctx = new_ctx({ live = 1 })
            local op = round(ctx, {
                { id = "call-1", registry_id = PLAIN, args = {} },
                { id = "call-odd", registry_id = PLAIN, args = {} },
            })
            -- A truthy `valid` that is not true would run in the caller; and an
            -- entry that is not a call of the round was never checked.
            op.validated_tools["call-odd"].valid = "yes"
            op.validated_tools["call-extra"] = { call_id = "call-extra", name = "extra", args = {},
                registry_id = MARKED, meta = entry_meta(MARKED), valid = true }
            op.call_message_ids["call-extra"] = assert(ctx.writer:add_message(consts.MSG_TYPE.FUNCTION, "{}",
                { call_id = "call-extra", status = consts.FUNC_STATUS.PENDING }))
            local _, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.is_true(op.caller.launches["call-1"])
            test.is_nil(op.caller.launches["call-odd"])
            test.is_true(op.caller.executed["call-odd"], "given to the caller as an entry that does not run")
            test.is_nil(op.caller.executed["call-extra"], "a call outside the round never reaches the caller")
            test.eq(row(op.call_message_ids["call-odd"]).metadata.result.reason, "approval_check_failed")
        end)

        it("creates the requests when a surface was declared before but none is live", function()
            local ctx, captured = new_ctx({ declared = "2026-11-19T10:00:00Z" })
            local op, batch = round(ctx, { { id = "call-1", registry_id = MARKED, args = { n = 1 } } })
            assert(message_handlers.process_tools(ctx, op))
            test.eq(launches(op.caller), 0)
            test.eq(updates_of(captured, approval_events.TOOL_APPROVAL)[1].payload.approval.state, "pending")
            test.eq(records_by_call(ctx.session_id, batch.batch_id)["call-1"].state, "interrupted")
            test.eq(#captured.notices, 0)
        end)

        it("supersedes only the call that asks when a steering message is pending, and runs the rest", function()
            local ctx = new_ctx({ live = 1 })
            assert(ctx.writer:add_message(consts.MSG_TYPE.USER, "Use c_10 instead",
                { input = { state = "pending" } }))
            local op, batch = round(ctx, {
                { id = "call-1", registry_id = MARKED, args = { n = 1 } },
                { id = "call-2", registry_id = PLAIN, args = {} },
            })
            test.eq(batch.state, "open", "a steering message closes no batch")
            local result, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.is_nil(op.caller.launches["call-1"], "the call that asks is superseded")
            test.is_true(op.caller.launches["call-2"], "the call that needs no approval runs")
            test.eq(row(op.call_message_ids["call-1"]).metadata.result.reason, "superseded_by_user_message")
            local records = records_by_call(ctx.session_id, batch.batch_id)
            test.eq(records["call-1"].state, "superseded")
            test.eq(records["call-1"].disposition, "not_run")
            test.eq(assert(approval_repo.get_batch(nil, batch.batch_id)).state, "released")
            test.is_true(has_continue(result), "steering continues the turn")
        end)

        it("releases a batch with no call that asks exactly like an unprotected round when a steering message is pending", function()
            local ctx = new_ctx({ live = 1 })
            assert(ctx.writer:add_message(consts.MSG_TYPE.USER, "Use c_10 instead",
                { input = { state = "pending" } }))
            local op, batch = round(ctx, {
                { id = "call-1", registry_id = PLAIN, args = { n = 1 } },
                { id = "call-2", registry_id = PLAIN, args = {} },
            })
            local _, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.eq(launches(op.caller), 2, "every call runs")
            test.eq(count("session_tool_approvals", ctx.session_id), 0)
            test.eq(assert(approval_repo.get_batch(nil, batch.batch_id)).state, "released")
        end)

        it("keeps the caller's error text for invalid calls and undecodable arguments, with no request", function()
            local invalid = { id = "call-bad", registry_id = MARKED, valid = false,
                error = "Failed to get tool schema: gone" }
            local undecodable = { id = "call-args", registry_id = MARKED, raw_args = "{\"customer_id\": ", stored_args = "{}" }
            local function expected_texts(op: any): any
                local reference = tool_caller.new()
                local copies = {}
                for call_id, tool in pairs(op.validated_tools) do
                    if call_id == "call-bad" or call_id == "call-args" then
                        local copy = {}
                        for key, value in pairs(tool) do copy[key] = value end
                        copies[call_id] = copy
                    end
                end
                local results = assert(reference:execute({}, copies))
                return { ["call-bad"] = results["call-bad"].error, ["call-args"] = results["call-args"].error }
            end

            -- A batch that runs: the real caller reports both errors.
            local ctx = new_ctx({ live = 1 })
            local op = round(ctx, { invalid, undecodable }, tool_caller.new())
            local expected = expected_texts(op)
            test.contains(expected["call-args"], "Failed to parse arguments")
            assert(message_handlers.process_tools(ctx, op))
            test.eq(row(op.call_message_ids["call-bad"]).metadata.result, expected["call-bad"])
            test.eq(row(op.call_message_ids["call-args"]).metadata.result, expected["call-args"])
            test.eq(count("session_tool_approvals", ctx.session_id), 0)

            -- A batch the gate fences: the same texts, still no request for them.
            local fenced_ctx, captured = new_ctx({ live = 1 })
            local fenced = round(fenced_ctx, { invalid, undecodable,
                { id = "call-ok", registry_id = MARKED, args = { n = 1 } } })
            assert(message_handlers.process_tools(fenced_ctx, fenced))
            test.eq(launches(fenced.caller), 0)
            for _, call_id in ipairs({ "call-bad", "call-args" }) do
                local stored = row(fenced.call_message_ids[call_id]).metadata
                test.eq(stored.status, consts.FUNC_STATUS.ERROR, call_id)
                test.eq(stored.result, expected[call_id], call_id)
                test.is_nil(stored.approval, call_id)
            end
            local records = assert(approval_repo.list_by_batch(nil, fenced_ctx.session_id, fenced.approval.batch_id))
            test.eq(#records, 1)
            test.eq(records[1].call_id, "call-ok")
            test.eq(records[1].state, "interrupted")
            local texts = {}
            for _, update in ipairs(updates_of(captured, consts.UPSTREAM_TYPES.FUNCTION_ERROR)) do
                texts[update.id] = update.payload
            end
            test.eq(texts["call-args"].error, expected["call-args"])
            test.is_nil(texts["call-args"].outcome, "today's event shape")
        end)

        it("settles a call that can't be frozen as approval_check_failed and runs its peers", function()
            local ctx, captured = new_ctx({ live = 1 })
            local deep: any = {}
            local cursor = deep
            for _ = 1, 70 do
                cursor.next = {}
                cursor = cursor.next
            end
            local op = round(ctx, {
                { id = "call-deep", registry_id = PLAIN, raw_args = deep, stored_args = "{}" },
                { id = "call-ok", registry_id = PLAIN, args = {} },
            })
            local lines = {}
            approval_gate._logger = { warn = function(_, message, fields)
                lines[#lines + 1] = { message = message, fields = fields }
            end }
            local result, err = message_handlers.process_tools(ctx, op)
            approval_gate._logger = nil
            test.is_nil(err)
            -- FR-015: the outcome code is logged, never the freeze message.
            test.eq(#lines, 1)
            test.eq(lines[1].message, "tool call could not be frozen for the approval check; it does not run")
            test.eq(lines[1].fields.outcome, "freeze_failed")
            test.eq(lines[1].fields.call_id, "call-deep")
            test.is_nil(lines[1].fields.error)
            for key in pairs(lines[1].fields) do
                test.is_true(key == "session_id" or key == "call_id" or key == "registry_id" or key == "outcome",
                    "only identifiers and the outcome code: " .. key)
            end
            local stored = row(op.call_message_ids["call-deep"]).metadata
            test.eq(stored.status, consts.FUNC_STATUS.ERROR)
            test.is_false(stored.result.executed)
            test.eq(stored.result.reason, "approval_check_failed")
            test.eq(stored.result.instruction, approval_events.model_result("approval_check_failed").instruction)
            test.is_nil(op.caller.launches["call-deep"], "never runs")
            test.is_true(op.caller.launches["call-ok"])
            test.is_true(has_continue(result))
            test.eq(count("session_tool_approvals", ctx.session_id), 0)
            local errors = updates_of(captured, consts.UPSTREAM_TYPES.FUNCTION_ERROR)
            test.eq(errors[1].payload.error, approval_events.not_run_text("approval_check_failed"))
        end)

        it("suspends a grant that an agent switch no longer permits, before any call is evaluated", function()
            -- Switch away from the agent with the trait, take a step without
            -- calls, switch back: the old grant must not match again.
            local ctx = new_ctx({ live = 1, declared = "2026-11-19T10:00:00Z" })
            local grant = create_tool_grant(ctx, GRANTED)
            ctx.agent_ctx = { get_current_traits = function() return { "other:trait" } end }
            assert(activation.apply(ctx, { id = fx.AGENT, agent_options = {} }))
            test.is_false(ctx.tool_approval_policy.agent_opted_in)
            ctx.agent_ctx = { get_current_traits = function() return { activation.TRAIT_ID } end }
            assert(activation.apply(ctx, { id = fx.AGENT, agent_options = { tool_approval = { schema = 1 } } }))
            test.is_true(ctx.tool_approval_policy.agent_opted_in)
            local stored = assert(approval_repo.get_grant(nil, grant.grant_id))
            test.eq(stored.status, "suspended")
            test.eq(stored.suspension_reason, "agent_without_trait")
            local op, batch = round(ctx, { { id = "call-1", registry_id = GRANTED, args = { invoice = 7 } } })
            assert(message_handlers.process_tools(ctx, op))
            test.eq(launches(op.caller), 0, "the call asks again instead of running on the old grant")
            test.eq(records_by_call(ctx.session_id, batch.batch_id)["call-1"].state, "interrupted")
        end)

        it("suspends a grant for an agent switch also while its tool's registry entry can't be read", function()
            local ctx = new_ctx({ live = 1, declared = "2026-11-19T10:00:00Z" })
            local grant = create_tool_grant(ctx, GRANTED)
            local saved_get = tool_meta._registry_get
            tool_meta._registry_get = function() error("registry unavailable") end
            ctx.agent_ctx = { get_current_traits = function() return { "other:trait" } end }
            local switched, switch_err = pcall(activation.apply, ctx, { id = fx.AGENT, agent_options = {} })
            tool_meta._registry_get = saved_get
            if not switched then error(switch_err) end
            ctx.agent_ctx = { get_current_traits = function() return { activation.TRAIT_ID } end }
            assert(activation.apply(ctx, { id = fx.AGENT, agent_options = { tool_approval = { schema = 1 } } }))
            local stored = assert(approval_repo.get_grant(nil, grant.grant_id))
            test.eq(stored.status, "suspended")
            test.eq(stored.suspension_reason, "agent_without_trait")
        end)

        it("fails the agent step and leaves the grant as it is when its tool's registry read fails", function()
            local failures = {
                raises = function() error("registry unavailable") end,
                returns_error = function() return nil, "registry unavailable" end,
            }
            for case, failing_get in pairs(failures) do
                local ctx = new_ctx({ live = 1, declared = "2026-11-19T10:00:00Z" })
                local grant = create_tool_grant(ctx, GRANTED)
                local saved_get = tool_meta._registry_get
                tool_meta._registry_get = failing_get
                -- A switch to an opted-in agent whose Approve-all mode is narrower.
                ctx.agent_ctx = { get_current_traits = function() return { { id = activation.TRAIT_ID, context = { approve_all = "off" } } } end }
                local applied, result, err, kind = pcall(activation.apply, ctx,
                    { id = fx.AGENT, agent_options = { tool_approval = { schema = 1 } } })
                tool_meta._registry_get = saved_get
                if not applied then error(result) end
                test.is_nil(result, case .. ": the step does not run")
                test.eq(kind, activation.FAILURE.STORAGE, case)
                test.contains(tostring(err), "registry unavailable", case)
                local stored = assert(approval_repo.get_grant(nil, grant.grant_id))
                test.eq(stored.status, "active", case .. ": no suspension is written")
                test.is_nil(stored.suspension_reason, case)
            end
        end)

        it("stores the grant suspensions of the evaluation when the batch was already closed", function()
            local ctx = new_ctx({ live = 1, policy = { approve_all = "off" } })
            local grant = create_tool_grant(ctx, MARKED)
            local turn_id = assert(approval_gate.turn_id(ctx))
            assert(approval_repo.transact(ctx.session_id, function(dbtx)
                return approval_repo.write_turn_fence(dbtx, ctx.session_id, turn_id, "stop")
            end))
            local op, batch = round(ctx, { { id = "call-1", registry_id = MARKED, args = { invoice = 7 } } })
            test.eq(batch.state, "closed")
            assert(message_handlers.process_tools(ctx, op))
            test.eq(launches(op.caller), 0)
            local stored = assert(approval_repo.get_grant(nil, grant.grant_id))
            test.eq(stored.status, "suspended")
            test.eq(stored.suspension_reason, "mode_not_permitted")
        end)

        it("runs a grant-backed UI action released before its binding expires, also with a short lifetime", function()
            local ui_action = "wippy.agent.tools:ui_action_highlight"
            local base = time.now():unix()
            local saved_now = activation._now
            activation._now = function() return base end
            local ok, failure = pcall(function()
                for _, ttl in ipairs({ 1, 5 }) do
                    local ctx = new_ctx({ live = 1, policy = { require = "all", approve_all = "tool" } })
                    create_tool_grant(ctx, ui_action)
                    local op = round(ctx, { { id = "call-ui", registry_id = ui_action, args = { selector = "#x" } } })
                    op.ui_action_runtime = { session_id = ctx.session_id, host_instance_id = "host-1",
                        delivery_handle = "handle-1", agent_actions_authorized = true, expires_at = base + ttl }
                    ctx.turn_state.ui_action_runtime = { attention_snapshot = { browser = true, conn_pid = "conn-1", groups = {
                        reads = { available = true }, ui_actions = { available = true },
                        visual_capture = { available = true }, context_control = { available = true },
                    } } }
                    assert(message_handlers.process_tools(ctx, op))
                    test.is_true(op.caller.launches["call-ui"], "TTL " .. ttl .. ": the call runs")
                end
            end)
            activation._now = saved_now
            if not ok then error(failure) end
        end)

        it("checks a tool grant whose tool is not in the registry as if the tool had no approve_all option", function()
            -- "tool" and "session" permit a tool grant without the option;
            -- "off" and "batch" do not.
            local expected = { tool = "active", session = "active", off = "suspended", batch = "suspended" }
            for _, mode in ipairs({ "tool", "session", "off", "batch" }) do
                local ctx = new_ctx({ live = 1, declared = "2026-11-19T10:00:00Z", policy = { approve_all = mode } })
                local grant = assert(tx.run(function(dbtx)
                    return approval_repo.create_grant(dbtx, {
                        grant_id = uuid.v7(), session_id = ctx.session_id, owner_id = ctx.user_id, epoch = ctx.session_id,
                        scope = "tool", registry_id = "app.approval:missing_tool", fingerprint = "sha256:" .. string.rep("a", 64),
                        created_by = ctx.user_id,
                    })
                end))
                ctx.agent_ctx = { get_current_traits = function() return { { id = activation.TRAIT_ID, context = { approve_all = mode } } } end }
                -- The real registry (not found), then a registry that returns nothing.
                local saved_get = tool_meta._registry_get
                local ok, failure = pcall(function()
                    for _, registry_get in ipairs({ saved_get or false, function() return nil end }) do
                        tool_meta._registry_get = registry_get or nil
                        assert(activation.apply(ctx, { id = fx.AGENT, agent_options = { tool_approval = { schema = 1 } } }))
                    end
                end)
                tool_meta._registry_get = saved_get
                if not ok then error(failure) end
                local stored = assert(approval_repo.get_grant(nil, grant.grant_id))
                test.eq(stored.status, expected[mode], mode)
                if expected[mode] == "suspended" then
                    test.eq(stored.suspension_reason, "mode_not_permitted", mode)
                end
            end
        end)

        it("asks again for a tool removed under a narrower mode and restored unchanged", function()
            local ctx = new_ctx({ live = 1, declared = "2026-11-19T10:00:00Z", policy = { approve_all = "tool" } })
            local grant = create_tool_grant(ctx, MARKED)
            local function switch(mode: string)
                ctx.agent_ctx = { get_current_traits = function() return { { id = activation.TRAIT_ID, context = { approve_all = mode } } } end }
                assert(activation.apply(ctx, { id = fx.AGENT, agent_options = { tool_approval = { schema = 1 } } }))
            end
            -- The tool leaves the registry while the mode narrows to "off".
            local saved_get = tool_meta._registry_get
            tool_meta._registry_get = function(id)
                if id == MARKED then return nil end
                error("unexpected registry read: " .. tostring(id))
            end
            local switched, switch_err = pcall(switch, "off")
            tool_meta._registry_get = saved_get
            if not switched then error(switch_err) end
            -- The identical entry is back, and so is the "tool" mode.
            switch("tool")
            local stored = assert(approval_repo.get_grant(nil, grant.grant_id))
            test.eq(stored.status, "suspended")
            test.eq(stored.suspension_reason, "mode_not_permitted")
            local op, batch = round(ctx, { { id = "call-1", registry_id = MARKED, args = { n = 1 } } })
            assert(message_handlers.process_tools(ctx, op))
            test.eq(launches(op.caller), 0, "the call asks again instead of running on the old grant")
            test.eq(records_by_call(ctx.session_id, batch.batch_id)["call-1"].state, "interrupted")
        end)

        it("runs nothing on the previous owner's grant when the owner changes between evaluation and release", function()
            local ctx = new_ctx({ live = 1 })
            create_tool_grant(ctx, GRANTED)
            -- The new owner is a real user, so the PostgreSQL foreign key on
            -- sessions.user_id holds.
            local new_owner = "approval-owner-" .. uuid.v7()
            wait_for_boot.ensure_user(new_owner)
            -- The release reads the context after evaluation and before its
            -- transaction: the owner changes there.
            local reads = 0
            ctx.reader.get_full_context = function()
                reads = reads + 1
                if reads == 2 then
                    local db = assert(sql.get(consts.get_db_resource()))
                    local _, update_err = db:execute("UPDATE sessions SET user_id = $1 WHERE session_id = $2",
                        { new_owner, ctx.session_id })
                    db:release()
                    if update_err then error(update_err) end
                end
                return {}, nil
            end
            local op, batch = round(ctx, { { id = "call-1", registry_id = GRANTED, args = { invoice = 7 } } })
            local _, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.eq(reads, 2, "the owner changed after evaluation")
            test.eq(launches(op.caller), 0, "nothing dispatches on the previous owner's grant")
            local record = records_by_call(ctx.session_id, batch.batch_id)["call-1"]
            test.eq(record.decided_via, "grant", "the evaluation matched the grant")
            test.eq(record.disposition, "not_run")
            test.eq(record.disposition_reason, "revoked")
            test.eq(row(op.call_message_ids["call-1"]).metadata.result.reason, "revoked")
        end)

        it("runs nothing when a finish is accepted while the release reads the context", function()
            local ctx = new_ctx({ live = 1 })
            create_tool_grant(ctx, GRANTED)
            ctx.reader.reset = function()
                ctx.approval_wake:notify("finish")
                return true
            end
            local op, batch = round(ctx, { { id = "call-1", registry_id = GRANTED, args = { invoice = 7 } } })
            assert(message_handlers.process_tools(ctx, op))
            test.eq(launches(op.caller), 0)
            test.eq(assert(approval_repo.get_batch(nil, batch.batch_id)).close_reason, "finish")
        end)

        it("runs and releases nothing when the policy evaluator raises", function()
            local ctx = new_ctx({ live = 1 })
            local op, batch = round(ctx, { { id = "call-1", registry_id = MARKED, args = { n = 1 } },
                { id = "call-2", registry_id = PLAIN, args = {} } })
            local saved = policy.evaluate
            policy.evaluate = function() error("evaluator failed") end
            local ok, err = pcall(message_handlers.process_tools, ctx, op)
            policy.evaluate = saved
            test.is_false(ok)
            test.contains(tostring(err), "evaluator failed")
            test.eq(op.caller.runs, 0, "caller:execute is never called")
            test.eq(assert(approval_repo.get_batch(nil, batch.batch_id)).state, "open", "the batch is not released")
        end)

        it("fails closed when a protected round has no approval binding", function()
            local ctx = new_ctx({ live = 1 })
            local op = round(ctx, { { id = "call-1", registry_id = PLAIN, args = {} } })
            op.approval = nil
            local _, err = message_handlers.process_tools(ctx, op)
            test.contains(tostring(err), "Tool approval check failed")
            test.eq(launches(op.caller), 0)
            test.eq(op.caller.runs, 0)
            test.contains(tostring(row(op.call_message_ids["call-1"]).metadata.result), "no approval binding")
        end)
    end)
end

return { run = test.run_cases(define_tests) }

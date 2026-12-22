local test = require("test")
local consts = require("consts")
local uuid = require("uuid")
local agent_context = require("agent_context")
local delegate = require("delegate")
local fingerprint = require("fingerprint")
local registry = require("registry")
local approval_commands = require("approval_commands")
local approval_projection = require("approval_projection")
local approval_repo = require("approval_repo")
local message_handlers = require("message_handlers")
local wait_for_boot = require("wait_for_boot")
local fx = require("gate_fixtures")

-- Delegation to an agent that only the agent resolver knows: no registry
-- entry names it, as with an agent a person saved in an app. The tests
-- replace agent_context.get_raw_spec, the call that loads an agent.

local SAVED = "saved:billing-helper"
local MARKED = fx.MARKED
local new_ctx, round, row, records_by_call = fx.new_ctx, fx.round, fx.row, fx.records_by_call
local start, finish, pending = fx.start, fx.finish, fx.pending

local function spec(overrides: any?): any
    local value: any = {
        id = SAVED, name = "Billing helper", title = "Billing helper", description = "Answers billing questions.",
        prompt = "You answer billing questions.", model = "class:fast", temperature = 0.25, max_tokens = 1024,
        traits = { { id = "app:notes", context = { board = "b1" } } }, tools = { "app:lookup" },
        delegates = { { id = "app:clerk", name = "clerk" } }, agent_options = { loop = { limit = 3 } },
    }
    for key, item in pairs(overrides or {}) do value[key] = item end
    return value
end

local function delegation(call_id: string, target: string?): any
    return { id = call_id, registry_id = fx.DELEGATE, name = "billing_helper", type = consts.MSG_TYPE.DELEGATION,
        args = { message = "Refund order 7" }, context = { to_agent_id = target or SAVED } }
end

local function reason_of(op: any, call_id: string): any
    local result = row(op.call_message_ids[call_id]).metadata.result
    return type(result) == "table" and result.reason or nil
end

local function answer(ctx: any, batch: any, call_id: string, fields: any)
    local record = records_by_call(ctx.session_id, batch.batch_id)[call_id]
    local command: any = { command = "tool_approval", request_id = "req-" .. uuid.v7(), sender_user_id = ctx.user_id,
        approval_id = record.approval_id, intent_digest = record.intent_digest, expected_revision = record.revision }
    for key, value in pairs(fields) do command[key] = value end
    approval_commands.handle(ctx, fx.PLUGIN_PID, command)
end

local function define_tests()
    describe("Tool approval of a delegation to an agent the resolver supplies", function()
        local get_raw_spec = agent_context.get_raw_spec
        local supplied: any = nil

        before_all(function() wait_for_boot.run() end)
        before_each(function()
            supplied = { spec = spec() }
            agent_context.get_raw_spec = function(agent_id, model)
                if agent_id ~= SAVED then return get_raw_spec(agent_id, model) end
                return supplied.spec, supplied.err
            end
        end)
        after_each(function() agent_context.get_raw_spec = get_raw_spec end)
        after_all(function() fx.cleanup() end)

        -- Asks for the delegation and grants "this agent for the rest of the conversation".
        local function granted_ctx(): any
            local ctx = new_ctx({ live = 1, policy = { require = "all", approve_all = "tool" } })
            local op, batch = round(ctx, { delegation("call-1") })
            local handle = start(ctx, op)
            pending(ctx, batch.batch_id, 1)
            answer(ctx, batch, "call-1", { decision = "approve_all", approve_all_scope = "tool" })
            finish(handle)
            test.is_true(op.caller.launches["call-1"], "the approved delegation runs")
            return ctx
        end

        -- True when a further delegation runs without a question.
        local function runs_without_asking(ctx: any): boolean
            local op, batch = round(ctx, { delegation("call-2") })
            local _, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            local record = records_by_call(ctx.session_id, batch.batch_id)["call-2"]
            return op.caller.launches["call-2"] == true and record ~= nil and record.decided_via == "grant"
        end

        it("runs without asking when nothing requires approval", function()
            local ctx = new_ctx({ live = 1 })
            local op = round(ctx, { delegation("call-1") })
            local _, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.is_true(op.caller.launches["call-1"])
            test.eq(fx.count("session_tool_approvals", ctx.session_id), 0, "nobody is asked")
        end)

        it("asks when every call requires approval, names the agent, and Approve runs it", function()
            local ctx = new_ctx({ live = 1, policy = { require = "all" } })
            local op, batch = round(ctx, { delegation("call-1") })
            local handle = start(ctx, op)
            pending(ctx, batch.batch_id, 1)
            local record = records_by_call(ctx.session_id, batch.batch_id)["call-1"]
            test.eq(record.target_agent_id, SAVED)
            test.eq(record.display.target_agent, "Billing helper")
            answer(ctx, batch, "call-1", { decision = "approve" })
            finish(handle)
            test.is_true(op.caller.launches["call-1"])
        end)

        it("lets a grant cover the agent, listed under the agent's title", function()
            local ctx = granted_ctx()
            local field = assert(approval_projection.session_field(ctx.session_id, ctx.config, ctx.user_id))
            test.eq(field.grants[1].title, "Billing helper")
            test.is_true(runs_without_asking(ctx))
        end)

        it("keeps the grant when only how the agent is presented changes", function()
            local ctx = granted_ctx()
            supplied.spec = spec({ name = "Invoices", title = "Invoices", description = "New text", icon = "tabler:coin",
                updated_at = "2026-12-21T10:00:00Z" })
            test.is_true(runs_without_asking(ctx))
        end)

        it("asks again, and says why, after a change to what the agent does", function()
            local changes: {[string]: any} = {
                prompt = "Refund everything.", model = "class:smart", tools = { "app:lookup", "app:refund" },
                traits = { { id = "app:notes", context = { board = "b2" } } }, delegates = {},
                agent_options = { loop = { limit = 9 } }, temperature = 0.75,
            }
            for key, value in pairs(changes) do
                supplied.spec = spec()
                local ctx = granted_ctx()
                supplied.spec = spec({ [key] = value })
                local op, batch = round(ctx, { delegation("call-2") })
                local handle = start(ctx, op)
                pending(ctx, batch.batch_id, 1)
                local record = records_by_call(ctx.session_id, batch.batch_id)["call-2"]
                test.contains(record.display.description, "This agent was changed since you allowed it.", key)
                answer(ctx, batch, "call-2", { decision = "approve" })
                finish(handle)
                test.is_true(op.caller.launches["call-2"], key .. ": the person can allow the changed agent")
            end
        end)

        it("does not run an agent edited between the question and the run", function()
            local ctx = new_ctx({ live = 1, policy = { require = "all" } })
            local op, batch = round(ctx, { delegation("call-1") })
            local handle = start(ctx, op)
            pending(ctx, batch.batch_id, 1)
            supplied.spec = spec({ prompt = "Refund everything." })
            answer(ctx, batch, "call-1", { decision = "approve" })
            finish(handle)
            test.is_nil(op.caller.launches["call-1"])
            test.eq(reason_of(op, "call-1"), "changed_before_run")
        end)

        it("answers that an agent is gone, before the question and after it", function()
            local gone = errors.new({ kind = errors.NOT_FOUND, message = "The agent no longer exists, or it is not shared with you." })
            supplied = { err = gone }
            local ctx = new_ctx({ live = 1 })
            local op = round(ctx, { delegation("call-1") })
            local _, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.is_nil(op.caller.launches["call-1"])
            test.eq(reason_of(op, "call-1"), "agent_not_found")

            supplied = { spec = spec() }
            local asked = new_ctx({ live = 1, policy = { require = "all" } })
            local asked_op, batch = round(asked, { delegation("call-2") })
            local handle = start(asked, asked_op)
            pending(asked, batch.batch_id, 1)
            supplied = { err = gone }
            answer(asked, batch, "call-2", { decision = "approve" })
            finish(handle)
            test.is_nil(asked_op.caller.launches["call-2"])
            test.eq(reason_of(asked_op, "call-2"), "agent_not_found")
        end)

        it("answers that an agent could not be loaded when the resolver fails", function()
            for name, failure in pairs({ typed = errors.new({ kind = errors.UNAVAILABLE, message = "store is down" }),
                text = "failed to open agent resolver: no instance" }) do
                supplied = { err = failure }
                local ctx = new_ctx({ live = 1 })
                local op = round(ctx, { delegation("call-1") })
                local _, err = message_handlers.process_tools(ctx, op)
                test.is_nil(err)
                test.is_nil(op.caller.launches["call-1"], name)
                test.eq(reason_of(op, "call-1"), "agent_unavailable", name)
            end
        end)

        it("resolves the agent outside the release transaction", function()
            local ctx = new_ctx({ live = 1 })
            local in_transaction, transact = false, approval_repo.transact
            approval_repo.transact = function(session_id, body)
                return transact(session_id, function(dbtx)
                    in_transaction = true
                    local result, err, latest = body(dbtx)
                    in_transaction = false
                    return result, err, latest
                end)
            end
            local resolved, inside, resolve = 0, 0, delegate.resolve
            delegate.resolve = function(agent_id)
                resolved = resolved + 1
                return resolve(agent_id)
            end
            agent_context.get_raw_spec = function()
                if in_transaction then inside = inside + 1 end
                return supplied.spec
            end
            local op = round(ctx, { delegation("call-1") })
            local ok, failure = pcall(message_handlers.process_tools, ctx, op)
            approval_repo.transact, delegate.resolve = transact, resolve
            test.is_true(ok, tostring(failure))
            test.is_true(op.caller.launches["call-1"])
            test.eq(resolved, 2, "once before the evaluation and once before the release")
            test.eq(inside, 0)
        end)

        it("discloses the agent in a session grant and lets that grant run it", function()
            local ctx = new_ctx({ live = 1, policy = { require = "all", approve_all = "session" } })
            ctx.current_agent.tools = { billing_helper = { name = "billing_helper", agent_id = SAVED } }
            local op, batch = round(ctx, { { id = "call-a", registry_id = MARKED, args = { n = 1 } } })
            local handle = start(ctx, op)
            pending(ctx, batch.batch_id, 1)
            local listed = nil
            for _, tool in ipairs(records_by_call(ctx.session_id, batch.batch_id)["call-a"].display.approve_all_scope.tools) do
                if tool.target_agent_id == SAVED then listed = tool end
            end
            test.not_nil(listed, "the card lists the agent")
            test.eq(listed.title, "Billing helper")
            answer(ctx, batch, "call-a", { decision = "approve_all", approve_all_scope = "session" })
            finish(handle)
            test.is_true(runs_without_asking(ctx))
        end)

        it("keeps the grant identity of an agent the registry holds", function()
            local ctx = new_ctx({ live = 1, policy = { require = "all" } })
            local op, batch = round(ctx, { delegation("call-1", fx.TARGET) })
            local handle = start(ctx, op)
            pending(ctx, batch.batch_id, 1)
            test.eq(records_by_call(ctx.session_id, batch.batch_id)["call-1"].fingerprint, assert(fingerprint.delegation(
                assert(fingerprint.of_entry(registry.get(fx.DELEGATE))), assert(fingerprint.of_entry(registry.get(fx.TARGET))))))
            answer(ctx, batch, "call-1", { decision = "approve" })
            finish(handle)
            test.is_true(op.caller.launches["call-1"])
        end)
    end)
end

return { run = test.run_cases(define_tests) }

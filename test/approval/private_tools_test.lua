local test = require("test")
local json = require("json")
local policy = require("policy")
local trait_config = require("trait_config")
local activation = require("activation")
local tool_meta = require("tool_meta")
local private_tools = require("private_tools")
local approval_gate = require("approval_gate")
local approval_events = require("approval_events")
local approval_repo = require("approval_repo")
local recovery = require("approval_recovery")
local message_handlers = require("message_handlers")
local message_repo = require("message_repo")
local projection = require("details_projection")
local wait_for_boot = require("wait_for_boot")
local fx = require("gate_fixtures")

local function effective(require_value: string, mode: string?): any
    return { require = require_value, enforcement = mode == "off" and "off" or "enforce",
        agent_opted_in = mode ~= "no_trait", approve_all = "session" }
end

local function define_tests()
    describe("Private tools are invisible", function()
        local saved, logs, clock, sink
        before_all(function() wait_for_boot.run() end)
        before_each(function()
            saved = { registry = tool_meta._registry_get, schema = tool_meta._schema,
                enforcement = activation._enforcement, wait = approval_gate._wait, find = message_repo.find }
            clock, logs = 1000, {}
            sink = {}
            for _, level in ipairs({ "error", "info", "warn" }) do
                sink[level] = function(_, message, fields)
                    logs[#logs + 1] = { level = level, message = message, fields = fields }
                end
            end
            private_tools._logger, private_tools._now = sink, function() return clock end
            approval_gate._logger, recovery._logger = sink, sink
            private_tools.reset_logs()
        end)
        after_each(function()
            tool_meta._registry_get, tool_meta._schema = saved.registry, saved.schema
            activation._enforcement, approval_gate._wait = saved.enforcement, saved.wait
            message_repo.find = saved.find
            private_tools._logger, private_tools._now, private_tools._find = nil, nil, nil
            approval_gate._logger, recovery._logger = nil, nil
            private_tools.reset_logs()
            fx.cleanup()
        end)

        for _, require_value in ipairs({ "marked", "all", "all_strict" }) do
            for _, mode in ipairs({ "active", "off", "no_trait" }) do
                it("B8 table " .. require_value .. " " .. mode, function()
                    local cases = {
                        { row_type = "function", required = false },
                        { row_type = "function", required = true },
                        { row_type = "private_function", required = false },
                        { row_type = "private_function", required = true },
                        { row_type = "delegation", required = true },
                    }
                    for _, case in ipairs(cases) do
                        local call = { call_id = "unit", row_type = case.row_type,
                            approval = { required = case.required, warnings = {} } }
                        local result = policy.evaluate(call, effective(require_value, mode), {}, {})
                        local expected = "allow"
                        if mode == "active" then
                            if case.row_type == "private_function" then
                                if case.required or require_value == "all_strict" then expected = "settle" end
                            elseif require_value ~= "marked" or (case.required and case.row_type ~= "delegation") then
                                expected = "ask"
                            end
                        end
                        test.eq(result.decision, expected, (json.encode(case)))
                        test.is_nil(result.grant_id)
                        if expected == "settle" then test.eq(result.reason, "private_approval_config_invalid") end
                    end
                end)
            end
        end

        it("B8 merge keeps all_strict in every stored and current ordering", function()
            local values = { "marked", "all", "all_strict" }
            for left, old in ipairs(values) do
                for right, current in ipairs(values) do
                    local stored = activation.merge(nil, assert(trait_config.normalize({ require = old })))
                    local settings = assert(trait_config.normalize({ require = current }))
                    local expected = values[math.max(left, right)]
                    test.eq(assert(trait_config.effective(stored, settings)).require, expected)
                    local merged = activation.merge(stored, settings) or stored
                    test.eq(merged.require, expected)
                end
            end
        end)

        it("B8 privacy helper unifies registry stored validated and schema sources", function()
            tool_meta._registry_get = function(id) return { meta = { private = id == "registry" } } end
            tool_meta._schema = function(id) return { meta = { private = id == "schema" } } end
            test.is_true(tool_meta.private("function", "registry"))
            test.is_true(tool_meta.private("function", "schema"))
            test.is_true(tool_meta.private("private_function", "public"))
            test.is_true(tool_meta.private("function", "public", { private = true }))
            for _, value in ipairs({ "true", 1, {} }) do
                test.is_false(tool_meta.private("function", "public", { private = value }))
            end
            test.is_false(tool_meta.private("delegation", "registry", { private = true }))
            for _, source in ipairs({
                { type = "function", metadata = { registry_id = "registry" } },
                { type = "function", metadata = { registry_id = "schema" } },
                { type = "private_function", metadata = { registry_id = "public" } },
                { type = "function", metadata = { registry_id = "public", private = true } },
            }) do
                source.metadata.approval = { state = "pending", display = { title = "PRIVATE" } }
                test.is_nil(projection.row(source, { call_details = { arguments = "full" } }))
                test.is_false(projection.visible(source))
                test.is_nil(projection.event("function_call", source, {}))
            end
            for _, mark in ipairs({ true, "required", "malformed", 1, { required = "malformed" } }) do
                test.eq(private_tools.conflict(effective("marked"), "function", "public",
                    { private = true, approval = mark }), private_tools.REQUIRED)
            end
        end)

        it("B8 bind filter covers bind rebind overlays additions and stored all_strict", function()
            tool_meta._registry_get, tool_meta._schema = function() return nil end, function() return nil end
            activation._enforcement = function() return "enforce" end
            local settings = assert(trait_config.normalize({ require = "all_strict" }))
            local ctx = { session_id = "bind-session", config = { agent_id = "bind-agent",
                tool_approval = activation.merge(nil, settings) },
                agent_ctx = { active_traits = { { id = activation.TRAIT_ID, context = { require = "marked" } } } } }
            local agent = { agent_options = { tool_approval = {} }, tools = {
                private = { registry_id = "private", meta = { private = true } },
                public = { registry_id = "public" },
                delegation = { registry_id = "delegate", agent_id = "target", meta = { private = true } },
            } }
            local no_tools = { agent_options = { tool_approval = {} } }
            test.eq(activation.bind(ctx, no_tools), no_tools)
            test.is_nil(no_tools.tools)
            local public_only = { agent_options = { tool_approval = {} }, tools = {
                public = { registry_id = "public" },
            } }
            test.eq(activation.bind(ctx, public_only), public_only)
            for _ = 1, 2 do
                local bound = activation.bind(ctx, agent)
                test.is_true(bound ~= agent)
                test.is_nil(bound.tools.private)
                test.not_nil(bound.tools.public)
                test.not_nil(bound.tools.delegation)
                test.not_nil(agent.tools.private, "cached agent stays intact")
            end
            agent.tools.added = { registry_id = "added", meta = { private = true, approval = "required" } }
            test.is_nil(activation.bind(ctx, agent).tools.added)
            ctx.agent_ctx.active_traits = { { id = activation.TRAIT_ID, context = { require = "all" } } }
            test.is_nil(activation.bind(ctx, agent).tools.private, "stored strict beats overlay all")
            ctx.config.tool_approval = nil
            local allowed = activation.bind(ctx, agent)
            test.not_nil(allowed.tools.private)
            test.is_nil(allowed.tools.added)
            local allowed_log = assert(logs[#logs])
            test.eq(allowed_log.message, "require: all lets these private tools run without approval: private. Use require: all_strict to forbid private tools in this agent.")
            activation._enforcement = function() return "off" end
            test.eq(activation.bind(ctx, agent), agent)
            test.not_nil(activation.bind(ctx, agent).tools.added)
            ctx.agent_ctx.active_traits, agent.agent_options = {}, {}
            activation._enforcement = function() return "enforce" end
            test.eq(activation.bind(ctx, agent), agent)
            test.not_nil(activation.bind(ctx, agent).tools.added, "no trait also runs contradictory tools")
        end)

        it("B8 logs exact errors fields startup scan and rate limits without content", function()
            private_tools._find = function() return {
                { id = "private", meta = { private = true, approval = { required = "bad" } } },
                { id = "public", meta = { approval = true } },
            } end
            private_tools.startup()
            test.eq(#logs, 1)
            local startup_log = assert(logs[1])
            test.eq(startup_log.level, "error")
            test.eq(startup_log.message, "Private tool needs approval, so it will not run. A private tool cannot show an approval card. Fix one of: remove its approval requirement (and use require: marked or all on the agent), or remove private: true and hide its content with display levels.")
            test.eq(startup_log.fields.phase, "startup")
            test.eq(startup_log.fields.agent_id, json.null)
            local ctx = { session_id = "s", config = { agent_id = "a" }, arguments = "SECRET" }
            for _, phase in ipairs({ "bind", "dispatch", "recovery" }) do
                private_tools.log(phase, private_tools.STRICT, ctx, "p", "c", effective("all_strict"))
                local logged = assert(logs[#logs])
                test.eq(logged.message, "Private tool is not allowed under require: all_strict, so it will not run. A private tool cannot show an approval card. Fix one of: use require: all (private tools then run without approval), or remove private: true and hide its content with display levels.")
                test.eq(logged.fields.phase, phase)
                test.eq(logged.fields.require, "all_strict")
                test.eq(logged.fields.enforcement, "enforce")
                test.eq(logged.fields.agent_id, "a")
                test.eq(logged.fields.session_id, "s")
                test.eq(logged.fields.call_id, "c")
                test.eq(logged.fields.tool_id, "p")
                test.eq(logged.fields.reason, private_tools.STRICT)
            end
            private_tools.log("dispatch", private_tools.STRICT, ctx, "p", "changed", effective("all_strict"))
            test.eq(#logs, 4)
            clock = clock + 60
            private_tools.log("dispatch", private_tools.STRICT, ctx, "p", "changed", effective("all_strict"))
            local repeated_log = assert(logs[#logs])
            test.eq(repeated_log.fields.suppressed, 1)
            private_tools.reset_logs()
            logs = {}
            for index = 1, 101 do private_tools.log("bind", private_tools.REQUIRED, ctx, "tool-" .. index, nil, nil) end
            test.eq(#logs, 100)
            clock = clock + 60
            private_tools.log("bind", private_tools.REQUIRED, ctx, "tool-101", nil, nil)
            local capped_log = assert(logs[#logs])
            test.eq(capped_log.fields.suppressed, 1)
            test.is_nil((json.encode(logs):find("SECRET", 1, true)))
            local allowed = { phase = true, reason = true, agent_id = true, tool_id = true, session_id = true,
                call_id = true, require = true, enforcement = true, suppressed = true }
            for _, logged in ipairs(logs) do
                for key in pairs(logged.fields) do test.is_true(allowed[key] == true, key) end
            end
            private_tools.reset_logs()
            logs, clock = {}, 2000
            for index = 1, 50 do private_tools.log("bind", private_tools.REQUIRED, ctx, "early-" .. index, nil, nil) end
            clock = 2059
            for index = 1, 50 do private_tools.log("bind", private_tools.REQUIRED, ctx, "late-" .. index, nil, nil) end
            clock = 2060
            for index = 1, 51 do private_tools.log("bind", private_tools.REQUIRED, ctx, "next-" .. index, nil, nil) end
            test.eq(#logs, 150, "the process cap applies to a rolling 60-second window")
        end)

        it("B8 dispatch guard quarantines changed arguments and ends only after public peers settle", function()
            local ctx, captured = fx.new_ctx({ live = 1 })
            local function attempt(id, marked)
                local op = fx.round(ctx, {
                    { id = id, registry_id = fx.PRIVATE, type = "private_function", args = { changed = id } },
                    { id = "public-" .. id, registry_id = fx.PLAIN, args = {} },
                })
                op.validated_tools[id].meta = { private = true, approval = marked and "required" or nil }
                local result, err = message_handlers.process_tools(ctx, op)
                test.is_nil(err)
                test.is_nil(op.caller.launches[id])
                test.is_true(op.caller.launches["public-" .. id])
                local row = fx.row(op.call_message_ids[id])
                test.eq(row.metadata.status, "error")
                test.eq(row.metadata.outcome, "not_approved")
                test.is_false(row.metadata.result.executed)
                test.eq(row.metadata.result.reason, "private_approval_config_invalid")
                test.eq(row.metadata.result.instruction, "This tool cannot run here. Do not call it again. Continue with the other tools.")
                test.is_nil(projection.row(row, {}))
                for _, update in ipairs(captured.updates) do test.is_true(update.id ~= id) end
                return result
            end
            test.is_true(fx.has_continue(attempt("first", true)))
            test.is_false(fx.has_continue(attempt("second", false)))
            test.eq(#captured.notices, 1)
            test.eq(captured.notices[1].message, "I could not complete this request.")
            test.eq(fx.count("session_tool_approvals", ctx.session_id), 0)
            test.is_nil(assert(approval_repo.read_activity(nil, ctx.session_id)).activity)
            test.eq(assert(logs[1]).fields.phase, "dispatch")
        end)

        for _, mode in ipairs({ "off", "no_trait" }) do
            it("B8 inactive dispatch runs contradictory private tools " .. mode, function()
                local ctx, captured = fx.new_ctx({ policy = { require = "all_strict",
                    enforcement = mode == "off" and "off" or "enforce", agent_opted_in = mode ~= "no_trait" } })
                local op = fx.round(ctx, { { id = "private", registry_id = fx.PRIVATE, type = "private_function" } })
                op.validated_tools.private.meta = { private = true, approval = true }
                assert(message_handlers.process_tools(ctx, op))
                test.is_true(op.caller.launches.private)
                test.eq(#captured.updates, 0)
                test.eq(fx.count("session_tool_approvals", ctx.session_id), 0)
            end)
        end

        it("B8 mixed approvals settle the private guard first and disclose only public scope", function()
            local ctx, captured = fx.new_ctx({ live = 1, policy = { approve_all = "session" } })
            ctx.current_agent.tools = {
                marked = { registry_id = fx.MARKED },
                plain = { registry_id = fx.PLAIN },
                private = { registry_id = fx.PRIVATE },
            }
            local op, batch = fx.round(ctx, {
                { id = "private", registry_id = fx.PRIVATE, type = "private_function" },
                { id = "public", registry_id = fx.MARKED },
            })
            op.validated_tools.private.meta = { private = true, approval = "required" }
            approval_gate._wait = function()
                test.eq(fx.row(op.call_message_ids.private).metadata.outcome, "not_approved")
                local records = fx.records_by_call(ctx.session_id, batch.batch_id)
                test.is_nil(records.private)
                local record = assert(records.public)
                test.eq(record.offered.approve_all.scope, "session")
                test.eq(record.display.approve_all_scope.covered_count, 1)
                test.eq(#record.display.approve_all_scope.tools, 1)
                test.eq(record.display.approve_all_scope.tools[1].registry_id, fx.MARKED)
                assert(approval_repo.transact(ctx.session_id, function(dbtx)
                    return approval_repo.decide(dbtx, ctx.session_id, record.approval_id, record.revision,
                        { state = "approved", decided_via = "user", decided_by = ctx.user_id })
                end))
                return { release = true }
            end
            assert(message_handlers.process_tools(ctx, op))
            test.is_true(op.caller.launches.public)
            test.is_nil(op.caller.launches.private)
            for _, update in ipairs(captured.updates) do test.is_true(update.id ~= "private") end
            local row = fx.row(op.call_message_ids.public)
            row.metadata.approval.display.approve_all_scope = { scope = "session", tools = { "malformed" } }
            local projected = assert(projection.row(row, {}))
            test.eq(projected.metadata.approval.offered.approve_all, json.null)
            test.is_nil(projected.metadata.approval.display.approve_all_scope)
        end)

        it("S5.1 FR-003 excludes public tool_asks_user from Approve all lists counts and records", function()
            local entries = { [fx.PLAIN] = tool_meta.entry(fx.PLAIN), [fx.MARKED] = tool_meta.entry(fx.MARKED) }
            local own = {}
            for key, value in pairs(entries[fx.PLAIN]) do own[key] = value end
            own.meta = {}
            for key, value in pairs(entries[fx.PLAIN].meta) do own.meta[key] = value end
            own.meta.approval = "tool_asks_user"
            entries[fx.PLAIN] = own
            tool_meta._registry_get = function(id) return entries[id] end
            tool_meta._schema = function() return nil end
            local ctx = fx.new_ctx({ live = 1, policy = { require = "all", approve_all = "session" } })
            ctx.approval_surfaces.connections = { own = true }
            ctx.turn_state.ui_action_runtime = { attention_snapshot = { browser = true, conn_pid = "own", groups = {} } }
            ctx.current_agent.tools = { own = { registry_id = fx.PLAIN }, marked = { registry_id = fx.MARKED } }
            local op, batch = fx.round(ctx, { { id = "own", registry_id = fx.PLAIN }, { id = "marked", registry_id = fx.MARKED } })
            op.validated_tools.own.meta = own.meta
            approval_gate._wait = function()
                local records = fx.records_by_call(ctx.session_id, batch.batch_id)
                test.is_nil(records.own)
                local record = assert(records.marked)
                test.eq(record.display.approve_all_scope.covered_count, 1)
                test.eq(#record.display.approve_all_scope.tools, 1)
                test.eq(record.display.approve_all_scope.tools[1].registry_id, fx.MARKED)
                assert(approval_repo.transact(ctx.session_id, function(dbtx)
                    return approval_repo.decide(dbtx, ctx.session_id, record.approval_id, record.revision,
                        { state = "approved", decided_via = "user", decided_by = ctx.user_id })
                end))
                return { release = true }
            end
            assert(message_handlers.process_tools(ctx, op))
            test.is_true(op.caller.launches.own)
            test.eq(fx.count("session_tool_approvals", ctx.session_id), 1)
            test.eq(fx.count("session_tool_approval_grants", ctx.session_id), 0)
        end)

        it("S5.3 FR-006 dispatch rejects stale own UI without a card while approval is inactive", function()
            local ctx = fx.new_ctx({ protected = false })
            local op = fx.round(ctx, { { id = "own", registry_id = fx.PLAIN } })
            op.validated_tools.own.meta = { approval = "tool_asks_user" }
            assert(message_handlers.process_tools(ctx, op))
            test.is_nil(op.caller.launches.own)
            test.eq(fx.row(op.call_message_ids.own).metadata.outcome, "unavailable")
            test.eq(fx.count("session_tool_approvals", ctx.session_id), 0)
        end)

        it("B8 preserves loaded privacy through dispatch and history", function()
            for _, source in ipairs({ "registry", "schema", "validated", "stored" }) do
                local ctx, captured = fx.new_ctx({ live = 1, policy = { require = "all" } })
                local id = source == "registry" and fx.PRIVATE or fx.PLAIN
                local op = fx.round(ctx, { { id = source, registry_id = id,
                    type = source == "stored" and "private_function" or "function" } })
                if source == "validated" then op.validated_tools[source].meta = { private = true } end
                tool_meta._schema = function(tool_id)
                    if source == "schema" and tool_id == id then return { meta = { private = true } } end
                    return nil
                end
                assert(message_handlers.process_tools(ctx, op))
                test.is_true(op.caller.launches[source], source)
                test.eq(#captured.updates, 0, source)
                test.eq(fx.count("session_tool_approvals", ctx.session_id), 0, source)
                test.is_nil(projection.row(fx.row(op.call_message_ids[source]), {}), source)
            end
        end)

        it("B8 rechecks privacy before release", function()
            local ctx, captured = fx.new_ctx({ live = 1 })
            local op, batch = fx.round(ctx, { { id = "changed", registry_id = fx.MARKED } })
            approval_gate._wait = function()
                local record = assert(fx.records_by_call(ctx.session_id, batch.batch_id).changed)
                assert(approval_repo.transact(ctx.session_id, function(dbtx)
                    return approval_repo.decide(dbtx, ctx.session_id, record.approval_id, record.revision,
                        { state = "approved", decided_via = "user", decided_by = ctx.user_id })
                end))
                tool_meta._schema = function(id)
                    if id == fx.MARKED then return { meta = { private = true, approval = "required" } } end
                    return nil
                end
                captured.updates = {}
                return { release = true }
            end
            assert(message_handlers.process_tools(ctx, op))
            test.is_nil(op.caller.launches.changed)
            local row = fx.row(op.call_message_ids.changed)
            test.eq(row.metadata.outcome, "not_approved")
            test.eq(row.metadata.result.reason, "private_approval_config_invalid")
            test.is_nil(projection.row(row, {}))
            test.eq(#captured.updates, 0)
            test.eq(assert(logs[1]).fields.phase, "dispatch")
        end)

        it("B8 recovery interrupts a pending 0.7.x private request without publication", function()
            for _, protected in ipairs({ true, false }) do
                local ctx, op, batch, captured = fx.crashed_batch({ calls = {
                    { id = "call-a", registry_id = fx.PRIVATE, type = "private_function", args = { secret = "SECRET" } },
                }, requests = { ["call-a"] = "pending" }, no_controls = true })
                assert(recovery.recover_calls(ctx.session_id, nil, protected, ctx.upstream))
                local record = assert(fx.records_by_call(ctx.session_id, batch.batch_id)["call-a"])
                test.eq(record.state, "interrupted")
                test.eq(record.disposition, "not_run")
                test.eq(fx.row(op.call_message_ids["call-a"]).metadata.outcome, "not_approved")
                test.is_nil(assert(approval_repo.read_activity(nil, ctx.session_id)).activity)
                test.eq(#captured.updates, 0)
                test.eq(assert(logs[1]).fields.phase, "recovery")
                test.is_nil((json.encode(logs):find("SECRET", 1, true)))
                test.eq((recovery.recover_calls(ctx.session_id, nil, protected, ctx.upstream)), 0)
            end
        end)

        it("B8b unprotected recovery leaves unrelated activity unchanged and reports storage errors", function()
            local empty, empty_captured = fx.new_ctx({ protected = false })
            local before = assert(approval_repo.read_activity(nil, empty.session_id))
            assert(recovery.reconcile(empty.session_id, false, empty.upstream))
            test.eq(assert(approval_repo.read_activity(nil, empty.session_id)).revision, before.revision)
            test.eq(#empty_captured.session_updates, 0)

            local ctx, _, batch = fx.crashed_batch({ calls = {
                { id = "public", registry_id = fx.MARKED },
            }, requests = { public = "pending" }, no_controls = true })
            local activity = assert(approval_repo.read_activity(nil, ctx.session_id))
            assert(recovery.reconcile(ctx.session_id, false, ctx.upstream))
            test.eq(assert(approval_repo.read_activity(nil, ctx.session_id)).revision, activity.revision)
            test.eq(assert(fx.records_by_call(ctx.session_id, batch.batch_id).public).state, "pending")
            message_repo.find = function(_, opts)
                test.not_nil(opts.tx)
                return nil, "simulated storage read error"
            end
            local reconciled, err = recovery.reconcile(ctx.session_id, false, ctx.upstream)
            test.is_nil(reconciled)
            test.eq(err, "simulated storage read error")
        end)

        it("B8 recovery keeps a possibly dispatched private call unknown and never replays", function()
            local ctx, op, batch, captured = fx.crashed_batch({ calls = {
                { id = "call-a", registry_id = fx.PRIVATE, type = "private_function" },
            }, requests = { ["call-a"] = "approved" }, no_controls = true })
            local record = assert(fx.records_by_call(ctx.session_id, batch.batch_id)["call-a"])
            assert(approval_repo.transact(ctx.session_id, function(dbtx)
                assert(approval_repo.set_disposition(dbtx, ctx.session_id, record.approval_id, "dispatched", nil, record.revision))
                return approval_repo.release_batch(dbtx, batch.batch_id)
            end))
            assert(recovery.recover_calls(ctx.session_id, nil, true, ctx.upstream))
            test.eq(fx.row(op.call_message_ids["call-a"]).metadata.outcome, "unknown")
            test.eq(#captured.updates, 0)
            test.eq(fx.launches(op.caller), 0)
        end)

        it("B8 publish retries failures and marks success once in gate and recovery", function()
            local ctx = fx.new_ctx()
            local calls = 0
            ctx.upstream.send_message_update = function()
                calls = calls + 1
                if calls == 1 then return nil, "SECRET raw transport exception" end
                return true
            end
            local record = { approval_id = "approval", session_id = ctx.session_id, call_id = "call",
                tool_message_id = "missing-row", registry_id = fx.PLAIN, row_type = "function", revision = 1 }
            local run = { items = {}, published = {} }
            approval_gate._publish_records(ctx, run, { record })
            test.is_nil(run.published.approval)
            local warning = assert(logs[#logs])
            test.eq(warning.level, "warn")
            test.eq(warning.fields.approval_id, "approval")
            test.eq(warning.fields.session_id, ctx.session_id)
            test.eq(warning.fields.reason, "send_failed")
            approval_gate._publish_records(ctx, run, { record })
            approval_gate._publish_records(ctx, run, { record })
            test.eq(calls, 2)
            test.eq(run.published.approval, 1)
            calls = 0
            recovery.publish(ctx.upstream, { record }, nil)
            test.not_nil(ctx.upstream.approval_recovery_pending.approval)
            recovery.publish(ctx.upstream, {}, nil)
            recovery.publish(ctx.upstream, { record }, nil)
            test.eq(calls, 2)
            test.eq(ctx.upstream.approval_recovery_published.approval, 1)
            record.row_type = "private_function"
            test.is_true((approval_events.publish_record(ctx.upstream, record, "private", "now")))
            test.eq(calls, 2)
            test.is_nil((json.encode(logs):find("SECRET", 1, true)))
        end)
    end)
end

return test.run_cases(define_tests)

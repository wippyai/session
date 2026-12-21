local test = require("test")
local json = require("json")
local policy = require("policy")
local trait_config = require("trait_config")
local activation = require("activation")
local tool_meta = require("tool_meta")
local private_tools = require("private_tools")
local limited_log = require("limited_log")
local approval_gate = require("approval_gate")
local approval_events = require("approval_events")
local approval_repo = require("approval_repo")
local approval_projection = require("approval_projection")
local details_timing = require("details_timing")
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
                enforcement = activation._enforcement, wait = approval_gate._wait, find = message_repo.find,
                gate = message_handlers._approval_gate, grants = approval_repo.list_grants,
                request = approval_repo.create_request, timestamp = approval_repo.timestamp,
                activity = approval_repo.write_activity, now = activation.now, transact = approval_repo.transact,
                timing_now = details_timing._now, log_now = limited_log._now, emit = limited_log.emit }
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
            message_handlers._approval_gate = saved.gate
            approval_repo.list_grants, approval_repo.create_request = saved.grants, saved.request
            approval_repo.timestamp, approval_repo.write_activity = saved.timestamp, saved.activity
            activation.now = saved.now
            approval_repo.transact = saved.transact
            details_timing._now = saved.timing_now
            limited_log._now, limited_log.emit = saved.log_now, saved.emit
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
                for _, mark in ipairs({ "unmarked", "required", "tool_asks_user" }) do
                    it("SC-001 FR-003 FR-007 private payloads " .. require_value .. " " .. mode .. " " .. mark, function()
                        local ctx, captured = fx.new_ctx({ live = 1, policy = {
                            require = require_value, approve_all = "session",
                            enforcement = mode == "off" and "off" or "enforce", agent_opted_in = mode ~= "no_trait",
                        } })
                        local entries = {}
                        for _, id in ipairs({ fx.PRIVATE, fx.PLAIN, fx.GRANTED }) do entries[id] = assert(tool_meta.entry(id)) end
                        local entry = {}
                        for key, value in pairs(entries[fx.PRIVATE]) do entry[key] = value end
                        entry.meta = {}
                        for key, value in pairs(entries[fx.PRIVATE].meta) do entry.meta[key] = value end
                        entry.meta.approval = mark ~= "unmarked" and mark or nil
                        entries[fx.PRIVATE] = entry
                        tool_meta._registry_get = function(id) return entries[id] end
                        tool_meta._schema = function() return nil end
                        ctx.approval_surfaces.connections = { own = true }
                        ctx.turn_state.ui_action_runtime = { attention_snapshot = { browser = true, conn_pid = "own", groups = {} } }
                        ctx.current_agent.tools = { private = { registry_id = fx.PRIVATE }, public = { registry_id = fx.PLAIN } }
                        local public_grant = fx.create_tool_grant(ctx, fx.GRANTED)
                        local name, argument, result_value = "B14_PRIVATE_NAME", "B14_PRIVATE_ARGUMENT", "B14_PRIVATE_RESULT"
                        local duration, tick = 731119, 0
                        details_timing._now = function() return tick end
                        local caller = fx.fake_caller()
                        caller.executor = {
                            with_context = function(self) return self end,
                            call = function(_, id)
                                tick = tick + (id == fx.PRIVATE and duration or 17)
                                return id == fx.PRIVATE and result_value or "B14_PUBLIC_RESULT"
                            end,
                        }
                        -- Like the real caller (wippy/agent tools/caller.lua), an entry the
                        -- gate settled arrives with valid = false and never launches.
                        caller.execute = function(self, _, tools)
                            local results = {}
                            for call_id, tool in pairs(tools) do
                                if tool.valid then
                                    self.launches[call_id] = true
                                    results[call_id] = { tool_call = tool,
                                        result = self.executor:with_context({ call_id = call_id }):call(tool.registry_id, tool.args) }
                                else
                                    results[call_id] = { error = tool.error, tool_call = tool }
                                end
                            end
                            return results
                        end
                        local op, batch = fx.round(ctx, {
                            { id = "private", name = name, registry_id = fx.PRIVATE, type = "private_function", args = { secret = argument } },
                            { id = "public", name = "B14_PUBLIC_NAME", registry_id = fx.PLAIN, args = {} },
                        }, caller)
                        approval_gate._wait = function()
                            local records = fx.records_by_call(ctx.session_id, batch.batch_id)
                            test.is_nil(records.private)
                            local record = assert(records.public)
                            assert(approval_repo.transact(ctx.session_id, function(dbtx)
                                return approval_repo.decide(dbtx, ctx.session_id, record.approval_id, record.revision,
                                    { state = "approved", decided_via = "user", decided_by = ctx.user_id })
                            end))
                            return { release = true }
                        end
                        local outcome, err = message_handlers.process_tools(ctx, op)
                        test.is_nil(err)
                        test.not_nil(outcome)
                        test.is_true(caller.launches.public, "public peer runs in every cell")
                        local blocked = mode == "active" and mark ~= "tool_asks_user"
                            and (mark == "required" or require_value == "all_strict")
                        local private_row = fx.row(op.call_message_ids.private)
                        test.contains(json.encode(private_row), argument, "the private argument was stored")
                        if blocked then
                            test.is_nil(caller.launches.private)
                            test.eq(private_row.metadata.outcome, "not_approved")
                            test.eq(private_row.metadata.result.reason, "private_approval_config_invalid")
                            test.is_nil(private_row.metadata.duration_ms, "a blocked private call never starts its timer")
                        else
                            test.is_true(caller.launches.private)
                            test.eq(private_row.metadata.result, result_value)
                            test.eq(private_row.metadata.duration_ms, duration, "private timing was captured")
                        end
                        local full = { call_details = { arguments = "full", result = "full", error = "full", timing = "full" } }
                        local history = projection.rows({ private_row, fx.row(op.call_message_ids.public) }, full)
                        test.eq(#history, 1, "history keeps only the public peer")
                        test.eq(history[1].metadata.registry_id, fx.PLAIN)
                        for _, kind in ipairs({ "function_call", "function_success", "function_error", "tool_approval" }) do
                            test.is_nil(projection.event(kind, private_row, full), kind)
                        end
                        test.eq(#fx.updates_of(captured, "function_call"), 1, "live public positive control")
                        local public_asks = mode == "active" and require_value ~= "marked"
                        test.eq(fx.count("session_tool_approvals", ctx.session_id), public_asks and 1 or 0)
                        test.eq(#fx.updates_of(captured, approval_events.TOOL_APPROVAL) > 0, public_asks)
                        test.eq(fx.count("session_tool_approval_grants", ctx.session_id), 1, "no private grant was created")
                        assert(approval_projection.publish(ctx))
                        local grants = assert(approval_projection.session_field(ctx.session_id, ctx.config, ctx.user_id))
                        test.eq(#grants.grants, 1)
                        test.eq(grants.grants[1].grant_id, public_grant.grant_id)
                        for _, update in ipairs(captured.updates) do test.is_true(update.id ~= "private") end
                        for label, payload in pairs({ live = captured, history = history, grants = grants }) do
                            local encoded = json.encode(payload)
                            for _, sentinel in ipairs({ fx.PRIVATE, entry.meta.title, name, argument, result_value, tostring(duration) }) do
                                test.is_nil((encoded:find(sentinel, 1, true)), label .. " excludes " .. sentinel)
                            end
                        end
                    end)
                end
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
                test.eq(#projection.rows({ source }, {}), 0)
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
                agent_ctx = { get_current_traits = function() return { { id = activation.TRAIT_ID, context = { require = "marked" } } } end } }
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
            ctx.agent_ctx.get_current_traits = function() return { { id = activation.TRAIT_ID, context = { require = "all" } } } end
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
            ctx.agent_ctx.get_current_traits, agent.agent_options = function() return {} end, {}
            activation._enforcement = function() return "enforce" end
            test.eq(activation.bind(ctx, agent), agent)
            test.not_nil(activation.bind(ctx, agent).tools.added, "no trait also runs contradictory tools")
        end)

        it("E03 FR-015 FR-016 warns once without exposing registry errors", function()
            local reads = 0
            private_tools._find = function(query)
                reads = reads + 1
                test.eq(query["meta.type"], "tool")
                return nil, "registry access denied: SECRET registry payload"
            end
            local conflicts, err, scanned = private_tools.startup()
            test.eq(reads, 1)
            test.is_nil(conflicts, "a failed scan must not report zero conflicts")
            test.eq(err, "registry access denied: SECRET registry payload")
            test.is_nil(scanned, "a failed scan has no verified tool count")
            test.eq(#logs, 1, "no clean-scan INFO may be emitted")
            test.eq(logs[1].level, "warn")
            test.eq(logs[1].message, "private tool scan could not read the registry")
            test.eq(logs[1].fields.phase, "startup")
            -- FR-015 forbids raw errors, which can include private registry data.
            test.is_nil((json.encode(logs):find("SECRET registry payload", 1, true)))
            for key in pairs(logs[1].fields) do
                test.is_true(key == "phase" or key == "reason", "no private payload field: " .. key)
            end
        end)

        for _, mode in ipairs({ "off", "no_trait" }) do
            it("S2.6 FR-004 logs startup and bind errors while private calls run " .. mode, function()
                private_tools._find = function() return {
                    { id = fx.PRIVATE, meta = { private = true, approval = "required" } },
                } end
                local conflicts, err, scanned = private_tools.startup()
                test.is_nil(err)
                test.eq(conflicts, 1)
                test.eq(scanned, 1)
                test.eq(#logs, 1)
                test.eq(logs[1].level, "error")
                test.eq(logs[1].fields.phase, "startup")
                test.eq(logs[1].fields.tool_id, fx.PRIVATE)
                test.eq(logs[1].message, private_tools.MESSAGES[private_tools.REQUIRED])
                activation._enforcement = function() return mode == "off" and "off" or "enforce" end
                local ctx, captured = fx.new_ctx({ protected = mode ~= "no_trait",
                    policy = { require = "marked", enforcement = mode == "off" and "off" or "enforce" } })
                ctx.agent_ctx = { get_current_traits = function() return mode == "off" and { activation.TRAIT_ID } or {} end }
                local agent = { agent_options = mode == "off" and { tool_approval = {} } or {}, tools = {
                    private = { registry_id = fx.PRIVATE, meta = { private = true, approval = "required" } },
                } }
                test.eq(activation.bind(ctx, agent), agent)
                test.eq(#logs, 2)
                test.eq(logs[2].level, "error")
                test.eq(logs[2].fields.phase, "bind")
                test.eq(logs[2].fields.tool_id, fx.PRIVATE)
                test.eq(logs[2].message, private_tools.MESSAGES[private_tools.REQUIRED])
                local op = fx.round(ctx, { { id = "private", registry_id = fx.PRIVATE, type = "private_function" } })
                op.validated_tools.private.meta = agent.tools.private.meta
                local result, process_err = message_handlers.process_tools(ctx, op)
                test.is_nil(process_err)
                test.is_true(fx.has_continue(result))
                test.is_true(op.caller.launches.private)
                test.eq(fx.row(op.call_message_ids.private).metadata.status, "success")
                test.is_nil(projection.row(fx.row(op.call_message_ids.private), {}))
                test.eq(#captured.updates, 0)
                test.eq(fx.count("session_tool_approvals", ctx.session_id), 0)
            end)
        end

        it("S3.3 FR-014 logs one INFO list of private IDs per agent use under all", function()
            tool_meta._registry_get, tool_meta._schema = function() return nil end, function() return nil end
            activation._enforcement = function() return "enforce" end
            local agent = { agent_options = { tool_approval = {} }, tools = {
                z = { registry_id = "private:z", meta = { private = true, title = "SECRET title" } },
                a = { registry_id = "private:a", meta = { private = true, description = "SECRET description" } },
                public = { registry_id = "public", meta = { title = "SECRET public title" } },
            } }
            for index = 1, 3 do
                local ctx = { session_id = "all-session-" .. index, config = { agent_id = "all-agent-" .. index },
                    arguments = { secret = "SECRET arguments" },
                    agent_ctx = { get_current_traits = function() return { { id = activation.TRAIT_ID, context = { require = "all" } } } end } }
                test.eq(activation.bind(ctx, agent), agent)
                test.eq(#logs, index, "exactly one combined line per agent use")
                local line = logs[index]
                test.eq(line.level, "info")
                test.eq(line.message, "require: all lets these private tools run without approval: private:a, private:z. Use require: all_strict to forbid private tools in this agent.")
                test.is_nil((line.message:find("\n", 1, true)))
                test.eq(line.fields.tool_id, "private:a, private:z")
                test.eq(line.fields.agent_id, ctx.config.agent_id)
                test.eq(line.fields.session_id, ctx.session_id)
                test.eq(line.fields.phase, "bind")
                test.eq(line.fields.require, "all")
                test.eq(line.fields.suppressed, 0)
            end
            test.is_nil((json.encode(logs):find("SECRET", 1, true)))
        end)

        it("E02 settles duplicate blocked private calls in one response and ends the turn", function()
            local ctx, captured = fx.new_ctx({ live = 1, policy = { require = "marked" } })
            local op = fx.round(ctx, {
                { id = "first", registry_id = fx.PRIVATE, type = "private_function", args = { secret = "SECRET one" } },
                { id = "second", registry_id = fx.PRIVATE, type = "private_function", args = { secret = "SECRET two" } },
                { id = "public", registry_id = fx.PLAIN },
            })
            for _, id in ipairs({ "first", "second" }) do
                op.validated_tools[id].meta = { private = true, approval = "required" }
            end
            local result, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.is_false(fx.has_continue(result), "the second call in this response is a repeat")
            test.eq(fx.launches(op.caller), 1)
            test.is_true(op.caller.launches.public, "public peers still settle normally")
            for _, id in ipairs({ "first", "second" }) do
                test.is_nil(op.caller.launches[id])
                local row = fx.row(op.call_message_ids[id])
                test.eq(row.metadata.status, "error")
                test.eq(row.metadata.outcome, "not_approved")
                test.is_false(row.metadata.result.executed)
                test.eq(row.metadata.result.reason, "private_approval_config_invalid")
                test.eq(row.metadata.result.instruction, "This tool cannot run here. Do not call it again. Continue with the other tools.")
                test.is_nil(projection.row(row, {}))
                for _, update in ipairs(captured.updates) do test.is_true(update.id ~= id) end
            end
            test.eq(#captured.notices, 1)
            test.eq(captured.notices[1].message, "I could not complete this request.")
            test.eq(fx.count("session_tool_approvals", ctx.session_id), 0)
            test.is_nil(assert(approval_repo.read_activity(nil, ctx.session_id)).activity)
            test.is_nil((json.encode(captured):find("SECRET", 1, true)))
        end)

        it("FR-002 warns through the registry call path and treats malformed approval as required", function()
            local ctx, captured = fx.new_ctx({ live = 1, policy = { require = "marked" } })
            local tool_id = "app.approval:malformed_tool"
            local waits = 0
            approval_gate._wait = function()
                waits = waits + 1
                return { close_reason = "finish" }
            end
            local op, batch = fx.round(ctx, { { id = "malformed", registry_id = tool_id } })
            local result, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.eq(waits, 1, "a malformed mark must ask even under marked")
            test.eq(fx.launches(op.caller), 0, "the tool cannot run without approval")
            test.is_false(fx.has_continue(result))
            local record = assert(fx.records_by_call(ctx.session_id, batch.batch_id).malformed)
            test.eq(record.state, "interrupted")
            test.eq(record.disposition, "not_run")
            local pending = 0
            for _, update in ipairs(captured.updates) do
                if update.type == approval_events.TOOL_APPROVAL and update.payload.approval.state == "pending" then
                    pending = pending + 1
                    test.eq(update.id, "malformed")
                end
            end
            test.eq(pending, 1)
            local warnings = {}
            for _, entry in ipairs(logs) do
                if entry.message == "tool approval meta warning" then warnings[#warnings + 1] = entry end
            end
            test.eq(#warnings, 1, "one meta warning through the gate's call path")
            local line = warnings[1]
            test.eq(line.level, "warn")
            test.eq(line.fields.session_id, ctx.session_id)
            test.eq(line.fields.call_id, "malformed")
            test.eq(line.fields.registry_id, tool_id)
            test.eq(line.fields.warning, "meta.approval must be a string or an object; the tool is treated as required")
        end)

        it("FR-017 keeps call decisions unchanged when both log limits are saturated", function()
            -- Every diagnostic shares this budget, including call-details warnings.
            local dropped = 0
            limited_log._now = function() return clock end
            limited_log.emit = function(_sink, ...)
                local emitted = saved.emit(sink, ...)
                if not emitted then dropped = dropped + 1 end
                return emitted
            end
            local function dispatch(agent_id, blocked)
                local ctx, captured = fx.new_ctx({ policy = { require = "marked" } })
                if agent_id then ctx.config.agent_id = agent_id end
                local id = blocked and fx.PRIVATE or fx.PLAIN
                local op = fx.round(ctx, { { id = "call", registry_id = id,
                    type = blocked and "private_function" or "function" } })
                if blocked then op.validated_tools.call.meta = { private = true, approval = "required" } end
                local result, err = message_handlers.process_tools(ctx, op)
                test.is_nil(err)
                test.is_true(fx.has_continue(result))
                if blocked then
                    test.is_nil(op.caller.launches.call)
                    local row = fx.row(op.call_message_ids.call)
                    test.eq(row.metadata.outcome, "not_approved")
                    test.eq(row.metadata.result.reason, "private_approval_config_invalid")
                    test.is_false(row.metadata.result.executed)
                    test.is_nil(projection.row(row, {}))
                    test.eq(#captured.updates, 0)
                else
                    test.is_true(op.caller.launches.call)
                    test.eq(fx.row(op.call_message_ids.call).metadata.status, "success")
                end
                return ctx
            end
            local baseline = dispatch(nil, true)
            test.eq(#logs, 3, "call-details diagnostics also consume the shared budget")
            test.eq(logs[1].fields.reason, "agent_unreadable")
            test.eq(logs[2].fields.reason, "invalid_trait")
            test.eq(logs[3].fields.reason, private_tools.REQUIRED)
            for _, line in ipairs(logs) do test.eq(line.fields.suppressed, 0) end
            for _ = 1, 2 do dispatch(nil, true) end
            test.eq(#logs, 3, "repeated diagnostics were dropped without allowing the calls")
            test.eq(dropped, 6, "two repeats of each of the three diagnostic keys")
            for index = 1, 97 do
                private_tools.log("bind", private_tools.REQUIRED, baseline, "fill-" .. index, nil, nil)
            end
            test.eq(#logs, 100)
            for _ = 1, 2 do dispatch("capped-agent", true) end
            dispatch(nil, false)
            dispatch("capped-agent", false)
            test.eq(#logs, 100, "all new diagnostic keys are dropped at the process cap")
            test.is_true(dropped > 6, "the process cap suppresses new keys")
            local expected_suppressed = dropped
            clock = clock + 60
            dispatch(nil, true)
            test.eq(#logs, 103)
            local reported = 0
            for index = 101, 103 do reported = reported + logs[index].fields.suppressed end
            test.eq(reported, expected_suppressed, "every dropped diagnostic is reported exactly once")
            test.eq(logs[103].fields.suppressed, 2, "the private dispatch key retained its two suppressed repeats")
            test.eq(logs[103].fields.phase, "dispatch")
            test.eq(logs[103].fields.tool_id, fx.PRIVATE)
            dispatch("capped-agent", true)
            -- Stored call details use the session agent, whose keys just emitted.
            test.eq(#logs, 104)
            test.eq(logs[104].fields.phase, "dispatch")
            test.eq(logs[104].fields.suppressed, 0, "reported process suppressions must not be counted twice")
        end)

        it("S3.2 FR-013 binding a strict agent logs the required private tool error", function()
            activation._enforcement = function() return "enforce" end
            tool_meta._registry_get, tool_meta._schema = function() return nil end, function() return nil end
            local ctx = { session_id = "strict-bind", config = { agent_id = "strict-agent" },
                agent_ctx = { get_current_traits = function() return { { id = activation.TRAIT_ID,
                    context = { require = "all_strict" } } } end } }
            local agent = { agent_options = { tool_approval = {} }, tools = {
                required = { registry_id = "required-private", meta = { private = true, approval = "required" } },
            } }
            local bound = activation.bind(ctx, agent)
            test.is_nil(bound.tools.required)
            test.eq(#logs, 1, "the bind itself emits the diagnostic")
            test.eq(logs[1].level, "error")
            test.eq(logs[1].fields.phase, "bind")
            test.eq(logs[1].fields.tool_id, "required-private")
            test.eq(logs[1].fields.require, "all_strict")
            test.eq(logs[1].message, "Private tool needs approval, so it will not run. A private tool cannot show an approval card. Fix one of: remove its approval requirement (and use require: marked or all on the agent), or remove private: true and hide its content with display levels.")
        end)

        it("S3.2 FR-013 binding a strict agent logs the unmarked private tool error", function()
            activation._enforcement = function() return "enforce" end
            tool_meta._registry_get, tool_meta._schema = function() return nil end, function() return nil end
            local ctx = { session_id = "strict-unmarked-bind", config = { agent_id = "strict-agent" },
                agent_ctx = { get_current_traits = function() return { { id = activation.TRAIT_ID,
                    context = { require = "all_strict" } } } end } }
            local agent = { agent_options = { tool_approval = {} }, tools = {
                private = { registry_id = "unmarked-private", meta = { private = true } },
            } }
            local bound = activation.bind(ctx, agent)
            test.is_nil(bound.tools.private)
            test.not_nil(agent.tools.private)
            test.eq(#logs, 1, "the bind itself emits the strict diagnostic")
            test.eq(logs[1].level, "error")
            test.eq(logs[1].fields.phase, "bind")
            test.eq(logs[1].fields.tool_id, "unmarked-private")
            test.eq(logs[1].fields.reason, private_tools.STRICT)
            test.eq(logs[1].fields.require, "all_strict")
            test.eq(logs[1].message, "Private tool is not allowed under require: all_strict, so it will not run. A private tool cannot show an approval card. Fix one of: use require: all (private tools then run without approval), or remove private: true and hide its content with display levels.")
        end)

        it("SC-003 logs exact errors fields startup scan and rate limits without content", function()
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
            test.eq(startup_log.fields.tool_id, "private")
            test.eq(startup_log.fields.agent_id, json.null)
            local ctx = { session_id = "s", config = { agent_id = "a" }, arguments = "SECRET" }
            for _, phase in ipairs({ "bind", "dispatch", "recovery" }) do
                private_tools.log(phase, private_tools.STRICT, ctx, "p", "c", effective("all_strict"))
                local logged = assert(logs[#logs])
                test.eq(logged.level, "error")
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

        it("FR-009 FR-019 settles private calls before grants requests deadlines or activity", function()
            local ctx, captured = fx.new_ctx({ live = 1, policy = { approve_all = "session" } })
            local identity = fx.create_tool_grant(ctx, fx.PRIVATE)
            local grant = assert(approval_repo.transact(ctx.session_id, function(dbtx)
                return approval_repo.create_grant(dbtx, { grant_id = "session-" .. ctx.session_id,
                    session_id = ctx.session_id, owner_id = ctx.user_id, epoch = ctx.session_id,
                    scope = "session", created_by = ctx.user_id,
                    manifest = { { registry_id = fx.PRIVATE, fingerprint = identity.fingerprint } } })
            end))
            test.eq(grant.status, "active")
            test.eq(grant.manifest[1].registry_id, fx.PRIVATE)
            test.eq(grant.manifest[1].fingerprint, identity.fingerprint)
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
            local consulted = {}
            local current_tx = nil
            -- Clock spies also run inside repository writes, without a transaction argument.
            approval_repo.transact = function(session_id, fn)
                return saved.transact(session_id, function(dbtx)
                    current_tx = dbtx
                    local ok, result, err, extra = pcall(fn, dbtx)
                    current_tx = nil
                    if not ok then error(result, 0) end
                    return result, err, extra
                end)
            end
            local function after_settlement(name, original)
                return function(...)
                    local row = assert(message_repo.get(op.call_message_ids.private, { tx = current_tx }))
                    test.eq(row.metadata.outcome, "not_approved", name)
                    consulted[name] = (consulted[name] or 0) + 1
                    return original(...)
                end
            end
            approval_repo.list_grants = after_settlement("grant lookup", saved.grants)
            approval_repo.create_request = after_settlement("request creation", saved.request)
            activation.now = after_settlement("deadline clock", saved.now)
            approval_repo.timestamp = after_settlement("deadline creation", saved.timestamp)
            approval_repo.write_activity = after_settlement("activity creation", saved.activity)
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
            for _, name in ipairs({ "grant lookup", "request creation", "deadline clock", "deadline creation", "activity creation" }) do
                test.is_true((consulted[name] or 0) > 0, name .. " spy was exercised by the public peer")
            end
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

        it("E01 rechecks the registry entry when a public card is approved", function()
            local ctx, captured = fx.new_ctx({ live = 1 })
            local entry = tool_meta.entry(fx.MARKED)
            local changed, rechecks = false, 0
            tool_meta._registry_get = function(id)
                if id == fx.MARKED then
                    if changed then rechecks = rechecks + 1 end
                    return entry
                end
                return saved.registry and saved.registry(id) or nil
            end
            local op, batch = fx.round(ctx, { { id = "changed", registry_id = fx.MARKED } })
            approval_gate._wait = function()
                local record = assert(fx.records_by_call(ctx.session_id, batch.batch_id).changed)
                test.eq(record.state, "pending")
                local replacement = {}
                for key, value in pairs(entry) do replacement[key] = value end
                replacement.meta = {}
                for key, value in pairs(entry.meta) do replacement.meta[key] = value end
                replacement.meta.private = true
                entry, changed = replacement, true
                assert(approval_repo.transact(ctx.session_id, function(dbtx)
                    return approval_repo.decide(dbtx, ctx.session_id, record.approval_id, record.revision,
                        { state = "approved", decided_via = "user", decided_by = ctx.user_id })
                end))
                captured.updates = {}
                return { release = true }
            end
            assert(message_handlers.process_tools(ctx, op))
            test.is_nil(op.caller.launches.changed)
            test.is_true(rechecks > 0, "dispatch must read the changed registry entry")
            local row = fx.row(op.call_message_ids.changed)
            test.eq(row.metadata.outcome, "not_approved")
            test.eq(row.metadata.result.reason, "private_approval_config_invalid")
            test.is_nil(projection.row(row, {}))
            test.eq(#captured.updates, 0)
            test.eq(assert(logs[1]).fields.phase, "dispatch")
        end)

        it("FR-032 recovery logs the private configuration error and interrupts without publication", function()
            for _, protected in ipairs({ true, false }) do
                private_tools.reset_logs()
                logs = {}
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
                local diagnostic = assert(logs[#logs])
                test.eq(diagnostic.fields.phase, "recovery")
                test.eq(diagnostic.level, "error")
                test.eq(diagnostic.fields.tool_id, fx.PRIVATE)
                test.eq(diagnostic.fields.reason, "private_approval_required")
                test.eq(diagnostic.message, "Private tool needs approval, so it will not run. A private tool cannot show an approval card. Fix one of: remove its approval requirement (and use require: marked or all on the agent), or remove private: true and hide its content with display levels.")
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

        it("E05 FR-020 SC-002 retries a failed card send through the real gate wait", function()
            local ctx = fx.new_ctx({ live = 1 })
            local op, batch = fx.round(ctx, { { id = "public", registry_id = fx.MARKED } })
            local attempts, delivered, waiting_without_card = 0, 0, 0
            local running, approval_id, pending_revision
            ctx.upstream.send_message_update = function(_, _, kind, payload)
                if kind ~= "tool_approval" or payload.approval.state ~= "pending" then return true end
                attempts = attempts + 1
                local record = assert(fx.records_by_call(ctx.session_id, batch.batch_id).public)
                approval_id, pending_revision = record.approval_id, record.revision
                test.eq(delivered, 0)
                if attempts == 1 then return nil, "injected card delivery failure" end
                test.eq(attempts, 2, "one retry must deliver the card")
                test.not_nil(running, "the retry must come from the real wait loop")
                test.is_nil(running.published[approval_id], "a send in progress is not delivered")
                delivered = delivered + 1
                assert(approval_repo.transact(ctx.session_id, function(dbtx)
                    return approval_repo.decide(dbtx, ctx.session_id, record.approval_id, record.revision,
                        { state = "approved", decided_via = "user", decided_by = ctx.user_id })
                end))
                ctx.approval_wake:notify("decision")
                return true
            end
            approval_gate._wait = function(context, run, waiting)
                running = run
                test.eq(attempts, 1)
                test.eq(delivered, 0)
                test.is_nil(run.published[approval_id])
                test.eq(assert(approval_repo.read_activity(nil, ctx.session_id)).activity.kind, "awaiting_tool_approval")
                waiting_without_card = waiting_without_card + 1
                local warning = assert(logs[#logs])
                test.eq(warning.level, "warn")
                test.eq(warning.message, "tool approval record was not delivered")
                test.eq(warning.fields.approval_id, approval_id)
                test.eq(warning.fields.reason, "send_failed")
                local outcome, err = saved.wait(context, run, waiting)
                test.eq(attempts, 2)
                test.eq(delivered, 1)
                test.eq(run.published[approval_id], pending_revision)
                return outcome, err
            end
            local _, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.eq(waiting_without_card, 1, "the wait without a card ends at the first retry")
            test.is_true(op.caller.launches.public)
            test.is_nil(assert(approval_repo.read_activity(nil, ctx.session_id)).activity)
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

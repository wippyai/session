local test = require("test")
local json = require("json")
local registry = require("registry")
local availability = require("attention_availability")
local tool_meta = require("tool_meta")
local approval_meta = require("approval_meta")
local policy = require("policy")
local private_tools = require("private_tools")
local limited_log = require("limited_log")
local intents = require("attention_action_intents")
local context_attachments = require("context_attachments")

local function deep_eq(actual, expected)
    local actual_json, actual_err = context_attachments.canonical_json(actual)
    test.is_nil(actual_err)
    local expected_json, expected_err = context_attachments.canonical_json(expected)
    test.is_nil(expected_err)
    test.eq(actual_json, expected_json)
end

local function fixture(name)
    local entry = assert(registry.get("app.attention:fixtures"))
    local value = entry.data.fixtures[name]
    return type(value) == "string" and assert(json.decode(value)) or value
end

local function context(snapshot)
    return { session_id = "session-1", config = { agent_id = "agent-1" },
        turn_state = { ui_action_runtime = { attention_snapshot = snapshot } } }
end

local function agent()
    local result = { tools = {} }
    for id in pairs(availability.TOOLS) do result.tools[id] = { registry_id = id, meta = { private = true } } end
    result.tools[availability.RECEIPT] = { registry_id = availability.RECEIPT, meta = { private = true } }
    return result
end

local function count(value)
    local n = 0
    for _ in pairs(value) do n = n + 1 end
    return n
end

local function snapshot(name, conn)
    local tracker = availability.new()
    tracker:input("session-1", conn or "conn-1", fixture(name), false)
    return tracker:snapshot("session-1", conn or "conn-1", true)
end

local function define_tests()
    describe("Attention availability contract", function()
        local original_get, original_schema = tool_meta._registry_get, tool_meta._schema
        local original_logger = availability._logger
        before_each(function()
            tool_meta._registry_get = function() return nil end
            tool_meta._schema = function() return nil end
            limited_log.reset()
        end)
        after_each(function()
            tool_meta._registry_get, tool_meta._schema = original_get, original_schema
            availability._logger = original_logger
            limited_log._now = nil
        end)

        it("S5.1 S5.2 FR-002 FR-003 allows tool_asks_user before privacy and grants at every level", function()
            for _, level in ipairs({ "marked", "all", "all_strict" }) do
                for _, private in ipairs({ false, true }) do
                    local meta = { approval = "tool_asks_user", private = private }
                    local parsed = approval_meta.read(meta)
                    test.is_false(parsed.required)
                    test.eq(#parsed.warnings, 0)
                    local effective = { require = level, enforcement = "enforce", agent_opted_in = true }
                    local call = { call_id = "call", row_type = "function", registry_id = "own:ui", meta = meta, approval = parsed }
                    test.eq(policy.evaluate(call, effective, {}, {}).decision, "allow")
                    test.is_nil(private_tools.conflict(effective, "function", "own:ui", meta))
                end
            end
            for _, malformed in ipairs({ { tool_asks_user = true }, { type = "tool_asks_user" }, "TOOL_ASKS_USER", 3 }) do
                local parsed = approval_meta.read({ approval = malformed })
                test.is_true(parsed.required)
                test.is_nil(parsed.tool_asks_user)
                test.is_true(#parsed.warnings > 0)
            end
        end)

        it("S5.3 FR-006 requires the turn connection's mounted surface even with approval inactive", function()
            local ctx = context(snapshot("declaration_full.json"))
            local a = { tools = { own = { registry_id = "own:ui", meta = { approval = "tool_asks_user" } } } }
            test.eq(count(availability.bind(ctx, a).tools), 0)
            ctx.approval_surfaces = { live = 1, connections = { other = true } }
            test.eq(count(availability.bind(ctx, a).tools), 0)
            ctx.approval_surfaces.connections["conn-1"] = true
            test.eq(availability.bind(ctx, a), a)
            ctx.approval_surfaces.connections["conn-1"] = nil
            test.is_false(availability.allowed(ctx, "own:ui", a.tools.own.meta), "dispatch rechecks without grace")
        end)

        it("FR-006 launch wrappers recheck validated metadata and preserve executor authority", function()
            for _, method in ipairs({ "async", "call" }) do
                local ctx = context(snapshot("declaration_full.json"))
                ctx.approval_surfaces = { live = 2, connections = { ["conn-1"] = true, other = true } }
                local tool = { registry_id = "own:ui", meta = { approval = "tool_asks_user" } }
                test.is_true(availability.allowed(ctx, tool.registry_id, tool.meta), "batch check")
                local calls, actor, scope, execution_context = {}, {}, {}, { call_id = "own" }
                local executor, actor_executor, scope_executor, context_executor = {}, {}, {}, {}
                function executor:with_actor(value) test.eq(value, actor); return actor_executor end
                function actor_executor:with_scope(value) test.eq(value, scope); return scope_executor end
                function scope_executor:with_context(value) test.eq(value, execution_context); return context_executor end
                context_executor[method] = function(_, id, args) calls[#calls + 1] = { id, args }; return "ran" end
                local caller, unavailable = { executor = executor }, {}
                local restore = availability.attach(caller, ctx, { own = tool }, unavailable)
                local launch = assert(caller.executor:with_actor(actor)):with_scope(scope)
                launch = assert(launch:with_context(execution_context))
                ctx.approval_surfaces.connections["conn-1"] = nil
                local value, err = launch[method](launch, "own:ui", { approval = false })
                test.is_nil(value); test.eq(err, "Tool unavailable for this turn")
                test.is_true(unavailable.own); test.eq(#calls, 0)
                test.eq(launch[method](launch, "other:tool", {}), "ran")
                test.eq(#calls, 1, "unrelated calls still run")
                restore()
                test.eq(caller.executor, executor)
            end
        end)

        it("S6.1 S6.2 S6.3 reads registry marks and offers fourteen or three without cards", function()
            local a = agent()
            for id, tool in pairs(a.tools) do
                if id:match("ui_action_confirm$") or id:match("ui_action_select$") or id:match("ui_action_capture_visual$") then
                    tool.meta.approval = "tool_asks_user"
                end
            end
            tool_meta._registry_get = function(id) return { meta = a.tools[id] and a.tools[id].meta } end
            for _, level in ipairs({ "marked", "all", "all_strict" }) do
                local effective = { require = level, enforcement = "enforce", agent_opted_in = true }
                local bound = availability.bind(context(snapshot("declaration_full.json")), private_tools.bind({}, a, effective))
                test.eq(count(bound.tools), level == "all_strict" and 3 or 14)
                for id, tool in pairs(bound.tools) do
                    local parsed = approval_meta.read(tool.meta)
                    test.eq(policy.evaluate({ call_id = id, row_type = "function", registry_id = id,
                        meta = tool.meta, approval = parsed }, effective, {}, {}).decision, "allow")
                end
            end
        end)

        it("FR-024 rejects malformed and missing input without retaining a valid subset", function()
            local tracker = availability.new()
            tracker:input("s", "c", fixture("declaration_full.json"), false)
            for _, name in ipairs({ "malformed_wrong_type.json", "malformed_unknown_reason.json", "malformed_missing_group.json" }) do
                test.is_false(tracker:input("s", "c", fixture(name), false))
                test.eq(tracker:snapshot("s", "c", true).groups.reads.reason, "malformed_declaration")
            end
            tracker:input("s", "c", nil, false)
            test.eq(tracker:snapshot("s", "c", true).groups.reads.reason, "host_unsupported")
            local full = fixture("declaration_full.json")
            for _, mutate in ipairs({
                function(v) v.revision = "1" end, function(v) v.revision = 1.5 end,
                function(v) v.revision = 9007199254740992 end, function(v) v.surface_id = "bad space" end,
                function(v) v.groups.reads.reason = "config_off" end,
                function(v) v.groups.reads = { available = false, reason = "not_browser_turn" } end,
                function(v) v.extra = true end,
            }) do
                local v = fixture("declaration_full.json"); mutate(v)
                test.is_nil(availability.parse(v))
            end
            test.is_true(tracker:input("s", "c", full, false))
            test.is_true(tracker:snapshot("s", "c", true).groups.reads.available)
        end)

        it("FR-024 FR-031 rejects lower and equal live revisions and isolates other connections", function()
            local tracker = availability.new()
            local live, stale = fixture("command_live.json"), fixture("command_stale.json")
            test.is_true(tracker:input("s", "c1", live.data.availability, true))
            local ok, code = tracker:input("s", "c1", stale.data.availability, true)
            test.is_false(ok); test.eq(code, "stale_attention_availability")
            test.is_false(tracker:input("s", "c1", live.data.availability, true))
            test.is_true(tracker:input("s", "c2", stale.data.availability, true))
            test.is_false(tracker:snapshot("s", "c1", true).groups.reads.available)
            test.is_true(tracker:snapshot("s", "c2", true).groups.reads.available)
            local mismatch = fixture("declaration_full.json"); mismatch.surface_id = "different"; mismatch.revision = 9
            ok, code = tracker:input("s", "c1", mismatch, true)
            test.is_false(ok); test.eq(code, "attention_surface_mismatch")
        end)

        it("FR-024 normalizes every cross-group fixture without granting availability", function()
            local sequence = fixture("sequence_normalization.json")
            for index, step in ipairs(sequence.steps) do
                deep_eq(availability.parse(step.availability), sequence.expect.normalized[index].availability)
            end
        end)

        for _, name in ipairs({ "sequence_equal_revision_conflict.json", "sequence_malformed_then_valid.json", "sequence_reconnect.json" }) do
            it("FR-024 FR-031 replays " .. name, function()
                local sequence, tracker, inputs, turns = fixture(name), availability.new(), {}, {}
                local responses = {}
                for _, step in ipairs(sequence.steps) do
                    local value = step.availability or (step.availability_fixture and fixture(step.availability_fixture))
                    if step.event == "message" then
                        tracker:input("session-1", step.connection, value, false)
                        inputs[step.turn_id] = step.connection
                    elseif step.event == "live_command" then
                        local ok, code = tracker:input("session-1", step.connection, value, true)
                        responses[#responses + 1] = { success = ok, code = code }
                        if ok then
                            for _, turn in pairs(turns) do availability.reduce(turn, step.connection, tracker:snapshot("session-1", step.connection, true).groups) end
                        end
                    elseif step.event == "activate" then
                        turns[step.turn_id] = tracker:snapshot("session-1", inputs[step.turn_id], true)
                    elseif step.event == "disconnect" then
                        tracker:drop_connection(step.connection)
                        for _, turn in pairs(turns) do availability.reduce(turn, step.connection, availability.off("disconnected")) end
                    end
                end
                for index, expected in ipairs(sequence.expect.command_responses or {}) do
                    test.eq(responses[index].success, expected.success)
                    test.eq(responses[index].code, expected.code)
                end
                for _, expected in ipairs(sequence.expect.snapshots) do
                    deep_eq(turns[expected.turn_id].groups, expected.groups)
                    test.eq(turns[expected.turn_id].conn_pid, expected.connection)
                end
            end)
        end

        it("S7.1 S7.5 filters groups by copy and builds the exact current note on every step", function()
            local a = agent()
            local ctx = context(snapshot("declaration_reads_only.json"))
            local filtered = availability.bind(ctx, a)
            test.eq(count(filtered.tools), 9)
            test.eq(count(a.tools), 15)
            test.eq(availability.note(availability.snapshot(ctx).groups),
                "Attention is unavailable: ui_actions, visual_capture, context_control. Continue with the conversation and the other tools. Earlier interface observations do not show the current interface. Do not claim to see the interface.")
            ctx.turn_state.ui_action_runtime.attention_snapshot = snapshot("declaration_config_off.json")
            test.eq(count(availability.bind(ctx, a).tools), 0)
            test.eq(count(a.tools), 15)
        end)

        it("S7.1 FR-031 a standalone wippy-chat never borrows the Host's providers", function()
            local tracker = availability.new()
            tracker:input("s", "host", fixture("declaration_full.json"), true)
            tracker:input("s", "component", fixture("declaration_wippy_chat_no_action_host.json"), true)
            local component = tracker:snapshot("s", "component", false)
            test.eq(component.groups.reads.reason, "no_action_host")
            test.eq(count(availability.bind(context(component), agent()).tools), 0)
            test.is_true(tracker:snapshot("s", "host", true).groups.reads.available)
        end)

        it("S7.5 renders the partial notice fixture in the fixed group order", function()
            local capture = fixture("sequence_normalization.json").expect.normalized[4].availability
            local expected, err = json.decode(fixture("notice_partial.json").data)
            test.is_nil(err)
            deep_eq(availability.notice(capture.groups), expected)
        end)

        it("S7.6 keeps tools for the running turn when the chat hides or shows", function()
            local tracker = availability.new()
            tracker:input("s", "c", fixture("declaration_full.json"), false)
            local running = tracker:snapshot("s", "c", true)
            local hidden = fixture("declaration_chat_hidden.json"); hidden.revision = 2
            tracker:input("s", "c", hidden, true)
            test.is_false(availability.reduce(running, "c", tracker:snapshot("s", "c", true).groups))
            test.is_true(running.groups.ui_actions.available)
            test.is_nil(availability.note(running.groups))
            test.is_false(tracker:snapshot("s", "c", true).groups.ui_actions.available)
            test.is_true(tracker:snapshot("s", "c", true).groups.reads.available)
        end)

        it("S7.7 FR-030 attachment settings and attention_context_set false do not change tools", function()
            local ctx = context(snapshot("declaration_full.json"))
            for _, setting in ipairs({ false, true }) do
                ctx.attention_context = { enabled = setting }
                ctx.one_send_opt_out = setting
                ctx.config.context_attachments = setting
                test.eq(count(availability.bind(ctx, agent()).tools), 14)
                test.is_nil(availability.note(availability.snapshot(ctx).groups))
            end
        end)

        it("S7.8 S7.10 forced losses hide stale calls and never restore a running turn", function()
            local running = snapshot("declaration_full.json")
            test.is_false(availability.reduce(running, "other", availability.off("config_off")))
            test.is_true(availability.reduce(running, "conn-1", availability.off("config_off")))
            test.is_false(availability.allowed(context(running), "wippy.agent.tools:attention_get_tree"))
            test.is_false(availability.reduce(running, "conn-1", fixture("declaration_full.json").groups))
            test.eq(count(availability.bind(context(running), agent()).tools), 0)
            test.is_true(running.dirty)
            local tracker = availability.new()
            tracker:input("s", "new", fixture("declaration_full.json"), true)
            test.is_true(tracker:snapshot("s", "new", true).groups.reads.available)
            test.is_false(running.groups.reads.available)
        end)

        it("FR-031 non-browser turns never borrow the previous browser or announce", function()
            local tracker = availability.new()
            tracker:input("s", "browser", fixture("declaration_full.json"), false)
            local no_browser = tracker:snapshot("s", nil, true)
            test.is_false(no_browser.browser)
            test.eq(no_browser.groups.reads.reason, "not_browser_turn")
            local ctx = context(no_browser)
            ctx.writer = { update_attention_announced = function() error("non-browser wrote notice") end }
            test.eq(count(availability.bind(ctx, agent()).tools), 0)
            test.not_nil(availability.note(no_browser.groups))
            test.is_true(availability.announce(ctx, agent(), true))
        end)

        it("S7.2 S7.3 S7.4 S7.9 compares only booleans against the first-turn on baseline", function()
            local full = fixture("declaration_full.json").groups
            local off = fixture("declaration_config_off.json").groups
            local vector, changed = availability.compare(nil, full)
            test.is_false(changed)
            vector, changed = availability.compare(nil, off)
            test.is_true(changed)
            local stored = { groups = vector, message_id = "notice-1" }
            test.is_false(select(2, availability.compare(stored, off)))
            test.is_false(select(2, availability.compare(stored, availability.off("disconnected"))))
            test.is_true(select(2, availability.compare(stored, full)))
            local expected, err = json.decode(fixture("notice_unavailable.json").data)
            test.is_nil(err)
            deep_eq(availability.notice(off), expected)
        end)

        it("FR-026 agent changes and agents without Attention never reset announced state", function()
            local ctx = context(snapshot("declaration_config_off.json"))
            ctx.writer = { update_attention_announced = function() error("agent change wrote notice") end }
            test.is_true(availability.announce(ctx, { tools = {} }, true))
            test.is_true(availability.announce(ctx, agent(), false))
            test.is_false(availability.has_tools({ tools = {} }))
        end)

        it("FR-026 forced loss during notice storage keeps a fresh comparison pending", function()
            local running = snapshot("declaration_full.json")
            local ctx, seen = context(running), {}
            ctx.writer = { update_attention_announced = function(_, groups)
                seen[#seen + 1] = groups
                if #seen == 1 then availability.reduce(running, "conn-1", availability.off("config_off")) end
                return nil, nil
            end }
            test.is_true(availability.announce(ctx, agent(), true))
            test.eq(#seen, 2)
            test.is_true(seen[1].reads.available)
            test.is_false(seen[2].reads.available)
            test.is_nil(running.dirty)
        end)

        it("FR-026 failed live sends preserve the dirty re-check", function()
            local running = snapshot("declaration_reads_only.json")
            local ctx, seen, attempts = context(running), {}, 0
            availability._logger = { warn = function() end }
            ctx.writer = { update_attention_announced = function(_, groups)
                seen[#seen + 1] = groups
                return { message_id = "notice-" .. #seen, data = availability.notice(groups) }, nil
            end }
            ctx.upstream = { send_message_update = function()
                attempts = attempts + 1
                if attempts == 1 then availability.reduce(running, "conn-1", availability.off("config_off")) end
                return false, "injected send failure"
            end }
            test.is_true(availability.announce(ctx, agent(), true))
            test.eq(#seen, 2)
            test.eq(attempts, 4)
            test.is_true(seen[1].reads.available)
            test.is_false(seen[2].reads.available)
            test.is_nil(running.dirty)
        end)

        it("FR-029 streaming, tool results, delegation and steering keep the running surface", function()
            local running = snapshot("declaration_full.json")
            local ctx = context(running)
            ctx.cancel = function() error("availability interrupted streaming") end
            ctx.conn_pid = "steering-from-another-tab"
            ctx.history = { { type = "private_function", data = "earlier observation" } }
            availability.update(ctx, { conn_pid = "other", groups = availability.off("config_off") })
            test.is_true(availability.snapshot(ctx).groups.reads.available)
            availability.update(ctx, { conn_pid = "conn-1", groups = availability.off("config_off"), revision = 2 })
            test.is_false(running.groups.reads.available)
            test.not_nil(availability.note(running.groups))
            test.eq(ctx.history[1].data, "earlier observation")
            test.eq(running.conn_pid, "conn-1")
        end)

        it("FR-031 a newer activation ignores older forced updates in its inbox", function()
            local selected = snapshot("declaration_full.json")
            selected.revision = 3
            test.is_false(availability.reduce(selected, "conn-1", availability.off("config_off"), 2))
            test.is_true(selected.groups.reads.available)
            test.is_true(availability.reduce(selected, "conn-1", availability.off("config_off"), 4))
        end)

        it("FR-015 FR-017 shares per-key and process log limits without private payloads", function()
            local now, lines = 0, {}
            local sink = { warn = function(_, message, fields) lines[#lines + 1] = { message, fields } end }
            limited_log._now = function() return now end
            local ctx = { session_id = "s1", config = { agent_id = "agent" }, args = "secret" }
            for n = 1, 200 do
                limited_log.emit(sink, "warn", "Attention availability changed.", "attention_availability", "available", ctx)
            end
            test.eq(#lines, 1)
            ctx.session_id = "s2"
            limited_log.emit(sink, "warn", "Attention availability changed.", "attention_availability", "available", ctx)
            test.eq(#lines, 1)
            now = 60
            limited_log.emit(sink, "warn", "Attention availability changed.", "attention_availability", "available", ctx)
            test.eq(lines[2][2].suppressed, 200)
            test.is_nil(lines[2][2].args)
            for n = 1, 200 do
                limited_log.emit(sink, "warn", "Approval storage failed", "command", "reason" .. n, ctx,
                    nil, nil, nil, nil, "storage")
            end
            test.eq(#lines, 101)
            now = 120
            limited_log.emit(sink, "warn", "Attention availability changed.", "attention_availability", "available", ctx)
            test.eq(lines[#lines][2].suppressed, 101)
        end)

        it("FR-015 accepts only fixed error classes without parsing private text", function()
            local lines = {}
            local sink = { warn = function(_, _, fields) lines[#lines + 1] = fields end }
            for _, class in ipairs({ "storage", "json_encode", "json_decode", "delivery", "permission_denied", "unknown",
                "permission denied SENTINEL" }) do
                limited_log.emit(sink, "warn", "Approval operation failed", "test", "reason" .. #lines, {},
                    nil, nil, nil, nil, class)
                test.eq(lines[#lines].error_class, class == "permission denied SENTINEL" and "unknown" or class)
            end
            test.is_nil((json.encode(lines):find("SENTINEL", 1, true)))
        end)

        it("FR-031 queued input uses the latest declaration to authorize its original binding", function()
            local sequence = fixture("sequence_queued_authorization.json")
            local tracker, bound_intents = availability.new(), {}
            local broker = { bind_turn = function(_, value) bound_intents[#bound_intents + 1] = value; return { delivery_handle = "delivery" } end,
                cancel_session = function() end }
            local staged = intents.new(broker, "broker", tracker)
            tracker:input("session-1", "conn-1", sequence.steps[2].availability, false)
            local intent = staged:stage({ session_id = "session-1", request_id = "message-1", session_pid = "session",
                conn_pid = "conn-1", host_instance_id = "host-1", agent_actions_enabled = false })
            tracker:input("session-1", "conn-1", sequence.steps[3].availability, true)
            local runtime = staged:activate("session", { type = "user", session_id = "session-1", message_id = "message",
                request_id = "message-1" }, { session_id = "session-1", message_id = "message", request_id = "message-1",
                intent_nonce = intent.deferred_action_nonce })
            local bound_intent = assert(bound_intents[1], "activation must bind the queued intent")
            test.is_true(bound_intent.agent_actions_enabled)
            test.eq(bound_intent.host_instance_id, "host-1")
            test.eq(runtime.attention_snapshot.revision, 2)
        end)

        it("FR-031 a disconnected queued surface remains a browser turn with disconnected groups", function()
            local tracker = availability.new()
            tracker:input("s", "old", fixture("declaration_full.json"), true)
            test.eq(#tracker:drop_connection("old"), 1)
            test.eq(#tracker:drop_connection("old"), 0)
            local selected = tracker:snapshot("s", "old", false)
            test.is_true(selected.browser)
            test.eq(selected.surface_id, "host-chat-1")
            test.eq(selected.groups.reads.reason, "disconnected")
            test.is_false(tracker:input("s", "old", fixture("declaration_full.json"), true))
        end)

        it("prunes settled disconnected sessions back to the live set and refuses late declarations", function()
            local tracker = availability.new()
            tracker:input("live", "live-conn", fixture("declaration_full.json"), true)
            for n = 1, 200 do
                local sid, conn = "ended-" .. n, "closed-" .. n
                tracker:input(sid, conn, fixture("declaration_full.json"), true)
                tracker:drop_connection(conn)
                tracker:prune(sid, true)
                test.eq(tracker:snapshot(sid, conn, false).surface_id, "host-chat-1")
                tracker:prune(sid, false)
                test.is_nil(tracker.sessions[sid])
                local late = fixture("declaration_full.json"); late.revision = 100
                local ok, code = tracker:input(sid, conn, late, true)
                test.is_false(ok)
                test.eq(code, "invalid_attention_availability")
                test.is_nil(tracker.sessions[sid])
                test.is_false(tracker:input("live", conn, late, false))
            end
            test.eq(count(tracker.sessions), 1)
            test.is_true(tracker:snapshot("live", "live-conn", true).groups.reads.available)
        end)

        it("expires connection tombstones five minutes after the disconnect", function()
            local at = 1000
            availability._now = function() return at end
            local ok, err = pcall(function()
                local tracker = availability.new()
                tracker:input("s1", "old", fixture("declaration_full.json"), true)
                tracker:drop_connection("old")
                at = 1299
                tracker:input("s2", "second", fixture("declaration_full.json"), true)
                tracker:drop_connection("second")
                test.eq(count(tracker.disconnected), 2)
                at = 1300
                tracker:input("s3", "third", fixture("declaration_full.json"), true)
                tracker:drop_connection("third")
                test.is_nil(tracker.disconnected.old)
                test.eq(count(tracker.disconnected), 2)
            end)
            availability._now = nil
            test.is_true(ok, tostring(err))
        end)

        it("prunes disconnected records without resetting a live connection revision", function()
            local tracker = availability.new()
            tracker:input("s", "old", fixture("declaration_full.json"), true)
            tracker:input("s", "live", fixture("declaration_full.json"), true)
            tracker:drop_connection("old")
            tracker:prune("s", false)
            test.eq(count(tracker.sessions.s), 1)
            test.is_false(tracker:input("s", "live", fixture("declaration_full.json"), true))
            test.is_false(tracker:input("s", "old", fixture("declaration_full.json"), true))
        end)

        it("FR-024 FR-031 an expired queued route loses authority without becoming a non-browser turn", function()
            local tracker = availability.new()
            tracker:input("session-1", "conn-1", fixture("declaration_full.json"), true)
            local staged = intents.new({ bind_turn = function() error("expired route bound") end,
                cancel_session = function() end }, "broker", tracker)
            staged.now = function() return 100 end
            local intent = staged:stage({ session_id = "session-1", request_id = "request", session_pid = "worker", conn_pid = "conn-1" })
            staged.now = function() return 221 end
            local runtime = staged:activate("worker", { type = "user", session_id = "session-1", message_id = "message", request_id = "request" },
                { session_id = "session-1", message_id = "message", request_id = "request", intent_nonce = intent.deferred_action_nonce,
                    browser_connection = intent.browser_connection })
            test.is_nil(runtime.delivery_handle)
            test.is_true(runtime.attention_snapshot.browser)
            test.eq(runtime.attention_snapshot.groups.reads.reason, "disconnected")
        end)
    end)
end

return { run = test.run_cases(define_tests), fixture = fixture, deep_eq = deep_eq }

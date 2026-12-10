local test = require("test")
local json = require("json")
local time = require("time")
local registry = require("registry")
local uuid = require("uuid")
local consts = require("consts")
local policy = require("policy")
local masks = require("masks")
local thinking = require("thinking")
local stream = require("stream")
local projection = require("projection")
local capabilities = require("capabilities")
local upstream = require("upstream")
local session_messages = require("session_messages")
local get_session = require("get_session")
local message_repo = require("message_repo")
local message_date = require("message_date")
local tx = require("tx")
local fx = require("gate_fixtures")
local wait_for_boot = require("wait_for_boot")
local NULL = json.null

local function fixture(name: string): any
    local raw = registry.get("app.details:fixtures").data.fixtures[name .. ".json"]
    local value = assert(masks.decode(assert(raw, name)))
    value._case = nil
    return value
end

local function equal(actual: any, expected: any, path: string?)
    path = path or ""
    if actual == NULL or expected == NULL then test.eq(actual == NULL, expected == NULL, path); return end
    test.eq(type(actual), type(expected), path)
    if type(expected) ~= "table" then test.eq(actual, expected, path); return end
    for key, value in pairs(expected) do equal(actual[key], value, path .. "/" .. tostring(key)) end
    for key in pairs(actual) do test.not_nil(expected[key], path .. "/" .. tostring(key) .. " unexpected") end
end

local function step(overrides: any?): (any, any, any, any)
    local config: any = { app = "full", level = "full", mode = "live", revision = 4 }
    for key, value in pairs(overrides or {}) do config[key] = value end
    local chunks, clock = {}, { ms = 1000 }
    stream._now = function() return clock.ms end
    local identity = fixture("thinking_started")
    local state = stream.step({ session_id = identity.session_id, response_id = identity.response_id,
        limits = function() return masks.copy(config) end,
        emit = function(chunk) chunks[#chunks + 1] = chunk end })
    return state, chunks, clock, config
end

local function assistant(expected: any): any
    local row = masks.copy(expected)
    row.details, row.details_revision, row.response_id = nil, nil, nil
    row.metadata.response_id = expected.response_id
    row.metadata.thinking_kind = expected.metadata.reasoning.kind
    row.metadata.details = { v = 1, thinking = expected.details.thinking.level, policy_revision = 1 }
    local capture = expected.details.thinking.availability
    if capture == "available" or capture == "restricted" then
        row.metadata.thinking = fixture("assistant_thinking_full").details.thinking.text
    end
    row.metadata.reasoning.secret = "SECRET"
    row.metadata.provider_metadata = { signature = "SECRET" }
    return row
end

local function define_tests()
    describe("P2 thinking", function()
        local saved
        test.before_all(function() wait_for_boot.run() end)
        test.before_each(function()
            saved = { app = policy._app, agent = policy._agent, tool = policy._tool, thinking = policy._thinking,
                now = stream._now, param = consts._details_param, warn = consts._details_warn }
            policy._app, policy._thinking = function() return "full" end, function() return "full" end
            policy._agent, policy._tool = function() return {} end, function() return {} end
            consts._details_param = function(id)
                if id == consts.PARAM_IDS.SESSION_SHOW_THINKING then return "full" end
                return nil
            end
        end)
        test.after_each(function()
            policy._app, policy._agent, policy._tool, policy._thinking = saved.app, saved.agent, saved.tool, saved.thinking
            stream._now, consts._details_param, consts._details_warn = saved.now, saved.param, saved.warn
            fx.cleanup()
        end)

        for _, name in ipairs({ "assistant_thinking_full", "assistant_thinking_summary", "assistant_thinking_none",
            "assistant_thinking_provider_withheld", "assistant_thinking_not_captured", "assistant_thinking_after_step_masked" }) do
            it("P2 " .. name, function()
                local expected = fixture(name)
                local row = assistant(expected)
                local memo = { thinking_values = {} }
                if name == "assistant_thinking_after_step_masked" then
                    row.metadata.thinking = "I will use the credential SECRET-ARGUMENT to verify the invoice."
                    memo.thinking_values["SECRET-ARGUMENT"] = true
                end
                equal(projection.row(row, { details_revision = 4 }, nil, memo), expected)
                test.is_nil(row.metadata.thinking and row.metadata.thinking:find(masks.HIDDEN, 1, true))
            end)
        end

        it("P2 thinking_started", function()
            local state, chunks = step({ mode = "after_step" })
            state:consume({ type = "thinking", content = "", kind = "withheld", signature = "SECRET" })
            equal(chunks[1], fixture("thinking_started"))
            state:consume({ type = "thinking", content = "second block" })
            test.eq(#chunks, 1)
        end)

        it("P2 thinking_text", function()
            local state, chunks = step()
            state:consume({ type = "thinking", content = fixture("thinking_text").content,
                text = "SECRET", provider_metadata = { secret = true }, kind = "invalid" })
            equal(chunks[2], fixture("thinking_text"))
        end)

        for _, initial in ipairs({ true, false }) do
            local name = initial and "P2 step_limits_initial_snapshot" or "P2 step_limits_first_chunk_snapshot"
            it(name, function()
                local config = { app = "full", level = "full", mode = "live", revision = 4 }
                local reads, chunks = 0, {}
                local state = stream.step({ initial_limits = initial and masks.copy(config) or nil,
                    limits = function() reads = reads + 1; return masks.copy(config) end,
                    emit = function(chunk) chunks[#chunks + 1] = chunk end })
                test.eq(reads, 0)
                for index = 1, 50 do
                    state:consume({ type = "thinking", content = tostring(index) })
                    test.eq(reads, initial and 0 or 1)
                end
                test.eq(#chunks, 51); test.eq(chunks[1].state, "started")
                for index = 1, 50 do test.eq(chunks[index + 1].content, tostring(index)) end
                for _, chunk in ipairs(chunks) do test.eq(chunk.details_revision, 4) end
                config.revision = 5
                state:close()
                test.eq(reads, initial and 1 or 2)
                test.eq(#chunks, 52); test.eq(chunks[52].state, "finished"); test.eq(chunks[52].details_revision, 5)
                state:consume({ type = "thinking", content = "late" })
                state:close()
                test.eq(chunks[53].content, "late"); test.eq(chunks[53].details_revision, 4)
                test.eq(reads, initial and 1 or 2, "late chunks and repeated close reuse the snapshot")
            end)
        end

        it("P2 initial_limits_normalization", function()
            for _, value in ipairs({ { app = "summary", level = "full" }, { app = "full", level = "bad" }, {} }) do
                local chunks = {}
                local state = stream.step({ initial_limits = value,
                    emit = function(chunk) chunks[#chunks + 1] = chunk end })
                state:consume({ type = "thinking", content = "SECRET" })
                test.eq(#chunks, 1); test.eq(chunks[1].state, "started"); test.eq(chunks[1].details_revision, 0)
            end
            -- Without app and mode, the snapshot takes the process defaults (full and live here).
            local chunks = {}
            local state = stream.step({ initial_limits = { level = "full" },
                emit = function(chunk) chunks[#chunks + 1] = chunk end })
            state:consume({ type = "thinking", content = "visible" })
            test.eq(#chunks, 2, "the app and mode defaults allow live text")
            test.eq(chunks[2].content, "visible"); test.eq(chunks[2].details_revision, 0)
        end)

        it("P2 step_limits_snapshot_is_detached", function()
            local config = { app = "full", level = "full", mode = "live", revision = 4 }
            local chunks = {}
            local state = stream.step({ initial_limits = config, limits = function() return config end,
                emit = function(chunk) chunks[#chunks + 1] = chunk end })
            config.level, config.revision = "none", 5
            state:consume({ type = "thinking", content = "before finish" })
            state:close()
            state:consume({ type = "thinking", content = "late" })
            test.eq(#chunks, 4); test.eq(chunks[1].state, "started"); test.eq(chunks[1].details_revision, 4)
            test.eq(chunks[2].content, "before finish"); test.eq(chunks[2].details_revision, 4)
            test.eq(chunks[3].state, "finished"); test.eq(chunks[3].details_revision, 5)
            test.eq(chunks[4].content, "late"); test.eq(chunks[4].details_revision, 4)
        end)

        it("P2 finish_keeps_snapshot_revision", function()
            local chunks, reads = {}, 0
            local state = stream.step({ initial_limits = { app = "full", level = "full", mode = "live", revision = 4 },
                limits = function() reads = reads + 1; return { app = "full", level = "full", mode = "live", revision = 3 } end,
                emit = function(chunk) chunks[#chunks + 1] = chunk end })
            state:consume({ type = "thinking", content = "text" })
            state:close()
            test.eq(reads, 1); test.eq(#chunks, 3); test.eq(chunks[3].state, "finished")
            for _, chunk in ipairs(chunks) do test.eq(chunk.details_revision, 4) end
        end)

        for _, outcome in ipairs({ "completed", "stopped", "error" }) do
            local name = outcome == "completed" and "thinking_finished" or "thinking_finished_" .. outcome
            it("P2 " .. name, function()
                local state, chunks, clock = step({ mode = "after_step" })
                state:consume({ type = "thinking", content = "partial" })
                clock.ms = outcome == "completed" and 13000 or 4000
                local capture = state:close(outcome, { thinking = "complete", thinking_kind = "summary" })
                equal(chunks[2], fixture(name))
                test.eq(#chunks, 2)
                if outcome ~= "completed" then
                    test.is_nil(capture.thinking)
                    test.eq(capture.thinking_kind, "none")
                    test.eq(capture.reasoning.kind, "none")
                else test.eq(capture.thinking, "complete") end
            end)
        end

        it("P2 thinking_capabilities", function()
            local original = capabilities._consts
            capabilities._consts = { session_show_tool_details = function() return "full" end,
                session_show_thinking = function() return "full" end, session_thinking_stream = function() return "live" end,
                details_viewer_check = function() return false end }
            local ok, actual = pcall(capabilities.describe)
            capabilities._consts = original
            test.is_true(ok, tostring(actual))
            actual.attention, actual.message_receipt, actual.steering, actual.tool_approval = nil, nil, nil, nil
            test.eq(actual.details_viewer_check, false)
            actual.details_viewer_check = nil
            equal({ success = true, capabilities = actual }, fixture("thinking_capabilities"))
        end)

        it("P2 thinking_session_read", function()
            local expected = fixture("thinking_session_read")
            local value = masks.copy(expected.session)
            value.details, value.details_revision = nil, nil
            value.config = { details_revision = 4, call_details = { thinking = "summary" } }
            projection.session(value)
            value.config = nil
            equal(value, expected.session)
            local state, chunks = step({ level = value.details.thinking })
            state:consume({ type = "thinking", content = "SECRET" })
            state:close()
            test.eq(#chunks, 2)
            for _, chunk in ipairs(chunks) do test.is_nil(chunk.content) end
        end)

        it("P2 capabilities_gates", function()
            local original = capabilities._consts
            local ok, err = pcall(function()
                for _, level in ipairs({ "none", "summary", "full" }) do
                    for _, mode in ipairs({ "live", "after_step" }) do
                        capabilities._consts = { session_show_tool_details = function() return "none" end,
                            session_show_thinking = function() return level end, session_thinking_stream = function() return mode end,
                            details_viewer_check = function() return false end }
                        local value = capabilities.describe()
                        test.eq(value.thinking_stream, level == "full" and mode == "live")
                        test.eq(value.session_show_thinking, level); test.eq(value.session_thinking_stream, mode)
                    end
                end
            end)
            capabilities._consts = original
            test.is_true(ok, tostring(err))
        end)

        it("P2 thinking_after_step_split", function()
            local expected = fixture("thinking_after_step_split")
            local state, chunks, clock = step({ mode = "after_step" })
            for _, chunk in ipairs(expected.input.thinking_chunks) do state:consume(chunk) end
            clock.ms = expected.input.filter_closed_monotonic_ms
            local meta = state:close("completed", { thinking_kind = expected.input.thinking_kind })
            equal(chunks, expected.expected.thinking_chunks)
            local old = expected.setup.earlier_turn
            local values = {}
            masks.strings(old.arguments, old.saved_argument_masks, values)
            masks.strings(old.result, masks.union(old.saved_result_masks, old.current_result_masks), values)
            test.eq(meta.thinking, table.concat({ expected.input.thinking_chunks[1].content, expected.input.thinking_chunks[2].content }))
            equal(thinking.descriptor(meta, "full", values), expected.expected.history_thinking)
            test.eq(thinking.mask(meta.thinking, values), expected.expected.stored_display_thinking)
        end)

        it("P2 thinking_mask_overlap", function()
            local expected = fixture("thinking_mask_overlap")
            local state = step({ mode = "after_step" })
            for _, chunk in ipairs(expected.input.thinking_chunks) do state:consume(chunk) end
            local meta = state:close("completed", { thinking_kind = expected.input.thinking_kind })
            local values = {}
            for _, value in ipairs(expected.setup.sensitive_values) do values[value] = true end
            test.eq(meta.thinking, expected.expected.stored_metadata_thinking)
            test.eq(thinking.descriptor(meta, "full", values).text, expected.expected.projected_thinking_text)
        end)

        it("P2 thinking_only_step", function()
            local expected = fixture("thinking_only_step")
            local state, chunks, clock = step({ mode = "after_step" })
            for _, chunk in ipairs(expected.input.thinking_chunks) do state:consume(chunk) end
            clock.ms = expected.input.filter_closed_monotonic_ms
            state:close("completed", expected.input.result.metadata)
            equal(chunks, expected.expected.thinking_chunks)
            -- The agent_step integration case below verifies no row is written.
            test.eq(#expected.expected.stored_messages, 0)
        end)

        it("P2 settings", function()
            local warnings = {}
            consts._details_warn = function(message) warnings[#warnings + 1] = message end
            local settings = {
                { id = consts.PARAM_IDS.SESSION_SHOW_TOOL_DETAILS, get = consts.session_show_tool_details, default = "none", invalid = "none" },
                { id = consts.PARAM_IDS.SESSION_SHOW_THINKING, get = consts.session_show_thinking, default = "none", invalid = "none" },
                { id = consts.PARAM_IDS.SESSION_THINKING_STREAM, get = consts.session_thinking_stream, default = "live", invalid = "after_step" },
            }
            for _, setting in ipairs(settings) do
                local value = nil
                consts._details_param = function(id) test.eq(id, setting.id); return value end
                test.eq(setting.get(), setting.default)
                for _, invalid in ipairs({ "", "FULL", " live", "after_step ", 3, {} }) do
                    value = invalid
                    local before = #warnings
                    test.eq(setting.get(), setting.invalid); test.eq(setting.get(), setting.invalid)
                    test.eq(#warnings, before + 1)
                end
            end
            for _, value in ipairs({ true, "true" }) do test.eq(consts.normalize_thinking(value), "full") end
            for _, value in ipairs({ false, "false", "none" }) do test.eq(consts.normalize_thinking(value), "none") end
            for _, value in ipairs({ "summary", "full" }) do test.eq(consts.normalize_thinking(value), value) end
            for _, value in ipairs({ true, false }) do test.eq(consts.normalize_thinking_stream(value), "after_step") end
        end)

        it("P2 kinds", function()
            for _, kind in ipairs({ "summary", "text", "progress" }) do test.eq(thinking.kind("readable", kind), kind) end
            for _, kind in ipairs({ "none", "withheld", "bad", false }) do test.eq(thinking.kind("readable", kind), "text") end
            test.eq(thinking.kind("readable", nil), "text")
            test.eq(thinking.kind("", nil), "none")
            test.eq(thinking.kind("", "withheld"), "withheld")
            test.eq(thinking.kind(nil, "summary"), "none")
            test.eq(thinking.kind("readable", "progress", { withheld = true, summary = true, text = true }), "text")
            test.eq(thinking.kind("readable", "progress", { summary = true }), "summary")
            local state, chunks = step()
            state:consume({ type = "thinking", content = "a", kind = "progress" })
            state:consume({ type = "thinking", content = "b", kind = "summary" })
            state:consume({ type = "thinking", content = "c", kind = "text" })
            test.eq(chunks[2].kind, "progress"); test.eq(chunks[3].kind, "summary"); test.eq(chunks[4].kind, "text")
            test.eq(state:close().thinking_kind, "text")
        end)

        it("P2 legacy", function()
            local row = { type = "assistant", data = "answer", metadata = {} }
            local out = projection.row(row, {})
            equal(out.metadata.reasoning, { duration_ms = NULL, kind = "none" })
            test.eq(out.response_id, NULL)
            row.metadata.thinking = "legacy text"
            out = projection.row(row, {})
            test.eq(out.details.thinking.availability, "restricted")
            test.eq(out.metadata.reasoning.kind, "text")
            for _, stamp in ipairs({ { v = 2, thinking = "full", policy_revision = 1 },
                { v = 1, thinking = "full" }, { v = 1, thinking = "FULL", policy_revision = 1 } }) do
                row.metadata.details = stamp
                test.eq(projection.row(row, {}).details.thinking.level, "none")
            end
        end)

        it("P2 reasoning_allowlist", function()
            for _, duration in ipairs({ -1, 1.5, "12000", false, {} }) do
                equal(thinking.reasoning({ thinking = "text", reasoning = { duration_ms = duration, kind = "text", text = "SECRET" } }),
                    { duration_ms = NULL, kind = "text" })
            end
            local row = assistant(fixture("assistant_thinking_full"))
            row.metadata.reasoning = { duration_ms = 0, kind = "summary", text = "SECRET", nested = { error = "SECRET" } }
            local out = projection.row(row, { details_revision = 4 })
            equal(out.metadata.reasoning, { duration_ms = 0, kind = "summary" })
            row.metadata.thinking_kind = false
            test.eq(thinking.reasoning(row.metadata).kind, "text")
            test.is_nil(out.metadata.response_id); test.is_nil(out.metadata.thinking); test.is_nil(out.metadata.details)
            test.is_nil(out.metadata_json)
        end)

        it("P2 labels_availability", function()
            for _, level in ipairs({ "none", "summary", "full" }) do
                test.eq(thinking.descriptor({ thinking_kind = "withheld" }, level, {}).availability, "provider_withheld")
                test.eq(thinking.descriptor({ thinking = "" }, level, {}).availability, "not_captured")
                for kind, label in pairs({ summary = "Reasoning summary", text = "Model reasoning. It may be wrong.", progress = "Progress notes" }) do
                    local descriptor = thinking.descriptor({ thinking = "text", thinking_kind = kind }, level, {})
                    test.eq(descriptor.summary, level == "none" and NULL or label)
                    test.eq(descriptor.text, level == "full" and "text" or nil)
                    test.eq(#descriptor.masked_paths, 0)
                end
            end
            test.eq(thinking.descriptor({ thinking = "text", reasoning = { duration_ms = 12345 } }, "summary", {}).summary, "Thought for 12.3 s")
            local text = string.rep("<script>ordinary text</script>", 400)
            local out = thinking.descriptor({ thinking = text }, "full", {})
            test.eq(out.text, text); test.is_true(#out.preview.cut > 0)
        end)

        it("P2 timing_late_chunks", function()
            for _, boundary in ipairs({ { type = "chunk", content = "answer" }, { type = "tool_call", arguments = "SECRET" } }) do
                local state, chunks, clock = step()
                state:consume({ type = "chunk", content = "" })
                clock.ms = 5000
                state:consume({ type = "thinking", content = "early", kind = "summary" })
                clock.ms = 6500.9
                state:consume(boundary)
                clock.ms = 17000
                state:consume({ type = "thinking", content = "late", kind = "progress" })
                test.eq(state:close("completed").thinking, "earlylate")
                local capture = state:close("stopped")
                test.eq(#chunks, 4); test.eq(chunks[3].outcome, "completed")
                test.eq(chunks[3].duration_ms, 1500); test.eq(chunks[4].content, "late")
                test.eq(capture.reasoning.duration_ms, 1500); test.is_nil(capture.thinking)
                test.is_nil(stream.project(boundary.type == "tool_call" and boundary or { type = "tool_call" }))
            end
        end)

        it("P2 error_discards_late_thinking", function()
            local state, chunks = step()
            state:consume({ type = "thinking", content = "early" })
            state:consume({ type = "error" })
            test.eq(#chunks, 3); test.eq(chunks[3].outcome, "error")
            state:consume({ type = "thinking", content = "late SECRET" })
            local capture = state:close("completed", { thinking = "metadata SECRET" })
            test.eq(#chunks, 3); test.eq(chunks[2].content, "early")
            test.is_nil(capture.thinking); test.eq(capture.thinking_kind, "none")
            test.eq(capture.reasoning.kind, "none")
        end)

        it("P2 error_chunk_uses_emit_final", function()
            local direct, final = {}, {}
            local state = stream.step({ session_id = "session", response_id = "response",
                limits = function() return { app = "full", level = "full", mode = "live", revision = 4 } end,
                emit = function(chunk) direct[#direct + 1] = chunk end,
                emit_final = function(chunk) final[#final + 1] = chunk end })
            state:consume({ type = "thinking", content = "partial" })
            state:consume({ type = "error" })
            test.eq(#direct, 2); test.eq(direct[1].state, "started"); test.eq(direct[2].content, "partial")
            test.eq(#final, 1); test.eq(final[1].state, "finished"); test.eq(final[1].outcome, "error")
            test.eq(final[1].details_revision, 4)
            test.is_nil(state:close("error").thinking)
            test.eq(#direct, 2); test.eq(#final, 1)
        end)

        it("P2 stopped_discards_late_thinking", function()
            local state, chunks = step()
            state:consume({ type = "thinking", content = "early" })
            test.is_nil(state:close("stopped", { thinking = "metadata SECRET" }).thinking)
            state:consume({ type = "thinking", content = "late SECRET" })
            local capture = state:close("completed")
            test.eq(#chunks, 3); test.eq(chunks[3].outcome, "stopped")
            test.is_nil(capture.thinking); test.eq(capture.thinking_kind, "none")
            test.eq(capture.reasoning.kind, "none")
        end)

        it("P2 metadata_only", function()
            local state, chunks = step()
            local capture = state:close("completed", { thinking = "complete", thinking_kind = "summary" })
            test.eq(#chunks, 0); test.eq(capture.reasoning.duration_ms, NULL)
            test.eq(capture.thinking, "complete")
            for _, outcome in ipairs({ "stopped", "error" }) do
                local fresh, events = step()
                test.eq(fresh:close(outcome).reasoning.duration_ms, NULL); test.eq(#events, 0)
            end
        end)

        it("P2 thinking_four_layer_matrix", function()
            -- Only the app setting accepts boolean aliases; malformed limits deny.
            local values = {
                { value = "none", app = 0, limit = 0 },
                { value = "summary", app = 1, limit = 1 },
                { value = "full", app = 2, limit = 2 },
                { value = true, app = 2, limit = 0 },
                { value = false, app = 0, limit = 0 },
                { value = "unknown", app = 0, limit = 0 },
                { value = 3, app = 0, limit = 0 },
            }
            local levels = { "none", "summary", "full" }
            policy._thinking = nil
            consts._details_warn = function() end
            for _, app in ipairs(values) do
                consts._details_param = function() return app.value end
                for _, agent in ipairs(values) do
                    policy._agent = function()
                        return { { id = policy.TRAIT_ID, context = { thinking = agent.value } } }
                    end
                    for _, session in ipairs(values) do
                        local current = policy.current({ call_details = { thinking = session.value } }, "agent", nil, nil)
                        for _, row in ipairs(values) do
                            local stamp = { v = 1, thinking = row.value, policy_revision = 1 }
                            local expected = levels[math.min(app.app, agent.limit, session.limit, row.limit) + 1]
                            local label = string.format("app=%s agent=%s session=%s row=%s",
                                tostring(app.value), tostring(agent.value), tostring(session.value), tostring(row.value))
                            test.eq(policy.read_thinking(stamp, current.thinking), expected, label)
                        end
                    end
                end
            end
        end)

        it("P2 permission_lowering", function()
            for _, level in ipairs({ "none", "summary" }) do
                policy._agent = function() return {} end
                local state, chunks, _, limits = step()
                state:consume({ type = "thinking", content = "before lowering" })
                limits.level, limits.revision = level, 5
                state:consume({ type = "thinking", content = "after lowering" }); state:close()
                test.eq(#chunks, 4); test.eq(chunks[2].content, "before lowering"); test.eq(chunks[3].content, "after lowering")
                for index = 1, 3 do test.eq(chunks[index].details_revision, 4) end
                test.eq(chunks[4].state, "finished"); test.eq(chunks[4].details_revision, 5)
                local next_state, next_chunks = step({ level = level, revision = 5 })
                next_state:consume({ type = "thinking", content = "SECRET" }); next_state:close()
                test.eq(#next_chunks, 2)
                for _, chunk in ipairs(next_chunks) do test.is_nil(chunk.content); test.eq(chunk.details_revision, 5) end
                local config = { call_details = { thinking = level } }
                test.eq(policy.current(config, nil, nil, nil).thinking, level)
                policy._agent = function() return { { id = policy.TRAIT_ID, context = { thinking = level } } } end
                test.eq(policy.current({}, "agent", nil, nil).thinking, level)
            end
            local stamp = { v = 1, thinking = "none", policy_revision = 1 }
            test.eq(policy.read_thinking(stamp, "full"), "none")
            policy._agent = function() return { { id = policy.TRAIT_ID, context = { thinking = "bad" } } } end
            test.eq(policy.current({}, "agent", nil, nil).thinking, "none")
        end)

        it("P2 app_none", function()
            local reads, chunks, clock = 0, {}, 1000
            stream._now = function() return clock end
            local state = stream.step({ initial_limits = { app = "none", level = "full", mode = "live", revision = 4 },
                limits = function() reads = reads + 1; return { app = "full", level = "full", mode = "live", revision = 5 } end,
                emit = function(chunk) chunks[#chunks + 1] = chunk end,
                emit_final = function(chunk) chunks[#chunks + 1] = chunk end })
            state:consume({ type = "thinking", content = "SECRET" })
            clock = 2000
            local capture = state:close()
            test.eq(reads, 0); test.eq(#chunks, 0); test.eq(capture.thinking, "SECRET")
            test.eq(capture.reasoning.duration_ms, 1000)
        end)

        it("P2 revision_queue", function()
            local state, chunks, _, config = step()
            state:consume({ type = "thinking", content = "first" })
            config.revision, config.level = 5, "none"
            state:consume({ type = "thinking", content = "queued SECRET" })
            config.level = "full"
            state:consume({ type = "thinking", content = "older queue" })
            state:consume({ type = "thinking", content = "new receipt" })
            state:close()
            test.eq(#chunks, 6)
            test.eq(chunks[3].content, "queued SECRET"); test.eq(chunks[4].content, "older queue")
            test.eq(chunks[5].content, "new receipt")
            for index = 1, 5 do test.eq(chunks[index].details_revision, 4) end
            test.eq(chunks[6].state, "finished"); test.eq(chunks[6].details_revision, 5)
        end)

        it("P2 unicode_spans", function()
            local values = {}
            masks.strings({ "abc", "é猫🙂", "é猫🙂x", { token = "SECRET", short = "abc", number = 123456 } }, { "" }, values)
            test.is_nil(values.abc); test.is_nil(values["é猫🙂"]); test.is_true(values["é猫🙂x"])
            test.eq(thinking.mask("é猫🙂xé猫🙂x SECRETsecret ABCDEF", values), masks.HIDDEN .. " " .. masks.HIDDEN .. "secret ABCDEF")
            test.eq(thinking.mask("aaaaa", { aaaa = true }), masks.HIDDEN)
            test.eq(thinking.mask("[hidden: sensitive]ABCD", { ABCD = true, sensitive = true }), "[hidden: " .. masks.HIDDEN .. "]" .. masks.HIDDEN)
        end)

        it("P2 literal_mask_values", function()
            test.eq(thinking.mask("a.b%c(d x[1] axb", { ["a.b%c(d"] = true, ["x[1]"] = true, ["a%b"] = true }),
                masks.HIDDEN .. " " .. masks.HIDDEN .. " axb")
            test.eq(thinking.mask("axb", { ["a%b"] = true }), "axb")
        end)

        it("P2 after_step_json_false_is_not_sensitive_text", function()
            for _, case in ipairs({
                { data = "false", text = "The condition is false." },
                { data = '"false"', text = "The condition is " .. masks.HIDDEN .. "." },
                { data = "invalid JSON", text = "The condition is false." },
            }) do
                local row = assistant(fixture("assistant_thinking_full"))
                row.metadata.thinking = "The condition is false."
                local call = { type = "function", data = case.data,
                    metadata = { details = { masks = { arguments = { "" }, result = {} } } } }
                local state, chunks = step({ mode = "after_step" })
                state:consume({ type = "thinking", content = row.metadata.thinking })
                row.metadata.thinking = state:close().thinking
                test.eq(#chunks, 2)
                for _, chunk in ipairs(chunks) do test.is_nil(chunk.content) end
                test.eq(projection.rows({ row, call }, {})[1].details.thinking.text, case.text)
            end
        end)

        it("P2 after_step_invalid_json_is_not_sensitive_text", function()
            local row = assistant(fixture("assistant_thinking_full"))
            row.metadata.thinking = "The argument is invalid JSON."
            local call = { type = "function", data = "invalid JSON",
                metadata = { details = { masks = { arguments = { "" }, result = {} } } } }
            local state, chunks = step({ mode = "after_step" })
            state:consume({ type = "thinking", content = row.metadata.thinking })
            row.metadata.thinking = state:close().thinking
            test.eq(#chunks, 2)
            for _, chunk in ipairs(chunks) do test.is_nil(chunk.content) end
            test.eq(projection.rows({ row, call }, {})[1].details.thinking.text, "The argument is invalid JSON.")
        end)

        it("P2 bounded_mask_memory", function()
            local values = {}
            for size = 4, 203 do values[string.rep("a", size)] = true end
            local text = string.rep("a", 100 * 1024)
            local started = time.now()
            test.eq(thinking.mask(text, values), masks.HIDDEN)
            test.is_true(time.now():sub(started):milliseconds() < 2000, "masking took more than 2 s")
        end)

        it("P2 mask_match_limit_hides_whole_text", function()
            local values = { abcd = true }
            local limit = thinking.MASK_MATCH_LIMIT
            test.eq(thinking.mask("visible " .. string.rep("abcd", limit), values), "visible " .. masks.HIDDEN)
            test.eq(thinking.mask("visible " .. string.rep("abcd", limit + 1), values), masks.HIDDEN)
        end)

        it("P2 mask_work_limit_hides_whole_text", function()
            local text = string.rep("x", 100 * 1024)
            local per_value = #text + #"absent-value-0000"
            local fits = math.floor(thinking.MASK_WORK_LIMIT / per_value)
            local values = {}
            for index = 1, fits do values[string.format("absent-value-%04d", index)] = true end
            test.eq(thinking.mask(text, values), text)
            values[string.format("absent-value-%04d", fits + 1)] = true
            test.eq(thinking.mask(text, values), masks.HIDDEN)
        end)

        it("P2 remember_masks_preserves_terminal_result", function()
            local ctx = fx.new_ctx({ protected = false })
            local id = assert(ctx.writer:add_message("private_function", '{"token":"SECRET"}', {
                registry_id = "private", status = "pending", thinking_masks = { arguments = { "/old" }, result = { "/old" } },
            }))
            policy._tool = function() return { meta = { display = {
                sensitive = { arguments = { "/token" }, result = { "/token" } },
            } } } end
            local saved_lock, saved_get, saved_update = message_date.lock_session, message_repo.get, message_repo.update_metadata
            local locked, remembering = nil, false
            local writes, locks, reads = 0, 0, 0
            local ok, err = pcall(function()
                message_date.lock_session = function(conn, session_id)
                    test.is_true(tx.active()); test.eq(session_id, ctx.session_id)
                    locks = locks + 1
                    local result, lock_err = saved_lock(conn, session_id)
                    if result then locked = conn end
                    return result, lock_err
                end
                message_repo.get = function(message_id, opts)
                    if remembering then
                        reads = reads + 1
                        test.is_true(tx.active()); test.not_nil(locked); test.eq(opts and opts.tx, locked)
                    end
                    return saved_get(message_id, opts)
                end
                message_repo.update_metadata = function(message_id, meta, session_id, opts)
                    writes = writes + 1
                    test.is_true(tx.active()); test.not_nil(locked); test.eq(opts and opts.tx, locked)
                    return saved_update(message_id, meta, session_id, opts)
                end
                local repo = { list_by_session = message_repo.list_by_session,
                    remember_thinking_masks = function(session_id, message_id, paths)
                        -- The projection has read pending metadata. The tool finishes before the lock.
                        assert(saved_update(message_id, { status = "success", result = { token = "TERMINAL" },
                            thinking_masks = { arguments = { "/old", "/concurrent" }, result = { "/old", "/concurrent" } },
                        }, session_id))
                        remembering = true
                        local result, remember_err = message_repo.remember_thinking_masks(session_id, message_id, paths)
                        remembering = false
                        return result, remember_err
                    end }
                local rows, memo, scan_err = projection.sensitive_session(repo, ctx.session_id, {})
                test.is_nil(scan_err); test.not_nil(rows); test.not_nil(memo)
                test.eq(locks, 1); test.eq(reads, 1); test.eq(writes, 1)
                local meta = assert(saved_get(id)).metadata
                test.eq(meta.status, "success"); test.eq(meta.result.token, "TERMINAL")
                equal(meta.thinking_masks, { arguments = { "/concurrent", "/old", "/token" },
                    result = { "/concurrent", "/old", "/token" } })
            end)
            message_date.lock_session, message_repo.get, message_repo.update_metadata = saved_lock, saved_get, saved_update
            test.is_true(ok, tostring(err))
        end)

        it("P2 remembered_history_makes_no_write", function()
            local ctx = fx.new_ctx({ protected = false })
            local id = assert(ctx.writer:add_message("private_function", '{"token":"SECRET"}', { registry_id = "private" }))
            policy._tool = function() return { meta = { display = { sensitive = { arguments = { "/token" } } } } } end
            local saved_update = message_repo.update_metadata
            local writes = 0
            local ok, err = pcall(function()
                message_repo.update_metadata = function(...)
                    writes = writes + 1
                    return saved_update(...)
                end
                test.not_nil(projection.sensitive_session(message_repo, ctx.session_id, {}))
                test.eq(writes, 1)
                test.not_nil(projection.sensitive_session(message_repo, ctx.session_id, {}))
                test.eq(writes, 1, "a second history read must not write metadata")
                test.is_true(message_repo.remember_thinking_masks(ctx.session_id, id, { arguments = { "/token" }, result = {} }))
                test.eq(writes, 1, "remembering existing paths must not write metadata")
            end)
            message_repo.update_metadata = saved_update
            test.is_true(ok, tostring(err))
        end)

        it("P2 session_masks", function()
            local ctx = fx.new_ctx({ protected = false })
            policy._tool = function() return { meta = { input_schema = { type = "object",
                properties = { credential = { writeOnly = true } } }, display = { sensitive = { result = { "/token" } } } } } end
            local _, ids = ctx.writer:add_response("", {}, { { id = "old", name = "old", type = "private_function",
                registry_id = "private", arguments = { credential = "ABCD" } } })
            assert(ctx.writer:update_message_meta(ids.old, { result = { token = "CDEF" }, status = "success" }))
            local id = assert(ctx.writer:add_response("answer", { thinking = "xABCDEFy", thinking_kind = "text", response_id = "response" }, {}))
            policy._tool = function() return {} end
            local rows, memo = projection.sensitive_session(message_repo, ctx.session_id, {})
            test.not_nil(rows); test.not_nil(memo)
            local row = assert(message_repo.get(id))
            test.eq(projection.row(row, {}, nil, memo).details.thinking.text, "x" .. masks.HIDDEN .. "y")
            local later = assert(ctx.writer:add_message("private_function", '{"token":"ABCDEFy"}', { registry_id = "later", status = "success" }))
            policy._tool = function(tool_id) return tool_id == "later" and { meta = { display = { sensitive = { arguments = { "/token" } } } } } or {} end
            local _, new_memo = projection.sensitive_session(message_repo, ctx.session_id, {})
            test.eq(projection.row(row, {}, nil, new_memo).details.thinking.text, "x" .. masks.HIDDEN)
            test.eq(assert(message_repo.get(id)).metadata.thinking, "xABCDEFy")
            test.eq(assert(message_repo.get(later)).metadata.thinking_masks.arguments[1], "/token")
            policy._tool = function() return {} end
            local latest, _, err = projection.history_summary(message_repo, ctx.session_id, {})
            test.is_nil(err); test.eq(latest.message_id, id); test.eq(latest.details.thinking.text, "x" .. masks.HIDDEN)
        end)

        it("P2 paged_masks", function()
            local expected = fixture("assistant_thinking_full")
            local row = assistant(expected)
            row.metadata.thinking = "SECRET"
            local call = { message_id = "later", type = "private_function", data = '{"token":"SECRET"}',
                metadata = { details = { masks = { arguments = { "/token" }, result = {} } } } }
            local reads = 0
            local repo = { list_by_session = function(_, _, cursor)
                reads = reads + 1
                return cursor == "" and { messages = { call }, has_more = true, next_cursor = "older" }
                    or { messages = { row }, has_more = false }
            end }
            local rows, memo, err = projection.sensitive_session(repo, "s", {})
            test.is_nil(err); test.eq(reads, 2); test.eq(#rows, 2)
            test.eq(projection.rows({ row }, {}, memo)[1].details.thinking.text, masks.HIDDEN)
        end)

        it("P2 history_summary_loads_masks_only_for_full_text", function()
            local row = assistant(fixture("assistant_thinking_full"))
            row.metadata.thinking = "xSECRETy"
            local call = { message_id = "call", type = "private_function", data = '{"token":"SECRET"}',
                metadata = { registry_id = "private" } }
            local reads, remembered = 0, 0
            local repo = {
                list_by_session = function()
                    reads = reads + 1
                    return { messages = { row, call }, has_more = false }
                end,
                remember_thinking_masks = function()
                    remembered = remembered + 1
                    return true
                end,
            }
            policy._tool = function() return { meta = { display = { sensitive = { arguments = { "/token" } } } } } end
            for _, level in ipairs({ "none", "summary" }) do
                reads, remembered = 0, 0
                policy._thinking = function() return level end
                local latest, count, err = projection.history_summary(repo, "s", {})
                test.is_nil(err); test.eq(count, 1); test.eq(latest.message_id, row.message_id)
                test.is_false(latest.details.thinking.has_full == true, level .. " must not expose full text")
                test.eq(reads, 1, level .. " must read the history once")
                test.eq(remembered, 0, level .. " must not remember thinking masks")
            end
            reads, remembered = 0, 0
            policy._thinking = function() return "full" end
            local latest, count, err = projection.history_summary(repo, "s", {})
            test.is_nil(err); test.eq(count, 1)
            test.eq(reads, 2, "full text must load the session masks")
            test.eq(remembered, 1)
            test.eq(latest.details.thinking.text, "x" .. masks.HIDDEN .. "y")
        end)

        it("P2 stream_order", function()
            local topic = "thinking.test." .. uuid.v7()
            local input = assert(process.listen(topic))
            local sender = upstream.new("session")
            sender._send_message = function(_, _, value) return process.send(process.pid(), topic, value) end
            sender:response_beginning("response", "user", { defer = true })
            local target, close = stream.open({ reply_to = process.pid(), topic = topic }, "response", function()
                return sender:flush_response("response")
            end, { session_id = "session", limits = function() return { app = "full", level = "full", mode = "after_step", revision = 4 } end })
            assert(process.send(target.reply_to, target.topic, { type = "thinking", content = "SECRET" }))
            assert(process.send(target.reply_to, target.topic, { type = "tool_call", arguments = "SECRET" }))
            assert(process.send(target.reply_to, target.topic, { type = "error", error = "SECRET" }))
            local capture = close("error")
            local events = {}
            while true do
                local next_event = channel.select({ input:case_receive(), default = true })
                if next_event.default then break end
                events[#events + 1] = next_event.value
            end
            process.unlisten(input)
            test.eq(#events, 4); test.eq(events[1].type, "response_started")
            test.eq(events[2].state, "started"); test.eq(events[3].state, "finished")
            test.eq(events[3].outcome, "completed"); test.eq(events[4].type, "error")
            test.is_nil((json.encode(events):find("SECRET", 1, true))); test.is_nil(capture.thinking)
        end)

        -- The invalidation after Stop goes through the session relay, and a
        -- direct send can be overtaken by it. The closing marker takes the
        -- relay, so the client sees "stopped" before the row goes away.
        for _, case in ipairs({ { name = "visible", visible = true }, { name = "hidden", visible = false },
            { name = "error_visible", visible = true, error = true }, { name = "error_hidden", visible = false, error = true } }) do
            it("P2 closing_marker_takes_the_relay_" .. case.name, function()
                local topic = "thinking.test." .. uuid.v7()
                local input = assert(process.listen(topic))
                local relayed = {}
                local sender = upstream.new("session")
                sender._send_message = function(_, _, value) relayed[#relayed + 1] = value; return true end
                sender:response_beginning("response", "user", { defer = true })
                local target, close = stream.open({ reply_to = process.pid(), topic = topic }, "response", function()
                    if not case.visible then return false end
                    return sender:flush_response("response")
                end, { session_id = "session",
                    relay = function(fields) return sender:send_message_update("response", "thinking", fields) end,
                    limits = function() return { app = "full", level = "full", mode = "live", revision = 4 } end })
                assert(process.send(target.reply_to, target.topic, { type = "thinking", content = "partial" }))
                if case.error then assert(process.send(target.reply_to, target.topic, { type = "error" })) end
                local capture = close(case.error and "error" or "stopped")
                sender:invalidate_message("response")
                local direct = {}
                while true do
                    local next_event = channel.select({ input:case_receive(), default = true })
                    if next_event.default then break end
                    direct[#direct + 1] = next_event.value
                end
                process.unlisten(input)
                for _, event in ipairs(direct) do test.is_true(event.state ~= "finished", "the closing marker is not sent directly") end
                test.is_nil(capture.thinking)
                if not case.visible then
                    -- A hidden step sends nothing, and its deferred start is discarded.
                    test.eq(#direct, 0); test.eq(#relayed, 0)
                    return
                end
                test.eq(direct[1].state, "started")
                test.eq(#relayed, 3)
                test.eq(relayed[1].type, "response_started")
                test.eq(relayed[2].type, "thinking"); test.eq(relayed[2].state, "finished")
                test.eq(relayed[2].outcome, case.error and "error" or "stopped"); test.eq(relayed[2].response_id, "response")
                test.eq(relayed[2].session_id, "session"); test.eq(relayed[2].details_revision, 4)
                test.is_nil(relayed[2].content)
                test.eq(relayed[3].type, "invalidate")
            end)
        end

        it("P2 no_stream_target", function()
            -- A step without a client stream sends no chunks, so the filter
            -- opens no listener and the capture uses only the result metadata.
            local listened = false
            mock("process.listen", function() listened = true; return nil, "unexpected listen" end)
            local target, close, err = stream.open(nil, "response", nil, { session_id = "session",
                limits = function() return { app = "full", level = "full", mode = "live", revision = 1 } end })
            restore_mock("process.listen")
            test.is_nil(err); test.is_nil(target); test.is_false(listened)
            local capture = close("completed", { thinking = "plan", thinking_kind = "summary" })
            test.eq(capture.thinking, "plan"); test.eq(capture.thinking_kind, "summary")
            test.eq(capture.reasoning.duration_ms, json.null); test.eq(capture.reasoning.kind, "summary")
            test.eq(capture.response_id, "response")
            test.is_nil(close("stopped", { thinking = "plan" }).thinking)
        end)

        it("P2 response_id_stamp_is_independent_of_saved_id", function()
            for _, response_id in ipairs({ "session-step", "resp_123" }) do
                for _, encoded in ipairs({ false, true }) do
                    local rows = {}
                    for _, stamped in ipairs({ true, false }) do
                        local meta: any = { response_id = response_id }
                        if stamped then meta.details = { v = 1, thinking = "none", policy_revision = 1 } end
                        local row: any = { type = "assistant", data = "answer", metadata = meta }
                        if encoded then row.metadata_json = json.encode(meta); row.metadata = nil end
                        rows[#rows + 1] = row
                    end
                    local out = projection.rows(rows, {})
                    test.eq(#out, 2)
                    test.eq(out[1].response_id, response_id)
                    test.eq(out[2].response_id, NULL)
                end
            end
        end)

        it("P2 http_response_id_requires_assistant_stamp", function()
            local originals = { http = session_messages._http, security = session_messages._security,
                session_http = get_session._http, session_security = get_session._security }
            local body: any = nil
            local session_id
            local http = {
                request = function() return { query = function(_, key)
                    if key == "session_id" then return session_id end
                    return nil
                end } end,
                response = function() return { set_header = function() end,
                    set_status = function() end, set_content_type = function() end,
                    write_json = function(_, value) body = value end } end,
            }
            session_messages._http, get_session._http = http, http
            local actor = require("security").actor()
            session_messages._security, get_session._security = { actor = function() return actor end }, { actor = function() return actor end }
            local ok, err = pcall(function()
                for _, stamped in ipairs({ false, true }) do
                    local ctx = fx.new_ctx({ protected = false })
                    session_id = ctx.session_id
                    local meta = { response_id = stamped and "session-step" or "resp_123" }
                    if stamped then meta.details = { v = 1, thinking = "none", policy_revision = 1 } end
                    local id = assert(ctx.writer:add_message("assistant", "answer", meta))
                    local expected = stamped and "session-step" or NULL
                    -- Cover both metadata representations used by projection readers.
                    test.eq(projection.row({ type = "assistant", metadata = meta }, {}).response_id, expected)
                    test.eq(projection.row({ type = "assistant", metadata_json = json.encode(meta) }, {}).response_id, expected)
                    session_messages.handler()
                    test.is_true(body.success); test.eq(#body.messages, 1)
                    test.eq(body.messages[1].message_id, id); test.eq(body.messages[1].response_id, expected)
                    get_session.handler()
                    test.is_true(body.success); test.eq(body.latest_message.message_id, id)
                    test.eq(body.latest_message.response_id, expected)
                end
            end)
            session_messages._http, session_messages._security = originals.http, originals.security
            get_session._http, get_session._security = originals.session_http, originals.session_security
            test.is_true(ok, tostring(err))
        end)

        it("P2 http_masks", function()
            local ctx = fx.new_ctx({ protected = false })
            local id = assert(ctx.writer:add_response("answer", { thinking = "SECRET", thinking_kind = "text", response_id = "step" }, {}))
            assert(ctx.writer:add_message("private_function", '{"token":"SECRET"}', { registry_id = "private",
                details = { masks = { arguments = { "/token" }, result = {} } } }))
            local originals = { http = session_messages._http, security = session_messages._security,
                session_http = get_session._http, session_security = get_session._security }
            local body: any = nil
            local headers = {}
            local http = {
                request = function() return { query = function(_, key)
                    if key == "session_id" then return ctx.session_id end
                    return nil
                end } end,
                response = function() return { set_header = function(_, key, value) headers[key] = value end,
                    set_status = function() end, set_content_type = function() end,
                    write_json = function(_, value) body = value end } end,
            }
            session_messages._http, get_session._http = http, http
            local actor = require("security").actor()
            session_messages._security, get_session._security = { actor = function() return actor end }, { actor = function() return actor end }
            local ok, err = pcall(function()
                session_messages.handler()
                test.is_true(body.success); test.eq(headers["Cache-Control"], "no-store")
                test.eq(#body.messages, 1); test.eq(body.messages[1].message_id, id)
                test.eq(body.messages[1].details.thinking.text, masks.HIDDEN)
                test.eq(body.messages[1].details_revision, body.details_revision)
                test.eq(body.messages[1].response_id, "step")
                get_session.handler()
                test.is_true(body.success); test.eq(body.latest_message.message_id, id)
                test.eq(body.latest_message.details.thinking.text, masks.HIDDEN)
                test.eq(body.latest_message.details_revision, body.details_revision)
                test.eq(body.session.details_revision, body.details_revision)
                test.eq(body.message_count, 1)
            end)
            session_messages._http, session_messages._security = originals.http, originals.security
            get_session._http, get_session._security = originals.session_http, originals.session_security
            test.is_true(ok, tostring(err))
        end)

        for _, case in ipairs({
            { name = "none", app = "none", text = "SECRET" },
            { name = "summary", app = "summary", text = "SECRET" },
            { name = "full_empty", app = "full", text = "" },
            { name = "full_missing", app = "full" },
            { name = "full_text", app = "full", text = "SECRET", scan = true },
            { name = "full_json", app = "full", text = "SECRET", scan = true, encoded = true },
            { name = "full_private_page", app = "full", text = "SECRET", scan = true, private_page = true },
        }) do
            it("P2 history_scan_" .. case.name, function()
                local originals = { http = session_messages._http, repo = session_messages._message_repo,
                    sessions = session_messages._session_repo, show = consts.session_show_thinking }
                local body: any = nil
                local page_reads, scans = 0, 0
                local row = { message_id = "answer", type = "assistant", data = "answer", metadata = {
                    thinking = case.text, details = { v = 1, thinking = "full", policy_revision = 1 },
                } }
                if case.encoded then row.metadata_json = json.encode(row.metadata); row.metadata = nil end
                local ok, err = pcall(function()
                    consts.session_show_thinking = function() return case.app end
                    session_messages._http = {
                        request = function() return { query = function(_, key)
                            if key == "session_id" then return "session" end
                            return nil
                        end } end,
                        response = function() return { set_header = function() end, set_status = function() end,
                            set_content_type = function() end, write_json = function(_, value) body = value end } end,
                    }
                    session_messages._session_repo = { get = function()
                        return { user_id = require("security").actor():id(), config = {} }
                    end }
                    session_messages._message_repo = {
                        list_pending_inputs = function() return {} end,
                        list_by_session = function(_, limit, cursor, _, privacy_only)
                            if not privacy_only then
                                page_reads = page_reads + 1
                                if case.private_page and page_reads == 1 then
                                    return { messages = { { type = "private_function", metadata = {} } }, has_more = true, next_cursor = "public" }
                                end
                                return { messages = { row }, has_more = false }
                            end
                            scans = scans + 1
                            test.eq(limit, 500)
                            if cursor == "" then return { messages = { row }, has_more = true, next_cursor = "older" } end
                            test.eq(cursor, "older")
                            return { messages = { { message_id = "call", type = "private_function", data = '{"token":"SECRET"}',
                                metadata = { details = { masks = { arguments = { "/token" }, result = {} } } },
                            } }, has_more = false }
                        end,
                    }
                    session_messages.handler()
                    test.is_true(body.success); test.eq(#body.messages, 1)
                    test.eq(page_reads, case.private_page and 2 or 1)
                    test.eq(scans, case.scan and 2 or 0)
                    if case.scan then test.eq(body.messages[1].details.thinking.text, masks.HIDDEN) end
                end)
                session_messages._http, session_messages._message_repo = originals.http, originals.repo
                session_messages._session_repo, consts.session_show_thinking = originals.sessions, originals.show
                test.is_true(ok, tostring(err))
            end)
        end

        it("P2 mask_failure", function()
            policy._tool = function() return { meta = { display = { sensitive = { arguments = { "/token" } } } } } end
            local repo = { list_by_session = function() return { messages = {
                { message_id = "call", type = "function", data = '{"token":"SECRET"}', metadata = {} }
            }, has_more = false } end, remember_thinking_masks = function() return nil, "mask persistence failed" end }
            local rows, memo, err = projection.sensitive_session(repo, "session", {})
            test.is_nil(rows); test.is_nil(memo); test.eq(err, "mask persistence failed")
            repo.remember_thinking_masks = nil
            rows, memo, err = projection.sensitive_session(repo, "session", {})
            test.is_nil(rows); test.is_nil(memo); test.eq(err, "Cannot retain thinking masks")
            repo.list_by_session = function() return nil, "mask read failed" end
            rows, memo, err = projection.sensitive_session(repo, "session", {})
            test.is_nil(rows); test.is_nil(memo); test.eq(err, "mask read failed")
        end)
    end)
end

return test.run_cases(define_tests)

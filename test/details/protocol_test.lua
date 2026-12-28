local test = require("test")
local json = require("json")
local registry = require("registry")
local uuid = require("uuid")
local security = require("security")
local policy = require("policy")
local masks = require("masks")
local projection = require("projection")
local preview = require("preview")
local timing = require("timing")
local stream = require("stream")
local tool_meta = require("tool_meta")
local consts = require("consts")
local capabilities = require("capabilities")
local session_messages = require("session_messages")
local session_repo = require("session_repo")
local message_repo = require("message_repo")
local upstream = require("upstream")
local gate = require("gate")
local events = require("events")
local get_session = require("get_session")
local time = require("time")
local fx = require("gate_fixtures")
local message_handlers = require("message_handlers")
local control_handlers = require("control_handlers")
local limited_log = require("limited_log")
local approval_repo = require("approval_repo")
local checkpoint = require("checkpoint")
local title = require("title")
local session = require("session")
local llm = require("llm")

local wait_for_boot = require("wait_for_boot")

local NULL = json.null
local fixtures = (registry.get("app.details:fixtures").data or {}).fixtures
local function fixture(name: string): any
    -- json.decode maps object nulls to nil. Preserve them while loading the
    -- golden wire object, so omitted required nulls fail the comparison too.
    local raw = fixtures[name .. ".json"]
    local marker = "__call_details_fixture_null__"
    assert(not raw:find(marker, 1, true))
    local out, index, quoted, escaped = {}, 1, false, false
    while index <= #raw do
        local char = raw:sub(index, index)
        if not quoted and raw:sub(index, index + 3) == "null" then
            out[#out + 1] = '"' .. marker .. '"'
            index = index + 4
        else
            out[#out + 1] = char
            if quoted then
                if escaped then escaped = false
                elseif char == string.char(92) then escaped = true
                elseif char == '"' then quoted = false end
            elseif char == '"' then quoted = true end
            index = index + 1
        end
    end
    local function restore(value: any): any
        if value == marker then return NULL end
        if type(value) == "table" then
            for key, child in pairs(value) do value[key] = restore(child) end
        end
        return value
    end
    local value = restore(assert(json.decode(table.concat(out))))
    value._case = nil
    return value
end

local function equal(actual: any, expected: any, path: string?)
    path = path or ""
    if actual == NULL or expected == NULL then test.eq(actual == NULL, expected == NULL, path); return end
    test.eq(type(actual), type(expected), path)
    if type(expected) ~= "table" then test.eq(actual, expected, path); return end
    for key, value in pairs(expected) do equal(actual[key], value, path .. "/" .. tostring(key)) end
    for key in pairs(actual) do test.eq(expected[key] ~= nil, true, path .. "/" .. tostring(key) .. " unexpected") end
end

local function tool(): any
    return { meta = {
        input_schema = { type = "object", properties = { api_key = { writeOnly = true } } },
        display = { sensitive = { result = { "/access_token" } } },
    } }
end

local function stored(name: string, expected: any): (any, any)
    local args = { api_key = "SECRET-ARGUMENT", invoice_id = "inv_42" }
    if name == "call_invalid_arguments" then args.invoice_id = 42 end
    local meta = {
        call_id = "call_invoice_42", function_name = "lookup_invoice",
        registry_id = "app.tools:lookup_invoice", agent_id = "app.agents:billing",
        status = "success", duration_ms = 2100,
        result = { access_token = "SECRET-RESULT", invoice_id = "inv_42", status = "paid" },
        thinking_blocks = { { signature = "SECRET-SIGNATURE" } }, reasoning_details = "INTERNAL",
        provider_metadata = "INTERNAL", control_operations = "INTERNAL",
        prefix_fingerprint = "INTERNAL", checkpoint_summary = "INTERNAL", unknown_future_internal = "INTERNAL",
    }
    local config = { details_revision = 4, call_details = {} }
    for _, part in ipairs(policy.TOOL_PARTS) do config.call_details[part] = expected.details[part].level end
    if name:find("not_approved") or name == "call_pending_approval_none" then
        meta.function_name, meta.registry_id = "delete_invoice", "app.tools:delete_invoice"
        meta.approval = masks.copy(expected.metadata.approval)
        meta.approval.display.arguments = { api_key = "LEAK", invoice_id = "OLD" }
        meta.approval.display.summary = "LEAK"
        meta.approval.display.unknown_internal = "INTERNAL"
        meta.approval.display.batch_peers = { "private_peer", "archive_invoice" }
        meta.status, meta.outcome, meta.duration_ms = "error", "not_approved", nil
        meta.result = "Not run: you denied this call."
    end
    if name == "call_pending_approval_none" or name == "call_running" or name == "function_call" then
        meta.status, meta.outcome, meta.result, meta.duration_ms = "pending", nil, nil, nil
    end
    if name == "call_error_full" or name == "call_error_summary" or name == "function_error" then
        meta.status, meta.result = "error", "Invoice service timed out."
    end
    if name == "call_result_full_error_none" or name == "function_error_none" then
        meta.status, meta.result = "error", "SECRET-FAILURE"
    end
    if name == "call_cancelled" then
        meta.status, meta.result, meta.duration_ms = "cancelled", "Session stopped while the call was running.", 400
    end
    if name == "call_invalid_arguments" then
        meta.status, meta.outcome, meta.result, meta.duration_ms = "error", "invalid_arguments",
            "Invalid arguments: invoice_id must be a string.", nil
    end
    if name == "call_unknown" then
        meta.status, meta.outcome, meta.result, meta.duration_ms = "error", "unknown", nil, nil
    end
    if name == "call_result_empty" then meta.result = "" end
    if name == "call_result_missing" then meta.result = nil end
    if name == "call_result_null" then meta.result = NULL end
    if name == "call_result_cut_8kb" then
        meta.result = {}
        for index = 1, 200 do
            local digits = string.format("%04d", index)
            meta.result[index] = { invoice_id = "inv_" .. digits,
                description = "Invoice " .. digits .. " for account review and payment reconciliation.", status = "paid" }
        end
    end
    meta.details = policy.stamp(config, meta.agent_id, meta.registry_id, args)
    if name == "call_legacy_no_stamp" then config.call_details = {}; meta.details = nil end
    return { message_id = expected.message_id, session_id = expected.session_id,
        type = "function", date = "2026-11-25T10:15:00Z", data = json.encode(args), metadata = meta }, config
end

local function define_tests()
    describe("P1 call details", function()
        local original = {}
        test.before_all(function() wait_for_boot.run() end)
        test.before_each(function()
            original.app, original.agent, original.tool = policy._app, policy._agent, policy._tool
            original.open, original.generate, original.resolve = session.open, llm.generate, llm.resolve_model
            original.details_param = consts._details_param
            policy._app = function() return "full" end
            policy._agent = function() return {} end
            policy._tool = tool
        end)
        test.after_each(function()
            policy._app, policy._agent, policy._tool = original.app, original.agent, original.tool
            session.open, llm.generate, llm.resolve_model = original.open, original.generate, original.resolve
            consts._details_param = original.details_param
            timing._now = nil
            fx.cleanup()
        end)

        it("C9-05 unstamped stored values stay restricted with every tool part at none", function()
            local row, config = stored("call_legacy_no_stamp", fixture("call_legacy_no_stamp"))
            local rows = projection.rows({ row }, config)
            test.eq(#rows, 1)
            for _, part in ipairs(policy.TOOL_PARTS) do
                local detail = rows[1].details[part]
                test.eq(detail.level, "none", part)
                test.eq(detail.summary, NULL, part)
                test.eq(detail.preview, NULL, part)
                test.eq(detail.has_full, false, part)
                equal(detail.masked_paths, {})
            end
            test.eq(rows[1].details.result.availability, "restricted")
            test.eq(rows[1].details.arguments.availability, "restricted")
            test.eq(rows[1].details.timing.availability, "restricted")
            test.eq(rows[1].details.error.availability, "not_captured")
            test.eq(rows[1].data, NULL)
            test.eq(rows[1].metadata.result, NULL)
            test.is_nil(row.metadata.details, "reading does not migrate storage")
        end)

        it("C9-05 an unstamped row without a stored result stays not_captured", function()
            local row, config = stored("call_legacy_no_stamp", fixture("call_legacy_no_stamp"))
            row.metadata.result = nil
            local rows = projection.rows({ row }, config)
            test.eq(#rows, 1)
            test.eq(rows[1].details.result.level, "none")
            test.eq(rows[1].details.result.availability, "not_captured")
            test.eq(rows[1].metadata.result, NULL)
        end)

        it("C9-05 unstamped arguments distinguish stored undecodable and absent capture", function()
            local captured, config = stored("call_legacy_no_stamp", fixture("call_legacy_no_stamp"))
            local undecodable, absent = masks.copy(captured), masks.copy(captured)
            undecodable.data, absent.data = "{invalid json", nil
            local rows = projection.rows({ captured, undecodable, absent }, config)
            test.eq(#rows, 3)
            for index, availability in ipairs({ "restricted", "not_captured", "not_captured" }) do
                test.eq(rows[index].details.arguments.level, "none")
                test.eq(rows[index].details.arguments.availability, availability)
                test.eq(rows[index].data, NULL)
            end
        end)

        it("C9-05 a trusted migration stamp uses stored identities and the lower saved or current levels", function()
            local row = stored("call_legacy_no_stamp", fixture("call_legacy_no_stamp"))
            local migration_config = { agent_id = "unused-current-agent", call_details = {
                arguments = "summary", result = "full", error = "none", timing = "full" } }
            policy._agent = function(_, agent_id)
                test.eq(agent_id, row.metadata.agent_id)
                return {}
            end
            policy._tool = function(registry_id)
                test.eq(registry_id, row.metadata.registry_id)
                return tool()
            end
            -- Trusted app migration: save policy.stamp using the legacy row's identities.
            row.metadata.details = policy.stamp(migration_config, row.metadata.agent_id,
                row.metadata.registry_id, assert(json.decode(row.data)))
            local stamp = masks.copy(row.metadata.details)
            test.eq(policy.valid_stamp(stamp), true)
            test.eq(stamp.v, 1)
            test.eq(stamp.policy_revision, 1)
            equal(stamp.masks, { arguments = { "/api_key" }, result = { "/access_token" } })
            for part, level in pairs(migration_config.call_details) do test.eq(stamp[part], level, part) end
            local migrated = projection.rows({ row }, migration_config)
            test.eq(#migrated, 1)
            for _, part in ipairs(policy.TOOL_PARTS) do test.eq(migrated[1].details[part].level, stamp[part], part) end
            test.eq(migrated[1].details.result.availability, "available")
            test.eq(migrated[1].metadata.result.access_token, masks.HIDDEN)
            local missing = masks.copy(row)
            missing.data, missing.metadata.result, missing.metadata.duration_ms = nil, nil, nil
            local current = { agent_id = "unused-current-agent", call_details = {
                arguments = "full", result = "summary", error = "full", timing = "none" } }
            local rows = projection.rows({ row, missing }, current)
            test.eq(#rows, 2)
            for _, projected in ipairs(rows) do
                for part, level in pairs({ arguments = "summary", result = "summary", error = "none", timing = "none" }) do
                    test.eq(projected.details[part].level, level, part)
                end
            end
            test.eq(rows[1].details.arguments.availability, "available")
            test.eq(rows[1].details.result.availability, "available")
            test.eq(rows[1].details.timing.availability, "restricted")
            test.eq(rows[1].details.error.availability, "not_captured")
            for _, part in ipairs(policy.TOOL_PARTS) do
                test.eq(rows[2].details[part].availability, "not_captured", part)
            end
            equal(row.metadata.details, stamp)
            test.is_nil((json.encode(rows):find("SECRET", 1, true)))
        end)

        it("T10-13 checkpoint input and summary retain private and hidden public call values", function()
            local public, config = stored("call_success_none", fixture("call_success_none"))
            public.data, public.metadata.result = '{"query":"HIDDEN-PUBLIC-ARGUMENT"}', "HIDDEN-PUBLIC-RESULT"
            local private = masks.copy(public)
            private.type, private.message_id = "private_function", "private-call"
            private.data, private.metadata.result = '{"query":"PRIVATE-ARGUMENT"}', "PRIVATE-RESULT"
            local rows = { private, public }
            local visible = projection.rows(rows, config)
            test.eq(#visible, 1)
            test.eq(visible[1].details.result.level, "none")
            test.eq(visible[1].details.result.availability, "restricted")
            local query, contexts = {}, {}
            function query:all() return rows, nil end
            function contexts:type(_kind) return self end
            function contexts:all() return {}, nil end
            session.open = function()
                return { messages = function() return query end, contexts = function() return contexts end }
            end
            llm.resolve_model = function() return { max_tokens = 200000 }, nil end
            local summary = "Private call PRIVATE-ARGUMENT returned PRIVATE-RESULT; public call HIDDEN-PUBLIC-ARGUMENT returned HIDDEN-PUBLIC-RESULT."
            local captured, calls = "", 0
            llm.generate = function(builder)
                calls = calls + 1
                local parts = {}
                for _, message in ipairs(builder:get_messages()) do
                    for _, part in ipairs(message.content or {}) do parts[#parts + 1] = part.text or "" end
                end
                captured = table.concat(parts, "\n")
                return { result = summary, finish_reason = "stop" }, nil
            end
            local result, err = checkpoint.handle({ session_id = public.session_id })
            test.is_nil(err)
            test.eq(result.summary, summary)
            test.eq(calls, 1)
            for _, value in ipairs({ "PRIVATE-ARGUMENT", "PRIVATE-RESULT", "HIDDEN-PUBLIC-ARGUMENT", "HIDDEN-PUBLIC-RESULT" }) do
                test.contains(captured, value)
                test.contains(result.summary, value)
            end
            test.eq(public.metadata.result, "HIDDEN-PUBLIC-RESULT", "storage remains internal and unfiltered")
        end)

        it("T10-13 title model input keeps checkpoint values unchanged at tool details none and full", function()
            policy._app = nil -- Exercise the app setting through consts rather than the suite's policy override.
            local rows = { { type = "user", data = "Plan the release.", metadata = {} },
                { type = "assistant", data = "Release planned.", metadata = {} } }
            local summary = "Private call PRIVATE-ARGUMENT returned PRIVATE-RESULT; public call HIDDEN-PUBLIC-ARGUMENT returned HIDDEN-PUBLIC-RESULT."
            local query, contexts = {}, {}
            function query:from_checkpoint() return self end
            function query:all() return rows, nil end
            function contexts:type(_kind) return self end
            function contexts:all() return { { text = summary, time = "2026-12-07" } }, nil end
            session.open = function()
                return { messages = function() return query end, contexts = function() return contexts end }
            end
            local sent = {}
            llm.generate = function(builder)
                sent[#sent + 1] = masks.copy(builder:get_messages())
                return { result = "Release planning" }, nil
            end
            for _, level in ipairs({ "none", "full" }) do
                consts._details_param = function(id)
                    if id == consts.PARAM_IDS.SESSION_SHOW_TOOL_DETAILS then return level end
                    if original.details_param then return original.details_param(id) end
                    return nil
                end
                test.eq(consts.session_show_tool_details(), level)
                local result, err = title.handle({ session_id = "session-title" })
                test.is_nil(err)
                test.eq(result.title, "Release planning")
            end
            test.eq(#sent, 2)
            equal(sent[1], sent[2])
            local encoded = json.encode(sent[1])
            test.contains(encoded, summary)
            test.contains(encoded, "User: Plan the release.")
            test.contains(encoded, "Assistant: Release planned.")
        end)

        it("T10-13 live call events and stream chunks exclude checkpoint summaries at none and full", function()
            for _, level in ipairs({ "none", "full" }) do
                policy._app = function() return level end
                local row, config = stored("call_success_full_masked", fixture("call_success_full_masked"))
                row.metadata.checkpoint_summary = "SECRET-CHECKPOINT"
                row.checkpoint_summary = "SECRET-CHECKPOINT"
                for _, kind in ipairs({ "function_call", "function_success", "function_error", "tool_approval" }) do
                    local event = projection.event(kind, row, config)
                    test.not_nil(event, kind)
                    test.eq(event.details.result.level, level, kind)
                    test.is_nil(event.checkpoint_summary, kind)
                    local encoded = json.encode(event)
                    test.is_nil((encoded:find("checkpoint_summary", 1, true)), kind)
                    test.is_nil((encoded:find("SECRET-CHECKPOINT", 1, true)), kind)
                end
                for _, kind in ipairs({ "chunk", "done", "error" }) do
                    local event = stream.project({ type = kind, content = "Visible answer", error = "Failure",
                        checkpoint_summary = "SECRET-CHECKPOINT", metadata = { checkpoint_summary = "SECRET-CHECKPOINT" } })
                    test.not_nil(event, kind)
                    local encoded = json.encode(event)
                    test.is_nil((encoded:find("checkpoint_summary", 1, true)), kind)
                    test.is_nil((encoded:find("SECRET-CHECKPOINT", 1, true)), kind)
                end
            end
        end)

        it("starts an approval-only response before its card and denial without running the tool", function()
            local ctx = fx.new_ctx({ live = 1 })
            local op, batch = fx.round(ctx, { { id = "approval-only", registry_id = fx.MARKED } })
            local sender, events = upstream.new(ctx.session_id), {}
            sender._send_message = function(_, _, data) events[#events + 1] = data; return true end
            ctx.upstream, op.response_id = sender, "approval-response"
            sender:response_beginning(op.response_id, "user", { defer = true })
            local handle = fx.start(ctx, op)
            fx.pending(ctx, batch.batch_id, 1)
            local record = fx.records_by_call(ctx.session_id, batch.batch_id)["approval-only"]
            assert(approval_repo.transact(ctx.session_id, function(dbtx)
                return approval_repo.decide(dbtx, ctx.session_id, record.approval_id, record.revision,
                    { state = "denied", decided_via = "user", ["then"] = "continue", decided_by = ctx.user_id })
            end))
            ctx.approval_wake:notify("decision")
            local _, err = fx.finish(handle)
            test.is_nil(err)
            test.eq(events[1].type, "response_started")
            test.eq(events[1].response_id, op.response_id)
            local cards, starts, failures = 0, 0, 0
            for _, event in ipairs(events) do
                if event.type == "response_started" then starts = starts + 1 end
                if event.type == "tool_approval" then cards = cards + 1 end
                if event.type == "function_error" then failures = failures + 1 end
            end
            test.is_true(cards >= 1)
            test.eq(starts, 1)
            test.eq(failures, 1)
            test.eq(fx.launches(op.caller), 0)
        end)

        for _, case in ipairs({ "invalid", "delegation", "private", "cancelled", "private_cancelled" }) do
            it("orders deferred response output for a " .. case .. "-only step", function()
                local ctx = fx.new_ctx({ protected = false })
                local private = case == "private" or case == "private_cancelled"
                local op = fx.round(ctx, { { id = "call", registry_id = case == "delegation" and fx.DELEGATE
                    or (private and fx.PRIVATE or fx.PLAIN),
                    type = case == "delegation" and "delegation" or (private and "private_function" or "function"),
                    valid = case ~= "invalid", error = case == "invalid" and "invalid arguments" or nil } })
                local sender, events = upstream.new(ctx.session_id), {}
                sender._send_message = function(_, _, data) events[#events + 1] = data; return true end
                ctx.upstream, op.response_id = sender, "origin-response"
                op.cancel_only = case == "cancelled" or case == "private_cancelled"
                sender:response_beginning(op.response_id, "user", { defer = true })
                if case == "delegation" then
                    local execute = op.caller.execute
                    op.caller.execute = function(self, ...)
                        sender:update_session({ agent = fx.TARGET })
                        return execute(self, ...)
                    end
                end
                local result, err = message_handlers.process_tools(ctx, op)
                test.is_nil(err)
                test.not_nil(result)
                if private then test.eq(#events, 0)
                else
                    test.eq(events[1].type, "response_started")
                    test.eq(events[1].response_id, op.response_id)
                    test.eq(events[2].type, case == "delegation" and "update" or "function_error")
                end
            end)
        end

        for _, failures in ipairs({ 1, 2 }) do
            it("retries a committed call event read with " .. failures .. " projection failures and executes once", function()
                local ctx = fx.new_ctx({ protected = false })
                local op = fx.round(ctx, { { id = "call", registry_id = fx.PLAIN } })
                local sender, events = upstream.new(ctx.session_id), {}
                sender._send_message = function(_, _, data) events[#events + 1] = data; return true end
                ctx.upstream = sender
                local saved_get, saved_logger = message_repo.get, upstream._logger
                local attempts, lines = 0, {}
                limited_log.reset()
                upstream._logger = { warn = function(_, message, fields) lines[#lines + 1] = { message, fields } end }
                message_repo.get = function(id, ...)
                    local row, err = saved_get(id, ...)
                    if id == op.call_message_ids.call and row and row.metadata.status == "success" then
                        attempts = attempts + 1
                        if attempts <= failures then return nil, "RAW-PROJECTION-ERROR" end
                    end
                    return row, err
                end
                local ok, result, err = pcall(message_handlers.process_tools, ctx, op)
                message_repo.get, upstream._logger = saved_get, saved_logger
                limited_log.reset()
                test.is_true(ok, tostring(result))
                test.is_nil(err)
                test.eq(op.caller.runs, 1)
                test.eq(attempts, 2)
                local delivered = 0
                for _, event in ipairs(events) do if event.type == "function_success" then delivered = delivered + 1 end end
                test.eq(delivered, failures == 1 and 1 or 0)
                test.eq(#lines, failures == 1 and 0 or 1)
                if failures == 2 then
                    test.eq(lines[1][2].reason, "projection_read_failed")
                    test.is_nil((json.encode(lines):find("RAW-PROJECTION-ERROR", 1, true)))
                end
            end)
        end

        it("counts 5000 mixed rows with privacy checks and only one full projection", function()
            local saved_row, saved_current = projection.row, policy.current
            local projections, evaluations, pages = 0, 0, 0
            projection.row = function(...) projections = projections + 1; return saved_row(...) end
            policy.current = function(...) evaluations = evaluations + 1; return saved_current(...) end
            local repo = { list_by_session = function(_, limit, _, direction, privacy_only)
                test.eq(limit, 500); test.eq(direction, "before"); test.is_true(privacy_only)
                pages = pages + 1
                local rows = {}
                for index = 1, 500 do
                    local number = 5000 - pages * 500 + index
                    rows[index] = { message_id = "m" .. number, type = number % 2 == 0 and "private_function" or "function",
                        data = "{}", metadata = { registry_id = fx.PLAIN, status = "success", result = "ok" } }
                end
                return { messages = rows, has_more = pages < 10, next_cursor = "page" .. pages }
            end }
            local ok, latest, count, err = pcall(projection.history_summary, repo, "s1", {})
            projection.row, policy.current = saved_row, saved_current
            test.is_true(ok, tostring(latest)); test.is_nil(err)
            test.eq(count, 2500); test.eq(latest.message_id, "m4999")
            test.eq(projections, 1); test.eq(evaluations, 1); test.eq(pages, 10)
        end)

        it("keeps unauthored inline artifact refs identical live, in messages and in latest_message", function()
            local ctx = fx.new_ctx({ protected = false })
            local artifact_id, response_id = uuid.v7(), uuid.v7()
            assert(ctx.writer:create_artifact(artifact_id, "inline", "Chart", "{}", {}))
            local presentation = { artifact_refs = { { artifact_id = artifact_id } } }
            local row_id = assert(ctx.writer:add_response("The chart is ready.", { presentation = presentation }, {}))
            local sender = upstream.new(ctx.session_id)
            local live: any = nil
            sender._send_message = function(_, _, value) live = value; return true end
            assert(sender:send_message_update(response_id, "content", { content = "The chart is ready.", presentation = presentation }))
            local saved_messages_http, saved_session_http = session_messages._http, get_session._http
            local saved_messages_security, saved_session_security = session_messages._security, get_session._security
            local body
            local fake_http = {
                request = function() return { query = function(_, key)
                    if key == "session_id" then return ctx.session_id end
                    return nil
                end } end,
                response = function() return { set_header = function() end, set_status = function() end,
                    set_content_type = function() end, write_json = function(_, value) body = value end } end,
            }
            session_messages._http, get_session._http = fake_http, fake_http
            local actor = security.actor()
            session_messages._security, get_session._security = { actor = function() return actor end }, { actor = function() return actor end }
            local ok, err = pcall(function()
                session_messages.handler()
                test.is_true(body.success)
                test.eq(body.messages[#body.messages].message_id, row_id)
                equal(body.messages[#body.messages].metadata.presentation, live.presentation)
                get_session.handler()
                test.eq(body.latest_message.message_id, row_id)
                equal(body.latest_message.metadata.presentation, live.presentation)
                local filtered = projection.presentation({ secret = "drop", artifact_refs = {
                    { artifact_id = artifact_id, secret = "drop" }, { artifact_id = artifact_id },
                    { artifact_id = "" }, { artifact_id = 1 }, "invalid" } })
                equal(filtered, presentation)
                test.is_nil(projection.presentation({ artifact_refs = { { artifact_id = false } } }))
            end)
            session_messages._http, get_session._http = saved_messages_http, saved_session_http
            session_messages._security, get_session._security = saved_messages_security, saved_session_security
            test.is_true(ok, tostring(err))
        end)

        it("FR-007 drops marked assistant rows from history, live projection and latest-message summaries", function()
            local hidden = { message_id = "private-step", type = "assistant", data = "",
                date = "2026-12-03T10:00:00Z", metadata_json = '{"private_step":true,"model":"private-model"}' }
            local public = { message_id = "public-step", type = "assistant", data = "", metadata = {} }
            test.is_nil(projection.row(hidden, {}))
            test.is_nil(projection.event("content", hidden, {}))
            local rows = projection.rows({ public, hidden }, {})
            test.eq(#rows, 1)
            test.eq(rows[1].message_id, "public-step", "empty public call steps remain")
            local latest, count, err = projection.history_summary({ list_by_session = function()
                return { messages = { public, hidden }, has_more = false }
            end }, "s1", {})
            test.is_nil(err)
            test.eq(count, 1)
            test.eq(latest.message_id, "public-step")
            test.eq(hidden.metadata_json, '{"private_step":true,"model":"private-model"}', "storage stays intact")
        end)

        it("FR-007 flushes a deferred start before a public call or delegation and never for a private call", function()
            local ctx = fx.new_ctx({ protected = false })
            local op = fx.round(ctx, {
                { id = "private", registry_id = fx.PRIVATE, type = consts.MSG_TYPE.PRIVATE_FUNCTION },
                { id = "public", registry_id = fx.PLAIN },
                { id = "delegate", registry_id = fx.DELEGATE, type = consts.MSG_TYPE.DELEGATION },
            })
            local sender = upstream.new(ctx.session_id)
            local events = {}
            sender._send_message = function(_, topic, data) events[#events + 1] = { topic = topic, data = data }; return true end
            sender:response_beginning("response", "user", { defer = true })
            sender:send_message_update("private", "function_call", {
                response_id = "response", message_id = op.call_message_ids.private })
            test.eq(#events, 0)
            sender:send_message_update("public", "function_call", {
                response_id = "response", message_id = op.call_message_ids.public })
            test.eq(#events, 2)
            test.eq(events[1].data.type, "response_started")
            test.eq(events[1].topic, sender:get_message_topic("response"))
            test.eq(events[2].data.type, "function_call")
            test.eq(events[2].topic, sender:get_message_topic("public"))
            sender:response_beginning("delegation-response", "user", { defer = true })
            sender:send_message_update("delegate", "function_call", {
                response_id = "delegation-response", message_id = op.call_message_ids.delegate })
            test.eq(events[3].data.type, "response_started")
            test.eq(events[4].data.type, "function_call")
        end)

        it("FR-007 sends no stream completion or empty chunk for a private-only step", function()
            local topic = "b15.stream." .. uuid.v7()
            local received = assert(process.listen(topic))
            local flushed = 0
            local target, close = stream.open({ reply_to = process.pid(), topic = topic }, uuid.v7(), function()
                flushed = flushed + 1
            end)
            for _, chunk in ipairs({ { type = "tool_call", arguments = "SECRET" },
                { type = "thinking", text = "SECRET" }, { type = "chunk", content = "" }, { type = "done" } }) do
                assert(process.send(target.reply_to, target.topic, chunk))
            end
            close()
            local next_chunk = channel.select({ received:case_receive(), default = true })
            process.unlisten(received)
            test.is_true(next_chunk.default)
            test.eq(flushed, 0)
        end)

        it("FR-007 flushes response_started before streamed content on the response topic", function()
            local topic = "b15.order." .. uuid.v7()
            local received = assert(process.listen(topic))
            local sender = upstream.new("s1")
            sender._send_message = function(_, _, value) return process.send(process.pid(), topic, value) end
            sender:response_beginning("response", "user", { defer = true })
            local target, close = stream.open({ reply_to = process.pid(), topic = topic }, uuid.v7(), function()
                sender:flush_response("response")
            end)
            assert(process.send(target.reply_to, target.topic, { type = "chunk", content = "answer" }))
            assert(process.send(target.reply_to, target.topic, { type = "done" }))
            close()
            local events = {}
            while true do
                local next_event = channel.select({ received:case_receive(), default = true })
                if next_event.default then break end
                events[#events + 1] = next_event.value
            end
            process.unlisten(received)
            test.eq(#events, 3)
            test.eq(events[1].type, "response_started")
            test.eq(events[2].content, "answer")
            test.eq(events[3].type, "done")
        end)

        for name in pairs(fixtures) do
            local stem = name:gsub("%.json$", "")
            if stem:sub(1, 5) == "call_" then
                it("projects fixture " .. stem, function()
                    local expected = fixture(stem)
                    local row, config = stored(stem, expected)
                    equal(projection.row(row, config), expected)
                    test.not_nil(row.metadata.unknown_future_internal, "storage remains unchanged")
                end)
            elseif stem == "function_call" or stem == "function_success" or stem == "function_error" or stem == "function_error_none" then
                it("projects fixture " .. stem, function()
                    local expected = fixture(stem)
                    local row, config = stored(stem, expected)
                    equal(projection.event(expected.type, row, config), expected)
                end)
            end
        end


        it("settles undecodable arguments before dispatch at every error level", function()
            for _, level in ipairs({ "none", "summary", "full" }) do
                for _, signalled in ipairs({ false, true }) do
                    local ctx = fx.new_ctx({ protected = false })
                    ctx.config.call_details = { error = level }
                    local raw = '{"n":SECRET-BROKEN'
                    local op = fx.round(ctx, { { id = "broken", registry_id = fx.PLAIN,
                        stored_args = raw, raw_args = raw } })
                    if signalled then
                        op.tool_calls[1].arguments_error = "invalid JSON"
                        op.validated_tools.broken.valid = false
                        op.validated_tools.broken.error = "Failed to parse arguments: invalid JSON"
                    end
                    local result, err = message_handlers.process_tools(ctx, op)
                    test.is_nil(err)
                    test.is_true(fx.has_continue(result), "the model can repair its call")
                    test.eq(fx.launches(op.caller), 0)
                    local row = fx.row(op.call_message_ids.broken)
                    test.eq(row.metadata.status, "error")
                    test.eq(row.metadata.outcome, "invalid_arguments")
                    test.is_nil(row.metadata.duration_ms)
                    local rest = projection.row(row, ctx.config)
                    local live = projection.event("function_error", row, ctx.config)
                    for _, value in ipairs({ rest, live }) do
                        test.eq(value.details.arguments.availability, "not_captured")
                        test.eq(value.details.timing.availability, "not_captured")
                        test.is_nil((json.encode(value):find("SECRET-BROKEN", 1, true)))
                    end
                    test.eq(rest.metadata.outcome, "invalid_arguments")
                    test.eq(live.outcome, "invalid_arguments")
                    if level == "none" then test.is_nil(live.error)
                    elseif level == "summary" then test.eq(live.error, "The tool failed")
                    else test.contains(live.error, "Failed to parse arguments:") end
                    test.contains(row.metadata.result, "Failed to parse arguments:")
                end
            end
        end)

        it("masks structured executor errors without flattening their fields", function()
            policy._tool = function() return { meta = { display = { sensitive = { result = { "/message" } } } } } end
            for _, level in ipairs({ "none", "summary", "full" }) do
                local ctx = fx.new_ctx({ protected = false })
                ctx.config.call_details = { error = level, result = "full" }
                local op = fx.round(ctx, { { id = "failed", registry_id = fx.PLAIN } })
                op.caller.execute = function(_, _, tools)
                    return { failed = { error = { message = "SECRET-FAILURE", code = "safe" }, tool_call = tools.failed } }
                end
                local _, err = message_handlers.process_tools(ctx, op)
                test.is_nil(err)
                local row = fx.row(op.call_message_ids.failed)
                test.eq(type(row.metadata.result), "table")
                test.eq(row.metadata.result.message, "SECRET-FAILURE", "replay keeps the original")
                test.eq(row.metadata.model_error_text, "SECRET-FAILURE")
                local rest, live = projection.row(row, ctx.config), projection.event("function_error", row, ctx.config)
                for _, value in ipairs({ rest, live }) do
                    test.is_nil((json.encode(value):find("model_error_text", 1, true)), level)
                end
                test.is_nil((json.encode({ rest, live }):find("SECRET-FAILURE", 1, true)))
                if level == "full" then
                    test.eq(rest.metadata.result.message, masks.HIDDEN)
                    test.eq(rest.details.error.preview.value.message, masks.HIDDEN)
                    test.eq(assert(json.decode(live.error)).message, masks.HIDDEN)
                elseif level == "summary" then test.eq(live.error, "The tool failed")
                else test.is_nil(live.error) end
            end
        end)

        it("hides model error text at REST and live event boundaries at every error level", function()
            for _, level in ipairs({ "none", "summary", "full" }) do
                local config = { call_details = { error = level } }
                local session_id = fx.new_session({ config = config })
                local row = stored("call_error_full", fixture("call_error_full"))
                row.session_id, row.message_id = session_id, uuid.v7()
                row.metadata.result = { message = "Record not found", code = 404 }
                row.metadata.model_error_text = "SECRET-MODEL-ERROR"
                assert(message_repo.create(row.message_id, session_id, row.type, row.data, row.metadata))

                local original_http = session_messages._http
                local body: any = nil
                session_messages._http = {
                    request = function() return { query = function(_, key)
                        if key == "session_id" then return session_id end
                        return nil
                    end } end,
                    response = function() return {
                        set_header = function() end, set_status = function() end, set_content_type = function() end,
                        write_json = function(_, value) body = value end,
                    } end,
                }
                local ok, err = pcall(session_messages.handler)
                session_messages._http = original_http
                test.eq(ok, true, tostring(err))
                test.eq(#body.messages, 1)
                test.eq(body.messages[1].details.error.level, level)

                local sender, sent = upstream.new(session_id), {}
                sender._send_message = function(_, _, value) sent[#sent + 1] = value; return true end
                sender:send_message_update(row.metadata.call_id, "function_error", { message_id = row.message_id })
                test.eq(#sent, 1)
                test.eq(sent[1].type, "function_error")
                test.eq(sent[1].details.error.level, level)
                for _, value in ipairs({ body, sent[1] }) do
                    local encoded = json.encode(value)
                    test.is_nil((encoded:find("model_error_text", 1, true)), level)
                    test.is_nil((encoded:find("SECRET-MODEL-ERROR", 1, true)), level)
                end
            end
        end)

        it("strips checkpoint fields from every row type and latest message", function()
            local internal = { checkpoint_summary = "SECRET-CHECKPOINT", checkpoint_reason = "SECRET-CHECKPOINT",
                checkpoint_id = "SECRET-CHECKPOINT", checkpoint_tokens = 42, checkpoint_source = "SECRET-CHECKPOINT",
                checkpoint_binding_metadata = { secret = "SECRET-CHECKPOINT" }, checkpoint_binding_errors = { "SECRET-CHECKPOINT" },
                trigger_tokens = 42, checkpoint_generated_at = "SECRET-CHECKPOINT", provider_metadata = "SECRET-CHECKPOINT" }
            for _, kind in ipairs({ "user", "system", "artifact", "form", "developer", "model_change", "agent_change", "unknown", "assistant", "function", "delegation" }) do
                local row = { type = kind, data = "{}", metadata = masks.copy(internal) }
                row.metadata.file_uuids = { "file" }
                row.metadata.context_attachments = { { kind = "wippy.attention", version = 1 } }
                row.metadata.input = { mode = "steering" }
                row.metadata.session_form = { pending = true }
                row.metadata.system_action, row.metadata.to_model = "model_change", "model"
                local projected = projection.row(row, {})
                for key in pairs(internal) do test.is_nil(projected.metadata[key], kind .. ":" .. key) end
                if kind == "user" then
                    test.eq(projected.metadata.file_uuids[1], "file")
                    test.eq(projected.metadata.context_attachments[1].kind, "wippy.attention")
                    test.eq(projected.metadata.input.mode, "steering")
                    test.eq(projected.metadata.session_form.pending, true)
                elseif kind == "system" then test.eq(projected.metadata.to_model, "model") end
                local latest = projection.history_summary({ list_by_session = function()
                    return { messages = { row }, has_more = false }
                end }, "session", {})
                test.is_nil((json.encode(latest):find("SECRET-CHECKPOINT", 1, true)))
                test.eq(row.metadata.checkpoint_summary, "SECRET-CHECKPOINT", "storage is unchanged")
            end
        end)

        it("keeps the reply, source and error code of a stored turn failure and drops its internal fields", function()
            local meta = { system_action = "turn_failed", response_id = "reply-1", source_id = "ask-1",
                error_code = "PROVIDER_ERROR", error_details = { internal = "SECRET-DETAIL" },
                error_data = { kind = "SECRET-KIND", provider_failure = { code = "rate_limited", next_step = "retry_later",
                    message = "The model provider's request limit is reached." } },
                memory_recall_error = "SECRET-RECALL" }
            local projected = projection.row({ type = "system", data = "Turn failed: Provider unavailable",
                metadata = masks.copy(meta) }, {})
            test.eq(projected.metadata.system_action, "turn_failed")
            test.eq(projected.metadata.response_id, "reply-1")
            test.eq(projected.metadata.source_id, "ask-1")
            test.eq(projected.metadata.error_code, "PROVIDER_ERROR")
            test.eq(projected.metadata.provider_failure.code, "rate_limited")
            test.eq(projected.metadata.provider_failure.next_step, "retry_later")
            test.eq(projected.metadata.provider_failure.message, "The model provider's request limit is reached.")
            test.is_nil((json.encode(projected):find("SECRET-", 1, true)))
            for _, case in ipairs({ { type = "user", action = "turn_failed" }, { type = "system", action = "turn_limit" } }) do
                local other = masks.copy(meta)
                other.system_action = case.action
                local row = projection.row({ type = case.type, data = "text", metadata = other }, {})
                test.is_nil(row.metadata.response_id, case.type .. ":" .. case.action)
                test.is_nil(row.metadata.source_id, case.type .. ":" .. case.action)
                test.is_nil(row.metadata.error_code, case.type .. ":" .. case.action)
                test.is_nil(row.metadata.provider_failure, case.type .. ":" .. case.action)
            end
        end)

        it("redacts both legacy repeat-stop notices in messages and latest_message without rewriting storage", function()
            local session_id = fx.new_session({ config = {} })
            local saved_messages_http, saved_session_http = session_messages._http, get_session._http
            local history: any = nil
            local latest: any = nil
            local function http_for(write)
                return { request = function() return { query = function(_, key)
                    if key == "session_id" then return session_id end
                    return nil
                end } end, response = function() return { set_header = function() end, set_status = function() end,
                    set_content_type = function() end, write_json = function(_, body) write(body) end } end }
            end
            local ok, err = pcall(function()
                session_messages._http = http_for(function(body) history = body end)
                get_session._http = http_for(function(body) latest = body.latest_message end)
                for _, detail in ipairs({
                    "the same tool round (PRIVATE-LOOP-TOOL) repeated 3 times in a row with identical arguments (limit 3).",
                    "the same failed action (PRIVATE-LOOP-TOOL) repeated 3 rounds without successful progress (limit 3).",
                }) do
                    for _, kind in ipairs({ "system", "developer" }) do
                        local text = kind == "system" and "Turn stopped: " .. detail
                            or "The previous turn was stopped by the session: " .. detail .. " Do not resume that loop."
                        local id = uuid.v7()
                        assert(message_repo.create(id, session_id, kind, text, { system_action = "turn_limit" }))
                        session_messages.handler()
                        get_session.handler()
                        test.is_true(history.success)
                        test.eq(latest.message_id, id)
                        test.is_nil((json.encode(history):find("PRIVATE-LOOP-TOOL", 1, true)))
                        test.is_nil((json.encode(latest):find("PRIVATE-LOOP-TOOL", 1, true)))
                        test.eq(fx.row(id).data, text, "the stored model notice stays intact")
                    end
                end
                local ordinary = projection.row({ type = "user", data = "the same tool round (PRIVATE-LOOP-TOOL) repeated" }, {})
                test.contains(ordinary.data, "PRIVATE-LOOP-TOOL", "user text is unchanged")
            end)
            session_messages._http, get_session._http = saved_messages_http, saved_session_http
            if not ok then error(err) end
        end)

        it("keeps public batch peers with generated names and no llm_alias", function()
            local entry = registry.get("app.details:archive-invoice-generated")
            test.is_nil(entry.meta.llm_alias)
            test.is_true(policy.public_name("archive_invoice_generated"))
            local row, config = stored("call_not_approved_full", fixture("call_not_approved_full"))
            row.metadata.approval.display.batch_peers = { "archive_invoice_generated" }
            equal(projection.rows({ row }, config)[1].metadata.approval.display.batch_peers, { "archive_invoice_generated" })
        end)

        it("drops private batch peers with generated names and no llm_alias", function()
            local entry = registry.get("app.details:private-peer-generated")
            test.is_nil(entry.meta.llm_alias)
            test.is_false(policy.public_name("private_peer_generated"))
            local row, config = stored("call_not_approved_full", fixture("call_not_approved_full"))
            row.metadata.approval.display.batch_peers = { "private_peer_generated" }
            equal(projection.rows({ row }, config)[1].metadata.approval.display.batch_peers, {})
        end)

        it("keeps only known public batch peers on pages without private rows", function()
            local row, config = stored("call_not_approved_full", fixture("call_not_approved_full"))
            row.metadata.approval.display.batch_peers = { "removed_private_tool", "private_peer", "archive_invoice" }
            local page = projection.rows({ row }, config)
            equal(page[1].metadata.approval.display.batch_peers, { "archive_invoice" })
            test.is_nil((json.encode(page):find("removed_private_tool", 1, true)))
        end)

        it("keeps registry restrictions after control replaces active traits with an empty list", function()
            policy._agent = nil
            local ctx: any = {
                config = { agent_id = "app.details:restricted_agent", active_traits = {} },
                agent_ctx = {
                    set_active_traits = function() return true end,
                    get_current_agent = function() return { id = "app.details:restricted_agent" } end,
                },
                reader = { state = function() return { config = {} } end, reset = function() return true end },
                writer = { update_meta = function() return true end },
            }
            test.eq(policy.stamp(ctx.config, ctx.config.agent_id, "tool", {}).arguments, "none")
            local result, err = control_handlers.control_config(ctx, { config_changes = { traits = {} } })
            test.is_nil(err)
            test.eq(result.completed, true)
            test.eq(#ctx.config.active_traits, 0)
            local stamp = policy.stamp(ctx.config, ctx.config.agent_id, "tool", {})
            -- A tool stamp has no thinking part; thinking has its own assistant stamp.
            for _, part in ipairs(policy.TOOL_PARTS) do test.eq(stamp[part], "none", part) end
            test.is_nil(stamp.thinking)
        end)

        it("allows active traits only to lower the registry ceiling", function()
            policy._agent = function() return {} end
            local traits = { { id = policy.TRAIT_ID, context = { result = "none" } } }
            test.eq(policy.stamp({ active_traits = traits }, "agent", "tool", {}).result, "none")
        end)

        it("masks map schemas and fails closed for unsupported marked applicators at every projection", function()
            local cases = {
                { schema = { properties = { credentials = { additionalProperties = {
                    properties = { token = { writeOnly = true } } } } } }, valid = true },
                { schema = { properties = { credentials = { patternProperties = {
                    ["^account"] = { properties = { token = { writeOnly = true } } } } } } }, valid = false },
            }
            for _, keyword in ipairs({ "if", "then", "else", "dependentSchemas", "unevaluatedProperties", "not", "contains", "propertyNames", "unevaluatedItems" }) do
                cases[#cases + 1] = { schema = { [keyword] = { properties = { token = { writeOnly = true } } } }, valid = false }
            end
            for _, case in ipairs(cases) do
                local args = { credentials = { account = { token = "SECRET-MAP", name = "visible" } } }
                policy._tool = function() return { meta = { input_schema = case.schema } } end
                local paths, valid = masks.schema(case.schema, args)
                test.eq(valid, case.valid)
                if valid then equal(paths, { "/credentials/account/token" }) end
                local expected = fixture("call_pending_approval_none")
                local row, config = stored("call_pending_approval_none", expected)
                config.call_details = { arguments = "full", result = "full", error = "full", timing = "full" }
                row.data = json.encode(args)
                row.metadata.details = policy.stamp(config, row.metadata.agent_id, row.metadata.registry_id, args)
                local rest = projection.row(row, config)
                local live = projection.event("function_call", row, config)
                for _, projected in ipairs({ rest, live }) do
                    test.is_nil((json.encode(projected):find("SECRET-MAP", 1, true)))
                    test.eq(projected.details.arguments.level, valid and "full" or "none")
                end
                test.is_nil((json.encode(rest.metadata.approval.display):find("SECRET-MAP", 1, true)))
                if valid then
                    test.eq(assert(json.decode(rest.data)).credentials.account.token, masks.HIDDEN)
                    test.eq(rest.metadata.approval.display.arguments.credentials.account.token, masks.HIDDEN)
                else
                    test.eq(rest.metadata.approval.display.arguments, masks.HIDDEN)
                end
            end
        end)

        it("resolves every four-layer combination for every part", function()
            local levels = { "none", "summary", "full" }
            for _, part in ipairs(policy.PARTS) do
                for a, app in ipairs(levels) do for b, agent in ipairs(levels) do
                    for c, display in ipairs(levels) do for d, session in ipairs(levels) do
                        local out = policy.resolve(app, { [part] = agent }, { [part] = display }, { [part] = session }, "tool")
                        test.eq(out[part], levels[math.min(a, b, c, d)])
                    end end
                end end
            end
        end)

        it("reads invalid values restrictively and supports app booleans", function()
            for _, value in ipairs({ "FULL", "invalid", 3, {}, "" }) do test.eq(consts.normalize_tool_details(value), "none") end
            test.eq(consts.normalize_tool_details(nil), "none")
            for _, value in ipairs({ true, "true" }) do test.eq(consts.normalize_tool_details(value), "full") end
            for _, value in ipairs({ false, "false" }) do test.eq(consts.normalize_tool_details(value), "none") end
            test.eq(policy.resolve("full", false, {}, {}, "tool").result, "none")
            test.eq(policy.resolve("full", {}, { result = "bad" }, {}, "tool").result, "none")
            test.eq(policy.resolve("full", {}, {}, { result = false }, "tool").result, "none")
            test.eq(policy.trait({ { id = policy.TRAIT_ID, context = { result = "bad" } } }), false)
            test.eq(policy.resolve("full", { tools = { tool = { arguments = "summary" } } }, {}, {}, "tool").arguments, "summary")
        end)

        it("keeps the write-time ceiling when the app rises", function()
            local row, config = stored("call_success_full_masked", fixture("call_success_full_masked"))
            row.metadata.details.arguments = "none"
            test.eq(projection.row(row, config).data, NULL)
            for _, stamp in ipairs({ {}, { v = 2 }, { v = 1, arguments = "full" } }) do
                row.metadata.details = stamp
                test.eq(projection.row(row, config).data, NULL)
            end
        end)

        it("keeps saved masks after the schema mark is removed", function()
            local row, config = stored("call_success_full_masked", fixture("call_success_full_masked"))
            policy._tool = function() return {} end
            local out = projection.row(row, config)
            test.is_nil(((json.encode(out) or ""):find("SECRET", 1, true)))
            test.eq(assert(json.decode(out.data)).api_key, masks.HIDDEN)
        end)

        it("masks every marked array item, also after a hole a JSON null left", function()
            local holed = json.decode('{"tokens":[null,"SECRET-ARGUMENT"]}')
            local paths, valid = masks.schema({ properties = { tokens = { items = { writeOnly = true } } } }, holed)
            test.eq(valid, true)
            equal(paths, { "/tokens/1" })
            local item = { name = "rotate", row_type = "function", frozen = {
                args = holed, display_args = assert(masks.decode('{"tokens":[null,"SECRET-ARGUMENT"]}')),
                identity = { registry_id = "app.tools:rotate" }, title = "Rotate", description = "",
                summary_template = "Rotate {tokens.1} after {tokens.0}",
            } }
            policy._tool = function() return { meta = { input_schema = { type = "object",
                properties = { tokens = { type = "array", items = { writeOnly = true } } } } } } end
            local live = gate.display_for(item, { item }, "Agent")
            test.eq(live.summary, "Rotate [hidden: sensitive] after [hidden: sensitive]")
            test.is_nil(((json.encode(live) or ""):find("SECRET", 1, true)))
        end)

        it("masks nested schema arrays and JSON Pointer escapes before every preview", function()
            local value = { rows = { { password = "secret" }, { password = "secret2" } }, ["a/b~c"] = false }
            local paths, valid = masks.schema({ properties = { rows = { items = { properties = { password = { writeOnly = true } } } } } }, value)
            test.eq(valid, true)
            paths = masks.union(paths, { "/a~1b~0c" })
            local out, matched = masks.apply(value, paths)
            equal(matched, { "/a~1b~0c", "/rows/0/password", "/rows/1/password" })
            test.eq(out.rows[2].password, masks.HIDDEN)
            test.eq(out["a/b~c"], masks.HIDDEN)
            test.eq(value.rows[1].password, "secret")
            test.eq(masks.apply(value, { "" }), masks.HIDDEN)
            test.eq(masks.valid({ "/bad~2escape" }), false)
            test.eq(masks.valid({ [2] = "/x" }), false)
            local built = preview.build({ secret = string.rep("x", 20000) }, { "/secret" })
            test.eq(built.arguments.secret, masks.HIDDEN)
            test.eq(#built.cut, 0)
        end)

        it("preserves and masks captured JSON null members", function()
            local value = assert(masks.decode('{"password":null,"nested":[null,{"token":null}]}'))
            local masked, matched = masks.apply(value, { "/password", "/nested/1/token" })
            equal(matched, { "/nested/1/token", "/password" })
            test.eq(masked.password, masks.HIDDEN)
            test.eq(masked.nested[2].token, masks.HIDDEN)
            test.eq(masked.nested[1], NULL)
            test.contains(json.encode(masked), "null")
            test.eq(masks.decode('"null"'), "null")
        end)

        it("drops provider internals and unknown metadata aliases", function()
            local row, config = stored("call_success_full_masked", fixture("call_success_full_masked"))
            row.metadata_json = json.encode(row.metadata)
            row.raw_metadata = row.metadata_json
            local call = projection.row(row, config)
            for _, key in ipairs({ "details", "thinking_blocks", "signatures", "reasoning_details", "provider_metadata",
                "control_operations", "prefix_fingerprint", "checkpoint_summary", "unknown_future_internal" }) do
                test.is_nil(call.metadata[key], key)
            end
            test.is_nil(call.metadata_json)
            test.is_nil(call.raw_metadata)
            local assistant = projection.row({ type = "assistant", data = "answer", metadata = row.metadata }, config)
            test.is_nil(assistant.metadata.unknown_future_internal)
            local other = projection.row({ type = "user", data = "question", metadata = { context_attachments = { "keep" } } }, config)
            equal(other.metadata.context_attachments, { "keep" })
        end)

        it("never copies failure text through result full when error is none", function()
            local row, config = stored("call_result_full_error_none", fixture("call_result_full_error_none"))
            local out = projection.row(row, config)
            test.is_nil((json.encode(out):find("SECRET%-FAILURE")))
            test.is_nil((json.encode(projection.event("function_error", row, config)):find("SECRET%-FAILURE")))
        end)

        it("reads a tool's privacy once across all pages of one history request", function()
            local saved_schema, saved_get = tool_meta._schema, tool_meta._registry_get
            local schema_calls, registry_calls, pages = 0, 0, 0
            tool_meta._schema = function() schema_calls = schema_calls + 1; return nil end
            tool_meta._registry_get = function()
                registry_calls = registry_calls + 1
                return { id = "app.tools:lookup_invoice", meta = { type = "tool" } }
            end
            local repo = { list_by_session = function(_, limit, cursor)
                pages = pages + 1
                test.eq(limit, 500)
                test.eq(cursor, pages == 1 and "" or "m500")
                local rows = {}
                for index = 1, pages == 1 and 500 or 1 do
                    rows[index] = { message_id = "m" .. index, session_id = "s1", type = "function",
                        date = "2026-11-25T10:15:00Z", data = "{}",
                        metadata = { call_id = "c" .. index, function_name = "lookup_invoice",
                            registry_id = "app.tools:lookup_invoice", status = "success", result = "ok" } }
                end
                return { messages = rows, has_more = pages == 1, next_cursor = "m500" }
            end }
            local ok, latest, count, err = pcall(projection.history_summary, repo, "s1", {})
            tool_meta._schema, tool_meta._registry_get = saved_schema, saved_get
            test.is_true(ok, tostring(latest))
            test.is_nil(err)
            test.not_nil(latest)
            test.eq(count, 501)
            test.eq(pages, 2)
            test.eq(schema_calls, 1)
            test.eq(registry_calls, 1)
        end)

        it("shares privacy and peer lookups across three HTTP history pages and pending inputs", function()
            local saved_http, saved_repo, saved_sessions = session_messages._http, session_messages._message_repo, session_messages._session_repo
            local saved_get, saved_schema = tool_meta._registry_get, tool_meta._schema
            local pages, scans, reads = 0, 0, {}
            local response: any = nil
            local private_id, peer_id = "app.details:private-peer-generated", "app.details:archive_invoice"
            local function call(id, index, kind, private)
                return { message_id = "m" .. index, type = kind or "function", data = "{}", metadata = {
                    registry_id = id, private = private, function_name = id,
                    approval = { display = { batch_peers = { "archive_invoice", "archive_invoice" },
                        approve_all_scope = { scope = "tool", covered_count = 1,
                            covered = { { approval_id = "public-approval" } },
                            tools = { { registry_id = peer_id, fingerprint = "fingerprint" } } },
                    } },
                } }
            end
            local ok, err = pcall(function()
                policy._tool = nil
                tool_meta._schema = function() return nil end
                tool_meta._registry_get = function(id)
                    reads[id] = (reads[id] or 0) + 1
                    return { id = id, meta = { private = id == private_id } }
                end
                session_messages._http = {
                    request = function() return { query = function(_, key)
                        if key == "session_id" then return "s1" end
                        return nil
                    end } end,
                    response = function() return { set_header = function() end, set_status = function() end,
                        set_content_type = function() end, write_json = function(_, value) response = value end } end,
                }
                session_messages._session_repo = { get = function() return { user_id = security.actor():id(), config = {} } end }
                session_messages._message_repo = {
                    list_by_session = function(_, _, cursor, _, privacy_only)
                        local index = cursor == "" and 1 or (tonumber(cursor:match("%d+$")) or 0) + 1
                        if privacy_only then scans = scans + 1
                        else
                            pages = pages + 1
                            test.eq(cursor, pages == 1 and "" or "page-" .. (pages - 1))
                        end
                        local rows = { call(private_id, index .. "a"), call(private_id, index .. "b"),
                            call(private_id, index .. "c", "private_function"), call(private_id, index .. "d", "function", true) }
                        if index == 3 then
                            rows[#rows + 1] = call("public-tool", "public1")
                            rows[#rows + 1] = call("public-tool", "public2")
                            rows[#rows + 1] = call("delegated-agent", "delegate", "delegation")
                        end
                        return { messages = rows, has_more = index < 3, next_cursor = "page-" .. index }
                    end,
                    list_pending_inputs = function() return { call(private_id, "pending"), call("public-tool", "pending-public") } end,
                }
                session_messages.handler()
                test.is_true(response.success)
                test.eq(pages, 3)
                test.eq(scans, 0)
                test.eq(#response.messages, 3)
                test.eq(#response.pending_inputs, 1)
                test.eq(reads[private_id], 1, "one privacy lookup across all three pages")
                test.eq(reads[peer_id], 1, "one lookup for repeated batch peer names")
                test.is_nil((json.encode(response):find(private_id, 1, true)))
            end)
            session_messages._http, session_messages._message_repo, session_messages._session_repo = saved_http, saved_repo, saved_sessions
            tool_meta._registry_get, tool_meta._schema = saved_get, saved_schema
            if not ok then error(err) end
        end)

        it("reads the trait list of an agent supplied by the resolver contract", function()
            local saved_agent, saved_spec = policy._agent, policy._get_raw_spec
            policy._agent = nil
            policy._get_raw_spec = function(agent_id)
                if agent_id == "user_agent:resolver" then
                    return { id = agent_id, traits = { { id = policy.TRAIT_ID, context = { level = "full" } } } }, nil
                end
                return nil, "not found"
            end
            local ok, err = pcall(function()
                local traits = policy.agent({}, "user_agent:resolver")
                test.eq(traits[1].id, policy.TRAIT_ID)
                test.is_false(policy.agent({}, "user_agent:missing"))
            end)
            policy._agent, policy._get_raw_spec = saved_agent, saved_spec
            if not ok then error(err) end
        end)

        it("bounds removed-agent history diagnostics and reports suppression counts", function()
            local saved_emit, saved_now = limited_log.emit, limited_log._now
            local lines, now = {}, 1000
            local sink = { warn = function(_, message, fields) lines[#lines + 1] = { message = message, fields = fields } end }
            local ok, err = pcall(function()
                limited_log.reset()
                limited_log._now = function() return now end
                limited_log.emit = function(_, ...) return saved_emit(sink, ...) end
                policy._agent = nil
                policy._app = function() return "none" end
                local rows = {}
                for index = 1, 250 do rows[index] = { message_id = "m" .. index, type = "function", data = "{}",
                    metadata = { agent_id = "app.details:removed-agent", registry_id = "public-tool", result = "PRIVATE-RESULT", status = "success",
                        details = { v = 1, policy_revision = 1, arguments = "full", result = "full", error = "full", timing = "full",
                            masks = { arguments = {}, result = {} } },
                    } } end
                local repo = { list_by_session = function() return { messages = rows, has_more = false } end }
                local latest, count, read_err = projection.history_summary(repo, "s1", {})
                test.is_nil(read_err)
                test.eq(count, 250)
                test.eq(latest.details.result.level, "none")
                test.is_nil((json.encode(latest):find("PRIVATE-RESULT", 1, true)))
                -- A full history page still evaluates each projected row;
                -- verify its repeated diagnostics use the shared limiter.
                projection.rows(rows, {})
                test.eq(#lines, 2, "one line each for the unreadable agent and invalid trait")
                now = now + 60
                projection.row(rows[1], {})
                test.eq(#lines, 4)
                local reasons = {}
                for index = 3, 4 do
                    local fields = lines[index].fields
                    test.eq(fields.agent_id, "app.details:removed-agent")
                    test.eq(fields.tool_id, "public-tool")
                    test.is_true(fields.suppressed >= 249)
                    reasons[fields.reason] = true
                end
                test.is_true(reasons.agent_unreadable)
                test.is_true(reasons.invalid_trait)
            end)
            limited_log.emit, limited_log._now = saved_emit, saved_now
            limited_log.reset()
            if not ok then error(err) end
        end)

        it("reads a tool's privacy once per history request for rows that share the tool", function()
            local saved_schema, saved_get = tool_meta._schema, tool_meta._registry_get
            local schema_calls, registry_calls = 0, 0
            tool_meta._schema = function() schema_calls = schema_calls + 1; return nil end
            tool_meta._registry_get = function()
                registry_calls = registry_calls + 1
                return { id = "app.tools:lookup_invoice", meta = { type = "tool" } }
            end
            local rows = {}
            for index = 1, 10 do
                rows[index] = { message_id = "m" .. index, session_id = "s1", type = "function",
                    date = "2026-11-25T10:15:00Z", data = "{}",
                    metadata = { call_id = "c" .. index, function_name = "lookup_invoice",
                        registry_id = "app.tools:lookup_invoice", status = "success", result = "ok" } }
            end
            local ok, out = pcall(projection.rows, rows, { details_revision = 1, call_details = {} })
            tool_meta._schema, tool_meta._registry_get = saved_schema, saved_get
            assert(ok, out)
            test.eq(#out, 10)
            test.eq(schema_calls, 1)
            test.eq(registry_calls, 1)
            -- A row whose own metadata is private is never taken from the cache.
            rows[11] = { message_id = "m11", session_id = "s1", type = "function", date = "2026-11-25T10:15:00Z",
                data = "{}", metadata = { call_id = "c11", function_name = "lookup_invoice",
                    registry_id = "app.tools:lookup_invoice", status = "success", result = "ok", private = true } }
            test.eq(#projection.rows(rows, { details_revision = 1, call_details = {} }), 10)
        end)

        for _, reason in ipairs({ "expired", "denied", "superseded", "stopped" }) do
            it("E06 FR-021 excludes the model instruction from every client payload for " .. reason, function()
                local row, config = stored("call_not_approved_full", fixture("call_not_approved_full"))
                local sentinel = "B10_MODEL_INSTRUCTION_" .. reason
                row.metadata.result = { executed = false, reason = reason,
                    instruction = sentinel .. ": continue without this tool." }
                for _, kind in ipairs({ "function_call", "function_error", "function_success", "tool_approval" }) do
                    local live = projection.event(kind, row, config)
                    if kind == "function_error" then
                        test.not_nil(live)
                        test.eq(live.outcome, "not_approved")
                        test.is_nil(live.error)
                    end
                    test.is_nil((json.encode(live):find(sentinel, 1, true)), kind)
                end
                local history = projection.rows({ row }, config)
                test.eq(#history, 1)
                test.is_nil((json.encode(history):find(sentinel, 1, true)), "full history payload")
                test.contains(row.metadata.result.instruction, sentinel, "the stored model instruction is intact")
            end)
        end

        it("E06 FR-021 excludes the model instruction of a call that Stop settled while its card waited", function()
            -- Stop closes the batch with status and outcome cancelled and the
            -- structured not-run result (events.not_run_settlement).
            local row, config = stored("call_not_approved_full", fixture("call_not_approved_full"))
            local sentinel = "B11_MODEL_INSTRUCTION_stopped"
            row.metadata.status, row.metadata.outcome = "cancelled", "cancelled"
            row.metadata.result = { executed = false, reason = "stopped", instruction = sentinel .. ": the user stopped." }
            for _, kind in ipairs({ "function_call", "function_error", "function_success", "tool_approval" }) do
                local live = projection.event(kind, row, config)
                if kind == "function_error" then
                    test.not_nil(live)
                    test.eq(live.outcome, "cancelled")
                    test.is_nil(live.error)
                end
                test.is_nil((json.encode(live):find(sentinel, 1, true)), kind)
            end
            test.is_nil((json.encode(projection.rows({ row }, config)):find(sentinel, 1, true)), "full history payload")
        end)

        it("omits decided arguments but rebuilds the summary", function()
            local row, config = stored("call_not_approved_summary", fixture("call_not_approved_summary"))
            local display = projection.row(row, config).metadata.approval.display
            test.not_nil(display.summary)
            test.is_nil(display.arguments)
            test.is_nil(display.cut)
            test.is_nil(display.numbers)
            test.is_nil(display.unknown_internal)
        end)

        it("filters private rows events and every batch peer name", function()
            policy._tool = function(id) if id == "private" then return { meta = { private = true } } end; return tool() end
            local row, config = stored("call_not_approved_summary", fixture("call_not_approved_summary"))
            local private = { type = "private_function", message_id = "private-row", data = "secret", metadata = { function_name = "private_peer", registry_id = "private" } }
            test.eq(#projection.rows({ private }, config), 0)
            test.is_nil(projection.event("function_call", private, config))
            local visible = projection.rows({ private, row }, config)
            test.eq(#visible, 1)
            equal(visible[1].metadata.approval.display.batch_peers, { "archive_invoice" })
            private.metadata.approval = masks.copy(row.metadata.approval)
            test.is_nil(projection.row(private, config), "private approvals have no public exception")
            test.is_nil(projection.event("function_error", private, config))
        end)

        it("removes private peers when the approval gate builds a public card", function()
            local public = { name = "public", row_type = "function", frozen = {
                args = { api_key = "secret", invoice_id = "inv_42" },
                display_args = { api_key = "secret", invoice_id = "inv_42" },
                identity = { registry_id = "public" }, title = "Public", description = "",
            } }
            local private = { name = "private_peer", row_type = "private_function" }
            local other = { name = "other_public", row_type = "function" }
            equal(gate.display_for(public, { public, private, other }, "Agent").batch_peers, { "other_public" })
        end)

        it("shows the tool's sentence and note on the live card and the same text after a reload", function()
            local template = "Delete invoice {invoice_id} with key {api_key}"
            local item = { name = "delete_invoice", row_type = "function", frozen = {
                args = { api_key = "SECRET-ARGUMENT", invoice_id = "inv_42" },
                display_args = { api_key = "SECRET-ARGUMENT", invoice_id = "inv_42" },
                identity = { registry_id = "app.tools:delete_invoice" }, title = "Delete invoice",
                description = "Deleting cannot be undone.", summary_template = template,
            } }
            local live = gate.display_for(item, { item }, "Billing agent")
            test.eq(live.summary, "Delete invoice inv_42 with key [hidden: sensitive]")
            test.eq(live.description, "Deleting cannot be undone.")
            test.eq(live.summary_template, template)

            local row, config = stored("call_pending_approval_none", fixture("call_pending_approval_none"))
            row.metadata.approval.display = masks.copy(live)
            local reloaded = projection.row(row, config).metadata.approval.display
            test.eq(reloaded.summary, live.summary, "a reload renders the stored template again")
            test.eq(reloaded.description, "Deleting cannot be undone.")
            test.is_nil(reloaded.summary_template, "the template is stored, never projected")
            test.is_nil((json.encode(reloaded):find("SECRET-ARGUMENT", 1, true)))
        end)

        it("shows the stored name again after a reload and never sends the names on their own", function()
            local args = { api_key = "SECRET-ARGUMENT", invoice_id = "inv_42" }
            local item = { name = "delete_invoice", row_type = "function", frozen = {
                args = args, display_args = args, identity = { registry_id = "app.tools:delete_invoice" },
                title = "Delete invoice", description = "", summary_template = "Delete invoice {invoice_id:name}",
                names = { invoice_id = "March, ACME" },
            } }
            local live = gate.display_for(item, { item }, "Agent")
            test.eq(live.summary, "Delete invoice \u{201C}March, ACME\u{201D}")
            test.is_nil(events.public_display(live).names)
            local row, config = stored("call_pending_approval_none", fixture("call_pending_approval_none"))
            row.metadata.approval.display = masks.copy(live)
            local reloaded = projection.row(row, config).metadata.approval.display
            test.eq(reloaded.summary, live.summary)
            test.is_nil(reloaded.names)
        end)

        it("keeps the automatic line for a tool without a sentence and for a malformed sentence", function()
            local args = { api_key = "SECRET-ARGUMENT", invoice_id = "inv_42" }
            local item = { name = "lookup_invoice", row_type = "function", frozen = {
                args = args, display_args = args,
                identity = { registry_id = "app.tools:lookup_invoice" }, title = "Lookup invoice",
                description = "Reads an invoice.",
            } }
            local plain = gate.display_for(item, { item }, "Agent")
            local automatic = preview.build(args, { "/api_key" }).summary
            test.eq(plain.summary, automatic)
            test.is_nil(plain.summary_template)
            item.frozen.summary_template = "Invoice {invoice_id"
            local malformed = gate.display_for(item, { item }, "Agent")
            test.eq(malformed.summary, automatic)
            local row, config = stored("call_pending_approval_none", fixture("call_pending_approval_none"))
            row.metadata.approval.display = masks.copy(malformed)
            test.eq(projection.row(row, config).metadata.approval.display.summary, automatic)
        end)

        it("removes private references from saved bulk approval scopes and offers", function()
            policy._tool = function(id)
                if id == "private" then return { meta = { private = true } } end
                return tool()
            end
            local row, config = stored("call_pending_approval_none", fixture("call_pending_approval_none"))
            row.metadata.approval.offered = { decisions = { "approve", "approve_all", "deny" },
                approve_all = { scope = "session", covers = { "public-approval", "private-approval" } } }
            row.metadata.approval.display.approve_all_scope = { scope = "session", covered_count = 2,
                tools = { { registry_id = "private", title = "private_peer" } },
                covered = { { approval_id = "private-approval", title = "private_peer" } } }
            local public = projection.row(row, config)
            test.is_nil(public.metadata.approval.display.approve_all_scope)
            test.eq(public.metadata.approval.offered.approve_all, NULL)
            equal(public.metadata.approval.offered.decisions, { "approve", "deny" })
            test.is_nil((json.encode(public):find("private-approval", 1, true)))
            test.is_nil((json.encode(public):find("private_peer", 1, true)))
        end)

        it("offers public bulk scope while omitting private calls and tools", function()
            policy._tool = function(id)
                if id == fx.PRIVATE then return { meta = { private = true } } end
                return tool()
            end
            local ctx = fx.new_ctx({ live = 1, policy = { require = "all", approve_all = "session" } })
            local op, batch = fx.round(ctx, {
                { id = "public", registry_id = fx.MARKED, args = { customer_id = "c_1" } },
                { id = "private", registry_id = fx.PRIVATE, type = consts.MSG_TYPE.PRIVATE_FUNCTION, args = {} },
            })
            local handle = fx.start(ctx, op)
            local checked, failure = pcall(function()
                fx.pending(ctx, batch.batch_id, 1)
                local records = fx.records_by_call(ctx.session_id, batch.batch_id)
                test.is_nil(records.private)
                for _, record in pairs(records) do
                    test.not_nil(record.offered.approve_all)
                    test.eq(record.display.approve_all_scope.covered_count, 1)
                    for _, item in ipairs(record.display.approve_all_scope.tools) do
                        test.is_true(item.registry_id ~= fx.PRIVATE)
                    end
                    equal(record.offered.decisions, { "approve", "approve_all", "deny" })
                end
            end)
            fx.stop(ctx)
            local _, err = fx.finish(handle)
            test.is_nil(err)
            assert(checked, failure)
        end)

        it("hides invalid sensitive definitions even in a pending approval", function()
            local row, config = stored("call_pending_approval_none", fixture("call_pending_approval_none"))
            policy._tool = function() return { meta = { display = { sensitive = { arguments = { "/bad~2" } } } } } end
            local out = projection.row(row, config)
            test.eq(out.metadata.approval.display.arguments, masks.HIDDEN)
            test.is_nil((json.encode(out):find("SECRET", 1, true)))
        end)

        it("bounds previews to 8192 bytes and records cuts", function()
            local value = {}
            for index = 1, 1000 do value[index] = string.rep("word ", 100) end
            local built = preview.build(value)
            test.is_true(#json.encode(built.arguments) <= 8192)
            test.is_true(#built.cut > 0)
        end)

        it("U72-52 cuts data below the depth limit and records its JSON Pointer", function()
            local deep = { a = { b = { c = { d = { e = { f = { g = "DEPTH_SENTINEL_52" } } } } } } }
            local built = preview.build(deep)
            test.eq(#built.cut, 1)
            test.eq(built.cut[1], "/a/b/c/d/e/f")
            local kept = built.arguments.a.b.c.d.e
            test.eq(type(kept.f), "string")
            test.eq(kept.f:sub(1, 6), "[cut, ")
            test.is_nil((json.encode(built.arguments):find("DEPTH_SENTINEL_52", 1, true)))
            local shallow = preview.build({ a = { b = { c = { d = { e = { f = "kept" } } } } } })
            test.eq(#shallow.cut, 0)
            test.eq(shallow.arguments.a.b.c.d.e.f, "kept")
        end)

        it("FR-007 filters private calls and marked steps at the history HTTP boundary and disables caching", function()
            local old_http, old_security, old_sessions, old_messages =
                session_messages._http, session_messages._security, session_messages._session_repo, session_messages._message_repo
            local row, config = stored("call_success_full_masked", fixture("call_success_full_masked"))
            local private = { type = "private_function", message_id = "private", data = "SECRET", metadata = {} }
            local private_step = { type = "assistant", message_id = "private-step", data = "",
                metadata = { private_step = true } }
            local body: any = nil
            local headers = {}
            session_messages._http = {
                request = function() return { query = function(_, key) if key == "session_id" then return row.session_id end; return nil end } end,
                response = function() return {
                    set_header = function(_, key, value) headers[key] = value end,
                    set_status = function() end, set_content_type = function() end,
                    write_json = function(_, value) body = value end,
                } end,
            }
            session_messages._security = { actor = function() return { id = function() return "owner" end } end }
            session_messages._session_repo = { get = function() return { user_id = "owner", config = config } end }
            session_messages._message_repo = {
                list_by_session = function() return { messages = { row, private, private_step }, has_more = false } end,
                list_pending_inputs = function() return {} end,
            }
            local ok, err = pcall(session_messages.handler)
            session_messages._http, session_messages._security, session_messages._session_repo, session_messages._message_repo =
                old_http, old_security, old_sessions, old_messages
            test.eq(ok, true, tostring(err))
            test.eq(headers["Cache-Control"], "no-store")
            test.eq(body.details_revision, 4)
            test.eq(#body.messages, 1)
            test.is_nil((json.encode(body):find("SECRET", 1, true)))
            test.is_nil(body.messages[1].metadata.details)
        end)

        it("retains capabilities_phase1 and session_read P1 fields alongside P2", function()
            local expected = fixture("capabilities_phase1").capabilities
            local original_consts = capabilities._consts
            capabilities._consts = { session_show_tool_details = function() return "full" end,
                session_show_thinking = function() return "none" end, session_thinking_stream = function() return "live" end,
                details_viewer_check = function() return false end }
            local actual = capabilities.describe()
            capabilities._consts = original_consts
            actual.attention = nil
            test.eq(actual.details_viewer_check, false)
            actual.details_viewer_check = nil
            actual.session_show_thinking, actual.session_thinking_stream, actual.thinking_stream = nil, nil, nil
            equal(actual, expected)
            local session = fixture("session_read").session
            session.details.thinking = nil
            local wanted = masks.copy(session)
            session.details, session.details_revision = nil, nil
            session.config = { details_revision = 4, call_details = wanted.details }
            projection.session(session)
            session.details.thinking = nil
            session.config = nil
            equal(session, wanted)
        end)

        it("FR-007 filters private calls and marked steps from persisted events and latest_message", function()
            local session_id, context_id = uuid.v7(), uuid.v7()
            local actor = assert(security.actor())
            local contexts = require("context_repo")
            assert(contexts.create(context_id, "primary", "details boundary"))
            local config = { details_revision = 4, call_details = { error = "none" } }
            assert(session_repo.create(session_id, actor:id(), context_id, "details", "default", {}, config))
            local row = stored("call_error_full", fixture("call_error_full"))
            row.session_id, row.message_id = session_id, uuid.v7()
            assert(message_repo.create(row.message_id, session_id, row.type, row.data, row.metadata))
            local private_id = uuid.v7()
            assert(message_repo.create(private_id, session_id, "private_function", "SECRET-PRIVATE",
                { call_id = "private-call", function_name = "private_peer" }))
            assert(message_repo.create(uuid.v7(), session_id, "assistant", "", { private_step = true }))
            local sender = upstream.new(session_id)
            local sent = {}
            sender._send_message = function(_, _, value) sent[#sent + 1] = value; return true end
            sender:send_message_update("call_invoice_42", "function_error", { message_id = row.message_id, error = "RAW-FAILURE" })
            sender:send_message_update("private-call", "function_error", { message_id = private_id, function_name = "private_peer", error = "PRIVATE" })
            test.eq(#sent, 1)
            test.is_nil(sent[1].error)
            test.eq(sent[1].details.error.level, "none")
            test.is_nil((json.encode(sent):find("RAW%-FAILURE")))
            local original_http, original_security = get_session._http, get_session._security
            local body, headers
            headers = {}
            get_session._http = {
                request = function() return { query = function() return session_id end } end,
                response = function() return {
                    set_header = function(_, key, value) headers[key] = value end,
                    set_status = function() end, set_content_type = function() end,
                    write_json = function(_, value) body = value end,
                } end,
            }
            get_session._security = { actor = function() return actor end }
            local ok, err = pcall(get_session.handler)
            local call_body = body
            local anchor_id = uuid.v7()
            assert(message_repo.create(anchor_id, session_id, "user", "Visible request", {
                checkpoint_summary = "SECRET-CHECKPOINT", checkpoint_binding_metadata = { private = "SECRET-CHECKPOINT" },
                file_uuids = { "file" }, input = { state = "applied" },
            }))
            local anchor_ok, anchor_err = pcall(get_session.handler)
            local anchor_body = body
            body = call_body
            get_session._http, get_session._security = original_http, original_security
            assert(session_repo.delete(session_id))
            assert(contexts.delete(context_id))
            test.eq(ok, true, tostring(err))
            test.eq(anchor_ok, true, tostring(anchor_err))
            test.eq(anchor_body.latest_message.message_id, anchor_id)
            test.eq(anchor_body.latest_message.metadata.file_uuids[1], "file")
            test.eq(anchor_body.latest_message.metadata.input.state, "applied")
            test.is_nil((json.encode(anchor_body):find("SECRET-CHECKPOINT", 1, true)))
            test.eq(headers["Cache-Control"], "no-store")
            test.eq(body.message_count, 1)
            test.eq(body.latest_message.message_id, row.message_id)
            test.eq(body.details_revision, 4)
            test.eq(body.session.details.error, "none")
            test.is_nil((json.encode(body):find("SECRET%-PRIVATE")))
            test.is_nil(body.latest_message.metadata.provider_metadata)
        end)

        it("saves larger revisions and emits update_details_revision from trusted config", function()
            local session_id = uuid.v7()
            local actor = assert(security.actor())
            local context_id = uuid.v7()
            assert(require("context_repo").create(context_id, "primary", "details test"))
            assert(session_repo.create(session_id, actor:id(), context_id, "details", "default", {}, {}))
            local update = assert(session_repo.update_session_meta(session_id, { config = { call_details = { arguments = "none" } } }))
            test.eq(update.details_revision, 1)
            local same = assert(session_repo.update_session_meta(session_id, { config = { call_details = { arguments = "none" }, details_revision = 900 } }))
            test.eq(same.details_revision, 1)
            local changed = assert(session_repo.update_session_meta(session_id, { config = { call_details = { arguments = "summary" } } }))
            test.eq(changed.details_revision, 2)
            local sender = upstream.new(session_id)
            local sent
            sender._send_message = function(_, _, value) sent = value; return true end
            sender:update_session({ details_revision = 5 })
            local expected = fixture("update_details_revision")
            sent.session_id = expected.session_id
            equal(sent, expected)
            assert(session_repo.delete(session_id))
            assert(require("context_repo").delete(context_id))
        end)

        it("bumps details_revision only on visibility-affecting config changes", function()
            local session_id = uuid.v7()
            local actor = assert(security.actor())
            local context_id = uuid.v7()
            local contexts = require("context_repo")
            assert(contexts.create(context_id, "primary", "details revision scope test"))
            assert(session_repo.create(session_id, actor:id(), context_id, "details-scope", "default", {}, {
                agent_id = "app.agents:billing",
                model = "claude-sonnet-4",
            }))

            local function apply(cfg: any): number
                local res = assert(session_repo.update_session_meta(session_id, { config = cfg }))
                local stored_session = assert(session_repo.get(session_id))
                test.eq(stored_session.config.details_revision, res.details_revision)
                return res.details_revision
            end

            -- Non-visibility config mutations must not bump details_revision.
            test.eq(apply({
                agent_id = "app.agents:billing",
                model = "claude-opus-4",
                token_checkpoint_threshold = 64000,
                active_tools = { "app.tools:lookup_invoice" },
                active_traits = { "kickside.uploads.traits:file_manager" },
            }), 0)
            test.eq(apply({
                agent_id = "app.agents:billing",
                model = "claude-opus-4",
                token_checkpoint_threshold = 128000,
                active_traits = {
                    "kickside.uploads.traits:file_manager",
                    { id = "kickside.knowledge.traits:kb_explorer", context = { limit = 10 } },
                },
                details_revision = 999,
            }), 0)
            test.eq(apply({
                agent_id = "app.agents:billing",
                model = "claude-sonnet-4",
                active_traits = false,
            }), 0)
            test.eq(apply({
                agent_id = "app.agents:billing",
                model = "claude-sonnet-4",
            }), 0)

            -- Changing call_details bumps details_revision.
            test.eq(apply({
                agent_id = "app.agents:billing",
                call_details = { arguments = "summary" },
            }), 1)
            test.eq(apply({
                agent_id = "app.agents:billing",
                call_details = { arguments = "none" },
            }), 2)

            -- Changing agent_id bumps details_revision.
            test.eq(apply({
                agent_id = "app.agents:support",
                call_details = { arguments = "none" },
            }), 3)

            -- Adding a call_details trait entry (string form) bumps details_revision.
            test.eq(apply({
                agent_id = "app.agents:support",
                call_details = { arguments = "none" },
                active_traits = { policy.TRAIT_ID },
            }), 4)

            -- Modifying call_details trait entry (table form / context) bumps details_revision.
            test.eq(apply({
                agent_id = "app.agents:support",
                call_details = { arguments = "none" },
                active_traits = { { id = policy.TRAIT_ID, context = { result = "summary" } } },
            }), 5)

            -- Adding/removing unrelated traits alongside an unchanged call_details trait does not bump.
            test.eq(apply({
                agent_id = "app.agents:support",
                call_details = { arguments = "none" },
                model = "gpt-5",
                active_traits = {
                    "kickside.uploads.traits:file_manager",
                    { id = policy.TRAIT_ID, context = { result = "summary" } },
                    "kickside.knowledge.traits:kb_explorer",
                },
            }), 5)

            -- Modifying the call_details trait context bumps details_revision.
            test.eq(apply({
                agent_id = "app.agents:support",
                call_details = { arguments = "none" },
                active_traits = {
                    "kickside.uploads.traits:file_manager",
                    { id = policy.TRAIT_ID, context = { result = "none" } },
                },
            }), 6)

            -- Duplicating the call_details trait entry (which policy.trait treats as deny) bumps details_revision.
            test.eq(apply({
                agent_id = "app.agents:support",
                call_details = { arguments = "none" },
                active_traits = {
                    { id = policy.TRAIT_ID, context = { result = "none" } },
                    { id = policy.TRAIT_ID, context = { result = "none" } },
                },
            }), 7)

            -- Corrupting the call_details trait entry bumps details_revision.
            test.eq(apply({
                agent_id = "app.agents:support",
                call_details = { arguments = "none" },
                active_traits = {
                    { id = policy.TRAIT_ID, context = "malformed" },
                },
            }), 8)

            -- Removing the call_details trait entry bumps details_revision.
            test.eq(apply({
                agent_id = "app.agents:support",
                call_details = { arguments = "none" },
                active_traits = { "kickside.uploads.traits:file_manager" },
            }), 9)

            -- Corrupting active_traits itself (non-table and not nil/false) bumps details_revision,
            -- and recovering back to a valid table also bumps details_revision.
            test.eq(apply({
                agent_id = "app.agents:support",
                call_details = { arguments = "none" },
                active_traits = "corrupted",
            }), 10)
            test.eq(apply({
                agent_id = "app.agents:support",
                call_details = { arguments = "none" },
                active_traits = true,
            }), 11)
            test.eq(apply({
                agent_id = "app.agents:support",
                call_details = { arguments = "none" },
                active_traits = {},
            }), 12)

            -- Unrelated updates after visibility changes keep the revision stable on refresh_external.
            local sender, events = upstream.new(session_id), {}
            sender._send_message = function(_, _, value) events[#events + 1] = value; return true end
            local unchanged = assert(session_repo.update_session_meta(session_id, {
                config = {
                    agent_id = "app.agents:support",
                    call_details = { arguments = "none" },
                    active_traits = { "kickside.uploads.traits:file_manager" },
                },
            }))
            test.eq(unchanged.details_revision, 12)
            assert(sender:refresh_external(unchanged))
            test.eq(events[#events].details_revision, 12)

            assert(session_repo.delete(session_id))
            assert(contexts.delete(context_id))
        end)

        it("measures dispatch to each result without approval wait or sibling delay", function()
            local clock = 10000
            timing._now = function() return clock end
            local context
            local executor = {}
            function executor:with_context(value) context = value; return self end
            function executor:async(_id: any, _args: any) return {} end
            local caller: any = { executor = executor, set_result_listener = function(self, listener) self.result_listener = listener end }
            clock = 50000 -- An approval wait before attaching is not execution.
            local durations, restore = timing.attach(caller)
            caller.executor:with_context({ call_id = "a" }):async("tool", {})
            clock = 50200
            caller.executor:with_context({ call_id = "b" }):async("tool", {})
            clock = 50300
            caller.result_listener("a", {})
            clock = 50900
            caller.result_listener("b", {})
            test.eq(durations.a, 300)
            test.eq(durations.b, 700)
            test.is_nil(durations.not_dispatched)
            restore()
            test.eq(caller.executor, executor)
        end)

        it("stamps durable calls and their results while retaining originals for replay", function()
            local ctx = fx.new_ctx({ protected = false })
            local op = fx.round(ctx, { { id = "durable", registry_id = fx.PLAIN,
                args = { api_key = "SECRET-ARGUMENT", invoice_id = "inv_42" } } })
            local row_id = op.call_message_ids.durable
            local initial = fx.row(row_id)
            test.eq(initial.metadata.details.arguments, "full")
            equal(initial.metadata.details.masks.arguments, { "/api_key" })
            test.eq(assert(json.decode(initial.data)).api_key, "SECRET-ARGUMENT")
            local clock = 1000
            timing._now = function() return clock end
            local caller = op.caller
            caller.executor = {
                with_context = function(self) return self end,
                async = function() return {} end,
            }
            caller.set_result_listener = function(self, listener) self.result_listener = listener end
            caller.execute = function(self, _, tools)
                local executed = tools.durable
                self.executor:with_context({ call_id = "durable" }):async(executed.registry_id, executed.args)
                clock = 1300
                policy._tool = function()
                    local entry = tool()
                    entry.meta.display.result = "summary"
                    return entry
                end
                local result = { result = { access_token = "SECRET-RESULT", status = "paid" }, tool_call = executed }
                self.result_listener("durable", result)
                return { durable = result }
            end
            local _, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            local settled = fx.row(row_id)
            test.eq(settled.metadata.details.result, "summary")
            test.eq(settled.metadata.duration_ms, 300)
            test.eq(settled.metadata.result.access_token, "SECRET-RESULT")
            policy._tool = function() return {} end
            local public = projection.row(settled, {})
            test.eq(public.details.result.level, "summary")
            test.is_nil((json.encode(public):find("SECRET", 1, true)))
        end)

        it("refuses model changes to call details and its revision before reading session state", function()
            for _, changes in ipairs({ { call_details = { result = "full" } }, { details_revision = 50 } }) do
                local result, err = control_handlers.control_config({}, { config_changes = changes })
                test.is_nil(err)
                test.eq(result.completed, true)
                test.contains(result.rejected, "call_details_forbidden")
            end
        end)

        it("drops tool and thinking stream chunks and strips future content internals", function()
            test.is_nil(stream.project({ type = "tool_call", name = "private", arguments = "SECRET" }))
            test.is_nil(stream.project({ type = "thinking", content = "SECRET", thinking_blocks = {} }))
            equal(stream.project({ type = "chunk", content = "answer", provider_metadata = "SECRET" }), { type = "chunk", content = "answer" })
            equal(stream.project({ type = "done", meta = { thinking_blocks = "SECRET" } }), { type = "done" })
        end)

        it("forwards answer chunks live through the Session listener in order and drains on close", function()
            local topic = "details.test." .. uuid.v7()
            local received = assert(process.listen(topic))
            local target, close, err = stream.open({ reply_to = process.pid(), topic = topic }, uuid.v7())
            test.is_nil(err)
            test.eq(target.reply_to, (process.pid()))
            test.is_true(target.topic ~= topic)
            assert(process.send(target.reply_to, target.topic, { type = "tool_call", arguments = "SECRET" }))
            assert(process.send(target.reply_to, target.topic, { type = "thinking", text = "SECRET" }))
            assert(process.send(target.reply_to, target.topic, { type = "chunk", content = "first", provider_metadata = "SECRET" }))
            local live = channel.select({ received:case_receive(), time.after("2s"):case_receive() })
            assert(live.channel == received, "answer must arrive before closing the step")
            equal(live.value, { type = "chunk", content = "first" })
            assert(process.send(target.reply_to, target.topic, { type = "chunk", content = "second" }))
            assert(process.send(target.reply_to, target.topic, { type = "done", metadata = "SECRET" }))
            close()
            local remaining = {}
            while true do
                local next_chunk = channel.select({ received:case_receive(), default = true })
                if next_chunk.default then break end
                remaining[#remaining + 1] = next_chunk.value
            end
            process.unlisten(received)
            equal(remaining, { { type = "chunk", content = "second" }, { type = "done" } })
            local absent, no_close, no_err = stream.open(nil, uuid.v7())
            test.is_nil(absent)
            test.is_nil(no_err)
            no_close()
        end)
    end)
end

return test.run_cases(define_tests)

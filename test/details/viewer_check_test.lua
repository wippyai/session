local test = require("test")
local json = require("json")
local registry = require("registry")
local consts = require("consts")
local policy = require("policy")
local masks = require("masks")
local stream = require("stream")
local projection = require("projection")
local capabilities = require("capabilities")
local upstream = require("upstream")
local session_messages = require("session_messages")
local get_session = require("get_session")
local approval_repo = require("approval_repo")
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

local function setting(enabled: any)
    consts._details_param = function(id)
        if id == consts.PARAM_IDS.DETAILS_VIEWER_CHECK then return enabled end
        if id == consts.PARAM_IDS.SESSION_THINKING_STREAM then return "live" end
        return "full"
    end
end

local function scenario(): any
    return fixture("viewer_check_rest_denied")
end

local function session(case: any): any
    return { session_id = case.setup.session_id, user_id = case.setup.session_user_id, status = "idle",
        config = { agent_id = "app.agents:billing", details_revision = case.setup.details_revision,
            call_details = masks.copy(case.setup.session_limits) } }
end

local function actor(id: any): any
    return { id = function() return id end }
end

-- HTTP seams keep the request's actor, check, projection and response order
-- observable without replacing the projection under test.
local function install(case: any, options: any?): any
    options = options or {}
    local result: any = { checks = {}, logs = {}, order = {} }
    local res = {
        set_header = function(_, key, value) result[key] = value end,
        set_content_type = function() end,
        set_status = function(_, value) result.status = value end,
        write_json = function(_, value)
            result.body = value
            result.order[#result.order + 1] = "response"
        end,
    }
    local http = { response = function() return res end, request = function() return {
        query = function(_, key) if key == "session_id" then return case.setup.session_id end; return nil end,
    } end }
    local context = {
        actor = function()
            if options.missing_actor then return nil end
            return actor(options.reader_id or case.setup.reader_id)
        end,
        can = function(action, resource, meta)
            result.checks[#result.checks + 1] = { action = action, resource = resource, meta = masks.copy(meta) }
            if options.check then return options.check(action, resource, meta) end
            for _, answer in ipairs(case.input.security_can or {}) do
                if answer.meta.part == meta.part then
                    if answer.raises then error(answer.raises) end
                    return answer.returns
                end
            end
            return true
        end,
    }
    local repo = {
        list_by_session = function() return masks.copy(case.input.history_page), nil end,
        list_pending_inputs = function() return masks.copy(options.pending or {}), nil end,
        remember_thinking_masks = function() return true end,
    }
    local sessions = { get = function() return session(case), nil end }
    session_messages._http, session_messages._security = http, context
    session_messages._message_repo, session_messages._session_repo = repo, sessions
    session_messages._now = function() return case.setup.server_now end
    session_messages._logger = { named = function(_, name) return { info = function(_, message, fields)
        result.order[#result.order + 1] = "audit"
        if options.log_error then error("Synthetic logger failure") end
        result.logs[#result.logs + 1] = { logger = name, level = "INFO", message = message, fields = fields }
    end } end }
    get_session._http, get_session._security = http, context
    get_session._message_repo, get_session._session_repo = repo, sessions
    get_session._approval_projection = { apply_rest = function(value) return value end }
    approval_repo.now = function() return case.setup.server_now end
    result.context, result.repo = context, repo
    return result
end

local function no_content(value: any)
    for _, part in pairs(value.details) do
        test.eq(part.summary, NULL); test.eq(part.preview, NULL)
        test.eq(part.has_full, false); test.eq(#part.masked_paths, 0); test.is_nil(part.text)
    end
    test.eq(value.duration_ms, NULL); test.is_nil(value.error)
end

local function define_tests()
    describe("P3 viewer check", function()
        local saved: any
        test.before_all(function() wait_for_boot.run() end)
        test.before_each(function()
            saved = { app = policy._app, thinking = policy._thinking, agent = policy._agent, tool = policy._tool,
                param = consts._details_param, registry_get = consts._details_registry_get,
                warn = consts._details_warn, now = stream._now,
                approval_now = approval_repo.now, capabilities = capabilities._consts,
                history = {}, get = {} }
            for _, key in ipairs({ "_http", "_security", "_session_repo", "_message_repo", "_logger", "_now" }) do
                saved.history[key] = session_messages[key]
            end
            for _, key in ipairs({ "_http", "_security", "_session_repo", "_message_repo", "_approval_projection" }) do
                saved.get[key] = get_session[key]
            end
            policy._app, policy._thinking = function() return "full" end, function() return "full" end
            policy._agent, policy._tool = function() return {} end, function() return {} end
            setting(true)
        end)
        test.after_each(function()
            policy._app, policy._thinking, policy._agent, policy._tool = saved.app, saved.thinking, saved.agent, saved.tool
            consts._details_param, consts._details_registry_get = saved.param, saved.registry_get
            consts._details_warn, stream._now = saved.warn, saved.now
            approval_repo.now, capabilities._consts = saved.approval_now, saved.capabilities
            for key, value in pairs(saved.history) do session_messages[key] = value end
            for key, value in pairs(saved.get) do get_session[key] = value end
        end)

        it("setting_registry", function()
            local storage = assert(registry.get("wippy.session:env_storage"), "env storage requirement is registered")
            for name, default in pairs({ session_show_tool_details = "none", session_show_thinking = "none",
                session_thinking_stream = "live", details_viewer_check = "false" }) do
                local id = "wippy.session:" .. name
                local requirement = assert(registry.get(id), "details requirement is registered")
                test.eq(requirement.kind, "ns.requirement", name)
                test.eq(requirement.data.default, default, name .. " default")
                equal(requirement.data.targets, { { entry = id, path = ".default" } })
                local variable, err = registry.get("wippy.session.env:" .. name)
                test.is_nil(variable, name .. " has no env entry")
                if err then test.is_true(errors.is(err, errors.NOT_FOUND)) end
                for _, target in ipairs(storage.data.targets) do
                    test.eq(target.entry == id or target.entry == "wippy.session.env:" .. name, false,
                        name .. " has no env storage target")
                end
            end
        end)

        it("settings_registry_defaults", function()
            local warnings, calls = {}, 0
            consts._details_param = nil
            consts._details_warn = function(message) warnings[#warnings + 1] = message end
            for _, case in ipairs({
                { name = "session_show_tool_details", value = "summary", expected = "summary" },
                { name = "session_show_thinking", value = "full", expected = "full" },
                { name = "session_thinking_stream", value = "after_step", expected = "after_step" },
                { name = "details_viewer_check", value = true, expected = true },
            }) do
                local entry = { default = "invalid", data = { default = case.value } }
                consts._details_registry_get = function(id)
                    test.eq(id, "wippy.session:" .. case.name)
                    calls = calls + 1
                    return entry, nil
                end
                for _ = 1, 3 do test.eq(consts[case.name](), case.expected, case.name) end
                -- A false default is a set value, not a missing entry.
                if case.name == "details_viewer_check" then
                    entry.data.default = false
                    test.eq(consts.details_viewer_check(), false)
                end
            end
            test.eq(calls, 13); test.eq(#warnings, 0)
        end)

        it("settings_registry_missing", function()
            local warnings = {}
            consts._details_param = nil
            consts._details_warn = function(message) warnings[#warnings + 1] = message end
            for name, default in pairs({ session_show_tool_details = "none", session_show_thinking = "none",
                session_thinking_stream = "live", details_viewer_check = false }) do
                for _, missing in ipairs({ "not_found", "no_entry", "no_data", "null_default" }) do
                    consts._details_registry_get = function(id)
                        test.eq(id, "wippy.session:" .. name)
                        if missing == "not_found" then return nil, errors.new({ kind = errors.NOT_FOUND, message = "missing parameter" }) end
                        -- A YAML `default: null` reaches Lua as an entry with no default.
                        if missing == "null_default" then return { data = {} }, nil end
                        if missing == "no_data" then return {}, nil end
                        return nil, nil
                    end
                    for _ = 1, 3 do test.eq(consts[name](), default, name) end
                end
            end
            test.eq(#warnings, 0)
        end)

        it("settings_registry_tables_and_nan_warn_once", function()
            local warnings = {}
            consts._details_param = nil
            consts._details_warn = function(message) warnings[#warnings + 1] = message end
            for name, invalid in pairs({ session_show_tool_details = "none", session_show_thinking = "none",
                session_thinking_stream = "after_step", details_viewer_check = true }) do
                local value = function(): any return nil end
                consts._details_registry_get = function(id)
                    test.eq(id, "wippy.session:" .. name)
                    return { data = { default = value() } }, nil
                end
                -- Start from an absent value, whatever an earlier test left in the cache.
                consts[name]()
                local before = #warnings
                -- registry.get returns a new table on each call.
                value = function(): any return { "full" } end
                for _ = 1, 3 do test.eq(consts[name](), invalid, name) end
                test.eq(#warnings, before + 1, name .. " warns once for a table value")
                -- No string value shares the key of the tables.
                value = function(): any return "<table>" end
                test.eq(consts[name](), invalid, name)
                test.eq(#warnings, before + 2, name .. " warns for a new invalid value")
                -- NaN is not equal to itself.
                value = function(): any return 0 / 0 end
                for _ = 1, 3 do test.eq(consts[name](), invalid, name) end
                test.eq(#warnings, before + 3, name .. " warns once for NaN")
            end
        end)

        it("settings_registry_yaml_null", function()
            local warnings = {}
            consts._details_param = nil
            consts._details_warn = function(message) warnings[#warnings + 1] = message end
            local entry = assert(registry.get("app.details:null_parameter"))
            test.eq((entry.data or {}).default, nil)
            consts._details_registry_get = function(id)
                test.eq(id, consts.PARAM_IDS.DETAILS_VIEWER_CHECK)
                return registry.get("app.details:null_parameter")
            end
            for _ = 1, 3 do test.eq(consts.details_viewer_check(), false) end
            test.eq(#warnings, 0)
        end)

        it("settings_registry_error_warns_once", function()
            local warnings = {}
            consts._details_param = nil
            consts._details_warn = function(message) warnings[#warnings + 1] = message end
            for name, default in pairs({ session_show_tool_details = "none", session_show_thinking = "none",
                session_thinking_stream = "live", details_viewer_check = false }) do
                local before = #warnings
                local failed, not_found = false, false
                local value: any = default
                local unavailable = name == "details_viewer_check" and true or default
                consts._details_registry_get = function(id)
                    test.eq(id, "wippy.session:" .. name)
                    if not_found then return nil, errors.new({ kind = errors.NOT_FOUND, message = "missing parameter" }) end
                    if failed then
                        -- An error makes even a returned entry unavailable.
                        return { data = { default = "full" } }, errors.new("registry unavailable")
                    end
                    return { data = { default = value } }, nil
                end
                test.eq(consts[name](), default, name .. " before registry error")
                failed = true
                for _ = 1, 3 do test.eq(consts[name](), unavailable, name) end
                test.eq(#warnings, before + 1, name)
                test.eq(warnings[#warnings], "details parameter unavailable: wippy.session:" .. name .. "; using default")
                failed = false
                test.eq(consts[name](), default, name)
                failed = true
                test.eq(consts[name](), unavailable, name)
                test.eq(#warnings, before + 1, name .. " does not warn again after recovery")
                not_found = true
                test.eq(consts[name](), default, name .. " NOT_FOUND remains unset")
                test.eq(#warnings, before + 1, name .. " NOT_FOUND does not warn")
                not_found = false
                test.eq(consts[name](), unavailable, name)
                failed, value = false, {}
                test.eq(consts[name](), name == "session_thinking_stream" and "after_step" or unavailable, name)
                test.eq(#warnings, before + 2, name .. " registry error does not share the table cache key")
            end
        end)

        it("settings_fixture", function()
            local case = fixture("viewer_check_settings")
            test.eq(case.setup.parameter, consts.PARAM_IDS.DETAILS_VIEWER_CHECK)
            for index, input in ipairs(case.input.cases) do
                local warnings = {}
                consts._details_warn = function(message) warnings[#warnings + 1] = message end
                setting(nil); test.eq(consts.details_viewer_check(), false)
                -- The registry gives nil for a YAML null.
                local value = input.value
                if value == NULL then value = nil end
                setting(input.present and value or nil)
                -- Preserve boolean false, which is a set value too.
                if input.present then setting(value) end
                for _ = 1, case.setup.reads_after_parse do
                    test.eq(consts.details_viewer_check(), case.expected.cases[index].details_viewer_check, input.name)
                end
                test.eq(#warnings, case.expected.cases[index].warn_count, input.name)
                if #warnings > 0 then test.eq(warnings[1], "invalid details_viewer_check; using true") end
            end
        end)

        for _, name in ipairs({ "viewer_check_rest_denied", "viewer_check_failed_check" }) do
            it(name .. "_fixture", function()
                local case = fixture(name)
                local result = install(case)
                session_messages.handler()
                test.eq(result.status, 200); test.eq(result["Cache-Control"], "no-store")
                equal(result.body, case.expected.history)
                test.eq(#result.checks, case.expected.security_can_calls)
                for index, expected in ipairs(case.input.security_can) do
                    equal(result.checks[index], { action = expected.action, resource = expected.resource, meta = expected.meta })
                end
            end)
        end

        it("cache_per_request", function()
            local case = scenario()
            case.input.history_page.messages[3] = masks.copy(case.input.history_page.messages[1])
            local result = install(case, { pending = { masks.copy(case.input.history_page.messages[1]) } })
            session_messages.handler(); test.eq(#result.checks, 5)
            test.eq(result.logs[1].fields.rows, 3)
            session_messages.handler(); test.eq(#result.checks, 10)
            test.eq(result.body.pending_inputs[1].details.result.level, "none")
        end)

        it("cache_tuple_and_resource", function()
            local case, calls = scenario(), {}
            local owner = session(case)
            local context = { actor = function() return actor("different-reader") end,
                can = function(action, resource, meta)
                    calls[#calls + 1] = { action = action, resource = resource, meta = meta }; return false
                end }
            local memo = projection.request(owner, context)
            local row = case.input.history_page.messages[1]
            projection.row(row, owner.config, nil, memo)
            row.metadata.agent_id = "second-agent"
            projection.row(row, owner.config, nil, memo)
            row.metadata.registry_id = "second-tool"
            projection.row(row, owner.config, nil, memo)
            row.metadata.agent_id, row.metadata.registry_id = nil, nil
            projection.row(row, owner.config, nil, memo)
            test.eq(#calls, 16)
            test.eq(calls[1].meta.viewer_is_owner, false)
            -- Absent IDs are left out of the metadata map, never a null placeholder.
            test.eq(calls[13].meta.agent_id, nil); test.eq(calls[13].meta.tool_id, nil)
            owner.session_id = "second-session"
            projection.row(row, owner.config, nil, projection.request(owner, context))
            test.eq(#calls, 20); test.eq(calls[17].resource, "session:second-session")
        end)

        it("cache_across_pages", function()
            local case = scenario()
            local row = case.input.history_page.messages[1]
            local private = masks.copy(row)
            private.type, private.message_id = "private_function", "private-cursor"
            local result = install(case, { pending = { row } })
            result.repo.list_by_session = function(_, _, cursor)
                if cursor == "" then
                    return { messages = { private }, has_more = true, next_cursor = "private-cursor" }
                end
                test.eq(cursor, "private-cursor")
                return { messages = { masks.copy(row), masks.copy(row) }, has_more = false }
            end
            session_messages.handler()
            test.eq(result.status, 200); test.eq(#result.checks, 4)
            test.eq(#result.logs, 1); test.eq(result.logs[1].fields.rows, 2)
        end)

        it("missing_actor_denies", function()
            local case = scenario()
            local result = install(case, { missing_actor = true })
            local memo = projection.request(session(case), result.context)
            for _ = 1, 2 do
                local rows = projection.rows(case.input.history_page.messages, session(case).config, memo)
                for _, row in ipairs(rows) do
                    for _, part in pairs(row.details) do test.eq(part.level, "none") end
                end
            end
            test.eq(#result.checks, 0)
            session_messages.handler(); test.eq(result.status, 401)
        end)

        it("returned_error_denies", function()
            local case = scenario()
            local result = install(case, { check = function() return true, "Synthetic check error" end })
            session_messages.handler()
            for _, row in ipairs(result.body.messages) do
                for _, part in pairs(row.details) do test.eq(part.level, "none") end
            end
            test.eq(#result.checks, 5)
        end)

        it("returned_error_cached_for_repeated_tuple", function()
            local case = scenario()
            local twin = masks.copy(case.input.history_page.messages[1])
            twin.message_id = "call-twin"
            table.insert(case.input.history_page.messages, 2, twin)
            -- The first check of each part fails with an error. A repeated
            -- check would succeed, so only the cached denial keeps the twin denied.
            local failed = {}
            local result = install(case, { check = function(_, _, meta)
                if failed[meta.part] then return true end
                failed[meta.part] = true
                return true, "Synthetic check error"
            end })
            session_messages.handler()
            test.eq(result.status, 200)
            local calls = 0
            for _, row in ipairs(result.body.messages) do
                if row.message_id == case.input.history_page.messages[1].message_id or row.message_id == "call-twin" then
                    calls = calls + 1
                end
                for _, part in pairs(row.details) do test.eq(part.level, "none") end
            end
            test.eq(calls, 2)
            test.eq(#result.checks, 5)
        end)

        it("allow_never_raises", function()
            local case = scenario()
            local row = case.input.history_page.messages[1]
            row.metadata.details.arguments = "summary"
            row.metadata.details.result = "none"
            case.setup.session_limits = { error = "summary" }
            policy._agent = function() return { { id = policy.TRAIT_ID, context = { timing = "none", thinking = "summary" } } } end
            local result = install(case, { check = function() return true end })
            session_messages.handler()
            local call = result.body.messages[1]
            test.eq(call.details.arguments.level, "summary"); test.eq(call.details.result.level, "none")
            test.eq(call.details.error.level, "summary"); test.eq(call.details.timing.level, "none")
            test.eq(result.body.messages[2].details.thinking.level, "summary")
            row.metadata.details = nil
            session_messages.handler(); test.eq(result.body.messages[1].details.arguments.level, "none")
            row.metadata.details = { v = 2 }
            session_messages.handler(); test.eq(result.body.messages[1].details.arguments.level, "none")
        end)

        it("approval_copies_checked", function()
            local case = scenario()
            local row = case.input.history_page.messages[1]
            row.metadata.approval = { state = "approved", display = { title = "Invoice", summary = "LEAK",
                arguments = { invoice_id = "LEAK" }, cut = { "LEAK" }, numbers = {}, peer_summaries = { "LEAK" } } }
            local result = install(case, { check = function(_, _, meta) return meta.part ~= "arguments" end })
            session_messages.handler()
            local call = result.body.messages[1]
            test.eq(call.data, NULL); test.is_nil(call.metadata.approval.display.arguments)
            test.is_nil(call.metadata.approval.display.summary); test.is_nil(call.metadata.approval.display.peer_summaries)
            test.eq(call.metadata.approval.display.title, "Invoice")
            row.metadata.approval.state = "pending"
            session_messages.handler()
            test.eq(result.body.messages[1].metadata.approval.display.arguments.invoice_id, "inv_42")
        end)

        it("allow_current_limits", function()
            local case = scenario()
            local result = install(case, { check = function() return true end })
            policy._tool = function() return { meta = { display = { result = "summary" } } } end
            session_messages.handler()
            test.eq(result.body.messages[1].details.result.level, "summary")
            policy._app = function() return "none" end
            policy._thinking = function() return "none" end
            session_messages.handler()
            for _, row in ipairs(result.body.messages) do
                for _, part in pairs(row.details) do test.eq(part.level, "none") end
            end
        end)

        it("get_session_checked", function()
            local case = scenario()
            local result = install(case, { check = function() return false end })
            get_session.handler()
            test.eq(result.status, 200); test.eq(result["Cache-Control"], "no-store")
            test.eq(result.body.latest_message.type, "assistant")
            test.eq(result.body.latest_message.details.thinking.level, "none")
            for _, level in pairs(result.body.session.details) do test.eq(level, "none") end
            test.eq(result.body.message_count, 2); test.eq(#result.logs, 0)
            -- The latest thinking tuple is shared with the session ceiling.
            test.eq(#result.checks, 5)
            case.input.history_page.messages = { case.input.history_page.messages[1] }
            result = install(case, { check = function() return false end })
            get_session.handler()
            test.eq(result.body.latest_message.data, NULL)
            test.eq(result.body.latest_message.details.result.level, "none")
            test.eq(#result.checks, 9); test.eq(#result.logs, 0)
        end)

        it("owner_access_unchanged", function()
            local case = scenario()
            local result = install(case, { reader_id = "other-user", check = function() return true end })
            session_messages.handler(); test.eq(result.status, 403); test.eq(#result.checks, 0)
            get_session.handler(); test.eq(result.status, 403); test.eq(#result.checks, 0)
        end)

        it("live_descriptor_fixture", function()
            local case = fixture("viewer_check_live_descriptor")
            local input = case.input.events[1]
            local row = { message_id = input.message_id, session_id = input.session_id, type = "function",
                data = json.encode(input.details.arguments.preview.value), metadata = {
                    call_id = input.call_id, function_name = input.function_name, status = "success",
                    result = input.details.result.preview.value, duration_ms = input.duration_ms,
                } }
            row.metadata.details = policy.stamp({}, nil, nil, nil)
            local actual = { projection.event(input.type, row, { details_revision = 4 }) }
            local clock = 0
            stream._now = function() return clock end
            local state = stream.step({ session_id = input.session_id, response_id = case.input.events[2].response_id,
                limits = function() return { app = "full", level = "full", mode = "live", revision = 4 } end,
                emit = function(chunk) actual[#actual + 1] = chunk end })
            state:consume({ type = "thinking", content = case.input.events[3].content, kind = "summary" })
            clock = 12000
            local capture = state:close()
            equal(actual, case.expected.events)
            test.eq(capture.reasoning.duration_ms, 12000)
            test.eq(capture.thinking, case.input.events[3].content)
            local described = capabilities.describe()
            for key, value in pairs(case.expected.capabilities) do test.eq(described[key], value) end
        end)

        it("live_calls_and_approvals", function()
            local case = scenario()
            local row = case.input.history_page.messages[1]
            row.metadata.approval = { state = "approved", display = { title = "Invoice", summary = "LEAK",
                arguments = { invoice_id = "LEAK" }, cut = {}, numbers = {}, peer_summaries = { "LEAK" } } }
            for _, kind in ipairs({ "function_call", "function_success", "function_error" }) do
                row.metadata.status = kind == "function_call" and "pending" or (kind == "function_error" and "error" or "success")
                local event = projection.event(kind, row, session(case).config)
                no_content(event)
                test.is_nil(event.approval.display.arguments); test.is_nil(event.approval.display.summary)
                test.is_nil(event.approval.display.cut); test.is_nil(event.approval.display.numbers)
                test.is_nil(event.approval.display.peer_summaries)
                test.eq(event.approval.display.title, "Invoice")
            end
            row.metadata.status = "success"
            local sender, sent = upstream.new(case.setup.session_id), {}
            sender._projection_inputs = function() return row, session(case) end
            sender._send_message = function(_, _, event) sent[#sent + 1] = event; return true end
            sender:send_message_update("response", "tool_approval", { message_id = row.message_id, approval = {} })
            test.is_nil(sent[1].approval.display.arguments); test.is_nil(sent[1].approval.display.summary)
            row.metadata.approval.state = "pending"
            sender:send_message_update("response", "tool_approval", { message_id = row.message_id, approval = {} })
            test.eq(sent[2].approval.display.arguments.invoice_id, "inv_42")
        end)

        it("thinking_no_late_delta", function()
            local chunks, clock, reads = {}, 0, 0
            stream._now = function() return clock end
            local state = stream.step({ initial_limits = { app = "full", level = "full", mode = "live", revision = 4 },
                limits = function() reads = reads + 1; return { app = "full", level = "full", mode = "live", revision = 5 } end,
                emit = function(chunk) chunks[#chunks + 1] = chunk end })
            state:consume({ type = "thinking", content = "first" })
            test.eq(reads, 0, "viewer checking normalizes the supplied snapshot without a lookup")
            clock = 12
            state:consume({ type = "tool_call" })
            state:consume({ type = "thinking", content = "late" })
            local capture = state:close()
            test.eq(#chunks, 2); test.eq(chunks[2].duration_ms, NULL)
            test.eq(reads, 1, "only the finish refreshes limits, including after a late delta")
            test.eq(chunks[1].details_revision, 4); test.eq(chunks[2].details_revision, 5)
            for _, chunk in ipairs(chunks) do test.is_nil(chunk.content); test.is_nil(chunk.text) end
            test.eq(capture.thinking, "firstlate"); test.eq(capture.reasoning.duration_ms, 12)
        end)

        it("thinking_marker_rules", function()
            for _, app in ipairs({ "none", "summary", "full" }) do
                for _, outcome in ipairs({ "completed", "stopped", "error" }) do
                    local chunks = {}
                    stream._now = function() return 100 end
                    local function open()
                        return stream.step({ limits = function() return { app = app, level = "none", mode = "live" } end,
                            emit = function(chunk) chunks[#chunks + 1] = chunk end })
                    end
                    open():close(outcome); test.eq(#chunks, 0)
                    local state = open()
                    state:consume({ type = "thinking", content = "", kind = "withheld" })
                    state:close(outcome)
                    test.eq(#chunks, app == "none" and 0 or 2)
                    if app ~= "none" then
                        test.eq(chunks[1].state, "started"); test.eq(chunks[2].state, "finished")
                        test.eq(chunks[2].outcome, outcome); test.eq(chunks[2].duration_ms, NULL)
                    end
                end
            end
        end)

        it("capabilities_on_off", function()
            for _, enabled in ipairs({ false, true }) do
                setting(enabled)
                local value = capabilities.describe()
                test.eq(value.details_viewer_check, enabled)
                test.eq(value.session_thinking_stream, "live")
                test.eq(value.thinking_stream, not enabled)
            end
        end)

        it("audit_record_fixture", function()
            local expected = fixture("viewer_check_audit_record")
            local case = scenario()
            local private = masks.copy(case.input.history_page.messages[1])
            private.type = "private_function"
            case.input.history_page.messages[3] = private
            local result = install(case)
            session_messages.handler()
            test.eq(#result.logs, 1); equal(result.logs[1], expected)
            equal(result.order, { "audit", "response" })
            test.eq(result.body.count, expected.fields.rows)
            session_messages.handler()
            test.eq(#result.logs, 2); equal(result.logs[2], expected)
            equal(result.order, { "audit", "response", "audit", "response" })
            test.not_nil(saved.history._now():match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$"))
        end)

        it("audit_empty", function()
            local case = scenario()
            case.input.history_page.messages = {}
            local result = install(case)
            session_messages.handler()
            test.eq(result.status, 200); test.eq(#result.logs, 1)
            test.eq(result.logs[1].fields.rows, 0); test.eq(#result.body.messages, 0)
        end)

        it("audit_failure_returns_500_without_history", function()
            local result = install(scenario(), { log_error = true })
            session_messages.handler()
            test.eq(result.status, 500)
            equal(result.body, { success = false, error = "Failed to write the history-read audit record" })
            test.eq(#result.logs, 0)
            equal(result.order, { "audit", "response" })
        end)

        it("audit_off", function()
            setting(false)
            local result = install(scenario())
            session_messages.handler()
            test.eq(result.status, 200); test.eq(#result.logs, 0); test.eq(#result.checks, 0)
        end)

        it("off_p1_p2_wire", function()
            setting(false)
            local call = fixture("call_success_full_masked")
            local row = masks.copy(call)
            row.details, row.details_revision = nil, nil
            row.metadata.details = { v = 1, arguments = "full", result = "full", error = "full", timing = "full",
                masks = { arguments = { "/api_key" }, result = { "/access_token" } }, policy_revision = 1 }
            local config = { details_revision = call.details_revision }
            local context = { actor = function() error("No viewer lookup when off") end }
            equal(projection.row(row, config, nil, projection.request({ session_id = row.session_id }, context)), call)
            local live = projection.event("function_success", row, config)
            equal(live, fixture("function_success"))
            local assistant = fixture("assistant_thinking_full")
            local stored = masks.copy(assistant)
            stored.details, stored.details_revision, stored.response_id = nil, nil, nil
            stored.metadata.response_id = assistant.response_id
            stored.metadata.thinking = assistant.details.thinking.text
            stored.metadata.thinking_kind = assistant.metadata.reasoning.kind
            stored.metadata.details = { v = 1, thinking = "full", policy_revision = 1 }
            equal(projection.row(stored, config, nil, { thinking_values = {} }), assistant)
            local value = capabilities.describe()
            test.eq(value.details_viewer_check, false)
            value.details_viewer_check, value.attention, value.message_receipt, value.steering, value.tool_approval = nil, nil, nil, nil, nil
            equal({ success = true, capabilities = value }, fixture("thinking_capabilities"))
        end)
    end)
end

return test.run_cases(define_tests)

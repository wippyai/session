local test = require("test")
local json = require("json")
local freeze = require("freeze")
local fingerprint = require("fingerprint")
local tool_caller = require("tool_caller")
local canonical_json = require("canonical_json")

-- Freeze, intent digest, denial key and fingerprints.

local DELEGATE = "app:delegate_to_agent"

local function entry(overrides: any?)
    local value = {
        id = "app.tools:delete_customer",
        kind = "function.lua",
        meta = { type = "tool", title = "Delete customer", description = "Permanently deletes a customer.",
            approval = "required" },
        data = { source = "file://delete.lua", method = "run" },
    }
    for k, v in pairs(overrides or {}) do value[k] = v end
    return value
end

local function agent_entry(id: string, prompt: string?)
    return { id = id, kind = "registry.entry", meta = { type = "agent.gen1", title = id },
        data = { prompt = prompt or "You help." } }
end

-- A registry agent as the gate passes it (delegate.lua).
local function resolved_agent(id: string, prompt: string?)
    return { agent_id = id, title = id, fingerprint = fingerprint.of_entry(agent_entry(id, prompt)) }
end

local function validated(overrides: any?)
    local value = {
        call_id = "call_1",
        name = "delete_customer",
        args = { customer_id = "c_1042", hard = true },
        registry_id = "app.tools:delete_customer",
        meta = { type = "tool", approval = "required" },
        context = { tenant = "acme" },
        valid = true,
    }
    for k, v in pairs(overrides or {}) do value[k] = v end
    return value
end

local function env(overrides: any?)
    local value = { session_context = { session_id = "s1", user_id = "u1" }, row_type = "function", entry = entry() }
    for k, v in pairs(overrides or {}) do value[k] = v end
    return value
end

local function frozen_of(call: any, options: any)
    local frozen, failure = freeze.call(call, options)
    test.is_nil(failure, failure and failure.error or nil)
    return frozen
end

local function delegation_call(target: string, overrides: any?)
    local value = validated({
        call_id = "call_d",
        name = "ask_worker",
        registry_id = DELEGATE,
        args = { task = "summarize" },
        meta = {},
        context = { from_agent_id = "app.agents:main", to_agent_id = target },
    })
    for k, v in pairs(overrides or {}) do value[k] = v end
    return value
end

local function delegation_env(target: string, overrides: any?)
    local value = env({
        row_type = "delegation",
        delegation_func_id = DELEGATE,
        entry = entry({ id = DELEGATE, meta = { type = "tool", title = "Delegate" }, data = { method = "run" } }),
        target = resolved_agent(target),
    })
    for k, v in pairs(overrides or {}) do value[k] = v end
    return value
end

local function define_tests()
    describe("Tool approval freeze", function()
        it("freezes decoded arguments, the effective context, the entry and the digest", function()
            local frozen = frozen_of(validated({ args = '{"customer_id":"c_1042","hard":true}' }), env())
            test.eq(frozen.args.customer_id, "c_1042")
            test.is_true(frozen.args.hard)
            test.eq(frozen.title, "Delete customer")
            test.eq(frozen.description, "Permanently deletes a customer.")
            test.eq(frozen.effective_context.tenant, "acme")
            test.eq(frozen.effective_context.session_id, "s1")
            test.eq(frozen.effective_context.call_id, "call_1")
            test.eq(frozen.fingerprint, fingerprint.of_entry(entry()))
            test.matches(frozen.intent_digest, "^sha256:%x+$")
            test.eq(#frozen.intent_digest, 71)
            test.matches(frozen.denial_key, "^sha256:%x+$")
            test.is_true(frozen.approval.required)
            test.eq(frozen.identity.registry_id, "app.tools:delete_customer")
            test.eq(frozen.identity.fingerprint, frozen.fingerprint)
        end)

        it("merges context the way the caller does: session over tool, runtime fields removed", function()
            local merged = freeze.merge_context(
                { a = 1, keep = "tool", ui_action_runtime = { token = "t" } },
                { a = 2, b = 3, attention_context_runtime = { token = "s" }, call_id = "forged" },
                "call_9")
            test.eq(merged.a, 2)
            test.eq(merged.b, 3)
            test.eq(merged.keep, "tool")
            test.is_nil(merged.ui_action_runtime)
            test.is_nil(merged.attention_context_runtime)
            test.eq(merged.call_id, "call_9", "call_id is set last, as in the caller")
        end)

        it("keeps the digest for the same call with another key order or call ID", function()
            local a = frozen_of(validated({ args = '{"customer_id":"c_1042","hard":true,"n":{"x":1,"y":2}}' }), env())
            local b = frozen_of(validated({ call_id = "call_2",
                args = '{"n":{"y":2,"x":1},"hard":true,"customer_id":"c_1042"}' }), env())
            test.eq(a.intent_digest, b.intent_digest)
            test.eq(a.denial_key, b.denial_key)
            local again = frozen_of(validated(), env())
            test.eq(freeze.digest(again), again.intent_digest, "the release recheck recomputes the same digest")
            local token = frozen_of(validated(), env({ session_context = { session_id = "s1", user_id = "u1",
                ui_action_runtime = { capability = "other" } } }))
            test.eq(token.intent_digest, again.intent_digest, "capability tokens are not part of the digest")
        end)

        it("changes the digest when an argument, the context, the entry or the binding changes", function()
            local base = frozen_of(validated(), env())
            local changes = {
                argument = frozen_of(validated({ args = { customer_id = "c_1043", hard = true } }), env()),
                session_context = frozen_of(validated(), env({ session_context = { session_id = "s1", user_id = "u2" } })),
                tool_context = frozen_of(validated({ context = { tenant = "globex" } }), env()),
                entry_meta = frozen_of(validated(), env({ entry = entry({ meta = { type = "tool", title = "Delete customer",
                    description = "Permanently deletes a customer.", approval = { required = true, approve_all = true } } }) })),
                entry_data = frozen_of(validated(), env({ entry = entry({ data = { source = "file://delete2.lua", method = "run" } }) })),
                binding = frozen_of(validated(), env({ browser_binding = { connection_id = "c2", host_id = "h1" } })),
            }
            for name, changed in pairs(changes) do
                test.neq(changed.intent_digest, base.intent_digest, name)
            end
            test.neq(changes.argument.denial_key, base.denial_key)
            test.neq(changes.session_context.denial_key, base.denial_key, "stable context is part of the denial key")
            test.neq(changes.binding.denial_key, base.denial_key, "the browser binding is part of the denial key")
            test.neq(changes.entry_data.denial_key, base.denial_key, "the deployment fingerprint is part of the denial key")
            local token = frozen_of(validated({ call_id = "call_7" }), env({ session_context = { session_id = "s1",
                user_id = "u1", ui_action_runtime = { capability = "launch-token" } } }))
            test.eq(token.denial_key, base.denial_key, "call IDs and per-launch tokens are not part of the denial key")
        end)

        it("returns freeze_failed, never invalid, when a valid call can't be frozen", function()
            local deep: any = "leaf"
            for _ = 1, 65 do deep = { deep } end
            local _, nested = freeze.call(validated({ args = { payload = deep } }), env())
            test.eq(nested.outcome, "freeze_failed", tostring(nested.error))
            local _, func = freeze.call(validated({ args = { callback = function() end } }), env())
            test.eq(func.outcome, "freeze_failed", tostring(func.error))
            local _, mixed = freeze.call(validated({ args = { [1] = "a", x = "b" } }), env())
            test.eq(mixed.outcome, "freeze_failed", tostring(mixed.error))
            local _, deep_context = freeze.call(validated({ context = { nested = deep } }), env())
            test.eq(deep_context.outcome, "freeze_failed", tostring(deep_context.error))
            local _, no_id = freeze.call(validated({ call_id = "" }), env())
            test.eq(no_id.outcome, "freeze_failed")
            local _, not_table = freeze.call("call_1", env())
            test.eq(not_table.outcome, "freeze_failed")
        end)

        it("treats only a call without valid = true as invalid, as the caller does", function()
            local without_flag = validated({ error = "no schema" })
            without_flag.valid = nil
            local _, missing = freeze.call(without_flag, env())
            test.eq(missing.outcome, "invalid")
            test.eq(missing.error, "no schema")
            local _, truthy = freeze.call(validated({ valid = "yes" }), env())
            test.eq(truthy.outcome, "invalid")
        end)

        it("reads the approval settings from the same entry as the fingerprint", function()
            local unmarked_entry = entry({ meta = { type = "tool", title = "Delete customer" } })
            local from_entry = frozen_of(validated({ meta = { type = "tool", approval = "required" } }),
                env({ entry = unmarked_entry }))
            test.is_false(from_entry.approval.required, "validate-time meta is ignored")
            local marked = frozen_of(validated({ meta = { type = "tool" } }), env())
            test.is_true(marked.approval.required, "the entry marks the tool")
        end)

        it("asks an action tool only for its listed actions, and for any undeclared value", function()
            local schema = json.decode([[{"type":"object","properties":{
                "action":{"type":"string","enum":["list_issues","create_issue","delete_issue"]},
                "id":{"type":"string"}}}]])
            local action_entry = entry({ meta = { type = "tool", title = "Issues", input_schema = schema,
                approval = { required = true, when = { action = { "delete_issue" } } } } })
            local function frozen_for(args)
                return frozen_of(validated({ args = args }), env({ entry = action_entry }))
            end
            test.is_true(frozen_for({ action = "delete_issue", id = "7" }).approval.asks, "listed action asks")
            test.is_false(frozen_for({ action = "list_issues" }).approval.asks, "unlisted declared action runs")
            test.is_false(frozen_for({ action = "create_issue", id = "7" }).approval.asks)
            for _, value in ipairs({ "Delete_issue", "delete_issue ", "purge" }) do
                test.is_true(frozen_for({ action = value }).approval.asks, "undeclared value asks: " .. value)
            end
            test.is_true(frozen_for({ id = "7" }).approval.asks, "a missing action asks")
            local schemaless_entry = entry({ meta = { type = "tool", title = "Issues",
                approval = { required = true, when = { action = { "delete_issue" } } } } })
            local no_schema = frozen_of(validated({ args = { action = "list_issues" } }), env({ entry = schemaless_entry }))
            test.is_true(no_schema.approval.asks, "a when without a schema enum asks")
            test.is_true(#no_schema.approval.warnings > 0)
            test.is_true(no_schema.approval.required, "the declaration itself stays required")
            local text_entry = entry({ meta = { type = "tool", title = "Issues", input_schema = json.encode(schema),
                approval = { required = true, when = { action = { "delete_issue" } } } } })
            local from_text = frozen_of(validated({ args = { action = "list_issues" } }), env({ entry = text_entry }))
            test.is_false(from_text.approval.asks, "a schema stored as JSON text backs the when too")
        end)

        it("shows the author's note as the description and keeps the call's sentence template", function()
            local noted = entry({ meta = { type = "tool", title = "Send mail", description = "Sends a message.",
                approval = { required = true, summary = "Send mail to {to}", note = "Mail cannot be recalled." } } })
            local frozen = frozen_of(validated({ args = { to = "ana@example.com" } }), env({ entry = noted }))
            test.eq(frozen.description, "Mail cannot be recalled.")
            test.eq(frozen.summary_template, "Send mail to {to}")
            local plain = frozen_of(validated(), env())
            test.eq(plain.description, "Permanently deletes a customer.")
            test.is_nil(plain.summary_template)
            local renoted = entry({ meta = { type = "tool", title = "Send mail", description = "Sends a message.",
                approval = { required = true, summary = "Send mail to {to}", note = "Another reason." } } })
            local changed = frozen_of(validated({ args = { to = "ana@example.com" } }), env({ entry = renoted }))
            test.neq(changed.intent_digest, frozen.intent_digest, "the note is part of the intent the person sees")
        end)

        it("shows an action tool's sentence and note only for a listed action", function()
            local schema = json.decode([[{"type":"object","properties":{
                "action":{"type":"string","enum":["list_issues","delete_issue"]},"id":{"type":"string"}}}]])
            local action_entry = entry({ meta = { type = "tool", title = "Issues", description = "Lists and deletes issues.",
                input_schema = schema, approval = { required = true, when = { action = { "delete_issue" } },
                    summary = "Delete issue {id}", note = "Deleting cannot be undone." } } })
            local listed = frozen_of(validated({ args = { action = "delete_issue", id = "7" } }), env({ entry = action_entry }))
            test.eq(listed.summary_template, "Delete issue {id}")
            test.eq(listed.description, "Deleting cannot be undone.")
            for _, value in ipairs({ "list_issues", "archive_all", "list_issues " }) do
                local other = frozen_of(validated({ args = { action = value, id = "7" } }), env({ entry = action_entry }))
                test.is_nil(other.summary_template, value)
                test.eq(other.description, "Lists and deletes issues.", value)
            end
        end)

        it("asks for a listed action by its own title and keeps the tool's title beside it", function()
            local schema = json.decode([[{"type":"object","properties":{
                "action":{"type":"string","enum":["list_issues","delete_issue"]},"id":{"type":"string"}}}]])
            local action_entry = entry({ meta = { type = "tool", title = "Issues", input_schema = schema,
                approval = { required = true, when = { action = { "delete_issue" } }, title = { delete_issue = "Delete issue" },
                    note = { delete_issue = "Deleting cannot be undone." } } } })
            local listed = frozen_of(validated({ args = { action = "delete_issue", id = "7" } }), env({ entry = action_entry }))
            test.eq(listed.title, "Delete issue")
            test.eq(listed.tool_title, "Issues")
            test.eq(listed.description, "Deleting cannot be undone.")
            local other = frozen_of(validated({ args = { action = "list_issues" } }), env({ entry = action_entry }))
            test.eq(other.title, "Issues")
        end)

        it("keeps JSON nulls in the arguments the card shows, outside the digest", function()
            local frozen = frozen_of(validated({ args = '{"to":["a@x.com",null],"cc":null}' }), env())
            test.eq(frozen.display_args.to[2], json.null)
            test.eq(frozen.display_args.cc, json.null)
            test.is_nil(frozen.args.cc)
            local plain = frozen_of(validated({ args = '{"to":["a@x.com"]}' }), env())
            test.eq(plain.intent_digest, frozen.intent_digest, "the digest covers what the caller runs, not the shown form")
        end)

        it("settles as changed_before_run when the entry is not the called tool", function()
            local _, wrong = freeze.call(validated(), env({ entry = entry({ id = "app.tools:other" }) }))
            test.eq(wrong.outcome, "changed_before_run")
            local _, no_id = freeze.call(validated(), env({ entry = entry({ id = false }) }))
            test.eq(no_id.outcome, "changed_before_run")
        end)

        it("gives the tool the same context as freeze (parity with the real caller)", function()
            local tool_context = { tenant = "acme", shared = "tool", ui_action_runtime = { token = "t" } }
            local session_context = { session_id = "s1", shared = "session", nested = { a = { 1, 2 } },
                attention_context_runtime = { token = "s" }, call_id = "forged" }
            local call = validated({ context = tool_context })
            local frozen = frozen_of(call, env({ session_context = session_context }))

            local received = nil
            local caller = tool_caller.new()
            caller.executor = {
                with_context = function(_, context)
                    return {
                        call = function(_, registry_id, args)
                            received = { context = context, registry_id = registry_id, args = args }
                            return { ok = true }, nil
                        end,
                    }
                end,
            }
            local results, err = caller:execute(session_context, { call_1 = validated({ context = tool_context }) })
            test.is_nil(err)
            test.is_nil(results.call_1.error)
            test.not_nil(received, "the capturing executor ran")
            test.eq(canonical_json.encode(received.context), canonical_json.encode(frozen.effective_context))
            test.eq(received.registry_id, frozen.registry_id)
            test.eq(canonical_json.encode(received.args), canonical_json.encode(frozen.args))
        end)

        it("keeps exact int64 digits in the digest", function()
            local low = frozen_of(validated({ args = '{"id":9007199254740992}' }), env())
            local high = frozen_of(validated({ args = '{"id":9007199254740993}' }), env())
            test.neq(low.intent_digest, high.intent_digest)
            local min = frozen_of(validated({ args = '{"id":-9223372036854775808}' }), env())
            test.eq(math.type(min.args.id), "integer")
            test.eq(string.format("%d", min.args.id), "-9223372036854775808")
        end)

        it("settles undecodable arguments with the caller's own error text", function()
            local bad = "{\"customer_id\": \"c_1042\""
            local frozen, failure = freeze.call(validated({ args = bad }), env())
            test.is_nil(frozen)
            test.eq(failure.outcome, "arguments")

            -- The text the caller returns today for the same call.
            local caller = tool_caller.new()
            local results, err = caller:execute({}, { call_1 = validated({ args = bad }) })
            test.is_nil(err)
            test.eq(failure.error, results.call_1.error)
            test.matches(failure.error, "^Failed to parse arguments: ")
        end)

        it("passes a call that validate marked invalid with its own error", function()
            local _, failure = freeze.call(validated({ valid = false, error = "Failed to get tool schema: gone" }), env())
            test.eq(failure.outcome, "invalid")
            test.eq(failure.error, "Failed to get tool schema: gone")
        end)

        it("settles a call whose tool entry is gone as changed_before_run", function()
            local _, failure = freeze.call(validated(), env({ entry = false }))
            test.eq(failure.outcome, "changed_before_run")
        end)
    end)

    describe("Tool approval freeze: delegation", function()
        it("takes the target from the validated call and keys the grant to it", function()
            local frozen = frozen_of(delegation_call("app.agents:worker"), delegation_env("app.agents:worker"))
            test.eq(frozen.row_type, "delegation")
            test.eq(frozen.delegate_target.agent_id, "app.agents:worker")
            test.eq(frozen.delegate_target.fingerprint, fingerprint.of_entry(agent_entry("app.agents:worker")))
            test.eq(frozen.identity.target_agent_id, "app.agents:worker")
            test.eq(frozen.identity.fingerprint,
                fingerprint.delegation(frozen.fingerprint, frozen.delegate_target.fingerprint))
            test.neq(frozen.identity.fingerprint, frozen.fingerprint)
        end)

        it("detects a delegation call by the delegation function ID", function()
            local options = delegation_env("app.agents:worker")
            options.row_type = nil
            local frozen = frozen_of(delegation_call("app.agents:worker"), options)
            test.eq(frozen.row_type, "delegation")
        end)

        it("settles as changed_before_run when session context names another target", function()
            local options = delegation_env("app.agents:worker", {
                session_context = { session_id = "s1", to_agent_id = "app.agents:admin" },
            })
            local frozen, failure = freeze.call(delegation_call("app.agents:worker"), options)
            test.is_nil(frozen)
            test.eq(failure.outcome, "changed_before_run")
            test.contains(failure.error, "app.agents:admin")
        end)

        it("prefers the call's agent_id when the call carries it", function()
            local call = delegation_call("app.agents:worker", { agent_id = "app.agents:worker" })
            test.not_nil(frozen_of(call, delegation_env("app.agents:worker")))
            local forged = delegation_call("app.agents:admin", { agent_id = "app.agents:worker" })
            local _, failure = freeze.call(forged, delegation_env("app.agents:worker"))
            test.eq(failure.outcome, "changed_before_run")
        end)

        it("gives another target, or a changed target agent, another grant key", function()
            local a = frozen_of(delegation_call("app.agents:worker"), delegation_env("app.agents:worker"))
            local b = frozen_of(delegation_call("app.agents:admin"), delegation_env("app.agents:admin"))
            test.neq(a.identity.target_agent_id, b.identity.target_agent_id)
            test.neq(a.intent_digest, b.intent_digest)
            test.neq(a.denial_key, b.denial_key)
            local redeployed = frozen_of(delegation_call("app.agents:worker"), delegation_env("app.agents:worker",
                { target = resolved_agent("app.agents:worker", "You help differently.") }))
            test.neq(redeployed.identity.fingerprint, a.identity.fingerprint)
        end)

        it("settles as changed_before_run when the resolved target is another agent", function()
            local _, wrong = freeze.call(delegation_call("app.agents:worker"),
                delegation_env("app.agents:worker", { target = resolved_agent("app.agents:admin") }))
            test.eq(wrong.outcome, "changed_before_run")
        end)

        it("puts the full delegate target into the denial key", function()
            local a = frozen_of(delegation_call("app.agents:worker"), delegation_env("app.agents:worker"))
            local redeployed = frozen_of(delegation_call("app.agents:worker"), delegation_env("app.agents:worker",
                { target = resolved_agent("app.agents:worker", "Changed prompt.") }))
            test.neq(a.denial_key, redeployed.denial_key)
        end)

        it("settles a delegation call without a target or a resolvable target agent", function()
            local _, no_target = freeze.call(delegation_call("app.agents:worker", { context = {} }),
                delegation_env("app.agents:worker"))
            test.eq(no_target.outcome, "changed_before_run")
            for _, reason in ipairs({ "agent_not_found", "agent_unavailable" }) do
                local _, unresolved = freeze.call(delegation_call("app.agents:worker"),
                    delegation_env("app.agents:worker", { target = false, target_failure = { reason = reason, error = "x" } }))
                test.eq(unresolved.outcome, reason)
            end
            local _, unreadable = freeze.call(delegation_call("app.agents:worker"), delegation_env("app.agents:worker",
                { target = false, target_failure = { reason = "agent_unreadable", error = "x" } }))
            test.eq(unreadable.outcome, "freeze_failed")
        end)
    end)

    describe("Tool approval fingerprints", function()
        it("is stable for equal entries and changes with kind, meta or data", function()
            local base = fingerprint.of_entry(entry())
            test.eq(fingerprint.of_entry(entry()), base)
            test.eq(fingerprint.of_entry(entry({ id = "app.tools:other" })), base, "the ID is not part of it")
            test.neq(fingerprint.of_entry(entry({ kind = "process.lua" })), base)
            test.neq(fingerprint.of_entry(entry({ meta = { type = "tool", title = "Delete customer!" } })), base)
            test.neq(fingerprint.of_entry(entry({ data = { source = "file://delete.lua", method = "main" } })), base)
            local _, err = fingerprint.of_entry({ meta = {} })
            test.not_nil(err)
        end)

        it("hashes canonical JSON, so key order does not matter", function()
            local a = fingerprint.digest(json.decode('{"a":1,"b":{"c":2,"d":3}}'))
            local b = fingerprint.digest(json.decode('{"b":{"d":3,"c":2},"a":1}'))
            test.eq(a, b)
        end)
    end)
end

return test.run_cases(define_tests)

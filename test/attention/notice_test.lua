local test = require("test")
local json = require("json")
local uuid = require("uuid")
local availability = require("attention_availability")
local approval_repo = require("approval_repo")
local session_repo = require("session_repo")
local message_repo = require("message_repo")
local writer = require("writer")
local fx = require("gate_fixtures")
local fixtures = require("availability_test")
local wait_for_boot = require("wait_for_boot")
local limited_log = require("limited_log")

local function groups(name)
    return fixtures.fixture(name).groups
end

local function define_tests()
    describe("Attention notices in storage", function()
        before_all(function() wait_for_boot.run() end)
        before_each(function() limited_log.reset() end)
        after_each(function() availability._logger = nil; fx.cleanup() end)

        it("S7.2 S7.3 S7.4 S7.9 stores the baseline and dedupes notices across writer restarts", function()
            local id = fx.new_session({ config = { keep = "preserved" } })
            local first = assert(writer.new(id))
            local row, err = first:update_attention_announced(groups("declaration_full.json"))
            test.is_nil(err); test.is_nil(row)
            test.eq(fx.count("messages", id), 0)
            test.is_true(session_repo.get(id).config.attention_announced.groups.reads)
            row, err = first:update_attention_announced(groups("declaration_config_off.json"))
            test.is_nil(err); test.not_nil(row)
            local stored = assert(message_repo.get(row.message_id))
            test.eq(stored.type, "system")
            test.eq(stored.metadata.system_action, "attention_availability")
            local stored_data, decode_err = json.decode(stored.data)
            test.is_nil(decode_err)
            fixtures.deep_eq(stored_data, row.data)
            test.eq(stored.date, row.date)
            local original_id = row.message_id
            local restarted = assert(writer.new(id))
            row, err = restarted:update_attention_announced(groups("declaration_config_off.json"))
            test.is_nil(err); test.is_nil(row)
            test.eq(fx.count("messages", id), 1)
            test.eq(session_repo.get(id).config.attention_announced.message_id, original_id)
            row = assert(restarted:update_attention_announced(groups("declaration_full.json")))
            test.eq(row.data.state, "available")
            local expected, expected_err = json.decode(fixtures.fixture("notice_available_again.json").data)
            test.is_nil(expected_err)
            fixtures.deep_eq(row.data, expected)
            test.eq(fx.count("messages", id), 2)
            test.eq(session_repo.get(id).config.keep, "preserved")
        end)

        it("S7.9 announces first-turn off once with the exact WARN and live row identity", function()
            local id = fx.new_session({ config = { keep = true } })
            local ctx = { session_id = id, config = { agent_id = "agent" }, writer = assert(writer.new(id)),
                turn_state = { ui_action_runtime = { attention_snapshot = { browser = true,
                    groups = groups("declaration_config_off.json") } } } }
            local events = {}
            local warnings = {}
            availability._logger = { warn = function(_, message, fields) warnings[#warnings + 1] = { message, fields } end }
            ctx.upstream = { send_message_update = function(_, message_id, kind, payload)
                events[#events + 1] = { message_id = message_id, kind = kind, data = payload }
                return true
            end }
            local a = { tools = { read = { registry_id = "wippy.agent.tools:attention_get_tree" } } }
            test.is_true(availability.announce(ctx, a, true))
            test.is_true(availability.announce(ctx, a, true))
            test.eq(#events, 1)
            test.eq(#warnings, 1)
            test.eq(warnings[1][1], "Attention availability changed. Set enabled: true in the app's attention configuration, or remove the Attention trait from the agent.")
            test.eq(warnings[1][2].reason, "reads=config_off,ui_actions=config_off,visual_capture=config_off,context_control=config_off")
            test.eq(events[1].kind, "attention_availability")
            test.eq(events[1].message_id, session_repo.get(id).config.attention_announced.message_id)
            test.eq(events[1].data.date, message_repo.get(events[1].message_id).date)
        end)

        it("FR-026 emits one notice and WARN per off on and group change and none when unchanged", function()
            local id = fx.new_session()
            local snapshot = { browser = true, groups = groups("declaration_full.json") }
            local ctx = { session_id = id, config = { agent_id = "attention-agent" }, writer = assert(writer.new(id)),
                turn_state = { ui_action_runtime = { attention_snapshot = snapshot } } }
            local events, warnings = {}, {}
            availability._logger = { warn = function(_, message, fields)
                warnings[#warnings + 1] = { message = message, fields = fields }
            end }
            ctx.upstream = { send_message_update = function(_, message_id, kind, payload)
                events[#events + 1] = { id = message_id, kind = kind, payload = payload }
                return true
            end }
            local agent = { tools = { read = { registry_id = "wippy.agent.tools:attention_get_tree" } } }
            test.is_true(availability.announce(ctx, agent, true))
            test.eq(#events, 0)
            test.eq(#warnings, 0)
            local partial = groups("declaration_full.json")
            partial.visual_capture = { available = false, reason = "capture_off" }
            local changed_groups = groups("declaration_full.json")
            changed_groups.ui_actions = { available = false, reason = "chat_hidden" }
            changed_groups.visual_capture = { available = false, reason = "chat_hidden" }
            for index, step in ipairs({
                { groups = groups("declaration_config_off.json"), state = "unavailable",
                    reason = "reads=config_off,ui_actions=config_off,visual_capture=config_off,context_control=config_off" },
                { groups = groups("declaration_full.json"), state = "available", reason = "available" },
                { groups = partial, state = "partial", reason = "visual_capture=capture_off" },
                { groups = changed_groups, state = "partial", reason = "ui_actions=chat_hidden,visual_capture=chat_hidden" },
            }) do
                snapshot.groups = step.groups
                test.is_true(availability.announce(ctx, agent, true))
                test.eq(#events, index, "one notice per change")
                test.eq(#warnings, index, "one WARN per change")
                test.eq(fx.count("messages", id), index)
                test.eq(events[index].kind, "attention_availability")
                test.eq(events[index].payload.data.state, step.state)
                test.eq(warnings[index].fields.reason, step.reason)
                test.is_true(availability.announce(ctx, agent, true))
                test.eq(#events, index, "unchanged step has no notice")
                test.eq(#warnings, index, "unchanged step has no WARN")
                test.eq(fx.count("messages", id), index, "unchanged step stores no notice")
            end
        end)

        it("FR-026 locks notice and state together and preserves unrelated config writers", function()
            local id = fx.new_session({ config = { existing = true } })
            local stale = assert(session_repo.get(id)).config
            local result = assert(approval_repo.update_attention_announced(id, groups("declaration_config_off.json"), uuid.v7()))
            stale.new_key = "new"
            assert(session_repo.update_session_meta(id, { config = stale }))
            local current = session_repo.get(id).config
            test.eq(current.attention_announced.message_id, result.row.message_id)
            test.eq(current.new_key, "new")
            test.is_true(current.existing)
        end)

        it("FR-026 failed notice insertion rolls back the announced state", function()
            local id = fx.new_session()
            local duplicate = uuid.v7()
            assert(message_repo.create_batch(id, { { message_id = duplicate, type = "system", data = "existing" } }))
            local result, err = approval_repo.update_attention_announced(id, groups("declaration_config_off.json"), duplicate)
            test.is_nil(result); test.not_nil(err)
            test.is_nil(session_repo.get(id).config.attention_announced)
            test.eq(fx.count("messages", id), 1)
        end)

        it("S7.8 FR-029 rejects context writes before commit and preserves committed writes", function()
            local id = fx.new_session()
            local state, err = session_repo.update_attention_context(id, true, nil, "agent:test", nil, function() return false end)
            test.is_nil(state); test.eq(err, "ATTENTION_CONTEXT_UNAVAILABLE")
            test.is_false(session_repo.get(id).attention_context.enabled)
            local committed = false
            state = assert(session_repo.update_attention_context(id, true, nil, "agent:test", nil, function() return true end,
                function() committed = true end))
            test.is_true(committed)
            test.is_true(state.enabled)
        end)
    end)
end

return test.run_cases(define_tests)

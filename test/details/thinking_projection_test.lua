local test = require("test")
local json = require("json")
local consts = require("consts")
local policy = require("policy")
local masks = require("masks")
local thinking = require("thinking")
local projection = require("projection")

local function equal(actual: any, expected: any)
    if actual == json.null or expected == json.null then
        test.eq(actual == json.null, expected == json.null); return
    end
    test.eq(type(actual), type(expected))
    if type(expected) ~= "table" then test.eq(actual, expected); return end
    for key, value in pairs(expected) do equal(actual[key], value) end
    for key in pairs(actual) do test.not_nil(expected[key], tostring(key) .. " unexpected") end
end

local function history(): any
    return {
        { message_id = "answer", type = "assistant", data = "Answer", metadata = {
            thinking = "Use SECRET-TOKEN to continue.", thinking_kind = "text",
            details = { v = 1, thinking = "full", policy_revision = 1 },
        } },
        { message_id = "private", type = "private_function", data = '{"token":"SECRET-TOKEN"}',
            metadata = { details = { masks = { arguments = { "/token" }, result = {} } } } },
        { message_id = "user", type = "user", data = "Question", metadata = {} },
    }
end

local function define_tests()
    test.describe("History thinking mask collection", function()
        local saved: any
        local level
        test.before_each(function()
            saved = { param = consts._details_param, app = policy._app, thinking = policy._thinking,
                tool = policy._tool, agent = policy._agent, current = policy.current, collect = thinking.collect }
            level = "full"
            consts._details_param = function(id)
                if id == consts.PARAM_IDS.SESSION_SHOW_THINKING then return level end
                return nil
            end
            policy._app = function() return "full" end
            policy._thinking = nil
            policy._tool, policy._agent = function() return {} end, function() return {} end
        end)
        test.after_each(function()
            consts._details_param, policy._app, policy._thinking = saved.param, saved.app, saved.thinking
            policy._tool, policy._agent, policy.current = saved.tool, saved.agent, saved.current
            thinking.collect = saved.collect
        end)

        test.it("none skips thinking collection and preserves projected rows", function()
            level = "none"
            local rows, old_memo = history(), {}
            -- Reproduce the old unconditional collection before projecting.
            saved.collect(rows, {}, old_memo, projection.metadata)
            local expected = { projection.row(rows[1], {}, {}, old_memo), projection.row(rows[3], {}, {}, old_memo) }
            local collected, reads = 0, 0
            thinking.collect = function(...)
                collected = collected + 1
                return saved.collect(...)
            end
            policy.current = function(...)
                reads = reads + 1
                return saved.current(...)
            end
            local memo = {}
            local actual = projection.rows(rows, {}, memo)
            equal(actual, expected)
            test.eq(collected, 0)
            test.eq(reads, 1, "only the assistant projection reads policy")
            test.is_nil(memo.thinking_values)
            test.eq(actual[1].details.thinking.availability, "restricted")
            test.is_nil(actual[1].details.thinking.text)
        end)

        test.it("full preserves output and masks values from private calls", function()
            local rows, old_memo = history(), {}
            saved.collect(rows, {}, old_memo, projection.metadata)
            local expected = { projection.row(rows[1], {}, {}, old_memo), projection.row(rows[3], {}, {}, old_memo) }
            local collected = 0
            thinking.collect = function(...)
                collected = collected + 1
                return saved.collect(...)
            end
            local memo: any = {}
            local actual = projection.rows(rows, {}, memo)
            equal(actual, expected)
            test.eq(collected, 1)
            test.is_true(memo.thinking_values["SECRET-TOKEN"])
            test.eq(actual[1].details.thinking.text, "Use " .. masks.HIDDEN .. " to continue.")
            test.eq(actual[1].details.thinking.preview.value, actual[1].details.thinking.text)
            test.is_true(actual[1].details.thinking.has_full)
            test.eq(rows[1].metadata.thinking, "Use SECRET-TOKEN to continue.")
        end)

        test.it("full descriptor without mask values exposes no text or preview", function()
            local descriptor = thinking.descriptor(history()[1].metadata, "full", nil)
            test.is_nil(descriptor.text)
            test.eq(descriptor.preview, json.null)
            test.is_false(descriptor.has_full)
        end)

        test.it("full history summary loads masks before exposing latest thinking", function()
            local rows, reads = history(), 0
            local repo = { list_by_session = function()
                reads = reads + 1
                return { messages = { rows[2], rows[1] }, has_more = false }
            end }
            local latest, count, err = projection.history_summary(repo, "session", {})
            test.is_nil(err)
            test.eq(count, 1)
            test.eq(reads, 2, "the latest full descriptor still triggers the session mask scan")
            test.eq(latest.details.thinking.text, "Use " .. masks.HIDDEN .. " to continue.")
            test.is_true(latest.details.thinking.has_full)
        end)

        test.it("full history summary skips the mask scan without captured thinking", function()
            for _, case in ipairs({
                { thinking = nil, kind = nil, availability = "not_captured" },
                { thinking = "", kind = "none", availability = "not_captured" },
                { thinking = "", kind = "withheld", availability = "provider_withheld" },
            }) do
                local rows, reads = history(), 0
                rows[1].metadata.thinking, rows[1].metadata.thinking_kind = case.thinking, case.kind
                local repo = {
                    list_by_session = function()
                        reads = reads + 1
                        return { messages = { rows[2], rows[1] }, has_more = false }
                    end,
                    remember_thinking_masks = function() error("no mask may be stored") end,
                }
                local latest, count, err = projection.history_summary(repo, "session", {})
                test.is_nil(err)
                test.eq(count, 1)
                test.eq(reads, 1, "no session mask scan without captured thinking")
                test.eq(latest.details.thinking.level, "full")
                test.eq(latest.details.thinking.availability, case.availability)
                test.is_nil(latest.details.thinking.text)
            end
        end)

        test.it("full row without mask values exposes no text or preview", function()
            local row = history()[1]
            for _, out in ipairs({ projection.row(row, {}), projection.row(row, {}, nil, {}) }) do
                test.eq(out.details.thinking.level, "full")
                test.is_nil(out.details.thinking.text)
                test.eq(out.details.thinking.preview, json.null)
                test.is_false(out.details.thinking.has_full)
                test.is_nil(out.metadata.thinking)
            end
        end)
    end)
end

return test.run_cases(define_tests)

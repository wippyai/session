local test = require("test")
local names = require("names")
local security = require("security")
local time = require("time")

local function item(id: string, extra: any?): any
    local frozen: any = { registry_id = "app.approval:named_tool", args = { action = "delete", id = id },
        summary_template = "Delete {id:name}", approval = { names = "app.approval:flow_names" } }
    for key, value in pairs(extra or {}) do frozen[key] = value end
    return { call_id = "call-" .. id, frozen = frozen }
end

local function define_tests()
    describe("Names on the approval card", function()
        it("asks the tool's function with the call, as the person of the session", function()
            local items = { item("flow-1"), item("actor") }
            names.resolve(items)
            test.eq(items[1].frozen.names.id, "Weekly invoice run")
            test.eq(items[2].frozen.names.id, assert(security.actor()):id())
        end)

        it("asks only for a sentence that names something and a tool that has the function", function()
            local plain, without = item("actor", { summary_template = "Delete {id}" }), item("actor", { approval = {} })
            names.resolve({ plain, without, { call_id = "call-invalid" } })
            test.is_nil(plain.frozen.names)
            test.is_nil(without.frozen.names)
        end)

        it("shows the card without a name when the function fails, knows none or answers something else", function()
            local items = { item("broken"), item("unknown"), item("unusable"),
                item("flow-1", { approval = { names = "app.approval:no_such_function" } }) }
            names.resolve(items)
            for _, one in ipairs(items) do test.is_nil(one.frozen.names, one.call_id) end
        end)

        it("waits once for the whole batch, for two seconds, and keeps the names that came in time", function()
            local items = { item("slow"), item("flow-1"), item("slow") }
            local start = time.now()
            names.resolve(items)
            local waited = time.now():sub(start):milliseconds()
            test.is_true(waited >= 1900 and waited < 4000, "waited " .. tostring(waited) .. " ms")
            test.eq(items[2].frozen.names.id, "Weekly invoice run")
            test.is_nil(items[1].frozen.names)
            test.is_nil(items[3].frozen.names)
        end)
    end)
end

return test.run_cases(define_tests)

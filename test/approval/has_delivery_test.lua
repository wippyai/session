local test = require("test")
local env = require("env")
local funcs = require("funcs")
local security = require("security")
local consts = require("consts")

local HAS_DELIVERY = "wippy.session.approval:has_delivery"
local SETTING = consts.ENV_IDS.APPROVAL_DELIVERY_FUNC_ID

local function define_tests()
    describe("approval delivery setting", function()
        test.after_each(function() assert(env.set(SETTING, "")) end)

        it("is off while no function is named", function()
            assert(env.set(SETTING, ""))
            local bound, err = funcs.call(HAS_DELIVERY)
            test.is_nil(err)
            test.eq(bound, false)
        end)

        it("is on once a function is named, also for a caller without rights of its own", function()
            assert(env.set(SETTING, "app.approvals:deliver"))
            local caller = assert(funcs.new():with_actor(security.new_actor("plain-user")))
            caller = assert(caller:with_scope(security.new_scope({})))
            local bound, err = caller:call(HAS_DELIVERY)
            test.is_nil(err)
            test.eq(bound, true)
        end)
    end)
end

return test.run_cases(define_tests)

local env = require("env")
local consts = require("consts")

-- wippy.session.approval:has_delivery: true when the approval_delivery
-- requirement names a function, so a request no chat window can show reaches
-- somebody. It answers any caller, takes no input and does not name the
-- function. A setting that cannot be read is an error, not an answer.
local has_delivery = {}

function has_delivery.run(): (boolean?, any?)
    local value, err = env.get(consts.ENV_IDS.APPROVAL_DELIVERY_FUNC_ID)
    if err and not errors.is(err, errors.NOT_FOUND) then return nil, err end
    return type(value) == "string" and value ~= "", nil
end

return has_delivery

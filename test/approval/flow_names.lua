local security = require("security")
local time = require("time")

local function names(request: any): (any, any)
    local id = request.args.id
    if id == "flow-1" and request.registry_id == "app.approval:named_tool" then return { id = "Weekly invoice run" } end
    if id == "actor" then return { id = assert(security.actor()):id() } end
    if id == "unusable" then return "Weekly invoice run" end
    if id == "slow" then
        time.sleep("20s")
        return { id = "Too late" }
    end
    if id == "broken" then return nil, errors.new({ kind = errors.INTERNAL, message = "broken on purpose" }) end
    return {}
end

return { names = names }

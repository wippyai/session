local json = require("json")
local security = require("security")
local consts = require("consts")

local viewer = {}

-- This memo belongs to one HTTP request and one session resource. Live
-- producers never create it or check with the Session process's actor.
function viewer.request(session: any, context: any?): any
    if not consts.details_viewer_check() then return {} end
    context = context or security
    local ok, actor = pcall(context.actor)
    local reader_id = nil
    if ok and actor then
        local identified, id = pcall(function() return actor:id() end)
        if identified and type(id) == "string" and id ~= "" then reader_id = id end
    end
    return { viewer = { context = context, reader_id = reader_id,
        resource = "session:" .. session.session_id,
        owner = reader_id ~= nil and reader_id == session.user_id, decisions = {} } }
end

function viewer.level(memo: any, part: string, agent_id: any, tool_id: any, level: string): string
    local check = memo and memo.viewer
    if not check then return level end
    agent_id = type(agent_id) == "string" and agent_id or nil
    tool_id = type(tool_id) == "string" and tool_id or nil
    local key = json.encode({ part, agent_id or json.null, tool_id or json.null, check.owner })
    local allowed = check.decisions[key]
    if allowed == nil then
        allowed = false
        if check.reader_id then
            -- A null ID is absent from the metadata, so a policy never reads a sentinel value.
            local meta = { part = part, viewer_is_owner = check.owner }
            if agent_id then meta.agent_id = agent_id end
            if tool_id then meta.tool_id = tool_id end
            local ok, result, err = pcall(check.context.can, "session.details.read", check.resource, meta)
            allowed = ok and result == true and err == nil
        end
        check.decisions[key] = allowed
    end
    if not allowed then return "none" end
    return level
end

return viewer

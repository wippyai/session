local tool_meta = require("tool_meta")
local registry = require("registry")
local time = require("time")
local json = require("json")
local logger = require("logger"):named("session.approval.private_tools")

local private_tools = {}
private_tools._now = nil :: any
private_tools._logger = nil :: any
private_tools._find = nil :: any
local recent, emitted, capped = {}, {}, 0

private_tools.REQUIRED = "private_approval_required"
private_tools.STRICT = "private_all_strict"
private_tools.MESSAGES = {
    private_approval_required = "Private tool needs approval, so it will not run. A private tool cannot show an approval card. Fix one of: remove its approval requirement (and use require: marked or all on the agent), or remove private: true and hide its content with display levels.",
    private_all_strict = "Private tool is not allowed under require: all_strict, so it will not run. A private tool cannot show an approval card. Fix one of: use require: all (private tools then run without approval), or remove private: true and hide its content with display levels.",
}

function private_tools.active(effective: any): boolean
    return type(effective) == "table" and effective.enforcement == "enforce" and effective.agent_opted_in == true
end

-- Approval marks are read with the same coercion as ordinary approval.
function private_tools.conflict(effective: any, row_type: any, id: any, ...): string?
    if not tool_meta.private(row_type, id, ...) then return nil end
    local entry = tool_meta.entry(id)
    if tool_meta.read(entry and entry.meta).required then return private_tools.REQUIRED end
    local schema = tool_meta.schema(id)
    if tool_meta.read(schema and schema.meta).required then return private_tools.REQUIRED end
    for index = 1, select("#", ...) do
        local meta = select(index, ...)
        if tool_meta.read(meta).required then return private_tools.REQUIRED end
    end
    if effective and effective.require == "all_strict" then return private_tools.STRICT end
    return nil
end

-- Only identifiers and policy settings reach this logger. Log limits never
-- participate in a policy decision. Idle keys without suppressed events expire.
function private_tools.log(phase: string, reason: string, ctx: any, tool_id: any, call_id: any, effective: any,
                           message: string?)
    local now = private_tools._now and private_tools._now() or time.now():unix()
    local agent_id = ctx and ctx.config and ctx.config.agent_id
    local key = tostring(tool_id) .. "\0" .. tostring(agent_id) .. "\0" .. reason .. "\0" .. phase
    local previous = recent[key]
    if previous and now - previous.at < 60 then previous.suppressed = previous.suppressed + 1; return end
    while emitted[1] and now - emitted[1] >= 60 do table.remove(emitted, 1) end
    if #emitted >= 100 then capped = capped + 1; return end
    for old_key, value in pairs(recent) do
        if old_key ~= key and value.suppressed == 0 and now - value.at >= 60 then recent[old_key] = nil end
    end
    local fields = {
        phase = phase, reason = reason, agent_id = agent_id or json.null, tool_id = tool_id or json.null,
        session_id = ctx and ctx.session_id or json.null, call_id = call_id or json.null,
        require = effective and effective.require or json.null,
        enforcement = effective and effective.enforcement or json.null,
        suppressed = (previous and previous.suppressed or 0) + capped,
    }
    recent[key], capped = { at = now, suppressed = 0 }, 0
    emitted[#emitted + 1] = now
    local sink = private_tools._logger or logger
    if message then sink:info(message, fields) else sink:error(private_tools.MESSAGES[reason], fields) end
end

-- Copy only when filtering a tool. Keep cached agents and no-op identity intact.
-- Run at each load, so overlays and additions are checked too.
function private_tools.bind(ctx: any, agent: any, effective: any): any
    if type(agent) ~= "table" then return agent end
    local bound = agent
    local allowed_private = {}
    for key, tool in pairs(agent.tools or {}) do
        local row_type = tool.agent_id and "delegation" or "function"
        local reason = private_tools.conflict(effective, row_type, tool.registry_id, tool.meta)
        if reason then private_tools.log("bind", reason, ctx, tool.registry_id, nil, effective) end
        if reason and private_tools.active(effective) then
            if bound == agent then
                bound = setmetatable({}, getmetatable(agent))
                for field, value in pairs(agent) do bound[field] = value end
                bound.tools = {}
                for name, value in pairs(agent.tools) do bound.tools[name] = value end
            end
            bound.tools[key] = nil
        else
            if private_tools.active(effective) and effective.require == "all"
                and tool_meta.private(row_type, tool.registry_id, tool.meta) then
                allowed_private[#allowed_private + 1] = tool.registry_id
            end
        end
    end
    if #allowed_private > 0 then
        table.sort(allowed_private)
        local ids = table.concat(allowed_private, ", ")
        private_tools.log("bind", "private_all_allowed", ctx, ids, nil, effective,
            "require: all lets these private tools run without approval: " .. ids
            .. ". Use require: all_strict to forbid private tools in this agent.")
    end
    return bound
end

-- Scans the registered tools once and logs each private tool that needs
-- approval. The node-level service private_tools_scan calls it once per node
-- start. Returns the number of conflicts and the number of tools scanned, or
-- nil and the read error, which it also logs: a failed scan never passes for a
-- clean one.
function private_tools.startup(): (number?, string?, number?)
    local entries, err = (private_tools._find or registry.find)({ ["meta.type"] = "tool" })
    if err or type(entries) ~= "table" then
        local reason = tostring(err or "registry returned no tool list")
        ;(private_tools._logger or logger):warn("private tool scan could not read the registry",
            { phase = "startup", error = reason })
        return nil, reason
    end
    local conflicts = 0
    for _, entry in ipairs(entries) do
        if tool_meta.private("function", nil, entry.meta) and tool_meta.read(entry.meta).required then
            conflicts = conflicts + 1
            private_tools.log("startup", private_tools.REQUIRED, nil, entry.id, nil, nil)
        end
    end
    return conflicts, nil, #entries
end

function private_tools.reset_logs()
    recent, emitted, capped = {}, {}, 0
end

return private_tools

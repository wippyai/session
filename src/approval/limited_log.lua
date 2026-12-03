local time = require("time")
local json = require("json")
local limited_log = {}
local recent, emitted, capped = {}, {}, 0
limited_log._now = nil :: any

local error_classes = { storage = true, json_encode = true, json_decode = true,
    delivery = true, permission_denied = true, unknown = true }

function limited_log.emit(sink, level, message, phase, reason, ctx, tool_id, call_id, effective, clock, error_class)
    local now = (clock or limited_log._now or function() return time.now():unix() end)()
    local agent_id = ctx and ctx.config and ctx.config.agent_id
    local key = tostring(tool_id) .. "\0" .. tostring(agent_id) .. "\0" .. reason .. "\0" .. phase
    local previous = recent[key]
    if previous and now - previous.at < 60 then previous.suppressed = previous.suppressed + 1; return false end
    while emitted[1] and now - emitted[1] >= 60 do table.remove(emitted, 1) end
    if #emitted >= 100 then capped = capped + 1; return false end
    for old_key, value in pairs(recent) do
        if old_key ~= key and value.suppressed == 0 and now - value.at >= 60 then recent[old_key] = nil end
    end
    local fields = {
        phase = phase, reason = reason, agent_id = agent_id or json.null, tool_id = tool_id or json.null,
        session_id = ctx and ctx.session_id or json.null, call_id = call_id or json.null,
        require = effective and effective.require or json.null, enforcement = effective and effective.enforcement or json.null,
        suppressed = (previous and previous.suppressed or 0) + capped,
    }
    if error_class ~= nil then fields.error_class = error_classes[error_class] and error_class or "unknown" end
    recent[key], capped = { at = now, suppressed = 0 }, 0
    emitted[#emitted + 1] = now
    sink[level](sink, message, fields)
    return true
end

-- Approval-owned persistence and delivery boundaries retain their original
-- return values and exceptions. Diagnostics contain only fixed operation data.
function limited_log.operation(sink, message, phase, reason, ctx, error_class, work)
    local ok, value, err, extra = pcall(work)
    if not ok or err then
        limited_log.emit(sink, "warn", message, phase, reason, ctx, nil, nil, nil, nil, error_class)
    end
    if not ok then error(value, 0) end
    return value, err, extra
end

function limited_log.reset()
    recent, emitted, capped = {}, {}, 0
end

return limited_log

local tool_meta = require("tool_meta")
local approval_meta = require("approval_meta")
local limited_log = require("limited_log")
local time = require("time")
local logger = require("logger"):named("session.attention.availability")

local availability = {}
availability._logger = nil :: any
availability.GROUPS = { "reads", "ui_actions", "visual_capture", "context_control" }
availability.FORCED = { disconnected = true, config_off = true, actions_off = true, capture_off = true }
local reasons = { config_off = true, actions_off = true, capture_off = true, no_action_host = true,
    chat_hidden = true, disconnected = true }
local tools = {}
for _, name in ipairs({ "attention_find_semantic", "attention_find_css", "attention_get_node", "attention_get_tree",
    "attention_get_geometry", "attention_get_cursor", "attention_get_focus", "attention_get_selection", "attention_hit_test" }) do
    tools["wippy.agent.tools:" .. name] = "reads"
end
tools["wippy.agent.tools:attention_context_set"] = "context_control"
for _, name in ipairs({ "ui_action_highlight", "ui_action_confirm", "ui_action_select" }) do
    tools["wippy.agent.tools:" .. name] = "ui_actions"
end
tools["wippy.agent.tools:ui_action_capture_visual"] = "visual_capture"
availability.TOOLS = tools
availability.RECEIPT = "wippy.agent.tools:attention_read_receipt"

local function copy(value)
    if type(value) ~= "table" then return value end
    local result = {}
    for key, member in pairs(value) do result[key] = copy(member) end
    return result
end

local function only(value, keys)
    if type(value) ~= "table" then return false end
    for key in pairs(value) do if not keys[key] then return false end end
    return true
end

function availability.surface(value)
    return type(value) == "string" and #value >= 1 and #value <= 160
        and value:match("^[A-Za-z0-9._:-]+$") ~= nil
end

function availability.off(reason)
    local groups = {}
    for _, group in ipairs(availability.GROUPS) do groups[group] = { available = false, reason = reason } end
    return groups
end

function availability.parse(value)
    if not only(value, { surface_id = true, revision = true, groups = true })
        or not availability.surface(value.surface_id) or type(value.revision) ~= "number"
        or value.revision < 1 or value.revision > 9007199254740991 or value.revision % 1 ~= 0
        or not only(value.groups, { reads = true, ui_actions = true, visual_capture = true, context_control = true }) then
        return nil
    end
    for _, group in ipairs(availability.GROUPS) do
        local state = value.groups[group]
        if not only(state, { available = true, reason = true }) or type(state.available) ~= "boolean"
            or state.available and state.reason ~= nil or not state.available and not reasons[state.reason] then return nil end
    end
    local result = copy(value)
    for _, group in ipairs(availability.GROUPS) do
        if result.groups[group].reason == "config_off" then result.groups = availability.off("config_off"); return result end
    end
    for _, group in ipairs(availability.GROUPS) do
        if result.groups[group].reason == "actions_off" then
            result.groups.ui_actions = { available = false, reason = "actions_off" }
            result.groups.visual_capture = { available = false, reason = "actions_off" }
        end
    end
    if not result.groups.ui_actions.available then result.groups.visual_capture = copy(result.groups.ui_actions) end
    return result
end

local function same(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) ~= "table" then return a == b end
    for key, value in pairs(a) do if not same(value, b[key]) then return false end end
    for key in pairs(b) do if a[key] == nil then return false end end
    return true
end

-- A tombstone outlives relay messages that a dead connection left in flight.
-- After this time a late declaration is not possible, so the tombstone goes.
local TOMBSTONE_SECONDS = 300
availability._now = nil :: any
local function now() return (availability._now or function() return time.now():unix() end)() end

local tracker = {}
tracker.__index = tracker
function availability.new()
    return setmetatable({ sessions = {}, disconnected = {} }, tracker)
end

function tracker:input(session_id, conn_pid, value, live)
    if self.disconnected[conn_pid] then return false, "invalid_attention_availability" end
    local connections = self.sessions[session_id] or {}
    self.sessions[session_id] = connections
    local current = connections[conn_pid] or {}
    connections[conn_pid] = current
    if current.disconnected then return false, "invalid_attention_availability" end
    local parsed = availability.parse(value)
    if current.surface_id and type(value) == "table" and availability.surface(value.surface_id)
        and current.surface_id ~= value.surface_id then return false, "attention_surface_mismatch" end
    if not parsed then
        current.invalid = value == nil and not live and "host_unsupported" or "malformed_declaration"
        return false, "invalid_attention_availability"
    end
    if current.accepted and (parsed.revision < current.accepted.revision
        or live and parsed.revision == current.accepted.revision) then
        if not live then current.invalid = "malformed_declaration" end
        return false, "stale_attention_availability"
    end
    if current.accepted and parsed.revision == current.accepted.revision and not same(value, current.submitted) then
        current.invalid = "malformed_declaration"
        return false, "invalid_attention_availability"
    end
    current.surface_id, current.accepted, current.submitted, current.invalid = parsed.surface_id, parsed, copy(value), nil
    return true
end

function tracker:snapshot(session_id, conn_pid, bound)
    if not conn_pid then return { browser = false, groups = availability.off("not_browser_turn") } end
    local current = (self.sessions[session_id] or {})[conn_pid] or {}
    local result = copy(current.accepted or {})
    result.surface_id = result.surface_id or current.surface_id
    result.browser, result.conn_pid = true, conn_pid
    if current.invalid or not current.accepted then result.groups = availability.off(current.invalid or "host_unsupported") end
    if not bound then
        for _, group in ipairs(availability.GROUPS) do
            if result.groups[group].available then result.groups[group] = { available = false, reason = "disconnected" } end
        end
    end
    return result
end

function tracker:drop_connection(conn_pid)
    local changed, at = {}, now()
    for pid, dropped_at in pairs(self.disconnected) do
        if at - dropped_at >= TOMBSTONE_SECONDS then self.disconnected[pid] = nil end
    end
    for session_id, connections in pairs(self.sessions) do
        local current = connections[conn_pid]
        if current and not current.disconnected then
            self.disconnected[conn_pid] = at
            connections[conn_pid] = { invalid = "disconnected", surface_id = current.surface_id, disconnected = true }
            changed[#changed + 1] = session_id
        end
    end
    return changed
end

-- Queued activation still needs the disconnected surface identity. Once the
-- session has settled, retain only the connection tombstone so delayed relay
-- declarations cannot recreate a bucket or restore a dead connection.
function tracker:prune(session_id, pending)
    if pending then return end
    local connections = self.sessions[session_id]
    if not connections then return end
    for conn_pid, current in pairs(connections) do
        if current.disconnected then connections[conn_pid] = nil end
    end
    if next(connections) == nil then self.sessions[session_id] = nil end
end

function availability.reduce(snapshot, conn_pid, groups, revision)
    if not snapshot or snapshot.conn_pid ~= conn_pid then return false end
    if revision and snapshot.revision and revision <= snapshot.revision then return false end
    local changed = false
    for _, group in ipairs(availability.GROUPS) do
        local state = groups[group]
        if state and not state.available and availability.FORCED[state.reason] and snapshot.groups[group].available then
            snapshot.groups[group] = copy(state)
            changed = true
        end
    end
    if changed then snapshot.dirty = true end
    return changed
end

function availability.update(ctx, update)
    availability.reduce(availability.snapshot(ctx), update.conn_pid, update.groups, update.revision)
    local pending = ctx.attention_pending_runtime
    if pending then availability.reduce(pending.attention_snapshot, update.conn_pid, update.groups, update.revision) end
    if ctx.attention_activation_losses then ctx.attention_activation_losses[#ctx.attention_activation_losses + 1] = update end
end

function availability.has_tools(agent)
    for _, tool in pairs(agent and agent.tools or {}) do if tools[tool.registry_id] then return true end end
    return false
end

function availability.snapshot(ctx)
    local state = ctx.turn_state
    local runtime = state and state.ui_action_runtime
    local snapshot = runtime and runtime.attention_snapshot
    if snapshot and type(runtime.expires_at) == "number" and runtime.expires_at <= time.now():unix_nano() / 1000000000 then
        availability.reduce(snapshot, snapshot.conn_pid, availability.off("disconnected"))
    end
    return snapshot or { browser = false, groups = availability.off("not_browser_turn") }
end

function availability.allowed(ctx, id, meta)
    if id == availability.RECEIPT then return false end
    local snapshot = availability.snapshot(ctx)
    local group = tools[id]
    if group then return snapshot.groups[group].available end
    local entry = tool_meta.entry(id)
    if approval_meta.read(entry and entry.meta).tool_asks_user or approval_meta.read(meta).tool_asks_user then
        local surfaces = ctx.approval_surfaces
        return snapshot.browser == true and surfaces ~= nil and surfaces.connections ~= nil
            and surfaces.connections[snapshot.conn_pid] == true
    end
    return true
end

-- Recheck at the executor boundary, after the caller has prepared its actor,
-- scope and context. Only the validated call supplies the tool's metadata.
function availability.attach(caller, ctx, validated, unavailable)
    local original = caller.executor
    if original == nil then return function() end end
    local function wrap(executor, call_id)
        local function refused(id)
            local call = call_id and validated and validated[call_id]
            if call and call.registry_id == id and not availability.allowed(ctx, id, call.meta) then
                unavailable[call_id] = true
                return true
            end
            return false
        end
        return {
            with_actor = function(_, actor)
                local next_executor, err = executor:with_actor(actor)
                if not next_executor then return nil, err end
                return wrap(next_executor, call_id), err
            end,
            with_scope = function(_, scope)
                local next_executor, err = executor:with_scope(scope)
                if not next_executor then return nil, err end
                return wrap(next_executor, call_id), err
            end,
            with_context = function(_, context)
                local next_executor, err = executor:with_context(context)
                if not next_executor then return nil, err end
                return wrap(next_executor, context.call_id or call_id), err
            end,
            async = function(_, id, args)
                if refused(id) then return nil, "Tool unavailable for this turn" end
                return executor:async(id, args)
            end,
            call = function(_, id, args)
                if refused(id) then return nil, "Tool unavailable for this turn" end
                return executor:call(id, args)
            end,
        }
    end
    caller.executor = wrap(original, nil)
    return function() caller.executor = original end
end

function availability.bind(ctx, agent)
    local bound = agent
    for key, tool in pairs(agent.tools or {}) do
        if not availability.allowed(ctx, tool.registry_id, tool.meta) then
            if bound == agent then
                bound = setmetatable({}, getmetatable(agent))
                for field, value in pairs(agent) do bound[field] = value end
                bound.tools = {}
                for name, value in pairs(agent.tools) do bound.tools[name] = value end
            end
            bound.tools[key] = nil
        end
    end
    return bound
end

function availability.notice(groups)
    local data = { state = "available", unavailable_groups = {}, reasons = {} }
    for _, group in ipairs(availability.GROUPS) do
        if not groups[group].available then
            data.unavailable_groups[#data.unavailable_groups + 1] = group
            data.reasons[group] = groups[group].reason
        end
    end
    if #data.unavailable_groups == 4 then data.state = "unavailable"
    elseif #data.unavailable_groups > 0 then data.state = "partial" end
    return data
end

function availability.note(groups)
    local data = availability.notice(groups)
    if #data.unavailable_groups == 0 then return nil end
    return "Attention is unavailable: " .. table.concat(data.unavailable_groups, ", ")
        .. ". Continue with the conversation and the other tools. Earlier interface observations do not show the current interface. Do not claim to see the interface."
end

function availability.compare(current, groups)
    local vector, changed = {}, false
    for _, group in ipairs(availability.GROUPS) do
        vector[group] = groups[group].available
        local previous = current and current.groups and current.groups[group]
        if previous == nil then previous = true end
        if previous ~= vector[group] then changed = true end
    end
    return vector, changed
end

function availability.announce(ctx, agent, eligible)
    local snapshot = availability.snapshot(ctx)
    if not eligible or not snapshot.browser or not availability.has_tools(agent) then return true end
    local groups = copy(snapshot.groups)
    local vector = availability.compare(nil, groups)
    local row, err = ctx.writer:update_attention_announced(groups)
    if err then return nil, err end
    local _, changed_during_write = availability.compare({ groups = vector }, snapshot.groups)
    snapshot.dirty = changed_during_write or nil
    if not row then
        if snapshot.dirty then return availability.announce(ctx, agent, true) end
        return true
    end
    local message, fields = "Attention availability changed.", {}
    for _, group in ipairs(availability.GROUPS) do
        local state = groups[group]
        if not state.available then
            fields[#fields + 1] = group .. "=" .. state.reason
            if state.reason == "config_off" or state.reason == "actions_off" or state.reason == "capture_off" then
                message = "Attention availability changed. Set enabled: true in the app's attention configuration, or remove the Attention trait from the agent."
            end
        end
    end
    limited_log.emit(availability._logger or logger, "warn", message, "attention_availability", #fields > 0 and table.concat(fields, ",") or "available",
        ctx, nil, nil, ctx.tool_approval_policy)
    local payload = {
        message_id = row.message_id, date = row.date, data = row.data,
    }
    local sent, send_err = ctx.upstream:send_message_update(row.message_id, "attention_availability", payload)
    if not sent then sent, send_err = ctx.upstream:send_message_update(row.message_id, "attention_availability", payload) end
    if not sent then
        (availability._logger or logger):warn("Attention availability live notice delivery failed.", {
            session_id = ctx.session_id, message_id = row.message_id, phase = "attention_availability",
        })
    end
    if snapshot.dirty then return availability.announce(ctx, agent, true) end
    return true
end

return availability

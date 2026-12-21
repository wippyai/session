local consts = require("consts")
local masks = require("masks")
local registry = require("registry")
local agent_context = require("agent_context")
local tools = require("tools")
local logger = require("logger"):named("session.details")
local tool_meta = require("tool_meta")
local limited_log = require("limited_log")

local policy: any = { PARTS = { "arguments", "result", "error", "timing", "thinking" },
    TOOL_PARTS = { "arguments", "result", "error", "timing" }, TRAIT_ID = "wippy.session.traits:call_details" }
local rank = { none = 0, summary = 1, full = 2 }
policy._app = nil :: any
policy._tool = nil :: any
policy._agent = nil :: any
policy._get_raw_spec = nil :: any
policy._thinking = nil :: any

local function diagnostic(message: string, reason: string, agent_id: any, tool_id: any)
    limited_log.emit(logger, "warn", message, "call_details", reason,
        { config = { agent_id = agent_id } }, tool_id)
end

function policy.level(value: any): string
    if rank[value] ~= nil then return value end
    return "none"
end

function policy.lowest(left: any, right: any): string
    left, right = policy.level(left), policy.level(right)
    return rank[left] <= rank[right] and left or right
end

local function registry_tool(id: any, memo: any?): any
    if type(id) ~= "string" or id == "" then return {} end
    if memo then
        memo.entries = memo.entries or {}
        if memo.entries[id] ~= nil then return memo.entries[id] end
    end
    local entry, err = tool_meta.entry(id)
    if err then error(err, 0) end
    entry = entry or {}
    if memo then memo.entries[id] = entry end
    return entry
end

function policy.tool(id: any, memo: any?): any
    if policy._tool then return policy._tool(id) end
    return registry_tool(id, memo)
end

function policy.private_tool(id: any, memo: any?, meta: any?): boolean
    if memo and memo[id] ~= nil then return memo[id] or (type(meta) == "table" and meta.private == true) end
    local entry = registry_tool(id, memo)
    local overlay = policy._tool and policy._tool(id) or {}
    local private = tool_meta.private_entry("function", id, entry, overlay.meta, meta)
    if memo and type(id) == "string" then memo[id] = private end
    return private
end

local function matches_name(entry: any, name: string): boolean
    local meta = entry.meta or {}
    -- Reuse wippy.agent.discovery:tools.get_tool_name (discovery/tools.lua),
    -- the name emitted by get_tool_schema and stored by the approval gate.
    return entry.id == name or entry.name == name or meta.llm_alias == name
        or tools.get_tool_name(entry) == name
end

-- Legacy peers can name tools removed from the registry. Unknown identities
-- are not evidence of public visibility; conflicting aliases also fail closed.
function policy.public_name(name: string, memo: any?): boolean
    if memo then
        memo.public_names = memo.public_names or {}
        if memo.public_names[name] ~= nil then return memo.public_names[name] end
        memo.peer_entries = memo.peer_entries or registry.find({ ["meta.type"] = "tool" }) or {}
    end
    local found = false
    for _, entry in ipairs(memo and memo.peer_entries or registry.find({ ["meta.type"] = "tool" }) or {}) do
        local meta = entry.meta or {}
        if matches_name(entry, name) then
            local private = policy.private_tool(entry.id, memo, meta)
            if private then
                if memo then memo.public_names[name] = false end
                return false
            end
            found = true
        end
    end
    if memo then memo.public_names[name] = found end
    return found
end

-- A bulk offer cannot disclose private tool identities on another card.
function policy.private_scope(scope: any, private_names: any?, memo: any?): boolean
    if type(scope) ~= "table" or type(scope.tools) ~= "table" then return true end
    if scope.scope ~= "tool" and scope.scope ~= "batch" and scope.scope ~= "session" then return true end
    if #scope.tools == 0 or type(scope.covered) ~= "table" or #scope.covered == 0
        or scope.covered_count ~= #scope.covered then return true end
    for _, call in ipairs(scope.covered) do
        if type(call) ~= "table" or type(call.approval_id) ~= "string" then return true end
    end
    for _, tool in ipairs(scope.tools) do
        if type(tool) ~= "table" or type(tool.registry_id) ~= "string" or tool.registry_id == ""
            or type(tool.fingerprint) ~= "string" then return true end
        if (private_names and private_names[tool.registry_id])
            or (not tool.target_agent_id and policy.private_tool(tool.registry_id, memo)) then return true end
    end
    return false
end

function policy.agent(config: any, agent_id: any, tool_id: any?): any
    if policy._agent then return policy._agent(config, agent_id) end
    if type(agent_id) ~= "string" or agent_id == "" then return {} end
    local spec = (policy._get_raw_spec or agent_context.get_raw_spec)(agent_id)
    if type(spec) ~= "table" then
        diagnostic("call details agent could not be read", "agent_unreadable", agent_id, tool_id)
        return false
    end
    return spec.traits or {}
end

local function valid_layer(layer: any, tools: boolean): boolean
    if layer == nil then return true end
    if type(layer) ~= "table" then return false end
    for key, value in pairs(layer) do
        if key == "tools" and tools then
            if type(value) ~= "table" then return false end
            for id, override in pairs(value) do
                if type(id) ~= "string" or not valid_layer(override, false) then return false end
            end
        elseif rank[value] == nil or (key ~= "thinking" and key ~= "arguments"
            and key ~= "result" and key ~= "error" and key ~= "timing") then
            return false
        end
    end
    return true
end

function policy.trait(traits: any): any
    if traits == nil then return {} end
    if type(traits) ~= "table" then return false end
    local found, context = false, {}
    for _, entry in ipairs(traits) do
        local id = type(entry) == "table" and entry.id or entry
        if id == policy.TRAIT_ID then
            if found then return false end
            found = true
            if type(entry) == "table" then context = entry.context else context = {} end
            if context == nil then context = {} end
        end
    end
    if not valid_layer(context, true) then return false end
    return context
end

-- Omitted limits inherit; malformed limits deny.
function policy.resolve(app: any, agent: any, display: any, session: any, tool_id: any, agent_id: any?): any
    local levels: any = {}
    local valid_agent = agent ~= false and valid_layer(agent, true)
    if not valid_agent then diagnostic("invalid call details agent trait", "invalid_trait", agent_id, tool_id) end
    local override = valid_agent and type(agent) == "table" and type(agent.tools) == "table" and agent.tools[tool_id] or nil
    for _, part in ipairs(policy.PARTS) do
        local value = type(app) == "table" and app[part] or app
        local level = policy.level(value)
        if not valid_agent then level = "none" end
        for _, layer in ipairs({ agent == nil and {} or agent, override == nil and {} or override,
            display == nil and {} or display, session == nil and {} or session }) do
            if type(layer) ~= "table" then level = "none"
            elseif layer[part] ~= nil then
                if rank[layer[part]] == nil then
                    diagnostic("invalid call details part level", "invalid_level_" .. part, agent_id, tool_id)
                end
                level = policy.lowest(level, layer[part])
            end
        end
        levels[part] = level
    end
    return levels
end

function policy.revision(config: any): number
    local revision = type(config) == "table" and config.details_revision or nil
    if type(revision) == "number" and revision >= 0 and revision % 1 == 0 then return revision end
    return 0
end

function policy.current(config: any, agent_id: any, tool_id: any, arguments: any, memo: any?): any
    config = type(config) == "table" and config or {}
    agent_id = agent_id or config.agent_id
    local entry = policy.tool(tool_id, memo)
    local meta = type(entry.meta) == "table" and entry.meta or {}
    local display = meta.display
    local tool_level = policy._app and policy._app() or consts.session_show_tool_details(
        { config = { agent_id = agent_id } }, tool_id)
    local app: any = { thinking = policy._thinking and policy._thinking() or consts.session_show_thinking() }
    for _, part in ipairs(policy.TOOL_PARTS) do app[part] = tool_level end
    local traits = policy.agent(config, agent_id, tool_id)
    local levels = policy.resolve(app, policy.trait(traits), display, config.call_details, tool_id, agent_id)
    -- Runtime trait overlays can lower the registry ceiling, never replace it.
    local active = config.active_traits
    if active == nil or active == false then active = {} end
    local overlay = policy.resolve(app, policy.trait(active), nil, nil, tool_id, agent_id)
    for _, part in ipairs(policy.PARTS) do levels[part] = policy.lowest(levels[part], overlay[part]) end
    local marked, schema_valid = masks.schema(meta.input_schema or entry.input_schema, arguments)
    local sensitive = type(display) == "table" and display.sensitive or nil
    local paths = { arguments = marked, result = {} }
    if not schema_valid then
        levels.arguments, paths.arguments = "none", { "" }
        diagnostic("invalid call details input schema", "invalid_input_schema", agent_id, tool_id)
    end
    if sensitive ~= nil and type(sensitive) ~= "table" then
        levels.arguments, levels.result, levels.error = "none", "none", "none"
        paths.arguments, paths.result = { "" }, { "" }
        diagnostic("invalid call details sensitive marks", "invalid_sensitive_marks", agent_id, tool_id)
    elseif sensitive then
        for _, part in ipairs({ "arguments", "result" }) do
            if sensitive[part] ~= nil then
                if masks.valid(sensitive[part]) then paths[part] = masks.union(paths[part], sensitive[part])
                else
                    levels[part], paths[part] = "none", { "" }
                    if part == "result" then levels.error = "none" end
                    diagnostic("invalid call details mask", "invalid_mask_" .. part, agent_id, tool_id)
                end
            end
        end
    end
    levels.masks = paths
    return levels
end

function policy.stamp(config: any, agent_id: any, tool_id: any, arguments: any): any
    local stamp = policy.current(config, agent_id, tool_id, arguments)
    stamp.thinking = nil
    stamp.v, stamp.policy_revision = 1, 1
    return stamp
end

function policy.valid_stamp(stamp: any): boolean
    if type(stamp) ~= "table" or stamp.v ~= 1 or type(stamp.policy_revision) ~= "number"
        or stamp.policy_revision < 1 or stamp.policy_revision % 1 ~= 0 or type(stamp.masks) ~= "table" then return false end
    for _, part in ipairs(policy.TOOL_PARTS) do if rank[stamp[part]] == nil then return false end end
    return masks.valid(stamp.masks.arguments) and masks.valid(stamp.masks.result)
end

function policy.read(stamp: any, current: any): any
    local out: any = { masks = { arguments = {}, result = {} } }
    local valid = policy.valid_stamp(stamp)
    for _, part in ipairs(policy.TOOL_PARTS) do
        out[part] = valid and policy.lowest(stamp[part], current[part]) or "none"
    end
    if valid then
        out.masks.arguments = masks.union(stamp.masks.arguments, current.masks.arguments)
        out.masks.result = masks.union(stamp.masks.result, current.masks.result)
    end
    return out
end

function policy.thinking_stamp(config: any, agent_id: any): any
    -- With the app switch at none no layer can raise thinking, so skip the
    -- agent lookup and its diagnostics for every step of every session.
    local app = policy._thinking and policy._thinking() or consts.session_show_thinking()
    if policy.level(app) == "none" then return { v = 1, thinking = "none", policy_revision = 1 } end
    return { v = 1, thinking = policy.current(config, agent_id, nil, nil).thinking, policy_revision = 1 }
end

function policy.read_thinking(stamp: any, current: any): string
    if type(stamp) ~= "table" or stamp.v ~= 1 or rank[stamp.thinking] == nil
        or type(stamp.policy_revision) ~= "number" or stamp.policy_revision < 1
        or stamp.policy_revision % 1 ~= 0 then return "none" end
    return policy.lowest(stamp.thinking, current)
end

return policy

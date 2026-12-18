-- Reads the raw spec of an agent the way agent_context:load_agent resolves it:
-- the wippy.agent:resolver contract first, then the agent registry by ID and
-- by name. An agent supplied by a resolver binding has no registry entry.
local contract = require("contract")
local security = require("security")
local agent_registry = require("agent_registry")

local agent_spec = {}

local RESOLVER_CONTRACT = "wippy.agent:resolver"

-- Test seams.
agent_spec._contract = nil :: any
agent_spec._security = nil :: any
agent_spec._agent_registry = nil :: any

local function open_resolver(): (any, string?)
    local contracts = agent_spec._contract or contract
    local definition, get_err = contracts.get(RESOLVER_CONTRACT)
    if get_err or not definition then return nil, nil end
    local implementations, implementations_err = definition:implementations()
    if implementations_err then
        return nil, "failed to inspect agent resolver implementations: " .. tostring(implementations_err)
    end
    if type(implementations) ~= "table" or #implementations == 0 then return nil, nil end

    local security_module = agent_spec._security or security
    local opener = definition
    local actor = security_module.actor()
    if actor then opener = opener:with_actor(actor) end
    local scope = security_module.scope()
    if scope then opener = opener:with_scope(scope) end
    local instance, open_err = opener:open()
    if open_err or not instance then
        return nil, "failed to open agent resolver: " .. tostring(open_err or "no instance")
    end
    return instance, nil
end

-- Returns (spec, err). spec is nil when no resolver binding or registry entry
-- knows the agent; err is set when the resolver contract itself fails.
function agent_spec.get(agent_id: string): (any, string?)
    local resolver, resolver_err = open_resolver()
    if resolver_err then return nil, resolver_err end
    if resolver then
        local spec, resolve_err = resolver:resolve({ agent_id = agent_id })
        if resolve_err then return nil, "failed to resolve agent: " .. tostring(resolve_err) end
        if spec then return spec, nil end
    end
    local registry_module = agent_spec._agent_registry or agent_registry
    local spec = registry_module.get_by_id(agent_id)
    if not spec then spec = registry_module.get_by_name(agent_id) end
    return spec, nil
end

return agent_spec

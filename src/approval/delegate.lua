local agent_context = require("agent_context")
local fingerprint = require("fingerprint")
local tool_meta = require("tool_meta")

-- The target agent of a delegation call, as the approval gate, the card and
-- the grants know it: { agent_id, title, fingerprint, registered }.
--
-- An agent the registry holds is its registry entry, with the entry's
-- deployment fingerprint. Any other agent comes from the call that loads an
-- agent to run it (agent_context.get_raw_spec), with a fingerprint of what the
-- agent does (fingerprint.of_agent). `registered` tells the two apart.
--
-- resolve() may read storage through the app's agent resolver. Never call it
-- inside a transaction: SQLite has one connection.
local delegate = {}

delegate.FAILURE = { NOT_FOUND = "agent_not_found", UNAVAILABLE = "agent_unavailable", UNREADABLE = "agent_unreadable" }

local function text(value: any): string?
    if type(value) == "string" and value ~= "" then return value end
    return nil
end

-- Returns the target, or nil and { reason, error, registered }. Only a typed not-found
-- error reads as NOT_FOUND; an untyped one doesn't say why the load failed.
function delegate.resolve(agent_id: string): (any, any)
    local entry, entry_err = tool_meta.entry(agent_id)
    if entry_err then return nil, { reason = delegate.FAILURE.UNAVAILABLE, error = entry_err } end
    local title, digest, digest_err
    if entry then
        title = tool_meta.title(entry, agent_id)
        digest, digest_err = fingerprint.of_entry(entry)
    else
        local spec, spec_err = agent_context.get_raw_spec(agent_id)
        if type(spec) ~= "table" then
            local missing = errors.is(spec_err, errors.NOT_FOUND)
            return nil, { reason = missing and delegate.FAILURE.NOT_FOUND or delegate.FAILURE.UNAVAILABLE,
                error = tostring(spec_err or "no agent"), registered = false }
        end
        title = text(spec.title) or text(spec.name) or agent_id
        digest, digest_err = fingerprint.of_agent(spec)
    end
    if not digest then return nil, { reason = delegate.FAILURE.UNREADABLE, error = digest_err, registered = entry ~= nil } end
    return { agent_id = agent_id, title = title, fingerprint = digest, registered = entry ~= nil }, nil
end

return delegate

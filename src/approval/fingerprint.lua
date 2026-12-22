local hash = require("hash")
local canonical_json = require("canonical_json")

-- Deployment fingerprints and digests for tool approval. A fingerprint is `sha256:` of the
-- canonical JSON of a registry entry's kind, meta and data. Registry entries
-- have no version, so this is what a grant pins. An edit that changes only
-- code the entry points to, and not the entry itself, does not change the
-- fingerprint.
--
-- The canonical JSON is canonical_json.lua (see that file for why the
-- Session keeps its own encoder). It keeps
-- every 64-bit integer exactly; numbers above the int64 range reach the
-- Session as floats already (docs/tool-approval-protocol.md, "Exact
-- numbers"). A value that is not JSON-shaped is refused, never hashed.
local fingerprint = {}

-- `sha256:<64 hex>` of the canonical JSON of a value.
function fingerprint.digest(value: any): (string?, string?)
    local text, encode_err = canonical_json.encode(value)
    if not text then return nil, "not JSON-shaped: " .. tostring(encode_err) end
    local digest, err = hash.sha256(text)
    if err or type(digest) ~= "string" then return nil, "sha256 failed: " .. tostring(err) end
    return "sha256:" .. digest, nil
end

-- Fingerprint of a registry entry ({ kind, meta, data }, as registry.get returns it).
function fingerprint.of_entry(entry: any): (string?, string?)
    if type(entry) ~= "table" or type(entry.kind) ~= "string" or entry.kind == "" then
        return nil, "a registry entry with a kind is required"
    end
    return fingerprint.digest({ kind = entry.kind, meta = entry.meta or {}, data = entry.data or {} })
end

-- How an agent is presented and when it was edited: not part of what it does.
local AGENT_PRESENTATION = {
    name = true, title = true, description = true, comment = true, icon = true,
    created_at = true, updated_at = true,
}

-- Fingerprint of an agent spec, for an agent no registry entry holds. It
-- covers every field but the presentation ones (instructions, model, tools,
-- traits with their context, delegates, options), so a field added later is
-- covered too.
function fingerprint.of_agent(spec: any): (string?, string?)
    if type(spec) ~= "table" then return nil, "an agent spec is required" end
    local covered = {}
    for key, value in pairs(spec) do
        if not AGENT_PRESENTATION[key] then covered[key] = value end
    end
    return fingerprint.digest({ agent = covered })
end

-- The grant fingerprint of a delegation call: the delegation function's
-- entry and the target agent's fingerprint together, so a change to either one
-- needs fresh consent (a delegation grant key holds the delegation function
-- ID, the resolved target agent ID and its fingerprint).
function fingerprint.delegation(function_fingerprint: string, target_fingerprint: string): (string?, string?)
    if type(function_fingerprint) ~= "string" or type(target_fingerprint) ~= "string" then
        return nil, "both fingerprints are required"
    end
    return fingerprint.digest({ ["function"] = function_fingerprint, target = target_fingerprint })
end

return fingerprint

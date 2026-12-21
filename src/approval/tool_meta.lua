-- Registry access for tool approval: a tool's entry, its input schema, its
-- privacy and the title people see. The `meta.approval` declaration is read
-- by wippy.agent:approval_meta, the one reader every host shares.
local registry = require("registry")
local tools = require("tools")
local approval_meta = require("approval_meta")

local tool_meta = {}

-- Test seam: replaces registry.get.
tool_meta._registry_get = nil :: any
tool_meta._schema = nil :: any

function tool_meta.schema(id: any): any
    if type(id) ~= "string" or id == "" then return nil end
    return (tool_meta._schema or tools.get_tool_schema)(id)
end

-- One privacy rule for dispatch, storage and every client projection.
-- Delegation describes an agent handoff, never a private tool call.
function tool_meta.private_entry(row_type: any, id: any, entry: any, ...): boolean
    if row_type == "delegation" then return false end
    if row_type == "private_function" then return true end
    if type(entry) == "table" and type(entry.meta) == "table" and entry.meta.private == true then return true end
    local schema = tool_meta.schema(id)
    if type(schema) == "table" and type(schema.meta) == "table" and schema.meta.private == true then return true end
    for index = 1, select("#", ...) do
        local meta = select(index, ...)
        if type(meta) == "table" and meta.private == true then return true end
    end
    return false
end

function tool_meta.private(row_type: any, id: any, ...): boolean
    if row_type == "delegation" then return false end
    if row_type == "private_function" then return true end
    return tool_meta.private_entry(row_type, id, tool_meta.entry(id), ...)
end

-- The registry entry of `id`. Returns nil, nil when the registry has no such
-- entry, and nil, err when the read failed (registry.get raised or returned
-- an error other than not found).
function tool_meta.entry(id: any): (any, string?)
    if type(id) ~= "string" or id == "" then return nil, nil end
    local ok, entry, err = pcall(tool_meta._registry_get or registry.get, id)
    if not ok then return nil, tostring(entry) end
    if type(entry) == "table" then return entry, nil end
    if err == nil or errors.is(err, errors.NOT_FOUND) then return nil, nil end
    return nil, tostring(err)
end

-- The tool option approve_all (true, false or nil for absent) of an entry.
function tool_meta.approve_all(entry: any): boolean?
    return approval_meta.read(type(entry) == "table" and entry.meta or nil).approve_all
end

-- A non-empty text field of an entry's meta, or nil.
function tool_meta.text(entry: any, key: string): string?
    local meta = type(entry) == "table" and entry.meta or nil
    local value = type(meta) == "table" and meta[key] or nil
    if type(value) == "string" and value ~= "" then return value end
    return nil
end

-- The title people see for an entry: meta.title, else meta.name, else
-- `fallback`.
function tool_meta.title(entry: any, fallback: any): string
    return tool_meta.text(entry, "title") or tool_meta.text(entry, "name") or tostring(fallback or "")
end

return tool_meta

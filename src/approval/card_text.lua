local json = require("json")
local masks = require("masks")
local preview = require("preview")

-- Renders a tool author's card sentence (meta.approval.summary, read by
-- wippy.agent:approval_meta) with the values of one call. The live card
-- (gate display_for) and every reload (details projection.approval) render
-- through this one function, from the stored arguments under the current
-- masks, so both show the same text.
--
-- The language:
--   {name}            a top-level argument
--   {a.b} {items.0}   walk objects and arrays (0-based array index)
--   {{ and }}         literal braces
-- Any other brace makes the template malformed; render() then returns nil
-- and the reason, and the card keeps its default line.
--
-- Values are rendered after the masks: a masked value, or any path through a
-- masked parent, shows as "[hidden: sensitive]". Strings use the argument
-- preview's escaping and are cut at 80 characters with an ellipsis; numbers
-- keep their exact digits; an array of scalars shows its first three items
-- and "+N more"; another array shows "[N items]"; an object "{N keys}";
-- missing, null or empty shows "(none)". A value is never read as template
-- text. The sentence is cut at 160 characters; a cut never splits an escape.
local card_text = {}

card_text.VALUE_CHARS = 80
card_text.SENTENCE_CHARS = 160
card_text.ARRAY_ITEMS = 3
card_text.NONE = "(none)"

local ELLIPSIS = "\u{2026}"
local UTF8_CHAR = "[%z\1-\127\194-\244][\128-\191]*"

local function append_text(tokens: {string}, text: string)
    for char in text:gmatch(UTF8_CHAR) do tokens[#tokens + 1] = char end
end

local function char_count(text: string): integer
    local _, count = text:gsub("[^\128-\191]", "")
    return count
end

-- Appends `piece` (display tokens) to `tokens`, at most `limit` characters:
-- a longer piece is cut before the token that would pass `limit - 1` and
-- ends with an ellipsis. An escape is one token, so it is never split.
local function append_cut(tokens: {string}, piece: {string}, limit: integer)
    local total = 0
    for _, token in ipairs(piece) do total = total + char_count(token) end
    if total <= limit then
        for _, token in ipairs(piece) do tokens[#tokens + 1] = token end
        return
    end
    local used = 0
    for _, token in ipairs(piece) do
        local size = char_count(token)
        if used + size > limit - 1 then break end
        tokens[#tokens + 1] = token
        used = used + size
    end
    tokens[#tokens + 1] = ELLIPSIS
end

-- Parses a template into literal strings and paths (lists of segments).
local function parse(template: string): ({any}?, string?)
    local parts, literal, i, n = {}, {}, 1, #template
    local function flush()
        if #literal > 0 then
            parts[#parts + 1] = table.concat(literal)
            literal = {}
        end
    end
    while i <= n do
        local char = template:sub(i, i)
        if char == "{" and template:sub(i + 1, i + 1) == "{" then
            literal[#literal + 1] = "{"
            i = i + 2
        elseif char == "}" and template:sub(i + 1, i + 1) == "}" then
            literal[#literal + 1] = "}"
            i = i + 2
        elseif char == "{" then
            local close = template:find("}", i + 1, true)
            if not close then return nil, "a { has no closing }" end
            local inner = template:sub(i + 1, close - 1)
            local path = {}
            for segment in (inner .. "."):gmatch("([^.]*)%.") do
                if not segment:match("^[%w_%-]+$") then
                    return nil, "{" .. inner .. "} is not an argument path"
                end
                path[#path + 1] = segment
            end
            flush()
            parts[#parts + 1] = path
            i = close + 1
        elseif char == "}" then
            return nil, "a } has no opening {"
        else
            literal[#literal + 1] = char
            i = i + 1
        end
    end
    flush()
    return parts, nil
end

local function child(value: any, segment: string): any
    if value[segment] ~= nil then return value[segment] end
    if segment == "0" or segment:match("^[1-9][0-9]*$") then
        local index = tonumber(segment)
        if index then return value[index + 1] end
    end
    return nil
end

-- The value at `path`, or masks.HIDDEN when the path meets a masked value.
local function lookup(args: any, path: {string}): any
    local value = args
    for _, segment in ipairs(path) do
        if value == masks.HIDDEN then return masks.HIDDEN end
        if type(value) ~= "table" or value == json.null then return nil end
        value = child(value, segment)
    end
    return value
end

local function scalar_tokens(value: any): {string}
    local tokens = {}
    if value == nil or value == json.null then
        append_text(tokens, card_text.NONE)
    elseif value == masks.HIDDEN then
        append_text(tokens, masks.HIDDEN)
    elseif type(value) == "string" then
        append_cut(tokens, preview.tokens(value, card_text.VALUE_CHARS + 1), card_text.VALUE_CHARS)
    elseif type(value) == "number" then
        local text = math.type(value) == "integer" and string.format("%d", value) or json.encode(value)
        append_text(tokens, tostring(text))
    else
        append_text(tokens, tostring(value))
    end
    return tokens
end

local function value_tokens(value: any): {string}
    if type(value) ~= "table" or value == json.null then return scalar_tokens(value) end
    if next(value) == nil then return scalar_tokens(nil) end
    local length = preview.array_length(value)
    if not length then
        local count = 0
        for _ in pairs(value) do count = count + 1 end
        local tokens = {}
        append_text(tokens, "{" .. count .. " keys}")
        return tokens
    end
    for index = 1, length do
        local item = value[index]
        if type(item) == "table" and item ~= json.null then
            local tokens = {}
            append_text(tokens, "[" .. length .. " items]")
            return tokens
        end
    end
    local tokens = {}
    for index = 1, math.min(length, card_text.ARRAY_ITEMS) do
        if index > 1 then append_text(tokens, ", ") end
        for _, token in ipairs(scalar_tokens(value[index])) do tokens[#tokens + 1] = token end
    end
    if length > card_text.ARRAY_ITEMS then
        append_text(tokens, " +" .. (length - card_text.ARRAY_ITEMS) .. " more")
    end
    return tokens
end

-- Renders `template` with `args` masked by `paths` (JSON Pointer masks).
-- Returns the sentence, or nil and why the template is malformed.
function card_text.render(template: any, args: any, paths: any?): (string?, string?)
    if type(template) ~= "string" or template == "" then return nil, "the sentence is not a string" end
    local parts, err = parse(template)
    if not parts then return nil, err end
    local masked = args
    if paths and #paths > 0 then masked = masks.apply(args, paths) end
    local tokens = {}
    for _, part in ipairs(parts) do
        if type(part) == "string" then
            append_text(tokens, part)
        else
            for _, token in ipairs(value_tokens(lookup(masked, part))) do tokens[#tokens + 1] = token end
        end
    end
    local out = {}
    append_cut(out, tokens, card_text.SENTENCE_CHARS)
    return table.concat(out), nil
end

-- A value in full, as a JSON client can show it: strings as readable text,
-- numbers with their exact digits, an array's null in its place.
local function full_value(value: any): any
    if type(value) == "string" then return preview.plain(value) end
    if type(value) == "number" then return preview.exact_digits(value) or value end
    if type(value) ~= "table" or value == json.null then return value end
    local out = {}
    local length = preview.array_length(value)
    if length then
        for index = 1, length do
            local item = value[index]
            out[index] = item == nil and json.null or full_value(item)
        end
        return out
    end
    for key, member in pairs(value) do out[preview.plain(tostring(key))] = full_value(member) end
    return out
end

-- Lists every argument of a call in full as { name, label, value }: the ones
-- the sentence names first, in its order, then the others by name. `label` is
-- the argument's title in the input schema (a table or its JSON text), else its name; `value` is absent
-- for null. Values masked by `paths` show as "[hidden: sensitive]". Arguments
-- that are not an object make one entry.
function card_text.arguments(args: any, paths: any?, template: any?, input_schema: any?): {any}
    local masked = args
    if paths and #paths > 0 then masked = masks.apply(args, paths) end
    if type(masked) ~= "table" or masked == json.null or preview.array_length(masked) then
        if masked == nil or masked == json.null then return {} end
        return { { name = "arguments", label = "Arguments", value = full_value(masked) } }
    end
    local names, listed = {}, {}
    for _, part in ipairs(type(template) == "string" and parse(template) or {}) do
        local name = type(part) == "table" and part[1] or nil
        if name and masked[name] ~= nil and not listed[name] then
            listed[name] = true
            names[#names + 1] = name
        end
    end
    local others = {}
    for key in pairs(masked) do
        if not listed[key] then others[#others + 1] = key end
    end
    table.sort(others, function(a, b) return tostring(a) < tostring(b) end)
    for _, name in ipairs(others) do names[#names + 1] = name end

    local schema = type(input_schema) == "string" and json.decode(input_schema) or input_schema
    local properties = type(schema) == "table" and schema.properties or nil
    local out = {}
    for index, name in ipairs(names) do
        local property = type(properties) == "table" and properties[name] or nil
        local title = type(property) == "table" and property.title or nil
        local shown = preview.plain(tostring(name))
        local value = masked[name]
        if value == json.null then value = nil end
        out[index] = { name = shown, label = type(title) == "string" and title ~= "" and title or shown,
            value = full_value(value) }
    end
    return out
end

return card_text

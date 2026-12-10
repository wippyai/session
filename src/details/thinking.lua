local json = require("json")
local masks = require("masks")
local policy = require("policy")
local preview = require("preview")

local thinking = {}
local NULL = json.null
local kinds = { progress = 1, summary = 2, text = 3 }

function thinking.readable_kind(kind: any): boolean
    return kinds[kind] ~= nil
end

function thinking.kind(text: any, kind: any, observed: any?): string
    local best = kinds[kind] and kind or nil
    for value in pairs(observed or {}) do
        if kinds[value] and (not best or kinds[value] > kinds[best]) then best = value end
    end
    if type(text) == "string" and text ~= "" then return best or "text" end
    if kind == "withheld" or (observed and observed.withheld) then return "withheld" end
    return "none"
end

function thinking.reasoning(meta: any): any
    local saved = type(meta.reasoning) == "table" and meta.reasoning or {}
    local duration = saved.duration_ms
    if type(duration) ~= "number" or duration < 0 or duration % 1 ~= 0 then duration = NULL end
    local kind = meta.thinking_kind
    if kind == nil then kind = saved.kind end
    return { duration_ms = duration, kind = thinking.kind(meta.thinking, kind) }
end

-- More occurrences than this hide the whole text. A long run of one character
-- holds an occurrence at every offset, and finding each one takes seconds.
thinking.MASK_MATCH_LIMIT = 10000
-- Each sensitive string costs one scan of the text. Past this many bytes of
-- scanning (text length times strings) the whole text is hidden.
thinking.MASK_WORK_LIMIT = 200 * 1024 * 1024

-- Match all spans in the original text. Replacements never become input.
function thinking.mask(text: string, values: any): string
    local reach: {[number]: number} = {}
    local matches, work = 0, 0
    for value in pairs(values or {}) do
        work = work + #text + #value
        if work > thinking.MASK_WORK_LIMIT then return masks.HIDDEN end
        local _, points = value:gsub("[^\128-\191]", "")
        if points >= 4 then
            local offset = 1
            while true do
                local first, last = text:find(value, offset, true)
                if not first or not last then break end
                matches = matches + 1
                if matches > thinking.MASK_MATCH_LIMIT then return masks.HIDDEN end
                local known = reach[first]
                reach[first] = known and math.max(known, last) or last
                offset = first + 1
            end
        end
    end
    local starts = {}
    for first in pairs(reach) do starts[#starts + 1] = first end
    table.sort(starts)
    local merged = {}
    for _, first in ipairs(starts) do
        local last = reach[first]
        local previous = merged[#merged]
        if previous and first <= previous[2] + 1 then previous[2] = math.max(previous[2], last)
        else merged[#merged + 1] = { first, last } end
    end
    local out, offset = {}, 1
    for _, span in ipairs(merged) do
        out[#out + 1], out[#out + 2] = text:sub(offset, span[1] - 1), masks.HIDDEN
        offset = (span[2] :: number) + 1
    end
    out[#out + 1] = text:sub(offset)
    return table.concat(out)
end

function thinking.descriptor(meta: any, level: string, values: any): any
    local reasoning = thinking.reasoning(meta)
    local captured = type(meta.thinking) == "string" and meta.thinking ~= ""
    local availability = captured and (level == "none" and "restricted" or "available")
        or (reasoning.kind == "withheld" and "provider_withheld" or "not_captured")
    local out: any = { level = level, availability = availability, summary = NULL, preview = NULL,
        has_full = false, masked_paths = {} }
    if availability ~= "available" then return out end
    if reasoning.duration_ms ~= NULL then
        local seconds = string.format("%.1f", reasoning.duration_ms / 1000):gsub("%.0$", "")
        out.summary = "Thought for " .. seconds .. " s"
    else
        local labels = { summary = "Reasoning summary", text = "Model reasoning. It may be wrong.", progress = "Progress notes" }
        out.summary = labels[reasoning.kind]
    end
    -- A direct row read may not have collected masks. Never expose text or
    -- its preview without a complete value set, even with full permission.
    if level == "full" and type(values) == "table" then
        local text = thinking.mask(meta.thinking, values)
        local built = preview.build(text, nil, 72, true)
        out.text, out.has_full = text, true
        out.preview = { value = built.arguments, cut = built.cut, numbers = built.numbers }
    end
    return out
end

-- Scan before hiding private calls. Their marked values also mask thinking.
-- Remember current paths separately from the permission stamp so a legacy
-- call never gains permission, and removing a mark cannot reveal its value.
function thinking.collect(rows: any, config: any, memo: any, metadata: any, remember: any?): (any, string?)
    local values = memo.thinking_values or {}
    for _, row in ipairs(rows or {}) do
        if row.type == "function" or row.type == "private_function" or row.type == "delegation" then
            local meta = metadata(row)
            local arguments = row.data
            if type(arguments) == "string" then arguments = masks.decode(arguments) end
            local current = policy.current(config, meta.agent_id, meta.registry_id, arguments, memo).masks
            local saved = type(meta.details) == "table" and type(meta.details.masks) == "table" and meta.details.masks or {}
            local remembered = type(meta.thinking_masks) == "table" and meta.thinking_masks or {}
            local paths: any = {}
            local changed = false
            for _, part in ipairs({ "arguments", "result" }) do
                local old = masks.valid(remembered[part]) and remembered[part] or {}
                local previous = masks.union(old, masks.valid(saved[part]) and saved[part] or {})
                paths[part] = masks.union(previous, current[part])
                if #paths[part] ~= #previous then changed = true end
            end
            local marked = {}
            masks.strings(arguments, paths.arguments, marked)
            masks.strings(meta.result, paths.result, marked)
            for value in pairs(marked) do values[value] = true end
            if changed and next(marked) ~= nil and remember then
                local ok, err = remember(row, paths)
                if not ok then return nil, err end
            end
        end
    end
    memo.thinking_values = values
    return values, nil
end

return thinking

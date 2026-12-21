local funcs = require("funcs")
local time = require("time")
local logger = require("logger"):named("session.approval")
local card_text = require("card_text")

-- What the objects in a batch's calls are called, for the card's sentence
-- ({id:name} in meta.approval.summary). A tool names the function that knows
-- (meta.approval.names). It runs with the rights of the session's owner, who
-- is the person asked. The answer is stored with the request and only shown:
-- the decision and the call use the arguments.
local names = {}

-- One limit for the whole batch: the card must not wait longer for a name.
names.LIMIT = "2s"
names.NAME_BYTES = 1000

-- The usable names among the paths the sentence names, or nil.
local function usable(answer: any, paths: {string}): any
    if type(answer) ~= "table" then return nil end
    local out, found = {}, false
    for _, path in ipairs(paths) do
        local name = answer[path]
        if type(name) == "string" and name:match("%S") and #name <= names.NAME_BYTES then
            out[path], found = name, true
        end
    end
    return found and out or nil
end

local function unavailable(item: any, reason: any)
    logger:warn("names for a tool approval are not available", { call_id = item.call_id,
        registry_id = item.frozen.registry_id, names = item.frozen.approval.names, error = tostring(reason) })
end

-- Sets `frozen.names` of every call whose sentence names something and whose
-- tool has a names function. A function that fails or does not answer within
-- LIMIT leaves its call without names.
function names.resolve(items: {any})
    local waiting = {}
    for _, item in ipairs(items) do
        local frozen = item.frozen
        local func_id = frozen and frozen.approval and frozen.approval.names
        local paths = func_id and card_text.named_paths(frozen.summary_template) or {}
        if #paths > 0 then
            local future, err = funcs.new():async(func_id, { registry_id = frozen.registry_id, args = frozen.args })
            if future then
                waiting[#waiting + 1] = { item = item, paths = paths, future = future, response = future:response() }
            else
                unavailable(item, err)
            end
        end
    end
    if #waiting == 0 then return end

    local limit = time.after(names.LIMIT)
    while #waiting > 0 do
        local cases = { limit:case_receive() }
        for _, call in ipairs(waiting) do cases[#cases + 1] = call.response:case_receive() end
        local selected = channel.select(cases)
        if selected.channel == limit then break end
        for index, call in ipairs(waiting) do
            if selected.channel == call.response then
                local payload, err = call.future:result()
                if err then
                    unavailable(call.item, err)
                else
                    call.item.frozen.names = usable(payload and payload:data() or nil, call.paths)
                end
                table.remove(waiting, index)
                break
            end
        end
    end
    for _, call in ipairs(waiting) do
        call.future:cancel()
        unavailable(call.item, "no answer within " .. names.LIMIT)
    end
end

return names

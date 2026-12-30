local consts = require("consts")

local input_metadata = {}

-- Input accepted during a turn has metadata.input. Steering joins that turn.
-- next_turn marks a message that waits for the end of the turn and starts the
-- next one: state is "pending" while it waits and "applied" once admitted.
local function input_of(message): any
    local metadata = message.metadata
    if message.type ~= consts.MSG_TYPE.USER or type(metadata) ~= "table" then return nil end
    return type(metadata.input) == "table" and metadata.input or nil
end

function input_metadata.is_waiting(message): boolean
    local input = input_of(message)
    return input ~= nil and input.next_turn == true and input.state == "pending"
end

-- Whether a user row starts a turn of its own: any row that is neither
-- steering nor still waiting. A pending form answer is the caller's check.
-- An admitted message keeps its place in the history like any other row, and
-- steering can be anchored to it.
function input_metadata.starts_turn(message): boolean
    if message.type ~= consts.MSG_TYPE.USER then return false end
    local input = input_of(message)
    return input == nil or (input.next_turn == true and input.state == "applied")
end

-- Whether a row is steering or waits, so no place in the history is its own.
function input_metadata.is_placed_later(message): boolean
    return input_of(message) ~= nil and not input_metadata.starts_turn(message)
end

function input_metadata.validate(message): (boolean, string?)
    local metadata = message.metadata
    if type(metadata) ~= "table" or metadata.input == nil then return true end
    if message.type ~= consts.MSG_TYPE.USER then
        return false, "Steering metadata is only valid on user messages"
    end
    local input = metadata.input
    if type(input) ~= "table" then return false, "Steering metadata must be a table" end
    if input.state ~= "pending" and input.state ~= "applied" then
        return false, "Steering state must be pending or applied"
    end
    if input.next_turn ~= nil and input.next_turn ~= true then
        return false, "Input next_turn must be true when set"
    end
    if input.accepted_at ~= nil and type(input.accepted_at) ~= "string" then
        return false, "Input acceptance date must be a string"
    end
    local anchor = input.after_message_id
    if input.state == "pending" and anchor ~= nil then
        return false, "Pending steering input cannot have an anchor"
    end
    if anchor ~= nil and (type(anchor) ~= "string" or anchor == "") then
        return false, "Steering anchor must be a non-empty string"
    end
    return true
end

return input_metadata

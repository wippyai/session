local start_tokens = require("start_tokens")

local function run(args)
    if type(args) ~= "table" or type(args.token) ~= "string" or args.token == "" then
        return { error = "Start token is required" }
    end

    local token_data, err = start_tokens.unpack(args.token)
    if err or not token_data then
        return { error = tostring(err or "Invalid start token") }
    end

    return { data = token_data }
end

return { run = run }

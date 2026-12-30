local store = require("store")
local time = require("time")
local json = require("json")

-- Only a hang reaches this: every wait ends on the test's release.
local EVENT_DEADLINE = "50s"

-- Tells the test process that work started, with `event`, and returns once the
-- test releases it.
local function park(topic: string, event: any)
    local storage = assert(store.get("app.lifecycle:waiting_state"))
    local parent = assert(storage:get("parent"))
    storage:release()
    local release = process.listen("waiting:release")
    event.pid = process.pid()
    assert(process.send(parent, topic, event))
    local deadline = time.timer(EVENT_DEADLINE)
    local selected = channel.select({ release:case_receive(), deadline:channel():case_receive() })
    deadline:stop()
    process.unlisten(release)
    assert(selected.channel == release, "release deadline")
    return selected.value
end

-- Answers with the text and prompt size the test releases it with.
local function generate(args)
    local released = park("waiting:model", { prompt = json.encode(args.messages) })
    local tokens = tonumber(released.prompt_tokens) or 10
    return { success = true, result = { content = released.answer, tool_calls = {} },
        tokens = { prompt_tokens = tokens, completion_tokens = 5, total_tokens = tokens + 5 }, finish_reason = "stop" }
end

local function status()
    return { success = true, status = "healthy" }
end

local function summarize()
    park("waiting:checkpoint", {})
    return { summary = "Summary of the conversation." }
end

return { generate = generate, status = status, summarize = summarize }

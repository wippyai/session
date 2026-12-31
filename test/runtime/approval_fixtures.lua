local ctx = require("ctx")
local store = require("store")
local time = require("time")

-- Fixtures of the tool approval runtime suites (approval_runtime_test.lua):
-- the scripted model, the tools that record every launch, and a client
-- connection process. State is kept per session in the
-- app.runtime:approval_state store:
--   reply:<session_id>         the test process, which gets every report
--   script:<session_id>        { [model call number] = { content, calls, stream } }
--   calls:<session_id>         model calls so far
--   launch:<session_id>:<id>   true once the tool call `id` started

local STATE = "app.runtime:approval_state"

local function state()
    local storage, err = store.get(STATE)
    if err then error(tostring(err)) end
    return storage
end

-- Sends the scripted chunks to the Session process. A string in the list is a
-- point where the model waits: it reports `approval:stream_paused` { point,
-- pid } and goes on when the test sends `approval:stream_resume` to that pid.
local function stream_script(request, reply, chunks)
    local target = assert(request.stream, "the Session step has a stream target")
    local resume = process.listen("approval:stream_resume")
    for _, chunk in ipairs(chunks) do
        if type(chunk) == "string" then
            process.send(reply, "approval:stream_paused", { point = chunk, pid = process.pid() })
            local timer = time.timer("30s")
            local selected = channel.select({ resume:case_receive(), timer:channel():case_receive() })
            timer:stop()
            assert(selected.channel == resume, "the paused stream was not resumed")
        else
            process.send(target.reply_to, target.topic, chunk)
        end
    end
    process.unlisten(resume)
end

-- The model. The worker puts { session_id } in the provider context. Each
-- call reports `approval:provider_call` with the request messages, then
-- answers with the scripted step: tool calls ({ id, tool, n }) or a final
-- answer.
local function generate(request)
    local fixture = assert(ctx.get("fixture"), "the approval worker sets the provider fixture")
    local storage = state()
    local session_id = fixture.session_id
    local number = (storage:get("calls:" .. session_id) or 0) + 1
    storage:set("calls:" .. session_id, number)
    local reply = storage:get("reply:" .. session_id)
    if reply then
        process.send(reply, "approval:provider_call", { session_id = session_id, call_number = number,
            messages = request.messages, tools = request.tools })
    end
    local script = storage:get("script:" .. session_id) or {}
    local step = script[number] or {}
    if step.stream then stream_script(request, reply, step.stream) end
    if reply then
        process.send(reply, "approval:provider_streams", { session_id = session_id, call_number = number,
            streams = request.stream ~= nil })
    end
    local calls = {}
    for _, call in ipairs(step.calls or {}) do
        calls[#calls + 1] = { id = call.id, name = call.tool, registry_id = call.registry_id or "app.runtime:" .. call.tool,
            arguments = call.arguments or ('{"n":' .. tostring(call.n or 0) .. '}'),
            raw_arguments = call.raw_arguments, arguments_error = call.arguments_error }
    end
    return { success = true, result = {
        content = step.content or (#calls > 0 and "" or "Done."),
        tool_calls = calls,
        finish_reason = #calls > 0 and "tool_call" or "stop",
        tokens = { prompt_tokens = 1, completion_tokens = 1, total_tokens = 2 },
    } }
end

local function status()
    return { success = true, status = "healthy" }
end

-- Every tool of the approval agent. At launch it reads its call's committed
-- approval record (outside any transaction) and stores that snapshot under
-- the call's `n` argument: { call_id, state, disposition }, state and
-- disposition nil for a call without a record. Then it reports
-- `approval:tool_ran` to the test.
local function tool(args)
    local consts = require("consts")
    local sql = require("sql")
    local run = ctx.get("agent_run")
    local host = type(run) == "table" and run.host or {}
    local session_id = tostring(host.session_id)
    local call_id = ctx.get("call_id")
    local snapshot: any = { call_id = call_id }
    local db = assert(sql.get(consts.get_db_resource()))
    local rows, err = db:query("SELECT state, disposition FROM session_tool_approvals"
        .. " WHERE session_id = $1 AND call_id = $2", { session_id, tostring(call_id) })
    db:release()
    if err then error(tostring(err)) end
    if rows and rows[1] then
        snapshot.state, snapshot.disposition = rows[1].state, rows[1].disposition
    end
    local storage = state()
    local n = type(args) == "table" and args.n or nil
    storage:set("launch:" .. session_id .. ":" .. tostring(n), snapshot)
    local reply = storage:get("reply:" .. session_id)
    if reply then process.send(reply, "approval:tool_ran", { session_id = session_id, n = n }) end
    return { ok = true, n = n }
end

local function own_ui(args)
    local run = ctx.get("agent_run")
    local session_id = run.host.session_id
    local reply = state():get("reply:" .. session_id)
    local answer = process.listen("own_ui_answer")
    process.send(reply, "approval:own_ui", { session_id = session_id, pid = process.pid() })
    local result = channel.select({ answer:case_receive(), time.after("10s"):case_receive() })
    process.unlisten(answer)
    assert(result.channel == answer, "Own UI answer timed out")
    return tool(args)
end

-- A client connection: it only exists, so the plugin can monitor it, until
-- it gets `approval:close` or is terminated (at most 300 s). It forwards what
-- it receives to `args.forward_to`.
local function connection(args)
    local inbox = process.inbox()
    local deadline = time.after("300s")
    while true do
        local selected = channel.select({ inbox:case_receive(), deadline:case_receive() })
        if selected.channel == deadline then return { status = "timeout" } end
        local message = selected.value
        if message:topic() == "approval:close" then return { status = "closed" } end
        if args and args.forward_to then
            process.send(args.forward_to, "approval:conn", { conn = process.pid(), topic = message:topic(),
                data = message:payload():data() })
        end
    end
end

return { generate = generate, status = status, tool = tool, own_ui = own_ui, connection = connection }

local json = require("json")
local time = require("time")
local thinking = require("thinking")
local policy = require("policy")
local consts = require("consts")

local stream: any = {}
stream._now = nil :: any

local function now(): any
    if stream._now then return stream._now() end
    return time.now()
end

local function elapsed(start: any): number
    local finish = now()
    -- Keep time objects intact: subtraction preserves the monotonic clock.
    local value = type(start) == "number" and (finish - start) or finish:sub(start):milliseconds()
    return math.max(0, math.floor(value))
end

-- One step owns one interval, even when provider blocks or late chunks follow.
-- The injectable limits/emit boundary also lets fake llm tests drive receipts
-- without a provider or a wall-clock delay.
function stream.step(options: any): any
    options = options or {}
    local state: any = { chunks = {}, kinds = {}, duration_ms = json.null, finished = false, discarded = false }
    local first, revision = nil, options.revision
    local function limits(initial: any?): any
        local source = initial or (options.limits and options.limits()) or {}
        local value: any = {}
        for key, item in pairs(source) do value[key] = item end
        value.app = value.app or consts.session_show_thinking()
        value.mode = value.mode or consts.session_thinking_stream()
        value.viewer_check = consts.details_viewer_check()
        if value.viewer_check then value.mode = "after_step" end
        value.level = policy.lowest(value.app, value.level or "none")
        value.revision = value.revision or 0
        -- A failed read falls back to the process snapshot. The step never
        -- goes back to an older revision: a Host that has seen the newer one
        -- would drop the finish marker.
        if revision ~= nil and value.revision < revision then value.revision = revision end
        revision = value.revision
        return value
    end
    local snapshot = options.initial_limits and limits(options.initial_limits) or nil
    -- final: the marker closes the step. It goes through options.emit_final
    -- when the caller gives one, because the turn's own end follows it there.
    local function emit(fields: any, current: any, text: boolean?, final: boolean?)
        if current.app == "none" then return end
        if text and (state.suppress_text or current.level ~= "full" or current.app ~= "full" or current.mode ~= "live") then return end
        fields.type, fields.session_id, fields.response_id = "thinking", options.session_id, options.response_id
        fields.details_revision = current.revision
        local deliver = (final and options.emit_final) or options.emit
        if deliver then deliver(fields) end
    end
    function state:finish(outcome: string, current: any?, final: boolean?)
        if first == nil or self.finished then return end
        self.duration_ms, self.finished = elapsed(first), true
        current = current or (snapshot.app == "none" and snapshot or limits())
        emit({ state = "finished", duration_ms = current.viewer_check and json.null or self.duration_ms, outcome = outcome }, current, nil, final)
    end
    function state:consume(chunk: any)
        if type(chunk) ~= "table" then return end
        if self.discarded and chunk.type == "thinking" then return end
        if chunk.type == "thinking" then
            snapshot = snapshot or limits()
            local current = snapshot
            if first == nil then
                first = now()
                emit({ state = "started" }, current)
            end
            if type(chunk.content) == "string" and chunk.content ~= "" then
                self.chunks[#self.chunks + 1] = chunk.content
                if thinking.readable_kind(chunk.kind) then self.kinds[chunk.kind] = true end
                local delta = { content = chunk.content }
                if thinking.readable_kind(chunk.kind) then delta.kind = chunk.kind end
                emit(delta, current, true)
            elseif chunk.kind == "withheld" then self.kinds.withheld = true end
        elseif chunk.type == "tool_call" or (chunk.type == "chunk" and type(chunk.content) == "string" and chunk.content ~= "") then
            self:finish("completed")
        elseif chunk.type == "error" then
            self:finish("error", nil, true)
            self.discarded = true
        end
    end
    function state:close(outcome: string?, metadata: any?): any
        outcome = outcome or "completed"
        self:finish(outcome, nil, true)
        if outcome ~= "completed" then self.discarded = true end
        metadata = type(metadata) == "table" and metadata or {}
        local text = type(metadata.thinking) == "string" and metadata.thinking or table.concat(self.chunks)
        local kind = thinking.kind(text, metadata.thinking_kind, self.kinds)
        if self.discarded then text, kind = nil, "none" end
        return { thinking = text ~= "" and text or nil, thinking_kind = kind,
            reasoning = { duration_ms = self.duration_ms, kind = kind }, response_id = options.response_id }
    end
    return state
end

-- Construct content chunks afresh. Provider metadata, reasoning and tool
-- argument chunks never cross the P1 browser boundary.
function stream.project(chunk: any): any
    if type(chunk) ~= "table" then return nil end
    if chunk.type == "chunk" and type(chunk.content) == "string" then
        return { type = "chunk", content = chunk.content }
    end
    if chunk.type == "done" then return { type = "done" } end
    if chunk.type == "error" then
        return { type = "error", error = { type = "server_error", message = "The model request failed" } }
    end
    return nil
end

function stream.open(target: any, id: string, before_visible: any?, options: any?): (any, any, string?)
    if not target then
        if not options then return nil, function() end, nil end
        -- Without a stream target the step sends no chunks: no markers and no
        -- measured interval. The capture comes from the result metadata only.
        options.response_id, options.emit, options.emit_final = id, nil, nil
        local state = stream.step(options)
        return nil, function(result_outcome, result_metadata)
            return state:close(result_outcome or "completed", result_metadata)
        end, nil
    end
    local topic = "session.details.stream." .. id
    local input, err = process.listen(topic)
    if not input then return nil, nil, tostring(err) end
    local stop, done = channel.new(1), channel.new(1)
    local visible, completed, failure = false, false, false
    -- Per event type, the connections besides the target's own that show the
    -- session when the step's first event of that type goes out, each with the
    -- declaration it shows the session by. One that comes later would show a
    -- text without its beginning, so it waits for the next text. One that left
    -- and came back shows it by another declaration: it gets no more of the
    -- running text, only the end of its thinking.
    local watching: {[string]: {[string]: number}} = {}
    local function send_watching(public)
        local showing: {[string]: number} = target.showing and target.showing() or {}
        local receivers = watching[public.type]
        if not receivers then
            receivers = {}
            for conn_pid, declared in pairs(showing) do
                if conn_pid ~= target.reply_to then receivers[conn_pid] = declared end
            end
            watching[public.type] = receivers
        end
        for conn_pid, declared in pairs(receivers) do
            local current = showing[conn_pid]
            if current and (current == declared or public.state == "finished") then
                process.send(conn_pid, target.topic or "llm_response", public)
            end
        end
    end
    local function send(public)
        if not target then return end
        -- A completion marker without content reveals a hidden model step.
        if public.type == "done" and not visible then return end
        if not visible then
            if before_visible and before_visible() == false then return end
            visible = true
        end
        if target.reply_to then process.send(target.reply_to, target.topic or "llm_response", public) end
        send_watching(public)
    end
    -- options.relay sends to the connection by the path of the invalidation
    -- and the turn's end. A direct send and a relayed one can overtake each
    -- other, so the marker that closes the step takes the relay: the client
    -- then sees it before the row is invalidated. A step that never became
    -- visible sends no closing marker.
    local relay = options and options.relay
    local function send_final(public)
        if not relay then return send(public) end
        if visible then relay(public) end
    end
    options = options or {}
    options.response_id, options.emit, options.emit_final = id, send, send_final
    local state = stream.step(options)
    local function forward(chunk)
        state:consume(chunk)
        if type(chunk) == "table" and chunk.type == "done" then completed = true; return end
        if type(chunk) == "table" and chunk.type == "error" then failure = true end
        local public = stream.project(chunk)
        if not public or (public.type == "chunk" and public.content == "") then return end
        send(public)
    end
    local outcome, metadata, captured = "completed", nil, nil
    coroutine.spawn(function()
        while true do
            local selected = channel.select({ input:case_receive(), stop:case_receive() })
            if selected.channel == stop or not selected.ok then break end
            forward(selected.value)
        end
        -- Drain chunks already delivered before the completed step.
        while true do
            local selected = channel.select({ input:case_receive(), default = true })
            if selected.default or not selected.ok then break end
            forward(selected.value)
        end
        captured = state:close(failure and "error" or outcome, metadata)
        if completed then send({ type = "done" }) end
        process.unlisten(input)
        done:send(true)
    end)
    return { reply_to = process.pid(), topic = topic, buffer_size = target and target.buffer_size }, function(result_outcome, result_metadata)
        outcome, metadata = result_outcome or "completed", result_metadata
        state.suppress_text = outcome ~= "completed"
        stop:send(true)
        done:receive()
        return captured
    end, nil
end

return stream

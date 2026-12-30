local consts = require("consts")

local command_bus = {}
command_bus.__index = command_bus

local function is_control(op)
    return op.type == consts.OP_TYPE.CONTROL_ARTIFACTS
        or op.type == consts.OP_TYPE.CONTROL_CONTEXT
        or op.type == consts.OP_TYPE.CONTROL_MEMORY
        or op.type == consts.OP_TYPE.CONTROL_CONFIG
end

local function reject_user_command(self, op, code, message)
    if not op.user_command or not op.request_id or not self.context.upstream then return end
    self.context.upstream:command_error(op.request_id, code, message)
end

local function is_fatal_operation(op)
    return op.type == consts.OP_TYPE.AGENT_STEP
        or op.type == consts.OP_TYPE.PROCESS_TOOLS
        or op.type == consts.OP_TYPE.AGENT_CONTINUE
        or is_control(op)
end

function command_bus.new(context)
    local self = setmetatable({}, command_bus)
    self.context = context
    self.state = "idle"
    self.ops = {}
    self.settle_ops = {}
    self.wake = channel.new(1)
    self.wake_pending = false
    self.handlers = {}
    self.pending_ops = 0
    self.exiting = false
    self.turn_state = { steps = 0, repeated_calls = 0,
        id = nil, stop_request_id = nil } :: any
    context.turn_state = self.turn_state
    context.coordinator = self
    return self
end

function command_bus:mount_op_handler(op_type, handler)
    if not op_type or type(handler) ~= "function" then
        return false, "Operation type and handler function required"
    end
    self.handlers[op_type] = handler
    return true
end

function command_bus:wake_loop()
    if self.wake_pending then return end
    self.wake_pending = true
    self.wake:send(true)
end

function command_bus:queue_op(op)
    if self.state == "closed" then return false, "Command bus is closed" end
    if self.state == "draining_finish" then
        return false, "Command bus is draining"
    end
    if self.state == "draining_stop" and not op.user_command then
        return false, "Command bus is stopping agent work"
    end
    if #self.ops + #self.settle_ops >= 256 then return false, "Command bus queue is full" end
    local queue = op.user_command and self:is_turn_active() and self.settle_ops or self.ops
    table.insert(queue, op)
    self.pending_ops = self.pending_ops + 1
    self:wake_loop()
    return true
end

-- Held input (internal messages and form answer wake-ups received during a
-- turn) that the bus has not settled yet.
function command_bus:has_held()
    local held = self.context.held
    return self.context.flush_held ~= nil and type(held) == "table" and #held > 0
end

function command_bus:is_turn_active()
    if self.state ~= "idle" then return self.state ~= "closed" end
    if self.current_op and self.current_op.starts_turn then return true end
    -- Input still held from a turn that did not start (see run): later input
    -- queues behind it, so arrival order holds.
    if self:has_held() then return true end
    for _, op in ipairs(self.ops) do
        if op.starts_turn or op.type == consts.OP_TYPE.AGENT_STEP
            or op.type == consts.OP_TYPE.AGENT_CONTINUE then
            return true
        end
    end
    return false
end

-- Retirement must wait for accepted control and background work as well as turns.
function command_bus:is_quiescent()
    return self.state == "idle" and self.current_op == nil
        and self.pending_ops == 0 and #self.ops == 0 and #self.settle_ops == 0
end

-- Closes the turn's cancellation channel once. Stop, deletion and exit end
-- the turn's in-flight model and tool calls; steering and finish never do.
function command_bus:cancel_turn()
    local cancel = self.cancel
    if cancel and self.cancel_closed ~= cancel then
        self.cancel_closed = cancel
        cancel:close()
    end
end

function command_bus:request_stop(stop_request_id)
    if self.state == "closed" or self.state == "draining_finish" then return false end
    if not self:is_turn_active() then return false end
    if self.state ~= "draining_stop" then
        self.state = "draining_stop"
        self:cancel_turn()
    end
    self.turn_state.stop_request_id = stop_request_id or self.turn_state.stop_request_id
    self:wake_loop()
    return true
end

function command_bus:stop_requested()
    return self.state == "draining_stop" or self.state == "draining_finish"
end

function command_bus:finish()
    if self.state == "closed" then return end
    self.state = "draining_finish"
    self:wake_loop()
end

function command_bus:stop()
    for _, op in ipairs(self.ops) do
        reject_user_command(self, op, "SESSION_FINISHING", "Session is finishing")
    end
    for _, op in ipairs(self.settle_ops) do
        reject_user_command(self, op, "SESSION_FINISHING", "Session is finishing")
    end
    self.state = "closed"
    self.ops = {}
    self.settle_ops = {}
    self.pending_ops = 0
    self:wake_loop()
end

function command_bus:intercept(handler)
    self:request_stop()
    if handler then handler(self.context, { intercepted_ops = {} }) end
end

function command_bus:process_operation(op)
    local handler = self.handlers[op.type]
    if not handler then
        local err = "No handler for operation: " .. tostring(op.type)
        if not op.user_command then return nil, err end
        reject_user_command(self, op, "HANDLER_ERROR", err)
        return { error_handled = true, error_message = err }
    end
    local result, err = handler(self.context, op)
    if not err and op.user_command and type(result) == "table" and type(result.rejected) == "string" then
        -- A refusal ("<code>: <message>", see control_handlers) wrote nothing;
        -- the client still gets an answer to its command.
        local code, message = string.match(result.rejected, "^([%w_]+): (.*)$")
        reject_user_command(self, op, code or "REJECTED", message or result.rejected)
        return result, nil
    end
    if err then
        if self.context.operation_error_callback then self.context.operation_error_callback(op, err) end
        if op.user_command then
            reject_user_command(self, op, "HANDLER_ERROR", err)
            return { error_handled = true, error_message = err }
        end
        if is_fatal_operation(op) then return nil, err end
        if op.type == consts.OP_TYPE.HANDLE_MESSAGE and self.context.upstream then
            self.context.upstream:message_error(op.message_id, consts.ERROR_CODES.STORAGE_ERROR, err)
        end
        return { error_handled = true, error_message = err }
    end

    return result, nil
end

function command_bus:admitted(op)
    if self.state == "closed" then return false end
    if self.state == "draining_stop" or self.state == "draining_finish" then
        if op.type == consts.OP_TYPE.HANDLE_MESSAGE then return true end
        return (op.type == consts.OP_TYPE.PROCESS_TOOLS or is_control(op)) and op.round_effect == true
    end
    return true
end

function command_bus:enqueue_result(result)
    local next_ops = (result and result.next_ops) or {}
    for index = #next_ops, 1, -1 do
        local op = next_ops[index]
        op.round_effect = true
        if self:admitted(op) then
            if self:stop_requested() and op.type == consts.OP_TYPE.PROCESS_TOOLS then
                op.cancel_only = true
            end
            table.insert(self.ops, 1, op)
            self.pending_ops = self.pending_ops + 1
        end
    end
end

-- phase says where the held input is settled (see session.flush_held):
-- "step" (between steps of a turn), "turn_end", "stop" or "exit".
function command_bus:flush_held(run_agent, phase)
    if not self.context.flush_held then return nil, nil end
    return self.context.flush_held(run_agent, phase)
end

-- Settles what a failed or exiting bus leaves: first the approval batches
-- (context.reconcile_batches closes every unfinished batch before any call
-- row is settled), then the queued tool rounds in cancel_only mode and the
-- held messages, then the remaining pending calls (context.settle_intents)
-- and the held input. Runs only when no operation is active: from run after
-- an operation returned, or after run has stopped (begin_exit).
function command_bus:fail(err, held_already_flushed)
    local failures = {}
    if self.context.reconcile_batches then
        local _, reconcile_err = self.context.reconcile_batches()
        if reconcile_err then table.insert(failures, tostring(reconcile_err)) end
    end
    for _, op in ipairs(self.ops) do
        if op.type == consts.OP_TYPE.PROCESS_TOOLS and op.round_effect then
            op.cancel_only = true
            local handler = self.handlers[op.type]
            if handler then
                local _, settle_err = handler(self.context, op)
                if settle_err then table.insert(failures, tostring(settle_err)) end
            end
        elseif op.type == consts.OP_TYPE.HANDLE_MESSAGE then
            local handler = self.handlers[op.type]
            if handler then
                -- The message is kept, but the session is going away: form
                -- answers stay pending for the next start instead of being
                -- admitted here with no turn to answer them.
                op.exiting = true
                local _, write_err = handler(self.context, op)
                if write_err then
                    table.insert(failures, tostring(write_err))
                    if self.context.upstream then
                        self.context.upstream:message_error(op.message_id,
                            consts.ERROR_CODES.STORAGE_ERROR, write_err)
                    end
                end
            end
        end
    end
    if self.context.settle_intents then
        local _, settle_err = self.context.settle_intents()
        if settle_err then table.insert(failures, tostring(settle_err)) end
    end
    if not held_already_flushed then
        local _, flush_err = self:flush_held(false, "exit")
        if flush_err then table.insert(failures, tostring(flush_err)) end
    end
    self:stop()
    if #failures > 0 then
        local detail = table.concat(failures, "; ")
        if err then return nil, tostring(err) .. "; settlement failed: " .. detail end
        return nil, "Settlement failed: " .. detail
    end
    return nil, err
end

-- Settles the input held during the turn (internal messages and accepted
-- form answers, in the order they arrived) and starts the next turn for the
-- latest of them unless the session is finishing. After a stopped turn only a
-- waiting message starts one.
-- Also runs from idle when held input is left over from a turn that never
-- started (see run).
function command_bus:end_turn()
    local stop_id = self.turn_state.stop_request_id
    local turn_id = self.turn_state.id
    local phase = "turn_end"
    if self.state == "draining_stop" then
        phase = "stop"
    elseif self.state == "draining_finish" then
        phase = "exit"
    end
    local last_id, err, request = self:flush_held(phase == "turn_end", phase)
    if err then return nil, err end
    local draining = self.state == "draining_stop" or self.state == "draining_finish"
    local settle_ops = self.settle_ops
    self.settle_ops = {}
    if self.state == "draining_finish" then
        self.state = "closed"
        for _, op in ipairs(settle_ops) do
            self.pending_ops = self.pending_ops - 1
            reject_user_command(self, op, "SESSION_FINISHING", "Session is finishing")
        end
    else
        self.state = "idle"
        for index = #settle_ops, 1, -1 do
            table.insert(self.ops, 1, settle_ops[index])
        end
        if last_id and not draining then
            table.insert(self.ops, #settle_ops + 1, { type = consts.OP_TYPE.AGENT_STEP,
                message_id = last_id, from_user = true,
                request_id = request and request.request_id, ui_action_runtime = request and request.ui_action_runtime })
            self.pending_ops = self.pending_ops + 1
        end
    end
    self.turn_state.stop_request_id = nil
    self.turn_state.id = nil
    self.cancel = nil
    if self.context.on_turn_end then self.context.on_turn_end(turn_id, draining, stop_id) end
    if phase == "stop" and self.context.resume_waiting_messages then
        -- The Stop ended its turn only. The commands queued during that turn
        -- run first, as before any next turn.
        for _, op in ipairs(self.context.resume_waiting_messages().next_ops or {}) do
            table.insert(self.ops, #settle_ops + 1, op)
            self.pending_ops = self.pending_ops + 1
        end
    end
    return true
end

-- Apply queued startup configuration before ingress can admit a user turn.
-- Leave ordinary operations (including the init function) for the run loop.
function command_bus:run_initial_ops()
    while true do
        local op = self.ops[1]
        if not op or op.init ~= true then break end
        table.remove(self.ops :: {table}, 1)
        self.pending_ops = self.pending_ops - 1
        self.current_op = op
        local result, err = self:process_operation(op)
        self.current_op = nil
        if err or (result and result.error_handled) then
            return self:fail(err or result.error_message)
        end
        self:enqueue_result(result)
    end
    return true
end

-- The session process is exiting (supervisor cancel, ingress failure):
-- run takes no further operation and returns once the active one has
-- returned. The active operation keeps the settlement of its own calls until
-- then; exit settlement (fail) runs after run has returned.
function command_bus:begin_exit()
    if self.exiting then return end
    self.exiting = true
    self:wake_loop()
end

function command_bus:run()
    while self.state ~= "closed" and not self.exiting do
        local op = table.remove(self.ops :: {table}, 1)
        if op then
            self.pending_ops = self.pending_ops - 1
            if op.type == consts.OP_TYPE.AGENT_CONTINUE and self.state == "running" then
                local _, flush_err = self:flush_held(true, "step")
                if flush_err then return self:fail(flush_err, true) end
            end
            if self:admitted(op) then
                if op.type == consts.OP_TYPE.AGENT_STEP and op.from_user and self.state == "idle" then
                    self.state = "running"
                    self.turn_state.id = op.message_id
                    -- Stop closes it; the turn's in-flight model and tool calls select on it.
                    self.cancel = channel.new()
                end
                if self:stop_requested() and op.type == consts.OP_TYPE.PROCESS_TOOLS then
                    op.cancel_only = true
                end
                self.current_op = op
                local result, err = self:process_operation(op)
                self.current_op = nil
                if err then return self:fail(err) end
                self:enqueue_result(result)
            elseif op.user_command then
                local code = self.state == "closed" and "SESSION_FINISHING" or "SESSION_STOPPING"
                reject_user_command(self, op, code, "Session no longer accepts this command")
            end
        elseif self.state == "running" or self.state == "draining_stop" or self.state == "draining_finish"
            or self:has_held() then
            -- A turn ended, or input was held for a turn that never ran (the
            -- operation that was to start it wrote nothing or failed):
            -- settle it at the turn boundary, through the session inbox when
            -- it owns the boundary.
            local _, err
            if self.context.turn_boundary_callback then
                _, err = self.context.turn_boundary_callback()
            else
                _, err = self:end_turn()
            end
            if err then return self:fail(err, true) end
        else
            if self.context.queue_empty_callback then
                local _, err = self.context.queue_empty_callback()
                if err then return self:fail(err) end
            end
            if self.state ~= "closed" and #self.ops == 0 and not self:has_held() then
                self.wake:receive()
                self.wake_pending = false
            end
        end
    end
    return true
end

return command_bus

local consts = require("consts")
local logger = require("logger"):named("session.process")
local reader = require("reader")
local writer = require("writer")
local upstream = require("upstream")
local command_bus = require("command_bus")
local message_handlers = require("message_handlers")
local answer_admission = require("answer_admission")
local control_handlers = require("control_handlers")
local session_handlers = require("session_handlers")
local session_repo = require("session_repo")
local agent_context = require("agent_context")
local tools = require("tools")
local approval_recovery = require("approval_recovery")
local interruption_boundary = require("interruption_boundary")
local uuid = require("uuid")
local input_policy = require("input_policy")
local wake = require("wake")
local approval_repo = require("approval_repo")
local approval_gate = require("approval_gate")
local approval_commands = require("approval_commands")
local activation = require("activation")
local approval_projection = require("approval_projection")
local limited_log = require("limited_log")

type SessionArgs = {
    session_id: string,
    user_id: string,
    conn_pid: any?,
    parent_pid: any?,
    relayed: boolean?,
    create: boolean?,
    start_token: string?,
    recovery_notice: string?,
}

type SessionContext = {
    session_id: string,
    controller_pid: string,
    user_id: string,
    reader: any,
    writer: any,
    upstream: any,
    config: {[string]: any},
    agent_ctx: any,
    queue_empty_callback: any?,
    lifecycle_state: table?,
    set_attention_context: any?,
    activate_attention_turn: any?,
    prepare_attention_prompt: any?,
}

local attention_turn_runtime = require('attention_turn_runtime')
local attention_history = require('attention_history')
local context_attachments = require('context_attachments')
local time = require('time')
local hash = require('hash')
local attention_control_runtime = require('attention_control_runtime')
local attention_availability = require('attention_availability')
local ATTENTION_CONTROL_REQUEST_TOPIC = 'session_attention_context_request'
local ATTENTION_CONTROL_RESULT_PREFIX = 'session_attention_context_result:'
local ATTENTION_CONTROL_RESULT_SCHEMA = 'wippy.attention.session-control.v1'

local function send_attention_control_result(sender, reply_topic, response)
    local sent = process.send(sender, reply_topic, response)
    if not sent then
        logger:warn("Attention terminal result delivery failed", { session_id = response.session_id, call_id = response.request_id })
        sent = process.send(sender, reply_topic, response)
        if not sent then process.terminate(sender) end
    end
    return sent
end

local function clone(value)
    if type(value) ~= "table" then return value end
    local result = {}
    for key, item in pairs(value) do result[key] = clone(item) end
    return result
end

-- The turn whose tool approval batches a Stop or finish closes: the turn of a
-- protected session, as the approval gate names it. nil when the session is
-- not protected.
local function approval_turn(context: any): string?
    if type(context.config) ~= "table" or context.config.tool_approval == nil then return nil end
    return approval_gate.turn_id(context)
end

-- Finish, idle retire or shutdown of a protected session while a turn runs:
-- one closure transaction writes the turn fence and closes the turn's open
-- approval batches as interrupted. A failure is logged; the gate still closes
-- the batch when the finish wakes it.
local function close_approvals_for_finish(context: any)
    local turn_id = approval_turn(context)
    if not turn_id or not (context.turn_state and context.turn_state.active) then return end
    limited_log.operation(logger, "tool approval finish closure was not stored",
        "finish", "finish_closure_not_stored", context, "storage", function()
            return approval_repo.transact(context.session_id, function(dbtx)
                return approval_repo.fence_turn(dbtx, context.session_id, turn_id, "finish")
            end)
        end)
end

-- A finish taken back before the session started to finish: the finish fence
-- it wrote for the running turn is cleared, so later batches of the turn are
-- created open again. The batches it closed stay closed.
local function cancel_approvals_finish(context: any)
    context.approval_wake:cancel_finish()
    local turn_id = approval_turn(context)
    if not turn_id then return end
    limited_log.operation(logger, "tool approval finish fence was not cleared",
        "finish", "finish_fence_not_cleared", context, "storage", function()
            return approval_repo.transact(context.session_id, function(dbtx)
                return approval_repo.clear_turn_fence(dbtx, context.session_id, turn_id, "finish")
            end)
        end)
end

local function commit_stop(context: any, session_upstream: any, request_id: string?): (boolean?, string?)
    if context.stop_requested then
        if request_id then session_upstream:update_session({
            request_id = request_id, status = context.status, interaction = context.interaction,
        }) end
        return true
    end
    local running = context.status == consts.STATUS.RUNNING
        or (context.turn_state and context.turn_state.active == true)
    if request_id and not running then
        session_upstream:command_error(request_id, "SESSION_NOT_RUNNING", "Session is not running")
        return nil, "Session is not running"
    end

    local candidate_state = clone(context.turn_state)
    if candidate_state then candidate_state.input_policy = nil end
    local candidate = {
        config = context.config,
        turn_state = candidate_state,
        status = context.status,
        stop_requested = true,
        current_agent = context.current_agent,
        input_policy_revision = context.input_policy_revision,
        interaction = context.interaction,
    }
    local interaction = input_policy.snapshot(context, candidate)
    local stop_gate = nil
    local stopped, stop_err
    if context.input_apply_batch then
        stop_gate = channel.new(1)
        context.stop_commit_channel = stop_gate
    end
    local boundary, boundary_err
    if running then boundary, boundary_err = interruption_boundary.new("stop") end
    if not running or boundary then
        stopped, stop_err = context.writer:stop_with_input_rollback(context.input_apply_batch or {}, {
            status = context.status,
            meta = { interaction = interaction },
            -- A protected session closes the turn's approval batches and
            -- writes the turn fence in the Stop transaction.
            approval_turn_id = running and approval_turn(context) or nil,
        }, boundary)
    else
        stop_err = boundary_err
    end
    if not stopped then
        local detail = tostring(stop_err or "Failed to persist Stop")
        if stop_gate then stop_gate:send({ success = false, error = detail }) end
        if request_id then
            session_upstream:command_error(request_id, "STORAGE_ERROR", detail)
        else
            session_upstream:session_error("STORAGE_ERROR", detail)
        end
        return nil, detail
    end
    context.stop_requested = true
    context.turn_state = candidate_state
    input_policy.accept_committed(context, interaction, request_id)
    if stop_gate then stop_gate:send({ success = true }) end
    return true
end

local function reference_artifact(ctx, op)
    local message_id, err = ctx.writer:add_message(consts.MSG_TYPE.ARTIFACT, "", {
        artifact_id = op.artifact_id
    })
    if err then
        ctx.upstream:command_error(op.request_id, consts.ERROR_CODES.STORAGE_ERROR, "Failed to reference artifact")
        return { completed = true }
    end
    ctx.upstream:send_message_update(message_id, "artifact", {
        message_id = message_id, artifact_id = op.artifact_id
    })
    ctx.upstream:update_session({ request_id = op.request_id })
    return { completed = true }
end

local function queue_error_code(bus)
    if bus.state == "closed" then return "SESSION_FINISHING" end
    if bus.state == "draining_finish" then return "SESSION_FINISHING" end
    return "SESSION_BUSY"
end

-- THE HELD QUEUE (ctx.held)
--
-- Typed input never waits here: during a turn it is stored at once, as
-- steering or as a message that waits for the next turn
-- (message_handlers.handle_message). What waits, in arrival order, is:
--   internal context   { message_id, data, request_id } - developer and
--                      system messages, written at the next safe boundary
--   form answer        { answer_id } - the wake-up of an answer the state API
--                      already committed as a pending row
-- A running turn never admits an answer or a waiting message; the end of the
-- turn does (flush_held).
local MAX_HELD = 256
local MAX_HELD_ANSWERS = 64

local function is_answer(item: any): boolean
    return type(item) == "table" and type(item.answer_id) == "string"
end

local function hold_answer(ctx: any, message_id: string)
    local answers = 0
    for _, item in ipairs(ctx.held) do
        if is_answer(item) then
            if item.answer_id == message_id then return end
            answers = answers + 1
        end
    end
    -- Beyond the bounds the row stays pending; the end-of-turn scan admits it.
    if answers >= MAX_HELD_ANSWERS or #ctx.held >= MAX_HELD then return end
    table.insert(ctx.held, { answer_id = message_id })
end

-- A turn that ended normally is left running (finish_turn,
-- defer_completion). The next turn replaces it, or it completes here, so the
-- clients see one status change either way. Returns true, or nil and an
-- error.
local function settle_deferred_completion(ctx: any, next_turn_started: boolean): (boolean?, string?)
    if not ctx.completion_deferred then return true end
    ctx.completion_deferred = nil
    if next_turn_started then return true end
    return message_handlers.complete_turn(ctx)
end

-- Settles held input at a turn boundary. Phase "step" writes the internal
-- messages up to the first held form answer. Phase "turn_end" writes the
-- messages, admits the answers in acceptance order, and starts the next turn
-- when an answer was admitted or steering is still pending after a form.
-- Phase "stop" is "turn_end" without the next turn, up to the first waiting
-- message (command_bus:end_turn starts a turn for it after the Stop
-- settled), and phase "exit" writes the messages only. Returns the id the
-- next turn starts at (or nil), an error and the request of that turn
-- (request_id, ui_action_runtime). Input that could not be written
-- stays held, and a failed admission leaves the row pending for the plugin
-- scan.
local function flush_held(ctx: any, run_agent: boolean, phase: string?)
    phase = phase or (run_agent and "turn_end" or "exit")
    if phase ~= "step" and ctx.status == consts.STATUS.FAILED then phase = "exit" end
    local settle = phase == "turn_end" or phase == "stop"
    local steering_turn = phase == "turn_end" and message_handlers.ended_by_form(ctx)

    local admitted = {}
    local anchor = nil
    local function admit(through_id)
        if phase == "turn_end" and run_agent and not anchor then anchor = message_handlers.turn_anchor(ctx) end
        local rows, admit_err = answer_admission.admit_in_order(ctx, through_id,
            { answers_only = phase == "stop" })
        for _, row in ipairs(rows) do table.insert(admitted, row) end
        if admit_err then
            logger:warn("form answer admission failed", { session_id = ctx.session_id, error = tostring(admit_err) })
            if phase == "stop" and through_id then answer_admission.note_stopped_answer(ctx, through_id) end
        end
    end

    -- Input arriving while this runs waits for the next boundary.
    local count = #ctx.held
    for _ = 1, count do
        local item = ctx.held[1]
        if is_answer(item) then
            if phase == "step" then break end
            table.remove(ctx.held :: {any}, 1)
            if settle then admit(item.answer_id) end
        else
            local message_id, write_err = message_handlers.write_input(ctx, item)
            if not message_id then
                if ctx.upstream then
                    for _, pending in ipairs(ctx.held) do
                        if not is_answer(pending) then
                            ctx.upstream:message_error(pending.message_id,
                                consts.ERROR_CODES.STORAGE_ERROR, write_err)
                        end
                    end
                end
                answer_admission.defer_publish(ctx, admitted)
                return nil, write_err
            end
            table.remove(ctx.held :: {any}, 1)
        end
    end

    -- Pending answers whose wake-up never arrived.
    if settle and type(ctx.session_id) == "string" then admit(nil) end

    local next_turn = nil
    if phase == "turn_end" and run_agent then
        local start_err
        next_turn, start_err = answer_admission.turn_start_after(ctx, admitted, steering_turn)
        if start_err then
            answer_admission.defer_publish(ctx, admitted)
            return nil, start_err
        end
        if next_turn then
            local started, turn_err = message_handlers.start_turn(ctx, next_turn, anchor)
            if not started then
                answer_admission.defer_publish(ctx, admitted)
                return nil, turn_err
            end
        end
    end
    local settled, settle_err = settle_deferred_completion(ctx, next_turn ~= nil)
    if not settled then
        answer_admission.defer_publish(ctx, admitted)
        return nil, settle_err
    end
    if #admitted > 0 then
        if next_turn then
            -- The session status already says running for the next turn.
            answer_admission.publish_admitted(admitted)
        else
            answer_admission.defer_publish(ctx, admitted)
        end
    end
    return next_turn, nil, next_turn and answer_admission.request_of(admitted, next_turn) or nil
end

-- A form is being created inside a turn. Internal messages held since before
-- it are written ahead of the form, on the form's transaction, so the history
-- keeps them before it. Only those before the first held answer (answers
-- wait for the end of the turn). Typed input needs nothing here: a steered
-- message is stored when it arrives, so a message sent before the form
-- already sits before it and does not make it stale. Returns the written
-- entries for commit_held_before_form.
local function write_held_before_form(ctx: any, write_opts: any)
    local written = {}
    for _, item in ipairs(ctx.held) do
        if is_answer(item) then break end
        local message_id, msg_type = message_handlers.write_input(ctx, item,
            { tx = write_opts and write_opts.tx, announce = false })
        if not message_id then return nil, msg_type end
        table.insert(written, { item = item, message_id = message_id, msg_type = msg_type })
    end
    return written, nil
end

-- After the form's transaction committed: the entries are no longer held.
local function commit_held_before_form(ctx: any, written: any)
    for _ = 1, #written do table.remove(ctx.held :: {any}, 1) end
    for _, entry in ipairs(written) do
        message_handlers.announce_input(ctx, entry.message_id, entry.msg_type, entry.item)
    end
end

-- The recovery of the session's interrupted tool rounds
-- (approval_recovery): reconcile_batches closes the unfinished approval
-- batches, recover_calls does that and then settles the pending call rows
-- after the current checkpoint. `protected` says whether the session has a
-- stored tool approval activation. `session_upstream` reaches the user's
-- clients, which get the approval records and the activity recovery changed.
local function recovery_hooks(session_id: string, session_reader: any, protected: () -> boolean,
                              session_upstream: any?): any
    return {
        reconcile_batches = function()
            return approval_recovery.reconcile(session_id, protected(), session_upstream)
        end,
        recover_calls = function()
            return approval_recovery.recover_calls(session_id,
                session_reader:get_context(consts.CONTEXT_KEYS.CURRENT_CHECKPOINT_ID), protected(),
                session_upstream)
        end,
    }
end

-- Exit settlement. The bus takes no further operation (begin_exit); the
-- operation it runs keeps the settlement of its own calls until it returns.
-- wait_stopped waits for the bus to stop (while the caller keeps answering
-- the requests that operation may make) and returns the bus's error, if
-- any. Then the bus settles what is left (command_bus:fail). Returns nil
-- and the first error.
local function settle_exit(bus: any, err: any, wait_stopped: () -> any)
    bus:begin_exit()
    local stop_err = wait_stopped()
    local _, settle_err = bus:fail(err)
    return nil, settle_err or stop_err
end

-- The live approval UI surfaces of this session, pushed by the parent session
-- plugin on the dedicated topic: { session_id, live, revision }. Accepted
-- only from the plugin process that started this process and only for this
-- session; a lower or equal revision is ignored.
-- Wakes a waiting approval gate and, when a surface is live in a protected
-- session, stores config.tool_approval.ui_declared_at once. Returns true when
-- the set was accepted.
local function accept_surfaces(ctx: any, sender: any, payload: any): boolean
    if ctx.parent_pid == nil or sender ~= ctx.parent_pid then return false end
    if type(payload) ~= "table" or payload.session_id ~= ctx.session_id then return false end
    local live, revision = tonumber(payload.live), tonumber(payload.revision)
    if not live or live < 0 or live % 1 ~= 0 or not revision then return false end
    local current = ctx.approval_surfaces
    if type(current) == "table" and revision <= (tonumber(current.revision) or 0) then return false end
    -- The revision each connection's current declaration came with: one that
    -- withdraws and declares again has a new one.
    local previous = type(current) == "table" and current.declared or {}
    local declared: {[string]: number} = {}
    for conn_pid in pairs(payload.connections or {}) do declared[conn_pid] = previous[conn_pid] or revision end
    ctx.approval_surfaces = { live = live, revision = revision, connections = payload.connections, declared = declared }
    ctx.approval_wake:notify(wake.KIND.SURFACES)
    if live > 0 then
        limited_log.operation(logger, "approval surface history was not stored",
            "activation", "surface_history_not_stored", ctx, "storage", function()
                return activation.note_declared(ctx)
            end)
    end
    return true
end

-- Runs `work` in its own coroutine of the session process, beside the
-- command bus (see session_handlers.generate_title).
local function run_in_background(work: any)
    coroutine.spawn(work)
end

local function reserve_attention_control(pending)
    if pending.terminal or not pending.snapshot.groups.context_control.available then return false end
    -- No yield separates the final availability check from reserving the
    -- outcome. Once commit starts, only its result may settle the caller.
    pending.committing = true
    return true
end

local function withdraw_attention_controls(controls, session_id, send_result)
    for _, pending in pairs(controls) do
        local state = pending.snapshot.groups.context_control
        if not state.available and not pending.terminal and not pending.committing and not pending.committed then
            pending.terminal = true
            send_result(pending.sender, pending.reply_topic, {
                schema = ATTENTION_CONTROL_RESULT_SCHEMA, request_id = pending.request_id,
                session_id = session_id, error = "ATTENTION_CONTEXT_UNAVAILABLE", reason = "unavailable",
                forced_reason = state.reason,
            })
        end
    end
end

-- The turn boundary, run by the session inbox once the command bus is empty
-- (turn_boundary_callback). The turn continues for steering that is due, or
-- ends: the rest of the held queue and the pending answers are settled, and
-- the next turn may start. A turn that ends normally is completed only after
-- that (flush_held), so a turn that admitted answers goes straight into the
-- next one without an idle status in between. Returns true, or nil and an
-- error.
local function turn_boundary(ctx: any, bus: any): (boolean?, string?)
    -- Internal messages held during the turn, up to the first held form
    -- answer: a continuation step sees them.
    local _, flush_err = flush_held(ctx, false, "step")
    if flush_err then return nil, flush_err end
    local finished, finish_err = message_handlers.finish_turn(ctx, { defer_completion = true })
    if not finished then return nil, finish_err end
    if finished.completed then
        local _, end_err = bus:end_turn()
        if end_err then return nil, end_err end
        -- flush_held completes the deferred turn; this covers a context
        -- without the held-input hooks, where end_turn settles nothing.
        local settled, settle_err = settle_deferred_completion(ctx, false)
        if not settled then return nil, settle_err end
        return true
    end
    for _, next_op in ipairs(finished.next_ops or {}) do
        local queued, queue_err = bus:queue_op(next_op)
        if not queued then return nil, queue_err end
    end
    return true
end

local function turn_running(ctx: any, bus: any): boolean
    return (ctx.turn_state and ctx.turn_state.active) or bus:is_turn_active()
end

-- The connection the live output goes to: the one that sent the turn's input.
-- A message sets it once it is accepted; a command that arrives during a turn
-- leaves it there.
local function note_sender(ctx: any, bus: any, topic: string, conn_pid: any)
    if conn_pid and (topic == consts.TOPICS.MESSAGE or not turn_running(ctx, bus)) then
        ctx.upstream.conn_pid = conn_pid
    end
end

-- `sender` is the process the inbox message came from.
local function route_input(ctx: any, bus: any, topic: string, payload_data: any, session_state: any, sender: any?)
    payload_data = payload_data or {}
    if topic ~= consts.TOPICS.MESSAGE then note_sender(ctx, bus, topic, payload_data.conn_pid) end
    if topic == consts.TOPICS.STOP or
        (topic == consts.TOPICS.COMMAND and payload_data.command == consts.COMMANDS.STOP) then
        local stop_request_id = bus.turn_state.stop_request_id or payload_data.stop_request_id
        if not stop_request_id then
            local generated, id_err = uuid.v7()
            if id_err then return nil, id_err end
            stop_request_id = generated
        end
        -- commit_stop closes the turn's approval batches in the Stop
        -- transaction; bus:request_stop closes the turn's cancellation channel.
        local committed = commit_stop(ctx, ctx.upstream, payload_data.request_id :: string?)
        if not committed then return true end
        ctx.approval_wake:notify(wake.KIND.STOP)
        local requested = bus:request_stop(stop_request_id)
        if ctx.parent_pid then
            process.send(ctx.parent_pid :: string,
                requested and consts.TOPICS.STOP_ESCALATION or consts.TOPICS.STOP_RESOLVED, {
                    session_id = ctx.session_id, turn_id = requested and bus.turn_state.id or nil,
                    stop_request_id = stop_request_id,
                    from_pid = process.pid(), supervised = payload_data.stop_supervised == true
                })
        end
        return true
    end
    if topic == consts.TOPICS.MESSAGE then
        if session_state.finishing then
            ctx.upstream:command_error(payload_data.request_id, "SESSION_FINISHING", "Session is finishing")
            return true
        end
        local data = type(payload_data.data) == "table" and payload_data.data or {}
        local is_user = data.type ~= consts.MSG_TYPE.DEVELOPER
            and data.type ~= consts.MSG_TYPE.SYSTEM
        if is_user then
            if bus.state == "closed" or bus.state == "draining_finish" then
                ctx.upstream:command_error(payload_data.request_id, queue_error_code(bus),
                    "Session is not accepting messages")
                return true
            end
            if #bus.ops + #bus.settle_ops >= 256 and not (ctx.turn_state and ctx.turn_state.active) then
                ctx.upstream:command_error(payload_data.request_id, "SESSION_BUSY", "Command bus queue is full")
                return true
            end
            -- The inbox serializes durable admission with Stop and completion.
            local admitted, admit_err = message_handlers.handle_message(ctx, {
                data = data, request_id = payload_data.request_id,
                ui_action_runtime = payload_data.ui_action_runtime,
            })
            if not admitted then
                local code = admit_err == "Request ID conflict" and consts.ERROR_CODES.REQUEST_CONFLICT
                    or consts.ERROR_CODES.STORAGE_ERROR
                ctx.upstream:command_error(payload_data.request_id, code, admit_err or "Failed to accept input")
            else
                -- An accepted message, or the retry of one, has an id.
                if admitted.message_id then note_sender(ctx, bus, topic, payload_data.conn_pid) end
                -- Committed steering: a new pending input is stored. Wakes a
                -- waiting approval gate. The pending input itself is the
                -- durable closure: the gate's release transaction refuses a
                -- batch while one is stored and closes it as superseded.
                if admitted.steered then
                    ctx.approval_wake:notify(wake.KIND.STEERING)
                end
                for _, next_op in ipairs(admitted.next_ops or {}) do
                    local queued, queue_err = bus:queue_op(next_op)
                    if not queued then return nil, queue_err end
                end
            end
        else
            -- Internal context messages retain the upstream safe-boundary buffer.
            if #ctx.held >= MAX_HELD then
                ctx.upstream:command_error(payload_data.request_id, "SESSION_BUSY", "Deferred message buffer is full")
                return true
            end
            local message_id, id_err = uuid.v7()
            if id_err then return nil, id_err end
            local item = { message_id = message_id, data = data, request_id = payload_data.request_id }
            if bus:is_turn_active() then
                table.insert(ctx.held, item)
            else
                item.type = consts.OP_TYPE.HANDLE_MESSAGE
                local queued, queue_err = bus:queue_op(item)
                if not queued then
                    ctx.upstream:command_error(payload_data.request_id, queue_error_code(bus), queue_err)
                    return true
                end
            end
            note_sender(ctx, bus, topic, payload_data.conn_pid)
        end
        return true
    end
    if topic == consts.TOPICS.FORM_ANSWER then
        -- The answer row is already committed and marked pending, so nothing
        -- here needs to be durable: a dropped wake-up is recovered by the
        -- end-of-turn, startup and plugin scans. Never admitted mid-turn: the
        -- running turn must not see an answer that arrived after it started;
        -- it waits in the held queue in arrival order. While idle it is
        -- admitted here, in the inbox, like an idle typed message, so a
        -- message arriving meanwhile cannot start a second turn. Without a
        -- message id this is the plugin asking the session to look for
        -- pending answers.
        local message_id = payload_data.message_id
        if session_state.finishing or bus.state == "closed" or bus.state == "draining_finish" then
            return true
        end
        if turn_running(ctx, bus) then
            if type(message_id) == "string" and message_id ~= "" then hold_answer(ctx, message_id) end
        else
            local result = message_handlers.admit_answer(ctx)
            for _, next_op in ipairs(result.next_ops or {}) do
                local queued, queue_err = bus:queue_op(next_op)
                if not queued then return nil, queue_err end
            end
        end
        return true
    end
    if topic ~= consts.TOPICS.COMMAND then return true end
    local op = nil
    if payload_data.command == consts.COMMANDS.CONTEXT then
        op = { type = consts.OP_TYPE.HANDLE_CONTEXT, action = payload_data.action,
            key = payload_data.key, data = payload_data.data, from_pid = payload_data.from_pid,
            request_id = payload_data.request_id }
    elseif payload_data.command == consts.COMMANDS.AGENT and payload_data.name then
        op = { type = consts.OP_TYPE.AGENT_CHANGE, agent_id = payload_data.name,
            request_id = payload_data.request_id }
    elseif payload_data.command == consts.COMMANDS.MODEL and payload_data.name then
        op = { type = consts.OP_TYPE.MODEL_CHANGE, model = payload_data.name,
            request_id = payload_data.request_id }
    elseif payload_data.command == consts.COMMANDS.ARTIFACT then
        if payload_data.artifact_id then
            if bus.state == "closed" or bus.state == "draining_finish" then
                ctx.upstream:command_error(payload_data.request_id, queue_error_code(bus), "Session is finishing")
            else
                reference_artifact(ctx, { artifact_id = payload_data.artifact_id,
                    request_id = payload_data.request_id })
            end
            return true
        elseif payload_data.artifacts then
            op = { type = consts.OP_TYPE.CONTROL_ARTIFACTS,
                artifacts = payload_data.artifacts, request_id = payload_data.request_id }
        else
            ctx.upstream:command_error(payload_data.request_id, consts.ERROR_CODES.INVALID_JSON,
                "Either artifact_id or artifacts array required")
        end
    end
    if op then
        op.user_command = true
        -- Sent by the session's user: the parent plugin stamps
        -- sender_user_id only on what its authenticated relay forwards.
        -- Only such a command may restore tool approval grants.
        op.user_authenticated = sender ~= nil and sender == ctx.parent_pid
            and type(payload_data.sender_user_id) == "string" and payload_data.sender_user_id == ctx.user_id
        local queued, queue_err = bus:queue_op(op)
        if not queued then
            ctx.upstream:command_error(payload_data.request_id, queue_error_code(bus), queue_err)
        end
    end
    return true
end

local function run(args: SessionArgs)
    if not args or not args.user_id or not args.session_id then
        error(consts.ERR.MISSING_ARGS)
    end

    local session_reader, err = reader.open(args.session_id)
    if err then
        error("Failed to open session: " .. err)
    end

    local session_data = session_reader:state()
    local session_config = session_data.config or {}

    -- A session ID has one registered process.
    local registry_name = consts.REGISTRY.SESSION .. args.session_id
    local registered, register_err = process.registry.register(registry_name, nil, process.registry.EVENTUAL)
    if not registered then
        local registration_error = tostring(register_err or "unknown error")
        local kind_ok, register_kind = pcall(function() return register_err:kind() end)
        local duplicate_name = registration_error:match("name.-already registered") ~= nil
        if kind_ok and register_kind == "AlreadyExists" and duplicate_name then
            return { status = "refused", session_id = args.session_id, error = registration_error }
        end
        error("Failed to register session " .. registry_name .. ": " .. registration_error)
    end

    local session_writer, writer_err = writer.new(args.session_id)
    if not session_writer then
        error("Failed to create session writer: " .. writer_err)
    end

    -- Whether the session is protected: its stored tool approval activation,
    -- in the live config once the session context exists.
    local live_context: any = nil
    local function protected(): boolean
        local config = (live_context and live_context.config) or session_config
        return type(config) == "table" and config.tool_approval ~= nil
    end
    local session_upstream = upstream.new(args.session_id, args.conn_pid, args.parent_pid,
        args.relayed ~= true and session_data.user_id or nil)
    local hooks = recovery_hooks(args.session_id, session_reader, protected, session_upstream)

    local recovered_calls = 0
    if not args.create then
        local count, recovery_err = hooks.recover_calls()
        if recovery_err then error("Failed to recover pending calls: " .. recovery_err) end
        recovered_calls = count
    end

    local interrupted = session_data.status == consts.STATUS.RUNNING
        or session_data.status == consts.STATUS.FAILED or session_data.status == consts.STATUS.ERROR
    if not args.create and (interrupted or recovered_calls > 0) then
        local boundary, boundary_err = interruption_boundary.new("recovery")
        if not boundary then error("Failed to create recovery boundary: " .. tostring(boundary_err)) end
        local committed, commit_err = session_writer:stop_with_input_rollback({}, {}, boundary)
        if not committed then error("Failed to persist recovery boundary: " .. tostring(commit_err)) end
    end

    local policy_requests = channel.new(16)
    local boundary_reply: any = channel.new(1)
    local boundary_topic = "session.internal.turn_boundary"
    local self_pid = process.pid()

    -- Initialize agent context using session config
    local agent_opts = {
        enable_cache = session_config.enable_agent_cache == true,
        context = {} :: {[string]: any},
    }
    local agent_ctx = agent_context.new(agent_opts)

    -- Re-apply persisted declarative trait/tool overlays so they survive a process
    -- restart. A list overlay replaces the agent's own set; `false` is the cleared
    -- marker written on an agent switch (config can't drop a key) and is skipped.
    if type(session_config.active_traits) == "table" then
        agent_ctx:set_active_traits(session_config.active_traits)
    end
    if type(session_config.active_tools) == "table" then
        agent_ctx:set_active_tools(session_config.active_tools)
    end

    -- Configure delegation if enabled
    local delegation_func_id = session_config.delegation_func_id
    if delegation_func_id then
        if type(delegation_func_id) ~= "string" then
            error("delegation_func_id must be a string")
        end
        local delegation_schema = nil
        local tool_schema, schema_err = tools.get_tool_schema(delegation_func_id)
        if tool_schema and tool_schema.schema then
            delegation_schema = tool_schema.schema
        end

        agent_ctx:configure_delegate_tools({
            enabled = true,
            description_suffix = session_config.delegation_description_suffix,
            default_schema = delegation_schema
        })
    end

    local context: any = {
        session_id = args.session_id,
        controller_pid = tostring(process.pid()),
        user_id = args.user_id,
        reader = session_reader,
        writer = session_writer,
        upstream = session_upstream,
        config = session_config,
        agent_ctx = agent_ctx,
        held = {},
        parent_pid = args.parent_pid,
        lifecycle_state = {},
        status = consts.STATUS.IDLE,
        interaction = session_data.meta and session_data.meta.interaction,
        input_policy_revision = tonumber(session_data.meta and session_data.meta.interaction
            and session_data.meta.interaction.revision) or 0,
        stop_requested = false,
        turn_generation = 0,
        -- Tool approval: the wake hub of this process and the live approval
        -- UI surfaces the parent plugin last sent (nil before any).
        approval_wake = wake.new(),
        approval_surfaces = nil,
    }
    -- Work that must not hold up the turn (the session title).
    context.run_in_background = run_in_background
    -- The session status is kept by the turn boundary (message_handlers.
    -- finish_turn). The queue-empty callback is set below, after the finish check exists.
    context.turn_boundary_callback = function()
        local sent, send_err = process.send(self_pid, boundary_topic, { generation = context.turn_generation })
        if not sent then return nil, send_err or "Failed to request turn completion" end
        local result = boundary_reply:receive()
        return result.value, result.error
    end
    context.operation_error_callback = function(op, err)
        if context.turn_state and context.turn_state.active and
            (op.type == consts.OP_TYPE.AGENT_STEP or op.type == consts.OP_TYPE.AGENT_CONTINUE
                or op.type == consts.OP_TYPE.PROCESS_TOOLS) then
            context.turn_state.failed = true
        end
    end
    context.request_input_policy = function(request, agent)
        local reply = channel.new(1)
        policy_requests:send({ request = request, agent = agent, reply = reply })
        local result = reply:receive()
        return result.value, result.error
    end
    context.refresh_interaction = function(clear_turn)
        local reply = channel.new(1)
        policy_requests:send({ refresh = true, clear_turn = clear_turn, reply = reply })
        local result = reply:receive()
        return result.value, result.error
    end

    local function active_agent()
        if context.config.agent_id and context.config.agent_id ~= "" then
            local agent, load_err = agent_ctx:load_agent(context.config.agent_id, { model = context.config.model })
            if not agent then return nil, load_err end
            context.current_agent = activation.bind(context, agent)
        end
        return context.current_agent
    end
    local _, initial_agent_err = active_agent()
    if initial_agent_err then error("Failed to load initial agent: " .. tostring(initial_agent_err), 0) end
    local initial_interaction = input_policy.snapshot(context, context)
    local initialized, initial_err = session_writer:update_meta({
        status = consts.STATUS.IDLE, meta = { interaction = initial_interaction },
    })
    if not initialized then error("Failed to initialize interaction: " .. tostring(initial_err)) end
    context.interaction = initial_interaction
    context.input_policy_revision = initial_interaction.revision

    context.flush_held = function(run_agent, phase) return flush_held(context, run_agent, phase) end
    context.resume_waiting_messages = function() return message_handlers.resume_waiting_messages(context) end
    context.write_held_before_form = function(write_opts) return write_held_before_form(context, write_opts) end
    context.commit_held_before_form = function(written) return commit_held_before_form(context, written) end
    live_context = context
    -- command_bus:fail closes the unfinished approval batches first, then
    -- settles the queued rounds and the remaining pending calls.
    context.reconcile_batches = hooks.reconcile_batches
    context.settle_intents = hooks.recover_calls

    local attention_control: any = attention_control_runtime.new({
        connection_id = args.conn_pid,
        new_id = function()
            return uuid.v7()
        end,
        now = function()
            return time.now():unix()
        end,
    })
    context.issue_attention_control = function(agent_id, call_id)
        return attention_control:issue({
            session_id = args.session_id,
            agent_id = agent_id,
            request_id = call_id,
        })
    end
    context.invalidate_attention_control = function()
        attention_control:invalidate()
    end

    local attention_turn: any = attention_turn_runtime.new(context)
    context.activate_attention_turn = function(op)
        attention_control:invalidate()
        context.attention_pending_runtime = nil
        context.attention_activation_losses = {}
        local runtime = attention_turn:activate(op)
        if runtime then
            for _, update in ipairs(context.attention_activation_losses) do
                attention_availability.reduce(runtime.attention_snapshot, update.conn_pid, update.groups, update.revision)
            end
        end
        context.attention_activation_losses = nil
        context.attention_pending_runtime = runtime
        attention_control:set_connection(runtime and runtime.attention_snapshot and runtime.attention_snapshot.conn_pid)
        return runtime
    end
    context.prepare_attention_prompt = function(options) return attention_history.build(context, options) end

    local current_attention_context = session_data.attention_context or { revision = 0 }
    local function emit_attention_context(attention_context)
        local incoming_revision = tonumber(attention_context and attention_context.revision)
        local current_revision = tonumber(current_attention_context.revision) or 0
        if not incoming_revision or incoming_revision <= current_revision then
            return false
        end
        current_attention_context = attention_context
        session_upstream:update_session({ attention_context = attention_context })
        return true
    end
    local function update_attention_context(enabled: any, expected_revision: any, updated_by: string, can_commit: any?, committed: any?)
        if enabled and not context_attachments.supports('wippy.attention', 4) then
            return nil, 'ATTENTION_CONTEXT_CAPABILITY_UNAVAILABLE'
        end
        return session_repo.update_attention_context(
            args.session_id,
            enabled,
            expected_revision,
            updated_by, nil, can_commit, committed
        )
    end
    context.set_attention_context = function(enabled, expected_revision, agent_id, can_commit, committed)
        local snapshot = attention_availability.snapshot(context)
        if not snapshot.groups.context_control.available then return nil, "ATTENTION_CONTEXT_UNAVAILABLE" end
        if type(agent_id) ~= "string" or agent_id == "" then
            return nil, "ATTENTION_CONTEXT_AGENT_REQUIRED"
        end
        if agent_id ~= context.config.agent_id then
            return nil, "ATTENTION_CONTEXT_AGENT_STALE"
        end
        local state, update_err, current = update_attention_context(
            enabled,
            expected_revision,
            "agent:" .. agent_id, can_commit, committed
        )
        if state then
            emit_attention_context(state)
        end
        return state, update_err, current
    end

    -- Attention commands answer directly from the inbox; they never queue on
    -- the command bus. Returns true when the command was handled here.
    local function handle_attention_command(payload_data)
        if payload_data.command == 'context_transport_capabilities' then
            local capabilities, capability_err = message_handlers.context_transport_capabilities(payload_data.capabilities_version)
            if capabilities then
                session_upstream:command_success(payload_data.request_id, capabilities)
            else
                session_upstream:command_error(payload_data.request_id,
                    capability_err == 'INVALID_CAPABILITIES_VERSION' and capability_err or 'CONTEXT_STAGING_UNAVAILABLE', 'Context transport unavailable')
            end
            return true
        end
        if payload_data.command == consts.COMMANDS.ATTENTION_CONTEXT_SET then
            local attention_context, attention_err = update_attention_context(
                payload_data.enabled,
                payload_data.expected_revision,
                args.user_id
            )
            if attention_context then
                emit_attention_context(attention_context)
                session_upstream:command_success(payload_data.request_id, {
                    attention_context = attention_context,
                })
            elseif attention_err == 'ATTENTION_CONTEXT_REVISION_CONFLICT' then
                session_upstream:command_error(payload_data.request_id, attention_err,
                    'Attention context revision is stale')
            else
                session_upstream:command_error(payload_data.request_id, attention_err,
                    'Attention context update rejected')
            end
            return true
        end
        return false
    end

    local session_state = {
        stopping = false,
        finishing = false,
        interrupted = false,
        bus_done_received = false
    }
    local finish_generation = 0
    local pending_finish = false
    local finish_check_sent = false
    local bus = command_bus.new(context)
    local function schedule_finish_check()
        if pending_finish and not finish_check_sent then
            finish_check_sent = true
            process.send(process.pid(), consts.TOPICS.FINISH_AND_EXIT, {
                finish_generation = finish_generation,
            })
        end
        return true
    end
    -- An empty queue announces the answers admitted without a turn (after a
    -- stop), which read as delivered now that the session is idle, and then
    -- checks whether a pending retirement can proceed. One callback does both:
    -- the command bus calls only one.
    context.queue_empty_callback = function()
        answer_admission.publish_deferred(context)
        return schedule_finish_check()
    end
    context.on_turn_end = function(turn_id, stop_requested, stop_request_id)
        if stop_requested and args.parent_pid then
            process.send(args.parent_pid :: string, consts.TOPICS.STOP_RESOLVED, {
                session_id = args.session_id, turn_id = turn_id,
                stop_request_id = stop_request_id, from_pid = process.pid()
            })
        end
        schedule_finish_check()
    end

    -- Mount all operation handlers
    bus:mount_op_handler(consts.OP_TYPE.HANDLE_MESSAGE, message_handlers.handle_message)
    bus:mount_op_handler(consts.OP_TYPE.AGENT_STEP, message_handlers.agent_step)
    bus:mount_op_handler(consts.OP_TYPE.PROCESS_TOOLS, message_handlers.process_tools)
    bus:mount_op_handler(consts.OP_TYPE.AGENT_CONTINUE, message_handlers.agent_continue)

    bus:mount_op_handler(consts.OP_TYPE.CONTROL_ARTIFACTS, function(ctx, op)
        local result, artifact_err = control_handlers.control_artifacts(ctx, op)
        if not result then return nil, artifact_err end
        -- A refusal is answered by the command bus with its error code.
        if op.user_command and op.request_id and type(result.rejected) ~= "string" then
            ctx.upstream:update_session({ request_id = op.request_id })
        end
        return result
    end)
    bus:mount_op_handler(consts.OP_TYPE.CONTROL_CONTEXT, control_handlers.control_context)
    bus:mount_op_handler(consts.OP_TYPE.CONTROL_MEMORY, control_handlers.control_memory)
    bus:mount_op_handler(consts.OP_TYPE.CONTROL_CONFIG, control_handlers.control_config)

    bus:mount_op_handler(consts.OP_TYPE.AGENT_CHANGE, session_handlers.agent_change)
    bus:mount_op_handler(consts.OP_TYPE.MODEL_CHANGE, session_handlers.model_change)
    bus:mount_op_handler(consts.OP_TYPE.GENERATE_TITLE, session_handlers.generate_title)
    bus:mount_op_handler(consts.OP_TYPE.CREATE_CHECKPOINT, session_handlers.create_checkpoint)
    bus:mount_op_handler(consts.OP_TYPE.CHECK_BACKGROUND_TRIGGERS, session_handlers.check_background_triggers)
    bus:mount_op_handler(consts.OP_TYPE.EXECUTE_FUNCTION, session_handlers.execute_function)
    bus:mount_op_handler(consts.OP_TYPE.HANDLE_CONTEXT, control_handlers.handle_context_command)

    if args.create then

        if session_config.agent_id and session_config.agent_id ~= "" then
            bus:queue_op({
                type = consts.OP_TYPE.AGENT_CHANGE,
                agent_id = session_config.agent_id,
                init = true
            })
        end

        if session_config.model and session_config.model ~= "" then
            bus:queue_op({
                type = consts.OP_TYPE.MODEL_CHANGE,
                model = session_config.model,
                init = true
            })
        end

        if session_config.init_function_id and session_config.init_function_id ~= "" then
            bus:queue_op({
                type = consts.OP_TYPE.EXECUTE_FUNCTION,
                function_id = session_config.init_function_id,
                function_params = session_config.init_function_params,
            })
        end
    end

    local bus_done = channel.new()


    local inbox = process.inbox()
    local events = process.events()
    local exit_err = nil :: string?

    if args.parent_pid then
        process.send(args.parent_pid :: string, consts.TOPICS.SESSION_OPENED, {
            session_id = args.session_id, from_pid = process.pid()
        })
    end

    -- Init switches publish upstream events, so announce the session first.
    -- Drain them before accepting input: admission activates the first turn,
    -- and a later agent switch would turn it into a failed handoff.
    local initial_ok, initial_ops_err = bus:run_initial_ops()
    if not initial_ok then
        error("Failed to apply initial session configuration: " .. tostring(initial_ops_err))
    end

    if args.recovery_notice or recovered_calls > 0 then
        session_upstream:session_error("recovery_incomplete",
            args.recovery_notice or "The previous turn stopped before completion. Send a new message to continue.")
    end

    if not args.create then
        session_reader:reset()
        local policies_ok, policies_err = message_handlers.recover_behavior_controls(context)
        if not policies_ok then error("Failed to recover behavior policies: " .. tostring(policies_err)) end
    end

    -- The open announcement carries the tool approval fields, read after
    -- recovery, so a client knows whether the session is protected before it
    -- renders the transcript (docs/tool-approval-protocol.md section 9).
    local approval_fields, approval_fields_err = approval_projection.announcement(args.session_id, context.config,
        args.user_id)
    if not approval_fields then
        error("Failed to read the tool approval session fields: " .. tostring(approval_fields_err))
    end
    local announced = session_upstream:update_session({
        agent = context.config.agent_id,
        model = context.config.model,
        status = consts.STATUS.IDLE,
        last_message_date = session_data.last_message_date,
        public_meta = session_data.public_meta,
        interaction = context.interaction,
        attention_context = session_data.attention_context,
        activity = approval_fields.activity,
        activity_revision = approval_fields.activity_revision,
        tool_approval = approval_fields.tool_approval,
    })
    -- An announcement that was not delivered leaves the marker unset, so the
    -- first agent step publishes the activation.
    if announced then context.tool_approval_published_revision = approval_fields.tool_approval.revision end

    -- Form answers accepted while no session process was running (or whose
    -- wake-up was lost) are admitted first, in acceptance order, and start a
    -- turn. After the idle announcement above, so the running status that
    -- follows is the last one the clients see.
    if not args.create then
        local admitted = message_handlers.admit_answer(context)
        for _, next_op in ipairs(admitted.next_ops or {}) do
            local queued, queue_err = bus:queue_op(next_op)
            if not queued then error("Failed to start the pending answer turn: " .. tostring(queue_err)) end
        end
    end

    coroutine.spawn(function()
        local _, bus_err = bus:run()
        if bus_err then
            logger:warn("command bus error", { error = bus_err })
            bus:stop()
        end
        bus_done:send({ error = bus_err })
    end)
    local ingress_cases = {
        inbox:case_receive(),
        events:case_receive(),
        bus_done:case_receive(),
        policy_requests:case_receive()
    }
    local pending_attention_controls = {}
    while not session_state.stopping do
        local result = channel.select(ingress_cases)

        if not result.ok then
            break
        end

        -- Recovery sends that failed stay queued until an ingress wake retries them.
        if session_upstream.approval_recovery_pending then approval_recovery.publish(session_upstream, {}, nil) end

        if result.channel == policy_requests then
            local request: any = (result.value :: any)
            local value, policy_err
            if request.refresh then
                local previous_policy = context.turn_state and context.turn_state.input_policy
                if request.clear_turn then input_policy.clear_turn(context) end
                local _, load_err = active_agent()
                if load_err then policy_err = load_err
                else value, policy_err = input_policy.publish(context, true) end
                if policy_err and context.turn_state then
                    context.turn_state.input_policy = previous_policy
                end
            else
                value, policy_err = input_policy.apply_request(context, request.request, request.agent)
            end
            request.reply:send({ value = value, error = policy_err })
        elseif result.channel == inbox then
            local msg = result.value
            local topic = msg:topic()
            if topic == boundary_topic then
                local boundary = msg:payload():data()
                local boundary_err = nil
                if #bus.ops == 0 and boundary.generation == context.turn_generation then
                    local _, err = turn_boundary(context, bus)
                    boundary_err = err
                end
                boundary_reply:send({ value = not boundary_err, error = boundary_err })
            elseif topic == "cancel_finish" then
                if msg:from() == args.parent_pid and not session_state.finishing then
                    finish_generation = finish_generation + 1
                    pending_finish = false
                    finish_check_sent = false
                    cancel_approvals_finish(context)
                end
            elseif topic == consts.TOPICS.APPROVAL_CHANGED then
                -- A decision committed through wippy.session.approval:decide.
                -- The message carries no authority: the waiting gate rereads
                -- the committed state.
                context.approval_wake:notify(wake.KIND.DECISION)
            elseif topic == consts.TOPICS.APPROVAL_SURFACES then
                if not accept_surfaces(context, msg:from(), msg:payload():data()) then
                    logger:warn("approval surface update refused",
                        { session_id = args.session_id, from = tostring(msg:from()) })
                end
            elseif topic == consts.TOPICS.FINISH_AND_EXIT then
                local request = msg:payload():data() or {}
                local internal = msg:from() == process.pid()
                local current = (internal and pending_finish
                    and request.finish_generation == finish_generation)
                    or (msg:from() == args.parent_pid and request.finish_generation == nil)
                if current then
                    finish_check_sent = false
                    if request.finish_generation == nil then
                        finish_generation = finish_generation + 1
                    end
                    -- Finish, idle retire or shutdown closes the turn's
                    -- approval batches, then wakes a waiting approval gate.
                    close_approvals_for_finish(context)
                    context.approval_wake:notify(wake.KIND.FINISH)
                    if not bus:is_quiescent() then
                        pending_finish = true
                    else
                        pending_finish = false
                        session_state.finishing = true
                        context.status = "finishing"
                        bus:finish()
                    end
                end
            elseif topic == 'session_attention_activated' then
                attention_turn:activated(msg:from(), msg:payload():data())
            elseif topic == "attention_availability" then
                local update = msg:payload():data()
                if msg:from() == args.parent_pid and type(update) == "table" and update.session_id == args.session_id then
                    attention_availability.update(context, update)
                    withdraw_attention_controls(pending_attention_controls, args.session_id, send_attention_control_result)
                end
            elseif topic == ATTENTION_CONTROL_REQUEST_TOPIC then
                local request = msg:payload():data() or {}
                if type(request.request_id) == 'string' and request.request_id ~= '' then
                    local digest = hash.sha256(request.request_id)
                    local reply_topic = digest and ATTENTION_CONTROL_RESULT_PREFIX .. digest or ''
                    local sender = msg:from()
                    local key = tostring(sender) .. ":" .. request.request_id
                    if not pending_attention_controls[key] then
                        local snapshot = attention_availability.snapshot(context)
                        local pending = { sender = sender, reply_topic = reply_topic, request_id = request.request_id,
                            snapshot = snapshot }
                        pending_attention_controls[key] = pending
                        run_in_background(function()
                            local state = snapshot.groups.context_control
                            local response
                            if not state.available then
                                response = { schema = ATTENTION_CONTROL_RESULT_SCHEMA, request_id = request.request_id,
                                    session_id = args.session_id, error = "ATTENTION_CONTEXT_UNAVAILABLE", reason = "unavailable",
                                    forced_reason = attention_availability.FORCED[state.reason] and state.reason or nil }
                            else
                                response = attention_control:handle(request, tostring(sender), {
                                    schema = ATTENTION_CONTROL_RESULT_SCHEMA,
                                    session_id = args.session_id,
                                    agent_id = context.config.agent_id,
                                    reply_topic = reply_topic,
                                }, function(enabled, revision, agent_id)
                                    return context.set_attention_context(enabled, revision, agent_id,
                                        function() return reserve_attention_control(pending) end,
                                        function() pending.committed = true end)
                                end)
                            end
                            if reply_topic ~= '' and not pending.terminal then
                                pending.terminal = true
                                send_attention_control_result(sender, reply_topic, response)
                            end
                            pending_attention_controls[key] = nil
                        end)
                    end
                end
            elseif topic == consts.TOPICS.ATTENTION_CONTEXT_UPDATED then
                local notification = msg:payload():data() or {}
                if type(notification.attention_context) == 'table' then
                    emit_attention_context(notification.attention_context)
                end
            elseif topic == consts.TOPICS.SESSION_UPDATED then
                local changes = msg:payload():data()
                if type(changes) == "table" then
                    local refreshed, refresh_err, deleted = session_upstream:refresh_external(changes)
                    if not refreshed then
                        session_upstream:session_error("session_update_failed", tostring(refresh_err))
                    elseif deleted then
                        -- The row is authoritatively gone. Retire this owner;
                        -- reconnect cannot cancel deletion. In-flight work keeps
                        -- the same safe-boundary finish as other retirements.
                        session_state.finishing = true
                        finish_generation = finish_generation + 1
                        finish_check_sent = false
                        -- Deletion cancels the turn's in-flight calls and
                        -- wakes a waiting approval gate, which puts deletion
                        -- first; the rows are gone, so no batch closure is
                        -- written.
                        bus:cancel_turn()
                        context.approval_wake:notify(wake.KIND.DELETED)
                        if bus:is_quiescent() then
                            bus:finish()
                        else
                            pending_finish = true
                        end
                    end
                end
            else
                local payload_data = msg:payload():data()
                local attention_handled = false
                if session_state.finishing then
                    if type(payload_data) == 'table' and payload_data.request_id then
                        session_upstream:command_error(payload_data.request_id, "SESSION_FINISHING", "Session is finishing")
                    end
                    attention_handled = true
                end
                if not attention_handled and type(payload_data) == 'table'
                    and (topic == consts.TOPICS.MESSAGE or topic == consts.TOPICS.COMMAND) then
                    if topic == consts.TOPICS.COMMAND then note_sender(context, bus, topic, payload_data.conn_pid) end
                    -- Tool approval decisions and revocations are answered
                    -- here too, never through the command bus, where the
                    -- approval gate waits.
                    attention_handled = topic == consts.TOPICS.COMMAND and (handle_attention_command(payload_data)
                        or approval_commands.handle(context, msg:from(), payload_data))
                end
                if not attention_handled then
                    local _, route_err = route_input(context, bus, topic, payload_data, session_state, msg:from())
                    if route_err then
                        exit_err = "Session ingress failed: " .. route_err
                        break
                    end
                end
            end
        elseif result.channel == events then
            local event = result.value

            if event.kind == process.event.CANCEL then
                session_state.stopping = true
                session_state.interrupted = true
                break
            elseif event.kind == process.event.EXIT then
                logger:debug("child process exited", { from = event.from })
            elseif event.kind == process.event.LINK_DOWN then
                logger:warn("linked process failed", { from = event.from })
            end
        elseif result.channel == bus_done then
            session_state.bus_done_received = true
            if result.value.error then
                exit_err = result.value.error
                break
            elseif session_state.finishing then
                session_state.stopping = true
                break
            end
        end
    end

    input_policy.clear_turn(context)
    context.stop_requested = true
    -- Supervisor cancel, ingress or bus failure: cancel the turn's in-flight
    -- calls and wake a waiting approval gate before exit recovery runs.
    if session_state.interrupted or exit_err then
        bus:cancel_turn()
        context.approval_wake:notify(wake.KIND.EXITING)
    end
    -- Waits for the command bus to stop, answering meanwhile the policy and
    -- turn boundary requests its last operation may still make. Returns the
    -- bus's error.
    local function wait_bus_done(): any
        if session_state.bus_done_received then return nil end
        local bus_err = nil
        local shutdown_cases = {
            bus_done:case_receive(), policy_requests:case_receive(), inbox:case_receive(),
        }
        while not session_state.bus_done_received do
            local pending = channel.select(shutdown_cases)
            if not pending.ok then break end
            if pending.channel == bus_done then
                session_state.bus_done_received = true
                bus_err = pending.value and pending.value.error
            elseif pending.channel == policy_requests then
                (pending.value :: any).reply:send({ error = "Session is closing" })
            elseif pending.channel == inbox then
                local msg = pending.value
                if msg:topic() == boundary_topic then
                    boundary_reply:send({ error = "Session is closing" })
                else
                    local payload = msg:payload():data() or {}
                    if payload.request_id then
                        session_upstream:command_error(payload.request_id, "SESSION_FINISHING", "Session is closing")
                    end
                end
            end
        end
        return bus_err
    end
    -- Exit recovery runs only after the bus has stopped: the active
    -- operation (a waiting approval gate, released calls, a result that waits
    -- for a policy reply) settles its own calls first.
    local _, settle_err = settle_exit(bus, exit_err, wait_bus_done)
    attention_control:invalidate()

    if settle_err then error(settle_err) end

    local _, lifecycle_err = message_handlers.deactivate_current_agent(context :: SessionContext, "session_finished", {
        state = "completed",
        reason = "session_finished"
    })
    if lifecycle_err then
        logger:warn("agent lifecycle deactivate failed", {
            session_id = args.session_id,
            error = tostring(lifecycle_err)
        })
    end

    return { status = "shutdown", session_id = args.session_id,
        interrupted = session_state.interrupted,
        intentional_exit = session_state.finishing }
end

return { run = run, route_input = route_input, flush_held = flush_held,
    settle_exit = settle_exit, turn_boundary = turn_boundary, run_in_background = run_in_background,
    _recovery_hooks = recovery_hooks,
    accept_surfaces = accept_surfaces,
    reserve_attention_control = reserve_attention_control,
    withdraw_attention_controls = withdraw_attention_controls,
    write_held_before_form = write_held_before_form,
    commit_held_before_form = commit_held_before_form,
    reference_artifact = reference_artifact, _commit_stop = commit_stop,
    _close_approvals_for_finish = close_approvals_for_finish,
    _cancel_approvals_finish = cancel_approvals_finish }

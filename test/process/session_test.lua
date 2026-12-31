local test = require("test")
local consts = require("consts")
local session = require("session")
local wake = require("wake")
local command_bus = require("command_bus")
local message_handlers = require("message_handlers")
local control_handlers = require("control_handlers")
local answer_admission = require("answer_admission")
local message_repo = require("message_repo")
local context_attachments = require("context_attachments")
local hash = require("hash")

local function fixture(): (any, any, {any}, {any}, {any}, {any})
    local saved = {} :: {any}
    local received = {} :: {any}
    local errors = {} :: {any}
    local successes = {} :: {any}
    local ctx: any = {
        session_id = "session-1", held = {}, status = consts.STATUS.IDLE, approval_wake = wake.new(),
        reader = {
            list_pending_inputs = function() return {}, nil end,
            list_pending_answers = function() return {}, nil end,
        },
        config = { input_policy = { while_running = "steer" } },
        writer = {
            add_message = function(_self, msg_type, content, metadata)
                local id = metadata.message_id or ("server-" .. tostring(#saved + 1))
                table.insert(saved, { type = msg_type, content = content, metadata = metadata,
                    message_id = id })
                return id
            end,
            admit_message = function(self, msg_type, content, metadata, updates)
                return self:add_message(msg_type, content, metadata)
            end,
            update_meta = function() return true end,
            stop_with_input_rollback = function(self, _, updates) return self:update_meta(updates) end,
            update_status = function() return true end
        },
        upstream = {
            message_received = function(_self, id, text)
                local stored = false
                for _, row in ipairs(saved) do
                    if row.message_id == id then stored = true end
                end
                table.insert(received, { id = id, text = text, stored = stored })
            end,
            send_message_update = function() end,

            command_error = function(_self, id, code, message)
                table.insert(errors, { id = id, code = code, message = message })
            end,
            update_session = function(_self, update)
                if update.request_id then table.insert(successes, update.request_id) end
            end
        }
    }
    ctx.flush_held = function(run_agent) return session.flush_held(ctx, run_agent) end
    return ctx, command_bus.new(ctx), saved, received, errors, successes
end

local function define_tests()
    describe("session input routing", function()
        it("persists and acknowledges steering while keeping one active turn", function()
            local ctx, bus, saved, received = fixture()
            ctx.status = consts.STATUS.RUNNING
            ctx.turn_state.active = true
            bus.state = "running"
            for index = 1, 2 do
                local ok, err = session.route_input(ctx, bus, consts.TOPICS.MESSAGE,
                    { data = { text = "steer-" .. index }, request_id = "request-" .. index }, {})
                test.is_nil(err)
                test.is_true(ok)
            end
            test.eq(#saved, 2)
            test.eq(#received, 2)
            test.is_true(received[1].stored)
            test.is_true(received[2].stored)
            test.eq(saved[1].metadata.input.state, "pending")
            test.eq(saved[2].metadata.input.state, "pending")
            test.eq(#ctx.held, 0)
            test.eq(#bus.ops, 0)
        end)

        it("admits idle input before scheduling its model step", function()
            local ctx, bus, saved, received = fixture()
            session.route_input(ctx, bus, consts.TOPICS.MESSAGE,
                { data = { text = "first" }, request_id = "request-1" }, {})
            test.eq(#saved, 1)
            test.eq(#received, 1)
            test.is_true(received[1].stored)
            test.is_nil(saved[1].metadata.input)
            test.eq(ctx.status, consts.STATUS.RUNNING)
            test.eq(#bus.ops, 1)
            test.eq(bus.ops[1].message_id, saved[1].message_id)
        end)

        it("accepts the second input as pending while the first step is still queued", function()
            local ctx, bus, saved, received = fixture()
            session.route_input(ctx, bus, consts.TOPICS.MESSAGE,
                { data = { text = "first" }, request_id = "request-1" }, {})
            session.route_input(ctx, bus, consts.TOPICS.MESSAGE,
                { data = { text = "second" }, request_id = "request-2" }, {})
            test.eq(#bus.ops, 1)
            test.eq(#ctx.held, 0)
            test.eq(#saved, 2)
            test.eq(#received, 2)
            test.eq(saved[2].metadata.input.state, "pending")
        end)

        it("stores blocked input for the next turn and acknowledges it once", function()
            local ctx, bus, saved, received, errors = fixture()
            ctx.config.input_policy.while_running = "block"
            ctx.status = consts.STATUS.RUNNING
            ctx.turn_state.active = true
            bus.state = "running"
            session.route_input(ctx, bus, consts.TOPICS.MESSAGE,
                { data = { text = "blocked" }, request_id = "blocked-request" }, {})
            test.eq(#errors, 0)
            test.eq(#saved, 1)
            test.eq(saved[1].metadata.input.state, "pending")
            test.is_true(saved[1].metadata.input.next_turn)
            test.eq(#received, 1)
            test.is_true(received[1].stored)
            test.eq(#bus.ops, 0, "the running turn goes on")
        end)

        describe("the connection that gets the live output", function()
            local function running(while_running: string): (any, any, {any})
                local ctx, bus, saved = fixture()
                ctx.config.input_policy.while_running = while_running
                session.route_input(ctx, bus, consts.TOPICS.MESSAGE,
                    { data = { text = "first" }, request_id = "first", conn_pid = "conn-a" }, {})
                bus.state = "running"
                return ctx, bus, saved
            end
            local function send(ctx: any, bus: any, id: string, conn_pid: string)
                session.route_input(ctx, bus, consts.TOPICS.MESSAGE,
                    { data = { text = id }, request_id = id, conn_pid = conn_pid }, {})
            end
            -- Runs `work` with `rows` as the stored rows that wait for the end of the turn.
            local function with_waiting(ctx: any, rows: {any}, work: any)
                local list, admit = message_repo.list_pending_answers, message_repo.admit_pending_answer
                local waiting = { table.unpack(rows) }
                message_repo.list_pending_answers = function() return { table.unpack(waiting) } end
                ctx.reader.list_pending_answers = message_repo.list_pending_answers
                ctx.reader.newest_non_input_id = function() return nil end
                message_repo.admit_pending_answer = function(_session_id, id)
                    local row = table.remove(waiting, 1)
                    test.eq(row.message_id, id)
                    if row.metadata.input then row.metadata.input = { state = "applied" } end
                    return row
                end
                local ok, err = pcall(work)
                message_repo.list_pending_answers, message_repo.admit_pending_answer = list, admit
                if not ok then error(err, 0) end
            end
            -- Makes the writer find the stored rows by request ID, so sending a text again is an exact retry.
            local function store(ctx: any, stored: {[string]: any})
                ctx.writer.get_message_by_request_id = function(_self, id)
                    local row = stored[id]
                    if row then
                        local canonical = assert(context_attachments.canonical_json({
                            text = id, file_uuids = {}, context_attachments = {} }))
                        row.request_hash = "sha256:" .. assert(hash.sha256(canonical))
                    end
                    return row
                end
            end
            -- The update a step applies for a stored steering message.
            local function applied(row: any, anchor: string): any
                return { message_id = row.message_id,
                    metadata = { input = { state = "applied", after_message_id = anchor } } }
            end

            it("sent the message that starts the turn", function()
                local ctx = running("steer")
                test.eq(ctx.upstream.conn_pid, "conn-a")
            end)

            it("changes when a step applies the steering message, not when the message is stored", function()
                local ctx, bus, saved = running("steer")
                send(ctx, bus, "second", "conn-b")
                test.eq(ctx.upstream.conn_pid, "conn-a")
                answer_admission.enter_turn(ctx, { applied(saved[2], saved[1].message_id) }, nil)
                test.eq(ctx.upstream.conn_pid, "conn-b")
            end)

            it("changes when a step applies the steering message before its sender has the receipt", function()
                local ctx, bus, saved = running("steer")
                local add_message = ctx.writer.add_message
                ctx.writer.add_message = function(self, ...)
                    local id = add_message(self, ...)
                    answer_admission.enter_turn(ctx, { applied(saved[2], saved[1].message_id) }, nil)
                    test.eq(ctx.upstream.conn_pid, "conn-b")
                    return id
                end
                send(ctx, bus, "second", "conn-b")
                test.eq(ctx.upstream.conn_pid, "conn-b")
            end)

            it("stays with the message that starts a turn when steering left from an earlier turn goes ahead of it", function()
                local ctx, bus, saved = running("steer")
                send(ctx, bus, "left", "conn-b")
                ctx.turn_state = { active = false }
                bus.state = "idle"
                send(ctx, bus, "next", "conn-c")
                answer_admission.enter_turn(ctx, { applied(saved[2], saved[1].message_id) }, saved[3].message_id)
                test.eq(ctx.upstream.conn_pid, "conn-c")
            end)

            it("follows the retry of a message only for the turn that message is in", function()
                local ctx, bus, saved = running("block")
                send(ctx, bus, "waiting", "conn-b")
                local stored = {}
                for index, id in ipairs({ "first", "waiting" }) do
                    stored[id] = { message_id = saved[index].message_id, metadata = saved[index].metadata }
                end
                store(ctx, stored)
                send(ctx, bus, "waiting", "conn-b2")
                test.eq(ctx.upstream.conn_pid, "conn-a", "a waiting message has no part in the turn")
                send(ctx, bus, "first", "conn-a2")
                test.eq(ctx.upstream.conn_pid, "conn-a2")
                with_waiting(ctx, { saved[2] }, function()
                    test.eq(session.flush_held(ctx, true, "turn_end"), saved[2].message_id)
                end)
                test.eq(ctx.upstream.conn_pid, "conn-b2")
            end)

            it("follows the retry of a waiting message that starts a turn after a restart", function()
                local ctx, bus = fixture()
                local row = { message_id = "stored-1", type = consts.MSG_TYPE.USER,
                    metadata = { input = { state = "pending", next_turn = true } } }
                with_waiting(ctx, { row }, function()
                    test.eq(message_handlers.admit_answer(ctx).message_id, "stored-1")
                end)
                bus.state = "running"
                store(ctx, { waiting = row })
                send(ctx, bus, "waiting", "conn-b")
                test.eq(ctx.upstream.conn_pid, "conn-b")
            end)

            for _, case in ipairs({ "at the end of the turn", "while the session is idle" }) do
                it("stays when an earlier message is sent again in the turn of a form answer admitted " .. case, function()
                    local ctx, bus, saved = running("block")
                    local answer = { message_id = "answer-1", type = consts.MSG_TYPE.USER,
                        metadata = { session_form = { form_id = "form-1", pending = true } } }
                    with_waiting(ctx, { answer }, function()
                        if case == "at the end of the turn" then
                            test.eq(session.flush_held(ctx, true, "turn_end"), "answer-1")
                        else
                            ctx.turn_state.active = false
                            test.eq(message_handlers.admit_answer(ctx).message_id, "answer-1")
                        end
                    end)
                    store(ctx, { first = { message_id = saved[1].message_id, metadata = saved[1].metadata } })
                    send(ctx, bus, "first", "conn-a2")
                    test.eq(ctx.upstream.conn_pid, "conn-a")
                end)
            end
        end)

        for _, state in ipairs({ "closed", "draining_finish" }) do
            it("refuses input when the command bus is " .. state, function()
                local ctx, bus, saved, received, errors = fixture()
                ctx.config.input_policy.while_running = "block"
                bus.state = state
                session.route_input(ctx, bus, consts.TOPICS.MESSAGE,
                    { data = { text = "too late" }, request_id = "late" }, {})
                test.eq(#saved, 0)
                test.eq(#received, 0)
                test.eq(#errors, 1)
                test.eq((errors :: any)[1].id, "late")
            end)
        end

        for _, status in ipairs({ consts.STATUS.FAILED, "finishing" }) do
            it("refuses input when the session is " .. status, function()
                local ctx, bus, saved, received, errors = fixture()
                ctx.config.input_policy.while_running = "block"
                ctx.status = status
                session.route_input(ctx, bus, consts.TOPICS.MESSAGE,
                    { data = { text = "too late" }, request_id = "late" }, {})
                test.eq(#saved, 0)
                test.eq(#received, 0)
                test.eq((errors :: any)[1].code, "INPUT_BLOCKED")
            end)
        end

        it("keeps an admitted message durable when an earlier control fails", function()
            local ctx, bus, saved, received = fixture()
            bus:mount_op_handler(consts.OP_TYPE.CONTROL_ARTIFACTS, function()
                return nil, "control failed"
            end)
            bus:queue_op({ type = consts.OP_TYPE.CONTROL_ARTIFACTS })
            session.route_input(ctx, bus, consts.TOPICS.MESSAGE,
                { data = { text = "accepted" }, request_id = "accepted-request" }, {})
            local ok, err = bus:run()
            test.is_nil(ok)
            test.eq(err, "control failed")
            test.eq(#saved, 1)
            test.eq(saved[1].message_id, received[1].id)
        end)

        it("keeps the session idle after atomic admission fails", function()
            local ctx, bus, saved, received, errors = fixture()
            ctx.writer.admit_message = function() return nil, "disk unavailable" end
            local ok, err = session.route_input(ctx, bus, consts.TOPICS.MESSAGE,
                { data = { text = "not accepted" }, request_id = "failed-request" }, {})
            test.is_true(ok)
            test.is_nil(err)
            test.eq(ctx.status, consts.STATUS.IDLE)
            test.eq(#saved, 0)
            test.eq(#received, 0)
            test.eq(#bus.ops, 0)
            test.eq((errors :: any)[1].id, "failed-request")
            test.eq((errors :: any)[1].code, consts.ERROR_CODES.STORAGE_ERROR)
        end)

        it("reports a reused request ID as a conflict rather than a storage error", function()
            local ctx, bus, saved, received, errors = fixture()
            ctx.writer.admit_message = function() return nil, "Request ID conflict" end
            local ok, err = session.route_input(ctx, bus, consts.TOPICS.MESSAGE,
                { data = { text = "changed retry" }, request_id = "reused-request" }, {})
            test.is_true(ok)
            test.is_nil(err)
            test.eq(#saved, 0)
            test.eq(#received, 0)
            test.eq(#errors, 1)
            test.eq((errors :: any)[1].id, "reused-request")
            test.eq((errors :: any)[1].code, consts.ERROR_CODES.REQUEST_CONFLICT)
        end)

        it("retains pending input after Stop and keeps later sends for the next turn", function()
            local ctx, bus, saved, received, errors = fixture()
            ctx.status = consts.STATUS.RUNNING
            ctx.turn_state.active = true
            bus.state = "running"
            session.route_input(ctx, bus, consts.TOPICS.MESSAGE,
                { data = { text = "accepted" }, request_id = "accepted" }, {})
            session.route_input(ctx, bus, consts.TOPICS.STOP, { request_id = "stop" }, {})
            session.route_input(ctx, bus, consts.TOPICS.MESSAGE,
                { data = { text = "after stop" }, request_id = "late" }, {})
            test.eq(#saved, 2)
            test.eq(saved[1].metadata.input.state, "pending")
            test.is_nil(saved[1].metadata.input.next_turn)
            test.eq(saved[2].metadata.input.state, "pending")
            test.is_true(saved[2].metadata.input.next_turn)
            test.eq(#received, 2)
            test.eq(bus.state, "draining_stop")
            test.eq(#errors, 0)
        end)

        it("does not stop the active turn when Stop persistence fails", function()
            local ctx, bus, _, _, errors, successes = fixture()
            ctx.status = consts.STATUS.RUNNING
            ctx.turn_state.active = true
            bus.state = "running"
            ctx.writer.update_meta = function() return nil, "stop disk failure" end
            session.route_input(ctx, bus, consts.TOPICS.STOP, { request_id = "stop" }, {})
            test.eq((bus :: any).state, "running")
            test.is_nil(ctx.stop_requested)
            test.eq(#successes, 0)
            test.eq((errors :: any)[1].id, "stop")
        end)

        it("reports a storage failure when Stop persistence returns no error detail", function()
            local ctx, bus, _, _, errors, successes = fixture()
            ctx.status = consts.STATUS.RUNNING
            ctx.turn_state.active = true
            bus.state = "running"
            ctx.writer.update_meta = function() return nil end

            local stopped, err = session._commit_stop(ctx, ctx.upstream, "stop")

            test.is_nil(stopped)
            test.eq(err, "Failed to persist Stop")
            test.eq(errors[1].id, "stop")
            test.eq(errors[1].message, err)
            test.eq((bus :: any).state, "running")
            test.is_nil(ctx.stop_requested)
            test.eq(#successes, 0)
        end)

        it("keeps a shared Stop identity valid when an earlier persistence attempt fails", function()
            local ctx, bus = fixture()
            ctx.status = consts.STATUS.RUNNING
            ctx.turn_state.active = true
            ctx.parent_pid = "supervisor"
            bus.state = "running"
            local signals = {} :: {any}
            mock("process.send", function(_, topic, payload)
                signals[#signals + 1] = { topic = topic, payload = payload }
                return true
            end)
            ctx.writer.update_meta = function() return nil, "disk failure" end
            session.route_input(ctx, bus, consts.TOPICS.STOP,
                { request_id = "first", stop_request_id = "shared", stop_supervised = true }, {})
            ctx.writer.update_meta = function() return true end
            session.route_input(ctx, bus, consts.TOPICS.STOP,
                { request_id = "second", stop_request_id = "shared", stop_supervised = true }, {})
            restore_mock("process.send")
            test.eq(#signals, 1)
            test.eq(signals[1].topic, consts.TOPICS.STOP_ESCALATION)
            test.eq(signals[1].payload.stop_request_id, "shared")
            test.eq(bus.state, "draining_stop")
        end)

        it("holds internal context input until the response boundary", function()
            local ctx, bus, saved, received = fixture()
            ctx.status = consts.STATUS.RUNNING
            ctx.turn_state.active = true
            bus.state = "running"
            session.route_input(ctx, bus, consts.TOPICS.MESSAGE,
                { data = { type = consts.MSG_TYPE.DEVELOPER, text = "internal context" } }, {})
            test.eq(#saved, 0)
            test.eq(#ctx.held, 1)
            local last_id, err = session.flush_held(ctx, true)
            test.is_nil(err)
            test.is_nil(last_id)
            test.eq(#saved, 1)
            test.eq(saved[1].type, consts.MSG_TYPE.DEVELOPER)
            test.eq(#received, 0)
        end)

        it("writes held input without an agent step on finish", function()
            local ctx, bus, saved = fixture()
            bus.state = "draining_finish"
            ctx.held = {{ message_id = "held-user", data = { text = "later" } }}
            local last_id, err = session.flush_held(ctx, false)
            test.is_nil(err)
            test.is_nil(last_id)
            test.eq(saved[1].message_id, "held-user")
            test.eq(#ctx.held, 0)
        end)

        it("keeps unwritten held input after a partial write failure", function()
            local ctx, _, saved = fixture()
            local errors = {} :: {any}
            ctx.upstream.message_error = function(_self, id, code, message)
                table.insert(errors, { id = id, code = code, message = message })
            end
            ctx.held = {
                { message_id = "held-1", data = { text = "one" } },
                { message_id = "held-2", data = { text = "two" } },
                { message_id = "held-3", data = { text = "three" } }
            }
            local original_add = ctx.writer.add_message
            ctx.writer.add_message = function(self, kind, content, metadata)
                if metadata.message_id == "held-2" then return nil, "disk unavailable" end
                return original_add(self, kind, content, metadata)
            end

            local _, err = session.flush_held(ctx, false)

            test.eq(err, "disk unavailable")
            test.eq(#saved, 1)
            test.eq(saved[1].message_id, "held-1")
            test.eq(#ctx.held, 2)
            test.eq((errors :: any)[1].id, "held-2")
            test.eq(errors[2].id, "held-3")
            ctx.writer.add_message = original_add
            local _, retry_err = session.flush_held(ctx, false)
            test.is_nil(retry_err)
            test.eq(#saved, 3)
            test.eq(saved[2].message_id, "held-2")
            test.eq(saved[3].message_id, "held-3")
        end)

        it("routes stop through the bus and stores artifact references without queueing them", function()
            local ctx, bus, saved = fixture()
            bus.state = "running"
            session.route_input(ctx, bus, consts.TOPICS.COMMAND,
                { command = consts.COMMANDS.STOP }, {})
            test.eq(bus.state, "draining_stop")
            bus.state = "idle"
            session.route_input(ctx, bus, consts.TOPICS.COMMAND,
                { command = consts.COMMANDS.ARTIFACT, artifact_id = "artifact-1" }, {})
            test.eq(#bus.ops, 0)
            test.eq(#saved, 1)
            test.eq(saved[1].type, consts.MSG_TYPE.ARTIFACT)
            test.eq(saved[1].metadata.artifact_id, "artifact-1")
        end)

        it("refuses user packaged artifacts in protected sessions and stores them otherwise", function()
            local content = '{"name":"@app/report","version":"1.0.0","specification":"wippy-component-1.0",'
                .. '"wippy":{"type":"page","path":"index.html"}}'
            local command = { command = consts.COMMANDS.ARTIFACT, request_id = "artifact-request", artifacts = {
                { title = "Report", content = content, content_type = consts.CONTENT_TYPES.JSON,
                    instructions = false },
            } }
            for _, protected in ipairs({ true, false }) do
                local ctx, bus, saved, _, errors = fixture()
                local artifacts = {} :: {any}
                local updates = {} :: {any}
                if protected then
                    ctx.config.tool_approval = { active = true, require = "all", approve_all = "off",
                        timeout_seconds = 900, max_requests_per_turn = 10, revision = 1 }
                end
                ctx.writer.create_artifact = function(_self, id, kind, title, body, meta)
                    table.insert(artifacts, { artifact_id = id, kind = kind, title = title,
                        content = body, meta = meta })
                    return id
                end
                ctx.upstream.update_session = function(_self, update)
                    table.insert(updates, update)
                end
                ctx.queue_empty_callback = function()
                    command_bus.stop(bus)
                    return true
                end
                bus:mount_op_handler(consts.OP_TYPE.CONTROL_ARTIFACTS, control_handlers.control_artifacts)

                local routed, route_err = session.route_input(ctx, bus, consts.TOPICS.COMMAND, command, {})

                test.is_nil(route_err)
                test.is_true(routed)
                test.eq(#bus.ops, 1)
                test.eq(bus.ops[1].type, consts.OP_TYPE.CONTROL_ARTIFACTS)
                test.is_true(bus.ops[1].user_command)
                local ok, err = bus:run()

                test.is_nil(err)
                test.is_true(ok)
                if protected then
                    test.eq(#errors, 1)
                    test.eq(errors[1].id, "artifact-request")
                    test.eq(errors[1].code, "isolation_required")
                    test.eq(#artifacts, 0)
                    test.eq(#saved, 0)
                    test.eq(#updates, 0)
                else
                    test.eq(#errors, 0)
                    test.eq(#artifacts, 1)
                    test.eq(artifacts[1].kind, consts.ARTIFACT_TYPES.INLINE)
                    test.eq(artifacts[1].title, "Report")
                    test.eq(artifacts[1].content, content)
                    test.eq(artifacts[1].meta.content_type, consts.CONTENT_TYPES.JSON)
                    test.eq(saved[1].type, consts.MSG_TYPE.ARTIFACT)
                    test.eq(saved[1].metadata.artifact_id, artifacts[1].artifact_id)
                    test.eq(#updates, 1)
                    test.eq(updates[1].artifact_added, artifacts[1].artifact_id)
                end
            end
        end)

        it("stores artifact references while a stopped turn drains", function()
            local ctx, bus, saved = fixture()
            bus.state = "running"
            session.route_input(ctx, bus, consts.TOPICS.COMMAND,
                { command = consts.COMMANDS.STOP }, {})
            test.eq(bus.state, "draining_stop")
            session.route_input(ctx, bus, consts.TOPICS.COMMAND,
                { command = consts.COMMANDS.ARTIFACT, artifact_id = "artifact-1" }, {})
            test.eq(#bus.ops + #bus.settle_ops, 0)
            test.eq(#saved, 1)
            test.eq(saved[1].type, consts.MSG_TYPE.ARTIFACT)
        end)

        it("keeps every other command for the end of the running turn", function()
            local ctx, bus, saved = fixture()
            bus.state = "running"
            local commands = {
                { command = consts.COMMANDS.AGENT, name = "agent:next" },
                { command = consts.COMMANDS.MODEL, name = "model:next" },
                { command = consts.COMMANDS.CONTEXT, action = "set", key = "note", data = "value" },
                { command = consts.COMMANDS.ARTIFACT, artifacts = {{ title = "Report", content = "body" }} },
            }
            for index, command in ipairs(commands) do
                command.request_id = "deferred-" .. index
                session.route_input(ctx, bus, consts.TOPICS.COMMAND, command, {})
            end
            session.route_input(ctx, bus, consts.TOPICS.COMMAND,
                { command = consts.COMMANDS.ARTIFACT, artifact_id = "artifact-1" }, {})

            test.eq(#bus.ops, 0)
            test.eq(#bus.settle_ops, 4)
            for index, op_type in ipairs({ consts.OP_TYPE.AGENT_CHANGE, consts.OP_TYPE.MODEL_CHANGE,
                consts.OP_TYPE.HANDLE_CONTEXT, consts.OP_TYPE.CONTROL_ARTIFACTS }) do
                test.eq(bus.settle_ops[index].type, op_type)
            end
            test.eq(#saved, 1)
            test.eq(saved[1].type, consts.MSG_TYPE.ARTIFACT)
        end)

        it("stores artifact references during the tool round and applies agent commands after STOP settles it", function()
            local ctx, bus, _, _, _, successes = fixture()
            local order = {}
            local add_message = ctx.writer.add_message
            ctx.writer.add_message = function(self, msg_type, content, metadata)
                if msg_type == consts.MSG_TYPE.ARTIFACT then table.insert(order, "artifact-reference") end
                return add_message(self, msg_type, content, metadata)
            end
            ctx.on_turn_end = function() table.insert(order, "settled") end
            ctx.queue_empty_callback = function()
                command_bus.stop(bus)
                return true
            end
            bus:mount_op_handler(consts.OP_TYPE.AGENT_STEP, function()
                return { next_ops = {{ type = consts.OP_TYPE.PROCESS_TOOLS }} }
            end)
            bus:mount_op_handler(consts.OP_TYPE.PROCESS_TOOLS, function()
                session.route_input(ctx, bus, consts.TOPICS.COMMAND,
                    { command = consts.COMMANDS.AGENT, name = "agent:next", request_id = "agent-request" }, {})
                session.route_input(ctx, bus, consts.TOPICS.COMMAND,
                    { command = consts.COMMANDS.ARTIFACT, artifact_id = "artifact-1",
                        request_id = "artifact-request" }, {})
                command_bus.request_stop(bus, "stop-request")
                return { next_ops = {{ type = consts.OP_TYPE.AGENT_CONTINUE }} }
            end)
            bus:mount_op_handler(consts.OP_TYPE.AGENT_CONTINUE, function()
                table.insert(order, "continued")
                return { completed = true }
            end)
            bus:mount_op_handler(consts.OP_TYPE.AGENT_CHANGE, function(_ctx, op)
                table.insert(order, "agent-change")
                ctx.upstream:update_session({ request_id = op.request_id })
                return { completed = true }
            end)
            bus:queue_op({ type = consts.OP_TYPE.AGENT_STEP, from_user = true, message_id = "user-1" })

            local ok, err = bus:run()

            test.is_nil(err)
            test.is_true(ok)
            test.eq(table.concat(order, ","), "artifact-reference,settled,agent-change")
            test.eq(successes[1], "artifact-request")
            test.eq(successes[2], "agent-request")
        end)

        it("keeps the session available after an invalid command and answers the next message", function()
            local ctx, bus, _, _, errors = fixture()
            local answered = nil :: string?
            ctx.upstream.send_message_update = function(_self, message_id, update_type, payload)
                if update_type == consts.UPSTREAM_TYPES.CONTENT then
                    answered = message_id
                    test.eq(payload.content, "answer")
                end
            end
            bus:mount_op_handler(consts.OP_TYPE.HANDLE_CONTEXT, control_handlers.handle_context_command)
            bus:mount_op_handler(consts.OP_TYPE.HANDLE_MESSAGE, message_handlers.handle_message)
            bus:mount_op_handler(consts.OP_TYPE.AGENT_STEP, function(_ctx, op)
                test.eq((bus :: any).state, "running")
                ctx.upstream:send_message_update(op.message_id, consts.UPSTREAM_TYPES.CONTENT,
                    { content = "answer" })
                command_bus.stop(bus)
                return { completed = true }
            end)

            session.route_input(ctx, bus, consts.TOPICS.COMMAND, {
                command = consts.COMMANDS.CONTEXT, action = "invalid", request_id = "bad-context"
            }, {})
            session.route_input(ctx, bus, consts.TOPICS.MESSAGE, {
                data = { text = "next" }, request_id = "next-message"
            }, {})

            local ok, err = bus:run()

            test.is_nil(err)
            test.is_true(ok)
            test.eq(#errors, 1)
            test.eq((errors :: any)[1].id, "bad-context")
            test.eq((errors :: any)[1].code, "HANDLER_ERROR")
            test.not_nil(answered)
        end)

        it("replies with the finishing code when lifecycle rejects a command", function()
            local ctx, bus, _, _, errors = fixture()
            command_bus.stop(bus)

            local ok, err = session.route_input(ctx, bus, consts.TOPICS.COMMAND,
                { command = consts.COMMANDS.AGENT, name = "agent:next", request_id = "closed-request" }, {})

            test.is_nil(err)
            test.is_true(ok)
            test.eq(#errors, 1)
            test.eq((errors :: any)[1].id, "closed-request")
            test.eq((errors :: any)[1].code, "SESSION_FINISHING")
            test.contains((errors :: any)[1].message, "closed")
        end)

        it("rejects artifact references with the finishing code once the bus is closed", function()
            local ctx, bus, saved, _, errors = fixture()
            command_bus.stop(bus)

            local ok, err = session.route_input(ctx, bus, consts.TOPICS.COMMAND,
                { command = consts.COMMANDS.ARTIFACT, artifact_id = "artifact-1", request_id = "closed-artifact" }, {})

            test.is_nil(err)
            test.is_true(ok)
            test.eq(#saved, 0)
            test.eq(#errors, 1)
            test.eq((errors :: any)[1].id, "closed-artifact")
            test.eq((errors :: any)[1].code, "SESSION_FINISHING")
        end)

        it("reports artifact storage failure and keeps the command bus available", function()
            local ctx, bus, _, _, errors = fixture()
            ctx.writer.add_message = function() return nil, "disk unavailable" end
            local progressed = false
            bus:mount_op_handler("after_artifact_failure", function()
                progressed = true
                command_bus.stop(bus)
                return { completed = true }
            end)
            local routed, route_err = session.route_input(ctx, bus, consts.TOPICS.COMMAND,
                { command = consts.COMMANDS.ARTIFACT, artifact_id = "artifact-1", request_id = "artifact-request" }, {})
            test.is_true(routed)
            test.is_nil(route_err)
            bus:queue_op({ type = "after_artifact_failure" })

            local ok, err = bus:run()

            test.is_nil(err)
            test.is_true(ok)
            test.is_true(progressed)
            test.eq(#errors, 1)
            test.eq((errors :: any)[1].id, "artifact-request")
            test.eq((errors :: any)[1].code, consts.ERROR_CODES.STORAGE_ERROR)
            test.eq((errors :: any)[1].message, "Failed to reference artifact")
        end)

        it("keeps the bus running after a provider failure and admits the next message", function()
            local ctx, bus, saved, received, errors = fixture()
            local steps = 0
            local message_errors = {} :: {any}
            local boundaries = {} :: {any}
            local agent: any = { id = "agent:test", model = "model:test", agent_options = {} }
            agent.step = function()
                steps = steps + 1
                if steps == 1 then return nil, "provider unavailable" end
                return { result = "answer", tool_calls = {} }
            end
            ctx.user_id = "user-1"
            ctx.config.agent_id = agent.id
            ctx.config.model = agent.model
            ctx.lifecycle_state = {}
            ctx.agent_ctx = {
                load_agent = function() return agent end,
                get_current_agent = function() return agent end,
            }
            ctx.prepare_attention_prompt = function() return { get_messages = function() return {} end } end
            ctx.reader = {
                list_pending_inputs = function() return {} end,
                list_pending_answers = function() return {} end,
                get_full_context = function() return {} end,
                get_context = function() return nil end,
                state = function() return { meta = {} } end,
            }
            ctx.writer.add_response = function(self, content, metadata)
                return self:add_message(consts.MSG_TYPE.ASSISTANT, content, metadata), {}, nil
            end
            ctx.upstream.message_error = function(_self, id, code, message)
                table.insert(message_errors, { id = id, code = code, message = message })
            end
            ctx.upstream.response_beginning = function() end
            ctx.upstream.invalidate_message = function() end
            ctx.upstream.session_error = function() end
            bus:mount_op_handler(consts.OP_TYPE.AGENT_STEP, message_handlers.agent_step)
            ctx.queue_empty_callback = function()
                local finished, finish_err = message_handlers.finish_turn(ctx)
                if not finished then return nil, finish_err end
                table.insert(boundaries, { bus_state = bus and bus.state, status = ctx.status,
                    can_send = ctx.interaction and ctx.interaction.can_send })
                if #boundaries == 1 then
                    local routed, route_err = session.route_input(ctx, bus, consts.TOPICS.MESSAGE,
                        { data = { text = "second" }, request_id = "request-2" }, {})
                    if not routed then return nil, route_err end
                else
                    command_bus.stop(bus)
                end
                return true
            end

            session.route_input(ctx, bus, consts.TOPICS.MESSAGE,
                { data = { text = "first" }, request_id = "request-1" }, {})
            local ok, err = bus:run()

            test.is_nil(err)
            test.is_true(ok)
            test.eq(steps, 2)
            test.eq(#message_errors, 1)
            test.eq(message_errors[1].code, consts.ERROR_CODES.AGENT_ERROR)
            test.eq(message_errors[1].message, "provider unavailable")
            test.eq(#errors, 0)
            test.eq(boundaries[1].bus_state, "idle")
            test.eq(boundaries[1].status, consts.STATUS.IDLE)
            test.is_true(boundaries[1].can_send)
            test.eq(#received, 2)
            local second = nil :: any
            for _, row in ipairs(saved) do
                if row.content == "second" then second = row end
            end
            test.not_nil(second)
            test.eq(second.message_id, received[2].id)
            test.is_nil(second.metadata.input, "the next message starts a new turn instead of steering")
        end)

        it("answers each rejected or failed send exactly once", function()
            local ctx, bus, saved, received, errors = fixture()
            session.route_input(ctx, bus, consts.TOPICS.MESSAGE, { request_id = "invalid-context",
                data = { text = "with context", context_attachments = "not-a-list" } }, {})
            test.eq(#errors, 1)
            test.eq(errors[1].id, "invalid-context")
            test.eq(errors[1].code, consts.ERROR_CODES.INVALID_CONTEXT_ATTACHMENTS)

            local deep = {} :: any
            local cursor = deep
            for _ = 1, 40 do
                cursor.next = {}
                cursor = cursor.next
            end
            local rejected, rejected_err = message_handlers.handle_message(ctx,
                { request_id = "invalid-json", data = { text = deep } })
            test.is_nil(rejected_err, "a reported rejection must not also fail the operation")
            test.is_true(rejected.rejected)
            test.eq(#errors, 2)
            test.eq(errors[2].code, consts.ERROR_CODES.INVALID_JSON)

            ctx.writer.admit_message = function() return nil, "disk unavailable" end
            session.route_input(ctx, bus, consts.TOPICS.MESSAGE,
                { request_id = "storage-failure", data = { text = "not stored" } }, {})
            test.eq(#errors, 3)
            test.eq(errors[3].id, "storage-failure")
            test.eq(errors[3].code, consts.ERROR_CODES.STORAGE_ERROR)
            test.eq(#saved, 0)
            test.eq(#received, 0)
            test.eq(#bus.ops, 0)
        end)

        it("uses a server message id before starting user work", function()
            local ctx, _, saved = fixture()
            local result, err = message_handlers.handle_message(ctx, {
                message_id = "announced-id", data = { text = "hello" }, request_id = "request-1"
            })
            test.is_nil(err)
            test.eq(saved[1].message_id, "server-1")
            test.eq((result :: any).next_ops[1].message_id, saved[1].message_id)
        end)
    end)
end

return { run_tests = test.run_cases(define_tests) }

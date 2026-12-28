local test = require("test")
local consts = require("consts")
local message_handlers = require("message_handlers")
local default_lifecycle_error_report = message_handlers._report_lifecycle_errors
local session_handlers = require("session_handlers")
local session = require("session")
local command_bus = require("command_bus")
local tool_caller = require("tool_caller")
local control_handlers = require("control_handlers")
local output = require("output")
local uuid = require("uuid")
local json = require("json")
local time = require("time")
local google_mapper = require("google_mapper")
local claude_mapper = require("claude_mapper")
local bedrock_mapper = require("bedrock_mapper")
local checkpoint = require("checkpoint")
local llm = require("llm")
local reader = require("reader")
local approval_repo = require("approval_repo")
local attention_availability = require("attention_availability")
local notice_writer = require("writer")
local notice_fixtures = require("gate_fixtures")
local message_repo = require("message_repo")
local wait_for_boot = require("wait_for_boot")
local activation = require("activation")
local tool_meta = require("tool_meta")
local details_stream = require("details_stream")
local details_policy = require("details_policy")
local details_masks = require("details_masks")
local details_projection = require("details_projection")
local service = require("service")

local THRESHOLD = 100000
local PROMPT_TOKENS_OVER_THRESHOLD = 150000

type PublicToolEvent = {
    topic_id: string,
    type: string,
    payload: {
        message_id: string?,
        call_id: string?,
        function_name: string?,
        error: string?,
        outcome: string?,
        status: string?,
    },
}

local function fake_agent(prompt_tokens: number?): any
    return {
        id = "agent:documents",
        model = "model:test",
        tool_wrappers = {},
        agent_options = {},
        bindings = nil,
        step = function(_self, _builder, _runtime_options)
            local tokens = nil
            if prompt_tokens ~= nil then
                tokens = {
                    prompt_tokens = prompt_tokens,
                    completion_tokens = 84,
                    total_tokens = prompt_tokens + 84,
                    context_tokens = prompt_tokens
                }
            end
            return {
                result = "",
                tokens = tokens,
                tool_calls = {
                    {
                        id = "call-1",
                        name = "pack_document",
                        arguments = "{}",
                        registry_id = "app:pack_document"
                    }
                }
            }
        end
    }
end

local function mock_ctx(agent: any, config_overrides: any?): (any, any)
    local captured = {
        stored = {} :: { any },
        assistant_ids = {} :: { string },
        session_errors = {} :: { any },
        response_batches = {} :: { any },
        message_errors = {} :: { any },
        message_updates = {} :: { any },
    }

    local empty_query = {
        from_checkpoint = function(self) return self end,
        after = function(self, _message_id) return self end,
        all = function(_self) return {}, nil end,
        count = function(_self) return 0, nil end,
    }

    local config = {
        agent_id = agent.id,
        model = agent.model,
        token_checkpoint_threshold = THRESHOLD,
        checkpoint_function_id = "wippy.session.funcs:checkpoint",
        title_function_id = nil,
    }
    for key, value in pairs(config_overrides or {}) do
        config[key] = value
    end

    local ctx = {
        session_id = "sess-1",
        user_id = "user-1",
        lifecycle_state = {},
        config = config,
        reader = {
            messages = function(_self) return empty_query end,
            list_pending_inputs = function(_self) return {}, nil end,
            list_pending_answers = function(_self) return {}, nil end,
            get_message = function(_self) return nil, "Message not found in session" end,
            contexts = function(_self) return empty_query end,
            state = function(_self) return { title = "t", meta = {}, config = {} } end,
            get_full_context = function(_self) return {}, nil end,
            get_context = function(_self, _key) return nil end,
            reset = function(_self) return true end,
            get_turn_note = function(_self, source_id)
                for _, row in ipairs(captured.stored) do
                    if row.type == consts.MSG_TYPE.SYSTEM and row.metadata.source_id == source_id
                        and row.metadata.system_action == consts.SYSTEM_ACTIONS.TURN_CONTEXT then
                        return row, nil
                    end
                end
                return nil, nil
            end,
        },
        writer = {
            add_message = function(_self, msg_type, content, metadata)
                local id = "stored-" .. tostring(msg_type) .. "-" .. tostring(#captured.stored + 1)
                table.insert(captured.stored, { id = id, type = msg_type, content = content, metadata = metadata or {} })
                if msg_type == consts.MSG_TYPE.ASSISTANT then
                    table.insert(captured.assistant_ids, id)
                end
                return id, nil
            end,
            add_notes = function(self, notes)
                for _, note in ipairs(notes) do self:add_message(note.type, note.content, note.metadata) end
                return true, nil
            end,
            add_response = function(self, content, metadata, calls, notes, trailing)
                table.insert(captured.response_batches, {content = content, calls = calls, notes = notes, trailing = trailing})
                for _, note in ipairs(notes or {}) do
                    self:add_message(note.type, note.content, note.metadata)
                end
                local assistant_id = self:add_message(consts.MSG_TYPE.ASSISTANT, content, metadata)
                local ids = {}
                for _, call in ipairs(calls) do
                    ids[call.id] = self:add_message(consts.MSG_TYPE.FUNCTION, call.arguments, {
                        call_id = call.id,
                        function_name = call.name,
                        status = consts.FUNC_STATUS.PENDING
                    })
                end
                for _, row in ipairs(trailing or {}) do
                    self:add_message(row.type, row.content, row.metadata)
                end
                return assistant_id, ids, nil
            end,
            update_meta = function(_self, _updates) return true end,
            update_message_meta = function(_self, id, meta)
                for _, row in ipairs(captured.stored) do
                    if row.id == id then
                        for key, value in pairs(meta) do row.metadata[key] = value end
                        return true
                    end
                end
                return nil, "message not found"
            end,
        },
        upstream = {
            response_beginning = function() end,
            flush_response = function() return true end,
            discard_response = function() end,
            send_message_update = function(_self, id, event_type, payload)
                table.insert(captured.message_updates, { id = id, type = event_type, payload = payload })
            end,
            invalidate_message = function() end,
            message_error = function(_self, id, code, message, details)
                table.insert(captured.message_errors, { id = id, code = code, message = message, details = details })
            end,
            update_session = function() return true end,
            session_error = function(_self, code, message)
                table.insert(captured.session_errors, { code = code, message = message })
            end,
        },
        agent_ctx = {
            load_agent = function(_self, _agent_id, _opts) return agent, nil end,
            get_current_agent = function(_self) return agent end,
            get_current_traits = function(self) return self.active_traits end,
        },
    }

    return ctx, captured
end

local function find_op(ops: any, op_type: string): (any, number?)
    for index, op in ipairs(ops or {}) do
        if op.type == op_type then
            return op, index
        end
    end
    return nil, nil
end

local function stored_of_type(captured: any, msg_type: string): { any }
    local out = {}
    for _, row in ipairs(captured.stored) do
        if row.type == msg_type then
            table.insert(out, row)
        end
    end
    return out
end

local function user_step(ctx: any): (any, string?)
    return message_handlers.agent_step(ctx, { message_id = "msg-user", request_id = "req-1", from_user = true })
end

local function continue_step(ctx: any): (any, string?)
    return message_handlers.agent_continue(ctx, { message_id = "msg-user", request_id = "req-1" })
end

-- A tool round as the tool_caller reports it: results keyed by call id.
local function round(report: any, args: any?): any
    return {
        ["call-1"] = {
            result = report,
            tool_call = { name = "pack_document", args = args or { title = "Caywood", acknowledge_placeholders = 24 } }
        }
    }
end

local function define_tests()

    describe("P2 thinking persistence", function()
        local saved
        before_all(function() wait_for_boot.run() end)
        before_each(function()
            saved = { now = details_stream._now, show = consts.session_show_thinking,
                mode = consts.session_thinking_stream, thinking = details_policy._thinking,
                agent = details_policy._agent, viewer = consts.details_viewer_check, upstream = service._upstream,
                caller = tool_caller.new, current = details_policy.current }
            consts.session_show_thinking = function() return "full" end
            consts.session_thinking_stream = function() return "after_step" end
            consts.details_viewer_check = function() return false end
            details_policy._thinking = function() return "full" end
            details_policy._agent = function() return {} end
        end)
        after_each(function()
            details_stream._now, consts.session_show_thinking, consts.session_thinking_stream = saved.now, saved.show, saved.mode
            details_policy._thinking, details_policy._agent = saved.thinking, saved.agent
            consts.details_viewer_check, service._upstream = saved.viewer, saved.upstream
            tool_caller.new = saved.caller
            details_policy.current = saved.current
            notice_fixtures.cleanup()
        end)

        it("P2 after_step_50_answer_chunks_after_finish_skip_session_reads", function()
            local agent = fake_agent(nil)
            local ctx = mock_ctx(agent, { details_revision = 4 })
            local reads = 0
            ctx.writer._session_repo = { get = function() reads = reads + 1; return { config = ctx.config } end }
            ctx.stream_target = { reply_to = process.pid(), topic = "p2.after_step." .. uuid.v7() }
            agent.step = function(_, _, options)
                for index = 1, 50 do
                    assert(process.send(options.stream_target.reply_to, options.stream_target.topic,
                        { type = "thinking", content = tostring(index) }))
                end
                assert(process.send(options.stream_target.reply_to, options.stream_target.topic, { type = "tool_call" }))
                for index = 1, 50 do
                    assert(process.send(options.stream_target.reply_to, options.stream_target.topic,
                        { type = "chunk", content = tostring(index) }))
                end
                assert(process.send(options.stream_target.reply_to, options.stream_target.topic, { type = "done" }))
                return { result = "answer", tool_calls = {} }
            end
            local result, err = user_step(ctx)
            test.is_nil(err); test.not_nil(result)
            test.eq(reads, 2, "one read for the step and one at the finish; none for thinking chunks, later answer chunks or done")
        end)

        it("P2 live_full_one_session_read_per_step_and_finish", function()
            consts.session_thinking_stream = function() return "live" end
            local ctx = mock_ctx(fake_agent(nil), { details_revision = 4 })
            local reads, chunks = 0, {}
            ctx.writer._session_repo = { get = function(session_id, user_id)
                reads = reads + 1
                test.eq(session_id, ctx.session_id); test.eq(user_id, ctx.user_id)
                return { config = { details_revision = 5, call_details = { thinking = "full" } } }
            end }
            local state = details_stream.step({ session_id = ctx.session_id, response_id = "step",
                limits = function() return message_handlers.thinking_limits(ctx) end,
                emit = function(chunk) chunks[#chunks + 1] = chunk end })
            for index = 1, 50 do
                state:consume({ type = "thinking", content = tostring(index) })
                test.eq(reads, 1)
            end
            state:consume({ type = "tool_call" })
            test.eq(reads, 2)
            for index = 1, 50 do
                state:consume({ type = "chunk", content = tostring(index) })
                test.eq(reads, 2, "answer chunks after the finish need no session read")
            end
            test.eq(state:close().thinking_kind, "text"); test.eq(reads, 2)
            test.eq(#chunks, 52); test.eq(chunks[1].state, "started"); test.eq(chunks[52].state, "finished")
            for _, chunk in ipairs(chunks) do test.eq(chunk.details_revision, 5) end
        end)

        it("P2 failed_limits_read_sends_only_markers", function()
            consts.session_thinking_stream = function() return "live" end
            local ctx = mock_ctx(fake_agent(nil), { details_revision = 4 })
            local reads, chunks = 0, {}
            ctx.writer._session_repo = { get = function() reads = reads + 1; return nil, "read failed" end }
            local state = details_stream.step({ session_id = ctx.session_id, response_id = "step",
                limits = function() return message_handlers.thinking_limits(ctx) end,
                emit = function(chunk) chunks[#chunks + 1] = chunk end })
            state:consume({ type = "thinking", content = "SECRET" })
            test.eq(reads, 1)
            state:close()
            test.eq(#chunks, 2); test.eq(chunks[1].state, "started"); test.eq(chunks[2].state, "finished")
            for _, chunk in ipairs(chunks) do test.is_nil(chunk.content); test.eq(chunk.details_revision, 4) end
        end)

        it("P2 summary_limits_refresh_revision", function()
            consts.session_thinking_stream = function() return "live" end
            local ctx = mock_ctx(fake_agent(nil), { details_revision = 4 })
            local reads = 0
            ctx.writer._session_repo = { get = function()
                reads = reads + 1
                return { config = { details_revision = 5 } }
            end }
            consts.session_show_thinking = function() return "summary" end
            local limits = message_handlers.thinking_limits(ctx)
            test.eq(limits.app, "summary"); test.eq(limits.revision, 5); test.eq(reads, 1)
            consts.session_show_thinking = function() return "none" end
            limits = message_handlers.thinking_limits(ctx)
            test.eq(limits.app, "none"); test.eq(reads, 1, "disabled thinking sends no markers and needs no read")
        end)

        it("P2 app_none_skips_current_policy", function()
            consts.session_show_thinking = function() return "none" end
            local ctx = mock_ctx(fake_agent(nil), { details_revision = 4 })
            local policy_reads, session_reads = 0, 0
            details_policy.current = function()
                policy_reads = policy_reads + 1
                return { thinking = "full" }
            end
            ctx.writer._session_repo = { get = function()
                session_reads = session_reads + 1
                return { config = { details_revision = 5 } }
            end }
            for _, viewer in ipairs({ false, true }) do
                consts.session_thinking_stream = function() return "live" end
                consts.details_viewer_check = function() return viewer end
                local limits = message_handlers.thinking_limits(ctx)
                test.eq(limits.app, "none"); test.eq(limits.level, "none")
                test.eq(limits.mode, viewer and "after_step" or "live")
                test.eq(limits.revision, 4); test.eq(limits.config, ctx.config)
            end
            test.eq(policy_reads, 0); test.eq(session_reads, 0)
        end)

        for _, level in ipairs({ "none", "full" }) do
            it("P2 private_step_classification_snapshot_" .. level, function()
                local agent = fake_agent(nil)
                local write_level = level == "full" and "none" or "full"
                -- The process config predates the classification snapshot.
                local ctx, captured = mock_ctx(agent, { details_revision = 4, call_details = { thinking = write_level } })
                local config = { agent_id = agent.id, details_revision = 5, call_details = { thinking = level } }
                local reads, discarded = 0, 0
                ctx.writer._session_repo = { get = function()
                    reads = reads + 1
                    return { config = config }
                end }
                ctx.upstream.discard_response = function() discarded = discarded + 1 end
                tool_caller.new = function()
                    return { set_tool_wrappers = function() end, set_wrapper_context = function() end,
                        validate = function() return { ["call-1"] = { valid = true,
                            registry_id = "app:pack_document", meta = { private = true } } } end }
                end
                agent.step = function()
                    local result = fake_agent(nil):step()
                    result.metadata = { thinking = "captured thinking", thinking_kind = "text" }
                    return result
                end
                local add_response = ctx.writer.add_response
                ctx.writer.add_response = function(self, content, metadata, calls, notes, trailing, options)
                    test.is_nil(metadata.details, "the classification snapshot is not a storage stamp")
                    test.eq(metadata.private_step, level == "none" and true or nil)
                    -- Match the writer's fresh permission stamp at write time.
                    config = { agent_id = agent.id, details_revision = 6, call_details = { thinking = write_level } }
                    local stored = assert(self._session_repo.get(ctx.session_id, ctx.user_id))
                    metadata.details = details_policy.thinking_stamp(stored.config, metadata.agent_id)
                    return add_response(self, content, metadata, calls, notes, trailing, options)
                end
                local result, err = user_step(ctx)
                test.is_nil(err); test.not_nil(result)
                test.eq(reads, 2, "one classification read and one writer read; no streamed interval")
                local rows = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)
                test.eq(#rows, 1)
                test.eq(rows[1].metadata.private_step, level == "none" and true or nil)
                test.eq(discarded, level == "none" and 1 or 0)
                test.eq(captured.response_batches[1].calls[1].type, consts.MSG_TYPE.PRIVATE_FUNCTION)
                test.eq(rows[1].metadata.details.thinking, write_level)
            end)
        end

        for _, mode in ipairs({ "after_step", "live", "viewer_check" }) do
            it("P2 failed_read_keeps_step_revision_" .. mode, function()
                consts.session_thinking_stream = function() return mode == "after_step" and mode or "live" end
                consts.details_viewer_check = function() return mode == "viewer_check" end
                local ctx = mock_ctx(fake_agent(nil), { details_revision = 4 })
                local fail, chunks = false, {}
                ctx.writer._session_repo = { get = function()
                    if fail then return nil, "read failed" end
                    return { config = { details_revision = 5, call_details = { thinking = "full" } } }
                end }
                local state = details_stream.step({ session_id = ctx.session_id, response_id = "step", revision = 5,
                    limits = function() return message_handlers.thinking_limits(ctx) end,
                    emit = function(chunk) chunks[#chunks + 1] = chunk end })
                state:consume({ type = "thinking", content = "before failure" })
                fail = true
                state:consume({ type = "thinking", content = "after failure" })
                state:close()
                test.eq(chunks[1].state, "started"); test.eq(chunks[#chunks].state, "finished")
                for _, chunk in ipairs(chunks) do
                    test.eq(chunk.details_revision, 5, "a failed read never lowers the step revision")
                end
                if mode == "live" then
                    test.eq(#chunks, 4); test.eq(chunks[2].content, "before failure")
                    test.eq(chunks[3].content, "after failure", "the step keeps its initial permission")
                else
                    test.eq(#chunks, 2)
                end
            end)
        end

        for _, mode in ipairs({ "after_step", "live", "viewer_check" }) do
            it("P2 trusted_update_thinking_revision_" .. mode, function()
                consts.session_thinking_stream = function() return mode == "after_step" and mode or "live" end
                consts.details_viewer_check = function() return mode == "viewer_check" end
                local ctx = notice_fixtures.new_ctx({ protected = false })
                local old_revision = details_policy.revision(ctx.config)
                local chunks, notified = {}, nil
                service._upstream = { notify_external = function(id, changes)
                    test.eq(id, ctx.session_id)
                    notified = changes.config
                    return true
                end }
                local initial_limits = message_handlers.thinking_limits(ctx)
                test.eq(initial_limits.level, "full")
                local state = details_stream.step({ session_id = ctx.session_id, response_id = "step",
                    initial_limits = initial_limits,
                    limits = function() return message_handlers.thinking_limits(ctx) end,
                    emit = function(chunk) chunks[#chunks + 1] = chunk end })
                state:consume({ type = "thinking", content = "before update" })
                local updated, err = service.update({ session_id = ctx.session_id,
                    updates = { config = { agent_id = ctx.config.agent_id, call_details = { thinking = "none" } } } })
                test.is_nil(err); test.not_nil(updated); test.not_nil(notified)
                local revision = details_policy.revision(updated.config)
                test.is_true(revision > old_revision); test.eq(details_policy.revision(notified), revision)
                test.eq(details_policy.revision(ctx.config), old_revision, "the process snapshot stays stale")
                local before = #chunks
                state:consume({ type = "thinking", content = "queued at update" })
                state:consume({ type = "thinking", content = "after update" })
                state:close()
                test.is_true(#chunks > before)
                for index = 1, #chunks - 1 do test.eq(chunks[index].details_revision, old_revision) end
                test.eq(chunks[#chunks].state, "finished")
                test.eq(chunks[#chunks].details_revision, revision)
                if mode == "live" then
                    test.eq(#chunks, 5); test.eq(chunks[2].content, "before update")
                    test.eq(chunks[3].content, "queued at update"); test.eq(chunks[4].content, "after update")
                else
                    test.eq(#chunks, 2)
                    for _, chunk in ipairs(chunks) do test.is_nil(chunk.content) end
                end
                local next_chunks = {}
                local next_state = details_stream.step({ session_id = ctx.session_id, response_id = "next-step",
                    initial_limits = message_handlers.thinking_limits(ctx),
                    limits = function() return message_handlers.thinking_limits(ctx) end,
                    emit = function(chunk) next_chunks[#next_chunks + 1] = chunk end })
                next_state:consume({ type = "thinking", content = "next step" })
                next_state:close()
                test.eq(next_chunks[1].state, "started"); test.eq(next_chunks[#next_chunks].state, "finished")
                test.eq(#next_chunks, 2, "the lowered level applies from the next step")
                for _, chunk in ipairs(next_chunks) do test.is_nil(chunk.content) end
                for _, chunk in ipairs(next_chunks) do test.eq(chunk.details_revision, revision) end
            end)
        end

        -- The production path: no test stream target, chunks go to the client
        -- connection. Stop while thinking with no answer invalidates the row
        -- through the relay, so the stopped marker must take the relay too.
        it("P2 stop_marker_precedes_invalidation_on_the_relay", function()
            local agent = fake_agent(nil)
            local ctx, captured = mock_ctx(agent, { details_revision = 4 })
            local topic = "p2.relay." .. uuid.v7()
            local input = assert(process.listen(topic))
            local step_id
            ctx.upstream.conn_pid = process.pid()
            ctx.upstream.get_message_topic = function() return topic end
            ctx.upstream.response_beginning = function(_, id) step_id = id end
            ctx.upstream.invalidate_message = function(_, id)
                table.insert(captured.message_updates, { id = id, type = consts.UPSTREAM_TYPES.INVALIDATE })
            end
            agent.step = function(_, _, options)
                assert(process.send(options.stream_target.reply_to, options.stream_target.topic,
                    { type = "thinking", content = "partial" }))
                return { result = "", tool_calls = {}, stopped = true, metadata = {} }
            end
            local ok, result, err = pcall(user_step, ctx)
            local direct = {}
            while true do
                local selected = channel.select({ input:case_receive(), default = true })
                if selected.default then break end
                direct[#direct + 1] = selected.value
            end
            process.unlisten(input)
            test.is_true(ok, tostring(result)); test.is_nil(err)
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.ASSISTANT), 0)
            test.eq(direct[1].state, "started")
            for _, chunk in ipairs(direct) do test.is_true(chunk.state ~= "finished", "the closing marker is not sent directly") end
            local order = {}
            for _, update in ipairs(captured.message_updates) do
                local name = update.type
                if update.type == "thinking" then name = name .. ":" .. tostring(update.payload.state) .. ":" .. tostring(update.payload.outcome) end
                order[#order + 1] = name
                test.eq(update.id, step_id)
            end
            test.eq(table.concat(order, ","), "thinking:finished:stopped," .. consts.UPSTREAM_TYPES.INVALIDATE)
        end)

        for _, outcome in ipairs({ "stored", "stopped", "error", "exception", "only", "truncated" }) do
            it("P2 persist_" .. outcome, function()
                local agent = fake_agent(nil)
                local ctx, captured = mock_ctx(agent, { details_revision = 4 })
                local topic = "p2.persist." .. uuid.v7()
                local add_response = ctx.writer.add_response
                ctx.writer.add_response = function(self, content, metadata, calls, notes, trailing, options)
                    metadata.details = details_policy.thinking_stamp(ctx.config, metadata.agent_id)
                    return add_response(self, content, metadata, calls, notes, trailing, options)
                end
                local input = assert(process.listen(topic))
                ctx.stream_target = { reply_to = process.pid(), topic = topic }
                local invalidated = nil
                ctx.upstream.invalidate_message = function(_, id) invalidated = id end
                local step_id
                ctx.upstream.response_beginning = function(_, id) step_id = id end
                agent.step = function(_, _, options)
                    assert(process.send(options.stream_target.reply_to, options.stream_target.topic,
                        { type = "thinking", content = "streamed SECRET", kind = "summary" }))
                    if outcome == "exception" then error("fake provider exception") end
                    if outcome == "error" then return nil, "fake provider error" end
                    return { result = outcome == "only" and "" or "answer", tool_calls = {},
                        stopped = outcome == "stopped", truncated = outcome == "truncated",
                        metadata = { thinking = "complete SECRET", thinking_kind = "summary",
                            response_id = "provider cannot set identity", reasoning = { text = "SECRET" },
                            thinking_blocks = { { signature = "original signed replay" } },
                            details = { v = 1, thinking = "full", policy_revision = 999 } } }
                end
                local ok, result, err = pcall(user_step, ctx)
                local chunks = {}
                while true do
                    local selected = channel.select({ input:case_receive(), default = true })
                    if selected.default then break end
                    chunks[#chunks + 1] = selected.value
                end
                process.unlisten(input)
                if outcome == "exception" then test.is_false(ok)
                -- A provider error ends the turn through fail_turn; the session stays open.
                elseif outcome == "error" then test.is_true(ok); test.is_nil(err); test.not_nil(result.failed)
                else test.is_true(ok, tostring(result)); test.is_nil(err) end
                test.eq(#chunks, 2)
                test.eq(chunks[1].state, "started"); test.eq(chunks[2].state, "finished")
                test.eq(chunks[2].outcome, (outcome == "error" or outcome == "exception") and "error"
                    or (outcome == "stopped" and "stopped" or "completed"))
                for _, chunk in ipairs(chunks) do
                    test.is_nil(chunk.content); test.eq(chunk.response_id, step_id); test.eq(chunk.session_id, ctx.session_id)
                end
                local rows = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)
                if outcome == "only" or outcome == "error" or outcome == "exception" then
                    test.eq(#rows, 0)
                    if outcome == "only" then test.eq(invalidated, step_id) end
                else
                    test.eq(#rows, 1)
                    local meta = rows[1].metadata
                    test.eq(meta.response_id, step_id); test.eq(meta.details.policy_revision, 1)
                    test.eq(meta.reasoning.duration_ms, chunks[2].duration_ms)
                    if outcome == "stopped" then
                        test.is_nil(meta.thinking); test.eq(meta.reasoning.kind, "none")
                    else
                        test.eq(meta.thinking, "complete SECRET"); test.eq(meta.thinking_kind, "summary")
                        -- A truncated partial answer has never stored replay blocks.
                        if outcome ~= "truncated" then
                            test.eq(meta.thinking_blocks[1].signature, "original signed replay")
                        end
                    end
                    test.is_nil(meta.reasoning.text)
                end
                for _, event in ipairs(captured.message_updates) do
                    test.is_nil(details_masks.copy(event.payload).thinking)
                end
            end)
        end
    end)

    describe("Generic own UI tool launch availability", function()
        before_all(function() wait_for_boot.run() end)
        after_each(function() notice_fixtures.cleanup() end)
        for _, method in ipairs({ "async", "call" }) do
            it("FR-006 " .. method .. " settles a withdrawn tool without blocking unrelated calls", function()
                local ctx = notice_fixtures.new_ctx({ protected = false })
                ctx.turn_state.ui_action_runtime = { attention_snapshot = {
                    browser = true, conn_pid = "own", groups = attention_availability.off("config_off") } }
                ctx.approval_surfaces = { live = 2, connections = { own = true, other = true } }
                local launched, executor = {}, {}
                function executor:with_context() return self end
                executor[method] = function(_, id)
                    launched[#launched + 1] = id
                    return { ok = true }
                end
                local caller = { executor = executor }
                function caller:set_strategy() end
                function caller:execute(_, tools)
                    test.is_true(tools.own.valid, "the batch check allowed the tool")
                    ctx.approval_surfaces.connections.own = nil
                    local results = {}
                    for call_id, tool in pairs(tools) do
                        local launch = assert(self.executor:with_context({ call_id = call_id }))
                        local value, err = launch[method](launch, tool.registry_id, tool.args)
                        results[call_id] = { result = value, error = err, tool_call = tool }
                    end
                    return results
                end
                local op = notice_fixtures.round(ctx, {
                    { id = "own", registry_id = notice_fixtures.PLAIN },
                    { id = "other", registry_id = notice_fixtures.GRANTED },
                }, caller)
                op.validated_tools.own.meta = { approval = "tool_asks_user" }
                local result, err = message_handlers.process_tools(ctx, op)
                test.is_nil(err); test.not_nil(result)
                test.eq(#launched, 1); test.eq(launched[1], notice_fixtures.GRANTED)
                test.eq(notice_fixtures.row(op.call_message_ids.own).metadata.outcome, "unavailable")
                test.eq(notice_fixtures.row(op.call_message_ids.other).metadata.status, consts.FUNC_STATUS.SUCCESS)
                test.eq(#assert(approval_repo.list_pending(nil, ctx.session_id)), 0)
                test.eq(#assert(approval_repo.list_grants(nil, ctx.session_id)), 0)
                test.eq(caller.executor, executor, "restore both executor wrappers")
            end)
        end
    end)

    describe("Private-only model steps", function()
        local original_new = tool_caller.new
        local original_show = consts.session_show_thinking
        local original_agent, original_thinking = details_policy._agent, details_policy._thinking
        before_all(function() wait_for_boot.run() end)
        after_each(function()
            tool_caller.new, consts.session_show_thinking = original_new, original_show
            details_policy._agent, details_policy._thinking = original_agent, original_thinking
        end)

        for _, case in ipairs({
            { name = "marks an empty step with only private calls", private = true, marked = true },
            { name = "keeps an empty step with a public call", private = false },
            { name = "keeps an empty step with mixed calls", private = true, mixed = true },
            { name = "keeps an empty step with delegation", private = true, delegation = true },
            { name = "keeps text from a step with private calls", private = true, text = "answer" },
            { name = "keeps visible thinking from a step with private calls", private = true, thinking = true },
            { name = "keeps visible streamed output from a step with private calls", private = true, stream = true },
            { name = "captures thinking without a client", private = true, capture = true, show = "full" },
            { name = "hides thinking when app is none", private = true, capture = true, show = "none", marked = true },
            { name = "hides captured thinking when agent is none", private = true, capture = true, show = "full", agent_none = true, marked = true },
        }) do
            it("FR-007 " .. case.name, function()
                local agent = fake_agent(nil)
                if case.show then consts.session_show_thinking = function() return case.show end end
                details_policy._thinking = function() return "full" end
                details_policy._agent = function()
                    return case.agent_none and { { id = details_policy.TRAIT_ID, context = { thinking = "none" } } } or {}
                end
                local ctx, captured = mock_ctx(agent, { delegation_func_id = "app:delegate" })
                local response = { visible = false }
                ctx.upstream.response_beginning = function() return response end
                if case.stream then ctx.stream_target = { reply_to = process.pid(), topic = "b15:visible" } end
                agent.step = function(_, _, options)
                    -- The upstream thinking test verifies that publishing the
                    -- update makes this deferred response visible.
                    if case.thinking then response.visible = true end
                    if case.stream then
                        assert(process.send(options.stream_target.reply_to, options.stream_target.topic,
                            { type = "chunk", content = "visible" }))
                    end
                    local calls = { { id = "one", name = "one", arguments = "{}", registry_id = "app:one" } }
                    if case.mixed or case.delegation then
                        calls[2] = { id = "two", name = "two", arguments = "{}",
                            registry_id = case.delegation and "app:delegate" or "app:two" }
                    end
                    return { result = case.text or "", tool_calls = calls, metadata = { private_step = true,
                        thinking = case.capture and "captured thinking" or nil, thinking_kind = case.capture and "text" or nil } }
                end
                tool_caller.new = function()
                    return {
                        set_tool_wrappers = function() end, set_wrapper_context = function() end,
                        validate = function(_, calls)
                            local out = {}
                            for _, call in ipairs(calls) do
                                out[call.id] = { valid = true, registry_id = call.registry_id,
                                    meta = { private = call.id == "one" and case.private or false } }
                            end
                            return out
                        end,
                    }
                end
                local discarded = 0
                ctx.upstream.discard_response = function() discarded = discarded + 1 end
                local step, err = user_step(ctx)
                test.is_nil(err)
                test.not_nil(step)
                local row = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)[1]
                test.eq(row.metadata.private_step, case.marked)
                if case.marked then
                    test.is_nil(details_projection.row({ type = "assistant", data = row.content, metadata = row.metadata }, ctx.config))
                end
                test.eq(discarded, case.marked and 1 or 0)
                test.eq(#captured.response_batches[1].calls, (case.mixed or case.delegation) and 2 or 1)
            end)
        end
    end)

    describe("Private tools at the model boundary", function()
        local saved
        before_all(function() wait_for_boot.run() end)
        before_each(function()
            saved = { enforcement = activation._enforcement,
                registry = tool_meta._registry_get, schema = tool_meta._schema }
            activation._enforcement = function() return "enforce" end
            tool_meta._registry_get, tool_meta._schema = function() return nil end, function() return nil end
        end)
        after_each(function()
            activation._enforcement = saved.enforcement
            tool_meta._registry_get, tool_meta._schema = saved.registry, saved.schema
            notice_fixtures.cleanup()
        end)

        it("S2.2 FR-008 removes required private tools on marked bind and rebind", function()
            local agent = fake_agent(nil)
            agent.agent_options.tool_approval = {}
            agent.tools = {
                required = { registry_id = "required", meta = { private = true, approval = "required" } },
                private = { registry_id = "private", meta = { private = true } },
                public = { registry_id = "public", meta = { approval = "required" } },
            }
            local ctx, captured = mock_ctx(agent)
            ctx.session_id = notice_fixtures.new_session()
            local persisted = assert(notice_writer.new(ctx.session_id))
            ctx.writer.update_tool_approval = function(_, update)
                return persisted:update_tool_approval(update)
            end
            ctx.agent_ctx.active_traits = { { id = activation.TRAIT_ID, context = { require = "marked" } } }
            local model_steps = 0
            agent.step = function(self)
                model_steps = model_steps + 1
                test.is_true(self ~= agent)
                test.is_nil(self.tools.required, "the model must never receive the contradictory private tool")
                test.not_nil(self.tools.private)
                test.not_nil(self.tools.public)
                test.eq(ctx.tool_approval_policy.require, "marked")
                return { result = "Continue." }
            end
            for index = 1, 2 do
                local result, err = message_handlers.agent_step(ctx, {
                    message_id = "marked-user-" .. index, request_id = "marked-request-" .. index, from_user = true,
                })
                test.is_nil(err)
                test.not_nil(result)
                test.not_nil(agent.tools.required, "rebinding checks the intact cached agent")
            end
            test.eq(model_steps, 2)
            test.eq(#captured.session_errors, 0)
        end)

        it("FR-008 excludes configuration errors after switching to a different agent", function()
            local first, next_agent = fake_agent(nil), fake_agent(nil)
            first.tools = { public = { registry_id = "first-public" } }
            next_agent.id = "agent:replacement"
            next_agent.agent_options.tool_approval = {}
            next_agent.tools = {
                required = { registry_id = "next-private", meta = { private = true, approval = "required" } },
                public = { registry_id = "next-public" },
            }
            local ctx = mock_ctx(first)
            ctx.session_id = notice_fixtures.new_session()
            local persisted = assert(notice_writer.new(ctx.session_id))
            ctx.writer.update_tool_approval = function(_, update) return persisted:update_tool_approval(update) end
            local offered = {}
            local function provider_step(self)
                local ids = {}
                for _, tool in pairs(self.tools) do ids[#ids + 1] = tool.registry_id end
                table.sort(ids)
                offered[#offered + 1] = table.concat(ids, ",")
                return { result = "Continue." }
            end
            first.step, next_agent.step = provider_step, provider_step
            local _, err = user_step(ctx)
            test.is_nil(err)
            test.eq(offered[1], "first-public")
            ctx.config.agent_id = next_agent.id
            ctx.agent_ctx.load_agent = function(_, id)
                test.eq(id, next_agent.id)
                return next_agent
            end
            ctx.agent_ctx.get_current_agent = function() return next_agent end
            ctx.agent_ctx.active_traits = { { id = activation.TRAIT_ID, context = { require = "marked" } } }
            _, err = message_handlers.agent_step(ctx, { message_id = "switched-user", from_user = true })
            test.is_nil(err)
            test.eq(#offered, 2)
            test.eq(offered[2], "next-public")
            test.not_nil(next_agent.tools.required, "the replacement agent's cached definition stays intact")
        end)
    end)

    describe("Attention notice delivery failures", function()
        local original_logger = attention_availability._logger
        before_all(function() wait_for_boot.run() end)
        after_each(function()
            attention_availability._logger = original_logger
            notice_fixtures.cleanup()
        end)

        it("FR-026 a failed live notice send does not abort the model step", function()
            local agent = fake_agent(nil)
            agent.tools = { read = { registry_id = "wippy.agent.tools:attention_get_tree", meta = { private = true } } }
            local ctx = mock_ctx(agent, { max_turn_iterations = 0 })
            local id = notice_fixtures.new_session()
            ctx.session_id = id
            local persisted = assert(notice_writer.new(id))
            local runtime = { attention_snapshot = { browser = true, conn_pid = "own",
                groups = attention_availability.off("config_off") } }
            ctx.activate_attention_turn = function() return runtime end
            ctx.writer.update_attention_announced = function(_, groups)
                return persisted:update_attention_announced(groups)
            end
            local sends, warnings, model_steps = {}, {}, 0
            attention_availability._logger = { warn = function(_, message, fields)
                warnings[#warnings + 1] = { message = message, fields = fields }
            end }
            ctx.upstream.send_message_update = function(_, message_id, kind, payload)
                if kind == "attention_availability" then
                    sends[#sends + 1] = { message_id = message_id, payload = payload }
                    return false, "private injected delivery error"
                end
                return true
            end
            agent.step = function()
                model_steps = model_steps + 1
                return { result = "Continue." }
            end

            local result, err = user_step(ctx)
            test.is_nil(err)
            test.not_nil(result)
            test.eq(model_steps, 1)
            test.eq(#sends, 2)
            test.eq(sends[1].message_id, sends[2].message_id)
            test.eq(sends[1].payload, sends[2].payload)
            test.eq(notice_fixtures.count("messages", id), 1)
            local stored = assert(message_repo.get(sends[1].message_id))
            test.eq(stored.type, consts.MSG_TYPE.SYSTEM)
            test.eq(stored.metadata.system_action, "attention_availability")
            local warning = assert(warnings[#warnings])
            test.eq(warning.message, "Attention availability live notice delivery failed.")
            test.eq(warning.fields.session_id, id)
            test.eq(warning.fields.message_id, stored.message_id)
            test.eq(warning.fields.phase, "attention_availability")
            local field_count = 0
            for _ in pairs(warning.fields) do field_count = field_count + 1 end
            test.eq(field_count, 3, "delivery diagnostics contain only the required identifiers")

            persisted = assert(notice_writer.new(id))
            ctx.turn_state = nil
            result, err = user_step(ctx)
            test.is_nil(err)
            test.not_nil(result)
            test.eq(model_steps, 2)
            test.eq(#sends, 2, "an unchanged turn does not retry the committed notice")
            test.eq(notice_fixtures.count("messages", id), 1)
        end)

        it("FR-026 a commit failure still fails the step", function()
            local agent = fake_agent(nil)
            agent.tools = { read = { registry_id = "wippy.agent.tools:attention_get_tree", meta = { private = true } } }
            local ctx = mock_ctx(agent)
            ctx.activate_attention_turn = function()
                return { attention_snapshot = { browser = true, conn_pid = "own",
                    groups = attention_availability.off("config_off") } }
            end
            ctx.writer.update_attention_announced = function() return nil, "notice commit failed" end
            local model_steps, sends = 0, 0
            agent.step = function() model_steps = model_steps + 1; return { result = "Must not run." } end
            ctx.upstream.send_message_update = function() sends = sends + 1; return true end
            local result, err = user_step(ctx)
            test.is_nil(result)
            test.eq(err, "notice commit failed")
            test.eq(model_steps, 0)
            test.eq(sends, 0)
        end)
    end)

    describe("Attention at each model boundary", function()
        it("FR-025 replaces the current note across off partial and on model steps", function()
            local agent = fake_agent(nil)
            agent.tools = { read = { registry_id = "wippy.agent.tools:attention_get_tree", meta = { private = true } } }
            local ctx = mock_ctx(agent, { max_turn_iterations = 0 })
            local full = {}
            for _, group in ipairs(attention_availability.GROUPS) do full[group] = { available = true } end
            local partial = {}
            for _, group in ipairs(attention_availability.GROUPS) do partial[group] = { available = true } end
            partial.visual_capture = { available = false, reason = "capture_off" }
            local steps = { attention_availability.off("config_off"), partial, full }
            local suffix = ". Continue with the conversation and the other tools. Earlier interface observations do not show the current interface. Do not claim to see the interface."
            local expected = {
                "Attention is unavailable: reads, ui_actions, visual_capture, context_control" .. suffix,
                "Attention is unavailable: visual_capture" .. suffix,
            }
            local current, requests = 0, {}
            ctx.writer.update_attention_announced = function() return nil, nil end
            ctx.activate_attention_turn = function()
                return { attention_snapshot = { browser = true, conn_pid = "own", groups = steps[current] } }
            end
            agent.step = function(_, builder)
                local notes = {}
                local messages = builder:get_messages()
                for _, message in ipairs(messages) do
                    for _, part in ipairs(message.content or {}) do
                        if part.text and part.text:find("Attention is unavailable:", 1, true) then
                            notes[#notes + 1] = part.text
                        end
                    end
                end
                test.eq(#notes, current < 3 and 1 or 0)
                if current < 3 then test.eq(notes[1], expected[current]) end
                requests[current] = json.encode(messages)
                for previous = 1, current - 1 do
                    test.is_nil((requests[current]:find(expected[previous], 1, true)), "earlier note was removed")
                end
                return { result = "Continue." }
            end
            for index = 1, 3 do
                current = index
                local _, err = message_handlers.agent_step(ctx, { message_id = "availability-" .. index, from_user = true })
                test.is_nil(err)
            end
            test.eq(#requests, 3)
        end)

        it("FR-031 a fresh internal step cannot inherit the last browser turn's authority", function()
            local agent = fake_agent(nil)
            agent.tools = { read = { registry_id = "wippy.agent.tools:attention_get_tree", meta = { private = true } } }
            local ctx = mock_ctx(agent)
            local groups = {}
            for _, group in ipairs(attention_availability.GROUPS) do groups[group] = { available = true } end
            ctx.turn_state = { active = false, ui_action_runtime = { attention_snapshot = {
                browser = true, conn_pid = "old-browser", groups = groups,
            } } }
            ctx.writer.update_attention_announced = function() error("internal step announced a browser transition") end
            agent.step = function(self, builder)
                test.is_nil(self.tools.read)
                local found = false
                for _, message in ipairs(builder:get_messages()) do
                    for _, part in ipairs(message.content or {}) do
                        if part.text and part.text:find("Attention is unavailable:", 1, true) then found = true end
                    end
                end
                test.is_true(found)
                return { result = "Continue without the interface." }
            end
            local _, err = message_handlers.agent_step(ctx, { message_id = "internal-step" })
            test.is_nil(err)
            test.is_false(attention_availability.snapshot(ctx).browser)
        end)

        it("S7.1 S7.6 S7.10 filters each step and never stores the current model note", function()
            local agent = fake_agent(nil)
            agent.tools = { read = { registry_id = "wippy.agent.tools:attention_get_tree", meta = { private = true } } }
            local groups = {}
            for _, group in ipairs(attention_availability.GROUPS) do groups[group] = { available = true } end
            local runtime = { attention_snapshot = { browser = true, conn_pid = "own", revision = 1, groups = groups } }
            local ctx, captured = mock_ctx(agent, { max_turn_iterations = 0 })
            ctx.activate_attention_turn = function() return runtime end
            local comparisons, prompts, tools = 0, {}, {}
            ctx.writer.update_attention_announced = function() comparisons = comparisons + 1; return nil, nil end
            agent.step = function(self, builder)
                local notes = {}
                for _, message in ipairs(builder:get_messages()) do
                    for _, part in ipairs(message.content or {}) do
                        if part.text and part.text:find("Attention is unavailable:", 1, true) then notes[#notes + 1] = part.text end
                    end
                end
                prompts[#prompts + 1] = notes
                tools[#tools + 1] = self.tools.read ~= nil
                return { result = "Continue." }
            end
            local _, err = user_step(ctx)
            test.is_nil(err)
            test.is_true(tools[1]); test.eq(#prompts[1], 0)
            attention_availability.update(ctx, { conn_pid = "own", revision = 2, groups = attention_availability.off("config_off") })
            _, err = message_handlers.agent_step(ctx, { message_id = "msg-user", request_id = "req-1" })
            test.is_nil(err)
            test.is_false(tools[2]); test.eq(#prompts[2], 1)
            test.eq(prompts[2][1], attention_availability.note(runtime.attention_snapshot.groups))
            test.not_nil(agent.tools.read, "cached agent was not modified")
            for _, row in ipairs(captured.stored) do
                test.is_false(tostring(row.content):find("Attention is unavailable:", 1, true) ~= nil)
            end
            test.eq(comparisons, 2)
        end)
    end)

    describe("Session provider stream boundary", function()
        for _, ending in ipairs({ "send_error", "throw", "cancelled" }) do
            it("drains answer chunks exactly once without stalling on " .. ending, function()
                local agent = fake_agent(nil)
                local ctx = mock_ctx(agent)
                local topic = "details.fault." .. uuid.v7()
                local received = assert(process.listen(topic))
                ctx.stream_target = { reply_to = process.pid(), topic = topic }
                agent.step = function(_, _, options)
                    local target = options.stream_target
                    assert(process.send(target.reply_to, target.topic, { type = "chunk", content = "first " }))
                    assert(process.send(target.reply_to, target.topic, { type = "chunk", content = "second" }))
                    assert(process.send(target.reply_to, target.topic, { type = "done" }))
                    if ending == "throw" then error("provider send failed") end
                    if ending == "send_error" then return nil, "provider send failed" end
                    ctx.stop_requested = true
                    return { stopped = true, result = "first second", finish_reason = "cancelled", tool_calls = {} }
                end
                local finished = channel.new(1)
                coroutine.spawn(function()
                    local ok, result, err = pcall(user_step, ctx)
                    finished:send({ ok = ok, result = result, err = err })
                end)
                local done = channel.select({ finished:case_receive(), time.after("2s"):case_receive() })
                test.eq(done.channel, finished, "the interposed stream must close on every exit")
                if ending == "throw" then test.eq(done.value.ok, false)
                else test.eq(done.value.ok, true) end
                local chunks = {}
                while true do
                    local next_chunk = channel.select({ received:case_receive(), default = true })
                    if next_chunk.default then break end
                    chunks[#chunks + 1] = next_chunk.value
                end
                process.unlisten(received)
                test.eq(#chunks, 3)
                test.eq(chunks[1].content, "first ")
                test.eq(chunks[2].content, "second")
                test.eq(chunks[3].type, "done")
            end)
        end
        it("replaces the connection target before agent.step and sends only public answer chunks", function()
            local agent = fake_agent(nil)
            local ctx = mock_ctx(agent)
            local topic = "details.agent." .. uuid.v7()
            local received = assert(process.listen(topic))
            ctx.stream_target = { reply_to = process.pid(), topic = topic }
            agent.step = function(_, _, options)
                local target = options.stream_target
                test.eq(target.reply_to, (process.pid()))
                test.is_true(target.topic ~= topic)
                assert(process.send(target.reply_to, target.topic, { type = "tool_call", arguments = "SECRET" }))
                assert(process.send(target.reply_to, target.topic, { type = "thinking", text = "SECRET" }))
                assert(process.send(target.reply_to, target.topic, { type = "chunk", content = "answer", provider_metadata = "SECRET" }))
                assert(process.send(target.reply_to, target.topic, { type = "done", meta = { thinking_blocks = "SECRET" } }))
                return { result = "answer", tool_calls = {} }
            end
            local _, err = user_step(ctx)
            test.is_nil(err)
            local chunks = {}
            while true do
                local chunk = channel.select({ received:case_receive(), default = true })
                if chunk.default then break end
                chunks[#chunks + 1] = chunk.value
            end
            process.unlisten(received)
            test.eq(#chunks, 2)
            test.eq(chunks[1].type, "chunk")
            test.eq(chunks[1].content, "answer")
            test.is_nil(chunks[1].provider_metadata)
            test.eq(chunks[2].type, "done")
            test.is_nil(chunks[2].meta)
        end)
    end)

    describe("reported cancelled tool event regression", function()
        it("settles public cancellation without publishing private or delegation intents", function()
            local ctx, captured = mock_ctx(fake_agent(nil))
            local calls, ids, types = {}, {}, {}
            for index, kind in ipairs({consts.MSG_TYPE.FUNCTION,
                consts.MSG_TYPE.PRIVATE_FUNCTION, consts.MSG_TYPE.DELEGATION}) do
                local id = "cancel-" .. tostring(index)
                calls[#calls + 1] = { id = id, name = "tool", arguments = "{}" }
                ids[id] = ctx.writer:add_message(kind, "{}", { call_id = id, status = consts.FUNC_STATUS.PENDING })
                types[id] = kind
            end
            local terminal = {}
            ctx.upstream.send_message_update = function(_, id, kind, payload)
                if kind == consts.UPSTREAM_TYPES.FUNCTION_ERROR then terminal[#terminal + 1] = payload end
            end
            local settled, err = message_handlers.process_tools(ctx, {
                cancel_only = true, tool_calls = calls, call_message_ids = ids, call_message_types = types,
            })
            test.is_nil(err)
            test.is_true(settled.completed)
            for _, row in ipairs(captured.stored) do test.eq(row.metadata.status, consts.FUNC_STATUS.CANCELLED) end
            test.eq(#terminal, 1)
            test.eq(terminal[1].call_id, "cancel-1")
            test.eq(terminal[1].message_id, ids["cancel-1"])
            test.eq(terminal[1].outcome, consts.FUNC_STATUS.CANCELLED, "live event uses the history field")
            test.is_nil(terminal[1].status, "the live event carries only outcome")
        end)
        it("emits no terminal cancellation event when durable settlement fails", function()
            local ctx = mock_ctx(fake_agent(nil))
            local terminal = 0
            ctx.writer.update_message_meta = function() return nil, "storage unavailable" end
            ctx.upstream.send_message_update = function() terminal = terminal + 1 end
            local _, err = message_handlers.process_tools(ctx, {
                cancel_only = true, tool_calls = {{id = "call", name = "tool", arguments = "{}"}},
                call_message_ids = {call = "message"},
            })
            test.eq(err, "storage unavailable")
            test.eq(terminal, 0, "events must follow a committed terminal outcome")
        end)
        it("settles a tool cancelled after provider generation in the live event stream", function()
            local agent = fake_agent(nil)
            local stopped = false
            local original_step = agent.step
            agent.step = function(...)
                local result = original_step(...)
                stopped = true
                return result
            end
            local ctx, captured = mock_ctx(agent)
            local terminal = {}
            ctx.upstream.send_message_update = function(_, id, kind, payload)
                if kind == consts.UPSTREAM_TYPES.FUNCTION_ERROR then
                    terminal[#terminal + 1] = { id = id, payload = payload }
                end
            end
            ctx.coordinator = { stop_requested = function() return stopped end }
            local result, err = user_step(ctx)
            test.is_nil(err)
            test.is_true(result.completed)
            local calls = stored_of_type(captured, consts.MSG_TYPE.FUNCTION)
            test.eq(#calls, 1)
            test.eq(calls[1].metadata.status, consts.FUNC_STATUS.CANCELLED)
            test.eq(#terminal, 1, "durably cancelled public tool needs a terminal live event")
        end)

        it("settles a persisted intent cancelled before tool dispatch in the live event stream", function()
            local ctx, captured = mock_ctx(fake_agent(nil))
            local id = ctx.writer:add_message(consts.MSG_TYPE.FUNCTION, "{}", {
                call_id = "call-1", function_name = "pack_document", status = consts.FUNC_STATUS.PENDING,
            })
            local terminal = {}
            ctx.upstream.send_message_update = function(_, message_id, kind, payload)
                if kind == consts.UPSTREAM_TYPES.FUNCTION_ERROR then
                    terminal[#terminal + 1] = { id = message_id, payload = payload }
                end
            end
            local result, err = message_handlers.process_tools(ctx, {
                cancel_only = true,
                tool_calls = {{ id = "call-1", name = "pack_document", arguments = "{}" }},
                call_message_ids = { ["call-1"] = id },
            })
            test.is_nil(err)
            test.is_true(result.completed)
            test.eq(captured.stored[1].metadata.status, consts.FUNC_STATUS.CANCELLED)
            test.eq(#terminal, 1, "cancellation before dispatch needs a terminal live event")
        end)
    end)
    describe("duplicate model call ids", function()
        local function rejects_response(agent, expanded_calls)
            local ctx, captured = mock_ctx(agent)
            local original_new = tool_caller.new
            tool_caller.new = function()
                return {
                    set_tool_wrappers = function() end,
                    set_wrapper_context = function() end,
                    validate = function(self, calls)
                        self.last_tool_calls = expanded_calls or calls
                        local first = self.last_tool_calls[1]
                        return { [first.id] = {valid = true, name = first.name, args = {},
                            registry_id = first.registry_id} }, nil
                    end
                }
            end
            local ok, result, err = pcall(user_step, ctx)
            tool_caller.new = original_new

            test.is_true(ok, tostring(result))
            test.is_nil(err)
            test.is_true(result.completed)
            test.contains(tostring(result.failed), "Duplicate tool call ID")
            test.eq(#result.next_ops, 0)
            test.eq(#captured.response_batches, 0)
            test.eq(#captured.assistant_ids, 0)
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.FUNCTION), 0)
            test.eq(#captured.message_errors, 1)
            test.eq(captured.message_errors[1].id, result.response_id)
            test.eq(captured.message_errors[1].code, consts.ERROR_CODES.AGENT_ERROR)
            test.contains(captured.message_errors[1].message, "Duplicate tool call ID")
            test.eq(#captured.session_errors, 0)
        end

        it("rejects duplicate ids returned by the model before persistence", function()
            local agent = fake_agent(nil)
            agent.step = function()
                return { result = "answer", tool_calls = {
                    { id = "same-id", name = "first", arguments = "{}", registry_id = "app:first" },
                    { id = "same-id", name = "second", arguments = "{}", registry_id = "app:second" }
                } }
            end
            rejects_response(agent)
        end)

        it("rejects a wrapper expansion that reuses a model call id", function()
            local agent = fake_agent(nil)
            agent.tool_wrappers = {{ id = "test-wrapper" }}
            local original = agent.step
            agent.step = function(self, builder, options)
                local result = original(self, builder, options)
                result.tool_calls[1].id = "same-id"
                return result
            end
            rejects_response(agent, {
                { id = "same-id", name = "pack_document", arguments = "{}", registry_id = "app:pack_document" },
                { id = "same-id", name = "wrapped_tool", arguments = "{}", registry_id = "app:wrapped_tool" }
            })
        end)

        it("surfaces strict wrapper validation errors without storing pending intents", function()
            local agent = fake_agent(1000)
            agent.tool_wrappers = {{ id = "strict-wrapper" }}
            local ctx, captured = mock_ctx(agent)
            local token_updates = {} :: {any}
            ctx.writer.update_meta = function(_self, updates)
                table.insert(token_updates, updates)
                return true
            end
            local original_new = tool_caller.new
            tool_caller.new = function()
                return {
                    set_tool_wrappers = function() end,
                    set_wrapper_context = function() end,
                    validate = function(self)
                        self.last_tool_calls = {}
                        return nil, "strict wrapper rejected call"
                    end
                }
            end

            local result, err = user_step(ctx)

            tool_caller.new = original_new
            test.is_nil(err)
            test.is_true(result.completed)
            test.contains(tostring(result.failed), "strict wrapper rejected call")
            test.eq(#captured.message_errors, 1)
            test.eq(captured.message_errors[1].id, result.response_id)
            test.eq(captured.message_errors[1].code, consts.ERROR_CODES.AGENT_ERROR)
            test.contains(captured.message_errors[1].message, "strict wrapper rejected call")
            test.eq(#captured.response_batches, 0)
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.FUNCTION), 0)
            test.eq(#captured.assistant_ids, 0)
            test.eq(#token_updates, 1, "the step ran, so its usage is recorded")
            test.eq(token_updates[1].meta.tokens.total_tokens, 1084)
        end)
    end)

    describe("turn failures", function()
        it("returns token storage error text without persisting a failed response", function()
            local agent = fake_agent(nil)
            agent.step = function()
                return { tokens = { total_tokens = 1 } }, "provider failed"
            end
            local ctx, captured = mock_ctx(agent)
            ctx.writer.update_meta = function()
                return nil, { message = "token storage failed" }
            end

            local result, err = user_step(ctx)

            test.is_nil(result)
            test.eq(err, "token storage failed")
            test.eq(#captured.response_batches, 0)
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.FUNCTION), 0)
            test.eq(#captured.message_errors, 0)
        end)

        it("carries the structured agent load error beside the unchanged failure text", function()
            local agent = fake_agent(nil)
            local ctx, captured = mock_ctx(agent)
            local message = 'No model is set up for the "premium" class.'
            ctx.agent_ctx.load_agent = function()
                return nil, errors.new({
                    kind = errors.NOT_FOUND,
                    retryable = false,
                    message = "failed to resolve agent: " .. message,
                    details = { code = "model_class_empty", class = "premium" },
                })
            end

            local result, err = user_step(ctx)

            test.is_nil(err)
            local text = "Failed to load agent: failed to resolve agent: " .. message
            test.eq(result.failed, text)
            test.eq(captured.message_errors[1].message, text)
            test.eq(captured.message_errors[1].details.kind, errors.NOT_FOUND)
            test.eq(captured.message_errors[1].details.details.code, "model_class_empty")
            test.eq(captured.message_errors[1].details.details.class, "premium")
            local notices = stored_of_type(captured, consts.MSG_TYPE.SYSTEM)
            test.eq(notices[1].content, "Turn failed: " .. text)
            test.eq(notices[1].metadata.error_data.kind, errors.NOT_FOUND)
            test.eq(notices[1].metadata.error_data.details.code, "model_class_empty")
        end)

        it("publishes no details for a text agent load error", function()
            local agent = fake_agent(nil)
            local ctx, captured = mock_ctx(agent)
            ctx.agent_ctx.load_agent = function() return nil, "agent missing" end

            local result = user_step(ctx)

            test.eq(result.failed, "Failed to load agent: agent missing")
            test.is_nil(captured.message_errors[1].details)
            test.is_nil(stored_of_type(captured, consts.MSG_TYPE.SYSTEM)[1].metadata.error_data)
        end)

        it("carries the description of a failed provider call beside the unchanged failure text", function()
            local described = { code = "rate_limited", next_step = "retry_later",
                message = "The model provider's request limit is reached.", internal = "SECRET-FIELD" }
            for _, details in ipairs({ { error_type = "rate_limit_exceeded", provider_failure = described }, { error_type = "rate_limit_exceeded" } }) do
                local agent = fake_agent(nil)
                agent.step = function() return nil, "vendor text", details end
                local ctx, captured = mock_ctx(agent)

                local result, err = user_step(ctx)

                test.is_nil(err)
                test.eq(result.failed, "vendor text")
                test.eq(captured.message_errors[1].message, "vendor text")
                local notice = stored_of_type(captured, consts.MSG_TYPE.SYSTEM)[1]
                test.eq(notice.content, "Turn failed: vendor text")
                if details.provider_failure then
                    local row = details_projection.row({ type = "system", data = notice.content, metadata = notice.metadata }, {})
                    for _, carried in ipairs({ captured.message_errors[1].details.provider_failure,
                        notice.metadata.error_data.provider_failure, row.metadata.provider_failure }) do
                        test.eq(carried.code, "rate_limited")
                        test.eq(carried.message, "The model provider's request limit is reached.")
                        test.eq(carried.next_step, "retry_later")
                        test.is_nil(carried.internal)
                    end
                    test.is_nil(captured.message_errors[1].details.error_type)
                else
                    test.is_nil(captured.message_errors[1].details)
                    test.is_nil(notice.metadata.error_data)
                end
            end
        end)

        it("ends only the turn on a provider failure and returns to idle at the queue boundary", function()
            local agent = fake_agent(nil)
            agent.step = function() return nil, { message = "provider rate limited", code = 429 } end
            local ctx, captured = mock_ctx(agent)
            ctx.turn_state = { active = true, message_id = "msg-user", steps = 0, repeated_calls = 0,
                input_policy = { while_running = "block" } }
            ctx.status = consts.STATUS.RUNNING
            local persisted = nil :: any
            ctx.writer.update_meta = function(_self, updates)
                persisted = updates
                return true
            end

            local result, err = user_step(ctx)

            test.is_nil(err)
            test.is_true(result.completed)
            test.eq(result.failed, "provider rate limited")
            test.eq(#result.next_ops, 0)
            test.eq(#captured.message_errors, 1)
            test.eq(captured.message_errors[1].id, result.response_id)
            test.eq(captured.message_errors[1].code, consts.ERROR_CODES.AGENT_ERROR)
            test.eq(captured.message_errors[1].message, "provider rate limited")
            test.eq(#captured.session_errors, 0)
            local notices = stored_of_type(captured, consts.MSG_TYPE.SYSTEM)
            test.eq(#notices, 1)
            test.eq(notices[1].metadata.system_action, consts.SYSTEM_ACTIONS.TURN_FAILED)
            test.eq(notices[1].metadata.response_id, result.response_id)
            test.is_true((ctx.turn_state :: any).failed)
            test.is_nil((ctx.turn_state :: any).input_policy)

            local finished, finish_err = message_handlers.finish_turn(ctx)

            test.is_nil(finish_err)
            test.is_true(finished.completed)
            test.eq(ctx.status, consts.STATUS.IDLE)
            test.is_nil((ctx.turn_state :: any).failed)
            test.eq(persisted.status, consts.STATUS.IDLE)
            test.is_true(persisted.meta.interaction.can_send)
        end)

        it("reports a missing agent on the response without failing the session", function()
            local ctx, captured = mock_ctx(fake_agent(nil), { agent_id = "" })

            local result, err = user_step(ctx)

            test.is_nil(err)
            test.is_true(result.completed)
            test.contains(result.failed, "No agent configured")
            test.eq(#captured.message_errors, 1)
            test.eq(captured.message_errors[1].id, result.response_id)
        end)

        for _, partial in ipairs({ "", "Partial answer" }) do
            it("closes a stopped provider step exactly once: " .. partial, function()
                local agent = fake_agent(nil)
                agent.bindings = { lifecycle = { { binding = "app:lifecycle" } } }
                agent.step = function() return { stopped = true, result = partial, finish_reason = "cancelled" } end
                local phases = {}
                local original = message_handlers._lifecycle_runtime
                message_handlers._lifecycle_runtime = { apply = function(_, payload)
                    table.insert(phases, payload)
                    return { applied = 1, skipped = 0 }
                end }
                local ctx = mock_ctx(agent)
                local ok, result, err = pcall(user_step, ctx)
                message_handlers._lifecycle_runtime = original
                test.is_true(ok, tostring(result))
                test.is_nil(err)
                test.is_true(result.completed)
                test.eq(#result.next_ops, 0)
                test.eq(#phases, 3)
                test.eq(phases[2].phase, "before_step")
                test.eq(phases[3].phase, "after_step")
                test.eq(phases[3].outcome.state, "completed")
                test.eq(phases[3].outcome.reason, "stop_requested")
                test.eq(phases[3].refs.response_id, result.response_id)
            end)
        end

        it("does not repeat a stopped step's failing AFTER_STEP hook", function()
            local agent = fake_agent(nil)
            agent.bindings = { lifecycle = { { binding = "app:lifecycle" } } }
            agent.step = function() return { stopped = true, finish_reason = "cancelled" } end
            local after_calls = 0
            local original = message_handlers._lifecycle_runtime
            message_handlers._lifecycle_runtime = { apply = function(_, payload)
                if payload.phase == "after_step" then
                    after_calls = after_calls + 1
                    return nil, "stop cleanup failed"
                end
                return { applied = 1, skipped = 0 }
            end }
            local ctx, captured = mock_ctx(agent)
            local ok, result, err = pcall(user_step, ctx)
            message_handlers._lifecycle_runtime = original
            test.is_true(ok, tostring(result))
            test.is_nil(err)
            test.eq(after_calls, 1)
            test.eq(result.failed, "stop cleanup failed")
            test.eq(#captured.message_errors, 1)
        end)

        it("closes a failed step with a failed AFTER_STEP, but not a failed lifecycle phase", function()
            local agent = fake_agent(nil)
            agent.bindings = { lifecycle = { { binding = "app:lifecycle" } } }
            agent.step = function() return nil, "provider failed" end
            local phases: {{[string]: any}} = {}
            local failing_phase = nil :: string?
            local original_lifecycle = message_handlers._lifecycle_runtime
            message_handlers._lifecycle_runtime = { apply = function(_bindings, payload)
                table.insert(phases, payload)
                if payload.phase == failing_phase then return nil, "lifecycle unavailable" end
                return { applied = 1, skipped = 0 }, nil
            end }

            local ctx, captured = mock_ctx(agent)
            local result, err = user_step(ctx)
            test.is_nil(err)
            test.is_true(result.completed)
            test.eq(#phases, 3)
            local after_step = test.not_nil(phases[3]) :: {phase: string, outcome: {state: string}, refs: {response_id: string}}
            test.eq(after_step.phase, "after_step")
            test.eq(after_step.outcome.state, "failed")
            test.eq(after_step.refs.response_id, result.response_id)
            test.eq(#captured.message_errors, 1)

            phases = {}
            failing_phase = "before_step"
            local lifecycle_ctx, lifecycle_captured = mock_ctx(agent)
            local lifecycle_result, lifecycle_err = user_step(lifecycle_ctx)
            message_handlers._lifecycle_runtime = original_lifecycle

            test.is_nil(lifecycle_err)
            test.is_true(lifecycle_result.completed)
            test.eq(lifecycle_result.failed, "lifecycle unavailable")
            test.eq(#phases, 2)
            local before_step = test.not_nil(phases[2]) :: {phase: string}
            test.eq(before_step.phase, "before_step")
            test.eq(#lifecycle_captured.message_errors, 1)
            test.eq(lifecycle_captured.message_errors[1].id, lifecycle_result.response_id)
        end)
    end)

    describe("persisted step lifecycle", function()
        local original_lifecycle

        -- Records each phase with a snapshot of the rows stored when it ran.
        local function record_phases(captured: any, failing: {[string]: string}?): {any}
            local phases = {}
            original_lifecycle = message_handlers._lifecycle_runtime
            message_handlers._lifecycle_runtime = { apply = function(_bindings, payload)
                local stored_ids = {}
                for _, row in ipairs(captured.stored) do stored_ids[row.id] = row end
                table.insert(phases, { payload = payload, stored = stored_ids })
                local failure = failing and failing[payload.phase]
                if failure then return { applied = 0, skipped = 0, errors = {} }, failure end
                return { applied = 1, skipped = 0, messages = {}, controls = {}, errors = {} }, nil
            end }
            return phases
        end

        after_each(function()
            message_handlers._lifecycle_runtime = original_lifecycle
        end)

        local function phase_named(phases: {any}, name: string): any
            for _, entry in ipairs(phases) do
                if entry.payload.phase == name then return entry end
            end
            return nil
        end

        local function lifecycle_agent(step_result: any, step_err: any?): any
            local agent = fake_agent(nil)
            agent.bindings = { lifecycle = { { binding = "app:lifecycle", phases = { "after_persist" } } } }
            agent.step = function() return step_result, step_err end
            return agent
        end

        it("dispatches after_persist with the committed assistant record id", function()
            local ctx, captured = mock_ctx(lifecycle_agent({ result = "Final answer",
                tokens = { prompt_tokens = 10, completion_tokens = 2, total_tokens = 12 } }))
            local phases = record_phases(captured)

            local result, err = user_step(ctx)

            test.is_nil(err)
            test.is_true(result.completed)
            local persisted = test.not_nil(phase_named(phases, "after_persist")) :: any
            local assistant = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)[1]
            test.eq(persisted.payload.refs.event_id, assistant.id)
            test.not_nil(persisted.stored[assistant.id], "record is stored before the hook runs")
            test.eq(persisted.stored[assistant.id].content, "Final answer")
            test.eq(persisted.payload.refs.message_id, "msg-user")
            test.eq(persisted.payload.refs.request_id, "req-1")
            test.eq(persisted.payload.refs.response_id, result.response_id)
            test.eq(persisted.payload.outcome.state, "completed")
            test.eq(phases[#phases].payload.phase, "after_persist")
            local after_step = test.not_nil(phase_named(phases, "after_step")) :: any
            test.is_nil(after_step.payload.refs.event_id, "after_step keeps its original refs")
        end)

        it("hands the tool round the name of the agent that made the calls", function()
            local agent = lifecycle_agent({ result = "", tool_calls = {
                { id = "call-1", name = "pack_document", arguments = "{}", registry_id = "app:pack_document" },
            } })
            agent.name = "Billing agent"
            local ctx = mock_ctx(agent)
            local result = assert(user_step(ctx))
            local op = assert((find_op(result.next_ops, consts.OP_TYPE.PROCESS_TOOLS)))
            test.eq(op.agent.name, "Billing agent")
        end)

        it("dispatches after_persist for a tool step before the tool round runs", function()
            local ctx, captured = mock_ctx(lifecycle_agent({ result = "", tool_calls = {
                { id = "call-1", name = "pack_document", arguments = "{}", registry_id = "app:pack_document" },
            } }))
            local phases = record_phases(captured)

            local result, err = user_step(ctx)

            test.is_nil(err)
            test.not_nil((find_op(result.next_ops, consts.OP_TYPE.PROCESS_TOOLS)))
            local persisted = test.not_nil(phase_named(phases, "after_persist")) :: any
            local assistant = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)[1]
            test.eq(persisted.payload.refs.event_id, assistant.id)
            test.eq(persisted.payload.outcome.state, "continues")
            local call = stored_of_type(captured, consts.MSG_TYPE.FUNCTION)[1]
            test.eq(persisted.stored[call.id].metadata.status, consts.FUNC_STATUS.PENDING,
                "the hook sees the stored intent, not a tool result")
        end)

        it("dispatches after_persist for a stored truncated response", function()
            local ctx, captured = mock_ctx(lifecycle_agent({ result = "partial reasoning", truncated = true,
                truncation_reason = "tool_calls" }))
            ctx.turn_state = {
                active = true,
                steps = 0,
                repeated_calls = 0,
                pending_inline_artifacts = {{ artifact_id = "pending-artifact" }},
            }
            local phases = record_phases(captured)

            local result, err = continue_step(ctx)

            test.is_nil(err)
            test.is_false(result.completed)
            local persisted = test.not_nil(phase_named(phases, "after_persist")) :: any
            local assistant = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)[1]
            test.eq(persisted.payload.refs.event_id, assistant.id)
            test.not_nil(persisted.stored[assistant.id])
            test.eq(persisted.payload.outcome.state, "continues")
            test.is_nil(assistant.metadata.presentation)
            test.eq(ctx.turn_state.pending_inline_artifacts[1].artifact_id, "pending-artifact")
        end)

        it("dispatches after_persist for retained text from a stopped response", function()
            local ctx, captured = mock_ctx(lifecycle_agent({result = "partial answer", stopped = true}))
            local phases = record_phases(captured)
            local result, err = user_step(ctx)
            test.is_nil(err)
            test.is_true(result.completed)
            local assistant = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)[1]
            test.not_nil(assistant)
            local persisted = test.not_nil(phase_named(phases, "after_persist")) :: any
            test.eq(persisted.payload.refs.event_id, assistant.id)
            test.not_nil(persisted.stored[assistant.id])
            test.eq(persisted.payload.outcome.state, "completed")
            test.eq(persisted.payload.outcome.reason, "stop_requested")
        end)

        it("does not dispatch after_persist when nothing is stored", function()
            local failures = {
                { label = "provider failure", result = nil, err = "provider failed" },
                { label = "empty response", result = { result = "" } },
                { label = "stopped without text", result = { stopped = true, result = "" } },
                { label = "truncated without text", result = { result = "", truncated = true,
                    truncation_reason = "tool_calls" } },
            }
            for _, case in ipairs(failures) do
                local ctx, captured = mock_ctx(lifecycle_agent(case.result, case.err))
                local phases = record_phases(captured)
                user_step(ctx)
                message_handlers._lifecycle_runtime = original_lifecycle
                test.is_nil(phase_named(phases, "after_persist"), case.label)
            end

            local ctx, captured = mock_ctx(lifecycle_agent({ result = "Final answer" }))
            ctx.writer.add_response = function() return nil, nil, "disk full" end
            local phases = record_phases(captured)
            local result, err = user_step(ctx)
            test.is_nil(result)
            test.eq(err, "disk full")
            test.is_nil(phase_named(phases, "after_persist"), "failed persistence")
        end)

        it("keeps the stored record and fails through the fatal path on a strict after_persist error", function()
            local ctx, captured = mock_ctx(lifecycle_agent({ result = "Final answer" }))
            record_phases(captured, { after_persist = "index unavailable" })

            local result, err = user_step(ctx)

            test.is_nil(result)
            test.eq(err, "index unavailable")
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.ASSISTANT), 1)
            test.eq(captured.message_errors[1].message, "index unavailable")
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.SYSTEM), 0, "the turn is not settled as an agent failure")
        end)

        it("keeps retained stopped text when its strict after_persist hook fails", function()
            local ctx, captured = mock_ctx(lifecycle_agent({result = "partial answer", stopped = true}))
            record_phases(captured, {after_persist = "index unavailable"})
            local result, err = user_step(ctx)
            test.is_nil(result)
            test.eq(err, "index unavailable")
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.ASSISTANT), 1)
            test.eq(captured.message_errors[1].message, "index unavailable")
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.SYSTEM), 0)
        end)

        it("reports a recall failure to lifecycle handlers and in the stored record", function()
            local ctx, captured = mock_ctx(lifecycle_agent({ result = "Final answer",
                memory_recall_error = "Memory recall failed: vector store offline" }))
            local phases = record_phases(captured)

            local _, err = user_step(ctx)

            test.is_nil(err)
            local assistant = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)[1]
            test.eq(assistant.metadata.memory_recall_error, "Memory recall failed: vector store offline")
            test.eq(phase_named(phases, "after_step").payload.outcome.memory_recall_error,
                "Memory recall failed: vector store offline")
            test.eq(phase_named(phases, "after_persist").payload.outcome.memory_recall_error,
                "Memory recall failed: vector store offline")
        end)

        it("keeps a recall failure on truncated and failed steps", function()
            local ctx, captured = mock_ctx(lifecycle_agent({ result = "partial", truncated = true,
                truncation_reason = "tool_calls", memory_recall_error = "Memory recall failed: offline" }))
            record_phases(captured)
            user_step(ctx)
            message_handlers._lifecycle_runtime = original_lifecycle
            test.eq(stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)[1].metadata.memory_recall_error,
                "Memory recall failed: offline")

            local failed_ctx, failed_captured = mock_ctx(lifecycle_agent(
                { memory_recall_error = "Memory recall failed: offline" }, "provider failed"))
            local phases = record_phases(failed_captured)
            local result, err = user_step(failed_ctx)
            test.is_nil(err)
            test.eq(result.failed, "provider failed")
            test.eq(phase_named(phases, "after_step").payload.outcome.memory_recall_error,
                "Memory recall failed: offline")
            test.eq(stored_of_type(failed_captured, consts.MSG_TYPE.SYSTEM)[1].metadata.memory_recall_error,
                "Memory recall failed: offline")
        end)
    end)

    describe("wrapped tool call persistence", function()
        it("classifies function, private, and delegation intents before execution", function()
            local agent = fake_agent(nil)
            agent.step = function()
                return { result = "", tool_calls = {
                    { id = "public", name = "one", arguments = "{}", registry_id = "app:one" },
                    { id = "private", name = "two", arguments = "{}", registry_id = "app:two" },
                    { id = "delegation", name = "three", arguments = "{}", registry_id = "app:delegate" }
                } }
            end
            local ctx, captured = mock_ctx(agent, { delegation_func_id = "app:delegate" })
            local original_new = tool_caller.new
            tool_caller.new = function()
                return {
                    set_tool_wrappers = function() end,
                    set_wrapper_context = function() end,
                    validate = function(_self, calls)
                        return {
                            public = { valid = true, registry_id = calls[1].registry_id },
                            private = { valid = true, registry_id = calls[2].registry_id,
                                meta = { private = true } },
                            delegation = { valid = true, registry_id = calls[3].registry_id }
                        }, nil
                    end
                }
            end
            local step, step_err = user_step(ctx)
            tool_caller.new = original_new
            test.is_nil(step_err)
            test.not_nil(step)
            local calls = captured.response_batches[1].calls
            test.eq(calls[1].type, consts.MSG_TYPE.FUNCTION)
            test.eq(calls[2].type, consts.MSG_TYPE.PRIVATE_FUNCTION)
            test.eq(calls[3].type, consts.MSG_TYPE.DELEGATION)
        end)

        it("stores every wrapped call with the assistant before execution", function()
            local agent = fake_agent(nil)
            agent.tool_wrappers = {{id = "test-wrapper"}}
            local ctx, captured = mock_ctx(agent)
            local original_new = tool_caller.new
            tool_caller.new = function()
                return {
                    set_strategy = function() end,
                    set_tool_wrappers = function() end,
                    set_wrapper_context = function() end,
                    validate = function(self, calls)
                        self.last_tool_calls = {calls[1], {
                            id = "wrapped-call", name = "wrapped_tool", arguments = "{}",
                            registry_id = "app:wrapped_tool"
                        }}
                        return {
                            ["call-1"] = {valid = true, name = calls[1].name, args = {},
                                registry_id = calls[1].registry_id},
                            ["wrapped-call"] = {valid = true, name = "wrapped_tool", args = {},
                                registry_id = "app:wrapped_tool"}
                        }, nil
                    end,
                    execute = function(_self, _context, validated)
                        return {
                            ["call-1"] = {result = "first", tool_call = validated["call-1"]},
                            ["wrapped-call"] = {result = "second", tool_call = validated["wrapped-call"]}
                        }
                    end
                }
            end
            local step, step_err = user_step(ctx)
            test.is_nil(step_err)
            test.eq(#captured.response_batches, 1)
            test.eq(#captured.response_batches[1].calls, 2)
            local op = find_op(step.next_ops, consts.OP_TYPE.PROCESS_TOOLS)
            test.not_nil(op)
            local processed, process_err = message_handlers.process_tools(ctx, op)
            tool_caller.new = original_new
            test.is_nil(process_err)
            test.not_nil(processed)
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.FUNCTION), 2)
        end)
    end)
    describe("tool errors as tables", function()
        it("preserves raised table fields for masking and replay", function()
            local ctx = mock_ctx(fake_agent(nil))
            local updates, events = {}, {}
            ctx.writer.update_message_meta = function(_self, _id, metadata)
                updates[#updates + 1] = metadata
                return true
            end
            ctx.upstream.send_message_update = function(_self, _id, kind, payload)
                if kind == consts.UPSTREAM_TYPES.FUNCTION_ERROR then events[#events + 1] = payload end
            end
            for _, raised in ipairs({
                { error = { message = "Record not found", code = 404 }, text = "Record not found" },
                { error = { code = "E_RAISED" }, text = json.encode({ code = "E_RAISED" }) },
                { error = { message = 404 }, text = json.encode({ message = 404 }) },
                { error = "Tool failed.", text = "Tool failed." },
                { error = 404, text = "404" },
            }) do
                local result = message_handlers.process_tools(ctx, {
                    tool_calls = {{ id = "call-1", name = "failing", arguments = "{}", registry_id = "app:failing" }},
                    call_message_ids = { ["call-1"] = "row-1" },
                    call_message_types = { ["call-1"] = consts.MSG_TYPE.FUNCTION },
                    validated_tools = { ["call-1"] = { valid = true, name = "failing", args = {}, registry_id = "app:failing" } },
                    caller = { set_strategy = function() end, execute = function(_self, _context, validated)
                        return { ["call-1"] = { error = raised.error, tool_call = validated["call-1"] } }
                    end },
                    agent = { id = "agent:documents", model = "model:test" },
                    message_id = "msg-user", request_id = "req-1",
                })
                test.not_nil(result)
                local expected = type(raised.error) == "table" and raised.error or raised.text
                test.eq(json.encode(updates[#updates].result), json.encode(expected), "storage keeps the error fields")
                test.eq(updates[#updates].model_error_text, raised.text, "replay keeps the original model text")
                test.eq((json.encode(events[#events].error)), (json.encode(expected)))
            end
        end)
    end)
    describe("checkpoint failure on a prompt that fits", function()
        local original_checkpoint = session_handlers.create_checkpoint
        after_each(function() session_handlers.create_checkpoint = original_checkpoint end)

        local function step_with(info: any): (any, any, any, any)
            local outcome = {}
            local agent = fake_agent(nil)
            agent.step = function(_self, builder, options)
                outcome.replacement, outcome.compact_err = options.checkpoint.compact(info)
                outcome.builder = builder
                return { result = "Answer." }
            end
            session_handlers.create_checkpoint = function() return nil, "summarizer unavailable" end
            local ctx, captured = mock_ctx(agent)
            local result, err = user_step(ctx)
            return outcome, result, err, captured
        end

        it("sends the current prompt when only the soft threshold was crossed", function()
            local outcome, result, err, captured = step_with({ estimated_prompt_tokens = 150000,
                requested_output_tokens = 4096, context_window = 200000 })
            test.is_nil(err)
            test.is_true(result.completed)
            test.is_nil(outcome.compact_err)
            test.eq(outcome.replacement, outcome.builder, "the prompt that already fits is sent")
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.ASSISTANT), 1)
        end)

        it("sends the current prompt when the model declares no window", function()
            local outcome = step_with({ estimated_prompt_tokens = 150000, requested_output_tokens = 4096 })
            test.is_nil(outcome.compact_err)
            test.eq(outcome.replacement, outcome.builder)
        end)

        it("fails when the prompt does not fit the window", function()
            local outcome = step_with({ estimated_prompt_tokens = 199000,
                requested_output_tokens = 4096, context_window = 200000 })
            test.is_nil(outcome.replacement)
            test.eq(outcome.compact_err, "summarizer unavailable")
        end)
    end)
    describe("behavior control settlement", function()
        it("finishes a queued cancellation without leaving a pending proposal", function()
            local agent = fake_agent()
            agent.bindings = { lifecycle = {} }
            message_handlers._lifecycle_runtime = { apply = function(_, payload)
                if payload.phase == "after_step" then
                    return { controls = {{ context = { session = { set = { must_not_apply = true } } } }} }
                end
                return {}
            end }
            local ctx, captured = mock_ctx(agent)
            local updates
            ctx.writer.update_meta = function(_, value) updates = value; return true end
            ctx.writer.set_context = function() error("cancelled proposals applied") end
            local step = user_step(ctx)
            local op = find_op(step.next_ops, consts.OP_TYPE.PROCESS_TOOLS)
            op.cancel_only = true
            local result, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.not_nil(result)
            test.eq(stored_of_type(captured, consts.MSG_TYPE.FUNCTION)[1].metadata.status, consts.FUNC_STATUS.CANCELLED)
            test.eq(stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)[1].metadata.behavior_control_state, "cancelled")
            test.is_false(updates.meta.behavior_controls_pending)
        end)

        it("treats a cancelled call consistently live and after recovery", function()
            local agent = fake_agent()
            agent.bindings = { lifecycle = {} }
            message_handlers._lifecycle_runtime = { apply = function(_, payload)
                if payload.phase == "after_step" then
                    return { controls = {{ context = { session = { set = { must_not_apply = true } } } }} }
                end
                return {}
            end }
            local ctx, captured = mock_ctx(agent)
            local writes = 0
            ctx.writer.set_context = function() writes = writes + 1; return true end
            local step, step_err = user_step(ctx)
            test.is_nil(step_err)
            local op = find_op(step.next_ops, consts.OP_TYPE.PROCESS_TOOLS)
            op.caller = { set_strategy = function() end, execute = function()
                return { ["call-1"] = { cancelled = true, tool_call = {
                    name = "pack_document", registry_id = "app:pack_document", meta = {},
                } } }
            end }
            local result, err = message_handlers.process_tools(ctx, op)
            message_handlers._lifecycle_runtime = nil
            test.is_nil(err)
            test.not_nil(result)
            test.eq(stored_of_type(captured, consts.MSG_TYPE.FUNCTION)[1].metadata.status, consts.FUNC_STATUS.CANCELLED)
            test.eq(writes, 0, "cancelled rounds cannot apply proposals live either")
        end)

        after_each(function() message_handlers._lifecycle_runtime = nil end)

        it("replays stored policies after settled outcomes without executing tools or taking another model step", function()
            local ctx = mock_ctx(fake_agent())
            local pending = true
            local round = { message_id = "round", metadata = {
                behavior_control_state = "pending", behavior_call_message_ids = { call = "tool-message" },
                behavior_controls = {{ context = { session = { set = { project = "persisted" } } } }},
            } }
            local status = consts.FUNC_STATUS.PENDING
            local writes, attempts = 0, 0
            ctx.reader.state = function() return { meta = { behavior_controls_pending = pending } } end
            ctx.reader.list_behavior_rounds = function()
                return round.metadata.behavior_control_state == "pending" and { round } or {}
            end
            ctx.reader.get_behavior_call = function() return { metadata = { status = status } } end
            ctx.writer.set_context = function(_, key, value)
                test.eq(key, "project")
                test.eq(value, "persisted")
                writes = writes + 1
                return true
            end
            ctx.writer.update_message_meta = function(_, _, metadata)
                attempts = attempts + 1
                if attempts == 1 then return nil, "completion write interrupted" end
                round.metadata.behavior_control_state = metadata.behavior_control_state
                return true
            end
            ctx.writer.update_meta = function() pending = false; return true end
            local recovered, err = message_handlers.recover_behavior_controls(ctx)
            test.is_nil(recovered)
            test.contains(tostring(err), "unsettled")
            test.eq(writes, 0)
            status = consts.FUNC_STATUS.ERROR
            recovered, err = message_handlers.recover_behavior_controls(ctx)
            test.is_nil(recovered)
            test.eq(err, "completion write interrupted")
            test.is_true(pending)
            recovered, err = message_handlers.recover_behavior_controls(ctx)
            test.is_nil(err)
            test.is_true(recovered)
            test.eq(writes, 2, "an interrupted completion marker permits idempotent replay")
            test.eq(round.metadata.behavior_control_state, "applied")
            test.is_false(pending)
            message_handlers.recover_behavior_controls(ctx)
            test.eq(writes, 2, "completed controls are not replayed again")
        end)

        it("does not replay proposals for an explicitly cancelled tool round", function()
            local ctx = mock_ctx(fake_agent())
            ctx.reader.state = function() return { meta = { behavior_controls_pending = true } } end
            ctx.reader.list_behavior_rounds = function()
                return {{ message_id = "round", metadata = {
                    behavior_call_message_ids = { call = "cancelled-call" },
                    behavior_controls = {{ context = { session = { set = { must_not_run = true } } } }},
                } }}
            end
            ctx.reader.get_behavior_call = function() return { metadata = { status = consts.FUNC_STATUS.CANCELLED } } end
            ctx.writer.set_context = function() error("cancelled policy applied") end
            local state
            ctx.writer.update_message_meta = function(_, _, metadata) state = metadata.behavior_control_state; return true end
            local recovered, err = message_handlers.recover_behavior_controls(ctx)
            test.is_nil(err)
            test.is_true(recovered)
            test.eq(state, "cancelled")
        end)

        it("refuses recovery when a persisted call has no recognized settlement status", function()
            for _, metadata in ipairs({ {}, { status = "running" }, { status = "unknown" } }) do
                local ctx = mock_ctx(fake_agent())
                ctx.reader.state = function() return { meta = { behavior_controls_pending = true } } end
                ctx.reader.list_behavior_rounds = function()
                    return {{ message_id = "round", metadata = {
                        behavior_call_message_ids = { call = "tool-message" },
                        behavior_controls = {{ context = { session = { set = { must_not_run = true } } } }},
                    } }}
                end
                ctx.reader.get_behavior_call = function() return { metadata = metadata } end
                ctx.writer.set_context = function() error("unsettled policy applied") end
                ctx.writer.update_message_meta = function() error("unsettled policy completed") end
                local recovered, err = message_handlers.recover_behavior_controls(ctx)
                test.is_nil(recovered)
                test.contains(tostring(err), "unsettled")
            end
        end)

        it("applies policy context only after every tool outcome is recorded", function()
            local agent = fake_agent()
            agent.bindings = { lifecycle = {} }
            message_handlers._lifecycle_runtime = {
                apply = function(_bindings, payload)
                    if payload.phase == "after_step" then
                        return { controls = {{ context = { session = { set = { policy_seen = true } } } }} }
                    end
                    return {}
                end,
            }
            local ctx, captured = mock_ctx(agent)
            local context_writes = 0
            ctx.writer.set_context = function(_self, key, value)
                local calls = stored_of_type(captured, consts.MSG_TYPE.FUNCTION)
                test.eq(#calls, 1)
                test.eq(calls[1].metadata.status, consts.FUNC_STATUS.ERROR)
                test.eq(key, "policy_seen")
                test.is_true(value)
                context_writes = context_writes + 1
                return true
            end
            local result, err = user_step(ctx)
            test.is_nil(err)
            test.eq(context_writes, 0)
            local op = find_op(result.next_ops, consts.OP_TYPE.PROCESS_TOOLS)
            op.caller = {
                set_strategy = function() end,
                execute = function()
                    return { ["call-1"] = { error = "expected failure", tool_call = {
                        name = "pack_document", registry_id = "app:pack_document", meta = {},
                    } } }
                end,
            }
            local processed, process_err = message_handlers.process_tools(ctx, op)
            test.is_nil(process_err)
            test.not_nil(processed)
            test.eq(context_writes, 1)
        end)

        it("records a text answer before controls and does not schedule another model step", function()
            local agent = fake_agent()
            agent.bindings = { lifecycle = {} }
            agent.step = function() return { result = "done" } end
            message_handlers._lifecycle_runtime = {
                apply = function(_bindings, payload)
                    if payload.phase == "after_step" then
                        return { controls = {{ context = { session = { set = { policy_seen = true } } } }} }
                    end
                    return {}
                end,
            }
            local ctx, captured = mock_ctx(agent)
            local writes = 0
            ctx.writer.set_context = function()
                test.eq(#captured.assistant_ids, 1)
                writes = writes + 1
                return true
            end
            local result, err = user_step(ctx)
            test.is_nil(err)
            test.eq(writes, 1)
            test.is_nil((find_op(result.next_ops, consts.OP_TYPE.AGENT_CONTINUE)))
            test.is_nil((find_op(result.next_ops, consts.OP_TYPE.PROCESS_TOOLS)))
        end)

        it("captures the post-control provider for compaction after a final text answer", function()
            local agent = fake_agent()
            agent.bindings = { lifecycle = {} }
            agent.agent_options.checkpoint = { enabled = false }
            agent.step = function() return { result = "done" } end
            local next_agent = fake_agent()
            next_agent.model = "model:next"
            next_agent.agent_options.checkpoint = { function_id = "app:next_checkpoint" }
            message_handlers._lifecycle_runtime = {
                apply = function(_bindings, payload)
                    if payload.phase == "after_step" then
                        return { controls = {{ config = { model = "model:next" }, memory = { compact = true } }} }
                    end
                    return {}
                end,
            }
            local ctx, captured = mock_ctx(agent)
            local active, requested = agent, false
            ctx.agent_ctx.get_current_agent = function() return active end
            ctx.agent_ctx.switch_to_model = function() active = next_agent; return true end
            ctx.writer.set_context = function(_, key)
                test.eq(#captured.assistant_ids, 1)
                test.eq(key, consts.CONTEXT_KEYS.CHECKPOINT_REQUESTED)
                requested = true
                return true
            end
            ctx.reader.get_context = function(_, key)
                return key == consts.CONTEXT_KEYS.CHECKPOINT_REQUESTED and requested or nil
            end
            local result, err = user_step(ctx)
            test.is_nil(err)
            test.is_nil((find_op(result.next_ops, consts.OP_TYPE.AGENT_CONTINUE)))
            local check = find_op(result.next_ops, consts.OP_TYPE.CHECK_BACKGROUND_TRIGGERS)
            test.not_nil(check)
            test.eq(check.agent.model, "model:next")
            test.eq(check.agent_options.checkpoint.function_id, "app:next_checkpoint")
            local triggered, trigger_err = session_handlers.check_background_triggers(ctx, check)
            test.is_nil(trigger_err)
            test.is_true(triggered.checkpoint_triggered)
        end)
    end)

    describe("inline artifact presentation", function()
        it("does not accept presentation refs supplied in agent metadata", function()
            local agent = fake_agent(nil)
            agent.step = function()
                return {
                    result = "An ordinary answer.",
                    metadata = {
                        presentation = { artifact_refs = {{ artifact_id = "foreign-artifact" }} },
                        provider_marker = "retained",
                    },
                }
            end
            local ctx, captured = mock_ctx(agent)

            local result, err = user_step(ctx)

            test.is_nil(err)
            test.is_true(result.completed)
            local answer = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)[1]
            test.is_nil(answer.metadata.presentation)
            test.eq(answer.metadata.provider_marker, "retained")
            test.is_nil(captured.message_updates[#captured.message_updates].payload.presentation)
        end)

        it("persists and publishes server-owned refs when the model omits its inline tag", function()
            local agent = fake_agent(nil)
            local steps = 0
            local ctx, captured = mock_ctx(agent)
            local expected_tag = nil
            ctx.writer.create_artifact = function() return true end
            local function stored_rows()
                local rows = {}
                for _, row in ipairs(captured.stored) do
                    table.insert(rows, {
                        message_id = row.id,
                        type = row.type,
                        data = row.content,
                        metadata = row.metadata,
                    })
                end
                return rows, nil
            end
            ctx.reader.messages = function()
                return { from_checkpoint = function(self) return self end, all = stored_rows }
            end

            agent.step = function(_self, builder)
                steps = steps + 1
                if steps == 1 then
                    return { result = "", tool_calls = {{
                        id = "create-chart", name = "CreateArtifact", arguments = "{}",
                        registry_id = "kickside.agents.traits:create_artifact",
                    }} }
                end
                local found_instruction = false
                for _, message in ipairs(builder:get_messages()) do
                    if message.role == "developer" and message.content and message.content[1]
                        and message.content[1].text and message.content[1].text:find(expected_tag, 1, true) then
                        found_instruction = true
                    end
                end
                test.is_true(found_instruction,
                    "the next same-turn model request must include the generated artifact tag instruction")
                return { result = "Here are the observations." }
            end

            local original_new = tool_caller.new
            tool_caller.new = function()
                return {
                    set_tool_wrappers = function() end,
                    set_wrapper_context = function() end,
                    set_strategy = function() end,
                    validate = function(_self, calls)
                        return { [calls[1].id] = {
                            valid = true, name = calls[1].name, args = {}, registry_id = calls[1].registry_id,
                        } }, nil
                    end,
                    execute = function(_self, _context, tools)
                        local call = tools["create-chart"]
                        return { ["create-chart"] = { tool_call = call, result = {
                            success = true,
                            _control = { artifacts = {{
                                title = "Quarterly chart", content = "<svg></svg>", instructions = true,
                            }} },
                        } } }
                    end,
                }
            end

            local ok, failure = pcall(function()
                local first, first_err = user_step(ctx)
                test.is_nil(first_err)
                local tool_op = find_op(first.next_ops, consts.OP_TYPE.PROCESS_TOOLS)
                test.not_nil(tool_op)

                local settled, settle_err = message_handlers.process_tools(ctx, tool_op)
                test.is_nil(settle_err)
                expected_tag = '<artifact id="' .. ctx.turn_state.pending_inline_artifacts[1].artifact_id .. '"/>'

                -- A concurrently announced standalone artifact must not consume
                -- or duplicate the inline references owned by this tool round.
                local pending = ctx.turn_state.pending_inline_artifacts
                session.reference_artifact(ctx, { artifact_id = "live-standalone", request_id = "live-ref" })
                test.eq(ctx.turn_state.pending_inline_artifacts, pending)
                local standalone = stored_of_type(captured, consts.MSG_TYPE.ARTIFACT)
                test.eq(#standalone, 1)
                test.eq(standalone[1].metadata.artifact_id, "live-standalone")

                local continuation = find_op(settled.next_ops, consts.OP_TYPE.AGENT_CONTINUE)
                test.not_nil(continuation)
                local final, final_err = message_handlers.agent_continue(ctx, continuation)
                test.is_nil(final_err)
                test.is_true(final.completed)
                test.eq(captured.response_batches[2].content, "Here are the observations.")
                local answer = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)[2]
                test.eq(#answer.metadata.presentation.artifact_refs, 1)
                test.eq(answer.metadata.presentation.artifact_refs[1].artifact_id,
                    expected_tag:match('id="([^"]+)"'))
                test.is_nil(ctx.turn_state.pending_inline_artifacts)
                local last_update = captured.message_updates[#captured.message_updates]
                test.eq(last_update.type, consts.UPSTREAM_TYPES.CONTENT)
                test.eq(last_update.payload.content, captured.response_batches[2].content)
                test.eq(last_update.payload.presentation, answer.metadata.presentation)
            end)
            tool_caller.new = original_new
            test.is_true(ok, tostring(failure))
        end)

        it("keeps authored placement in the model body and supplies the same ref for renderer deduplication", function()
            local agent = fake_agent(nil)
            local ctx, captured = mock_ctx(agent)
            local tag = '<artifact id="artifact-1"/>'
            ctx.turn_state = {
                active = true,
                steps = 0,
                repeated_calls = 0,
                pending_inline_artifacts = {{ artifact_id = "artifact-1" }},
            }
            agent.step = function()
                return {
                    result = "The chart is below.\n\n" .. tag,
                    metadata = { presentation = { artifact_refs = {{ artifact_id = "foreign-artifact" }} } },
                }
            end

            local result, err = continue_step(ctx)

            test.is_nil(err)
            test.is_true(result.completed)
            test.eq(captured.response_batches[1].content, "The chart is below.\n\n" .. tag)
            test.eq(captured.response_batches[1].calls[1], nil)
            local answer = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)[1]
            test.eq(answer.metadata.presentation.artifact_refs[1].artifact_id, "artifact-1")
            test.eq(captured.message_updates[#captured.message_updates].payload.presentation,
                answer.metadata.presentation)
            test.is_nil(ctx.turn_state.pending_inline_artifacts)
        end)

        it("does not put fallback markup inside an unterminated Markdown fence", function()
            local agent = fake_agent(nil)
            local ctx, captured = mock_ctx(agent)
            -- Markdown parsers render every later line as code until a closing
            -- fence. A text-appended tag would therefore be escaped and hidden.
            local body = "```html\n<artifact id=\"artifact-1\"/>\nmodel stopped here"
            ctx.turn_state = {
                active = true, steps = 0, repeated_calls = 0,
                pending_inline_artifacts = {{ artifact_id = "artifact-1" }},
            }
            agent.step = function() return { result = body, finish_reason = "stop" } end

            local result, err = continue_step(ctx)

            test.is_nil(err)
            test.is_true(result.completed)
            -- The presentation owner receives the reference separately and can
            -- mount it after Markdown, outside this still-open fence.
            test.eq(captured.response_batches[1].content, body)
            local answer = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)[1]
            test.eq(answer.metadata.presentation.artifact_refs[1].artifact_id, "artifact-1")
            test.is_nil(ctx.turn_state.pending_inline_artifacts)
        end)

        it("publishes each pending artifact once in creation order", function()
            local agent = fake_agent(nil)
            local ctx, captured = mock_ctx(agent)
            ctx.turn_state = {
                active = true,
                steps = 0,
                repeated_calls = 0,
                pending_inline_artifacts = {{ artifact_id = "artifact-1" }, { artifact_id = "artifact-2" }},
            }
            agent.step = function() return { result = "Both charts are ready." } end

            local result, err = continue_step(ctx)

            test.is_nil(err)
            test.is_true(result.completed)
            test.eq(captured.response_batches[1].content, "Both charts are ready.")
            local refs = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)[1].metadata.presentation.artifact_refs
            test.eq(refs[1].artifact_id, "artifact-1")
            test.eq(refs[2].artifact_id, "artifact-2")
            test.is_nil(ctx.turn_state.pending_inline_artifacts)
        end)

        it("delivers refs even when a terminal model reply has no body", function()
            local agent = fake_agent(nil)
            local ctx, captured = mock_ctx(agent)
            ctx.turn_state = {
                active = true, steps = 0, repeated_calls = 0,
                pending_inline_artifacts = {{ artifact_id = "artifact-1" }},
            }
            agent.step = function() return { result = "" } end

            local result, err = continue_step(ctx)

            test.is_nil(err)
            test.is_true(result.completed)
            local answer = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)[1]
            test.eq(answer.content, "")
            test.eq(answer.metadata.presentation.artifact_refs[1].artifact_id, "artifact-1")
            local update = captured.message_updates[#captured.message_updates]
            test.eq(update.type, consts.UPSTREAM_TYPES.CONTENT)
            test.eq(update.payload.content, "")
            test.eq(update.payload.presentation, answer.metadata.presentation)
        end)

        it("holds fallback delivery until the terminal response after a tool round", function()
            local agent = fake_agent(nil)
            local ctx, captured = mock_ctx(agent)
            local tag = '<artifact id="artifact-1"/>'
            ctx.turn_state = {
                active = true,
                steps = 0,
                repeated_calls = 0,
                pending_inline_artifacts = {{ artifact_id = "artifact-1" }},
            }
            local steps = 0
            agent.step = function()
                steps = steps + 1
                if steps == 1 then
                    return { result = "I created it here: " .. tag, tool_calls = {{
                        id = "follow-up", name = "Lookup", arguments = "{}", registry_id = "app:lookup",
                    }} }
                end
                return { result = "The follow-up is complete." }
            end

            local original_new = tool_caller.new
            tool_caller.new = function()
                return {
                    set_tool_wrappers = function() end,
                    set_wrapper_context = function() end,
                    set_strategy = function() end,
                    validate = function(_self, calls)
                        return { [calls[1].id] = {
                            valid = true, name = calls[1].name, args = {}, registry_id = calls[1].registry_id,
                        } }, nil
                    end,
                    execute = function(_self, _context, tools)
                        return { ["follow-up"] = { tool_call = tools["follow-up"], result = "done" } }
                    end,
                }
            end

            local ok, failure = pcall(function()
                local first, first_err = continue_step(ctx)
                test.is_nil(first_err)
                test.eq(captured.response_batches[1].content, "I created it here: " .. tag)
                test.not_nil(ctx.turn_state.pending_inline_artifacts)

                local tool_op = find_op(first.next_ops, consts.OP_TYPE.PROCESS_TOOLS)
                local settled, settle_err = message_handlers.process_tools(ctx, tool_op)
                test.is_nil(settle_err)
                local continuation = find_op(settled.next_ops, consts.OP_TYPE.AGENT_CONTINUE)
                local final, final_err = message_handlers.agent_continue(ctx, continuation)
                test.is_nil(final_err)
                test.is_true(final.completed)
                test.eq(captured.response_batches[2].content, "The follow-up is complete.")
                local answers = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)
                test.is_nil(answers[1].metadata.presentation)
                test.eq(answers[2].metadata.presentation.artifact_refs[1].artifact_id, "artifact-1")
            end)
            tool_caller.new = original_new
            test.is_true(ok, tostring(failure))
        end)

        it("does not carry an interrupted turn's artifact into a new user turn", function()
            local agent = fake_agent(nil)
            local ctx, captured = mock_ctx(agent)
            ctx.turn_state = {
                active = true,
                steps = 1,
                repeated_calls = 0,
                pending_inline_artifacts = {{ artifact_id = "old-artifact" }},
            }
            agent.step = function() return { result = "A new answer." } end

            ctx.stop_requested = true
            local finished, finish_err = message_handlers.finish_turn(ctx)
            test.is_nil(finish_err)
            test.is_true(finished.completed)
            ctx.stop_requested = false

            local result, err = message_handlers.agent_step(ctx, {
                message_id = "new-user-message", request_id = "new-request", from_user = true,
            })

            test.is_nil(err)
            test.is_true(result.completed)
            test.eq(captured.response_batches[1].content, "A new answer.")
            test.is_nil(ctx.turn_state.pending_inline_artifacts)
        end)

        it("holds presentation refs across a truncated response", function()
            local agent = fake_agent(nil)
            local ctx, captured = mock_ctx(agent)
            local tag = '<artifact id="artifact-1"/>'
            ctx.turn_state = {
                active = true,
                steps = 0,
                repeated_calls = 0,
                pending_inline_artifacts = {{ artifact_id = "artifact-1" }},
            }
            local steps = 0
            agent.step = function()
                steps = steps + 1
                if steps == 1 then return { result = "Partial: " .. tag, truncated = true } end
                return { result = "Completed after retry." }
            end

            local partial, partial_err = continue_step(ctx)
            test.is_nil(partial_err)
            test.not_nil(ctx.turn_state.pending_inline_artifacts)
            test.eq(stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)[1].content, "Partial: " .. tag)

            local retry = find_op(partial.next_ops, consts.OP_TYPE.AGENT_STEP)
            local final, final_err = message_handlers.agent_step(ctx, retry)
            test.is_nil(final_err)
            test.is_true(final.completed)
            test.eq(captured.response_batches[2].content, "Completed after retry.")
            local answers = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)
            test.is_nil(answers[1].metadata.presentation)
            test.eq(answers[2].metadata.presentation.artifact_refs[1].artifact_id, "artifact-1")
        end)
    end)

    describe("truncated reply delivery", function()
        it("announces a truncated reply with its stored date", function()
            local agent = fake_agent(nil)
            agent.step = function() return { result = "Partial answer", truncated = true, tool_calls = {} } end
            local ctx = mock_ctx(agent)
            local stored_date = "2026-09-30T20:27:19.007000000+02:00"
            local add_response = ctx.writer.add_response
            ctx.writer.add_response = function(self, ...)
                local id, ids, add_err = add_response(self, ...)
                return id, ids, add_err, stored_date
            end
            local content = nil
            ctx.upstream.send_message_update = function(_self, _id, kind, payload)
                if kind == consts.UPSTREAM_TYPES.CONTENT then content = payload end
            end

            local _, err = user_step(ctx)

            test.is_nil(err)
            test.not_nil(content)
            test.eq((content :: any).content, "Partial answer")
            test.eq((content :: any).date, stored_date)
        end)
    end)

    describe("checkpoint trigger inside a tool loop", function()
        it("queues the background trigger check on the first step of a user turn, anchored on the user's message", function()
            local ctx = mock_ctx(fake_agent(PROMPT_TOKENS_OVER_THRESHOLD))

            local result, err = user_step(ctx)

            test.is_nil(err)
            test.not_nil(result)
            test.not_nil((find_op(result.next_ops, consts.OP_TYPE.PROCESS_TOOLS)))

            local trigger = find_op(result.next_ops, consts.OP_TYPE.CHECK_BACKGROUND_TRIGGERS)
            test.not_nil(trigger, "first step of a user turn must schedule the background trigger check")
            test.eq(trigger.tokens.prompt_tokens, PROMPT_TOKENS_OVER_THRESHOLD)
            test.eq(trigger.message_id, "msg-user")
            test.eq(trigger.checkpoint_anchor_id, "msg-user",
                "a checkpoint taken on the user's step keeps the user's message verbatim in the window")
        end)

        it("queues the background trigger check on a continuation step, anchored on that step's assistant message", function()
            local ctx, captured = mock_ctx(fake_agent(PROMPT_TOKENS_OVER_THRESHOLD))

            -- This is the op process_tools queues after every tool round.
            local result, err = continue_step(ctx)

            test.is_nil(err)
            test.not_nil(result)
            test.not_nil(find_op(result.next_ops, consts.OP_TYPE.PROCESS_TOOLS),
                "the model asked for another tool, so the loop continues")

            local trigger = find_op(result.next_ops, consts.OP_TYPE.CHECK_BACKGROUND_TRIGGERS)
            test.not_nil(trigger,
                "a continuation step reported " .. tostring(PROMPT_TOKENS_OVER_THRESHOLD)
                    .. " prompt tokens against a threshold of " .. tostring(THRESHOLD)
                    .. " and scheduled no background trigger check; a tool loop can never checkpoint")
            test.eq(trigger.message_id, "msg-user")
            test.eq(trigger.tokens.prompt_tokens, PROMPT_TOKENS_OVER_THRESHOLD)

            test.eq(#captured.assistant_ids, 1)
            test.eq(trigger.checkpoint_anchor_id, captured.assistant_ids[1],
                "a mid-turn checkpoint anchors on the step's own assistant message, so the window after it holds only the latest action")
        end)

        it("queues the trigger check ahead of the tool round so the checkpoint lands before the next step", function()
            local ctx = mock_ctx(fake_agent(PROMPT_TOKENS_OVER_THRESHOLD))

            local result, err = continue_step(ctx)
            test.is_nil(err)

            local _, check_index = find_op(result.next_ops, consts.OP_TYPE.CHECK_BACKGROUND_TRIGGERS)
            local _, tools_index = find_op(result.next_ops, consts.OP_TYPE.PROCESS_TOOLS)
            test.not_nil(check_index)
            test.not_nil(tools_index)
            test.lt(check_index, tools_index,
                "queued after the tool round, the checkpoint would run after the next agent step and that step would trigger another one")
        end)

        it("does not queue the trigger check when the step reports no usage", function()
            local ctx = mock_ctx(fake_agent(nil))

            local result, err = continue_step(ctx)
            test.is_nil(err)
            test.is_nil((find_op(result.next_ops, consts.OP_TYPE.CHECK_BACKGROUND_TRIGGERS)))
            test.not_nil((find_op(result.next_ops, consts.OP_TYPE.PROCESS_TOOLS)))
        end)

        it("leads to a checkpoint anchored on the continuation step once it crosses the token threshold", function()
            local ctx, captured = mock_ctx(fake_agent(PROMPT_TOKENS_OVER_THRESHOLD))

            local step_result, step_err = continue_step(ctx)
            test.is_nil(step_err)

            local trigger = find_op(step_result.next_ops, consts.OP_TYPE.CHECK_BACKGROUND_TRIGGERS)
            test.not_nil(trigger, "continuation step must schedule the background trigger check")

            local check_result, check_err = session_handlers.check_background_triggers(ctx, trigger)
            test.is_nil(check_err)
            test.not_nil(check_result)
            test.is_true(check_result.checkpoint_triggered == true,
                "prompt tokens above the threshold must schedule CREATE_CHECKPOINT")

            local checkpoint = find_op(check_result.next_ops, consts.OP_TYPE.CREATE_CHECKPOINT)
            test.not_nil(checkpoint)
            test.eq(checkpoint.checkpoint_id, captured.assistant_ids[1])
            test.eq(checkpoint.message_id, captured.assistant_ids[1])
            test.eq(checkpoint.trigger_tokens, PROMPT_TOKENS_OVER_THRESHOLD)
        end)

        it("checks cached context throughout a long tool loop before admitting the next step", function()
            local steps = 0
            local checks = 0
            local checkpoints: {{trigger_tokens: number, checkpoint_id: string, message_id: string}} = {}
            local events = {}
            local agent = fake_agent(nil)
            agent.step = function()
                steps = steps + 1
                table.insert(events, "step:" .. tostring(steps))
                if steps == 23 then return { result = "done" } end
                local context_tokens = 58000 + steps * 2000
                return {
                    result = "",
                    tokens = {
                        prompt_tokens = 20,
                        cache_read_tokens = context_tokens - 40,
                        cache_write_tokens = 20,
                        context_tokens = context_tokens,
                    },
                    tool_calls = {{ id = "call-" .. tostring(steps), name = "pack_document",
                        arguments = { round = steps }, registry_id = "app:pack_document" }},
                }
            end
            local ctx, captured = mock_ctx(agent)
            local bus = command_bus.new(ctx)
            ctx.queue_empty_callback = function() bus:stop() end
            local original_new = tool_caller.new
            tool_caller.new = function()
                return {
                    set_strategy = function() end,
                    set_tool_wrappers = function() end,
                    set_wrapper_context = function() end,
                    validate = function(_self, calls)
                        local call = calls[1]
                        return { [call.id] = { valid = true, name = call.name,
                            args = call.arguments, registry_id = call.registry_id } }, nil
                    end,
                    execute = function(_self, _context, tools)
                        table.insert(events, "tools:" .. tostring(steps))
                        local id = "call-" .. tostring(steps)
                        return { [id] = { result = "done", tool_call = tools[id] } }
                    end,
                }
            end
            bus:mount_op_handler(consts.OP_TYPE.AGENT_STEP, message_handlers.agent_step)
            bus:mount_op_handler(consts.OP_TYPE.AGENT_CONTINUE, message_handlers.agent_continue)
            bus:mount_op_handler(consts.OP_TYPE.PROCESS_TOOLS, message_handlers.process_tools)
            bus:mount_op_handler(consts.OP_TYPE.CHECK_BACKGROUND_TRIGGERS, function(context, op)
                checks = checks + 1
                return session_handlers.check_background_triggers(context, op)
            end)
            bus:mount_op_handler(consts.OP_TYPE.CREATE_CHECKPOINT, function(_context, op)
                table.insert(checkpoints, op)
                table.insert(events, "checkpoint:" .. tostring(steps))
                return { completed = true }
            end)
            bus:queue_op({ type = consts.OP_TYPE.AGENT_STEP,
                message_id = "msg-user", request_id = "req-1", from_user = true })
            local ok, err = bus:run()
            tool_caller.new = original_new

            test.is_nil(err)
            test.is_true(ok)
            test.eq(steps, 23)
            test.eq(checks, 22)
            test.eq(#checkpoints, 1, "uncached input stays at 20 while context crosses the threshold")
            test.eq(checkpoints[1].trigger_tokens, 102000)
            test.eq(checkpoints[1].checkpoint_id, captured.assistant_ids[22])
            test.eq(checkpoints[1].message_id, captured.assistant_ids[22])
            test.eq(events[#events - 3], "step:22")
            test.eq(events[#events - 2], "checkpoint:22")
            test.eq(events[#events - 1], "tools:22")
            test.eq(events[#events], "step:23")
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.FUNCTION), 22)
        end)
    end)

    describe("turn loop guards", function()
        it("stops identical repeated failed actions at the tighter default failed-repeat limit instead of 50", function()
            local ctx, captured = mock_ctx(fake_agent(nil))
            user_step(ctx)
            test.eq(consts.DEFAULTS.MAX_REPEATED_FAILED_TOOL_CALLS, 5)
            test.eq(consts.DEFAULTS.MAX_REPEATED_TOOL_CALLS, 50)
            for index = 1, consts.DEFAULTS.MAX_REPEATED_FAILED_TOOL_CALLS do
                message_handlers.note_tool_round(ctx, { ["call-" .. index] = {
                    error = "temporarily unavailable", tool_call = { name = "lookup", args = {} },
                } })
                if index < consts.DEFAULTS.MAX_REPEATED_FAILED_TOOL_CALLS then
                    test.is_nil(continue_step(ctx).stopped)
                end
            end
            local stopped = continue_step(ctx)
            test.eq(stopped.stopped, "repeated_tool_calls")
            test.eq(#stopped.next_ops, 0)
            local system_rows = stored_of_type(captured, consts.MSG_TYPE.SYSTEM)
            local dev_rows = stored_of_type(captured, consts.MSG_TYPE.DEVELOPER)
            test.eq(#system_rows, 1)
            test.eq(#dev_rows, 1)
            test.eq(system_rows[1].metadata.reason, "repeated_tool_calls")
            test.contains(system_rows[1].content, "same failed action repeated 5 rounds without successful progress (limit 5)")
            test.contains(dev_rows[1].content, "same failed action repeated 5 rounds without successful progress (limit 5)")
            test.eq(#captured.session_errors, 1)
            test.eq(captured.session_errors[1].code, "turn_limit_reached")
            test.contains(captured.session_errors[1].message, "limit 5")
        end)

        it("keeps the higher default repeat limit (50) for identical non-failing tool rounds", function()
            local ctx, captured = mock_ctx(fake_agent(nil))
            user_step(ctx)
            for index = 1, consts.DEFAULTS.MAX_REPEATED_TOOL_CALLS do
                message_handlers.note_tool_round(ctx, { ["call-" .. index] = {
                    result = { status = "pending", poll = index }, tool_call = { name = "poll_job", args = { id = "job-1" } },
                } })
                if index < consts.DEFAULTS.MAX_REPEATED_TOOL_CALLS then
                    test.is_nil(continue_step(ctx).stopped)
                end
            end
            local stopped = continue_step(ctx)
            test.eq(stopped.stopped, "repeated_tool_calls")
            local system_rows = stored_of_type(captured, consts.MSG_TYPE.SYSTEM)
            test.eq(#system_rows, 1)
            test.contains(system_rows[1].content, "50 times in a row")
            test.contains(system_rows[1].content, "limit 50")
        end)

        it("supports max_repeated_failed_tool_calls and agent_options overrides and 0-disables semantics", function()
            -- Session config override caps failed repeats at 2 without lowering non-failing cap.
            local ctx1 = mock_ctx(fake_agent(nil), { max_repeated_failed_tool_calls = 2 })
            user_step(ctx1)
            message_handlers.note_tool_round(ctx1, { a = { error = "boom", tool_call = { name = "lookup", args = { k = 1 } } } })
            test.is_nil(continue_step(ctx1).stopped)
            message_handlers.note_tool_round(ctx1, { b = { error = "boom", tool_call = { name = "lookup", args = { k = 1 } } } })
            test.eq(continue_step(ctx1).stopped, "repeated_tool_calls")

            -- agent_options.loop.max_repeated_failed_calls overrides session config.
            local agent2 = fake_agent(nil)
            agent2.agent_options = { loop = { max_repeated_failed_calls = 3 } }
            local ctx2 = mock_ctx(agent2, { max_repeated_failed_tool_calls = 10 })
            user_step(ctx2)
            for i = 1, 3 do
                message_handlers.note_tool_round(ctx2, { ["c-" .. i] = { error = "boom", tool_call = { name = "lookup", args = { k = 2 } } } })
                if i < 3 then test.is_nil(continue_step(ctx2).stopped) end
            end
            test.eq(continue_step(ctx2).stopped, "repeated_tool_calls")

            -- max_repeated_tool_calls = 0 disables failed-repeat cap when failed cap is unset.
            local ctx3 = mock_ctx(fake_agent(nil), { max_repeated_tool_calls = 0 })
            user_step(ctx3)
            for i = 1, 8 do
                message_handlers.note_tool_round(ctx3, { ["c-" .. i] = { error = "boom", tool_call = { name = "lookup", args = { k = 3 } } } })
                test.is_nil(continue_step(ctx3).stopped)
            end

            -- Explicit max_repeated_failed_tool_calls still enforces failed cap even when max_repeated_tool_calls = 0.
            local ctx4 = mock_ctx(fake_agent(nil), { max_repeated_tool_calls = 0, max_repeated_failed_tool_calls = 2 })
            user_step(ctx4)
            message_handlers.note_tool_round(ctx4, { a = { error = "boom", tool_call = { name = "lookup", args = { k = 4 } } } })
            test.is_nil(continue_step(ctx4).stopped)
            message_handlers.note_tool_round(ctx4, { b = { error = "boom", tool_call = { name = "lookup", args = { k = 4 } } } })
            test.eq(continue_step(ctx4).stopped, "repeated_tool_calls")

            -- Explicit max_repeated_failed_tool_calls = 0 disables the tighter failed-action cap.
            local ctx5 = mock_ctx(fake_agent(nil), { max_repeated_failed_tool_calls = 0 })
            user_step(ctx5)
            for i = 1, 7 do
                message_handlers.note_tool_round(ctx5, {
                    bad = { error = "boom", tool_call = { name = "lookup", args = { k = 5 } } },
                    ok = { result = "ok", tool_call = { name = "ping", args = { nonce = i } } },
                })
                test.is_nil(continue_step(ctx5).stopped)
            end
        end)

        it("treats different malformed raw_arguments strings as distinct actions even when parsed args are empty tables", function()
            local ctx = mock_ctx(fake_agent(nil))
            user_step(ctx)
            -- Varying malformed raw_arguments strings must NOT trip the identical-content failure guard.
            for index = 1, 8 do
                local raw = '{"action":"describe","attempt":' .. tostring(index)
                local repeats = message_handlers.note_tool_round(ctx, { ["call-" .. index] = {
                    error = "Failed to parse arguments: jsontext: unexpected EOF",
                    tool_call = {
                        name = "Capabilities",
                        registry_id = "app:capabilities",
                        args = {},
                        raw_arguments = raw,
                        arguments_error = "jsontext: unexpected EOF",
                        valid = false,
                    },
                } })
                test.eq(repeats, 1)
                test.eq(ctx.turn_state.failed_repeats, 1)
                test.is_nil(continue_step(ctx).stopped)
            end

            -- Repeating the EXACT SAME malformed raw_arguments string MUST increment failed_repeats and trip at 5.
            local identical_raw = '{"action":"describe","capability":"workspace.files","include_schema":tru'
            for index = 1, consts.DEFAULTS.MAX_REPEATED_FAILED_TOOL_CALLS do
                local repeats = message_handlers.note_tool_round(ctx, { ["same-" .. index] = {
                    error = "Failed to parse arguments: jsontext: unexpected EOF after offset 73",
                    tool_call = {
                        name = "Capabilities",
                        registry_id = "app:capabilities",
                        args = {},
                        raw_arguments = identical_raw,
                        arguments_error = "jsontext: unexpected EOF after offset 73",
                        valid = false,
                    },
                } })
                test.eq(repeats, index)
                test.eq(ctx.turn_state.failed_repeats, index)
                if index < consts.DEFAULTS.MAX_REPEATED_FAILED_TOOL_CALLS then
                    test.is_nil(continue_step(ctx).stopped)
                end
            end
            test.eq(continue_step(ctx).stopped, "repeated_tool_calls")
        end)

        it("stops identical repeated invalid_arguments calls end-to-end at the failed-repeat cap and sends actionable model feedback", function()
            local agent = fake_agent(nil)
            local ctx, captured = mock_ctx(agent)
            local truncated_json = '{"action":"describe","capability":"workspace.files","include_schema":tru'
            local parse_err = "jsontext: unexpected EOF after offset 73"
            local steps: number = 0
            local observed_feedback = {}

            local function read_rows()
                local rows = {{ message_id = "msg-user", type = consts.MSG_TYPE.USER, data = "Inspect capabilities", metadata = {} }}
                for _, row in ipairs(captured.stored) do
                    rows[#rows + 1] = { message_id = row.id, type = row.type,
                        data = row.content, metadata = row.metadata }
                end
                return rows, nil
            end
            ctx.reader.messages = function()
                return { from_checkpoint = function(self) return self end, all = read_rows }
            end
            agent.step = function(_self, builder)
                steps = steps + 1
                if steps > 1 then
                    local messages = builder:get_messages()
                    local latest_result = nil
                    for _, message in ipairs(messages) do
                        if message.role == "function_result" then latest_result = message end
                    end
                    test.not_nil(latest_result)
                    test.is_true(latest_result.is_error)
                    observed_feedback[#observed_feedback + 1] = latest_result.content[1].text
                end
                return {
                    result = "",
                    tool_calls = { {
                        id = uuid.v7(),
                        name = "Capabilities",
                        registry_id = "app:capabilities",
                        arguments = truncated_json,
                        raw_arguments = truncated_json,
                        arguments_error = parse_err,
                    } },
                }
            end

            local original_new = tool_caller.new
            tool_caller.new = function()
                return {
                    set_tool_wrappers = function() end,
                    set_wrapper_context = function() end,
                    set_strategy = function() end,
                    validate = function(_self, calls)
                        local validated = {}
                        for _, call in ipairs(calls) do
                            validated[call.id] = {
                                call_id = call.id,
                                name = call.name,
                                args = call.arguments,
                                registry_id = call.registry_id,
                                meta = {},
                                error = "Failed to parse arguments: " .. tostring(call.arguments_error),
                                valid = false,
                            }
                        end
                        return validated, nil
                    end,
                    execute = function(_self, _context, validated_tools)
                        local results = {}
                        for id, tc in pairs(validated_tools) do
                            results[id] = { error = tc.error, tool_call = tc }
                        end
                        return results, nil
                    end,
                }
            end

            local ok, failure = pcall(function()
                local failed_limit: number = consts.DEFAULTS.MAX_REPEATED_FAILED_TOOL_CALLS
                local step, step_err = user_step(ctx)
                test.is_nil(step_err)
                local rounds: number = 0
                for _ = 1, failed_limit + 2 do
                    if step.completed or step.stopped then break end
                    local tool_op = find_op(step.next_ops, consts.OP_TYPE.PROCESS_TOOLS)
                    test.not_nil(tool_op)
                    rounds = rounds + 1
                    local processed, process_err = message_handlers.process_tools(ctx, tool_op)
                    test.is_nil(process_err)
                    local continuation = find_op(processed.next_ops, consts.OP_TYPE.AGENT_CONTINUE)
                    test.not_nil(continuation)
                    step, step_err = message_handlers.agent_continue(ctx, continuation)
                    test.is_nil(step_err)
                end

                test.eq(rounds, failed_limit)
                test.eq(steps, failed_limit)
                test.eq(step.stopped, "repeated_tool_calls")
                test.eq(#step.next_ops, 0)

                -- Every continuation step received actionable feedback with error + malformed snippet + retry guidance.
                test.eq(#observed_feedback, failed_limit - 1)
                for _, feedback in ipairs(observed_feedback) do
                    test.contains(feedback, "Failed to parse arguments: " .. parse_err)
                    test.contains(feedback, "Received malformed arguments: " .. truncated_json)
                    test.contains(feedback, "valid JSON object")
                end

                -- Stored metadata.result and live function_error events stay clean (no raw malformed snippet leaked).
                local fn_rows = stored_of_type(captured, consts.MSG_TYPE.FUNCTION)
                test.eq(#fn_rows, failed_limit)
                for _, row in ipairs(fn_rows) do
                    test.eq(row.metadata.outcome, "invalid_arguments")
                    test.eq(row.metadata.result, "Failed to parse arguments: " .. parse_err)
                    test.contains(row.metadata.model_error_text, truncated_json)
                end
                local fn_error_events = 0
                for _, update in ipairs(captured.message_updates) do
                    if update.type == consts.UPSTREAM_TYPES.FUNCTION_ERROR then
                        fn_error_events = fn_error_events + 1
                        test.eq(update.payload.error, "Failed to parse arguments: " .. parse_err)
                    end
                end
                test.eq(fn_error_events, failed_limit)

                -- Turn-limit notices emitted cleanly to user and model.
                local system_rows = stored_of_type(captured, consts.MSG_TYPE.SYSTEM)
                local dev_rows = stored_of_type(captured, consts.MSG_TYPE.DEVELOPER)
                test.eq(#system_rows, 1)
                test.eq(#dev_rows, 1)
                test.eq(system_rows[1].metadata.reason, "repeated_tool_calls")
                test.contains(system_rows[1].content, "limit 5")
                test.contains(dev_rows[1].content, "Do not resume that loop")
                test.eq(#captured.session_errors, 1)
                test.eq(captured.session_errors[1].code, "turn_limit_reached")
            end)
            tool_caller.new = original_new
            test.is_true(ok, tostring(failure))
        end)

        it("builds actionable model_error_text for malformed JSON, empty args, oversized UTF-8 payloads, and schema validation errors while keeping metadata.result clean", function()
            local function run_case(opts)
                local ctx = mock_ctx(fake_agent(nil))
                local settled = nil
                ctx.writer.update_message_meta = function(_self, _id, metadata)
                    settled = metadata
                    return true
                end
                local result, err = message_handlers.process_tools(ctx, {
                    tool_calls = { opts.call },
                    call_message_ids = { [opts.call.id] = "msg-1" },
                    validated_tools = opts.validated_tools,
                    validation_error = opts.validation_error,
                    message_id = "msg-user",
                    caller = {
                        set_strategy = function() end,
                        execute = opts.execute or function(_self, _context, validated)
                            local out = {}
                            for id, tc in pairs(validated) do
                                out[id] = { error = tc.error, tool_call = tc }
                            end
                            return out
                        end,
                    },
                })
                test.is_nil(err)
                test.not_nil(result)
                assert(settled)
                return settled
            end

            -- 1. Undecoded malformed JSON string caught in process_tools before dispatch.
            local raw_bad = '{"query":"broken'
            local s1 = run_case({
                call = { id = "c1", name = "Search", registry_id = "app:search", arguments = raw_bad },
                validated_tools = { c1 = { call_id = "c1", name = "Search", registry_id = "app:search", args = raw_bad, valid = true } },
            })
            test.eq(s1.outcome, "invalid_arguments")
            test.contains(s1.result, "Failed to parse arguments:")
            test.is_nil((s1.result:find(raw_bad, 1, true)), "metadata.result must not embed raw malformed args")
            test.contains(s1.model_error_text, "Failed to parse arguments:")
            test.contains(s1.model_error_text, "Received malformed arguments: " .. raw_bad)
            test.contains(s1.model_error_text, "valid JSON object")

            -- 2. Empty malformed arguments string.
            local s2 = run_case({
                call = { id = "c2", name = "Search", registry_id = "app:search", arguments = "", raw_arguments = "", arguments_error = "unexpected EOF" },
                validated_tools = { c2 = { call_id = "c2", name = "Search", registry_id = "app:search", args = "", valid = false, error = "Failed to parse arguments: unexpected EOF" } },
            })
            test.eq(s2.outcome, "invalid_arguments")
            test.eq(s2.result, "Failed to parse arguments: unexpected EOF")
            test.contains(s2.model_error_text, "Received empty arguments.")
            test.contains(s2.model_error_text, "valid JSON object")

            -- 3. Oversized UTF-8 malformed payload truncated cleanly at <= 512 bytes without splitting characters.
            local big_raw = '{"text":"' .. string.rep("é", 400)
            local s3 = run_case({
                call = { id = "c3", name = "Write", registry_id = "app:write", arguments = big_raw, raw_arguments = big_raw, arguments_error = "unexpected EOF" },
                validated_tools = { c3 = { call_id = "c3", name = "Write", registry_id = "app:write", args = big_raw, valid = false, error = "Failed to parse arguments: unexpected EOF" } },
            })
            test.eq(s3.outcome, "invalid_arguments")
            test.contains(s3.model_error_text, string.format("... [truncated; %d bytes total]", #big_raw))
            test.is_true(#s3.model_error_text < 1000, "snippet must stay bounded")
            local encoded, encode_err = json.encode({ text = s3.model_error_text })
            test.is_nil(encode_err)
            test.is_nil((encoded:find("\239\191\189", 1, true)), "UTF-8 boundary must not produce replacement char")

            -- 4. Schema validation failure (valid JSON object, invalid field type).
            local s4 = run_case({
                call = { id = "c4", name = "Invoice", registry_id = "app:invoice", arguments = { invoice_id = 42 } },
                validated_tools = { c4 = { call_id = "c4", name = "Invoice", registry_id = "app:invoice", args = { invoice_id = 42 }, valid = true } },
                execute = function(_self, _context, validated)
                    return { c4 = { outcome = "invalid_arguments", error = "schema error: invoice_id must be a string", tool_call = validated.c4 } }
                end,
            })
            test.eq(s4.outcome, "invalid_arguments")
            test.eq(s4.result, "schema error: invoice_id must be a string")
            test.contains(s4.model_error_text, "schema error: invoice_id must be a string")
            test.contains(s4.model_error_text, "Received arguments: ")
            test.contains(s4.model_error_text, '"invoice_id":42')
            test.contains(s4.model_error_text, "Tool call arguments failed validation.")

            -- 5. Early validation_error path also sets actionable model_error_text.
            local s5 = run_case({
                call = { id = "c5", name = "Invoice", registry_id = "app:invoice", arguments = '{"invoice_id":42}' },
                validated_tools = nil,
                validation_error = "missing required parameter: currency",
            })
            test.eq(s5.outcome, "invalid_arguments")
            test.eq(s5.result, "Tool validation failed: missing required parameter: currency")
            test.contains(s5.model_error_text, "Tool validation failed: missing required parameter: currency")
            test.contains(s5.model_error_text, "Tool call arguments failed validation.")

            -- 6. Tool schema lookup error does NOT falsely claim invalid JSON arguments.
            local s6 = run_case({
                call = { id = "c6", name = "Missing", registry_id = "app:missing", arguments = "{}" },
                validated_tools = { c6 = { call_id = "c6", name = "Missing", registry_id = "app:missing", args = "{}", valid = false, error = "Failed to get tool schema: not found" } },
            })
            test.eq(s6.model_error_text, "Failed to get tool schema: not found")
        end)

        it("retains bounded-size failure fingerprints instead of large argument payloads", function()
            local ctx = mock_ctx(fake_agent(nil))
            user_step(ctx)
            local payload = string.rep("large argument ", 1000)
            for index = 1, 4 do
                message_handlers.note_tool_round(ctx, { failed = {
                    error = "failed", tool_call = { name = "lookup", args = { payload = payload, item = index } },
                } })
            end
            local actions = 0
            for fingerprint in pairs(ctx.turn_state.failed_actions) do
                actions = actions + 1
                test.eq(#fingerprint, 64)
            end
            test.eq(actions, 4)
        end)

        it("feeds every parallel failure to the model, allows correction, and stops after final text", function()
            local agent = fake_agent(nil)
            local ctx, captured = mock_ctx(agent)
            local first_id, second_id, corrected_id = uuid.v7(), uuid.v7(), uuid.v7()
            local steps, executions = 0, 0
            local function read_rows()
                local rows = {{ message_id = "msg-user", type = consts.MSG_TYPE.USER, data = "Read the configuration", metadata = {} }}
                for _, row in ipairs(captured.stored) do
                    rows[#rows + 1] = { message_id = row.id, type = row.type,
                        data = row.content, metadata = row.metadata }
                end
                return rows, nil
            end
            ctx.reader.messages = function()
                return { from_checkpoint = function(self) return self end, all = read_rows }
            end
            agent.step = function(_self, builder)
                steps = steps + 1
                if steps == 1 then
                    return { result = "Checking", tool_calls = {
                        { id = first_id, name = "AutomationsRead", arguments = '{"id":"missing"}' },
                        { id = second_id, name = "Platform", arguments = '{"id":"denied"}' },
                    } }
                end
                local messages = builder:get_messages()
                local paired = {}
                for _, message in ipairs(messages) do
                    if message.role == "function_result" then
                        test.is_nil(paired[message.function_call_id], "exactly one result per call")
                        paired[message.function_call_id] = message
                    end
                end
                test.eq(paired[first_id].content[1].text, "automation missing")
                test.eq(paired[second_id].content[1].text, "permission denied")
                test.is_true(paired[first_id].is_error)
                test.is_true(paired[second_id].is_error)
                local wire = google_mapper.map_messages(messages)
                if steps == 2 then
                    test.eq(#wire[#wire].parts, 2, "both failures must reach the next provider request")
                    test.eq(wire[#wire].parts[1].functionResponse.response.error, "automation missing")
                    test.eq(wire[#wire].parts[2].functionResponse.response.error, "permission denied")
                    return { result = "Using the corrected identifier", tool_calls = {
                        { id = corrected_id, name = "AutomationsRead", arguments = '{"id":"existing"}' },
                    } }
                end
                test.eq(steps, 3)
                test.eq(paired[corrected_id].content[1].text, "configuration found")
                test.is_nil(paired[corrected_id].is_error)
                return { result = "Here is the configuration", tool_calls = {} }
            end

            local original_new = tool_caller.new
            tool_caller.new = function()
                return {
                    set_tool_wrappers = function() end,
                    set_wrapper_context = function() end,
                    set_strategy = function() end,
                    validate = function(_self, calls)
                        local validated = {}
                        for _, call in ipairs(calls) do
                            validated[call.id] = { valid = true, name = call.name,
                                args = json.decode(call.arguments) }
                        end
                        return validated, nil
                    end,
                    execute = function(_self, _context, tools)
                        executions = executions + 1
                        local results = {}
                        for id, call in pairs(tools) do
                            if id == corrected_id then
                                results[id] = { result = "configuration found", tool_call = call }
                            else
                                results[id] = { error = id == first_id and "automation missing" or "permission denied", tool_call = call }
                            end
                        end
                        return results, nil
                    end,
                }
            end
            local ok, failure = pcall(function()
                local step, step_err = user_step(ctx)
                test.is_nil(step_err)
                for _ = 1, 2 do
                    local tool_op = find_op(step.next_ops, consts.OP_TYPE.PROCESS_TOOLS)
                    test.not_nil(tool_op)
                    local processed, process_err = message_handlers.process_tools(ctx, tool_op)
                    test.is_nil(process_err)
                    local continuation = find_op(processed.next_ops, consts.OP_TYPE.AGENT_CONTINUE)
                    test.not_nil(continuation)
                    step, step_err = message_handlers.agent_continue(ctx, continuation)
                    test.is_nil(step_err)
                end
                test.eq(step.completed, true)
                test.eq(#step.next_ops, 0)
                test.eq(steps, 3)
                test.eq(executions, 2)
                test.eq(#stored_of_type(captured, consts.MSG_TYPE.FUNCTION), 3)
                test.eq(#captured.message_errors, 0)
            end)
            tool_caller.new = original_new
            test.is_true(ok, tostring(failure))
        end)

        it("does not let unrelated successes in changing batches erase repeated failures", function()
            local ctx = mock_ctx(fake_agent(1000), { max_repeated_tool_calls = 3 })
            user_step(ctx)
            for round = 1, 3 do
                test.eq(message_handlers.note_tool_round(ctx, {
                    failed = { error = "not found", tool_call = { name = "AutomationsRead", args = {id = "missing"} } },
                    successful = { result = "pong", tool_call = { name = "Ping", args = {nonce = round} } },
                }), round)
            end
            test.eq(continue_step(ctx).stopped, "repeated_tool_calls")
        end)

        it("counts a partly failed action once even if a parallel duplicate succeeds", function()
            local ctx = mock_ctx(fake_agent(1000), { max_repeated_tool_calls = 3 })
            user_step(ctx)
            for round = 1, 3 do
                test.eq(message_handlers.note_tool_round(ctx, {
                    failed = { error = "not found", tool_call = { name = "lookup", args = {id = "same"} } },
                    successful = { result = "found", tool_call = { name = "lookup", args = {id = "same"} } },
                    noise = { result = "pong", tool_call = { name = "Ping", args = {nonce = round} } },
                }), round)
            end
            test.eq(continue_step(ctx).stopped, "repeated_tool_calls")
        end)

        it("allows a recovered same action to reach the next model step before the repeat limit", function()
            local agent = fake_agent(1000)
            local ctx = mock_ctx(agent, { max_repeated_tool_calls = 3 })
            user_step(ctx)
            local call = { name = "lookup", args = { id = "same" } }
            test.eq(message_handlers.note_tool_round(ctx, { a = { error = "temporarily unavailable", tool_call = call } }), 1)
            test.eq(message_handlers.note_tool_round(ctx, { b = { error = "temporarily unavailable", tool_call = call } }), 2)
            test.eq(message_handlers.note_tool_round(ctx, { c = { result = "found", tool_call = call } }), 1)
            agent.step = function() return { result = "Recovered", tool_calls = {} } end
            local result, err = continue_step(ctx)
            test.is_nil(err)
            test.eq(result.completed, true)
            test.eq(#result.next_ops, 0)
        end)

        it("applies pending steering in chronological order without changing its stored timestamp", function()
            local ctx = mock_ctx(fake_agent(nil))
            local rows = {
                { message_id = "anchor", type = consts.MSG_TYPE.ASSISTANT, data = "working", metadata = {} },
                { message_id = "new", date = "2099-01-01T00:00:00.11Z", type = consts.MSG_TYPE.USER,
                    data = "latest instruction", metadata = { input = {state = "pending"} } },
                { message_id = "old", date = "2099-01-01T00:00:00.1Z", type = consts.MSG_TYPE.USER,
                    data = "earlier instruction", metadata = { input = {state = "pending"} } },
            }
            local applied = nil
            ctx.reader.list_pending_inputs = function() return { rows[2], rows[3] }, nil end
            ctx.reader.newest_non_input_id = function() return "anchor", nil end
            ctx.writer.apply_inputs = function(_self, updates)
                applied = updates
                return true
            end
            local result, err = user_step(ctx)
            test.is_nil(err)
            test.not_nil(result)
            assert(applied)
            test.eq(applied[1].message_id, "old")
            test.eq(applied[2].message_id, "new")
            test.eq(applied[1].metadata.input.after_message_id, "anchor")
            test.eq(rows[3].date, "2099-01-01T00:00:00.1Z")
        end)

        it("diagnostic: repeated paragraphs in one text-only response do not schedule another model step", function()
            local agent = fake_agent(nil)
            local calls = 0
            local paragraph = "Let us check the existing connections through Platform Manager."
            local content = paragraph .. "\n\n" .. paragraph .. "\n\n" .. paragraph
            agent.step = function()
                calls = calls + 1
                return { result = content, tool_calls = {}, finish_reason = "stop" }
            end
            local ctx, captured = mock_ctx(agent)

            local result, err = user_step(ctx)

            test.is_nil(err)
            test.eq(calls, 1)
            test.eq(result.completed, true)
            test.eq(#result.next_ops, 0)
            test.eq(#captured.response_batches, 1)
            test.eq(captured.response_batches[1].content, content)
            test.eq(#captured.response_batches[1].calls, 0)
        end)

        it("surfaces an empty token-limit response without scheduling a no-tool continuation", function()
            local agent = fake_agent(nil)
            local calls = 0
            local provider_result = { content = "", tool_calls = {}, finish_reason = output.FINISH_REASON.LENGTH }
            test.is_true(output.detect_truncation(provider_result))
            agent.step = function()
                calls = calls + 1
                return { result = provider_result.content, truncated = output.detect_truncation(provider_result),
                    truncation_reason = "empty_output",
                    tool_calls = provider_result.tool_calls, finish_reason = provider_result.finish_reason }
            end
            local ctx, captured = mock_ctx(agent)

            local result, err = user_step(ctx)
            test.is_nil(result)
            test.not_nil(err)
            test.eq(calls, 1)
            test.eq(ctx.turn_state.repeated_calls, 0)
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.ASSISTANT), 0)
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.DEVELOPER), 0)
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.FUNCTION), 0)
        end)

        it("foundation: a token-limit response with usable text and no tools ends the turn", function()
            local provider_result = { content = "a partial answer", tool_calls = {}, finish_reason = output.FINISH_REASON.LENGTH }
            test.is_false(output.detect_truncation(provider_result))
            local agent = fake_agent(nil)
            agent.step = function()
                return { result = provider_result.content, truncated = output.detect_truncation(provider_result),
                    tool_calls = provider_result.tool_calls, finish_reason = provider_result.finish_reason }
            end
            local ctx = mock_ctx(agent)
            local result, err = user_step(ctx)
            test.is_nil(err)
            test.eq(result.completed, true)
            test.eq(#result.next_ops, 0)
        end)

        it("counts the same failed action once per round across changing batch sizes", function()
            local ctx = mock_ctx(fake_agent(1000), { max_repeated_tool_calls = 3 })
            user_step(ctx)
            local failures = 0
            for round_index, batch_size in ipairs({ 4, 2, 6, 2, 10 }) do
                local results = {}
                for call_index = 1, batch_size do
                    results["call-" .. round_index .. "-" .. call_index] = {
                        error = "automation not found",
                        tool_call = { name = "AutomationsRead", args = { action = "read_config", id = "missing" } }
                    }
                    failures = failures + 1
                end
                test.eq(message_handlers.note_tool_round(ctx, results), round_index)
                if round_index < 3 then test.is_nil(continue_step(ctx).stopped) end
            end
            test.eq(failures, 24)
            test.eq(continue_step(ctx).stopped, "repeated_tool_calls")
        end)

        it("alternating failed actions cannot evade the existing repeat limit", function()
            local ctx = mock_ctx(fake_agent(1000), { max_repeated_tool_calls = 3 })
            user_step(ctx)
            for index = 1, 5 do
                local name = index % 2 == 0 and "AutomationsRead" or "Platform"
                local results = {
                    ["call-" .. index] = { error = "unchanged failure", tool_call = { name = name, args = {} } }
                }
                test.eq(message_handlers.note_tool_round(ctx, results), math.ceil(index / 2))
                if index < 5 then test.is_nil(continue_step(ctx).stopped) end
            end
            test.eq(continue_step(ctx).stopped, "repeated_tool_calls")
        end)

        it("equivalent JSON arguments cannot evade the repeat limit by changing key order", function()
            local ctx = mock_ctx(fake_agent(1000), { max_repeated_tool_calls = 3 })
            user_step(ctx)
            for index = 1, 3 do
                local args = index % 2 == 0 and '{"id":"missing","action":"read_config"}'
                    or '{"action":"read_config","id":"missing"}'
                local results = {
                    ["call-" .. index] = { error = "automation not found",
                        tool_call = { name = "AutomationsRead", args = args } }
                }
                test.eq(message_handlers.note_tool_round(ctx, results), index)
                if index < 3 then test.is_nil(continue_step(ctx).stopped) end
            end
            test.eq(continue_step(ctx).stopped, "repeated_tool_calls")
        end)

        it("settles and counts an absent tool result as a failed action", function()
            local ctx = mock_ctx(fake_agent(1000))
            local settled = nil
            ctx.writer.update_message_meta = function(_self, _id, metadata)
                settled = metadata
                return true
            end
            local result, err = message_handlers.process_tools(ctx, {
                tool_calls = {{ id = "call-1", name = "AutomationsRead", arguments = "{}" }},
                call_message_ids = { ["call-1"] = "message-1" },
                message_id = "msg-user",
                caller = {
                    set_strategy = function() end,
                    execute = function() return {} end,
                },
            })
            test.is_nil(err)
            assert(settled)
            test.eq(settled.status, consts.FUNC_STATUS.ERROR)
            test.eq(settled.result, "Call outcome unknown")
            test.eq(ctx.turn_state.repeated_calls, 1)
            test.eq(result.next_ops[1].type, consts.OP_TYPE.AGENT_CONTINUE)
        end)

        it("allows corrected actions and resets that action's failure history after recovery and new input", function()
            local ctx = mock_ctx(fake_agent(1000), { max_repeated_tool_calls = 3 })
            user_step(ctx)
            local function failed(id)
                return { error = "not found", tool_call = { name = "lookup", args = { id = id } } }
            end
            test.eq(message_handlers.note_tool_round(ctx, { a = failed("old") }), 1)
            test.eq(message_handlers.note_tool_round(ctx, { b = failed("old"), c = failed("other") }), 2)
            test.is_nil(continue_step(ctx).stopped)
            test.eq(message_handlers.note_tool_round(ctx, { a = failed("corrected") }), 1)
            test.is_nil(continue_step(ctx).stopped)
            test.eq(message_handlers.note_tool_round(ctx, { a = { result = "found", tool_call = { name = "lookup", args = { id = "old" } } } }), 1)
            test.eq(message_handlers.note_tool_round(ctx, { a = failed("old") }), 2)
            test.eq(ctx.turn_state.failed_repeats, 1)
            test.is_nil(continue_step(ctx).stopped)
            message_handlers.agent_step(ctx, { message_id = "new-user-input", from_user = true })
            test.eq(message_handlers.note_tool_round(ctx, { a = failed("old") }), 1)
        end)

        it("does not conflate typed keys or delimiter-like strings in action arguments", function()
            local ctx = mock_ctx(fake_agent(1000))
            user_step(ctx)
            test.eq(message_handlers.note_tool_round(ctx, { a = { error = "failed", tool_call = {
                name = "lookup", args = {a = "x,string:b=y"} } } }), 1)
            test.eq(message_handlers.note_tool_round(ctx, { a = { error = "failed", tool_call = {
                name = "lookup", args = {a = "x", b = "y"} } } }), 1)
            test.eq(message_handlers.note_tool_round(ctx, { a = { error = "failed", tool_call = {
                name = "lookup", args = {[1] = "y"} } } }), 1)
            test.eq(message_handlers.note_tool_round(ctx, { a = { error = "failed", tool_call = {
                name = "lookup", args = {["1"] = "y"} } } }), 1)
        end)

        it("preserves incomplete-tool and legacy truncation retries without executing discarded calls", function()
            for _, reason in ipairs({ "tool_calls", "legacy" }) do
                local agent = fake_agent(nil)
                agent.step = function()
                    return { result = "partial reasoning", truncated = true,
                        truncation_reason = reason == "tool_calls" and reason or nil }
                end
                local ctx, captured = mock_ctx(agent)
                local result, err = user_step(ctx)
                test.is_nil(err)
                test.is_false(result.completed)
                test.eq(result.next_ops[1].type, consts.OP_TYPE.AGENT_STEP)
                test.eq(#stored_of_type(captured, consts.MSG_TYPE.FUNCTION), 0)
                test.eq(#stored_of_type(captured, consts.MSG_TYPE.DEVELOPER), 1)
            end
        end)

        it("sends the turn-limit event when either notice write fails", function()
            for _, failed_type in ipairs({ consts.MSG_TYPE.SYSTEM, consts.MSG_TYPE.DEVELOPER }) do
                local ctx, captured = mock_ctx(fake_agent(1000), { max_turn_iterations = 1 })
                local original_add = ctx.writer.add_message
                user_step(ctx)
                ctx.writer.add_message = function(self, kind, content, metadata)
                    if kind == failed_type then return nil, "turn notice disk unavailable" end
                    return original_add(self, kind, content, metadata)
                end
                local result, err = continue_step(ctx)
                test.is_nil(err)
                test.eq(result.stopped, "max_iterations")
                test.eq(captured.session_errors[1].code, "turn_limit_reached")
            end
        end)

        it("continues after a truncation notice write fails", function()
            local agent = fake_agent(nil)
            agent.step = function() return { result = "", truncated = true,
                truncation_reason = "tool_calls" } end
            local ctx = mock_ctx(agent)
            ctx.writer.add_message = function() return nil, "truncation disk unavailable" end

            local result, err = user_step(ctx)

            test.is_nil(err)
            test.eq(result.next_ops[1].type, consts.OP_TYPE.AGENT_STEP)
        end)

        it("leaves no notes and no output when the step batch fails", function()
            local note = { role = "developer", content = {{ type = "text", text = "remember this" }},
                metadata = { memory_ids = { "mem-1" }, preserve_position = true } }
            local outcomes = {
                { result = "", tool_calls = {{ id = "call-1", name = "pack_document",
                    arguments = "{}", registry_id = "app:pack_document" }}, context_notes = { note } },
                { result = "partial", truncated = true, truncation_reason = "tool_calls", context_notes = { note } },
                { stopped = true, result = "streamed", finish_reason = "cancelled", context_notes = { note } },
            }
            for _, outcome in ipairs(outcomes) do
                local agent = fake_agent(nil)
                agent.step = function() return outcome end
                local ctx, captured = mock_ctx(agent)
                ctx.writer.add_response = function() return nil, nil, "batch disk unavailable" end
                local original_add = ctx.writer.add_message
                ctx.writer.add_message = function(self, kind, content, metadata)
                    if kind == consts.MSG_TYPE.ASSISTANT then return nil, "batch disk unavailable" end
                    return original_add(self, kind, content, metadata)
                end

                local result, err = user_step(ctx)

                test.is_nil(result)
                test.eq(err, "batch disk unavailable")
                test.eq(#captured.stored, 0, "a failed batch leaves nothing behind")
            end
        end)

        it("records cancellation for every call when stop arrives during the model step", function()
            local agent = fake_agent(nil)
            local stopped = false
            agent.step = function()
                stopped = true
                return { result = "", tool_calls = {
                    { id = "call-1", name = "one", arguments = "{}", registry_id = "app:one" },
                    { id = "call-2", name = "two", arguments = "{}", registry_id = "app:two" }
                } }
            end
            local ctx, captured = mock_ctx(agent)
            ctx.coordinator = { stop_requested = function() return stopped end }
            local result, err = user_step(ctx)
            test.is_nil(err)
            test.is_true(result.completed)
            test.is_nil((find_op(result.next_ops, consts.OP_TYPE.PROCESS_TOOLS)))
            local calls = stored_of_type(captured, consts.MSG_TYPE.FUNCTION)
            test.eq(#calls, 2)
            for _, call in ipairs(calls) do
                test.eq(call.metadata.status, consts.FUNC_STATUS.CANCELLED)
            end
            test.eq(#captured.message_updates, 2)
            for index, update in ipairs(captured.message_updates) do
                test.eq(update.type, consts.UPSTREAM_TYPES.FUNCTION_ERROR)
                test.is_nil(update.payload.status)
                test.eq(update.payload.outcome, consts.FUNC_STATUS.CANCELLED)
                test.eq(update.payload.message_id, calls[index].id)
                test.eq(update.payload.call_id, calls[index].metadata.call_id)
                test.eq(update.id, calls[index].metadata.call_id)
            end
        end)

        it("settles queued cancelled calls durably before public upstream events", function()
            local ctx, captured = mock_ctx(fake_agent(nil))
            local result = assert(user_step(ctx))
            local op = assert((find_op(result.next_ops, consts.OP_TYPE.PROCESS_TOOLS)))
            op.cancel_only = true
            ctx.upstream.send_message_update = function(_self, id, event_type, payload)
                local row = stored_of_type(captured, consts.MSG_TYPE.FUNCTION)[1]
                test.eq(row.metadata.status, consts.FUNC_STATUS.CANCELLED)
                test.eq(payload.message_id, row.id)
                test.is_nil(payload.status)
                test.eq(payload.outcome, consts.FUNC_STATUS.CANCELLED)
                table.insert(captured.message_updates, { id = id, type = event_type, payload = payload })
            end
            local settled, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.is_true(settled.completed)
            test.eq(#captured.message_updates, 1)
            test.eq(captured.message_updates[1].type, consts.UPSTREAM_TYPES.FUNCTION_ERROR)
        end)

        it("keeps classified and validated private cancellations off the public upstream", function()
            local ctx, captured = mock_ctx(fake_agent(nil))
            local stored = {}
            ctx.writer.update_message_meta = function(_self, id, metadata)
                stored[id] = metadata
                return true
            end
            local calls = {
                { id = "public", name = "public" },
                { id = "private", name = "private", type = consts.MSG_TYPE.PRIVATE_FUNCTION },
                { id = "delegation", name = "delegation", type = consts.MSG_TYPE.DELEGATION },
                { id = "validated-private", name = "validated-private" },
            }
            local ids = {}
            for _, call in ipairs(calls) do ids[call.id] = "stored-" .. call.id end
            local result, err = message_handlers.process_tools(ctx, {
                cancel_only = true, tool_calls = calls, call_message_ids = ids,
                validated_tools = { ["validated-private"] = { meta = { private = true } } },
            })
            test.is_nil(err)
            test.is_true(result.completed)
            for _, call in ipairs(calls) do test.eq(stored[ids[call.id]].status, consts.FUNC_STATUS.CANCELLED) end
            test.eq(#captured.message_updates, 1)
            test.eq(captured.message_updates[1].id, "public")
        end)

        it("stops the turn once the agent steps exceed max_turn_iterations", function()
            local ctx, captured = mock_ctx(fake_agent(1000), { max_turn_iterations = 3 })

            local first = user_step(ctx)
            test.not_nil((find_op(first.next_ops, consts.OP_TYPE.PROCESS_TOOLS)))
            for _ = 1, 2 do
                local more = continue_step(ctx)
                test.not_nil(find_op(more.next_ops, consts.OP_TYPE.PROCESS_TOOLS), "steps within the limit run normally")
            end

            local stopped, err = continue_step(ctx)
            test.is_nil(err)
            test.eq(stopped.stopped, "max_iterations")
            test.is_true(stopped.completed)
            test.eq(#stopped.next_ops, 0, "a stopped turn queues nothing, so the session goes idle")

            local system_rows = stored_of_type(captured, consts.MSG_TYPE.SYSTEM)
            test.eq(#system_rows, 1)
            test.eq(system_rows[1].metadata.system_action, consts.SYSTEM_ACTIONS.TURN_LIMIT)
            test.eq(system_rows[1].metadata.reason, "max_iterations")
            test.eq(system_rows[1].metadata.steps, 3)
            test.contains(system_rows[1].content, "3 agent steps")

            local developer_rows = stored_of_type(captured, consts.MSG_TYPE.DEVELOPER)
            test.eq(#developer_rows, 1)
            test.contains(developer_rows[1].content, "Do not resume that loop")

            test.eq(#captured.session_errors, 1)
            test.eq(captured.session_errors[1].code, "turn_limit_reached")
        end)

        it("a new user message starts a fresh count", function()
            local ctx = mock_ctx(fake_agent(1000), { max_turn_iterations = 1 })

            test.not_nil((find_op(user_step(ctx).next_ops, consts.OP_TYPE.PROCESS_TOOLS)))
            test.eq(continue_step(ctx).stopped, "max_iterations")

            local finished, finish_err = message_handlers.finish_turn(ctx)
            test.is_nil(finish_err)
            test.is_true(finished.completed)
            local next_turn = user_step(ctx)
            test.is_nil(next_turn.stopped)
            test.not_nil((find_op(next_turn.next_ops, consts.OP_TYPE.PROCESS_TOOLS)))
        end)

        it("agent_options.loop.max_iterations overrides the session limit", function()
            local agent = fake_agent(1000)
            agent.agent_options = { loop = { max_iterations = 2 } }
            local ctx = mock_ctx(agent, { max_turn_iterations = 250 })

            user_step(ctx)
            test.not_nil((find_op(continue_step(ctx).next_ops, consts.OP_TYPE.PROCESS_TOOLS)))
            test.eq(continue_step(ctx).stopped, "max_iterations")
        end)

        it("a limit of 0 disables the step cap", function()
            local ctx = mock_ctx(fake_agent(1000), { max_turn_iterations = 0, max_repeated_tool_calls = 0 })

            user_step(ctx)
            for _ = 1, 20 do
                local result = continue_step(ctx)
                test.is_nil(result.stopped)
                test.not_nil((find_op(result.next_ops, consts.OP_TYPE.PROCESS_TOOLS)))
            end
        end)

        it("stops the turn when the same tool round repeats with identical arguments, whatever it returns", function()
            local ctx, captured = mock_ctx(fake_agent(1000), { max_repeated_tool_calls = 3 })
            user_step(ctx)

            -- Every response differs (a fresh id, a timestamp, generated text): a loop through
            -- such a tool never repeats a result, so results must not be part of the comparison.
            test.eq(message_handlers.note_tool_round(ctx, round({ document_id = "doc-1", generated_at = "10:00:01" })), 1)
            test.is_nil(continue_step(ctx).stopped)
            test.eq(message_handlers.note_tool_round(ctx, round({ document_id = "doc-2", generated_at = "10:00:09" })), 2)
            test.is_nil(continue_step(ctx).stopped)
            test.eq(message_handlers.note_tool_round(ctx, round({ document_id = "doc-3", generated_at = "10:00:17" })), 3)

            local stopped, err = continue_step(ctx)
            test.is_nil(err)
            test.eq(stopped.stopped, "repeated_tool_calls")
            test.eq(#stopped.next_ops, 0)

            local system_rows = stored_of_type(captured, consts.MSG_TYPE.SYSTEM)
            test.eq(#system_rows, 1)
            test.eq(system_rows[1].metadata.reason, "repeated_tool_calls")
            test.eq(system_rows[1].metadata.repeated_calls, 3)
            test.is_nil((system_rows[1].content:find("pack_document", 1, true)))
            test.contains(system_rows[1].content, "3 times in a row")
            test.contains(system_rows[1].content, "identical arguments")
        end)

        it("different arguments reset the repeat count", function()
            local ctx = mock_ctx(fake_agent(1000), { max_repeated_tool_calls = 2 })
            user_step(ctx)

            test.eq(message_handlers.note_tool_round(ctx, round({ ok = true }, { title = "Note" })), 1)
            test.eq(message_handlers.note_tool_round(ctx, round({ ok = true }, { title = "Deed" })), 1)
            test.eq(message_handlers.note_tool_round(ctx, round({ ok = true }, { title = "Note" })), 1)
            test.is_nil(continue_step(ctx).stopped)
        end)

        for _, failed in ipairs({ false, true }) do
            it("keeps private names out of live and stored repeat-stop notices for " .. (failed and "failed" or "successful") .. " calls", function()
                local ctx, captured = mock_ctx(fake_agent(1000), { max_repeated_tool_calls = 2 })
                assert(user_step(ctx))
                local results = { private = { tool_call = { name = "PRIVATE-LOOP-TOOL", registry_id = notice_fixtures.PRIVATE,
                    meta = { private = true }, args = {} },
                    result = failed and nil or "ok", error = failed and "failure" or nil } }
                message_handlers.note_tool_round(ctx, results)
                message_handlers.note_tool_round(ctx, results)
                test.eq(continue_step(ctx).stopped, "repeated_tool_calls")
                test.eq(#captured.session_errors, 1)
                test.is_nil((json.encode(captured.session_errors):find("PRIVATE-LOOP-TOOL", 1, true)))
                for _, kind in ipairs({ consts.MSG_TYPE.SYSTEM, consts.MSG_TYPE.DEVELOPER }) do
                    local rows = stored_of_type(captured, kind)
                    test.eq(#rows, 1)
                    test.contains(rows[1].content, failed and "same failed action repeated" or "same tool round repeated")
                    test.is_nil((json.encode(rows):find("PRIVATE-LOOP-TOOL", 1, true)))
                end
            end)
        end

        it("compares arguments regardless of table key order, and a failed call counts like any other", function()
            local ctx = mock_ctx(fake_agent(1000), { max_repeated_tool_calls = 3 })
            user_step(ctx)

            local a = { ["call-1"] = { result = { b = 2 }, tool_call = { name = "t", args = { y = 1, x = 2 } } } }
            local b = { ["call-1"] = { result = { a = 1 }, tool_call = { name = "t", args = { x = 2, y = 1 } } } }
            local failing = { ["call-1"] = { error = "tracked-replace failed (status 500)", tool_call = { name = "t", args = { x = 2, y = 1 } } } }
            test.eq(message_handlers.note_tool_round(ctx, a), 1)
            test.eq(message_handlers.note_tool_round(ctx, b), 2, "the same call must match whatever the key order")
            test.eq(message_handlers.note_tool_round(ctx, failing), 3)
            test.eq(continue_step(ctx).stopped, "repeated_tool_calls")
        end)
    end)

    describe("agent lifecycle transitions", function()
        after_each(function()
            message_handlers._lifecycle_runtime = nil
            message_handlers._report_lifecycle_errors = nil
        end)

        local function lifecycle_agent(id: string, binding: string): any
            local agent = fake_agent(nil)
            agent.id = id
            agent.bindings = { lifecycle = { { binding = binding } } }
            return agent
        end

        local function lifecycle_context(first: any): (any, {any}, any)
            local ctx = mock_ctx(first)
            local active = first
            local transitions = {}
            local rejected_phase = nil
            local non_strict_rejected_phase = nil

            ctx.agent_ctx.load_agent = function() return active, nil end
            ctx.agent_ctx.get_current_agent = function() return active end
            message_handlers._lifecycle_runtime = {
                apply = function(bindings, payload)
                    if payload.phase == "activate" or payload.phase == "deactivate" then
                        transitions[#transitions + 1] = {
                            phase = payload.phase,
                            agent_id = payload.agent.id,
                            binding = bindings.lifecycle[1].binding,
                            reason = payload.reason,
                            refs = payload.refs,
                        }
                    end
                    if payload.phase == rejected_phase then
                        return nil, "strict lifecycle failure"
                    end
                    if payload.phase == non_strict_rejected_phase then
                        return { applied = 0, messages = {}, errors = {
                            { error = "non-strict lifecycle failure", strict = false }
                        } }, nil
                    end
                    return { applied = 1, messages = {} }, nil
                end
            }

            return ctx, transitions, {
                set_agent = function(agent) active = agent end,
                reject = function(phase) rejected_phase = phase end,
                reject_non_strict = function(phase) non_strict_rejected_phase = phase end,
            }
        end

        it("refreshes an unchanged agent and deactivates once when the session finishes", function()
            local first = lifecycle_agent("agent:one", "binding:one")
            local ctx, transitions = lifecycle_context(first)
            local finish: any = (message_handlers :: any).deactivate_current_agent

            test.is_nil(select(2, user_step(ctx)))
            test.is_nil(select(2, user_step(ctx)))
            test.eq(#transitions, 1)
            test.eq(transitions[1].phase, "activate")

            local _, finish_err = finish(ctx, "session_finished")
            test.is_nil(finish_err)
            test.eq(#transitions, 2)
            test.eq(transitions[2].phase, "deactivate")
            test.eq(transitions[2].reason, "session_finished")
            finish(ctx, "session_finished")
            test.eq(#transitions, 2)
        end)

        it("deactivates the old agent before activating a switched agent", function()
            local first = lifecycle_agent("agent:one", "binding:one")
            local second = lifecycle_agent("agent:two", "binding:two")
            local ctx, transitions, controls = lifecycle_context(first)

            test.is_nil(select(2, user_step(ctx)))
            controls.set_agent(second)
            ctx.config.agent_id = second.id
            test.is_nil(select(2, user_step(ctx)))

            test.eq(#transitions, 3)
            test.eq(transitions[1].binding, "binding:one")
            test.eq(transitions[2].phase, "deactivate")
            test.eq(transitions[2].binding, "binding:one")
            test.eq(transitions[2].reason, "agent_switch")
            test.eq(transitions[3].phase, "activate")
            test.eq(transitions[3].binding, "binding:two")
        end)

        it("passes only the completed outgoing history span when a later real turn switches agents", function()
            local first = lifecycle_agent("agent:one", "binding:one")
            local second = lifecycle_agent("agent:two", "binding:two")
            local ctx, transitions, controls = lifecycle_context(first)
            local last_limit = nil
            local default_messages = ctx.reader.messages

            test.is_nil(select(2, user_step(ctx)))
            ctx.reader.messages = function()
                return {
                    all = function() return {}, nil end,
                    last = function(_, limit)
                        last_limit = limit
                        return {
                            all = function()
                                -- This models a long conversation without an all-history read.
                                return { { message_id = "outgoing-final" } }, nil
                            end,
                        }
                    end,
                }
            end

            ctx.turn_state.span_anchor_known = true
            ctx.turn_state.span_from_id = "outgoing-predecessor"
            local finished, finish_err = message_handlers.finish_turn(ctx)
            test.is_nil(finish_err)
            test.is_true(finished.completed)
            test.eq(last_limit, 1, "completed-span lookup must remain bounded")
            ctx.reader.messages = default_messages

            controls.set_agent(second)
            ctx.config.agent_id = second.id
            test.is_nil(select(2, user_step(ctx)))

            test.eq(transitions[2].phase, "deactivate")
            test.eq(transitions[2].refs.deactivation_range.from_id, "outgoing-predecessor")
            test.eq(transitions[2].refs.deactivation_range.to_id, "outgoing-final")
            test.eq(transitions[3].phase, "activate")
            test.is_nil(transitions[3].refs.deactivation_range,
                "the successor must not inherit the outgoing range")
        end)

        it("uses an open start only for a first completed turn", function()
            local first = lifecycle_agent("agent:one", "binding:one")
            local second = lifecycle_agent("agent:two", "binding:two")
            local ctx, transitions, controls = lifecycle_context(first)
            local default_messages = ctx.reader.messages

            test.is_nil(select(2, user_step(ctx)))
            ctx.reader.messages = function()
                return {
                    all = function() return {}, nil end,
                    last = function()
                        return { all = function() return { { message_id = "first-final" } }, nil end }
                    end,
                }
            end

            ctx.turn_state.span_anchor_known = true
            ctx.turn_state.span_from_id = nil
            ctx.turn_state.span_open_start = true
            test.is_nil(select(2, message_handlers.finish_turn(ctx)))
            ctx.reader.messages = default_messages
            controls.set_agent(second)
            ctx.config.agent_id = second.id
            test.is_nil(select(2, user_step(ctx)))

            local range = transitions[2].refs.deactivation_range
            test.eq(range.to_id, "first-final")
            test.is_nil(range.from_id, "first turn has no exclusive predecessor")
        end)

        for _, lookup in ipairs({ "malformed", "unavailable" }) do
            it("does not reuse an earlier completed end when the current lookup is " .. lookup, function()
                local first = lifecycle_agent("agent:one", "binding:one")
                local second = lifecycle_agent("agent:two", "binding:two")
                local ctx, transitions, controls = lifecycle_context(first)
                test.is_nil(select(2, user_step(ctx)))
                local default_messages = ctx.reader.messages
                ctx.lifecycle_state.completed_turn_span = {
                    agent_id = ctx.lifecycle_state.active_agent_id, model = ctx.lifecycle_state.active_model,
                    revision = ctx.lifecycle_state.active_revision,
                    from_id = "original-predecessor", to_id = "earlier-final",
                }
                ctx.turn_state.span_anchor_known = true
                ctx.turn_state.span_from_id = "later-predecessor"
                ctx.reader.messages = function()
                    return { all = function() return {}, nil end, last = function()
                        return { all = function()
                            if lookup == "unavailable" then return nil, "history unavailable" end
                            return { {} }, nil
                        end }
                    end }
                end
                test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                test.is_nil(ctx.lifecycle_state.completed_turn_span.to_id)
                test.eq(ctx.lifecycle_state.completed_turn_span.from_id, "original-predecessor")
                ctx.reader.messages = default_messages
                controls.set_agent(second)
                ctx.config.agent_id = second.id
                test.is_nil(select(2, user_step(ctx)))
                test.is_nil(transitions[2].refs, "the outgoing agent has no known complete end")
            end)
        end

        it("recovers the original anchor after a completion with an unknown end", function()
            local first = lifecycle_agent("agent:one", "binding:one")
            local ctx = lifecycle_context(first)
            test.is_nil(select(2, user_step(ctx)))
            ctx.lifecycle_state.completed_turn_span = {
                agent_id = ctx.lifecycle_state.active_agent_id, model = ctx.lifecycle_state.active_model,
                revision = ctx.lifecycle_state.active_revision,
                from_id = "original-predecessor", to_id = "earlier-final",
            }
            ctx.turn_state.span_anchor_known = true
            ctx.reader.messages = function()
                return { all = function() return {}, nil end,
                    last = function() return { all = function() return { {} }, nil end } end }
            end
            test.is_nil(select(2, message_handlers.finish_turn(ctx)))
            test.is_nil(ctx.lifecycle_state.completed_turn_span.to_id)
            ctx.turn_state = { active = true, span_anchor_known = false }
            ctx.reader.messages = function()
                return { all = function() return {}, nil end,
                    last = function() return { all = function() return { { message_id = "recovered-final" } }, nil end } end }
            end
            test.is_nil(select(2, message_handlers.finish_turn(ctx)))
            local span = ctx.lifecycle_state.completed_turn_span
            test.eq(span.from_id, "original-predecessor", "a failed lookup must not lose the activation anchor")
            test.eq(span.to_id, "recovered-final")
        end)

        it("does not expose a range when the bounded history lookup is malformed", function()
            local first = lifecycle_agent("agent:one", "binding:one")
            local second = lifecycle_agent("agent:two", "binding:two")
            local ctx, transitions, controls = lifecycle_context(first)
            local default_messages = ctx.reader.messages

            test.is_nil(select(2, user_step(ctx)))
            ctx.reader.messages = function()
                return {
                    all = function() return {}, nil end,
                    last = function() return { all = function() return { {} }, nil end } end,
                }
            end
            ctx.turn_state.span_anchor_known = true
            ctx.turn_state.span_from_id = "known-predecessor"
            test.is_nil(select(2, message_handlers.finish_turn(ctx)))
            test.is_nil(ctx.lifecycle_state.completed_turn_span)
            ctx.reader.messages = default_messages

            controls.set_agent(second)
            ctx.config.agent_id = second.id
            test.is_nil(select(2, user_step(ctx)))
            test.is_nil(transitions[2].refs,
                "an invalid final row must not be treated as an open-history anchor")
        end)

        it("retains the first admitted user span across consecutive completed turns", function()
            local first = lifecycle_agent("agent:one", "binding:one")
            local ctx = lifecycle_context(first)
            ctx.lifecycle_state = { active_agent_id = first.id, active_model = first.model }
            local history = { { message_id = "before-facts" } }
            local admitted = 0
            ctx.reader.messages = function()
                return {
                    last = function()
                        return { all = function() return { history[#history] }, nil end }
                    end,
                    all = function() return history, nil end,
                    from_checkpoint = function(self) return self end,
                    count = function() return #history, nil end,
                }
            end
            ctx.writer.admit_message = function()
                admitted = admitted + 1
                local id = "source-user-" .. tostring(admitted)
                history[#history + 1] = { message_id = id }
                return id, nil, false
            end
            ctx.upstream.message_received = function() end

            local first_input, first_err = message_handlers.handle_message(ctx, {
                data = { text = "fact: keep the migration key" }, request_id = "source-request-1",
            })
            test.is_nil(first_err)
            test.eq(first_input.message_id, "source-user-1")
            history[#history + 1] = { message_id = "first-answer" }
            test.is_nil(select(2, message_handlers.finish_turn(ctx)))

            local second_input, second_err = message_handlers.handle_message(ctx, {
                data = { text = "brief handoff" }, request_id = "source-request-2",
            })
            test.is_nil(second_err)
            test.eq(second_input.message_id, "source-user-2")
            history[#history + 1] = { message_id = "second-answer" }
            test.is_nil(select(2, message_handlers.finish_turn(ctx)))

            local span = ctx.lifecycle_state.completed_turn_span
            test.eq(span.from_id, "before-facts")
            test.eq(span.to_id, "second-answer")
        end)

        it("retains an open first-history anchor across consecutive admitted turns", function()
            local first = lifecycle_agent("agent:one", "binding:one")
            local ctx = lifecycle_context(first)
            ctx.lifecycle_state = { active_agent_id = first.id, active_model = first.model }
            local history = {}
            local admitted = 0
            ctx.reader.messages = function()
                return {
                    last = function()
                        return { all = function()
                            local last = history[#history]
                            return last and { last } or {}, nil
                        end }
                    end,
                    all = function() return history, nil end,
                    from_checkpoint = function(self) return self end,
                    count = function() return #history, nil end,
                }
            end
            ctx.writer.admit_message = function()
                admitted = admitted + 1
                local id = "first-history-user-" .. tostring(admitted)
                history[#history + 1] = { message_id = id }
                return id, nil, false
            end
            ctx.upstream.message_received = function() end

            test.is_nil(select(2, message_handlers.handle_message(ctx, {
                data = { text = "fact: first history key" }, request_id = "first-history-request-1",
            })))
            history[#history + 1] = { message_id = "first-history-answer" }
            test.is_nil(select(2, message_handlers.finish_turn(ctx)))
            test.is_nil(ctx.lifecycle_state.completed_turn_span.from_id)

            test.is_nil(select(2, message_handlers.handle_message(ctx, {
                data = { text = "brief handoff" }, request_id = "first-history-request-2",
            })))
            history[#history + 1] = { message_id = "second-history-answer" }
            test.is_nil(select(2, message_handlers.finish_turn(ctx)))

            local span = ctx.lifecycle_state.completed_turn_span
            test.is_nil(span.from_id, "first-history range must remain open")
            test.eq(span.to_id, "second-history-answer")
        end)

        it("recovers the active agent for a switch when only its ID was retained", function()
            local first = lifecycle_agent("agent:one", "binding:one")
            local second = lifecycle_agent("agent:two", "binding:two")
            local ctx, transitions, controls = lifecycle_context(first)

            test.is_nil(select(2, user_step(ctx)))
            ctx.lifecycle_state.active_agent = nil
            ctx.agent_ctx.get_current_agent = function() return first end
            controls.set_agent(second)
            ctx.config.agent_id = second.id
            test.is_nil(select(2, user_step(ctx)))

            test.eq(#transitions, 3)
            test.eq(transitions[2].phase, "deactivate")
            test.eq(transitions[2].binding, "binding:one")
            test.eq(transitions[3].phase, "activate")
            test.eq(transitions[3].binding, "binding:two")
        end)

        it("refreshes the same agent when its stored object is missing and lookup is unavailable", function()
            local first = lifecycle_agent("agent:one", "binding:one")
            local ctx, transitions = lifecycle_context(first)

            test.is_nil(select(2, user_step(ctx)))
            ctx.lifecycle_state.active_agent = nil
            ctx.agent_ctx.get_current_agent = function() return nil end
            local loads = 0
            ctx.agent_ctx.load_agent = function()
                loads = loads + 1
                if loads == 1 then return first, nil end
                return nil, "old agent unavailable"
            end

            test.is_nil(select(2, user_step(ctx)))
            test.eq(#transitions, 1)
            test.eq(ctx.lifecycle_state.active_agent, first)
        end)

        it("does not deactivate a new agent as the lost previous agent", function()
            local first = lifecycle_agent("agent:one", "binding:one")
            local second = lifecycle_agent("agent:two", "binding:two")
            local ctx, transitions, controls = lifecycle_context(first)
            test.is_nil(select(2, user_step(ctx)))
            ctx.lifecycle_state.active_agent = nil
            controls.set_agent(second)
            ctx.config.agent_id = second.id

            local result, err = user_step(ctx)
            test.is_nil(err)
            test.is_true(result.completed)
            test.not_nil(result.failed)
            test.eq(#transitions, 1, "wrong agent receives neither lifecycle phase")
            test.eq(ctx.lifecycle_state.active_agent_id, first.id, "missing old state is not silently cleared")

            local finish: any = (message_handlers :: any).deactivate_current_agent
            local _, finish_err = finish(ctx, "session_finished")
            test.not_nil(finish_err)
            test.eq(#transitions, 1)
            test.eq(ctx.lifecycle_state.active_agent_id, first.id)
        end)

        it("keeps active state when a missing previous object cannot be recovered", function()
            local first = lifecycle_agent("agent:one", "binding:one")
            local ctx, transitions = lifecycle_context(first)
            test.is_nil(select(2, user_step(ctx)))
            ctx.lifecycle_state.active_agent = nil
            ctx.agent_ctx.get_current_agent = function() return nil end
            ctx.agent_ctx.load_agent = function() return nil, "agent unavailable" end

            local finish: any = (message_handlers :: any).deactivate_current_agent
            local _, err = finish(ctx, "session_finished")
            test.not_nil(err)
            test.eq(ctx.lifecycle_state.active_agent_id, first.id)
            test.eq(#transitions, 1)
        end)

        it("switches lifecycle bindings when the trait overlay changes under the same agent", function()
            local first = lifecycle_agent("agent:one", "binding:first_trait")
            local second = lifecycle_agent("agent:one", "binding:second_trait")
            local ctx, transitions, controls = lifecycle_context(first)
            ctx.agent_ctx.active_traits = { "trait:first" }

            test.is_nil(select(2, user_step(ctx)))
            controls.set_agent(second)
            ctx.agent_ctx.active_traits = { "trait:second" }
            test.is_nil(select(2, user_step(ctx)))

            test.eq(#transitions, 3)
            test.eq(transitions[2].phase, "deactivate")
            test.eq(transitions[2].binding, "binding:first_trait")
            test.eq(transitions[3].phase, "activate")
            test.eq(transitions[3].binding, "binding:second_trait")

            ctx.agent_ctx.active_traits = { "trait:second" }
            test.is_nil(select(2, user_step(ctx)))
            test.eq(#transitions, 3)
        end)

        it("keeps the old agent active when strict deactivation fails", function()
            local first = lifecycle_agent("agent:one", "binding:one")
            local second = lifecycle_agent("agent:two", "binding:two")
            local ctx, transitions, controls = lifecycle_context(first)

            test.is_nil(select(2, user_step(ctx)))
            controls.set_agent(second)
            controls.reject("deactivate")
            ctx.config.agent_id = second.id

            local result, err = user_step(ctx)
            test.is_nil(err)
            test.is_true(result.completed)
            test.eq(result.failed, "strict lifecycle failure")
            test.eq(#transitions, 2)
            test.eq(ctx.lifecycle_state.active_agent_id, first.id)
            test.eq(ctx.lifecycle_state.active_agent, first)
        end)

        it("receipts a reported non-strict deactivation failure without blocking the switch", function()
            local first = lifecycle_agent("agent:one", "binding:one")
            local second = lifecycle_agent("agent:two", "binding:two")
            local ctx, transitions, controls = lifecycle_context(first)
            local receipts = {}
            message_handlers._report_lifecycle_errors = function(receipt_ctx, phase, agent, lifecycle_errors)
                receipts[#receipts + 1] = {
                    session_id = receipt_ctx.session_id,
                    phase = phase,
                    agent_id = agent.id,
                    error = lifecycle_errors[1].error,
                }
            end

            test.is_nil(select(2, user_step(ctx)))
            controls.set_agent(second)
            controls.reject_non_strict("deactivate")
            ctx.config.agent_id = second.id

            local result, err = user_step(ctx)
            test.is_nil(err)
            test.is_nil(result.failed)
            test.eq(#transitions, 3)
            test.eq(ctx.lifecycle_state.active_agent_id, second.id)
            test.eq(#receipts, 1)
            test.eq(receipts[1].session_id, ctx.session_id)
            test.eq(receipts[1].phase, "deactivate")
            test.eq(receipts[1].agent_id, first.id)
            test.eq(receipts[1].error, "non-strict lifecycle failure")
        end)

        local function native_failure_switch(strict: boolean): (any, any, any, any)
            local first = lifecycle_agent("agent:one", "app.lifecycle_receipts:binding")
            first.bindings.lifecycle[1].id = "receipt-binding"
            first.bindings.lifecycle[1].trait_id = "trait:receipt"
            first.bindings.lifecycle[1].phases = { "deactivate" }
            first.bindings.lifecycle[1].strict = strict
            local second = fake_agent(nil)
            second.id = "agent:two"
            local ctx, _, controls = lifecycle_context(first)
            local receipts = {}
            -- Exercise the published Agent lifecycle runtime and a native
            -- contract binding rather than the lifecycle_context double.
            message_handlers._lifecycle_runtime = nil
            message_handlers._report_lifecycle_errors = function(receipt_ctx, phase, agent, lifecycle_errors)
                receipts[#receipts + 1] = {
                    session_id = receipt_ctx.session_id,
                    phase = phase,
                    agent_id = agent.id,
                    errors = lifecycle_errors,
                }
                if default_lifecycle_error_report then
                    default_lifecycle_error_report(receipt_ctx, phase, agent, lifecycle_errors)
                end
            end
            test.is_nil(select(2, user_step(ctx)))
            controls.set_agent(second)
            ctx.config.agent_id = second.id
            local result, err = user_step(ctx)
            test.is_nil(err)
            return ctx, result, receipts, first
        end

        it("reports a real non-strict lifecycle binding error and completes the switch", function()
            local ctx, result, receipts = native_failure_switch(false)
            test.is_nil(result.failed)
            test.eq(ctx.lifecycle_state.active_agent_id, "agent:two")
            test.eq(#receipts, 1)
            test.eq(receipts[1].session_id, ctx.session_id)
            test.eq(receipts[1].phase, "deactivate")
            test.eq(receipts[1].agent_id, "agent:one")
            test.eq(#receipts[1].errors, 1)
            test.eq(receipts[1].errors[1].binding_id, "receipt-binding")
            test.eq(receipts[1].errors[1].trait_id, "trait:receipt")
            test.eq(receipts[1].errors[1].strict, false)
            test.contains(receipts[1].errors[1].error, "lifecycle receipt failure")
        end)

        it("keeps a real strict lifecycle binding error fatal to the switch", function()
            local ctx, result, receipts, first = native_failure_switch(true)
            test.contains(result.failed, "lifecycle receipt failure")
            test.eq(ctx.lifecycle_state.active_agent_id, first.id)
            test.eq(ctx.lifecycle_state.active_agent, first)
            test.eq(#receipts, 0, "a strict failure retains its existing fatal path")
        end)
    end)

    describe("failed queue boundary", function()
        it("persists failed status instead of returning a failed turn to idle", function()
            local ctx = mock_ctx(fake_agent(1000))
            ctx.status = consts.STATUS.FAILED
            ctx.turn_state = {
                active = false,
                failed = true,
                input_policy = { while_running = "steer" },
            }
            local persisted = nil
            ctx.writer.update_meta = function(_self, updates)
                persisted = updates
                return true
            end

            local finished, err = message_handlers.finish_turn(ctx)

            test.is_nil(err)
            test.is_true(finished.completed)
            test.eq(ctx.status, consts.STATUS.FAILED)
            test.is_true((ctx.turn_state :: any).failed)
            test.eq((persisted :: any).status, consts.STATUS.FAILED)
            test.is_false((persisted :: any).meta.interaction.can_send)
        end)
    end)

    describe("outgoing context checkpoint", function()
        local original_checkpoint, original_context_type
        local original_open, original_generate, original_resolve, original_funcs
        before_each(function()
            original_checkpoint = session_handlers.create_checkpoint
            original_context_type = output.ERROR_TYPE.CONTEXT_WINDOW
            original_open, original_generate, original_resolve = reader.open, llm.generate, llm.resolve_model
            original_funcs = session_handlers._funcs
        end)
        after_each(function()
            session_handlers.create_checkpoint = original_checkpoint
            output.ERROR_TYPE.CONTEXT_WINDOW = original_context_type
            reader.open, llm.generate, llm.resolve_model = original_open, original_generate, original_resolve
            session_handlers._funcs = original_funcs
        end)

        for _, fits in ipairs({ true, false }) do
            it("keeps the anchor after oversized summary input and " .. (fits and "sends a fitting prompt" or "fails an oversized prompt"), function()
                local agent = fake_agent(nil)
                local ctx, captured = mock_ctx(agent)
                local anchor, summary = "old-anchor", "Previous summary."
                local commits, generations, dispatches = 0, 0, 0
                local rows = {{ message_id = "settled-tail", type = consts.MSG_TYPE.USER,
                    data = "Remember the blue door.\n" .. string.rep("x", 30000), metadata = {} }}
                ctx.reader.messages = function() return {
                    from_checkpoint = function(self) return self end,
                    all = function() return rows, nil end,
                } end
                ctx.reader.contexts = function() return {
                    type = function(self) return self end,
                    all = function() return {{ text = summary }}, nil end,
                } end
                ctx.reader.get_context = function(_, key)
                    if key == consts.CONTEXT_KEYS.CURRENT_CHECKPOINT_ID then return anchor end
                end
                ctx.writer.commit_checkpoint = function(_, op, text)
                    commits = commits + 1
                    anchor, summary = op.checkpoint_id, text
                    return true
                end
                reader.open = function() return ctx.reader end
                llm.resolve_model = function() return { max_tokens = 10000 }, nil end
                llm.generate = function()
                    generations = generations + 1
                    return { result = "Incomplete summary.", finish_reason = "stop" }, nil
                end
                session_handlers._funcs = { new = function() return {
                    with_context = function(self) return self end,
                    call = function(_, _, args) return checkpoint.handle(args) end,
                } end }
                local builder = { get_messages = function()
                    return {{ role = "user", content = rows[1].data }}
                end }
                local builds = 0
                ctx.prepare_attention_prompt = function()
                    builds = builds + 1
                    return builder
                end
                local replacement, compact_err
                agent.step = function(_, _, options)
                    replacement, compact_err = options.checkpoint.compact({ estimated_prompt_tokens = 150000,
                        requested_output_tokens = 4096, context_window = fits and 200000 or 100000 })
                    if compact_err then return nil, compact_err end
                    dispatches = dispatches + 1
                    return { result = "done" }
                end

                local result, err = user_step(ctx)

                test.is_nil(err)
                test.eq(anchor, "old-anchor", "oversized summary input must preserve the old anchor")
                test.eq(summary, "Previous summary.")
                test.eq(commits, 0)
                test.eq(generations, 0)
                test.eq(builds, 1)
                if fits then
                    test.is_nil(compact_err)
                    test.eq(replacement, builder, "the complete prompt proceeds unchanged")
                    test.is_true(result.completed)
                    test.is_nil(result.failed)
                    test.eq(dispatches, 1)
                    test.eq(#captured.message_errors, 0)
                else
                    test.is_nil(replacement)
                    test.contains(tostring(compact_err), "conversation exceeds its input budget")
                    test.contains(result.failed, "conversation exceeds its input budget")
                    test.eq(dispatches, 0)
                    test.eq(#captured.message_errors, 1, "the failed turn reports an error to the client")
                end
            end)
        end

        it("uses agent checkpoint options before dispatch with explicit session options last", function()
            local agent = fake_agent(nil)
            agent.agent_options = { checkpoint = {
                token_threshold = 12000, function_id = "agent:checkpoint", max_tokens = 1000,
            } }
            local ctx = mock_ctx(agent)
            local threshold, checkpoint_op
            ctx.prepare_attention_prompt = function()
                return { get_messages = function() return {} end }
            end
            session_handlers.create_checkpoint = function(_, op)
                checkpoint_op = op
                return { completed = true }
            end
            agent.step = function(_, _, options)
                threshold = options.checkpoint.token_threshold
                local _, err = options.checkpoint.compact({ estimated_prompt_tokens = 150000 })
                test.is_nil(err)
                return { result = "done" }
            end
            local result, err = user_step(ctx)
            test.is_nil(err)
            test.is_true(result.completed)
            test.eq(threshold, 12000)
            test.eq(checkpoint_op.checkpoint_function_id, "agent:checkpoint")
            test.eq(checkpoint_op.checkpoint_options.max_tokens, 1000)

            ctx.config.checkpoint = { token_threshold = 100, function_id = "session:checkpoint" }
            result, err = user_step(ctx)
            test.is_nil(err)
            test.is_true(result.completed)
            test.eq(threshold, 100)
            test.eq(checkpoint_op.checkpoint_function_id, "session:checkpoint")
            test.eq(checkpoint_op.checkpoint_options.max_tokens, 1000)
        end)

        it("runs the existing checkpoint and rebuilds the prompt before provider dispatch", function()
            local agent = fake_agent(nil)
            local ctx = mock_ctx(agent)
            local checkpoints, builds = 0, 0
            ctx.prepare_attention_prompt = function()
                builds = builds + 1
                return { get_messages = function() return { { role = "user", content = checkpoints == 0 and "large tool result" or "task and summary" } } end }
            end
            session_handlers.create_checkpoint = function(context, op)
                test.eq(context, ctx)
                test.eq(op.checkpoint_function_id, "wippy.session.funcs:checkpoint")
                test.eq(op.trigger_tokens, 150000)
                test.eq(op.checkpoint_id, "msg-user")
                checkpoints = checkpoints + 1
                return { completed = true }
            end
            agent.step = function(_self, _builder, options)
                test.not_nil(options.checkpoint)
                test.eq(options.checkpoint.token_threshold, THRESHOLD)
                local replacement, err = options.checkpoint.compact({ estimated_prompt_tokens = 150000, context_window = 200000 })
                test.is_nil(err)
                test.eq(replacement:get_messages()[1].content, "task and summary")
                test.eq(checkpoints, 1)
                return { result = "done" }
            end
            local result, err = user_step(ctx)
            test.is_nil(err)
            test.is_true(result.completed)
            test.eq(builds, 2)
        end)

        it("keeps pending steering outside the summarized boundary", function()
            local agent = fake_agent(nil)
            local ctx = mock_ctx(agent)
            local arrived = false
            ctx.reader.messages = function() return {
                from_checkpoint = function(self) return self end,
                all = function()
                    local rows = {{message_id = "completed-tool", type = consts.MSG_TYPE.FUNCTION,
                        metadata = {status = consts.FUNC_STATUS.SUCCESS}}}
                    if arrived then rows[#rows + 1] = {message_id = "pending-steering", type = consts.MSG_TYPE.USER,
                        metadata = {input = {state = "pending"}}} end
                    return rows
                end,
            } end
            ctx.prepare_attention_prompt = function() return {get_messages = function() return {} end} end
            session_handlers.create_checkpoint = function(_, op)
                test.eq(op.checkpoint_id, "completed-tool")
                test.eq(op.source_id, "msg-user")
                test.is_true(op.exclusive)
                return {completed = true}
            end
            agent.step = function(_, _, options)
                arrived = true
                local replacement, err = options.checkpoint.compact({estimated_prompt_tokens = 150000})
                test.is_nil(err)
                test.not_nil(replacement)
                return {result = "done"}
            end
            local result, err = user_step(ctx)
            test.is_nil(err)
            test.is_true(result.completed)
        end)

        it("does not summarize an unsettled tool round", function()
            local agent = fake_agent(nil)
            local ctx = mock_ctx(agent)
            ctx.reader.messages = function() return {
                from_checkpoint = function(self) return self end,
                all = function() return {{message_id = "pending-tool", type = consts.MSG_TYPE.FUNCTION,
                    metadata = {status = consts.FUNC_STATUS.PENDING}}} end,
            } end
            ctx.prepare_attention_prompt = function() return {get_messages = function() return {} end} end
            session_handlers.create_checkpoint = function() error("must not summarize pending tools") end
            agent.step = function(_, _, options)
                local replacement, err = options.checkpoint.compact({estimated_prompt_tokens = 150000})
                test.is_nil(replacement)
                test.eq(err, "Cannot checkpoint an unsettled tool round")
                return nil, err
            end
            local result, err = user_step(ctx)
            test.is_nil(err)
            test.contains(result.failed, "Cannot checkpoint an unsettled tool round")
        end)

        it("preserves explicit disabled checkpoint policy", function()
            local agent = fake_agent(nil)
            local ctx = mock_ctx(agent, { checkpoint = { enabled = false } })
            agent.step = function(_self, _builder, options)
                test.is_nil(options.checkpoint)
                return { result = "done" }
            end
            session_handlers.create_checkpoint = function() error("disabled checkpoint") end
            local result, err = user_step(ctx)
            test.is_nil(err)
            test.is_true(result.completed)
        end)

        it("preserves typed context admission details in the failed turn", function()
            local agent = fake_agent(nil)
            local details = { error_type = "context_window", estimated_prompt_tokens = 300, context_window = 200 }
            agent.step = function() return nil, "Prompt exceeds the model context window", details end
            local ctx, captured = mock_ctx(agent)
            output.ERROR_TYPE.CONTEXT_WINDOW = nil
            local result, err = user_step(ctx)
            test.is_nil(err)
            test.not_nil(result.failed)
            test.eq(captured.message_errors[1].code, "context_window")
            local system = stored_of_type(captured, consts.MSG_TYPE.SYSTEM)
            test.eq(system[1].metadata.error_details, details)
        end)

        it("propagates checkpoint errors before dispatch", function()
            local agent = fake_agent(nil)
            local ctx = mock_ctx(agent)
            session_handlers.create_checkpoint = function() return nil, "checkpoint failed" end
            agent.step = function(_self, _builder, options)
                local replacement, err = options.checkpoint.compact({ estimated_prompt_tokens = 150000,
                    requested_output_tokens = 4096, context_window = 100000 })
                test.is_nil(replacement)
                test.eq(err, "checkpoint failed")
                return nil, err
            end
            local result, err = user_step(ctx)
            test.is_nil(err)
            test.contains(result.failed, "checkpoint failed")
        end)
    end)

    describe("usage context", function()
        it("passes the session identifier on initial and continued steps", function()
            local agent = fake_agent(nil)
            local original_step = agent.step
            local seen = {}
            agent.step = function(self, builder, options)
                seen[#seen + 1] = options
                return original_step(self, builder, options)
            end
            local ctx = mock_ctx(agent)
            test.is_nil(select(2, user_step(ctx)))
            test.is_nil(select(2, continue_step(ctx)))
            test.eq(#seen, 2)
            test.eq(seen[1].context_id, ctx.session_id)
            test.eq(seen[2].context_id, ctx.session_id)
        end)
    end)

    describe("stop during the model call", function()
        -- Stop cancels a model call in flight, but a call can finish first.
        -- Its reply is then stored and sent to the clients at once, so the
        -- chat does not gain it silently on a later reload.
        it("stores the reply and announces it live, and runs nothing after it", function()
            local ctx, captured = mock_ctx(fake_agent(nil))
            -- The reply row's date, taken when it was stored, long after the
            -- step started.
            local stored_date = "2026-09-30T20:27:19.007000000+02:00"
            local add_response = ctx.writer.add_response
            ctx.writer.add_response = function(self, ...)
                local id, ids, err = add_response(self, ...)
                return id, ids, err, stored_date
            end
            local updates = {} :: {any}
            ctx.upstream.send_message_update = function(_self, id, kind, payload)
                table.insert(updates, { id = id, kind = kind, payload = payload })
            end
            ctx.upstream.response_beginning = function(_self, response_id)
                table.insert(updates, { id = response_id, kind = consts.UPSTREAM_TYPES.RESPONSE_STARTED })
            end
            ctx.agent_ctx.load_agent = function()
                return {
                    id = "agent:documents", model = "model:test", tool_wrappers = {}, agent_options = {},
                    step = function()
                        -- The user pressed Stop while the model was answering.
                        ctx.stop_requested = true
                        return { result = "Done working.", tool_calls = {} }
                    end,
                }
            end

            local result, err = user_step(ctx)

            test.is_nil(err)
            test.is_true(result.completed)
            test.eq(#result.next_ops, 0)
            local replies = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)
            test.eq(#replies, 1)
            test.eq(replies[1].content, "Done working.")
            local started, content = nil, nil
            for _, update in ipairs(updates) do
                if update.kind == consts.UPSTREAM_TYPES.RESPONSE_STARTED then started = update end
                if update.kind == consts.UPSTREAM_TYPES.CONTENT then content = update end
            end
            test.not_nil(started)
            test.not_nil(content, "the stored reply is also sent live")
            test.eq((content :: any).id, (started :: any).id, "on the response the clients are showing")
            test.eq((content :: any).payload.content, "Done working.")
            test.eq((content :: any).payload.date, stored_date,
                "the stored row's date, not the time the response started")
        end)
    end)

    describe("step stop check", function()
        it("uses the current turn after replacing a failed turn", function()
            local agent = fake_agent(nil)
            local check: any = nil
            agent.step = function(_self, _builder, options)
                check = options.stop_check
                return {result = "done", tool_calls = {}}
            end
            local ctx = mock_ctx(agent)
            test.is_nil(select(2, user_step(ctx)))
            ctx.turn_state = {failed = true}
            test.is_true(check())
            ctx.turn_state = {active = true, failed = false}
            test.is_false(check(), "a cached stop check must not retain the previous failed turn")
        end)
        it("passes one cached stop check that reports a later stop request", function()
            local agent = fake_agent(nil)
            local seen = {} :: { any }
            agent.step = function(_self, _builder, runtime_options)
                table.insert(seen, runtime_options.stop_check)
                return { result = "done", tool_calls = {} }
            end
            local ctx = mock_ctx(agent)

            test.is_nil(select(2, user_step(ctx)))
            test.is_nil(select(2, user_step(ctx)))

            test.eq(#seen, 2)
            test.eq(type(seen[1]), "function")
            test.is_true(rawequal(seen[1], seen[2]))
            test.is_false(seen[1]())
            ctx.stop_requested = true
            test.is_true(seen[1]())
        end)

        it("invalidates the response and schedules nothing when the step stops before generation", function()
            local agent = fake_agent(nil)
            agent.step = function() return { stopped = true } end
            local ctx, captured = mock_ctx(agent)
            local began, invalidated = {} :: { any }, {} :: { any }
            ctx.upstream.response_beginning = function(_self, id) table.insert(began, id) end
            ctx.upstream.invalidate_message = function(_self, id) table.insert(invalidated, id) end

            local result, err = user_step(ctx)

            test.is_nil(err)
            test.is_true(result.completed)
            test.eq(#result.next_ops, 0)
            test.eq(result.message_id, "msg-user")
            test.eq(#began, 1)
            test.eq(#invalidated, 1)
            test.eq(invalidated[1], began[1])
            test.eq(result.response_id, began[1])
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.ASSISTANT), 0)
            test.eq(#captured.message_errors, 0)
        end)
    end)

    describe("stop during tool execution", function()
        it("records the returned result and ends the turn before another agent step", function()
            local steps = 0
            local agent = fake_agent(nil)
            local original_step = agent.step
            agent.step = function(self, builder, options)
                steps = steps + 1
                return original_step(self, builder, options)
            end
            local ctx, captured = mock_ctx(agent)
            local bus = command_bus.new(ctx)
            ctx.queue_empty_callback = function() bus:stop() end
            local original_new = tool_caller.new
            tool_caller.new = function()
                return {
                    set_strategy = function() end,
                    set_tool_wrappers = function() end,
                    set_wrapper_context = function() end,
                    validate = function(_self, calls)
                        return { [calls[1].id] = {
                            valid = true, name = calls[1].name, args = {},
                            registry_id = calls[1].registry_id
                        } }, nil
                    end,
                    execute = function(_self, _context, validated)
                        bus:request_stop()
                        return { ["call-1"] = { result = "done", tool_call = validated["call-1"] } }
                    end
                }
            end
            bus:mount_op_handler(consts.OP_TYPE.AGENT_STEP, message_handlers.agent_step)
            bus:mount_op_handler(consts.OP_TYPE.PROCESS_TOOLS, message_handlers.process_tools)
            bus:mount_op_handler(consts.OP_TYPE.AGENT_CONTINUE, message_handlers.agent_continue)
            bus:queue_op({ type = consts.OP_TYPE.AGENT_STEP,
                message_id = "msg-user", request_id = "req-1", from_user = true })
            local ok, err = bus:run()
            tool_caller.new = original_new
            test.is_nil(err)
            test.is_true(ok)
            test.eq(steps, 1)
            local calls = stored_of_type(captured, consts.MSG_TYPE.FUNCTION)
            test.eq(#calls, 1)
            test.eq(calls[1].metadata.status, consts.FUNC_STATUS.SUCCESS)
            test.eq(calls[1].metadata.result, "done")
        end)
    end)

    describe("committed call outcomes", function()
        local function call_fixture()
            local ctx, captured = mock_ctx(fake_agent(nil), {
                delegation_func_id = "app:delegate"
            })
            local calls = {
                { id = "function", name = "one", registry_id = "app:one", arguments = "{}" },
                { id = "private", name = "two", registry_id = "app:two", arguments = "{}" },
                { id = "delegation", name = "three", registry_id = "app:delegate", arguments = "{}" }
            }
            local ids = {}
            ids.function_call = ctx.writer:add_message(consts.MSG_TYPE.FUNCTION, "{}", {
                status = consts.FUNC_STATUS.PENDING })
            ids.private_call = ctx.writer:add_message(consts.MSG_TYPE.PRIVATE_FUNCTION, "{}", {
                status = consts.FUNC_STATUS.PENDING })
            ids.delegation_call = ctx.writer:add_message(consts.MSG_TYPE.DELEGATION, "{}", {
                status = consts.FUNC_STATUS.PENDING })
            local mapped = { ["function"] = ids.function_call,
                ["private"] = ids.private_call, ["delegation"] = ids.delegation_call }
            local validated = {
                ["function"] = { valid = true, name = "one", args = {}, registry_id = "app:one" },
                ["private"] = { valid = true, name = "two", args = {}, registry_id = "app:two",
                    meta = { private = true } },
                ["delegation"] = { valid = true, name = "three", args = {}, registry_id = "app:delegate" }
            }
            return ctx, captured, calls, mapped, validated
        end

        it("correlates public tool events with the committed message without changing their call topic", function()
            local ctx, captured, calls, ids, validated = call_fixture()
            local events = {} :: { any }
            ctx.upstream.send_message_update = function(_self, topic_id, event_type, payload)
                if event_type == consts.UPSTREAM_TYPES.FUNCTION_SUCCESS then
                    test.eq((captured.stored[1] :: any).metadata.status, consts.FUNC_STATUS.SUCCESS)
                end
                table.insert(events, { topic_id = topic_id, type = event_type, payload = payload })
            end
            local caller = {
                set_strategy = function() end,
                execute = function(_self, _context, tools)
                    return { ["function"] = { result = "done", tool_call = tools["function"] } }
                end
            }
            local result, err = message_handlers.process_tools(ctx, {
                tool_calls = { calls[1] }, call_message_ids = ids,
                caller = caller, validated_tools = { ["function"] = validated["function"] },
                message_id = "user", agent = { id = "agent:documents" }
            })
            test.is_nil(err)
            test.not_nil(result)
            test.eq(#events, 2)
            test.eq(events[1].type, consts.UPSTREAM_TYPES.FUNCTION_CALL)
            test.eq(events[2].type, consts.UPSTREAM_TYPES.FUNCTION_SUCCESS)
            for _, event in ipairs(events) do
                test.eq(event.topic_id, "function")
                test.eq(event.payload.message_id, ids["function"])
                test.eq(event.payload.function_name, "one")
            end
            test.eq(events[2].payload.call_id, "function")
        end)

        it("stores the artifacts a delegated agent created in the person's chat and takes nothing else from the delegation's control", function()
            local ctx, captured, calls, ids, validated = call_fixture()
            local created = {} :: { any }
            ctx.writer.create_artifact = function(_self, artifact_id, kind, title)
                table.insert(created, { artifact_id = artifact_id, kind = kind, title = title })
                return true
            end
            local caller = {
                set_strategy = function() end,
                execute = function(_self, _context, tools)
                    return { ["delegation"] = { tool_call = tools["delegation"], result = {
                        answer = "Report ready.",
                        _control = {
                            artifacts = {{ title = "Delegated report", content = "# Report", content_type = "text/markdown",
                                instructions = false }},
                            config = { agent = "app:other" },
                        },
                    } } }
                end
            }
            local result, err = message_handlers.process_tools(ctx, {
                tool_calls = { calls[3] }, call_message_ids = ids, caller = caller,
                validated_tools = { ["delegation"] = validated["delegation"] },
                message_id = "user", agent = { id = "agent:documents" }
            })
            test.is_nil(err)
            test.not_nil(result)
            local row = nil
            for _, stored in ipairs(captured.stored) do
                if stored.id == ids["delegation"] then row = stored end
            end
            test.not_nil(row)
            test.eq((row :: any).metadata.status, consts.FUNC_STATUS.SUCCESS)
            local control = (row :: any).metadata.control_operations
            test.not_nil(control)
            test.eq(control.artifacts[1].title, "Delegated report")
            test.is_nil(control.config)
            test.is_nil(((row :: any).metadata.result or {})._control)
            test.eq(#created, 1)
            test.eq(created[1].title, "Delegated report")
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.ARTIFACT), 1)
        end)

        it("correlates public tool errors after persistence without exposing private or delegation calls", function()
            local ctx, captured, calls, ids, validated = call_fixture()
            local events: { PublicToolEvent } = {}
            ctx.upstream.send_message_update = function(_self, topic_id, event_type, payload)
                if event_type == consts.UPSTREAM_TYPES.FUNCTION_ERROR then
                    local persisted = false
                    for _, row in ipairs(captured.stored) do
                        if row.id == ids["function"] then
                            test.eq(row.metadata.status, consts.FUNC_STATUS.ERROR)
                            test.eq(row.metadata.result, "tool failed")
                            persisted = true
                        end
                    end
                    test.is_true(persisted)
                end
                table.insert(events, { topic_id = topic_id, type = event_type, payload = payload })
            end
            local caller = {
                set_strategy = function() end,
                execute = function(_self, _context, tools)
                    return {
                        ["function"] = { error = "tool failed", tool_call = tools["function"] },
                        ["private"] = { error = "private failure", tool_call = tools["private"] },
                        ["delegation"] = { error = "delegation failure", tool_call = tools["delegation"] }
                    }
                end
            }
            local result, err = message_handlers.process_tools(ctx, {
                tool_calls = calls, call_message_ids = ids,
                caller = caller, validated_tools = validated,
                message_id = "user", agent = { id = "agent:documents" }
            })
            test.is_nil(err)
            test.not_nil(result)
            test.eq(#events, 2)
            test.eq(events[1].type, consts.UPSTREAM_TYPES.FUNCTION_CALL)
            test.eq(events[2].type, consts.UPSTREAM_TYPES.FUNCTION_ERROR)
            for _, event in ipairs(events) do
                test.eq(event.topic_id, "function")
                test.eq(event.payload.message_id, ids["function"])
                test.eq(event.payload.function_name, "one")
            end
            test.eq(events[2].payload.call_id, "function")
            test.eq(events[2].payload.error, "tool failed")
            test.is_nil(events[2].payload.outcome, "an ordinary error is not a cancellation")
            test.is_nil(events[2].payload.status)
            for _, row in ipairs(captured.stored) do
                test.eq(row.metadata.status, consts.FUNC_STATUS.ERROR)
            end
        end)

        it("does not announce a tool error when persisting its outcome fails", function()
            local ctx, captured, calls, ids, validated = call_fixture()
            local events = {}
            ctx.upstream.send_message_update = function(_self, _topic_id, event_type)
                table.insert(events, event_type)
            end
            ctx.writer.update_message_meta = function() return nil, "message store unavailable" end
            local caller = {
                set_strategy = function() end,
                execute = function(_self, _context, tools)
                    return { ["function"] = { error = "tool failed", tool_call = tools["function"] } }
                end
            }
            local result, err = message_handlers.process_tools(ctx, {
                tool_calls = { calls[1] }, call_message_ids = ids,
                caller = caller, validated_tools = { ["function"] = validated["function"] },
                message_id = "user", agent = { id = "agent:documents" }
            })
            test.is_nil(result)
            test.contains(err, "message store unavailable")
            test.eq(#events, 1)
            test.eq(events[1], consts.UPSTREAM_TYPES.FUNCTION_CALL)
            for _, row in ipairs(captured.stored) do
                test.eq(row.metadata.status, consts.FUNC_STATUS.PENDING)
            end
        end)

        it("reports settled omitted and thrown public errors without exposing private or delegation calls", function()
            for _, throws in ipairs({ false, true }) do
                local ctx, captured, calls, ids, validated = call_fixture()
                local events: { PublicToolEvent } = {}
                ctx.upstream.send_message_update = function(_self, topic_id, event_type, payload)
                    if event_type == consts.UPSTREAM_TYPES.FUNCTION_ERROR then
                        for _, row in ipairs(captured.stored) do
                            if row.id == payload.message_id then
                                test.eq(row.metadata.status, consts.FUNC_STATUS.ERROR)
                                test.eq(row.metadata.result, payload.error)
                            end
                        end
                    end
                    events[#events + 1] = { topic_id = topic_id, type = event_type, payload = payload }
                end
                local result, err = message_handlers.process_tools(ctx, {
                    tool_calls = calls, call_message_ids = ids, validated_tools = validated,
                    caller = { set_strategy = function() end, execute = function()
                        if throws then error("tool runner failed") end
                        return {}
                    end },
                    message_id = "user", agent = { id = "agent:documents" },
                })
                test.is_nil(err)
                test.not_nil(result)
                test.eq(#events, 2)
                test.eq(events[1].type, consts.UPSTREAM_TYPES.FUNCTION_CALL)
                test.eq(events[2].type, consts.UPSTREAM_TYPES.FUNCTION_ERROR)
                test.eq(events[2].topic_id, "function")
                test.eq(events[2].payload.message_id, ids["function"])
                test.eq(events[2].payload.call_id, "function")
                test.contains(events[2].payload.error, throws and "tool runner failed" or "Call outcome unknown")
                for _, row in ipairs(captured.stored) do
                    test.eq(row.metadata.status, consts.FUNC_STATUS.ERROR)
                end
            end
        end)

        it("hides omitted private and delegation errors even without validated call metadata", function()
            local ctx, captured, calls, ids = call_fixture()
            calls[1].type = consts.MSG_TYPE.FUNCTION
            calls[2].type = consts.MSG_TYPE.PRIVATE_FUNCTION
            calls[3].type = consts.MSG_TYPE.DELEGATION
            local events: { PublicToolEvent } = {}
            ctx.upstream.send_message_update = function(_self, topic_id, event_type, payload)
                events[#events + 1] = { topic_id = topic_id, type = event_type, payload = payload }
            end
            local result, err = message_handlers.process_tools(ctx, {
                tool_calls = calls, call_message_ids = ids,
                caller = { set_strategy = function() end, execute = function() return {} end },
                message_id = "user", agent = { id = "agent:documents" },
            })
            test.is_nil(err)
            test.not_nil(result)
            test.eq(#events, 1)
            test.eq(events[1].type, consts.UPSTREAM_TYPES.FUNCTION_ERROR)
            test.eq(events[1].topic_id, "function")
            test.eq(events[1].payload.error, "Call outcome unknown")
            for _, row in ipairs(captured.stored) do
                test.eq(row.metadata.status, consts.FUNC_STATUS.ERROR)
            end
        end)

        it("marks omitted private and delegation results as errors", function()
            local ctx, captured, calls, ids, validated = call_fixture()
            local caller = {
                set_strategy = function() end,
                execute = function(_self, _context, tools)
                    return { ["function"] = { result = "done", tool_call = tools["function"] } }
                end
            }
            local result, err = message_handlers.process_tools(ctx, {
                tool_calls = calls, call_message_ids = ids,
                caller = caller, validated_tools = validated,
                message_id = "user", agent = { id = "agent:documents" }
            })
            test.is_nil(err)
            test.not_nil(result)
            test.eq((captured.stored[1] :: any).metadata.status, consts.FUNC_STATUS.SUCCESS)
            test.eq((captured.stored[2] :: any).metadata.status, consts.FUNC_STATUS.ERROR)
            test.eq((captured.stored[3] :: any).metadata.status, consts.FUNC_STATUS.ERROR)
        end)

        it("marks every intent as error when execution throws", function()
            local ctx, captured, calls, ids, validated = call_fixture()
            local caller = {
                set_strategy = function() end,
                execute = function() error("tool runner failed") end
            }
            local result, err = message_handlers.process_tools(ctx, {
                tool_calls = calls, call_message_ids = ids,
                caller = caller, validated_tools = validated,
                message_id = "user", agent = { id = "agent:documents" }
            })
            test.is_nil(err)
            test.not_nil(result)
            for _, row in ipairs(captured.stored) do
                test.eq(row.metadata.status, consts.FUNC_STATUS.ERROR)
                test.contains(tostring(row.metadata.result), "tool runner failed")
            end
        end)

        it("fails the turn when persisting successful tool control effects fails", function()
            local ctx, captured, calls, ids, validated = call_fixture()
            ctx.writer.update_meta = function() return nil, "config store unavailable" end
            ctx.agent_ctx.set_active_tools = function() end

            local continued = 0
            local bus = command_bus.new(ctx)
            ctx.queue_empty_callback = function() bus:stop(); return true end
            bus:mount_op_handler(consts.OP_TYPE.PROCESS_TOOLS, message_handlers.process_tools)
            bus:mount_op_handler(consts.OP_TYPE.CONTROL_CONFIG, control_handlers.control_config)
            bus:mount_op_handler(consts.OP_TYPE.AGENT_CONTINUE, function()
                continued = continued + 1
                return { completed = true }
            end)
            local caller = {
                set_strategy = function() end,
                execute = function(_self, _context, tools)
                    return { ["function"] = {
                        result = { value = "written", _control = { config = { tools = { "app:tool" } } } },
                        tool_call = tools["function"]
                    } }
                end
            }
            bus:queue_op({ type = consts.OP_TYPE.PROCESS_TOOLS,
                tool_calls = { calls[1] }, call_message_ids = ids, caller = caller,
                validated_tools = validated, message_id = "user", agent = { id = "agent:documents" } })

            local ok, err = bus:run()

            test.eq(continued, 0)
            test.is_nil(ok)
            test.contains(tostring(err), "config store unavailable")
            local function_row = nil
            for _, row in ipairs(captured.stored) do
                if row.id == ids["function"] then function_row = row end
            end
            test.not_nil(function_row)
            test.eq((function_row or {}).metadata.status, consts.FUNC_STATUS.ERROR)
            test.contains(tostring((function_row or {}).metadata.result), "config store unavailable")
            test.eq(((function_row or {}).metadata.control_operations or {}).config.tools[1], "app:tool")
        end)

        describe("loaded traits", function()
            local function keys_of(traits)
                local keys = {}
                for _, trait in ipairs(traits or {}) do
                    keys[#keys + 1] = type(trait) == "table" and trait.id or trait
                end
                return keys
            end

            local function fixture(compiled_keys)
                local ctx, captured, calls, ids, validated = call_fixture()
                local agent = ctx.agent_ctx:get_current_agent()
                agent.trait_keys = compiled_keys
                ctx.agent_ctx.trait_keys = function(_self, traits) return keys_of(traits) end
                ctx.agent_ctx.set_active_traits = function(_self, traits)
                    agent.trait_keys = keys_of(traits)
                    return true
                end
                return ctx, captured, calls, ids, validated
            end

            local function caller_returning(controls)
                return {
                    set_strategy = function() end,
                    execute = function(_self, _context, tools)
                        local results = {}
                        for call_id, control in pairs(controls) do
                            results[call_id] = { result = { value = "loaded", _control = control }, tool_call = tools[call_id] }
                        end
                        return results
                    end
                }
            end

            local function row_of(captured, id)
                for _, row in ipairs(captured.stored) do
                    if row.id == id then return row end
                end
                return nil
            end

            it("records the traits a tool control added on its call", function()
                local ctx, captured, calls, ids, validated = fixture({ "trait:base" })
                local result, err = message_handlers.process_tools(ctx, {
                    tool_calls = { calls[1] }, call_message_ids = ids,
                    caller = caller_returning({ ["function"] = { config = { traits = { "trait:base", { id = "trait:pack" } } } } }),
                    validated_tools = { ["function"] = validated["function"] },
                    message_id = "user", agent = { id = "agent:documents" }
                })
                test.is_nil(err)
                test.not_nil(result)
                local row = assert(row_of(captured, ids["function"]))
                test.eq(row.metadata.status, consts.FUNC_STATUS.SUCCESS)
                test.eq(row.metadata.loaded_traits.agent, "agent:documents")
                test.eq(#row.metadata.loaded_traits.keys, 1)
                test.eq(row.metadata.loaded_traits.keys[1], "trait:pack")
                test.eq(row.metadata.control_operations.config.traits[1], "trait:base")
            end)

            it("compares each control of a round with the traits the previous one left", function()
                local ctx, captured, calls, ids, validated = fixture({ "trait:base" })
                local result, err = message_handlers.process_tools(ctx, {
                    tool_calls = { calls[1], calls[2] }, call_message_ids = ids,
                    caller = caller_returning({
                        ["function"] = { config = { traits = { "trait:base", "trait:first" } } },
                        ["private"] = { config = { traits = { "trait:base", "trait:first", "trait:second" } } },
                    }),
                    validated_tools = { ["function"] = validated["function"], ["private"] = validated["private"] },
                    message_id = "user", agent = { id = "agent:documents" }
                })
                test.is_nil(err)
                test.not_nil(result)
                local first = assert(row_of(captured, ids["function"]))
                local second = assert(row_of(captured, ids["private"]))
                test.eq(table.concat(first.metadata.loaded_traits.keys, ","), "trait:first")
                test.eq(table.concat(second.metadata.loaded_traits.keys, ","), "trait:second")
            end)

            it("records nothing when the control adds no trait or cannot be compared", function()
                local cases = {
                    { control = { config = { traits = { "trait:base" } } } },
                    { control = { config = { traits = { "trait:base", "trait:pack" }, agent = "agent:other" } } },
                    { control = { config = { tools = { "app:tool" } } } },
                    { control = { config = { traits = { "trait:base", "trait:pack" } } }, without_method = true },
                    { control = { config = { traits = { "trait:base", "trait:pack" } } }, without_keys = true },
                }
                for _, case in ipairs(cases) do
                    local ctx, captured, calls, ids, validated = fixture({ "trait:base" })
                    ctx.agent_ctx.set_active_tools = function() return true end
                    ctx.agent_ctx.switch_to_agent = function() return true end
                    if case.without_method then ctx.agent_ctx.trait_keys = nil end
                    if case.without_keys then ctx.agent_ctx:get_current_agent().trait_keys = nil end
                    message_handlers.process_tools(ctx, {
                        tool_calls = { calls[1] }, call_message_ids = ids,
                        caller = caller_returning({ ["function"] = case.control }),
                        validated_tools = { ["function"] = validated["function"] },
                        message_id = "user", agent = { id = "agent:documents" }
                    })
                    local row = assert(row_of(captured, ids["function"]))
                    test.not_nil(row.metadata.control_operations)
                    test.is_nil(row.metadata.loaded_traits)
                end
            end)
        end)

        it("fails the turn when the state refresh after a durable control write fails", function()
            local ctx, _captured, calls, ids, validated = call_fixture()
            local persisted = 0
            ctx.writer.update_meta = function() persisted = persisted + 1; return true end
            ctx.reader.reset = function() return nil, "Session not found during reset" end
            ctx.agent_ctx.set_active_tools = function() return true end

            local continued = 0
            local bus = command_bus.new(ctx)
            ctx.queue_empty_callback = function() bus:stop(); return true end
            bus:mount_op_handler(consts.OP_TYPE.PROCESS_TOOLS, message_handlers.process_tools)
            bus:mount_op_handler(consts.OP_TYPE.AGENT_CONTINUE, function()
                continued = continued + 1
                return { completed = true }
            end)
            local caller = {
                set_strategy = function() end,
                execute = function(_self, _context, tools)
                    return { ["function"] = {
                        result = { value = "written", _control = { config = { tools = { "app:tool" } } } },
                        tool_call = tools["function"]
                    } }
                end
            }
            bus:queue_op({ type = consts.OP_TYPE.PROCESS_TOOLS,
                tool_calls = { calls[1] }, call_message_ids = ids, caller = caller,
                validated_tools = validated, message_id = "user", agent = { id = "agent:documents" } })

            local ok, err = bus:run()

            test.eq(persisted, 1)
            test.eq(continued, 0)
            test.is_nil(ok)
            test.contains(tostring(err), "Session not found during reset")
        end)

        it("rejects malformed tool controls without applying their effects", function()
            local malformed = {
                { control = "stop", message = "Invalid tool control: expected a table" },
                { control = { artifacts = "a" }, message = "Invalid tool control: artifacts must be a table" },
                { control = { context = 1 }, message = "Invalid tool control: context must be a table" },
                { control = { memory = true }, message = "Invalid tool control: memory must be a table" },
                { control = { config = "c" }, message = "Invalid tool control: config must be a table" },
            }
            for _, case in ipairs(malformed) do
                local ctx, captured, calls, ids, validated = call_fixture()
                local persisted = 0
                ctx.writer.update_meta = function() persisted = persisted + 1; return true end
                ctx.agent_ctx.set_active_tools = function() return true end

                local bus = command_bus.new(ctx)
                ctx.queue_empty_callback = function() bus:stop(); return true end
                bus:mount_op_handler(consts.OP_TYPE.PROCESS_TOOLS, message_handlers.process_tools)
                bus:mount_op_handler(consts.OP_TYPE.CONTROL_CONFIG, control_handlers.control_config)
                bus:mount_op_handler(consts.OP_TYPE.AGENT_CONTINUE, function() return { completed = true } end)
                local caller = {
                    set_strategy = function() end,
                    execute = function(_self, _context, tools)
                        return { ["function"] = {
                            result = { value = "written", _control = case.control },
                            tool_call = tools["function"]
                        } }
                    end
                }
                bus:queue_op({ type = consts.OP_TYPE.PROCESS_TOOLS,
                    tool_calls = { calls[1] }, call_message_ids = ids, caller = caller,
                    validated_tools = validated, message_id = "user", agent = { id = "agent:documents" } })

                bus:run()

                test.eq(persisted, 0)
                local function_row = nil
                for _, row in ipairs(captured.stored) do
                    if row.id == ids["function"] then function_row = row end
                end
                test.not_nil(function_row)
                test.eq((function_row or {}).metadata.status, consts.FUNC_STATUS.ERROR)
                test.contains(tostring((function_row or {}).metadata.result), case.message)
                test.is_nil((function_row or {}).metadata.control_operations)
            end
        end)

        it("applies the first call's effect before a later result write fails", function()
            local ctx, captured, calls, ids, validated = call_fixture()
            local applied = nil :: any
            local continued = 0
            ctx.agent_ctx.set_active_tools = function() end
            ctx.writer.update_meta = function(_self, updates)
                applied = updates.config
                return true
            end
            local original_update = ctx.writer.update_message_meta
            ctx.writer.update_message_meta = function(self, id, meta)
                if id == ids["private"] and meta.status == consts.FUNC_STATUS.SUCCESS then
                    return nil, "second result write failed"
                end
                return original_update(self, id, meta)
            end
            local bus = command_bus.new(ctx)
            bus:mount_op_handler(consts.OP_TYPE.PROCESS_TOOLS, message_handlers.process_tools)
            bus:mount_op_handler(consts.OP_TYPE.CONTROL_CONFIG, control_handlers.control_config)
            bus:mount_op_handler(consts.OP_TYPE.AGENT_CONTINUE, function()
                continued = continued + 1
                return { completed = true }
            end)
            local caller = {
                set_strategy = function() end,
                execute = function(_self, _context, tools)
                    return {
                        ["function"] = { result = { value = "first",
                            _control = { config = { tools = { "app:tool" } } } },
                            tool_call = tools["function"] },
                        ["private"] = { result = "second", tool_call = tools["private"] }
                    }
                end
            }
            bus:queue_op({ type = consts.OP_TYPE.PROCESS_TOOLS,
                tool_calls = { calls[1], calls[2] }, call_message_ids = ids, caller = caller,
                validated_tools = validated, message_id = "user", agent = { id = "agent:documents" } })

            local ok, err = bus:run()

            test.is_nil(ok)
            test.contains(tostring(err), "second result write failed")
            test.eq((captured.stored[1] :: any).metadata.status, consts.FUNC_STATUS.SUCCESS)
            test.eq(((captured.stored[1] :: any).metadata.result or {}).value, "first")
            test.eq((applied or {}).active_tools[1], "app:tool")
            test.eq((captured.stored[2] :: any).metadata.status, consts.FUNC_STATUS.ERROR)
            test.eq(continued, 0)
        end)
    end)

    describe("agent handoff", function()
        local function handoff_fixture(admit_first_user)
            local steps = { router = 0, help = 0 }
            local router = fake_agent(nil)
            router.id = "agent:router"
            router.step = function()
                steps.router = steps.router + 1
                return { result = "", tool_calls = { { id = "call-1", name = "switch_agent",
                    arguments = "{}", registry_id = "app:switch_agent" } } }
            end
            local help = {
                id = "agent:help", model = "model:help", tool_wrappers = {}, bindings = nil,
                agent_options = { session_input = { while_running = "steer" } },
                step = function()
                    steps.help = steps.help + 1
                    return { result = "Here is the answer from the help agent.", tool_calls = {} }
                end,
            }
            local ctx, captured = mock_ctx(router)
            local current = router
            ctx.agent_ctx = {
                current_model = router.model,
                load_agent = function() return current, nil end,
                get_current_agent = function() return current end,
                switch_to_agent = function(self, agent_id)
                    if agent_id ~= help.id then return nil, "unknown agent " .. tostring(agent_id) end
                    current = help
                    self.current_model = help.model
                    return true
                end,
            }
            local interactions = {} :: {any}
            ctx.writer.update_meta = function(_self, updates)
                if updates.meta and updates.meta.interaction then
                    table.insert(interactions, updates.meta.interaction)
                end
                return true
            end
            local announced = {} :: {string}
            ctx.upstream.update_session = function(_self, update)
                if update.agent then table.insert(announced, update.agent) end
            end
            local bus = command_bus.new(ctx)
            ctx.queue_empty_callback = function() bus:stop() end
            local original_new = tool_caller.new
            tool_caller.new = function()
                return {
                    set_strategy = function() end,
                    set_tool_wrappers = function() end,
                    set_wrapper_context = function() end,
                    validate = function(_self, calls)
                        local call = calls[1]
                        return { [call.id] = { valid = true, name = call.name, args = {},
                            registry_id = call.registry_id } }, nil
                    end,
                    execute = function(_self, _context, tools)
                        if ctx.stop_in_handoff then bus:request_stop() end
                        ctx.handoff_settled = true
                        return { ["call-1"] = { result = { _control = { config = { agent = help.id } } },
                            tool_call = tools["call-1"] } }
                    end,
                }
            end
            bus:mount_op_handler(consts.OP_TYPE.AGENT_STEP, message_handlers.agent_step)
            bus:mount_op_handler(consts.OP_TYPE.PROCESS_TOOLS, message_handlers.process_tools)
            bus:mount_op_handler(consts.OP_TYPE.AGENT_CONTINUE, message_handlers.agent_continue)
            if admit_first_user then
                local history = {}
                ctx.reader.messages = function()
                    return {
                        from_checkpoint = function(self) return self end,
                        all = function() return history, nil end,
                        last = function()
                            return { all = function()
                                if ctx.handoff_settled then
                                    -- The settled tool result is the final outgoing row.
                                    return { { message_id = "handoff-tool-result" } }, nil
                                end
                                local last = history[#history]
                                return last and { last } or {}, nil
                            end }
                        end,
                        count = function() return #history, nil end,
                    }
                end
                ctx.writer.admit_message = function()
                    history[#history + 1] = { message_id = "msg-user", type = consts.MSG_TYPE.USER,
                        data = "fact from the first routed user turn" }
                    return "msg-user", nil, false
                end
                ctx.upstream.message_received = function() end
                local accepted, accept_err = message_handlers.handle_message(ctx, {
                    data = { text = "fact from the first routed user turn" }, request_id = "req-1",
                })
                assert(not accept_err)
                assert(bus:queue_op(accepted.next_ops[1]))
            else
                bus:queue_op({ type = consts.OP_TYPE.AGENT_STEP,
                    message_id = "msg-user", request_id = "req-1", from_user = true })
            end
            return ctx, captured, bus, steps, interactions, announced,
                function() tool_caller.new = original_new end
        end

        it("keeps settled behavior proposals when a successful tool hands off", function()
            local ctx, captured, bus, steps, _, _, restore = handoff_fixture()
            local router = ctx.agent_ctx:get_current_agent()
            router.bindings = { lifecycle = {} }
            local writes = 0
            ctx.writer.set_context = function() writes = writes + 1; return true end
            message_handlers._lifecycle_runtime = { apply = function(_, payload)
                if payload.phase == "after_step" then
                    return { controls = {{ context = { session = { set = { retained = true } } } }} }
                end
                return {}
            end }
            local ok, err = bus:run()
            restore()
            message_handlers._lifecycle_runtime = nil
            test.is_nil(err)
            test.is_true(ok)
            test.eq(steps.help, 1, "the accepted handoff completed")
            test.eq(writes, 1, "a handoff must not discard the settled round's proposal")
            test.eq(stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)[1].metadata.behavior_control_state, "applied")
        end)

        it("suppresses behavior proposals when Stop arrives during a tool-driven handoff", function()
            local ctx, captured, bus, steps, _, _, restore = handoff_fixture()
            ctx.stop_in_handoff = true
            ctx.agent_ctx:get_current_agent().bindings = { lifecycle = {} }
            local writes = 0
            ctx.writer.set_context = function() writes = writes + 1; return true end
            message_handlers._lifecycle_runtime = { apply = function(_, payload)
                if payload.phase == "after_step" then
                    return { controls = {{ context = { session = { set = { must_not_apply = true } } } }} }
                end
                return {}
            end }
            local ok, err = bus:run()
            restore()
            message_handlers._lifecycle_runtime = nil
            test.is_nil(err)
            test.is_true(ok)
            test.eq(writes, 0)
            test.eq(steps.help, 0)
            test.eq(stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)[1].metadata.behavior_control_state, "cancelled")
        end)

        it("continues the turn with the new agent after a tool-driven agent switch", function()
            local ctx, captured, bus, steps, interactions, announced, restore = handoff_fixture()
            local ok, err = bus:run()
            restore()
            test.is_nil(err)
            test.is_true(ok)
            test.eq(steps.router, 1)
            test.eq(steps.help, 1)
            test.eq(ctx.config.agent_id, "agent:help")
            test.eq(ctx.config.model, "model:help")
            test.eq(announced[1], "agent:help")
            test.is_nil(ctx.turn_state.handoff)
            test.is_nil(ctx.turn_state.failed)
            local calls = stored_of_type(captured, consts.MSG_TYPE.FUNCTION)
            test.eq(#calls, 1)
            test.eq(calls[1].metadata.status, consts.FUNC_STATUS.SUCCESS)
            local answers = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)
            test.eq(answers[#answers].content, "Here is the answer from the help agent.")
            test.is_false(interactions[1].can_send)
            test.is_true(interactions[#interactions].can_send)
        end)

        it("bounds deferred deactivation after a first-turn tool handoff", function()
            local ctx, _captured, bus, steps, _interactions, _announced, restore = handoff_fixture(true)
            local router = ctx.agent_ctx:get_current_agent()
            router.bindings = { lifecycle = { { binding = "binding:router" } } }
            local transitions = {}
            message_handlers._lifecycle_runtime = {
                apply = function(_bindings, payload)
                    if payload.phase == "deactivate" then transitions[#transitions + 1] = payload end
                    return { applied = 1, messages = {} }, nil
                end,
            }

            local ok, err = bus:run()
            restore()
            message_handlers._lifecycle_runtime = nil
            test.is_nil(err)
            test.is_true(ok)
            test.eq(steps.router, 1)
            test.eq(steps.help, 1)
            test.eq(#transitions, 1)
            test.eq(transitions[1].agent.id, "agent:router")
            test.eq(transitions[1].refs.deactivation_range.to_id, "handoff-tool-result")
            test.is_nil(transitions[1].refs.deactivation_range.from_id,
                "the first admitted source turn has a valid open history start")
        end)

        it("does not attribute the retired agent history to its mid-turn successor", function()
            local ctx, _captured, bus, _steps, _interactions, _announced, restore = handoff_fixture(true)
            local router = ctx.agent_ctx:get_current_agent()
            router.bindings = { lifecycle = { { binding = "binding:router" } } }
            local switch = ctx.agent_ctx.switch_to_agent
            local latest = nil
            ctx.agent_ctx.switch_to_agent = function(self, id)
                local ok, err = switch(self, id)
                local successor = self:get_current_agent()
                successor.bindings = { lifecycle = { { binding = "binding:help" } } }
                local step = successor.step
                successor.step = function(...)
                    local result = step(...)
                    latest = "help-final"
                    return result
                end
                return ok, err
            end
            local messages = ctx.reader.messages
            ctx.reader.messages = function(...)
                local query = messages(...)
                query.last = function()
                    return { all = function()
                        return { { message_id = latest or (ctx.handoff_settled and "handoff-tool-result" or "msg-user") } }, nil
                    end }
                end
                return query
            end
            local transitions = {}
            message_handlers._lifecycle_runtime = {
                apply = function(_bindings, payload)
                    if payload.phase == "deactivate" then transitions[#transitions + 1] = payload end
                    return { applied = 1, messages = {} }, nil
                end,
            }
            local ok, err = bus:run()
            restore()
            test.is_nil(err)
            test.is_true(ok)
            test.is_nil(select(2, message_handlers.finish_turn(ctx)))
            test.is_nil(select(2, message_handlers.deactivate_current_agent(ctx, "session_finished")))
            message_handlers._lifecycle_runtime = nil
            test.eq(#transitions, 2)
            test.eq(transitions[2].agent.id, "agent:help")
            test.eq(transitions[2].refs.deactivation_range.to_id, "help-final")
            test.eq(transitions[2].refs.deactivation_range.from_id, "handoff-tool-result",
                "the successor range starts after the predecessor's settled tool result")
        end)

        it("does not start the new agent when Stop lands in the handoff round", function()
            local ctx, captured, bus, steps, _interactions, _announced, restore = handoff_fixture()
            ctx.stop_in_handoff = true
            local ok, err = bus:run()
            restore()
            test.is_nil(err)
            test.is_true(ok)
            test.eq(steps.router, 1)
            test.eq(steps.help, 0)
            test.eq(ctx.config.agent_id, "agent:help")
            local calls = stored_of_type(captured, consts.MSG_TYPE.FUNCTION)
            test.eq(calls[1].metadata.status, consts.FUNC_STATUS.SUCCESS)
        end)

        it("does not carry the pinned route over to the agent that takes over", function()
            local ctx, captured, bus, steps, _interactions, _announced, restore = handoff_fixture()
            local pin = { model = "backup", provider_id = "p.b", provider_model = "b-1" }
            local router = ctx.agent_ctx:load_agent()
            local original_router_step = assert(router.step)
            router.step = function(self, builder, runtime_options)
                local response = original_router_step(self, builder, runtime_options)
                response.route_pin = pin
                response.metadata = { route = pin, fallbacks = { { model = "primary", error_type = "server_error" } } }
                return response
            end
            local help_route = "unset"
            local original_switch = ctx.agent_ctx.switch_to_agent
            ctx.agent_ctx.switch_to_agent = function(self, agent_id)
                local ok, err = original_switch(self, agent_id)
                if ok then
                    local help = self:get_current_agent()
                    local original_help_step = help.step
                    help.step = function(hself, builder, runtime_options)
                        help_route = runtime_options.route
                        return original_help_step(hself, builder, runtime_options)
                    end
                end
                return ok, err
            end

            local ok, err = bus:run()
            restore()
            test.is_nil(err)
            test.is_true(ok)
            test.eq(steps.router, 1)
            test.eq(steps.help, 1)
            local answers = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)
            test.eq(answers[1].metadata.route.model, "backup", "the router's step was recorded with its route")
            test.is_nil(help_route)
            test.is_nil(ctx.turn_state.route)
        end)
    end)

    describe("route pinning", function()
        local pin = { model = "backup", provider_id = "p.b", provider_model = "b-1" }

        -- Falls back on its first step of a turn, then keeps answering with tool calls.
        local function pinning_agent(): (any, { any })
            local seen = {} :: { any }
            local agent = fake_agent(1000)
            agent.step = function(_self, _builder, runtime_options)
                table.insert(seen, { route = runtime_options.route })
                local response = {
                    result = "",
                    tokens = { prompt_tokens = 10, completion_tokens = 5, total_tokens = 15 },
                    tool_calls = { { id = "call-" .. tostring(#seen), name = "pack_document",
                        arguments = "{}", registry_id = "app:pack_document" } }
                }
                if runtime_options.route ~= nil then
                    response.route_pin = runtime_options.route
                    response.metadata = { route = runtime_options.route }
                else
                    response.route_pin = pin
                    response.metadata = { route = pin, fallbacks = { { model = "primary", provider_id = "p.a",
                        error_type = "server_error" } } }
                end
                return response
            end
            return agent, seen
        end

        it("passes the route pinned by an earlier step to the rest of the turn", function()
            local agent, seen = pinning_agent()
            local ctx, captured = mock_ctx(agent, { max_turn_iterations = 0, max_repeated_tool_calls = 0 })

            user_step(ctx)
            continue_step(ctx)
            continue_step(ctx)

            test.eq(#seen, 3)
            test.is_nil(seen[1].route)
            test.eq(seen[2].route, pin)
            test.eq(seen[3].route, pin)
            test.eq(ctx.turn_state.route, pin)

            local answers = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)
            test.eq(answers[1].metadata.route.model, "backup")
            test.eq(answers[1].metadata.fallbacks[1].error_type, "server_error")
        end)

        it("drops the fallback pin when the selected model changes in the same turn", function()
            local agent, seen = pinning_agent()
            local ctx = mock_ctx(agent, { max_turn_iterations = 0, max_repeated_tool_calls = 0 })
            user_step(ctx)
            ctx.agent_ctx.switch_to_model = function(_, model) agent.model = model; return true end
            local applied, err = control_handlers.control_config(ctx, { config_changes = { model = "model:new" } })
            test.is_nil(err)
            test.not_nil(applied)
            test.eq(ctx.config.model, "model:new")
            continue_step(ctx)
            test.is_nil(seen[2].route, "an old fallback route must not override an explicit model switch")
        end)

        it("drops the pin when a new user turn starts", function()
            local agent, seen = pinning_agent()
            local ctx = mock_ctx(agent, { max_turn_iterations = 0, max_repeated_tool_calls = 0 })

            user_step(ctx)
            continue_step(ctx)
            local finished, finish_err = message_handlers.finish_turn(ctx)
            test.is_nil(finish_err)
            test.is_true(finished.completed)
            test.eq(ctx.turn_state.route, pin, "the finished turn keeps its state until a new turn begins")

            message_handlers.agent_step(ctx, { message_id = "msg-user-2", request_id = "req-2", from_user = true })

            test.eq(#seen, 3)
            test.eq(seen[2].route, pin)
            test.is_nil(seen[3].route)
        end)

        it("keeps the pin when a later step reports none", function()
            local seen = {} :: { any }
            local agent = fake_agent(1000)
            agent.step = function(_self, _builder, runtime_options)
                table.insert(seen, { route = runtime_options.route })
                local response = {
                    result = "",
                    tokens = { prompt_tokens = 10, completion_tokens = 5, total_tokens = 15 },
                    tool_calls = { { id = "call-" .. tostring(#seen), name = "pack_document",
                        arguments = "{}", registry_id = "app:pack_document" } }
                }
                if #seen == 1 then response.route_pin = pin end
                return response
            end
            local ctx = mock_ctx(agent, { max_turn_iterations = 0, max_repeated_tool_calls = 0 })

            user_step(ctx)
            continue_step(ctx)
            continue_step(ctx)

            test.eq(seen[2].route, pin)
            test.eq(seen[3].route, pin)
        end)
    end)

    describe("stable request prefix", function()
        local original_lifecycle = message_handlers._lifecycle_runtime
        after_each(function() message_handlers._lifecycle_runtime = original_lifecycle end)

        local function recall_note(text: string, ids: {string}): table
            return { role = "developer", content = {{ type = "text", text = text }},
                metadata = { memory_ids = ids, preserve_position = true } }
        end

        local function tool_response(extra: table?): table
            local response = { result = "", tool_calls = {{ id = "call-1", name = "pack_document",
                arguments = "{}", registry_id = "app:pack_document" }} }
            for key, value in pairs(extra or {}) do response[key] = value end
            return response
        end

        -- Serves the stored rows back through the reader, after the user message
        -- that opened the turn, so each step builds its prompt from history.
        local function serve_history(ctx: any, captured: any)
            local query = {}
            function query:from_checkpoint() return self end
            function query:after(_message_id) return self end
            function query:count() return #captured.stored + 1, nil end
            function query:all()
                local rows = {{ message_id = "msg-user", type = consts.MSG_TYPE.USER,
                    data = "Pack the document.", metadata = {} }}
                for _, row in ipairs(captured.stored) do
                    rows[#rows + 1] = { message_id = row.id, type = row.type, data = row.content, metadata = row.metadata }
                end
                return rows, nil
            end
            ctx.reader.messages = function() return query end
        end

        local function provider_view(messages: {any}): {string}
            local view = {}
            for _, message in ipairs(messages) do
                if message.role ~= "cache_marker" then
                    view[#view + 1] = json.encode({ role = message.role, content = message.content,
                        name = message.name, function_call = message.function_call,
                        positional = type(message.metadata) == "table" and message.metadata.preserve_position == true })
                end
            end
            return view
        end

        local function assert_prefix(earlier: {string}, later: {string})
            test.ok(#later >= #earlier, "a later request must extend the earlier one")
            for index, entry in ipairs(earlier) do
                test.eq(later[index], entry, "request diverges at message " .. tostring(index))
            end
        end

        it("asks every step for stale thinking removal", function()
            local seen = {}
            local agent = fake_agent(nil)
            agent.step = function(_self, _builder, runtime_options)
                seen[#seen + 1] = runtime_options
                return tool_response()
            end
            local ctx = mock_ctx(agent, { max_turn_iterations = 0, max_repeated_tool_calls = 0 })

            user_step(ctx)
            continue_step(ctx)

            test.eq(#seen, 2)
            for _, options in ipairs(seen) do
                test.is_nil(options.persist_context_notes, "recall needs no host opt-in")
                test.is_true(options.drop_stale_thinking)
                test.eq(type(options.thinking_is_current), "function")
            end
        end)

        it("persists context notes in order before the step output it produced", function()
            local agent = fake_agent(nil)
            agent.step = function()
                return tool_response({ prefix_fingerprint = "fp-1",
                    metadata = { thinking_blocks = {{ type = "thinking", thinking = "plan", signature = "sig" }} },
                    memory_recall = { memory_ids = { "mem-1", "mem-2" }, count = 2 },
                    context_notes = { recall_note("First recall", { "mem-1" }), recall_note("Second recall", { "mem-2" }) } })
            end
            local ctx, captured = mock_ctx(agent)

            local result, err = user_step(ctx)

            test.is_nil(err)
            test.not_nil((find_op(result.next_ops, consts.OP_TYPE.PROCESS_TOOLS)))
            local types = {}
            for _, row in ipairs(captured.stored) do types[#types + 1] = row.type end
            test.eq(table.concat(types, ","), "developer,developer,assistant,function")
            test.eq(captured.stored[1].content, "First recall")
            test.eq(captured.stored[1].metadata.memory_ids[1], "mem-1")
            test.is_true(captured.stored[1].metadata.preserve_position)
            test.eq(captured.stored[2].content, "Second recall")
            test.eq(captured.stored[2].metadata.memory_ids[1], "mem-2")
            local assistant = captured.stored[3]
            test.eq(assistant.metadata.prefix_fingerprint, "fp-1")
            test.eq(assistant.metadata.thinking_blocks[1].signature, "sig")
            test.is_nil(assistant.metadata.memory_ids, "recall ids live on the persisted notes")
        end)

        it("persists context notes before truncated and cancelled text", function()
            local cases = {
                { result = "partial", truncated = true, truncation_reason = "tool_calls" },
                { stopped = true, result = "streamed", finish_reason = "cancelled" },
            }
            for _, case in ipairs(cases) do
                local agent = fake_agent(nil)
                case.context_notes = { recall_note("Recalled", { "mem-1" }) }
                agent.step = function() return case end
                local ctx, captured = mock_ctx(agent)

                local _, err = user_step(ctx)

                test.is_nil(err)
                test.eq(captured.stored[1].type, consts.MSG_TYPE.DEVELOPER)
                test.eq(captured.stored[1].content, "Recalled")
                test.eq(captured.stored[2].type, consts.MSG_TYPE.ASSISTANT)
                test.eq(captured.stored[2].content, case.result)
            end
        end)

        it("discards context notes with discarded step output", function()
            local cases = {
                { stopped = true, result = "", finish_reason = "cancelled" },
                { result = "", truncated = true, truncation_reason = "tool_calls" },
                { result = "", memory_recall = { memory_ids = { "mem-1" }, count = 1 } },
            }
            for _, case in ipairs(cases) do
                local agent = fake_agent(nil)
                case.context_notes = { recall_note("Recalled", { "mem-1" }) }
                agent.step = function() return case end
                local ctx, captured = mock_ctx(agent)

                user_step(ctx)

                for _, row in ipairs(captured.stored) do
                    test.is_false(row.content == "Recalled", "notes of a discarded output are not persisted")
                    test.is_false(row.type == consts.MSG_TYPE.ASSISTANT, "no output, no assistant row")
                end
            end
        end)

        it("records the generation checkpoint on every persisted assistant response", function()
            for _, checkpoint in ipairs({ false, "checkpoint-2" }) do
                for _, response in ipairs({
                    tool_response({ prefix_fingerprint = "fp", metadata = { generation_checkpoint_id = "untrusted" } }),
                    { result = "partial", truncated = true, truncation_reason = "tool_calls" },
                    { result = "streamed", stopped = true },
                }) do
                    local seen
                    local agent = fake_agent(nil)
                    agent.step = function(_self, _builder, options)
                        seen = options
                        return response
                    end
                    local ctx, captured = mock_ctx(agent)
                    ctx.reader.get_context = function(_self, key)
                        if key == consts.CONTEXT_KEYS.CURRENT_CHECKPOINT_ID then return checkpoint or nil end
                        return nil
                    end

                    local _, err = user_step(ctx)

                    test.is_nil(err)
                    local rows = stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)
                    test.eq(#rows, 1)
                    test.eq(rows[1].metadata.generation_checkpoint_id, checkpoint or "",
                        "assistant generation checkpoint comes from the session")
                    if response.prefix_fingerprint then
                        test.is_true(seen.thinking_is_current(rows[1], "fp"), "the current round stays current")
                    end
                end
            end
        end)

        it("rejects thinking on legacy rows without a generation checkpoint", function()
            for _, checkpoint in ipairs({ false, "checkpoint-2" }) do
                local seen
                local agent = fake_agent(nil)
                agent.step = function(_self, _builder, options)
                    seen = options
                    return tool_response()
                end
                local ctx = mock_ctx(agent)
                ctx.reader.get_context = function(_self, key)
                    if key == consts.CONTEXT_KEYS.CURRENT_CHECKPOINT_ID then return checkpoint or nil end
                    return nil
                end
                local _, err = user_step(ctx)
                test.is_nil(err)
                test.is_false(seen.thinking_is_current({ metadata = {
                    prefix_fingerprint = "fp", checkpoint_id = checkpoint or nil,
                } }, "fp"), "rows without generation_checkpoint_id are stale")
            end
        end)

        it("keeps thinking only under the fingerprint and checkpoint that produced it", function()
            local seen
            local agent = fake_agent(nil)
            agent.step = function(_self, _builder, runtime_options)
                seen = runtime_options
                return tool_response()
            end
            local ctx = mock_ctx(agent)
            ctx.reader.get_context = function(_self, key)
                if key == consts.CONTEXT_KEYS.CURRENT_CHECKPOINT_ID then return "checkpoint-2" end
                return nil
            end

            user_step(ctx)

            local is_current = seen.thinking_is_current
            test.is_true(is_current({ metadata = { prefix_fingerprint = "fp", generation_checkpoint_id = "checkpoint-2" } }, "fp"))
            test.is_false(is_current({ metadata = { prefix_fingerprint = "other", generation_checkpoint_id = "checkpoint-2" } }, "fp"))
            test.is_false(is_current({ metadata = { prefix_fingerprint = "fp", generation_checkpoint_id = "checkpoint-1" } }, "fp"),
                "compaction removed the history these blocks were produced after")
            test.is_false(is_current({ metadata = { generation_checkpoint_id = "checkpoint-2" } }, "fp"))
        end)

        it("persists one positional time note after the user message of each turn", function()
            local requests = {}
            local agent = fake_agent(nil)
            agent.agent_options = { turn_context = { time = { timezone = "UTC" } } }
            agent.step = function(_self, builder)
                requests[#requests + 1] = builder:get_messages()
                return tool_response()
            end
            local ctx, captured = mock_ctx(agent, { max_turn_iterations = 0, max_repeated_tool_calls = 0 })
            serve_history(ctx, captured)

            user_step(ctx)
            continue_step(ctx)

            local notes = stored_of_type(captured, consts.MSG_TYPE.SYSTEM)
            test.eq(#notes, 1, "tool continuation steps add no turn note")
            test.eq(captured.stored[1].type, consts.MSG_TYPE.SYSTEM)
            test.contains(notes[1].content, "The current date and time is ")
            test.is_true(notes[1].metadata.preserve_position)
            test.eq(notes[1].metadata.system_action, "turn_context")
            test.eq(notes[1].metadata.source_id, "msg-user")
            local first = provider_view(requests[1])
            test.eq(first[#first], (json.encode({ role = "system", content = {{ type = "text", text = notes[1].content }},
                positional = true })), "the note follows the user message in the first request")
            test.contains(first[#first - 1], "Pack the document.")
            assert_prefix(first, provider_view(requests[2]))
        end)

        describe("expired thinking", function()
            local EXPIRES = { prompt_cache = { drop_expired_thinking = true } }
            local resolve_model = message_handlers._resolve_model
            after_each(function() message_handlers._resolve_model = resolve_model end)

            local function written(ttl: string): table
                return { prompt_tokens = 10, completion_tokens = 2, cache_write_by_ttl = { [ttl] = 100 } }
            end

            local function stamp(seconds_ago: number): string
                return time.unix(time.now():unix() - seconds_ago, 0):utc():format(time.RFC3339NANO)
            end

            local function conversation(agent_options: table?, last_date: any): (any, {any}, {any}, any)
                local requests = {}
                local agent = fake_agent(nil)
                agent.agent_options = agent_options or {}
                agent.tool_rounds = 0
                agent.step = function(self, builder, options)
                    local _, err = builder:drop_stale_thinking(function(message)
                        return options.thinking_is_current(message, "fp")
                    end)
                    assert(not err, err)
                    local view = {}
                    for _, message in ipairs(builder:get_messages()) do
                        if message.role ~= "cache_marker" then
                            local blocks = type(message.metadata) == "table" and message.metadata.thinking_blocks or nil
                            view[#view + 1] = json.encode({ role = message.role, content = message.content,
                                call = message.function_call, thinking = blocks and blocks[1].signature or nil })
                        end
                    end
                    if self.inspect_prompt then self.inspect_prompt(builder:get_messages()) end
                    requests[#requests + 1] = view
                    local thinking = {{ type = "thinking", thinking = "", signature = "step-" .. #requests }}
                    if self.tool_rounds > 0 then
                        self.tool_rounds = self.tool_rounds - 1
                        return tool_response({ prefix_fingerprint = "fp", tokens = self.tokens,
                            metadata = { thinking_blocks = thinking } })
                    end
                    return { result = "Answer " .. #requests .. ".", prefix_fingerprint = "fp", tokens = self.tokens,
                        metadata = { thinking_blocks = thinking } }
                end
                local ctx, captured = mock_ctx(agent, { max_turn_iterations = 0, max_repeated_tool_calls = 0 })
                local history = {
                    { message_id = "msg-earlier", type = consts.MSG_TYPE.USER, data = "Earlier request.",
                        metadata = {}, date = stamp(7200) },
                    { message_id = "answer-earlier", type = consts.MSG_TYPE.ASSISTANT, data = "Earlier answer.",
                        date = last_date, metadata = { prefix_fingerprint = "fp", generation_checkpoint_id = "",
                            thinking_blocks = {{ type = "thinking", thinking = "", signature = "earlier" }} } },
                }
                local add_message = ctx.writer.add_message
                ctx.writer.add_message = function(self, msg_type, content, metadata)
                    local id, err = add_message(self, msg_type, content, metadata)
                    history[#history + 1] = { message_id = id, type = msg_type, data = content,
                        metadata = captured.stored[#captured.stored].metadata, date = stamp(0) }
                    return id, err
                end
                ctx.writer.admit_message = function(_self, msg_type, content, metadata)
                    local id = "msg-user-" .. tostring(#history + 1)
                    history[#history + 1] = { message_id = id, type = msg_type, data = content,
                        metadata = metadata, date = stamp(0) }
                    return id, nil, false
                end
                ctx.writer.update_message_meta = function(_self, id, meta)
                    for _, row in ipairs(history) do
                        if row.message_id == id then
                            for key, value in pairs(meta) do row.metadata[key] = value end
                            return true
                        end
                    end
                    return nil, "message not found"
                end
                local query = {}
                function query:from_checkpoint() return self end
                function query:after(_message_id) return self end
                function query:count() return #history, nil end
                function query:all() return history, nil end
                function query:last(_limit)
                    return { all = function() return { history[#history] }, nil end }
                end
                ctx.reader.messages = function() return query end
                ctx.upstream.message_received = function() end
                return ctx, history, requests, agent
            end

            local function send(ctx: any, text: string): any
                local accepted, err = message_handlers.handle_message(ctx, { data = { text = text }, request_id = "req-" .. text })
                assert(not err, err)
                local _, step_err = message_handlers.agent_step(ctx, accepted.next_ops[1])
                assert(not step_err, step_err)
                return accepted.next_ops[1]
            end

            local function row_of(history: {any}, id: string): any
                for _, row in ipairs(history) do
                    if row.message_id == id then return row end
                end
                return nil
            end

            local function pause(ctx: any, history: {any}, seconds: number)
                history[#history].date = stamp(seconds)
                ctx.model_step_at = time.now():unix() - seconds
                if ctx.model_cache_expires_at then ctx.model_cache_expires_at = ctx.model_cache_expires_at - seconds end
            end

            local function thinking_sent(view: {string}): string
                local signatures = {}
                for _, entry in ipairs(view) do
                    local signature = json.decode(entry).thinking
                    if signature then signatures[#signatures + 1] = signature end
                end
                return table.concat(signatures, ",")
            end

            it("stops replaying earlier thinking on a turn that starts after the cache lifetime", function()
                local ctx, history, requests = conversation(EXPIRES, stamp(400))

                local op = send(ctx, "next")

                test.is_true(row_of(history, op.message_id).metadata.expires_thinking)
                test.eq(thinking_sent(requests[1]), "")
                test.is_nil(ctx.turn_state.idle_seconds)
            end)

            it("extends the first request of that turn on its later steps", function()
                local ctx, _, requests, agent = conversation(EXPIRES, stamp(400))
                agent.tool_rounds = 1

                local op = send(ctx, "next")
                local _, err = message_handlers.agent_continue(ctx, { message_id = op.message_id, request_id = op.request_id })

                test.is_nil(err)
                test.eq(thinking_sent(requests[2]), "step-1")
                assert_prefix(requests[1], requests[2])
            end)

            it("keeps earlier thinking while the cache is alive", function()
                local ctx, history, requests = conversation(EXPIRES, stamp(240))

                local op = send(ctx, "next")

                test.is_nil(row_of(history, op.message_id).metadata.expires_thinking)
                test.eq(thinking_sent(requests[1]), "earlier")
            end)

            it("keeps earlier thinking unless the agent opts in", function()
                for _, options in ipairs({ {}, { prompt_cache = { ttl = "5m" } },
                    { prompt_cache = { drop_expired_thinking = "yes" } } }) do
                    local ctx, history, requests = conversation(options, stamp(7200))

                    local op = send(ctx, "next")

                    test.is_nil(row_of(history, op.message_id).metadata.expires_thinking)
                    test.eq(thinking_sent(requests[1]), "earlier")
                end
            end)

            it("measures the idle time against the configured cache lifetime", function()
                local hour = { prompt_cache = { ttl = "1h", drop_expired_thinking = true } }
                for _, case in ipairs({
                    { options = hour, idle = 3000, sent = "earlier" },
                    { options = hour, idle = 3630, sent = "earlier" },
                    { options = hour, idle = 3700, sent = "" },
                    { options = { prompt_cache = { ttl = "5m", drop_expired_thinking = true } }, idle = 330, sent = "earlier" },
                    { options = { prompt_cache = { ttl = "5m", drop_expired_thinking = true } }, idle = 400, sent = "" },
                    { options = { prompt_cache = { ttl = "2h", drop_expired_thinking = true } }, idle = 86400, sent = "earlier" },
                    { options = { prompt_cache = { ttl = 3600, drop_expired_thinking = true } }, idle = 86400, sent = "earlier" },
                }) do
                    local ctx, _, requests = conversation(case.options, stamp(case.idle))

                    send(ctx, "next")

                    test.eq(thinking_sent(requests[1]), case.sent,
                        "idle " .. tostring(case.idle) .. " under ttl " .. tostring(case.options.prompt_cache.ttl))
                end
            end)

            it("reads stored dates in every shape and ignores unreadable ones", function()
                for _, case in ipairs({
                    { date = time.now():unix() - 7200, sent = "" },
                    { date = "2020-01-01T00:00:00Z", sent = "" },
                    { date = "2020-01-01T00:00:00.123456789+02:00", sent = "" },
                    { date = "yesterday", sent = "earlier" },
                    { date = "", sent = "earlier" },
                    { date = false, sent = "earlier" },
                    { date = {}, sent = "earlier" },
                }) do
                    local ctx, _, requests = conversation(EXPIRES, case.date)

                    send(ctx, "next")

                    test.eq(thinking_sent(requests[1]), case.sent, "date " .. tostring(case.date))
                end
            end)

            it("keeps earlier thinking when the last message has no date", function()
                local ctx, history, requests = conversation(EXPIRES, stamp(7200))
                history[#history].date = nil

                send(ctx, "next")

                test.eq(thinking_sent(requests[1]), "earlier")
            end)

            it("keeps earlier thinking when the mark cannot be stored", function()
                local ctx, _, requests = conversation(EXPIRES, stamp(7200))
                ctx.writer.update_message_meta = function() return nil, "storage unavailable" end

                send(ctx, "next")

                test.eq(thinking_sent(requests[1]), "earlier")
            end)

            it("never brings expired thinking back", function()
                local ctx, history, requests, agent = conversation(EXPIRES, stamp(7200))

                send(ctx, "first")
                test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                agent.agent_options = {}
                send(ctx, "second")

                test.eq(thinking_sent(requests[#requests]), "step-1", "the turn after the mark keeps its own blocks")
                local marks = 0
                for _, row in ipairs(history) do
                    if row.metadata.expires_thinking then marks = marks + 1 end
                end
                test.eq(marks, 1)
            end)

            it("moves forward with each turn that starts after the cache lifetime", function()
                local ctx, history, requests = conversation(EXPIRES, stamp(7200))

                send(ctx, "first")
                test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                pause(ctx, history, 7200)
                send(ctx, "second")

                test.eq(thinking_sent(requests[#requests]), "")
            end)

            it("keeps the blocks of a turn that follows without a pause", function()
                local ctx, history, requests = conversation(EXPIRES, stamp(7200))

                send(ctx, "first")
                test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                local op = send(ctx, "second")

                test.is_nil(row_of(history, op.message_id).metadata.expires_thinking)
                test.eq(thinking_sent(requests[#requests]), "step-1")
            end)

            it("keeps the tool round that an interrupted turn left behind", function()
                local ctx, history, requests, agent = conversation(EXPIRES, stamp(7200))
                agent.tool_rounds = 1
                send(ctx, "first")
                test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                pause(ctx, history, 7200)
                agent.tool_rounds = 1

                local op = send(ctx, "second")
                local _, err = message_handlers.agent_continue(ctx, { message_id = op.message_id, request_id = op.request_id })

                test.is_nil(err)
                test.is_true(row_of(history, op.message_id).metadata.expires_thinking)
                test.eq(thinking_sent(requests[2]), "step-1")
                test.eq(thinking_sent(requests[3]), "step-1,step-2")
                assert_prefix(requests[2], requests[3])
            end)

            it("preserves Claude and Bedrock thinking through a tool loop across an idle gap", function()
                for _, mapper in ipairs({ claude_mapper, bedrock_mapper }) do
                    local ctx, history, _, agent = conversation(EXPIRES, stamp(7200))
                    local signatures = {}
                    agent.inspect_prompt = function(messages)
                        local sent = {}
                        for _, message in ipairs(mapper.map_messages(messages).messages) do
                            for _, part in ipairs(message.content) do
                                local reasoning = part.reasoningContent and part.reasoningContent.reasoningText
                                if part.type == "thinking" then sent[#sent + 1] = part.signature
                                elseif reasoning then sent[#sent + 1] = reasoning.signature end
                            end
                        end
                        signatures[#signatures + 1] = table.concat(sent, ",")
                    end
                    agent.tool_rounds = 2
                    local op = send(ctx, "next")
                    pause(ctx, history, 7200)
                    test.is_nil(select(2, message_handlers.agent_continue(ctx,
                        { message_id = op.message_id, request_id = op.request_id })))
                    pause(ctx, history, 7200)
                    test.is_nil(select(2, message_handlers.agent_continue(ctx,
                        { message_id = op.message_id, request_id = op.request_id })))
                    test.eq(signatures[1], "", "only completed earlier turns expire")
                    test.eq(signatures[2], "step-1")
                    test.eq(signatures[3], "step-1,step-2")
                end
            end)

            it("counts a step that stored no message as activity", function()
                local ctx, history, requests, agent = conversation(EXPIRES, stamp(30))
                local step = agent.step
                agent.step = function(...)
                    step(...)
                    return { stopped = true, result = "" }
                end
                send(ctx, "first")
                test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                agent.step = step
                for _, row in ipairs(history) do row.date = stamp(7200) end

                local op = send(ctx, "second")

                test.is_nil(row_of(history, op.message_id).metadata.expires_thinking)
                test.eq(thinking_sent(requests[#requests]), "earlier")
            end)

            it("counts a step that stored no message after the process has restarted", function()
                local hour = { prompt_cache = { ttl = "1h", drop_expired_thinking = true } }
                for _, case in ipairs({ { since_step = 3100, marked = nil, sent = "earlier,step-1" },
                    { since_step = 3700, marked = true, sent = "earlier,step-1" } }) do
                    local ctx, history, requests, agent = conversation(hour, stamp(30))
                    local meta = {}
                    ctx.writer.update_meta = function(_self, updates)
                        for key, value in pairs(updates.meta or {}) do meta[key] = value end
                        return true
                    end
                    ctx.reader.state = function() return { title = "t", meta = meta, config = {} } end
                    agent.tool_rounds = 1
                    local op = send(ctx, "first")
                    local step = agent.step
                    agent.step = function(...)
                        step(...)
                        return { result = "" }
                    end
                    test.is_nil(select(2, message_handlers.agent_continue(ctx,
                        { message_id = op.message_id, request_id = op.request_id })))
                    test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                    agent.step = step
                    test.eq(type(meta.model_step_at), "number", "the turn end stores the time of its last model step")

                    for _, row in ipairs(history) do row.date = stamp(3700) end
                    meta.model_step_at = time.now():unix() - case.since_step
                    ctx.model_step_at = nil
                    local second = send(ctx, "second")

                    test.eq(row_of(history, second.message_id).metadata.expires_thinking, case.marked)
                    test.eq(thinking_sent(requests[#requests]), case.sent)
                end
            end)

            it("measures from the stored messages once the process has restarted", function()
                local ctx, history, requests = conversation(EXPIRES, stamp(30))
                send(ctx, "first")
                test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                for _, row in ipairs(history) do row.date = stamp(7200) end
                ctx.model_step_at = nil

                local op = send(ctx, "second")

                test.is_true(row_of(history, op.message_id).metadata.expires_thinking)
                test.eq(thinking_sent(requests[#requests]), "")
            end)

            it("waits for the lifetime the provider reported for its cache writes", function()
                for _, case in ipairs({ { idle = 400, marked = nil, sent = "earlier,step-1" },
                    { idle = 3700, marked = true, sent = "" } }) do
                    local ctx, history, requests, agent = conversation(EXPIRES, stamp(30))
                    agent.tokens = written("1h")
                    send(ctx, "first")
                    test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                    pause(ctx, history, case.idle)

                    local op = send(ctx, "second")

                    test.eq(row_of(history, op.message_id).metadata.expires_thinking, case.marked)
                    test.eq(thinking_sent(requests[#requests]), case.sent)
                end
            end)

            it("preserves the latest expiry when a later cache write is shorter", function()
                local ctx, history, requests, agent = conversation(EXPIRES, stamp(30))
                agent.tokens = written("1h")
                send(ctx, "first")
                test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                local expiry = ctx.model_cache_expires_at
                test.eq(type(expiry), "number")
                agent.tokens = written("5m")
                send(ctx, "second")
                test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                test.eq(ctx.model_cache_expires_at, expiry)
                pause(ctx, history, 400)

                local op = send(ctx, "third")

                test.is_nil(row_of(history, op.message_id).metadata.expires_thinking)
                test.eq(thinking_sent(requests[#requests]), "earlier,step-1,step-2")
            end)

            it("refreshes the outstanding lifetime on a cache read", function()
                local ctx, history, _, agent = conversation(EXPIRES, stamp(30))
                agent.tokens = written("1h")
                send(ctx, "first")
                test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                pause(ctx, history, 3000)
                agent.tokens = written("5m")
                agent.tokens.cache_read_tokens = 100
                send(ctx, "second")
                test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                test.is_true(ctx.model_cache_expires_at >= time.now():unix() + 3600)
                pause(ctx, history, 700)

                local op = send(ctx, "third")

                test.is_nil(row_of(history, op.message_id).metadata.expires_thinking)
            end)

            for _, case in ipairs({ { label = "unset", options = {} },
                { label = "false", options = { prompt_cache = { drop_expired_thinking = false } } } }) do
                it("keeps metadata and resolver work identical when the option is " .. case.label, function()
                    local asked = 0
                    message_handlers._resolve_model = function()
                        asked = asked + 1
                        return { providers = { { drop_expired_thinking = true, options = { cache_ttl = "1h" } } } }
                    end
                    local ctx, _, _, agent = conversation(case.options, stamp(7200))
                    local meta: {[string]: any} = { preserved = "untouched" }
                    ctx.reader.state = function() return { title = "t", meta = meta, config = {} } end
                    ctx.writer.update_meta = function(_self, update)
                        for key, value in pairs(update.meta or {}) do meta[key] = value end
                        return true
                    end
                    agent.tokens = written("1h")
                    send(ctx, "next")
                    test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                    test.eq(asked, 0)
                    local keys = {}
                    for key in pairs(meta) do keys[#keys + 1] = key end
                    table.sort(keys)
                    test.eq(table.concat(keys, ","), "interaction,preserved,tokens")
                    test.eq(meta.preserved, "untouched")
                    test.eq(meta.interaction, ctx.interaction)
                    test.eq(meta.tokens.prompt_tokens, 10)
                    test.eq(meta.tokens.completion_tokens, 2)
                    local token_fields = 0
                    for _ in pairs(meta.tokens) do token_fields = token_fields + 1 end
                    test.eq(token_fields, 2)
                    test.is_nil(ctx.model_step_at)
                    test.is_nil(ctx.model_cache_ttl)
                    test.is_nil(ctx.model_cache_expires_at)
                end)
            end

            it("refreshes the remembered lifetime on a read after its estimated expiry", function()
                local ctx, history, _, agent = conversation(EXPIRES, stamp(30))
                agent.tokens = written("1h")
                agent.tool_rounds = 1
                local op = send(ctx, "first")
                pause(ctx, history, 3700)
                agent.tokens = written("5m")
                agent.tokens.cache_read_tokens = 100

                test.is_nil(select(2, message_handlers.agent_continue(ctx,
                    { message_id = op.message_id, request_id = op.request_id })))

                test.eq(ctx.model_cache_ttl, "1h")
                test.is_true(ctx.model_cache_expires_at >= time.now():unix() + 3600)
            end)

            it("stops tracking writes when an opted-in agent disables the feature", function()
                local ctx, _, _, agent = conversation(EXPIRES, stamp(30))
                local meta = {}
                local tracking_writes = 0
                ctx.reader.state = function() return { title = "t", meta = meta, config = {} } end
                ctx.writer.update_meta = function(_self, update)
                    if update.meta and update.meta.model_step_at then tracking_writes = tracking_writes + 1 end
                    for key, value in pairs(update.meta or {}) do meta[key] = value end
                    return true
                end
                agent.tokens = written("1h")
                send(ctx, "first")
                test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                test.eq(tracking_writes, 1)
                local saved = json.encode({ meta.model_step_at, meta.model_cache_ttl, meta.model_cache_expires_at })
                for _, options in ipairs({ {}, { prompt_cache = { drop_expired_thinking = false } } }) do
                    agent.agent_options = options
                    send(ctx, "disabled")
                    test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                    test.eq(tracking_writes, 1)
                    test.eq(json.encode({ meta.model_step_at, meta.model_cache_ttl, meta.model_cache_expires_at }), saved)
                end
            end)

            it("keeps the reported lifetime while later steps report none", function()
                local ctx, history, requests, agent = conversation(EXPIRES, stamp(30))
                agent.tokens = written("1h")
                send(ctx, "first")
                test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                agent.tokens = { prompt_tokens = 10, completion_tokens = 2 }
                send(ctx, "second")
                test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                pause(ctx, history, 400)

                local op = send(ctx, "third")

                test.is_nil(row_of(history, op.message_id).metadata.expires_thinking)
                test.eq(thinking_sent(requests[#requests]), "earlier,step-1,step-2")
            end)

            it("keeps earlier thinking when the provider reports a lifetime it does not know", function()
                local ctx, history, requests, agent = conversation(EXPIRES, stamp(30))
                agent.tokens = written("30m")
                send(ctx, "first")
                test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                pause(ctx, history, 86400)

                local op = send(ctx, "second")

                test.is_nil(row_of(history, op.message_id).metadata.expires_thinking)
                test.eq(thinking_sent(requests[#requests]), "earlier,step-1")
            end)

            it("reads the reported lifetime back after the process has restarted", function()
                for _, case in ipairs({ { idle = 400, marked = nil }, { idle = 3700, marked = true } }) do
                    local ctx, history, _, agent = conversation(EXPIRES, stamp(30))
                    local meta = {}
                    ctx.writer.update_meta = function(_self, updates)
                        for key, value in pairs(updates.meta or {}) do meta[key] = value end
                        return true
                    end
                    ctx.reader.state = function() return { title = "t", meta = meta, config = {} } end
                    agent.tokens = written("1h")
                    send(ctx, "first")
                    test.is_nil(select(2, message_handlers.finish_turn(ctx)))
                    test.eq(meta.model_cache_ttl, "1h", "the turn end stores the lifetime of its cache writes")

                    for _, row in ipairs(history) do row.date = stamp(case.idle) end
                    meta.model_step_at = time.now():unix() - case.idle
                    meta.model_cache_expires_at = meta.model_cache_expires_at - case.idle
                    ctx.model_step_at, ctx.model_cache_ttl, ctx.model_cache_expires_at = nil, nil, nil
                    local op = send(ctx, "second")

                    test.eq(row_of(history, op.message_id).metadata.expires_thinking, case.marked)
                end
            end)

            it("takes the lifetime from the model card only after agent opt-in", function()
                local asked = {}
                message_handlers._resolve_model = function(model)
                    asked[#asked + 1] = model
                    return { providers = { { drop_expired_thinking = true, options = { cache_ttl = "1h" } } } }
                end
                for _, case in ipairs({ { idle = 400, sent = "earlier" }, { idle = 3700, sent = "" } }) do
                    local ctx, _, requests = conversation(EXPIRES, stamp(case.idle))

                    send(ctx, "next")

                    test.eq(thinking_sent(requests[1]), case.sent, "idle " .. tostring(case.idle))
                end
                test.eq(asked[#asked], "model:test")
            end)

            it("requires agent opt-in and lets its lifetime override the model card", function()
                local asked = 0
                message_handlers._resolve_model = function()
                    asked = asked + 1
                    return { providers = { { drop_expired_thinking = true, options = { cache_ttl = "1h" } } } }
                end
                for _, case in ipairs({
                    { options = { prompt_cache = { drop_expired_thinking = false } }, idle = 86400, sent = "earlier" },
                    { options = { prompt_cache = { ttl = "5m" } }, idle = 400, sent = "earlier" },
                    { options = { prompt_cache = { ttl = "5m", drop_expired_thinking = true } }, idle = 400, sent = "" },
                    { options = { prompt_cache = { ttl = "2h" } }, idle = 86400, sent = "earlier" },
                }) do
                    local ctx, _, requests = conversation(case.options, stamp(case.idle))

                    send(ctx, "next")

                    test.eq(thinking_sent(requests[1]), case.sent)
                end
                test.eq(asked, 0)
            end)

            it("reads the model card only from its first route", function()
                message_handlers._resolve_model = function()
                    return { providers = { { options = { cache_ttl = "1h" } }, { options = { cache_ttl = "5m" } } } }
                end
                local ctx, _, requests = conversation(EXPIRES, stamp(400))

                send(ctx, "next")

                test.eq(thinking_sent(requests[1]), "earlier")
            end)

            it("keeps earlier thinking when the model card cannot be read", function()
                for _, resolve in ipairs({
                    function() error("registry unavailable") end,
                    function() return nil, "not found" end,
                    function() return "card" end,
                    function() return { providers = "none" } end,
                    function() return { providers = { "route" } } end,
                    function() return { providers = { { drop_expired_thinking = "yes" } } } end,
                }) do
                    message_handlers._resolve_model = resolve
                    local ctx, _, requests = conversation({}, stamp(86400))

                    send(ctx, "next")

                    test.eq(thinking_sent(requests[1]), "earlier")
                end
            end)

            it("does not read the model card while the shortest lifetime has not passed", function()
                local asked = 0
                message_handlers._resolve_model = function()
                    asked = asked + 1
                    return nil
                end
                local ctx = conversation(EXPIRES, stamp(300))

                send(ctx, "next")

                test.eq(asked, 0)
            end)

            it("does not carry the idle time of one message over to another", function()
                local ctx, history, requests = conversation(EXPIRES, stamp(7200))
                local accepted = assert(message_handlers.handle_message(ctx, { data = { text = "next" }, request_id = "req-next" }))
                history[#history + 1] = { message_id = "msg-other", type = consts.MSG_TYPE.USER, data = "Other.",
                    metadata = {}, date = stamp(0) }

                local _, err = message_handlers.agent_step(ctx, { message_id = "msg-other", request_id = "req-other", from_user = true })

                test.is_nil(err)
                test.is_nil(row_of(history, accepted.message_id).metadata.expires_thinking)
                test.is_nil(row_of(history, "msg-other").metadata.expires_thinking)
                test.eq(thinking_sent(requests[1]), "earlier")
            end)

            it("leaves a step that no admitted message opened alone", function()
                local ctx, history, requests = conversation(EXPIRES, stamp(7200))
                history[#history + 1] = { message_id = "msg-user", type = consts.MSG_TYPE.USER, data = "Next.",
                    metadata = {}, date = stamp(0) }

                local _, err = user_step(ctx)

                test.is_nil(err)
                test.is_nil(row_of(history, "msg-user").metadata.expires_thinking)
                test.eq(thinking_sent(requests[1]), "earlier")
            end)
        end)

        describe("turn note gates", function()
            local function time_agent(): (any, any)
                local calls = { steps = 0 }
                local agent = fake_agent(nil)
                agent.agent_options = { turn_context = { time = { timezone = "UTC" } } }
                agent.bindings = { lifecycle = {{ binding = "app:lifecycle" }} }
                agent.step = function()
                    calls.steps = calls.steps + 1
                    return tool_response()
                end
                return agent, calls
            end

            local function turn_notes(captured: any): {any}
                local notes = {}
                for _, row in ipairs(stored_of_type(captured, consts.MSG_TYPE.SYSTEM)) do
                    if row.metadata.preserve_position then notes[#notes + 1] = row end
                end
                return notes
            end

            local gates = {
                { name = "activation fails", arm = function()
                    return function(phase) if phase == "activate" then return nil, "activation failed" end end
                end },
                { name = "before_step fails", arm = function()
                    return function(phase) if phase == "before_step" then return nil, "before_step failed" end end
                end },
                { name = "a lifecycle message has an invalid role", arm = function()
                    return function(phase)
                        if phase == "before_step" then
                            return { applied = 1, messages = {{ role = "user", content = "Speaks as user." }} }
                        end
                    end
                end },
                { name = "Stop arrives during lifecycle", arm = function(ctx)
                    return function(phase) if phase == "before_step" then ctx.stop_requested = true end end
                end },
                { name = "Stop commits at the input gate", arm = function(ctx)
                    ctx.stop_commit_channel = { receive = function() ctx.stop_requested = true end }
                    return function() end
                end },
            }

            for _, gate in ipairs(gates) do
                it("leaves no note when " .. gate.name .. " and notes the retry once", function()
                    local agent, calls = time_agent()
                    local ctx, captured = mock_ctx(agent)
                    serve_history(ctx, captured)
                    local armed = gate.arm(ctx)
                    message_handlers._lifecycle_runtime = { apply = function(_bindings, payload)
                        local result, err
                        if armed then result, err = armed(payload.phase) end
                        if err then return { applied = 0, skipped = 0, errors = {} }, err end
                        return result or { applied = 1, messages = {} }, nil
                    end }

                    user_step(ctx)

                    test.eq(calls.steps, 0, "the gate holds the request")
                    test.eq(#turn_notes(captured), 0, "a turn stopped at a gate leaves no note")

                    armed = nil
                    ctx.stop_requested = false
                    if ctx.turn_state.failed then ctx.turn_state = nil end
                    user_step(ctx)

                    test.eq(calls.steps, 1)
                    test.eq(#turn_notes(captured), 1, "the retry that reaches the model notes the turn")
                end)
            end

            it("does not note a retried turn twice", function()
                local requests = {}
                local failed = false
                local agent = time_agent()
                agent.step = function(_self, builder)
                    requests[#requests + 1] = provider_view(builder:get_messages())
                    if not failed then
                        failed = true
                        return nil, "provider unavailable"
                    end
                    return tool_response()
                end
                local ctx, captured = mock_ctx(agent)
                serve_history(ctx, captured)
                message_handlers._lifecycle_runtime = { apply = function()
                    return { applied = 1, messages = {} }, nil
                end }

                user_step(ctx)
                ctx.turn_state = nil
                user_step(ctx)

                test.eq(#turn_notes(captured), 1)
                assert_prefix(requests[1], requests[2])
            end)

            it("replays the stored minute after a restart", function()
                local stored_note = "The current date and time is Monday, January 1, 2024 at 00:00 UTC. "
                    .. "Use this temporal context when relevant to your responses."
                local request
                local agent = time_agent()
                agent.step = function(_self, builder)
                    request = provider_view(builder:get_messages())
                    return tool_response()
                end
                local ctx, captured = mock_ctx(agent)
                table.insert(captured.stored, { id = "stored-note", type = consts.MSG_TYPE.SYSTEM, content = stored_note,
                    metadata = { preserve_position = true, source_id = "msg-user", system_action = "turn_context" } })
                serve_history(ctx, captured)
                message_handlers._lifecycle_runtime = { apply = function()
                    return { applied = 1, messages = {} }, nil
                end }

                user_step(ctx)

                test.eq(#turn_notes(captured), 1, "the reopened turn renders no new note")
                test.eq(captured.stored[1].content, stored_note)
                test.contains(table.concat(request, "\n"), "Monday, January 1, 2024 at 00:00 UTC")
            end)
        end)

        it("sends step notes on a compaction replacement", function()
            local replacement_view
            local agent = fake_agent(nil)
            agent.bindings = { lifecycle = {{ binding = "app:lifecycle" }} }
            agent.agent_options = { checkpoint = { function_id = "app:summary", token_threshold = THRESHOLD } }
            agent.step = function(_self, _builder, options)
                local replacement, err = options.checkpoint.compact({ estimated_prompt_tokens = 150000 })
                test.is_nil(err)
                replacement_view = provider_view(replacement:get_messages())
                return { result = "done" }
            end
            message_handlers._lifecycle_runtime = { apply = function(_bindings, payload)
                if payload.phase == "activate" then
                    return { applied = 1, messages = {{ content = "Agent activated." }} }, nil
                elseif payload.phase == "before_step" then
                    return { applied = 1, messages = {{ role = "system", content = "Step system note." }} }, nil
                end
                return { applied = 1, messages = {} }, nil
            end }
            local ctx, captured = mock_ctx(agent)
            serve_history(ctx, captured)
            local create_checkpoint = session_handlers.create_checkpoint
            session_handlers.create_checkpoint = function() return { completed = true } end

            local _, err = user_step(ctx)
            session_handlers.create_checkpoint = create_checkpoint

            test.is_nil(err)
            test.not_nil(replacement_view, "the step reaches compaction")
            test.eq(replacement_view[#replacement_view], (json.encode({ role = "system",
                content = {{ type = "text", text = "Step system note." }}, positional = true })))
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.ASSISTANT), 1)
            test.eq(captured.stored[1].content, "Agent activated.", "stored when it fired")
            test.eq(captured.stored[2].content, "Step system note.", "persisted once, with the output")
        end)

        describe("stored text and notes", function()
            local function has_row(captured: any, text: string): boolean
                for _, row in ipairs(captured.stored) do
                    if row.content == text then return true end
                end
                return false
            end

            it("stores no whitespace model text", function()
                local outcomes = {
                    { result = "  \n", truncated = true, truncation_reason = "tool_calls" },
                    { stopped = true, result = "  \n", finish_reason = "cancelled" },
                    { result = "  \n" },
                }
                for _, outcome in ipairs(outcomes) do
                    local agent = fake_agent(nil)
                    agent.step = function() return outcome end
                    local ctx, captured = mock_ctx(agent)
                    user_step(ctx)
                    test.eq(#stored_of_type(captured, consts.MSG_TYPE.ASSISTANT), 0, "blank text is no output")
                end
            end)

            it("stores an empty assistant row for a tool round with whitespace text", function()
                local agent = fake_agent(nil)
                agent.step = function() return tool_response({ result = "  \n" }) end
                local ctx, captured = mock_ctx(agent)
                user_step(ctx)
                test.eq(stored_of_type(captured, consts.MSG_TYPE.ASSISTANT)[1].content, "")
                test.eq(#stored_of_type(captured, consts.MSG_TYPE.FUNCTION), 1)
            end)

            it("stores no whitespace lifecycle note", function()
                local agent = fake_agent(nil)
                agent.bindings = { lifecycle = {{ binding = "app:lifecycle" }} }
                agent.step = function() return { result = "Answer." } end
                message_handlers._lifecycle_runtime = { apply = function(_bindings, payload)
                    if payload.phase == "before_step" then
                        return { applied = 1, messages = {{ role = "system", content = "  \n" }} }, nil
                    end
                    return { applied = 1, messages = {} }, nil
                end }
                local ctx, captured = mock_ctx(agent)
                user_step(ctx)
                test.is_false(has_row(captured, "  \n"))
                test.eq(#stored_of_type(captured, consts.MSG_TYPE.ASSISTANT), 1)
            end)

            it("keeps only known binding metadata on a lifecycle note", function()
                local agent = fake_agent(nil)
                agent.bindings = { lifecycle = {{ binding = "app:lifecycle" }} }
                agent.step = function() return { result = "Answer." } end
                message_handlers._lifecycle_runtime = { apply = function(_bindings, payload)
                    if payload.phase == "before_step" then
                        return { applied = 1, messages = {{ content = "Guidance.", metadata = {
                            memory_ids = { "mem-1" }, input = { state = "pending" }, thinking_blocks = {{ type = "thinking" }},
                            source_id = "forged", preserve_position = false, system_action = "forged",
                            lifecycle_phase = "forged", unknown = true,
                        } }} }, nil
                    end
                    return { applied = 1, messages = {} }, nil
                end }
                local ctx, captured = mock_ctx(agent)
                user_step(ctx)
                local metadata = captured.stored[1].metadata
                test.eq(captured.stored[1].content, "Guidance.")
                test.is_nil(metadata.input, "a note must not carry steering metadata")
                test.is_nil(metadata.thinking_blocks)
                test.is_nil(metadata.unknown)
                test.eq(metadata.memory_ids[1], "mem-1")
                test.eq(metadata.source_id, "msg-user")
                test.is_true(metadata.preserve_position)
                test.eq(metadata.system_action, "lifecycle_note")
                test.eq(metadata.lifecycle_phase, "before_step")
            end)

            it("commits the truncation notice with truncated text", function()
                local agent = fake_agent(nil)
                agent.step = function() return { result = "partial", truncated = true, truncation_reason = "tool_calls" } end
                local ctx, captured = mock_ctx(agent)
                local batch_rows = 0
                local add_response = ctx.writer.add_response
                ctx.writer.add_response = function(self, content, metadata, calls, notes, trailing)
                    batch_rows = #(trailing or {})
                    return add_response(self, content, metadata, calls, notes, trailing)
                end
                user_step(ctx)
                test.eq(batch_rows, 1, "the notice is part of the batch")
                test.eq(captured.stored[2].content, output.TRUNCATION_MSG)
                test.eq(#stored_of_type(captured, consts.MSG_TYPE.DEVELOPER), 1)
            end)

            it("rejects malformed attachments on a blank message without throwing", function()
                for _, field in ipairs({ "file_uuids", "context_attachments" }) do
                    for _, value in ipairs({ 42, true, false, "invalid" }) do
                        local errors = {}
                        local ctx, captured = mock_ctx(fake_agent(nil))
                        ctx.upstream.command_error = function(_self, request_id, code)
                            errors[#errors + 1] = { request_id = request_id, code = code }
                        end
                        local data = { text = "", [field] = value }
                        local result, err = message_handlers.handle_message(ctx, { request_id = "req-invalid", data = data })
                        test.is_nil(err)
                        test.is_true(result.rejected)
                        test.is_true(result.completed)
                        local code = field == "file_uuids" and consts.ERROR_CODES.INVALID_FILE_REFERENCES
                            or consts.ERROR_CODES.INVALID_CONTEXT_ATTACHMENTS
                        test.eq(#errors, 1)
                        test.eq(errors[1].request_id, "req-invalid")
                        test.eq(errors[1].code, code)
                        test.eq(#captured.stored, 0)
                        test.eq(#(result.next_ops or {}), 0)
                    end
                end
            end)

            it("rejects an empty user message without attachments", function()
                for _, text in ipairs({ "", "   \n" }) do
                    local errors = {}
                    local ctx, captured = mock_ctx(fake_agent(nil))
                    ctx.upstream.command_error = function(_self, request_id, code)
                        errors[#errors + 1] = { request_id = request_id, code = code }
                    end
                    ctx.writer.admit_message = function(self, kind, content, metadata)
                        return self:add_message(kind, content, metadata)
                    end
                    local result = message_handlers.handle_message(ctx, { request_id = "req-blank", data = { text = text } })
                    test.is_true(result.rejected)
                    test.eq(result.error, consts.ERROR_CODES.EMPTY_MESSAGE)
                    test.eq(errors[1].code, consts.ERROR_CODES.EMPTY_MESSAGE)
                    test.eq(#captured.stored, 0)
                    test.eq(#(result.next_ops or {}), 0)
                end
            end)
        end)

        describe("activation notes", function()
            local function activating_agent(step: any): any
                local agent = fake_agent(nil)
                agent.bindings = { lifecycle = {{ binding = "app:lifecycle" }} }
                agent.step = step
                return agent
            end

            local function arm_activation()
                message_handlers._lifecycle_runtime = { apply = function(_bindings, payload)
                    if payload.phase == "activate" then
                        return { applied = 1, messages = {{ content = "Agent activated." }} }, nil
                    end
                    return { applied = 1, messages = {} }, nil
                end }
            end

            local cases = {
                { name = "the provider fails", step = function() return nil, "provider unavailable" end },
                { name = "a truncated step has no text", step = function()
                    return { result = "", truncated = true, truncation_reason = "tool_calls" }
                end },
                { name = "Stop discards the output", step = function()
                    return { stopped = true, result = "", finish_reason = "cancelled" }
                end },
            }
            for _, case in ipairs(cases) do
                it("keeps the note when " .. case.name, function()
                    local ctx, captured = mock_ctx(activating_agent(case.step))
                    serve_history(ctx, captured)
                    arm_activation()

                    user_step(ctx)

                    local notes = {}
                    for _, row in ipairs(captured.stored) do
                        if row.content == "Agent activated." then notes[#notes + 1] = row end
                    end
                    test.eq(#notes, 1, "activate fires once, so its note outlives the discarded output")
                    test.eq(notes[1].metadata.lifecycle_phase, "activate")
                    test.is_true(notes[1].metadata.preserve_position)
                end)
            end

            it("replays the stored note once on the next step", function()
                local requests = {}
                local ctx, captured = mock_ctx(activating_agent(function(_self, builder)
                    requests[#requests + 1] = provider_view(builder:get_messages())
                    return tool_response()
                end), { max_turn_iterations = 0, max_repeated_tool_calls = 0 })
                serve_history(ctx, captured)
                arm_activation()

                user_step(ctx)
                continue_step(ctx)

                local function count(view)
                    local found = 0
                    for _, entry in ipairs(view) do
                        if entry:find("Agent activated.", 1, true) then found = found + 1 end
                    end
                    return found
                end
                test.eq(count(requests[1]), 1)
                test.eq(count(requests[2]), 1)
                assert_prefix(requests[1], requests[2])
            end)
        end)

        it("notes a mid-turn handoff to a time-aware successor once", function()
            local agent = fake_agent(nil)
            agent.agent_options = { turn_context = { time = { timezone = "UTC" } } }
            agent.step = function() return { result = "Successor answer." } end
            local ctx, captured = mock_ctx(agent)
            serve_history(ctx, captured)
            ctx.turn_state = { active = true, steps = 1, repeated_calls = 0, message_id = "msg-user", handoff = true }
            ctx.upstream.update_session = function() end
            ctx.request_input_policy = function() return {}, nil end

            local _, err = continue_step(ctx)
            test.is_nil(err)
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.SYSTEM), 1, "the successor learns the time")
            test.eq(captured.stored[1].metadata.system_action, "turn_context")

            ctx.turn_state.handoff = true
            continue_step(ctx)
            test.eq(#stored_of_type(captured, consts.MSG_TYPE.SYSTEM), 1, "a stored note is not written again")
        end)

        it("adds no turn note when the agent declares no turn context", function()
            local ctx, captured = mock_ctx(fake_agent(nil))

            user_step(ctx)

            test.eq(#stored_of_type(captured, consts.MSG_TYPE.SYSTEM), 0)
        end)

        it("fails the turn when its turn context cannot render", function()
            local stepped = false
            local agent = fake_agent(nil)
            agent.agent_options = { turn_context = { time = { timezone = "Nowhere/Unknown" } } }
            agent.step = function()
                stepped = true
                return tool_response()
            end
            local ctx, captured = mock_ctx(agent)

            local result, err = user_step(ctx)

            test.is_nil(err)
            test.is_true(result.completed)
            test.contains(tostring(result.failed), "Nowhere/Unknown")
            test.is_false(stepped, "no request is sent without its turn context")
            for _, row in ipairs(stored_of_type(captured, consts.MSG_TYPE.SYSTEM)) do
                test.is_nil(row.metadata.preserve_position, "only the turn failure notice is stored")
            end
            test.eq(#captured.message_errors, 1)
        end)

        it("replays lifecycle notes where they were sent on the next step", function()
            local requests, before_steps = {}, 0
            local agent = fake_agent(nil)
            agent.bindings = { lifecycle = {{ binding = "app:lifecycle", phases = { "activate", "before_step" } }} }
            agent.step = function(_self, builder)
                requests[#requests + 1] = builder:get_messages()
                return tool_response({ context_notes = { recall_note("Recalled " .. #requests, { "mem-" .. #requests }) } })
            end
            message_handlers._lifecycle_runtime = { apply = function(_bindings, payload)
                if payload.phase == "activate" then
                    return { applied = 1, messages = {{ content = "Agent activated." }} }, nil
                elseif payload.phase == "before_step" then
                    before_steps = before_steps + 1
                    return { applied = 1, messages = {
                        { content = "Step " .. before_steps .. " guidance." },
                        { role = "system", content = "Step " .. before_steps .. " system note." },
                    } }, nil
                end
                return { applied = 1, messages = {} }, nil
            end }
            local ctx, captured = mock_ctx(agent, { max_turn_iterations = 0, max_repeated_tool_calls = 0 })
            serve_history(ctx, captured)

            user_step(ctx)
            continue_step(ctx)

            local sequence = {}
            for _, row in ipairs(captured.stored) do sequence[#sequence + 1] = row.type .. ":" .. tostring(row.content) end
            test.eq(table.concat(sequence, "|"), table.concat({
                "developer:Agent activated.", "developer:Step 1 guidance.", "system:Step 1 system note.",
                "developer:Recalled 1", "assistant:", "function:{}",
                "developer:Step 2 guidance.", "system:Step 2 system note.",
                "developer:Recalled 2", "assistant:", "function:{}",
            }, "|"))
            for index, row in ipairs(captured.stored) do
                if row.type == consts.MSG_TYPE.DEVELOPER or row.type == consts.MSG_TYPE.SYSTEM then
                    test.is_true(row.metadata.preserve_position, "notes keep their conversation position")
                    local recall = string.find(tostring(row.content), "Recalled", 1, true) ~= nil
                    test.eq(row.metadata.lifecycle_phase, (not recall) and (index == 1 and "activate" or "before_step") or nil)
                    test.eq(row.metadata.system_action, (not recall) and "lifecycle_note" or nil)
                end
            end
            local first = provider_view(requests[1])
            test.eq(first[#first], (json.encode({ role = "system",
                content = {{ type = "text", text = "Step 1 system note." }}, positional = true })))
            local replayed = provider_view(requests[2])
            -- The fake agent does not send the recall note itself; the next request carries it as history.
            first[#first + 1] = (json.encode({ role = "developer", content = {{ type = "text", text = "Recalled 1" }},
                positional = true }))
            assert_prefix(first, replayed)
        end)

        it("fails the step for a lifecycle message in the user or assistant role", function()
            for _, role in ipairs({ "user", "assistant" }) do
                local stepped = false
                local agent = fake_agent(nil)
                agent.bindings = { lifecycle = {{ binding = "app:lifecycle", phases = { "before_step" } }} }
                agent.step = function()
                    stepped = true
                    return tool_response()
                end
                message_handlers._lifecycle_runtime = { apply = function(_bindings, payload)
                    if payload.phase ~= "before_step" then return { applied = 1, messages = {} }, nil end
                    return { applied = 1, messages = {{ role = role, content = "Speaks as " .. role .. "." }} }, nil
                end }
                local ctx, captured = mock_ctx(agent)

                local result, err = user_step(ctx)

                test.is_nil(err)
                test.is_true(result.completed)
                test.contains(tostring(result.failed), "before_step")
                test.contains(tostring(result.failed), "'" .. role .. "'")
                test.is_false(stepped, "no request is sent with an unsupported lifecycle message")
                for _, row in ipairs(captured.stored) do
                    test.is_false(row.content == "Speaks as " .. role .. ".", "the message is not stored")
                end
            end
        end)
    end)

    -- Tool approval activation at every agent step, before the model call,
    -- and the approval gate hook in agent_step and process_tools.
    describe("tool approval in agent_step and process_tools", function()
        local TRAIT = "wippy.session.traits:tool_approval"

        local function approval_ctx(agent: any, traits: any): (any, any, any)
            local ctx, captured = mock_ctx(agent)
            local store = { value = nil, writes = 0 }
            ctx.agent_ctx.active_traits = traits
            ctx.writer.update_tool_approval = function(_self, mutate)
                local next_value = mutate(store.value)
                if next_value == nil then return store.value end
                store.value = next_value
                store.writes = store.writes + 1
                return next_value
            end
            return ctx, captured, store
        end

        local function counting_agent(options: any): (any, any)
            local agent = fake_agent(nil)
            local calls = { steps = 0 }
            agent.agent_options = options
            agent.step = function()
                calls.steps = calls.steps + 1
                return { result = "Done." }
            end
            return agent, calls
        end

        it("fails the turn with tool_approval_config_invalid and makes no model call for an invalid trait context", function()
            local agent, calls = counting_agent({ tool_approval = { schema = 1 } })
            local ctx, captured, store = approval_ctx(agent, { { id = TRAIT, context = { approve_all = "always" } } })
            local result, err = user_step(ctx)
            test.is_nil(err)
            test.not_nil(result.failed)
            test.eq(calls.steps, 0, "no model call")
            test.eq(captured.message_errors[1].code, "tool_approval_config_invalid")
            local failed = stored_of_type(captured, consts.MSG_TYPE.SYSTEM)
            test.eq(failed[#failed].metadata.error_code, "tool_approval_config_invalid")
            test.eq(store.writes, 0)
            test.is_nil(ctx.config.tool_approval)
            test.eq(#captured.response_batches, 0, "nothing is stored as a response")
        end)

        it("fails the turn when the listed trait has no compiled options", function()
            local agent, calls = counting_agent({})
            local ctx, captured = approval_ctx(agent, { TRAIT })
            local result = user_step(ctx)
            test.not_nil(result.failed)
            test.eq(calls.steps, 0, "no model call")
            test.eq(captured.message_errors[1].code, "tool_approval_config_invalid")
            test.contains(captured.message_errors[1].message, "no tool_approval options")
        end)

        it("stores the activation before the model call", function()
            local agent, calls = counting_agent({ tool_approval = { schema = 1 } })
            local seen_before_step = nil
            local ctx, _captured, store = approval_ctx(agent, { { id = TRAIT, context = { require = "all" } } })
            agent.step = function()
                calls.steps = calls.steps + 1
                seen_before_step = ctx.config.tool_approval
                return { result = "Done." }
            end
            local _, err = user_step(ctx)
            test.is_nil(err)
            test.eq(calls.steps, 1)
            test.not_nil(seen_before_step, "the activation is in ctx.config before the model call")
            test.eq(seen_before_step.require, "all")
            test.eq(store.writes, 1)
            test.eq(ctx.tool_approval_policy.require, "all")
        end)

        it("runs without a card after a control removes the trait and restores the stricter requirement when it returns", function()
            local agent = counting_agent({ tool_approval = { schema = 1 } })
            local ctx, captured, store = approval_ctx(agent, { { id = TRAIT, context = { require = "all" } } })
            local initial, initial_err = user_step(ctx)
            test.is_nil(initial_err)
            test.is_nil(initial.failed)
            test.eq(store.writes, 1)
            ctx.agent_ctx.set_active_traits = function(self, traits)
                self.active_traits = traits
                -- The real agent context recompiles options when the trait overlay changes.
                agent.agent_options.tool_approval = #traits > 0 and { schema = 1 } or nil
                return true
            end
            agent.step = fake_agent(nil).step
            local options = {}
            local add_response = ctx.writer.add_response
            ctx.writer.add_response = function(self, content, metadata, calls, notes, trailing, opts)
                options[#options + 1] = opts or false
                return add_response(self, content, metadata, calls, notes, trailing)
            end
            assert(control_handlers.control_config(ctx, { config_changes = { traits = {} } }))
            local step = assert(continue_step(ctx))
            test.is_nil(step.failed, json.encode(step))
            local op = assert((find_op(step.next_ops, consts.OP_TYPE.PROCESS_TOOLS)))
            test.eq(options[1], false, "no approval batch is created without the trait")
            test.is_false(ctx.tool_approval_policy.agent_opted_in)
            op.validation_error = nil
            op.validated_tools = { ["call-1"] = { valid = true, name = "pack_document", registry_id = "app:pack_document", args = {} } }
            local runs = 0
            op.caller = { set_strategy = function() end, execute = function(_, _, tools)
                test.is_true(tools["call-1"].valid)
                runs = runs + 1
                return { ["call-1"] = { result = "ok", tool_call = tools["call-1"] } }
            end }
            assert(message_handlers.process_tools(ctx, op))
            test.eq(runs, 1, "the call runs without a card")
            for _, update in ipairs(captured.message_updates) do test.is_true(update.type ~= "tool_approval") end
            assert(control_handlers.control_config(ctx, { config_changes = { traits = { TRAIT } } }))
            local restored = assert(continue_step(ctx))
            test.is_nil(restored.failed)
            local restored_op = assert((find_op(restored.next_ops, consts.OP_TYPE.PROCESS_TOOLS)))
            test.is_true(ctx.config.tool_approval.active)
            test.is_true(ctx.tool_approval_policy.agent_opted_in)
            test.eq(restored_op.approval.policy.require, "all", "stored all beats the returning default marked")
            test.not_nil(options[2].approval_batch, "the restored trait creates an approval batch again")
        end)

        it("fails the step when the new activation is not published, and publishes it at the next step", function()
            local agent, calls = counting_agent({ tool_approval = { schema = 1 } })
            local ctx = approval_ctx(agent, { TRAIT })
            local published = {}
            ctx.upstream.update_session = function(_self, update)
                if update.tool_approval ~= nil then table.insert(published, update.tool_approval) end
                return true
            end
            -- The grants read of the publish fails once, after the activation commits.
            local saved_list = approval_repo.list_grants
            local failed = 0
            approval_repo.list_grants = function(...)
                if failed == 0 then
                    failed = 1
                    return nil, "grants read failed"
                end
                return saved_list(...)
            end
            local ran, result, err = pcall(user_step, ctx)
            approval_repo.list_grants = saved_list
            test.is_true(ran, tostring(result))
            test.is_nil(result)
            test.contains(tostring(err), "grants read failed")
            test.eq(failed, 1)
            test.eq(calls.steps, 0, "no model call, so no gated call runs")
            test.eq(#published, 0)
            test.is_true(ctx.config.tool_approval.active, "the activation is committed")

            local _, retry_err = user_step(ctx)
            test.is_nil(retry_err)
            test.eq(calls.steps, 1)
            test.eq(#published, 1, "the next step publishes the activation")
            test.is_true(published[1].active)
            test.eq(published[1].revision, ctx.config.tool_approval.revision)
        end)

        it("fails the step when the activation update is not delivered, and publishes it at the next step", function()
            local agent, calls = counting_agent({ tool_approval = { schema = 1 } })
            local ctx = approval_ctx(agent, { TRAIT })
            local attempts, delivered = 0, {}
            ctx.upstream.update_session = function(_self, update)
                if update.tool_approval == nil then return true end
                attempts = attempts + 1
                if attempts == 1 then return nil, "delivery failed" end
                table.insert(delivered, update.tool_approval)
                return true
            end
            local result, err = user_step(ctx)
            test.is_nil(result)
            test.contains(tostring(err), "delivery failed")
            test.eq(calls.steps, 0, "no model call, so no gated call runs")
            test.is_nil(ctx.tool_approval_published_revision, "an undelivered update is not counted as published")

            local _, retry_err = user_step(ctx)
            test.is_nil(retry_err)
            test.eq(calls.steps, 1)
            test.eq(attempts, 2, "the next step sends the activation again")
            test.eq(#delivered, 1)
            test.is_true(delivered[1].active)
            test.eq(ctx.tool_approval_published_revision, ctx.config.tool_approval.revision)
        end)

        it("treats a failed activation write as a storage failure of the step", function()
            local agent, calls = counting_agent({ tool_approval = { schema = 1 } })
            local ctx = approval_ctx(agent, { TRAIT })
            ctx.writer.update_tool_approval = function() return nil, "database is down" end
            local result, err = user_step(ctx)
            test.is_nil(result)
            test.contains(tostring(err), "database is down")
            test.eq(calls.steps, 0, "no model call")
        end)

        -- A protected session (require all) with a spy on the gate hook.
        local function protected_ctx(agent: any): (any, any, any)
            local ctx, captured = approval_ctx(agent, { { id = TRAIT, context = { require = "all" } } })
            return ctx, captured, { calls = 0 }
        end

        -- A process_tools op with one stored call, and a caller that counts runs.
        local function gated_op(ctx: any): (any, any)
            local id = ctx.writer:add_message(consts.MSG_TYPE.FUNCTION, "{}", {
                call_id = "call-1", status = consts.FUNC_STATUS.PENDING })
            local runs = { executed = 0 }
            return {
                tool_calls = { { id = "call-1", name = "pack_document", arguments = "{}" } },
                call_message_ids = { ["call-1"] = id },
                validated_tools = { ["call-1"] = { valid = true, name = "pack_document", args = {} } },
                caller = { set_strategy = function() end,
                    execute = function() runs.executed = runs.executed + 1; return {} end },
                message_id = "msg-user",
            }, runs
        end

        local function with_gate_spy(gate: any, body: any)
            local original = message_handlers._approval_gate
            message_handlers._approval_gate = function(...)
                gate.calls = gate.calls + 1
                if gate.result ~= nil or gate.err ~= nil then return gate.result, gate.err end
                return original(...)
            end
            local ok, err = pcall(body)
            message_handlers._approval_gate = original
            if not ok then error(err) end
        end

        it("fails a protected turn on a validate error before any row is stored, with no gate call", function()
            local agent = fake_agent(nil)
            agent.agent_options = { tool_approval = { schema = 1 } }
            local ctx, captured, gate = protected_ctx(agent)
            local original_new = tool_caller.new
            tool_caller.new = function()
                return {
                    set_tool_wrappers = function() end,
                    set_wrapper_context = function() end,
                    validate = function(self)
                        self.last_tool_calls = {}
                        return {}, "Multiple exclusive tools found, cannot process"
                    end
                }
            end
            local result, err
            local ok, failure = pcall(with_gate_spy, gate, function() result, err = user_step(ctx) end)
            tool_caller.new = original_new
            if not ok then error(failure) end
            test.is_nil(err)
            test.contains(tostring(result.failed), "Multiple exclusive tools found")
            test.eq(#captured.response_batches, 0, "no row is stored")
            test.eq(gate.calls, 0, "the gate never runs")
            test.not_nil(ctx.tool_approval_policy, "the session is protected")
        end)

        it("settles cancel_only exactly as before in a protected session, with no gate call", function()
            local ctx, captured, gate = protected_ctx(fake_agent(nil))
            ctx.config.tool_approval = { active = true, require = "all", approve_all = "off",
                timeout_seconds = 900, max_requests_per_turn = 10, revision = 1 }
            local id = ctx.writer:add_message(consts.MSG_TYPE.FUNCTION, "{}", {
                call_id = "call-1", function_name = "pack_document", status = consts.FUNC_STATUS.PENDING,
            })
            local result, err
            with_gate_spy(gate, function()
                result, err = message_handlers.process_tools(ctx, {
                    cancel_only = true,
                    tool_calls = { { id = "call-1", name = "pack_document", arguments = "{}" } },
                    call_message_ids = { ["call-1"] = id },
                    approval = { policy = { enforcement = "enforce" }, batch_id = "batch-1" },
                })
            end)
            test.is_nil(err)
            test.is_true(result.completed)
            test.eq(gate.calls, 0)
            test.eq(captured.stored[1].metadata.status, consts.FUNC_STATUS.CANCELLED)
            test.eq(captured.stored[1].metadata.result, "Session stopped before the call executed")
        end)

        it("asks the writer for a batch record only in a protected session", function()
            local seen = {}
            local function capture(ctx: any)
                local original = ctx.writer.add_response
                ctx.writer.add_response = function(self, content, metadata, calls, notes, trailing, options)
                    seen[#seen + 1] = options or false
                    return original(self, content, metadata, calls, notes, trailing)
                end
            end
            local plain_ctx = mock_ctx(fake_agent(nil))
            capture(plain_ctx)
            local plain = assert(user_step(plain_ctx))
            test.eq(seen[1], false, "an unprotected response passes no batch options")
            local tool_op = find_op(plain.next_ops, consts.OP_TYPE.PROCESS_TOOLS)
            test.is_nil(tool_op.approval)

            local agent = fake_agent(nil)
            agent.agent_options = { tool_approval = { schema = 1 } }
            local ctx = protected_ctx(agent)
            capture(ctx)
            local protected = assert(user_step(ctx))
            test.eq(type(seen[2]), "table")
            test.eq(seen[2].approval_batch.turn_id, "msg-user")
            local protected_op = find_op(protected.next_ops, consts.OP_TYPE.PROCESS_TOOLS)
            test.eq(protected_op.approval.policy.require, "all")
            test.eq(protected_op.approval.policy.enforcement, "enforce")
        end)

        it("runs nothing when the gate fences the batch and ends the turn as the gate says", function()
            for _, case in ipairs({ { end_turn = true, continues = false }, { end_turn = false, continues = true } }) do
                local ctx, _captured, gate = protected_ctx(fake_agent(nil))
                local op, runs = gated_op(ctx)
                gate.result = { fenced = true, end_turn = case.end_turn, settled = { ["call-1"] = true } }
                local result, err
                with_gate_spy(gate, function() result, err = message_handlers.process_tools(ctx, op) end)
                test.is_nil(err)
                test.eq(runs.executed, 0, "caller:execute is never called")
                test.eq(gate.calls, 1)
                test.eq(find_op(result.next_ops, consts.OP_TYPE.AGENT_CONTINUE) ~= nil, case.continues)
            end
        end)

        it("runs released calls as decided and sets the approval guard for the work they start", function()
            local ctx, _captured, gate = protected_ctx(fake_agent(nil))
            ctx.reader.get_full_context = function() return { project = "alpha", tool_approval_guard = false }, nil end
            local op = gated_op(ctx)
            local seen: any = {}
            op.caller.set_approval_decided = function(_self, decided) seen.decided = decided end
            op.caller.execute = function(_self, context) seen.context = context; return {} end
            local rechecked = { project = "beta", tool_approval_guard = false }
            gate.result = { released = { ["call-1"] = true }, not_run = {}, settled = {}, session_context = rechecked }
            local _, err
            with_gate_spy(gate, function() _, err = message_handlers.process_tools(ctx, op) end)
            test.is_nil(err)
            test.is_true(seen.decided, "the session has asked already")
            test.eq(type(seen.context.tool_approval_guard), "table", "no stored value takes the guard away")
            test.eq(seen.context.project, "beta", "the context the release rechecked")
            test.eq(rechecked.tool_approval_guard, false, "the rechecked context itself is not changed")
        end)

        it("runs the calls of an unprotected session without a guard and without deciding for them", function()
            local ctx = mock_ctx(fake_agent(nil))
            local op = gated_op(ctx)
            local seen: any = {}
            op.caller.set_approval_decided = function(_self, decided) seen.decided = decided end
            op.caller.execute = function(_self, context) seen.context = context; return {} end
            local _, err = message_handlers.process_tools(ctx, op)
            test.is_nil(err)
            test.is_nil(seen.decided)
            test.not_nil(seen.context)
            test.is_nil(seen.context.tool_approval_guard)
        end)

        it("does not continue a turn the approval gate ended, and keeps pending steering for the next turn", function()
            for _, case in ipairs({
                { marker = "msg-user", continues = false },
                { marker = "msg-earlier-turn", continues = true },
                { marker = nil, continues = true },
            }) do
                local ctx = mock_ctx(fake_agent(nil))
                ctx.turn_state = { active = true, message_id = "msg-user", steps = 1, repeated_calls = 0 }
                ctx.reader.list_pending_inputs = function()
                    return { { message_id = "steer-1", date = "2026-11-19T10:00:00Z",
                        metadata = { input = { state = "pending" } } } }, nil
                end
                ctx.reader.newest_non_input_id = function() return "msg-user", nil end
                ctx.approval_turn_end = case.marker
                test.eq(message_handlers.ended_by_approval(ctx), not case.continues, tostring(case.marker))
                local finished, err = message_handlers.finish_turn(ctx)
                test.is_nil(err)
                test.eq(find_op(finished.next_ops, consts.OP_TYPE.AGENT_STEP) ~= nil, case.continues,
                    tostring(case.marker))
            end
        end)

        it("fails closed and runs nothing when the gate fails", function()
            local ctx, captured, gate = protected_ctx(fake_agent(nil))
            local op, runs = gated_op(ctx)
            gate.err = "database is down"
            local _, err
            with_gate_spy(gate, function() _, err = message_handlers.process_tools(ctx, op) end)
            test.contains(tostring(err), "Tool approval check failed: database is down")
            test.eq(runs.executed, 0)
            test.eq(captured.stored[1].metadata.status, consts.FUNC_STATUS.ERROR)
        end)
    end)
end

return { run_tests = test.run_cases(define_tests) }

local json = require("json")
local uuid = require("uuid")
local hash = require("hash")
local consts = require("consts")
local text_clamp = require("text_clamp")
local input_policy = require("input_policy")
local input_metadata = require("input_metadata")
local prompt_builder = require("prompt_builder")
local context_attachments = require("context_attachments")
local tool_caller = require("tool_caller")
local output = require("output")
local lifecycle_runtime = require("lifecycle_runtime")
local lifecycle_controller = require("lifecycle_controller")
local tools = require("tools")
local control_handlers = require("control_handlers")
local session_handlers = require("session_handlers")
local answer_admission = require("answer_admission")
local message_repo = require("message_repo")
local turn_context = require("turn_context")
local time = require("time")
local llm = require("llm")
local activation = require("activation")
local approval_gate = require("approval_gate")
local approval_guard = require("approval_guard")
local approval_recovery = require("approval_recovery")
local tool_meta = require("tool_meta")
local attention_availability = require("attention_availability")
local details_policy = require("details_policy")
local details_timing = require("details_timing")
local details_stream = require("details_stream")
local logger = require("logger"):named("session.message_handlers")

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
    turn_state: table?,
    stop_requested: boolean?,
    step_stop_check: (() -> boolean)?,
    status: string?,
    current_agent: any?,
    request_input_policy: any?,
    turn_generation: number?,
    interaction: any?,
    stop_commit_channel: any?,
    coordinator: any?,
    input_apply_batch: any?,
    activate_attention_turn: any?,
    prepare_attention_prompt: any?,
    set_attention_context: any?,
    model_step_at: number?,
    model_cache_ttl: string?,
    model_cache_expires_at: number?,
    approval_turn_end: string?,
}

type AttentionToolContext = {
    session_id: string?,
    controller_pid: string?,
    config: {[string]: any}?,
    agent_ctx: any?,
    set_attention_context: any?,
    issue_attention_control: any?,
}

type ToolWrapperHostRef = {
    kind: string,
    session_id: string,
}

type ToolWrapperAgentRef = {
    id: string?,
    model: string?,
}

type ToolWrapperExecutionContext = {
    host: ToolWrapperHostRef,
    agent: ToolWrapperAgentRef,
    run_context: table?,
}

local function report_lifecycle_errors(ctx, phase, agent, lifecycle_errors)
    local first = lifecycle_errors[1]
    logger:warn("lifecycle binding reported non-strict failure", {
        session_id = ctx.session_id,
        phase = phase,
        agent_id = agent and agent.id,
        error_count = #lifecycle_errors,
        binding_id = type(first) == "table" and first.binding_id or nil,
        trait_id = type(first) == "table" and first.trait_id or nil,
        error = type(first) == "table" and tostring(first.error or "") or nil,
    })
end

local message_handlers = {
    _prompt_builder = nil :: any,
    _lifecycle_runtime = nil :: { apply: (bindings: any, payload: any) -> (table?, string?) }?,
    _report_lifecycle_errors = report_lifecycle_errors,
}
message_handlers._context_staging = require('context_staging_repo')
message_handlers._resolve_model = function(model: string): any
    return llm.resolve_model(model)
end

message_handlers._authorize_file = function(file_uuid, actor_id, session_id)
    return prompt_builder._authorize_file(file_uuid, actor_id, session_id)
end

function message_handlers.context_transport_capabilities(capabilities_version)
    if capabilities_version ~= nil and capabilities_version ~= 1 then return nil, 'INVALID_CAPABILITIES_VERSION' end
    local result = { context_attachments_transport = { version = 1, staging = true, max_context_bytes = 32768 } }
    if capabilities_version == 1 then result.context_attachments_capabilities = context_attachments.capabilities() end
    return result
end

local function reject_transport(ctx, op, code)
    if op.request_id then ctx.upstream:command_error(op.request_id, code, 'Context transport request rejected') end
    return { completed = true, rejected = true, error = code }
end

local function reject_file_references(ctx, op)
    local code = consts.ERROR_CODES.INVALID_FILE_REFERENCES
    if op.request_id then
        ctx.upstream:command_error(op.request_id, code, 'One or more attached files are unavailable')
    end
    return { completed = true, rejected = true, error = code }
end

local function validate_file_references(file_uuids, actor_id, session_id)
    if file_uuids == nil then return true end
    if type(file_uuids) ~= 'table' then return false end

    local length = #file_uuids
    local key_count = 0
    for key, _ in pairs(file_uuids) do
        key_count = key_count + 1
        if type(key) ~= 'number' or key % 1 ~= 0 or key < 1 or key > length then
            return false
        end
    end
    if key_count ~= length then return false end

    local seen = {}
    for index = 1, length do
        local file_uuid = file_uuids[index]
        if type(file_uuid) ~= 'string' or file_uuid == '' or seen[file_uuid] then
            return false
        end
        local ok, authorized = pcall(message_handlers._authorize_file, file_uuid, actor_id, session_id)
        if not ok or authorized ~= true then return false end
        seen[file_uuid] = true
    end
    return true
end

message_handlers._authorize_visual = function(request)
    return prompt_builder._authorize_visual(request)
end

message_handlers._resolve_visual = function(request)
    return prompt_builder._resolve_visual(request)
end

local RUN_CONTEXT_CONTRACT = "wippy.agent:run_context"
local DEFAULT_RUN_CONTEXT_BINDING = "wippy.session.run_context:binding"

local OUTCOME = {
    CONTINUES = "continues",
    COMPLETED = "completed",
    FAILED = "failed",
}

local REASON = {
    NO_TOOLS_REQUIRED = "no_tools_required",
    TOOL_RESULTS_RECORDED = "tool_results_recorded",
    CONTEXT_LIMIT_REACHED = "context_limit_reached",
    MAX_ITERATIONS_REACHED = "max_iterations_reached",
    HOST_FAILED = "host_failed",
    STOP_REQUESTED = "stop_requested",
    AGENT_SWITCH = "agent_switch",
    SESSION_FINISHED = "session_finished",
}

local function copy_table(value: any): table
    local copied = {}
    if type(value) == "table" then
        for k, v in pairs(value) do
            copied[k] = v
        end
    end
    return copied
end

local function with_agent_run_context(ctx: SessionContext, context: any, agent_ref: ToolWrapperAgentRef?): table
    local next_context = copy_table(context)
    local host = {
        kind = "session",
        session_id = ctx.session_id
    }
    local agent_info = agent_ref or {
        id = ctx.config and ctx.config.agent_id,
        model = ctx.config and ctx.config.model
    }

    next_context.agent_run = {
        host = host,
        agent = agent_info,
        run_context = {
            contract = RUN_CONTEXT_CONTRACT,
            binding = (ctx.config and ctx.config.run_context_binding) or DEFAULT_RUN_CONTEXT_BINDING,
            host = host,
            agent = agent_info
        }
    }

    return next_context
end

local function host_ref(ctx: SessionContext): table
    return {
        kind = "session",
        session_id = ctx.session_id
    }
end

local function string_or_nil(value: any): string?
    if type(value) == "string" and value ~= "" then
        return value
    end
    return nil
end

local function agent_ref_from(ctx: SessionContext, agent: any?): ToolWrapperAgentRef
    return {
        id = string_or_nil(agent and agent.id or (ctx.config and ctx.config.agent_id)),
        model = string_or_nil(agent and agent.model or (ctx.config and ctx.config.model))
    }
end

local function persist_token_usage(ctx: any, tokens: any)
    if type(tokens) ~= "table" then return true end
    local session_data = ctx.reader:state()
    local current_meta = session_data.meta or {}
    if type(current_meta.tokens) ~= "table" then current_meta.tokens = {} end
    for token_key, token_value in pairs(tokens) do
        if type(token_value) == "number" then
            current_meta.tokens[token_key] = (current_meta.tokens[token_key] or 0) + token_value
        end
    end
    local _, err = ctx.writer:update_meta({ meta = { tokens = current_meta.tokens } })
    if err then return nil, err end
    return true
end

local function run_context_ref(ctx: SessionContext, agent_ref: ToolWrapperAgentRef, host: table): table
    return {
        contract = RUN_CONTEXT_CONTRACT,
        binding = (ctx.config and ctx.config.run_context_binding) or DEFAULT_RUN_CONTEXT_BINDING,
        host = host,
        agent = agent_ref
    }
end

local function apply_lifecycle(ctx: SessionContext, phase: string, agent: any?, opts: table?): (table?, string?)
    if not agent or type(agent.bindings) ~= "table" then
        return { applied = 0, skipped = 0 }, nil
    end

    local host = host_ref(ctx)
    local agent_ref = agent_ref_from(ctx, agent)
    local payload = {
        phase = phase,
        host = host,
        agent = agent_ref,
        reason = opts and opts.reason,
        outcome = opts and opts.outcome,
        refs = opts and opts.refs,
        run_context = run_context_ref(ctx, agent_ref, host),
    } :: LifecyclePayload

    local result, err = (message_handlers._lifecycle_runtime or lifecycle_runtime).apply(agent.bindings, payload)
    if err then return result, err end

    -- Non-strict binding failures are intentionally non-fatal to the host. They
    -- still need a structured receipt: otherwise a lifecycle provider can fail
    -- invisibly and leave an operator with no boundary-level evidence.
    if type(result) == "table" and type(result.errors) == "table" and #result.errors > 0 then
        (message_handlers._report_lifecycle_errors or report_lifecycle_errors)(ctx, phase, agent, result.errors)
    end

    return result, nil
end

-- A note sent with a step: a lifecycle message or a context note the agent
-- returned. The step sends it after the history, and the host commits it there
-- in one batch with the step output, so the next request replays it in place.
type StepNote = {
    type: string,
    content: string,
    metadata: table,
}

local NOTE_TYPES = {
    system = consts.MSG_TYPE.SYSTEM,
    developer = consts.MSG_TYPE.DEVELOPER,
}

-- Model text and notes are stored only when they say something; providers
-- reject whitespace-only text blocks on every later request.
local function has_text(value: any): boolean
    return type(value) == "string" and value:find("%S") ~= nil
end

-- What a note may carry from its source; every other key is host state.
local NOTE_METADATA_KEYS = { "memory_ids" }

local function note_metadata(source: any, op: any, positional: boolean): table
    local metadata = {}
    if type(source) == "table" then
        for _, key in ipairs(NOTE_METADATA_KEYS) do metadata[key] = source[key] end
    end
    metadata.source_id = op.message_id
    if positional then metadata.preserve_position = true end
    return metadata
end

-- Lifecycle messages are host notes: a user or assistant role would put words
-- in either party's mouth, so the session accepts only developer and system.
local function lifecycle_notes(result: table?, phase: string, agent: any, op: any): ({StepNote}?, string?)
    local notes: {StepNote} = {}
    if type(result) ~= "table" or type(result.messages) ~= "table" then
        return notes, nil
    end
    for _, message in ipairs(result.messages) do
        if type(message) == "table" then
            local content = message.content or message.text or message.data
            if has_text(content) then
                local role = message.role or message.type or "developer"
                local note_type = NOTE_TYPES[role]
                if not note_type then
                    return nil, string.format("Lifecycle %s message for agent %s has role '%s'; "
                        .. "lifecycle messages must be developer or system notes", phase, tostring(agent.id), tostring(role))
                end
                local metadata = note_metadata(message.metadata, op, true)
                metadata.lifecycle_phase = phase
                metadata.system_action = consts.SYSTEM_ACTIONS.LIFECYCLE_NOTE
                table.insert(notes, { type = note_type, content = content, metadata = metadata })
            end
        end
    end
    return notes, nil
end

-- Context notes are prompt messages the agent sent after the conversation.
local function context_notes(result: any, op: any): ({StepNote}?, string?)
    local notes: {StepNote} = {}
    if type(result) ~= "table" or type(result.context_notes) ~= "table" then
        return notes, nil
    end
    for index, message in ipairs(result.context_notes) do
        local note_type = type(message) == "table" and NOTE_TYPES[message.role] or nil
        local content = type(message) == "table" and message.content or nil
        if type(content) == "table" and #content == 1 and type(content[1]) == "table"
            and content[1].type == "text" then
            content = content[1].text
        end
        if (note_type ~= consts.MSG_TYPE.DEVELOPER and note_type ~= consts.MSG_TYPE.SYSTEM)
            or type(content) ~= "string" then
            return nil, "Context note " .. tostring(index) .. " is not a single-text developer or system message"
        end
        table.insert(notes, { type = note_type :: string, content = content,
            metadata = note_metadata(message.metadata, op, true) })
    end
    return notes, nil
end

local function append_notes(builder: any, notes: {StepNote})
    for _, note in ipairs(notes) do
        if note.type == consts.MSG_TYPE.SYSTEM then
            builder:add_system(note.content, note.metadata)
        else
            builder:add_developer(note.content, note.metadata)
        end
    end
end

local function current_agent(ctx: AttentionToolContext): any?
    if ctx.agent_ctx and type(ctx.agent_ctx.get_current_agent) == "function" then
        local agent = ctx.agent_ctx:get_current_agent()
        if agent then
            return agent
        end
    end

    if ctx.config and ctx.config.agent_id and ctx.config.agent_id ~= "" and ctx.agent_ctx and type(ctx.agent_ctx.load_agent) == "function" then
        local agent = ctx.agent_ctx:load_agent(ctx.config.agent_id, {
            model = ctx.config.model
        })
        return agent
    end

    return nil
end

local deactivation_refs

function message_handlers.deactivate_current_agent(ctx: SessionContext, reason: string?, outcome: table?): (table?, string?)
    ctx.lifecycle_state = ctx.lifecycle_state or {}
    local state = ctx.lifecycle_state
    if not state.active_agent_id then
        return { applied = 0, skipped = 0 }, nil
    end

    local fallback_agent = state.active_agent == nil and current_agent(ctx) or nil
    local fallback_ref = agent_ref_from(ctx, fallback_agent)

    local transition, err = lifecycle_controller.deactivate(state, {
        fallback = fallback_agent and {
            id = fallback_ref.id,
            model = fallback_ref.model,
            agent = fallback_agent,
            variant = ctx.agent_ctx and ctx.agent_ctx.active_traits
        } or nil,
        payload = function(_phase, _descriptor)
            local payload = {
                reason = reason or REASON.SESSION_FINISHED,
                outcome = outcome or {
                    state = OUTCOME.COMPLETED,
                    reason = reason or REASON.SESSION_FINISHED
                }
            }
            payload.refs = deactivation_refs(state)
            return payload
        end,
        dispatch = function(active_agent, phase, payload)
            return apply_lifecycle(ctx :: SessionContext, phase, active_agent, payload)
        end
    })
    if not err and transition.deactivation then state.completed_turn_span = nil end
    return transition.deactivation or { applied = 0, skipped = 0 }, err
end

local function ensure_agent_activated(ctx: SessionContext, agent: any, refs: table?): (table?, string?)
    ctx.lifecycle_state = ctx.lifecycle_state or {}
    local state = ctx.lifecycle_state
    local agent_ref = agent_ref_from(ctx, agent)
    local fallback_agent = nil
    if state.active_agent_id and not state.active_agent then
        fallback_agent = current_agent(ctx)
        if not fallback_agent and state.active_agent_id == agent_ref.id and state.active_model == agent_ref.model then
            fallback_agent = agent
        end
    end
    local fallback_ref = agent_ref_from(ctx, fallback_agent)
    local transition, err = lifecycle_controller.activate(state, {
        id = agent_ref.id,
        model = agent_ref.model,
        agent = agent,
        variant = ctx.agent_ctx and ctx.agent_ctx.active_traits
    }, {
        fallback = fallback_agent and {
            id = fallback_ref.id,
            model = fallback_ref.model,
            agent = fallback_agent,
            variant = ctx.agent_ctx and ctx.agent_ctx.active_traits
        } or nil,
        payload = function(phase, _descriptor)
            if phase == lifecycle_runtime.PHASE.DEACTIVATE then
                local payload = {
                    reason = REASON.AGENT_SWITCH,
                    outcome = {
                        state = OUTCOME.CONTINUES,
                        reason = REASON.AGENT_SWITCH
                    }
                }
                payload.refs = deactivation_refs(state)
                return payload
            end
            return {
                reason = "agent_loaded",
                refs = refs,
                outcome = {
                    state = OUTCOME.CONTINUES,
                    reason = "agent_loaded"
                }
            }
        end,
        dispatch = function(active_agent, phase, payload)
            return apply_lifecycle(ctx :: SessionContext, phase, active_agent, payload)
        end
    })
    if err then
        return (transition.activation :: table?), err
    end

    if transition.deactivation then state.completed_turn_span = nil end

    return transition.activation or { applied = 0, skipped = 0 }, nil
end

local function step_outcome(result: any): table
    if result and result.stopped then
        return { state = OUTCOME.COMPLETED, reason = REASON.STOP_REQUESTED }
    end
    if result and result.truncated then
        return {
            state = result.truncation_reason == "empty_output" and OUTCOME.FAILED or OUTCOME.CONTINUES,
            reason = REASON.CONTEXT_LIMIT_REACHED
        }
    end

    local has_tools = result and (
        (type(result.tool_calls) == "table" and #result.tool_calls > 0) or
        (type(result.delegate_calls) == "table" and #result.delegate_calls > 0)
    )
    if has_tools then
        return {
            state = OUTCOME.CONTINUES,
            reason = REASON.TOOL_RESULTS_RECORDED
        }
    end

    return {
        state = OUTCOME.COMPLETED,
        reason = REASON.NO_TOOLS_REQUIRED
    }
end

local function outcome_from_agent_result(result: any): table
    local outcome = step_outcome(result)
    if result and result.memory_recall_error then
        outcome.memory_recall_error = result.memory_recall_error
    end
    return outcome
end

-- Runs after_persist for a committed assistant record. A strict binding error is
-- returned to the caller, which settles it through the fatal path: the record and
-- any tool intents are already stored.
local function apply_after_persist(ctx: SessionContext, op: any, agent: any, response_id: string,
    event_id: string, result: any): string?
    if not lifecycle_runtime.subscribed(agent.bindings, lifecycle_runtime.PHASE.AFTER_PERSIST) then
        return nil
    end
    local _, err = apply_lifecycle(ctx, lifecycle_runtime.PHASE.AFTER_PERSIST, agent, {
        reason = "agent_step",
        refs = {
            message_id = op.message_id,
            response_id = response_id,
            request_id = op.request_id,
            event_id = event_id
        },
        outcome = outcome_from_agent_result(result)
    })
    if err then
        ctx.upstream:message_error(response_id, consts.ERROR_CODES.AGENT_ERROR, err)
        return err
    end
    return nil
end

-- LOOP GUARDS. One turn is one user message and the chain of agent steps it triggers
-- (agent_step -> process_tools -> agent_continue -> agent_step ...).
local function non_negative(value: any): number?
    local n = tonumber(value)
    if n == nil or n < 0 then
        return nil
    end
    return n
end

local function loop_limits(ctx: SessionContext, agent: any): (number, number, number)
    local options = nil
    if agent and type(agent.agent_options) == "table" then
        options = agent.agent_options.loop
    end
    if type(options) ~= "table" then
        options = {}
    end

    local max_steps = non_negative(options.max_iterations)
        or non_negative(ctx.config and ctx.config.max_turn_iterations)
        or consts.DEFAULTS.MAX_TURN_ITERATIONS
    local max_repeats = non_negative(options.max_repeated_calls)
        or non_negative(ctx.config and ctx.config.max_repeated_tool_calls)
        or consts.DEFAULTS.MAX_REPEATED_TOOL_CALLS
    local configured_failed_repeats = non_negative(options.max_repeated_failed_calls)
        or non_negative(ctx.config and ctx.config.max_repeated_failed_tool_calls)
    local max_failed_repeats: number
    if configured_failed_repeats ~= nil then
        max_failed_repeats = configured_failed_repeats
    elseif max_repeats == 0 then
        -- Setting max_repeated_calls = 0 disables repeat guards unless an explicit
        -- failed-repeat cap was configured.
        max_failed_repeats = 0
    else
        max_failed_repeats = consts.DEFAULTS.MAX_REPEATED_FAILED_TOOL_CALLS
    end
    if max_repeats > 0 and max_failed_repeats > 0 then
        max_failed_repeats = math.min(max_repeats, max_failed_repeats)
    end

    return max_steps, max_repeats, max_failed_repeats
end

local function turn_state(ctx: SessionContext): table
    if type(ctx.turn_state) ~= "table" then
        ctx.turn_state = { steps = 0, repeated_calls = 0 }
    end
    return ctx.turn_state :: table
end

local function begin_turn(ctx: SessionContext, message_id: any): table
    local state = turn_state(ctx)
    state.message_id = message_id
    state.steps = 0
    state.repeated_calls = 0
    state.round_repeats = 0
    state.failed_actions = {}
    state.failed_repeats = 0
    state.last_round = nil
    state.last_round_failed = false
    state.last_round_tools = nil
    state.route = nil
    -- Presentation obligations belong only to the turn that created them.
    -- An interrupted/cancelled turn must never render an old artifact in a
    -- later user's answer.
    state.pending_inline_artifacts = nil
    state.idle_seconds = nil
    state.active = true
    return state
end

local CACHE_LIFETIME_SECONDS = { ["5m"] = 300, ["1h"] = 3600 }
local CACHE_EXPIRY_MARGIN_SECONDS = 60

local function seconds_since(date: any): number?
    local at: number? = nil
    if type(date) == "number" then
        at = date
    elseif type(date) == "string" and date ~= "" then
        local ok, parsed = pcall(time.parse, time.RFC3339NANO, date)
        if ok and parsed then at = parsed:unix() end
    end
    if not at then return nil end
    return math.max(0, time.now():unix() - at)
end

local function stored_meta(ctx: SessionContext, key: string): any
    if not ctx.reader or type(ctx.reader.state) ~= "function" then return nil end
    local state = ctx.reader:state()
    local meta = type(state) == "table" and state.meta or nil
    return type(meta) == "table" and meta[key] or nil
end

local function seconds_idle(ctx: SessionContext, last_message_date: any): number?
    local since_message = seconds_since(last_message_date)
    if not since_message then return nil end
    local since_step = seconds_since(ctx.model_step_at) or seconds_since(stored_meta(ctx, "model_step_at"))
    return since_step and math.min(since_message, since_step) or since_message
end

local function longest_cache_ttl(tokens: any): string?
    local written = type(tokens) == "table" and tokens.cache_write_by_ttl or nil
    if type(written) ~= "table" then return nil end
    local longest: string? = nil
    for ttl in pairs(written) do
        if type(ttl) == "string" then
            local lifetime = CACHE_LIFETIME_SECONDS[ttl]
            if not lifetime then return ttl end
            if not longest or lifetime > CACHE_LIFETIME_SECONDS[longest] then longest = ttl end
        end
    end
    return longest
end

local function model_route(model: any): table?
    if type(model) ~= "string" or model == "" then return nil end
    local ok, card = pcall(message_handlers._resolve_model, model)
    if not ok or type(card) ~= "table" or type(card.providers) ~= "table" then return nil end
    local route = card.providers[1]
    return type(route) == "table" and route or nil
end

local function expiring_prompt_cache(agent: any): table?
    local options = agent and type(agent.agent_options) == "table" and agent.agent_options.prompt_cache or nil
    if type(options) == "table" and options.drop_expired_thinking == true then return options end
    return nil
end

local function prompt_cache_expired(ctx: SessionContext, agent: any, idle_seconds: number): boolean
    local options = expiring_prompt_cache(agent)
    if not options then return false end
    if idle_seconds <= CACHE_LIFETIME_SECONDS["5m"] + CACHE_EXPIRY_MARGIN_SECONDS then return false end
    local ttl = options.ttl
    if ttl == nil then
        local route = model_route(agent.model)
        if route and type(route.options) == "table" then ttl = route.options.cache_ttl end
    end
    local lifetime = CACHE_LIFETIME_SECONDS[ttl == nil and "5m" or ttl]
    if not lifetime then return false end
    local written = ctx.model_cache_ttl or stored_meta(ctx, "model_cache_ttl")
    if written ~= nil and not CACHE_LIFETIME_SECONDS[written] then return false end
    local expires_at = ctx.model_cache_expires_at or stored_meta(ctx, "model_cache_expires_at")
    if expires_at and time.now():unix() <= expires_at + CACHE_EXPIRY_MARGIN_SECONDS then return false end
    return idle_seconds > lifetime + CACHE_EXPIRY_MARGIN_SECONDS
end

local function remember_cache_activity(ctx: SessionContext, tokens: any)
    local now = time.now():unix()
    local ttl = ctx.model_cache_ttl or stored_meta(ctx, "model_cache_ttl")
    local expires_at = ctx.model_cache_expires_at or stored_meta(ctx, "model_cache_expires_at")
    local written = longest_cache_ttl(tokens)
    local read = type(tokens) == "table" and (tokens.cache_read_tokens or tokens.cache_read_input_tokens) or nil
    local cache_read = type(read) == "number" and read > 0
    local lifetime = ttl and CACHE_LIFETIME_SECONDS[ttl] or nil
    if lifetime and expires_at and expires_at <= now and not cache_read then
        ttl, lifetime = nil, nil
    end
    if cache_read and lifetime then
        expires_at = math.max(expires_at or 0, now + lifetime)
    end
    if written then
        local written_lifetime = CACHE_LIFETIME_SECONDS[written]
        if not written_lifetime or not ttl or (lifetime and written_lifetime > lifetime) then ttl = written end
        if written_lifetime then expires_at = math.max(expires_at or 0, now + written_lifetime) end
    end
    ctx.model_step_at = now
    ctx.model_cache_ttl = ttl
    ctx.model_cache_expires_at = expires_at
end

local CONTROL_TABLE_FIELDS = { "artifacts", "forms", "context", "memory", "config" }

local function control_shape_error(control: any): string?
    if control == nil then return nil end
    if type(control) ~= "table" then return "Invalid tool control: expected a table" end
    for _, field in ipairs(CONTROL_TABLE_FIELDS) do
        local value = control[field]
        if value ~= nil and type(value) ~= "table" then
            return "Invalid tool control: " .. field .. " must be a table"
        end
    end
    return nil
end

local function is_turn_stopped(ctx: any): boolean
    local state = ctx.turn_state
    return not not (ctx.stop_requested == true
        or (ctx.coordinator and ctx.coordinator:stop_requested())
        or (state and state.failed) or false)
end

-- The writer of a tool round's call rows: write(message_id, metadata,
-- correction) returns whether it wrote, or nil and an error. A round of an
-- approval batch (op.approval.batch_id) writes each row in a transaction
-- with the session row locked and, unless `correction` (a row the round
-- settled itself), only while the row is still pending
-- (approval_recovery.write_call), so a row never gets a second terminal
-- result from another writer. Other rounds write as before.
local function call_row_writer(ctx: any, op: any): any
    local binding = type(op) == "table" and op.approval or nil
    if type(binding) == "table" and type(binding.batch_id) == "string" then
        return function(message_id, metadata, correction)
            return approval_recovery.write_call(ctx.session_id, message_id, metadata,
                { correction = correction == true })
        end
    end
    return function(message_id, metadata) return ctx.writer:update_message_meta(message_id, metadata) end
end

local function settle_cancelled_call(ctx, call, message_id, call_type, validated, reason, write, response_id)
    call_type = call_type or call.type
    reason = reason or "Session stopped before the call executed"
    write = write or call_row_writer(ctx, nil)
    local _, err = write(message_id, {
        status = consts.FUNC_STATUS.CANCELLED, result = reason,
    })
    if err then return nil, err end
    local delegation = call_type == consts.MSG_TYPE.DELEGATION
        or (ctx.config.delegation_func_id and call.registry_id == ctx.config.delegation_func_id)
    local schema = type(call.registry_id) == "string" and tools.get_tool_schema(call.registry_id) or nil
    local private = tool_meta.private(delegation and consts.MSG_TYPE.DELEGATION or call_type,
        call.registry_id, call.meta, validated and validated.meta, schema and schema.meta)
    if not private and not delegation then
        -- outcome matches the REST projection in api/session_messages.lua.
        ctx.upstream:send_message_update(call.id, consts.UPSTREAM_TYPES.FUNCTION_ERROR, {
            response_id = response_id,
            message_id = message_id, call_id = call.id, function_name = call.name,
            error = reason, outcome = consts.FUNC_STATUS.CANCELLED,
        })
    end
    return true
end

local function step_stop_check(ctx: any): () -> boolean
    local check = ctx.step_stop_check
    if not check then
        check = function() return is_turn_stopped(ctx) end
        ctx.step_stop_check = check
    end
    return check
end

local function is_turn_blocked(ctx: any): boolean
    local state = ctx.turn_state
    return is_turn_stopped(ctx) or (state and state.handoff) or false
end

local function take_over_handoff(ctx: any): boolean
    local state = ctx.turn_state
    if not state or not state.handoff or is_turn_stopped(ctx) then return false end
    state.handoff = nil
    return true
end

-- Lifecycle deactivation is deliberately deferred until the successor takes a
-- real turn. Keep the completed outgoing turn bounded independently of the
-- moving checkpoint cursor, so a lifecycle consumer neither loses its source
-- user request nor absorbs the successor input that caused the switch.
--
-- `last(1)` is backed by the chronology index. Do not replace this with an
-- all-history read: sessions can be arbitrarily long and a range consumer
-- needs only the immediate predecessor / final row.
--
-- A form answer or message the session has not admitted yet is skipped:
-- admission moves that row to the end of the history, so it cannot bound a
-- span. The window grows only past such rows. The fourth value is that row's date, which the
-- prompt-cache idle time starts from.
local function latest_message_id(ctx): (string?, boolean, boolean, any)
    if not ctx.reader or type(ctx.reader.messages) ~= "function" then return nil, false, false, nil end
    local window = 1
    while true do
        local query = ctx.reader:messages()
        if not query or type(query.last) ~= "function" or type(query.all) ~= "function" then
            return nil, false, false, nil
        end
        local messages, err = query:last(window):all()
        if err or type(messages) ~= "table" then return nil, false, false, nil end
        if #messages == 0 then return nil, true, true, nil end
        for index = #messages, 1, -1 do
            local message = messages[index]
            if not message_repo.is_waiting_input(message) then
                if type(message.message_id) == "string" and message.message_id ~= "" then
                    return message.message_id, true, false, message.date
                end
                return nil, false, false, nil
            end
        end
        if #messages < window then return nil, true, true, nil end
        window = window * 4
    end
end

-- Where a turn's lifecycle span starts: the newest row before it. A caller
-- that admits rows for the turn reads this first.
function message_handlers.turn_anchor(ctx): table
    local id, known, empty = latest_message_id(ctx)
    return { id = id, known = known, empty = empty }
end

local function record_completed_turn_span(ctx, state): string?
    if not state or not state.active then return end
    local lifecycle = ctx.lifecycle_state
    if type(lifecycle) ~= "table" or type(lifecycle.active_agent_id) ~= "string"
        or lifecycle.active_agent_id == "" then return end
    local prior = lifecycle.completed_turn_span
    local same_active_agent = type(prior) == "table"
        and prior.agent_id == lifecycle.active_agent_id
        and prior.model == lifecycle.active_model
        and prior.revision == lifecycle.active_revision
    if state.span_anchor_known ~= true and not same_active_agent then
        lifecycle.completed_turn_span = nil
        return
    end
    local to_id, known = latest_message_id(ctx)
    if not known or not to_id then
        -- Retain the activation's original anchor for a later successful
        -- completion, but never expose an earlier end as the current end.
        if same_active_agent then prior.to_id = nil
        else lifecycle.completed_turn_span = nil end
        return
    end
    -- A lifecycle activation can cover several completed user turns before a
    -- real successor step finally retires it. Preserve the first exclusive
    -- anchor across that run, while moving only the inclusive end forward.
    -- A restart has no active lifecycle state, so it intentionally emits no
    -- guessed span rather than widening a range from unrelated history.
    local from_id = state.span_from_id
    local open_start = state.span_open_start == true
    if same_active_agent then
        from_id = prior.from_id
        open_start = prior.open_start == true
    end
    lifecycle.completed_turn_span = {
        agent_id = lifecycle.active_agent_id,
        model = lifecycle.active_model,
        revision = lifecycle.active_revision,
        from_id = from_id,
        open_start = open_start,
        to_id = to_id,
    }
    return to_id
end

deactivation_refs = function(state)
    local span = type(state) == "table" and state.completed_turn_span or nil
    if type(span) ~= "table" or span.agent_id ~= state.active_agent_id
        or span.model ~= state.active_model or span.revision ~= state.active_revision
        or type(span.to_id) ~= "string" or span.to_id == "" then
        return nil
    end
    local range = { to_id = span.to_id }
    if type(span.from_id) == "string" and span.from_id ~= "" then
        range.from_id = span.from_id
    elseif span.open_start ~= true then
        return nil
    end
    return { deactivation_range = range }
end

-- Whether `marker` (a turn id) names the current turn.
local function ends_current_turn(ctx, marker): boolean
    local state = ctx.turn_state
    return type(state) == "table" and marker ~= nil and marker == (state.id or state.message_id)
end

-- Whether the current turn ended by creating a form (control_forms keys its
-- one-form-per-turn marker by the same turn id), or the approval gate ended
-- it (a stop denial, expiry, finish, deletion, exit, no approval UI or the
-- request cap). Such a turn takes no further step; steering that is still
-- pending starts the next turn instead (session.flush_held).
function message_handlers.ended_by_form(ctx): boolean
    return ends_current_turn(ctx, ctx.form_turn_id)
end

function message_handlers.ended_by_approval(ctx): boolean
    return ends_current_turn(ctx, ctx.approval_turn_end)
end

-- The interaction a turn start or end persists, resolved against the state
-- it is about to commit.
local function interaction_for(ctx: any, turn_state: any, status: any, stop_requested: any)
    return input_policy.snapshot(ctx, {
        config = ctx.config,
        turn_state = turn_state,
        status = status,
        stop_requested = stop_requested,
        input_policy_revision = ctx.input_policy_revision,
        interaction = ctx.interaction,
    })
end

-- Completes the current turn: the turn state goes inactive and the session
-- idle (failed and finishing stay as they are), persisted with the new
-- interaction before it is announced. Returns true, or nil and an error.
function message_handlers.complete_turn(ctx)
    local state = ctx.turn_state
    local candidate_state = nil
    if state then
        candidate_state = copy_table(state)
        candidate_state.active = false
        candidate_state.input_policy = nil
        -- A failed runtime stays failed at the queue-empty boundary.
        local failed = ctx.status == consts.STATUS.FAILED
        candidate_state.failed = failed and true or nil
        candidate_state.handoff = nil
        candidate_state.stopped = nil
    end
    local target_status
    if ctx.status == consts.STATUS.FAILED then
        target_status = consts.STATUS.FAILED
    else
        target_status = ctx.status ~= "finishing" and consts.STATUS.IDLE or ctx.status
    end
    local interaction = interaction_for(ctx, candidate_state, target_status, ctx.stop_requested)
    local meta = { interaction = interaction }
    if expiring_prompt_cache(current_agent(ctx)) then
        meta.model_step_at = ctx.model_step_at
        meta.model_cache_ttl = ctx.model_cache_ttl
        meta.model_cache_expires_at = ctx.model_cache_expires_at
    end
    local ok, err = ctx.writer:update_meta({ status = target_status, meta = meta })
    if not ok then
        return nil, err or "Failed to persist turn completion"
    end
    record_completed_turn_span(ctx, state)
    ctx.turn_state = candidate_state
    ctx.status = target_status
    input_policy.accept_committed(ctx, interaction)
    return true
end

-- Called only by the session inbox after its command bus becomes empty. The
-- turn continues while steering is due (accepted before any pending form
-- answer), unless it ended by creating a form.
--
-- opts.defer_completion: a turn that ends normally (not stopped, failed or
-- finishing) is left running, with ctx.completion_deferred set, and the end
-- of the turn completes it (session.flush_held): idle when nothing follows,
-- or straight into the next turn when admitted answers or steering left
-- after a form start one. Completing it here first wrote idle and then
-- running again, two status changes the clients saw as a flicker.
function message_handlers.finish_turn(ctx, opts)
    local state = ctx.turn_state
    local ends_normally = state and state.active and not is_turn_blocked(ctx)
    if ends_normally and not message_handlers.ended_by_form(ctx) and not message_handlers.ended_by_approval(ctx) then
        local updates, err = answer_admission.prepare_pending_inputs(ctx, nil)
        if not updates then return nil, err or "Failed to read pending input" end
        if #updates > 0 then
            return { completed = false, next_ops = { {
                type = consts.OP_TYPE.AGENT_STEP, message_id = state.message_id,
                request_id = state.request_id, from_user = false,
                ui_action_runtime = state.ui_action_runtime,
            } } }
        end
    end
    local coordinator = type(ctx.coordinator) == "table" and ctx.coordinator or nil
    if opts and opts.defer_completion and ends_normally and ctx.status == consts.STATUS.RUNNING
        and coordinator and coordinator.state == "running" then
        ctx.completion_deferred = true
        -- complete_turn does not run when the next turn replaces this one, and
        -- the answers admitted next must not end up in this turn's span.
        record_completed_turn_span(ctx, state)
        return { completed = true, next_ops = {} }
    end
    local completed, complete_err = message_handlers.complete_turn(ctx)
    if not completed then return nil, complete_err end
    return { completed = true, next_ops = {} }
end

-- Starts a turn at `message_id` (a row that is already stored) the way an
-- idle typed message does in handle_message: the running status and the
-- new interaction are persisted first, then the turn state follows. Used for
-- turns that answer form answers or steering left after a form. `anchor`
-- (turn_anchor) is the turn's span start when rows were admitted for it first.
function message_handlers.start_turn(ctx, message_id: any, anchor: any?)
    local prior = anchor or message_handlers.turn_anchor(ctx)
    local next_turn = {
        active = true, steps = 0, repeated_calls = 0, message_id = message_id,
        span_from_id = prior.id, span_anchor_known = prior.known, span_open_start = prior.empty,
    }
    local interaction = interaction_for(ctx, next_turn, consts.STATUS.RUNNING, false)
    local ok, err = ctx.writer:update_meta({ status = consts.STATUS.RUNNING, meta = { interaction = interaction } })
    if not ok then return nil, err or "Failed to persist turn start" end
    ctx.turn_generation = (tonumber(ctx.turn_generation) or 0) + 1
    ctx.turn_state = next_turn
    ctx.stop_requested = false
    ctx.status = consts.STATUS.RUNNING
    input_policy.accept_committed(ctx, interaction)
    return true
end

-- Deterministic rendering of a tool call's arguments, so two rounds compare equal regardless
-- of table iteration order.
local function canonical(value: any): string
    if type(value) ~= "table" then
        local text = tostring(value)
        return type(value) .. ":" .. #text .. ":" .. text
    end
    local keys = {}
    for key in pairs(value) do
        keys[#keys + 1] = key
    end
    table.sort(keys, function(a, b)
        return canonical(a) < canonical(b)
    end)
    local parts = {}
    for _, key in ipairs(keys) do
        parts[#parts + 1] = canonical(key) .. "=" .. canonical(value[key])
    end
    return "{" .. table.concat(parts, ",") .. "}"
end

local function action_fingerprint(call: any): string
    local args = call.args
    if (call.valid == false or call.arguments_error ~= nil) and type(call.raw_arguments) == "string" then
        args = call.raw_arguments
    elseif args == nil and call.arguments ~= nil then
        args = call.arguments
    end
    if type(args) == "string" then
        local decoded, err = json.decode(args)
        if not err then args = decoded end
    end
    -- Failure history lasts for the turn. Keep fixed-size keys rather than retaining
    -- every large argument payload for the lifetime of a long conversation turn.
    local fingerprint, err = hash.sha256(canonical({ name = call.name, registry_id = call.registry_id, arguments = args }))
    if err then error(err) end
    return fingerprint
end

-- Preserve the whole-round guard, and also count repeated failed actions across
-- changing batches. Only recovery of that action resets its failure history; an
-- unrelated success is not proof that it recovered. Corrected arguments have a
-- new fingerprint. Parallel duplicates count once per round, not per call.
function message_handlers.note_tool_round(ctx: SessionContext, results: any): number
    local state = turn_state(ctx)
    local parts = {}
    local failures = {}
    local successes = {}
    for _, entry in pairs(results or {}) do
        local call = (type(entry) == "table" and entry.tool_call) or {}
        local fingerprint = action_fingerprint(call)
        parts[#parts + 1] = fingerprint
        if entry.error then failures[fingerprint] = true else successes[fingerprint] = true end
    end
    local count: number = tonumber(state.round_repeats) or 0
    if #parts == 0 then
        return count
    end

    table.sort(parts)
    local fingerprint = table.concat(parts, "|")
    if fingerprint == state.last_round and not (state.last_round_failed and next(failures) == nil) then
        count = count + 1
    else
        count = 1
    end
    state.round_repeats = count
    state.last_round = fingerprint
    state.last_round_failed = next(failures) ~= nil

    local failed_actions = state.failed_actions or {}
    for action in pairs(successes) do
        if not failures[action] then failed_actions[action] = nil end
    end
    local failed_repeats = 0
    for action in pairs(failures) do
        failed_actions[action] = (failed_actions[action] or 0) + 1
        failed_repeats = math.max(failed_repeats, failed_actions[action])
    end
    state.failed_actions = failed_actions
    state.failed_repeats = failed_repeats
    state.repeated_calls = math.max(count, failed_repeats)

    return state.repeated_calls
end

local function stop_turn(ctx: SessionContext, op: any, agent: any, state: table, reason: string, detail: string): table
    state.failed = true
    input_policy.clear_turn(ctx)
    local notice = "Turn stopped: " .. detail
    ctx.writer:add_message(consts.MSG_TYPE.SYSTEM, notice, {
        system_action = consts.SYSTEM_ACTIONS.TURN_LIMIT,
        reason = reason,
        steps = state.steps - 1,
        repeated_calls = state.repeated_calls,
        source_id = op.message_id
    })
    ctx.writer:add_message(consts.MSG_TYPE.DEVELOPER,
        "The previous turn was stopped by the session: " .. detail
            .. " Do not resume that loop when the conversation continues. Report what was done, "
            .. "what failed and why, and ask the user how to proceed.",
        { system_action = consts.SYSTEM_ACTIONS.TURN_LIMIT })
    ctx.upstream:session_error("turn_limit_reached", notice)

    local _, lifecycle_err = apply_lifecycle(ctx, lifecycle_runtime.PHASE.AFTER_STEP, agent, {
        reason = reason,
        refs = {
            message_id = op.message_id,
            request_id = op.request_id
        },
        outcome = {
            state = OUTCOME.COMPLETED,
            reason = REASON.MAX_ITERATIONS_REACHED
        }
    })
    if lifecycle_err then
        ctx.upstream:message_error(op.message_id, consts.ERROR_CODES.AGENT_ERROR, lifecycle_err)
    end

    return {
        message_id = op.message_id,
        completed = true,
        stopped = reason,
        next_ops = {}
    }
end

local function error_text(err: any): string
    if type(err) == "table" and type(err.message) == "string" then
        return err.message
    end
    if type(err) == "table" then
        local encoded = json.encode(err)
        if encoded then return encoded end
    end
    return tostring(err)
end

local INVALID_ARGS_SNIPPET_MAX_BYTES = 512

local function bounded_snippet(text: string): string
    if #text <= INVALID_ARGS_SNIPPET_MAX_BYTES then
        return text
    end
    return text_clamp.head(text, INVALID_ARGS_SNIPPET_MAX_BYTES)
        .. string.format("... [truncated; %d bytes total]", #text)
end

local function raw_arguments_snippet(tool_call: any, original_call: any): string?
    local raw: any = nil
    if type(tool_call) == "table" then
        if type(tool_call.raw_arguments) == "string" then raw = tool_call.raw_arguments
        elseif type(tool_call.args) == "string" then raw = tool_call.args
        elseif type(tool_call.arguments) == "string" then raw = tool_call.arguments end
    end
    if raw == nil and type(original_call) == "table" then
        if type(original_call.raw_arguments) == "string" then raw = original_call.raw_arguments
        elseif type(original_call.arguments) == "string" then raw = original_call.arguments end
    end
    if type(raw) == "string" then
        return bounded_snippet(raw)
    end
    local structured: any = nil
    if type(tool_call) == "table" and type(tool_call.args) == "table" then
        structured = tool_call.args
    elseif type(original_call) == "table" and type(original_call.arguments) == "table" then
        structured = original_call.arguments
    end
    if type(structured) == "table" then
        local encoded, encode_err = json.encode(structured)
        if not encode_err and type(encoded) == "string" then
            return bounded_snippet(encoded)
        end
    end
    return nil
end

local function invalid_arguments_model_error(err_msg: string, tool_call: any, original_call: any): string
    if err_msg:find("^Failed to get tool schema:") then
        return err_msg
    end
    local is_parse_error = err_msg:find("^Failed to parse arguments:") ~= nil
        or (type(original_call) == "table" and original_call.arguments_error ~= nil)
        or (type(tool_call) == "table" and tool_call.arguments_error ~= nil)
    local parts = { err_msg }
    local snippet = raw_arguments_snippet(tool_call, original_call)
    if snippet ~= nil then
        if snippet == "" then
            parts[#parts + 1] = "Received empty arguments."
        elseif is_parse_error then
            parts[#parts + 1] = "Received malformed arguments: " .. snippet
        else
            parts[#parts + 1] = "Received arguments: " .. snippet
        end
    end
    if is_parse_error then
        parts[#parts + 1] = "Tool call arguments could not be parsed as valid JSON. "
            .. "Retry with a single complete, valid JSON object matching the tool's parameter schema "
            .. "(check for truncated output, unclosed quotes/braces, or trailing text), "
            .. "or explain the problem to the user if you cannot proceed."
    else
        parts[#parts + 1] = "Tool call arguments failed validation. "
            .. "Retry with a single valid JSON object matching the tool's parameter schema, "
            .. "or explain the problem to the user if you cannot proceed."
    end
    return table.concat(parts, "\n")
end

-- The structured form of a native error ({ kind, retryable, details }), nil for text.
local function native_error_details(err: any): table?
    if err == nil or type(err) == "string" or type(err) == "table" then return nil end
    return { kind = err:kind(), retryable = err:retryable(), details = err:details() }
end

-- The description of a failed provider call: its code, sentence and next step for clients.
local function provider_failure(details: any): table?
    local described = type(details) == "table" and details.provider_failure or nil
    if type(described) ~= "table" then return nil end
    return { code = described.code, message = described.message, next_step = described.next_step }
end

-- Inline artifacts are created by a tool round, then normally referenced by
-- the model in its following response. A terminal response carries the
-- system-issued references as presentation metadata as well. The renderer owns
-- placement: it preserves an authored component when it rendered one and
-- mounts a missing reference outside the Markdown body.  Session must not
-- append markup to model text: Markdown may legally end in an unterminated
-- fence, quote, or HTML context.
local function terminal_inline_artifact_presentation(ctx: SessionContext,
    tool_call_count: number): (any?, {any}?)
    local state = ctx.turn_state
    local pending = state and state.pending_inline_artifacts
    if type(pending) ~= "table" or #pending == 0 or tool_call_count > 0 then return nil, nil end

    local refs = {}
    local seen = {}
    for _, artifact in ipairs(pending) do
        local artifact_id = type(artifact) == "table" and artifact.artifact_id or nil
        if type(artifact_id) == "string" and artifact_id ~= "" and not seen[artifact_id] then
            refs[#refs + 1] = { artifact_id = artifact_id }
            seen[artifact_id] = true
        end
    end
    if #refs == 0 then return nil, nil end
    return { artifact_refs = refs }, pending
end

local function commit_inline_artifacts(ctx: SessionContext, pending: {any}?)
    if pending and ctx.turn_state and ctx.turn_state.pending_inline_artifacts == pending then
        ctx.turn_state.pending_inline_artifacts = nil
    end
end

local function queue_inline_artifacts(ctx: SessionContext, created_artifacts: any)
    if type(created_artifacts) ~= "table" then return end
    local pending = nil
    for _, artifact in ipairs(created_artifacts) do
        if type(artifact) == "table" and artifact.inline == true
            and type(artifact.artifact_id) == "string" and artifact.artifact_id ~= "" then
            pending = pending or {}
            table.insert(pending, { artifact_id = artifact.artifact_id })
        end
    end
    if pending and #pending > 0 then
        local state = turn_state(ctx)
        state.pending_inline_artifacts = state.pending_inline_artifacts or {}
        for _, artifact in ipairs(pending) do
            table.insert(state.pending_inline_artifacts, artifact)
        end
    end
end

-- A round that ends the turn has no later assistant row to present its inline
-- artifacts (terminal_inline_artifact_presentation), so each one gets the
-- artifact row and the announcement a client's reference gets.
local function reference_inline_artifacts(ctx: SessionContext): (boolean?, string?)
    local state = ctx.turn_state
    local pending = state and state.pending_inline_artifacts or {}
    for _, artifact in ipairs(pending) do
        local message_id, err = ctx.writer:add_message(consts.MSG_TYPE.ARTIFACT, "",
            { artifact_id = artifact.artifact_id })
        if err then return nil, err end
        ctx.upstream:send_message_update(message_id, "artifact", {
            message_id = message_id, artifact_id = artifact.artifact_id,
        })
    end
    if state then state.pending_inline_artifacts = nil end
    return true
end

-- Ends only the current turn after an agent, provider, or configuration failure; the
-- session stays open and accepts the next message. Use it only before add_response:
-- after that the turn has stored tool intents, and failures must stay fatal so the
-- command bus settles them.
-- opts.after_step: BEFORE_STEP ran and AFTER_STEP has not, so close the step as failed.
-- opts.tokens: usage reported by a step that did run.
-- opts.error_data: structured data of the failure for clients, stored with the notice and sent with the error update.
local function fail_turn(ctx: SessionContext, op: any, agent: any, response_id: string,
    code: string, err: any, opts: table?): (table?, string?)
    local detail = error_text(err)
    if opts and opts.tokens then
        local _, token_err = persist_token_usage(ctx, opts.tokens)
        if token_err then return nil, error_text(token_err) end
    end

    turn_state(ctx).failed = true
    input_policy.clear_turn(ctx)
    ctx.upstream:message_error(response_id, code, detail, opts and opts.error_data)

    local memory_recall_error = opts and opts.memory_recall_error
    if opts and opts.after_step then
        apply_lifecycle(ctx, lifecycle_runtime.PHASE.AFTER_STEP, agent, {
            reason = REASON.HOST_FAILED,
            refs = {
                message_id = op.message_id,
                response_id = response_id,
                request_id = op.request_id
            },
            outcome = {
                state = OUTCOME.FAILED,
                reason = REASON.HOST_FAILED,
                memory_recall_error = memory_recall_error
            }
        })
    end

    ctx.writer:add_message(consts.MSG_TYPE.SYSTEM, "Turn failed: " .. detail, {
        system_action = consts.SYSTEM_ACTIONS.TURN_FAILED,
        error_code = code,
        error_details = opts and opts.error_details,
        error_data = opts and opts.error_data,
        source_id = op.message_id,
        response_id = response_id,
        memory_recall_error = memory_recall_error
    })

    return {
        message_id = op.message_id,
        response_id = response_id,
        completed = true,
        failed = detail,
        next_ops = {}
    }
end

-- The data of an input item and its text, "" when it has none.
local function input_data(item: any): (table, string)
    local data = type(item.data) == "table" and item.data or {}
    return data, type(data.text) == "string" and data.text or ""
end

-- Persists one input message and announces a user message as received once it is stored.
-- opts.tx writes on a caller's transaction; opts.announce = false leaves the
-- announcement to the caller (after its commit).
function message_handlers.write_input(ctx, item, opts)
    opts = opts or {}
    local data, text = input_data(item)
    local msg_type = data.type
    if msg_type ~= consts.MSG_TYPE.DEVELOPER and msg_type ~= consts.MSG_TYPE.SYSTEM then
        msg_type = consts.MSG_TYPE.USER
    end
    local message_id, err = ctx.writer:add_message(msg_type, text, {
        message_id = item.message_id, file_uuids = data.file_uuids
    }, nil, nil, nil, opts.tx and { tx = opts.tx } or nil)
    if err then return nil, err end
    if opts.announce ~= false then message_handlers.announce_input(ctx, message_id, msg_type, item) end
    return message_id, msg_type
end

function message_handlers.announce_input(ctx, message_id, msg_type, item)
    if msg_type ~= consts.MSG_TYPE.USER or not ctx.upstream then return end
    local data, text = input_data(item)
    ctx.upstream:message_received(message_id, text, data.file_uuids)
end

-- A stopping command bus still settles the turn it stops.
local function turn_active(ctx: any): any
    return (ctx.turn_state and ctx.turn_state.active == true)
        or answer_admission.bus_state(ctx) == "draining_stop"
end

function message_handlers.handle_message(ctx, op)
    local data, text = input_data(op)
    if data.type == consts.MSG_TYPE.DEVELOPER or data.type == consts.MSG_TYPE.SYSTEM then
        local message_id, write_err = message_handlers.write_input(ctx, op)
        if not message_id then return nil, write_err end
        return { message_id = message_id, completed = true }
    end

    local attachments = data.context_attachments
    local reference = data.context_attachments_ref
    local receipt, accepted_message = nil, nil
    local existing_plain_message = nil
    if reference == nil and attachments == nil
        and op.request_id and type(ctx.writer.get_message_by_request_id) == 'function' then
        local lookup_err
        existing_plain_message, lookup_err = ctx.writer:get_message_by_request_id(op.request_id)
        if lookup_err then return nil, lookup_err end
    end
    if reference == nil and attachments ~= nil and op.request_id and type(ctx.writer.get_message_by_request_id) == 'function' then
        local existing, lookup_err = ctx.writer:get_message_by_request_id(op.request_id)
        if lookup_err then return reject_transport(ctx, op, 'CONTEXT_STAGING_UNAVAILABLE') end
        if existing then
            local supplied = context_attachments.canonical_json(attachments)
            local original = context_attachments.canonical_json(existing.metadata and existing.metadata.context_attachments)
            if existing.context_receipt or not supplied or supplied ~= original then
                return reject_transport(ctx, op, consts.ERROR_CODES.REQUEST_CONFLICT)
            end
            accepted_message = existing
            attachments = existing.metadata.context_attachments
        end
    end
    if reference ~= nil then
        local staging = message_handlers._context_staging
        if attachments ~= nil or not staging.valid_reference(reference) or not staging.valid_request_id(op.request_id) then
            return reject_transport(ctx, op, 'INVALID_CONTEXT_REFERENCE')
        end
        local existing, lookup_err = ctx.writer:get_message_by_request_id(op.request_id)
        if lookup_err then return reject_transport(ctx, op, 'CONTEXT_STAGING_UNAVAILABLE') end
        local prior = existing and existing.context_receipt
        if prior and prior.actor_id == ctx.user_id
            and context_attachments.canonical_json(prior.reference) == context_attachments.canonical_json(reference) then
            accepted_message = existing
            attachments = existing.metadata and existing.metadata.context_attachments
            if type(attachments) ~= 'table' then return reject_transport(ctx, op, 'INVALID_CONTEXT_RECEIPT') end
            local canonical = context_attachments.canonical_json(attachments)
            if not canonical or #canonical ~= reference.content_bytes
                or 'sha256:' .. hash.sha256(canonical) ~= reference.content_hash then
                return reject_transport(ctx, op, 'INVALID_CONTEXT_RECEIPT')
            end
        else
            local resolve_err
            attachments, resolve_err = staging.resolve(ctx.user_id, ctx.session_id, op.request_id, reference)
            if not attachments then return reject_transport(ctx, op, resolve_err) end
            receipt = { actor_id = ctx.user_id, reference = reference }
        end
    end
    if attachments ~= nil and not accepted_message then
        local validated, validation_err = context_attachments.validate(attachments, {
            session_id = ctx.session_id,
            require_visual_authorization = true,
            visual_authorizer = message_handlers._authorize_visual,
            visual_resolver = message_handlers._resolve_visual,
        })
        if not validated then
            if op.request_id then
                ctx.upstream:command_error(
                    op.request_id,
                    consts.ERROR_CODES.INVALID_CONTEXT_ATTACHMENTS,
                    context_attachments.format_error(validation_err)
                )
            end
            return {
                completed = true,
                rejected = true,
                error = validation_err
            }
        end
        attachments = validated
    end

    local request_hash = nil
    if op.request_id then
        local canonical, canonical_err = context_attachments.canonical_json({
            text = data.text or "",
            file_uuids = data.file_uuids or {},
            context_attachments = attachments or {},
        })
        if not canonical then
            ctx.upstream:command_error(op.request_id, consts.ERROR_CODES.INVALID_JSON, tostring(canonical_err))
            return { completed = true, rejected = true, error = consts.ERROR_CODES.INVALID_JSON }
        end
        local digest, digest_err = hash.sha256(canonical)
        if digest_err then return nil, digest_err end
        request_hash = "sha256:" .. digest
    end
    if existing_plain_message then
        if existing_plain_message.request_hash ~= request_hash then
            return reject_transport(ctx, op, consts.ERROR_CODES.REQUEST_CONFLICT)
        end
        accepted_message = existing_plain_message
    end
    if accepted_message and accepted_message.request_hash ~= request_hash then
        return reject_transport(ctx, op, consts.ERROR_CODES.REQUEST_CONFLICT)
    end

    -- An exact retry of a stored request is acknowledged again, even when the
    -- session would refuse a new message now.
    local function acknowledge_duplicate(message_id, stored)
        answer_admission.note_retry(ctx, message_id, op.conn_pid, turn_active(ctx))
        local stored_metadata = type(stored) == "table" and type(stored.metadata) == "table" and stored.metadata or nil
        ctx.upstream:message_received(message_id, text, data.file_uuids,
            stored_metadata and stored_metadata.input, op.request_id, attachments)
        return { completed = true, duplicate = true, message_id = message_id }
    end
    if accepted_message then
        return acknowledge_duplicate(accepted_message.message_id, accepted_message)
    end

    if not validate_file_references(data.file_uuids, ctx.user_id, ctx.session_id) then
        return reject_file_references(ctx, op)
    end
    if not has_text(data.text) and not (type(attachments) == "table" and #attachments > 0)
        and not (type(data.file_uuids) == "table" and #data.file_uuids > 0) then
        local code = consts.ERROR_CODES.EMPTY_MESSAGE
        if op.request_id then ctx.upstream:command_error(op.request_id, code, "Message has no text or attachments") end
        return { completed = true, rejected = true, error = code }
    end

    if not input_policy.accepts(ctx) then
        if op.request_id then ctx.upstream:command_error(op.request_id, "INPUT_BLOCKED",
            "Session is not accepting messages right now") end
        return { completed = true }
    end
    local active = turn_active(ctx)
    local steered = active and input_policy.steers(ctx, current_agent(ctx))
    local input = nil :: any
    if steered then
        input = { state = "pending" }
    elseif active then
        input = { state = "pending", next_turn = true }
    end
    local prior_id, prior_known, prior_empty, prior_date = nil, false, false, nil
    if not active then prior_id, prior_known, prior_empty, prior_date = latest_message_id(ctx) end

    local answers: {any} = {}
    if not active and not op.exiting and not answer_admission.finishing(ctx) then
        -- Form answers accepted before this message go first: a lost wake-up
        -- must not let a later typed message overtake them in the history.
        -- No turn starts for them here; the turn this message starts sees
        -- them ahead of it. A finishing or exiting session leaves them
        -- pending for its next start.
        local admit_err
        answers, admit_err = answer_admission.admit_in_order(ctx, nil)
        if admit_err then
            logger:warn("form answer admission before a message failed",
                { session_id = ctx.session_id, error = tostring(admit_err) })
        end
    end

    local metadata = { file_uuids = data.file_uuids, context_attachments = attachments }
    if input then metadata.input = input end
    local message_id, err, duplicate
    local committed_interaction
    local next_turn = nil
    if active then
        local new_id, id_err = uuid.v7()
        if id_err then return nil, "Failed to generate message ID: " .. tostring(id_err) end
        metadata.message_id = new_id
        answer_admission.note_request(ctx, new_id, { request_id = op.request_id,
            ui_action_runtime = op.ui_action_runtime, conn_pid = op.conn_pid })
        message_id, err, duplicate = ctx.writer:add_message(consts.MSG_TYPE.USER, text, metadata,
            op.request_id, request_hash, receipt)
        if not message_id or duplicate then answer_admission.take_request(ctx, new_id) end
    else
        if type(ctx.writer.admit_message) ~= "function" then
            return nil, "Session writer does not support atomic admission"
        end
        next_turn = {
            active = true, steps = 0, repeated_calls = 0,
            span_from_id = prior_id, span_anchor_known = prior_known,
            span_open_start = prior_empty,
            idle_seconds = seconds_idle(ctx, prior_date),
        }
        local next_interaction = interaction_for(ctx, next_turn, consts.STATUS.RUNNING, false)
        message_id, err, duplicate = ctx.writer:admit_message(consts.MSG_TYPE.USER, text, metadata, {
            status = consts.STATUS.RUNNING,
            meta = { interaction = next_interaction },
        }, op.request_id, request_hash, receipt)
        if message_id and not duplicate then committed_interaction = next_interaction end
    end
    -- Storage failures return to the session inbox, which reports them once.
    if err then
        -- The answers are admitted but no turn starts for them.
        answer_admission.publish_admitted(answers)
        if receipt and (err == 'CONTEXT_REFERENCE_UNAVAILABLE' or err == 'INVALID_CONTEXT_REFERENCE'
            or err == 'CONTEXT_SESSION_UNAVAILABLE') then
            return reject_transport(ctx, op, err)
        end
        return nil, err
    end
    if not message_id then
        -- The answers are admitted but no turn starts for them.
        answer_admission.publish_admitted(answers)
        return nil, "Failed to persist input"
    end
    if duplicate then
        answer_admission.publish_admitted(answers)
        return acknowledge_duplicate(message_id, nil)
    end

    if next_turn then
        next_turn.message_id = message_id
        ctx.turn_generation = (tonumber(ctx.turn_generation) or 0) + 1
        ctx.turn_state = next_turn
        ctx.stop_requested = false
        ctx.status = consts.STATUS.RUNNING
        answer_admission.set_sender(ctx, message_id, op.conn_pid)
    end
    if committed_interaction then input_policy.accept_committed(ctx, committed_interaction) end
    ctx.upstream:message_received(message_id, text, data.file_uuids, input, op.request_id, attachments)
    -- After the running status, so their forms read as being answered.
    answer_admission.publish_admitted(answers)
    return {
        message_id = message_id, completed = active,
        -- A new steering input is stored as pending (wakes the approval gate).
        steered = steered or nil,
        next_ops = active and {} or { { type = consts.OP_TYPE.AGENT_STEP, message_id = message_id,
            request_id = op.request_id, from_user = true, ui_action_runtime = op.ui_action_runtime } },
    }
end

-- A form answer arrived (or the plugin asks the session to look for pending
-- ones) while no turn is active, the session starts, or a Stop settled with
-- messages waiting. Runs from the session inbox, like an idle typed message,
-- so a message cannot start a second turn meanwhile. Admits the pending
-- answers and waiting messages and starts one turn for the latest; answers
-- of a stopped turn start none. The running status is persisted before anything
-- is admitted, so a failed status write leaves the rows pending for the next
-- scan. A storage failure is logged and leaves the rows pending; the
-- plugin's periodic scan asks again.
function message_handlers.admit_answer(ctx)
    if answer_admission.finishing(ctx) or answer_admission.bus_state(ctx) == "closed" then
        return { completed = true }
    end
    local pending, list_err = message_repo.list_pending_answers(ctx.session_id, answer_admission.SCAN_LIMIT)
    if not pending then
        logger:warn("pending form answer scan failed", { session_id = ctx.session_id, error = tostring(list_err) })
        return { completed = true }
    end
    if #pending == 0 then return { completed = true } end

    local wants_turn = false
    local stopped = answer_admission.stopped_answers(ctx)
    for _, row in ipairs(pending) do
        if not stopped[row.message_id] then wants_turn = true end
    end
    wants_turn = wants_turn and not answer_admission.no_turn_follows(ctx)
    if wants_turn then
        local started, start_err = message_handlers.start_turn(ctx, nil)
        if not started then
            logger:warn("session status update failed", { session_id = ctx.session_id, error = tostring(start_err) })
            return { completed = true }
        end
        ctx.sender_message_id = nil
    end

    local admitted, admit_err = answer_admission.admit_in_order(ctx, nil)
    if admit_err then
        logger:warn("form answer admission failed", { session_id = ctx.session_id, error = tostring(admit_err) })
    end
    local start_id = nil
    if wants_turn then
        local start_err
        start_id, start_err = answer_admission.turn_start_after(ctx, admitted, false)
        if start_err then
            logger:warn("pending input scan failed", { session_id = ctx.session_id, error = tostring(start_err) })
        end
    end
    if not start_id or answer_admission.no_turn_follows(ctx) then
        -- Nothing admitted for a turn (already admitted, a failed write, or
        -- only answers of a stopped turn): back to idle.
        if wants_turn then
            local _, complete_err = message_handlers.complete_turn(ctx)
            if complete_err then
                logger:warn("session status update failed",
                    { session_id = ctx.session_id, error = tostring(complete_err) })
            end
        end
        answer_admission.defer_publish(ctx, admitted)
        return { completed = true }
    end
    ctx.turn_state.message_id = start_id
    answer_admission.publish_admitted(admitted)
    local request = answer_admission.request_of(admitted, start_id)
    return { message_id = start_id, next_ops = {{
        type = consts.OP_TYPE.AGENT_STEP, message_id = start_id, from_user = true,
        request_id = request.request_id, ui_action_runtime = request.ui_action_runtime,
    }} }
end

-- After a Stop settled: starts a turn when messages wait. Form answers alone
-- start none (flush_held admitted them with the Stop).
function message_handlers.resume_waiting_messages(ctx)
    local pending, list_err = message_repo.list_pending_answers(ctx.session_id, answer_admission.SCAN_LIMIT)
    if not pending then
        logger:warn("waiting message scan failed", { session_id = ctx.session_id, error = tostring(list_err) })
        return { completed = true }
    end
    for _, row in ipairs(pending) do
        if input_metadata.is_waiting(row) then return message_handlers.admit_answer(ctx) end
    end
    return { completed = true }
end

function message_handlers.thinking_limits(ctx: any): any
    local app, mode = consts.session_show_thinking(), consts.session_thinking_stream()
    if consts.details_viewer_check() then mode = "after_step" end
    local config = ctx.config
    if app == "none" then return { app = app, level = "none", mode = mode,
        revision = details_policy.revision(config), config = config } end
    local repo = ctx.writer._session_repo
    -- Trusted service updates commit outside this process, before its mailbox
    -- receives the new revision. Read at step start and for the closing marker.
    if repo and type(repo.get) == "function" then
        local session = repo.get(ctx.session_id, ctx.user_id)
        -- A failed policy read cannot authorize live content.
        if not session then return { app = app, level = "none", mode = mode,
            revision = details_policy.revision(config), config = config } end
        config = session.config
    end
    local level = details_policy.current(config, ctx.config.agent_id, nil, nil).thinking
    return { app = app, level = level, mode = mode, revision = details_policy.revision(config), config = config }
end

-- Agent, provider, and configuration failures end the turn through fail_turn and keep
-- the session open. Storage and consistency failures return nil, err, which the
-- command bus treats as fatal.
function message_handlers.agent_step(ctx, op)
    local handed_off = take_over_handoff(ctx)
    if is_turn_blocked(ctx) then return { completed = true, next_ops = {} } end
    local recovered, recovery_err = message_handlers.recover_behavior_controls(ctx)
    if not recovered then return nil, recovery_err end
    local response_id, id_err = uuid.v7()
    if id_err then
        return nil, "Failed to generate response ID: " .. tostring(id_err)
    end
    if op.from_user and type(ctx.activate_attention_turn) == "function" then
        op.ui_action_runtime = ctx.activate_attention_turn(op)
    end
    local input_updates, input_err = answer_admission.prepare_pending_inputs(ctx,
        op.from_user and op.message_id or nil)
    if not input_updates then return nil, input_err end
    local prompt_options = { input_overrides = input_updates }

    if not ctx.config.agent_id or ctx.config.agent_id == "" then
        return fail_turn(ctx, op, nil, response_id, consts.ERROR_CODES.AGENT_ERROR,
            "No agent configured for this session")
    end

    local agent, agent_err = ctx.agent_ctx:load_agent(ctx.config.agent_id, {
        model = ctx.config.model
    })
    if not agent then
        return fail_turn(ctx, op, nil, response_id, consts.ERROR_CODES.AGENT_ERROR,
            "Failed to load agent: " .. error_text(agent_err or "unknown error"),
            { error_data = native_error_details(agent_err) })
    end

    -- Loop guards (see above). Every step of the turn is counted, including the one that
    -- answers the user's message, which also starts a fresh count.
    ctx.current_agent = agent
    local state = ctx.turn_state
    local idle_seconds: number? = nil
    if state then
        if op.from_user and state.message_id == op.message_id then idle_seconds = state.idle_seconds end
        state.idle_seconds = nil
    end
    local fresh_turn = not state or state.active == false or (op.from_user and state.message_id ~= op.message_id)
    if fresh_turn then
        state = begin_turn(ctx, op.message_id)
    end
    if op.from_user then state.request_id = op.request_id end
    -- Steered input continues the same turn, so it keeps the turn's Host binding.
    if op.from_user then state.ui_action_runtime = op.ui_action_runtime
    elseif fresh_turn then state.ui_action_runtime = nil end
    op.ui_action_runtime = state.ui_action_runtime
    state.steps = state.steps + 1
    local max_steps, max_repeats, max_failed_repeats = loop_limits(ctx, agent)
    if max_steps > 0 and state.steps > max_steps then
        return stop_turn(ctx, op, agent, state, "max_iterations", string.format(
            "%d agent steps without a final answer (limit %d).", state.steps - 1, max_steps))
    end
    if max_failed_repeats > 0 and (state.failed_repeats or 0) >= max_failed_repeats then
        local detail = string.format(
            "the same failed action repeated %d rounds without successful progress (limit %d).",
            state.failed_repeats, max_failed_repeats)
        return stop_turn(ctx, op, agent, state, "repeated_tool_calls", detail)
    end
    if max_repeats > 0 and (state.round_repeats or state.repeated_calls or 0) >= max_repeats then
        local detail = string.format(
            "the same tool round repeated %d times in a row with identical arguments (limit %d).",
            state.round_repeats or state.repeated_calls, max_repeats)
        return stop_turn(ctx, op, agent, state, "repeated_tool_calls", detail)
    end

    -- Tool approval activation: before any other side effect of the step
    -- and before the model call. It fails closed: a listed trait
    -- that can't be activated ends the turn with no model call.
    local _, activation_err, activation_kind = activation.apply(ctx, agent)
    if activation_err then
        if activation_kind == activation.FAILURE.STORAGE then return nil, activation_err end
        return fail_turn(ctx, op, agent, response_id, activation.ERROR_CODE, activation_err)
    end
    local lifecycle_agent = agent
    agent = activation.bind(ctx, agent)
    agent = attention_availability.bind(ctx, agent)
    ctx.current_agent = agent

    if handed_off then
        state.route = nil
        local _, policy_err = input_policy.publish(ctx :: any)
        if policy_err then return nil, policy_err end
    end

    -- A turn gets one time note, from the first agent that declares time context:
    -- the one the user message reached, or a successor after a handoff. It is
    -- rendered here so a bad configuration fails before any side effect, and
    -- stored only once the turn has passed its gates. A retried turn or a reopened
    -- session replays the stored note and its minute.
    local turn_note = nil
    if op.from_user or handed_off then
        local note, note_err = turn_context.render(agent.agent_options, time.now())
        if note_err then
            return fail_turn(ctx, op, agent, response_id, consts.ERROR_CODES.AGENT_ERROR,
                "Failed to render turn context: " .. tostring(note_err))
        end
        if note then
            local stored, stored_err = ctx.reader:get_turn_note(op.message_id)
            if stored_err then return nil, stored_err end
            if not stored then turn_note = note end
        end
    end

    if idle_seconds and prompt_cache_expired(ctx, agent, idle_seconds) then
        local _, mark_err = ctx.writer:update_message_meta(op.message_id, { expires_thinking = true })
        if mark_err then
            logger:warn("earlier thinking stays: the expiry mark was not stored", {
                session_id = ctx.session_id, error = error_text(mark_err),
            })
        end
    end

    local builder, err
    if type(ctx.prepare_attention_prompt) == "function" then
        builder, err = ctx.prepare_attention_prompt(prompt_options)
    else
        builder, err = (message_handlers._prompt_builder or prompt_builder).from_session(ctx.reader, prompt_options)
    end
    if not builder then
        return nil, "Failed to build prompt: " .. tostring(err)
    end

    local session_context, ctx_err = ctx.reader:get_full_context()
    if ctx_err then
        return nil, "Failed to load session context: " .. tostring(ctx_err)
    end
    session_context = with_agent_run_context(ctx, session_context, agent_ref_from(ctx, agent))

    local activate_result, activate_err = ensure_agent_activated(ctx, lifecycle_agent, {
        message_id = op.message_id,
        request_id = op.request_id
    })
    if activate_err then
        return fail_turn(ctx, op, agent, response_id, consts.ERROR_CODES.AGENT_ERROR, activate_err)
    end
    -- Activation fires once, so its notes are stored when they fire: they outlive
    -- a step whose output is discarded.
    local activation_notes, activate_notes_err = lifecycle_notes(activate_result, lifecycle_runtime.PHASE.ACTIVATE, agent, op)
    if not activation_notes then
        return fail_turn(ctx, op, agent, response_id, consts.ERROR_CODES.AGENT_ERROR, activate_notes_err)
    end
    if #activation_notes > 0 then
        local stored, store_err = ctx.writer:add_notes(activation_notes)
        if not stored then return nil, store_err end
        append_notes(builder, activation_notes)
    end

    local before_result, before_err = apply_lifecycle(ctx, lifecycle_runtime.PHASE.BEFORE_STEP, agent, {
        reason = "agent_step",
        refs = {
            message_id = op.message_id,
            request_id = op.request_id
        },
        outcome = {
            state = OUTCOME.CONTINUES,
            reason = "agent_step"
        }
    })
    if before_err then
        return fail_turn(ctx, op, agent, response_id, consts.ERROR_CODES.AGENT_ERROR, before_err)
    end
    local step_notes, before_notes_err = lifecycle_notes(before_result, lifecycle_runtime.PHASE.BEFORE_STEP, agent, op)
    if not step_notes then
        return fail_turn(ctx, op, agent, response_id, consts.ERROR_CODES.AGENT_ERROR, before_notes_err)
    end

    if is_turn_blocked(ctx) then return { completed = true, next_ops = {} } end
    ctx.input_apply_batch = input_updates
    local expected_revision = tonumber(ctx.interaction and ctx.interaction.revision) or 0
    local _, input_apply_err = answer_admission.persist_pending_inputs(ctx, input_updates, expected_revision)
    local stop_gate = ctx.stop_commit_channel
    if stop_gate then
        stop_gate:receive()
        if ctx.stop_commit_channel == stop_gate then ctx.stop_commit_channel = nil end
    end
    ctx.input_apply_batch = nil
    if input_apply_err then
        if ctx.stop_requested then return { completed = true, next_ops = {} } end
        return nil, input_apply_err
    end
    if is_turn_blocked(ctx) then return { completed = true, next_ops = {} } end
    answer_admission.enter_turn(ctx, input_updates, op.from_user and op.message_id or nil)
    answer_admission.publish_applied_inputs(ctx, input_updates)
    if turn_note then
        -- Written before the model call, since continuation steps of this turn
        -- replay it even when this step's output is discarded.
        local metadata = { preserve_position = true, source_id = op.message_id,
            system_action = consts.SYSTEM_ACTIONS.TURN_CONTEXT }
        local _, write_err = ctx.writer:add_message(consts.MSG_TYPE.SYSTEM, turn_note, metadata)
        if write_err then return nil, write_err end
        builder:add_system(turn_note, metadata)
    end
    append_notes(builder, step_notes)
    local attention_snapshot = attention_availability.snapshot(ctx)
    local announced, announce_err = attention_availability.announce(ctx, lifecycle_agent,
        (op.from_user == true and not handed_off) or attention_snapshot.dirty == true)
    if not announced then return nil, announce_err end
    agent = attention_availability.bind(ctx, agent)
    ctx.current_agent = agent
    if attention_availability.has_tools(lifecycle_agent) then
        local note = attention_availability.note(attention_snapshot.groups)
        if note then builder:add_system(note) end
    end
    local response = ctx.upstream:response_beginning(response_id, op.message_id, { defer = true })

    local runtime_options = {
        context_id = ctx.session_id,
        context = session_context,
        stop_check = step_stop_check(ctx),
        cancel = ctx.coordinator and ctx.coordinator.cancel,
        drop_stale_thinking = true,
        -- Generation stays fixed when an inclusive checkpoint updates its anchor.
        thinking_is_current = function(message, fingerprint)
            local metadata = message.metadata or {}
            return metadata.prefix_fingerprint == fingerprint
                and metadata.generation_checkpoint_id ~= nil
                and metadata.generation_checkpoint_id == (ctx.reader:get_context(consts.CONTEXT_KEYS.CURRENT_CHECKPOINT_ID) or "")
        end,
    }

    local checkpoint_op = {
        agent_options = agent.agent_options,
        checkpoint_bindings = agent.bindings and agent.bindings.checkpoint,
    }
    local checkpoint_function_id, threshold, checkpoint_options, checkpoint_available =
        session_handlers.resolve_checkpoint_config(ctx, checkpoint_op)
    local checkpoint_next_ops = {}
    if checkpoint_available and checkpoint_options.enabled ~= false then
        runtime_options.checkpoint = {
            token_threshold = threshold,
            compact = function(info)
                local messages, read_err = ctx.reader:messages():from_checkpoint():all()
                if not messages then return nil, read_err end
                local tail = nil
                for _, message in ipairs(messages) do
                    local metadata = message.metadata or {}
                    if (message.type == consts.MSG_TYPE.FUNCTION or message.type == consts.MSG_TYPE.PRIVATE_FUNCTION
                        or message.type == consts.MSG_TYPE.DELEGATION) and metadata.status == consts.FUNC_STATUS.PENDING then
                        return nil, "Cannot checkpoint an unsettled tool round"
                    end
                    -- Steering never anchors the cut: the exclusive boundary would
                    -- leave it to the summary, out of the request that applies it.
                    -- Nor does waiting input: admission moves that row to the
                    -- end of the history.
                    if not input_metadata.is_placed_later(message) and not message_repo.is_pending_answer(message) then
                        tail = message
                    end
                end
                local anchor_id = tail and tail.message_id
                    or ctx.reader:get_context(consts.CONTEXT_KEYS.CURRENT_CHECKPOINT_ID) or op.message_id
                local checkpoint_result, checkpoint_err = session_handlers.create_checkpoint(ctx, {
                    checkpoint_function_id = checkpoint_function_id,
                    checkpoint_bindings = checkpoint_op.checkpoint_bindings,
                    checkpoint_options = checkpoint_options,
                    checkpoint_id = anchor_id,
                    message_id = anchor_id,
                    exclusive = true,
                    source_id = op.message_id,
                    trigger_tokens = info.estimated_prompt_tokens,
                    agent = { id = agent.id, model = agent.model },
                    agent_options = agent.agent_options,
                })
                if not checkpoint_result then
                    -- The threshold is a soft limit: a prompt that still fits is sent as
                    -- it is, and the next step tries the checkpoint again.
                    local reserved = tonumber(info.requested_output_tokens) or 0
                    local window = tonumber(info.context_window)
                    if window and window > 0 and (tonumber(info.estimated_prompt_tokens) or 0) + reserved > window then
                        return nil, checkpoint_err
                    end
                    logger:warn("checkpoint failed; sending the current prompt", {
                        session_id = ctx.session_id, error = error_text(checkpoint_err),
                    })
                    return builder
                end
                checkpoint_next_ops = checkpoint_result.next_ops or {}
                local replacement, build_err
                if type(ctx.prepare_attention_prompt) == "function" then
                    replacement, build_err = ctx.prepare_attention_prompt(prompt_options)
                else
                    replacement, build_err = (message_handlers._prompt_builder or prompt_builder).from_session(ctx.reader, prompt_options)
                end
                if not replacement then return nil, build_err end
                append_notes(replacement, step_notes)
                if attention_availability.has_tools(lifecycle_agent) then
                    local note = attention_availability.note(attention_availability.snapshot(ctx).groups)
                    if note then replacement:add_system(note) end
                end
                return replacement
            end,
        }
    end

    if state.route ~= nil then
        runtime_options.route = state.route
    end

    -- Stream chunks go straight to the client connections: the one that sent the
    -- input and those that show the session, its approval surfaces. The invalidation
    -- and the turn's end go through the session relay. The thinking marker
    -- that closes the step takes the relay too, so it arrives first.
    local relay_final = nil
    local function showing(): {[string]: number}
        return ctx.approval_surfaces and ctx.approval_surfaces.declared or {}
    end
    if ctx.stream_target then
        runtime_options.stream_target = ctx.stream_target
    elseif ctx.upstream.conn_pid or next(showing()) then
        runtime_options.stream_target = {
            reply_to = ctx.upstream.conn_pid,
            topic = ctx.upstream:get_message_topic(response_id),
            showing = showing,
        }
        relay_final = function(fields)
            return ctx.upstream:send_message_update(response_id, "thinking", fields)
        end
    end

    local visible_stream = false
    -- Use a fresh classification snapshot for the private-step decision and
    -- all thinking text. The writer stamps details at write time.
    local step_limits = message_handlers.thinking_limits(ctx)
    local thinking_classification = details_policy.thinking_stamp(step_limits.config, ctx.config.agent_id)
    local filtered_target, close_stream, stream_err = details_stream.open(runtime_options.stream_target, response_id, function()
        local sent = ctx.upstream:flush_response(response_id)
        visible_stream = sent == true
        return visible_stream
    end, {
        session_id = ctx.session_id,
        revision = step_limits.revision,
        initial_limits = step_limits,
        limits = function() return message_handlers.thinking_limits(ctx) end,
        relay = relay_final,
    })
    if stream_err then return nil, stream_err end
    runtime_options.stream_target = filtered_target
    agent = attention_availability.bind(ctx, agent)
    ctx.current_agent = agent
    local stepped, result, exec_err, exec_details = pcall(agent.step, agent, builder, runtime_options)
    local thinking_outcome = (not stepped or exec_err or type(result) ~= "table") and "error"
        or (result.stopped and "stopped" or "completed")
    local thinking_capture = close_stream(thinking_outcome, type(result) == "table" and result.metadata or nil)
    if not stepped then error(result) end
    if expiring_prompt_cache(agent) then
        remember_cache_activity(ctx, type(result) == "table" and result.tokens or nil)
    end
    local memory_recall_error = type(result) == "table" and result.memory_recall_error or nil
    if exec_err or type(result) ~= "table" then
        local error_code = consts.ERROR_CODES.AGENT_ERROR
        local error_details = nil
        if type(exec_details) == "table" and exec_details.error_type
            and exec_details.error_type == consts.ERROR_CODES.CONTEXT_WINDOW then
            error_code = exec_details.error_type
            error_details = exec_details
        end
        local described = provider_failure(exec_details)
        return fail_turn(ctx, op, agent, response_id, error_code,
            exec_err or "Agent step returned no result", {
                after_step = true,
                error_details = error_details,
                error_data = described and { provider_failure = described } or nil,
                tokens = type(result) == "table" and result.tokens or nil,
                memory_recall_error = memory_recall_error
            })
    end
    local sent_notes, notes_err = context_notes(result, op)
    if not sent_notes then
        return fail_turn(ctx, op, agent, response_id, consts.ERROR_CODES.AGENT_ERROR, notes_err, {
            after_step = true, tokens = result.tokens, memory_recall_error = memory_recall_error })
    end
    for _, note in ipairs(sent_notes) do table.insert(step_notes, note) end

    if result.stopped then
        local _, after_err = apply_lifecycle(ctx, lifecycle_runtime.PHASE.AFTER_STEP, agent, {
            reason = REASON.STOP_REQUESTED,
            refs = {
                message_id = op.message_id,
                response_id = response_id,
                request_id = op.request_id
            },
            outcome = {
                state = OUTCOME.COMPLETED,
                reason = REASON.STOP_REQUESTED,
                memory_recall_error = memory_recall_error
            }
        })
        if after_err then
            return fail_turn(ctx, op, agent, response_id, consts.ERROR_CODES.AGENT_ERROR, after_err)
        end
        if has_text(result.result) then
            local stored_id, _, store_err, stored_date = ctx.writer:add_response(result.result, {
                source_id = op.message_id,
                agent_id = ctx.config.agent_id,
                model = ctx.config.model,
                stopped = true,
                thinking_kind = thinking_capture.thinking_kind,
                reasoning = thinking_capture.reasoning,
                response_id = response_id,
                generation_checkpoint_id = ctx.reader:get_context(consts.CONTEXT_KEYS.CURRENT_CHECKPOINT_ID) or "",
                memory_recall_error = memory_recall_error
            }, {}, step_notes)
            if store_err then return nil, store_err end
            local persist_err = apply_after_persist(ctx, op, agent, response_id, stored_id, result)
            if persist_err then return nil, persist_err end
            ctx.upstream:send_message_update(response_id, consts.UPSTREAM_TYPES.CONTENT, {
                content = result.result,
                using_tools = false,
                date = stored_date
            })
        else
            ctx.upstream:invalidate_message(response_id)
        end
        return { message_id = op.message_id, response_id = response_id, completed = true, next_ops = {} }
    end

    if result.route_pin ~= nil then
        state.route = result.route_pin
    end

    local after_result, after_err = apply_lifecycle(ctx, lifecycle_runtime.PHASE.AFTER_STEP, agent, {
        reason = "agent_step",
        refs = {
            message_id = op.message_id,
            response_id = response_id,
            request_id = op.request_id
        },
        outcome = outcome_from_agent_result(result)
    })
    if after_err then
        return fail_turn(ctx, op, agent, response_id, consts.ERROR_CODES.AGENT_ERROR, after_err,
            { tokens = result.tokens })
    end

    if result.truncated and result.truncation_reason == "empty_output" then
        local _, token_err = persist_token_usage(ctx, result.tokens)
        if token_err then return nil, token_err end
        local reason = "Model reached its output limit without usable text or a tool call"
        ctx.upstream:message_error(response_id, consts.ERROR_CODES.AGENT_ERROR, reason)
        return nil, reason
    end

    -- Older agent modules omit the reason; retain their truncation-retry contract.
    if result.truncated then
        local _, token_err = persist_token_usage(ctx, result.tokens)
        if token_err then return nil, token_err end
        -- A truncated response is not terminal. Keep presentation refs for the
        -- eventual tool-free answer rather than attaching them to partial text.
        local truncation_notice = { type = consts.MSG_TYPE.DEVELOPER, content = (output :: any).TRUNCATION_MSG, metadata = {} }
        if has_text(result.result) then
            local stored_id, _, store_err, stored_date = ctx.writer:add_response(result.result, {
                source_id = op.message_id,
                agent_id = ctx.config.agent_id,
                model = ctx.config.model,
                tokens = result.tokens,
                truncated = true,
                thinking = thinking_capture.thinking,
                thinking_kind = thinking_capture.thinking_kind,
                reasoning = thinking_capture.reasoning,
                response_id = response_id,
                generation_checkpoint_id = ctx.reader:get_context(consts.CONTEXT_KEYS.CURRENT_CHECKPOINT_ID) or "",
                memory_recall_error = memory_recall_error
            }, {}, step_notes, { truncation_notice })
            if store_err then
                return nil, store_err
            end
            local persist_err = apply_after_persist(ctx, op, agent, response_id, stored_id, result)
            if persist_err then return nil, persist_err end

            ctx.upstream:send_message_update(response_id, consts.UPSTREAM_TYPES.CONTENT, {
                content = result.result,
                using_tools = false,
                date = stored_date
            })
        else
            ctx.writer:add_message(truncation_notice.type, truncation_notice.content, truncation_notice.metadata)
        end

        if is_turn_blocked(ctx) then
            return { message_id = op.message_id, response_id = response_id, completed = true, next_ops = {} }
        end

        return {
            message_id = op.message_id,
            response_id = response_id,
            completed = false,
            next_ops = {
                {
                    type = consts.OP_TYPE.AGENT_STEP,
                    message_id = op.message_id,
                    request_id = op.request_id,
                    from_user = false,
                    ui_action_runtime = op.ui_action_runtime,
                }
            }
        }
    end

    local behavior_controls = {}
    for _, phase_result in ipairs({ before_result or {}, after_result or {} }) do
        for _, control in ipairs(phase_result.controls or {}) do behavior_controls[#behavior_controls + 1] = control end
    end
    local behavior_round = #behavior_controls > 0
    for _, wrapper in ipairs(agent.tool_wrappers or {}) do
        if wrapper.source == "behavior" then
            for _, phase in ipairs(wrapper.phases or {}) do
                if phase == "after_execute" then behavior_round = true end
            end
        end
    end

    local unified_tool_calls = {}
    if result.tool_calls and #result.tool_calls > 0 then
        for _, tool_call in ipairs(result.tool_calls) do
            table.insert(unified_tool_calls, tool_call)
        end
    end
    if result.delegate_calls and #result.delegate_calls > 0 then
        for _, delegate_call in ipairs(result.delegate_calls) do
            if ctx.config.delegation_func_id then
                delegate_call.registry_id = ctx.config.delegation_func_id
                table.insert(unified_tool_calls, delegate_call)
            end
        end
    end

    local prepared_caller = nil
    local validated_tools = nil
    local validate_err = nil
    if #unified_tool_calls > 0 then
        prepared_caller = tool_caller.new()
        local agent_ref = agent_ref_from(ctx, agent)
        local host: ToolWrapperHostRef = {
            kind = "session",
            session_id = ctx.session_id
        }
        local wrapper_context: ToolWrapperExecutionContext = {
            host = host,
            agent = agent_ref,
            run_context = {
                contract = RUN_CONTEXT_CONTRACT,
                binding = (ctx.config and ctx.config.run_context_binding) or DEFAULT_RUN_CONTEXT_BINDING,
                host = host,
                agent = agent_ref
            }
        }
        prepared_caller:set_tool_wrappers(agent.tool_wrappers or {})
        prepared_caller:set_wrapper_context(wrapper_context)
        validated_tools, validate_err = prepared_caller:validate(unified_tool_calls)
        if validate_err then
            return fail_turn(ctx, op, agent, response_id, consts.ERROR_CODES.AGENT_ERROR, validate_err,
                { tokens = result.tokens })
        end
        unified_tool_calls = prepared_caller.last_tool_calls or unified_tool_calls
    end

    local seen_call_ids = {}
    for _, call in ipairs(unified_tool_calls) do
        if type(call.id) ~= "string" or not string.find(call.id, "%S") then
            return fail_turn(ctx, op, agent, response_id, consts.ERROR_CODES.AGENT_ERROR,
                "Tool call ID must be a non-empty string", { tokens = result.tokens })
        end
        if seen_call_ids[call.id] then
            return fail_turn(ctx, op, agent, response_id, consts.ERROR_CODES.AGENT_ERROR,
                "Duplicate tool call ID: " .. tostring(call.id), { tokens = result.tokens })
        end
        seen_call_ids[call.id] = true
    end
    for call_id in pairs(validated_tools or {}) do
        if not seen_call_ids[call_id] then
            return fail_turn(ctx, op, agent, response_id, consts.ERROR_CODES.AGENT_ERROR,
                "Validated tool call ID is missing from wrapper output: " .. tostring(call_id),
                { tokens = result.tokens })
        end
    end

    local _, token_err = persist_token_usage(ctx, result.tokens)
    if token_err then return nil, token_err end

    local assistant_message_id: any = nil

    local terminal_presentation, pending_inline_artifacts = terminal_inline_artifact_presentation(
        ctx :: SessionContext, #unified_tool_calls)

    local output_text = has_text(result.result) and result.result or ""
    if output_text ~= "" or (#unified_tool_calls > 0)
        or behavior_round or terminal_presentation then
        local current_checkpoint_id = ctx.reader:get_context(consts.CONTEXT_KEYS.CURRENT_CHECKPOINT_ID)

        local metadata = {
            source_id = op.message_id,
            agent_id = ctx.config.agent_id,
            model = ctx.config.model,
            tokens = result.tokens,
            checkpoint_id = current_checkpoint_id
        }

        if memory_recall_error then
            metadata.memory_recall_error = memory_recall_error
        end

        if result.metadata then
            for k, v in pairs(result.metadata) do
                if k ~= "presentation" then metadata[k] = v end
            end
        end
        -- Session owns display capture, timing and identity. The writer replaces
        -- provider permission metadata at write time. Replay blocks stay untouched.
        for key, value in pairs(thinking_capture) do metadata[key] = value end
        metadata.thinking = thinking_capture.thinking
        -- Thinking blocks in result.metadata are bound to this prefix; later
        -- steps keep them only while the prefix is unchanged.
        metadata.prefix_fingerprint = result.prefix_fingerprint
        metadata.generation_checkpoint_id = current_checkpoint_id or ""
        -- This is server-owned presentation data, never model output.  It is
        -- intentionally stored with the terminal assistant message so reloads
        -- and live delivery use the same contract.
        if terminal_presentation then metadata.presentation = terminal_presentation end
        if behavior_round then
            metadata.behavior_controls = behavior_controls
            metadata.behavior_control_state = "pending"
        end

        -- fail_turn must not be used from add_response on: the stored tool intents are
        -- settled only by the fatal path.
        local intents = {}
        local call_message_types = {}
        for _, call in ipairs(unified_tool_calls) do
            local call_type = consts.MSG_TYPE.FUNCTION
            if ctx.config.delegation_func_id
                and call.registry_id == ctx.config.delegation_func_id then
                call_type = consts.MSG_TYPE.DELEGATION
            elseif type(call.registry_id) == "string" then
                local validated = validated_tools and validated_tools[call.id]
                local schema = tools.get_tool_schema(call.registry_id :: string)
                if tool_meta.private(call_type, call.registry_id, call.meta,
                    validated and validated.meta, schema and schema.meta) then
                    call_type = consts.MSG_TYPE.PRIVATE_FUNCTION
                end
            end
            table.insert(intents, {
                id = call.id, name = call.name, arguments = call.arguments,
                registry_id = call.registry_id, provider_metadata = call.provider_metadata,
                type = call_type
            })
            call_message_types[call.id] = call_type
        end
        -- Keep the complete step for model replay and checkpoints. Only its
        -- client projection is hidden, using the same classification as calls.
        metadata.private_step = nil
        local visible_thinking = consts.session_show_thinking() ~= "none"
            and thinking_classification.thinking ~= "none"
            and (thinking_capture.thinking_kind ~= "none" or thinking_capture.reasoning.duration_ms ~= json.null)
        if output_text == "" and not visible_stream and not (response and response.visible)
            and not visible_thinking and not terminal_presentation and #intents > 0 then
            local private_step = true
            for _, intent in ipairs(intents) do
                if intent.type ~= consts.MSG_TYPE.PRIVATE_FUNCTION then private_step = false; break end
            end
            if private_step then metadata.private_step = true end
        end
        -- A protected response stores its approval batch record with the
        -- rows; an unprotected one passes no options.
        local stored_id, call_message_ids, store_err, stored_date, approval_batch = ctx.writer:add_response(
            output_text, metadata, intents, step_notes, nil, approval_gate.response_options(ctx))
        if store_err then
            ctx.upstream:message_error(response_id, consts.ERROR_CODES.STORAGE_ERROR, store_err)
            return nil, store_err
        end
        assistant_message_id = stored_id
        if metadata.private_step then ctx.upstream:discard_response(response_id) end
        result.approval = approval_gate.op_binding(ctx, approval_batch)
        commit_inline_artifacts(ctx :: SessionContext, pending_inline_artifacts)
        result.call_message_ids = call_message_ids
        if behavior_round then ctx.reader:reset() end
        result.call_message_types = call_message_types

        local persist_err = apply_after_persist(ctx, op, agent, response_id, stored_id, result)
        if persist_err then return nil, persist_err end

        if is_turn_blocked(ctx) then
            for index, call in ipairs(unified_tool_calls) do
                local intent = intents[index]
                if not intent then return nil, "Tool intent missing before cancellation" end
                local _, cancel_err = settle_cancelled_call(ctx, call,
                    (call_message_ids :: table)[call.id], intent.type,
                    validated_tools and validated_tools[call.id], nil, nil, response_id)
                if cancel_err then return nil, cancel_err end
            end
        end

        -- Sent after Stop too: a model call that finished before Stop cancelled
        -- it has stored its reply, so clients must see it. It carries the stored
        -- row's date.
        if output_text ~= "" or terminal_presentation then
            ctx.upstream:send_message_update(response_id, consts.UPSTREAM_TYPES.CONTENT, {
                content = output_text,
                using_tools = (#unified_tool_calls > 0),
                presentation = terminal_presentation,
                date = stored_date
            })
        end
    else
        ctx.upstream:invalidate_message(response_id)
    end

    if is_turn_blocked(ctx) then
        if behavior_round and assistant_message_id then
            local marked, mark_err = ctx.writer:update_message_meta(assistant_message_id, { behavior_control_state = "cancelled" })
            if not marked then return nil, mark_err end
        end
        return { message_id = op.message_id, response_id = response_id, completed = true, next_ops = {} }
    end

    if #unified_tool_calls == 0 and behavior_round then
        local applied, control_err = control_handlers.apply_behavior_controls(ctx, behavior_controls)
        if not applied then return nil, control_err end
        local marked, mark_err = ctx.writer:update_message_meta(assistant_message_id, { behavior_control_state = "applied" })
        if not marked then return nil, mark_err end
        local cleared, clear_err = ctx.writer:update_meta({ meta = { behavior_controls_pending = false } })
        if not cleared then return nil, clear_err end
        ctx.reader:reset()
    end

    -- Separate user-facing operations from background operations
    local user_facing_ops = {}
    local background_ops = checkpoint_next_ops

    if #unified_tool_calls > 0 and not is_turn_blocked(ctx) then
        table.insert(user_facing_ops, {
            type = consts.OP_TYPE.PROCESS_TOOLS,
            tool_calls = unified_tool_calls,
            call_message_ids = result.call_message_ids,
            call_message_types = result.call_message_types,
            tool_wrappers = agent.tool_wrappers or {},
            caller = prepared_caller,
            validated_tools = validated_tools,
            validation_error = validate_err,
            behavior_controls = behavior_controls,
            behavior_round = behavior_round,
            checkpoint_anchor_id = assistant_message_id,
            checkpoint_bindings = agent.bindings and agent.bindings.checkpoint,
            tokens = result.tokens,
            agent = {
                id = agent.id,
                name = agent.name,
                model = agent.model,
                agent_options = agent.agent_options,
            },
            message_id = op.message_id,
            response_id = response_id,
            request_id = op.request_id,
            has_text_response = output_text ~= "",
            ui_action_runtime = op.ui_action_runtime,
            approval = result.approval,
        })
    end

    if result.tokens or (#unified_tool_calls == 0 and
        ctx.reader:get_context(consts.CONTEXT_KEYS.CHECKPOINT_REQUESTED) == true) then
        local checkpoint_agent = agent
        if ctx.reader:get_context(consts.CONTEXT_KEYS.CHECKPOINT_REQUESTED) == true then
            -- Declarative controls have committed by this boundary. Compaction
            -- must use that target, just as it would after recovery, rather than
            -- the agent/provider that produced the now-settled response.
            checkpoint_agent = current_agent(ctx)
            if not checkpoint_agent then return nil, "Failed to load checkpoint agent" end
        end
        local checkpoint_anchor_id = op.message_id
        if not op.from_user and assistant_message_id then
            checkpoint_anchor_id = assistant_message_id
        end

        table.insert(background_ops, {
            type = consts.OP_TYPE.CHECK_BACKGROUND_TRIGGERS,
            background = true,
            tokens = result.tokens,
            agent_options = checkpoint_agent.agent_options or {},
            checkpoint_bindings = checkpoint_agent.bindings and checkpoint_agent.bindings.checkpoint,
            agent = {
                id = checkpoint_agent.id,
                model = checkpoint_agent.model
            },
            run_context_binding = (ctx.config and ctx.config.run_context_binding) or DEFAULT_RUN_CONTEXT_BINDING,
            message_id = op.message_id,
            checkpoint_anchor_id = checkpoint_anchor_id
        })
    end

    -- Background operations first (see above), then the user-facing tool round.
    local all_ops = {}
    for _, op_item in ipairs(background_ops) do
        table.insert(all_ops, op_item)
    end
    for _, op_item in ipairs(user_facing_ops) do
        table.insert(all_ops, op_item)
    end

    return {
        message_id = op.message_id,
        response_id = response_id,
        completed = (#user_facing_ops == 0),
        next_ops = all_ops
    }
end

message_handlers._resolve_tool_runtime_context = function(context: AttentionToolContext, operation: any, tool_call: any, call_id: string?): (table?, string?)
    if not attention_availability.allowed(context, tool_call.registry_id, tool_call.meta) then
        return nil, "Attention tool unavailable for this turn"
    end
    local active = current_agent(context)
    local expected_agent = type(operation.agent) == "table" and operation.agent.id
        or context.config and context.config.agent_id
    local tool_id = tostring(tool_call.registry_id)
    if not attention_availability.TOOLS[tool_id] and tool_id ~= "wippy.agent.tools:attention_inspect" then return {}, nil end
    if not active or active.id ~= expected_agent then
        return nil, "Attention authority requires the current effective agent"
    end
    local allowed = false
    for _, tool in pairs(active.tools or {}) do
        if tostring(tool.registry_id) == tool_id then allowed = true; break end
    end
    if not allowed then
        return nil, "Attention tool is not enabled for the current effective agent"
    end
    -- The legacy generic inspect tool must not fall through to UI action authority below.
    if tool_id == "wippy.agent.tools:attention_inspect" then
        return nil, "Attention inspect is retired; use the explicit Attention read tools"
    end
    if tool_id == "wippy.agent.tools:attention_find_semantic"
        or tool_id == "wippy.agent.tools:attention_find_css"
        or tool_id == "wippy.agent.tools:attention_get_node"
        or tool_id == "wippy.agent.tools:attention_get_tree"
        or tool_id == "wippy.agent.tools:attention_get_geometry"
        or tool_id == "wippy.agent.tools:attention_get_cursor"
        or tool_id == "wippy.agent.tools:attention_get_focus"
        or tool_id == "wippy.agent.tools:attention_get_selection"
        or tool_id == "wippy.agent.tools:attention_hit_test" then
        local runtime = operation.ui_action_runtime
        if not runtime or runtime.inspection_authorized ~= true then
            return nil, "Attention inspection unavailable: this turn has no authenticated Host binding"
        end
        return { attention_inspection_runtime = {
            broker_pid = runtime.broker_pid, delivery_handle = runtime.delivery_handle,
            session_id = runtime.session_id, host_instance_id = runtime.host_instance_id,
        } }, nil
    end
    if tostring(tool_call.registry_id) == "wippy.agent.tools:attention_context_set" then
        if not operation.ui_action_runtime or operation.ui_action_runtime.inspection_authorized ~= true then
            return nil, "Attention context control unavailable: this turn has no authenticated Host binding"
        end
        if type(context.set_attention_context) ~= "function" then
            return nil, "Attention context control unavailable for this Session"
        end
        local op_agent = type(operation.agent) == "table" and operation.agent or nil
        local agent_id = string_or_nil(op_agent and op_agent.id)
            or string_or_nil(context.config and context.config.agent_id)
        if not agent_id then
            return nil, "Attention context control requires an active agent identity"
        end
        if type(context.issue_attention_control) ~= "function" then
            return nil, "Attention context control authority is unavailable for this Session"
        end
        local capability, capability_err = context.issue_attention_control(agent_id, call_id)
        if not capability then
            return nil, "Attention context control authority failed: " .. tostring(capability_err)
        end
        return {
            attention_context_runtime = {
                session_id = context.session_id,
                controller_pid = context.controller_pid,
                agent_id = agent_id,
                capability = capability,
            },
        }, nil
    end
    if not operation.ui_action_runtime or operation.ui_action_runtime.agent_actions_authorized ~= true then
        return nil, "UI action unavailable: agent actions were not enabled for this turn"
    end
    return {
        ui_action_runtime = {
            broker_pid = operation.ui_action_runtime.broker_pid,
            delivery_handle = operation.ui_action_runtime.delivery_handle,
            session_id = operation.ui_action_runtime.session_id,
            host_instance_id = operation.ui_action_runtime.host_instance_id,
        }
    }, nil
end

local function settle_behavior_round(ctx, op, cancelled)
    if not op.behavior_round then return true end
    local marked, mark_err = ctx.writer:update_message_meta(op.checkpoint_anchor_id, {
        behavior_control_state = cancelled and "cancelled" or "applied",
    })
    if not marked then return nil, mark_err end
    local cleared, clear_err = ctx.writer:update_meta({ meta = { behavior_controls_pending = false } })
    if not cleared then return nil, clear_err end
    return ctx.reader:reset()
end

-- The operations that follow a settled tool round: a requested checkpoint
-- (unless skip_checkpoint) and, unless the turn ends, the next model step.
-- A stopped turn queues neither.
local function queue_round_end(ctx, op, next_ops, end_turn, skip_checkpoint)
    if #op.tool_calls == 0 or is_turn_stopped(ctx) then return true end
    -- Requested compaction waits for the complete tool/result round. The
    -- existing token-threshold background scheduling remains unchanged.
    if not skip_checkpoint and ctx.reader:get_context(consts.CONTEXT_KEYS.CHECKPOINT_REQUESTED) == true then
        local checkpoint_agent = current_agent(ctx)
        if not checkpoint_agent then return nil, "Failed to load checkpoint agent" end
        table.insert(next_ops, {
            type = consts.OP_TYPE.CHECK_BACKGROUND_TRIGGERS,
            requested_only = true,
            message_id = op.checkpoint_anchor_id or op.message_id,
            checkpoint_anchor_id = op.checkpoint_anchor_id,
            checkpoint_bindings = checkpoint_agent and checkpoint_agent.bindings
                and checkpoint_agent.bindings.checkpoint,
            agent_options = checkpoint_agent and checkpoint_agent.agent_options,
            agent = checkpoint_agent and { id = checkpoint_agent.id, model = checkpoint_agent.model },
            tokens = op.tokens,
        })
    end
    -- A turn that ended by creating a form, or that the approval gate ended,
    -- queues no continuation step; a handoff does, so the new agent continues
    -- the turn.
    if not end_turn then
        table.insert(next_ops, {
            type = consts.OP_TYPE.AGENT_CONTINUE,
            message_id = op.message_id,
            request_id = op.request_id,
            ui_action_runtime = op.ui_action_runtime,
        })
    end
    return true
end

-- The approval gate hook. Replaceable, so tests can drive process_tools with
-- a fake gate.
message_handlers._approval_gate = function(ctx, op, env)
    return approval_gate.run(ctx, op, env)
end

local function loaded_traits(ctx: any, control: any): table?
    local config = control.config
    if type(config) ~= "table" or config.traits == nil or config.agent ~= nil then
        return nil
    end
    if not ctx.agent_ctx or type(ctx.agent_ctx.trait_keys) ~= "function" then
        return nil
    end
    local agent = current_agent(ctx)
    if type(agent) ~= "table" or type(agent.trait_keys) ~= "table" then
        return nil
    end
    local compiled = {}
    for _, key in ipairs(agent.trait_keys) do
        compiled[key] = true
    end
    local added = {}
    for _, key in ipairs(ctx.agent_ctx:trait_keys(config.traits)) do
        if not compiled[key] then
            compiled[key] = true
            table.insert(added, key)
        end
    end
    if #added == 0 then
        return nil
    end
    return { agent = agent.id, keys = added }
end

function message_handlers.process_tools(ctx, op)
    if not op.tool_calls or #op.tool_calls == 0 then
        return { completed = true }
    end
    -- The call row writes from the approval gate on (results, failures).
    -- Rows this round settled itself it may still correct (a rejected
    -- effect, a later failure). In an approval batch every other row is
    -- written only while it is pending, so a row the gate settled keeps its
    -- one result. Before the gate nothing else writes the rows: cancel_only
    -- and the guards below write as before.
    local write_call_row = call_row_writer(ctx, op)
    local owned = {}
    local durations = {}
    local function write_row(message_id, metadata)
        if metadata.status ~= nil then
            local row = message_repo.get(message_id)
            if row then
                local stored = row.metadata or {}
                local arguments = type(row.data) == "string" and require("details_masks").decode(row.data) or row.data
                local config = ctx.config
                local repo = ctx.writer._session_repo
                if repo and type(repo.get) == "function" then
                    local session, read_err = repo.get(ctx.session_id, ctx.user_id)
                    if not session then return nil, read_err or "Failed to read result visibility" end
                    config = session.config
                end
                local current = details_policy.current(config, stored.agent_id, stored.registry_id, arguments)
                metadata.details = details_policy.read(stored.details, current)
                metadata.details.v, metadata.details.policy_revision = 1, 1
            end
            for call_id, row_id in pairs(op.call_message_ids or {}) do
                if row_id == message_id then metadata.duration_ms = durations[call_id]; break end
            end
        end
        local written, err = write_call_row(message_id, metadata, owned[message_id] == true)
        if written and metadata.status ~= nil then owned[message_id] = true end
        return written, err
    end

    if op.cancel_only or is_turn_blocked(ctx) then
        for _, call in ipairs(op.tool_calls) do
            local _, err = settle_cancelled_call(ctx, call, op.call_message_ids[call.id],
                op.call_message_types and op.call_message_types[call.id],
                op.validated_tools and op.validated_tools[call.id], nil, nil, op.response_id)
            if err then return nil, err end
        end
        local settled, settle_err = settle_behavior_round(ctx, op, true)
        if not settled then return nil, settle_err end
        return { completed = true, next_ops = {} }
    end

    local caller = op.caller
    if not caller then
        for _, call in ipairs(op.tool_calls) do
            local _, err = ctx.writer:update_message_meta(op.call_message_ids[call.id], {
                status = consts.FUNC_STATUS.ERROR, result = "Prepared tool caller missing"
            })
            if err then return nil, err end
        end
        return { completed = true }
    end
    caller:set_strategy(tool_caller.STRATEGY.PARALLEL)
    -- A caller without the resolver gives Attention tools no runtime, so they fail closed.
    if type(caller.set_runtime_context_resolver) == "function" then
        caller:set_runtime_context_resolver(function(call_id, tool_call)
            return message_handlers._resolve_tool_runtime_context(ctx, op, tool_call, call_id)
        end)
    end

    local op_agent = op.agent
    if type(op_agent) ~= "table" then
        op_agent = nil
    end
    local fallback_agent = {
        id = string_or_nil(ctx.config and ctx.config.agent_id),
        model = string_or_nil(ctx.config and ctx.config.model)
    } :: ToolWrapperAgentRef
    local active_agent = (op_agent or fallback_agent) :: ToolWrapperAgentRef

    local validated_tools, validate_err = op.validated_tools, op.validation_error
    if validate_err and (not validated_tools or next(validated_tools) == nil) then
        for _, call in ipairs(op.tool_calls) do
            local failure = "Tool validation failed: " .. validate_err
            local _, update_err = ctx.writer:update_message_meta(op.call_message_ids[call.id], {
                status = consts.FUNC_STATUS.ERROR,
                outcome = "invalid_arguments",
                result = failure,
                model_error_text = invalid_arguments_model_error(failure, nil, call),
            })
            if update_err then return nil, update_err end
        end
        return { completed = true, next_ops = {} }
    end

    local raw_calls_by_id = {}
    for _, call in ipairs(op.tool_calls or {}) do
        if type(call) == "table" and call.id ~= nil then
            raw_calls_by_id[call.id] = call
        end
    end

    -- The message IDs and the session context are set before the approval
    -- gate, which freezes both.
    -- Some providers leave raw argument text for the caller to decode at
    -- launch. Reject it here so the gate, live events and settlement all see
    -- the same non-dispatched failure. Keep the caller's normal error/replay
    -- path, including the continuation that lets the model repair the call.
    for call_id, tool_call in pairs(validated_tools or {}) do
        if not op.call_message_ids[call_id] then
            return nil, "Tool call intent was not stored with the assistant response: " .. call_id
        end
        tool_call.message_id = op.call_message_ids[call_id]
        local raw_call = raw_calls_by_id[call_id]
        if raw_call then
            if tool_call.raw_arguments == nil and type(raw_call.raw_arguments) == "string" then
                tool_call.raw_arguments = raw_call.raw_arguments
            end
            if tool_call.arguments_error == nil and raw_call.arguments_error ~= nil then
                tool_call.arguments_error = raw_call.arguments_error
            end
        end
        local row_type = op.call_message_types and op.call_message_types[call_id]
        if ctx.config.delegation_func_id and ctx.config.delegation_func_id == tool_call.registry_id then
            row_type = consts.MSG_TYPE.DELEGATION
        end
        if tool_meta.private(row_type, tool_call.registry_id, tool_call.meta) then
            -- Preserve loaded privacy even when a stale intent row was stored
            -- as function and the current registry no longer carries the mark.
            local _, privacy_err = write_row(tool_call.message_id, { private = true })
            if privacy_err then return nil, privacy_err end
            op.call_message_types = op.call_message_types or {}
            op.call_message_types[call_id] = consts.MSG_TYPE.PRIVATE_FUNCTION
        end
        if tool_call.valid and type(tool_call.args) == "string" then
            local _, decode_err = json.decode(tool_call.args)
            if decode_err then
                tool_call.valid = false
                tool_call.raw_arguments = tool_call.raw_arguments or tool_call.args
                tool_call.error = "Failed to parse arguments: " .. tostring(decode_err)
            end
        end
    end

    local function read_session_context()
        local context, read_err = ctx.reader:get_full_context()
        if read_err then return nil, read_err end
        return with_agent_run_context(ctx :: SessionContext, context or {}, active_agent), nil
    end
    local session_context = read_session_context() or with_agent_run_context(ctx, {}, active_agent)

    local function fail_remaining(start_index, reason)
        local failure = tostring(reason)
        -- The approval batch of the round closes first, as `exit`: one the
        -- gate left open (a check that failed after its requests were
        -- stored) with its row projections and the activity, so no terminal
        -- row keeps a pending card; a released one with its controls
        -- cancelled, so they are not replayed after a restart.
        local binding = op.approval
        if type(binding) == "table" and type(binding.batch_id) == "string" then
            local _, close_err = approval_recovery.close_failed_batch(ctx.session_id, binding.batch_id, ctx.upstream)
            if close_err then failure = failure .. "; approval batch closure failed: " .. tostring(close_err) end
        end
        for index = start_index, #op.tool_calls do
            local call = op.tool_calls[index]
            local _, mark_err = write_row(op.call_message_ids[call.id], {
                status = consts.FUNC_STATUS.ERROR,
                result = failure
            })
            if mark_err then failure = failure .. "; settlement failed: " .. tostring(mark_err) end
        end
        return nil, failure
    end

    -- The approval gate. nil for an unprotected session. It fails closed:
    -- when the check fails, no call runs.
    local gated, gate_err = message_handlers._approval_gate(ctx, op, {
        validated_tools = validated_tools,
        session_context = session_context,
        -- The release rereads the stored context (the reader caches it), and
        -- dispatch uses what it rechecked.
        read_session_context = function()
            local reset, reset_err = ctx.reader:reset()
            if not reset then return nil, reset_err end
            return read_session_context()
        end,
    })
    if gate_err then return fail_remaining(1, "Tool approval check failed: " .. tostring(gate_err)) end
    gated = gated or {}
    if gated.fenced then
        -- The gate settled every call of the batch; none runs. A turn the gate
        -- ended takes no further step, and pending steering waits for the
        -- next user turn (ended_by_approval in finish_turn).
        if gated.end_turn then ctx.approval_turn_end = approval_gate.turn_id(ctx, op) end
        -- A deleted session has no rows left to mark.
        if not gated.deleted then
            local cancelled, cancel_err = settle_behavior_round(ctx, op, true)
            if not cancelled then return nil, cancel_err end
        end
        local next_ops = {}
        local queued, queue_err = queue_round_end(ctx, op, next_ops, gated.end_turn == true,
            gated.skip_checkpoint == true)
        if not queued then return nil, queue_err end
        return { completed = (#next_ops == 0), next_ops = next_ops }
    end
    local settled_by_gate = gated.settled or {}
    -- In a protected session the caller gets the calls the gate released, and
    -- each call the gate settled as an entry that does not run (valid false,
    -- its not-run text as the error), so the result listener and the
    -- after-execute wrappers see every call. Unprotected rounds run as before.
    local run_tools = validated_tools
    if gated.released then
        run_tools = {}
        for call_id, tool_call in pairs(validated_tools or {}) do
            local not_run = gated.not_run[call_id]
            if not_run then
                local entry = {}
                for key, value in pairs(tool_call) do entry[key] = value end
                entry.valid, entry.error = false, not_run
                run_tools[call_id] = entry
            elseif gated.released[call_id] then
                run_tools[call_id] = tool_call
            end
        end
    end

    local available_tools, unavailable_calls = {}, {}
    for call_id, tool_call in pairs(run_tools or {}) do
        if not attention_availability.allowed(ctx, tool_call.registry_id, tool_call.meta) then
            local refused = {}
            for key, value in pairs(tool_call) do refused[key] = value end
            refused.valid, refused.error = false, "Tool unavailable for this turn"
            unavailable_calls[call_id] = true
            available_tools[call_id] = refused
        else available_tools[call_id] = tool_call end
    end
    run_tools = available_tools

    for call_id, tool_call in pairs(run_tools or {}) do
        if tool_call.valid and ctx.config.delegation_func_id == tool_call.registry_id then
            -- Delegation publishes its agent change during execution, without
            -- a function_call event. Announce its originating step first.
            ctx.upstream:flush_response(op.response_id)
        end
        if tool_call.valid and (not ctx.config.delegation_func_id
            or tool_call.registry_id ~= ctx.config.delegation_func_id)
            and not tool_meta.private(op.call_message_types and op.call_message_types[call_id],
                tool_call.registry_id, tool_call.meta) then
            ctx.upstream:send_message_update(call_id, consts.UPSTREAM_TYPES.FUNCTION_CALL, {
                response_id = op.response_id,
                message_id = op.call_message_ids[call_id],
                function_name = tool_call.name,
                approval = gated.approvals and gated.approvals[call_id] or nil,
            })
            end
    end

    -- After an approval release, dispatch uses the context the release
    -- rechecked. Only Stop, exit and deletion close the turn's cancellation
    -- channel, so released calls are not cancelled by steering or finish.
    if gated.session_context ~= nil then session_context = gated.session_context end

    -- The gate decided every call it released, so the caller does not check
    -- them again. What they start (a delegate, a workflow, a code run) can't
    -- ask anyone: the approval guard in the context refuses there a tool that
    -- asks for approval. It is set last, so no stored value replaces it.
    if gated.released then
        caller:set_approval_decided(true)
        local guarded = {}
        for key, value in pairs(session_context) do guarded[key] = value end
        guarded[approval_guard.CONTEXT_KEY] = { set_by = "wippy.session" }
        session_context = guarded
    end

    local restore_timing
    durations, restore_timing = details_timing.attach(caller)
    local restore_availability = attention_availability.attach(caller, ctx, validated_tools, unavailable_calls)
    local executed, results, execute_err = pcall(function()
        return caller:execute(session_context, run_tools, ctx.coordinator and ctx.coordinator.cancel)
    end)
    restore_availability()
    restore_timing()
    if not executed then
        execute_err = tostring(results)
        results = nil
    end
    local reported_results = type(results) == "table" and results or {}
    results = {}
    for call_id, result_data in pairs(reported_results) do
        if op.call_message_ids[call_id] and not settled_by_gate[call_id] and type(result_data) == "table"
            and type(result_data.tool_call) == "table" then
            result_data.tool_call.message_id = op.call_message_ids[call_id]
            results[call_id] = result_data
        end
    end

    local next_ops = {}
    -- Set by an effect that finishes the turn (a created form), or by the
    -- approval gate: the calls are settled as usual, but no continuation step
    -- is queued.
    local end_turn = gated.end_turn == true
    local function announce_function_error(call_id, message_id, function_name, detail)
        ctx.upstream:send_message_update(call_id, consts.UPSTREAM_TYPES.FUNCTION_ERROR, {
            response_id = op.response_id,
            message_id = message_id,
            call_id = call_id,
            function_name = function_name,
            error = detail
        })
    end

    local controls = {}
    for _, control in ipairs(op.behavior_controls or {}) do controls[#controls + 1] = control end
    if type(caller.get_wrapper_controls) == "function" then
        for _, control in ipairs(caller:get_wrapper_controls()) do controls[#controls + 1] = control end
    end
    if op.behavior_round then
        local stored, store_err = ctx.writer:update_message_meta(op.checkpoint_anchor_id, { behavior_controls = controls })
        if not stored then return fail_remaining(1, store_err) end
    end

    local calls_cancelled = false
    for index, call in ipairs(op.tool_calls) do
        local call_id = call.id
        -- Settled by the approval gate, with its own result and events.
        if settled_by_gate[call_id] then goto continue_call end
        local result_data = results[call_id]
        if not result_data then
            local failure = execute_err and tostring(execute_err) or "Call outcome unknown"
            result_data = { outcome = "unknown", error = failure, tool_call = (validated_tools or {})[call_id] or {
                name = call.name, registry_id = call.registry_id, args = call.arguments,
                meta = { private = call.type == consts.MSG_TYPE.PRIVATE_FUNCTION },
            } }
            result_data.tool_call.message_id = op.call_message_ids[call_id]
            results[call_id] = result_data
        end

        if unavailable_calls[call_id] then
            result_data.outcome, result_data.error = "unavailable", "Tool unavailable for this turn"
        end
        local message_id = result_data.tool_call.message_id
        local is_delegation = ctx.config.delegation_func_id
            and result_data.tool_call.registry_id == ctx.config.delegation_func_id
        local is_private = tool_meta.private(is_delegation and consts.MSG_TYPE.DELEGATION
            or (op.call_message_types and op.call_message_types[call_id]),
            result_data.tool_call.registry_id, result_data.tool_call.meta)

        if result_data.cancelled then
            calls_cancelled = true
            local _, cancel_err = settle_cancelled_call(ctx, call, message_id,
                op.call_message_types and op.call_message_types[call_id],
                validated_tools and validated_tools[call_id], "Session stopped while the call was running", write_row, op.response_id)
            if cancel_err then return fail_remaining(index, cancel_err) end
            goto continue_call
        end

        local policy_result = result_data.result
        if not result_data.error and not is_delegation and type(policy_result) == "table" then
            result_data.error = control_shape_error(policy_result._control)
        end
        if not result_data.error and not is_delegation and type(policy_result) == "table"
            and type(policy_result._control) == "table" then
            local control = policy_result._control
            local request = nil
            if type(control.config) == "table" then request = control.config.input_policy end
            if request ~= nil then
                local resolved, policy_err
                if type(ctx.request_input_policy) == "function" then
                    resolved, policy_err = ctx.request_input_policy(request, op.agent or current_agent(ctx))
                else
                    resolved, policy_err = input_policy.apply_request(ctx, request, op.agent or current_agent(ctx))
                end
                if not resolved then
                    result_data.error = policy_err or "Input policy change failed"
                else
                    control.config.input_policy = nil
                    if next(control.config) == nil then control.config = nil end
                    policy_result.interaction = resolved
                end
            end
        end

        if result_data.error then
            local failure = type(result_data.error) == "table" and result_data.error or error_text(result_data.error)
            local outcome = result_data.outcome or (result_data.tool_call.valid == false and "invalid_arguments" or nil)
            local model_error = error_text(result_data.error)
            if outcome == "invalid_arguments" then
                model_error = invalid_arguments_model_error(model_error, result_data.tool_call, call)
            end
            local _, update_err = write_row(message_id, {
                result = failure,
                model_error_text = model_error,
                outcome = outcome,
                status = consts.FUNC_STATUS.ERROR,
                function_name = result_data.tool_call.name,
                call_id = call_id,
                registry_id = result_data.tool_call.registry_id
            })
            if update_err then return fail_remaining(index, update_err) end

            if not is_delegation and not is_private then
                announce_function_error(call_id, message_id, result_data.tool_call.name, failure)
            end
        else
            local tool_result = result_data.result

            local control = type(tool_result) == "table" and tool_result._control or nil
            if is_delegation and type(control) == "table" then
                -- A delegation's result carries the artifacts its delegated agent created, so
                -- they reach this chat under this chat's rules; nothing else of a delegation's
                -- control applies here.
                local artifacts = control.artifacts
                control = type(artifacts) == "table" and #artifacts > 0 and { artifacts = artifacts } or nil
                if control then tool_result._control = nil end
            end
            if control then
                local _, control_err = write_row(message_id, {
                    control_operations = control,
                    loaded_traits = loaded_traits(ctx, control)
                })
                if control_err then return fail_remaining(index, control_err) end
                tool_result._control = nil
            end

            local settled = {
                result = tool_result == nil and json.null or tool_result,
                result_captured = true,
                status = consts.FUNC_STATUS.SUCCESS,
                function_name = result_data.tool_call.name,
                call_id = call_id,
                registry_id = result_data.tool_call.registry_id
            }
            -- A call that creates a form is settled only after the form
            -- commits, so a crash in between leaves the call pending for
            -- recovery instead of claiming a form that was never stored.
            -- Every other call is settled before its effects run.
            local settle_late = control and type(control.forms) == "table" and #control.forms > 0
            if not settle_late then
                local _, update_err = write_row(message_id, settled)
                if update_err then return fail_remaining(index, update_err) end
            end

            local rejected = nil
            -- Set once this call's form is committed. The form names the
            -- call as its origin, so from then on a failure leaves the call
            -- pending: recovery (form_recovery.settle_call) settles it as
            -- created. Marking it an error would make the agent ask again
            -- and leave two forms.
            local form_committed = false
            local function fail_from(reason)
                return fail_remaining(form_committed and index + 1 or index, reason)
            end
            if control then
                local effects = {}
                if control.artifacts and #control.artifacts > 0 then
                    table.insert(effects, { control_handlers.control_artifacts,
                        { artifacts = control.artifacts } })
                end
                if type(control.forms) == "table" and #control.forms > 0 then
                    -- Trusted bindings come from the session, not the tool.
                    local turn = ctx.turn_state
                    table.insert(effects, { control_handlers.control_forms, {
                        forms = control.forms,
                        turn_id = (type(turn) == "table" and turn.id) or op.message_id,
                        call_id = call_id,
                        tool_message_id = message_id,
                    } })
                end
                if control.context then
                    table.insert(effects, { control_handlers.control_context,
                        { context_operations = control.context } })
                end
                if control.memory then
                    table.insert(effects, { control_handlers.control_memory,
                        { memory_operations = control.memory } })
                end
                if control.config then
                    table.insert(effects, { control_handlers.control_config,
                        { config_changes = control.config } })
                end
                for _, effect in ipairs(effects) do
                    local ran, applied, effect_err = pcall(effect[1], ctx, effect[2])
                    if not ran or effect_err or not applied then
                        local reason = ran and (effect_err or "Control effect failed") or applied
                        return fail_from(reason)
                    end
                    if type(applied) == "table" and type(applied.rejected) == "string" then
                        -- The effect refused the request without writing anything (e.g. a
                        -- second form in one turn). Only this call becomes a tool error; the
                        -- round and the turn go on so the agent can react to it.
                        rejected = applied.rejected
                    elseif type(applied) == "table" and applied.end_turn then
                        end_turn = true
                        if effect[1] == control_handlers.control_forms then form_committed = true end
                    end
                    if effect[1] == control_handlers.control_artifacts then
                        queue_inline_artifacts(ctx, applied.created_artifacts)
                    end
                end
            end

            if rejected then
                settled.result = rejected
                settled.status = consts.FUNC_STATUS.ERROR
            end
            if settle_late or rejected then
                local _, settle_err = write_row(message_id, settled)
                if settle_err then return fail_from(settle_err) end
            end

            if rejected then
                if not is_delegation and not is_private then
                    announce_function_error(call_id, message_id, result_data.tool_call.name, rejected)
                end
            elseif not is_delegation and not is_private then
                ctx.upstream:send_message_update(call_id, consts.UPSTREAM_TYPES.FUNCTION_SUCCESS, {
                    response_id = op.response_id,
                    message_id = message_id,
                    call_id = call_id,
                    function_name = result_data.tool_call.name
                })
            end
        end
        ::continue_call::
    end

    message_handlers.note_tool_round(ctx, results)

    -- A successful handoff blocks the old agent's next step, but does not
    -- cancel proposals from its settled round. Match recovery's call statuses.
    local policies_cancelled = calls_cancelled or is_turn_stopped(ctx)
    if not policies_cancelled then
        if #controls > 0 then
            local applied, control_err = control_handlers.apply_behavior_controls(ctx, controls)
            if not applied then return nil, control_err end
        end
    end
    local settled, settle_err = settle_behavior_round(ctx, op, policies_cancelled)
    if not settled then return nil, settle_err end

    if gated.end_turn then
        ctx.approval_turn_end = approval_gate.turn_id(ctx, op)
        ctx.upstream:session_error("agent_error", "I could not complete this request.")
    end

    if end_turn then
        local referenced, reference_err = reference_inline_artifacts(ctx :: SessionContext)
        if not referenced then return nil, reference_err end
    end

    -- A control-driven handoff starts the successor before the old turn can
    -- reach the queue-empty boundary. Its tool results are now durable, so
    -- capture the old agent's completed span before the successor activation
    -- performs the deferred deactivation.
    if not policies_cancelled and ctx.turn_state and ctx.turn_state.handoff then
        local outgoing_end = record_completed_turn_span(ctx, ctx.turn_state)
        -- The successor continues this user turn, but owns a new lifecycle
        -- span. Its eventual deactivation must not reuse the retired agent's
        -- first-history anchor. Unknown boundaries remain unknown.
        ctx.turn_state.span_from_id = outgoing_end
        ctx.turn_state.span_anchor_known = outgoing_end ~= nil
        ctx.turn_state.span_open_start = false
    end

    local queued, queue_err = queue_round_end(ctx, op, next_ops, end_turn, false)
    if not queued then return nil, queue_err end

    return {
        completed = (#next_ops == 0),
        next_ops = next_ops
    }
end

function message_handlers.agent_continue(ctx, op)
    if is_turn_stopped(ctx) then return { completed = true, next_ops = {} } end
    return message_handlers.agent_step(ctx, {
        message_id = op.message_id,
        request_id = op.request_id,
        from_user = false,
        ui_action_runtime = op.ui_action_runtime,
    })
end

-- Persisted proposals are at-least-once. Effects are deliberately limited to
-- declarative targets and compaction requests, so a crash before the applied
-- marker can replay them without re-executing tools or starting an LLM step.
function message_handlers.recover_behavior_controls(ctx)
    local state = ctx.reader:state() or {}
    if not (state.meta and state.meta.behavior_controls_pending) then return true end
    local rounds, read_err = ctx.reader:list_behavior_rounds()
    if not rounds then return nil, read_err end
    -- In a protected session the round's approval batch (the assistant row
    -- is the batch) says whether its controls were cancelled: a fenced batch
    -- and one interrupted after release are never replayed.
    local protected = type(ctx.config) == "table" and ctx.config.tool_approval ~= nil
    for _, round in ipairs(rounds) do
        local cancelled = false
        if protected then
            local batch_cancelled, batch_err = approval_recovery.controls_cancelled(round.message_id)
            if batch_cancelled == nil then return nil, batch_err end
            cancelled = batch_cancelled
        end
        for _, message_id in pairs(round.metadata.behavior_call_message_ids or {}) do
            local call, call_err = ctx.reader:get_behavior_call(message_id)
            if not call then return nil, call_err end
            local status = call.metadata and call.metadata.status
            if status ~= consts.FUNC_STATUS.SUCCESS and status ~= consts.FUNC_STATUS.ERROR
                and status ~= consts.FUNC_STATUS.CANCELLED then
                return nil, "Behavior round still has unsettled calls"
            end
            if status == consts.FUNC_STATUS.CANCELLED then cancelled = true end
        end
        if not cancelled then
            local applied, apply_err = control_handlers.apply_behavior_controls(ctx, round.metadata.behavior_controls)
            if not applied then return nil, apply_err end
        end
        local marked, mark_err = ctx.writer:update_message_meta(round.message_id, {
            behavior_control_state = cancelled and "cancelled" or "applied",
        })
        if not marked then return nil, mark_err end
    end
    local cleared, clear_err = ctx.writer:update_meta({ meta = { behavior_controls_pending = false } })
    if not cleared then return nil, clear_err end
    ctx.reader:reset()
    return true
end

return message_handlers

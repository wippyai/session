local env = require("env")
local logger = require("logger")
local registry = require("registry")
local time = require("time")

type SessionConfig = {
    database_resource: string?,
    token_checkpoint_threshold: number?,
    max_turn_iterations: number?,
    max_repeated_tool_calls: number?,
    max_repeated_failed_tool_calls: number?,
    checkpoint_function_id: string?,
    title_function_id: string?,
    default_host: string?,
    session_security_scope: string?,
    gc_interval: string?,
    delegation_func_id: string?,
    on_session_end_func_id: string?,
    encryption_key: string?,
    enable_agent_cache: boolean?,
    delegation_description_suffix: string?,
    ui_action_ttl_seconds: number?,
}

local consts = {
    -- Environment variable IDs
    ENV_IDS = {
        DATABASE_RESOURCE = "wippy.session.env:database_resource",
        TOKEN_CHECKPOINT_THRESHOLD = "wippy.session.env:token_checkpoint_threshold",
        MAX_TURN_ITERATIONS = "wippy.session.env:max_turn_iterations",
        MAX_REPEATED_TOOL_CALLS = "wippy.session.env:max_repeated_tool_calls",
        MAX_REPEATED_FAILED_TOOL_CALLS = "wippy.session.env:max_repeated_failed_tool_calls",
        CHECKPOINT_FUNCTION_ID = "wippy.session.env:checkpoint_function_id",
        TITLE_FUNCTION_ID = "wippy.session.env:title_function_id",
        DEFAULT_HOST = "wippy.session.env:default_host",
        SESSION_SECURITY_SCOPE = "wippy.session.env:session_security_scope",
        GC_INTERVAL = "wippy.session.env:gc_interval",
        DELEGATION_FUNC_ID = "wippy.session.env:delegation_func_id",
        ON_SESSION_END_FUNC_ID = "wippy.session.env:on_session_end_func_id",
        UI_ACTION_TTL_SECONDS = "wippy.session.env:ui_action_ttl_seconds",
        TOOL_APPROVAL_ENFORCEMENT = "wippy.session.env:tool_approval_enforcement",
        ISOLATE_AGENT_CONTENT = "wippy.session.env:isolate_agent_content",
        APPROVAL_DELIVERY_FUNC_ID = "wippy.session.env:approval_delivery_func_id",
        ENCRYPTION_KEY = "ENCRYPTION_KEY"
    },

    -- Package parameter IDs
    PARAM_IDS = {
        SESSION_SHOW_TOOL_DETAILS = "wippy.session:session_show_tool_details",
        SESSION_SHOW_THINKING = "wippy.session:session_show_thinking",
        DETAILS_VIEWER_CHECK = "wippy.session:details_viewer_check",
        SESSION_THINKING_STREAM = "wippy.session:session_thinking_stream",
    },

    -- Context Keys
    CONTEXT_KEYS = {
        CURRENT_CHECKPOINT_ID = "current_checkpoint_id",
        CURRENT_CHECKPOINT_BOUNDARY = "current_checkpoint_boundary",
        CHECKPOINT_REQUESTED = "checkpoint_requested",
        FULL_CONTEXT = "full_context"
    },

    -- Process Constants
    PROCESS = {
        SESSION_ID = "wippy.session.process:session",
    },

    -- A whole string in the canonical UUID text form (8-4-4-4-12 hex digits),
    -- for ids the session mints or accepts from a client or a tool.
    UUID_PATTERN = "^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$",

    -- Process registry name prefixes: "session.<session_id>" for a running
    -- session, "session_plugin.<user_id>" for the user's session plugin.
    REGISTRY = {
        SESSION = "session.",
        PLUGIN = "session_plugin.",
    },

    -- Plugin Topics
    PLUGIN_TOPICS = {
        OPEN = "open",
        CLOSE = "close",
        MESSAGE = "message",
        COMMAND = "command",
        SHUTDOWN = "shutdown",
        RESUME = "resume",
        -- Internal: the grace period after SHUTDOWN ended with no client back.
        SHUTDOWN_DEADLINE = "shutdown_deadline",
        -- Internal: a start that waits for the process holding the session's
        -- name ran out of time (SESSION_HANDOVER).
        SESSION_HANDOVER_DEADLINE = "session_handover_deadline",
        -- Server-side: start a stopped session so it admits a pending form answer.
        WAKE = "wake",
        -- Internal: start sessions that still hold unadmitted form answers.
        SCAN_ANSWERS = "scan_answers",
        UI_ACTION_RESULT = "ui_action_result",
        UI_ACTION_REQUEST = "session_ui_action_request",
        UI_ACTION_CANCEL = "session_ui_action_cancel"
    },

    -- Session Status Constants
    STATUS = {
        IDLE = "idle",
        RUNNING = "running",
        FAILED = "failed",
        ERROR = "error",
        COMPLETED = "completed"
    },

    -- Operation Types
    OP_TYPE = {
        -- Message flow
        HANDLE_MESSAGE = "handle_message",
        AGENT_STEP = "agent_step",
        PROCESS_TOOLS = "process_tools",
        AGENT_CONTINUE = "agent_continue",

        -- Control directives (split)
        CONTROL_ARTIFACTS = "control_artifacts",
        CONTROL_CONTEXT = "control_context",
        CONTROL_MEMORY = "control_memory",
        CONTROL_CONFIG = "control_config",

        -- Background operations
        GENERATE_TITLE = "generate_title",
        CREATE_CHECKPOINT = "create_checkpoint",

        -- Background trigger operation
        CHECK_BACKGROUND_TRIGGERS = "check_background_triggers",

        -- Session management
        AGENT_CHANGE = "agent_change",
        MODEL_CHANGE = "model_change",
        EXECUTE_FUNCTION = "execute_function",

        -- Control flow
        INTERCEPT_EXECUTION = "intercept_execution",

        HANDLE_CONTEXT = "handle_context",
        REFERENCE_ARTIFACT = "reference_artifact",
    },

    -- Session Commands
    COMMANDS = {
        STOP = "stop",
        AGENT = "agent",
        MODEL = "model",
        ARTIFACT = "artifact",
        CONTEXT = "context",
        ATTENTION_CONTEXT_SET = "attention_context_set",
        -- Handled by the session plugin, never forwarded.
        TOOL_APPROVAL_SURFACE = "tool_approval_surface",
        -- Forwarded only from the user's relay, with sender_user_id stamped
        -- by the plugin; handled in the session inbox.
        TOOL_APPROVAL = "tool_approval",
        TOOL_APPROVAL_GRANT_REVOKE = "tool_approval_grant_revoke"
    },

    -- Tool approval grant states.
    GRANT_STATUS = { ACTIVE = "active", SUSPENDED = "suspended", REVOKED = "revoked" },

    -- Message Types
    MSG_TYPE = {
        USER = "user",
        ASSISTANT = "assistant",
        SYSTEM = "system",
        DEVELOPER = "developer",
        FUNCTION = "function",
        PRIVATE_FUNCTION = "private_function",
        ARTIFACT = "artifact",
        DELEGATION = "delegation",
    },

    -- Function Call Status
    FUNC_STATUS = {
        PENDING = "pending",
        SUCCESS = "success",
        ERROR = "error",
        CANCELLED = "cancelled"
    },

    -- Session Topics for Actor Communication
    TOPICS = {
        STOP = "stop",
        MESSAGE = "message",
        COMMAND = "command",
        ATTENTION_CONTEXT_UPDATED = "attention_context_updated",
        UI_ACTION_RESULT = "session_ui_action_result",
        CONTINUE = "continue",
        CONTEXT = "context",
        ERROR = "error",
        SESSION_OPENED = "session.opened",
        SESSION_CLOSED = "session.closed",
        SESSION_UPDATED = "session.updated",
        FINISH_AND_EXIT = "finish_and_exit",
        STOP_ESCALATION = "session.stop_escalation",
        STOP_RESOLVED = "session.stop_resolved",
        STOP_DEADLINE = "session.stop_deadline",
        -- Wake-up from the form state API: { message_id } of a committed answer
        FORM_ANSWER = "form_answer",
        -- Plugin -> Session process only: the live approval UI surfaces of the
        -- session, { session_id, live, revision }.
        APPROVAL_SURFACES = "session_approval_surfaces",
        -- wippy.session.approval:decide -> Session process: a decision was
        -- committed, { approval_id }. A wake only; it carries no authority.
        APPROVAL_CHANGED = "session_approval_changed"
    },

    -- Upstream Update Types
    UPSTREAM_TYPES = {
        UPDATE = "update",
        ERROR = "error",
        RECEIVED = "received",
        RESPONSE_STARTED = "response_started",
        INVALIDATE = "invalidate",
        COMMAND_RESPONSE = "command_response",
        CONTENT = "content",
        FUNCTION_CALL = "function_call",
        FUNCTION_SUCCESS = "function_success",
        FUNCTION_ERROR = "function_error"
    },

    -- Topic Prefixes
    TOPIC_PREFIXES = {
        SESSION = "session:",
        MESSAGE = ":message:"
    },

    -- Handler Types
    HANDLER_TYPES = {
        MESSAGE = "message",
        COMMAND = "command"
    },

    -- Session Operation Types
    SESSION_OPS = {
        CREATE = "created",
        RECONNECT = "reconnected"
    },

    -- Context Types
    CONTEXT_TYPES = {
        SESSION = "session",
        CONVERSATION_SUMMARY = "conversation_summary"
    },

    -- Session Kinds
    SESSION_KINDS = {
        DEFAULT = "default"
    },

    -- Artifact Types
    ARTIFACT_TYPES = {
        INLINE = "inline",
        VIEW_REF = "view_ref"
    },

    -- Artifact Display Types
    ARTIFACT_DISPLAY = {
        INLINE = "inline",
        STANDALONE = "standalone"
    },

    -- Artifact Status
    ARTIFACT_STATUS = {
        IDLE = "idle",
        ACTIVE = "active",
        ERROR = "error"
    },

    ARTIFACT_INSTRUCTIONS = {
        REFERENCE_TEMPLATE =
        'To display the "%s" artifact, insert this exact tag where you want it to appear: <artifact id="%s"/>. Do not wrap this tag in code blocks, quotes, or backticks.',
        WITH_PREVIEW_TEMPLATE =
        'To display the "%s" artifact, insert this exact tag where you want it to appear: <artifact id="%s"/>. Do not wrap this tag in code blocks, quotes, or backticks. %s',
        VIEW_REF_TEMPLATE = 'To display the interactive "%s" component, insert: <artifact id="%s"/>. This component: %s'
    },

    -- Content Types
    CONTENT_TYPES = {
        HTML = "text/html",
        MARKDOWN = "text/markdown",
        TEXT = "text/plain",
        JSON = "application/json"
    },

    -- System Actions
    SYSTEM_ACTIONS = {
        ARTIFACT_CREATED = "artifact_created",
        ARTIFACT_UPDATED = "artifact_updated",
        AGENT_CHANGED = "agent_changed",
        MODEL_CHANGED = "model_changed",
        SESSION_INIT = "session_init",
        TITLE_GENERATED = "title_generated",
        CHECKPOINT_CREATED = "checkpoint_created",
        TURN_LIMIT = "turn_limit",
        TURN_FAILED = "turn_failed",
        TURN_CONTEXT = "turn_context",
        ATTENTION_AVAILABILITY = "attention_availability",
        LIFECYCLE_NOTE = "lifecycle_note"
    },

    -- Error Codes for Plugin
    ERROR_CODES = {
        INVALID_JSON = "invalid_json",
        SESSION_LIMIT = "session_limit_reached",
        SESSION_ID_GEN = "session_id_gen_error",
        SESSION_SPAWN = "session_spawn_error",
        INVALID_SESSION_ID = "invalid_session_id",
        SESSION_NOT_FOUND = "session_not_found",
        INVALID_MESSAGE_TYPE = "invalid_message_type",
        EMPTY_MESSAGE = "empty_message",
        TOKEN_INVALID = "token_invalid",
        REQUEST_CONFLICT = "request_conflict",
        INVALID_FILE_REFERENCES = "invalid_file_references",
        INVALID_CONTEXT_ATTACHMENTS = "invalid_context_attachments",
        AGENT_ERROR = "agent_error",
        CONTEXT_WINDOW = "context_window",
        STORAGE_ERROR = "storage_error"
    },

    -- Limits
    LIMITS = {
        MAX_SESSIONS_PER_USER = 300
    },

    -- Timeouts
    TIMEOUTS = {
        CANCEL = "5s",
        SESSION_INACTIVITY = "1800s",
        SHUTDOWN_GRACE = "10s",
        -- How long a start waits for another process to release the session's
        -- name: the shutdown grace of a replaced plugin plus time for its turn
        -- to stop. Below the 30 s a Host waits for a request's response.
        SESSION_HANDOVER = "20s",
        UI_ACTION_SWEEP = "250ms"
    },

    CONTEXT_ACTIONS = {
        WRITE = "write",
        DELETE = "delete"
    },

    CONTEXT_COMMANDS = {
        COMMAND_SUCCESS = "command_success"
    },

    -- Error Messages
    ERR = {
        MISSING_ARGS = "Missing required arguments",
        MISSING_TOKEN = "Missing start token",
        INIT_FAILED = "Session initialization failed",
        FAILED_STATUS = "Session is in failed status",
        FAILED_STATE = "Session is in failed state",
        FAILED_COMMANDS = "Session failed, commands not available",
        EMPTY_MESSAGE = "Message cannot be empty",
        BUSY = "Session is busy processing another request",
        NO_AGENT = "No agent configured",
        AGENT_NAME_REQUIRED = "Agent name is required",
        AGENT_LOAD_FAILED = "Failed to load agent",
        MODEL_NAME_REQUIRED = "Model name is required",
        MESSAGE_ID_FAILED = "Failed to generate message ID",
        STORE_MESSAGE_FAILED = "Failed to store message",
        RESPONSE_ID_FAILED = "Failed to generate response ID",
        FUNCTION_NAME_REQUIRED = "Function name is required",
        FUNCTION_RESULT_REQUIRED = "Function result is required",
        UNSUPPORTED_COMMAND = "Unsupported command",
        CONTEXT_KEY_REQUIRED = "Context key is required",
        INVALID_CONTEXT_ACTION = "Invalid context action",
        CONTEXT_ACTION_REQUIRED = "Context action is required",
        CONTEXT_GET_FAILED = "Failed to get context",
        CONTEXT_UPDATE_FAILED = "Failed to update context",
        CONTEXT_ID_REQUIRED = "Context ID is required"
    },

    -- Internal Constants (not configurable)
    INTERNAL = {
        MIN_CONVERSATION_EXCHANGES = 3,
        TITLE_TRIGGER_MESSAGE_COUNT = 2,
        ENABLE_AGENT_CACHE = false,
        DELEGATION_DESCRIPTION_SUFFIX =
        " Tool call will be executed in a blocking mode and you will receive the result. Each delegation is isolated and does not have access to your current context. Ensure you pass all necessary context and information in your delegation message to the target agent."
    },

    -- Defaults for environment variables and package parameters
    DEFAULTS = {
        MAX_TURN_ITERATIONS = 1000,
        MAX_REPEATED_TOOL_CALLS = 50,
        MAX_REPEATED_FAILED_TOOL_CALLS = 5,
        CHECKPOINT_FUNCTION_ID = "wippy.session.funcs:checkpoint",
        TITLE_FUNCTION_ID = "wippy.session.funcs:title",
        GC_INTERVAL = "300s",
        UI_ACTION_TTL_SECONDS = 120,
        TOOL_APPROVAL_ENFORCEMENT = "enforce",
        ISOLATE_AGENT_CONTENT = "protected",
        SESSION_SHOW_TOOL_DETAILS = "none",
        SESSION_SHOW_THINKING = "none",
        DETAILS_VIEWER_CHECK = false,
        SESSION_THINKING_STREAM = "live",
    }
}

-- The operator setting tool_approval_enforcement: "off" turns the approval
-- gate off for every session, a documented security downgrade for rollback.
-- Any other value, including a missing or misspelt one, reads as "enforce",
-- so a typo never turns enforcement off.
consts._details_param = nil :: any
consts._details_registry_get = nil :: any
consts._details_warn = nil :: any
local function details_warn(message: string)
    if consts._details_warn then consts._details_warn(message)
    else require("logger"):named("session.details"):warn(message) end
end

local function visibility(value: any, setting: string): string
    if value == true or value == "true" then return "full" end
    if value == false or value == "false" or value == nil then return "none" end
    if value == "none" or value == "summary" or value == "full" then return value end
    details_warn("invalid " .. setting .. "; using none")
    return "none"
end

function consts.normalize_tool_details(value: any, _ctx: any?, _tool_id: any?): string
    return visibility(value, "session_show_tool_details")
end

function consts.normalize_thinking(value: any): string
    return visibility(value, "session_show_thinking")
end

function consts.normalize_viewer_check(value: any): boolean
    if value == nil or value == false or value == "false" then return false end
    if value == true or value == "true" then return true end
    details_warn("invalid details_viewer_check; using true")
    return true
end

function consts.normalize_thinking_stream(value: any): string
    if value == nil then return "live" end
    if value == "live" or value == "after_step" then return value end
    details_warn("invalid session_thinking_stream; using after_step")
    return "after_step"
end

local ERROR_KEY: any = {}
local registry_warnings: {[string]: boolean} = {}
local function parameter(id: string): any
    local entry, err = (consts._details_registry_get or registry.get)(id)
    if err then
        if not errors.is(err, errors.NOT_FOUND) then
            if not registry_warnings[id] then
                registry_warnings[id] = true
                details_warn("details parameter unavailable: " .. id .. "; using default")
            end
            return ERROR_KEY
        end
        return nil
    end
    if entry and entry.data then return entry.data.default end
    return nil
end

-- Parse each setting once per value, rather than warning on each row/chunk.
-- registry.get returns a new table on each call, and every table is invalid,
-- so all tables share one key. NaN is not equal to itself, so it gets a key
-- too. Registry errors have a separate key from real values, including nil.
-- The keys are private tables, so no other value is equal to them.
local TABLE_KEY, NAN_KEY = {}, {}
local parsed_details: any = {}
local function setting(id: string, normalize: any): any
    local value = (consts._details_param or parameter)(id)
    local key = value
    if value == ERROR_KEY then
        value = id == consts.PARAM_IDS.DETAILS_VIEWER_CHECK and true or nil
    elseif type(value) == "table" then key = TABLE_KEY elseif value ~= value then key = NAN_KEY end
    local saved = parsed_details[id]
    if not saved or saved.key ~= key then
        saved = { key = key, level = normalize(value) }
        parsed_details[id] = saved
    end
    return saved.level
end

function consts.session_show_tool_details(_ctx: any?, _tool_id: any?): string
    return setting(consts.PARAM_IDS.SESSION_SHOW_TOOL_DETAILS, consts.normalize_tool_details)
end

function consts.session_show_thinking(): string
    return setting(consts.PARAM_IDS.SESSION_SHOW_THINKING, consts.normalize_thinking)
end

function consts.details_viewer_check(): boolean
    return setting(consts.PARAM_IDS.DETAILS_VIEWER_CHECK, consts.normalize_viewer_check)
end

function consts.session_thinking_stream(): string
    return setting(consts.PARAM_IDS.SESSION_THINKING_STREAM, consts.normalize_thinking_stream)
end

function consts.tool_approval_enforcement(): string
    local value, _ = env.get(consts.ENV_IDS.TOOL_APPROVAL_ENFORCEMENT)
    if value == "off" then return "off" end
    return consts.DEFAULTS.TOOL_APPROVAL_ENFORCEMENT
end

-- The operator setting isolate_agent_content: which sessions refuse packaged
-- artifacts. "protected" is every session with tool approval, "all" every
-- session, "off" none. An unknown value reads as "protected" and is logged
-- once per process. Tests replace the raw setting and the log.
local ISOLATION_MODES: {[string]: boolean} = { protected = true, all = true, off = true }
consts._isolate_agent_content = nil :: any
consts._isolation_warn = nil :: any
local isolation_warnings: {[string]: boolean} = {}

function consts.isolate_agent_content(): string
    local value
    if consts._isolate_agent_content then
        value = consts._isolate_agent_content()
    else
        value = env.get(consts.ENV_IDS.ISOLATE_AGENT_CONTENT)
    end
    if ISOLATION_MODES[value] then return value end
    if value ~= nil and value ~= "" and not isolation_warnings[value] then
        isolation_warnings[value] = true
        local message = "invalid isolate_agent_content " .. string.format("%q", value)
            .. "; using protected (valid: protected, all or off)"
        if consts._isolation_warn then consts._isolation_warn(message)
        else logger:named("session.isolation"):warn(message) end
    end
    return consts.DEFAULTS.ISOLATE_AGENT_CONTENT
end

-- The function an approval request goes to when no chat window can show it
-- (requirement approval_delivery), or "" when none is bound: such a request
-- then settles as today (no surface ever declared: at once; else after the
-- grace period).
consts._approval_delivery = nil :: any

function consts.approval_delivery_func_id(): string
    if consts._approval_delivery then return consts._approval_delivery() end
    local value, _ = env.get(consts.ENV_IDS.APPROVAL_DELIVERY_FUNC_ID)
    if type(value) ~= "string" then return "" end
    return value
end

-- Get database resource only (lightweight)
function consts.get_db_resource()
    local db_resource, _ = env.get(consts.ENV_IDS.DATABASE_RESOURCE)
    return db_resource
end

-- Load configuration from environment variables
function consts.get_config()
    local database_resource, _ = env.get(consts.ENV_IDS.DATABASE_RESOURCE)
    local token_checkpoint_threshold, _ = env.get(consts.ENV_IDS.TOKEN_CHECKPOINT_THRESHOLD)
    local max_turn_iterations, _ = env.get(consts.ENV_IDS.MAX_TURN_ITERATIONS)
    local max_repeated_tool_calls, _ = env.get(consts.ENV_IDS.MAX_REPEATED_TOOL_CALLS)
    local max_repeated_failed_tool_calls, _ = env.get(consts.ENV_IDS.MAX_REPEATED_FAILED_TOOL_CALLS)
    local checkpoint_function_id, _ = env.get(consts.ENV_IDS.CHECKPOINT_FUNCTION_ID)
    local title_function_id, _ = env.get(consts.ENV_IDS.TITLE_FUNCTION_ID)
    local default_host, _ = env.get(consts.ENV_IDS.DEFAULT_HOST)
    local session_security_scope, _ = env.get(consts.ENV_IDS.SESSION_SECURITY_SCOPE)
    local gc_interval, _ = env.get(consts.ENV_IDS.GC_INTERVAL)
    local delegation_func_id, _ = env.get(consts.ENV_IDS.DELEGATION_FUNC_ID)
    local on_session_end_func_id, _ = env.get(consts.ENV_IDS.ON_SESSION_END_FUNC_ID)
    local ui_action_ttl_seconds, _ = env.get(consts.ENV_IDS.UI_ACTION_TTL_SECONDS)
    local encryption_key, _ = env.get(consts.ENV_IDS.ENCRYPTION_KEY)
    local parsed_ui_action_ttl = tonumber(ui_action_ttl_seconds)
    if not parsed_ui_action_ttl
        or parsed_ui_action_ttl % 1 ~= 0
        or parsed_ui_action_ttl < 1 then
        parsed_ui_action_ttl = consts.DEFAULTS.UI_ACTION_TTL_SECONDS
    end
    parsed_ui_action_ttl = math.min(parsed_ui_action_ttl, consts.DEFAULTS.UI_ACTION_TTL_SECONDS)

    return {
        -- Base configuration
        database_resource = database_resource,
        token_checkpoint_threshold = tonumber(token_checkpoint_threshold),
        max_turn_iterations = tonumber(max_turn_iterations),
        max_repeated_tool_calls = tonumber(max_repeated_tool_calls),
        max_repeated_failed_tool_calls = tonumber(max_repeated_failed_tool_calls),
        checkpoint_function_id = checkpoint_function_id,
        title_function_id = title_function_id,
        default_host = default_host,
        session_security_scope = session_security_scope,
        gc_interval = gc_interval,
        delegation_func_id = delegation_func_id,
        on_session_end_func_id = on_session_end_func_id,
        ui_action_ttl_seconds = parsed_ui_action_ttl,
        encryption_key = encryption_key,

        -- Internal constants
        enable_agent_cache = consts.INTERNAL.ENABLE_AGENT_CACHE,
        delegation_description_suffix = consts.INTERNAL.DELEGATION_DESCRIPTION_SUFFIX
    }
end

return consts

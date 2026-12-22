local json = require("json")
local time = require("time")
local policy = require("policy")
local masks = require("masks")
local preview = require("preview")
local card_text = require("card_text")
local thinking = require("thinking")
local viewer = require("viewer")
local consts = require("consts")

local projection: any = {}
local NULL = json.null
projection.request = viewer.request
local CALL_KEYS = { "call_id", "function_name", "registry_id", "agent_id", "batch_id", "artifact_id" }
local APPROVAL_KEYS = { "approval_id", "batch_id", "call_id", "state", "revision", "intent_digest",
    "requested_at", "expires_at", "decided_at", "decided_via", "then", "reason", "grant_id", "disposition" }
local DISPLAY_KEYS = { "title", "description", "agent", "target_agent" }
-- Non-call readers use attachments, input/form state, artifact identity and
-- system agent/model changes. Internal checkpoint/provider fields never pass.
local MESSAGE_KEYS = { "file_uuids", "context_attachments", "input", "session_form",
    "artifact_id", "system_action", "to_model", "to_agent", "from_agent", "model" }
local TURN_FAILED_KEYS = { "response_id", "source_id", "error_code" }
local PROVIDER_FAILURE_KEYS = { "code", "message", "next_step" }

local function select_keys(value: any, keys: any): any
    local out: any = {}
    for _, key in ipairs(keys) do
        local child = value[key]
        if child == NULL or type(child) == "string" or type(child) == "number" or type(child) == "boolean" then
            out[key] = child
        end
    end
    return out
end

-- The live producer accepts nonempty artifact IDs and removes duplicates.
-- Rebuild the same shape so stored presentation data cannot add other fields.
function projection.presentation(value: any): any
    if type(value) ~= "table" or type(value.artifact_refs) ~= "table" then return nil end
    local refs, seen = {}, {}
    for _, ref in ipairs(value.artifact_refs) do
        local id = type(ref) == "table" and ref.artifact_id or nil
        if type(id) == "string" and id ~= "" and not seen[id] then
            refs[#refs + 1] = { artifact_id = id }
            seen[id] = true
        end
    end
    if #refs > 0 then return { artifact_refs = refs } end
    return nil
end

function projection.metadata(row: any): any
    if type(row.metadata_json) == "string" and row.metadata_json ~= "" then
        local decoded, err = masks.decode(row.metadata_json)
        if not err and type(decoded) == "table" then return decoded end
        return {}
    end
    return type(row.metadata) == "table" and row.metadata or {}
end

local function decode_arguments(data: any): (any, boolean)
    if type(data) == "string" then
        local value, err = masks.decode(data)
        if err then return nil, false end
        return value == nil and NULL or value, true
    end
    return data, data ~= nil
end

-- `memo` (optional, one history request) caches the registry and schema part
-- of the answer per tool. For a plain function row whose own metadata is not
-- private, that part is the whole answer, so rows that share a tool look it
-- up once per request. Dispatch never passes a memo and reads fresh metadata.
function projection.private(row: any, meta: any, memo: any?): boolean
    if row.type == "assistant" then return meta.private_step == true end
    if row.type ~= "private_function" and row.type ~= "function" and row.type ~= "delegation" then return false end
    if row.type == "delegation" then return false end
    if row.type == "private_function" or meta.private == true then return true end
    local id = meta.registry_id
    return policy.private_tool(id, memo)
end

local function descriptor(level: string, capture: string, value: any, paths: any, part: string): (any, any)
    local availability = capture
    if capture == "available" and level == "none" then availability = "restricted" end
    local out: any = { level = level, availability = availability, summary = NULL, preview = NULL,
        has_full = false, masked_paths = {} }
    if availability ~= "available" then return out, nil end
    local masked, matched = masks.apply(value, paths)
    local built = preview.build(masked, nil, 72, true)
    out.masked_paths = matched
    out.summary = built.summary
    if part == "error" then out.summary = "The tool failed" end
    if part == "timing" then
        local seconds = string.format("%.1f", masked / 1000):gsub("%.0$", "")
        out.summary = "Ran for " .. seconds .. " s"
    end
    if level == "full" then
        out.preview = { value = built.arguments == nil and NULL or built.arguments, cut = built.cut, numbers = built.numbers }
        out.has_full = true
    end
    return out, masked
end

local function public_peers(peers: any, private_names: any, memo: any?): any
    local out: any = {}
    if type(peers) ~= "table" then return out end
    for _, name in ipairs(peers) do
        if type(name) == "string" and not (private_names and private_names[name]) and policy.public_name(name, memo) then
            out[#out + 1] = name
        end
    end
    return out
end

-- Rebuild every argument-derived field. Nothing stored under display is
-- copied as an argument preview, including in a decided private card.
function projection.approval(record: any, arguments: any, captured: boolean, level: string, paths: any, private_names: any, memo: any?): any
    if type(record) ~= "table" then return nil end
    local out = select_keys(record, APPROVAL_KEYS)
    local offered = record.offered
    if type(offered) == "table" then
        out.offered = {}
        if type(offered.decisions) == "table" then
            out.offered.decisions = {}
            for _, choice in ipairs(offered.decisions) do
                if choice == "approve" or choice == "deny" or choice == "approve_all" then
                    out.offered.decisions[#out.offered.decisions + 1] = choice
                end
            end
        end
        if type(offered.approve_all) == "table" then
            out.offered.approve_all = select_keys(offered.approve_all, { "scope" })
            out.offered.approve_all.covers = {}
            for _, id in ipairs(offered.approve_all.covers or {}) do
                if type(id) == "string" then out.offered.approve_all.covers[#out.offered.approve_all.covers + 1] = id end
            end
        elseif offered.approve_all == NULL then out.offered.approve_all = NULL end
    elseif offered == NULL then out.offered = NULL end
    local display = type(record.display) == "table" and record.display or {}
    out.display = select_keys(display, DISPLAY_KEYS)
    local hidden_scope = policy.private_scope(display.approve_all_scope, private_names, memo)
    if hidden_scope and type(out.offered) == "table" and type(out.offered.approve_all) == "table" then
        require("logger"):named("session.details"):warn("stored approval disclosure was rejected",
            { approval_id = record.approval_id, session_id = record.session_id, reason = "private_or_malformed_scope" })
        local choices = {}
        for _, choice in ipairs(out.offered.decisions or {}) do
            if choice ~= "approve_all" then choices[#choices + 1] = choice end
        end
        out.offered.decisions, out.offered.approve_all = choices, NULL
    end
    if type(display.approve_all_scope) == "table" and not hidden_scope then
        local scope = display.approve_all_scope
        local all = select_keys(scope, { "scope", "covered_count" })
        all.tools, all.covered = {}, {}
        for _, item in ipairs(scope.tools or {}) do
            all.tools[#all.tools + 1] = select_keys(item, { "registry_id", "title", "fingerprint", "target_agent_id" })
        end
        for _, item in ipairs(scope.covered or {}) do
            all.covered[#all.covered + 1] = select_keys(item, { "approval_id", "title" })
        end
        out.display.approve_all_scope = all
    end
    if display.batch_peers ~= nil then out.display.batch_peers = public_peers(display.batch_peers, private_names, memo) end
    if captured and (record.state == "pending" or level ~= "none") then
        local built = preview.build(arguments, paths)
        out.display.summary = built.summary
        if type(display.summary_template) == "string" then
            out.display.summary = card_text.render(display.summary_template, arguments, paths) or built.summary
        end
        if record.state == "pending" or level == "full" then
            out.display.arguments, out.display.cut, out.display.numbers = built.arguments, built.cut, built.numbers
        end
    end
    return out
end

function projection.row(row: any, config: any, private_names: any, memo: any?): any
    local meta = projection.metadata(row)
    local private = projection.private(row, meta, memo)
    if private then return nil end
    config = type(config) == "table" and config or {}
    local out = select_keys(row, { "message_id", "session_id", "type", "date", "data", "request_id" })
    -- Older Sessions included tool identities in both turn-limit notices.
    -- Restrict the rewrite to Session notices and the two known templates.
    if (row.type == "system" or row.type == "developer") and meta.system_action == "turn_limit"
        and type(out.data) == "string" then
        out.data = out.data:gsub("the same failed action %(.-%) repeated", "the same failed action repeated")
            :gsub("the same tool round %(.-%) repeated", "the same tool round repeated")
    end
    out.details_revision = policy.revision(config)
    if type(out.date) == "number" then out.date = time.unix(out.date, 0):format_rfc3339() end
    local call = row.type == "function" or row.type == "delegation" or row.type == "private_function"
    if not call and row.type ~= "assistant" then
        out.metadata = {}
        for _, key in ipairs(MESSAGE_KEYS) do out.metadata[key] = masks.copy(meta[key]) end
        -- A stored turn failure names its reply, its user message and its error code, so a
        -- client can match it to the live error, and describes a failed provider call.
        -- error_details, the rest of error_data and memory_recall_error stay internal.
        if row.type == "system" and meta.system_action == "turn_failed" then
            for key, value in pairs(select_keys(meta, TURN_FAILED_KEYS)) do out.metadata[key] = value end
            local described = type(meta.error_data) == "table" and meta.error_data.provider_failure
            if type(described) == "table" then
                out.metadata.provider_failure = select_keys(described, PROVIDER_FAILURE_KEYS)
            end
        end
        if meta.file_uuids then out.file_uuids = masks.copy(meta.file_uuids) end
        return out
    end
    if not call then
        out.metadata = select_keys(meta, { "agent_id", "model", "finish_reason" })
        out.metadata.presentation = projection.presentation(meta.presentation)
        if type(meta.usage) == "table" then
            out.metadata.usage = {}
            for _, key in ipairs({ "prompt_tokens", "completion_tokens", "total_tokens" }) do
                local value = meta.usage[key]
                if type(value) == "number" and value >= 0 and value % 1 == 0 then out.metadata.usage[key] = value end
            end
        end
        out.metadata.reasoning = thinking.reasoning(meta)
        -- Legacy rows used response_id for the provider ID, not a Session step.
        local stamped = type(meta.details) == "table" and type(meta.details.thinking) == "string"
        out.response_id = stamped and type(meta.response_id) == "string" and meta.response_id or NULL
        local current = policy.current(config, meta.agent_id or config.agent_id, nil, nil, memo)
        local level = policy.read_thinking(meta.details, current.thinking)
        level = viewer.level(memo, "thinking", meta.agent_id, nil, level)
        out.details = { thinking = thinking.descriptor(meta, level, memo and memo.thinking_values) }
        return out
    end
    local arguments, captured = decode_arguments(row.data)
    local current = policy.current(config, meta.agent_id or config.agent_id, meta.registry_id, arguments, memo)
    local effective = policy.read(meta.details, current)
    for _, part in ipairs(policy.TOOL_PARTS) do
        effective[part] = viewer.level(memo, part, meta.agent_id, meta.registry_id, effective[part])
    end
    local status = meta.status or "pending"
    local outcome = meta.outcome
    if meta.result == "interrupted, outcome unknown" then outcome = "unknown" end
    if status == "cancelled" then status, outcome = "error", "cancelled" end
    if outcome ~= "cancelled" and outcome ~= "not_approved" and outcome ~= "invalid_arguments" and outcome ~= "unknown" then outcome = NULL end
    local pending = status == "pending"
    local success = status == "success"
    -- A call that did not run for an approval reason (outcome not_approved, or
    -- Stop while its card waited, outcome cancelled) has no tool error: its
    -- stored result is the Session's instruction to the model. Clients take
    -- the reason from the approval record and word it themselves (FR-021).
    local not_run = outcome == "not_approved"
        or (type(meta.result) == "table" and meta.result.executed == false)
    local value_captured = (meta.result ~= nil or meta.result_captured == true)
        and outcome ~= "unknown" and not not_run
    local result_capture = pending and "pending" or (success and value_captured and "available" or "not_captured")
    local error_capture = pending and "pending" or (not success and value_captured and "available" or "not_captured")
    local duration = meta.duration_ms
    local duration_captured = type(duration) == "number" and duration >= 0 and duration % 1 == 0
    local timing_capture = pending and "pending" or (duration_captured and "available" or "not_captured")
    local details, args, result, failure = {}, nil, nil, nil
    details.arguments, args = descriptor(effective.arguments, captured and "available" or "not_captured", arguments, effective.masks.arguments, "arguments")
    details.result, result = descriptor(effective.result, result_capture, meta.result == nil and NULL or meta.result, effective.masks.result, "result")
    details.error, failure = descriptor(effective.error, error_capture, meta.result == nil and NULL or meta.result, effective.masks.result, "error")
    details.timing = descriptor(effective.timing, timing_capture, duration, {}, "timing")
    out.data = effective.arguments == "full" and captured and args or NULL
    out.metadata = select_keys(meta, CALL_KEYS)
    if row.type == "delegation" then
        for _, key in ipairs({ "to_agent", "from_agent", "model" }) do out.metadata[key] = masks.copy(meta[key]) end
    end
    out.metadata.status, out.metadata.outcome = status, outcome
    out.metadata.result = NULL
    if success and effective.result == "full" and value_captured then out.metadata.result = result end
    if not success and not pending and effective.error == "full" and value_captured then out.metadata.result = failure end
    out.metadata.duration_ms = effective.timing ~= "none" and duration_captured and not pending and duration or NULL
    if effective.arguments == "full" and captured then out.data = json.encode(args) end
    out.metadata.approval = projection.approval(meta.approval, arguments, captured,
        effective.arguments, masks.union(current.masks.arguments, effective.masks.arguments), private_names, memo)
    out.details = details
    return out
end

function projection.rows(rows: any, config: any, memo: any?): any
    memo = memo or {}
    if consts.session_show_thinking() ~= "none" then
        thinking.collect(rows, config, memo, projection.metadata)
    end
    local names, out = {}, {}
    for _, row in ipairs(rows or {}) do
        local meta = projection.metadata(row)
        if projection.private(row, meta, memo) then
            if meta.function_name then names[meta.function_name] = true end
            if meta.registry_id then names[meta.registry_id] = true end
        end
    end
    for _, row in ipairs(rows or {}) do
        local value = projection.row(row, config, names, memo)
        if value then out[#out + 1] = value end
    end
    return out
end

-- Load the entire session, not just the requested history page. A later call
-- can introduce a sensitive value that also occurs in older thinking.
function projection.sensitive_session(repo: any, session_id: string, config: any, memo: any?): (any, any, string?)
    memo = memo or {}
    local rows, cursor = {}, ""
    while true do
        local page, err = repo.list_by_session(session_id, 500, cursor, "before", true)
        if not page then return nil, nil, err end
        local messages = page.messages or {}
        for index = #messages, 1, -1 do rows[#rows + 1] = messages[index] end
        if not page.has_more then break end
        local next_cursor = page.next_cursor
        if not next_cursor or next_cursor == cursor then return nil, nil, "Invalid history cursor" end
        cursor = next_cursor
    end
    local values, err = thinking.collect(rows, config, memo, projection.metadata, function(row, paths)
        if type(repo.remember_thinking_masks) ~= "function" then return nil, "Cannot retain thinking masks" end
        return repo.remember_thinking_masks(session_id, row.message_id, paths)
    end)
    if not values then return nil, nil, err end
    return rows, memo, nil
end

function projection.history_summary(repo: any, session_id: string, config: any, memo: any?): (any, number?, string?)
    memo = memo or {}
    local latest_row, count, cursor, names = nil, 0, "", {}
    while true do
        local page, err = repo.list_by_session(session_id, 500, cursor, "before", true)
        if not page then return nil, nil, err end
        local messages = page.messages or {}
        for index = #messages, 1, -1 do
            local row = messages[index]
            local meta = projection.metadata(row)
            if projection.private(row, meta, memo) then
                if meta.function_name then names[meta.function_name] = true end
                if meta.registry_id then names[meta.registry_id] = true end
            else
                count = count + 1
                if not latest_row then latest_row = row end
            end
        end
        if not page.has_more then break end
        local next_cursor = page.next_cursor
        if not next_cursor or next_cursor == cursor then return nil, nil, "Invalid history cursor" end
        cursor = next_cursor
    end
    if not latest_row then return nil, count, nil end
    local latest = projection.row(latest_row, config, names, memo)
    -- Only full thinking text needs the session masks, so load them only then.
    local shown = latest and latest.details and latest.details.thinking
    if shown and shown.level == "full" and shown.availability == "available" then
        local rows, _, mask_err = projection.sensitive_session(repo, session_id, config, memo)
        if not rows then return nil, nil, mask_err end
        latest = projection.row(latest_row, config, names, memo)
    end
    return latest, count, nil
end

function projection.session(session: any, memo: any?): any
    local levels = policy.current(session.config, session.config and session.config.agent_id, nil, nil)
    session.details = {}
    for _, part in ipairs(policy.PARTS) do
        session.details[part] = viewer.level(memo, part, session.config and session.config.agent_id, nil, levels[part])
    end
    session.details_revision = policy.revision(session.config)
    return session
end

-- Remove every live content copy after building the normal projection.
-- Pending approval previews are the explicit consent exception (D7).
function projection.live(value: any): any
    if not value or not consts.details_viewer_check() then return value end
    for _, part in pairs(value.details or {}) do
        part.summary, part.preview, part.masked_paths, part.has_full = NULL, NULL, {}, false
        part.text = nil
    end
    if value.metadata then
        if value.type == "function" or value.type == "delegation" then
            value.data, value.metadata.result, value.metadata.duration_ms = NULL, NULL, NULL
        end
        if value.metadata.reasoning then value.metadata.reasoning.duration_ms = NULL end
    end
    local approval = value.approval or (value.metadata and value.metadata.approval)
    if approval and approval.state ~= "pending" and approval.display then
        for _, key in ipairs({ "arguments", "cut", "numbers", "summary" }) do approval.display[key] = nil end
    end
    value.error = nil
    value.duration_ms = NULL
    return value
end

function projection.event(kind: string, row: any, config: any): any
    local meta = projection.metadata(row)
    -- Private calls have no client channel.
    if projection.private(row, meta) then return nil end
    local value = projection.row(row, config)
    if not value or not value.details then return nil end
    local payload = { type = kind, session_id = row.session_id, message_id = row.message_id,
        call_id = meta.call_id, function_name = meta.function_name,
        details = value.details, outcome = value.metadata.outcome,
        duration_ms = value.metadata.duration_ms, details_revision = value.details_revision,
        approval = value.metadata.approval }
    if kind == "function_error" and value.metadata.outcome ~= "not_approved"
        and value.details.error.availability == "available" then
        if value.details.error.level == "summary" then payload.error = "The tool failed"
        elseif value.details.error.level == "full" then
            local failure = value.metadata.result
            payload.error = type(failure) == "string" and failure or json.encode(failure)
        end
    end
    return projection.live(payload)
end

return projection

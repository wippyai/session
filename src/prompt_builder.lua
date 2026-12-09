local base64 = require("base64")
local json = require("json")
local consts = require("consts")
local contract = require("contract")
local form_index = require("form_index")
local form_meta = require("form_meta")
local answer_text = require("answer_text")
local fs = require("fs")
local hash = require("hash")
local time = require("time")
local input_metadata = require("input_metadata")
local text_clamp = require("text_clamp")
local message_order = require("message_order")
local tool_result = require("tool_result")

type BuildOptions = {
    include_contexts: boolean?,
    include_files: boolean?,
    include_context_attachments: boolean?,
    context_attachment_max_bytes: number?,
    visual_resolver: any?,
    file_resolver: any?,
    upload_repo: any?,
    now: any?,
    cache_markers: boolean?,
    input_overrides: table?,
}

type VisualRequest = {
    reference: { kind: string, opaque_id: string },
    media: { content_type: string, content_bytes: number },
}

local prompt_builder = {
    _prompt = require("prompt"),
    _context_attachments = require("context_attachments"),
    _contract = contract,
    _fs = fs,
}

local FILE_PROVIDER_CONTRACT = "wippy.session:file_provider"
local CONTENT_PROVIDER_CONTRACT = "userspace.contract:content_provider"
-- Visual references of kind "upload" are served by the uploads binding. It
-- declares context_required (upload_id), so the contract has no default
-- binding to fall back on; the uploads module opens it by name the same way.
local UPLOAD_CONTENT_PROVIDER = "userspace.uploads:content_provider"
local VISUAL_MAX_BYTES = 5 * 1024 * 1024
local CAPTURE_REPLAY_LIMIT = 3
local CAPTURE_RESOLVE_ATTEMPT_LIMIT = 6

local function file_not_expired(value)
    if value == nil then
        return true
    end
    if type(value) == "number" then
        return value > time.now():unix()
    end
    if type(value) ~= "string" or value == "" then
        return false
    end
    local ok, expires = pcall(time.parse, time.RFC3339, value)
    return ok == true and expires ~= nil and expires:unix() > time.now():unix()
end

local function upload_session_matches(upload, session_id)
    if type(upload) ~= "table" then
        return false
    end
    local metadata = type(upload.metadata) == "table" and upload.metadata or {}
    local bound_session = upload.session_id or metadata.session_id
    return bound_session == nil or bound_session == session_id
end

local function upload_not_expired(upload)
    local metadata = type(upload) == "table" and type(upload.metadata) == "table" and upload.metadata or {}
    return file_not_expired(upload and (upload.expires_at or metadata.expires_at))
end

local function resolve_file_via_contract(file_uuid)
    local definition, get_err = prompt_builder._contract.get(FILE_PROVIDER_CONTRACT)
    if get_err or not definition then
        return nil
    end
    local implementations, implementations_err = definition:implementations()
    if implementations_err or type(implementations) ~= "table" or #implementations == 0 then
        return nil
    end
    local instance, open_err = definition:open()
    if open_err or not instance then
        return nil
    end
    local ok, info, info_err = pcall(function()
        return instance:get_info({ file_uuid = file_uuid })
    end)
    if not ok or info_err or type(info) ~= "table" then
        return nil
    end
    return info
end

local function resolve_file(file_uuid, options)
    local via_contract = resolve_file_via_contract(file_uuid)
    if via_contract then
        return via_contract
    end
    local resolver = options.file_resolver or options.file_lookup
    if type(resolver) == "function" then
        local ok, upload, resolve_err = pcall(resolver, file_uuid)
        if ok and not resolve_err and type(upload) == "table" then
            return upload
        end
    end
    if type(options.upload_repo) == "table" and type(options.upload_repo.get) == "function" then
        local ok, upload, upload_err = pcall(options.upload_repo.get, file_uuid)
        if ok and not upload_err and type(upload) == "table" then
            return upload
        end
    end
    return nil
end

local function close_file(file)
    pcall(function()
        file:close()
    end)
end

local function read_exact(file, expected_bytes)
    local parts = {}
    local total = 0
    while total < expected_bytes do
        local chunk, read_err = file:read(math.min(64 * 1024, expected_bytes - total))
        if type(chunk) == "string" and #chunk > 0 then
            table.insert(parts, chunk)
            total = total + #chunk
        end
        if read_err and total < expected_bytes then
            return nil
        end
        if type(chunk) ~= "string" or #chunk == 0 then
            break
        end
    end
    if total ~= expected_bytes then
        return nil
    end
    return table.concat(parts)
end

local function authorized_file_info(file_uuid)
    if type(file_uuid) ~= "string" or file_uuid == "" then
        return nil
    end
    local definition, get_err = prompt_builder._contract.get(CONTENT_PROVIDER_CONTRACT)
    if get_err or not definition then
        return nil
    end
    local scoped, context_err = definition:with_context({
        upload_id = file_uuid,
    })
    if context_err or not scoped then
        return nil
    end
    local instance, open_err = scoped:open(UPLOAD_CONTENT_PROVIDER)
    if open_err or not instance then
        return nil
    end
    local ok, info, info_err = pcall(function()
        return instance:get_info()
    end)
    if not ok or info_err or type(info) ~= "table"
        or type(info.content_type) ~= "string"
        or info.content_type == ""
        or type(info.size) ~= "number"
        or info.size < 0
        or type(info.storage_id) ~= "string"
        or info.storage_id == ""
        or type(info.storage_path) ~= "string"
        or info.storage_path == ""
        or not file_not_expired(info.expires_at) then
        return nil
    end

    return info
end

local function authorized_visual_info(request: VisualRequest)
    if type(request) ~= "table"
        or type(request.reference) ~= "table"
        or request.reference.kind ~= "upload"
        or type(request.reference.opaque_id) ~= "string"
        or type(request.media) ~= "table"
        or type(request.media.content_bytes) ~= "number"
        or request.media.content_bytes < 1
        or request.media.content_bytes > VISUAL_MAX_BYTES
        or request.media.content_type ~= "image/png" and request.media.content_type ~= "image/webp" then
        return nil
    end

    local info = authorized_file_info(request.reference.opaque_id)
    if not info
        or info.content_type ~= request.media.content_type
        or info.size ~= request.media.content_bytes then
        return nil
    end
    return info
end

local function authorize_visual_via_contract(request: VisualRequest)
    return authorized_visual_info(request) ~= nil
end

local function resolve_visual_via_contract(request: VisualRequest)
    local info: any = authorized_visual_info(request)
    if not info then
        return nil
    end
    local storage_id = info.storage_id
    local storage_path = info.storage_path
    if type(storage_id) ~= "string" or type(storage_path) ~= "string" then
        return nil
    end

    local storage, storage_err = prompt_builder._fs.get(storage_id)
    if storage_err or not storage then
        return nil
    end
    local file, file_err = storage:open(storage_path, "r")
    if file_err or not file then
        return nil
    end
    local stat, stat_err = file:stat()
    if stat_err or type(stat) ~= "table" or stat.size ~= request.media.content_bytes then
        close_file(file)
        return nil
    end
    local data = read_exact(file, request.media.content_bytes)
    local final_stat, final_stat_err = file:stat()
    close_file(file)
    if not data or final_stat_err or type(final_stat) ~= "table"
        or final_stat.size ~= request.media.content_bytes then
        return nil
    end
    return {
        data = data,
        content_type = info.content_type,
    }
end

prompt_builder._resolve_file = resolve_file
-- Upstream accepted any file ID, and the prompt only lists files as text. A
-- bound file provider can narrow that: a declared owner must be the sender,
-- and a declared session or expiry must match.
prompt_builder._authorize_file = function(file_uuid, actor_id, session_id)
    if type(actor_id) ~= "string" or actor_id == "" then
        return false
    end
    local upload = resolve_file_via_contract(file_uuid)
    if type(upload) ~= "table" then
        return true
    end
    if upload.user_id ~= nil and upload.user_id ~= actor_id then
        return false
    end
    return upload_session_matches(upload, session_id) and upload_not_expired(upload)
end

local function resolve_prepared_file(prepared_file, actor_id, session_id)
    if type(prepared_file) ~= "table"
        or type(actor_id) ~= "string" or actor_id == ""
        or type(session_id) ~= "string" or session_id == "" then
        return nil, "prepared visual identity is invalid"
    end
    local file_uuid = prepared_file.uuid
    if type(file_uuid) ~= "string" or file_uuid == ""
        or type(prepared_file.name) ~= "string" or prepared_file.name == ""
        or type(prepared_file.mime_type) ~= "string"
        or prepared_file.mime_type ~= "image/png" and prepared_file.mime_type ~= "image/webp"
        or type(prepared_file.byte_size) ~= "number"
        or prepared_file.byte_size % 1 ~= 0
        or prepared_file.byte_size < 1
        or prepared_file.byte_size > VISUAL_MAX_BYTES
        or type(prepared_file.sha256) ~= "string"
        or #prepared_file.sha256 ~= 71
        or string.match(prepared_file.sha256, "^sha256:[a-f0-9]+$") == nil then
        return nil, "prepared visual identity is invalid"
    end
    local upload = resolve_file_via_contract(file_uuid)
    if type(upload) ~= "table" or upload.user_id ~= actor_id
        or not upload_session_matches(upload, session_id)
        or not upload_not_expired(upload) then
        return nil, "prepared visual is not owned by the session user"
    end
    local info = authorized_file_info(file_uuid)
    if not info
        or prepared_file.mime_type ~= upload.mime_type
        or prepared_file.mime_type ~= info.content_type
        or prepared_file.byte_size ~= upload.size
        or prepared_file.byte_size ~= info.size then
        return nil, "prepared visual metadata does not match the upload"
    end
    local filename = type(upload.metadata) == "table" and upload.metadata.filename or nil
    if type(filename) == "string" and filename ~= "" and filename ~= prepared_file.name then
        return nil, "prepared visual filename does not match the upload"
    end
    local visual_request: VisualRequest = {
        reference = {
            kind = "upload",
            opaque_id = file_uuid,
        },
        media = {
            content_type = prepared_file.mime_type :: string,
            content_bytes = prepared_file.byte_size :: number,
        },
    }
    local resolved = resolve_visual_via_contract(visual_request)
    if type(resolved) ~= "table"
        or type(resolved.data) ~= "string"
        or #resolved.data ~= prepared_file.byte_size
        or resolved.content_type ~= prepared_file.mime_type then
        return nil, "prepared visual content could not be resolved"
    end
    local digest, digest_err = hash.sha256(resolved.data)
    if digest_err or prepared_file.sha256 ~= "sha256:" .. tostring(digest) then
        return nil, "prepared visual hash does not match the upload"
    end
    return resolved, nil
end
function prompt_builder.validate_prepared_file(prepared_file, actor_id, session_id)
    local resolved, err = resolve_prepared_file(prepared_file, actor_id, session_id)
    return resolved ~= nil, err
end

prompt_builder._authorize_visual = authorize_visual_via_contract
prompt_builder._resolve_visual = resolve_visual_via_contract

local function capture_result_image(prepared_file, session_meta)
    local ok, resolved = pcall(resolve_prepared_file, prepared_file, session_meta.user_id, session_meta.session_id)
    if not ok or not resolved then
        return nil
    end

    local data = resolved.data
    local mime_type = resolved.content_type
    if (mime_type == "image/png" and data:sub(1, 8) == "\137PNG\r\n\026\n")
        or (mime_type == "image/webp" and data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WEBP") then
        return prompt_builder._prompt.image_base64(mime_type, base64.encode(data))
    end
    return nil
end

local function has_text(value: any): boolean
    return type(value) == "string" and value:find("%S") ~= nil
end

local function thinking_expiry_index(messages: {any}): number?
    local boundary: number? = nil
    local answered = true
    for index, msg in ipairs(messages) do
        local metadata = type(msg.metadata) == "table" and msg.metadata or {}
        if msg.type == consts.MSG_TYPE.FUNCTION or msg.type == consts.MSG_TYPE.PRIVATE_FUNCTION
            or msg.type == consts.MSG_TYPE.DELEGATION then
            if tostring(metadata.function_name) ~= "" and metadata.status then answered = false end
        elseif msg.type == consts.MSG_TYPE.ASSISTANT then
            if has_text(msg.data) then answered = true end
        -- A message that follows tool results continues that round, whose blocks providers require.
        elseif msg.type == consts.MSG_TYPE.USER and type(metadata.input) ~= "table"
            and metadata.expires_thinking == true and answered and has_text(msg.data) then
            boundary = index
        end
    end
    return boundary
end

function prompt_builder.build(messages, contexts, session_meta, options, checkpoint_prefix)
    if not messages then
        return nil, "Messages are required"
    end

    options = options or {}
    local include_contexts = options.include_contexts ~= false
    local include_files = options.include_files ~= false
    local include_context_attachments = options.include_context_attachments ~= false
    local cache_markers = options.cache_markers ~= false

    if options.input_overrides and #options.input_overrides > 0 then
        local overrides = {}
        for _, update in ipairs(options.input_overrides) do overrides[update.message_id] = update.metadata end
        local preview = {}
        for _, message in ipairs(messages) do
            local override = overrides[message.message_id]
            if override then
                local copy, metadata = {}, {}
                for key, value in pairs(message) do copy[key] = value end
                for key, value in pairs(message.metadata or {}) do metadata[key] = value end
                for key, value in pairs(override) do metadata[key] = value end
                copy.metadata = metadata
                preview[#preview + 1] = copy
            else
                preview[#preview + 1] = message
            end
        end
        messages = preview
    end
    local builder = prompt_builder._prompt.new()

    for _, msg in ipairs(messages) do
        local valid, validation_err = input_metadata.validate(msg)
        if not valid then
            return nil, "Malformed steering metadata on message " .. tostring(msg.message_id)
                .. ": " .. tostring(validation_err)
        end
    end

    local capture_results = {}
    local capture_count = 0
    local capture_resolve_attempts = 0
    local function collect_capture_results(rows)
        if not session_meta then return end
        for i = #rows, 1, -1 do
            if capture_count >= CAPTURE_REPLAY_LIMIT
                or capture_resolve_attempts >= CAPTURE_RESOLVE_ATTEMPT_LIMIT then break end
            local msg = rows[i]
            local metadata = msg.metadata or {}
            if (msg.type == consts.MSG_TYPE.FUNCTION
                    or msg.type == consts.MSG_TYPE.PRIVATE_FUNCTION
                    or msg.type == consts.MSG_TYPE.DELEGATION)
                and metadata.status == consts.FUNC_STATUS.SUCCESS
                and metadata.registry_id == "wippy.agent.tools:ui_action_capture_visual"
                and not tool_result.withdrawal_notice(metadata.stale) then
                local result = metadata.result
                if type(result) == "string" then
                    result = json.decode(result)
                end
                local prepared_file = type(result) == "table" and result.prepared_file
                if type(prepared_file) == "table" and result.status == "prepared"
                    and prepared_file.delivery == "tool_result" then
                    capture_resolve_attempts = capture_resolve_attempts + 1
                    local image = capture_result_image(prepared_file, session_meta)
                    if image then
                        local with_image = {}
                        for key, value in pairs(result) do with_image[key] = value end
                        with_image._images = { image }
                        capture_results[msg] = with_image
                        capture_count = capture_count + 1
                    end
                end
            end
        end
    end
    collect_capture_results(messages)
    if checkpoint_prefix then collect_capture_results(checkpoint_prefix) end

    if include_contexts and contexts and #contexts > 0 then
        local memory_text = "Session context memory:\n\n"
        for _, context in ipairs(contexts) do
            memory_text = memory_text .. "## " .. context.type .. "\n" .. context.text .. "\n\n"
        end
        builder:add_system(memory_text)

        if cache_markers then
            builder:add_cache_marker("context_memories")
        end
    end

    local anchored, message_ids = {}, {}
    for _, msg in ipairs(messages) do
        local input = (msg.metadata or {}).input
        if not (msg.type == consts.MSG_TYPE.USER and type(input) == "table") then
            message_ids[msg.message_id] = true
        end
    end
    for _, msg in ipairs(messages) do
        local input = (msg.metadata or {}).input
        if msg.type == consts.MSG_TYPE.USER and type(input) == "table" and input.state == "applied" then
            local anchor = input.after_message_id
            if not anchor or not message_ids[anchor] then anchor = "" end
            anchored[anchor] = anchored[anchor] or {}
            table.insert(anchored[anchor], msg)
        end
    end

    local thinking_expired: {[any]: boolean} = {}
    for index = 1, (thinking_expiry_index(messages) or 1) - 1 do
        thinking_expired[messages[index]] = true
    end

    -- A stored row renders as itself on every request. The builder merges adjacent
    -- messages of one role and drivers hoist unpositioned developer messages into
    -- the top-level instructions; either would edit what an earlier request sent.
    local function in_place(metadata: table?): table
        local copy = {}
        for key, value in pairs(metadata or {}) do copy[key] = value end
        copy.preserve_position = true
        return copy
    end

    local function replayed(msg: any, metadata: table?): table
        local copy = in_place(metadata)
        if thinking_expired[msg] then copy.thinking_blocks = nil end
        return copy
    end

    -- The calls of one response follow its assistant row, and each row holds a call
    -- and its result. All the calls render first, then all the results: providers end
    -- the assistant turn at the first result, and its thinking blocks are positioned
    -- between the calls.
    local response_calls_open = false
    local pending_results = {}
    local function flush_results()
        for _, add_result in ipairs(pending_results) do add_result() end
        pending_results = {}
    end

    local function add_message(msg, render_steering)
        local metadata: table = msg.metadata or {}
        if metadata.system_action == consts.SYSTEM_ACTIONS.ATTENTION_AVAILABILITY then return end

        local input = metadata.input
        if not render_steering and msg.type == consts.MSG_TYPE.USER and type(input) == "table" then
            return
        end

        -- nil for a form answer accepted while a turn was running: the session
        -- admits it after the turn ends (moving it to the end of the history),
        -- so it stays out until then and does not close an open tool round.
        local user_text = nil
        if msg.type == consts.MSG_TYPE.USER then
            user_text = answer_text.model_text(msg)
            if user_text == nil then return end
        end

        if msg.type ~= consts.MSG_TYPE.FUNCTION and msg.type ~= consts.MSG_TYPE.PRIVATE_FUNCTION
            and msg.type ~= consts.MSG_TYPE.DELEGATION then
            flush_results()
            response_calls_open = msg.type == consts.MSG_TYPE.ASSISTANT
        end

        if msg.type == consts.MSG_TYPE.SYSTEM then
            -- Positional system notes (turn context, lifecycle) render where they
            -- were sent; other system rows are host records for the client.
            if metadata.preserve_position == true and has_text(msg.data) then
                builder:add_system(msg.data :: string, metadata)
            end
        elseif msg.type == consts.MSG_TYPE.USER then
            local user_parts = {}
            if has_text(user_text) then
                table.insert(user_parts, prompt_builder._prompt.text(user_text :: string))
            end
            if include_context_attachments and metadata.context_attachments then
                local required, required_count, required_versions = {}, 0, {}
                for _, attachment in ipairs(metadata.context_attachments) do
                    if attachment.kind == 'wippy.attention'
                        and type(attachment.version) == 'number'
                        and attachment.version >= 1 and attachment.version <= 4
                        and attachment.version % 1 == 0 then
                        required[attachment.attachment_id] = true
                        required_versions[attachment.version] = true
                        required_count = required_count + 1
                    end
                end
                for version in pairs(required_versions) do
                    local ok, supported = pcall(prompt_builder._context_attachments.supports, 'wippy.attention', version)
                    if not ok or supported ~= true then return nil, 'REQUIRED_CONTEXT_RENDER_UNAVAILABLE' end
                end
                local render_ok, attachment_parts, diagnostics = pcall(prompt_builder._context_attachments.render,
                    metadata.context_attachments,
                    {
                        max_bytes = options.context_attachment_max_bytes,
                        session_id = session_meta and session_meta.session_id,
                        visual_resolver = options.visual_resolver or prompt_builder._resolve_visual,
                        now = options.now,
                    }
                )
                if not render_ok or type(attachment_parts) ~= 'table' then
                    return nil, 'CONTEXT_RENDER_FAILED'
                end
                if required_count > 0 then
                    if #attachment_parts == 0 then return nil, 'REQUIRED_CONTEXT_RENDER_FAILED' end
                    for _, diagnostic in ipairs(diagnostics or {}) do
                        if required[diagnostic.attachment_id] then return nil, 'REQUIRED_CONTEXT_RENDER_FAILED' end
                    end
                end
                for _, part in ipairs(attachment_parts) do
                    table.insert(user_parts, part)
                end
            end
            builder:add_message(prompt_builder._prompt.ROLE.USER, user_parts, nil, { preserve_position = true })

            if include_files and metadata.file_uuids and #metadata.file_uuids > 0 then
                local file_info = {}
                for _, file_uuid in ipairs(metadata.file_uuids) do
                    if type(file_uuid) == "string" then
                        -- Files are listed, never inlined. Image content reaches the model
                        -- only through an authorized wippy.attention.visual attachment.
                        local upload = prompt_builder._resolve_file(file_uuid, options)
                        table.insert(file_info, {
                            filename = upload and upload.metadata and upload.metadata.filename or "Unknown filename",
                            size = upload and upload.size or 0,
                            type = upload and upload.mime_type or "Unknown type",
                            uuid = file_uuid
                        })
                    end
                end

                if #file_info > 0 then
                    local files_text = "User attached the following files:\n"
                    for _, file in ipairs(file_info) do
                        files_text = files_text .. string.format(
                            "- %s (Type: %s, Size: %d bytes, ID: %s)\n",
                            file.filename, file.type, file.size, file.uuid
                        )
                    end
                    builder:add_developer(files_text, { preserve_position = true })
                end
            end

            if cache_markers and metadata.last_checkpoint then
                builder:add_cache_marker("checkpoint_" .. msg.message_id)
            end
        elseif msg.type == consts.MSG_TYPE.ASSISTANT then
            -- Always use add_assistant and let prompt library handle thinking blocks internally.
            -- A row with no text stays only for the thinking blocks of its tool round.
            if has_text(msg.data) then
                builder:add_assistant(msg.data :: string, replayed(msg, metadata))
            elseif type(metadata.thinking_blocks) == "table" and #metadata.thinking_blocks > 0 then
                builder:add_assistant("", replayed(msg, metadata))
            end
        elseif msg.type == consts.MSG_TYPE.DEVELOPER then
            if has_text(msg.data) then
                builder:add_developer(msg.data :: string, in_place(metadata))
            end
        elseif
            msg.type == consts.MSG_TYPE.FUNCTION
            or msg.type == consts.MSG_TYPE.PRIVATE_FUNCTION
            or msg.type == consts.MSG_TYPE.DELEGATION
        then
            local func_name = tostring(metadata.function_name)
            if func_name ~= "" and metadata.status then
                local args = msg.data
                if type(args) == "string" then
                    local parsed, parse_err = json.decode(args)
                    if not parse_err then
                        args = parsed
                    end
                end

                local llm_call_id = tostring(metadata.call_id or msg.message_id)
                local opts: {provider_metadata: table?}? = nil
                if type(metadata.provider_metadata) == "table" then
                    opts = { provider_metadata = metadata.provider_metadata }
                end
                builder:add_function_call(func_name, args :: string, llm_call_id, opts)

                local function add_result()
                    if metadata.status == consts.FUNC_STATUS.PENDING then
                        builder:add_function_result(func_name, "incomplete", llm_call_id)
                    elseif metadata.status == consts.FUNC_STATUS.SUCCESS or
                        metadata.status == consts.FUNC_STATUS.ERROR or
                        metadata.status == consts.FUNC_STATUS.CANCELLED then
                        -- Providers require a result for every call, including withdrawn results.
                        local notice = tool_result.withdrawal_notice(metadata.stale)
                        if notice then
                            builder:add_function_result(func_name, notice, llm_call_id, {
                                metadata = type(metadata.loaded_traits) == "table"
                                    and { loaded_traits = metadata.loaded_traits } or nil
                            })
                        else
                            local result_content = capture_results[msg] or metadata.result
                            if metadata.status == consts.FUNC_STATUS.ERROR and type(metadata.model_error_text) == "string" then
                                result_content = metadata.model_error_text
                            end
                            -- Public detail readers preserve explicit nulls for
                            -- masking. Providers keep Session 0.7.4 semantics.
                            if result_content == json.null or type(result_content) == "table" then
                                local encoded = json.encode(result_content)
                                result_content = json.decode(encoded)
                            end
                            if type(result_content) == "table" then
                                result_content = json.encode(result_content)
                            elseif result_content == nil then
                                result_content = "nil"
                            else
                                result_content = tostring(result_content)
                            end
                            builder:add_function_result(func_name, tostring(result_content), llm_call_id, {
                                is_error = metadata.status == consts.FUNC_STATUS.ERROR
                                    or metadata.status == consts.FUNC_STATUS.CANCELLED,
                                metadata = type(metadata.loaded_traits) == "table"
                                    and { loaded_traits = metadata.loaded_traits } or nil
                            })
                        end
                    end
                end
                if response_calls_open then
                    table.insert(pending_results, add_result)
                else
                    add_result()
                end
            end
        elseif msg.type == consts.MSG_TYPE.ARTIFACT then
            if has_text(msg.data) then
                builder:add_developer("Artifact: " .. msg.data, in_place(metadata))
            end
        end
    end

    local function add_anchored(anchor)
        local rows = anchored[anchor or ""]
        if rows then
            message_order.sort(rows)
            for _, row in ipairs(rows) do
                local _, render_err = add_message(row, true)
                if render_err then return render_err end
            end
            anchored[anchor or ""] = nil
        end
        return nil
    end

    -- add_message returns an error when required context cannot be rendered;
    -- the whole prompt fails closed rather than dropping that context.
    -- The restored request predates all retained steering, including applied
    -- corrections whose original anchor is no longer in the history window.
    for _, msg in ipairs(checkpoint_prefix or {}) do
        local _, render_err = add_message(msg)
        if render_err then return nil, render_err end
    end
    local anchored_err = add_anchored("")
    if anchored_err then return nil, anchored_err end
    for _, msg in ipairs(messages) do
        local metadata = msg.metadata or {}
        local input = metadata.input
        if not (msg.type == consts.MSG_TYPE.USER and type(input) == "table") then
            local _, render_err = add_message(msg)
            if render_err then return nil, render_err end
            anchored_err = add_anchored(msg.message_id)
            if anchored_err then return nil, anchored_err end
        end
    end
    flush_results()
    -- A ROLLING BREAKPOINT ON THE HISTORY TAIL.
    --
    -- The prompt is rebuilt from the message rows on every agent step, and the only
    -- markers were the context memories and the last checkpoint. Everything after the
    -- checkpoint -- every tool call and result of the current turn -- was therefore sent
    -- uncached on every step. Marking the end of the history lets a supported provider
    -- reuse the unchanged prefix on the next step. The new suffix is a cache write;
    -- changed or expired prefixes can still miss.
    --
    -- Provider mappers deduplicate and cap breakpoints while reserving a slot for the
    -- latest eligible history boundary. Providers without explicit caching ignore markers.
    if cache_markers and #messages > 0 then
        builder:add_cache_marker("history_tail")
    end

    return builder, nil
end

prompt_builder.CHECKPOINT_RESUME_NOTE = "The conversation resumed from a checkpoint. Earlier progress and task revisions "
    .. "are summarized in the session context memory above. Any original user request shown again is historical "
    .. "context, not a new turn, and may be excerpted. Use that request, the summary, and subsequent messages "
    .. "to continue the current task. Honor later corrections and do not repeat completed work."

local CHECKPOINT_REQUEST_MAX_BYTES = 6000
local CHECKPOINT_REQUEST_OMISSION = "\n\n[Middle of the original request omitted; see the checkpoint summary for the full task.]\n\n"

local function checkpoint_request_excerpt(text)
    if #text <= CHECKPOINT_REQUEST_MAX_BYTES then return text end
    -- Keep the task at the start and restrictions often placed at the end.
    -- The budget includes the omission marker, and neither cut splits UTF-8.
    local edge_bytes = math.floor((CHECKPOINT_REQUEST_MAX_BYTES - #CHECKPOINT_REQUEST_OMISSION) / 2)
    return text_clamp.head(text, edge_bytes) .. CHECKPOINT_REQUEST_OMISSION .. text_clamp.tail(text, edge_bytes)
end

local function checkpoint_agent_message(session: any, messages: any): any
    if type(session.get_context) ~= "function" then
        return nil
    end
    local checkpoint_id = session:get_context(consts.CONTEXT_KEYS.CURRENT_CHECKPOINT_ID)
    local boundary = session:get_context(consts.CONTEXT_KEYS.CURRENT_CHECKPOINT_BOUNDARY)
    if checkpoint_id and type(boundary) == "table" and boundary.checkpoint_id == checkpoint_id and boundary.exclusive == true then
        return { message_id = checkpoint_id, metadata = { source_id = boundary.source_id } }
    end
    for _, message in ipairs(messages) do
        if message.message_id == checkpoint_id then
            if message.type ~= consts.MSG_TYPE.USER and message.type ~= consts.MSG_TYPE.DEVELOPER then
                return message
            end
            return nil
        end
        if message.type ~= consts.MSG_TYPE.USER or type((message.metadata or {}).input) ~= "table" then
            return nil
        end
    end
    return nil
end

local function checkpoint_request(session, messages, anchor)
    local source_id = (anchor.metadata or {}).source_id
    if type(source_id) ~= "string" or source_id == "" then return nil, nil end
    for _, message in ipairs(messages) do
        if message.message_id == source_id then return nil, nil end
        -- A later ordinary user message starts a new turn. Steering and a form
        -- answer not admitted yet, including pending input, must not hide the
        -- request that owns this checkpoint.
        if message.type == consts.MSG_TYPE.USER and (message.metadata or {}).input == nil
            and answer_text.model_text(message) ~= nil then
            return nil, nil
        end
    end
    local request, err = session:get_message(source_id)
    if err then return nil, err end
    if not request or request.type ~= consts.MSG_TYPE.USER then return nil, nil end
    -- Keep the actual user text at user authority. Uploaded content and visual
    -- attachments before the checkpoint are represented by its summary. A form
    -- answer that started the turn stays marked and whole: an excerpt would cut
    -- its JSON record. The form size limits bound it, and admission fails a
    -- prompt that does not fit the model's window.
    local answer = type(request.metadata) == "table" and request.metadata[form_meta.ANSWER_KEY] or nil
    local data = request.data
    if type(answer) ~= "table" then data = checkpoint_request_excerpt(data) end
    return {
        message_id = request.message_id, date = request.date,
        type = consts.MSG_TYPE.USER, data = data,
        metadata = { [form_meta.ANSWER_KEY] = answer },
    }, nil
end

-- The session's form index (form identity and state survive checkpoints
-- through it, not through the free-text summary). Answers accepted during the
-- running turn are listed as pending, without their values. Returns
-- (text or nil, error).
local function forms_index_of(session: any): (string?, string?)
    if type(session.artifacts) ~= "function" then
        return nil, nil
    end
    local artifacts, err = session:artifacts():all()
    if err then
        return nil, "Failed to load forms: " .. tostring(err)
    end
    local pending = {}
    if type(session.session_id) == "string" then
        local pending_err
        pending, pending_err = form_index.pending_answers(session.session_id, artifacts)
        if not pending then
            return nil, "Failed to load pending form answers: " .. tostring(pending_err)
        end
    end
    return form_index.build(artifacts, { pending_answers = pending }), nil
end

function prompt_builder.from_session(session, options)
    if not session then
        return nil, "Session reader is required"
    end

    local messages, err = session:messages():from_checkpoint():all()
    if err then
        return nil, "Failed to load messages: " .. err
    end

    local checkpoint_prefix = {}
    local anchor = checkpoint_agent_message(session, messages)
    if anchor then
        local request, request_err = checkpoint_request(session, messages, anchor)
        if request_err then return nil, "Failed to load checkpoint request: " .. request_err end
        if request then
            table.insert(checkpoint_prefix, request)
            -- The note of the source turn stays with its request, unless the
            -- retained history already holds it.
            local note, note_err = session:get_turn_note(request.message_id)
            if note_err then return nil, "Failed to load turn note: " .. note_err end
            if note then
                local retained = false
                for _, message in ipairs(messages) do
                    if message.message_id == note.message_id then retained = true end
                end
                if not retained then table.insert(checkpoint_prefix, note) end
            end
        end
        table.insert(checkpoint_prefix, {
            message_id = "checkpoint-resume:" .. tostring(anchor.message_id),
            type = consts.MSG_TYPE.DEVELOPER,
            data = prompt_builder.CHECKPOINT_RESUME_NOTE,
            metadata = { preserve_position = true }
        })
    end

    local contexts, err = session:contexts():all()
    if err then
        return nil, "Failed to load contexts: " .. err
    end

    local index, index_err = forms_index_of(session)
    if index_err then
        return nil, index_err
    end

    local session_meta = session:state()

    local builder, build_err = prompt_builder.build(messages, contexts, session_meta, options, checkpoint_prefix)
    if not builder then
        return nil, build_err
    end
    -- After the history and its cache marker: the index changes whenever a
    -- form is asked, answered or admitted, and anywhere earlier it would make
    -- the provider re-read the cached history behind it on the next step.
    -- Positional, because drivers hoist any other developer message into the
    -- top-level instructions, which sit in front of the whole history.
    if index then
        builder:add_developer(index, { preserve_position = true })
    end
    return builder, nil
end

return prompt_builder

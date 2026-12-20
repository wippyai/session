local http = require("http")
local json = require("json")
local artifact_repo = require("artifact_repo")
local artifact_projection = require("artifact_projection")
local renderer = require("renderer")
local approval_projection = require("approval_projection")

-- Request handling of the artifact endpoints (GET /artifact/{id} and
-- GET /artifact/{id}/content) once the caller is authenticated; the
-- function entries only read the HTTP context and the actor. Both read the
-- artifact through artifact_repo.get_owned, so a missing artifact, another
-- user's artifact and an artifact whose session is gone or belongs to
-- someone else all answer the same way: 404 with one generic body. A
-- different status or body for "not yours" would tell a caller that a
-- foreign id exists, and no repository or session error text reaches the
-- client. The form state endpoints use the same owner check
-- (forms/state_service.lua).

local artifact_access = {
    -- Test seam: the tool approval read of the artifact's session.
    _approval_projection = approval_projection,
}

-- Writes the response for a get_owned error.
local function respond_refused(res: any, err: any)
    res:set_content_type(http.CONTENT.JSON)
    if artifact_repo.is_not_found(err) then
        res:set_status(http.STATUS.NOT_FOUND)
        res:write_json({ success = false, error = "Artifact not found" })
        return
    end
    res:set_status(http.STATUS.INTERNAL_ERROR)
    res:write_json({ success = false, error = "Failed to retrieve artifact" })
end

-- Headers of every content response. The content is model-authored: a
-- browser that opens the content URL as a page runs it as a sandboxed
-- document with an opaque origin and no script, never as a document of the
-- app origin, and takes the stored content type as given.
local function write_content(res: any, content_type: string, content: string)
    res:set_header("Content-Security-Policy", "sandbox")
    res:set_header("X-Content-Type-Options", "nosniff")
    res:set_content_type(content_type)
    res:set_status(http.STATUS.OK)
    res:write(content)
end

-- GET /artifact/{id}: the artifact metadata, for `user_id` (authenticated).
function artifact_access.serve_metadata(req: any, res: any, user_id: string)
    -- Get artifact ID from URL path
    local artifact_id = req:param("id")
    if not artifact_id or artifact_id == "" then
        res:set_status(http.STATUS.BAD_REQUEST)
        res:set_content_type(http.CONTENT.JSON)
        res:write_json({
            success = false,
            error = "Missing artifact ID in path"
        })
        return
    end

    -- A foreign artifact answers exactly like a missing one.
    local artifact, refused = artifact_repo.get_owned(user_id, artifact_id :: string)
    if not artifact then
        respond_refused(res, refused)
        return
    end

    -- Convert to a client-friendly format. Shared with the artifact-updated
    -- event publisher so the two representations cannot drift apart.
    local response = artifact_projection.build(artifact)

    -- Whether the artifact's session is protected by tool approval
    -- (docs/tool-approval-protocol.md section 12): the Host isolates the
    -- content of a protected session and mounts nothing before this read.
    -- A failed read fails closed, never as "not protected".
    local protection = artifact_access._approval_projection.artifact_field(artifact.session_id)
    if not protection then
        res:set_content_type(http.CONTENT.JSON)
        res:set_status(http.STATUS.INTERNAL_ERROR)
        res:write_json({ success = false, error = "Failed to retrieve artifact" })
        return
    end
    response.tool_approval = protection

    -- Return JSON metadata response
    res:set_content_type(http.CONTENT.JSON)
    res:set_status(http.STATUS.OK)
    res:write_json(response)
end

-- GET /artifact/{id}/content: the artifact content, for `user_id`
-- (authenticated).
function artifact_access.serve_content(req: any, res: any, user_id: string)
    -- Get artifact ID from URL path
    local artifact_id = req:param("id")
    if not artifact_id or artifact_id == "" then
        res:set_status(http.STATUS.BAD_REQUEST)
        res:set_content_type(http.CONTENT.JSON)
        res:write_json({
            success = false,
            error = "Missing artifact ID in path"
        })
        return
    end

    -- A foreign artifact answers exactly like a missing one: 404 with a
    -- generic body, not 403, which confirmed that the id exists.
    local artifact, refused = artifact_repo.get_owned(user_id, artifact_id :: string)
    if not artifact then
        respond_refused(res, refused)
        return
    end

    local metadata_content_type: string? = nil
    local configured_content_type = artifact.meta and artifact.meta.content_type
    if configured_content_type then
        if type(configured_content_type) ~= "string" then
            res:set_content_type(http.CONTENT.JSON)
            res:set_status(http.STATUS.INTERNAL_ERROR)
            res:write_json({
                success = false,
                error = "Invalid artifact content type"
            })
            return
        end
        metadata_content_type = configured_content_type
    end

    -- Special handling for view_ref artifacts
    if artifact.kind == "view_ref" and artifact.meta then
        local page_id = artifact.meta.page_id
        if not page_id then
            res:set_status(http.STATUS.INTERNAL_ERROR)
            res:set_content_type(http.CONTENT.JSON)
            res:write_json({
                success = false,
                error = "Invalid page reference: missing page_id"
            })
            return
        end

        -- Get the content (which contains our JSON parameters)
        local content_json, content_err = artifact_repo.get_content(artifact_id)
        if content_err then
            res:set_status(http.STATUS.INTERNAL_ERROR)
            res:set_content_type(http.CONTENT.JSON)
            res:write_json({
                success = false,
                error = "Failed to retrieve page parameters: " .. content_err
            })
            return
        end

        -- Parse the JSON parameters
        local params = {}
        if content_json and content_json ~= "" then
            local decoded, json_err = json.decode(content_json :: string)
            if json_err then
                res:set_status(http.STATUS.INTERNAL_ERROR)
                res:set_content_type(http.CONTENT.JSON)
                res:write_json({
                    success = false,
                    error = "Failed to parse parameters: " .. json_err
                })
                return
            end
            params = decoded
        end
        params.artifact_id = artifact_id

        -- Get any additional query params from current request
        local query = {}
        for name, value in pairs(req:query_params()) do
            query[name] = value
        end

        -- Render the page using all params from artifact with empty query
        local rendered_content, render_err = renderer.render(page_id, params, query)

        if render_err then
            res:set_status(http.STATUS.INTERNAL_ERROR)
            res:set_content_type(http.CONTENT.JSON)
            res:write_json({
                success = false,
                error = "Failed to render page reference: " .. render_err
            })
            return
        end

        write_content(res, metadata_content_type or "text/html", rendered_content :: string)
        return
    end

    -- For other artifact types, continue with normal content retrieval
    local content, content_err = artifact_repo.get_content(artifact_id)
    if content_err then
        res:set_status(http.STATUS.INTERNAL_ERROR)
        res:set_content_type(http.CONTENT.JSON)
        res:write_json({
            success = false,
            error = "Failed to retrieve artifact content: " .. content_err
        })
        return
    end

    write_content(res, metadata_content_type or "text/plain", content :: string)
end

return artifact_access

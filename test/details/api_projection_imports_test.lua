local test = require("test")
local registry = require("registry")
local wait_for_boot = require("wait_for_boot")

-- reader exposes message queries; writer exposes get_message_by_request_id
-- and stored message rows. session_repo returns session records, not messages.
local ROW_SOURCES: {[string]: boolean} = {
    ["wippy.session.persist:message_repo"] = true,
    ["wippy.session.persist:reader"] = true,
    ["wippy.session.persist:writer"] = true,
}
local PROJECTION = "wippy.session.details:projection"
-- Handlers that use the writer only to change a session and return a status body,
-- never message rows. A new handler that imports a row source is checked.
local WRITE_ONLY: {[string]: string} = {
    ["wippy.session.api:rename_session"] = "renames the session, returns { success }",
    ["wippy.session.api:context_staging"] = "stages Attention context, returns a status",
}

local function define_tests()
    describe("REST message row projection imports", function()
        test.before_all(function() wait_for_boot.run() end)

        it("message_row_handlers_import_projection", function()
            local entries, err = registry.find({ [".kind"] = "function.lua", [".ns"] = "wippy.session.api" })
            test.is_nil(err)
            test.not_nil(entries, "Session API handlers are registered")
            local checked: {[string]: boolean} = {}
            local count = 0
            for _, entry in ipairs(entries) do
                local handler = assert(registry.get(entry.id), "missing handler " .. entry.id)
                local imports = (handler.data or {}).imports or {}
                local reads_rows, projects_rows = false, false
                for _, id in pairs(imports) do
                    if ROW_SOURCES[id] then reads_rows = true end
                    if id == PROJECTION then projects_rows = true end
                end
                if reads_rows and not WRITE_ONLY[entry.id] then
                    checked[entry.id] = true
                    count = count + 1
                    test.is_true(projects_rows, entry.id .. " reads message rows but is missing import " .. PROJECTION)
                end
            end
            test.is_true(count > 0, "no Session API message row handlers were checked")
            test.is_true(checked["wippy.session.api:session_messages"] == true, "session_messages must be checked")
            test.is_true(checked["wippy.session.api:get_session"] == true, "get_session must be checked")
            for id in pairs(WRITE_ONLY) do
                test.not_nil(registry.get(id), "write-only handler " .. id .. " still exists")
            end
        end)
    end)
end

return test.run_cases(define_tests)

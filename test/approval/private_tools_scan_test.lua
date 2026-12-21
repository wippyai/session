local test = require("test")
local capture = require("log_capture")
local private_tools = require("private_tools")
local tool_meta = require("tool_meta")
local activation = require("activation")

-- The node scan service (private_tools_scan) runs private_tools.report_startup
-- once and then waits for its stop signal.
local function define_tests()
    describe("Private tool node scan", function()
        local saved
        before_each(function()
            saved = { find = private_tools._find, logger = private_tools._logger, now = private_tools._now,
                registry = tool_meta._registry_get, schema = tool_meta._schema,
                enforcement = activation._enforcement }
            capture.reset()
            private_tools.reset_logs()
            private_tools._logger = capture:named("session.approval.private_tools")
            private_tools._now = function() return 1000 end
            tool_meta._registry_get, tool_meta._schema = function() return nil end, function() return nil end
            activation._enforcement = function() return "enforce" end
        end)
        after_each(function()
            private_tools._find, private_tools._logger, private_tools._now = saved.find, saved.logger, saved.now
            tool_meta._registry_get, tool_meta._schema = saved.registry, saved.schema
            activation._enforcement = saved.enforcement
            private_tools.reset_logs()
            capture.reset()
        end)

        it("E04 FR-016 warns when the node scan sees zero tools", function()
            local reads = 0
            private_tools._find = function(query)
                reads = reads + 1
                test.eq(query["meta.type"], "tool")
                return {}
            end
            local conflicts, err, scanned = private_tools.report_startup()
            test.eq(reads, 1)
            test.eq(conflicts, 0)
            test.is_nil(err)
            test.eq(scanned, 0)
            test.eq(#capture.lines, 1, "an empty scan must not log a clean result")
            local line = capture.lines[1]
            test.eq(line.level, "warn")
            test.eq(line.message, "private tool scan saw no tools; check the registry.get policy of this service")
            test.eq(line.fields.scanned, 0)
            for key in pairs(line.fields) do test.eq(key, "scanned") end
        end)

        it("E03 FR-015 FR-016 a failed node scan logs one reason code, not the registry error", function()
            private_tools._find = function() return nil, "registry access denied: SECRET registry payload" end
            local conflicts, err, scanned = private_tools.report_startup()
            test.is_nil(conflicts, "a failed scan must not report zero conflicts")
            test.not_nil(err)
            test.is_nil(scanned)
            test.eq(#capture.lines, 1, "one warning, and no clean-scan line")
            local line = capture.lines[1]
            test.eq(line.level, "warn")
            test.eq(line.message, "private tool scan could not read the registry")
            test.eq(line.fields.reason, "registry_unreadable")
            test.is_nil(line.message:find("SECRET", 1, true))
            for key, value in pairs(line.fields) do
                test.is_true(key == "phase" or key == "reason", "no other field: " .. key)
                test.is_nil(tostring(value):find("SECRET", 1, true), "no raw registry error in the log")
            end
        end)

        it("S3.1 FR-016 SC-004 scans once while several agents bind", function()
            local reads = 0
            private_tools._find = function()
                reads = reads + 1
                return { { id = "private", meta = { private = true, approval = "required" } } }
            end
            local function startup_errors()
                local count = 0
                for _, line in ipairs(capture.lines) do
                    if line.level == "error" and line.fields.phase == "startup" then count = count + 1 end
                end
                return count
            end
            local conflicts, err, scanned = private_tools.report_startup()
            test.eq(conflicts, 1)
            test.is_nil(err)
            test.eq(scanned, 1)
            test.eq(reads, 1)
            test.eq(startup_errors(), 1)
            for index = 1, 3 do
                local ctx = { session_id = "scan-session-" .. index,
                    config = { agent_id = "scan-agent-" .. index },
                    agent_ctx = { get_current_traits = function() return { activation.TRAIT_ID } end } }
                local agent = { agent_options = { tool_approval = {} }, tools = {
                    private = { registry_id = "private", meta = { private = true, approval = "required" } },
                } }
                test.is_nil(activation.bind(ctx, agent).tools.private)
                test.not_nil(agent.tools.private)
                test.eq(reads, 1, "agent binding must not scan the registry")
                test.eq(startup_errors(), 1, "agent use must not repeat the startup ERROR")
            end
            test.eq(capture.lines[1].fields.tool_id, "private")
            test.eq(capture.lines[1].message, private_tools.MESSAGES[private_tools.REQUIRED])
            test.eq(capture.lines[2].message, "private tool scan completed")
            test.eq(capture.lines[2].fields.conflicts, 1)
            test.eq(capture.lines[2].fields.scanned, 1)
        end)
    end)
end

return test.run_cases(define_tests)

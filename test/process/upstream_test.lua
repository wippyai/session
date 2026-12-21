local test = require("test")
local upstream = require("upstream")

local function fixture(): (any, any)
    local events: any = {}
    local sender = upstream.new("s1", nil, nil)
    sender._send_message = function(_, topic, data)
        events[#events + 1] = { topic = topic, data = data }
        return true
    end
    return sender, events
end

local function define_tests()
    describe("existing session response protocol", function()
        local original_repo = upstream._session_repo
        after_each(function() upstream._session_repo = original_repo end)

        it("FR-007 defers response_started until an explicit flush with a fresh timestamp", function()
            local sender, events = fixture()
            local now = 100
            mock("os.time", function() return now end)
            sender:response_beginning("r1", "user1", { defer = true })
            test.eq(#events, 0)
            now = 200
            sender:flush_response("r1")
            sender:flush_response("r1")
            restore_mock("os.time")
            test.eq(#events, 1)
            test.eq(events[1].topic, "session:s1:message:r1")
            test.eq(events[1].data.type, "response_started")
            test.eq(events[1].data.message_id, "user1")
            test.eq(events[1].data.timestamp, 200)
        end)

        for _, kind in ipairs({ "content", "thinking" }) do
            it("FR-007 flushes response_started before the first " .. kind .. " update", function()
                local sender, events = fixture()
                local response = sender:response_beginning("r1", "user1", { defer = true })
                test.is_false(response.visible)
                sender:send_message_update("r1", kind, { content = "visible" })
                test.is_true(response.visible)
                sender:send_message_update("r1", kind, { content = "more" })
                test.eq(#events, 3)
                test.eq(events[1].data.type, "response_started")
                test.eq(events[2].data.type, kind)
                test.eq(events[3].data.type, kind)
            end)
        end

        it("FR-007 discards a private-only response without a start or invalidation", function()
            local sender, events = fixture()
            sender:response_beginning("private", "user1", { defer = true })
            sender:discard_response("private")
            sender:flush_response("private")
            sender:response_beginning("empty", "user1", { defer = true })
            sender:invalidate_message("empty")
            test.eq(#events, 0)
        end)

        it("FR-007 preserves immediate starts and content ordering for normal callers", function()
            local sender, events = fixture()
            sender:response_beginning("r1", "user1")
            test.eq(#events, 1)
            sender:send_message_update("r1", "content", { content = "answer" })
            test.eq(#events, 2)
            test.eq(events[1].data.type, "response_started")
            test.eq(events[2].data.type, "content")
        end)

        it("settles delayed updates as deleted and keeps private row fields out of events", function()
            local sender, events = fixture()
            upstream._session_repo = { get = function()
                return { title = "latest", meta = { secret = "private" }, config = { model = "private" } }
            end }
            test.is_true(sender:refresh_external({ title = "old", meta = {}, config = {} }))
            test.eq(events[1].data.title, "latest")
            test.is_nil(events[1].data.meta)
            test.is_nil(events[1].data.config)
            upstream._session_repo = { get = function() return nil, "Session not found" end }
            local ok, err, deleted = sender:refresh_external({ title = "old" })
            test.is_true(ok)
            test.is_nil(err)
            test.is_true(deleted)
            test.is_true(events[2].data.deleted)
        end)

        it("does not trust a deletion notification when the stored row still exists", function()
            local sender, events = fixture()
            upstream._session_repo = { get = function() return { title = "Still here" } end }
            local ok, err, deleted = sender:refresh_external({ deleted = true })
            test.is_true(ok)
            test.is_nil(err)
            test.is_nil(deleted)
            test.is_nil(events[1].data.deleted)
        end)

        it("does not publish stale values when reloading the row fails", function()
            local sender, events = fixture()
            upstream._session_repo = { get = function() return nil, "database unavailable" end }
            local ok, err = sender:refresh_external({ title = "old" })
            test.is_nil(ok)
            test.eq(err, "database unavailable")
            test.eq(#events, 0)
        end)

        it("routes delayed automatic titles through the same owner as external renames", function()
            local sender, events = fixture()
            local queued = {}
            local stored = "Manual title"
            upstream._session_repo = { get = function() return { title = stored } end }
            mock("process.registry", { lookup = function() return "owner" end })
            mock("process.send", function(_, topic, payload)
                queued[#queued + 1] = payload
                return true
            end)
            -- The generated value was computed before the manual rename. Its
            -- reader snapshot can still contain that value when it publishes.
            upstream.notify_external("s1", { title = stored })
            sender:refresh_external(queued[1])
            sender:update_session({ title = "Earlier automatic title" })
            if queued[2] then sender:refresh_external(queued[2]) end
            restore_mock("process.send")
            restore_mock("process.registry")
            test.eq(#queued, 2, "both title publishers must pass through the owner's mailbox")
            test.eq(events[#events].data.title, stored)
        end)

        it("accepts persisted title updates when the owner stops before delivery", function()
            local lookups = 0
            mock("process.registry", { lookup = function()
                lookups = lookups + 1
                if lookups == 1 then return "exited-owner" end
                return nil, errors.new({ kind = errors.NOT_FOUND, message = "name not registered" })
            end })
            mock("process.send", function() return nil, "process exited" end)
            local ok, err = upstream.notify_external("s1", { title = "Persisted" })
            restore_mock("process.send")
            restore_mock("process.registry")
            test.is_true(ok)
            test.is_nil(err)
        end)

        it("sends the updates of a session its owner's plugin does not relay also to the owner's windows", function()
            local sent = {}
            mock("process.registry", { lookup = function(name) if name == "user.owner-1" then return "owner-hub" end end })
            mock("process.send", function(pid, topic, message)
                sent[#sent + 1] = { pid = pid, topic = topic, message = message }
                return true
            end)
            local held = upstream.new("s-1", "bridge", "bridge", "owner-1")
            held:send_message_update("m-1", "content", { content = "Hello" })
            local relayed = upstream.new("s-2", "conn", "plugin")
            relayed:send_message_update("m-2", "content", { content = "Hello" })
            restore_mock("process.send")
            restore_mock("process.registry")
            local to = {}
            for _, item in ipairs(sent) do to[#to + 1] = item.pid .. " " .. item.topic end
            table.sort(to)
            test.eq(table.concat(to, ", "), "bridge session:s-1:message:m-1, owner-hub session:s-1:message:m-1, plugin session:s-2:message:m-2")
        end)

        it("sends inactive changes and deletions only to the owner's relay", function()
            local sent = {}
            mock("process.registry", { lookup = function(name)
                if name == "user.owner-1" then return "owner-hub" end
                test.eq(name, "session.s1")
                return nil
            end })
            mock("process.send", function(pid, topic, payload)
                sent[#sent + 1] = { pid = pid, topic = topic, payload = payload }
                return true
            end)
            local updated = upstream.notify_external("s1", { title = "Stale" }, "owner-1")
            local deleted = upstream.notify_external("s1", { deleted = true }, "owner-1")
            restore_mock("process.send")
            restore_mock("process.registry")

            test.is_true(updated)
            test.is_true(deleted)
            test.eq(#sent, 2)
            test.eq(sent[1].pid, "owner-hub")
            test.eq(sent[1].topic, "session:s1")
            test.eq(sent[1].payload.session_id, "s1")
            test.eq(sent[1].payload.type, "update")
            test.is_true(sent[1].payload.refresh)
            test.is_nil(sent[1].payload.title)
            test.is_true(sent[2].payload.deleted)
            test.is_nil(sent[2].payload.refresh)
        end)

        it("reports an undelivered session update to the caller", function()
            local sender = upstream.new("s1", nil, "parent-pid")
            mock("process.send", function() return nil, "delivery failed" end)
            local ok, err = sender:update_session({ status = "idle" })
            restore_mock("process.send")
            test.is_nil(ok)
            test.eq(err, "delivery failed")

            mock("process.send", function() return true end)
            local sent, send_err = sender:update_session({ status = "idle" })
            restore_mock("process.send")
            test.is_true(sent)
            test.is_nil(send_err)
        end)

        it("does not hide a delivery failure while the owner is still mounted", function()
            mock("process.registry", { lookup = function() return "live-owner" end })
            mock("process.send", function() return nil, "delivery failed" end)
            local ok, err = upstream.notify_external("s1", { title = "Persisted" })
            restore_mock("process.send")
            restore_mock("process.registry")
            test.is_nil(ok)
            test.eq(err, "delivery failed")
        end)

        it("confirms a persisted message through one correlated receipt", function()
            local sender, events = fixture()
            sender:message_received("m1", "server text", { "file1" }, { state = "pending" }, "r1")
            test.eq(#events, 1)
            test.eq(events[1].topic, "session:s1:message:m1")
            test.eq(events[1].data.type, "received")
            test.eq(events[1].data.request_id, "r1")
            test.eq(events[1].data.message_id, "m1")
            test.eq(events[1].data.text, "server text")
            test.eq(events[1].data.file_uuids[1], "file1")
            test.eq(events[1].data.input.state, "pending")
        end)

        it("preserves legacy receipts without a request ID", function()
            local sender, events = fixture()
            sender:message_received("m1", "hello")
            test.eq(events[1].data.type, "received")
            test.is_nil(events[1].data.request_id)
            test.is_nil(events[1].data.input)
        end)

        it("correlates command errors on the existing session topic", function()
            local sender, events = fixture()
            sender:command_error("r2", "STORAGE_ERROR", "write failed")
            test.eq(events[1].topic, "session:s1")
            test.eq(events[1].data.type, "error")
            test.eq(events[1].data.request_id, "r2")
            test.eq(events[1].data.code, "STORAGE_ERROR")
        end)

        it("passes only the committed approval records as extra keys of a command error", function()
            local sender, events = fixture()
            sender:command_error("r4", "approval_not_pending", "decided", {
                approval = { approval_id = "a1", state = "approved" },
                approvals = { { approval_id = "a1" } },
                grant = { grant_id = "g1" },
                secret = "dropped",
            })
            test.eq(events[1].data.approval.state, "approved")
            test.eq(events[1].data.approvals[1].approval_id, "a1")
            test.eq(events[1].data.grant.grant_id, "g1")
            test.is_nil(events[1].data.secret)
        end)

        it("confirms a command through a typed command response", function()
            local sender, events = fixture()
            sender:command_success("r3", { staged = true })
            test.eq(events[1].topic, "session:s1")
            test.eq(events[1].data.type, "command_response")
            test.eq(events[1].data.request_id, "r3")
            test.eq(events[1].data.success, true)
            test.eq(events[1].data.staged, true)
        end)

        it("uses session updates for artifact command confirmation", function()
            local sender, events = fixture()
            sender:update_session({ request_id = "artifact-request" })
            test.eq(events[1].topic, "session:s1")
            test.eq(events[1].data.type, "update")
            test.eq(events[1].data.request_id, "artifact-request")
            test.eq(events[1].data.session_id, "s1")
        end)

        it("notifies a mounted session after an external mutation", function()
            local sent = {} :: {any}
            mock("process.registry", {
                lookup = function(name)
                    test.eq(name, "session.s1")
                    return "mounted-session"
                end,
            })
            mock("process.send", function(pid, topic, payload)
                sent[#sent + 1] = { pid = pid, topic = topic, payload = payload }
                return true
            end)

            local published, publish_err = upstream.notify_external("s1", { title = "Renamed" })

            restore_mock("process.send")
            restore_mock("process.registry")
            test.is_true(published)
            test.is_nil(publish_err)
            test.eq(#sent, 1)
            test.eq(sent[1].pid, "mounted-session")
            test.eq(sent[1].topic, "session.updated")
            test.eq(sent[1].payload.title, "Renamed")
        end)

        it("does not publish an external mutation when the session is not mounted", function()
            local sends = 0
            mock("process.registry", { lookup = function() return nil end })
            mock("process.send", function() sends = sends + 1; return true end)

            local published, publish_err = upstream.notify_external("s1", { deleted = true })

            restore_mock("process.send")
            restore_mock("process.registry")
            test.is_true(published)
            test.is_nil(publish_err)
            test.eq(sends, 0)
        end)

        it("returns a registry lookup error without sending an external mutation", function()
            local sends = 0
            mock("process.registry", { lookup = function() return nil, "lookup failed" end })
            mock("process.send", function() sends = sends + 1; return true end)

            local published, publish_err = upstream.notify_external("s1", { deleted = true })

            restore_mock("process.send")
            restore_mock("process.registry")
            test.is_nil(published)
            test.eq(publish_err, "lookup failed")
            test.eq(sends, 0)
        end)
    end)
end

return test.run_cases(define_tests)

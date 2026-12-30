local test = require("test")
local consts = require("consts")
local contexts = require("context_repo")
local sessions = require("session_repo")
local messages = require("message_repo")
local uuid = require("uuid")
local time = require("time")
local security = require("security")
local store = require("store")
local boot = require("boot")

-- Messages sent while a turn runs, in a real session process. The model call
-- (waiting_fixtures) stays suspended until the test releases it, so each
-- message arrives at a known point of the turn.

local EVENT_DEADLINE = "40s"

local function define_tests()
    describe("messages sent while a turn runs", function()
        local run: any

        local function spawn(create: boolean?)
            local pid, err = process.spawn_monitored(consts.PROCESS.SESSION_ID, "app:processes", {
                session_id = run.id, user_id = run.user_id, parent_pid = process.pid(), create = create,
            })
            assert(pid, tostring(err))
            run.pid = pid
        end

        -- Returns the first message or exit `predicate(topic, payload)` accepts.
        -- Everything read is kept in run.log.
        local function wait_for(what: string, predicate: any): any
            local inbox, events, deadline = process.inbox(), process.events(), time.timer(EVENT_DEADLINE)
            while true do
                local selected = channel.select({ inbox:case_receive(), events:case_receive(),
                    deadline:channel():case_receive() })
                if not selected.ok or selected.channel == deadline:channel() then error("no " .. what) end
                local topic, payload
                if selected.channel == events then
                    topic, payload = "exit", selected.value
                else
                    local message: any = assert(selected.value)
                    topic, payload = message:topic(), message:payload():data()
                end
                if topic ~= "exit" or payload.from == run.pid then
                    table.insert(run.log, { topic = topic, payload = payload })
                    if predicate(topic, payload) then
                        deadline:stop()
                        return payload
                    end
                end
            end
        end

        local function send(text: string, request_id: string)
            assert(process.send(run.pid, consts.TOPICS.MESSAGE, { request_id = request_id, data = { text = text } }))
        end

        -- The answer to a request: its receipt or its refusal.
        local function answer_to(request_id: string): any
            return wait_for("answer to " .. request_id, function(_, payload)
                return payload.request_id == request_id
            end)
        end

        local function accepted(request_id: string): any
            local answer = answer_to(request_id)
            test.eq(answer.type, consts.UPSTREAM_TYPES.RECEIVED, tostring(answer.code) .. " " .. tostring(answer.message))
            return answer
        end

        local function model_call(): any
            return wait_for("model call", function(topic) return topic == "waiting:model" end)
        end

        local function release(parked: any, answer: string, prompt_tokens: number?)
            assert(process.send(parked.pid, "waiting:release", { answer = answer, prompt_tokens = prompt_tokens }))
        end

        local function idle()
            wait_for("idle status", function(_, payload) return payload.status == consts.STATUS.IDLE end)
        end

        -- Asserts that the texts are in the prompt in this order, once each.
        local function in_order(prompt: string, texts: {string})
            local from = 1
            for _, text in ipairs(texts) do
                local at = string.find(prompt, text, from, true)
                test.not_nil(at, text .. " is missing or out of order")
                from = (at or from) + 1
                test.is_nil(string.find(prompt, text, from, true), text .. " is in the prompt twice")
            end
        end

        local function row_with(text: string): any
            local found = nil
            local page = assert(messages.list_by_session(run.id, 100))
            for _, row in ipairs(page.messages) do
                if row.data == text then
                    test.is_nil(found, text .. " is stored twice")
                    found = row
                end
            end
            return assert(found, text .. " is not stored")
        end

        local function count(predicate: any): number
            local total = 0
            for _, entry in ipairs(run.log) do
                if predicate(entry.topic, entry.payload) then total = total + 1 end
            end
            return total
        end

        -- Lets the session finish what it accepted, and asserts that it called
        -- the model `calls` times in all.
        local function finish(calls: number)
            assert(process.send(run.pid, consts.TOPICS.FINISH_AND_EXIT, {}))
            local exit = wait_for("exit", function(topic) return topic == "exit" end)
            test.is_nil(exit.result and exit.result.error)
            run.pid = nil
            test.eq(count(function(topic) return topic == "waiting:model" end), calls, "model calls")
        end

        local function open(config: any?)
            local settings = { agent_id = "app.lifecycle:waiting_agent", model = "session-waiting-model" }
            for key, value in pairs(config or {}) do settings[key] = value end
            assert(sessions.create(run.id, run.user_id, run.context_id, "Waiting messages", "test", {}, settings))
            spawn(true)
            idle()
            send("Question one.", "request-1")
            accepted("request-1")
            return model_call()
        end

        before_each(function()
            boot.run()
            run = { id = uuid.v7(), context_id = uuid.v7(), user_id = assert(security.actor()):id(), log = {} :: {any} }
            assert(contexts.create(run.context_id, "primary", "{}"))
            local storage = assert(store.get("app.lifecycle:waiting_state"))
            assert(storage:set("parent", process.pid()))
            storage:release()
        end)

        after_each(function()
            if run.pid then process.terminate(run.pid) end
            sessions.delete(run.id)
            contexts.delete(run.context_id)
        end)

        it("answers a message sent during a running turn in the next turn", function()
            local first = open()
            send("Question two.", "request-2")
            local receipt = accepted("request-2")
            test.eq(receipt.input.state, "pending")
            test.is_true(string.find(first.prompt, "Question two.", 1, true) == nil)
            release(first, "Answer one.")
            local second = model_call()
            in_order(second.prompt, { "Question one.", "Answer one.", "Question two." })
            release(second, "Answer two.")
            idle()
            test.eq(row_with("Question two.").metadata.input.state, "applied")
            test.eq(count(function(_, payload)
                return type(payload.interaction) == "table" and payload.interaction.can_send == false
            end), 0, "the chat stays open for messages during the turn")
            finish(2)
        end)

        it("answers a message sent between the visible answer and the end of its turn", function()
            local first = open({ checkpoint_function_id = "app.lifecycle:summarize", token_checkpoint_threshold = 50000 })
            release(first, "Answer one.", 60000)
            local checkpoint = wait_for("checkpoint", function(topic) return topic == "waiting:checkpoint" end)
            test.not_nil(row_with("Answer one."))
            send("Question two.", "request-2")
            accepted("request-2")
            release(checkpoint, "")
            local second = model_call()
            in_order(second.prompt, { "Summary of the conversation.", "Question two." })
            release(second, "Answer two.")
            idle()
            finish(2)
        end)

        it("answers several messages in one turn, in the order they were sent", function()
            local first = open()
            for index, text in ipairs({ "Question two.", "Question three.", "Question four." }) do
                send(text, "request-" .. (index + 1))
                accepted("request-" .. (index + 1))
            end
            release(first, "Answer one.")
            local second = model_call()
            in_order(second.prompt, { "Question one.", "Answer one.", "Question two.", "Question three.", "Question four." })
            release(second, "Answer two.")
            idle()
            finish(2)
        end)

        it("answers a waiting message after Stop ends the turn", function()
            open()
            send("Question two.", "request-2")
            accepted("request-2")
            assert(process.send(run.pid, consts.TOPICS.STOP, { request_id = "stop" }))
            local stopped = answer_to("stop")
            test.is_false(stopped.interaction.can_send)
            local second = model_call()
            in_order(second.prompt, { "Question one.", "The user cancels the preceding turn.", "Question two." })
            release(second, "Answer two.")
            idle()
            finish(2)
        end)

        it("answers waiting messages after the session process crashed", function()
            open()
            for index, text in ipairs({ "Question two.", "Question three." }) do
                send(text, "request-" .. (index + 1))
                accepted("request-" .. (index + 1))
            end
            process.terminate(run.pid)
            wait_for("exit", function(topic) return topic == "exit" end)
            spawn()
            local second = model_call()
            in_order(second.prompt, { "Question one.", "The preceding turn is interrupted", "Question two.", "Question three." })
            release(second, "Answer two.")
            idle()
            finish(2)
        end)

        it("keeps an exact retry of a waiting message one message", function()
            local first = open()
            send("Question two.", "request-2")
            local receipt = accepted("request-2")
            send("Question two.", "request-2")
            test.eq(accepted("request-2").message_id, receipt.message_id)
            release(first, "Answer one.")
            local second = model_call()
            in_order(second.prompt, { "Question one.", "Answer one.", "Question two." })
            send("Question two.", "request-2")
            test.eq(accepted("request-2").message_id, receipt.message_id)
            release(second, "Answer two.")
            idle()
            test.eq(row_with("Question two.").message_id, receipt.message_id)
            finish(2)
        end)
    end)
end

return test.run_cases(define_tests)

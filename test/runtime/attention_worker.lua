local broker_module = require("ui_action_broker")
local availability = require("attention_availability")
local time = require("time")
local uuid = require("uuid")

local function run(args)
    local broker, attempts, retained, ids = nil, 0, false, {}
    broker = broker_module.new({
        new_id = function() return uuid.v7() end,
        now = function() return time.now():unix() end,
        format_time = function() return time.now():utc():format(time.RFC3339) end,
        monitor = function(pid) return process.monitor(pid) end,
        unmonitor = function(pid) return process.unmonitor(pid) end,
        send = function(pid, topic, payload)
            if payload.message_type == "result" then
                attempts = attempts + 1
                ids[#ids + 1] = payload.result_id
                if args.fail_first and attempts == 1 then
                    if broker then retained = next(broker.pending) ~= nil end
                    return false, "injected terminal send failure"
                end
            end
            return process.send(pid, topic, payload)
        end,
    })
    local deadline = time.after("30s")
    local inbox = process.inbox()
    while true do
        local selected = channel.select({ inbox:case_receive(), deadline:case_receive() })
        if selected.channel == deadline then return end
        local msg, data = selected.value, selected.value:payload():data()
        if msg:topic() == "stop" then return end
        if msg:topic() == "forge" then
            process.send(data.plugin, data.topic, data.payload)
            process.send(args.reply, "forged", true)
        elseif msg:topic() == "bind" then
            local runtime = broker:bind_turn({ user_id = "user", session_id = "s", session_pid = process.pid(),
                ingress_pid = args.reply, conn_pid = args.reply, host_instance_id = "host", agent_actions_enabled = true,
                attention_snapshot = { browser = true, conn_pid = args.reply, groups = data.groups } })
            process.send(args.reply, "bound", runtime)
        elseif msg:topic() == "request" then
            local ok, action_id = broker:request(args.reply, data)
            process.send(args.reply, "requested", { success = ok, action_id = action_id })
        elseif msg:topic() == "loss" then
            local binding = broker.bindings.s
            broker:force_loss("s", args.reply, data.groups)
            process.send(args.reply, "lost", { attempts = attempts, retained = retained, ids = ids,
                pending = next(broker.pending) ~= nil, note = availability.note(binding.attention_snapshot.groups) })
        elseif msg:topic() == "answer" then
            local ok, reason = broker:result(args.reply, args.reply, "s", data)
            process.send(args.reply, "answered", { success = ok, reason = reason, attempts = attempts })
        end
    end
end

return { run = run }

local plugin = require('plugin')
local consts = require('consts')
local intents = require('attention_action_intents')

-- The real Session plugin with the interruption session worker, and the
-- shutdown grace and handover wait a test asks for.
local function run(args)
    consts.PROCESS.SESSION_ID = 'app:interruption_session_worker'
    local timing = args and args.user_metadata and args.user_metadata.timing or {}
    if timing.shutdown_grace then consts.TIMEOUTS.SHUTDOWN_GRACE = timing.shutdown_grace end
    if timing.handover then consts.TIMEOUTS.SESSION_HANDOVER = timing.handover end
    if timing.attention then
        local finish = intents.finish
        intents.finish = function(self, session_id)
            local result = finish(self, session_id)
            process.send(args.user_metadata.reply_pid, 'handover:waiting', { session_id = session_id })
            return result
        end
    end
    return plugin.run(args)
end

return { run = run }

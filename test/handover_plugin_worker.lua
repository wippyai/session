local plugin = require('plugin')
local consts = require('consts')

-- The real Session plugin with the interruption session worker, and the
-- shutdown grace and handover wait a test asks for.
local function run(args)
    consts.PROCESS.SESSION_ID = 'app:interruption_session_worker'
    local timing = args and args.user_metadata and args.user_metadata.timing or {}
    if timing.shutdown_grace then consts.TIMEOUTS.SHUTDOWN_GRACE = timing.shutdown_grace end
    if timing.handover then consts.TIMEOUTS.SESSION_HANDOVER = timing.handover end
    return plugin.run(args)
end

return { run = run }

local logger = require('logger'):named('session.approval.private_tools_scan')
local private_tools = require('private_tools')

-- Node-level service: logs each registered private tool that needs approval
-- once per node start, instead of once per Session process. It then waits
-- for the stop signal, so the supervisor never restarts it in a loop.
local scan = {}
scan._startup = nil :: any

function scan.run()
    local conflicts, err, scanned = (scan._startup or private_tools.startup)()
    if err then
        logger:warn('private tool scan did not complete', { error = tostring(err) })
    elseif scanned == 0 then
        -- No visible tools usually means the service cannot read the registry.
        logger:warn('private tool scan saw no tools; check the registry.get policy of this service', { scanned = 0 })
    else
        logger:info('private tool scan completed', { conflicts = conflicts, scanned = scanned })
    end
    local events = process.events()
    while true do
        local event, ok = events:receive()
        if not ok or (type(event) == 'table' and event.kind == process.event.CANCEL) then
            return { stopped = true }
        end
    end
end

return scan

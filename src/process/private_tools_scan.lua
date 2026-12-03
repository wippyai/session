local private_tools = require('private_tools')

-- Node-level service: logs each registered private tool that needs approval
-- once per node start, instead of once per Session process. It then waits
-- for the stop signal, so the supervisor never restarts it in a loop.
local scan = {}

function scan.run()
    private_tools.report_startup()
    local events = process.events()
    while true do
        local event, ok = events:receive()
        if not ok or (type(event) == 'table' and event.kind == process.event.CANCEL) then
            return { stopped = true }
        end
    end
end

return scan

-- A logger dependency for test-only entries that load unchanged product source.
local capture = { lines = {} }

function capture:named(name)
    local sink = {}
    for _, level in ipairs({ "error", "warn", "info" }) do
        sink[level] = function(_, message, fields)
            capture.lines[#capture.lines + 1] = {
                name = name, level = level, message = message, fields = fields,
            }
        end
    end
    return sink
end

function capture.reset()
    capture.lines = {}
end

return capture

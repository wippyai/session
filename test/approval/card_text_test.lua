local test = require("test")
local json = require("json")
local card_text = require("card_text")

-- The card sentence renderer: values, escaping, masks, cuts and malformed templates.

local function render(template: string, args: any, paths: any?): string
    local text, err = card_text.render(template, args, paths)
    test.is_nil(err, err)
    return text :: string
end

local function chars(text: string): integer
    local _, count = text:gsub("[^\128-\191]", "")
    return count
end

local function define_tests()
    describe("Tool approval card sentence", function()
        it("puts the call's values into the sentence", function()
            test.eq(render("Send mail to {to}: {subject}", { to = "ana@example.com", subject = "Invoice 42" }),
                "Send mail to ana@example.com: Invoice 42")
            test.eq(render("Move {card.title} to {card.lane}", { card = { title = "Launch", lane = "Done" } }),
                "Move Launch to Done")
            test.eq(render("First file {files.0}", { files = { "a.txt", "b.txt" } }), "First file a.txt")
            test.eq(render("Plain sentence", {}), "Plain sentence")
        end)

        it("shows markup and template braces from a value literally", function()
            test.eq(render("Send {subject}", { subject = "<b>urgent</b> <script>x()</script>" }),
                "Send <b>urgent</b> <script>x()</script>")
            test.eq(render("Send {subject}", { subject = "{to} and {{x}}" }), "Send {to} and {{x}}",
                "a value is never read as a template")
            test.eq(render("Literal {{to}} and }} for {to}", { to = "ana" }), "Literal {to} and } for ana")
        end)

        it("uses the preview's escaping for invisible characters, quotes and backslashes", function()
            test.eq(render("File {name}", { name = "abc\u{202E}txt.exe" }), "File abc\\u202etxt.exe")
            test.eq(render("Say {text}", { text = "line\nnext \"q\" \\" }), "Say line\\nnext \\\"q\\\" \\\\")
        end)

        it("hides masked values and every path through a masked parent", function()
            local args = { api_key = "SECRET", auth = { token = "T0KEN", user = "ana" }, to = "ana@example.com" }
            local text = render("Call with {api_key} as {auth.user} via {auth.token} for {to}", args,
                { "/api_key", "/auth" })
            test.eq(text, "Call with [hidden: sensitive] as [hidden: sensitive] via [hidden: sensitive] for ana@example.com")
            test.is_nil((text:find("SECRET", 1, true)))
            test.is_nil((text:find("T0KEN", 1, true)))
            test.eq(render("Everything {to}", args, { "" }), "Everything [hidden: sensitive]")
        end)

        it("cuts long values at 80 characters and the sentence at 160", function()
            local long = string.rep("x", 200)
            local value = render("{body}", { body = long })
            test.eq(chars(value), 80)
            test.eq(value, string.rep("x", 79) .. "\u{2026}")
            local sentence = render("{a} {b} {c}", { a = long, b = long, c = long })
            test.eq(chars(sentence), 160)
            test.eq(sentence:sub(-3), "\u{2026}")
            local escaped = render("{v}", { v = string.rep("\u{202E}", 100) })
            test.eq(escaped, string.rep("\\u202e", 13) .. "\u{2026}", "the cut counts characters and never splits an escape")
            local wide = render("{a} {b}", { a = string.rep("\u{E0001}", 100), b = string.rep("\u{E0001}", 100) })
            test.is_true(chars(wide) <= 160)
        end)

        it("keeps exact digits and renders other shapes compactly", function()
            test.eq(render("{n} {f} {b}", { n = 9007199254740993, f = 1.5, b = false }), "9007199254740993 1.5 false")
            test.eq(render("To {to}", { to = { "a@x.com", "b@x.com", "c@x.com", "d@x.com", "e@x.com" } }),
                "To a@x.com, b@x.com, c@x.com +2 more")
            test.eq(render("Rows {rows}", { rows = { { id = 1 }, { id = 2 } } }), "Rows [2 items]")
            test.eq(render("Filter {filter}", { filter = { a = 1, b = 2 } }), "Filter {2 keys}")
            test.eq(render("Missing {nope} null {n} empty {e}", { n = json.null, e = {} }),
                "Missing (none) null (none) empty (none)")
            test.eq(render("Deep {a.b.c}", { a = "flat" }), "Deep (none)")
            local holed = json.decode('{"to":["ana@x.com",null,"bob@x.com"],"filter":{"b":null,"c":1}}')
            test.eq(render("Notify {to}", holed), "Notify ana@x.com, (none), bob@x.com", "a decoded null leaves a hole")
            test.eq(render("Notify {to}", { to = { "ana@x.com", json.null, "bob@x.com" } }),
                "Notify ana@x.com, (none), bob@x.com")
        end)

        it("lists every argument uncut, the sentence's arguments first", function()
            local body = string.rep("Dear team,\nthe \"plan\" is in C:\\share.\n", 400)
            local list = card_text.arguments(
                { subject = "Plan", to = { "ana@x.com", "bob@x.com", "eve@x.com", "warehouse@x.com" }, body = body, cc = json.null },
                nil, "Send mail to {to}: {subject}", { properties = { to = { title = "Recipients" } } })
            local names = {}
            for index, argument in ipairs(list) do names[index] = argument.name end
            test.eq(table.concat(names, ","), "to,subject,body,cc")
            test.eq(list[1].label, "Recipients")
            test.eq(list[2].label, "subject", "an argument without a title keeps its name")
            test.eq(#list[1].value, 4)
            test.eq(list[1].value[4], "warehouse@x.com")
            test.eq(list[3].value, body, "a long text keeps its lines, quotes and backslashes")
            test.is_nil(list[4].value)
            local texted = card_text.arguments({ to = "ana@x.com" }, nil, nil, '{"properties":{"to":{"title":"Recipients"}}}')
            test.eq(texted[1].label, "Recipients", "a schema kept as JSON text counts too")
        end)

        it("lists arguments with masks, exact digits and visible invisible characters", function()
            local list = card_text.arguments({
                api_key = "SECRET", auth = { token = "T0KEN", user = "ana" }, file = "abc\u{202E}txt.exe",
                id = 9007199254740993, deep = { a = { b = { c = { d = { e = { f = { g = "end" } } } } } } }, on = false,
            }, { "/api_key", "/auth/token" })
            local values = {}
            for _, argument in ipairs(list) do values[argument.name] = argument.value end
            test.eq(values.api_key, "[hidden: sensitive]")
            test.eq(values.auth.token, "[hidden: sensitive]")
            test.eq(values.auth.user, "ana")
            test.eq(values.file, "abc\\u202etxt.exe")
            test.eq(values.id, "9007199254740993")
            test.eq(values.deep.a.b.c.d.e.f.g, "end")
            test.eq(values.on, false)
        end)

        it("lists nothing for a call without arguments and one entry for arguments that are no object", function()
            test.eq(#card_text.arguments({}), 0)
            local list = card_text.arguments({ "a", "b" })
            test.eq(#list, 1)
            test.eq(list[1].label, "Arguments")
            test.eq(list[1].value[2], "b")
            test.eq(card_text.arguments({ key = "x" }, { "" })[1].value, "[hidden: sensitive]")
        end)

        it("refuses a malformed template so the card keeps its default line", function()
            for _, template in ipairs({ "Send {to", "Send to}", "Send {}", "Send {a..b}", "Send {a b}", "{a{b}}" }) do
                local text, err = card_text.render(template, { to = "x" })
                test.is_nil(text, template)
                test.not_nil(err, template)
            end
            local text, err = card_text.render(nil, {})
            test.is_nil(text)
            test.not_nil(err)
        end)
    end)
end

return test.run_cases(define_tests)

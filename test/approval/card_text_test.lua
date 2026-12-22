local test = require("test")
local json = require("json")
local card_text = require("card_text")

-- The card sentence renderer: values, escaping, masks, cuts and malformed templates.

local function render(template: string, args: any, paths: any?, names: any?): string
    local text, err = card_text.render(template, args, paths, names)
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

        it("shows the name of the object an argument refers to, else the argument and that it has no name", function()
            local args = { id = "wf-1", target = { flow = { id = "wf-2" } }, count = 7 }
            local names = { id = "Weekly invoice run", ["target.flow.id"] = "Say \"hi\" {id}", count = "Seven" }
            test.eq(render("Delete {id:name} ({id})", args, nil, names), "Delete \u{201C}Weekly invoice run\u{201D} (wf-1)")
            test.eq(render("Run {target.flow.id:name}", args, nil, names), "Run \u{201C}Say \\\"hi\\\" {id}\u{201D}")
            for _, without in ipairs({ {}, { id = "  " }, { id = 7 }, { other = "Name" } }) do
                test.eq(render("Delete {id:name}", args, nil, without), "Delete wf-1 (name not available)")
            end
            test.eq(render("Delete {id:name}", args), "Delete wf-1 (name not available)")
            test.eq(render("Delete {nope:name}", args, nil, { nope = "Invented" }), "Delete (none)",
                "a name never stands for an argument the call does not have")
            test.eq(render("Delete {id:name}", args, { "/id" }, names), "Delete [hidden: sensitive]")
            local long = render("{id:name}", args, nil, { id = string.rep("x", 200) })
            test.eq(chars(long), 82, "80 characters and the quotes")
        end)

        it("lists the arguments a sentence names", function()
            test.eq(table.concat(card_text.named_paths("Move {card.id:name} from {lane} to {lane:name}"), ","), "card.id,lane")
            test.eq(#card_text.named_paths("Delete {id}"), 0)
            test.eq(#card_text.named_paths("Delete {id:name"), 0)
            test.is_nil(card_text.render("Delete {id:title}", { id = "1" }))
            test.is_nil(card_text.render("Delete {:name}", { id = "1" }))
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

        it("names every argument with its schema title, the sentence's arguments first", function()
            local args = { subject = "Plan", to = { "ana@x.com" }, body = "Dear team", cc = json.null }
            local template = "Send mail to {to}: {subject}"
            for _, schema in ipairs({ { properties = { to = { title = "Recipients" } } },
                '{"properties":{"to":{"title":"Recipients"}}}' }) do
                local list = card_text.arguments(args, template, schema)
                local names = {}
                for index, argument in ipairs(list) do names[index] = argument.name .. "=" .. argument.label end
                test.eq(table.concat(names, ","), "to=Recipients,subject=subject,body=body,cc=cc")
            end
        end)

        it("names nothing for a call without named arguments", function()
            test.eq(#card_text.arguments({}), 0)
            test.eq(#card_text.arguments({ "a", "b" }), 0)
            test.eq(#card_text.arguments("text"), 0)
        end)

        it("escapes invisible characters and bounds oversized keys and large argument lists", function()
            local bidi_key = "note\u{202E}txt\nnext"
            local huge_key = string.rep("k", 10000)
            local args: any = {
                to = "ana@x.com",
                [bidi_key] = "x",
                [huge_key] = "y",
            }
            for i = 1, 100 do
                args[string.format("extra_%03d", i)] = i
            end
            local schema = { properties = { to = { title = "To\u{202E}Admin\nLine" } } }
            local list = card_text.arguments(args, "Send to {to}", schema)

            local first = assert(list[1]) :: any
            test.eq(first.name, "to", "template argument stays first")
            test.eq(first.label, "To\\u202eAdmin\\nLine", "schema title escapes bidi and newlines")
            test.is_true(#list <= card_text.ARG_MAX_COUNT, "argument count is capped")
            test.is_true(#(json.encode(list) or "") <= card_text.ARG_MAX_BYTES, "encoded argument list stays within budget")

            local small = card_text.arguments({ [bidi_key] = "x", [huge_key] = "y" }, nil, nil)
            local by_label = {}
            for _, item in ipairs(small) do
                test.is_true(#item.name <= 131, "oversized key name is bounded")
                test.is_true(#item.label <= 131, "oversized label is bounded")
                by_label[item.label] = item
            end
            test.not_nil(by_label["note\\u202etxt\\nnext"], "raw argument key label escapes bidi and newlines")
            test.not_nil(by_label[string.rep("k", 128) .. "\u{2026}"], "oversized key label is cut cleanly with ellipsis")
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

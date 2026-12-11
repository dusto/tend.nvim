local assert = require("tests.helpers.assert")

-- Mirrors tend/internal/collab/parse_test.go so the editor's section view
-- (ids, half-open body ranges, hashes) agrees with the daemon's parser.
describe("tend.collab.parser", function()
    --- @type tend.collab.Parser
    local Parser

    before_each(function()
        Parser = require("tend.collab.parser")
    end)

    --- @param s string
    --- @return string
    local function sha(s)
        return vim.fn.sha256(s)
    end

    describe("hashes", function()
        it("hashes a section as its lines joined by newline", function()
            assert.equal(sha("one\ntwo"), Parser.section_hash({ "one", "two" }))
            assert.equal(sha(""), Parser.section_hash({}))
        end)

        it(
            "normalizes prompt whitespace and leaves a blank prompt unhashed",
            function()
                assert.equal(
                    Parser.prompt_hash("compare the approaches"),
                    Parser.prompt_hash("  compare   the\n approaches ")
                )
                assert.equal(
                    sha("compare the approaches"),
                    Parser.prompt_hash("compare the approaches")
                )
                assert.is_nil(Parser.prompt_hash(" \n "))
            end
        )
    end)

    describe("parse_directive", function()
        it("parses an opener's attributes", function()
            local d = Parser.parse_directive("<!-- @tend id=a role=b -->")
            assert.same(
                { kind = "", attrs = { id = "a", role = "b" }, prompt = "" },
                d
            )
        end)

        it("parses content and end markers", function()
            local c = Parser.parse_directive("<!-- @tend:content id=a -->")
            assert.same(
                { kind = "content", attrs = { id = "a" }, prompt = "" },
                c
            )
            local e = Parser.parse_directive("<!--@tend:end-->")
            assert.same({ kind = "end", attrs = {}, prompt = "" }, e)
        end)

        it("parses quoted values and a trailing free-text prompt", function()
            local d = Parser.parse_directive(
                '<!-- @tend role="tech writer" Write it, well = good -->'
            )
            assert.same({
                kind = "",
                attrs = { role = "tech writer" },
                prompt = "Write it, well = good",
            }, d)
        end)

        it("merges a prompt= attribute with trailing text", function()
            local d = Parser.parse_directive(
                '<!-- @tend id=nxt prompt="Fill in" more text -->'
            )
            assert.equal("Fill in more text", d and d.prompt)
            assert.is_nil(d and d.attrs.prompt)
        end)

        it("rejects non-directive lines", function()
            assert.is_nil(Parser.parse_directive("<!-- just a comment -->"))
            assert.is_nil(Parser.parse_directive("text <!-- @tend id=a -->"))
            assert.is_nil(Parser.parse_directive("<!-- @tendency -->"))
            assert.is_nil(Parser.parse_directive("<!-- @tend:other id=a -->"))
        end)
    end)

    describe("parse", function()
        it(
            "parses headings, skipping code fences and making ids unique",
            function()
                local lines = {
                    "preamble", -- 0
                    "# Title", -- 1
                    "intro", -- 2
                    "## Design", -- 3
                    "body a", -- 4
                    "body b", -- 5
                    "## Design", -- 6
                    "```", -- 7
                    "# not a heading", -- 8
                    "```", -- 9
                    "### C# Notes ###", -- 10
                    "#hashtag is text", -- 11
                }
                local got = Parser.parse(lines)
                local want = {
                    { "sec-title", "Title", 1, 1, 2, 3 },
                    { "sec-design", "Design", 2, 3, 4, 6 },
                    { "sec-design-2", "Design", 2, 6, 7, 10 },
                    { "sec-c-notes", "C# Notes", 3, 10, 11, 12 },
                }
                assert.equal(#want, #got)
                for i, w in ipairs(want) do
                    local s = got[i]
                    assert.same({ w[1], w[2], w[3], w[4], w[5], w[6] }, {
                        s.id,
                        s.heading,
                        s.level,
                        s.header_line,
                        s.start_line,
                        s.end_line,
                    })
                    assert.equal(
                        Parser.section_hash(
                            vim.list_slice(lines, s.start_line + 1, s.end_line)
                        ),
                        s.section_hash
                    )
                end
            end
        )

        it(
            "attaches a single-line directive to the heading above it",
            function()
                local got = Parser.parse({
                    "## 5. Alternatives", -- 0
                    "<!-- @tend role=architect provider=claude Compare approaches -->", -- 1
                    "Option A", -- 2
                    "## Next", -- 3
                    '<!-- @tend id=nxt mode=direct prompt="Fill in" more text -->', -- 4
                })
                assert.equal(2, #got)
                local a = got[1]
                assert.same({
                    id = "sec-5-alternatives",
                    heading = "5. Alternatives",
                    level = 2,
                    header_line = 0,
                    start_line = 2,
                    end_line = 3,
                    role = "architect",
                    provider = "claude",
                    prompt = "Compare approaches",
                    prompt_hash = Parser.prompt_hash("Compare approaches"),
                    section_hash = sha("Option A"),
                }, a)
                local b = got[2]
                assert.same(
                    { "nxt", "direct", "Fill in more text", 5, 5, sha("") },
                    {
                        b.id,
                        b.mode,
                        b.prompt,
                        b.start_line,
                        b.end_line,
                        b.section_hash,
                    }
                )
            end
        )

        it("parses a fenced directive as its own section", function()
            local got = Parser.parse({
                "# Spec", -- 0
                "lead", -- 1
                "<!-- @tend id=sec-auth role=security provider=agy mode=direct -->", -- 2
                "> Threat-model the", -- 3
                "> login flow.", -- 4
                "<!-- @tend:content id=sec-auth -->", -- 5
                "existing", -- 6
                "## inner heading is body", -- 7
                "<!-- @tend:end id=sec-auth -->", -- 8
                "## After", -- 9
                "tail", -- 10
            })
            assert.equal(3, #got)
            assert.same(
                { "sec-spec", 1, 2 },
                { got[1].id, got[1].start_line, got[1].end_line }
            )
            local auth = got[2]
            assert.same({
                id = "sec-auth",
                heading = "Spec",
                level = 1,
                header_line = 2,
                start_line = 6,
                end_line = 8,
                role = "security",
                provider = "agy",
                mode = "direct",
                prompt = "Threat-model the\nlogin flow.",
                prompt_hash = Parser.prompt_hash(
                    "Threat-model the login flow."
                ),
                section_hash = sha("existing\n## inner heading is body"),
                fenced = true,
            }, auth)
            assert.same(
                { "sec-after", 10, 11 },
                { got[3].id, got[3].start_line, got[3].end_line }
            )
        end)

        it("runs an unterminated fence to the end of the document", function()
            local got = Parser.parse({
                "<!-- @tend id=x -->",
                "<!-- @tend:content id=x -->",
                "a",
                "b",
            })
            assert.equal(1, #got)
            assert.same(
                { "x", 2, 4 },
                { got[1].id, got[1].start_line, got[1].end_line }
            )
        end)

        it(
            "ignores fence-like lines with info strings or excess indent inside code blocks",
            function()
                local got = Parser.parse({
                    "# Doc",
                    "````markdown",
                    "````lua",
                    "# still inside code",
                    "    ````",
                    "## also still inside code",
                    "```",
                    "### shorter fence does not close",
                    "   ```` \t ",
                    "## Real Heading",
                    "body",
                })
                assert.equal(2, #got)
                assert.same(
                    { "sec-doc", "sec-real-heading" },
                    vim.tbl_map(function(s)
                        return s.id
                    end, got)
                )
            end
        )

        it(
            "ignores @tend:end inside code fences and mismatched end ids in fenced directives",
            function()
                local lines = {
                    "<!-- @tend id=sec-guide role=writer -->",
                    "> Document directives.",
                    "<!-- @tend:content id=sec-guide -->",
                    "```markdown",
                    "<!-- @tend:end id=sec-guide -->",
                    "```",
                    "<!-- @tend:end id=other -->",
                    "after example",
                    "<!-- @tend:end id=sec-guide -->",
                }
                local got = Parser.parse(lines)
                assert.equal(1, #got)
                assert.same(
                    { "sec-guide", 3, 8 },
                    { got[1].id, got[1].start_line, got[1].end_line }
                )
            end
        )
    end)

    describe("render_directive", function()
        it("renders a fenced directive block that parses back", function()
            local block = Parser.render_directive({
                id = "sec-intro",
                role = "tech writer",
                provider = "claude",
                prompt = "Tighten this\nintro",
            }, { "old text" })
            assert.same({
                '<!-- @tend id=sec-intro role="tech writer" provider=claude -->',
                "> Tighten this",
                "> intro",
                "<!-- @tend:content id=sec-intro -->",
                "old text",
                "<!-- @tend:end id=sec-intro -->",
            }, block)
            local parsed = Parser.parse(block)
            assert.same({
                "sec-intro",
                "tech writer",
                "claude",
                "Tighten this\nintro",
                4,
                5,
            }, {
                parsed[1].id,
                parsed[1].role,
                parsed[1].provider,
                parsed[1].prompt,
                parsed[1].start_line,
                parsed[1].end_line,
            })
        end)
    end)
end)

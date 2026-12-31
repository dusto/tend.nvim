local assert = require("tests.helpers.assert")

describe("tend.ui.task_form", function()
    local TaskForm = require("tend.ui.task_form")

    describe("parse", function()
        it("collects every field from a filled form", function()
            local fields = TaskForm.parse({
                "# Title",
                "Add retries",
                "",
                "# Description",
                "The client should retry",
                "on 5xx responses.",
                "",
                "# Acceptance criteria",
                "Retries up to 3 times.",
                "",
                "# Labels (comma-separated)",
                "net, resilience",
                "",
                "# Priority (0-4, blank to omit)",
                "1",
            })
            assert.equal("Add retries", fields.title)
            assert.equal(
                "The client should retry\non 5xx responses.",
                fields.description
            )
            assert.equal("Retries up to 3 times.", fields.acceptance_criteria)
            assert.same({ "net", "resilience" }, fields.labels)
            assert.equal("1", fields.priority)
        end)

        it("reports an empty title when the section is blank", function()
            local fields = TaskForm.parse(TaskForm.template())
            assert.equal("", fields.title)
            assert.same({}, fields.labels)
            assert.equal("", fields.priority)
        end)

        it("splits labels on commas and drops empty entries", function()
            local fields = TaskForm.parse({
                "# Title",
                "x",
                "# Labels (comma-separated)",
                " a ,, b ,c,",
            })
            assert.same({ "a", "b", "c" }, fields.labels)
        end)

        it(
            "ignores unknown headings and keeps section bodies trimmed",
            function()
                local fields = TaskForm.parse({
                    "# Notes (ignored)",
                    "junk",
                    "# Title",
                    "",
                    "  spaced title  ",
                    "",
                })
                assert.equal("spaced title", fields.title)
                assert.equal("", fields.description)
            end
        )
    end)

    describe("open", function()
        local handles = {}

        local function open(opts)
            local h = TaskForm.open(opts)
            table.insert(handles, h)
            return h
        end

        after_each(function()
            vim.cmd("stopinsert")
            for _, h in ipairs(handles) do
                pcall(h.cancel)
            end
            handles = {}
        end)

        it("opens a float seeded with the template", function()
            local h = open({ on_submit = function() end })
            assert.is_true(vim.api.nvim_win_is_valid(h.win))
            assert.same(
                TaskForm.template(),
                vim.api.nvim_buf_get_lines(h.buf, 0, -1, false)
            )
        end)

        it(
            "rests in normal mode so cancel/submit keys fire on first press",
            function()
                open({ on_submit = function() end })
                -- Not insert: otherwise `q` would type a literal "q" and `<Esc>`
                -- would only leave insert instead of cancelling.
                assert.equal("n", vim.api.nvim_get_mode().mode)
            end
        )

        it("submit parses the buffer, calls on_submit, and closes", function()
            local got
            local h = open({
                on_submit = function(fields)
                    got = fields
                end,
            })
            vim.api.nvim_buf_set_lines(h.buf, 0, -1, false, {
                "# Title",
                "Ship it",
                "# Priority (0-4, blank to omit)",
                "0",
            })
            h.submit()
            assert.equal("Ship it", got.title)
            assert.equal("0", got.priority)
            assert.is_false(vim.api.nvim_win_is_valid(h.win))
        end)

        it(
            "submit with no title is rejected and keeps the form open",
            function()
                local submitted = false
                local reason
                local h = open({
                    on_submit = function()
                        submitted = true
                    end,
                    on_invalid = function(r)
                        reason = r
                    end,
                })
                -- Template has a blank title.
                h.submit()
                assert.is_false(submitted)
                assert.is_not_nil(reason)
                assert.is_true(vim.api.nvim_win_is_valid(h.win))
            end
        )

        it("submit creates only; submit_delegate asks to delegate", function()
            local got = {}
            local prefill = { title = "Ship it" }
            local h = open({
                prefill = prefill,
                on_submit = function(_, submit)
                    table.insert(got, submit.delegate)
                end,
            })
            h.submit()
            h = open({
                prefill = prefill,
                on_submit = function(_, submit)
                    table.insert(got, submit.delegate)
                end,
            })
            h.submit_delegate()
            assert.same({ false, true }, got)
        end)

        it("writes the prefill into the form", function()
            local h = open({
                prefill = { title = "T", description = "a\nb" },
                on_submit = function() end,
            })
            local f =
                TaskForm.parse(vim.api.nvim_buf_get_lines(h.buf, 0, -1, false))
            assert.equal("T", f.title)
            assert.equal("a\nb", f.description)
            h.cancel()
        end)

        it("cancel closes the form and calls on_cancel", function()
            local cancelled = false
            local h = open({
                on_submit = function() end,
                on_cancel = function()
                    cancelled = true
                end,
            })
            h.cancel()
            assert.is_true(cancelled)
            assert.is_false(vim.api.nvim_win_is_valid(h.win))
        end)
    end)

    describe("prefill_from_selection", function()
        local function sel(lines, ft)
            return {
                lines = lines,
                path = "notes/scratch.lua",
                line1 = 3,
                line2 = 2 + #lines,
                filetype = ft or "lua",
            }
        end

        it("a single short line is the title only", function()
            assert.same(
                { title = "Retry on 5xx", description = "" },
                TaskForm.prefill_from_selection(sel({ "- [ ] Retry on 5xx" }))
            )
        end)

        it("strips heading/list/checkbox markers from the title", function()
            for _, line in ipairs({
                "## Retry",
                "  * Retry",
                "1. Retry",
                "- [x] Retry",
            }) do
                local p = TaskForm.prefill_from_selection(
                    sel({ "", line, "more" }, "markdown")
                )
                assert.equal("Retry", p.title)
            end
        end)

        it("truncates long titles", function()
            local p =
                TaskForm.prefill_from_selection(sel({ string.rep("x", 100) }))
            assert.equal(72, vim.fn.strchars(p.title))
            assert.is_true(vim.endswith(p.title, "…"))
            assert.is_not.equal("", p.description)
        end)

        it("fences non-markdown bodies and adds a Source footer", function()
            local p = TaskForm.prefill_from_selection(
                sel({ "local a = 1", "return a" })
            )
            assert.equal("local a = 1", p.title)
            assert.equal(
                "```lua\nlocal a = 1\nreturn a\n```\n\nSource: notes/scratch.lua:3-4",
                p.description
            )
        end)

        it(
            "leaves markdown unfenced and omits the footer when unnamed",
            function()
                local s = sel({ "# Idea", "body" }, "markdown")
                s.path = ""
                local p = TaskForm.prefill_from_selection(s)
                assert.equal("# Idea\nbody", p.description)
            end
        )

        it("the footer is ordinary, editable description text", function()
            local p =
                TaskForm.prefill_from_selection(sel({ "a", "b" }, "markdown"))
            local lines = TaskForm.template(p)
            -- Deleting the footer line in the form drops it from the field.
            local kept = vim.tbl_filter(function(l)
                return not l:find("^Source:")
            end, lines)
            assert.equal("a\nb", TaskForm.parse(kept).description)
        end)
    end)
end)

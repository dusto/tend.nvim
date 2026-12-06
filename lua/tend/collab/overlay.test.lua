local assert = require("tests.helpers.assert")

describe("tend.collab.overlay", function()
    local OverlayMod = require("tend.collab.overlay")
    local Theme = require("tend.theme")
    --- @type integer
    local bufnr

    --- @type tend.collab.OverlayKeys
    local keys = { accept = "ga", reject = "gr", diff = "gd" }

    before_each(function()
        bufnr = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {
            "# Title", -- 0
            "intro", -- 1
            "## Design", -- 2
            "body a", -- 3
            "body b", -- 4
        })
    end)

    after_each(function()
        if vim.api.nvim_buf_is_valid(bufnr) then
            vim.api.nvim_buf_delete(bufnr, { force = true })
        end
    end)

    --- Flatten a virt_line's chunks into its text.
    --- @param line tend.collab.VirtLine
    --- @return string
    local function text_of(line)
        local parts = {}
        for _, chunk in ipairs(line) do
            table.insert(parts, chunk[1])
        end
        return table.concat(parts)
    end

    --- @param ns integer
    --- @return vim.api.keyset.get_extmark_item[]
    local function marks(ns)
        return vim.api.nvim_buf_get_extmarks(
            bufnr,
            ns,
            0,
            -1,
            { details = true }
        )
    end

    --- @param overrides table|nil
    --- @return tend.collab.OverlaySection
    local function section(overrides)
        --- @type tend.collab.OverlaySection
        local s = {
            id = "sec-design",
            role = "architect",
            start_line = 3,
            end_line = 5,
            proposals = {},
            comments = {},
        }
        return vim.tbl_extend("force", s, overrides or {}) --[[@as tend.collab.OverlaySection]]
    end

    describe("status_line", function()
        it("renders role, state, and message with a state highlight", function()
            local line = OverlayMod.status_line(
                section({ state = "working", message = "drafting" })
            )
            --- @cast line -nil
            assert.equal("󱚠 [architect · working] drafting", text_of(line))
            assert.equal(Theme.HL_GROUPS.COLLAB_WORKING, line[1][2])
        end)

        it("uses the staged highlight for a staged section", function()
            local line = OverlayMod.status_line(section({ state = "staged" }))
            --- @cast line -nil
            assert.equal("󱚠 [architect · staged]", text_of(line))
            assert.equal(Theme.HL_GROUPS.COLLAB_STAGED, line[1][2])
        end)

        it("renders nothing for a section with no agent state", function()
            assert.is_nil(OverlayMod.status_line(section()))
        end)
    end)

    describe("proposal_lines", function()
        it(
            "shows a summary, compact diff lines, and the action keys",
            function()
                local lines = OverlayMod.proposal_lines({
                    proposal_id = "p1",
                    section_id = "sec-design",
                    new_text = "body A\nbody b",
                    diff = "--- a\n+++ b\n@@ -1,2 +1,2 @@\n-body a\n+body A\n body b\n",
                    summary = "capitalize",
                    status = "pending",
                }, keys)
                assert.same({
                    "󱚠 proposal · capitalize  [ga] accept · [gr] reject · [gd] diff",
                    "  -body a",
                    "  +body A",
                }, vim.tbl_map(text_of, lines))
                assert.equal(Theme.HL_GROUPS.DIFF_DELETE, lines[2][1][2])
                assert.equal(Theme.HL_GROUPS.DIFF_ADD, lines[3][1][2])
            end
        )

        it("truncates a long diff", function()
            local diff = {}
            for i = 1, OverlayMod.MAX_DIFF_LINES + 3 do
                table.insert(diff, "+line " .. i)
            end
            local lines = OverlayMod.proposal_lines({
                proposal_id = "p1",
                section_id = "s",
                new_text = "",
                diff = table.concat(diff, "\n"),
                status = "pending",
            }, keys)
            assert.equal(OverlayMod.MAX_DIFF_LINES + 2, #lines)
            assert.equal("  … 3 more", text_of(lines[#lines]))
        end)

        it("previews new_text when the proposal carries no diff", function()
            local lines = OverlayMod.proposal_lines({
                proposal_id = "p1",
                section_id = "s",
                new_text = "fresh",
                status = "pending",
            }, keys)
            assert.equal("  +fresh", text_of(lines[2]))
        end)

        it(
            "keeps real ---/+++ content lines inside diff hunks while skipping file headers",
            function()
                local lines = OverlayMod.proposal_lines({
                    proposal_id = "p1",
                    section_id = "s",
                    new_text = "***",
                    diff = "--- a/doc.md\n+++ b/doc.md\n@@ -1,2 +1,2 @@\n----\n++++\n",
                    summary = "rule",
                    status = "pending",
                }, keys)
                assert.same({
                    "󱚠 proposal · rule  [ga] accept · [gr] reject · [gd] diff",
                    "  ----",
                    "  ++++",
                }, vim.tbl_map(text_of, lines))
                assert.equal(Theme.HL_GROUPS.DIFF_DELETE, lines[2][1][2])
                assert.equal(Theme.HL_GROUPS.DIFF_ADD, lines[3][1][2])
            end
        )
    end)

    describe("comment_line", function()
        it("renders severity and body", function()
            local line = OverlayMod.comment_line({
                comment_id = "c1",
                section_id = "s",
                body = "cite the RFC",
                severity = "warning",
            })
            assert.equal("󱚠 warning: cite the RFC", text_of(line))
            assert.equal(Theme.HL_GROUPS.COLLAB_COMMENT, line[1][2])
        end)
    end)

    describe("render", function()
        it(
            "places the banner above the section body and proposals below it",
            function()
                local overlay = OverlayMod.Overlay.new(bufnr)
                overlay:render({
                    mode = "staged",
                    keys = keys,
                    sections = {
                        section({
                            state = "staged",
                            proposals = {
                                {
                                    proposal_id = "p1",
                                    section_id = "sec-design",
                                    new_text = "x",
                                    status = "pending",
                                },
                            },
                        }),
                    },
                })
                local status = marks(OverlayMod.NS_STATUS)
                local banner = vim.tbl_filter(function(m)
                    return m[4].virt_lines ~= nil
                end, status)
                assert.equal(1, #banner)
                assert.equal(3, banner[1][2])
                assert.is_true(banner[1][4].virt_lines_above)

                local props = marks(OverlayMod.NS_PROPOSALS)
                assert.equal(1, #props)
                assert.equal(4, props[1][2])
                assert.is_falsy(props[1][4].virt_lines_above)
            end
        )

        it("shows the apply mode on the first line", function()
            local overlay = OverlayMod.Overlay.new(bufnr)
            overlay:render({ mode = "direct", keys = keys, sections = {} })
            local status = marks(OverlayMod.NS_STATUS)
            assert.equal(1, #status)
            assert.equal(0, status[1][2])
            assert.equal(
                "󱚠 collab · direct",
                text_of(status[1][4].virt_text)
            )
        end)

        it("signs and lists comments under the section", function()
            local overlay = OverlayMod.Overlay.new(bufnr)
            overlay:render({
                mode = "staged",
                keys = keys,
                sections = {
                    section({
                        comments = {
                            {
                                comment_id = "c1",
                                section_id = "sec-design",
                                body = "a",
                            },
                            {
                                comment_id = "c2",
                                section_id = "sec-design",
                                body = "b",
                            },
                        },
                    }),
                },
            })
            local cm = marks(OverlayMod.NS_COMMENTS)
            assert.equal(1, #cm)
            assert.equal(2, #cm[1][4].virt_lines)
            assert.equal(OverlayMod.COMMENT_SIGN, vim.trim(cm[1][4].sign_text))
            assert.equal(Theme.HL_GROUPS.COLLAB_SIGN, cm[1][4].sign_hl_group)
        end)

        it(
            "redraws from scratch, dropping overlays no longer in the view",
            function()
                local overlay = OverlayMod.Overlay.new(bufnr)
                overlay:render({
                    mode = "staged",
                    keys = keys,
                    sections = { section({ state = "working" }) },
                })
                overlay:render({
                    mode = "staged",
                    keys = keys,
                    sections = { section() },
                })
                local banners = vim.tbl_filter(function(m)
                    return m[4].virt_lines ~= nil
                end, marks(OverlayMod.NS_STATUS))
                assert.equal(0, #banners)
            end
        )

        it(
            "anchors an empty section at end of buffer without erroring",
            function()
                local overlay = OverlayMod.Overlay.new(bufnr)
                assert.has_no_errors(function()
                    overlay:render({
                        mode = "staged",
                        keys = keys,
                        sections = {
                            section({
                                start_line = 5,
                                end_line = 5,
                                state = "working",
                                comments = {
                                    {
                                        comment_id = "c",
                                        section_id = "s",
                                        body = "x",
                                    },
                                },
                            }),
                        },
                    })
                end)
                assert.equal(1, #marks(OverlayMod.NS_COMMENTS))
            end
        )

        it("clears every overlay namespace", function()
            local overlay = OverlayMod.Overlay.new(bufnr)
            overlay:render({
                mode = "staged",
                keys = keys,
                sections = { section({ state = "working" }) },
            })
            overlay:flash(3, 5, 1000)
            overlay:clear()
            for _, ns in ipairs({
                OverlayMod.NS_STATUS,
                OverlayMod.NS_PROPOSALS,
                OverlayMod.NS_COMMENTS,
                OverlayMod.NS_ATTRIBUTION,
            }) do
                assert.equal(0, #marks(ns))
            end
        end)
    end)

    describe("flash", function()
        it("highlights the applied section's lines", function()
            local overlay = OverlayMod.Overlay.new(bufnr)
            overlay:flash(3, 5, 1000)
            local m = marks(OverlayMod.NS_ATTRIBUTION)
            assert.equal(1, #m)
            assert.same({ 3, 5 }, { m[1][2], m[1][4].end_row })
            assert.equal(Theme.HL_GROUPS.COLLAB_DIRECT, m[1][4].hl_group)
        end)
    end)
end)

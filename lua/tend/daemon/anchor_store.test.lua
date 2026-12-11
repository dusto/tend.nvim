local assert = require("tests.helpers.assert")

describe("tend.daemon.anchor_store", function()
    local AnchorStoreMod = require("tend.daemon.anchor_store")
    local scratch = {}

    local function make_buffer(lines)
        local bufnr = vim.api.nvim_create_buf(false, true)
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
        table.insert(scratch, bufnr)
        return bufnr
    end

    after_each(function()
        for _, b in ipairs(scratch) do
            if vim.api.nvim_buf_is_valid(b) then
                vim.api.nvim_buf_delete(b, { force = true })
            end
        end
        scratch = {}
    end)

    describe("set/get", function()
        it("returns the anchored range and its section hash", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "b", "c", "d" })
            local range = store:set(buf, "s1", 1, 3)
            --- @cast range -nil
            assert.equal(1, range.start_line)
            assert.equal(3, range.end_line)
            assert.equal(vim.fn.sha256("b\nc"), range.section_hash)

            local live = store:get(buf, "s1")
            --- @cast live -nil
            assert.equal(1, live.start_line)
            assert.equal(3, live.end_line)
            assert.equal("b\nc", live.content)
            assert.equal(vim.fn.sha256("b\nc"), live.section_hash)
        end)

        it("places the extmark in the shared tend_collab_anchors ns", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "b" })
            store:set(buf, "s1", 0, 1)
            local ns = vim.api.nvim_create_namespace("tend_collab_anchors")
            assert.equal(ns, AnchorStoreMod.NAMESPACE)
            local marks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, {})
            assert.equal(1, #marks)
        end)

        it("re-setting an anchor moves it rather than adding a mark", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "b", "c" })
            store:set(buf, "s1", 0, 1)
            store:set(buf, "s1", 1, 3)
            local marks = vim.api.nvim_buf_get_extmarks(
                buf,
                AnchorStoreMod.NAMESPACE,
                0,
                -1,
                {}
            )
            assert.equal(1, #marks)
            local live = store:get(buf, "s1")
            --- @cast live -nil
            assert.equal("b\nc", live.content)
        end)

        it("returns nil for an unknown anchor", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a" })
            assert.is_nil(store:get(buf, "nope"))
        end)

        it("returns nil once the buffer is gone", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "b" })
            store:set(buf, "s1", 0, 1)
            vim.api.nvim_buf_delete(buf, { force = true })
            assert.is_nil(store:get(buf, "s1"))
        end)

        it("isolates anchors between store instances", function()
            local one = AnchorStoreMod.AnchorStore.new()
            local two = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "b" })
            one:set(buf, "s1", 0, 1)
            assert.is_nil(two:get(buf, "s1"))
        end)
    end)

    describe("line tracking", function()
        it("shifts down when lines are inserted above the anchor", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "b", "c", "d" })
            store:set(buf, "s1", 2, 4)
            vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "x", "y" })
            local live = store:get(buf, "s1")
            --- @cast live -nil
            assert.equal(4, live.start_line)
            assert.equal(6, live.end_line)
            assert.equal("c\nd", live.content)
        end)

        it("shifts up when lines are deleted above the anchor", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "b", "c", "d" })
            store:set(buf, "s1", 2, 3)
            vim.api.nvim_buf_set_lines(buf, 0, 2, false, {})
            local live = store:get(buf, "s1")
            --- @cast live -nil
            assert.equal(0, live.start_line)
            assert.equal(1, live.end_line)
            assert.equal("c", live.content)
        end)
    end)

    describe("adjacent lines", function()
        it("does not absorb a line inserted directly below", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "b", "c" })
            store:set(buf, "s1", 0, 2)
            vim.api.nvim_buf_set_lines(buf, 2, 2, false, { "below" })
            local live = store:get(buf, "s1")
            --- @cast live -nil
            assert.equal(2, live.end_line)
            assert.equal("a\nb", live.content)
        end)

        it("does not absorb a line appended after an EOF anchor", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "b" })
            store:set(buf, "eof", 1, 2)
            vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "tail" })
            local live = store:get(buf, "eof")
            --- @cast live -nil
            assert.equal(2, live.end_line)
            assert.equal("b", live.content)
        end)

        it("grows when a line is opened inside its last line", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "b", "c" })
            store:set(buf, "s1", 0, 2)
            -- `o` on line "b": a newline at the end of the section's last line.
            vim.api.nvim_buf_set_text(buf, 1, 1, 1, 1, { "", "new" })
            local live = store:get(buf, "s1")
            --- @cast live -nil
            assert.equal(3, live.end_line)
            assert.equal("a\nb\nnew", live.content)
        end)
    end)

    describe("EOF anchors", function()
        it("anchors through the last line without error", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "b", "c" })
            local range
            assert.has_no_errors(function()
                range = store:set(buf, "eof", 1, 3)
            end)
            assert.equal(3, range.end_line)
            local live = store:get(buf, "eof")
            --- @cast live -nil
            assert.equal("b\nc", live.content)
            assert.equal(3, live.end_line)
        end)

        it("clamps an end past EOF to the line count", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "b" })
            local range
            assert.has_no_errors(function()
                range = store:set(buf, "eof", 0, 10)
            end)
            assert.equal(2, range.end_line)
            assert.equal(vim.fn.sha256("a\nb"), range.section_hash)
        end)

        it("anchors a single-line buffer end to end", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "only" })
            local range = store:set(buf, "eof", 0, 1)
            --- @cast range -nil
            assert.equal(vim.fn.sha256("only"), range.section_hash)
        end)
    end)

    describe("collapsed anchors", function()
        it(
            "invalidates a single blank-line anchor whose line was replaced",
            function()
                local store = AnchorStoreMod.AnchorStore.new()
                local buf = make_buffer({ "a", "", "c" })
                local range = store:set(buf, "s1", 1, 2)
                --- @cast range -nil
                assert.equal(vim.fn.sha256(""), range.section_hash)
                -- Replacing the only line collapses the extmark; its empty
                -- span would otherwise still hash as sha256("").
                vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "typed" })
                assert.is_nil(store:get(buf, "s1"))
                assert.same({}, store:list(buf))
            end
        )

        it("keeps an originally empty anchor valid", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "b" })
            store:set(buf, "s1", 1, 1)
            local live = store:get(buf, "s1")
            --- @cast live -nil
            assert.equal(1, live.start_line)
            assert.equal(1, live.end_line)
            assert.equal(vim.fn.sha256(""), live.section_hash)
        end)

        it("re-setting a collapsed anchor makes it valid again", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "", "c" })
            store:set(buf, "s1", 1, 2)
            vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "typed" })
            store:set(buf, "s1", 1, 2)
            local live = store:get(buf, "s1")
            --- @cast live -nil
            assert.equal(vim.fn.sha256("typed"), live.section_hash)
        end)
    end)

    describe("section_hash", function()
        it("changes when a line inside the anchor changes", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "b", "c", "d", "e" })
            local range = store:set(buf, "s1", 1, 4)
            --- @cast range -nil
            vim.api.nvim_buf_set_lines(buf, 2, 3, false, { "C" })
            local live = store:get(buf, "s1")
            --- @cast live -nil
            assert.are_not.equal(range.section_hash, live.section_hash)
            assert.equal(vim.fn.sha256("b\nC\nd"), live.section_hash)
        end)

        it("changes on a charwise edit to the anchor's first line", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "bb", "c" })
            store:set(buf, "s1", 1, 2)
            vim.api.nvim_buf_set_text(buf, 1, 0, 1, 1, { "X" })
            local live = store:get(buf, "s1")
            --- @cast live -nil
            assert.equal(1, live.start_line)
            assert.equal(2, live.end_line)
            assert.equal(vim.fn.sha256("Xb"), live.section_hash)
        end)

        it("is unchanged when lines outside the anchor change", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "b", "c", "d" })
            local range = store:set(buf, "s1", 1, 3)
            --- @cast range -nil
            vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "A", "A2" })
            vim.api.nvim_buf_set_lines(buf, -2, -1, false, { "D" })
            local live = store:get(buf, "s1")
            --- @cast live -nil
            assert.equal(range.section_hash, live.section_hash)
        end)
    end)

    describe("delete/clear/list", function()
        it("delete removes one anchor and its extmark", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "b" })
            store:set(buf, "s1", 0, 1)
            store:set(buf, "s2", 1, 2)
            store:delete(buf, "s1")
            assert.is_nil(store:get(buf, "s1"))
            assert.is_not_nil(store:get(buf, "s2"))
            local marks = vim.api.nvim_buf_get_extmarks(
                buf,
                AnchorStoreMod.NAMESPACE,
                0,
                -1,
                {}
            )
            assert.equal(1, #marks)
        end)

        it("clear removes every anchor in the buffer only", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "b" })
            local other = make_buffer({ "x" })
            store:set(buf, "s1", 0, 1)
            store:set(buf, "s2", 1, 2)
            store:set(other, "o1", 0, 1)
            store:clear(buf)
            assert.same({}, store:list(buf))
            assert.is_not_nil(store:get(other, "o1"))
        end)

        it("list returns live ranges and hashes sorted by start", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local buf = make_buffer({ "a", "b", "c" })
            store:set(buf, "late", 2, 3)
            store:set(buf, "early", 0, 1)
            vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "top" })
            local anchors = store:list(buf)
            assert.equal(2, #anchors)
            assert.equal("early", anchors[1].anchor_id)
            assert.equal(1, anchors[1].start_line)
            assert.equal(vim.fn.sha256("a"), anchors[1].section_hash)
            assert.equal("late", anchors[2].anchor_id)
            assert.equal(3, anchors[2].start_line)
            assert.equal(vim.fn.sha256("c"), anchors[2].section_hash)
        end)
    end)
end)

local assert = require("tests.helpers.assert")

describe("tend.daemon.file_provider", function()
    local FileProviderMod = require("tend.daemon.file_provider")
    local scratch = {}
    local tempfiles = {}
    --- @type TestSpy[]
    local spies = {}

    local function make_file_buffer(lines)
        local path = vim.fn.tempname() .. ".lua"
        local bufnr = vim.fn.bufadd(path)
        vim.fn.bufload(bufnr)
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines or {})
        table.insert(scratch, bufnr)
        return bufnr, require("tend.uri").from_bufnr(bufnr)
    end

    local function write_temp(bytes)
        local path = vim.fn.tempname()
        local f = io.open(path, "wb")
        if not f then
            error("write_temp: could not open " .. path)
        end
        f:write(bytes)
        f:close()
        table.insert(tempfiles, path)
        return path
    end

    after_each(function()
        -- Revert spies first so a failed assertion never leaks a wrapped API.
        for _, s in ipairs(spies) do
            s:revert()
        end
        spies = {}
        for _, b in ipairs(scratch) do
            if vim.api.nvim_buf_is_valid(b) then
                vim.api.nvim_buf_delete(b, { force = true })
            end
        end
        for _, p in ipairs(tempfiles) do
            os.remove(p)
        end
        scratch = {}
        tempfiles = {}
    end)

    describe("read_buffer", function()
        it(
            "returns live content and a changedtick for an open buffer",
            function()
                local prov = FileProviderMod.FileProvider.new()
                local buf, uri = make_file_buffer({ "a", "b" })
                local res = prov:read_buffer(uri)
                assert.is_true(res.open)
                assert.equal("a\nb\n", res.content)
                assert.equal(
                    vim.api.nvim_buf_get_changedtick(buf),
                    res.base.changedtick
                )
                assert.is_nil(res.base.content_hash)
            end
        )

        it("returns disk bytes and a content hash for a closed file", function()
            local prov = FileProviderMod.FileProvider.new()
            local path = write_temp("hello world\n")
            local res = prov:read_buffer(require("tend.uri").from_fname(path))
            assert.is_false(res.open)
            assert.equal("hello world\n", res.content)
            assert.equal(vim.fn.sha256("hello world\n"), res.base.content_hash)
        end)

        it(
            "reports open=false with empty content for an absent file",
            function()
                local prov = FileProviderMod.FileProvider.new()
                local res = prov:read_buffer("file:///no/such/file/xyz.lua")
                assert.is_false(res.open)
                assert.equal("", res.content)
            end
        )
    end)

    describe("write_buffer", function()
        it("replaces an open buffer and returns the new changedtick", function()
            local prov = FileProviderMod.FileProvider.new()
            local buf, uri = make_file_buffer({ "old" })
            local tick = vim.api.nvim_buf_get_changedtick(buf)
            local res, err = prov:write_buffer(uri, "new\nlines\n", {
                changedtick = tick,
            })
            --- @cast res -nil
            assert.is_nil(err)
            assert.same(
                { "new", "lines" },
                vim.api.nvim_buf_get_lines(buf, 0, -1, false)
            )
            assert.equal(
                vim.api.nvim_buf_get_changedtick(buf),
                res.base.changedtick
            )
        end)

        it("preserves a missing trailing newline via eol", function()
            local prov = FileProviderMod.FileProvider.new()
            local buf, uri = make_file_buffer({ "old" })
            local tick = vim.api.nvim_buf_get_changedtick(buf)
            prov:write_buffer(uri, "no-eol", { changedtick = tick })
            assert.is_false(vim.bo[buf].eol)
            assert.same(
                { "no-eol" },
                vim.api.nvim_buf_get_lines(buf, 0, -1, false)
            )
        end)

        it("refuses the write on a changedtick conflict", function()
            local prov = FileProviderMod.FileProvider.new()
            local buf, uri = make_file_buffer({ "old" })
            local stale = vim.api.nvim_buf_get_changedtick(buf) - 1
            local res, err = prov:write_buffer(uri, "new\n", {
                changedtick = stale,
            })
            assert.is_nil(res)
            assert.is_not_nil(err)
            -- The buffer is untouched.
            assert.same(
                { "old" },
                vim.api.nvim_buf_get_lines(buf, 0, -1, false)
            )
        end)

        it("refuses the write when the buffer is not open", function()
            local prov = FileProviderMod.FileProvider.new()
            local res, err = prov:write_buffer(
                "file:///no/such/open/buffer.lua",
                "x\n",
                { changedtick = 1 }
            )
            assert.is_nil(res)
            assert.is_not_nil(err)
        end)
    end)

    describe("patch_buffer", function()
        local AnchorStoreMod = require("tend.daemon.anchor_store")

        local function lines_of(buf)
            return vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        end

        it("exposes an injected anchor store", function()
            local store = AnchorStoreMod.AnchorStore.new()
            local prov = FileProviderMod.FileProvider.new({ anchors = store })
            assert.equal(store, prov.anchors)
        end)

        it("creates its own anchor store by default", function()
            local prov = FileProviderMod.FileProvider.new()
            assert.is_not_nil(prov.anchors)
            local other = FileProviderMod.FileProvider.new()
            -- Identity, not deep equality: two empty stores are deep-equal.
            assert.is_false(rawequal(prov.anchors, other.anchors))
        end)

        --- Assert a structured ErrConflict (tend/api/errors.go: 1002 with
        --- ConflictData { uri }).
        --- @param err tend.rpc.Error|nil
        --- @param uri string
        local function assert_conflict(err, uri)
            --- @cast err -nil
            assert.equal(1002, err.code)
            assert.same({ uri = uri }, err.data)
        end

        --- @param err tend.rpc.Error|nil
        local function assert_invalid_params(err)
            --- @cast err -nil
            assert.equal(-32602, err.code)
        end

        it("refuses with ErrConflict when the buffer is not open", function()
            local prov = FileProviderMod.FileProvider.new()
            local uri = "file:///no/such/open/buffer.lua"
            local res, err = prov:patch_buffer({
                uri = uri,
                anchor_id = "s1",
                base_section_hash = "x",
                new_text = "y",
            })
            assert.is_nil(res)
            --- @cast err -nil
            assert.equal("patch_buffer: buffer is not open", err.message)
            assert_conflict(err, uri)
        end)

        it("rejects a request with neither anchor_id nor edits", function()
            local prov = FileProviderMod.FileProvider.new()
            local _, uri = make_file_buffer({ "a" })
            local res, err = prov:patch_buffer({ uri = uri, edits = {} })
            assert.is_nil(res)
            assert_invalid_params(err)
        end)

        it("rejects a mixed anchor + edits request without mutating", function()
            local prov = FileProviderMod.FileProvider.new()
            local buf, uri = make_file_buffer({ "abc", "def" })
            local range = prov.anchors:set(buf, "s1", 1, 2)
            --- @cast range -nil
            local res, err = prov:patch_buffer({
                uri = uri,
                anchor_id = "s1",
                base_section_hash = range.section_hash,
                new_text = "X",
                base = {
                    changedtick = vim.api.nvim_buf_get_changedtick(buf),
                },
                edits = {
                    {
                        range = {
                            start = { line = 0, byte_col = 0 },
                            ["end"] = { line = 0, byte_col = 1 },
                        },
                        new_text = "Y",
                    },
                },
            })
            assert.is_nil(res)
            assert_invalid_params(err)
            assert.same({ "abc", "def" }, lines_of(buf))
        end)

        describe("anchor mode", function()
            it("replaces only the anchored section", function()
                local prov = FileProviderMod.FileProvider.new()
                local buf, uri = make_file_buffer({ "a", "b", "c", "d" })
                local range = prov.anchors:set(buf, "s1", 1, 3)
                --- @cast range -nil
                local res, err = prov:patch_buffer({
                    uri = uri,
                    anchor_id = "s1",
                    base_section_hash = range.section_hash,
                    new_text = "B1\nB2\nB3",
                })
                --- @cast res -nil
                assert.is_nil(err)
                assert.same({ "a", "B1", "B2", "B3", "d" }, lines_of(buf))
                assert.equal(
                    vim.api.nvim_buf_get_changedtick(buf),
                    res.base.changedtick
                )
                assert.equal(vim.fn.sha256("B1\nB2\nB3"), res.section_hash)
            end)

            it(
                "succeeds after changedtick advances outside the anchor",
                function()
                    local prov = FileProviderMod.FileProvider.new()
                    local buf, uri = make_file_buffer({ "a", "b", "c", "d" })
                    local range = prov.anchors:set(buf, "s1", 1, 3)
                    --- @cast range -nil
                    local tick = vim.api.nvim_buf_get_changedtick(buf)
                    -- Edits above and below the section move the whole-buffer tick.
                    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { "A", "A2" })
                    vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "tail" })
                    assert.is_true(vim.api.nvim_buf_get_changedtick(buf) > tick)

                    local res, err = prov:patch_buffer({
                        uri = uri,
                        anchor_id = "s1",
                        base_section_hash = range.section_hash,
                        new_text = "X",
                        base = { changedtick = tick },
                    })
                    assert.is_nil(err)
                    assert.is_not_nil(res)
                    assert.same({ "A", "A2", "X", "d", "tail" }, lines_of(buf))
                end
            )

            it("conflicts when a line inside the anchor was edited", function()
                local prov = FileProviderMod.FileProvider.new()
                local buf, uri = make_file_buffer({ "a", "b", "c", "d" })
                local range = prov.anchors:set(buf, "s1", 1, 3)
                --- @cast range -nil
                vim.api.nvim_buf_set_text(buf, 2, 0, 2, 1, { "C" })
                local res, err = prov:patch_buffer({
                    uri = uri,
                    anchor_id = "s1",
                    base_section_hash = range.section_hash,
                    new_text = "X",
                })
                assert.is_nil(res)
                --- @cast err -nil
                assert.equal("patch_buffer: section hash mismatch", err.message)
                assert_conflict(err, uri)
                assert.same({ "a", "b", "C", "d" }, lines_of(buf))
            end)

            for _, case in ipairs({
                { name = "omitted", hash = nil },
                { name = "empty", hash = "" },
            }) do
                it(
                    "applies to the live anchor when base_section_hash is "
                        .. case.name,
                    function()
                        local prov = FileProviderMod.FileProvider.new()
                        local buf, uri = make_file_buffer({ "a", "b" })
                        prov.anchors:set(buf, "s1", 0, 1)
                        -- The section moved on; without a cited hash the
                        -- patch still targets the live anchor.
                        vim.api.nvim_buf_set_text(buf, 0, 0, 0, 1, { "A" })
                        local res, err = prov:patch_buffer({
                            uri = uri,
                            anchor_id = "s1",
                            base_section_hash = case.hash,
                            new_text = "X",
                        })
                        --- @cast res -nil
                        assert.is_nil(err)
                        assert.same({ "X", "b" }, lines_of(buf))
                        assert.equal(vim.fn.sha256("X"), res.section_hash)
                    end
                )
            end

            it("conflicts on an unknown anchor", function()
                local prov = FileProviderMod.FileProvider.new()
                local buf, uri = make_file_buffer({ "a" })
                local res, err = prov:patch_buffer({
                    uri = uri,
                    anchor_id = "nope",
                    base_section_hash = "x",
                    new_text = "y",
                })
                assert.is_nil(res)
                --- @cast err -nil
                assert.equal("patch_buffer: unknown anchor", err.message)
                assert_conflict(err, uri)
                assert.same({ "a" }, lines_of(buf))
            end)

            it(
                "conflicts when a single blank-line anchor was replaced",
                function()
                    local prov = FileProviderMod.FileProvider.new()
                    local buf, uri = make_file_buffer({ "a", "", "c" })
                    local range = prov.anchors:set(buf, "s1", 1, 2)
                    --- @cast range -nil
                    -- Replacing the anchor's only line collapses its extmark;
                    -- the collapsed span hashes like the blank line did.
                    vim.api.nvim_buf_set_lines(buf, 1, 2, false, { "typed" })
                    local res, err = prov:patch_buffer({
                        uri = uri,
                        anchor_id = "s1",
                        base_section_hash = range.section_hash,
                        new_text = "agent",
                    })
                    assert.is_nil(res)
                    assert_conflict(err, uri)
                    assert.same({ "a", "typed", "c" }, lines_of(buf))
                end
            )

            it(
                "restores the anchor on undo; redo invalidates it (conflict)",
                function()
                    local prov = FileProviderMod.FileProvider.new()
                    local buf, uri = make_file_buffer({ "a", "b", "c", "d" })
                    local range = prov.anchors:set(buf, "s1", 1, 3)
                    --- @cast range -nil
                    -- Close the undo block so each change is its own step.
                    local function sync_undo()
                        vim.api.nvim_buf_call(buf, function()
                            vim.cmd("let &undolevels = &undolevels")
                        end)
                    end
                    local function undo_cmd(cmd)
                        sync_undo()
                        vim.api.nvim_buf_call(buf, function()
                            vim.cmd("silent " .. cmd)
                        end)
                    end
                    sync_undo()
                    local first = prov:patch_buffer({
                        uri = uri,
                        anchor_id = "s1",
                        base_section_hash = range.section_hash,
                        new_text = "X\nY\nZ",
                    })
                    assert.is_not_nil(first)

                    undo_cmd("undo")
                    assert.same({ "a", "b", "c", "d" }, lines_of(buf))
                    local undone = prov.anchors:get(buf, "s1")
                    --- @cast undone -nil
                    assert.equal(1, undone.start_line)
                    assert.equal(3, undone.end_line)
                    assert.equal(range.section_hash, undone.section_hash)

                    -- Neovim replays the text splice on redo but not the
                    -- re-anchor, so the mark collapses: a conflict, never a
                    -- silent clobber.
                    undo_cmd("redo")
                    assert.same({ "a", "X", "Y", "Z", "d" }, lines_of(buf))
                    local res, err = prov:patch_buffer({
                        uri = uri,
                        anchor_id = "s1",
                        new_text = "Q",
                    })
                    assert.is_nil(res)
                    assert_conflict(err, uri)
                    assert.same({ "a", "X", "Y", "Z", "d" }, lines_of(buf))
                end
            )

            it(
                "re-anchors so a chained patch with the returned hash succeeds",
                function()
                    local prov = FileProviderMod.FileProvider.new()
                    local buf, uri = make_file_buffer({ "a", "b", "c" })
                    local range = prov.anchors:set(buf, "s1", 1, 2)
                    --- @cast range -nil
                    local first = prov:patch_buffer({
                        uri = uri,
                        anchor_id = "s1",
                        base_section_hash = range.section_hash,
                        new_text = "one\ntwo\nthree",
                    })
                    --- @cast first -nil
                    local live = prov.anchors:get(buf, "s1")
                    --- @cast live -nil
                    assert.equal(1, live.start_line)
                    assert.equal(4, live.end_line)
                    assert.equal(first.section_hash, live.section_hash)

                    local second, err = prov:patch_buffer({
                        uri = uri,
                        anchor_id = "s1",
                        base_section_hash = first.section_hash,
                        new_text = "only",
                    })
                    --- @cast second -nil
                    assert.is_nil(err)
                    assert.same({ "a", "only", "c" }, lines_of(buf))
                    assert.equal(vim.fn.sha256("only"), second.section_hash)
                end
            )

            it("patches an anchor that reaches EOF", function()
                local prov = FileProviderMod.FileProvider.new()
                local buf, uri = make_file_buffer({ "a", "b", "c" })
                local range = prov.anchors:set(buf, "eof", 1, 3)
                --- @cast range -nil
                local res, err = prov:patch_buffer({
                    uri = uri,
                    anchor_id = "eof",
                    base_section_hash = range.section_hash,
                    new_text = "end",
                })
                --- @cast res -nil
                assert.is_nil(err)
                assert.same({ "a", "end" }, lines_of(buf))
                assert.equal(vim.fn.sha256("end"), res.section_hash)
            end)

            it("keeps the cursor on a line above the section", function()
                local prov = FileProviderMod.FileProvider.new()
                local buf, uri = make_file_buffer({ "a", "b", "c", "d" })
                local win = vim.api.nvim_get_current_win()
                local prev = vim.api.nvim_win_get_buf(win)
                vim.api.nvim_win_set_buf(win, buf)
                vim.api.nvim_win_set_cursor(win, { 1, 0 })
                local range = prov.anchors:set(buf, "s1", 2, 3)
                --- @cast range -nil
                prov:patch_buffer({
                    uri = uri,
                    anchor_id = "s1",
                    base_section_hash = range.section_hash,
                    new_text = "X\nY",
                })
                local cursor = vim.api.nvim_win_get_cursor(win)
                vim.api.nvim_win_set_buf(win, prev)
                assert.same({ 1, 0 }, cursor)
            end)

            describe("insert-mode guard", function()
                --- Show buf in the current window with the cursor on 0-indexed
                --- row and pretend Neovim is in `mode`; returns the restorer.
                --- @param buf integer
                --- @param row integer
                --- @param mode string
                --- @return fun() restore
                local function typing_at(buf, row, mode)
                    local win = vim.api.nvim_get_current_win()
                    local prev = vim.api.nvim_win_get_buf(win)
                    vim.api.nvim_win_set_buf(win, buf)
                    vim.api.nvim_win_set_cursor(win, { row + 1, 0 })
                    local mode_stub = require("tests.helpers.spy").stub(
                        vim.api,
                        "nvim_get_mode"
                    )
                    mode_stub:returns({ mode = mode, blocking = false })
                    table.insert(spies, mode_stub)
                    return function()
                        mode_stub:revert()
                        vim.api.nvim_win_set_buf(win, prev)
                    end
                end

                it(
                    "refuses with ErrConflict while the user types inside the section",
                    function()
                        local prov = FileProviderMod.FileProvider.new()
                        local buf, uri = make_file_buffer({ "a", "b", "c" })
                        prov.anchors:set(buf, "s1", 1, 2)
                        local restore = typing_at(buf, 1, "i")
                        local res, err = prov:patch_buffer({
                            uri = uri,
                            anchor_id = "s1",
                            new_text = "X",
                        })
                        restore()
                        assert.is_nil(res)
                        assert_conflict(err, uri)
                        assert.same({ "a", "b", "c" }, lines_of(buf))
                    end
                )

                it(
                    "patches while the user types outside the section",
                    function()
                        local prov = FileProviderMod.FileProvider.new()
                        local buf, uri = make_file_buffer({ "a", "b", "c" })
                        prov.anchors:set(buf, "s1", 1, 2)
                        local restore = typing_at(buf, 0, "i")
                        local res, err = prov:patch_buffer({
                            uri = uri,
                            anchor_id = "s1",
                            new_text = "X",
                        })
                        restore()
                        assert.is_nil(err)
                        assert.is_not_nil(res)
                        assert.same({ "a", "X", "c" }, lines_of(buf))
                    end
                )

                it("patches inside the section from normal mode", function()
                    local prov = FileProviderMod.FileProvider.new()
                    local buf, uri = make_file_buffer({ "a", "b", "c" })
                    prov.anchors:set(buf, "s1", 1, 2)
                    local restore = typing_at(buf, 1, "n")
                    local _, err = prov:patch_buffer({
                        uri = uri,
                        anchor_id = "s1",
                        new_text = "X",
                    })
                    restore()
                    assert.is_nil(err)
                    assert.same({ "a", "X", "c" }, lines_of(buf))
                end)
            end)
        end)

        describe("edits mode", function()
            local function edit(sl, sc, el, ec, text)
                return {
                    range = {
                        start = { line = sl, byte_col = sc },
                        ["end"] = { line = el, byte_col = ec },
                    },
                    new_text = text,
                }
            end

            it("applies non-overlapping range edits", function()
                local prov = FileProviderMod.FileProvider.new()
                local buf, uri = make_file_buffer({ "hello world", "foo bar" })
                local tick = vim.api.nvim_buf_get_changedtick(buf)
                local res, err = prov:patch_buffer({
                    uri = uri,
                    base = { changedtick = tick },
                    -- Listed out of order: the provider sorts them.
                    edits = {
                        edit(0, 0, 0, 5, "howdy"),
                        edit(1, 4, 1, 7, "baz\nqux"),
                        edit(0, 6, 0, 11, "there"),
                    },
                })
                --- @cast res -nil
                assert.is_nil(err)
                assert.same({ "howdy there", "foo baz", "qux" }, lines_of(buf))
                assert.equal(
                    vim.api.nvim_buf_get_changedtick(buf),
                    res.base.changedtick
                )
                assert.is_nil(res.section_hash)
            end)

            it("goes through nvim_buf_set_text", function()
                local spy = require("tests.helpers.spy")
                local set_text = spy.on(vim.api, "nvim_buf_set_text")
                table.insert(spies, set_text)
                local set_lines = spy.on(vim.api, "nvim_buf_set_lines")
                table.insert(spies, set_lines)
                local prov = FileProviderMod.FileProvider.new()
                local buf, uri = make_file_buffer({ "abc" })
                set_lines:reset()
                prov:patch_buffer({
                    uri = uri,
                    base = {
                        changedtick = vim.api.nvim_buf_get_changedtick(buf),
                    },
                    edits = { edit(0, 1, 0, 2, "B") },
                })
                assert.equal(1, set_text.call_count)
                assert.equal(0, set_lines.call_count)
                assert.same({ "aBc" }, lines_of(buf))
            end)

            it("preserves anchors outside the edited range", function()
                local prov = FileProviderMod.FileProvider.new()
                local buf, uri = make_file_buffer({ "a", "b", "c" })
                local range = prov.anchors:set(buf, "s1", 2, 3)
                --- @cast range -nil
                prov:patch_buffer({
                    uri = uri,
                    base = {
                        changedtick = vim.api.nvim_buf_get_changedtick(buf),
                    },
                    edits = { edit(0, 0, 0, 1, "x\ny") },
                })
                local live = prov.anchors:get(buf, "s1")
                --- @cast live -nil
                assert.equal(3, live.start_line)
                assert.equal(range.section_hash, live.section_hash)
            end)

            it("rejects a stale changedtick", function()
                local prov = FileProviderMod.FileProvider.new()
                local buf, uri = make_file_buffer({ "abc" })
                local stale = vim.api.nvim_buf_get_changedtick(buf) - 1
                local res, err = prov:patch_buffer({
                    uri = uri,
                    base = { changedtick = stale },
                    edits = { edit(0, 0, 0, 1, "X") },
                })
                assert.is_nil(res)
                assert_conflict(err, uri)
                assert.same({ "abc" }, lines_of(buf))
            end)

            it("rejects a missing base changedtick", function()
                local prov = FileProviderMod.FileProvider.new()
                local buf, uri = make_file_buffer({ "abc" })
                local res, err = prov:patch_buffer({
                    uri = uri,
                    edits = { edit(0, 0, 0, 1, "X") },
                })
                assert.is_nil(res)
                assert_conflict(err, uri)
                assert.same({ "abc" }, lines_of(buf))
            end)

            it(
                "rejects overlapping edits without touching the buffer",
                function()
                    local prov = FileProviderMod.FileProvider.new()
                    local buf, uri = make_file_buffer({ "abcdef" })
                    local res, err = prov:patch_buffer({
                        uri = uri,
                        base = {
                            changedtick = vim.api.nvim_buf_get_changedtick(buf),
                        },
                        edits = { edit(0, 0, 0, 3, "X"), edit(0, 2, 0, 4, "Y") },
                    })
                    assert.is_nil(res)
                    assert_invalid_params(err)
                    assert.same({ "abcdef" }, lines_of(buf))
                end
            )

            it(
                "rejects out-of-range edits without touching the buffer",
                function()
                    local prov = FileProviderMod.FileProvider.new()
                    local buf, uri = make_file_buffer({ "abc" })
                    local tick = vim.api.nvim_buf_get_changedtick(buf)
                    local cases = {
                        { edit(0, 0, 0, 1, "ok"), edit(5, 0, 5, 0, "X") },
                        { edit(0, 2, 0, 9, "X") },
                        { edit(0, 2, 0, 1, "X") },
                        { edit(-1, 0, 0, 1, "X") },
                        { edit(0, 0.5, 0, 1, "X") },
                        -- The virtual EOF line has only byte_col 0.
                        { edit(1, 1, 1, 1, "X") },
                        -- nil holes: a missing line or byte_col, not skipped.
                        { edit(nil, 0, 0, 1, "X") },
                        { edit(0, nil, 0, 1, "X") },
                        { edit(0, 0, nil, 1, "X") },
                        { edit(0, 0, 0, nil, "X") },
                        { { new_text = "X" } },
                    }
                    for _, edits in ipairs(cases) do
                        local res, err = prov:patch_buffer({
                            uri = uri,
                            base = { changedtick = tick },
                            edits = edits,
                        })
                        assert.is_nil(res)
                        assert_invalid_params(err)
                    end
                    assert.same({ "abc" }, lines_of(buf))
                end
            )

            it(
                "applies a same-start insert before a replacement in any order",
                function()
                    for _, edits in ipairs({
                        { edit(0, 0, 0, 3, "X"), edit(0, 0, 0, 0, "I") },
                        { edit(0, 0, 0, 0, "I"), edit(0, 0, 0, 3, "X") },
                    }) do
                        local prov = FileProviderMod.FileProvider.new()
                        local buf, uri = make_file_buffer({ "abcdef" })
                        local res, err = prov:patch_buffer({
                            uri = uri,
                            base = {
                                changedtick = vim.api.nvim_buf_get_changedtick(
                                    buf
                                ),
                            },
                            edits = edits,
                        })
                        assert.is_nil(err)
                        assert.is_not_nil(res)
                        assert.same({ "IXdef" }, lines_of(buf))
                    end
                end
            )

            it("keeps input order among tied inserts", function()
                local prov = FileProviderMod.FileProvider.new()
                local buf, uri = make_file_buffer({ "abc" })
                local res, err = prov:patch_buffer({
                    uri = uri,
                    base = {
                        changedtick = vim.api.nvim_buf_get_changedtick(buf),
                    },
                    edits = {
                        edit(0, 1, 0, 2, "B"),
                        edit(0, 1, 0, 1, "1"),
                        edit(0, 1, 0, 1, "2"),
                        edit(0, 1, 0, 1, "3"),
                    },
                })
                assert.is_nil(err)
                assert.is_not_nil(res)
                assert.same({ "a123Bc" }, lines_of(buf))
            end)

            describe("virtual EOF position", function()
                --- @param prov tend.daemon.FileProvider
                --- @param buf integer
                --- @param uri string
                --- @param edits table[]
                --- @return table|nil res
                --- @return tend.rpc.Error|nil err
                local function patch(prov, buf, uri, edits)
                    return prov:patch_buffer({
                        uri = uri,
                        base = {
                            changedtick = vim.api.nvim_buf_get_changedtick(buf),
                        },
                        edits = edits,
                    })
                end

                it("appends a line after the final newline", function()
                    local prov = FileProviderMod.FileProvider.new()
                    local buf, uri = make_file_buffer({ "a", "b" })
                    local res, err =
                        patch(prov, buf, uri, { edit(2, 0, 2, 0, "c\n") })
                    assert.is_nil(err)
                    assert.is_not_nil(res)
                    assert.same({ "a", "b", "c" }, lines_of(buf))
                    assert.is_true(vim.bo[buf].eol)
                    assert.equal(
                        "a\nb\nc\n",
                        require("tend.daemon.file_base").buffer_bytes(buf)
                    )
                end)

                it("appends text without a newline and clears eol", function()
                    local prov = FileProviderMod.FileProvider.new()
                    local buf, uri = make_file_buffer({ "a", "b" })
                    local res, err =
                        patch(prov, buf, uri, { edit(2, 0, 2, 0, "c") })
                    assert.is_nil(err)
                    assert.is_not_nil(res)
                    assert.same({ "a", "b", "c" }, lines_of(buf))
                    assert.is_false(vim.bo[buf].eol)
                    assert.is_false(vim.bo[buf].fixeol)
                end)

                it("deletes the final newline and clears eol/fixeol", function()
                    local prov = FileProviderMod.FileProvider.new()
                    local buf, uri = make_file_buffer({ "a", "b" })
                    local res, err =
                        patch(prov, buf, uri, { edit(1, 1, 2, 0, "") })
                    assert.is_nil(err)
                    assert.is_not_nil(res)
                    assert.same({ "a", "b" }, lines_of(buf))
                    assert.is_false(vim.bo[buf].eol)
                    assert.is_false(vim.bo[buf].fixeol)
                    assert.equal(
                        "a\nb",
                        require("tend.daemon.file_base").buffer_bytes(buf)
                    )
                end)

                it(
                    "replaces a whole final line including its newline",
                    function()
                        local prov = FileProviderMod.FileProvider.new()
                        local buf, uri = make_file_buffer({ "a", "b" })
                        local res, err = patch(prov, buf, uri, {
                            edit(1, 0, 2, 0, "B\n"),
                            edit(2, 0, 2, 0, "tail\n"),
                        })
                        assert.is_nil(err)
                        assert.is_not_nil(res)
                        assert.same({ "a", "B", "tail" }, lines_of(buf))
                        assert.is_true(vim.bo[buf].eol)
                    end
                )

                it("leaves an EOF anchor's section intact", function()
                    local prov = FileProviderMod.FileProvider.new()
                    local buf, uri = make_file_buffer({ "a", "b" })
                    local range = prov.anchors:set(buf, "s1", 1, 2)
                    --- @cast range -nil
                    local res, err =
                        patch(prov, buf, uri, { edit(2, 0, 2, 0, "c\n") })
                    assert.is_nil(err)
                    assert.is_not_nil(res)
                    local live = prov.anchors:get(buf, "s1")
                    --- @cast live -nil
                    assert.equal(1, live.start_line)
                    assert.equal(2, live.end_line)
                    assert.equal(range.section_hash, live.section_hash)
                end)

                it("rejects the EOF line when the buffer has no eol", function()
                    local prov = FileProviderMod.FileProvider.new()
                    local buf, uri = make_file_buffer({ "a", "b" })
                    vim.bo[buf].eol = false
                    local res, err =
                        patch(prov, buf, uri, { edit(2, 0, 2, 0, "c") })
                    assert.is_nil(res)
                    assert_invalid_params(err)
                    assert.same({ "a", "b" }, lines_of(buf))
                end)
            end)
        end)
    end)
end)

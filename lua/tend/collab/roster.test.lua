local assert = require("tests.helpers.assert")

describe("tend.collab.roster", function()
    local RosterMod = require("tend.collab.roster")
    --- @type tend.collab.Roster
    local roster

    --- @type tend.collab.RosterEntry[]
    local entries = {
        {
            section_id = "sec-auth",
            heading = "Auth",
            role = "security",
            provider = "agy",
            state = "working",
            pending = 1,
            line = 6,
        },
        {
            section_id = "sec-alt",
            role = "architect",
            pending = 0,
            line = 12,
        },
    }

    before_each(function()
        roster = RosterMod.Roster.new()
    end)

    after_each(function()
        roster:close()
    end)

    it(
        "formats an entry with role, provider, state, and pending count",
        function()
            assert.equal(
                "sec-auth  security/agy  working  1 pending  · Auth",
                RosterMod.format_entry(entries[1])
            )
            assert.equal(
                "sec-alt  architect  idle",
                RosterMod.format_entry(entries[2])
            )
        end
    )

    it("opens a float listing every entry", function()
        roster:open(entries, function() end)
        assert.is_true(roster:is_open())
        local winid = roster.winid
        --- @cast winid -nil
        assert.is_true(vim.api.nvim_win_get_config(winid).relative ~= "")
        assert.same(
            vim.tbl_map(RosterMod.format_entry, entries),
            vim.api.nvim_buf_get_lines(
                vim.api.nvim_win_get_buf(winid),
                0,
                -1,
                false
            )
        )
        assert.is_true(vim.wo[winid].cursorline)
    end)

    it("selects the entry under the cursor on <CR> and closes", function()
        --- @type tend.collab.RosterEntry|nil
        local picked = nil
        roster:open(entries, function(entry)
            picked = entry
        end)
        local winid = roster.winid
        --- @cast winid -nil
        vim.api.nvim_win_set_cursor(winid, { 2, 0 })
        vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
        assert.equal("sec-alt", picked and picked.section_id)
        assert.is_false(roster:is_open())
    end)

    it("closes on q", function()
        roster:open(entries, function() end)
        vim.api.nvim_feedkeys("q", "x", false)
        assert.is_false(roster:is_open())
    end)

    it("replaces an already-open roster", function()
        roster:open(entries, function() end)
        local first = roster.winid
        roster:open({ entries[1] }, function() end)
        assert.is_false(vim.api.nvim_win_is_valid(first --[[@as integer]]))
        assert.is_true(roster:is_open())
    end)
end)

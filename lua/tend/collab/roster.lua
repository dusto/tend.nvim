--- Compact multi-agent roster float for collab mode: one line per delegated
--- section of a buffer — role/provider, agent state, and pending proposal
--- count — with <CR> to jump to the section and q to close.
---
--- The roster owns one scratch buffer + float at a time (instance state on the
--- collab manager, never module-level). The float opens in the current tabpage,
--- relative to the editor; window options use the `[0]` :setlocal sentinel so
--- nothing leaks to buffers that later visit the window.
local BufHelpers = require("tend.utils.buf_helpers")

local M = {}

--- One roster row.
--- @class tend.collab.RosterEntry
--- @field section_id string
--- @field heading? string
--- @field role? string
--- @field provider? string
--- @field state? string
--- @field pending integer pending proposal count
--- @field line integer 0-indexed line to jump to

--- @class tend.collab.Roster
--- @field bufnr? integer
--- @field winid? integer
--- @field private entries tend.collab.RosterEntry[]
local Roster = {}
Roster.__index = Roster
M.Roster = Roster

--- @return tend.collab.Roster
function Roster.new()
    return setmetatable({ entries = {} }, Roster)
end

--- `id  role/provider  state  N pending  · heading` (empty parts dropped; a
--- section no agent has reported on reads "idle").
--- @param entry tend.collab.RosterEntry
--- @return string line
function M.format_entry(entry)
    local parts = { entry.section_id }
    local who = vim.tbl_filter(function(v)
        return v ~= nil and v ~= ""
    end, { entry.role, entry.provider })
    if #who > 0 then
        table.insert(parts, table.concat(who, "/"))
    end
    table.insert(
        parts,
        (entry.state and entry.state ~= "") and entry.state or "idle"
    )
    if entry.pending > 0 then
        table.insert(parts, entry.pending .. " pending")
    end
    if entry.heading and entry.heading ~= "" then
        table.insert(parts, "· " .. entry.heading)
    end
    return table.concat(parts, "  ")
end

--- Open the roster over `entries` (replacing an open one). on_select receives
--- the entry under the cursor on <CR>, after the float closes.
--- @param entries tend.collab.RosterEntry[]
--- @param on_select fun(entry: tend.collab.RosterEntry)
function Roster:open(entries, on_select)
    self:close()
    self.entries = entries
    --- @type string[]
    local lines = {}
    for _, entry in ipairs(entries) do
        table.insert(lines, M.format_entry(entry))
    end
    if #lines == 0 then
        lines = { "(no delegated sections)" }
    end
    local width = 20
    for _, l in ipairs(lines) do
        width = math.max(width, vim.api.nvim_strwidth(l))
    end
    width = math.min(width + 2, math.max(vim.o.columns - 4, 20))
    local height = math.min(#lines, math.max(vim.o.lines - 6, 1))

    local bufnr = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    vim.bo[bufnr].modifiable = false
    vim.bo[bufnr].bufhidden = "wipe"
    vim.bo[bufnr].filetype = "tend-collab-roster"

    local winid = vim.api.nvim_open_win(bufnr, true, {
        relative = "editor",
        row = math.floor((vim.o.lines - height) / 2),
        col = math.floor((vim.o.columns - width) / 2),
        width = width,
        height = height,
        style = "minimal",
        border = "rounded",
        title = " tend collab roster ",
        title_pos = "center",
    })
    vim.wo[winid][0].cursorline = true
    vim.wo[winid][0].wrap = false
    self.bufnr, self.winid = bufnr, winid

    BufHelpers.keymap_set(bufnr, "n", "q", function()
        self:close()
    end, { nowait = true, desc = "tend: close roster" })
    BufHelpers.keymap_set(bufnr, "n", "<CR>", function()
        local row = vim.api.nvim_win_get_cursor(winid)[1]
        local entry = self.entries[row]
        self:close()
        if entry then
            on_select(entry)
        end
    end, { nowait = true, desc = "tend: jump to section" })
    vim.api.nvim_create_autocmd("WinLeave", {
        buffer = bufnr,
        once = true,
        callback = function()
            self:close()
        end,
    })
end

--- @return boolean open
function Roster:is_open()
    return self.winid ~= nil and vim.api.nvim_win_is_valid(self.winid)
end

--- Close the float (its buffer wipes with it). Idempotent.
function Roster:close()
    local winid = self.winid
    self.winid, self.bufnr = nil, nil
    if winid and vim.api.nvim_win_is_valid(winid) then
        vim.api.nvim_win_close(winid, true)
    end
end

return M

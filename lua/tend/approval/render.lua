--- Rendering of a pending approval into display lines.
---
--- The daemon builds each approval's presentation (`display`: title, subtitle,
--- context, risk, body, command, diff, choices) and every client renders only
--- that, never the typed detail (G-0013 R2), so all surfaces show the same
--- information. The diff paints with the usual diff highlights.
---
--- render() returns the lines plus highlight marks (row + built-in highlight
--- group) so a view can paint them as extmarks.
local M = {}

--- @class tend.approval.Mark
--- @field row integer 0-based line index
--- @field group string highlight group name

--- @class tend.approval.RenderOut
--- @field lines string[]
--- @field marks tend.approval.Mark[]

--- @param out tend.approval.RenderOut
--- @param line string
--- @param group string|nil
local function put(out, line, group)
    table.insert(out.lines, line)
    if group then
        table.insert(out.marks, { row = #out.lines - 1, group = group })
    end
end

--- The highlight group for one unified-diff line, or nil for context lines.
--- @param line string
--- @return string|nil
local function diff_group(line)
    if line:find("^%+%+%+ ") or line:find("^%-%-%- ") then
        return "Title"
    end
    if line:find("^@@") then
        return "Changed"
    end
    if line:find("^%+") then
        return "Added"
    end
    if line:find("^%-") then
        return "Removed"
    end
    return nil
end

--- Render one approval into display lines and highlight marks.
--- @param approval tend.approval.Approval
--- @return string[] lines
--- @return tend.approval.Mark[] marks
function M.render(approval)
    --- @type tend.approval.RenderOut
    local out = { lines = {}, marks = {} }
    local d = approval.display or {}
    local function each_line(text, group)
        for _, line in ipairs(vim.split(text, "\n", { plain = true })) do
            put(out, line, group)
        end
    end
    each_line(d.title or approval.kind, "Title")
    if type(d.subtitle) == "string" and d.subtitle ~= "" then
        put(out, d.subtitle, "Comment")
    end
    if type(d.context) == "string" and d.context ~= "" then
        put(out, "“" .. d.context .. "”", "Comment")
    end
    for _, risk in ipairs(d.risk or {}) do
        put(out, "⚠ " .. risk, "WarningMsg")
    end
    if approval.error then
        put(out, "✗ " .. approval.error .. " (any key dismisses)", "ErrorMsg")
    elseif approval.sent ~= nil then
        put(
            out,
            (approval.sent and "✓ approved" or "✓ denied")
                .. " — waiting for the daemon",
            "Comment"
        )
    end
    put(out, "")
    for _, line in ipairs(d.body or {}) do
        each_line(line)
    end
    if type(d.command) == "string" and d.command ~= "" then
        each_line("$ " .. d.command, "Special")
    end
    if type(d.diff) == "string" and d.diff ~= "" then
        for _, line in ipairs(vim.split(d.diff, "\n", { plain = true })) do
            put(out, line, diff_group(line))
        end
    end
    return out.lines, out.marks
end

return M

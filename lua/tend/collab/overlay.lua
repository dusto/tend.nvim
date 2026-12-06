--- Inline overlay renderer for collab mode: status banners, staged proposal
--- previews, review comments, and a brief attribution highlight, drawn as
--- extmarks in one buffer. Rendering is a pure function of the view the
--- manager hands in (a full redraw per change), so every daemon event or
--- anchor sync converges on the same picture regardless of arrival order.
---
--- Namespaces are module-level (global by design); isolation comes from the
--- per-buffer extmarks. Instances hold only their bufnr and live flash marks.
local Theme = require("tend.theme")

local M = {}

M.NS_STATUS = vim.api.nvim_create_namespace("tend_collab_status")
M.NS_PROPOSALS = vim.api.nvim_create_namespace("tend_collab_proposals")
M.NS_COMMENTS = vim.api.nvim_create_namespace("tend_collab_comments")
M.NS_ATTRIBUTION = vim.api.nvim_create_namespace("tend_collab_attribution")

--- Marker leading every collab overlay line.
M.ICON = "󱚠"

--- Gutter sign shown on sections that carry inline review comments (1 cell).
M.COMMENT_SIGN = "*"

--- Diff lines shown in a proposal preview before it is truncated.
M.MAX_DIFF_LINES = 6

--- Wire api.CollabProposal.
--- @class tend.collab.Proposal
--- @field proposal_id string
--- @field uri? string
--- @field section_id string
--- @field session_id? string
--- @field base_section_hash? string
--- @field new_text string
--- @field diff? string
--- @field summary? string
--- @field status string
--- @field feedback? string

--- Wire api.CollabComment.
--- @class tend.collab.Comment
--- @field comment_id string
--- @field uri? string
--- @field section_id string
--- @field session_id? string
--- @field body string
--- @field severity? string

--- One section as the overlay draws it: live geometry plus daemon state.
--- @class tend.collab.OverlaySection
--- @field id string
--- @field role? string
--- @field provider? string
--- @field start_line integer
--- @field end_line integer
--- @field state? string
--- @field message? string
--- @field proposals tend.collab.Proposal[] pending proposals, oldest first
--- @field comments tend.collab.Comment[]

--- Display labels for the proposal action keys.
--- @class tend.collab.OverlayKeys
--- @field accept string
--- @field reject string
--- @field diff string

--- @class tend.collab.OverlayView
--- @field mode string the document's apply mode
--- @field sections tend.collab.OverlaySection[]
--- @field keys tend.collab.OverlayKeys

--- @alias tend.collab.VirtLine [string, string][]

--- @class tend.collab.Overlay
--- @field bufnr integer
--- @field private flashes table<integer, boolean> live attribution mark ids
local Overlay = {}
Overlay.__index = Overlay
M.Overlay = Overlay

--- @param bufnr integer
--- @return tend.collab.Overlay
function Overlay.new(bufnr)
    return setmetatable({ bufnr = bufnr, flashes = {} }, Overlay)
end

local STATE_HL = {
    queued = Theme.HL_GROUPS.COLLAB_WORKING,
    working = Theme.HL_GROUPS.COLLAB_WORKING,
    needs_input = Theme.HL_GROUPS.COLLAB_STAGED,
    staged = Theme.HL_GROUPS.COLLAB_STAGED,
    done = Theme.HL_GROUPS.COLLAB_DIRECT,
    error = "DiagnosticError",
}

--- The status banner for a section with agent state, or nil when no agent
--- has reported on it: `󱚠 [role · state] message`.
--- @param section tend.collab.OverlaySection
--- @return tend.collab.VirtLine|nil line
function M.status_line(section)
    local state = section.state
    if state == nil or state == "" then
        return nil
    end
    local who = section.role or section.provider or section.id
    local text = string.format("%s [%s · %s]", M.ICON, who, state)
    if section.message and section.message ~= "" then
        text = text .. " " .. section.message
    end
    --- @type tend.collab.VirtLine
    local line = { { text, STATE_HL[state] or Theme.HL_GROUPS.COLLAB_WORKING } }
    return line
end

--- The compact +/- lines of a unified diff (file and hunk headers and context
--- dropped); with no diff, new_text's lines as additions.
--- @param proposal tend.collab.Proposal
--- @return string[] lines
local function change_lines(proposal)
    local out = {}
    if type(proposal.diff) == "string" and proposal.diff ~= "" then
        local in_hunk = false
        for _, l in ipairs(vim.split(proposal.diff, "\n", { plain = true })) do
            local is_header = not in_hunk
                and (
                    vim.startswith(l, "--- ")
                    or vim.startswith(l, "+++ ")
                    or l == "---"
                    or l == "+++"
                )
            if vim.startswith(l, "@@") then
                in_hunk = true
            elseif not is_header then
                local first = l:sub(1, 1)
                if first == "+" or first == "-" then
                    table.insert(out, l)
                end
            end
        end
        return out
    end
    for _, l in
        ipairs(vim.split(proposal.new_text or "", "\n", { plain = true }))
    do
        table.insert(out, "+" .. l)
    end
    return out
end

--- A pending proposal's preview: a header with its summary and action keys,
--- then up to MAX_DIFF_LINES compact diff lines (and a "… N more" tail).
--- @param proposal tend.collab.Proposal
--- @param keys tend.collab.OverlayKeys
--- @return tend.collab.VirtLine[] lines
function M.proposal_lines(proposal, keys)
    local summary = (proposal.summary and proposal.summary ~= "")
            and proposal.summary
        or "staged rewrite"
    local header = string.format(
        "%s proposal · %s  [%s] accept · [%s] reject · [%s] diff",
        M.ICON,
        summary,
        keys.accept,
        keys.reject,
        keys.diff
    )
    --- @type tend.collab.VirtLine[]
    local lines = { { { header, Theme.HL_GROUPS.COLLAB_STAGED } } }
    local changes = change_lines(proposal)
    for i, l in ipairs(changes) do
        if i > M.MAX_DIFF_LINES then
            table.insert(lines, {
                {
                    string.format("  … %d more", #changes - M.MAX_DIFF_LINES),
                    "Comment",
                },
            })
            break
        end
        local hl = l:sub(1, 1) == "+" and Theme.HL_GROUPS.DIFF_ADD
            or Theme.HL_GROUPS.DIFF_DELETE
        table.insert(lines, { { "  " .. l, hl } })
    end
    return lines
end

--- A review comment line: `󱚠 severity: body` (body flattened to one line).
--- @param comment tend.collab.Comment
--- @return tend.collab.VirtLine line
function M.comment_line(comment)
    local severity = (comment.severity and comment.severity ~= "")
            and comment.severity
        or "note"
    local body = (comment.body or ""):gsub("%s*\n%s*", " ")
    --- @type tend.collab.VirtLine
    local line = {
        {
            string.format("%s %s: %s", M.ICON, severity, body),
            Theme.HL_GROUPS.COLLAB_COMMENT,
        },
    }
    return line
end

--- Where a section's banner goes: above its first body line, or below the
--- last buffer line when the (empty) section sits at EOF.
--- @param bufnr integer
--- @param section tend.collab.OverlaySection
--- @return integer row
--- @return boolean above
local function banner_pos(bufnr, section)
    local count = vim.api.nvim_buf_line_count(bufnr)
    if section.start_line < count then
        return math.max(section.start_line, 0), true
    end
    return count - 1, false
end

--- Where content under a section goes (virt_lines below this row): its last
--- body line, or the line before an empty section (its heading/directive).
--- @param bufnr integer
--- @param section tend.collab.OverlaySection
--- @return integer row
local function tail_row(bufnr, section)
    local count = vim.api.nvim_buf_line_count(bufnr)
    local row = section.end_line > section.start_line and section.end_line - 1
        or section.start_line - 1
    return math.min(math.max(row, 0), count - 1)
end

--- Redraw every overlay from the view (a full replace of the status,
--- proposal, and comment namespaces; attribution flashes are left alone).
--- @param view tend.collab.OverlayView
function Overlay:render(view)
    local bufnr = self.bufnr
    if not vim.api.nvim_buf_is_valid(bufnr) then
        return
    end
    vim.api.nvim_buf_clear_namespace(bufnr, M.NS_STATUS, 0, -1)
    vim.api.nvim_buf_clear_namespace(bufnr, M.NS_PROPOSALS, 0, -1)
    vim.api.nvim_buf_clear_namespace(bufnr, M.NS_COMMENTS, 0, -1)

    vim.api.nvim_buf_set_extmark(bufnr, M.NS_STATUS, 0, 0, {
        virt_text = {
            {
                string.format("%s collab · %s", M.ICON, view.mode),
                Theme.HL_GROUPS.COLLAB_STAGED,
            },
        },
        virt_text_pos = "right_align",
    })

    for _, section in ipairs(view.sections) do
        local banner = M.status_line(section)
        if banner then
            local row, above = banner_pos(bufnr, section)
            vim.api.nvim_buf_set_extmark(bufnr, M.NS_STATUS, row, 0, {
                virt_lines = { banner },
                virt_lines_above = above,
            })
        end

        local tail = tail_row(bufnr, section)
        --- @type tend.collab.VirtLine[]
        local proposal_lines = {}
        for _, proposal in ipairs(section.proposals) do
            vim.list_extend(
                proposal_lines,
                M.proposal_lines(proposal, view.keys)
            )
        end
        if #proposal_lines > 0 then
            vim.api.nvim_buf_set_extmark(bufnr, M.NS_PROPOSALS, tail, 0, {
                virt_lines = proposal_lines,
            })
        end

        if #section.comments > 0 then
            --- @type tend.collab.VirtLine[]
            local comment_lines = {}
            for _, comment in ipairs(section.comments) do
                table.insert(comment_lines, M.comment_line(comment))
            end
            vim.api.nvim_buf_set_extmark(bufnr, M.NS_COMMENTS, tail, 0, {
                virt_lines = comment_lines,
                sign_text = M.COMMENT_SIGN,
                sign_hl_group = Theme.HL_GROUPS.COLLAB_SIGN,
            })
        end
    end
end

--- Briefly highlight 0-indexed lines [start_line, end_line) — the attribution
--- flash after agent text lands in the buffer. Each flash removes only its own
--- mark, so overlapping flashes do not cut each other short.
--- @param start_line integer
--- @param end_line integer
--- @param duration_ms integer|nil defaults to 1500
function Overlay:flash(start_line, end_line, duration_ms)
    local bufnr = self.bufnr
    if not vim.api.nvim_buf_is_valid(bufnr) or end_line <= start_line then
        return
    end
    local count = vim.api.nvim_buf_line_count(bufnr)
    local s = math.min(math.max(start_line, 0), count - 1)
    local e = math.min(math.max(end_line, s + 1), count)
    local id = vim.api.nvim_buf_set_extmark(bufnr, M.NS_ATTRIBUTION, s, 0, {
        end_row = e,
        end_col = 0,
        hl_group = Theme.HL_GROUPS.COLLAB_DIRECT,
        hl_eol = true,
    })
    self.flashes[id] = true
    vim.defer_fn(function()
        if self.flashes[id] and vim.api.nvim_buf_is_valid(bufnr) then
            vim.api.nvim_buf_del_extmark(bufnr, M.NS_ATTRIBUTION, id)
        end
        self.flashes[id] = nil
    end, duration_ms or 1500)
end

--- Remove every overlay this buffer shows, including pending flashes.
function Overlay:clear()
    self.flashes = {}
    if not vim.api.nvim_buf_is_valid(self.bufnr) then
        return
    end
    for _, ns in ipairs({
        M.NS_STATUS,
        M.NS_PROPOSALS,
        M.NS_COMMENTS,
        M.NS_ATTRIBUTION,
    }) do
        vim.api.nvim_buf_clear_namespace(self.bufnr, ns, 0, -1)
    end
end

return M

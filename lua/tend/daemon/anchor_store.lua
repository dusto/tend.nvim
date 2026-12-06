--- Buffer-scoped extmark anchors for region-scoped editing (editor.patch_buffer
--- anchor mode, and collaborative section editing on top of it). An anchor is a
--- named extmark spanning a half-open, 0-indexed line range [start, end); Neovim
--- moves it as lines are inserted/deleted elsewhere, so a later patch targets
--- the section where it lives *now*, not where it was when first anchored.
---
--- A section's identity for conflict checks is its `section_hash`: the SHA-256
--- hex of the anchor's lines joined by "\n" (no trailing newline). vim.fn.sha256
--- is byte-identical to Go's crypto/sha256 hex over the same bytes, so the
--- daemon can compute or compare the same hash.
---
--- Gravity: the start has right gravity and the end left gravity, so lines
--- inserted or replaced directly above/below a section never join it. A
--- linewise replacement (nvim_buf_set_lines) of exactly the section's own first
--- or last line hits the same column-0 boundary and is indistinguishable from
--- a neighbour edit, so it can shrink the section; that surfaces as a section
--- hash mismatch (a conflict), never a silent clobber. editor.patch_buffer
--- re-anchors after its own replacement, so its patches are unaffected.
---
--- Collapse: replacing *every* line of a section collapses its extmark to an
--- empty span. An empty span hashes as sha256(""), the same as a section that
--- was one blank line, so a collapsed anchor that was placed non-empty is
--- treated as gone (get returns nil) rather than matching a stale hash. Only an
--- anchor placed empty (start == end) may legitimately read back empty.
---
--- Undo/redo: undo restores the anchor (extmark undo_restore, the default).
--- Redo replays the text splice but not a later nvim_buf_set_extmark, so an
--- anchor re-placed after its own replacement collapses on redo and is then
--- invalidated as above — Neovim core does not record extmark moves in the
--- undo tree. Re-`set` the anchor to recover it.
---
--- State is instance-scoped (one store per FileProvider, shared with collab
--- mode); only the namespace id is module-level, and namespaces are global by
--- design — isolation comes from the per-buffer extmarks.
local M = {}

M.NAMESPACE = vim.api.nvim_create_namespace("tend_collab_anchors")

--- @class tend.daemon.AnchorRange
--- @field start_line integer 0-indexed first line of the anchor
--- @field end_line integer 0-indexed exclusive end line
--- @field section_hash string SHA-256 hex of the anchor's lines joined by "\n"

--- @class tend.daemon.AnchorState: tend.daemon.AnchorRange
--- @field content string the anchor's lines joined by "\n"

--- @class tend.daemon.AnchorEntry: tend.daemon.AnchorState
--- @field anchor_id string

--- @class tend.daemon.AnchorMark
--- @field mark_id integer extmark id in M.NAMESPACE
--- @field originally_empty boolean the anchor was placed with start == end

--- @class tend.daemon.AnchorStore
--- @field private marks table<integer, table<string, tend.daemon.AnchorMark>> bufnr -> anchor_id -> mark
local AnchorStore = {}
AnchorStore.__index = AnchorStore
M.AnchorStore = AnchorStore

--- @return tend.daemon.AnchorStore
function AnchorStore.new()
    return setmetatable({ marks = {} }, AnchorStore)
end

--- The SHA-256 hex of a line list joined by "\n" (no trailing newline).
--- @param lines string[]
--- @return string content
--- @return string section_hash
local function hash_lines(lines)
    local content = table.concat(lines, "\n")
    return content, vim.fn.sha256(content)
end

--- Read a live extmark back into a line range, or nil when the buffer is gone
--- or the mark was deleted. An end at column 0 is exclusive of that row; a
--- non-zero end column (a charwise edit landed on the end row) includes it.
--- @param bufnr integer
--- @param mark_id integer
--- @return integer|nil start_line
--- @return integer|nil end_line
local function mark_range(bufnr, mark_id)
    if not vim.api.nvim_buf_is_loaded(bufnr) then
        return nil, nil
    end
    local pos = vim.api.nvim_buf_get_extmark_by_id(
        bufnr,
        M.NAMESPACE,
        mark_id,
        { details = true }
    )
    if pos[1] == nil then
        return nil, nil
    end
    local details = pos[3] or {}
    local start_line = pos[1]
    local end_line = details.end_row or start_line
    if (details.end_col or 0) > 0 then
        end_line = end_line + 1
    end
    local line_count = vim.api.nvim_buf_line_count(bufnr)
    end_line = math.min(math.max(end_line, start_line), line_count)
    return start_line, end_line
end

--- Place (or move) the anchor over 0-indexed lines [start_line, end_line).
--- Out-of-range bounds are clamped to the buffer, so an anchor reaching EOF
--- (end_line == line count) is placed with end (line_count, 0), which
--- nvim_buf_set_extmark accepts. Returns nil when the buffer is not loaded.
--- @param bufnr integer
--- @param anchor_id string
--- @param start_line integer
--- @param end_line integer
--- @return tend.daemon.AnchorRange|nil range
function AnchorStore:set(bufnr, anchor_id, start_line, end_line)
    if not vim.api.nvim_buf_is_loaded(bufnr) then
        return nil
    end
    local line_count = vim.api.nvim_buf_line_count(bufnr)
    local s = math.min(math.max(start_line, 0), line_count)
    local e = math.min(math.max(end_line, s), line_count)

    local per_buf = self.marks[bufnr] or {}
    self.marks[bufnr] = per_buf
    local prev = per_buf[anchor_id]
    local mark_id = vim.api.nvim_buf_set_extmark(bufnr, M.NAMESPACE, s, 0, {
        -- Move the existing mark rather than recreating it, so its
        -- undo_restore history stays attached to one extmark.
        id = prev and prev.mark_id or nil,
        end_row = e,
        end_col = 0,
        right_gravity = true,
        -- The end sits at column 0 of the first line *after* the section, so
        -- a right-gravity end would swallow any line inserted/replaced just
        -- below (or appended at EOF) and change the section hash for an edit
        -- outside it. Left gravity keeps those lines out; a line opened from
        -- inside the section's last line (`o`) still lands inside.
        end_right_gravity = false,
    })
    per_buf[anchor_id] = { mark_id = mark_id, originally_empty = s == e }

    local _, section_hash =
        hash_lines(vim.api.nvim_buf_get_lines(bufnr, s, e, false))
    --- @type tend.daemon.AnchorRange
    local range = { start_line = s, end_line = e, section_hash = section_hash }
    return range
end

--- The anchor's live range, content, and section hash, or nil when the anchor
--- is unknown, its extmark was deleted, the buffer is no longer loaded, or a
--- non-empty anchor has collapsed to an empty span (its lines were replaced).
--- @param bufnr integer
--- @param anchor_id string
--- @return tend.daemon.AnchorState|nil state
function AnchorStore:get(bufnr, anchor_id)
    local per_buf = self.marks[bufnr]
    local mark = per_buf and per_buf[anchor_id]
    if mark == nil then
        return nil
    end
    local s, e = mark_range(bufnr, mark.mark_id)
    if s == nil or e == nil then
        return nil
    end
    if s == e and not mark.originally_empty then
        return nil
    end
    local content, section_hash =
        hash_lines(vim.api.nvim_buf_get_lines(bufnr, s, e, false))
    --- @type tend.daemon.AnchorState
    local state = {
        start_line = s,
        end_line = e,
        content = content,
        section_hash = section_hash,
    }
    return state
end

--- Remove one anchor and its extmark.
--- @param bufnr integer
--- @param anchor_id string
function AnchorStore:delete(bufnr, anchor_id)
    local per_buf = self.marks[bufnr]
    local mark = per_buf and per_buf[anchor_id]
    if mark == nil then
        return
    end
    per_buf[anchor_id] = nil
    if next(per_buf) == nil then
        self.marks[bufnr] = nil
    end
    if vim.api.nvim_buf_is_valid(bufnr) then
        vim.api.nvim_buf_del_extmark(bufnr, M.NAMESPACE, mark.mark_id)
    end
end

--- Remove every anchor this store holds in a buffer. Only this store's marks
--- are deleted: another store sharing the namespace keeps its anchors.
--- @param bufnr integer
function AnchorStore:clear(bufnr)
    local per_buf = self.marks[bufnr]
    if per_buf == nil then
        return
    end
    self.marks[bufnr] = nil
    if not vim.api.nvim_buf_is_valid(bufnr) then
        return
    end
    for _, mark in pairs(per_buf) do
        vim.api.nvim_buf_del_extmark(bufnr, M.NAMESPACE, mark.mark_id)
    end
end

--- Every live anchor in a buffer with its current range and section hash,
--- ordered by start line (then anchor id, for determinism).
--- @param bufnr integer
--- @return tend.daemon.AnchorEntry[] anchors
function AnchorStore:list(bufnr)
    --- @type tend.daemon.AnchorEntry[]
    local anchors = {}
    for anchor_id in pairs(self.marks[bufnr] or {}) do
        local state = self:get(bufnr, anchor_id)
        if state then
            --- @type tend.daemon.AnchorEntry
            local entry = {
                anchor_id = anchor_id,
                start_line = state.start_line,
                end_line = state.end_line,
                content = state.content,
                section_hash = state.section_hash,
            }
            table.insert(anchors, entry)
        end
    end
    table.sort(anchors, function(a, b)
        if a.start_line ~= b.start_line then
            return a.start_line < b.start_line
        end
        return a.anchor_id < b.anchor_id
    end)
    return anchors
end

return M

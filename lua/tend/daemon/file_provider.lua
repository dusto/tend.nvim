--- The real backend behind the editor.read_buffer / editor.write_buffer /
--- editor.patch_buffer reverse handlers: the daemon's file tools (file.apply_change_set / file.read /
--- file.write) resolve live file state and write open buffers through the bound
--- editor (internal/files/files.go readCurrent/apply), so the plugin — as the
--- editor — must answer both. Base logic (changedtick for an open buffer,
--- content hash for a closed file) is shared with the LSP provider via
--- `tend.daemon.file_base` so a change set is stamped one way in one place.
---
--- read_buffer prefers a live buffer (open=true) and falls back to disk bytes
--- (open=false); the daemon re-reads disk itself for a closed file, so the
--- closed content is informational. write_buffer replaces an open buffer and is
--- conflict-guarded: the cited base changedtick must still match, otherwise the
--- write is refused so a stale edit never clobbers a moved-on buffer.
---
--- patch_buffer is the region-scoped variant: anchor mode replaces a tracked
--- section (an extmark in `anchors`, shared with collab mode) verified only by
--- that section's hash, so edits elsewhere do not conflict; range mode applies
--- byte-range edits verified by changedtick via nvim_buf_set_text.
---
--- Errors mirror tend/api/errors.go: a stale base, a missing/collapsed anchor,
--- or a buffer that is not open is ErrConflict (1002, data ConflictData
--- { uri }); a malformed request (both or neither mode, bad coordinates,
--- overlapping edits) is JSON-RPC invalid params (-32602).
local AnchorStore = require("tend.daemon.anchor_store")
local FileBase = require("tend.daemon.file_base")
local rpc = require("tend.rpc.client")

local M = {}

--- tend/api/errors.go ErrConflict: a mutation's cited base no longer matches.
M.ERR_CONFLICT = 1002

--- An ErrConflict reply for a refused write, carrying ConflictData { uri } so
--- the daemon can tell which file moved on.
--- @param message string
--- @param uri string the buffer's own URI
--- @return tend.rpc.Error err
local function conflict(message, uri)
    return { code = M.ERR_CONFLICT, message = message, data = { uri = uri } }
end

--- A JSON-RPC invalid-params reply for a malformed request.
--- @param message string
--- @return tend.rpc.Error err
local function invalid_params(message)
    return { code = rpc.ERR_INVALID_PARAMS, message = message }
end

--- Whether the user is in Insert/Replace mode in `bufnr` (current window) with
--- the cursor on one of the section's rows [start_line, end_line) — or, for an
--- empty section (start == end), on its slot row start_line.
--- @param bufnr integer
--- @param start_line integer
--- @param end_line integer
--- @return boolean typing
function M.typing_in(bufnr, start_line, end_line)
    local mode = vim.api.nvim_get_mode().mode
    local first = mode:sub(1, 1)
    if first ~= "i" and first ~= "R" then
        return false
    end
    if vim.api.nvim_get_current_buf() ~= bufnr then
        return false
    end
    local row = vim.api.nvim_win_get_cursor(0)[1] - 1
    return row >= start_line and row <= math.max(end_line - 1, start_line)
end

--- @class tend.daemon.FileProvider
--- @field anchors tend.daemon.AnchorStore section anchors (shared with collab mode)
local FileProvider = {}
FileProvider.__index = FileProvider
M.FileProvider = FileProvider

--- @class tend.daemon.FileProviderOpts
--- @field anchors? tend.daemon.AnchorStore Share an anchor store (collab mode, tests).

--- @param opts tend.daemon.FileProviderOpts|nil
--- @return tend.daemon.FileProvider
function FileProvider.new(opts)
    opts = opts or {}
    return setmetatable({
        anchors = opts.anchors or AnchorStore.AnchorStore.new(),
    }, FileProvider)
end

--- Read a file's editor-aware state: a live buffer's content + changedtick when
--- open, else the file's disk bytes + content hash. A file that is neither open
--- nor on disk reports open=false with empty content and no base, so the daemon
--- falls back to disk (an absent file).
--- @param uri string|nil
--- @return table result EditorReadBufferResult { content, base, open }
function FileProvider:read_buffer(uri)
    local bufnr, open, buf_uri = FileBase.resolve(uri)
    if open then
        return {
            content = FileBase.buffer_bytes(bufnr),
            base = { changedtick = vim.api.nvim_buf_get_changedtick(bufnr) },
            open = true,
        }
    end
    local bytes = FileBase.read_bytes(require("tend.uri").to_fname(buf_uri))
    if bytes == nil then
        return { content = "", base = vim.empty_dict(), open = false }
    end
    return {
        content = bytes,
        base = { content_hash = vim.fn.sha256(bytes) },
        open = false,
    }
end

--- Replace an open buffer's whole content, conflict-checked against the cited
--- base. Returns the buffer's new base on success, or a conflict error when the
--- buffer is not open or its changedtick has moved on since the cited base.
--- @param uri string|nil
--- @param content string|nil
--- @param base table|nil wire FileBase the write expects
--- @return table|nil result EditorWriteBufferResult { base }
--- @return tend.rpc.Error|nil err on conflict
function FileProvider:write_buffer(uri, content, base)
    local bufnr, open, buf_uri = FileBase.resolve(uri)
    if not open then
        return nil, conflict("write_buffer: buffer is not open", buf_uri)
    end
    local want = type(base) == "table" and base.changedtick or nil
    if want == nil or want ~= vim.api.nvim_buf_get_changedtick(bufnr) then
        return nil,
            conflict("write_buffer: buffer changedtick mismatch", buf_uri)
    end

    -- A trailing newline is the buffer's endofline, not a stored empty line:
    -- strip it and mirror it in 'eol'/'fixeol' so the file round-trips.
    local text = content or ""
    local has_eol = text:sub(-1) == "\n"
    local body = has_eol and text:sub(1, -2) or text
    vim.api.nvim_buf_set_lines(
        bufnr,
        0,
        -1,
        false,
        vim.split(body, "\n", { plain = true })
    )
    vim.bo[bufnr].eol = has_eol
    vim.bo[bufnr].fixeol = has_eol
    return { base = { changedtick = vim.api.nvim_buf_get_changedtick(bufnr) } }
end

--- Split wire text into buffer lines. The split is literal ("a\n" is "a" plus
--- an empty line), so table.concat(lines, "\n") round-trips to the same bytes
--- and the returned section hash equals sha256(new_text).
--- @param text any wire new_text (a non-string, e.g. JSON null, is "")
--- @return string[] lines
local function split_lines(text)
    return vim.split(type(text) == "string" and text or "", "\n", {
        plain = true,
    })
end

--- A wire string field counts as supplied only when it is a non-empty string
--- (Go omitempty: an omitted field and "" are the same).
--- @param v any
--- @return boolean supplied
local function non_empty_string(v)
    return type(v) == "string" and v ~= ""
end

--- @param v any
--- @return boolean supplied
local function non_empty_list(v)
    return type(v) == "table" and #v > 0
end

--- Anchor mode: replace a tracked section, verified only by its own hash, so
--- edits elsewhere in the buffer (which move changedtick) never invalidate it.
--- base_section_hash is optional (tend/api/editor.go): when supplied it must
--- match the live section, when omitted the patch applies to the live anchor.
--- nvim_buf_set_lines over just the section keeps the cursor, folds, and marks
--- outside it in place; the anchor is then re-placed (same extmark id) over the
--- new span so the caller can chain the next patch on the returned
--- section_hash. See `tend.daemon.anchor_store` for the undo/redo limit.
---
--- Insert-mode guard: while the user is typing (Insert/Replace mode) with the
--- cursor inside the section, the patch is refused as ErrConflict instead of
--- splicing lines under the cursor — that would move text mid-keystroke and
--- fold the agent's replacement into the user's insert undo block. The daemon
--- treats the conflict as "the section changed under the agent" and stages the
--- write as a proposal (collab direct mode), so no work is lost and the user
--- accepts it once they leave Insert mode.
--- @private
--- @param bufnr integer
--- @param buf_uri string
--- @param params table wire EditorPatchBufferParams
--- @return table|nil result
--- @return tend.rpc.Error|nil err
function FileProvider:_patch_anchor(bufnr, buf_uri, params)
    local live = self.anchors:get(bufnr, params.anchor_id)
    if live == nil then
        return nil, conflict("patch_buffer: unknown anchor", buf_uri)
    end
    if M.typing_in(bufnr, live.start_line, live.end_line) then
        return nil,
            conflict("patch_buffer: user is typing in the section", buf_uri)
    end
    if
        non_empty_string(params.base_section_hash)
        and params.base_section_hash ~= live.section_hash
    then
        return nil, conflict("patch_buffer: section hash mismatch", buf_uri)
    end
    local new_lines = split_lines(params.new_text)
    vim.api.nvim_buf_set_lines(
        bufnr,
        live.start_line,
        live.end_line,
        false,
        new_lines
    )
    local range = self.anchors:set(
        bufnr,
        params.anchor_id,
        live.start_line,
        live.start_line + #new_lines
    )
    return {
        base = { changedtick = vim.api.nvim_buf_get_changedtick(bufnr) },
        section_hash = range and range.section_hash or nil,
    }
end

--- A non-negative integer wire coordinate.
--- @param n any
--- @return boolean ok
local function is_index(n)
    return type(n) == "number" and n >= 0 and n == math.floor(n)
end

--- @class tend.daemon.NormalizedEdit
--- @field sl integer start line
--- @field sc integer start byte column
--- @field el integer end line
--- @field ec integer end byte column
--- @field lines string[] replacement text split into lines
--- @field insert boolean zero-length (start == end)
--- @field index integer position in the request's edits

--- Validate one wire TextEdit against the buffer's serialized lines: every
--- coordinate a non-negative integer, start <= end, every line in range, and
--- byte columns within their line. With 'eol' set the serialized text ends in
--- "\n", so line `line_count` is a virtual empty line addressable only at byte
--- column 0 (the EOF position after the final newline).
--- @param bufnr integer
--- @param line_count integer
--- @param has_eol boolean
--- @param e any wire TextEdit
--- @param index integer
--- @return tend.daemon.NormalizedEdit|nil norm
local function normalize_edit(bufnr, line_count, has_eol, e, index)
    if type(e) ~= "table" then
        return nil
    end
    local r = e.range
    local s = type(r) == "table" and r.start or nil
    local f = type(r) == "table" and r["end"] or nil
    if type(s) ~= "table" or type(f) ~= "table" then
        return nil
    end
    local sl, sc, el, ec = s.line, s.byte_col, f.line, f.byte_col
    -- Checked one by one: a table literal of these would hold nil holes that
    -- ipairs stops at, silently skipping the remaining coordinates.
    if
        not is_index(sl)
        or not is_index(sc)
        or not is_index(el)
        or not is_index(ec)
    then
        return nil
    end
    local max_line = has_eol and line_count or line_count - 1
    if sl > max_line or el > max_line then
        return nil
    end
    if el < sl or (el == sl and ec < sc) then
        return nil
    end
    local function line_len(l)
        if l == line_count then
            return 0
        end
        return #vim.api.nvim_buf_get_lines(bufnr, l, l + 1, false)[1]
    end
    if sc > line_len(sl) or ec > line_len(el) then
        return nil
    end
    --- @type tend.daemon.NormalizedEdit
    local norm = {
        sl = sl,
        sc = sc,
        el = el,
        ec = ec,
        lines = split_lines(e.new_text),
        insert = sl == el and sc == ec,
        index = index,
    }
    return norm
end

--- Canonical edit order (tend/internal/patch/patch.go Apply): by start
--- position, then a zero-length insert before an edit that consumes bytes at
--- the same start, then input order.
--- @param a tend.daemon.NormalizedEdit
--- @param b tend.daemon.NormalizedEdit
--- @return boolean before
local function edit_before(a, b)
    if a.sl ~= b.sl then
        return a.sl < b.sl
    end
    if a.sc ~= b.sc then
        return a.sc < b.sc
    end
    if a.insert ~= b.insert then
        return a.insert
    end
    return a.index < b.index
end

--- Range mode: apply non-overlapping byte-range edits computed against the
--- cited changedtick as one transformation. Every edit is validated and the
--- set is sorted canonically before any is applied; they then run in reverse
--- sorted order through nvim_buf_set_text, so earlier positions stay valid,
--- tied inserts keep input order, and an insert lands before a replacement at
--- the same start. The cursor and extmarks outside the edits stay put.
---
--- An edit reaching the virtual EOF line (only with 'eol') runs against a
--- temporarily materialized empty last line; afterwards a trailing empty line
--- is folded back into 'eol', or 'eol'/'fixeol' are cleared when the final
--- newline was removed, so buffer_bytes matches the patched serialization.
--- @param bufnr integer
--- @param buf_uri string
--- @param params table wire EditorPatchBufferParams
--- @return table|nil result
--- @return tend.rpc.Error|nil err
local function patch_edits(bufnr, buf_uri, params)
    local want = type(params.base) == "table" and params.base.changedtick or nil
    if want == nil or want ~= vim.api.nvim_buf_get_changedtick(bufnr) then
        return nil,
            conflict("patch_buffer: buffer changedtick mismatch", buf_uri)
    end
    local line_count = vim.api.nvim_buf_line_count(bufnr)
    local has_eol = vim.bo[bufnr].eol
    --- @type tend.daemon.NormalizedEdit[]
    local edits = {}
    local touches_eof = false
    for i, e in ipairs(params.edits) do
        local norm = normalize_edit(bufnr, line_count, has_eol, e, i)
        if norm == nil then
            return nil, invalid_params("patch_buffer: invalid edit range")
        end
        touches_eof = touches_eof or norm.el == line_count
        table.insert(edits, norm)
    end
    table.sort(edits, edit_before)
    for i = 2, #edits do
        local prev, cur = edits[i - 1], edits[i]
        if cur.sl < prev.el or (cur.sl == prev.el and cur.sc < prev.ec) then
            return nil, invalid_params("patch_buffer: overlapping edits")
        end
    end

    if touches_eof then
        vim.api.nvim_buf_set_lines(bufnr, line_count, line_count, false, { "" })
    end
    for i = #edits, 1, -1 do
        local e = edits[i]
        vim.api.nvim_buf_set_text(bufnr, e.sl, e.sc, e.el, e.ec, e.lines)
    end
    if touches_eof then
        local n = vim.api.nvim_buf_line_count(bufnr)
        local last = vim.api.nvim_buf_get_lines(bufnr, n - 1, n, false)[1]
        local eol = n > 1 and last == ""
        if eol then
            vim.api.nvim_buf_set_lines(bufnr, n - 1, n, false, {})
        end
        vim.bo[bufnr].eol = eol
        vim.bo[bufnr].fixeol = eol
    end
    return { base = { changedtick = vim.api.nvim_buf_get_changedtick(bufnr) } }
end

--- Apply a region-scoped patch to an open buffer (editor.patch_buffer). Anchor
--- mode (anchor_id set) replaces a tracked section, verified by its section
--- hash when one is cited; range mode (non-empty edits) applies byte-range
--- edits verified by the buffer changedtick. Both or neither is malformed and
--- rejected before the buffer is touched.
--- @param params table|nil wire EditorPatchBufferParams
--- @return table|nil result EditorPatchBufferResult { base, section_hash? }
--- @return tend.rpc.Error|nil err ErrConflict or invalid params
function FileProvider:patch_buffer(params)
    params = type(params) == "table" and params or {}
    local anchor_mode = non_empty_string(params.anchor_id)
    local edits_mode = non_empty_list(params.edits)
    if anchor_mode and edits_mode then
        return nil,
            invalid_params("patch_buffer: anchor_id and edits are exclusive")
    end
    if not anchor_mode and not edits_mode then
        return nil,
            invalid_params("patch_buffer: need an anchor_id or non-empty edits")
    end
    local bufnr, open, buf_uri = FileBase.resolve(params.uri)
    if not open then
        return nil, conflict("patch_buffer: buffer is not open", buf_uri)
    end
    if anchor_mode then
        return self:_patch_anchor(bufnr, buf_uri, params)
    end
    return patch_edits(bufnr, buf_uri, params)
end

return M

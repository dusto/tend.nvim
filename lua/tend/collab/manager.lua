--- Buffer-scoped controller for document-first collaborative editing (:TendCollab).
---
--- Owns per-buffer collab state (live section geometry, daemon doc-stream
--- subscription, agent status/proposals/comments, buffer-local keymaps, and
--- inline overlays) on the Manager instance — never module-level mutable state.
--- Shares the FileProvider's AnchorStore so daemon `editor.patch_buffer` calls
--- resolve the exact extmarks placed here.
local BufHelpers = require("tend.utils.buf_helpers")
local Config = require("tend.config")
local DiffReview = require("tend.ui.diff_review")
local Logger = require("tend.utils.logger")
local OverlayMod = require("tend.collab.overlay")
local Parser = require("tend.collab.parser")
local RosterMod = require("tend.collab.roster")
local Uri = require("tend.uri")

local M = {}

local APPLY_MODES = { "staged", "direct", "gated" }
local VALID_APPLY_MODES = { staged = true, direct = true, gated = true }
local NS_DELEGATE_TEMP =
    vim.api.nvim_create_namespace("tend_collab_delegate_tmp")

--- @class tend.collab.WorkspaceRef
--- @field workspace_id string
--- @field worktree_root string

--- @class tend.collab.ManagerDeps
--- @field request fun(method: string, params: table, cb: fun(err: tend.rpc.Error|nil, result: any)|nil)
--- @field subscriber { track: fun(self: any, spec: tend.rpc.TrackedStream), untrack: fun(self: any, stream_id: string) }
--- @field anchors tend.daemon.AnchorStore
--- @field workspace fun(): table|nil
--- @field start_session fun(provider: string, cb: fun(session_id: string|nil), workspace?: tend.collab.WorkspaceRef)
--- @field default_provider fun(): string|nil
--- @field show_diff? fun(change_set_id: string, files: tend.ui.DiffReview.File[])
--- @field config? tend.UserConfig.Collab
--- @field sync_delay_ms? integer

--- @class tend.collab.SectionState
--- @field state? string
--- @field message? string
--- @field owner_session_id? string

--- @class tend.collab.SectionSession
--- @field provider string
--- @field session_id string

--- @class tend.collab.InstalledKeymap
--- @field mode string
--- @field lhs string
--- @field prev? table previous buffer-local maparg dict to restore on teardown

--- @class tend.collab.UriQueue
--- @field busy boolean
--- @field queue (fun(done: fun()))[]

--- @class tend.collab.DocState
--- @field bufnr integer
--- @field uri string
--- @field workspace_id string
--- @field worktree_root string
--- @field apply_mode string
--- @field trigger_mode string
--- @field stream_id? string
--- @field open_in_flight boolean
--- @field open_succeeded boolean
--- @field needs_reopen boolean
--- @field conn_epoch integer
--- @field sync_active_waiters (fun(ok: boolean))[]
--- @field sections tend.collab.Section[]
--- @field last_wire_anchors? table[]
--- @field sync_in_flight boolean
--- @field sync_resync boolean
--- @field sync_waiters (fun(ok: boolean))[]
--- @field states table<string, tend.collab.SectionState>
--- @field proposals tend.collab.Proposal[]
--- @field comments tend.collab.Comment[]
--- @field dispatched_fingerprints table<string, string>
--- @field in_flight_dispatches table<string, string>
--- @field sessions table<string, tend.collab.SectionSession>
--- @field overlay tend.collab.Overlay
--- @field augroup integer
--- @field sync_timer? uv.uv_timer_t
--- @field keymaps tend.collab.InstalledKeymap[]

--- @class tend.collab.DelegateOpts
--- @field line1? integer 1-based inclusive start line (wraps range when set with line2)
--- @field line2? integer 1-based inclusive end line
--- @field id? string
--- @field role? string
--- @field provider? string
--- @field mode? string
--- @field prompt? string

--- @class tend.collab.Manager
--- @field private deps tend.collab.ManagerDeps
--- @field private docs table<integer, tend.collab.DocState>
--- @field private uri_queues table<string, tend.collab.UriQueue>
--- @field private roster tend.collab.Roster
local Manager = {}
Manager.__index = Manager
M.Manager = Manager

--- @param deps tend.collab.ManagerDeps
--- @return tend.collab.Manager manager
function Manager.new(deps)
    --- @type tend.collab.Manager
    local self = setmetatable({
        deps = deps,
        docs = {},
        uri_queues = {},
        roster = RosterMod.Roster.new(),
    }, Manager)
    return self
end

--- @param bufnr integer|nil
--- @return integer resolved
local function resolve_bufnr(bufnr)
    if bufnr == nil or bufnr == 0 then
        return vim.api.nvim_get_current_buf()
    end
    return bufnr
end

--- Convert a parsed section to the wire api.CollabAnchor payload (omitting
--- parser-internal fields like header_line/fenced).
--- @param s tend.collab.Section
--- @return table anchor
local function section_to_wire(s)
    return {
        id = s.id,
        heading = s.heading,
        level = s.level,
        start_line = s.start_line,
        end_line = s.end_line,
        role = s.role,
        provider = s.provider,
        mode = s.mode,
        prompt = s.prompt,
        prompt_hash = s.prompt_hash,
        section_hash = s.section_hash,
    }
end

--- Whether a section carries an @tend directive (fenced or single-line).
--- @param s tend.collab.Section
--- @return boolean is_directive
local function is_directive_section(s)
    return s.fenced == true
        or s.role ~= nil
        or s.provider ~= nil
        or s.mode ~= nil
        or s.prompt ~= nil
end

--- Fingerprint of a directive's dispatchable configuration (prompt + effective
--- provider + role + mode) so editing any of them triggers a fresh dispatch.
--- @param s tend.collab.Section
--- @param effective_provider string
--- @return string fingerprint
local function directive_fingerprint(s, effective_provider)
    return table.concat({
        s.prompt_hash or "",
        effective_provider,
        s.role or "",
        s.mode or "",
    }, "\0")
end

--- Strip a trailing disambiguation suffix (`-2`, `-3`, ...) from a section id.
--- @param id string
--- @return string base
local function strip_id_suffix(id)
    local base = id:gsub("%-%d+$", "")
    return base ~= "" and base or id
end

--- Base id prefix for a parsed section (for disambiguating collisions).
--- @param s tend.collab.Section
--- @return string base
local function section_id_base(s)
    if not s.fenced and s.heading and s.heading ~= "" then
        return "sec-" .. Parser.slug(s.heading)
    end
    return strip_id_suffix(s.id)
end

--- Whether section `s` declares an explicit `id=...` attribute in `lines`.
--- @param lines string[]
--- @param s tend.collab.Section
--- @return string|nil explicit_id
local function explicit_section_id(lines, s)
    local d_line = s.fenced and lines[s.header_line + 1]
        or lines[s.header_line + 2]
    if d_line == nil then
        return nil
    end
    local d = Parser.parse_directive(d_line)
    if d and d.kind == "" and d.attrs.id and d.attrs.id ~= "" then
        return d.attrs.id
    end
    return nil
end

--- Whether a newly parsed section `s` is structurally compatible with a prior
--- section `prev` (same fence kind, honoring explicit `id=` edits, and same
--- heading/base id).
--- @param prev tend.collab.Section
--- @param s tend.collab.Section
--- @param explicit_id string|nil
--- @return boolean compatible
local function sections_compatible(prev, s, explicit_id)
    if (prev.fenced == true) ~= (s.fenced == true) then
        return false
    end
    if explicit_id ~= nil and explicit_id ~= prev.id then
        return false
    end
    if not s.fenced then
        return prev.heading == s.heading
    end
    return strip_id_suffix(prev.id) == strip_id_suffix(s.id)
end

--- Pending proposals for a section, oldest first.
--- @param doc tend.collab.DocState
--- @param section_id string
--- @return tend.collab.Proposal[] proposals
local function section_proposals(doc, section_id)
    local out = {}
    for _, p in ipairs(doc.proposals) do
        if p.section_id == section_id then
            table.insert(out, p)
        end
    end
    return out
end

--- Comments for a section.
--- @param doc tend.collab.DocState
--- @param section_id string
--- @return tend.collab.Comment[] comments
local function section_comments(doc, section_id)
    local out = {}
    for _, c in ipairs(doc.comments) do
        if c.section_id == section_id then
            table.insert(out, c)
        end
    end
    return out
end

--- Whether `doc` currently holds daemon state (lease/status/proposals) for `id`.
--- @param doc tend.collab.DocState
--- @param id string
--- @return boolean has_state
local function has_active_state(doc, id)
    if #section_proposals(doc, id) > 0 then
        return true
    end
    local st = doc.states[id]
    return st ~= nil and st.state ~= nil and st.state ~= ""
end

--- Reconcile newly parsed sections against existing live AnchorStore extmarks
--- so inserting a duplicate heading above an existing section never steals the
--- existing section's ID (and its daemon proposals/leases). Existing sections
--- keep their live IDs; newly inserted duplicates receive fresh disambiguated
--- IDs.
--- @param anchors tend.daemon.AnchorStore
--- @param doc tend.collab.DocState
--- @param lines string[]
--- @param parsed tend.collab.Section[]
--- @return tend.collab.Section[] reconciled
local function reconcile_sections(anchors, doc, lines, parsed)
    --- @type table<string, tend.daemon.AnchorEntry>
    local live_by_id = {}
    for _, entry in ipairs(anchors:list(doc.bufnr)) do
        live_by_id[entry.anchor_id] = entry
    end

    --- @type table<integer, string|nil>
    local explicit_ids = {}
    for i, s in ipairs(parsed) do
        explicit_ids[i] = explicit_section_id(lines, s)
    end

    --- @type table<integer, string>
    local assigned = {}
    --- @type table<string, boolean>
    local used = {}
    --- @type table<string, boolean>
    local matched_prev = {}

    -- Pass 1: exact live extmark span match (handles shifted untouched or
    -- internally edited sections, including empty sections).
    for _, prev in ipairs(doc.sections) do
        local live = live_by_id[prev.id]
        if live ~= nil then
            for i, s in ipairs(parsed) do
                if
                    assigned[i] == nil
                    and s.start_line == live.start_line
                    and s.end_line == live.end_line
                    and sections_compatible(prev, s, explicit_ids[i])
                then
                    assigned[i] = prev.id
                    used[prev.id] = true
                    matched_prev[prev.id] = true
                    break
                end
            end
        end
    end

    -- Pass 2: overlapping live extmark match (handles splitting a section).
    for _, prev in ipairs(doc.sections) do
        if not matched_prev[prev.id] then
            local live = live_by_id[prev.id]
            if live ~= nil and live.end_line > live.start_line then
                local best_i = nil
                local best_score = 0
                for i, s in ipairs(parsed) do
                    if
                        assigned[i] == nil
                        and sections_compatible(prev, s, explicit_ids[i])
                    then
                        local ov = math.min(s.end_line, live.end_line)
                            - math.max(s.start_line, live.start_line)
                        if ov > 0 then
                            local score = ov
                                + (
                                    s.start_line == live.start_line
                                        and 100000
                                    or 0
                                )
                            if score > best_score then
                                best_score = score
                                best_i = i
                            end
                        end
                    end
                end
                if best_i ~= nil then
                    assigned[best_i] = prev.id
                    used[prev.id] = true
                    matched_prev[prev.id] = true
                end
            end
        end
    end

    -- Pass 2b: in-place single-line replacement collapsed the extmark, but the
    -- heading/fence itself stayed at the same header_line.
    for _, prev in ipairs(doc.sections) do
        if not matched_prev[prev.id] and live_by_id[prev.id] == nil then
            for i, s in ipairs(parsed) do
                if
                    assigned[i] == nil
                    and s.header_line == prev.header_line
                    and sections_compatible(prev, s, explicit_ids[i])
                then
                    assigned[i] = prev.id
                    used[prev.id] = true
                    matched_prev[prev.id] = true
                    break
                end
            end
        end
    end

    -- Pass 3: assign remaining (newly inserted) sections, disambiguating any
    -- collision against already-used IDs, surviving live anchors, or unmatched
    -- IDs that still hold daemon proposals/leases.
    local function taken(cand)
        return used[cand] == true
            or (live_by_id[cand] ~= nil and not matched_prev[cand])
            or (not matched_prev[cand] and has_active_state(doc, cand))
    end

    for i, s in ipairs(parsed) do
        if assigned[i] == nil then
            if not taken(s.id) then
                assigned[i] = s.id
                used[s.id] = true
            else
                local base = section_id_base(s)
                local cand = base
                local n = 1
                while taken(cand) do
                    n = n + 1
                    cand = base .. "-" .. n
                end
                assigned[i] = cand
                used[cand] = true
            end
        end
    end

    for i, s in ipairs(parsed) do
        s.id = assigned[i]
    end
    return parsed
end

--- Extract a display string for a configured KeymapValue.
--- @param value tend.UserConfig.KeymapValue|nil
--- @param fallback string
--- @return string label
local function keymap_label(value, fallback)
    if type(value) == "string" then
        return value ~= "" and value or fallback
    end
    if type(value) == "table" and value[1] ~= nil then
        local first = value[1]
        if type(first) == "string" and first ~= "" then
            return first
        end
        if type(first) == "table" and type(first[1]) == "string" then
            return first[1]
        end
    end
    return fallback
end

--- Expand a KeymapValue into deduplicated single-mode { lhs, mode } bindings.
--- Explicit `mode` fields on KeymapEntry items are honoured verbatim rather
--- than replaced by `default_modes`.
--- @param value tend.UserConfig.KeymapValue|nil
--- @param default_modes string[]
--- @return { lhs: string, mode: string }[] bindings
local function expand_keymaps(value, default_modes)
    if value == nil or value == "" then
        return {}
    end
    --- @type (string|tend.UserConfig.KeymapEntry)[]
    local items
    if type(value) == "string" then
        items = { value }
    else
        items = value --[[@as (string|tend.UserConfig.KeymapEntry)[] ]]
    end
    --- @type { lhs: string, mode: string }[]
    local out = {}
    --- @type table<string, boolean>
    local seen = {}
    local function push(lhs, modes)
        if lhs == "" then
            return
        end
        local mode_list = type(modes) == "string" and { modes } or modes
        for _, m in ipairs(mode_list) do
            local key = m .. "\0" .. lhs
            if not seen[key] then
                seen[key] = true
                table.insert(out, { lhs = lhs, mode = m })
            end
        end
    end
    for _, item in ipairs(items) do
        if type(item) == "table" and type(item[1]) == "string" then
            push(item[1], item.mode or default_modes)
        elseif type(item) == "string" then
            push(item, default_modes)
        end
    end
    return out
end

--- Find a window in the current tabpage displaying `bufnr`, preferring the
--- current window.
--- @param bufnr integer
--- @return integer|nil winid
local function find_buf_win(bufnr)
    if vim.api.nvim_get_current_buf() == bufnr then
        return vim.api.nvim_get_current_win()
    end
    for _, winid in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_get_buf(winid) == bufnr then
            return winid
        end
    end
    return nil
end

--- 0-indexed cursor row in `bufnr`, or nil if not visible in the current tab.
--- @param bufnr integer
--- @return integer|nil row
local function cursor_row(bufnr)
    local winid = find_buf_win(bufnr)
    if winid == nil then
        return nil
    end
    return vim.api.nvim_win_get_cursor(winid)[1] - 1
end

--- Jump a window displaying `bufnr` to 0-indexed `row`.
--- @param bufnr integer
--- @param row integer
--- @param preferred_win integer|nil
local function jump_to_row(bufnr, row, preferred_win)
    if not vim.api.nvim_buf_is_valid(bufnr) then
        return
    end
    local winid = nil
    if
        preferred_win
        and vim.api.nvim_win_is_valid(preferred_win)
        and vim.api.nvim_win_get_tabpage(preferred_win)
            == vim.api.nvim_get_current_tabpage()
    then
        winid = preferred_win
        if vim.api.nvim_win_get_buf(winid) ~= bufnr then
            vim.api.nvim_win_set_buf(winid, bufnr)
        end
    else
        winid = find_buf_win(bufnr)
        if winid == nil then
            winid = vim.api.nvim_get_current_win()
            vim.api.nvim_win_set_buf(winid, bufnr)
        end
    end
    vim.api.nvim_set_current_win(winid)
    local count = math.max(vim.api.nvim_buf_line_count(bufnr), 1)
    local target = math.min(math.max(row + 1, 1), count)
    vim.api.nvim_win_set_cursor(winid, { target, 0 })
end

--- Build the agent prompt for a collaborative section directive: names the
--- document URI, target section_id, role, instructions, lightweight document
--- outline, current section body, and the collab MCP tools.
--- @param uri string
--- @param section tend.collab.Section
--- @param sections tend.collab.Section[]
--- @param body string[]
--- @return string text
function M.build_prompt(uri, section, sections, body)
    local lines = {
        string.format(
            'You are collaborating on document %s, assigned to section_id "%s".',
            uri,
            section.id
        ),
    }
    if section.role and section.role ~= "" then
        table.insert(lines, "role: " .. section.role)
    end
    if section.prompt and section.prompt ~= "" then
        table.insert(lines, "")
        table.insert(lines, "Instructions:")
        table.insert(lines, section.prompt)
    end
    table.insert(lines, "")
    table.insert(lines, "Document outline:")
    for _, s in ipairs(sections) do
        local label = "- " .. s.id
        if s.heading and s.heading ~= "" then
            local prefix = s.level and (string.rep("#", s.level) .. " ") or ""
            label = label .. ": " .. prefix .. s.heading
        end
        table.insert(lines, label)
    end
    table.insert(lines, "")
    table.insert(lines, "Current section body:")
    table.insert(lines, table.concat(body, "\n"))
    table.insert(lines, "")
    table.insert(
        lines,
        table.concat({
            "Use the document collaboration tools on this URI and section_id:",
            "- doc_set_status to report progress (working, needs_input, done)",
            "- doc_read_section to re-read your or another section's current text and hash",
            "- doc_write_section to submit your updated section body (using the latest base_section_hash)",
            "- doc_post_comment to leave review feedback without overwriting",
            "Edit only your assigned section.",
        }, "\n")
    )
    return table.concat(lines, "\n")
end

--- @private
--- @return tend.UserConfig.Collab config
function Manager:_config()
    return self.deps.config or Config.collab
end

--- @private
--- Serialize async open/close operations on the same URI strictly FIFO.
--- @param uri string
--- @param fn fun(done: fun())
function Manager:_enqueue_uri(uri, fn)
    local q = self.uri_queues[uri]
    if q == nil then
        q = { busy = false, queue = {} }
        self.uri_queues[uri] = q
    end
    table.insert(q.queue, fn)
    if q.busy then
        return
    end
    local function pump()
        if self.uri_queues[uri] ~= q then
            return
        end
        local next_fn = table.remove(q.queue, 1)
        if next_fn == nil then
            q.busy = false
            self.uri_queues[uri] = nil
            return
        end
        q.busy = true
        local finished = false
        next_fn(function()
            if finished then
                return
            end
            finished = true
            pump()
        end)
    end
    pump()
end

--- @private
--- @param anchors tend.daemon.AnchorStore
--- @param doc tend.collab.DocState
--- @param s tend.collab.Section
--- @return integer start_line
--- @return integer end_line
local function live_range(anchors, doc, s)
    local live = anchors:get(doc.bufnr, s.id)
    if live then
        return live.start_line, live.end_line
    end
    return s.start_line, s.end_line
end

--- Find the section spanning 0-indexed `row` using freshly parsed ranges
--- directly (without consulting potentially stale AnchorStore extmarks).
--- @param sections tend.collab.Section[]
--- @param row integer
--- @return tend.collab.Section|nil section
local function find_parsed_section_at_row(sections, row)
    for i, s in ipairs(sections) do
        local top = math.min(s.header_line, s.start_line)
        local bottom = math.max(s.end_line - 1, s.start_line - 1, top)
        if s.fenced then
            local next_sec = sections[i + 1]
            local fence_end = s.end_line
            if next_sec == nil or fence_end < next_sec.header_line then
                bottom = math.max(bottom, fence_end)
            end
        end
        if row >= top and row <= bottom then
            return s
        end
    end
    return nil
end

--- Find the section spanning 0-indexed `row` within `sections`.
--- @param anchors tend.daemon.AnchorStore
--- @param doc tend.collab.DocState
--- @param sections tend.collab.Section[]
--- @param row integer
--- @return tend.collab.Section|nil section
local function find_section_at_row(anchors, doc, sections, row)
    for i, s in ipairs(sections) do
        local s_line, e_line = live_range(anchors, doc, s)
        local top = math.min(s.header_line, s_line)
        local bottom = math.max(e_line - 1, s_line - 1, top)
        if s.fenced then
            local next_sec = sections[i + 1]
            local fence_end = e_line
            if next_sec == nil or fence_end < next_sec.header_line then
                bottom = math.max(bottom, fence_end)
            end
        end
        if row >= top and row <= bottom then
            return s
        end
    end
    return nil
end

--- @private
--- Find the section spanning 0-indexed `row`, including its heading/directive
--- lines and (for fenced blocks) its closing `@tend:end` line.
--- @param doc tend.collab.DocState
--- @param row integer
--- @return tend.collab.Section|nil section
function Manager:_section_at_row(doc, row)
    return find_section_at_row(self.deps.anchors, doc, doc.sections, row)
end

--- @private
--- Redraw the buffer's collab overlays from current state.
--- @param doc tend.collab.DocState
function Manager:_render(doc)
    local km = self:_config().keymaps
    --- @type tend.collab.OverlaySection[]
    local sections = {}
    for _, s in ipairs(doc.sections) do
        local s_line, e_line = live_range(self.deps.anchors, doc, s)
        local st = doc.states[s.id]
        --- @type tend.collab.OverlaySection
        local entry = {
            id = s.id,
            role = s.role,
            provider = s.provider,
            start_line = s_line,
            end_line = e_line,
            state = st and st.state or nil,
            message = st and st.message or nil,
            proposals = section_proposals(doc, s.id),
            comments = section_comments(doc, s.id),
        }
        table.insert(sections, entry)
    end
    --- @type tend.collab.OverlayView
    local view = {
        mode = doc.apply_mode,
        sections = sections,
        keys = {
            accept = keymap_label(km.accept, "ga"),
            reject = keymap_label(km.reject, "gr"),
            diff = keymap_label(km.diff, "gd"),
        },
    }
    doc.overlay:render(view)
end

--- @private
--- Add or replace a pending proposal on `doc` (preserving oldest-first order).
--- @param doc tend.collab.DocState
--- @param proposal tend.collab.Proposal
local function upsert_proposal(doc, proposal)
    for i, existing in ipairs(doc.proposals) do
        if existing.proposal_id == proposal.proposal_id then
            doc.proposals[i] = proposal
            return
        end
    end
    table.insert(doc.proposals, proposal)
end

--- @private
--- Clear a cached "staged" status banner once no pending proposals remain for
--- `section_id`.
--- @param doc tend.collab.DocState
--- @param section_id string
local function clear_stale_staged_state(doc, section_id)
    if #section_proposals(doc, section_id) == 0 then
        local st = doc.states[section_id]
        if st and st.state == "staged" then
            doc.states[section_id] = nil
        end
    end
end

--- @private
--- Remove a proposal by id and clear any now-stale "staged" banner.
--- @param doc tend.collab.DocState
--- @param proposal_id string
--- @param fallback_section_id string|nil
local function remove_proposal(doc, proposal_id, fallback_section_id)
    local section_id = fallback_section_id
    for i, existing in ipairs(doc.proposals) do
        if existing.proposal_id == proposal_id then
            section_id = existing.section_id
            table.remove(doc.proposals, i)
            break
        end
    end
    if section_id ~= nil then
        clear_stale_staged_state(doc, section_id)
    end
end

--- @private
--- Add or update a comment on `doc`.
--- @param doc tend.collab.DocState
--- @param comment tend.collab.Comment
local function upsert_comment(doc, comment)
    for i, existing in ipairs(doc.comments) do
        if existing.comment_id == comment.comment_id then
            doc.comments[i] = comment
            return
        end
    end
    table.insert(doc.comments, comment)
end

--- @private
--- Handle one doc-stream event from the daemon.
--- @param bufnr integer
--- @param event table
function Manager:_on_event(bufnr, event)
    local doc = self.docs[bufnr]
    if doc == nil or type(event) ~= "table" then
        return
    end
    local p = type(event.payload) == "table" and event.payload or {}
    if event.type == "collab_agent_status" then
        if type(p.section_id) == "string" then
            doc.states[p.section_id] = {
                state = p.state,
                message = p.message,
                owner_session_id = p.session_id,
            }
            self:_render(doc)
        end
    elseif event.type == "collab_proposal_created" then
        if type(p.proposal) == "table" then
            upsert_proposal(doc, p.proposal)
            self:_render(doc)
        end
    elseif event.type == "collab_proposal_resolved" then
        if type(p.proposal_id) == "string" then
            remove_proposal(
                doc,
                p.proposal_id,
                type(p.section_id) == "string" and p.section_id or nil
            )
            self:_render(doc)
        end
    elseif event.type == "collab_comment_added" then
        if type(p.comment) == "table" then
            upsert_comment(doc, p.comment)
            self:_render(doc)
        end
    elseif event.type == "collab_section_applied" then
        if type(p.section_id) == "string" then
            local live = self.deps.anchors:get(bufnr, p.section_id)
            local s_line, e_line = nil, nil
            if live then
                s_line, e_line = live.start_line, live.end_line
            else
                for _, s in ipairs(doc.sections) do
                    if s.id == p.section_id then
                        s_line, e_line = s.start_line, s.end_line
                        break
                    end
                end
            end
            if s_line ~= nil and e_line ~= nil then
                doc.overlay:flash(s_line, e_line)
            end
            self:_render(doc)
        end
    end
end

--- Snapshot an existing buffer-local mapping for `(mode, lhs)` in `bufnr`, or
--- nil if none (or only a global mapping) exists.
--- @param bufnr integer
--- @param mode string
--- @param lhs string
--- @return table|nil saved
local function snapshot_buf_keymap(bufnr, mode, lhs)
    local saved = BufHelpers.execute_on_buffer(bufnr, function()
        return vim.fn.maparg(lhs, mode, false, true)
    end)
    if type(saved) == "table" and saved.buffer == 1 then
        return saved
    end
    return nil
end

--- Restore a previously snapshotted buffer-local mapping onto `bufnr`.
--- @param bufnr integer
--- @param mode string
--- @param lhs string
--- @param saved table
local function restore_buf_keymap(bufnr, mode, lhs, saved)
    local rhs = saved.callback or saved.rhs
    if rhs == nil then
        BufHelpers.keymap_del(bufnr, mode, lhs)
        return
    end
    --- @type vim.keymap.set.Opts
    local opts = {
        remap = saved.noremap == 0,
        silent = saved.silent == 1,
        nowait = saved.nowait == 1,
        expr = saved.expr == 1,
        desc = saved.desc,
    }
    if saved.expr == 1 and saved.replace_keycodes ~= nil then
        opts.replace_keycodes = saved.replace_keycodes ~= 0
    end
    BufHelpers.keymap_set(bufnr, mode, lhs, rhs, opts)
end

--- @private
--- Install buffer-local collab keymaps, snapshotting any displaced buffer-local
--- mappings so teardown restores them cleanly.
--- @param doc tend.collab.DocState
function Manager:_install_keymaps(doc)
    local bufnr = doc.bufnr
    local km = self:_config().keymaps
    --- @type table<string, boolean>
    local recorded = {}

    local function set_one(mode, lhs, fn, desc)
        local key = mode .. "\0" .. lhs
        if not recorded[key] then
            recorded[key] = true
            table.insert(doc.keymaps, {
                mode = mode,
                lhs = lhs,
                prev = snapshot_buf_keymap(bufnr, mode, lhs),
            })
        end
        BufHelpers.keymap_set(bufnr, mode, lhs, fn, { desc = desc })
    end

    local function bind(value, fn, desc)
        for _, b in ipairs(expand_keymaps(value, { "n" })) do
            set_one(b.mode, b.lhs, fn, desc)
        end
    end

    local function delegate_normal()
        self:delegate(bufnr, {})
    end
    local function delegate_visual()
        local vline = vim.fn.getpos("v")[2]
        local cline = vim.fn.getpos(".")[2]
        local line1 = math.min(vline, cline)
        local line2 = math.max(vline, cline)
        BufHelpers.feed_ESC_key()
        self:delegate(bufnr, { line1 = line1, line2 = line2 })
    end
    for _, b in ipairs(expand_keymaps(km.delegate, { "n", "x" })) do
        if b.mode == "x" or b.mode == "v" then
            set_one(
                b.mode,
                b.lhs,
                delegate_visual,
                "tend: wrap selection in @tend directive"
            )
        else
            set_one(
                b.mode,
                b.lhs,
                delegate_normal,
                "tend: insert @tend directive"
            )
        end
    end

    bind(km.run, function()
        self:run_directive(bufnr, false)
    end, "tend: run directive under cursor")
    bind(km.run_all, function()
        self:run_directive(bufnr, true)
    end, "tend: run all changed directives")
    bind(km.accept, function()
        self:accept_under_cursor(bufnr)
    end, "tend: accept collab proposal")
    bind(km.reject, function()
        self:reject_under_cursor(bufnr)
    end, "tend: reject collab proposal")
    bind(km.diff, function()
        self:diff_under_cursor(bufnr)
    end, "tend: diff collab proposal")
    bind(km.next_section, function()
        self:jump_next(bufnr)
    end, "tend: next collab section")
    bind(km.prev_section, function()
        self:jump_prev(bufnr)
    end, "tend: previous collab section")
    bind(km.roster, function()
        self:open_roster(bufnr)
    end, "tend: open collab roster")
    bind(km.toggle_mode, function()
        self:toggle_mode(bufnr)
    end, "tend: cycle collab apply mode")
end

--- @private
--- Schedule a debounced anchor sync for `bufnr`.
--- @param doc tend.collab.DocState
function Manager:_schedule_sync(doc)
    local delay = self.deps.sync_delay_ms or 300
    if doc.sync_timer == nil then
        doc.sync_timer = vim.uv.new_timer()
    end
    local timer = doc.sync_timer
    if timer == nil then
        return
    end
    timer:stop()
    timer:start(delay, 0, function()
        vim.schedule(function()
            if self.docs[doc.bufnr] == doc then
                self:sync(doc.bufnr)
            end
        end)
    end)
end

--- @private
--- Notify a list of sync waiter callbacks.
--- @param waiters (fun(ok: boolean))[]
--- @param ok boolean
local function notify_waiters(waiters, ok)
    for _, cb in ipairs(waiters) do
        cb(ok)
    end
end

--- @private
--- Tear down local state for `bufnr` without notifying the daemon.
--- @param bufnr integer
function Manager:_teardown(bufnr)
    local doc = self.docs[bufnr]
    if doc == nil then
        return
    end
    self.docs[bufnr] = nil
    local waiters = doc.sync_waiters
    doc.sync_waiters = {}
    doc.sync_resync = false
    if doc.sync_timer then
        doc.sync_timer:stop()
        doc.sync_timer:close()
        doc.sync_timer = nil
    end
    pcall(vim.api.nvim_del_augroup_by_id, doc.augroup)
    if doc.stream_id and doc.stream_id ~= "" then
        self.deps.subscriber:untrack(doc.stream_id)
    end
    self.deps.anchors:clear(bufnr)
    doc.overlay:clear()
    if vim.api.nvim_buf_is_valid(bufnr) then
        vim.b[bufnr].tend_collab_mode = nil
        for _, km in ipairs(doc.keymaps) do
            if km.prev then
                restore_buf_keymap(bufnr, km.mode, km.lhs, km.prev)
            else
                BufHelpers.keymap_del(bufnr, km.mode, km.lhs)
            end
        end
    end
    notify_waiters(waiters, false)
end

--- Whether collab mode is currently open on `bufnr`.
--- @param bufnr integer|nil
--- @return boolean open
function Manager:is_open(bufnr)
    return self.docs[resolve_bufnr(bufnr)] ~= nil
end

--- Whether `path` lies inside `root` (or equals `root`).
--- @param path string|nil
--- @param root string|nil
--- @return boolean inside
local function path_in_root(path, root)
    if not path or path == "" or not root or root == "" then
        return false
    end
    local norm_path = vim.fs.normalize(path)
    local norm_root = vim.fs.normalize(root):gsub("/+$", "")
    return norm_path == norm_root or vim.startswith(norm_path, norm_root .. "/")
end

--- Enable collab mode on `bufnr`: anchor every section, open the document on
--- the daemon, subscribe to its doc stream, and install buffer-local keymaps.
--- @param bufnr integer|nil
--- @param opts { apply_mode?: string, trigger_mode?: string, workspace?: tend.collab.WorkspaceRef }|nil
function Manager:open(bufnr, opts)
    bufnr = resolve_bufnr(bufnr)
    if not vim.api.nvim_buf_is_valid(bufnr) then
        return
    end
    local ws = (opts and opts.workspace) or self.deps.workspace()
    if not ws then
        Logger.notify(
            "tend: no open workspace; run :TendConnect first",
            vim.log.levels.WARN
        )
        return
    end
    if vim.api.nvim_buf_get_name(bufnr) == "" then
        Logger.notify(
            "tend: save the buffer to a file before enabling collab mode",
            vim.log.levels.WARN
        )
        return
    end
    local cfg = self:_config()
    local apply_mode = (opts and opts.apply_mode) or cfg.apply_mode or "staged"
    if not VALID_APPLY_MODES[apply_mode] then
        Logger.notify(
            "tend: unknown collab apply mode: " .. tostring(apply_mode),
            vim.log.levels.WARN
        )
        return
    end
    local trigger_mode = (opts and opts.trigger_mode)
        or cfg.trigger_mode
        or "manual"

    if self.docs[bufnr] then
        self:_teardown(bufnr)
    end

    local uri = Uri.from_bufnr(bufnr)
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local sections = Parser.parse(lines)
    for _, s in ipairs(sections) do
        self.deps.anchors:set(bufnr, s.id, s.start_line, s.end_line)
    end
    local wire_anchors = vim.tbl_map(section_to_wire, sections)

    local augroup = vim.api.nvim_create_augroup(
        "tend_collab_buf_" .. bufnr .. "_" .. vim.uv.hrtime(),
        { clear = true }
    )
    --- @type tend.collab.DocState
    local doc = {
        bufnr = bufnr,
        uri = uri,
        workspace_id = ws.workspace_id,
        worktree_root = ws.worktree_root,
        apply_mode = apply_mode,
        trigger_mode = trigger_mode,
        stream_id = nil,
        open_in_flight = true,
        open_succeeded = false,
        needs_reopen = false,
        conn_epoch = 0,
        sync_active_waiters = {},
        sections = sections,
        last_wire_anchors = nil,
        sync_in_flight = false,
        sync_resync = false,
        sync_waiters = {},
        states = {},
        proposals = {},
        comments = {},
        dispatched_fingerprints = {},
        in_flight_dispatches = {},
        sessions = {},
        overlay = OverlayMod.Overlay.new(bufnr),
        augroup = augroup,
        sync_timer = nil,
        keymaps = {},
    }
    self.docs[bufnr] = doc
    vim.b[bufnr].tend_collab_mode = apply_mode
    self:_install_keymaps(doc)

    vim.api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
        group = augroup,
        buffer = bufnr,
        callback = function()
            self:close(bufnr)
        end,
    })
    vim.api.nvim_create_autocmd("BufFilePost", {
        group = augroup,
        buffer = bufnr,
        callback = function()
            if self.docs[bufnr] ~= doc then
                return
            end
            local new_name = vim.api.nvim_buf_get_name(bufnr)
            local new_uri = new_name ~= "" and Uri.from_bufnr(bufnr) or ""
            if new_uri == doc.uri then
                return
            end
            local prev_mode = doc.apply_mode
            local prev_trigger = doc.trigger_mode
            --- @type tend.collab.WorkspaceRef|nil
            local prev_ws = nil
            if path_in_root(new_name, doc.worktree_root) then
                prev_ws = {
                    workspace_id = doc.workspace_id,
                    worktree_root = doc.worktree_root,
                }
            end
            self:close(bufnr)
            if new_name ~= "" then
                self:open(bufnr, {
                    apply_mode = prev_mode,
                    trigger_mode = prev_trigger,
                    workspace = prev_ws,
                })
            else
                Logger.notify(
                    "tend: collab mode closed because buffer was renamed without a file path",
                    vim.log.levels.WARN
                )
            end
        end,
    })
    vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
        group = augroup,
        buffer = bufnr,
        callback = function()
            if self.docs[bufnr] == doc then
                self:_schedule_sync(doc)
            end
        end,
    })
    vim.api.nvim_create_autocmd("BufWritePost", {
        group = augroup,
        buffer = bufnr,
        callback = function()
            if self.docs[bufnr] == doc and doc.trigger_mode == "on_save" then
                self:run_directive(bufnr, true)
            end
        end,
    })

    self:_send_open(doc, wire_anchors)
end

--- @private
--- Send `collab.open` for `doc` through the per-URI lifecycle queue, apply the
--- returned snapshot/stream, and drain any queued sync waiters.
--- @param doc tend.collab.DocState
--- @param wire_anchors table[]
function Manager:_send_open(doc, wire_anchors)
    local bufnr = doc.bufnr
    local uri = doc.uri
    doc.open_in_flight = true
    self:_enqueue_uri(uri, function(done)
        if self.docs[bufnr] ~= doc then
            doc.open_in_flight = false
            done()
            return
        end
        self.deps.request("collab.open", {
            workspace_id = doc.workspace_id,
            worktree_root = doc.worktree_root,
            uri = doc.uri,
            apply_mode = doc.apply_mode,
            trigger_mode = doc.trigger_mode,
            anchors = wire_anchors,
        }, function(err, result)
            doc.open_in_flight = false
            if err then
                doc.open_succeeded = false
                if self.docs[bufnr] == doc then
                    Logger.notify(
                        "tend: collab.open failed: " .. err.message,
                        vim.log.levels.ERROR
                    )
                    self:_teardown(bufnr)
                end
                done()
                return
            end
            doc.open_succeeded = true
            doc.needs_reopen = false
            if self.docs[bufnr] ~= doc then
                done()
                return
            end
            doc.last_wire_anchors = wire_anchors
            if type(result) == "table" then
                if
                    type(result.apply_mode) == "string"
                    and result.apply_mode ~= ""
                then
                    doc.apply_mode = result.apply_mode
                    if vim.api.nvim_buf_is_valid(bufnr) then
                        vim.b[bufnr].tend_collab_mode = doc.apply_mode
                    end
                end
                if
                    type(result.trigger_mode) == "string"
                    and result.trigger_mode ~= ""
                then
                    doc.trigger_mode = result.trigger_mode
                end
                for _, a in ipairs(result.anchors or {}) do
                    if
                        type(a.id) == "string"
                        and (
                            (a.state and a.state ~= "")
                            or (a.status_message and a.status_message ~= "")
                        )
                    then
                        doc.states[a.id] = {
                            state = a.state,
                            message = a.status_message,
                            owner_session_id = a.owner_session_id,
                        }
                    end
                end
                for _, prop in ipairs(result.proposals or {}) do
                    if prop.status == "pending" then
                        upsert_proposal(doc, prop)
                    end
                end
                for _, c in ipairs(result.comments or {}) do
                    upsert_comment(doc, c)
                end
                if
                    type(result.stream_id) == "string"
                    and result.stream_id ~= ""
                then
                    if doc.stream_id and doc.stream_id ~= result.stream_id then
                        self.deps.subscriber:untrack(doc.stream_id)
                    end
                    doc.stream_id = result.stream_id
                    self.deps.subscriber:track({
                        workspace_id = doc.workspace_id,
                        stream_id = doc.stream_id,
                        on_event = function(event)
                            self:_on_event(bufnr, event)
                        end,
                    })
                end
            end
            self:_render(doc)
            done()
            if doc.sync_resync or #doc.sync_waiters > 0 then
                local pending = doc.sync_waiters
                doc.sync_waiters = {}
                doc.sync_resync = false
                self:_run_sync(doc, pending)
            end
        end)
    end)
end

--- Recover from a daemon connection drop: unblock any in-flight sync waiters
--- with `false`, reset wedged open/sync/dispatch flags and per-URI queues, and
--- mark open documents for re-open/re-sync on reconnect.
function Manager:on_disconnect()
    self.uri_queues = {}
    for _, doc in pairs(self.docs) do
        local waiters = doc.sync_waiters
        doc.sync_waiters = {}
        for _, cb in ipairs(doc.sync_active_waiters) do
            table.insert(waiters, cb)
        end
        doc.sync_active_waiters = {}
        doc.conn_epoch = doc.conn_epoch + 1
        doc.open_in_flight = false
        doc.sync_in_flight = false
        doc.sync_resync = false
        doc.in_flight_dispatches = {}
        doc.last_wire_anchors = nil
        doc.needs_reopen = true
        notify_waiters(waiters, false)
    end
end

--- Revalidate open collab documents after a daemon reconnect: drop any gone
--- buffers, re-open documents whose connection dropped, and re-sync anchors.
function Manager:on_reconnect()
    local bufnrs = vim.tbl_keys(self.docs)
    for _, bufnr in ipairs(bufnrs) do
        local doc = self.docs[bufnr]
        if doc then
            if not vim.api.nvim_buf_is_valid(bufnr) then
                self:_teardown(bufnr)
            elseif doc.needs_reopen or not doc.open_succeeded then
                local wire_anchors = self:_refresh_local_anchors(doc)
                self:_send_open(doc, wire_anchors)
            else
                self:sync(bufnr)
            end
        end
    end
end

--- Remove an ended/disconnected session from every buffer's directive session
--- cache so the next run spawns a fresh session.
--- @param session_id string
function Manager:invalidate_session(session_id)
    if session_id == nil or session_id == "" then
        return
    end
    for _, doc in pairs(self.docs) do
        for section_id, entry in pairs(doc.sessions) do
            if entry.session_id == session_id then
                doc.sessions[section_id] = nil
            end
        end
    end
end

--- Disable collab mode on `bufnr`, closing on the daemon (strictly ordered
--- after any in-flight open for the same URI) and removing all local anchors,
--- overlays, autocmds, and keymaps.
--- @param bufnr integer|nil
function Manager:close(bufnr)
    bufnr = resolve_bufnr(bufnr)
    local doc = self.docs[bufnr]
    if doc == nil then
        return
    end
    local uri = doc.uri
    self:_teardown(bufnr)
    self:_enqueue_uri(uri, function(done)
        if not doc.open_succeeded then
            done()
            return
        end
        self.deps.request("collab.close", { uri = uri }, function()
            done()
        end)
    end)
end

--- Tear down every open collab buffer locally without sending daemon RPCs.
function Manager:dispose()
    self.roster:close()
    self.uri_queues = {}
    local bufnrs = vim.tbl_keys(self.docs)
    for _, bufnr in ipairs(bufnrs) do
        self:_teardown(bufnr)
    end
end

--- Cycle (staged -> direct -> gated -> staged) or explicitly set the apply
--- mode for `bufnr`.
--- @param bufnr integer|nil
--- @param mode string|nil
function Manager:toggle_mode(bufnr, mode)
    bufnr = resolve_bufnr(bufnr)
    local doc = self.docs[bufnr]
    if doc == nil then
        Logger.notify(
            "tend: collab mode is not open on this buffer",
            vim.log.levels.WARN
        )
        return
    end
    local next_mode = mode
    if next_mode == nil or next_mode == "" then
        next_mode = APPLY_MODES[1]
        for i, m in ipairs(APPLY_MODES) do
            if m == doc.apply_mode then
                next_mode = APPLY_MODES[(i % #APPLY_MODES) + 1]
                break
            end
        end
    elseif not VALID_APPLY_MODES[next_mode] then
        Logger.notify(
            "tend: unknown collab apply mode: " .. tostring(next_mode),
            vim.log.levels.WARN
        )
        return
    end
    self.deps.request(
        "collab.set_mode",
        { uri = doc.uri, apply_mode = next_mode },
        function(err)
            if self.docs[bufnr] ~= doc then
                return
            end
            if err then
                Logger.notify(
                    "tend: collab.set_mode failed: " .. err.message,
                    vim.log.levels.ERROR
                )
                return
            end
            doc.apply_mode = next_mode
            if vim.api.nvim_buf_is_valid(bufnr) then
                vim.b[bufnr].tend_collab_mode = next_mode
            end
            self:_render(doc)
        end
    )
end

--- @private
--- Parse and reconcile `doc`'s buffer against live AnchorStore extmarks,
--- update anchors and `doc.sections`, and return the resulting wire anchors.
--- Does not advance `doc.last_wire_anchors` (that happens only on daemon ack).
--- @param doc tend.collab.DocState
--- @return table[] wire_anchors
function Manager:_refresh_local_anchors(doc)
    local bufnr = doc.bufnr
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local sections =
        reconcile_sections(self.deps.anchors, doc, lines, Parser.parse(lines))
    --- @type table<string, boolean>
    local seen = {}
    for _, s in ipairs(sections) do
        seen[s.id] = true
        self.deps.anchors:set(bufnr, s.id, s.start_line, s.end_line)
    end
    for _, old in ipairs(doc.sections) do
        if not seen[old.id] then
            self.deps.anchors:delete(bufnr, old.id)
        end
    end
    for _, live in ipairs(self.deps.anchors:list(bufnr)) do
        if not seen[live.anchor_id] then
            self.deps.anchors:delete(bufnr, live.anchor_id)
        end
    end
    doc.sections = sections
    return vim.tbl_map(section_to_wire, sections)
end

--- @private
--- Execute one serialized anchor sync pass for `doc`, notifying `waiters` when
--- the daemon acknowledges (or errors). Coalesces any sync requested while in
--- flight into one follow-up pass.
--- @param doc tend.collab.DocState
--- @param waiters (fun(ok: boolean))[]
function Manager:_run_sync(doc, waiters)
    local bufnr = doc.bufnr
    if self.docs[bufnr] ~= doc or not vim.api.nvim_buf_is_valid(bufnr) then
        notify_waiters(waiters, false)
        return
    end
    local wire_anchors = self:_refresh_local_anchors(doc)
    if
        doc.last_wire_anchors ~= nil
        and vim.deep_equal(wire_anchors, doc.last_wire_anchors)
    then
        notify_waiters(waiters, true)
        return
    end
    self:_render(doc)
    doc.sync_in_flight = true
    doc.sync_resync = false
    doc.sync_active_waiters = waiters
    local epoch = doc.conn_epoch

    self.deps.request(
        "collab.sync_anchors",
        { uri = doc.uri, anchors = wire_anchors },
        function(err, result)
            if doc.conn_epoch ~= epoch then
                -- Connection dropped meanwhile: on_disconnect already failed
                -- these waiters and reset the flags.
                return
            end
            doc.sync_in_flight = false
            doc.sync_active_waiters = {}
            if self.docs[bufnr] ~= doc then
                notify_waiters(waiters, false)
                return
            end
            local next_waiters = doc.sync_waiters
            doc.sync_waiters = {}
            local need_resync = doc.sync_resync
            doc.sync_resync = false

            if err then
                Logger.notify(
                    "tend: collab.sync_anchors failed: " .. err.message,
                    vim.log.levels.ERROR
                )
                notify_waiters(waiters, false)
                if need_resync then
                    self:_run_sync(doc, next_waiters)
                else
                    notify_waiters(next_waiters, false)
                end
                return
            end

            doc.last_wire_anchors = wire_anchors
            if type(result) == "table" and type(result.anchors) == "table" then
                for _, a in ipairs(result.anchors) do
                    if
                        type(a.id) == "string"
                        and (
                            (a.state and a.state ~= "")
                            or (a.status_message and a.status_message ~= "")
                        )
                    then
                        doc.states[a.id] = {
                            state = a.state,
                            message = a.status_message,
                            owner_session_id = a.owner_session_id,
                        }
                    end
                end
                self:_render(doc)
            end
            notify_waiters(waiters, true)
            if need_resync then
                self:_run_sync(doc, next_waiters)
            else
                notify_waiters(next_waiters, true)
            end
        end
    )
end

--- Re-parse `bufnr`, reconcile and update its AnchorStore extmarks, and sync
--- changed geometry to the daemon. Skips the RPC when nothing changed since
--- the last daemon-acknowledged sync; serializes concurrent sync calls.
--- @param bufnr integer|nil
--- @param cb fun(ok?: boolean)|nil
function Manager:sync(bufnr, cb)
    bufnr = resolve_bufnr(bufnr)
    local doc = self.docs[bufnr]
    if doc == nil or not vim.api.nvim_buf_is_valid(bufnr) then
        if cb then
            cb(false)
        end
        return
    end
    if doc.open_in_flight or doc.sync_in_flight then
        doc.sync_resync = true
        if cb then
            table.insert(doc.sync_waiters, cb)
        end
        return
    end
    self:_run_sync(doc, cb and { cb } or {})
end

--- Pick a unique directive id for `bufnr`.
--- @param bufnr integer
--- @param explicit_id string|nil
--- @param role string|nil
--- @return string id
local function unique_directive_id(bufnr, explicit_id, role)
    local existing =
        Parser.parse(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
    --- @type table<string, boolean>
    local used = {}
    for _, s in ipairs(existing) do
        used[s.id] = true
    end
    local base
    if explicit_id and explicit_id ~= "" then
        base = explicit_id
    elseif role and role ~= "" then
        base = "sec-" .. Parser.slug(role)
    else
        base = "sec-section"
    end
    if not used[base] then
        return base
    end
    local n = 2
    while used[base .. "-" .. n] do
        n = n + 1
    end
    return base .. "-" .. n
end

--- Insert a fenced `@tend` directive at the cursor, or wrap `opts.line1..line2`
--- (1-based inclusive). Captures the target insertion point/range as a
--- temporary extmark before opening `vim.ui.input` so cursor movement, tab
--- switches, or edits above while prompting never misplace the block.
--- Works even when collab mode is off; syncs anchors when it is on.
--- @param bufnr integer|nil
--- @param opts tend.collab.DelegateOpts|nil
function Manager:delegate(bufnr, opts)
    bufnr = resolve_bufnr(bufnr)
    if not vim.api.nvim_buf_is_valid(bufnr) then
        return
    end
    local o = opts or {}

    local line_count = vim.api.nvim_buf_line_count(bufnr)
    local line1, line2 = o.line1, o.line2
    local is_range = line1 ~= nil and line2 ~= nil
    --- @type integer
    local mark_id
    local originally_non_empty = false
    if is_range and line1 and line2 then
        local s = math.min(math.max(math.min(line1, line2) - 1, 0), line_count)
        local e = math.min(math.max(math.max(line1, line2), s), line_count)
        originally_non_empty = e > s
        mark_id = vim.api.nvim_buf_set_extmark(bufnr, NS_DELEGATE_TEMP, s, 0, {
            end_row = e,
            end_col = 0,
            right_gravity = true,
            end_right_gravity = false,
        })
    else
        local row = cursor_row(bufnr)
        local insert_at =
            math.min(math.max(row and (row + 1) or line_count, 0), line_count)
        mark_id = vim.api.nvim_buf_set_extmark(
            bufnr,
            NS_DELEGATE_TEMP,
            insert_at,
            0,
            { right_gravity = true }
        )
    end

    local function clear_mark()
        if vim.api.nvim_buf_is_valid(bufnr) then
            pcall(
                vim.api.nvim_buf_del_extmark,
                bufnr,
                NS_DELEGATE_TEMP,
                mark_id
            )
        end
    end

    local function apply(role, prompt)
        if not vim.api.nvim_buf_is_valid(bufnr) then
            return
        end
        local pos = vim.api.nvim_buf_get_extmark_by_id(
            bufnr,
            NS_DELEGATE_TEMP,
            mark_id,
            { details = true }
        )
        clear_mark()
        if pos[1] == nil then
            return
        end
        local provider = o.provider
        if provider == nil then
            provider = self.deps.default_provider()
        end
        --- @type tend.collab.DirectiveSpec
        local spec = {
            id = unique_directive_id(bufnr, o.id, role),
            role = (role and role ~= "") and role or nil,
            provider = (provider and provider ~= "") and provider or nil,
            mode = (o.mode and o.mode ~= "") and o.mode or nil,
            prompt = (prompt and prompt ~= "") and prompt or nil,
        }
        if is_range then
            local details = pos[3] or {}
            local s = pos[1]
            local e = details.end_row or s
            if (details.end_col or 0) > 0 then
                e = e + 1
            end
            local cur_count = vim.api.nvim_buf_line_count(bufnr)
            e = math.min(math.max(e, s), cur_count)
            if originally_non_empty and e <= s then
                return
            end
            local body = vim.api.nvim_buf_get_lines(bufnr, s, e, false)
            local block = Parser.render_directive(spec, body)
            vim.api.nvim_buf_set_lines(bufnr, s, e, false, block)
        else
            local insert_at = math.min(
                math.max(pos[1], 0),
                vim.api.nvim_buf_line_count(bufnr)
            )
            local block = Parser.render_directive(spec, {})
            vim.api.nvim_buf_set_lines(
                bufnr,
                insert_at,
                insert_at,
                false,
                block
            )
        end
        if self:is_open(bufnr) then
            self:sync(bufnr)
        end
    end

    local function ask_prompt(role)
        if o.prompt ~= nil then
            apply(role, o.prompt)
            return
        end
        vim.ui.input({ prompt = "Direction: " }, function(prompt)
            if prompt == nil then
                clear_mark()
                return
            end
            apply(role, prompt)
        end)
    end

    if o.role ~= nil then
        ask_prompt(o.role)
        return
    end
    vim.ui.input({ prompt = "Role (optional): " }, function(role)
        if role == nil then
            clear_mark()
            return
        end
        ask_prompt(role)
    end)
end

--- Dispatch the directive under the cursor (or every changed directive when
--- `all` is true). Captures the target section synchronously before syncing
--- anchors, reserves in-flight dispatches to avoid duplicate session starts,
--- revalidates live directives after async session startup, and only marks a
--- fingerprint as dispatched once `agent.prompt` succeeds.
--- @param bufnr integer|nil
--- @param all boolean|nil
--- @param force boolean|nil
function Manager:run_directive(bufnr, all, force)
    bufnr = resolve_bufnr(bufnr)
    local doc = self.docs[bufnr]
    if doc == nil then
        Logger.notify(
            "tend: collab mode is not open on this buffer; run :TendCollab first",
            vim.log.levels.WARN
        )
        return
    end

    -- Capture target section synchronously at invocation time (before async
    -- anchor sync), using a fresh reconciled parse of the current buffer so
    -- cursor movement during sync cannot retarget a different section.
    --- @type string|nil
    local captured_target_id = nil
    if not all then
        local row = cursor_row(bufnr)
        local cur_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
        local live_sections = reconcile_sections(
            self.deps.anchors,
            doc,
            cur_lines,
            Parser.parse(cur_lines)
        )
        local target = row and find_parsed_section_at_row(live_sections, row)
            or nil
        if target == nil or not is_directive_section(target) then
            Logger.notify(
                "tend: cursor is not on an @tend directive",
                vim.log.levels.WARN
            )
            return
        end
        captured_target_id = target.id
    end

    self:sync(bufnr, function(ok)
        if not ok or self.docs[bufnr] ~= doc then
            return
        end
        --- @type tend.collab.Section[]
        local targets = {}
        if all then
            for _, s in ipairs(doc.sections) do
                if is_directive_section(s) then
                    local provider = s.provider or self.deps.default_provider()
                    if provider == nil or provider == "" then
                        table.insert(targets, s)
                    else
                        local fp = directive_fingerprint(s, provider)
                        local prev = doc.dispatched_fingerprints[s.id]
                        if
                            doc.in_flight_dispatches[s.id] == nil
                            and (force or prev == nil or prev ~= fp)
                        then
                            table.insert(targets, s)
                        end
                    end
                end
            end
            if #targets == 0 then
                Logger.notify(
                    "tend: all directives are up to date",
                    vim.log.levels.INFO
                )
                return
            end
        else
            local found = nil
            for _, s in ipairs(doc.sections) do
                if s.id == captured_target_id then
                    found = s
                    break
                end
            end
            if found == nil or not is_directive_section(found) then
                Logger.notify(
                    "tend: target directive is no longer present",
                    vim.log.levels.WARN
                )
                return
            end
            if doc.in_flight_dispatches[found.id] ~= nil then
                return
            end
            local provider = found.provider or self.deps.default_provider()
            if provider ~= nil and provider ~= "" then
                local fp = directive_fingerprint(found, provider)
                local prev = doc.dispatched_fingerprints[found.id]
                if not force and prev ~= nil and prev == fp then
                    Logger.notify(
                        "tend: directive " .. found.id .. " is unchanged",
                        vim.log.levels.INFO
                    )
                    return
                end
            end
            targets = { found }
        end

        for _, s in ipairs(targets) do
            local provider = s.provider or self.deps.default_provider()
            if provider == nil or provider == "" then
                Logger.notify(
                    "tend: no provider for directive "
                        .. s.id
                        .. "; set provider= or pick one with :TendProvider",
                    vim.log.levels.WARN
                )
            elseif doc.in_flight_dispatches[s.id] == nil then
                local section_id = s.id
                local fp = directive_fingerprint(s, provider)
                doc.in_flight_dispatches[section_id] = fp

                local function send_prompt(session_id)
                    if
                        self.docs[bufnr] ~= doc
                        or not vim.api.nvim_buf_is_valid(bufnr)
                    then
                        return
                    end
                    -- Revalidate against the live buffer before dispatching:
                    -- abort cleanly if the directive was removed, became
                    -- non-directive, or changed provider while starting.
                    local cur_lines =
                        vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
                    local current_sections = reconcile_sections(
                        self.deps.anchors,
                        doc,
                        cur_lines,
                        Parser.parse(cur_lines)
                    )
                    local live_sec = nil
                    for _, candidate in ipairs(current_sections) do
                        if candidate.id == section_id then
                            live_sec = candidate
                            break
                        end
                    end
                    if
                        live_sec == nil
                        or not is_directive_section(live_sec)
                    then
                        doc.in_flight_dispatches[section_id] = nil
                        return
                    end
                    local live_provider = live_sec.provider
                        or self.deps.default_provider()
                    if live_provider ~= provider then
                        doc.in_flight_dispatches[section_id] = nil
                        return
                    end
                    local live_fp = directive_fingerprint(live_sec, provider)
                    local s_line, e_line =
                        live_range(self.deps.anchors, doc, live_sec)
                    local body =
                        vim.api.nvim_buf_get_lines(bufnr, s_line, e_line, false)
                    local text = M.build_prompt(
                        doc.uri,
                        live_sec,
                        current_sections,
                        body
                    )
                    self.deps.request("agent.prompt", {
                        session_id = session_id,
                        text = text,
                    }, function(err)
                        if self.docs[bufnr] ~= doc then
                            return
                        end
                        doc.in_flight_dispatches[section_id] = nil
                        if err then
                            local msg = (err.message or ""):lower()
                            if
                                err.code == -32001
                                or msg:find("not found", 1, true)
                                or msg:find("stopped", 1, true)
                                or msg:find("closed", 1, true)
                                or msg:find("ended", 1, true)
                                or msg:find("unknown session", 1, true)
                                or msg:find("no such session", 1, true)
                            then
                                local cached = doc.sessions[section_id]
                                if
                                    cached
                                    and cached.session_id == session_id
                                then
                                    doc.sessions[section_id] = nil
                                end
                            end
                            Logger.notify(
                                "tend: agent.prompt failed: " .. err.message,
                                vim.log.levels.ERROR
                            )
                            return
                        end
                        doc.dispatched_fingerprints[section_id] = live_fp
                    end)
                end

                local existing = doc.sessions[section_id]
                if existing and existing.provider == provider then
                    send_prompt(existing.session_id)
                else
                    --- @type tend.collab.WorkspaceRef
                    local ws_ref = {
                        workspace_id = doc.workspace_id,
                        worktree_root = doc.worktree_root,
                    }
                    self.deps.start_session(provider, function(session_id)
                        if self.docs[bufnr] ~= doc then
                            return
                        end
                        if session_id == nil or session_id == "" then
                            doc.in_flight_dispatches[section_id] = nil
                            return
                        end
                        doc.sessions[section_id] = {
                            provider = provider,
                            session_id = session_id,
                        }
                        send_prompt(session_id)
                    end, ws_ref)
                end
            end
        end
    end)
end

--- @private
--- Find the section and first pending proposal under the cursor in `bufnr`.
--- Reports via Logger.notify when none is found.
--- @param bufnr integer
--- @return tend.collab.DocState|nil doc
--- @return tend.collab.Section|nil section
--- @return tend.collab.Proposal|nil proposal
function Manager:_proposal_under_cursor(bufnr)
    local doc = self.docs[bufnr]
    if doc == nil then
        Logger.notify(
            "tend: collab mode is not open on this buffer",
            vim.log.levels.WARN
        )
        return nil, nil, nil
    end
    local row = cursor_row(bufnr)
    local section = row and self:_section_at_row(doc, row) or nil
    if section == nil then
        Logger.notify(
            "tend: cursor is not inside a collab section",
            vim.log.levels.WARN
        )
        return nil, nil, nil
    end
    local pending = section_proposals(doc, section.id)
    if #pending == 0 then
        Logger.notify(
            "tend: no pending proposal for section " .. section.id,
            vim.log.levels.WARN
        )
        return nil, nil, nil
    end
    return doc, section, pending[1]
end

--- Accept the pending proposal for the section under the cursor.
--- @param bufnr integer|nil
function Manager:accept_under_cursor(bufnr)
    bufnr = resolve_bufnr(bufnr)
    local doc, _, prop = self:_proposal_under_cursor(bufnr)
    if doc == nil or prop == nil then
        return
    end
    self.deps.request("collab.resolve_proposal", {
        uri = doc.uri,
        proposal_id = prop.proposal_id,
        action = "accept",
    }, function(err, res)
        if self.docs[bufnr] ~= doc then
            return
        end
        if err then
            Logger.notify(
                "tend: accept proposal failed: " .. err.message,
                vim.log.levels.ERROR
            )
            return
        end
        if type(res) == "table" and res.applied == false then
            Logger.notify(
                "tend: proposal not applied: " .. (res.reason or "conflict"),
                vim.log.levels.WARN
            )
            return
        end
        remove_proposal(doc, prop.proposal_id)
        self:_render(doc)
    end)
end

--- Reject the pending proposal for the section under the cursor, optionally
--- asking for feedback via `vim.ui.input` when `feedback` is nil.
--- @param bufnr integer|nil
--- @param feedback string|nil
function Manager:reject_under_cursor(bufnr, feedback)
    bufnr = resolve_bufnr(bufnr)
    local doc, _, prop = self:_proposal_under_cursor(bufnr)
    if doc == nil or prop == nil then
        return
    end

    local function send(fb)
        if self.docs[bufnr] ~= doc then
            return
        end
        self.deps.request("collab.resolve_proposal", {
            uri = doc.uri,
            proposal_id = prop.proposal_id,
            action = "reject",
            feedback = (fb and fb ~= "") and fb or nil,
        }, function(err)
            if self.docs[bufnr] ~= doc then
                return
            end
            if err then
                Logger.notify(
                    "tend: reject proposal failed: " .. err.message,
                    vim.log.levels.ERROR
                )
                return
            end
            remove_proposal(doc, prop.proposal_id)
            self:_render(doc)
        end)
    end

    if feedback ~= nil then
        send(feedback)
        return
    end
    vim.ui.input({ prompt = "Rejection feedback (optional): " }, function(input)
        if input == nil then
            return
        end
        send(input)
    end)
end

--- Open a snapshot diff of the live section against the pending proposal under
--- the cursor.
--- @param bufnr integer|nil
function Manager:diff_under_cursor(bufnr)
    bufnr = resolve_bufnr(bufnr)
    local doc, section, prop = self:_proposal_under_cursor(bufnr)
    if doc == nil or section == nil or prop == nil then
        return
    end
    local live = self.deps.anchors:get(bufnr, section.id)
    local before
    if live then
        before = live.content
    else
        before = table.concat(
            vim.api.nvim_buf_get_lines(
                bufnr,
                section.start_line,
                section.end_line,
                false
            ),
            "\n"
        )
    end
    local show_diff = self.deps.show_diff or DiffReview.show_snapshots
    show_diff("collab-" .. prop.proposal_id, {
        {
            uri = doc.uri,
            before = before,
            after = prop.new_text,
        },
    })
end

--- @private
--- Jump to the next (dir > 0) or previous (dir < 0) section needing attention
--- (pending proposal, comment, needs_input, or error), falling back to every
--- section when none needs attention. Wraps around the document.
--- @param bufnr integer
--- @param dir integer 1 for next, -1 for previous
function Manager:_jump(bufnr, dir)
    local doc = self.docs[bufnr]
    if doc == nil or #doc.sections == 0 then
        return
    end
    --- @type tend.collab.Section[]
    local targets = {}
    for _, s in ipairs(doc.sections) do
        local st = doc.states[s.id]
        local state = st and st.state or nil
        local needs = #section_proposals(doc, s.id) > 0
            or #section_comments(doc, s.id) > 0
            or state == "needs_input"
            or state == "error"
            or state == "staged"
        if needs then
            table.insert(targets, s)
        end
    end
    if #targets == 0 then
        targets = doc.sections
    end
    local row = cursor_row(bufnr) or 0
    local chosen = nil
    if dir > 0 then
        for _, s in ipairs(targets) do
            if s.header_line > row then
                chosen = s
                break
            end
        end
        chosen = chosen or targets[1]
    else
        for i = #targets, 1, -1 do
            if targets[i].header_line < row then
                chosen = targets[i]
                break
            end
        end
        chosen = chosen or targets[#targets]
    end
    if chosen then
        jump_to_row(bufnr, chosen.header_line, nil)
    end
end

--- Jump to the next section needing attention (or next section), wrapping.
--- @param bufnr integer|nil
function Manager:jump_next(bufnr)
    self:_jump(resolve_bufnr(bufnr), 1)
end

--- Jump to the previous section needing attention (or previous section),
--- wrapping.
--- @param bufnr integer|nil
function Manager:jump_prev(bufnr)
    self:_jump(resolve_bufnr(bufnr), -1)
end

--- Open the compact multi-agent roster float listing active/delegated sections
--- of `bufnr`. `<CR>` jumps to the chosen section; `q` closes the float.
--- @param bufnr integer|nil
function Manager:open_roster(bufnr)
    bufnr = resolve_bufnr(bufnr)
    local doc = self.docs[bufnr]
    if doc == nil then
        Logger.notify(
            "tend: collab mode is not open on this buffer; run :TendCollab first",
            vim.log.levels.WARN
        )
        return
    end
    local origin_win = find_buf_win(bufnr)
    --- @type tend.collab.RosterEntry[]
    local entries = {}
    for _, s in ipairs(doc.sections) do
        local st = doc.states[s.id]
        local pending = #section_proposals(doc, s.id)
        local has_comments = #section_comments(doc, s.id) > 0
        local active = is_directive_section(s)
            or (st ~= nil and st.state ~= nil and st.state ~= "")
            or pending > 0
            or has_comments
        if active then
            --- @type tend.collab.RosterEntry
            local entry = {
                section_id = s.id,
                heading = s.heading,
                role = s.role,
                provider = s.provider,
                state = st and st.state or nil,
                pending = pending,
                line = s.header_line,
            }
            table.insert(entries, entry)
        end
    end
    self.roster:open(entries, function(entry)
        jump_to_row(bufnr, entry.line, origin_win)
    end)
end

return M

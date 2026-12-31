--- A small buffer-based authoring form for :TendTaskNew. The single-title
--- vim.ui.input prompt could not carry the real ticket context a delegated agent
--- needs, so this collects title, description, acceptance criteria, labels, and
--- priority in an editable float: markdown `#` headings delimit the fields, the
--- user fills the bodies, and `<C-s>` creates (`<C-d>` creates and delegates;
--- `q`/`<Esc>` cancels). A visual selection can prefill title and description.
---
--- The parser is pure (buffer lines -> fields), so it is unit-testable without a
--- window; open() is the thin UI wrapper. Only the title is required; the daemon
--- ignores fields a provider does not support (api.TaskCreateParams).
local BufHelpers = require("tend.utils.buf_helpers")

local M = {}

--- @class tend.ui.TaskForm.Fields
--- @field title string
--- @field description string
--- @field acceptance_criteria string
--- @field priority string
--- @field labels string[]

-- Heading prefix (lowercased) -> field key. Prefixes are distinct, so a simple
-- longest-unambiguous match keys each section; unknown headings are ignored.
local HEADINGS = {
    { prefix = "title", key = "title" },
    { prefix = "description", key = "description" },
    { prefix = "acceptance", key = "acceptance_criteria" },
    { prefix = "labels", key = "labels" },
    { prefix = "priority", key = "priority" },
}

--- @param heading string
--- @return string|nil key
local function field_for(heading)
    local h = heading:lower()
    for _, entry in ipairs(HEADINGS) do
        if h:sub(1, #entry.prefix) == entry.prefix then
            return entry.key
        end
    end
    return nil
end

--- @class tend.ui.TaskForm.Prefill
--- @field title? string
--- @field description? string

--- @class tend.ui.TaskForm.Selection
--- @field lines string[] the selected buffer lines
--- @field path string buffer path ("" for an unnamed buffer)
--- @field line1 integer
--- @field line2 integer
--- @field filetype string

local TITLE_MAX = 72

--- Derive a title and description from a visual selection. The title is the
--- first non-blank line with markdown heading/list/checkbox markers stripped,
--- cut to TITLE_MAX. A single short line is the title only. Otherwise the
--- description is the selection (fenced with the filetype unless markdown)
--- plus an informational `Source:` footer the user may delete in the form —
--- plain text, since the source is often a scratch file that will not last.
--- @param sel tend.ui.TaskForm.Selection
--- @return tend.ui.TaskForm.Prefill
function M.prefill_from_selection(sel)
    local first = ""
    for _, line in ipairs(sel.lines) do
        if vim.trim(line) ~= "" then
            first = line
            break
        end
    end
    local title = vim.trim(
        first
            :gsub("^%s*#+%s+", "")
            :gsub("^%s*[-*+]%s+", "")
            :gsub("^%s*%d+[.)]%s+", "")
            :gsub("^%[[ xX]%]%s+", "")
    )
    local short = vim.fn.strchars(title) <= TITLE_MAX
    if not short then
        title = vim.fn.strcharpart(title, 0, TITLE_MAX - 1) .. "…"
    end
    if #sel.lines == 1 and short then
        return { title = title, description = "" }
    end

    local body = table.concat(sel.lines, "\n")
    local ft = sel.filetype or ""
    if ft ~= "" and ft ~= "markdown" then
        body = "```" .. ft .. "\n" .. body .. "\n```"
    end
    if sel.path ~= "" then
        body = body
            .. "\n\nSource: "
            .. vim.fn.fnamemodify(sel.path, ":~:.")
            .. ":"
            .. sel.line1
            .. "-"
            .. sel.line2
    end
    return { title = title, description = body }
end

--- The form template: a markdown-headed section per field, with any prefill
--- written in under its heading.
--- @param prefill? tend.ui.TaskForm.Prefill
--- @return string[] lines
function M.template(prefill)
    prefill = prefill or {}
    local function body(text)
        if not text or text == "" then
            return { "" }
        end
        return vim.split(text, "\n", { plain = true })
    end
    local lines = { "# Title" }
    vim.list_extend(lines, body(prefill.title))
    vim.list_extend(lines, { "", "# Description" })
    vim.list_extend(lines, body(prefill.description))
    vim.list_extend(lines, {
        "",
        "# Acceptance criteria",
        "",
        "",
        "# Labels (comma-separated)",
        "",
        "",
        "# Priority (0-4, blank to omit)",
        "",
        "",
    })
    return lines
end

--- Parse form buffer lines into task fields. Each `# Heading` starts a section;
--- its body is the lines until the next heading, trimmed. Labels split on commas
--- (empties dropped); every other field is the trimmed body text.
--- @param lines string[]
--- @return tend.ui.TaskForm.Fields fields
function M.parse(lines)
    local sections = {}
    local current = nil
    for _, line in ipairs(lines) do
        local heading = line:match("^#%s+(.+)")
        if heading then
            current = field_for(heading)
            if current and sections[current] == nil then
                sections[current] = {}
            end
        elseif current and sections[current] then
            table.insert(sections[current], line)
        end
    end

    local function body(key)
        return sections[key] and vim.trim(table.concat(sections[key], "\n"))
            or ""
    end

    local labels = {}
    for _, part in ipairs(vim.split(body("labels"), ",", { plain = true })) do
        local l = vim.trim(part)
        if l ~= "" then
            table.insert(labels, l)
        end
    end

    --- @type tend.ui.TaskForm.Fields
    local fields = {
        title = body("title"),
        description = body("description"),
        acceptance_criteria = body("acceptance_criteria"),
        priority = body("priority"),
        labels = labels,
    }
    return fields
end

--- @class tend.ui.TaskForm.Handle
--- @field buf integer
--- @field win integer
--- @field submit fun() parse the buffer and create, or reject an empty title
--- @field submit_delegate fun() like submit, then delegate the created task
--- @field cancel fun() close without submitting

--- @class tend.ui.TaskForm.Opts
--- @field on_submit fun(fields: tend.ui.TaskForm.Fields, submit: { delegate: boolean }) called with a valid form
--- @field prefill? tend.ui.TaskForm.Prefill initial title/description bodies
--- @field on_invalid? fun(reason: string) called when submit is rejected (no title)
--- @field on_cancel? fun()

--- Open the authoring form. Returns a handle whose submit/cancel mirror the
--- buffer keymaps, so callers (and tests) can drive it without feeding keys.
--- @param opts tend.ui.TaskForm.Opts
--- @return tend.ui.TaskForm.Handle
function M.open(opts)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].filetype = "markdown"
    vim.bo[buf].bufhidden = "wipe"
    local lines = M.template(opts.prefill)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    pcall(vim.treesitter.start, buf, "markdown")

    local width = math.floor(vim.o.columns * 0.6)
    local height = math.min(#lines + 2, math.floor(vim.o.lines * 0.8))
    local win = vim.api.nvim_open_win(buf, true, {
        relative = "editor",
        width = width,
        height = height,
        row = math.floor((vim.o.lines - height) / 2),
        col = math.floor((vim.o.columns - width) / 2),
        style = "minimal",
        border = "rounded",
        title = " New task  (<C-s> create · <C-d> create & delegate · q cancel) ",
        title_pos = "center",
    })
    vim.wo[win][0].wrap = true
    vim.wo[win][0].linebreak = true

    local closed = false
    local function close()
        if closed then
            return
        end
        closed = true
        if vim.api.nvim_win_is_valid(win) then
            vim.api.nvim_win_close(win, true)
        end
    end

    local function cancel()
        close()
        if opts.on_cancel then
            opts.on_cancel()
        end
    end

    local function submit(delegate)
        if not vim.api.nvim_buf_is_valid(buf) then
            return
        end
        local fields = M.parse(vim.api.nvim_buf_get_lines(buf, 0, -1, false))
        if fields.title == "" then
            if opts.on_invalid then
                opts.on_invalid("a task needs a title")
            end
            return
        end
        close()
        opts.on_submit(fields, { delegate = delegate == true })
    end
    local function create()
        submit(false)
    end
    local function create_delegate()
        submit(true)
    end

    --- @type tend.ui.TaskForm.Handle
    local handle = {
        buf = buf,
        win = win,
        submit = create,
        submit_delegate = create_delegate,
        cancel = cancel,
    }

    for _, mode in ipairs({ "n", "i" }) do
        BufHelpers.keymap_set(buf, mode, "<C-s>", create)
        BufHelpers.keymap_set(buf, mode, "<C-d>", create_delegate)
    end
    BufHelpers.keymap_set(buf, "n", "q", cancel)
    BufHelpers.keymap_set(buf, "n", "<Esc>", cancel)

    -- Land the cursor on the title body line. The form rests in normal mode
    -- (not insert) so its cancel/submit keymaps fire on the first keypress: an
    -- insert-mode start would make `q` type a literal "q" and `<Esc>` merely
    -- leave insert, contradicting the documented cancel keys. `i`/`a` edits a
    -- field; `<C-s>` submits from either mode.
    vim.api.nvim_win_set_cursor(win, { 2, 0 })
    return handle
end

return M

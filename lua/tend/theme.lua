local FileSystem = require("tend.utils.file_system")

--- @alias tend.Theme.SpinnerState "generating" | "thinking" | "searching" | "busy"

--- @class tend.Theme
local Theme = {}

Theme.HL_GROUPS = {
    DIFF_DELETE = "TendDiffDelete",
    DIFF_ADD = "TendDiffAdd",
    DIFF_DELETE_WORD = "TendDiffDeleteWord",
    DIFF_ADD_WORD = "TendDiffAddWord",
    STATUS_PENDING = "TendStatusPending",
    STATUS_COMPLETED = "TendStatusCompleted",
    STATUS_FAILED = "TendStatusFailed",
    CODE_BLOCK_FENCE = "TendCodeBlockFence",
    WIN_BAR_TITLE = "TendTitle",

    PERMISSION_BUTTON_ALLOW = "TendPermissionButtonAllow",
    PERMISSION_BUTTON_REJECT = "TendPermissionButtonReject",
    PERMISSION_BUTTON_INACTIVE = "TendPermissionButtonInactive",

    SPINNER_GENERATING = "TendSpinnerGenerating",
    SPINNER_THINKING = "TendSpinnerThinking",
    SPINNER_SEARCHING = "TendSpinnerSearching",
    SPINNER_BUSY = "TendSpinnerBusy",
    THINKING = "TendThinking",

    COLLAB_WORKING = "TendCollabWorking",
    COLLAB_STAGED = "TendCollabStaged",
    COLLAB_DIRECT = "TendCollabDirect",
    COLLAB_COMMENT = "TendCollabComment",
    COLLAB_SIGN = "TendCollabSign",
}

local COLORS = {
    diff_delete_word_bg = "#9a3c3c",
    diff_add_word_bg = "#155729",
    status_pending_bg = "#5f4d8f",
    status_completed_bg = "#2d5a3d",
    status_failed_bg = "#7a2d2d",
    permission_button_inactive_bg = "#3a3a3a",

    title_bg = "#2787b0",
    title_fg = "#000000",

    spinner_generating_fg = "#61afef",
    spinner_thinking_fg = "#c678dd",
    spinner_searching_fg = "#e5c07b",

    collab_working_fg = "#61afef",
    collab_staged_fg = "#e5c07b",
    collab_direct_fg = "#98c379",
}

--- A lang map of extension to language identifier for markdown code fences
--- Keep only possible unknown mappings
local lang_map = {
    py = "python",
    rb = "ruby",
    rs = "rust",
    kt = "kotlin",
    htm = "html",
    yml = "yaml",
    sh = "bash",
    typescriptreact = "tsx",
    javascriptreact = "jsx",
    -- tree-sitter markdown parser does not register "md" as alias, fences with "md" are not highlighted
    md = "markdown",
}

local status_hl = {
    pending = Theme.HL_GROUPS.STATUS_PENDING,
    in_progress = Theme.HL_GROUPS.STATUS_PENDING, -- pending and in_progress should look the same, to avoid too many colors, added initially because of Codex, but not limited to it
    completed = Theme.HL_GROUPS.STATUS_COMPLETED,
    failed = Theme.HL_GROUPS.STATUS_FAILED,
}

local spinner_hl = {
    generating = Theme.HL_GROUPS.SPINNER_GENERATING,
    thinking = Theme.HL_GROUPS.SPINNER_THINKING,
    searching = Theme.HL_GROUPS.SPINNER_SEARCHING,
    busy = Theme.HL_GROUPS.SPINNER_BUSY,
}

function Theme.setup()
    -- stylua: ignore start
    local highlights = {
        -- Diff highlights
        { Theme.HL_GROUPS.DIFF_DELETE, { link = "DiffDelete" } },
        { Theme.HL_GROUPS.DIFF_ADD, { link = "DiffAdd" } },
        { Theme.HL_GROUPS.DIFF_DELETE_WORD, { bg = COLORS.diff_delete_word_bg, bold = true } },
        { Theme.HL_GROUPS.DIFF_ADD_WORD, { bg = COLORS.diff_add_word_bg, bold = true } },

        -- Status highlights
        { Theme.HL_GROUPS.STATUS_PENDING, { bg = COLORS.status_pending_bg } },
        { Theme.HL_GROUPS.STATUS_COMPLETED, { bg = COLORS.status_completed_bg } },
        { Theme.HL_GROUPS.STATUS_FAILED, { bg = COLORS.status_failed_bg } },
        { Theme.HL_GROUPS.CODE_BLOCK_FENCE, { link = "Directory" } },

        -- Permission button highlights (bg-based, button-like fill)
        { Theme.HL_GROUPS.PERMISSION_BUTTON_ALLOW, { bg = COLORS.status_completed_bg, bold = true } },
        { Theme.HL_GROUPS.PERMISSION_BUTTON_REJECT, { bg = COLORS.status_failed_bg, bold = true } },
        { Theme.HL_GROUPS.PERMISSION_BUTTON_INACTIVE, { bg = COLORS.permission_button_inactive_bg } },

        -- Title highlight
        { Theme.HL_GROUPS.WIN_BAR_TITLE, { bg = COLORS.title_bg, fg = COLORS.title_fg, bold = true } },

        -- Spinner highlights
        { Theme.HL_GROUPS.SPINNER_GENERATING, { fg = COLORS.spinner_generating_fg, bold = true } },
        { Theme.HL_GROUPS.SPINNER_THINKING, { fg = COLORS.spinner_thinking_fg, bold = true } },
        { Theme.HL_GROUPS.SPINNER_SEARCHING, { fg = COLORS.spinner_searching_fg, bold = true } },
        { Theme.HL_GROUPS.SPINNER_BUSY, { link = "Comment" } },

        -- Thinking block highlight
        { Theme.HL_GROUPS.THINKING, { link = "Comment" } },

        -- Collab mode overlays (status banners, proposals, comments, attribution)
        { Theme.HL_GROUPS.COLLAB_WORKING, { fg = COLORS.collab_working_fg, italic = true } },
        { Theme.HL_GROUPS.COLLAB_STAGED, { fg = COLORS.collab_staged_fg, bold = true } },
        { Theme.HL_GROUPS.COLLAB_DIRECT, { bg = COLORS.diff_add_word_bg } },
        { Theme.HL_GROUPS.COLLAB_COMMENT, { link = "DiagnosticVirtualTextInfo" } },
        { Theme.HL_GROUPS.COLLAB_SIGN, { link = "DiagnosticSignInfo" } },
    }
    -- stylua: ignore end

    for _, hl in ipairs(highlights) do
        Theme._create_hl_if_not_exists(hl[1], hl[2])
    end
end

---Get language identifier from file path for markdown code fences
--- @param file_path string
--- @return string language
function Theme.get_language_from_path(file_path)
    local ext = FileSystem.get_file_extension(file_path)
    if not ext or ext == "" then
        return ""
    end

    return lang_map[ext] or ext
end

--- @param status string
--- @return string hl_group
function Theme.get_status_hl_group(status)
    return status_hl[status] or "Comment"
end

--- @param state tend.Theme.SpinnerState
--- @return string hl_group
function Theme.get_spinner_hl_group(state)
    return spinner_hl[state] or Theme.HL_GROUPS.SPINNER_GENERATING
end

--- @private
--- @param group string
--- @param opts table
function Theme._create_hl_if_not_exists(group, opts)
    local hl = vim.api.nvim_get_hl(0, { name = group })
    -- Check if highlight actually exists by checking for specific keys or count
    -- An empty table {} would have next() == nil, but we want to check if it's truly defined
    if vim.tbl_count(hl) > 0 then
        return
    end
    vim.api.nvim_set_hl(0, group, opts)
end

return Theme

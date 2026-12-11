# approvals-and-diffs Specification

> Living spec: current observable behavior of workspace-stream approval sync, the
> centered approval review float, read-only change-set diff review, in-buffer diff
> preview, and hunk navigation in `tend.nvim`. Updated by folding OpenSpec changes in
> the same PR as code changes; Git history is its record.

## Purpose

Deliver every pending workspace approval live to Neovim independent of which sessions
are followed, present clear context and diffs for human decision, and render read-only
or inline diff previews without corrupting user buffers.

## Requirements

### Requirement: Workspace-stream approval tracking and snapshot recovery
`tend.nvim` SHALL subscribe to `workspace:<workspace_id>` independent of followed
sessions, treat `approval_requested` as a lightweight signal triggering `approval.list`
sync for unknown IDs, remove approvals on `approval_resolved` (including turn-death
eviction) and auto-close the float when empty, and sync `approval.list` on every
connect/reconnect and `:TendApprove`. On `approval.respond` error (stale/evicted),
`tend.nvim` SHALL report the error and re-sync `approval.list` rather than retrying.
(Constrained by: G-0003 R1, G-0003 R2, G-0004 R1, G-0004 R2)

#### Scenario: Approval from an unfollowed session appears live in Neovim
- **WHEN** `tendd` emits `approval_requested` on `workspace:<id>` for a background session
- **THEN** `tend.nvim` syncs `approval.list` and queues the approval in FIFO order

#### Scenario: Turn-death eviction clears an open approval float
- **WHEN** `approval_resolved` arrives for the sole pending approval while the approval float is visible
- **THEN** `tend.nvim` removes the approval and auto-closes the float

### Requirement: Centered approval float and per-kind context rendering
The `tend-approval` float SHALL preserve FIFO order and focus index across updates,
relocate to the current tabpage on `show()`, and bind buffer-local `a` (approve), `d`
(deny), `n`/`p` (wrapping cycle with `idx/total` footer), and `q` (hide while keeping
pending). Rendering SHALL format `file_edit` (URI, `changedtick`/12-char `content_hash`
base, highlighted unified diff), `filesystem_access` (leading with `resolved_path`,
warning `"outside the worktree"`, showing `requested_uri` only when symlink-aliased,
and `tool`), `pane_run` (`command`, `cwd`, optional `env`/`pane`), `pane_open` (`cwd`,
optional `workspace`), and `code_action` (`action`, `file`). Unknown/unspecialized
kinds (including `agent_tool` on this branch) SHALL fall back cleanly to header +
optional `prompt` + `"(no decision context)"`.
(Constrained by: G-0003 R2, G-0005 R1, G-0005 R2)

#### Scenario: Symlinked outside-worktree read highlights resolved target
- **WHEN** a `filesystem_access` approval arrives where `requested_uri` resolves via symlink to a different `resolved_path`
- **THEN** the approval float displays the resolved target prominently with `"outside the worktree"` warning alongside the original URI

### Requirement: Read-only change-set diff review (`:TendDiff`, `:TendOpenChanges`) and in-buffer previews
`DiffReview` SHALL render self-contained `{uri, before, after}` snapshots from
`file.diff` or `editor.diff` without reading disk, supporting `native` (`split`
side-by-side read-only `:diffthis` tabs or `unified` diff buffer), `mini_diff` (with
fallback to `native`), and `custom` renderer (with fallback to `native`).
`:TendOpenChanges` / `editor.open` SHALL load `file://` URIs via `bufadd`+`bufload`,
focus only the first, and ignore non-`file://` URIs. `DiffPreview` SHALL run only in
Normal mode, support `split` (falling back to `inline` for new files or match failure)
and `inline` (`NS_DIFF` highlights + treesitter-highlighted `virt_lines`), and
`HunkNavigation` SHALL bind `]c`/`[c` (saving and restoring any prior buffer-local
maps). (Constrained by: G-0002 R2)

#### Scenario: Unavailable `mini_diff` falls back to native diff review
- **WHEN** `Config.diff_review.backend` is `"mini_diff"` and `mini.diff` is not installed
- **THEN** `DiffReview` renders the change set using the `native` backend

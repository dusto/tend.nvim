# tasks-and-memory-ui Specification

> Living spec: current observable behavior of task forms/delegation, workspace memory
> browsing/writing, session usage inspection, diagnostics context, and agent plan todo
> list UI in `tend.nvim`. Updated by folding OpenSpec changes in the same PR as code
> changes; Git history is its record.

## Purpose

Surface daemon-managed beads tasks, pull-based workspace memory, live token/context
usage, buffer diagnostics, and agent execution plans cleanly inside Neovim without
requiring external CLI switching.

## Requirements

### Requirement: Task creation, delegation picker, and claiming
`:TendTaskNew` SHALL open a centered markdown `TaskForm` float (`# Title`,
`# Description`, `# Acceptance criteria`, `# Labels`, `# Priority`, `<C-s>` submits,
`q`/`<Esc>` cancels), rejecting an empty title, omitting blank optional fields in
`task.create`, and focusing the created task on `ctx.task`. `:TendTaskPick` SHALL list
workspace tasks (`task.list`) and offer session targets with `"+ New session"` always
first (working with zero existing sessions) before dispatching the task prompt.
`:TendClaim` SHALL call `task.claim` for `daemon.assignee` (default `$USER`) and warn
when no task is focused. (Constrained by: G-0007 R1)

#### Scenario: Empty task title is rejected before calling `task.create`
- **WHEN** the user presses `<C-s>` in `:TendTaskNew` with an empty `# Title` section
- **THEN** `TaskForm` invokes validation feedback and does not send `task.create`

### Requirement: Memory search, write form, and passive activity notices
`:TendMemory [query]` SHALL prompt if omitted, reject empty queries, call
`memory.search`, present matches via `vim.ui.select`, fetch full content via
`memory.get`, and display read-only markdown in `FloatingMessage` (`q`/`<Esc>`/
`BufLeave` closes). `:[range]TendMemoryWrite` SHALL open `MemoryForm` (`# Title`,
`# Tags`, `# Body` terminal section preserving embedded `#` headings; prefilled from
visual range if given), reject empty bodies, bind to `ctx.task.ref` when focused, and
call `memory.write` (`kind = "note"`). Workspace stream `memory_written` and
`memory_searched` events SHALL emit concise passive notices. (Constrained by: G-0007 R1)

#### Scenario: Embedded Markdown headings inside `# Body` are preserved
- **WHEN** the user writes a memory note whose `# Body` contains `## Architecture` and `# Notes`
- **THEN** `MemoryForm` treats `# Body` as terminal and sends the full body verbatim to `memory.write`

### Requirement: Live session info float, diagnostics panel, and agent plan todo list
`:TendSessionInfo` SHALL open `SessionInfoView` showing provider, model, task, status,
context window fill (`used / window (~pct%)` + optional cost), last-turn and cumulative
tokens, and prompt estimate (`[approx]`), live-refreshing on incoming usage events and
relocating across tabpages on re-open. `DiagnosticsList` (`:TendAddDiagnostics`) SHALL
collect buffer or cursor-line diagnostics, deduplicate by `(bufnr, lnum, col, message,
severity, source, code)`, support `d` removal, and serialize `<diagnostic>` prompt
entries. `TodoList` SHALL mirror daemon `agent_plan` full-replacement events (when
`windows.todos.display` is `true`), show `"completed of total"` in its winbar, update
on session switch, and hide on empty plan or on next prompt submit after full
completion when `collapse_completed_plan` is enabled. (Constrained by: G-0002 R2)

#### Scenario: Completed plan collapses on the next prompt submission
- **WHEN** all entries in the active session's `agent_plan` are completed and the user submits the next prompt with `collapse_completed_plan` enabled
- **THEN** `TodoList` hides its panel cleanly

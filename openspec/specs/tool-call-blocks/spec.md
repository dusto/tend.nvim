# tool-call-blocks Specification

> Living spec: current observable behavior of tool-call block rendering, folding,
> borders, title expansion, auto-scroll, and inline permission buttons in the
> `tend.nvim` chat buffer. Updated by folding OpenSpec changes in the same PR as code
> changes; Git history is its record.

## Purpose

Render streaming tool calls and keyboard-navigable permission buttons inside the chat
buffer cleanly under `wrap=on`, without viewport flicker, lost folds, broken borders,
or keymap interference.

## Requirements

### Requirement: Manual folding, fold exclusions, and preserved fold state across hide/show
The chat widget SHALL fold tool-call block bodies using `foldmethod=manual` bounded by
unconditional anchor pad lines, SHALL decide folding by wrapped screen rows via
`nvim_win_text_height` (respecting `folding.tool_calls.enabled` and clamping negative
thresholds to `0`), and SHALL auto-fold only `completed` blocks (and `failed` blocks
only when `folding.tool_calls.fold_on_error` is `true`), never `pending`,
`in_progress`, or diff blocks (`tracker.diff ~= nil`). Foldtext SHALL format as
`"  N lines folded - \`zo\` open | \`zc\` close"`. Exactly one window SHALL hold the
chat buffer at all times (visible window or matching hidden chat float
`ChatWidget._hidden_chat_winid`) so manual folds survive hide/show. Auto-scroll SHALL
run synchronously (`_capture_scroll` / `_apply_scroll` `G0zb` in the same tick) and
pause when the cursor is farther than `auto_scroll.threshold` (default 10) lines from
the bottom. (Constrained by: N-0001 R1, N-0001 R2, N-0001 R3, N-0001 R4)

#### Scenario: Streaming updates inside a folded block do not break the fold
- **WHEN** a tool-call block receives incremental output updates after crossing the fold threshold
- **THEN** body lines between the anchor pads update without destroying the fold or flickering the viewport

#### Scenario: Hide and reopen preserves manual folds
- **WHEN** the user hides the chat widget and later reopens it
- **THEN** previously folded and user-opened tool-call blocks retain their fold state

#### Scenario: Diff and in-progress blocks are never auto-folded
- **WHEN** a tool-call block carries a rendered diff or has status `in_progress`
- **THEN** `Fold.should_fold` returns `false` regardless of wrapped row count

### Requirement: Title truncation, kind-specific body rendering, and diff immutability
For non-diff blocks in `truncate_title_kinds` (`execute`, `think`, `SubAgent`, `fetch`,
`search`) whose argument exceeds `max_length` (default 50; `0` disables), the header
SHALL truncate with `"..."` (newlines escaped as `\n`) while placing the full title in
a 5-backtick fenced block inside the foldable body (`bash` for `execute`, `text`
otherwise), separated from output by `---`. `read` blocks SHALL summarize as
`"Read N lines"`; JSON output SHALL be pretty-printed; distinct incremental body
updates SHALL append with `---`. Once `tracker.diff` is set, subsequent updates SHALL
refresh only header and status highlights without replacing the diff body.
(Constrained by: N-0001 R1)

#### Scenario: Long execute command truncates header and moves full command into body
- **WHEN** an `execute` tool call's argument exceeds `max_length`
- **THEN** the header shows the truncated command and the full command renders in a fenced `bash` block inside the foldable body

### Requirement: Continuous borders across soft-wrapped lines and block navigation
The chat window SHALL render `╭ │ ╰` block borders via a stateless, `pcall`-guarded
window-local `'statuscolumn'` backed by O(log N) `NS_TOOL_BLOCKS` range extmarks
(rendering blank for `virtnum < 0` and `│` for `virtnum > 0`), SHALL preserve user
`chat.win_opts.statuscolumn`/`winhighlight` overrides, and SHALL NOT configure panel
windows with `style="minimal"`. `]t` / `[t` SHALL jump between `NS_TOOL_BLOCKS`
extmarks with count support and jump-list marks (`m'`).
(Constrained by: N-0002 R1, N-0002 R2, N-0002 R3)

#### Scenario: Soft-wrapped tool output keeps its left border
- **WHEN** a tool-call body line wraps across multiple screen rows
- **THEN** every wrapped continuation row displays the `│` border glyph in the statuscolumn

### Requirement: Stacked keyboard-navigable permission buttons outside the fold
The chat buffer SHALL render each pending permission option (sorted by kind priority:
`allow_once`, `allow_always`, `reject_once`, `reject_always`) on its own real buffer
row separated by spacer rows (`K = 2 * N` rows) below the bottom anchor pad and outside
the fold, keeping `end_right_gravity = true` on `NS_TOOL_BLOCKS`, displaying
provider-supplied `option.name` verbatim without truncation or mutating global
`'breakat'`. `PermissionManager` SHALL track concurrent pending requests in arrival
order without stealing focus on new arrivals, support `<C-n>`/`<C-p>` block cycling
(anchoring the status row via `zb` before placing cursor on button 1), row-gated
`expr=true` button keys (`h`/`j`/`k`/`l`/arrows/`<CR>`), ungated direct digits
`1`..`4` on the focused block, and auto-scroll suppression when the cursor sits on a
permission button row or pending block status row.
(Constrained by: N-0003 R1, N-0003 R2, N-0003 R3, N-0003 R4, N-0003 R5)

#### Scenario: Long provider labels wrap within their own button row
- **WHEN** a permission request includes long labels containing `/`, `.`, or `-`
- **THEN** each button renders on its own line without colliding with adjacent buttons or the status word

#### Scenario: Off-row cursor motion is not hijacked
- **WHEN** a permission block is pending and the user presses `h`, `j`, `k`, or `l` on a non-permission line
- **THEN** Neovim executes normal cursor movement rather than cycling permission buttons

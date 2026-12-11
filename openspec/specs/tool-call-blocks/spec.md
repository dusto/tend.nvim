# tool-call-blocks Specification

> Living spec: current observable behavior of tool-call block rendering, folding,
> borders, and permission buttons in the `tend.nvim` chat buffer. Updated by folding
> OpenSpec changes in the same PR as code changes; Git history is its record.

## Purpose

Render streaming tool calls and inline approval/permission buttons inside the chat
buffer cleanly under `wrap=on`, without viewport flicker, lost folds, broken borders,
or keymap interference.

## Requirements

### Requirement: Manual folding with preserved fold state across hide/show
The chat widget SHALL fold tool-call block bodies using `foldmethod=manual` bounded by
anchor pad lines, SHALL decide folding by wrapped screen rows rather than raw buffer
lines, and SHALL preserve manual fold state when the chat widget is hidden and reopened
via a single matching hidden chat float. (Constrained by: N-0001 R1, N-0001 R2, N-0001 R3, N-0001 R4)

#### Scenario: Streaming updates inside a folded block do not break the fold
- **WHEN** a tool-call block receives incremental output updates after crossing the fold threshold
- **THEN** body lines between the anchor pads update without destroying the fold or flickering the viewport

#### Scenario: Hide and reopen preserves manual folds
- **WHEN** the user hides the chat widget and later reopens it
- **THEN** previously folded and user-opened tool-call blocks retain their fold state

### Requirement: Continuous borders across soft-wrapped lines
The chat window SHALL render `╭ │ ╰` block borders through a window-local
`'statuscolumn'` backed by `NS_TOOL_BLOCKS` range extmarks and SHALL NOT configure
panel windows with `style="minimal"`. (Constrained by: N-0002 R1, N-0002 R2, N-0002 R3)

#### Scenario: Soft-wrapped tool output keeps its left border
- **WHEN** a tool-call body line wraps across multiple screen rows
- **THEN** every wrapped continuation row displays the `│` border glyph in the statuscolumn

### Requirement: Stacked keyboard-navigable permission buttons outside the fold
The chat buffer SHALL render each pending permission option on its own real buffer
row (separated by spacer rows) below the bottom anchor pad and outside the fold, using
the provider's `option.name` verbatim without mutating global `'breakat'`. Auto-scroll
SHALL pause when the cursor sits on a permission button row or pending block status row.
(Constrained by: N-0003 R1, N-0003 R2, N-0003 R3, N-0003 R4, N-0003 R5)

#### Scenario: Long provider labels wrap within their own button row
- **WHEN** a permission request includes long labels containing `/`, `.`, or `-`
- **THEN** each button renders on its own line without colliding with adjacent buttons or the status word

#### Scenario: Off-row cursor motion is not hijacked
- **WHEN** a permission block is pending and the user presses `h`, `j`, `k`, or `l` on a non-permission line
- **THEN** Neovim executes normal cursor movement rather than cycling permission buttons

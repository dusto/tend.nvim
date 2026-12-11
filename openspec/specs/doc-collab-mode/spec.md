# doc-collab-mode Specification

> Living spec: current observable behavior of Document-First Collab Mode (`:TendCollab`,
> `:TendDelegate`, `:TendCollabRun`, `:TendCollabRoster`, extmark anchor tracking,
> inline previews, and `doc:*` stream handling) in `tend.nvim`. Updated by folding
> OpenSpec changes in the same PR as code changes; Git history is its record.

## Purpose

Enable concurrent human and multi-agent collaborative authoring of Markdown documents
directly inside a live Neovim buffer using extmark-anchored sections, inline proposal
previews, direct attribution flashes, and a section roster.

## Requirements

### Requirement: Collab session lifecycle, apply/trigger modes, and keymap hygiene
`:TendCollab [staged|direct|gated|off]` SHALL require an open workspace and a named
buffer, serialize `collab.open` / `collab.close` FIFO per URI, install buffer-local
collab keymaps (`<localLeader>td`, `<localLeader>dr`, `<localLeader>dR`, `ga`, `gr`,
`gd`, `]a`/`[a`, `<localLeader>ds`, `<localLeader>dm`) while snapshotting and restoring
displaced buffer-local maps on close, display a right-aligned mode badge
(`󱚠 collab · <mode>`), and subscribe to the returned `doc:*` stream. `:TendCollabMode`
SHALL set or cycle `staged -> direct -> gated -> staged` via `collab.set_mode`.
Trigger modes SHALL support `manual` (default) and `on_save` (`BufWritePost`).
`TextChanged`/`TextChangedI` SHALL debounce `collab.sync_anchors` (300ms, skipped if
anchors unchanged); `BufFilePost` SHALL close the old URI and reopen under the new URI;
`BufUnload`/`BufWipeout` SHALL send `collab.close`; disconnect/reconnect SHALL reset
in-flight flags and reopen/resync valid open docs. (Constrained by: G-0002 R2, G-0007 R1)

#### Scenario: Closing collab mode restores displaced buffer-local keymaps
- **WHEN** a buffer had a user-defined `ga` mapping before `:TendCollab` was enabled and the user later runs `:TendCollab off`
- **THEN** `tend.nvim` sends `collab.close`, clears overlays, and restores the prior `ga` mapping

### Requirement: Directive parsing, extmark reconciliation, and safe delegation
The collab parser SHALL extract ATX headings (ignoring code fences), single-line
`<!-- @tend ... -->` directives beneath headings, and fenced `@tend` blocks.
`reconcile_sections` SHALL preserve existing extmark section IDs across human edits
(matching exact span → overlap → same `header_line`) so inserting duplicate headings
above a section never steals its ID, lease, or pending proposals. `:[range]TendDelegate`
SHALL work even when collab mode is off and capture its insertion/wrap span in a
temporary extmark before prompting via `vim.ui.input`. `:TendCollabRun[!]` SHALL hash
`(prompt_hash, provider, role, mode)` to skip unchanged directives unless `!`, cache
one session per `(section_id, provider)`, and invalidate cached sessions on stop/close
errors. (Constrained by: G-0007 R1)

#### Scenario: Inserting a duplicate heading above a delegated section preserves identity
- **WHEN** the user inserts a new section with the same heading text above an active delegated section
- **THEN** `reconcile_sections` keeps the original section's extmark ID, active lease, and pending proposals attached to the original block

### Requirement: Inline staged previews, direct attribution flashes, navigation, and roster
`collab_proposal_created` SHALL render inline virtual-line previews (summary,
`[ga] accept · [gr] reject · [gd] diff`, up to 6 diff lines + overflow count); `ga`
SHALL invoke `collab.resolve_proposal(accept)` (warning if `applied == false`), `gr`
SHALL prompt optional feedback and reject, and `gd` SHALL open `DiffReview` comparing
live anchor text against `prop.new_text`. `collab_section_applied` (direct mode) SHALL
apply a 1500ms `TendCollabDirect` flash keyed per flash ID so overlapping flashes do
not cancel each other. `]a`/`[a` SHALL cycle sections needing attention (pending
proposals, comments, `needs_input`, `error`, `staged`), and `:TendCollabRoster` SHALL
open the centered `tend-collab-roster` float jumping to the chosen section on `<CR>`.
(Constrained by: G-0002 R2)

#### Scenario: Rejecting a staged proposal clears its inline preview
- **WHEN** the user presses `gr` on a section with a staged proposal and submits feedback
- **THEN** `tend.nvim` calls `collab.resolve_proposal` with `reject` and removes the inline preview upon `collab_proposal_resolved`

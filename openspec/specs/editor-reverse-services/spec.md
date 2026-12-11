# editor-reverse-services Specification

> Living spec: current observable behavior of `daemon -> editor` reverse-RPC services
> (`EditorService`, `FileService` including `editor.patch_buffer` & `AnchorStore`, and
> `LspService`) in `tend.nvim`. Updated by folding OpenSpec changes in the same PR as
> code changes; Git history is its record.

## Purpose

Serve live Neovim buffer reads, conflict-checked whole-buffer and range/anchor-scoped
writes, diff/open actions, and open-buffer LSP navigation queries requested by `tendd`
over the bidirectional JSON-RPC socket.

## Requirements

### Requirement: Buffer reads and `changedtick`-checked whole-buffer writes
`editor.read_buffer` SHALL resolve an empty URI to the current buffer, returning live
buffer bytes (honoring `'eol'`) + `{changedtick}` + `open: true` when loaded, or raw
disk bytes + `{content_hash}` (SHA-256) + `open: false` when unloaded (empty if absent
on disk). `editor.write_buffer` SHALL require a loaded buffer and exact
`base.changedtick` match (returning `1002 conflict` with `data.uri` otherwise),
preserve trailing newline semantics via `'eol'`/`'fixeol'`, and return the updated
`{base: {changedtick}}`. (Constrained by: G-0002 R2, G-0007 R1)

#### Scenario: Concurrent buffer edit causes `editor.write_buffer` conflict
- **WHEN** `tendd` calls `editor.write_buffer` with a stale `changedtick`
- **THEN** `tend.nvim` returns `1002 conflict` without modifying the buffer

### Requirement: Anchor-scoped and range-scoped `editor.patch_buffer` with insert-mode guard
`editor.patch_buffer` SHALL reject requests specifying both or neither of `anchor_id`
and `edits` with `-32602` (`ERR_INVALID_PARAMS`), and unloaded buffers with
`1002 conflict`.
- **Anchor mode (`anchor_id`):** SHALL resolve the half-open 0-indexed extmark span in
  `AnchorStore` (`tend_collab_anchors`, treating collapsed non-empty marks as gone),
  SHALL reject with `1002 conflict` if the user is in Insert/Replace mode in that
  buffer with cursor inside the anchor span, SHALL verify optional `base_section_hash`
  (SHA-256 of `\n`-joined lines), SHALL replace only the anchor lines via
  `nvim_buf_set_lines` and re-anchor the same extmark ID, and SHALL return updated
  `{base: {changedtick}, section_hash}`.
- **Range mode (`edits`):** SHALL verify `base.changedtick`, reject invalid/negative or
  overlapping ranges with `-32602`, apply edits in canonical reverse order via
  `nvim_buf_set_text` (handling `'eol'`/`'fixeol'` at virtual EOF), and return updated
  `{base: {changedtick}}`. (Constrained by: G-0002 R2, G-0007 R1)

#### Scenario: Patching an anchor while user is typing inside it is rejected
- **WHEN** `editor.patch_buffer` targets `anchor_id` while Neovim is in Insert mode with the cursor inside that anchor's line span
- **THEN** `tend.nvim` returns `1002 conflict` without disturbing the user's typing

#### Scenario: Overlapping range edits are rejected before mutation
- **WHEN** `editor.patch_buffer` receives two range edits whose spans overlap
- **THEN** `tend.nvim` returns `-32602` and leaves the buffer unchanged

### Requirement: Open-buffer-only LSP reverse service and offset-encoding normalization
`editor.current_buffer` SHALL return `{uri: ""}` for unnamed or non-empty `buftype`
buffers. `editor.diagnostics`, `editor.symbols`, `editor.definition`,
`editor.references`, `editor.hover`, and `editor.code_actions` SHALL enforce an
open-buffer-only contract: unloaded URIs SHALL return `{uri, open: false}` with empty
results without loading files or starting LSP servers. Multi-client LSP results SHALL
aggregate in ascending client-ID order (except `hover`, where the first non-nil client
wins), convert UTF-8 byte columns to/from each client's offset encoding
(`utf-16`/`utf-8`/`utf-32`) with clamping, flatten hierarchical `DocumentSymbol` trees,
and convert `WorkspaceEdit` code actions into `FileChange[]` stamped with `FileBase`
(marking command-only/unresolved actions `edit: false`).
(Constrained by: G-0005 R1, G-0005 R2, G-0007 R1)

#### Scenario: Unloaded file URI does not trigger buffer load or LSP startup
- **WHEN** `tendd` calls `editor.diagnostics` or `editor.definition` for a file URI not loaded in Neovim
- **THEN** `tend.nvim` immediately returns `{uri, open: false}` with empty results

# Project context: tend.nvim (Neovim plugin)

- Role: Neovim editor and control client for TEND; consumes `plugin_to_daemon` and
  `daemon_to_client` and provides `daemon_to_editor` (`editor.*`) reverse RPCs per
  `../tend-planning/design/contracts/daemon-jsonrpc.md`.
- Constraints: accepted ADRs in `../tend-planning/adr/global/` (`G`) and
  `../tend-planning/adr/tend-nvim/` (`N`) — this repo holds no ADRs (G-0001 R1).
  Cite by ID (`G-NNNN Rn`, `N-NNNN Rn`) in every proposal and spec.
- New permanent rules: open an ADR PR in `tend-planning` and decide it before writing code.
- Changes: draft in `openspec/changes/<id>/` during a PR; fold deltas into `openspec/specs/`
  and remove the change folder before merge.
- Work tracking: beads in `../tend-planning/.beads/` (`BEADS_DIR=../tend-planning/.beads bd ...`,
  label `repo:tend.nvim`).

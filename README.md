# tend.nvim

Neovim plugin for **TEND** (Tasked Editor-Native Delegation) — a local-first,
supervised, editor-native AI work system. `tend.nvim` is the Neovim UX for the
[`tend`](https://github.com/dusto/tend) daemon (`tendd`), talking to it over a
bidirectional JSON-RPC Unix socket.

The daemon owns ACP provider processes, sessions, approvals, events, and
editor/pane/LSP/collab tooling. The plugin renders chat, tool-call blocks,
approvals/permissions, diffs, and Document-First Collab Mode, and forwards
editor-local actions.

> **End-to-end guides:** See the [TEND User Documentation Hub](https://github.com/dusto/tend/blob/main/docs/README.md)
> ([Getting Started](https://github.com/dusto/tend/blob/main/docs/getting-started.md),
> [Configuration](https://github.com/dusto/tend/blob/main/docs/configuration.md),
> [Daily Workflow](https://github.com/dusto/tend/blob/main/docs/daily-workflow.md),
> [Document Collaboration](https://github.com/dusto/tend/blob/main/docs/doc-collab.md),
> [Surfaces & Sandboxing](https://github.com/dusto/tend/blob/main/docs/surfaces-and-sandboxing.md)) for
> full-stack setup and workflows across `tendd`, providers, `tend.nvim`, and optional
> `tend-ui`. This README and `:help tend.txt` cover Neovim-specific setup, commands,
> and keymaps.

## Requirements

- **Neovim 0.12+** — installed below with the built-in plugin manager
  (`vim.pack`, added in 0.12). No external plugin manager is needed.
- the TEND daemon (`tendd`): https://github.com/dusto/tend

## Install

Neovim 0.12 ships a built-in plugin manager, `vim.pack`, so `tend.nvim` installs
with no other components. Add this to your `init.lua`:

```lua
vim.pack.add({ "https://github.com/dusto/tend.nvim" })
require("tend").setup({})
```

To pin a specific SemVer release from
[GitHub Releases](https://github.com/dusto/tend.nvim/releases):

```lua
-- vim.pack (Neovim 0.12+): pin an exact tag or version range
vim.pack.add({
  { src = "https://github.com/dusto/tend.nvim", version = "v0.1.0" },
})
require("tend").setup({})
```

Using `lazy.nvim` with a pinned tag:

```lua
{
  "dusto/tend.nvim",
  tag = "v0.1.0",
  opts = {},
}
```

`vim.pack.add` clones the plugin on first start and adds it to the runtimepath;
`require("tend").setup()` registers the `:Tend*` commands. Update with
`:lua vim.pack.update()`; remove with `:lua vim.pack.del({ "tend.nvim" })`.

Then start the daemon (see the [`tend`](https://github.com/dusto/tend) repo) and
run `:TendConnect`. See `:help tend.txt` for commands and configuration.

## Usage

`require("tend").setup()` registers the `:Tend*` commands. Everything below is
driven by them; `:help tend-daemon` has the full reference.

1. **Connect.** `:TendConnect` — attach to the daemon and open the workspace for
   the current directory. Run this first.
2. **Start a session.** `:TendSessionNew` picks a provider and starts a session,
   then `:TendChat` opens the chat and sends prompts. Replies, thinking, and
   tool-call blocks stream into the chat widget.
3. **Supervise.** Mutating actions (file edits, buffer writes, and commands)
   surface as **approvals** — a diff or command you approve or deny in place
   (`:TendApprove` re-lists pending ones). Review a change set with `:TendDiff`
   / `:TendOpenChanges`.
4. **Optional task tracking.** Select text and run `:'<,'>TendTaskNew` to get a
   prefilled task form: `<C-s>` creates it, `<C-d>` creates it and opens the
   delegate picker, which lists `+ New session · <provider>` for each enabled
   provider plus the running sessions. `:TendTaskDelegate` delegates the current
   task later; `:TendTaskPick` picks one from the backlog. No task is required to
   approve edits.

Other surfaces: `:TendSessionAttach` (`<localLeader>S`, switch focused session),
`:TendSessionDisconnect` (detach locally while keeping the daemon session alive),
`:TendSessionStop` (end the daemon session), `:TendSessionInfo` (live token/context
usage), `:TendSessionRename`, `:TendProvider` / `:TendPersona`,
`<localLeader>m` / `<S-Tab>` / `<localLeader>t` (model, mode, and thought-level
selectors), `gi` (turn inspector inside chat), `:TendMemory` / `:TendMemoryWrite`,
`:TendCollab` / `:TendCollabMode` / `:TendDelegate` / `:TendCollabRun` /
`:TendCollabRunAll` / `:TendCollabRoster` (document-first collaborative editing; see
`:help :TendCollab`), and `:TendEvents` (the plugin↔daemon protocol log). Attach editor context to the next turn with `:TendAddSelection`
(ranged), `:TendAddFile`, `:TendAddDiagnostics`, and stop a turn with
`:TendStop`.

**Other tend clients.** If another client (for example a terminal panel) owns
the daemon's `approvals` surface, tend.nvim defers its automatic approval popup
to it and resumes automatically if that client goes away; `:TendApprove` always
opens the float manually. Disable the coordination with
`require("tend").setup({ ui = { external_surfaces = "never" } })` (default
`"auto"`). Without any other client, nothing changes. See `:help tend-config-ui`
and [Optional Surfaces & Sandboxing](https://github.com/dusto/tend/blob/main/docs/surfaces-and-sandboxing.md).

## Keymaps

Inside Tend's own windows (chat, prompt, approvals) keymaps are set
automatically and are configurable via the `keymaps` option to `setup()` — see
`:help tend-keymaps`.

The **editor-wide** context actions have **no default keymaps** — tend does not
claim keys in your buffers. Bind their `<Plug>` targets to keys you own:

```lua
vim.keymap.set("x", "<leader>as", "<Plug>(tend-add-selection)")
vim.keymap.set("n", "<leader>af", "<Plug>(tend-add-file)")
vim.keymap.set("n", "<leader>ad", "<Plug>(tend-add-buffer-diagnostics)")
vim.keymap.set("n", "<leader>aD", "<Plug>(tend-add-line-diagnostics)")
vim.keymap.set("n", "<leader>ax", "<Plug>(tend-stop)")
```

`<Plug>(tend-add-selection)` is a visual-mode map (it reads the live selection);
the rest are normal-mode.

## Integrations

The plugin plays well with other buffer plugins (Copilot, lualine,
render-markdown, blink.cmp/nvim-cmp) — see `:help tend-integrations` for the
per-plugin setup.

**Editor tools for agents (MCP).** Agents that don't use ACP's client
filesystem calls (e.g. Kiro) still get supervised editor access: the **daemon**
exposes tend's editor operations as MCP tools and its `write`/`edit` tools route
through the same approval-gated diff review. This is entirely daemon-side —
there is nothing to install or configure in the plugin; the buffer edits and
approval floats you already see are how those tools surface. See
`:help tend-mcp-editor-tools` and the [`tend`](https://github.com/dusto/tend)
repo.

## Customization (Ricing)

Override any highlight group before or after `setup()` with `vim.api.nvim_set_hl`
(existing definitions are preserved on load; see `:help tend-highlight-groups`
for the full list):

```lua
vim.api.nvim_set_hl(0, "TendCollabWorking", { fg = "#61afef", italic = true })
vim.api.nvim_set_hl(0, "TendCollabStaged", { fg = "#e5c07b", bold = true })
```

| Highlight Group | Purpose | Default |
| --- | --- | --- |
| `TendCollabWorking` | Active collab agent status banner | `fg=#61afef italic` |
| `TendCollabStaged` | Staged proposal preview & mode header | `fg=#e5c07b bold` |
| `TendCollabDirect` | Brief attribution flash on direct apply | `bg=#155729` |
| `TendCollabComment` | Inline collab review comments | links to `DiagnosticVirtualTextInfo` |
| `TendCollabSign` | Gutter sign for collab review comments | links to `DiagnosticSignInfo` |

## Credits

Derived from [carlos-algms/agentic.nvim](https://github.com/carlos-algms/agentic.nvim)
(MIT). The chat/diff/tool-call UI primitives originate there; ACP transport and
session ownership live in the TEND daemon (`tendd`).

## License

MIT — see [LICENSE.txt](LICENSE.txt).

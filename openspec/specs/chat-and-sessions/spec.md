# chat-and-sessions Specification

> Living spec: current observable behavior of `:Tend*` session commands, `ChatWidget`
> tabpage isolation and lifecycle, transcript views, turn inspector, prompt context
> attachments, slash completion, native clipboard image paste, and persona discovery
> in `tend.nvim`. Updated by folding OpenSpec changes in the same PR as code changes;
> Git history is its record.

## Purpose

Provide the primary Neovim chat, session, and prompt-authoring interface driven by
`tendd` sessions while preserving clean tabpage isolation, window option scoping, and
keyboard-first navigation.

## Requirements

### Requirement: Tabpage-isolated `ChatWidget` lifecycle and window/buffer safety
`tend.nvim` SHALL hold one connection-scoped `commands.Context` per Neovim instance
(`setup()` disposes any prior context) and lazily bind `ChatWidget` to a tabpage with
one `TendChat` buffer per tracked session. `open`, `toggle`, and `:TendChat` SHALL warn
if no session is focused (never implicitly spawning a session). `hide()` SHALL guarantee
a non-widget fallback window exists in the tabpage (avoiding E444), wrap closes in
`_avoid_auto_close_cmd`, and attach a single matching hidden chat float
(`_hidden_chat_winid`). `destroy()` SHALL check `nvim_list_tabpages()` before calling
`hide()` (preventing Neovim 0.11.x `TabClosed` segfaults). `BufferGuard` SHALL redirect
foreign buffers out of widget windows; `WindowDecoration` SHALL write window-local
options via `vim.wo[winid][0]`, defer to existing `winbar` (e.g. lualine), and rename
colliding buffer names (`<name>-old-N`) to avoid E95. `FileChangedShell` SHALL
auto-reload external disk changes. (Constrained by: N-0001 R3, N-0002 R2, N-0002 R3)

#### Scenario: Hiding widget with no other window in tabpage does not trigger E444
- **WHEN** the user hides `ChatWidget` while its panels are the only windows in the current tabpage
- **THEN** `tend.nvim` opens a non-widget fallback window first and closes the widget windows cleanly

### Requirement: Session management and independent selector axes
`tend.nvim` SHALL provide `:TendSessionNew` (picking from `provider.list`, starting a
task-less session), `:TendSessionAttach` (`<localLeader>S`, listing daemon sessions
with cursor reset to 0 for full replay), `:TendSessionDisconnect` (local teardown
without stopping daemon session), `:TendSessionStop` (`agent.stop` + local teardown),
and `:TendSessionRename` (`session.rename`, empty clears, live-updated by
`session_renamed` without clobbering a newly focused session on late reply). Model
(`<localLeader>m`), behavior mode (`<S-Tab>`), and thought level (`<localLeader>t`)
SHALL operate as independent daemon selector axes (`session.set_model`, `set_mode`,
`set_thought_level`), reporting cleanly when a provider exposes no options and keeping
headers updated via `agent_*_updated` events. (Constrained by: G-0007 R1)

#### Scenario: Disconnecting a session leaves it running in `tendd`
- **WHEN** the user runs `:TendSessionDisconnect`
- **THEN** `tend.nvim` untracks the stream and deletes the local chat buffer without calling `agent.stop`

### Requirement: Transcript rendering, turn inspector, and navigation
`ChatView` SHALL deduplicate events by `kind:seq`, render `user_prompt`,
`agent_message_chunk`, `agent_thought_chunk` (single reused `NS_THINKING` extmark),
`tool_call`/`tool_call_update`, `agent_error`, `summary`, and `turn_end` (adding dim
virtual-line usage `↑in ↓out · ctx ~N%` when fresh `agent_token_usage` arrived).
Pressing `gi` in a tracked chat buffer SHALL open `TurnInspectorView` for the turn at
the cursor (sections `Prompt`, `Context`, `Tokens`, `Tools & MCP`, folded level-1 via
`foldmethod=expr`, `za` toggle, `q`/`<Esc>`/`BufLeave` close). `]]`/`[[` SHALL jump
markdown H1–H3 headings, `]t`/`[t` SHALL jump tool-call blocks, and insert-entry keys
(`a`/`A`/`o`/`O`/`i`/`I`/`c`/`C`/`x`/`X`) in non-input panels SHALL focus the prompt
in insert mode. (Constrained by: N-0001 R1, N-0001 R2)

#### Scenario: Turn inspector resolves the turn under cursor
- **WHEN** the user presses `gi` on a line inside an earlier or in-progress turn in the chat buffer
- **THEN** `tend.nvim` opens the floating turn inspector showing that turn's prompt, context, tokens, and tools

### Requirement: Prompt context attachments, file picker, native clipboard images, and slash completion
`FileList`, `CodeSelection` (requiring range on `:TendAddSelection`), and
`DiagnosticsList` (all supporting `d` removal) SHALL build typed `agent.prompt`
`content` blocks (`text`, `<selected_code>`, base64-inlined `image`/`audio` or
`resource_link`, `<diagnostic>`) and clear after prompt or `/slash` submission.
`@` omnifunc and `<localLeader>f` SHALL pick project files (`rg` → `fd` →
`git ls-files` → glob). Clipboard image paste (`<localLeader>p`/`<C-v>`) SHALL use
platform-native tools (`osascript`, `powershell.exe` + `wslpath -w`, `wl-paste`,
`xclip`) with no external plugin dependency and no SSH auto-copy; `vim.paste` SHALL
intercept pasted/dropped existing file paths inside the widget. Line-1 `SlashComplete`
SHALL complete daemon + provider commands (`slash.list`) and first-arg completions
(`slash.complete`) and submit `/...` via `slash.invoke`. `:TendPersona` SHALL discover
personas in rank order `.tend/personas/` > `.claude/agents`/`.opencode/agent` >
`$XDG_CONFIG_HOME/tend/personas`. (Constrained by: N-0007 R1, N-0007 R2, N-0007 R3)

#### Scenario: Missing clipboard tool displays setup guidance without erroring
- **WHEN** the user triggers clipboard image paste on Linux without `wl-paste` or `xclip` installed
- **THEN** `tend.nvim` shows the platform tool guidance float cleanly without crashing

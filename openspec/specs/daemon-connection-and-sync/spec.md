# daemon-connection-and-sync Specification

> Living spec: current observable behavior of `tend.nvim` daemon socket connectivity,
> contract version negotiation, reconnect lifecycle, epoch-aware cursor persistence,
> `:TendEvents` wire logging, and `:checkhealth tend`. Updated by folding OpenSpec
> changes in the same PR as code changes; Git history is its record.

## Purpose

Maintain a resilient, zero-dependency LuaJIT bidirectional JSON-RPC 2.0 connection to
`tendd` over `tend.sock` with strict version checking, resumable multiplexed event
streams, and inspectable protocol diagnostics.

## Requirements

### Requirement: Libuv Unix socket transport and reject-at-handshake version check
`tend.nvim` SHALL connect over a libuv Unix pipe (`daemon.socket` or
`$XDG_RUNTIME_DIR/tend/tend.sock`, fallback `/tmp/tend-<uid>/tend.sock`) speaking
newline-delimited JSON-RPC 2.0, trampolining all libuv read/connect/EOF callbacks via
`vim.schedule`. During `daemon.hello`, it SHALL require `plugin_to_daemon >= 0.25.0`,
`daemon_to_editor >= 0.2.0`, and `daemon_to_client >= 1.0.0` with matching major
versions. On version mismatch, it SHALL record `version_mismatch`, notify the user,
close the socket, and terminate without entering a reconnect loop.
(Constrained by: G-0002 R2, G-0002 R3, G-0007 R1)

#### Scenario: Incompatible daemon major version stops cleanly without reconnect loop
- **WHEN** `tendd` reports a `daemon_to_client` version incompatible with `>= 1.0.0`
- **THEN** `tend.nvim` records `version_mismatch`, closes the socket, and does not schedule automatic reconnect retries

### Requirement: Stable editor registration, reconnect, and fail-fast RPCs
After handshake, `tend.nvim` SHALL call `client.register` with stable
`client_id: "nvim-" .. getpid()`, `role: "editor"`, and `prompt_capable: true`, reused
across reconnects. Requests issued while disconnected SHALL fail immediately with
synthetic error `ERR_NOT_CONNECTED (-32001)`, while `when_connected` SHALL queue waiters
until bootstrap finishes. On non-version transport drops, `tend.nvim` SHALL notify
`subscriber`, `approvals`, and `collab` (`on_disconnect`) and retry every
`reconnect_delay_ms` (2000ms) unless stopped. (Constrained by: G-0007 R1)

#### Scenario: RPC while disconnected fails fast without hanging
- **WHEN** a command issues an RPC before the daemon connection is established
- **THEN** the request fails immediately with `-32001` rather than blocking

### Requirement: Epoch-aware resumable streams, dedup, and compaction recovery
`StreamSubscriber` SHALL pass `daemon_epoch` into `CursorStore:set_epoch(epoch)`:
reconnecting to the same epoch SHALL retain workspace-grouped cursors and summary dedup
keys; a new epoch (daemon restart) SHALL discard them so streams replay from seq 0.
Raw events SHALL deduplicate via `seq <= cursor`, while `kind == "summary"` records
SHALL deduplicate independently by `(workspace_id, stream_id, seq)`. Listener errors
(`pcall`) SHALL leave the cursor unadvanced. On `ERR_CURSOR_COMPACTED (1001)` with
`data.boundary_seq`, `StreamSubscriber` SHALL reset the cursor to `boundary_seq - 1`
and resubscribe once; on `event.subscription_closed`, it SHALL resubscribe from the
current cursor. Re-tracking an already-tracked stream SHALL swap its listener without
sending a duplicate `events.subscribe`. (Constrained by: G-0002 R2)

#### Scenario: Daemon restart resets cursors and replays streams
- **WHEN** `tendd` restarts with a new `daemon_epoch` and `tend.nvim` reconnects
- **THEN** `CursorStore` clears prior cursors and `StreamSubscriber` replays tracked streams from sequence `0`

#### Scenario: Listener error does not advance stream cursor
- **WHEN** a stream event listener throws an error during `event.push`
- **THEN** `StreamSubscriber` catches the error via `pcall` and leaves the cursor unchanged so the event can be redelivered on resubscribe

### Requirement: Protocol log (`:TendEvents`) and health check (`:checkhealth tend`)
`tend.nvim` SHALL maintain a passive 500-entry protocol ring buffer (isolating trace
sink errors via `pcall`) displayed read-only in a new tab (`tend://events`,
`filetype=tendevents`) via `:TendEvents`, showing a placeholder line when empty.
`:checkhealth tend` SHALL verify Neovim `>= 0.11.0`, report pinned minimums plus live
daemon status/versions/epoch (or `version_mismatch`), and probe native clipboard image
tools per platform. (Constrained by: N-0007 R1)

#### Scenario: `:TendEvents` renders cleanly with no wire traffic
- **WHEN** the user runs `:TendEvents` before any daemon traffic has occurred
- **THEN** `tend.nvim` opens the read-only `tend://events` tab with a placeholder line

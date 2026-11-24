# nyaterminal architecture

A native iOS and macOS client for [herdr](https://github.com/herdrdev/herdr). It manages many
machines from one window. Each machine runs its own herdr server; the app talks to each over SSH.

This document is binding. If an implementation needs to deviate, update this document in the same
change and say why.

## Product scope

In scope:

- Many machines over SSH, each with independent reconnect.
- Pure libssh2. No system `ssh`, no reading `~/.ssh/config`. Hosts are managed in the app.
- Host settings: name, address, port, user, auth method, herdr session name, optional SOCKS5
  proxy, keepalive, whether this device connects, whether the machine is only on this device, plus a connection test.
- iCloud sync of machines, accepted host keys and the settings that suit every device, near real time, and of keys and
  passwords when turned on. See "Decisions from iCloud sync".
- Key management: generate Ed25519, import OpenSSH private keys (with passphrase), view and copy
  the public key, delete, show which hosts use a key, and install a public key into a remote
  `authorized_keys`.
- Workspaces: spaces, tabs, panes, agents, aggregated across machines. Create, rename, close and
  reorder spaces, tabs and terminals. Search across machines.
- Terminal: full terminal per pane, tab split layout, reconnect, selection, links, paste, resize,
  scrollback through herdr.
- Files: SFTP browser, upload and download with progress, cancel and conflict handling. Paste
  files or images to a pane.
- Agent notifications, on a Mac only: the system's notification when an agent finishes or waits for a person, on any machine,
  while the app is open (added back on November 24; see "Agent notifications (Mac)"). No alerts list: an agent's state shows on
  its workspace in the sidebar, as in herdr.
- macOS only: a Local machine that talks to the local herdr.

Out of scope: Tailscale or tailcat, Claude history, remote probes or stats, starting agents from
the UI ("New Agent"), background push for agents, automatic remote herdr install, Windows remote
hosts. Builds are signed with the owner's team (`project.yml`), for iCloud and the Keychain.

Distribution (decided November 4): iOS through TestFlight and the App Store. The Mac with Developer ID, notarized, outside the
Mac App Store, because the App Sandbox would take away the Local machine (it starts herdr and reaches its socket under
`~/.config`). The Mac has the hardened runtime for notarization. Both apps carry `Apps/Shared/PrivacyInfo.xcprivacy`, and the
open source notices are in Settings › About (`Resources/Acknowledgements.txt` in AppComposition). The steps a person runs are in
`docs/DEFERRED.md`, "Before TestFlight and a release".

Platform differences are limited to: iOS has no Local machine and no notifications, and each platform has its own shell
(navigation, menus, keyboard, gestures, file pickers, the Mac's notification center). Everything else is shared code.

## Layers

One SwiftPM package at the repository root. `Package.swift` enforces direction: a target may depend
only on the layers below it, plus the same-layer edges drawn here: `SSHHostLink -> SSHKit`,
`Fleet -> MachineRuntime`, `HerdrClient -> TerminalBackend` and `CloudSync -> HostCatalog`. `Fleet` also reads `HostLink`, a lower layer, for the file system it hands out. `scripts/check-boundaries.pl` holds the exact table.

```
Apps       Apps/NyaMac, Apps/NyaiOS      scenes, menus, thin entry points
Compose    AppComposition                builds the dependency graph
Features   FeatureHosts FeatureKeys FeatureWorkspace FeatureTerminal FeatureFiles FeatureNotifications
Runtime    MachineRuntime Fleet Transfers Navigation HostCatalog CloudSync
Protocol   HerdrClient -> TerminalBackend
Transport  SSHHostLink LocalHostLink (macOS only) -> SSHKit -> CLibSSH2, COpenSSL
           HostLink (protocols only)
Base       Domain  Vault  DesignSystem
```

| Target | Owns | Must not |
| --- | --- | --- |
| `Domain` | Value types: `Host`, `MachineID`, spaces, tabs, panes, agents, statuses | Import anything but Foundation |
| `Vault` | Keychain storage, key generation and parsing, known-host fingerprints | Know about SSH sessions or UI |
| `DesignSystem` | Colors, type, spacing, shared small views | Know about domain workflows |
| `HostLink` | `HostLink`, `ByteStream`, `RemoteFileSystem` protocols and errors | Contain implementations |
| `SSHKit` | Dialing, SOCKS5, handshake, auth, host key, channels, SFTP, keepalive | Know herdr exists; expose libssh2 types |
| `SSHHostLink` | `HostLink` over `SSHKit` | Contain herdr logic |
| `LocalHostLink` | `HostLink` over Unix socket, `posix_spawn`, POSIX file calls | Build on iOS (its only edge is macOS-conditional, so `AppComposition` uses `#if canImport`) |
| `TerminalBackend` | What a backend is: `TerminalBackend`, `BackendMachine`, `BackendConnection`, `PaneTerminalStream`, and the neutral values the runtime and the features share (`BackendInfo`, `MachineFailure`, `WorkspaceOperation`, `TerminalAccess`, `TerminalFrame`, `TerminalCommand`). Features see a backend only through it. See docs/BACKENDS.md | Know any backend |
| `HerdrClient` | herdr: RPC codec, typed methods, event stream, `TerminalStream`, the endpoint protocol (`Endpoint/`: bincode codec, `EndpointVTEncoder`, a viewer per tab shown), and `HerdrBackend`, which finds herdr, follows its session (event reconciliation, `UnseenFinishes`) and runs its server commands | Hold UI state or reconnect policy |
| `MachineRuntime` | One machine: connection state machine, the snapshot the backend hands it, commands while online | Know other machines, or which backend it runs |
| `Fleet` | Aggregated read models across runtimes | Send RPCs directly |
| `Transfers` | Transfer queue, progress, cancel, conflicts, safe names, pasted-file upload, shell words | Know UI |
| `Navigation` | `SelectionStore`, deep-link routes | Depend on features |
| `HostCatalog` | Persisted host list, as JSON, and what each write changed | Hold secrets |
| `CloudSync` | Keeping machines, keys and host keys in step with iCloud: `SyncCoordinator`, the CloudKit transport | Know UI |
| `Feature*` | One `@Observable` model set plus SwiftUI views for one feature | Import another feature |
| `AppComposition` | Wires everything; the only target that sees all others | Hold business logic |

### `HostLink`

The seam that keeps SSH and Local identical above the transport:

```swift
public protocol HostLink: Sendable {
    func openSocket(_ path: RemotePath) async throws -> any ByteStream
    func exec(_ command: RemoteCommand) async throws -> any ByteStream
    func fileSystem() async throws -> any RemoteFileSystem
}
```

`SSHKit` does not import `HostLink`: it has its own `SSHChannel`, `SFTPClient` and `SSHError`, and
`SSHHostLink` maps them to the seam's `ByteStream`, `RemoteFileSystem` and `HostLinkError`. That keeps
`SSHKit` free of app concerns, and `SSHHostLink` is the only place that knows both. `SSHHostLink` also
reads `Domain.Host`, and `Vault` for keys, secrets and known hosts.

`Foundation` has its own `Host` on macOS, so a file importing both writes `Domain.Host`.

| Capability | SSH | Local |
| --- | --- | --- |
| `openSocket` | `direct-streamlocal` channel (primary RPC path, see Decisions) | Unix socket |
| `exec` | exec channel | `posix_spawn` with pipes, see M5 |
| `fileSystem` | SFTP | POSIX calls on its own threads, see M5 |

## herdr facts

Verified in phase M0 against herdr 0.9.0 (the `lyn` host, over SSH) and 0.9.3 (local, through a
loopback `sshd`) unless noted. Evidence and commands are under `Spikes/`, recorded samples under
`Tests/Fixtures/herdr/`.

### RPC

- API: newline-delimited JSON over `~/.config/herdr/herdr.sock`, or
  `~/.config/herdr/sessions/<name>/herdr.sock` for a named session. Docs:
  `docs/next/website/src/content/docs/socket-api.mdx` in the herdr repo. `herdr api schema --json`
  prints the server's own JSON Schema.
- One request per connection. The server closes the connection after the reply; a second request
  gets nothing. `events.subscribe` holds a connection open and streams.
- `direct-streamlocal` needs an absolute socket path. Relative and `~/` paths fail with channel open
  failure, as does a missing socket. Read `$HOME` once per connection through exec.
- Latency: on a 38 ms RTT link one RPC costs about 178 ms (100/100 ok, p50 180, p95 183, max 186):
  channel open 38, reply 101, close 39. The 100 is herdr's: `CONNECTION_POLL_INTERVAL` in
  `src/api/server.rs` sleeps when the request line is not yet readable. A local Unix socket that
  writes right after connecting answers in 0.2 ms. So coalesce refreshes and do not chain RPCs.
- `herdr --session NAME remote-api-bridge` gives the same API on stdio, but **it does not exist in
  0.9.0**: `unknown command`, exit 2, and the string is absent from the binary. Present in 0.9.3,
  where `remote-api-bridge --check` prints `herdr-api-bridge-v1`. First version 0.9.1, see the M2 decisions. It is
  also one request per process (5 pipelined requests, 1 reply).
- Unknown request fields are ignored silently. `pane.split` with `pane_id` instead of
  `target_pane_id` split the focused pane in another workspace. Check each param name against the
  schema when writing typed methods, and test against a fixture.
- `ping` result: `{"type":"pong","version":"0.9.0","protocol":22,"capabilities":{...}}`. Capabilities
  do not advertise terminal commands, so gate those on `version`.
- Errors: `{"id":"req","error":{"code":"pane_not_found","message":"..."}}`. A request that fails to
  parse replies with `"id":""`, `"code":"invalid_request"`.

### `session.snapshot`

`result` is `{"type":"session_snapshot","snapshot":{...}}`. Snapshot keys: `version`, `protocol`,
`focused_workspace_id`, `focused_tab_id`, `focused_pane_id`, `workspaces`, `tabs`, `panes`, `layouts`,
`agents`. The focused keys are absent when the session is empty.

| Array | Record fields |
| --- | --- |
| `workspaces` | `workspace_id`, `number`, `label`, `focused`, `pane_count`, `tab_count`, `active_tab_id`, `agent_status` |
| `tabs` | `tab_id`, `workspace_id`, `number`, `label`, `focused`, `pane_count`, `agent_status` |
| `panes` | `pane_id`, `terminal_id`, `workspace_id`, `tab_id`, `focused`, `cwd`, `foreground_cwd`, `terminal_title`, `terminal_title_stripped`, `agent_status`, optional `agent`, `scroll`, `revision` |
| `layouts` | `workspace_id`, `tab_id`, `zoomed`, `area`, `focused_pane_id`, `panes` (`pane_id`, `focused`, `rect`), `splits` (`id`, `direction`, `ratio`, `rect`) |
| `agents` | `terminal_id`, `agent`, `terminal_title`, `terminal_title_stripped`, `agent_status`, `workspace_id`, `tab_id`, `pane_id`, `focused`, `state_change_seq`, `cwd`, `foreground_cwd`, `revision` |

`scroll` is `{"offset_from_bottom","max_offset_from_bottom","viewport_rows"}`. `agent_status` is one of
`idle`, `working`, `blocked`, `done`, `unknown`. `agent` is herdr's own lowercase id for what it detected, such as `claude`
for Claude Code and `cursor` for cursor-agent; code that asks which agent it is compares this. A pane may also carry
`display_agent`, a name such as `Claude` that an integration reported through `pane.report_metadata`. That is only for
showing (`Pane.agentName`) and never replaces the id. Neither herdr 0.9.5 nor its built-in integrations set it. IDs look like `w1F:t1`, `w1F:p1`, `term_65f33350e72d230`;
the workspace part is not purely decimal. Pane, tab and workspace IDs are scoped to one server. Always
pair them with `MachineID`.

`layout.export` takes `tab_id` and returns the split tree: `result.layout.root` is
`{"type":"pane","pane_id","cwd"}` or `{"type":"split","direction","ratio","first","second"}`.

### Events

- `events.subscribe` params: `{"subscriptions":[{"type":"workspace.created"},...]}`. Ack:
  `{"id":"sub","result":{"type":"subscription_started"}}`. The list is fixed for the connection, and
  one bad entry rejects the whole request.
- Subscribe to events first, then read the snapshot. Events invalidate; they are not a log to replay.
- Global types need only `type`: `workspace.*`, `worktree.*`, `tab.*`, `pane.created|closed|updated|
  focused|moved|exited|agent_detected`, `layout.updated`.
- `pane.agent_status_changed`, `pane.scroll_changed` and `pane.output_matched` **require `pane_id`**.
  In the recordings the global stream produced nothing when an agent went from idle to working, so
  notifications need a pane-scoped subscription covering every pane, replaced when panes change.
- Wire names differ by kind. Global: `{"event":"workspace_created","data":{"type":"workspace_created",
  "workspace":{...}}}`, underscored, with `data.type`. Pane-scoped:
  `{"event":"pane.agent_status_changed","data":{"agent","agent_status","pane_id","workspace_id"}}`,
  dotted, no `data.type`. The decoder must accept both, and ignore unknown events.
- On server stop a subscription gets EOF with no final record.

### Terminal streams

`herdr [--session NAME] terminal session control <target> [--takeover] [--cols N] [--rows N]`, over
exec, no PTY. `<target>` is a pane, terminal or agent id. `observe` is the read-only form.

stdout, one JSON record per line:

```
{"type":"terminal.frame","seq":1,"encoding":"ansi","width":100,"height":30,"full":true,"bytes":"<base64>"}
{"type":"terminal.closed","reason":"detached"}
```

stdin, one JSON command per line:

```
{"type":"terminal.input","text":"ls\r"}            or "bytes":"<base64>", not both
{"type":"terminal.resize","cols":80,"rows":24}     optional cell_width_px, cell_height_px
{"type":"terminal.scroll","direction":"up","lines":3}  lines is u16; optional source
                                                   ("wheel" or "page_key"), column, row, modifiers
{"type":"terminal.release"}
{"type":"terminal.mouse","action":"down","button":"left","column":4,"row":4,"modifiers":0}
```

An invalid command prints a line on stderr and the stream carries on. Input larger than 1 MiB per
message is rejected (source, `MAX_INPUT_PAYLOAD`; 100 kB sent fine).

- **`terminal.mouse` is not in 0.9.0** (`unknown variant`, ignored). It works on 0.9.3. The versioned
  docs first mention it in 0.9.2, which was not run. Gate on `version`.
- **Frames.** `seq` starts at 1 per client and had no gaps, including after an 8 s reader stall. The first
  frame arrives unprompted, `full:true`, 221 to 257 ms after exec on a 38 ms link. Each frame is one
  synchronized update: `ESC[?2026h ESC[?25l ESC]8;;ESC\ ... ESC[?2026l`. A resize's first frame is
  `full:true`; so is a takeover's. Scroll frames are incremental.
- **Frames are a re-rendered grid, not the PTY stream.** Passed through: SGR including truecolor, OSC 8
  links, cursor shape, wide characters. **Not** passed through: alternate screen, mouse modes, `?2004`,
  `?1004`, titles (use `terminal_title`), OSC 52, OSC 7, BEL, or terminal queries. So the local
  terminal never knows the application's modes and has nothing to answer.
- **Correctness.** Incremental frames fed to libghostty matched both a fresh observer's full frame and
  `pane.read` at 28 of 28 checkpoints: vim 10, htop 7, cursor-agent 11 (294 frames, spinner running,
  resizes included). The comparison is of text. Colors were only checked by eye in screenshots.
- **Latency.** Keystroke to frame p50 42 ms, p95 45 ms on a 38 ms link, the same as PTY attach (p50 41 ms).
  Resize to first frame 41 to 52 ms. Scroll to frame 41 ms.
- **Throughput.** The server coalesces: `seq 1 300000` took 0.4 s, 21 frames, 8.8 kB. A stalled reader
  caught up in 0.4 s with no full frame needed.
- **Resize.** The controller's size becomes the PTY size, and it stays after the controller leaves.
  Observers never resize the pane and keep their own canvas. With a herdr TUI client attached, a
  controller still wins (the TUI's own window resize did not take the pane back), and the TUI reclaims
  the pane once the controller goes. Each pane in a split takes its controller's size independently.
- **Scrollback is on the server.** `terminal.scroll` moves the server's viewport and frames show the
  result, using cursor addressing only, so the local terminal should accumulate no scrollback of its
  own. Position comes from `scroll` in `pane.get` or `pane.scroll_changed`, not from local state. Any
  input snaps to the bottom (`scroll_reset` in `src/server/pane_input.rs`, and observed). With the
  application's mouse mode on, a wheel `terminal.scroll` with `column` and `row` reaches it as SGR
  (`ESC[<64;3;3M` for column 2, row 2). In `less` it scrolled the file. `lines` above 65535 fails to
  parse and does nothing. Text above the viewport comes from `pane.read` with `source` `recent`.
- **Paste.** A `terminal.input` whose whole payload is one `ESC[200~...ESC[201~` is mode-aware on the
  server: brackets are stripped if the application has `?2004` off and kept if on, on both 0.9.0 and
  0.9.3. Anything after the closing bracket in the same message (even `\r`) disables this and sends raw
  bytes. Do not use libghostty's own paste, which sends unbracketed text with `\n` turned to `\r`
  because it never sees `?2004`.
- **Takeover.** A second controller without `--takeover` gets `terminal.closed` and exit 0. With it, the
  first gets `terminal.closed` and its later input goes nowhere.
- **`terminal.closed` reasons on 0.9.0.** Exit status is 0 in every case, so the reason is all there is:

  | Case | `reason` |
  | --- | --- |
  | `terminal.release` | `detached` |
  | Server stop | `server is shutting down` |
  | Lost to another controller | `terminal attach taken over` |
  | Terminal already controlled | `terminal attach failed: terminal <id> already has an attached client; retry with --takeover` |
  | Bad target | `terminal session control failed: terminal target <t> not found` |
  | Pane closed | `terminal attach ended: terminal <id> not found` |
  | Shell exited | `terminal <id> exited` |

- **Process lifetime.** Control exits at once when its channel closes, because stdin hits EOF. **Observe
  does not read stdin, so on an idle pane it outlives its channel until the next output (SIGPIPE),
  holding an sshd session slot the whole time.** Ten stale observers exhausted `MaxSessions` in the spike.
- **Network loss.** After a TCP drop, sshd keeps the old controller attached until its own keepalive gives
  up (`ClientAliveInterval 120`, `CountMax 3` on `lyn`, so up to 6 minutes). Re-attaching without
  `--takeover` fails during that time.
- **sshd limit.** Exec channels count against `MaxSessions` per SSH connection (`lyn` has the default, 10):
  with nine live controls, the next channel failed with `channel open: -21`, probably because a helper exec
  that had just finished still held a slot. OpenSSH applies the limit to shell, login and subsystem
  sessions, so streamlocal should be exempt. A streamlocal channel did open right after a refusal, but an
  exec opened moments later too, so that is not a clean proof. libssh2 reports the same -21 for a refused session and for a missing socket.

### Other

- Exec on SSH is not a login shell, so `herdr` may not be on `PATH`. Probe common locations such as
  `~/.local/bin`, or use a login shell once, and cache the path per host. `--session` must come before
  the subcommand.
- A running agent can be slow to draw: `cursor-agent` took 40 s or more on `lyn`, on a plain SSH PTY as
  well as under herdr, and handled queued keys only then. Do not treat a silent pane as dead.

Reference clones (read-only):
`/private/tmp/claude-501/-Users-lyn-Code-nyaterminal/0eecd512-cc22-4808-801e-47e757329ae7/scratchpad/research/`
contains `herdr`, `herdr-gpui`, `herdr-core`, `herdr-app`, `herdrm`.

**License rule:** `herdrm` is PolyForm Noncommercial. Use it only as a reference for UI and behavior.
Never copy its code, scripts or binaries. `herdr` and `herdr-gpui` are Apache-2.0.

## Decisions from phase M0

**RPC goes over `direct-streamlocal`.** It works on every tested server, costs no remote process, and
does not count against `MaxSessions`. The bridge is missing from 0.9.0, needs a process per request, and
is no faster (0.9.3 over loopback: streamlocal p50 105 ms, bridge p50 117 ms, both 100/100, both with
the same 100 ms server poll). If a server refuses the channel (`AllowStreamLocalForwarding no`, not
tested) and `remote-api-bridge --check` succeeds, fall back to the bridge. Otherwise the machine goes to
`attention`.

**Terminals go over `terminal session control`.** Frame boundaries, `seq`, `full`, sizes, closed reasons,
explicit resize and scroll, and no PTY. `herdr terminal attach` on a PTY channel was compared: same
latency, same re-rendered frames, but an unframed stream that opens by setting alternate screen, mouse
and paste modes, and takes a `terminal_id`. Its one advantage is mode-aware click mouse on 0.9.0, where
it filters SGR mouse by the application's mode. Control lacks click mouse only on servers without
`terminal.mouse`; wheel and paste work there. Accept that gap and do not fall back.

**Do not use `observe` in the product.** Stale processes hold session slots. Use `pane.read` for previews.

**Consequences for the design:**

- `SSHHostLink` owns a small pool of SSH connections per machine, not one. Each connection keeps its
  single owner executor. Budget session-type channels per connection, conservatively below the default
  of 10, and count exec and SFTP. RPC and events stay on the first connection.
- A control stream is open only for panes on screen and shortly after, see the M3 decisions. It turned out to belong in `FeatureTerminal`, not `MachineRuntime`,
  since on screen is a view's business and the runtime must not know of views.
- Own reconnects always pass `--takeover`, since the stale controller is usually this client. On
  `terminal attach taken over`, do **not** retry automatically, or two devices will fight. Show the pane
  as controlled elsewhere and let the user take it back.
- `TerminalStream` hands paste to the server as one bracketed `terminal.input`, and handles mouse and
  wheel itself rather than through libghostty's mode-driven reporting.
- Scrollback UI (scrollbar, position, copy above the viewport) is driven from `pane.scroll_changed` and
  `pane.read`, not libghostty's scrollback.
- OSC 52 clipboard and BEL never reach the client. Do not plan features on them.
- `HerdrClient` keeps one pane-scoped subscription for agent status and replaces it when panes change.
- Connection setup runs one exec to read `$HOME` and locate `herdr`.
- `SSHKit` sets its host key preference explicitly (`ssh-ed25519` first). By default libssh2 negotiated
  ECDSA on a server that also offers Ed25519, and the stored fingerprint depends on that choice.
- `Vault` validates keys and passphrases itself before use. libssh2 returns the same -16 ("Unsupported
  private key file format") for a wrong passphrase and for a malformed key.

## Decisions from phase M1a

### libssh2 engine rules

Read from the 1.11.1 source and confirmed by tests. Each rule exists because the obvious code hangs,
grows memory or corrupts a stream. `Sources/SSHKit/Engine` follows them.

- **libssh2 never sees a partial send.** With a packet half sent, every other sender gets EAGAIN until
  its owner repeats the call. While a rekey is pending, `_libssh2_transport_send` goes into the key
  exchange first, whose own send then waits for that same half-sent packet, which is a deadlock. A test
  with `RekeyLimit 1M` hit this. So a `LIBSSH2_CALLBACK_SEND` callback takes whole packets into an
  engine-owned `OutboundBuffer`, which the pump flushes without blocking. Senders are paced by its size.
- **Flow control comes from the window.** libssh2 subtracts from a channel's window when bytes are
  consumed by a read, and grows it only inside a read, so a channel's queued bytes never exceed its window
  plus one read. A stream whose buffer is full is simply not read.
- **A zero-byte `libssh2_channel_read_ex` runs the transport** and consumes nothing. When all streams are
  paused it keeps window updates, replies and a peer's disconnect moving.
- **Reading one channel can queue packets for another**, and the socket then has nothing left to wake
  `poll`. The receive callback counts bytes, and if any arrived during a pump, another pump follows.
- **With no channel open, no public call reads the socket.** Inbound bytes on an idle connection start a
  probe (below). Without it, `poll` would spin on a readable socket, or a server's own keepalive would go
  unanswered.
- **Session-level state allows one operation at a time.** Channel opens and auth share state in the
  session, and SFTP calls in the SFTP session, so each has a FIFO `OpQueue`. Channel pumps are per channel
  and interleave freely, round robin, with a limit per pass.
- **A started operation cannot be abandoned.** Cancellation and timeouts answer the caller at once, and the
  engine steps the operation to its end and disposes of a late result. A channel write that libssh2 has
  built a packet for must be repeated with the same bytes, or the next call sends the wrong ones.
- **`libssh2_channel_close` waits for the peer's close, and free cannot skip it**, except after the socket
  is gone. So teardown shuts the socket down first, which makes every later call fail fast instead of block.
- **Never resume a continuation while holding a lock that a cancellation handler takes.** A cancelling task
  runs its handler with the task's status record locked, and `resume` takes that same lock, so the two
  deadlock in opposite order. Stress testing hit this. `ChannelCore`, `Completion` and the pool resume after
  unlocking.
- **Nothing may read the socket or open a channel between handshake and authentication**, while the host key
  verifier runs. A connection looks idle then, and a probe would be sent before authenticating. With a packet still waiting to go
  out, the socket becoming writable then only means flushing (`SocketWake`): it was taken for inbound bytes on an idle connection,
  which starts a probe.
- **macOS has no `MSG_NOSIGNAL`**, so sockets set `SO_NOSIGPIPE`. `libssh2_init` runs once from a `static let`.

**Keepalive is a probe channel, not `libssh2_keepalive_send`.** A probe opens a session channel and closes
it. Any answer, even a refusal, proves the peer is alive, and no process starts. `libssh2_keepalive_send`
would need replies, and libssh2 keeps each reply in the session's packet list until the session ends. The
probe also covers the idle case above, so there is one mechanism. Silence is measured from the last byte
received, on uptime so that a Mac waking from sleep gives the peer a full bound. The peer is declared dead
after `interval * (maxMissed + 1)`. The interval is at least 2 seconds, `maxMissed` at least 1.

**Closing an exec channel sends SIGTERM.** sshd holds a session and its `MaxSessions` slot until the
process exits, and a process that does not read stdin never learns the channel closed, as with `observe`
above. So `close` sends EOF, `TERM` and then the channel close. A signal sent right after exec can be lost
(about 1 close in 150 in testing), so `TERM` repeats every second, 5 times at most, while the close is
pending. `close` waits for the server for at most 5 seconds. A process that ignores the signal stays counted against the budget, because the slot is really
taken.

**Standard error is a bounded tail**, 64 KiB, always consumed, so ignoring it can never stall standard output.

**Memory bound per stream:** `inboundBufferLimit` (256 KiB) plus the channel window (1 MiB for exec, libssh2's
2 MiB for sockets and SFTP), plus one read. Outbound is paced at 256 KiB per connection.

### `SSHHostLink` pool

- The first connection carries all sockets, since they do not count against `MaxSessions` and must not
  queue behind anything, and exec channels up to its budget (8). More connections are dialed on demand, one
  at a time so a burst stays below `MaxStartups`, up to 8. Beyond that, `exec` fails with `.channelRefused`.
- sshd reports a full session limit as "connect failed", the same as a missing socket. A refused exec
  lowers that connection's budget to what it holds now, for a while, and tries elsewhere, at most 4 attempts. A refused
  socket is reported at once: it is about that path.
- **SFTP has a dedicated connection**, not only a dedicated channel, so bulk transfers do not sit in the
  same TCP stream as terminals. This goes beyond the M0 note about counting SFTP in the budget. It closes
  when idle with no file open, and the next call reconnects.
- **The SFTP subsystem can end while SSH stays up**: sshd keeps the connection when `sftp-server` exits. libssh2 then answers
  EAGAIN for ever, as nothing more arrives on that channel, so an SFTP call that would block checks the channel's end
  (`libssh2_channel_eof`), and fails with `.disconnected` once it is there. The client is then dead (`SFTPClient.isAlive`), and the pool
  closes its connection and dials a new one for the next call. Each call but those moving file data has a deadline
  (`sftpCallTimeout`, 60 s, which `Transfers` does not need as it watches progress instead), and a call past it gives up the connection it
  was on (`abandonSFTP(client)`): an `sftp-server` that stopped holds everything queued behind it. Giving up closes **that client's**
  connection, not whichever is current by then, which another part of the app may be using.
- Each SFTP connection has its own usage count, so a lease left on an old one cannot keep a new one from closing when idle. The pool
  hands out the client with a lease already taken, inside the actor, so the reaper cannot close a connection between the pool handing
  it out and the caller starting to use it.
- A refused channel lowers that connection's budget for `refusalMemory` (30 s), not for good: the slot that was missing may have been a
  closing channel's.
- `close` cancels a dial in flight and waits for it, so that nothing it brings back outlives the link.
- Extra connections close after 30 idle seconds. The first stays.
- `$HOME` is read once by exec, and again after all connections were lost.
- A dial shared by several waiters survives one waiter's cancellation.

### Algorithms

`SSHAlgorithms.modern` is set explicitly on every session. Key exchange: curve25519, then NIST ECDH, then
DH group 14/16/18 and group exchange, all SHA-2. Host keys: Ed25519, ECDSA, `rsa-sha2-*`. Ciphers:
chacha20-poly1305, AES-GCM, AES-CTR. MACs: SHA-2 only. No SHA-1, CBC, DSA, or `ssh-rsa` signatures, so
servers that only speak those fail with a typed error. libssh2 adds `kex-strict-c-v00@openssh.com` whatever
the list says, which closes Terrapin (CVE-2023-48795). A test checks that against sshd's log.

### Keys and host keys

- `Vault` parses OpenSSH keys itself: ed25519, ecdsa, rsa, with bcrypt_pbkdf and every cipher OpenSSH
  encrypts keys with. A wrong passphrase, a missing passphrase and a bad key are separate errors. Imported
  keys are stored decrypted, under the Keychain's protection, so the passphrase is needed once.
- The Blowfish key schedule is implemented in `Vault`, since OpenSSL does not expose it. bcrypt rounds are
  capped at 4096 so a hostile file cannot stall the app.
- One known-host record per host and port. A different algorithm counts as a changed key, which also stops
  a downgrade. `SSHHostLinkOptions.hostKeyPolicy` defaults to `.requireKnown`, so forgetting to set it can never trust silently.
  `SSHHostLink`'s own tests opt in to `.trustOnFirstUse` (`SSHHostLinkOptions.trustingFirstUse`), and nothing in the product uses it,
  see M1b and M2.
- `KeychainSecretStore` uses the data protection keychain, this-device-only. **On macOS that needs a signed
  app with a keychain access group**, and without one it throws `.missingEntitlement`. The apps are signed with
  the owner's team and carry one (`project.yml`); the check scripts build unsigned, and Debug builds use the development
  store anyway. `.fileBased` remains for an unsigned Mac build, which `AppComposition` has to choose explicitly.
- `installPublicKey` passes the key on stdin to a fixed `sh -c` script, so no key content reaches a shell.
  It refuses lines with options or control characters, and treats the same key under another comment as present. Present means
  an active line whose first two fields are the key's type and blob, compared as fields by `awk`, not text anywhere in a line: a
  commented-out key is not there, so it is added, and a line with options before the key (`restrict`, `command=`) is reported as
  `presentWithOptions` and left alone, since sshd uses the first line that matches and another after it would change nothing.

## Decisions from phase M1b

**Secrets backend is chosen at compile time.** Debug: `DevelopmentFileSecretStore`, an unencrypted 0600 file, labelled
in the UI, in its own data directory. Release: `KeychainSecretStore(.dataProtection)`, with no fallback. This deviates
from "never written to disk" for Debug builds only. The owner decided that system prompts must not block development.
The Keychain path in the app is unverified, see `docs/DEFERRED.md`. This replaces the M1a note that an unsigned Mac build
uses `.fileBased`: no build selects it now, and rebuilding would prompt each time, as measured there.

**The product never trusts on first use silently.** Connection tests and key installation use `.requireKnown`, and the
user decides. `MachineRuntime` must also build its links with `.requireKnown`, not the `SSHHostLinkOptions` default,
and go to `attention` on an unknown or changed key.

**Host catalog files.** `hosts.json` with `schemaVersion`, replaced by flush and rename, 0600. `hosts.backup.json` is the
previous good copy. A file that cannot be read is copied to `hosts.corrupt-<date>.json` and never deleted by the
app. Then the backup is restored, or good entries are kept, and the UI says so and names the copy. A file from a newer
schema is left alone, and saving is refused. Steps in `CatalogSchema` migrate old files one version at a time. **Nothing is saved
before the file was read**: a change waits for the first read, and starts it if nothing has, and the storage refuses a save before a
read. The Mac's Settings window could be shown before the main window started the app, and a change saved there wrote what was in
memory, nothing, plus the change, over every host. Settings also starts the app itself now (`AppGraph.start` runs once).

**Secret accounts.** `host.<uuid>.password`, `host.<uuid>.socks5`, next to `key.*` and `knownhost.*`. Save writes secrets
before the host and undoes them if the host cannot be saved. Delete removes the host first, then its secrets and known
host, unless another host has the same address and port. A launch sweep removes orphans, but never while a damaged
catalog copy exists, because those secrets may belong to hosts the user can still restore.

**Features reach SSH through ports they own.** `HostConnectionTesting` in `FeatureHosts` and `PublicKeyInstalling` in
`FeatureKeys`, implemented in `AppComposition` over `ConnectionProbe` and `KeyInstaller` in `SSHHostLink`. `ConnectionStage`
is in `HostLink`. A feature does not import `SSHHostLink`.

**Connection test stages** come from wrapping the dialer and host key verifier, so `SSHKit` did not change. Finding herdr
is a warning only: a host without it is reachable. It runs `herdr --version`, which touches no session.

**One sidebar.** Superseded by the UI restructure: hosts and keys are in Settings, see "UI structure". `AppRoute` still parses
`nyaterminal://host/<uuid>` and `nyaterminal://key/<uuid>`, which now open Settings there.

**SwiftUI traps found by running it:**

- A `.sheet` on a `Section` inside a `Form` may never appear on iOS. Attach it to the `Form`.
- Dismissing a `confirmationDialog` clears its binding before the button's task runs, so a task that reads the binding sees
  nothing. Use `presenting:` and pass the value.
- `Commands` do not follow `@Observable`. `MenuState` is an `ObservableObject` bridge, kept in step by a view.
- `Bundle.module` lookups follow the language of the main bundle, so an app with no `zh-Hans` of its own shows English.
  `InfoPlist.xcstrings` in each app gives it one.

## Decisions from phase M2

Behavior below was run against herdr 0.9.0 on `lyn` and 0.9.3 locally, unless it says otherwise.

### More herdr facts

- **`remote-api-bridge` first appears in 0.9.1, `terminal.mouse` in 0.9.2**, by the tags in the herdr source. The earlier
  note that their first versions were unverified is settled for the source. 0.9.1 and 0.9.2 were still not run as remote
  servers.
- **`herdr server live-handoff [--import-exe PATH]` hands a running server's panes to a new server started from that binary, and the
  programs in them keep running.** Observed in an isolated `nyatest`: 0.9.1 to 0.9.3, the server answered 0.9.3 afterwards, the pane kept
  `w1:p1`, and the `sleep` in it kept its pid. A `server stop` and start restored `w1:p1` with a new shell and ended the program. The command
  exists from 0.9.0 (`lyn`) on, and reports "live handoff complete" on standard error.
- **A running server's version is not its binary's.** Replacing the binary leaves a running server as it was until it restarts.
  On the owner's Mac `herdr --version` said 0.9.3 and the default session's `ping` said 0.9.1. Everything gated on a version reads
  `ping`, which is right, and the UI says which version it found (UI restructure).
- **`--session` beats `HERDR_SOCKET_PATH`.** Without `--session`, a `herdr` command inside a herdr pane talks to *that*
  pane's server, whatever `$HOME` says. Scripts and tests started from a pane inherit this, so everything that runs herdr
  for a fixture does so with `env -i`.
- **`insert_index` counts positions before the item is taken out**, like SwiftUI's `onMove`, and may equal the count.
  Moving down one is `index + 2`. `move_workspace` returns false for a no-op.
- **A pane-scoped status subscription does not end when its pane closes.** It keeps polling and says nothing, and its
  probe at subscribe time rejects the whole request if a pane is already gone (`pane_not_found`).
- **The event hub keeps the last 512 events and has no sequence on the wire.** A reader that falls behind loses events
  and cannot tell. So events cannot prove there is no gap, see below.
- **A `pane report-agent` does not stand on a pane sitting at a shell prompt.** It is dropped within seconds, and the pane
  goes back to `unknown`. With any other process in the foreground (`pane run ID 'sleep 600'` was enough) it stays. Tests that
  fake an agent do this.
- **`nohup` fails on macOS in some sessions**, exiting with "can't detach from console", which an sshd session can be.
  Nothing here uses it. Start Server runs the server in a session of its own, see "Remote commands" below.

### Protocol

**Every field name is in `HerdrRequest.swift`, and each request is tested against the schema of a real 0.9.0.**
`Tests/Fixtures/herdr/api-schema-0.9.0.request.json` is `schemas.request` of `herdr api schema --json` from `lyn`. The test
fails on a field the schema lacks and a required one that is missing, and a second test proves it catches the `pane_id`
bug. E2E then checks by effect: a split of a named, unfocused pane grows that pane's tab and no other.

**Decoding is tolerant by construction.** Unknown fields are ignored, only ids are required, and an array element that
cannot be read is dropped alone. An unknown status is `unknown`. An unknown event is `.unknown` and does nothing. A known
event that cannot be read, or a line that is not JSON, is `.undecodable` and counts as a gap. Only a line past its bound
throws: 16 MiB for a reply, 2 MiB for an event. Requests time out after 15 seconds and subscribe acks after 30, because
herdr's pane-scoped ack probes each pane.

**Discovery is one exec, `HerdrLocation`**: `sh -c` with the session as an argument, reporting `$HOME`, the config directory
(`XDG_CONFIG_HOME` is what herdr reads), the absolute socket path, whether the socket exists, and the binary. A login
shell is only tried last, since it may print anything. The client refuses a relative socket path before opening anything.

**Remote commands.** sshd runs an exec's command line with the account's login shell, which may be `sh`, `bash`, `zsh`, `fish`,
`csh` or `tcsh`, and they disagree: csh refuses a line break inside quotes and `2>&1`, expands `!` even inside single quotes and with
`-c`, and fish reads `\\` and `\'` as escapes inside single quotes. So a product command line is only ever words, and anything with
logic is a one-line `sh -c` script with its values as separate words (`RemoteCommand.script`), which leaves the login shell nothing to
parse but quoted words:

- `RemoteCommand.quoted` puts everything but `'` and `\` in single quotes, and those two outside as `\'` and `\\`, which all six read
  alike. Inside single quotes `fish` has only those two escapes, and they never occur there.
- A word with `!` or a line break, which no quoting reads alike in csh, sends the whole vector through a fixed `sh -c` decoder as
  octal digits (`RemoteCommand.decoder`, `printf` with `\ooo` escapes, every byte one). The product's own scripts avoid both, so
  their command lines stay readable.
- `RemoteCommand(loginShellLine:)` takes a raw line, for tests and fixtures. `scripts/check-boundaries.pl` refuses it in the product.
- `LoginShellTests` runs every command line the product makes, exactly as sent, through `/bin/sh`, bash, zsh, csh and tcsh, with
  hostile words (`'`, `\`, `!`, `$`, a line break, a trailing line break, `%`): each arrives as it was, and locating herdr, starting a
  server, a handoff and installing a key do the same in all five. The previous lines failed in csh and tcsh ("Unmatched '", "Ambiguous
  output redirect"). fish is not installed here; by its documented quoting the same words read the same.
- Start Server runs `setsid` where there is one (Linux), else perl's `POSIX::setsid` (a Mac), else the old `trap "" HUP`, with the
  server's standard streams on `/dev/null`. In a session and process group of its own the server cannot be reached by a signal to the
  exec's group: closing the exec channel sends TERM to it through sshd (`killpg`), the same race fixed for Local in M5. A background job
  of a shell without job control is not a group leader, so `setsid` makes the new session without forking. On `lyn` (bash, dash as
  `sh`) the server started this way had its own session and group (`pid = pgid = sid`), outlived the exec, and stopped cleanly.
- Start Server, Restart's `live-handoff` and asking the binary its version have deadlines (`RuntimeConfiguration.serverStartTimeout`
  30 s, `handoffTimeout` 120 s, `versionTimeout` 15 s), past which the stream is closed and `HerdrError.timedOut` reported, and the
  runtime runs one server command at a time: a second press while one runs is `notApplicable`, which the UI takes as a second press.

**Transport.** Streamlocal first. On `channelRefused`: no socket file means `serverNotRunning`, or `herdrMissing` if no binary
either. A socket file with a refusal means trying `remote-api-bridge --check`, then the bridge. Failing that,
`socketUnavailable`. Tested on real herdr by an sshd with `AllowStreamLocalForwarding no`.

### `MachineRuntime`

**States** are those of "Connection" below, with the reason attached: `backoff(BackoffInfo)` and `attention(MachineFailure)`.
`needsPerson` decides between them: host key, login, settings, `herdrMissing`, `herdrTooOld`, `incompatible`. These do not
retry by themselves, not even on network recovery, since it could not help and repeated failed logins can get a client
banned. A person's `retry` answers them, and so does a passed connection test, through `HostsModel.onConnectionTestPassed`.
`serverNotRunning` is a `backoff` with a floor of 10 seconds, since each attempt costs an exec.

**The link stays across reconnects.** A runtime has one `SSHHostLink` for its whole life, whose pool redials on demand, so a
failed RPC does not end terminals on the same link. A host's connection settings changing makes a new runtime. A new name
does not.

**`.requireKnown` is enforced three ways.** `SSHHostLink.forMachineRuntime` hard-codes it. `scripts/check-boundaries.pl` refuses
`SSHHostLink(` and `trustOnFirstUse` outside that target, and `scripts/test-boundaries.sh` plants both. A test against a real
sshd sees `.hostKeyUnknown` and an empty known-hosts store. Other uses of the `SSHHostLinkOptions` default remain only inside
`SSHHostLink`, for its tests.

**The backend does the rest** (2026-11-06, phase 1 of docs/BACKENDS.md). The runtime is given a `TerminalBackend` and asks it for
one `BackendMachine`, which lives as long as the runtime and outlives each connection, so what it keeps (herdr's raw session,
`UnseenFinishes`) survives a reconnect as it did. Each attempt is `connect`, then `start` (the first session) and `follow`; the runtime
only moves the state, publishes what the backend hands it through `BackendSink`, and gates `perform` on being online. The backend
works on several tasks at once, so every session it hands over carries a `generation`, and the runtime keeps the newest: an older one
that arrives late cannot replace it. What follows, to the end of "Agent status", is herdr's, in `HerdrMachine` and its `EventPump`.

**Reconciling.** The order on connect is locate, ping, version gate, subscribe, snapshot. Events apply at once, so the UI
follows, and nearly all of them also ask for a re-read, because the snapshot is the truth (`SessionReconciler`). The
exception is `pane.updated` with no status change, which is chatty and complete. A snapshot can be older than an update
that came while it travelled, so a pane with a higher `revision` keeps its newer self.

**Gaps.** Since events have no sequence, a gap cannot be seen directly. These all trigger a re-read: a reconnect, an event
about something unknown, an unreadable event, each replacement of the pane subscription, and a timer every 30 seconds. On a
38 ms link that costs one 180 ms request per machine per 30 seconds. Bursts coalesce through a latch and a 200 ms debounce.

**Agent status** comes from one subscription over all panes, replaced when the set changes. The new one opens before the old
one closes, and the re-read after it covers the swap. `pane_not_found` means a pane closed in between, and it retries up to
5 times. Any other failure, such as an ack that never comes, does not end the connection: statuses still come with every re-read,
and ending it only subscribed again and waited again. It tries again after `periodicResync`.

**Stale is a property of the data:** `isStale` is a session that exists while the machine is not online, or while refreshes
fail. It stays visible, dimmed and inert, and `perform` refuses with `.notConnected`. Three failed refreshes in a row count as
a lost connection.

**Cancellation.** Everything hangs off one supervising task and one task group, and `stop` awaits them and closes the link.
The one unstructured task, the reader of the current pane subscription, is awaited by `PaneSubscriptionHolder`. Tests stop the
runtime in each stage, including hung ones, and check that no stream stays open and the link closed once.

**Starting a server is only at a person's request**, from `serverNotRunning`. It is not an install, and nothing does it
automatically: a machine may have reasons for it to be down.

### `Fleet`

An actor that takes the host list as an `AsyncStream`, so it needs no `HostCatalog` edge, and `AppComposition` passes
`catalog.updates()`. Retiring a runtime happens in the background, so one slow machine holds nothing up, and `stop` waits for
all of it. `FeatureWorkspace` sees it through `FleetControlling`.

**Snapshots are versioned.** Machine snapshots carry a `revision`, fleet snapshots a `generation`. After an operation the caller
fetches the current snapshot, which is ahead of the stream, and a late older one is ignored. Without this, a route to what was
just created looked like a route to something gone, and fell back.

### `FeatureWorkspace`

**Selecting is local, but for tabs.** Workspaces and panes chosen here are not sent to the server, and creates pass `focus: false`,
so `workspace.focus` and `pane.focus` are not used. A tab chosen here is: `WorkspaceModel.show(tab:in:on:)` sends `tab.focus`
(`WorkspaceOperation.focusTab`) when the shown tab changes, so that every device opens a workspace on the same tab. herdr's
`tab.focus` makes the tab's workspace its active one too, so a TUI on that server follows to both: the owner's choice on 2026-11-05,
after a workspace never opened here, or one whose shown tab was closed, kept opening on herdr's active tab, usually the last made.
The choice is kept here (`selectedTabs`) until a snapshot has it as the workspace's `active_tab_id`, then herdr's is followed, so
a switch on another device or in a TUI shows here. The sends go one after another (`tabFocus`), and a failure shows nothing. A
shown tab that goes gives way to its neighbour, the one after it, else the one before, and that is sent too
(`keepNeighbourTabs`).

**Except what was seen.** herdr shows an agent that finished in a tab no TUI had active as `done` until a TUI goes to that tab
(`switch_tab` sets `seen` on each of its panes), and a workspace with one is `done` too. Nothing here could clear it: the owner's
infra-maintain stayed `done` however long it was looked at. So a tab with a `done` pane, shown while some window is in front with no
sheet over its detail (`SceneActivity.anyDetailInFront`, and no name entry or switcher), is sent `tab.focus`
(`WorkspaceOperation.markTabSeen`) once for each finish: each pane is remembered until it is not `done`, so a second pane that
finishes before the first one's answer is told too. A TUI on that server follows to the tab: the price, chosen by the owner on
2026-11-05. herdr has no call that marks seen without moving, and no way to ask whether a TUI is attached. A failure shows nothing,
as the person did nothing, and is tried on a change after `seenRetryDelay`, 10 seconds, not on every snapshot.
`agentReportsArriveByEvent` checks `done` and its clearing on a real server.

**Finishes in herdr's active tab.** herdr takes a finish in its active tab (the active workspace's active tab) as seen unless a TUI
says its terminal is unfocused (`active_tab_suppresses_notifications`), and this client is not a TUI. With none attached that tab's
finishes went straight to `idle`, and as choosing a workspace here does not move herdr's active tab, the tab last chosen or marked
seen showed no finish at all: reported by the owner on 2026-11-06. herdr cannot be asked to stop, so `HerdrMachine` keeps herdr's
session as it says it and shows `UnseenFinishes` over it: a pane that went from working or blocked to idle in herdr's active tab is
`done`, with its tab and workspace unless they are blocked, until it is anything but idle or `markTabSeen` reaches its tab. That
mark is then kept here: herdr is sent `tab.focus` only if it has a `done` of its own in the tab, so a TUI is not moved for nothing.
It is this device's alone: another one, or a TUI that did see it, is not told.

**The route alone picks the detail.** `AppRoute` gained `.machine`, `.workspace` and `.pane`, with links. An earlier version used
`NavigationStack(path:)`, whose binding wrote an empty path back during a sheet's dismissal, and dropped the selection. On a phone
a workspace opens at its pane, and the system's back button goes to the list; there is no up button (see "The phone" below).

**The pane seam.** `PaneSurfaceBuilder` is the only way a pane's content appears. `AppRootView.paneSurface` chooses it, and M3
changes that one line. A pane keeps its identity while the layout moves, so a stream held by the view survives a split next to it.

**Keys.** `WorkspaceMenus` is shared by the Mac and an iPad with a keyboard. To make room, Generate Key moved from ⌘⇧N to ⌥⌘N and
Test Connection from ⌘T to ⌥⌘T.

| Keys | Action |
| --- | --- |
| ⌘⇧N, ⌘T | New workspace, new tab |
| ⌘R, ⌘⇧R | Rename tab, rename workspace |
| ⌘D, ⌘⇧D, ⌘⇧W | Split right, split down, close pane |
| ⌥⌘W (a Mac: ⌘W, in the File menu) | Close tab |
| ⌃⇧→, ⌃⇧← | Next, previous pane |
| ⌘⇧], ⌘⇧[ | Next, previous tab |
| ⌥⌘↓, ⌥⌘↑, ⌘1 to ⌘9 | Next, previous, nth workspace |
| ⌘K | Go to anything |
| ⌥⌘F | Show or hide the Files panel (UI restructure) |
| ⌥⌘R | Reload the machine (was Retry, which it covers; UI restructure) |

**SwiftUI traps found by running it:**

- An identifier on a container replaces the identifiers of the controls inside it, unless it also has
  `.accessibilityElement(children: .contain)`. `workspace.detail` took the name of the new tab button.
- A `ScrollView` in an `HStack` takes all the height it is offered, so the tab strip has `.fixedSize(vertical)`.

### The seam M3 used

`fleet.terminalAccess(for:)` gives the link, the `herdr --session NAME` command line, the server's version and now its
`HerdrClient`. The link belongs to the runtime: never close it, only your streams.

## Decisions from phase M3

Behavior below was run against herdr 0.9.0 on `lyn` and 0.9.3 locally, with real SSH and real surfaces, unless it says otherwise.

### More herdr facts

- **`terminal.mouse` is filtered by the server.** A press in a pane whose application has no mouse mode prints nothing, so the
  client can send clicks without knowing the modes, which it never sees. In `cat -v` after `?1000h ?1006h` a click arrives as
  `^[[<0;...`. On 0.9.0 nothing is sent at all.
- **`pane.rename` and `pane.swap` work on both 0.9.0 and 0.9.3**, so neither needs a version gate. `pane.rename` takes `pane_id`
  and `label`, and no `label` clears it. `pane.swap` takes `source_pane_id` and `target_pane_id`. Each pane keeps its terminal and
  the two exchange layout rects. It answers `changed: false` with a reason rather than an error for panes it cannot swap.
- **A server restart restores panes** with the same ids. A pane that lost its server therefore attaches again when the machine
  comes back, rather than turning out closed. This was observed on 0.9.3 and on `lyn`, in a session with plain shells.
- **Scroll events are per pane, and need `pane_id`.** They arrive as `pane.scroll_changed` with `scroll`, on a subscription that has
  to be opened for each pane. The position in `session.snapshot` is the same shape.
- **A shell throws away what was typed ahead when an interrupt arrives.** Tests that send `^C` and go on typing lose the text.

### `TerminalStream` (`HerdrClient`)

`FeatureTerminal` sees it as a `PaneTerminalStream` from `TerminalAccess.openTerminal`, through `HerdrPaneTerminal`, which says its
failures as `TerminalStreamFailure` (2026-11-06). Frames, records and commands are `TerminalBackend`'s types; their JSON is here.

**Reading is pull based.** `next()` reads only when asked, so a consumer that stops asking stops the channel's window, then sshd,
then herdr, which coalesces. Nothing buffers more than one line, bounded at 16 MiB.

**Malformed input.** An unknown record type is skipped, since a newer server may add one and no frame was lost. A line that is not
JSON, a frame with bad fields, an unknown `encoding` or a jump in `seq` is `.gap`: part of the picture may be gone, and frames are
incremental. A line past its bound throws, since the rest of it would read as garbage. A gap reattaches for a full frame at most every
30 seconds; in between it is put up with, so that something printing garbage cannot make a reattach loop.

**Commands** are one type, `TerminalCommand`, with every field name in `TerminalWire.swift`. Names in Swift say what they mean (`.older`,
`.press`), and the raw values are the wire's (`up`, `down`). Input over 1 MiB is not sent, since the server would only reject it.

### `FeatureTerminal`

```
TerminalHub                 who exists, who is on screen, who gets a stream (AttachPlanner). One per app.
  TerminalPaneSession       one pane's state machine (ReattachPolicy decides, GridResizer debounces)
    AttachRunner            the current attach's task, and the two ways to end it
      TerminalAttachment    one attach, start to end: exec, reader, writer, scroll watcher
        TerminalOutbox      ordered, coalesced, bounded commands
        BackpressureGate    stops the reader while the parser is behind
    TerminalRendering       the surface. GhosttySurface.swift is the only libghostty file. Tests use a fake.
TerminalPaneView            SwiftUI: PlatformViewHost, status overlay, scroll indicator
```

**One injected `TerminalController`**, in `GhosttyRendererFactory`, made by `AppGraph`. The surface outlives its view: sessions are in the
hub, so that flipping between tabs keeps the screen and the stream. `PlatformViewHost` in `DesignSystem` shows a view someone else owns.

**`#if canImport` in `GhosttySurface.swift` and `TerminalTouch.swift`.** `#if os` stays banned outside `DesignSystem`, `Vault` and `Apps`. Two
subclasses of the two platform views are not shared code and cannot be, since one has `scrollWheel` and the other gesture recognizers.
They are at the bottom of the one file that may see libghostty, with everything they decide done by shared types (`ScrollAccumulator`,
`TerminalLinks`, `TerminalPaste`).
The same holds, for the same reason, for `TerminalDrop.swift` (UIKit's drop interaction and AppKit's dragging destination),
`KeyboardReturn.swift` (UIKit's key commands), `TerminalSurfaceResponder.swift` (the iOS surface as a UIKit responder: focus, key
commands, the system's paste and the keyboard's bar, in an extension so that `GhosttySurface.swift` stays within its length) and
`TerminalComposeBar.swift` (the input box, iOS only), in `FeatureFiles` for the Mac's file table (`FileTable*.swift`,
`FileDragPromise.swift`: AppKit's table, Quick Look's panel and file promises, which iOS has no form of), and in `AppComposition` for
`TransferBackgroundKeeper.swift` (UIKit's background task) and `LocalMachine.swift` (a target that exists only on macOS). Each guard is on
the framework it needs, never on the platform's name.

**On herdr's endpoint** (the default where `ping` advertises it, docs/BACKENDS.md), a pane's stream is a subscription to its tab's
viewer, one client connection per tab shown rather than one exec per pane, and nothing below the hub changes: the rules here hold
as they are, a slot is still a pane's. What the hub knows of where a pane is goes down as `TerminalCommand.presence`.

#### Attach policy

The numbers are in `TerminalLimits`. A stream is an exec channel, which counts against sshd's `MaxSessions` per SSH connection (default 10)
and is one process on the machine.

| Rule | Value | Why |
| --- | --- | --- |
| Streams per machine | 12 | The pool budgets 8 per connection, so at most two SSH connections for terminals. More panes than this on one screen are not readable anyway |
| Who gets one | Selected, then on screen, then just hidden, newest first | `AttachPlanner`, a pure function |
| Off screen | Keeps its stream for 20 s, then releases it (`parked`) | Flipping between tabs must not reattach |
| Over the limit on screen | `waitingForSlot`, with its last frame and an Attach Here button | The button makes it the newest claim, so the oldest one gives way. A slot freed by hiding or closing goes to whoever waits |
| Surfaces kept off screen | 24, across machines, oldest evicted | Memory and a Metal layer each. Showing one again attaches and gets a full frame |
| iOS background | All streams released at once, once **every** window is in the background (`SceneActivity`) | The system would cut them, and they hold slots. Foreground attaches what is on screen. One iPad window going to the background used to release the streams of another still on screen |
| A pane waiting for a person | Claims no slot | `takenOver`, `paneClosed`, `failed` must not keep one from a pane that could use it |

`.inactive` does nothing: a Mac window losing focus or a system sheet should not end a stream. The attach waits for the view's size to hold still,
so the pane does not start at a size nobody wants.

#### Reconnect policy

`ReattachPolicy.decide` holds all of it, in one table:

| How it ended | What happens | Status |
| --- | --- | --- |
| `terminal attach taken over`, `already has an attached client` (control streams only: a viewer is never taken over) | **Nothing, until a person presses Take Back.** Not on reconnect, foreground or server restart either | `takenOver` |
| Pane closed, bad target | Nothing. If the pane's `terminal_id` changes, attaches to the new one | `paneClosed` |
| Shell exited | Nothing | `processExited` |
| `server is shutting down` | Waits for `onlineEpoch` to change. No timer | `serverStopped` |
| Machine not online | Waits for it. The runtime already backs off, so this polls nothing | `offline` |
| Lost connection, end of stream, other reason | Backoff 1 to 30 s with jitter, 8 tries, then a button | `reconnecting`, then `failed` |
| Channel refused | The same backoff | `waitingForSlot` |
| `herdr` not found | Says so | `failed` |

`MachineSnapshot.onlineEpoch` grows each time a connection comes up. Snapshots coalesce, so a machine that went away and came back between two of
them would otherwise never be seen to have left, and a pane waiting for that would wait forever.

Own attaches always pass `--takeover`, including when coming back from `parked` or from the background. **A person on another device who took a
pane over while this one was parked loses it when this one looks at it again.** That follows from "own reconnects use `--takeover`" and cannot be told
apart from a stale controller of our own, which sshd keeps for up to 6 minutes. See the report for the alternative.

A full frame is prefixed with a clear inside the same synchronized update. Nothing says that a full frame erases what an older attach left in cells it does
not mention.

#### Resize

The view's grid, from libghostty, debounced 120 ms in `GridResizer`, sent only when different from what the server was last told and at least 2 by 1. Pixel-only
changes are suppressed. A drag of 20 sizes in 200 ms sent one `terminal.resize` on both servers. Nothing re-asserts a size: another client that changes it keeps it until
this view's own size changes.

#### Input

- **Keys** go from libghostty's encoder straight to the outbox, off the main actor where they can. `keybind = clear` removes libghostty's own bindings, or ⌘D, ⌘T and
  ⌘W would be asked before the app's menus (views get key equivalents first). `super+c` and `super+a` are put back.
- **Option as Meta:** left Option by default, so right Option still types `é`. A setting in the Mac's Settings window, kept in `terminal-preferences.json`.
- **Mouse:** sent where `supportsTerminalMouse`, at the same time as libghostty's local selection, since the client cannot know if the application wants it. Shift keeps a press
  local, as in any terminal, and Command is for links. Motion with no button is not sent. Where the server has no `terminal.mouse`, the first press of an attach says so in
  the pane, and the machine's page says so before, see the UI restructure. A right press is libghostty's only when it lands on the selection, for its Copy menu.
- **Selection over Claude Code on this Mac** (2026-11-05). Claude Code's fullscreen view selects text itself and copies it unwrapped, with `pbcopy` when it is not over SSH
  and OSC 52 always. A selection of the screen cannot be unwrapped: herdr's frames address every row with `ESC[r;1H`, so libghostty never learns a row was soft-wrapped, and
  Claude Code breaks and indents its own lines anyway. So a left press with no Shift or Command, in a pane whose `agent` is `claude` on the Local machine of a server with
  `terminal.mouse`, goes to the program alone and skips libghostty (`TerminalPaneSession.programTakesPlainDrags`), as Ghostty does over a program that tracks the mouse.
  libghostty has no action that clears a selection (`clear_selection` is not in it), so a selection left from before is cleared by giving libghostty that one press as a
  click. Shift-drag still selects on the surface; Option goes to the program, as in Ghostty, and Shift-Option still makes a block. The agent's name stands in for the mouse mode, which frames do not carry: Claude Code's classic view does not track the
  mouse, and there a plain drag selects nothing. Over SSH the drag stays the surface's too, since Claude Code then only has OSC 52, which herdr gives to its own TUI
  client alone (`ClipboardWrite` in `src/server/headless/notifications.rs` goes to the foreground client, never a `terminal session control` one). That, and keeping
  soft wraps in frames, need herdr. The `local` and `walkthrough` UI scenarios drag over `cat -v` started as `exec -a claude`.
  On herdr's endpoint (2026-11-06) this client is such a foreground client: OSC 52 arrives as `TerminalRecord.clipboard` and goes to the
  pasteboard, and the connection says so (`BackendInfo.deliversProgramCopies`), so over SSH a plain drag over Claude Code is the program's too.
- **Paste is `TerminalPaneSession.pasteText`.** One `terminal.input` holding one `ESC[200~...ESC[201~`, and line ends as `\r`. Over 1 MiB is refused rather than split. The text
  is `TerminalPaste.sanitized` first: every control character but tab, line feed and carriage return goes (C0, DEL, C1). Removing the brackets alone was not enough, as the pieces
  around a removed one could join into a new one (`x ESC[20 ESC[201~ 1~` read `x ESC[201~`); with no escape left nothing can end the paste, and nothing a line editor binds
  to a control key, such as `^O` running the line in bash and zsh, arrives as typed. A paste into a pane that is not live is refused and says so.
- **libghostty's own paste ends at the seam, whatever starts it** (`TerminalPasteFence`). Every byte a surface sends leaves through its session's one write callback, and the
  fence stands there. The surface is told that bracketed paste is on, after every chunk of output, since the server never passes `?2004` through and so nothing it sends can turn
  it off. So any paste inside libghostty, a drop, the text system's `insertText` outside a key press (Services, dictation), a third-party keyboard's text with line ends, or a path
  added in a later version, arrives framed as `ESC[200~ ... ESC[201~` (libghostty writes those as three writes, with the escapes in the text already spaces). The fence takes the
  frame out and hands the text to the app's paste, which sends it sanitized; a key press never encodes as `ESC[200~`, so keys pass untouched. On top of
  that, the known ways in are cut off where they start: `keybind = clear`, `paste(_:)` overridden on both platforms, the iOS edit menu's item replaced, the drag handlers
  overridden on a Mac (`draggingEntered`, `draggingUpdated`, `performDragOperation`), and libghostty's `UIDropInteraction` replaced on iOS (`TerminalDropTarget`). A drop is a
  paste: text through the same seam, files and images uploaded and their remote paths pasted, as a pasted file is. A file dropped on iOS is copied out of the drop
  into a `LocalStaging.drop` directory, which the upload removes when it is done. The accessory bar's own paste key is left out, since it cannot be redirected.
- **Touch:** libghostty's scroll recognizers are refused in `gestureRecognizerShouldBegin`, since they move a local scrollback that does not exist. A pan with a selection up stays theirs. Selecting
  a pane takes the keyboard only with a hardware keyboard attached: a software keyboard takes half the screen and pushes the pane up, so that waits for a person to ask, from the
  input box. A tap brings none, see "The input box (iOS)".

#### Scrollback

`scrollback-limit = 0`: there is none locally. The wheel and pans become `terminal.scroll`, with the cell under the pointer on a Mac so that an application with mouse mode gets it as a wheel. Position
comes from one `pane.scroll_changed` subscription per attach, which costs a socket and no session slot. Failing to subscribe costs the indicator, not the terminal.

#### Theme

**Dark text on a dark background, the note from M0.** Found from cursor-agent's real frames on `lyn`: its composer is drawn with `0;39;48;2;21;21;21`, the *default* foreground on a hard-coded `#151515`. It assumes the
terminal's foreground is light. `terminal session control` has no way to tell the server this client's colors (its handshake passes none), so the application cannot learn the theme, and with a light theme the default foreground is dark. The client cannot
change what the application sends, so the fix is on this side: `minimum-contrast = 3` in both palettes, which makes libghostty lighten or darken a cell's foreground when it is too close to that cell's background. `lyn-cursor-agent-composer-*.png`, from `scripts/ui-test-mac.sh --screenshots` into `docs/screenshots/` (not committed), show the real thing, in both. The same setting catches
any application with such an assumption, and apps that use ANSI white on a light theme.

The default palette's light side also had ANSI 7 and 15 equal to its background, so the palettes are this app's own (`TerminalPalette`). Light and dark follow the system through `TerminalController.setColorScheme`, which the views call themselves.

**`COLORFGBG` for a new pane** (2026-11-05). A program asks the background with OSC 11, and herdr's server answers from the colors a herdr TUI client reported
(`ClientShellHostTheme`, which only that kind of client may send). With no TUI ever attached it does not answer OSC 10, OSC 11 or `?996n` at all, measured on 0.9.5, and
Claude Code's "auto" theme then reads `COLORFGBG` and otherwise takes dark. So `workspace.create`, `tab.create` and `pane.split` from this client carry `env` with
`COLORFGBG` for the palette the pane will be drawn in (`TerminalLaunchEnvironment`, `0;15` light and `15;0` dark, rxvt's form), from the system's light or dark
(`SystemAppearance` in `DesignSystem`, which `AppGraph` hands to `WorkspaceDependencies.newPaneEnvironment`). It is fixed when the pane is made, panes made
elsewhere do not have it, and a TUI's answer to OSC 11, when there is one, comes first. Following the appearance live needs herdr to take this client's colors.
On herdr's endpoint it does (2026-11-06): each viewer sends `ClientShellHostTheme` with the palette its panes are drawn in, and herdr
answers OSC 10, 11, 4 and `?996n` from it while that viewer is in front. `COLORFGBG` stays for panes made when none is.

#### Links

Terminal output is untrusted, so only `http`, `https`, `mailto`, `ftp` and `ssh` can be opened by the system, whether from an OSC 8 link or found in the text. On a Mac, hover and ⌘-click are libghostty's. On iOS nothing hovers: the long-press menu offers
Open Link when the row under the finger has a URL there, counted in cells so wide characters do not throw it off. An OSC 8 link whose text is not a URL cannot be opened on iOS, see `docs/DEFERRED.md`.

**A path is a link to Files** (2026-11-11). libghostty's own pattern for links (in `libghostty.a`) matches paths as well as addresses:
`/abs`, `~/x`, `./x`, `../x` and `dir/name.ext`, with a `:12` after them. An agent such as Claude Code also wraps paths in OSC 8 `file://`
links, which herdr passes through. Both reach `terminalDidRequestOpenURL`, and `TerminalLinks.classify` says which is which: a
`file:` address is its path whatever host it names, since the program printed it on its own machine, and a line comes from `:12`,
`:12:5`, `:12-20` or `#L12`. A path never goes to the system. It goes to `TerminalHub.openPath` with the pane's machine and the
directory its program is in (`foreground_cwd`, else `cwd`), and `FileBrowserModel.reveal` shows it, which is only a listing and a
preview and so runs nothing. A relative path is from that directory, or from home when the server has not said; `.` and `..` are taken
out by name. A file is selected in its folder and brought into view, and text or an image is previewed at once, text at its line,
marked. What only Quick Look shows is selected and not fetched. A path that is not there shows the nearest folder above it that is, with
a notice of what was looked for, in full, until the browser goes elsewhere. On iOS the long-press menu has Show in Files for a path
under the finger: the run of characters libghostty's pattern allows around the cell, before the system's detector, so that
`scripts/check.sh` is a path and not a site. Limits: a path herdr wrapped onto a second row is a link only up to the wrap, since its
frames address each row and libghostty never learns a row was wrapped. Text with no scheme and a slash, such as `github.com/x`, is
taken as a path, and so shows a notice, as on a Mac it was nothing before. `$VAR/x` and `~user/x` are not followed.

### Measured

Over the whole app path: libghostty's key encoder, the outbox, one exec channel with herdr 0.9.0 on `lyn`, and back to the frame, 60 samples per run, in `TerminalE2EScenario.latency`.

| | p50 | p95 | Max |
| --- | --- | --- | --- |
| `lyn`, six runs | 38.9 to 44.1 ms | 40.2 to 46.1 ms | 40.8 to 55.0 ms |
| M0's spike, same link | 42 ms | 45 ms | |
| Local fixture | 1.4 to 3.1 ms | 3.3 to 3.9 ms | 22.3 ms worst |

So the app adds nothing that shows over the spike's bare reader. A frame is counted when it arrives, not when it is on screen, as in M0.

`seq -f %.0f 1 3000000` on `lyn`: 630 to 700 frames and about 270 kB after herdr's coalescing, the screen right at the end, and the next command's echo in 70 to 83 ms. The parser never fell behind (no pause at the 4 MiB mark), so reading paused only in a run with the mark lowered to 1 KiB, which also ended right. Losing the connection: live again with content intact in 2.8 to 3.9 s on `lyn`.

### Terminal management

`WorkspaceOperation.renamePane` and `.swapPanes`. A pane's menu has Rename, Move Back and Move Forward, and the same are in the Workspace menu at ⌃⌘R and ⌃⇧⌘→ and ←. Reordering is a swap with the
neighbor in the layout's reading order, which is all herdr has: panes are placed by a split tree.

| Keys | Action |
| --- | --- |
| ⌃⌘R | Rename pane |
| ⌃⇧⌘→, ⌃⇧⌘← | Move pane forward, back |
| ⌘=, ⌘-, ⌘0 | Bigger text, smaller text, default size |

Font size is a preference for all surfaces, also moved by a pinch. Focus follows the selection, and a click on a surface moves the selection.

### What M4 uses

- **Paste:** `hub.session(for: key).pasteText(_:)`, for text. Throws `TerminalPaste.Failure.tooLarge`. `onPaste` in `GhosttySurface.swift` is the one place the system's paste arrives, and is where a file or image on the pasteboard
  would be told apart. libghostty's `TerminalPasteboardContent` writes such data to a file and gives a path, which is not what this app wants for a remote machine.
- **Jumping to a pane from a notification:** `workspace.open(pane:on:)`, which is what agent rows use, or the route `AppRoute.pane(machine, paneID)` with a deep link. Focus follows.
- **Files:** `fleet.terminalAccess(for: machine).link.fileSystem()`. Same link, and `SSHHostLink` keeps SFTP on a connection of its own.

## Decisions from phase M4

Behavior below was run against OpenSSH's `sftp-server` on the fixture (macOS) and on `lyn` (Linux, `/tmp/nyatest` only), unless it says otherwise.

### Transfers

```
TransferCenter        routes by machine. Holds nothing a slow machine could block
  TransferQueue       one machine: order, at most 2 jobs at once, decisions, leftovers
    TransferJob       one request, on its own task: plan, then each file in turn
      RemotePlanner, LocalPlanner   the tree, before anything moves
LocalDestination      keeps every local write under the folder a person chose
SafeName              what can be a file name
```

**A target is only ever replaced by a whole file.** Each file goes to `.nyapart-<12 hex>` beside its target, private (`0600`), then is checked for size, given its final permissions, synced on the local side, and renamed. A cancel or failure at any moment leaves the target as it was, and the temporary file is removed. The name is short and made here, so a long target name cannot break it. The browser never shows it, hidden files on or not.

**Rename decides conflicts, not a look beforehand.** A first look (`lstat`) asks the question. The commit is then `renamex_np(RENAME_EXCL)` locally and SFTP's plain rename remotely, which fail if the target exists, so a file appearing during a transfer is asked about again and never overwritten. OpenSSH answers only "failure" for an existing target, so a look decides what that meant. Overwrite is `posix-rename` remotely and `rename(2)` locally: a symlink at the target is replaced, what it points at is not touched. A directory is never replaced by a file: overwrite becomes keep both (`report (1).txt`). Going over an existing directory merges, with each file its own question. An answer can stand for the rest of its job.

**Resume policy.** Within a run of the app, a lost connection retries by itself: 1, 2, 4, 8, 16, 30, 30, 30 seconds, with the count starting again whenever bytes moved, and sooner when the machine is reported back (`connectivityChanged`, from `onlineEpoch`, network recovery, foreground).

| | Goes on from | If the source changed (size or time) |
| --- | --- | --- |
| Download | What is in the temporary file | Starts over |
| Upload | What the server acknowledged, by `.resume(offset:)`, which writes at explicit offsets | Starts over |

Upload never trusts the remote size alone, as a dead connection's `sftp-server` may still be writing what it had queued: those are the same bytes at the same places, and writes carry their offset. The size is checked before the rename, and a mismatch starts over. A rename whose answer was lost is recognized on retry by the source being gone and the target there. After the tries run out the job fails, the temporary file goes, and a person's Try Again starts from nothing. **Transfers do not survive quitting the app**, see M5. A crash can leave a `.nyapart-` file, which is swept when old. A temporary file that could not be removed because the connection was gone is remembered in memory and removed when the machine is next reported up.

**Bounds.** Two jobs at a time per machine and one file at a time per job. SFTP calls are served in turn on one connection, so more would only share it more thinly. One local chunk of 1 MiB, remote reads 256 KiB. A 200 MB file on `lyn` grew the process's footprint by 12 MiB going up and under 1 MiB coming down, measured, with sha256 equal both ways. At most 100,000 entries and depth 64 per job, 100 notes per job, 100 finished records per machine. An upload waits for one acknowledgement per chunk, so the chunk size sets its speed on a link with delay: 256 KiB gave 5 MB/s to `lyn` (38 ms), and 1 MiB gives 13 MB/s, which is why it is 1 MiB. Downloads there run at 21 MB/s. SFTP stays on its own connection, as in M1a, and takes nothing from the terminals' channels.

**Names from a server are not trusted.** A name that cannot be a single component (`../x`, `/etc/passwd`, `a/b`, `.`, `..`, NUL, over 255 bytes) is refused and noted, and the job carries on. Control characters, including the bidirectional overrides, become `_` locally and `U+FFFD` on screen. Everything is checked again in `LocalDestination`, component by component with `lstat`, so a symlink below the chosen folder stops the walk and is reported. Files open with `O_NOFOLLOW | O_EXCL`. A name in another encoding is kept as bytes, see M5.

**Symlinks and special files.** Inside a tree they are skipped with a note, and never followed, so a loop cannot happen. One chosen directly is followed once, since that is a person pointing at what is behind it. Removing a tree (`RemoteTree.remove`) unlinks a symlink and never goes through one, and refuses `/`, the home directory and anything above it, relative paths and any path with `.` or `..`. If the home directory cannot be read it removes nothing: it used to skip that check then.

**Permissions.** Download: the source's bits `& 0o755`, so executable stays, group write and setuid do not. Upload: the source's bits `& 0o777`. Overwrite keeps the permissions of a regular file it replaces, as `cp` does, without setuid, both ways (a download used not to). A symlink or a directory in the way gives nothing: a symlink's own bits are `0777` on Linux, and taking those made an uploaded file writable by everyone. Modification times are not carried over.

### More facts

- **`sftp-server` starts in the account's real home, whatever `SetEnv HOME` says.** `realpath(".")` on the UI fixture gave the developer's home directory. `scripts/ui-fixture-sshd.sh` now passes `-d`. A test that made or deleted things "at home" there would have hit real files. `SshdFixture` tests use absolute paths only.
- **The SFTP subsystem has to be in the fixture's config.** "Unable to request SFTP subsystem" is what a machine without one says.
- `cursor-agent` can ignore a Return pressed right after typing the last character. The prompt stays in its composer. M3's run took that for an answer and did not look. It answers a second Return.
- **`done` is idle and not yet seen**, by the server's docs and `is_completion_transition`. `state_change_seq` grows with each change on the server and starts over with it.

### `FeatureFiles`

**A machine has files whether or not it has herdr.** `MachineRuntime.fileSystem()` hands out the runtime's own link, so with `.requireKnown`, in any state but one waiting for a person about a host key or a login, where it throws `.needsPerson`: repeating a bad login can get a client banned. Run against a real sshd with no herdr binary, in `attention(.herdrMissing)`.

**`FleetFileSystems` waits up to 5 seconds for a machine it does not know yet.** A link opened on a cold start gets here before the fleet has its host list, which answered "not in the list". What still fails afterwards says whether waiting could help: `notNow` or `needsPerson`.

**A list holds rows and nothing else, and swipe buttons never say `role: .destructive`** (`DestructiveSwipeButton`). In `swipeActions` that role means "this row is going", and SwiftUI takes it out of the collection view at once, while the row is still in the data: every delete here asks first, or is answered later by a server. UIKit then throws "invalid number of items in section". Reproduced: with the role back, the first delete crashed on the iPhone and on the iPad simulator, with the same `_Bug_Detected_In_Client_Of_UICollectionView_Invalid_Number_Of_Items` as the crash reports of the day. Without it, 32 of 32 deletes on each. A rebuilt list per change (`listIdentity`), tried before this was understood, cost the scroll position and is gone.

Sorting runs off the main actor, with a key computed once per row. 12,000 entries on `lyn`: listed in 5.3 s, longest main actor gap 9 ms. A directory is cut off at 100,000 entries and says so. Previews read at most 1 MiB of text or 32 MiB of image, decoded through ImageIO's thumbnail at 2048 pixels at most, so a small file claiming to be huge costs nothing. Nothing can run. Text with a NUL or more than 5% broken UTF-8 is not shown.

**A Mac's list is AppKit's table, as the Finder's is** (`FileTableView`, Build 21). SwiftUI's `Table` hid its `NSTableView`, so
Quick Look's panel found no controller in the responder chain ("called while the panel has no controller" in the log), and once the
panel was key the keys went to it and stopped there: the arrows did nothing and Space could not close it, while a test that called
the model passed. Now the table is the panel's controller (`acceptsPreviewPanelControl`), and `FileTableLook` its data source and
delegate: keys the panel leaves come back to the table (`previewPanel(_:handle:)`; the panel takes Space itself and closes), so the
arrows move the selection and the look goes with it; it zooms from the row's icon. While the next file comes down the one before
stays up (`FileQuickLook.shown`), and a folder, or a file too big to fetch, is shown as its icon, drawn into the look's cache folder,
as the Finder shows what it cannot preview. A click elsewhere that takes the panel's controller away ends the look, and so does the
last list showing it going. The Finder's keys are the table's: Return renames in place, ⌘↓/⌘O opens, ⌘↑ goes up with the folder
come out of selected, ⌘⌫ asks to delete; a typed name selects (`typeSelectString`). The menu bar's Delete (⌘⌫, the Host menu's)
offers itself to the first responder first (`AppCommandActions.deleteSelectedFiles`), as AppKit may give the menu a key equivalent
before the window. Rows drag out as file promises (`FileDragPromise`), downloaded as any drag out is and moved where they were
dropped; `NSItemProvider` is no pasteboard writer for a table. Column widths, order and what is hidden are kept by the table's own
autosave. In the narrow panel the name takes the room the other columns leave, and the date gives some up before the name gets
cramped, written shorter the narrower it is ("Today at 11:30", then "Today"), as the Finder does: AppKit's table only ever widens its
first column, and the size column was past the panel's edge. The Mac scenario `files` drives all of it with events, in the background: see `docs/DEFERRED.md` for what only the front
shows.

**Pickers.** Mac: `fileImporter` for both, which needs no permission. Download never defaults to `~/Downloads`, since touching that raises a TCC prompt. iOS: downloads go to the app's `Documents/Downloads`, made by the first download, visible in the Files app, with a share button on the finished row. Row menus also exist as swipe actions, which is also what the UI test uses: after a context menu XCUITest waits 60 seconds for an animation that never reports its end.

### Pasting into a pane

What a paste holds decides the path, in `Clipboard.content`: file URLs first (copying a file also leaves its name as text), then text, then an image. Files and images go to the machine, and then their paths, as shell words, go through the one seam for pasting as one bracketed paste.

| | |
| --- | --- |
| Where | `~/.cache/nyaterminal/paste`, each level made `0700`. Not `/tmp`: it is shared, and names there can be guessed |
| Name | `nya-<8 hex>-<name>`, only letters, digits, `._-`, 96 bytes at most, extension kept. Hostile names are gone by here |
| File | `0600`, written as `.part`, renamed when whole. A `.part` of ours older than a day is swept |
| Bounds | 16 items and 512 MiB per paste. A folder is refused, and pointed at Files |
| Cleanup | At each paste, in that directory only, regular files with our exact name pattern: older than 7 days, or the oldest past 100. Never a directory, a symlink, another name or what was just uploaded. Best effort |
| Quoting | `ShellWord`: plain if every byte is safe, so that it reads well in an agent's prompt, single-quoted otherwise. A control character refuses the paste. Each hostile name is read back by a real `sh` in the tests |

Then one space, so that what is typed next is a new word.

**Pasted text goes at once, with no question** (removed 2026-11-09 at the owner's request, with its setting). Until then text with a line end anywhere asked first, as the server strips the brackets for a program without `?2004` and this client cannot see which, so each line could run there. A paste is the person's own act, and the question stood in its way. The paste stays exactly one `terminal.input`, through `pasteText`, the seam.

**What a paste says.** A paste into a pane that is not live is refused at once, with a notice, and uploads nothing: its path could not be pasted. A newer file paste replaces an older one still uploading, and only the newest one's progress and outcome show (a token per paste). An upload is bounded by progress as a transfer is (`ProgressBound`, `TransferLimits.stallTimeout`), and a `.part` of ours older than a day, as quitting during a paste leaves, is swept with the rest.

**iOS bar.** `inputAccessoryView` is overridden to put libghostty's own bar in a container with a paste button and the input box's button at its end. Sticky modifiers and everything else stay libghostty's, and its own paste key stays out. Each button is a circle of the bar's own glass, centred on libghostty's capsule, and the keys are drawn a little smaller than libghostty draws them, see "The phone" below.

### The input box (iOS)

Chosen 2026-11-09 from three options (an always-there bar, a switch inside the keyboard's bar, a sheet), after looking at Termius,
Moshi, Collie, Warp, Termux, Blink, VibeTunnel, Termoso, ConnectBot and rootshell. Dictated text went straight into the terminal,
through libghostty's text input, and could not be edited before it ran. The box is where a long prompt is written, dictated and
corrected by hand first, with the system's own cursor, selection and editing.

- **Where.** `TerminalComposeBar`, under the pane on a phone (`PaneScreen`) and under the tab on an iPad (`WorkspaceDetailView`), for
  the selected pane, naming it when the tab has several. `FeatureWorkspace` places it through `PaneSurfaceBuilder`'s `composer`, as it
  places the surface. None on a Mac. Every pane has it, so that the terminal's size does not change as an agent starts or exits.
- **Two ways in.** A tap on the box is the box; the box's ⌨ gives the keyboard to the terminal, for keys and shortcuts. While the
  terminal has a software keyboard the box stands aside (`surfaceHasKeyboard`, from the surface's first responder), and the ✎ on
  the terminal's bar brings it back. With a hardware keyboard it stays, and ⇧⌘E goes from either to the other.
- **A tap on the terminal brings no keyboard** (the owner's request, 2026-11-09: it came up on every tap, now that the box is where
  most text is written). Its click still reaches the program. It puts away a keyboard that is up, the terminal's or the box's, as a
  tap on a conversation does, and asks for its pane (`onSelect`), which the surface's focus did before. libghostty's own tap calls
  `toggleSoftwareKeyboard()` after the click, which the surface overrides for this. With a hardware keyboard nothing pops up, and
  the tap goes on as libghostty's toggle: it gives the terminal the keys, or puts the bar away. `HardwareKeyboard.isAttached` is the
  one place both the surface and the box ask. XCUITest's simulator has a hardware keyboard, so `testT9TapBringsNoKeyboard` launches
  a Debug build with `NYA_TEST_NO_HARDWARE_KEYBOARD` to reach the software keyboard's path through real taps, and looks at the
  terminal's bar, which is up exactly while the terminal has the keyboard.
- **The keyboard pushes the terminal up, and does not resize it** (the owner's request, 2026-11-10). While a software keyboard is
  up, or the box or the surface has the keys, a terminal keeps the size it had at rest. What takes its room (the keyboard, the
  box's row of keys, lines written in the box, the box pulled up, the terminal's bar) pushes it up instead: its bottom stays at its
  room's, so its last rows are in sight just above, and its top rows go out of sight. The tty is not resized, so a program does not
  redraw for it, and what is seen is the same as a resized terminal would show of its bottom. `HeightHold` (`DesignSystem`, one in
  the hub) says when; `PlatformViewHost`'s container on iOS places the surface, as `SteadyHeight` says: off, it fills its room and
  that size is kept; held, a room shorter at the same width gets the kept height at its bottom, clipped; another width, as on a
  turned screen, or as much room or more, is filled. The box tells the hold before it takes the keys, so that its row of keys is
  never laid out first and kept as the size; the surface tells it through `surfaceHasKeyboard`. The keyboard holds from
  `keyboardWillShow` to `keyboardDidHide`, so a terminal is given its room back once the keyboard is all the way down. With a
  hardware keyboard nothing is held: its bar stays up while a terminal
  has the keys, and a held terminal would never get its room back. A prompt at the top of a cleared screen is out of sight while
  held. `testT10KeyboardKeepsTheTerminalsSize` looks at the grid, the server's `stty size`, and where the surface sits (`place=`
  in the Debug label).
- **What Send sends** (`TerminalCompose`). Trimmed and sanitized as a paste is. One line of up to 800 characters with no tab goes as
  keys, so that Claude Code takes a leading `/`, `!` or `@` as typed; anything else is one bracketed paste through `pasteText`'s
  command. Return is its own `terminal.input`, `composeReturnDelay` (200 ms) later: Codex takes a Return within 120 ms of a burst of
  typing for a line break, and Blink and Omnara wait 100 and 250 ms. Not yet measured against Claude Code and Codex in herdr.
  Collie found that a long send through herdr's `pane.send_text`, which is not bracketed, lost most of its text in Claude Code;
  this client's paste is bracketed already.
- **No question.** A pane that is not live, or text over one message, keeps the draft and says why where a paste would
  (`attachmentActivity`).
- **Send, held,** offers the text without Return. ⌘↩ sends with Return. After a send a phone's keyboard goes, so the terminal has its
  room back; with a hardware keyboard the box keeps it.
- **Drafts** are the session's (`TerminalPaneSession.draft`), one per pane, kept while the session is.
- **The text view** is UIKit's (`ComposeTextView`): smart quotes and dashes off so a command's `"` stays one, no autocorrection
  or spelling (the owner's choice: it changed commands, paths and names), no capital at a line's start. Dictation and input
  methods work as anywhere else. An input method's open composition is not written to the draft until it commits.
- **The row of keys** under the box while it has the keyboard (esc, ⇧⇥, ⌃C, arrows, Return) goes straight to the terminal, as
  rootshell's does, for answering an agent's menu or interrupting it without leaving the box. Cursor keys are normal-mode, as
  libghostty's own bar sends them.
- **Pulled up**, the box takes the room above it for a long text, and pulled down it is six lines again. Left, it is put down.
- **At rest the box is one line** (the owner's request, 2026-11-10), whatever is in it: the draft's first line with anything on it,
  cut off at the end, and how many more (`TerminalCompose.collapsed`). So the terminal's size at rest never depends on the
  draft, and leaving the box with lines in it resizes nothing. Before, it stayed as tall as its draft, up to six lines, and the
  terminal shrank by as much once the keyboard was down, and grew back after the send. The line is only a picture over the text
  view: a tap goes through to the text view, which takes the keys itself, so that the hold is told before the box grows.

### `FeatureAlerts` (removed)

**Removed in November at the owner's request**, with its notifications, its list, its sidebar section and the `.alerts` route.
What follows is history. Notifications came back on a Mac, without the list: see "Agent notifications (Mac)", which keeps the
rules below that a resync cannot fire again.

| Type | Does |
| --- | --- |
| `AlertEngine` | Snapshot in, transitions out, each once. Pure |
| `AlertThrottle` | Settling, coalescing, rate. Pure, with the time passed in |
| `AlertsModel` | Follows the fleet, keeps the list and mutes, tells the notifier |
| `AlertNotifying` | The port. `UserNotificationsNotifier`, or a stand-in |

**What counts.** `working`, `blocked` or `idle` to `done`, and `working` to `idle`, are a finish. Anything to `blocked` is a question. `done` to `idle` is someone looking, and `blocked` to `idle` is someone dismissing it, so neither is.

**Why a resync cannot fire again.**
- The first look at a machine sets what is known and says nothing.
- Only an online, refreshing machine counts. A stale snapshot repeats what was true.
- What is known outlives a reconnect and is keyed by terminal, which stays when a pane moves. `done` again is nothing, and `done` about an agent last seen `working` is news once: it finished during the outage.
- `unknown` does not overwrite what is known.
- A whole turn between two looks shows only in the count: same status, `state_change_seq` at least two ahead of what was settled. An event moves the status before the count, so the snapshot right after a change only adopts it. A lower count is a restarted server.
- An agent that left a session is remembered for an hour.

Relaunching starts from nothing, so what finished while the app was not running is not reported. The list itself is kept in `alerts.json`, 200 rows.

**How often.** A finish holds 1.5 s and is dropped if the agent goes back to work. A question does not wait. Alerts within 2 s make one notification, itself or a summary that links to the list. At most 6 per rolling minute, with the rest held for one summary. The same pane saying the same within 30 s counts up on its row, and raises nothing. The list has every alert at once. What is on screen in front of a person goes in read and raises nothing. **Mute** is per machine, stops the row as well, and unmuting does not catch up.

**Permission.** The one way to the system's prompt is the button in the list. `scripts/check-boundaries.pl` refuses `requestAuthorization` outside the notifier and its one caller, and `enableSystemNotifications` outside that view. Under `NYA_TEST_DATA_DIR` the notifier is `RecordingAlertNotifier`, which cannot reach the system.

**Jumping.** A row goes to the pane its terminal is in by now. A notification carries `nyaterminal://pane/...`, or `nyaterminal://alerts` for a summary. The route is taken before anything is known: `settleRoute` drops it only once a host list has been seen, and until the machine has a session its screen is what shows. Links can only go somewhere. `files/<uuid>?path=` opens a listing, and nothing else in a link does anything.

**iOS** tells the system in the foreground and for as long as the system lets it run after that. There is no background mode and no push. A transfer in the background may be cut, and it retries on foreground.

### Agent notifications (Mac)

Added on November 24 at the owner's request: a Mac tells the system when an agent finishes or waits for a person, on any machine,
including for another tab while the app is in front. No list, no iOS, nothing while the app is not running.

| Type | Where | Does |
| --- | --- | --- |
| `AgentChanges` | `FeatureNotifications` | Fleet snapshots in, `finished`, `blocked` and `over` out, each once. Pure |
| `AgentNotifier` | `FeatureNotifications` | Follows the fleet, holds a finish, leaves out the tab in front, sends and takes back |
| `AgentNoticePosting` | `FeatureNotifications` | The port. `MacNotifications` in `Apps/NyaMac`, or `SilentNoticePoster` under test |
| `NotificationSettingsSection` | `FeatureNotifications` | Settings › Notifications, listed only where the app gave a poster |

**What counts.** Done from working, blocked or idle is a finish: herdr's `done` is a finish nobody has seen, and `UnseenFinishes`
already makes one in herdr's active tab `done`. Anything to blocked is a question. Leaving done or blocked, or the pane closing, is
`over`. The rules against a resync firing again are those of `FeatureAlerts` above: the first look at a machine or a pane only
learns, only an online machine with a fresh session counts, what is known outlives a disconnect so a finish during it is told once,
and `unknown` overwrites nothing. An agent is its terminal where herdr gives one, so a pane moved to another tab is the same agent.

**When.** A finish holds 1.5 s, and is dropped if it is over by then. A question goes at once. Nothing is raised for the tab a
person is looking at, `WorkspaceModel.isShowing`, the same test as marking it seen: the app in front, the window showing that tab,
no sheet, switcher or name field over it. Each setting, finishes and questions, is this device's (`notifications.finished`,
`notifications.blocked`), on by default.

**One per agent.** A notice's id is its agent's, so a newer one takes the place of the last, and `over` takes it out of
Notification Center. Notices group by workspace.

**Permission.** The system asks the first time there is something to show, or from Settings › Notifications › Turn On. Never at
launch. `requestAuthorization` and `import UserNotifications` are allowed only in `Apps/NyaMac/MacNotifications.swift`
(`scripts/check-boundaries.pl`). Under `NYA_TEST_DATA_DIR` the notifier gets `SilentNoticePoster`, which reaches neither.

**Opening one.** `MacNotifications` is the center's delegate from launch, and shows notices while the app is in front too. A notice
opened goes to the pane its agent is in by now, else the pane in its link, through `WorkspaceModel.open(pane:on:)`, and brings the
main window to the front, or opens it again.

### Keys and routes

`AppRoute` gained `.files(machine, path:)` and `.alerts`, neither of which is a `liveMachine`. Both apps register `nyaterminal` in `project.yml`, which generates `Apps/*/Info.plist`. A pane's menu has Files Here, from its current directory.

## Decisions from phase M5

Behavior below was run on the fixtures, a real local herdr in an isolated home, and `lyn`, unless it says otherwise. What a person still has to check is in `docs/DEFERRED.md`.

### `LocalHostLink`

**A machine is local when `auth` is `.localAccount`**, made by `Host.local(...)`. No new kind beside the auth: a Local machine has no address, user, proxy or key, so those keep neutral values, and every `switch` over the auth had to say what it means. `Host.herdrPath` is the one new field, a binary a person named. A catalog from before it loads, and the schema did not change. `AppMachineLinkFactory` and `AppConnectionTester` choose. `LocalMachine` is the one file that makes a link, with `#if canImport(LocalHostLink)`, so iOS has neither the target nor the choice: `supportsLocalMachine` hides the form's picker.

**On a first run, with no catalog file at all, a Mac's list starts with "This Mac".** Connecting only reads: ping, subscribe, snapshot. A deleted one stays deleted, as there is a file by then. An automated run gets none, see `docs/TESTING.md`.

**It behaves like SSH because it was made to, in these details:**

| | sshd | Local |
| --- | --- | --- |
| Where an exec starts | Home | Home, `posix_spawn_file_actions_addchdir_np` |
| Terminal, session | None, its own session | None, `POSIX_SPAWN_SETSID` |
| What a child inherits | Nothing open | Nothing open, `POSIX_SPAWN_CLOEXEC_DEFAULT`, with a test using a descriptor that is not close-on-exec |
| Closing | EOF, TERM repeated, slot held if ignored | EOF, TERM each second, **then KILL at 5 s**, which a remote link cannot do |
| Standard error | 64 KiB tail, always read | The same |
| Missing or dead socket | `channelRefused` | `channelRefused`, so `MachineConnector` needed no change |
| Too many | `MaxSessions` | 64 streams, then `channelRefused` |
| A file that exists, on rename | "failure" | `alreadyExists`, by `renamex_np(RENAME_EXCL)` |

**Why not Foundation `Process`.** `waitUntilExit` spins a run loop (it hung tests in M1a), it passes the whole environment by default, and it cannot set a session or close other descriptors reliably. A child is watched by one small thread with `waitid(WNOWAIT)`, then reaped. Not reaping until the end has been noted means a process id stays taken, so a signal under the lock cannot reach a stranger. A dispatch process source misses a child that was already gone when it was set up.

**Signals go to the process group only while the child lives.** `startServer` runs the server in a background job and sleeps half a second, and a server left behind in that group must not get a later signal. It is in a session of its own now as well (perl's `POSIX::setsid` on a Mac, see "Remote commands").

**A stream made while the link closes** is refused (`StreamRegistry.attach` answers false) and closed by its maker: `closeAll` had seen only its placeholder, and an exec still spawning outlived the link a Reload had just closed. An open whose caller was cancelled closes its descriptor when it finishes (`blockingIO(unclaimed:)`), and making a process's three pipes is all or nothing.

**`AsyncDescriptor`**: non-blocking, one serial queue, dispatch sources armed only while something waits. So a reader that stops holds the writer back by the pipe's own buffer, as a channel's window does: tested at under 10 chunks of 64 KiB. `F_SETNOSIGPIPE` on pipes makes writing to a dead process an error. Darwin's `pwrite` ignores `O_APPEND`, so an append uses `write`.

**File calls** run off the cooperative pool. A call whose caller was cancelled answers at once and finishes behind it, on the file's own serial queue, so a descriptor cannot be closed under it. A dead network mount costs a thread, not the app.

**The environment is built, not inherited.** A short list passes (`USER`, `LANG`, `TMPDIR` and so on), and never `HERDR_*`, which from a pane would point a child at that pane's server, in spite of the `HOME` it was given. `XDG_CONFIG_HOME` passes only when `HOME` was not changed.

**Finding herdr without a shell.** `PATH` is the usual places, then `/etc/paths` and `/etc/paths.d`, which are data. **Shell startup files are never run**: they are code, they may hang, and what they touch is touched in this app's name, which can raise a TCC prompt at launch. So `NYA_LOCATE_NO_LOGIN_SHELL` turns off the remote locator's last resort, and someone with herdr elsewhere names it, `NYA_LOCATE_NAMED`, which is then the only one looked at: "not found" beats quietly running another version. The same script as over SSH does the looking.

**`sun_path` is 104 bytes.** A longer socket path is refused and says so, rather than being cut short onto something else. A home of ordinary length has room.

### Non-UTF-8 names

`RemotePath` holds bytes. `value` is for showing, with U+FFFD for what cannot be read, and is lossy: anything that goes back to the machine uses the path itself. `RemoteDirectoryEntry` has `rawName` and `path.appending(entry)`, `SFTPPath` does the same below the seam, and libssh2 takes a pointer and a length. A row's identity is `RemotePath.identity`, since two names can read the same (`FileRow.id`, which had been the display name, so that a selection or a delete of `a\xff` could take `a\xfe`). Stored paths are the same JSON as before unless they cannot be, and then have `bytes` as well. Downloaded, such a name keeps its U+FFFD: APFS refuses the original. Run on `lyn` (tmpfs): listed, fetched, a directory walked, renamed, removed. A Mac's APFS refuses to make one, so on the fixture that scenario says it could not run. **A route's path is still text**, as it comes from herdr's JSON or a link, so a link cannot name such a directory.

### Transfers

**They do not survive quitting.** Decided, not left over. A queue that came back would have to ask about conflicts nobody remembers, on a machine that may have changed, and the app does not know if the person still wants it. What is left of one is a temporary file, swept below. Within a run nothing changes.

**Stale parts.** Listing a directory removes `.nyapart-` files older than a day there, and a download sweeps its destination: only the exact names `temporaryName` makes (`SafeName.isTemporaryName`), only regular files, in the background, best effort. Age is from the last write, so one being written by another copy of this app is safe unless it has stalled for a day.

**iOS background.** `TransferBackgroundKeeper` asks for time while a transfer runs and every window is in the background, and gives it back when nothing runs, or the time is up. Time that ran out, or was refused, is not asked for again until the app has been back on screen: every transfer update used to ask again. About 30 seconds, so a big one is cut, and retries on foreground from what was acknowledged. Not a background `URLSession`, which cannot speak SFTP.

**Fewer round trips per file.** A directory is made first and looked at only if that fails (one for a new one, was two). In a directory this job just made, nothing is looked up before the rename, which is what decides anyway. A first try's size is not asked for after every byte was acknowledged at its own offset, and is after a retry. A download uses the attributes its plan just read, and stats only on a retry. 151 files down from `lyn` went from 26 s to 19.8 s, on a link whose speed moved a lot on the day: see below.

**A listing no longer holds up the connection.** `DirectoryLister` was one queue entry, and is now one per 256 names, with the handle staying open between. It stops only after a call that finished, since one that would block must be repeated before anything else runs on the session. During a 7.6 s listing of 12,000 on `lyn`, 50 other calls got through, worst 184 ms, against 41 ms alone. No extra connection was needed.

### Links from outside

`SelectionStore.openFromOutside` is what `onOpenURL` calls. Anything on the device can send a link, and showing a pane attaches with `--takeover`, and listing reads a machine, maybe a protected folder here. So `.workspace`, `.pane` and `.files` wait in `pendingLink` for a person, and an alert says what, on which machine, with control and direction characters removed. `.host`, `.key`, `.machine` and `.alerts` only show a list, and go at once. A notification's link is the app's own, and uses `open`. Anything not understood does nothing, tested with hostile forms.

### Launching

**Starting the app makes nothing outside its data directory.** It used to make `~/Documents/Downloads` on every launch of every build. `LaunchSettings.downloadsDirectory` only works out a path: `nil` on a Mac, which always asks; the app's `Documents/Downloads` on iOS; inside the data directory under test. `FileBrowserModel.downloadToAppFolder` makes it. `check-boundaries.pl` refuses `.documentDirectory` elsewhere and `createDirectory` in that file, and `ui-test-mac.sh` launches with `CFFIXED_USER_HOME` at an empty directory and looks.

### Failures, as run

Each through the whole stack, in `HardeningE2ETests`. Nothing was asked of a person in any of them, as a network failure must never read as a bad login.

| What | What it did |
| --- | --- |
| Drop after 64, 600, 1500 bytes | Backoff, "unable to exchange encryption keys". Online 0.4 s after healing |
| Drop after 2600, 3200, 5000 | Backoff, in login, opening a channel, reading. The same |
| Drop during a request, 5 rounds | Each answered within 20 s, back online |
| Drop in the middle of frames, 4 rounds | Reattached, right screen each time |
| No bytes and no close, on a live connection | Noticed at 3.99 s against a bound of 4, new connection, online |
| No bytes and no close, from the start | `timedOut("handshake")` at 20 s |
| Not JSON, half a line, wrong id, wrong types | `protocolError` |
| Closes at once | `disconnected` |
| `error` for everything | `serverError` |
| A 64 MiB line | "a record went over 16777216 bytes" |
| Silent | Timed out at 15 s, and at 30 s for a subscribe |
| Garbage events, a snapshot of nonsense, after a good `ping` | `protocolError`, backoff |

**SOCKS5** through a real local proxy, in the app's own probe and runtime: open, with credentials, a wrong password and a dead proxy are `proxyFailure`, and a proxy dying takes the machine down and back with a new one. **Passwords**: real libssh2 authentication, the real probe and key installer, through a test server with a real shell behind it. See `docs/DEFERRED.md` for a real `sshd`.

### herdr versions

Built from the tags, in a scratch directory, with nothing installed. Whole scenario, agent events, terminals, mouse, Local link and server restart, in `HerdrE2ETests`, `TerminalE2ETests` and `LocalLinkE2ETests`:

| Version | Result |
| --- | --- |
| 0.9.0 | `lyn`, as before |
| 0.9.1 | Passes. No `terminal.mouse`, so `supportsTerminalMouse` is confirmed right by a real server, not just by the tags |
| 0.9.2, 0.9.3, 0.9.4, 0.9.5 | Pass |

Those builds have no `HERDR_BUILD_*` metadata, so anything that depends on the channel uses the source's defaults.

### No progress on a transfer

**A connection can be up, with its keepalive answered, while nothing moves.** Keepalive is `sshd` answering, and an `sftp-server` that stopped is another process. No call on the SFTP path has a deadline (`deadline: nil`), and a big write can rightly take long, so such a call used to wait forever: with `sftp-server` stopped by `SIGSTOP`, an upload was still waiting when the watchdog ended the run at 150 s. Whether this is what the 200 MB upload to `lyn` met, past 590 s with both connections idle in `poll`, is not established. It fits.

`TransferJob.boundedByProgress` watches each attempt. With nothing moved and no directory listed for `TransferLimits.stallTimeout`, 120 s, it ends the connection (`RemoteFileSystem.abandonConnection`, which fails whatever is queued behind the stuck call) and the attempt counts as `.timedOut`, so it retries from what was acknowledged and says `reconnecting`, and fails out loud after `maxAttempts`. The work is not a child task of the watch, as a Local call on a dead mount may never end. A person's cancel is answered at once, and the watch stays until then, since cleaning up runs on the same stuck connection. A chunk is the unit of progress, so an upload under about 9 KB/s reads as a stall.

As run (`TransferStallE2ETests`, a real `sshd`, bound 6 s): `sftp-server` stopped at 44 MB, finished 7.9 s later, sha256 equal. A relay that stalled both ways: the keepalive's 4 s bound got there first, finished 5 s later. A relay that stays stalled, 2 tries: reported failed after 24 s.

### Not established

**Footprint peaks of 320 MiB in the soak.** A 7-minute run with `PhaseWatch`, on the fixtures and a Local machine without `lyn`, peaked at 275.5 MiB and never at 320, so the peak was not caught. By phase: transfer 260 to 267, flood 258 to 271, workspace churn 255 to 268, idle up to 275. So a 2 MiB transfer did not stand out, which says nothing of `lyn`'s run. At 262 and 270 MiB, `vmmap` had `IOSurface` at 70.3 MiB and `IOAccelerator` at 26 to 31 MiB, from the surfaces, and the malloc zone at 24 to 27 MiB. The 320 MiB is unexplained. It is well under what a process needs to worry about, and did not grow.

### Causes found

**A Local Start Server lost its server about one time in 30.** `close` sent TERM to the process group when output had ended but the process had not been reported gone yet: a kernel closes descriptors first. The group held the server just started. `reconnectAfterAServerRestart`, `aPaneAcrossAServerCrash` and `aPaneAcrossACleanServerRestart` each failed by this now and then, with the machine in `serverNotRunning`. A stream that saw the end of its output now gives the process 1 s first. Link-level loop: 1 lost of 30 before, 0 of 60 after.

**The keyboard coming back after the background.** It was not going away by itself: a surface keeps first responder, and the keyboard returned in under 0.3 s and stayed, 2 rounds of 2. A tap in that moment, on a keyboard not yet seen, put it away with the tap's toggle, so it showed and went. `KeyboardReturn` makes a tap in the first 2 s after coming back leave the keyboard as it is. The click still reaches the terminal.

**A rotation test that failed 3 of 3 was the simulator.** Device orientation changed and no window rotated, Safari's neither, until `simctl shutdown` and boot of that device, after which the app rotated on every screen. The app's orientations were the same as M4's. Nothing in the app changed for it. `requireLandscape` in the tests now says so, and `testP4Landscape`, which had walked in portrait on that simulator and passed, now checks it is on its side.

**A link on a cold start** could say "not in the list": it arrived before the fleet had its hosts, see `FleetFileSystems` above. Its test opened links with `XCUIApplication.open`, some of them in a new process; `testF5ColdStartLink` counts launches both ways.

**The More menu.** A tap on an open menu going nowhere was a real bug, see `WorkspaceMoreMenu`, and tests press it with no retry.

**A pane alone in a tab** kept its name and its identifier `pane.cell.<id>` only after its cell became `.accessibilityElement(children: .contain)`: an outer container had taken over the only one inside it, name and all. `testW2AgentRowAttaches` finds it by that identifier on an iPad.

**An imported key's row** can be below the fold, and a List has no element for a row it has not laid out, so tests go to it with `reveal` and no wait would find it.

**`.alert` buttons do pass their identifiers on.** Observed on iOS 26.5, iPhone and iPad: the external link alert's buttons report `link.confirm` and `link.cancel`, and are found by them, against what a comment here used to say. The other `.alert`s (`common.ok`, `files.ok`) set none. Tests find them all by their label, with `app.alerts.buttons[title]`.

**A pane that stays `live` across a server restart** is a new attach, not the old one surviving. By the timeline on a clean stop: `live`, `serverStopped` 1.37 s later, `connecting` at 1.42 s, `live` at 1.44 s, on the same pane id, since the server restores panes under their old ids. It works: text typed afterwards comes back. Anything looking less often than that never sees it leave. After `SIGKILL` of the server: `offline` in 23 to 28 ms, as the stream ends at once, and afterwards the pane is gone from the server, as a killed server restored nothing, so the view has nothing to attach to (`parked`).

## Decisions from the UI restructure

The owner used the Mac Debug build by hand and asked for four things: clicks reaching programs in a terminal, fewer stacked bars, a
sidebar designed for use rather than copied from herdr with hosts and keys moved to Settings, and files as a panel beside the terminal.

### Mouse

**Cause.** The owner tested on the Mac's Local machine, which talks to the default session of the herdr on that Mac. That server
answers `ping` with **0.9.1** (read-only `ping`, observed), although `~/.local/bin/herdr --version` says 0.9.3: the server had been
running since before the binary was replaced (its socket dates from 8 Oct 14:10, the binary from 9 Oct 14:55). 0.9.1 has no
`terminal.mouse` (M5, run), so `supportsTerminalMouse` was false and every click was dropped, as designed, **without a word**. Nothing
was wrong on the wire: against an isolated 0.9.3 in `nyatest`, a `terminal.mouse` press at row 9 moved `vim`'s cursor from `1,1` to
`10,4`, sent by hand on `terminal session control`'s standard input.

**Fixes.**

- `TerminalMouseGate` (`FeatureTerminal`) decides whether a pointer event goes out. On a server without the mouse, the first press of
  each attach shows a notice in the pane for 6 seconds (`TerminalLimits.mouseNoticeDuration`): the server's version, the first with the
  mouse, and that an updated herdr needs its server restarted. Pressing it dismisses it. Only presses speak, and only once per attach, so
  clicking to focus a pane on `lyn` (0.9.0) is not nagged at.
- The machine's page has a "Mouse input" row: Available, or "Unavailable: needs herdr 0.9.2 or later", in the warning color.
- **A right press was eaten after any drag.** `rightMouseDown` stayed local whenever libghostty had a selection anywhere, and a drag in a
  program that tracks the mouse also leaves one on this side. It now stays local only on the selection itself (`selectionContains`,
  asked before `super`), which is where libghostty's own Copy menu opens.

- **No hover reached a program.** Only presses, releases and drags were sent; a program that asks for every motion (`?1003`), as a TUI
  whose menus light up under the pointer does, never saw the pointer move. `mouseMoved` now sends `move`, one per cell entered, and
  not for libghostty's drags, which call `mouseMoved` too. The server writes nothing for a program that did not ask. The Mac
  `terminal` scenario turns on `?1003` under `cat -v`, moves the pointer over two cells and reads `^[[<35;` back. Not on iOS yet: an
  iPad's pointer would need a hover recognizer on the surface.

**Why the tests did not catch it.** They ran on 0.9.3, and both the Mac automation and `TerminalE2EScenario` called the view's
`mouseDown(with:)` directly. That skips `NSWindow.sendEvent`, its hit testing and every gesture recognizer on the way, which is the
path a person's click takes. `AutomationSurface.mouse` now sends through the window, and the Mac `terminal` scenario runs `vim` with
`mouse=a` on the fixture's 0.9.3 and reads the effect off the screen: a click moves the cursor to the clicked row (ruler), a drag shows
`-- VISUAL --` ending at the drag's row, the wheel scrolls, and a right press reaches `cat -v` as `^[[<2;`. `TerminalE2EScenario.mouse`
asserts the notice on a server without the mouse, run on a real 0.9.1 (`NYA_HERDR`), and unit tests hold the gate to its rules.

### UI structure

| | Mac | iPad | iPhone |
| --- | --- | --- | --- |
| Main window | Sidebar, detail, and the Files panel, the app's own columns (`SidebarSplit`, `TrailingPanel`) | A split view, with the Files panel as an inspector column | A stack: list, then a machine or a workspace's pane |
| Above a terminal | One toolbar line: the tabs where a title would be, Files, More; with one tab, no line, Files and More floating over the terminal | One toolbar line | The navigation bar: the title's menu chooses the tab and pane, one "…" menu acts |
| Files | A trailing column that slides in, ⌥⌘F or the folder button | Inspector column, an overlay in portrait | A sheet, medium or large |
| Hosts and keys | The Settings window (⌘,) | A Settings sheet | A Settings sheet |

**Sidebar.** Machines and their workspaces, nothing else: no Alerts and no Agents section. Laid out as herdr's tree, drawn natively
(`SidebarRows.swift`). A machine is one semibold line with its connection at the end: a small green dot online, else a mark and, if
chosen, herdr's word (connecting, reconnecting, attention, off). A workspace is its state and its name, lined up under the machine's name (the outline's own 12-point indent is taken back), semibold while shown, and a
second line, in the accent colour while shown. Every row has the same room above and below (`SidebarSpacing`), so one-line and
two-line rows sit evenly. State colours are herdr's in the system's colours: green idle, orange working, red waiting, teal done.

What it shows is chosen in Settings → General → Sidebar (`SidebarSettingsSection`, kept with `@AppStorage`): the default second line,
the status style (the system's dots, herdr's own characters, or the system's icons), the font (system or monospaced), and whether a
machine's connection is said in words. **Each machine can choose its own second line** on its page in Settings → Machines, kept with
the host (`Host.sidebarDetail`, `nil` for the default). The fleet copies it into the machine's snapshot as it does the name, so changing
it reconnects nothing, and a value from a later version decodes as the default. The choices: git branch, the last parts of the
directory, the full path, the agent and what it is doing, the pane's title, or nothing. herdr's API has no branch (`WorkspaceInfo` has
label, status, tokens and worktree), so `MachineRuntime.gitBranches` asks the machine, one exec for every directory of its workspaces,
while a machine shows branches, again when the directories change and every 15 seconds. The directory is the shown pane's program's
(`foreground_cwd`, else `cwd`). The script only reports directories it was given, which `LoginShellTests` runs through every shell.

On a Mac the list is a source list of small rows, a machine a `DisclosureGroup`; on iOS its chevron animates. **Hover is drawn where
the selection is**: as the row's `listRowBackground`, which spans the row view exactly at every level of the outline, 10 points in from
each side with corners of 8, full height, which is where macOS 26 draws a selected row, measured by drawing a selected row view's
`drawSelection(in:)` into a bitmap. The list has no header: on iOS Settings and the search are in its navigation bar, and machines are added in Settings.

**A Mac's columns are the app's own, not the system's split view** (`SidebarSplit`, DesignSystem). On macOS 26 `NavigationSplitView` floats
its sidebar as a panel of glass, inset from the window with rounded corners, and nothing turns that off; under a header running across
the window the two did not meet. So on a Mac the sidebar is flat against the window's leading edge, from right under the header line to
the bottom, in the terminal's colour, a hairline beside it; its edge drags it between 200 and 420 points (kept in `window.sidebarWidth`),
and the header's sidebar button or View › Toggle Sidebar (⌃⌘S, `AppGraph.sidebarShown`) hides it. The button sits after the traffic
lights, with room after it up to the sidebar's edge, so that the tabs start where the terminals do: a toolbar's items take the
environment of the view the toolbar is on, outside the columns, so it reads the width where it is kept. iOS keeps the system's split
view, which becomes a stack on a phone. (Three other layouts, tabs in the sidebar, terminal first with a sliding sidebar, and tabs in a
bar under the terminal, were tried as a setting and removed at the owner's choice.) The toolbar lays its items side by side from the
start: a `ToolbarSpacer(.flexible)` between the tabs and Files puts Files and More at the end of the line (macOS 26; before it, the tabs'
computed width fills the line). The Mac `workspace` scenario checks the sidebar's place, the tabs starting at its edge and spreading out
with room, More at the end of the line, and the sidebar's button pressed to hide it and bring it back.

**The Files panel on a Mac is the app's own column too** (`TrailingPanel`): flat, in the terminal's colour, a dragging edge (260 to 560
points, `window.panelWidth`). Three things were learned on the way, each measured in the app:

- The system's inspector column on macOS 26 is a panel of glass, and the window stopped for 250 to 450 ms on every opening: sampled,
  the main thread waited in `RBLayer display` → `SharedSurfaceGroup::wait_for_allocations` → `CAContext waitForCommitId`, for the window
  server to make the glass's surfaces.
- Made anew on each opening, its parts came in one after another as they were built and loaded, the path bar first, and it looked as if
  it was falling apart. It is made on the first opening and kept, at its own width, and comes out whole. The first opening, and the first on another
  machine, also wait for its folder (`FileBrowserModel.hasSomethingToShow`), half a second at most, before it comes out: built at once
  but shown at once, its header and path were there a moment before the list under them.
- **Animate a place, never a size.** Animating its width resized the terminals on every frame, which redraw at once (libghostty's
  `waitUntilCompleted`), and had the window server make new surfaces for every frame's size: up to 370 ms of stalls. It slides in over
  the terminals, and only then do they make room, once, behind it; going, they take the room back first, behind it, and it slides out.

The `workspace` scenario holds all of it: frame by frame as it comes out the first time, the panel is one piece of one size moving in, its path bar with it
and its list under them in every frame; opened and closed three times through the header's button, the middle of the main thread's longest gaps stays under 200 ms (seen: 12
to 108 ms in and about 12 out on a quiet Mac, up to 173 on one in use; the glass column was 250 to 450 on every opening). A frame measured for a check is measured inside the slide, where the panel is drawn.

**The sidebar's button stays put.** It is an item of its own, of a fixed width; the room up to the sidebar's edge belongs to the tabs'
item. With that room in the button's item, the toolbar placed the item anew as the sidebar came and went, and the button rocked from
side to side. The scenario follows it frame by frame while the sidebar goes.

**A Mac's sidebar draws its own selection** (`nyaSidebarRow`): a quiet grey, chosen by a press, the same whatever has the keyboard. The
list's own was blue while the list had the keyboard and grey once something else did, and choosing a workspace gives the keyboard to its
terminal at once, so every press flashed blue and went grey. The list has no selection of its own on a Mac, so the arrow keys no longer
move through it; ⌘[ and ⌘] and ⌘1 to ⌘9 go between workspaces. iOS's list still selects, which is how a phone's stack goes on. The sidebar's
button has no glass behind it (macOS 26 drew one capsule over the button and the room after it), and the column and its foot are the
terminal's colour, the list's own grey turned off.

**The tabs do not ask the toolbar for more room than it has.** Their width shrinks at once and grows only once the window has settled,
and gives way the moment the sidebar is shown, whose room in the header comes before the column narrows: asked for too much, the toolbar
moved the tabs into its overflow, and after a sidebar toggle they were gone until a few more presses. The `workspace` scenario toggles the
sidebar with its button and checks the tabs are on screen each way. The width is kept by `WorkspaceDetailRoot` (`HeaderTabsRoom`), not by
each workspace's view: one made anew on going to another workspace or machine started at 80 points and waited out the delay to grow, so
the tabs were squeezed for a moment on every switch. The scenario goes between two workspaces with tabs by their rows and checks the
tabs' width frame by frame.

**A workspace with one tab has no line of tabs on a Mac.** The toolbar is clear (`nyaTerminalToolbarBackground(shown: false)`) and
the terminal goes up under it to the window's top (`ignoresSafeArea(.top)`), with the traffic lights, the sidebar's button, and Files
and More over it, these two on the system's glass to be seen over text. New Tab is in More, and ⌘T. A notice for a machine that is not
well keeps the panes below the toolbar. The top band of the terminal belongs to the title bar, as the band of a hidden title bar does
(below): a press there moves the window rather than reaching the terminal.

**Closing a tab on a Mac.** A tab shows its close button at its start under the pointer, and the File menu's ⌘W closes the current tab
(`CloseCommands`, in place of the system's Close), both through the same confirmation as the More menu's. In any other window, as
Settings, ⌘W closes that window; ⇧⌘W closes the window in front.

**One line of chrome on a Mac: the compact toolbar, as iTerm2's Minimal theme.** The window's toolbar is `.unifiedCompact` without a
title, 40 points with the traffic lights in it, the lowest a toolbar goes. A workspace's header is in it (`WorkspaceHeaderToolbar`):
flat tabs and the new-tab plus beside the traffic lights, Files and More at the end, on the terminal's colour
(`Palette.terminalBackground`), and on macOS 26 without the glass the system puts behind each item. The sidebar's button is the app's
own (`SidebarToggle`), at a fixed place beside the traffic lights, and the View menu has Toggle Sidebar (⌃⌘S). Three tries before it, each run and measured in the app:

- `.toolbar(.hidden, for: .windowToolbar)` hides the toolbar by making the title bar's view transparent, **and the traffic lights in
  it**: the close button went missing.
- A header drawn by hand in a hidden title bar's band (`.hiddenTitleBar`, 32 points) looked right and **could not be pressed**. AppKit
  keeps presses in that band for the title bar: the window's hit test found the SwiftUI view, and still no button fired, with or without
  `isMovable`; the same header just below the band worked. The first version also had an `NSView` behind it for dragging the window,
  which AppKit's hit test prefers to SwiftUI's controls in front of it.
- **An availability check inside a toolbar's builder does not link in Release** for macOS 14 (`buildLimitedAvailability` of
  `ToolbarContent` has no opaque type descriptor there). The macOS 26 variant is a type of its own, chosen in a view builder.

The Mac `workspace` scenario holds it: with two tabs one line of chrome of at most 44 points, with one tab none, the traffic lights visible up their whole view hierarchy,
and the header's Files button and plus **pressed** where a person would press them, through the window's hit testing. Controls are found
by `nyaRecordsFrame` (Debug only: a measuring view that refuses every hit, in window coordinates, so toolbar items are found too), since
SwiftUI builds no accessibility tree in the app without an accessibility client. A control tracks a press until its release comes from
the queue, so the release is queued before the press is sent. The machine page has New Workspace and Files in its row of actions. iOS
keeps its navigation bar.

**⌘K** groups what it finds under Workspaces, Panes and Machines, in that order, a title starting with what was typed first in each. It
keeps its size whatever it finds, so typing never makes it jump, and finding nothing is a quiet line where the results were.

**herdr update.** The machine's page and its menu have Update herdr…, which asks first, then runs `herdr update` with the binary the
machine has (`MachineRuntime.updateHerdr`, one server command at a time, bounded at 300 s). Not `--handoff`, which hands off the default
session's server whatever session the machine uses. The script adds the exit status as its last line, since an exec's own does not come
back through the link. After it, the binary is asked its version: newer than the running server, the restart's confirmation comes up,
saying which version it would start; the same, an alert says it is the latest. Tests use the fake server only: a real `herdr update`
would replace the binary, and a fixture's `herdr` is a symlink to the owner's.

**Adding a machine is one sheet from the main window**: the host form, with its own key generation and connection test, where the host
key is accepted, then Save, after which the window shows the new machine. `HostsModel` presents on a `HostsSurface`, `.window` or
`.settings`, because a sheet bound to the same model in two windows would show in both.

**Settings** (`SettingsView`) is one layout on both platforms, as the Settings app has it: a sidebar of pages that always shows
(Machines, Keys; Terminal, Sidebar, iCloud; About), each with its icon on a tile of colour, and the chosen page beside it. On a Mac it is
the Settings window, laid out as System Settings; on iOS a sheet, whose columns are a stack on a phone. Machines and Keys are a grouped
list each. On iOS add is in the navigation bar, and a row pushes its item's page onto the same column, with a back button, and that
stack's path is Settings' selection. On a Mac the toolbar holds the title and a back button that is always there, greyed out on a
list, and nothing else: add is a button under the list, and an item's page takes the list's place rather than being pushed. A toolbar
item on two pages, and a push, each changed the toolbar's height or the window's, and moved the sidebar under the pointer (scenario
`settings` checks this). The window has a unified toolbar and a size a person sets (`.windowResizability(.contentMinSize)`), never the
content's ideal, which differs by page. A Mac's item pages have their actions (Edit, Delete, Rename) as buttons at the foot of the form,
iOS's in the navigation bar. Removing asks first. Settings has **its own `SelectionStore`**,
`AppGraph.settings`, so choosing a host there never changes what the main window shows. `AppGraph.settingsRequests` asks each shell to
open it: `openSettings` on a Mac, a sheet on iOS, which starts at its list each time it opens. Menus that act on a host act on Settings'
host, else the main window's machine, and open Settings, where the answer shows.

**Files** is `FilesPanelState` in the main `SelectionStore`: where it is open, and the latest ask to start somewhere (`FilesRequest`).
Open or not is each tab's own (`FilesPlace`: a tab, or a machine's page, which has none), as a browser's tab keeps its own sidebar;
with one panel for the window, opening it in one tab resized the terminals of every other the next time it was shown. Which tab is
shown only `WorkspaceModel` knows, so the store asks it (`placeOfFiles`) as it is read, in the body: a tab chosen has its panel in
the same update. `TrailingPanel` takes the place, and going to another shows the panel as that place has it at once, with no slide and
no animation the change came with, so that the terminals there are laid out once, at their own width (the `workspace` scenario
counts their sizes: `gridChanges`). Opening and closing within a tab still slide. Where it is is each tab's own too: `FilesHub` keeps a
browser for each place, and the panel is made anew for each (`.id(place)`), so a tab come back to has its browser where it was left,
its folder listed already, and follows nothing on the way. Its pane's directory starts a browser the first time only; after that the
pane's directory changing, a link or a pane's Files Here move it, as before. A link or a followed path is for the browser of the place
it was asked at (`FilesRequest.place`). Tabs closed and machines removed take their browsers and their open state with them
(`forgetGoneFilesPlaces`), but not on a stale machine's word. It shows
the selected machine's files, so it has no machine of its own, and is not shown where no machine is selected, such as when nothing is. A link or a pane's Files Here
starts it at a path; otherwise it follows the selected pane's directory as the server reports it (`foreground_cwd`, else `cwd`). A path
followed in a terminal sends the browser itself (`FilesRequest.isFollowed`), and `start(at:)` does nothing while that is on its way: the
⌘-click that followed it in another pane selected that pane too, and its directory came next. The
browser has its own chrome instead of a navigation stack and toolbar, so that as a column it adds nothing to the window's toolbar. On
iOS a one-line header, the machine's name and a menu of what can be done; a Mac's panel starts with its path bar, as the machine is in
the sidebar already, and the menu is the list's own, a right click on its empty part, as the Finder's (`fillBackground`). The path bar
(`FilePathBar`) lights each item under the pointer and darkens it as it is pressed, one light for the whole bar so that an item made
anew under the pointer keeps none, and lays its crumbs out from the end (`CrumbsLayout`): the folder shown, as many parents as fit,
and before them a menu of the whole path. It used to scroll, and showed the path from its start, the folder itself cut at the edge. On an iPhone it is a sheet, because a column beside a terminal does not fit a phone, and a push would take the terminal off
screen when the point of the panel is having both. That sheet is the window root's own, not `.inspector`'s compact form: an inspector
presents from the detail column, and a link on a cold start pushed that column and asked for the sheet in the same update, and the sheet
never came (`testF5ColdStartLink`). A swipe on its list scrolls the list rather than resizing the sheet (`testF6SwipeDeleteKeepsPlace`).

**Routes.** `SelectionStore.show(_:)` sends each route where it lives now: `.files` opens the panel and keeps the current route if it is
on that machine, else goes to the machine; `.host`, `.key` and `.preferences` go to Settings through `onSettingsRoute`. Links,
confirmed links and the feature models use it. A route of those kinds set directly is redirected by `AppRootView`
(`AppRoute.livesElsewhere`).

**Workspace.** No title is drawn (`nyaChromelessTitle`, `toolbar(removing: .title)` on macOS 15 and later). On a Mac the tabs are flat
labels in the header (`HeaderTabs`), sharing the room between the sidebar and the buttons, each up to 320 points; on an iPad they are a
segmented `Picker` (`TabPicker`), the system's control for switching views in a toolbar, with a plain plus beside it; on a phone the
title's menu (see "The phone"). A tab herdr named with a number shows its selected pane's
title instead, since "1" and "2" say nothing. A tab's actions are in the More menu and on the keyboard. The window's toolbar is
`.unifiedCompact` without a title, the shortest a Mac has. A pane alone in its tab
has no header, outline or padding, and its actions are in the toolbar's More menu under Pane. Beside other panes it has a slim header.
A machine that is not well still gets its notice above the panes.

**Files: a table on a Mac, a list on iOS.** On a Mac the files are a `Table`, as the Finder's list view: a click selects, a double
click or Return opens (`contextMenu(forSelectionType:primaryAction:)`), the columns sort from their header, Kind and Permissions can be
shown from its menu, and icons are the Finder's own (`NSWorkspace.icon(for:)` by the type the name says). The rows had a double tap
gesture each, which took every single click for itself, so nothing was ever selected and the list never had the keyboard, which is why
Space did nothing. On iOS a list as the Files app's, a tap opens and a swipe acts, with a symbol per kind. Above both, a path bar: up,
home, then each folder down to here. Space shows the selected file in the system's Quick Look and closes it again; Escape stops it; moving
the selection while it is up looks at the next file, and a file left behind stops coming down. A file is fetched whole first
(`FileQuickLook`), into a cache private to the app, one at a time, at most 64 MiB, with progress and Cancel under the list, and removed
when the preview closes. The text and image preview stops reading at the next chunk when its sheet closes. On a Mac the shared
`QLPreviewPanel` is driven directly (`nyaQuickLook`): SwiftUI's `quickLookPreview` left the panel up when the app cleared its binding, so
Space could not close it. On iOS it is `quickLookPreview`, from a row's menu or swipe.

**Reload and restart, for after herdr on a machine was updated.**

- A host whose connection settings change gets a new runtime that also goes on counting from the old one's online count, without
  its session, which may be another: counting from 0 again reached the very count a pane was waiting to see pass, and it waited for ever.
- **Reload** (the machine's menu, its page, ⌥⌘R) gives the machine a new runtime: a new link, discovery again (a new binary path), `ping`
  (a new version), subscriptions and a resync. The last session stays on screen, stale, until the first snapshot, and the online count goes
  on from the old runtime's (`MachineRuntime(continuing:)`), so a pane waiting for "back online" cannot miss it. Terminals attach again.
- **Restart herdr Server…** asks first, saying that programs keep running, then runs `server live-handoff --import-exe` with the binary
  the machine has now, and reloads. Its exit status says nothing, so it is judged by "live handoff complete".
- The machine's page asks the binary its version once per connection (`herdr --version`). When it is newer than the running server's, as
  on the owner's Mac (0.9.3 installed, 0.9.1 running), a notice says so and offers the restart.
- Run end to end: `reloadAndRestartAfterAnUpdate` starts a fixture's server on 0.9.1, points its `herdr` at 0.9.3 and restarts through
  the fleet: the server answers 0.9.3, the pane is live again, and the same `cat` echoes. On `lyn`, the same in `nyatest` only, onto its
  0.9.0. The Mac walkthrough presses Reload Machine and the page's Restart on an SSH and a Local machine.

**Two races found on the way.** A pane waiting for its machine after "server is shutting down" waited for an online count after the one
the hub knew when the stream's end was read. A Local machine's server stopped and started in milliseconds, the hub had seen the new count
already, and the pane waited for one more that never came. It now waits for a count after the one its attach started in
(`aComebackSeenBeforeTheEndIsNotWaitedForAgain`, which fails without the fix). And the automation's synthetic keys were sent from a task,
so `NSApp.currentEvent` was whatever real event came last; libghostty compares the two for a control key, and Control-C went nowhere now
and then while a person used the Mac. Keys are now posted to the event queue, as a keyboard's are.

**SwiftUI traps found by running it:**

- A container with one child takes that child's identifier over, **with or without `.accessibilityElement(children: .contain)`**. With
  the tab strip gone, `workspace.detail` on the panes' container hid `tab.paneList` on an iPhone and `pane.cell.<id>` on an iPad.
  `workspace.detail` is now on the toolbar's tab bar, which has several children, and `PaneList` contains itself. A pane alone in its
  tab has no cell around its surface for the same reason, so it is found by `pane.surface.<id>`; `pane.cell.<id>` is there beside others.
- **A pane's view can be made twice, the new one before the old one goes.** Observed on the Mac when a workspace opens: two containers
  for the same surface 23 ms apart, then the first dismantled. Which modifier causes it is not established (it began with this
  restructure's layout, with `.inspector` the likeliest). Two things broke on it. The hub counted the old view's `onDisappear` after the
  new one's `onAppear` and parked a pane that was on screen; it now counts the views of each pane (`aReplacementViewKeepsThePaneOnScreen`).
  And `PlatformViewHost` let the old container take the surface back on its last update, so the dismantle left it in no window, with no
  size, never live: now the newest container holds it, an older one never takes it back, and when the holder goes the view goes to the
  newest one left. Moving a view also keeps the keyboard on it, since closing a split re-hosts the pane left over.
- **A container asked to show another view.** An iPhone's pane screen going from pane A to pane B (a notification, ⌘K) is the same
  SwiftUI view with another value, so `PlatformViewHost` was updated with B's surface for A's container, ignored it as not its view, and
  left A's surface there, with the keyboard, under B's header; B stayed parked and A kept its claim on a stream. Now a container keeps which
  view it hosts, and a different one is let go of and the new one adopted, and `PaneScreen` and `TerminalPaneView` are identified by
  their pane (`.id`), so the hub sees one view disappear and the other appear (`PaneViewIdentityTests`, `testT7PaneToPaneShowsTheOtherSurface`).
- **iOS shows only the first item of a `.principal` `ToolbarItemGroup`.** The new-tab plus beside the segmented tabs went missing on both
  devices; they are one item now, side by side.
- A toolbar squeezes a `.principal` item to a few letters ("se…tab"). The tab bar is given its width (`tabsWidth`, measured from the
  detail column), with each tab capped at 320 points.
- macOS puts a window back at the size it last had, which an earlier scripted run or a person left. The `terminal` scenario resizes to
  1300 by 900 and saw no change when it was already that size. `MacAutomationSurface.prepare` starts every run at 1040 by 760.
- On iOS a sheet is modal for accessibility, so nothing under it is found. On an iPad the Files panel is a column, not a sheet, so tests
  scroll `files.list` for a file's row rather than the first list.


### The phone, after use on a device

The owner installed the iOS build on a phone and asked for six things. What was done:

- **A workspace opens at its terminal.** The row went to a list of the tab's panes and a second tap opened one: a level too many,
  and a list for what is mostly one pane. `.workspace` on a compact width is now `PaneScreen` for the current tab's current pane
  (`WorkspaceDetailRoot.shownPane`), identified by the pane, so another pane is another view (see "A container asked to show another
  view"). `PaneList` is gone, and so is the up button: the system's back button goes to the list. An iPad keeps its layout.
- **Tabs in the title's menu, as a folder in the Files app.** A segmented control cannot hold a phone's tabs. The title is the tab's
  name (the pane's, when its tab has more than one), the workspace under it on iOS 26 (`navigationSubtitle`), and
  `toolbarTitleMenu` lists the tabs, the tab's panes when there are several, and New Tab (`PaneTitleMenu`). Each is a `Toggle`, which a
  menu draws with a check. SwiftUI passes no identifiers into a title's menu (seen on iOS 26: its items are bare buttons, the shown
  one `Selected`), so tests tell tabs from panes by the Panes header between them (`titleMenuChoices`).
- **One "…" menu instead of the folder button and the pane's header.** `PhonePaneMenu`: Files; Split Right, Split Down and New Tab;
  Pane, Tab and Workspace as submenus of their own actions; Close Pane last. The slim header of buttons above the terminal is gone on a
  phone. Equatable for the reason `WorkspaceMoreMenu` is, and **not on the pane's title**, which it does not show: a shell or an
  agent changes the title all the time, each change rebuilt the open menu, and a tap on a submenu then went nowhere (seen in
  `testW1WorkspaceFlows`). Close Pane reads the pane as it is when tapped. The title's menu is built from `PaneTitleChoices`, what
  it shows and nothing else, and is Equatable on it, so that a snapshot changes neither menu unless what it shows changed.
  **Not established:** with both of those, a first tap on a submenu still went nowhere now and then in `testW1WorkspaceFlows`, each
  time right after the name sheet closed and the keyboard came back to the terminal (3 of 7 runs, at Move Left or the workspace's
  Close). The menu was back at its top level, and a tap two seconds later opened the submenu every time. The test taps once more
  then, and says so in its log (`SUBMENU-MISSED`). Not seen by hand on a phone.
- **The list is a plain list** (`nyaTreeList`, `nyaTreeRow`): no cards, no separators, 12 points at the edge, rows of 40, a gap
  above each machine, and workspaces in by the chevron's width (24) rather than a whole touch target (48). The chevron keeps a
  finger's room through its content shape. The title is inline. Settings is at the bar's start, the search at its end; the gear under
  the list and the header with its plus are gone. A machine is added in Settings → Machines; the list's own button stays only while
  there are no machines, as the way to start.
- **The machine page's actions are rows on iOS**, one per line in a section of their own. Side by side, four of them broke into
  each other's words on a phone. A notice's buttons go one under the other when they do not fit (`ViewThatFits`).
- **The Files sheet has room under its grabber**, and its title is larger. A preview of text is code: a line number per line and
  colours by the file's name (`SyntaxHighlighter`, one pass off the main thread, up to 512 KiB coloured, plain beyond), wrapping
  on a phone and running on to the side on a Mac, which the preview's menu changes, with Copy All and Quick Look there too.
  An image can be pinched and moved. Documents, PDFs, audio and video open in Quick Look at once
  (`FilePreviewModel.isForQuickLook`); what the preview cannot show offers Quick Look.
- **The accessory bar.** On iOS 26 libghostty floats its 52-point capsule at the top of a 60-point bar, and the paste button was
  centred on the bar, 4 points below the keys. It is now a circle of the same glass, centred on the capsule. libghostty has no
  setting for its keys' size; `TerminalBarKeys` finds its round buttons in their stack and draws them at 31 points, 6 apart, instead
  of 36 and 8, and changes nothing it does not find.

#### Light or dark, as an agent in a pane sees it

**This client cannot tell herdr its colours, and herdr answers for them.** Read in herdr's source (master, and the same in 0.9.0,
0.9.3 and 0.9.5): the server is the terminal emulator the program talks to, and it answers OSC 10 and 11 (foreground and background)
from the *host terminal theme* (`default_color_query_response`, `src/pane/terminal.rs`), and the colour scheme report
(`CSI ? 996 n`, mode 2031) from the host appearance. Both come only from a herdr TUI client: it asks its own terminal, sends
`ClientShellHostTheme` over its bincode protocol, and the server applies it only while that client is in the foreground
(`src/server/headless.rs`). When no TUI is attached, the last one's theme stays; when none has attached since the server started,
OSC 10, 11 and 996 get no answer at all, and agents guess, usually dark. `terminal session control`'s commands are only input,
resize, scroll, mouse and release, and the socket API has no method for colours. `[theme]` in herdr's config colours herdr's own UI,
not the panes. Panes get `COLORTERM`, `TERM_PROGRAM=herdr`, and no `COLORFGBG`.

So what an agent sees depends on whichever desktop terminal last ran herdr's TUI on that server, not on the phone's appearance. Nothing
on this side changes that. The ways out: a control command in herdr that sets a controller's appearance and colours (the server's
plumbing exists, `ClientHostThemeUpdate`), to be asked for upstream; or, per machine, setting the agent's own theme, or the shell's
default colours with OSC 10 and 11 before the agent starts, which herdr then answers with (and which also changes how the pane looks
from a desktop). Running the TUI over a PTY to answer its questions would set every pane's theme for every client, and was not done.

### Flaky tests, from `check.sh --no-apps`

| Test | What was found | Done |
| --- | --- | --- |
| A test process killed by SIGPIPE, 1.4 s in | The only writes in the test bundle to a pipe or socket without `SO_NOSIGPIPE` or `F_SETNOSIGPIPE` were `BoundedProcess.run`'s, to a child's standard input (two copies). `MiniSSHServer` runs its commands through it, and a key-install script that refuses its input exits before reading. Found by reading every writer, not reproduced | `F_SETNOSIGPIPE` on that pipe; `aChildThatIgnoresItsInputIsAnErrorAndNotASignal` writes 1 MiB to a child that exits |
| 131 `sshd`s left by that crash | A crashed process runs no teardown, and nothing else ended them | Each fixture `sshd` in a group of its own, ended by a watchdog when the test process goes (`aFixtureEndsWhenItsTestProcessDoes`) |
| `connectionsLeaveNoThreadsOrSockets`, descriptors 53 to 126 | It counted every descriptor of the process, while other suites ran beside it | It checks what each connection owns: its socket by the fixture's port, as before, and its wake pipe by its `Waker` being gone, which closes both ends. A first try matched descriptors by inode, which pipes and sockets do not have on macOS (all 0), and failed on reused numbers |
| `blackHoledPeerIsDetectedWithinTheBound`, `aDeadSetReconnectsOnTheNextCallAndReadsHomeAgain`, `pasteAFileAndAnImage`, and in this phase `aPasswordGoesThroughTheProbeAndARunningMachine` | Each failed connecting, not at what it tests: "Unable to exchange encryption keys" during the handshake (twice, once against the in-process `MiniSSHServer`, so not `sshd`'s doing), `.timedOut("authentication")` after 121 s, and a machine left `connecting` past 60 s. Alone they passed 20 of 20, 10 of 10 and 3 of 3. Only under the full parallel run. The cause is not established | `NYA_SSHD_LOG_DIR` keeps every fixture's `sshd` log, so the next one shows the server's side |
| `theWholeScenarioOnALocalServer`, once in this phase | After the runtime's Start Server exec ended normally (exit 0, per the kept `sshd` log), no herdr socket appeared within 45 s, and the machine stayed `serverNotRunning`. The same family as `pasteAFileAndAnImage`. The cause is not established | Recorded, with the `sshd` log kept by `NYA_SSHD_LOG_DIR` |
| `oneRequestAndAReplyAndEndOfFile` (`LocalStreamTests`), once in this phase | The client did not read "pong\n" sent just before the server closed. The reader hands over buffered bytes before it reports the end, so a hang-up does not overtake data there. The cause is not established | Recorded |
| **All of the "not established" rows above**, and after the review `manySmallCommandsInARow` ("public key authentication: the connection was lost"), `hostKeyIsTrustedOnFirstUseThenPinned` and `aDeadSetReconnectsOnTheNextCallAndReadsHomeAgain` ("Failed getting banner"), `socketsDoNotCountAgainstMaxSessions` (a read came back empty), `.timedOut("authentication")` after 121 s, and a run that hung | **Cause: a test closed other tests' descriptors.** `noDescriptorIsInherited` (`LocalStreamTests`) made a descriptor that is not close-on-exec with `dup2(open("/dev/null"), 77)`. `dup2` closes whatever is at 77 first, and with every suite in one process 77 was often another test's SSH socket, its engine's wake pipe or a Unix socket; then it put `/dev/null` there, and at its end closed 77 again. A socket turned into `/dev/null` reads as an end (no banner, a lost connection, an empty read) and swallows writes: the fixture's `sshd` log showed `SERVICE_ACCEPT` sent and no `USERAUTH_REQUEST` ever received, since it went to `/dev/null`. A wake pipe turned into `/dev/null` left the engine to its 60 s poll, so a timeout of 20 s answered at 121 s. Not reproduced with CPU load (`yes`, 36 filtered and 4 full runs) or beside an `xcodebuild` (3 runs); three full runs at once failed in 5 of 6 runs. Found with a `DYLD_INSERT_LIBRARIES` library interposing `close`: every `EBADF` was on descriptor 77, the victim's own close (`Waker.deinit` in `SSHConnection.connect`'s failure path, `ServerThreads`), see `docs/TESTING.md`. Nothing in the product: the engine read what its socket held | The test takes a free number at 200 or above (`fcntl(F_DUPFD, 200)`). Also fixed on the way: `ServerThreads.stop` could write to its stop pipe after the accept loop closed it, `Socks5TestServer.stop` shut down descriptors after unlocking, and `LocalReader` and `LocalWriter(resuming:)` closed their descriptor in a failing init that their `deinit` closed again. After: three full runs beside a clean `xcodebuild`, as when it was first seen, passed 3 of 3; three full runs at once, 9 runs, had no failure of these kinds and no `EBADF`. What still failed there, at three times the load `check.sh` makes, were assertions on time and pacing (`aFastWriterIsPacedByASlowConsumer`, `closeEndsAProcessThatIgnoresStandardInput`'s 3 s, slot tests), which failed the same way before |
| `pipesAreAllOrNothing`, November, twice | It asked closed descriptor numbers with `fcntl`, and another test had the number a moment later. Rewritten to watch the pipes, it failed again: a child another test spawns in the gap between `pipe()` and close-on-exec (macOS has no `pipe2`) holds the ends open | `makePipes` takes the close function, and the test checks which descriptors were closed. It fails with the closing taken out |

## Decisions from iCloud sync

Asked for by the owner in November: near real time, CloudKit with `CKSyncEngine` (A), and keys and passwords end-to-end
encrypted in the same records (S1). A machine can be kept on one device, and each device decides whether to connect. Keys and
passwords first synced only behind a switch, off by default; it was removed at the owner's choice (November 5), so with iCloud on
everything a synced machine needs goes with it. See "No half a machine" below.

**What goes where.**

| Data | Where | Shared |
| --- | --- | --- |
| Machines | CloudKit private database, zone `Machines`, one `Machine` record each | Yes, except whether a device connects (`enabled`) and `scope` |
| Keys | One `Key` record each: the metadata and the private part | Yes |
| Accepted host keys | One `KnownHost` record per address and port that a synced machine connects to | Yes |
| Machine passwords | In the machine's record | Yes |
| Sidebar style, Option key, paste warning | `NSUbiquitousKeyValueStore` (`SyncedPreferences`) | Yes |
| Font size, column widths, iCloud on or off | This device | No |
| The Local machine, and machines only on this device | This device | No |

Every field of a record is in `encryptedValues`: CloudKit sees record names and types only. Record names come from ids,
and a host key's from its address and port in base64url (`SyncItem.recordName`). Each record has a `format`, and one of a
later format is left alone.

**`SyncCoordinator`** (an actor) always follows local changes, from `HostCatalog.changes()` and `ObservedSecretStore`, and
stamps each item with the time it changed (`cloud-sync.json`). While sync is off, changes wait in that journal. A
transport is there only while sync is on. It asks the coordinator for a record's content only when sending it, so what goes
is what is current.

- **The later change wins.** A record from the server older than this device's stamp is answered by sending this
  device's again. An item with no stamp predates the sync, so whatever the server has wins on a device's first sync.
- **A deletion wins over any edit of a machine.** That is what makes "only on this device" take a machine off the other
  devices: turning it on deletes the record, and a device that edited it meanwhile gets the deletion, or, if it saves
  first, `unknownItem`, which also deletes. A record arriving for a machine that is only on this device here is answered
  with a deletion again.
- **A missing secret never deletes one.** Every device keeps what it has. A key whose private part never arrived is not
  made up, unless this device has the same key under another id (same fingerprint), whose private part it is.
- **No half a machine.** The switch let a record go up without its secret, and one sent so stayed so: another device took
  the key as a name, or dropped it, and its machine said the key was missing (the owner's `mb3` on the phone, which the Mac
  had). Now: a record taken, or one's own coming back, that lacks a private part or password this device holds goes up again
  with it (`lacksWhatIsHere`), so whichever device has a secret puts it back for the others, as after an edit from a device
  without the password. And once on each device, on the first connection of the version without the switch, every record
  in iCloud is read again (`fetchEverything`, through the database since the engine fetches only changes), which finds the
  old ones no fetch would bring again; only those go up again, so an edit made elsewhere meanwhile is not overwritten by a
  copy stamped anew. A device without a password never sends one it lacks, and the one that has it fills it in again.
- **A record that could not be written is read again.** A phone's keychain (`WhenUnlockedThisDeviceOnly`) refuses reads and
  writes while it is locked, and a sync in the background after a push came then: a key's restore threw, which was taken as
  nothing to take, and the record, unchanged, never came again. This, more than the switch, is what kept `mb3` from the
  owner's phone: the Mac's check found the record in iCloud whole. Now a write that fails (`Applied.failed`, as opposed to
  `.notTaken`) leaves the record unstamped, a machine whose password could not be written untaken, and marks everything for
  reading again on the next connection or sync (`checkEverythingIfNeeded`), which the app does on foreground, unlocked.
- **A deleted key takes its copies with it.** Copies let go of for a key with the same fingerprint stay in iCloud while it
  is kept (see the keys' merge); deleting the kept key deletes them there too, or a device new to the account took one as a
  key nobody had anymore.
- **Settings go up only when a person changes one.** A new device has not downloaded the account's key-value store yet,
  and its defaults must not replace the account's.
- **No echo.** What comes from iCloud is written to the catalog as `.remote` and to the store underneath the observed
  one, so neither is reported as a local change.
- **Host keys follow synced machines.** A host key goes up only for an address and port a synced machine connects to, and
  a deletion from iCloud does not forget one that a machine only on this device still needs. One that arrives is trusted
  as it comes, a changed one too, with no prompt on this device: the prompt was on the device that accepted it. So the
  iCloud account is part of what host keys rest on, as it is for the secrets it holds.
- **The order of machines is a position in each machine's record** (`SortKey`, fractional indexing). A move gives the moved
  machine a key between its new neighbours' and changes nothing else, so it syncs as an edit of that machine, and the later
  edit wins as for any other. A key is a place in an order every device shares, not "after that machine", so a machine only on
  one device, or not yet on another, leaves the others in the same order everywhere; equal keys go by id. An edit never
  changes a position (`HostCatalog.upsert`), a record from a version before positions keeps this device's, and a list from
  before them gets keys at load, which the sync sends when it starts (`takePlacedAtLoad`).
- **Account changes keep what is on the device.** Signing in or switching uploads it all to the account; signing out stops.
  A zone deleted on the server (from settings, or an encryption reset) is made again and everything goes up again: to take
  machines out of iCloud, turn sync off first.

**`CloudKitTransport`** wraps `CKSyncEngine`, which subscribes to pushes, fetches, batches, and retries what is passing.
It keeps the engine's state and each record's system fields in `cloud-engine.json`, so a save names the version it
replaces. A change is sent 0.8 seconds after the last one, rather than when the engine would get to it, and the app syncs
on foreground and wake, as pushes can be missed. `InMemoryCloudServer` and `InMemoryCloudTransport` keep CloudKit's rules
(versions, a change log, deletions found by a later save) for `CloudSyncTests`, which run several devices against one
server.

**When iCloud is used at all** (`CloudGate`): a build signed with the iCloud entitlement, and never a scripted run with
`NYA_TEST_DATA_DIR`. CloudKit stops a process that touches it without the entitlement, and the check scripts build unsigned
or ad hoc. A Mac asks its own signature (`CodeSignature`, in `Vault` for its `#if os`); iOS cannot, and every iOS build
that runs is signed. Which CloudKit environment a build reaches is its signature's, not its configuration's: anything Xcode signs
for development, a local Release build too, uses Development, and only an exported TestFlight, App Store or Developer ID build uses
Production. The key-value store has no environments at all. So a Debug build on the owner's own account sees that account's machines,
and takes their secrets into its unencrypted development file. Try sync in a Debug build with a test Apple ID.

**Identifiers.** Both apps are `moe.lyn.nyaterminal`, the container `iCloud.moe.lyn.nyaterminal`, the key-value store
the team's `moe.lyn.nyaterminal`, signed automatically with team `69SRA4N9BH`.

## Native dependencies

**libssh2 1.11.1 has known vulnerabilities, and is still the newest upstream release.** `Vendor/patches/
libssh2-1.11.1/` holds Debian's backports (`libssh2 1.11.1-1+deb13u2`, pinned by `SHA256SUMS`), and the
build applies all of them. Checked on 2026-11-01 against the Debian and Ubuntu trackers. Recheck for new
ones, and drop the patches when a release contains them.

| CVE | What | Reaches this app |
| --- | --- | --- |
| CVE-2026-55200 | Out-of-bounds write in `ssh2_transport_read`, unchecked `packet_length`, reported RCE, public PoC | Yes, from a malicious server before auth |
| CVE-2026-66035 | Heap overflow on ETM decrypt | Yes, before auth |
| CVE-2026-66033 | Integer underflow in AES-GCM `ssh2_cipher_crypt` | Yes, before auth |
| CVE-2026-55199 | CPU exhaustion in the `SSH_MSG_EXT_INFO` handler | Yes, before auth |
| CVE-2026-66034 | Missing bounds check, out-of-bounds read and bad free | Patched, not traced to a path here |
| CVE-2026-66032 | Double free in `sftp_open` | Yes, authenticated server |
| CVE-2025-15661 | Out-of-bounds read in `sftp_symlink`, which `realPath` calls | Yes, authenticated server |
| CVE-2026-7598 | Integer overflow in `userauth_password` lengths | Needs huge local input |
| CVE-2026-58050, 58051 | publickey subsystem | No, that API is not used. Patched anyway |

The first four are why pinning the release alone is not enough. A connection attempt to a hostile address
is exposed before any host key check, so these were reachable on any host a user types in.

`scripts/build-native.sh` builds OpenSSL 3.5.9 (LTS) and libssh2 1.11.1 from hash-verified archives into
`Vendor/artifacts/{COpenSSL,CLibSSH2}.xcframework`: macOS arm64 and x86_64, iOS arm64, iOS simulator
arm64. Verified from Swift: Ed25519 key from memory with the public half derived, encrypted OpenSSH keys
with passphrase, `direct-streamlocal`, `zlib@openssh.com` against the system zlib, curve25519-sha256,
chacha20-poly1305, Ed25519 and ECDSA host keys, non-blocking `poll`, SOCKS5.

## libghostty

`GhosttyTerminal` from `libghostty-spm` is pinned to exactly `2.2.2026103001`. It builds and runs on
macOS and the iOS simulator; it also links for an iOS device. Xcode's MetalToolchain component was not
needed. The API `FeatureTerminal` uses:

```swift
let controller = TerminalController()                // one per app, injected; do not use `.shared`
let session = InMemoryTerminalSession(
    write: { data in /* terminal -> host: terminal.input */ },
    resize: { viewport in /* viewport.columns, .rows: terminal.resize */ }
)
let view = TerminalView(frame: rect)                 // AppTerminalView or UITerminalView
view.controller = controller
view.configuration = TerminalSurfaceOptions(backend: .inMemory(session))
// add to a window; the surface is built once attached
session.receive(frameBytes)                          // host -> terminal, queued, never blocks
session.waitForPendingOutput()                       // tests only
session.readViewportText()                           // tests only
session.setOutputBacklogHandler(highWater:lowWater:) { paused in } // backpressure
view.sendKey(_:)                                     // programmatic keys
```

The app uses the view form, not SwiftUI's `TerminalViewState`, since the surface has to outlive its view. The grid is derived from the view
size and reported through `resize`; `cellWidthPixels` and `cellHeightPixels` came back 0, so do not rely on them. See the M3 decisions for the theme.

## Key behaviors

**Connection.** One `MachineRuntime` actor per machine. States: `offline`, `connecting`, `syncing`,
`online`, `backoff`, and `attention` (auth failed, host key changed, herdr missing, incompatible).
Exponential backoff from 1 to 30 seconds with jitter. Network recovery, Mac wake and iOS foreground
retry immediately. On disconnect, keep the cached state dimmed and disable input until a fresh frame
arrives. One machine failing never affects another.

**libssh2.** A session is not safe for concurrent use. Each connection is owned by one actor or a
dedicated serial executor that runs non-blocking libssh2 with `poll` and pumps all its channels.
Callers see only `ByteStream`. `SocketDialer` has `Direct` and `Socks5` implementations and returns
a connected fd. A machine may hold several connections; see the M0 decisions.

**Keys.** In Release builds private keys live in the Keychain as this-device-only items and are passed with
`libssh2_userauth_publickey_frommemory`. They are never written to disk. Debug builds are the one exception, see
the M1b decisions. Host keys are compared by SHA-256 fingerprint.
An unknown or changed one moves the machine to `attention`, and only a person accepts a key, see the M1b and M2 decisions.

**Terminal.** Only one file in `FeatureTerminal` may import `GhosttyTerminal`, and everything else sees it through `TerminalRendering`.
`TerminalStream` exposes output, input, resize, scroll and mouse so its implementation can change.

## Maintainability rules

Enforced by `scripts/check.sh`, which must pass before a phase is done.

| Rule | Limit |
| --- | --- |
| File length | 400 lines |
| Type body | 250 lines |
| Function body | 50 lines |
| Type nesting | 2 levels |
| Statement nesting | 3 levels |
| Language mode | Swift 6, complete strict concurrency |
| `@unchecked Sendable` | Only in `SSHKit` and `LocalHostLink`, with a comment explaining why |
| `import CLibSSH2`, `COpenSSL` | Only in `SSHKit` and `Vault` |
| `import GhosttyTerminal` | One file in `FeatureTerminal` |
| `#if os(...)` | Only in `DesignSystem`, `Vault` and `Apps` |
| Singletons, global mutable state, an app-wide model | Not allowed. Inject from `AppComposition` |
| `try!`, `as!`, `fatalError` outside tests | Not allowed |

Tests generated limits may be relaxed for test fixtures only. `Spikes/` and `Tests/` are exempt from
these rules: spikes are throwaway evidence outside the root package. `scripts/test-boundaries.sh` plants
a violation of each rule and fails if it goes undetected.

## Testing

- `MachineRuntime` and `Fleet` on a backend that is not herdr: `BackendSeamTests`, on `FakeBackend`.
- herdr's endpoint protocol: `EndpointCodecTests` against bytes herdr's own types wrote and frames recorded over SSH,
  `EndpointVTEncoderTests` byte for byte against herdr's `BlitEncoder`, `EndpointViewerTests` for sizing, input and patches, and
  `LocalEndpointE2ETests`, the terminal scenarios on a real herdr over the local sshd fixture with `.endpointWhereAvailable`.
- `HerdrClient`, `MachineRuntime`, `Fleet`, and `FeatureWorkspace`'s models: unit tests with a fake `HostLink` and
  recorded JSON, all in the `HerdrClientTests` target, since test targets cannot share a fake otherwise. The real stack:
  `Tests/SSHKitTests/HerdrE2ETests.swift`.
- `SSHKit`: integration tests against an unprivileged local `sshd` started by the fixture on a high
  port, plus a small in-process SOCKS5 server. No Docker. Password and keyboard-interactive run against
  `MiniSSHServer`, a small test-only SSH server, because an unprivileged `sshd` on macOS cannot check
  a password.
- End to end: `ssh lyn` (see `docs/TESTING.md`).
- Compatibility: run on herdr 0.9.0 to 0.9.5, see the M5 decisions. Newer servers must not break decoding.

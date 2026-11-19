# Terminal backends

Status: phases 1, 2 and 3 built, 2026-11-06. Terminals go over herdr's endpoint protocol wherever `ping` advertises it, and over
control streams elsewhere; "What was built" below says how, and where it differs from the plan. Phase 4 waits for a second backend.
The spike in `Spikes/herdr-endpoint` was run on this Mac and over SSH against lyn.

The app keeps terminals alive on a machine through a **backend**: today herdr, spoken to through its JSON API and one control stream
per pane. This document makes the backend a plug-in, so that herdr can move to its endpoint protocol and another persistent terminal
(tmux, zellij, shpool) can come later, without the sidebar, the panes, the fleet or SSH knowing which one runs.

## Why now

Three things a person sees come from herdr only for its own TUI clients, never for this client:

| What | Today | On herdr's endpoint protocol |
| --- | --- | --- |
| An agent that finished shows `done` | Swallowed in herdr's active tab; patched by `UnseenFinishes` | herdr's own, per client |
| OSC 52 copy from a program, over SSH | Never arrives | `Clipboard` to the device in front |
| OSC 10/11/996 answers (light or dark) | `COLORFGBG` at pane creation, fixed | The device in front's colours, live |

## What the spike measured

`Spikes/herdr-endpoint`, herdr 0.9.5 on this Mac, two clients "mac" 160x45 and "phone" 50x30 (log beside it). Times have no network.

- **Handshake.** `endpoint.hello.v1` to welcome 16 ms; snapshot and first surface 25 ms. 40 methods, generation 1, available since
  v0.9.0 and advertised by `ping` as `endpoint_protocol_generation`.
- **One pane alone on the phone.** `pane.focus` then `pane.zoom on` over the client's command lane: a one-pane surface in 24 ms, and
  the pane's PTY at the phone's size (28x47). The other pane of the tab stays laid out at the phone's size behind it (28x22).
- **Zoom is the tab's, not the client's.** The mac's surface showed the zoom too. This is why the design assumes one device in front.
- **Handing back.** One keystroke on the mac: a surface at its geometry in 5 ms, the PTY at 43x157. `pane.zoom off`: two panes in 4 ms.
- **Switching back and forth.** Ten handovers, keystroke to the device's own geometry: 2.5 to 4.9 ms.
- **`done`.** Unfocused (`ClientShellFocus false`): a finish is `done`. Focusing that tab again makes it `idle`. A finish in the tab
  being looked at is `idle`. A finish in tab 1 while the mac looks at tab 2 is `done`, and going back to tab 1 makes it `idle`: the
  bug `UnseenFinishes` patches does not exist here.
- **OSC 52.** Only the device in front got `Clipboard`, both ways round.
- **OSC 11.** Answered with the device in front's background: `fafa/fafa/fafa` for the mac, `1010/...` for the phone, and back.
- **Leaving.** `client_shell.surface.set active:false` on the phone: the pane went back to the mac's 43x77 with nothing from the mac.
- **Size.** A full surface is 53 KB at 160x45 and 12 KB at 50x30 with reuse off; patches were 100 to 700 bytes.

### Over SSH

The same clients on this Mac against herdr 0.9.5 on lyn (Debian, x86_64), through OpenSSH. A bare SSH channel echoes in 21.7 ms
median; that is the floor for everything below. Logs: `run-2026-11-06-ssh-lyn-{1,2}.log`.

- **Typing.** A keystroke to the frame showing it: 22 to 24 ms median, p90 23 to 28, on the exec bridge and on a stream-local
  forward alike. Today's control stream measured 23.8. The endpoint adds nothing a person could feel.
- **Connecting.** On an open connection, spawn or channel open to the first surface: 96 to 120 ms over the exec bridge (some runs
  200 to 350), 157 to 170 ms over the forward. On a new TCP connection with its handshake and authentication: 624 ms.
- **Handing over.** Ten handovers between the mac and a phone, keystroke to the device's own geometry: 15.5 ms median, 53 p90.
  Focus and zoom to one pane alone on the phone: 60 ms.
- **A device that stalls.** The phone, on its own TCP connection, frozen with SIGSTOP while it held the server: the mac kept echoing
  at 23.7 ms, a 300 000 line flood settled in 419 ms, `top` ran for 15 s. herdr's memory stayed at 28.6 MB. Resumed, the phone got
  one full surface of the present and nothing of the past. No device can hold another back.
- **A device that drops.** The phone in front and zoomed, its SSH killed: the mac's surface was back at its own geometry in 65 ms
  with no input, the PTY at the mac's size. The zoom stayed: it is the tab's.
- **Two Mac windows.** 160x45 on tab 1 and 120x40 on tab 2 at once: each kept its tab and its geometry, each tab's PTY the size of
  its window. `tab.focus` moves herdr's own focused tab too, to whichever window asked last.
- **Keys.** Sent as semantic keys; herdr encodes them for what the program asked. Legacy: `Ctrl-C` `\x03`, `Alt-x` `\x1bx`,
  `Ctrl-Left` `\x1b[1;5D`, `Shift-Tab` `\x1b[Z`, `F5` `\x1b[15~`. With kitty flags 1: `Ctrl-C` `\x1b[99;5u`, `Shift-Enter`
  `\x1b[13;2u`, `Esc` `\x1b[27u`. With flags 31, text and event types too. `Paste` arrives plain to a program without bracketed
  paste. PageUp at a shell prompt scrolls herdr's history (44 ms) and never reaches the program; in `less`, on the alternate
  screen, it pages.
- **Mouse.** Cells relative to the pane. To a program with SGR mouse on: press, drag, release, right button and wheel arrive exactly
  (`\x1b[<0;6;4M` for column 5, row 3). The surface says which panes report the mouse. A wheel over a pane without mouse
  reporting scrolls herdr's history.
- **Scrollback and selection are herdr's.** A surface is the visible screen only, with `offset_from_bottom` and the history's size.
  `pane.scroll` answers in 22 ms and the scrolled surface arrives in 36; a key while scrolled back returns to the live end.
  `pane.selection.read` returns the text between two points of the history: 3 rows in 21.5 ms, all 3000 in 40 ms (17 KB).
- **Kitty graphics.** To a client with `direct_graphics`, the surface carries the image's bytes once and its placements; to others,
  nothing.
- **Bandwidth.** One pane at 160x45, uncompressed: typing 49 characters 5.6 KB in plain patches and 5.9 KB compact, against 11 KB on
  the control stream; a 200 000 line flood 143 KB against 18 KB; `top` for 5 s 209 KB against 42 KB; 40 lines down in `less`
  64 KB plain and 9.4 KB with `surface_scroll`. Cell grids compress well: zlib flushed per frame, as SSH compression does, makes
  the flood 8.2 KB, `top` 10.4 KB and `less` 9.8 KB, the same as the control stream compressed (7.3, 11.4, 6.5). Every workload
  settled at the same time on both: herdr coalesces frames for a slow reader.

### Through libghostty

`fidelity-2026-11-06-utf8.log`: 17 surfaces and patches recorded over SSH, encoded to VT by herdr's `BlitEncoder`, fed to a fresh
libghostty terminal and read back into cells the way the server makes them, compared after every message.

- **Survives:** CJK, Hangul and kana; emoji with skin tones, flags and ZWJ families; combining marks; wide characters at the right
  edge; bold, faint, italic, strikethrough, blink; single, double, curly and dotted underlines; 16, 256 and truecolour, foreground
  and background; OSC 8 links with their targets; box drawing and Nerd Font glyphs; tabs; erased lines keeping their background;
  the cursor's position and its DECSCUSR shape (the encoder writes it; the test harness does not read shapes back).
- **Differs only in form:** the second half of a wide character typed at a prompt is `""` in herdr's cell and `" "` once parsed;
  the picture is the same.
- **Lost before any transport,** in herdr's cell model and so on today's control stream as well: underline colour (SGR 58),
  overline (SGR 53) and hidden (SGR 8); reverse video arrives resolved to black on white. Not new, and not this design's to fix.

## The rule this rests on

**One device in front per server.** The device a person uses holds the server: its geometry, its zoom, its colours, its clipboard. Another
takes it over by being used, in milliseconds, with no Take Back. Each device keeps its own wishes (this pane alone, that tab) and
applies them when it takes over. Two devices typing into one server at once still works, but flips geometry between them.

## Layers

```
AppComposition        registers backends, picks one per host
FeatureWorkspace      sidebar, tabs           ─┐
FeatureTerminal       panes, libghostty        │ see only TerminalBackend types
Fleet, MachineRuntime connection, retries     ─┘
TerminalBackend       protocols and neutral types (new, no herdr)
HerdrBackend          herdr: JSON API, control streams, endpoint (HerdrClient grows into it)
TmuxBackend …         later
HostLink              exec, stream-local sockets, SFTP: unchanged, and what every backend runs over
```

Files, transfers, keys, hosts and iCloud never touch a backend: they stay on `HostLink`.

### What SSH changed in the design

- **Input is semantic.** The viewer takes keys as code, modifiers and text, not bytes: the backend encodes them for what each
  program asked (legacy, kitty). The app maps `NSEvent` and `UIKey` to that once, for every backend.
- **History can be the backend's.** On herdr's endpoint the app's libghostty holds the visible screen only. Scrolling, selection's
  text and search in history are requests (`scroll`, `selectionText`, later `search`), behind `serverScrollback`. A backend without
  it streams history into libghostty as today.
- **Keys the backend keeps.** PageUp at a prompt and a wheel over a pane without mouse reporting scroll herdr's history. The app sends
  them as input and lets the backend decide, instead of deciding itself.
- **Compression on.** SSH compression for a connection that carries an endpoint viewer, and `surface_scroll` with it; plain surfaces
  are 4 to 22 times their compressed size.
- **Health.** herdr's own SSH client runs the bridge with `--idle-timeout-v1` (it ends after 60 s without traffic) and pings every
  5 s, giving up after 10 (`health_check`). The endpoint viewer does the same, so a connection that died without a word is noticed.
- **Transport.** Exec bridge or stream-local forward: no difference in latency. The bridge starts a server when none runs, against
  "never starts one" in `locate`; the forward does not, and needs no process per viewer. The forward is the default, the bridge the
  fallback where stream-local forwarding is refused.
- **The tree comes with it.** `shell.snapshot.v1` is sent again on every change (3.3 KB here), and `agent-completions` with it. The
  JSON API's events could be retired for the tree on the endpoint; not decided here.

### `TerminalBackend`

```swift
// Built in step 1: Sources/TerminalBackend/TerminalBackend.swift has them in full.
public protocol TerminalBackend: Sendable {
    var kind: BackendKind { get }                       // "herdr", "tmux"
    /// Made once per runtime, so what it keeps outlives each connection.
    func machine(for host: Host, timing: SessionTiming, continuing shown: SessionSnapshot?) -> any BackendMachine
}

public protocol BackendMachine: Sendable {
    /// Finds it, reaches its server, checks it, follows it. Tells the sink where and what it found.
    func connect(over link: any HostLink, sink: any BackendSink) async throws -> any BackendConnection
    func classify(_ error: any Error) -> MachineFailure
    func startServer(over link: any HostLink) async     // and handOffServer, binaryVersion, update
}

/// One live connection to one server. The backend reconciles its own events; the runtime only publishes what the sink is handed.
public protocol BackendConnection: Sendable {
    func start() async throws                           // the first whole session
    func follow() async throws                          // until the connection ends
    func perform(_ operation: WorkspaceOperation) async throws -> WorkspaceOperationOutcome
    func terminalAccess(machine: MachineID) throws -> TerminalAccess   // step 3: openViewer(size:) -> any TerminalViewer
    func close() async
}

// Step 3.
/// One window's view of one tab, and the person in front of it.
public protocol TerminalViewer: Sendable {
    func show(tab: TabID, alone pane: PaneID?) async throws
    func resize(_ size: ViewerSize) async
    func present(_ presence: Presence) async             // in front, looked at, appearance and colours
    func send(_ input: PaneInput, to pane: PaneID) async // semantic key, text, paste, mouse in pane cells, wheel
    /// With `serverScrollback`: history is the backend's, and the app asks for it.
    func scroll(_ pane: PaneID, offsetFromBottom: Int) async throws
    func selectionText(_ pane: PaneID, from: HistoryPoint, to: HistoryPoint) async throws -> String
    var events: AsyncStream<ViewerEvent> { get }
    func close() async
}

public enum ViewerEvent: Sendable {
    case layout(ViewerLayout)                            // which panes, where, in cells, and which has focus
    case frame(PaneID, TerminalFrame)                    // VT bytes for libghostty
    case modes(PaneID, PaneModes)                        // mouse reporting, alternate screen, scroll position and history size
    case clipboard(Data), bell(PaneID), title(PaneID, String)
    case lost(ViewerLoss)                                // taken over, pane gone, server stopped, connection lost
}
```

`SessionSnapshot`, `WorkspaceOperation`, `AgentStatus` and the IDs exist today and are already neutral; they move from
`MachineRuntime` and `Domain` into `TerminalBackend` unchanged. What carries herdr's name becomes neutral:

| Today | Becomes |
| --- | --- |
| `Host.herdrSession`, `Host.herdrPath` | Stored as they are until a second backend (see phase 1) |
| `HerdrServerInfo`, `HerdrLocation` in `MachineSnapshot` | `BackendInfo`, `BackendLocation` (done) |
| `MachineCommandError.herdrBinaryMissing`, `herdrTooOld` | `.backendMissing`, `.backendTooOld(kind:)` |
| `TerminalAccess` (link, herdr path, `HerdrClient`) | Neutral, with `openTerminal` and `PaneScrollWatching` (done); then `openViewer` |
| `HerdrServerControl`, `updateHerdr` | `BackendMachine.startServer`, `handOffServer`, `update` (done in the runtime; `updateHerdr` remains above it) |

### Capabilities

A backend says what it has, and the UI hides what it lacks instead of knowing which backend it is:

```swift
public struct BackendCapabilities: OptionSet, Sendable {
    tabs, splits, agentStatus, seenTracking, clipboard, hostColours, panesAlone, serverLifecycle, update, worktrees, serverScrollback
}
```

`UnseenFinishes` stays inside `HerdrBackend`, for herdr on control streams; the endpoint viewer has `seenTracking` and needs none.

### The viewer is a tab, not a pane

herdr's endpoint lays out a whole tab for a client's size and sends one surface; its control streams, tmux's control mode and most
others send one stream per pane. The viewer covers both: the app asks for a tab, with one pane alone or not, and draws the
`layout` the viewer returns. A per-pane backend computes that layout itself from the tab's split tree and the window's size; the
endpoint takes herdr's. Either way frames reach libghostty as VT bytes, so the endpoint adapter turns each pane's cells into VT
(`CellGridEncoder`, shared, like herdr's own `render_ansi`). The pane view, selection, fonts and libghostty stay as they are.

### Presence

`Presence` is what the endpoint needs to make herdr's rules work for this app, and what a backend without them ignores:

- **in front**: the window is key and the scene active. Leaving sends `client_shell.surface.set active:false`, so a backgrounded
  phone neither holds geometry nor receives surfaces.
- **looked at**: in front with no sheet over the pane, the rule `isLookedAt` already has. It is `ClientShellFocus`.
- **appearance and colours**: the palette the pane is drawn in. It is `ClientShellHostTheme`, sent on every change.

Taking over is the first input, or `show` while in front. The viewer then reapplies the device's own wishes: pane alone, or not.

## herdr has two transports while it moves

`HerdrBackend` keeps today's JSON API for the tree and operations, and has two viewers:

- `ControlStreamViewer`: today's `terminal session control` per pane, unchanged behaviour. Without `seenTracking`, `clipboard`,
  `hostColours`.
- `EndpointViewer`: `herdr --session NAME remote-client-bridge` over exec, or stream-local to `<session>-client.sock`, with the
  `Spikes/herdr-endpoint` handshake. All three.

`ping`'s `endpoint_protocol_generation` picks one, and a setting can force the old one. Two viewers from the start keep the
`TerminalViewer` protocol honest.

The endpoint's frames are bincode (`[u32 LE length][payload]`), JSON inside `EndpointControl` for the handshake and the snapshot.
herdr freezes generation 1 by digest tests and keeps every type reachable from it closed to new cases; new hello fields are optional,
as 0.9.5's `surface_delta` and `surface_scroll` showed. A frame of a kind not understood is skipped whole by its length. The Swift codec
is tested against frames recorded by the spike tool, not against itself.

## What was built

### The shape: a tab's viewer, fanned out to its panes

herdr lays out a whole tab per client; the app draws each pane in a libghostty surface of its own, with its header, outline,
selection and links, and lays the tab out itself from `layout.export`. Phase 2 keeps that. The tab-wide viewer lives inside
`HerdrClient`, and what `FeatureTerminal` opens stays a `PaneTerminalStream`:

```
TerminalAccess.openTerminal(target, pane:, ...)        FeatureTerminal, per pane, unchanged
  EndpointViewers            one per connection: a viewer for each tab some pane is shown from (PaneTerminalOpening)
    EndpointTabViewer        one client connection to <session>-client.sock, `tab.focus`ed on its tab
      EndpointSession        handshake, frames, requests over the client's lane, heartbeat
      EndpointSurfaceState   the surface, patches written over it, which panes each change touched
      EndpointSubscriber     one pane: its grid, presence, last crop, and an EndpointVTEncoder
  EndpointPaneTerminal       the PaneTerminalStream: frames pulled from the viewer, input to the connection
```

A pane's frame is its `inner_rect` cropped from the surface and encoded by `EndpointVTEncoder`, a byte-exact port of herdr's
`BlitEncoder` (golden tests against the Rust encoder on recorded and synthetic frames), behind `?7l` as herdr's client sets its
terminal. Encoding is pull based: nothing is encoded for a pane whose reader is behind, so a slow parser coalesces as before.
The bincode codec (`Bincode.swift`, `EndpointWire.swift`) is tested against bytes herdr's own types wrote, and against frames
recorded over SSH. A second backend's per-pane stream needs no viewer at all; one with a tab-wide protocol does the same fan-out.

### What the app tells it: presence

`TerminalCommand.presence(TerminalPresence)`, from the hub, at each attach and on change: visible, selected, looked at (a window
in front with nothing over its detail, `SceneActivity.anyDetailInFront`), shows the whole tab or one pane alone (the Mac's layout
against the phone's pane screen, `PaneSurfaceContext.showsWholeTab`), and the colours it is drawn in. Control streams drop it.
The viewer of a tab:

- **sizes the surface** so that each pane shown gets no more cells than its view has (`EndpointSizing`): a pane alone in its tab
  gets its grid, one beside others its grid plus herdr's border (2 columns, 2 rows on 0.9.5); several get the size their shares of
  the last surface say, which converges in one step for an even split. Never with the scroll bar's column: herdr keeps it beside a
  terminal on the main screen and gives it to a program on the alternate one, so a surface sized with it depends on the program,
  and herdr lays **every** tab out at its one client's size while it has one (`resize_shell_tab_geometry_to_target`), as when a
  hidden tab's viewer has gone. Sized with it, Claude Code's tab and Cursor's in one window wanted surfaces a column apart and
  each was resized to the other's at every switch. A shell on the main screen is a column narrower than its view, which stays
  blank. The E2E checks `stty size` against each view's grid, and `size-log.pl`, a program in the foreground, counts resizes:
  a shell's `trap … WINCH` round `sleep` misses them, the signal going to sleep's process group.
- **asks for the layout it shows**: one pane alone has herdr `pane.zoom` it, the whole tab unzooms, the selected pane gets
  `pane.focus` so herdr draws its cursor there.
- **says whether it is looked at** with `ClientShellFocus`, which is what herdr's `done` is made of (below).
- **tells its colours** with `ClientShellHostTheme`: default foreground and background, the 16 ANSI colours, light or dark. herdr
  answers OSC 10, 11, 4 and `?996n` from them while this client is in front.

Only a viewer someone looks at resizes or asks for a layout: those make herdr put a client in front.

### Input

- **Keys** go as libghostty encodes them, as `TextCommit`, which herdr writes to the PTY as it is: the same bytes as on a control
  stream, so nothing changes for a key. Semantic keys, which would let herdr encode for a program's kitty flags (Shift-Enter for
  agents), are not done: they need the key events before libghostty encodes them. See "Not done".
- **Paste** goes without its brackets as `Paste`; herdr brackets it for a program that asked.
- **The wheel and the mouse** go in the pane's cells; herdr decides whether a wheel scrolls its history or reaches the program,
  and encodes a click for the program's mouse mode. History stays herdr's, as it already was (`scrollback-limit = 0`).
- **A scroll goes in parts of at most 4096 lines.** herdr counts a scroll as one event per line, and over 4096 events in one
  `pane_input` (`MAX_INPUT_EVENT_BATCH`) it closes the connection rather than refuse the message. The way back from thousands
  of lines up did that on a phone left in the background: it reconnected where it was, and only a key brought it to the end
  (`EndpointPaneTerminal.inputEvents`). Control streams have no such bound below `lines`' 65535.

### What comes back

OSC 52 from a program arrives as `Clipboard` for the device in front and becomes `TerminalRecord.clipboard`, copied to the
pasteboard (`TerminalHub.copyToClipboard`). A pane that leaves the surface is asked about: closed or moved ends its stream with
`terminalNotFound`; behind a zoom it waits. `ServerShutdown` ends every pane with `serverShuttingDown`. A patch made against
another surface asks for a full one (`client_shell.surface.set`). A snapshot that says the client shows another tab asks for its
own again.

### Phase 3, as decided

- **The default.** `HerdrBackend(terminals: .endpointWhereAvailable)`, wherever `ping` has `endpoint_protocol_generation`. The
  defaults key `herdrControlStreams` (a Boolean in the app's defaults) goes back to control streams. `FakeHerdr` advertises no
  endpoint, so the unit tests of control streams are unchanged; the SSH E2E runs both.
- **`UnseenFinishes` stays.** herdr counts a finish in its active tab as seen whenever no client is in front
  (`active_tab_suppresses_notifications` with the foreground client's focus `None`), and only an active client with a surface can
  be in front (`latest_shell_client`). With no tab of a machine on screen there is no viewer, so herdr is back to the bug it
  patches; with one, herdr's own answer is right and `UnseenFinishes` agrees with it. Keeping a viewer per machine alive while
  nobody looks would cost a surface stream for nothing.
- **`markTabSeen`'s `tab.focus` stays**, for the same case. With a viewer looked at, herdr has marked the tab seen already.
- **`COLORFGBG` stays** for panes made while no viewer is in front. With one, herdr answers OSC 11 live.
- **Take Back** only exists on control streams: a viewer is never taken over, and the device in front changes by being used.
- **SSH compression** is on for the pool's connections, which carry the API and terminals, and off for SFTP's.

### Measured

Local fixture (sshd on this Mac, herdr 0.9.5), debug build, keystroke to frame: endpoint p50 7.0 ms, p95 8.7; control stream
3.4, 4.7 in the same run. The difference is the debug build's encoder (a diff of a 160x45 pane is about 0.2 ms optimized, 15
times that in debug). A 3 000 000 line flood: 150 frames, 66 KB, answered 36 ms after. Over SSH the spike measured the two
transports level (docs above); the app over SSH to lyn is not measured yet.

### Not done

- Semantic keys (`ClientPaneInputEvent::Key`).
- `surface_reuse`, `surface_delta`, `surface_scroll`: the hello keeps them off, so a scroll in `less` is plain patches.
- Kitty graphics, `pane.selection.read`, `pane.copy_search`, the popup terminal.
- The bridge (`remote-client-bridge`) is used where the API goes through its bridge; nothing has run it in the app yet.

## Phases

1. **Neutral seam, no change in behaviour.** In four steps, each passing `scripts/verify.sh`:
   1. *The runtime* (done). `TerminalBackend` holds the protocols and the neutral values; `MachineRuntime` keeps the connection state
      machine and nothing of herdr; herdr's connector, event pump, reconciler, `UnseenFinishes` and server commands are
      `HerdrBackend` in `HerdrClient`. `Fleet` is given the backend by the composition. `MachineSnapshot` carries `BackendInfo` and
      `BackendLocation`.
   2. *The upper layers* (done). `FeatureWorkspace` no longer imports `HerdrClient`: it shows `BackendInfo` and `BackendVersion`, words
      errors through `BackendErrorDescribing`, and the names are neutral (`updateBackend`, `backendMissing`). The boundary check allows
      `HerdrClient` to no feature but `FeatureTerminal`. Localization keys and accessibility identifiers keep their names.
   3. *The terminals* (done). `FeatureTerminal` no longer imports `HerdrClient`. It attaches through `TerminalAccess.openTerminal`, which
      gives a `PaneTerminalStream`: frames, close reasons and commands are `TerminalBackend`'s types, failures are
      `TerminalStreamFailure`, and herdr's control stream with its wire is `HerdrPaneTerminal`. Per pane, as the control stream is:
      the tab-wide `TerminalViewer` comes with the endpoint in phase 2, shaped by a second real implementation rather than guessed
      at, and the per-pane stream becomes `ControlStreamViewer` behind it then.
   4. *A `FakeBackend`* (done): a second implementation, in the tests, with nothing of herdr in it. `BackendSeamTests` run the runtime
      and the fleet on it: online with what the backend says, a late session left out, waiting for a person, backing off, operations
      only while online, a connection made again, a server started. The tests of herdr's behaviour keep the fake herdr server: they
      are about herdr.

   The saved and synced host keeps its shape: `herdrSession` and `herdrPath` stay its fields, and a backend's settings are read from
   them. Changing what is stored, and with it iCloud records an older build on another device reads, waits for a second backend.
2. **Endpoint viewer** (built, see above). Swift bincode for the generation 1 types used, recorded fixtures, stream-local transport with the bridge as
   fallback, heartbeat, `CellGridEncoder` (a port of herdr's `BlitEncoder`, checked against it on the recorded frames), semantic
   input, server scrollback and selection, presence, SSH compression. Measured over SSH against the owner's machines in the app,
   with libssh2, before it is the default.
3. **Default to the endpoint** (built). Take Back is gone for it; `UnseenFinishes`, the `tab.focus` seen marking and `COLORFGBG`
   stay for when no viewer is in front, see above.
4. **A second backend**, when wanted. tmux control mode (`tmux -CC`) fits the per-pane shape: sessions, windows and panes map to
   workspaces, tabs and panes, without agent status.

## Risks

- **The endpoint is herdr's contract with its own clients**, kept stable across versions by tests, not a published API. Follow upstream,
  and keep `ControlStreamViewer` until the endpoint has run for a while.
- **Bandwidth without compression.** A full surface is 53 KB at Mac size, a flood 8 times the control stream. Compression brings it
  level; a server whose SSH refuses compression pays it. `surface_reuse`, `surface_delta` and `surface_scroll` shrink typing and
  scrolling, not floods.
- **Search in history** moves to herdr (`pane.copy_search`) on the endpoint, and with it whatever the app's find does today.
- **Kitty graphics** arrive as images and placements, not as VT: the app re-emits them to libghostty or draws them itself. Later.
- **Not yet measured:** the app over SSH to a real machine, a cellular link, iOS in the background, reverse video with a host theme
  sent.
- **Two devices in use at once** flip geometry and zoom between them. Accepted by the rule above, not solved.

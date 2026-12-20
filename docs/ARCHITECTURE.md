# NyaTerminal Architecture (v2)

Clean-slate monorepo architecture for **NyaTerminal**: persistent terminal daemon (`nyaterminald`), single-user Passkey relay & React admin UI (`nyaterminal-relay`), shared Rust client engine (`nyaterminal-core`), CLI (`nyaterminal-cli`), and native macOS / iOS SwiftUI + `libghostty` applications.

## Naming Convention

All crates, binaries, environment variables, and label namespaces use `nyaterminald` or `nyaterminal-*` / `nyaterminal.*` (never standalone `nya`):

- Daemon: `nyaterminald` (Linux `x86_64`/`aarch64`, macOS `arm64`)
- Relay server: `nyaterminal-relay` (embeds compiled React SPA from `web/dist`)
- Shared crates: `nyaterminal-proto`, `nyaterminal-crypto`, `nyaterminal-transport`, `nyaterminal-core`
- CLI client: `nyaterminal-cli`
- Label namespace: `nyaterminal.group`, `nyaterminal.order`, `nyaterminal.dir_order`, `nyaterminal.color`, `nyaterminal.pinned`
- Env vars inside managed PTYs: `NYATERMINAL_WINDOW_ID`, `NYATERMINAL_LOCAL_SOCK`
- Apple Bundle IDs: `moe.lyn.nyaterminal.v2` (macOS), `moe.lyn.nyaterminal.v2.ios` (iOS)

## Layered Architecture

### 1. Decoupled Control Plane & Blind Relay (`nyaterminal-relay` + `web/`)
- Single-user self-hosted binary backed by SQLite storing **only** Owner Passkey credentials, approved node public keys, node metadata (`labels`, optional `public_endpoints`, `last_version`), short-lived pre-authorized host `join_tokens` (SHA-256 hashed), and pending client enrollment requests.
- Zero terminal streams, window lists, or file contents ever touch relay storage.
- **Decoupled versioning & signed channels (GitHub SSOT + `cnb.cool` mirror)**:
  - Each deliverable owns an independent SemVer track & Git tag prefix: `host-v*` (`nyaterminald`), `relay-v*` (`nyaterminal-relay`), `mac-v*` (`NyaTerminalMac`), `ios-v*` (`NyaTerminalIOS`), and `cli-v*` (`nyaterminal-cli`). Cross-component compatibility is governed exclusively by `MIN_SUPPORTED_PROTOCOL_VERSION..=PROTOCOL_VERSION` (v3) rather than component version lockstep.
  - CI publishes signed, URL-agnostic manifests (`v1/<component>/{stable|beta}.json` + `.sig` Ed25519, plus POSIX `v1/host/{channel}.txt` for zero-dependency `install.sh` fresh installs, and dual Sparkle 2 feeds `v1/mac/appcast.xml` / `appcast-cnb.xml`) onto the orphan `channels` branch and reconcile-mirrors identical signed release assets to `cnb.cool` (zero rebuilds or signing keys on the mirror).
- **Host onboarding & zero-downtime upgrade (`/install.sh`, `nyaterminald self-update`, Client E2EE RPC)**:
  - Relay `/install.sh` handles fresh installation (`v1/host/stable.txt` + SHA-256 + join token) and delegates `--upgrade` directly to `nyaterminald self-update`.
  - Running `nyaterminald self-update` delegates via local Unix IPC (`LocalIpcRequest::StartSelfUpdate` / `UpgradeStatus`) to the active daemon's `UpgradeController`, sharing the exact same state machine as remote client upgrades.
  - Clients trigger one-click channel upgrades (`UpgradeSource::Channel`, Happy Eyeballs Auto/GitHub/CNB racing + mandatory built-in Ed25519 signature verification); if a host reports `UpgradeErrorCode::NetworkUnreachable`, the client transparently falls back to E2EE relay push (`UpgradeSource::StagedPush`) carrying the same signed manifest.
  - **Hardened zero-downtime handoff**: versioned CBOR `UpgradeHandoffState`, mandatory built-in Ed25519 manifest verification, pre-flight `self-check` execution before replacing binaries, atomic `.prev` backup with automatic startup rollback preserving live PTYs, and read-only system binary fallback via `<config_dir>/versions/current` trampoline.
- **Client enrollment (`/api/enroll`)**: macOS/iOS apps and `nyaterminal-cli` enroll as client nodes (`host: false, client: true`) via Passkey WebAuthn approval; unauthenticated host enrollment on `/api/enroll` is rejected.
- **macOS auto-update (Sparkle 2)**: `NyaTerminalMac` embeds Sparkle 2 with non-blocking async GitHub/CNB feed selection (`MacUpdateController`), automatic alternate-mirror retry, and EdDSA signature verification (`SUPublicEDKey`). Built & signed locally via `scripts/release-mac.sh` -> GitHub Release `mac-v*` -> `.github/workflows/publish-mac-channel.yml` updates `appcast*.xml` and mirrors to `cnb.cool`.

### 2. Transport Layer (`nyaterminal-transport`)
- **L4 Application Streams**: Control RPC & Keyboard Input (`P0`), Terminal Output (`P1`), Events (`P2`), File RPC (`P3`, 16KB chunking).
- **L3 End-to-End Encrypted Session**: Noise_IK (`X25519 + ChaCha20-Poly1305 + BLAKE2s`) between peer nodes with session ID, per-lane monotonic sequence numbers, ACK/retransmit window, and strict 4-level priority scheduling (`P0 > P1 > P2 > P3`).
- **L2 Relay Routing Envelope**: `[src_node, dst_node, lane_id, opaque_e2ee_frame]` — readable by relay for blind priority forwarding only.
- **L1 Transport Carrier (Pure TCP / WSS)**:
  - Node ↔ Relay: **WSS over TLS/TCP** (port 443) sharing the same listener as Passkey/React admin UI.
  - Node ↔ Node Direct (LAN / relay-configured `public_endpoints`): direct TCP (`7740`) with Noise_IK E2EE, automatically falling back to WSS relay when not directly reachable.

### 3. Persistent Terminal Daemon (`nyaterminald`)
- Minimal two-level data model: **Node → Window**, extended with universal `labels: BTreeMap<String, String>`.
- **Strict Single-Actor Dual-Track Engine** per window:
  1. Single serialized actor owns PTY reader, `vt100::Parser` + modular `osc.rs` scanner (`OSC 0/2/7/8/9/9;4/10-12/99/133/777/7501` + `tmux` DCS passthrough) + sparse OSC 8 hyperlink tracker, and 4MB raw byte ring buffer with strictly monotonic `seq`.
  2. **Atomic Seq Barrier**: cold attach freezes `AttachSnapshot { epoch, seq: S, cols, rows, init_vt_bytes }` (hard reset + scrollback + primary/alt screen + OSC 8 hyperlinks + complete mode/progress restoration wrapped in `CSI ? 2026 h ... l`) and streams strictly `seq > S`.
  3. **Active-Writer-Wins Multi-Screen Resize**: active writer or explicit "Fit This Screen" takes `active_controller`, emitting an in-band `ResizeMarker` ordered at exact `seq`.
  4. **Zero-Corruption Backpressure**: never drops random bytes; slow consumers falling behind the ring buffer receive an atomic `AttachSnapshot` resync at the latest `seq`.
- **Native File RPC**: `ListDir` (with nearest existing parent resolution), `ReadFileRange`, chunked `Upload`/`Download` with cancel & conflict policy.
- **3-Layer Agent Detection & Modern OSC**: (L1) Native `OSC 7501` Program Status Protocol (capability probe `?`, hierarchical records, `blocked` kind, `progress`, `error`) + `nyaterminald report` IPC + full `OSC 9/99/777` (chunked Base64), (L2) OS foreground process inspection (`/proc` / `libproc`) + `OSC 133` (`A/B/C/D;<exit_code>`), (L3) quietness heuristic, plus `OSC 9;4` progress bars, detached `OSC 10/11/12` theme query fallback, and cross-client `AcknowledgeWindow`.

### 4. Apple Native Apps (`apple/`)
- Built from scratch in SwiftUI + AppKit/UIKit + `libghostty-spm` (`Metal`, native 120fps local scrollback).
- Dual-channel FFI to `nyaterminal-core` (`NyaTerminalCoreFFI.xcframework`):
  - **Control plane**: UniFFI `async/await` bindings for fleet state, windows, labels, files, enrollment, and agent changes.
  - **Data plane**: Direct C-ABI raw byte callback pushing decrypted terminal slices straight into `GhosttyTerminal.InMemoryTerminalSession.receive`, with Ghostty backlog watermarks feeding Rust flow control.

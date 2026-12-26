# NyaTerminal Architecture (v2)

Clean-slate monorepo architecture for **NyaTerminal**: persistent terminal daemon (`nyaterminald`), single-user Passkey relay & React admin UI (`nyaterminal-relay`), shared Rust client engine (`nyaterminal-core`), CLI (`nyaterminal-cli`), and native macOS / iOS SwiftUI + `libghostty` applications.

## Naming Convention

All crates, binaries, environment variables, and label namespaces use `nyaterminald` or `nyaterminal-*` / `nyaterminal.*` (never standalone `nya`):

- Daemon: `nyaterminald` (Linux `x86_64`/`aarch64`, macOS `arm64`/`x86_64`)
- Relay server: `nyaterminal-relay` (embeds compiled React SPA from `web/dist`)
- Shared crates: `nyaterminal-proto`, `nyaterminal-crypto`, `nyaterminal-transport`, `nyaterminal-core`
- CLI client: `nyaterminal-cli` (source-built workspace developer & automation CLI)
- Label namespace: `nyaterminal.group`, `nyaterminal.order`, `nyaterminal.dir_order`, `nyaterminal.color`, `nyaterminal.pinned`, `nyaterminal.git_branch`, `nyaterminal.agent_title`
- Env vars inside managed PTYs: `NYATERMINAL_WINDOW_ID`, `NYATERMINAL_LOCAL_SOCK`, `OSC7577_TOKEN`
- Apple Bundle IDs: `moe.lyn.nyaterminal.v2` (macOS), `moe.lyn.nyaterminal.v2.ios` (iOS)

## Layered Architecture

### 1. Decoupled Control Plane & Blind Relay (`nyaterminal-relay` + `web/`)
- Single-user self-hosted binary backed by SQLite (`WAL` + `busy_timeout=5000` + `0o700/0o600` permissions + schema `user_version` migrations) storing **only** Owner Passkey credentials, approved node public keys, node metadata (`labels`, optional `public_endpoints`, `last_version`), short-lived pre-authorized host `join_tokens` (SHA-256 hashed), pending client enrollment requests, and cached Ed25519-verified host release manifests.
- Zero terminal streams, window lists, or file contents ever touch relay storage.
- **Security hardening**:
  - Passkey WebAuthn with strict origin verification, hardware User Verification (`UV`) required by default (`--allow-uv-preferred` opt-out), strict Ed25519/P-256 verification, atomic bootstrap token hashing (`ConstantTimeEq`), and credential-linked admin session revocation.
  - CSRF `Origin`/`Sec-Fetch-Site` enforcement on state-changing routes, CSP/HSTS/`no-store` security headers, bounded per-IP rate limiters with `--trusted-proxy` CIDR support, HTTP 101 `X-NyaTerminal-Auth-Nonce` Challenge-Response (`AuthHelloV4` with `identity_binding_sig` and `relay_host` binding), and live CLI revocation watcher (`PRAGMA data_version`).
- **Decoupled versioning & signed channels (GitHub SSOT + `cnb.cool` mirror)**:
  - Distributed deliverables own independent SemVer tracks & Git tag prefixes: `host-v*` (`nyaterminald`), `relay-v*` (`nyaterminal-relay`), `mac-v*` (`NyaTerminalMac`), and `ios-v*-b*` (`NyaTerminalIOS`). `nyaterminal-cli` is built directly from the workspace rather than published as a separate CI tag track.
  - Cross-component compatibility is governed exclusively by the Protocol v3/v4 dual-stack window (`MIN_SUPPORTED_PROTOCOL_VERSION = 3`, `PROTOCOL_VERSION = 4`), allowing zero-downtime rolling upgrades across mixed v0.3.x and v0.4.x fleets.
  - CI (all Actions pinned to immutable 40-char commit SHAs) publishes signed, URL-agnostic manifests (`v1/<component>/{stable|beta}.json` + `.sig` Ed25519 with monotonic `release_seq`, POSIX `v1/host/{channel}.txt` + `.txt.sig`, and dual Sparkle 2 feeds `v1/mac/appcast.xml` / `appcast-cnb.xml`) onto the orphan `channels` branch and reconcile-mirrors identical SHA-256-verified release assets to `cnb.cool` (zero rebuilds or signing keys on the mirror).
- **Host onboarding & zero-downtime upgrade (`/install.sh`, `nyaterminald self-update`, Client E2EE RPC)**:
  - Relay asynchronously prefetches & Ed25519-verifies `v1/host/{stable,beta}.json` + `.sig`, persists verified manifests in SQLite `meta`, and bakes trusted SHA-256 tables into `/install.sh` (failing closed on cold/unverified channels unless `--sha256` or `--allow-unverified-index` is explicitly supplied). Public mirrors (`github`/`cnb`) always enforce strict TLS verification.
  - Running `nyaterminald self-update` or `/install.sh --upgrade` delegates via authenticated local Unix IPC (`peer_cred().uid() == geteuid()`, `LocalIpcRequest::StartSelfUpdateV2`) to the active daemon's `UpgradeController`, sharing the exact same state machine as remote client upgrades.
  - Clients trigger one-click channel upgrades (`UpgradeSource::Channel`, Happy Eyeballs Auto/GitHub/CNB racing selecting the highest `release_seq`/SemVer + mandatory built-in Ed25519 signature verification); if a host reports `UpgradeErrorCode::NetworkUnreachable`, the client transparently falls back to E2EE relay push (`StartUpgradeStagedV2`) streaming from a RAII temporary bundle. Unsigned local pushes are rejected by default unless the host explicitly opts in via `allow_unsigned_push: true`.
  - **Hardened zero-downtime handoff**: versioned CBOR `UpgradeHandoffState`, pre-flight `self-check` execution before replacing binaries, atomic `.prev` backup with automatic startup rollback preserving live PTYs (surfaced via `GetHostInfoV2.last_rollback`), and read-only system binary fallback via `<config_dir>/versions/current` trampoline.
- **Client enrollment (`/api/enroll`)**: macOS/iOS apps and `nyaterminal-cli` enroll as client nodes (`host: false, client: true`) with Ed25519 Proof-of-Possession (`pop_signature_hex`) and Passkey WebAuthn approval; unauthenticated host enrollment on `/api/enroll` is rejected (`403`), and approving a conflicting key for an existing `node_id` is rejected (`409`).
- **macOS auto-update (Sparkle 2)**: `NyaTerminalMac` embeds Sparkle 2 with non-blocking async GitHub/CNB feed selection (`MacUpdateController`), automatic alternate-mirror retry (skipping fatal signature/validation/cancellation errors), and EdDSA signature verification (`SUPublicEDKey`). Built, Developer ID signed, notarized, and EdDSA-verified via `scripts/release-mac.sh` → GitHub Release `mac-v*` → `.github/workflows/publish-mac-channel.yml` updates `appcast*.xml` and mirrors to `cnb.cool`.

### 2. Transport & Crypto Layer (`nyaterminal-proto` / `nyaterminal-crypto` / `nyaterminal-transport`)
- **L4 Application Streams**: Control RPC & Keyboard Input (`P0`), Terminal Output (`P1`, expanded `LaneId::for_window_v4` `512..=32767` on v4), Events & Bulk RPC (`P2`, `LaneId::BULK_RPC = 3`), File RPC (`P3`, `16 KiB` chunking, `LaneId::for_transfer_v4` `32768..=65535`).
- **L3 End-to-End Encrypted Session (`Noise_IK_25519_ChaChaPoly_BLAKE2s`)**:
  - **Protocol v4 (`AuthenticatedV4`)**: mandatory prologue binding `(domain, session_id, old_session_id, initiator_node, responder_node)`, bounded `HandshakeReplayCache` + clock-skew check, 64-bit nonce partitioned across top 2 bits (`priority << 62`) with 4 independent RFC 6479 replay windows, 17-byte authenticated inner chunk headers preventing chunk splicing/promotion, encrypted `AppMessage::LaneAckBatch` pruning, and WireGuard-style confirmed in-place **Rekey** (`1 GiB / 1h / 2^28 frames`) preserving all live lanes without dropping terminal sessions.
  - **Key hygiene**: `zeroize` / `ZeroizeOnDrop` on Ed25519 & X25519 secret material, atomic `0o600` identity persistence, `PriorityQueue` with per-priority independent byte budgets preventing cross-priority deadlock or P3 starvation.
- **L2 Relay Routing Envelope**: `[src_node, dst_node, lane_id, opaque_e2ee_frame]` — readable by relay for blind priority forwarding only; `E2eeSession::open_on_lane` enforces outer lane == decrypted frame lane and nonce priority == lane priority.
- **L1 Transport Carrier (Direct TCP / WSS + HTTP Proxy)**:
  - Node ↔ Relay: **WSS over TLS/TCP** with explicit `TlsTrustMode` (`DefaultRoots` via `webpki-roots`, `PinnedSha256`, `CustomCaPem`, `InsecureSkipCertOnly`) plus transparent `HTTPS_PROXY`/`HTTP_PROXY`/`NO_PROXY` `CONNECT` tunneling.
  - Node ↔ Node Direct (LAN / relay-configured `public_endpoints` with DNS resolution): Happy Eyeballs direct TCP (`7740`) with Noise_IK E2EE, automatically falling back to WSS relay when direct endpoints are unreachable or stalled.

### 3. Persistent Terminal Daemon (`nyaterminald`)
- Minimal two-level data model: **Node → Window**, extended with universal `labels: BTreeMap<String, String>` (validated against size/count limits and runtime-label immutability).
- **Strict Single-Actor Dual-Track Engine** per window:
  1. Single serialized actor owns PTY reader, `vt100::Parser` + single-pass `memchr3` ECMA-48 `osc.rs` scanner (`OSC 0/2/7/8/9/9;4/10-12/99/133/777/7501/7577` + `tmux` DCS passthrough + dual primary/alt Kitty keyboard stacks) + sparse OSC 8 hyperlink tracker (with Mark-and-Sweep GC), and a doubling contiguous circular `RawRingBuffer` (`16 KiB` → `4 MiB`) with strictly monotonic `seq`.
  2. **Atomic Seq Barrier**: cold attach freezes `AttachSnapshot { epoch, seq: S, cols, rows, init_vt_bytes }` (capped at `6 MiB`, with inline alt-screen primary backup, scrollback, OSC 8 hyperlinks, and mode/progress restoration wrapped in `CSI ? 2026 h ... l`) and streams strictly `seq > S`, interleaving `Data` and `ResizeMarker` in exact `seq` order via `resize_history`.
  3. **Active-Writer-Wins Multi-Screen Resize**: genuine user input or explicit "Fit This Screen" claims `active_controller` (automatic terminal emulator replies never steal focus or shrink PTYs), emitting an in-band `ResizeMarker` ordered at exact `seq`.
  4. **Zero-Corruption Backpressure**: never drops random bytes; slow consumers falling behind the ring buffer receive an atomic `AttachSnapshot` resync at the latest `seq`.
- **Native File RPC**: `ListDirV2` (nearest existing parent resolution, `10,000`-entry cap & `truncated` flag), `ReadFileRangeV2` (`O_NONBLOCK` + `fstat` regular-file check + optional `confined_root` canonical containment blocking symlink escapes), `CreateDir`, and per-transfer ordered chunked `Upload`/`Download` with atomic `O_EXCL`/`RENAME_NOREPLACE` conflict policies and cancellation cleanup.
- **3-Layer Agent Detection & Modern OSC**: (L1) Native `OSC 7501` Program Status Protocol + `nyaterminald report` IPC + full `OSC 9/99/777` (chunked raw-byte Base64 with TTL), (L2) OS foreground process inspection (Linux `/proc` & macOS `tcgetpgrp` + `proc_listpgrppids` + `sysctl(KERN_PROCARGS2)`) + `OSC 133`, (L3) quietness heuristic, plus `OSC 9;4` progress bars, detached `OSC 10/11/12` theme query fallback, and cross-client `AcknowledgeAgent`.
- **Cold-Restart Session Restoration & OSC 7577 (Program Resume Protocol)**: Debounced atomic `0o600` persistence to `<config_dir>/sessions.json` (plus shutdown freeze-and-flush before PTY teardown) preserves `window_id`, `cwd`, `title`, `size`, user `labels`, bumped `epoch`, and cryptographically verified `OSC 7577` resume commands (per-window 256-bit `OSC7577_TOKEN`, constant-time `SHA-256(body + ":" + token)` MAC, `60s` clock skew + monotonic per-PID anti-replay, same-UID non-zombie process-subtree verification, and PID-reuse-safe dead-PID pruning). On cold restart, OSC 7577 programs are relaunched via hardened positional-argument login-shell wrappers that fall back to an interactive shell on exit (with crash-loop breaker degradation); non-OSC-7577 sessions restore cleanly into their last working directory (or nearest non-root existing ancestor). `OSC7577_TOKEN` and `ResumeTracker` state are also preserved seamlessly across zero-downtime `execve` hot upgrades.

### 4. Apple Native Apps (`apple/` + `preview-web/`)
- Built in SwiftUI + AppKit/UIKit + `libghostty-spm` (`Metal`, native 120fps local scrollback) across modular packages (`NyaCore`, `NyaTerminalUI`, `NyaFilesUI`, `NyaApp`).
- **Dual-channel FFI to `nyaterminal-core` (`NyaTerminalCoreFFI.xcframework`)**:
  - **Control plane**: UniFFI `async/await` bindings executed on a single shared multi-threaded Tokio runtime (zero GCD thread-pool starvation) plus in-memory diagnostic log ring export (`export_core_logs`).
  - **Data plane**: Direct `catch_unwind`-guarded C-ABI raw byte callback pushing decrypted terminal slices straight into `GhosttyTerminal.InMemoryTerminalSession.receive`, plus FIFO-ordered `nyaterminal_resize_terminal` and `nyaterminal_write_input`.
- **Session lifecycle, notifications & rich preview**:
  - `AppSessionRegistry` manages LRU cached Ghostty surfaces (10 on macOS, 4 + memory-warning trimming on iOS) with lazy reconnect (`pendingReattachSelections`) and zero-flicker snapshot scroll restoration (`waitForPendingOutput`).
  - Cross-platform `AgentNotificationCoordinator` drives both macOS and iOS local notifications with cold-launch tap routing (`selectWindowOrDefer`).
  - `NyaFilesUI` + `preview-web/` provide offline, CSP-hardened, `confined_root`-isolated previews for Markdown (Mermaid with `htmlLabels: false` + DOMPurify, KaTeX, Highlight.js), SVG (non-persistent JS-disabled `<img>` data-URI sandbox), HTML (JS disabled by default with explicit per-session toggle), PDF, downsampled/streamed images, and range-streamed audio/video.

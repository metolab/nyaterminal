use crate::manager::HostManager;
use crate::self_update::{SelfUpdateRuntimeConfig, UpgradeController};
use crate::session_store::{
    CRASH_LOOP_WINDOW_SECS, SessionStore, default_sessions_path, evaluate_crash_loop,
};
use crate::upgrade::{
    ENV_NO_TRAMPOLINE, ENV_ROLLBACK_BINARY, ENV_ROLLBACK_RESTORE_DEST, ENV_ROLLED_BACK_FROM,
    ENV_ROLLED_BACK_REASON, UpgradeHandoffState, acquire_socket_lock, exec_replace_with_env,
    resolve_stable_exe_path, validate_exec_binary,
};
use anyhow::Result;
use chrono::Utc;
use nyaterminal_crypto::{
    HandshakeReplayCache, NodeIdentity, decode_32, verify_identity_binding_sig,
};
use nyaterminal_proto::{
    AppMessage, AutoUpgradePolicy, Capabilities, DEFAULT_DAEMON_PORT, E2eePacket, LaneId,
    LocalIpcRequest, LocalIpcResponse, NodeId, NodeInfo, NodeInfoV4, PROTOCOL_VERSION, RelayWire,
    RollbackNotice, StartUpgradeRequest, UpdateChannel, UpdateSource, UpgradeSource, decode_wire,
    encode_wire,
};
use nyaterminal_transport::{
    DirectPeerConn, DirectServer, E2eeError, E2eeSession, RelayConnectConfig, RelayConnection,
    TlsTrustMode, connect_relay_with_trust, discover_lan_endpoints, read_length_prefixed,
    write_length_prefixed,
};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::io::Write;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UnixListener;
use tokio::sync::{RwLock, mpsc};
use tokio_util::sync::CancellationToken;
use tracing::{debug, info, warn};

pub const UNIX_MAGIC_IPC: u8 = 0x01;
pub const UNIX_MAGIC_CLIENT: u8 = 0x02;

const IPC_READ_TIMEOUT: Duration = Duration::from_secs(5);
const ACK_FLUSH_INTERVAL: Duration = Duration::from_millis(100);

type ActiveDirectMap = Arc<RwLock<HashMap<NodeId, Vec<(u64, DirectPeerConn)>>>>;

/// Typed error returned by `start_daemon` when another daemon already holds the socket lock.
#[derive(Debug)]
pub struct AlreadyRunningError(pub String);

impl std::fmt::Display for AlreadyRunningError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for AlreadyRunningError {}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct DaemonStoredConfig {
    pub relay_url: Option<String>,
    pub insecure_skip_tls_verify: bool,
    pub tls_pinned_cert_sha256: Option<String>,
    pub tls_custom_ca_pem: Option<String>,
    pub display_name: Option<String>,
    pub listen_port: Option<u16>,
    pub update_channel: UpdateChannel,
    pub update_source: UpdateSource,
    pub trusted_release_pubkeys: Vec<String>,
    pub auto_upgrade: AutoUpgradePolicy,
    pub auto_upgrade_interval_secs: Option<u64>,
    /// Explicitly opt in to permitting unsigned dev binary pushes over E2EE (default: false).
    pub allow_unsigned_push: bool,
    /// Restore previously persisted sessions from `<config_dir>/sessions.json` on cold startup (default: true).
    pub restore_sessions_on_start: bool,
    /// Automatically execute verified OSC 7577 resume commands during cold restore (default: true).
    /// When `false`, cold restore still reopens every window in its last known working directory.
    pub restore_osc7577_programs: bool,
}

impl Default for DaemonStoredConfig {
    fn default() -> Self {
        Self {
            relay_url: None,
            insecure_skip_tls_verify: false,
            tls_pinned_cert_sha256: None,
            tls_custom_ca_pem: None,
            display_name: None,
            listen_port: None,
            update_channel: UpdateChannel::default(),
            update_source: UpdateSource::default(),
            trusted_release_pubkeys: Vec::new(),
            auto_upgrade: AutoUpgradePolicy::default(),
            auto_upgrade_interval_secs: None,
            allow_unsigned_push: false,
            restore_sessions_on_start: true,
            restore_osc7577_programs: true,
        }
    }
}

impl DaemonStoredConfig {
    pub fn load(path: &Path) -> Self {
        std::fs::read_to_string(path)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default()
    }

    pub fn save(&self, path: &Path) -> Result<()> {
        if let Some(p) = path.parent()
            && !p.as_os_str().is_empty()
        {
            std::fs::create_dir_all(p)?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o700));
            }
        }
        let payload = serde_json::to_string_pretty(self)?;
        let tmp = path.with_extension(format!("tmp.{}", ulid::Ulid::new()));
        let mut opts = std::fs::OpenOptions::new();
        opts.create_new(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
        }
        let write_res = (|| -> Result<()> {
            let mut f = opts.open(&tmp)?;
            f.write_all(payload.as_bytes())?;
            f.sync_all()?;
            std::fs::rename(&tmp, path)?;
            Ok(())
        })();
        if write_res.is_err() {
            let _ = std::fs::remove_file(&tmp);
        }
        write_res
    }

    pub fn resolve_tls_trust(&self, cli_insecure: bool) -> TlsTrustMode {
        if let Some(ref hex_pin) = self.tls_pinned_cert_sha256 {
            let trimmed = hex_pin.trim();
            if !trimmed.is_empty() {
                if let Ok(pin_bytes) = decode_32(trimmed) {
                    return TlsTrustMode::PinnedSha256(pin_bytes);
                }
                warn!(
                    "configured tls_pinned_cert_sha256 is malformed; failing closed to DefaultRoots"
                );
                return TlsTrustMode::DefaultRoots;
            }
        }
        if let Some(ref ca) = self.tls_custom_ca_pem {
            let trimmed = ca.trim();
            if !trimmed.is_empty() {
                if trimmed.contains("BEGIN CERTIFICATE") {
                    return TlsTrustMode::CustomCaPem(trimmed.as_bytes().to_vec());
                } else if let Ok(pem_bytes) = std::fs::read(trimmed) {
                    return TlsTrustMode::CustomCaPem(pem_bytes);
                } else {
                    warn!(
                        "failed reading configured tls_custom_ca_pem '{}'; failing closed to DefaultRoots",
                        trimmed
                    );
                    return TlsTrustMode::DefaultRoots;
                }
            }
        }
        if cli_insecure || self.insecure_skip_tls_verify {
            TlsTrustMode::InsecureSkipCertOnly
        } else {
            TlsTrustMode::DefaultRoots
        }
    }
}

pub struct DaemonOptions {
    pub identity: NodeIdentity,
    pub config_dir: PathBuf,
    pub listen_addr: SocketAddr,
    pub socket_path: PathBuf,
    pub relay_url: Option<String>,
    pub insecure_skip_tls_verify: bool,
    pub generation: u64,
    pub restore_state: Option<UpgradeHandoffState>,
    /// Whether cold startup (when `restore_state` is `None`) may restore persisted sessions from `sessions.json`.
    pub restore_sessions: bool,
    /// Optional rollback notice when this process came back via emergency startup rollback.
    pub last_rollback: Option<RollbackNotice>,
    /// Optional extra trusted peers (e.g. for direct LAN tests without relay).
    pub extra_trusted_peers: Vec<(NodeId, [u8; 32])>,
}

#[derive(Debug, Clone, Default)]
pub struct UpgradeRequest {
    pub binary_path: Option<PathBuf>,
    pub rollback_binary: Option<PathBuf>,
    pub restore_dest_on_rollback: Option<PathBuf>,
}

struct RelayRuntimeStatus {
    connected: bool,
    carrier: Option<String>,
}

pub struct RunningDaemon {
    pub node_id: NodeId,
    pub config_dir: PathBuf,
    pub direct_addr: SocketAddr,
    pub socket_path: PathBuf,
    pub relay_url: Option<String>,
    pub insecure_skip_tls_verify: bool,
    pub generation: u64,
    pub manager: HostManager,
    pub upgrade_rx: mpsc::Receiver<UpgradeRequest>,
    pub shutdown_rx: mpsc::Receiver<()>,
    shutdown_clear_sessions: Arc<AtomicBool>,
    session_store: Arc<SessionStore>,
    _socket_lock: std::fs::File,
    acceptors_cancel: CancellationToken,
    tasks: Vec<tokio::task::JoinHandle<()>>,
}

impl RunningDaemon {
    pub fn should_clear_sessions_on_shutdown(&self) -> bool {
        self.shutdown_clear_sessions.load(Ordering::Acquire)
    }

    /// Performs a zero-downtime `execve` hot upgrade, keeping all live PTYs and child shells alive!
    pub async fn execute_hot_upgrade(self, binary_override: Option<PathBuf>) -> Result<()> {
        self.execute_hot_upgrade_with_plan(UpgradeRequest {
            binary_path: binary_override,
            rollback_binary: None,
            restore_dest_on_rollback: None,
        })
        .await
    }

    /// Performs a zero-downtime `execve` hot upgrade with optional automatic startup rollback metadata.
    pub async fn execute_hot_upgrade_with_plan(self, req: UpgradeRequest) -> Result<()> {
        let target_bin = match req.binary_path {
            Some(p) => p,
            None => resolve_stable_exe_path()?,
        };
        // Validate binary BEFORE freezing any live PTYs or tearing down listeners!
        validate_exec_binary(&target_bin)?;

        info!(
            "starting zero-downtime hot upgrade -> {} (generation {} -> {})",
            target_bin.display(),
            self.generation,
            self.generation + 1
        );

        // Stop accepting new Unix/Direct/Relay requests BEFORE freezing windows so no new
        // window can be spawned during the window between `freeze_all_for_upgrade` and `execve`!
        self.acceptors_cancel.cancel();
        tokio::time::sleep(Duration::from_millis(20)).await;

        let handoff_windows = self.manager.freeze_all_for_upgrade().await?;
        // Flush `sessions.json` AFTER freezing windows (so final `tail_batch` bytes are included)
        // and freeze the store so aborting tasks cannot overwrite it before `execve`.
        if let Err(e) = self
            .session_store
            .flush_and_freeze(self.manager.snapshot_persisted_windows(false))
            .await
        {
            warn!("failed flushing sessions.json before hot upgrade: {e}");
        }
        let state = UpgradeHandoffState {
            generation: self.generation + 1,
            listen_addr: self.direct_addr.to_string(),
            socket_path: self.socket_path.to_string_lossy().to_string(),
            relay_url: self.relay_url.clone(),
            insecure_skip_tls_verify: self.insecure_skip_tls_verify,
            windows: handoff_windows,
        };

        let state_path = self.config_dir.join("upgrade-state.bin");
        state.write_to_file(&state_path)?;

        // Abort remaining tasks & drop flock so the new binary can rebind TCP + Unix socket immediately.
        for t in self.tasks {
            t.abort();
        }
        drop(self._socket_lock);
        tokio::time::sleep(Duration::from_millis(25)).await;

        let args = vec![
            target_bin.to_string_lossy().to_string(),
            "--config-dir".into(),
            self.config_dir.to_string_lossy().to_string(),
            "serve".into(),
            "--restore-state".into(),
            state_path.to_string_lossy().to_string(),
        ];

        let rollback_str = req
            .rollback_binary
            .as_ref()
            .map(|p| p.to_string_lossy().to_string());
        let restore_dest_str = req
            .restore_dest_on_rollback
            .as_ref()
            .map(|p| p.to_string_lossy().to_string());
        let env_overrides = vec![
            (ENV_ROLLBACK_BINARY, rollback_str.as_deref()),
            (ENV_ROLLBACK_RESTORE_DEST, restore_dest_str.as_deref()),
            (ENV_NO_TRAMPOLINE, Some("1")),
            // Always clear any prior rollback notice so future successful upgrades never inherit it.
            (ENV_ROLLED_BACK_FROM, None),
            (ENV_ROLLED_BACK_REASON, None),
        ];

        let res = exec_replace_with_env(&target_bin, &args, &env_overrides);
        // Only reached if execve unexpectedly failed — remove stale state file cleanly.
        let _ = std::fs::remove_file(&state_path);
        res
    }

    /// Synchronous shutdown preserved for legacy callers/tests: freezes session persistence,
    /// cancels acceptors & live window actors, aborts daemon tasks, and unlinks the Unix socket.
    pub fn shutdown(self) {
        self.session_store.freeze_sync();
        self.acceptors_cancel.cancel();
        self.manager.cancel_window_actors();
        for t in self.tasks {
            t.abort();
        }
        let _ = std::fs::remove_file(&self.socket_path);
    }

    /// Graceful async shutdown that stops accepting new client requests, atomically flushes (or
    /// clears) `sessions.json` BEFORE cancelling window actors, unlinking the Unix socket, or
    /// releasing the flock.
    pub async fn shutdown_gracefully(self, clear_sessions: bool) {
        self.acceptors_cancel.cancel();
        if clear_sessions {
            if let Err(e) = self.session_store.clear_and_freeze().await {
                warn!("failed clearing persisted sessions on shutdown: {e}");
            }
        } else if let Err(e) = self
            .session_store
            .flush_and_freeze(self.manager.snapshot_persisted_windows(true))
            .await
        {
            warn!("failed persisting sessions on shutdown: {e}");
        }
        self.manager.cancel_window_actors();
        tokio::time::sleep(Duration::from_millis(25)).await;
        for t in self.tasks {
            t.abort();
        }
        let _ = std::fs::remove_file(&self.socket_path);
        drop(self._socket_lock);
    }
}

pub async fn start_daemon(opts: DaemonOptions) -> Result<RunningDaemon> {
    let identity = Arc::new(opts.identity);
    let node_id = identity.node_id().clone();
    let generation = opts
        .restore_state
        .as_ref()
        .map(|s| s.generation)
        .unwrap_or(opts.generation.max(1));

    #[cfg(target_os = "linux")]
    let browser_helper = resolve_stable_exe_path()
        .ok()
        .or_else(|| std::env::current_exe().ok())
        .and_then(|exe| crate::manager::ensure_browser_helper(&opts.config_dir, &exe));
    #[cfg(not(target_os = "linux"))]
    let browser_helper = None;

    let stored_cfg = DaemonStoredConfig::load(&opts.config_dir.join("nyaterminald.json"));
    let tls_trust = stored_cfg.resolve_tls_trust(opts.insecure_skip_tls_verify);
    let session_store = SessionStore::new(default_sessions_path(&opts.config_dir));

    let manager = HostManager::new(node_id.clone(), opts.socket_path.clone())
        .with_browser_helper(browser_helper)
        .with_session_store(session_store.clone());

    let is_restoring = opts.restore_state.is_some();

    if let Some(parent) = opts.socket_path.parent()
        && !parent.as_os_str().is_empty()
    {
        std::fs::create_dir_all(parent)?;
    }
    // Acquire exclusive socket lock & bind listeners BEFORE adopting inherited PTY FDs so that
    // if startup fails here, every inherited PTY FD stays untouched for lossless rollback `execve`!
    // Listeners do not accept any clients until after `restore_handoff_windows` completes below.
    let socket_lock = {
        let mut acquired = None;
        let mut last_err = None;
        for _ in 0..10 {
            match acquire_socket_lock(&opts.socket_path) {
                Ok(f) => {
                    acquired = Some(f);
                    break;
                }
                Err(e) => {
                    last_err = Some(e);
                    if is_restoring {
                        tokio::time::sleep(Duration::from_millis(25)).await;
                    } else {
                        break;
                    }
                }
            }
        }
        match acquired {
            Some(f) => f,
            None => {
                let msg = last_err
                    .map(|e| e.to_string())
                    .unwrap_or_else(|| "socket lock already held".into());
                return Err(anyhow::Error::new(AlreadyRunningError(msg)));
            }
        }
    };
    let _ = std::fs::remove_file(&opts.socket_path);
    let unix_listener = UnixListener::bind(&opts.socket_path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&opts.socket_path, std::fs::Permissions::from_mode(0o600));
    }

    // Retry direct TCP bind briefly in case an in-place execve upgrade is releasing the socket.
    let mut direct_server = {
        let mut last_err = None;
        let mut bound = None;
        let attempts = if is_restoring { 20 } else { 4 };
        for _ in 0..attempts {
            match DirectServer::bind(opts.listen_addr).await {
                Ok(srv) => {
                    bound = Some(srv);
                    break;
                }
                Err(e) => {
                    last_err = Some(e);
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }
            }
        }
        match bound {
            Some(srv) => srv,
            None if opts.listen_addr.port() != 0 => {
                let fallback = SocketAddr::new(opts.listen_addr.ip(), 0);
                warn!(
                    "direct TCP port {} busy ({:?}); falling back to ephemeral port on {}",
                    opts.listen_addr, last_err, fallback
                );
                DirectServer::bind(fallback).await?
            }
            None => anyhow::bail!("direct bind failed: {:?}", last_err),
        }
    };

    // Restore inherited live PTYs (hot upgrade) OR persisted sessions (cold restart) BEFORE
    // spawning network/Unix acceptors so reconnecting clients immediately observe every window!
    let mut spawn_crash_loop_health_timer = false;
    if let Some(state) = opts.restore_state {
        let count = manager.restore_handoff_windows(state.windows).await?;
        info!(
            "hot upgrade complete (pid={}, generation={}, restored_windows={})",
            std::process::id(),
            generation,
            count
        );
    } else if opts.restore_sessions && stored_cfg.restore_sessions_on_start {
        match SessionStore::load(session_store.path()) {
            Ok(Some(persisted)) => {
                let now_unix = Utc::now().timestamp();
                let has_windows = !persisted.windows.is_empty();
                let (rapid_count, started_at, allow_osc7577_exec) = evaluate_crash_loop(
                    persisted.consecutive_rapid_restores,
                    persisted.last_restore_started_at,
                    now_unix,
                    has_windows,
                    stored_cfg.restore_osc7577_programs,
                );
                session_store.set_crash_loop_state(rapid_count, started_at);
                if has_windows {
                    if stored_cfg.restore_osc7577_programs && !allow_osc7577_exec {
                        warn!(
                            rapid_count,
                            "rapid cold-restart crash loop detected; degrading OSC 7577 restores to directory-only shells"
                        );
                    }
                    let pre_state = session_store.build_state(persisted.windows.clone());
                    if let Err(e) = session_store.write_state_locked(pre_state).await {
                        warn!("failed updating pre-restore crash-loop metadata: {e}");
                    }
                    let count = manager
                        .restore_persisted_sessions(persisted.windows, allow_osc7577_exec)
                        .await;
                    info!(
                        "cold restore complete (pid={}, restored_windows={}, osc7577_exec={})",
                        std::process::id(),
                        count,
                        allow_osc7577_exec
                    );
                    spawn_crash_loop_health_timer = true;
                }
            }
            Ok(None) => {}
            Err(e) => {
                warn!(
                    "failed loading persisted sessions from '{}': {e}; starting cleanly",
                    session_store.path().display()
                );
            }
        }
    }

    let direct_addr = direct_server.local_addr();
    let lan_endpoints = discover_lan_endpoints(direct_addr.port());
    info!(
        "nyaterminald {} (pid={}, gen={}) listening on direct={} unix={}",
        node_id,
        std::process::id(),
        generation,
        direct_addr,
        opts.socket_path.display()
    );

    let static_trusted: Arc<HashMap<NodeId, [u8; 32]>> = Arc::new({
        let mut m = HashMap::new();
        m.insert(node_id.clone(), identity.x25519_pubkey());
        for (pid, xpub) in opts.extra_trusted_peers {
            m.insert(pid, xpub);
        }
        m
    });
    let trusted_peers: Arc<RwLock<HashMap<NodeId, [u8; 32]>>> =
        Arc::new(RwLock::new((*static_trusted).clone()));
    let replay_cache = Arc::new(HandshakeReplayCache::new(4096, Duration::from_secs(300)));

    let active_direct: ActiveDirectMap = Arc::new(RwLock::new(HashMap::new()));
    let relay_status = Arc::new(RwLock::new(RelayRuntimeStatus {
        connected: false,
        carrier: None,
    }));
    let (upgrade_tx, upgrade_rx) = mpsc::channel::<UpgradeRequest>(4);
    let (shutdown_tx, shutdown_rx) = mpsc::channel::<()>(4);
    let shutdown_clear_sessions = Arc::new(AtomicBool::new(false));
    let acceptors_cancel = CancellationToken::new();

    let upgrade_ctrl = UpgradeController::new(
        SelfUpdateRuntimeConfig {
            config_dir: opts.config_dir.clone(),
            generation,
            relay_url: opts.relay_url.clone(),
            insecure_skip_tls_verify: opts.insecure_skip_tls_verify,
            update_channel: stored_cfg.update_channel,
            update_source: stored_cfg.update_source,
            trusted_release_pubkeys: stored_cfg.trusted_release_pubkeys,
            auto_upgrade: stored_cfg.auto_upgrade,
            auto_upgrade_interval_secs: stored_cfg.auto_upgrade_interval_secs.unwrap_or(6 * 3600),
            allow_unsigned_push: stored_cfg.allow_unsigned_push,
            last_rollback: opts.last_rollback,
        },
        upgrade_tx.clone(),
        manager.events_sender(),
    );
    manager.set_upgrade_controller(upgrade_ctrl.clone()).await;

    let mut tasks = Vec::new();
    // Arm the session debouncer ONLY after initial restore completes so partial restore state can
    // never overwrite `sessions.json`.
    {
        let mgr = manager.clone();
        tasks.push(
            session_store.arm_and_spawn_debouncer(acceptors_cancel.clone(), move || {
                let mgr = mgr.clone();
                async move { mgr.snapshot_persisted_windows(false).await }
            }),
        );
    }
    if spawn_crash_loop_health_timer {
        let store = session_store.clone();
        let cancel = acceptors_cancel.clone();
        tasks.push(tokio::spawn(async move {
            tokio::select! {
                _ = cancel.cancelled() => {}
                _ = tokio::time::sleep(Duration::from_secs(CRASH_LOOP_WINDOW_SECS as u64)) => {
                    store.reset_crash_loop_counter();
                }
            }
        }));
    }
    if let Some(auto_task) = upgrade_ctrl.spawn_auto_upgrade_loop() {
        tasks.push(auto_task);
    }

    // Daemon-level periodic orphan PID reaper so stubborn children from the last closed
    // window are always reaped even when 0 windows remain active.
    {
        let cancel = acceptors_cancel.clone();
        tasks.push(tokio::spawn(async move {
            let mut ticker = tokio::time::interval(Duration::from_secs(10));
            ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                tokio::select! {
                    _ = cancel.cancelled() => break,
                    _ = ticker.tick() => {
                        crate::upgrade::reap_orphan_pids();
                    }
                }
            }
        }));
    }

    // 1. Local Unix socket acceptor (IPC + local Apple/CLI clients)
    {
        let mgr = manager.clone();
        let nid = node_id.clone();
        let lan = lan_endpoints.clone();
        let rstat = relay_status.clone();
        let upg_tx = upgrade_tx.clone();
        let sht_tx = shutdown_tx.clone();
        let sht_clear = shutdown_clear_sessions.clone();
        let upg_ctrl = upgrade_ctrl.clone();
        let cancel = acceptors_cancel.clone();
        tasks.push(tokio::spawn(async move {
            loop {
                let accepted = tokio::select! {
                    _ = cancel.cancelled() => break,
                    res = unix_listener.accept() => res,
                };
                match accepted {
                    Ok((stream, _)) => {
                        let mgr = mgr.clone();
                        let nid = nid.clone();
                        let lan = lan.clone();
                        let rstat = rstat.clone();
                        let upg_tx = upg_tx.clone();
                        let sht_tx = sht_tx.clone();
                        let sht_clear = sht_clear.clone();
                        let upg_ctrl = upg_ctrl.clone();
                        let conn_cancel = cancel.clone();
                        tokio::spawn(async move {
                            handle_unix_conn(
                                stream,
                                mgr,
                                nid,
                                generation,
                                lan,
                                rstat,
                                upg_tx,
                                sht_tx,
                                sht_clear,
                                upg_ctrl,
                                conn_cancel,
                            )
                            .await;
                        });
                    }
                    Err(e) => {
                        warn!("unix accept error: {e}");
                        tokio::time::sleep(Duration::from_millis(50)).await;
                    }
                }
            }
        }));
    }

    // 2. Direct LAN TCP acceptor
    {
        let id = identity.clone();
        let mgr = manager.clone();
        let tp = trusted_peers.clone();
        let ad = active_direct.clone();
        let rc = replay_cache.clone();
        let cancel = acceptors_cancel.clone();
        tasks.push(tokio::spawn(async move {
            loop {
                let conn_opt = tokio::select! {
                    _ = cancel.cancelled() => break,
                    c = direct_server.accept() => c,
                };
                let Some(conn) = conn_opt else {
                    break;
                };
                let id = id.clone();
                let mgr = mgr.clone();
                let tp = tp.clone();
                let ad = ad.clone();
                let rc = rc.clone();
                let conn_cancel = cancel.clone();
                tokio::spawn(async move {
                    handle_direct_peer(conn, id, mgr, tp, ad, rc, conn_cancel).await;
                });
            }
        }));
    }

    // 3. Optional WSS Relay uplink loop
    if let Some(relay_url) = opts.relay_url.clone() {
        let id = identity.clone();
        let mgr = manager.clone();
        let stp = static_trusted.clone();
        let tp = trusted_peers.clone();
        let ad = active_direct.clone();
        let rstat = relay_status.clone();
        let rc = replay_cache.clone();
        let insecure = opts.insecure_skip_tls_verify;
        let listen_port = direct_addr.port();
        let cancel = acceptors_cancel.clone();

        tasks.push(tokio::spawn(async move {
            run_relay_uplink(
                id,
                relay_url,
                insecure,
                tls_trust,
                listen_port,
                mgr,
                stp,
                tp,
                ad,
                rstat,
                rc,
                cancel,
            )
            .await;
        }));
    }

    Ok(RunningDaemon {
        node_id,
        config_dir: opts.config_dir,
        direct_addr,
        socket_path: opts.socket_path,
        relay_url: opts.relay_url,
        insecure_skip_tls_verify: opts.insecure_skip_tls_verify,
        generation,
        manager,
        upgrade_rx,
        shutdown_rx,
        shutdown_clear_sessions,
        session_store,
        _socket_lock: socket_lock,
        acceptors_cancel,
        tasks,
    })
}

#[allow(clippy::too_many_arguments)]
async fn handle_unix_conn(
    mut stream: tokio::net::UnixStream,
    manager: HostManager,
    node_id: NodeId,
    generation: u64,
    lan_endpoints: Vec<String>,
    relay_status: Arc<RwLock<RelayRuntimeStatus>>,
    upgrade_tx: mpsc::Sender<UpgradeRequest>,
    shutdown_tx: mpsc::Sender<()>,
    shutdown_clear_sessions: Arc<AtomicBool>,
    upgrade_ctrl: UpgradeController,
    cancel: CancellationToken,
) {
    // Defense-in-depth on Unix: enforce same-UID peer credentials before reading any byte!
    #[cfg(unix)]
    {
        let euid = unsafe { libc::geteuid() };
        match stream.peer_cred() {
            Ok(cred) if cred.uid() == euid => {}
            Ok(cred) => {
                warn!(
                    "rejecting Unix socket connection from foreign uid={} (expected {})",
                    cred.uid(),
                    euid
                );
                return;
            }
            Err(e) => {
                warn!("failed querying Unix socket peer_cred: {e}");
                return;
            }
        }
    }

    let mut magic = [0u8; 1];
    if tokio::time::timeout(IPC_READ_TIMEOUT, stream.read_exact(&mut magic))
        .await
        .ok()
        .and_then(|r| r.ok())
        .is_none()
    {
        return;
    }

    match magic[0] {
        UNIX_MAGIC_IPC => {
            let Ok(Ok(req_bytes)) =
                tokio::time::timeout(IPC_READ_TIMEOUT, read_length_prefixed(&mut stream)).await
            else {
                return;
            };
            let mut trigger_upgrade: Option<Option<PathBuf>> = None;
            let mut trigger_shutdown = false;
            let resp = match decode_wire::<LocalIpcRequest>(&req_bytes) {
                Ok(LocalIpcRequest::ReportAgent {
                    window_id,
                    status,
                    agent_name,
                    summary,
                }) => match manager
                    .report_agent(&window_id, status, agent_name, summary)
                    .await
                {
                    Ok(()) => LocalIpcResponse::Ok,
                    Err(e) => LocalIpcResponse::Error(e.to_string()),
                },
                Ok(LocalIpcRequest::Status) => {
                    let st = relay_status.read().await;
                    LocalIpcResponse::Status {
                        node_id,
                        pid: std::process::id(),
                        generation,
                        version: env!("CARGO_PKG_VERSION").to_string(),
                        window_count: manager.window_count().await,
                        lan_endpoints,
                        relay_connected: st.connected,
                        relay_carrier: st.carrier.clone(),
                    }
                }
                Ok(LocalIpcRequest::StatusV2) => {
                    let st = relay_status.read().await;
                    LocalIpcResponse::StatusV2 {
                        node_id,
                        pid: std::process::id(),
                        generation,
                        version: env!("CARGO_PKG_VERSION").to_string(),
                        window_count: manager.window_count().await,
                        lan_endpoints,
                        relay_connected: st.connected,
                        relay_carrier: st.carrier.clone(),
                        last_rollback: upgrade_ctrl.last_rollback(),
                    }
                }
                Ok(LocalIpcRequest::Upgrade { binary_path }) => {
                    let check = match &binary_path {
                        Some(p) => validate_exec_binary(Path::new(p)),
                        None => resolve_stable_exe_path().and_then(|p| validate_exec_binary(&p)),
                    };
                    match check {
                        Ok(()) => {
                            trigger_upgrade = Some(binary_path.map(PathBuf::from));
                            LocalIpcResponse::Ok
                        }
                        Err(e) => LocalIpcResponse::Error(e.to_string()),
                    }
                }
                Ok(LocalIpcRequest::StartSelfUpdate {
                    channel,
                    source,
                    target_version,
                    force,
                }) => {
                    let eff_channel = channel.unwrap_or(upgrade_ctrl.config().update_channel);
                    let req = StartUpgradeRequest {
                        target_version,
                        source: UpgradeSource::Channel {
                            channel: eff_channel,
                            source,
                        },
                        force,
                    };
                    match upgrade_ctrl.start_upgrade(req).await {
                        Ok(started) => LocalIpcResponse::UpgradeStarted(started),
                        Err(e) => LocalIpcResponse::Error(e.to_string()),
                    }
                }
                Ok(LocalIpcRequest::StartSelfUpdateV2 {
                    channel,
                    source,
                    target_version,
                    force,
                    insecure,
                }) => {
                    let eff_channel = channel.unwrap_or(upgrade_ctrl.config().update_channel);
                    let req = StartUpgradeRequest {
                        target_version,
                        source: UpgradeSource::Channel {
                            channel: eff_channel,
                            source,
                        },
                        force,
                    };
                    match upgrade_ctrl
                        .start_upgrade_with_opts(req, insecure, None)
                        .await
                    {
                        Ok(started) => LocalIpcResponse::UpgradeStarted(started),
                        Err(e) => LocalIpcResponse::Error(e.to_string()),
                    }
                }
                Ok(LocalIpcRequest::UpgradeStatus) => {
                    LocalIpcResponse::UpgradeStatus(upgrade_ctrl.upgrade_status().await)
                }
                Ok(LocalIpcRequest::Shutdown) => {
                    trigger_shutdown = true;
                    LocalIpcResponse::Ok
                }
                Ok(LocalIpcRequest::ShutdownAndClear) => {
                    shutdown_clear_sessions.store(true, Ordering::Release);
                    trigger_shutdown = true;
                    LocalIpcResponse::Ok
                }
                Ok(LocalIpcRequest::OpenUrl { window_id, url }) => {
                    match manager.open_url(&window_id, url).await {
                        Ok(()) => LocalIpcResponse::Ok,
                        Err(e) => LocalIpcResponse::Error(e.to_string()),
                    }
                }
                Err(e) => LocalIpcResponse::Error(e.to_string()),
            };
            if let Ok(b) = encode_wire(&resp) {
                let _ =
                    tokio::time::timeout(IPC_READ_TIMEOUT, write_length_prefixed(&mut stream, &b))
                        .await;
                let _ = stream.flush().await;
            }
            if let Some(bin) = trigger_upgrade {
                let _ = upgrade_tx
                    .send(UpgradeRequest {
                        binary_path: bin,
                        rollback_binary: None,
                        restore_dest_on_rollback: None,
                    })
                    .await;
            } else if trigger_shutdown {
                let _ = shutdown_tx.send(()).await;
            }
        }
        UNIX_MAGIC_CLIENT => {
            let (mut reader, mut writer) = stream.into_split();
            let sub_id = manager.next_sub_id();
            let local_client_id = NodeId(format!("{}-local-{}", node_id.0, sub_id));
            let (tx, mut rx) = mpsc::channel::<(LaneId, AppMessage)>(512);

            let writer_task = tokio::spawn(async move {
                while let Some((lane, msg)) = rx.recv().await {
                    if let Ok(bytes) = encode_wire(&(lane, msg))
                        && write_length_prefixed(&mut writer, &bytes).await.is_err()
                    {
                        break;
                    }
                }
            });

            loop {
                let frame_res = tokio::select! {
                    _ = cancel.cancelled() => break,
                    _ = tx.closed() => break,
                    res = read_length_prefixed(&mut reader) => res,
                };
                match frame_res {
                    Ok(frame) => {
                        if let Ok((_lane, msg)) = decode_wire::<(LaneId, AppMessage)>(&frame) {
                            manager
                                .handle_app_message_with_proto(
                                    &local_client_id,
                                    sub_id,
                                    PROTOCOL_VERSION,
                                    PROTOCOL_VERSION,
                                    msg,
                                    tx.clone(),
                                )
                                .await;
                        } else {
                            break;
                        }
                    }
                    Err(_) => break,
                }
            }

            writer_task.abort();
            manager
                .detach_client_session(&local_client_id, sub_id)
                .await;
        }
        _ => {}
    }
}

async fn handle_direct_peer(
    conn: DirectPeerConn,
    identity: Arc<NodeIdentity>,
    manager: HostManager,
    trusted_peers: Arc<RwLock<HashMap<NodeId, [u8; 32]>>>,
    active_direct: ActiveDirectMap,
    replay_cache: Arc<HandshakeReplayCache>,
    cancel: CancellationToken,
) {
    let Ok(Some((_lane, init_pkt))) =
        tokio::time::timeout(Duration::from_secs(5), conn.recv()).await
    else {
        conn.close();
        return;
    };

    let initiator_node = match &init_pkt {
        E2eePacket::HandshakeInit { initiator_node, .. }
        | E2eePacket::HandshakeInitV4 { initiator_node, .. } => initiator_node.clone(),
        _ => {
            conn.close();
            return;
        }
    };

    let expected_x = {
        let tp = trusted_peers.read().await;
        tp.get(&initiator_node).copied()
    };
    let Some(expected_x) = expected_x else {
        warn!(
            "rejecting unapproved direct peer {} from {}",
            initiator_node,
            conn.remote_addr()
        );
        conn.close();
        return;
    };

    let (e2ee, resp_pkt) = match E2eeSession::accept_responder_with_replay_cache(
        &identity,
        init_pkt,
        Some(expected_x),
        Some(&replay_cache),
    ) {
        Ok(res) => res,
        Err(e) => {
            warn!("direct Noise handshake failed from {}: {e}", initiator_node);
            conn.close();
            return;
        }
    };

    if conn.send(LaneId::HANDSHAKE, &resp_pkt).await.is_err() {
        conn.close();
        return;
    }

    let peer_proto = e2ee.negotiated_protocol_version();
    info!(
        "accepted direct peer {} (proto v{}) via {} ({})",
        initiator_node,
        peer_proto,
        conn.kind().as_str(),
        conn.remote_addr()
    );

    let sub_id = manager.next_sub_id();
    {
        let mut ad = active_direct.write().await;
        ad.entry(initiator_node.clone())
            .or_default()
            .push((sub_id, conn.clone()));
    }

    let (out_tx, mut out_rx) = mpsc::channel::<(LaneId, AppMessage)>(512);
    let conn_writer = conn.clone();
    let e2ee_writer = e2ee.clone();
    let peer_writer = initiator_node.clone();
    let writer_task = tokio::spawn(async move {
        while let Some((lane, msg)) = out_rx.recv().await {
            let pkt = match e2ee_writer.seal(lane, msg) {
                Ok(p) => p,
                Err(e) => {
                    warn!(
                        "direct seal failed for peer {}: {e}; disconnecting peer",
                        peer_writer
                    );
                    break;
                }
            };
            if conn_writer.send(lane, &pkt).await.is_err() {
                break;
            }
        }
    });

    let mut ack_interval = tokio::time::interval(ACK_FLUSH_INTERVAL);
    ack_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut evicted_priors = false;

    loop {
        tokio::select! {
            _ = cancel.cancelled() => break,
            _ = out_tx.closed() => break,
            _ = ack_interval.tick(), if peer_proto >= 4 => {
                let acks = e2ee.take_pending_acks();
                if !acks.is_empty() {
                    let _ = out_tx.try_send((LaneId::CONTROL, AppMessage::LaneAckBatch { acks }));
                }
            }
            next = conn.recv() => {
                let Some((lane, pkt)) = next else { break; };
                match pkt {
                    E2eePacket::SessionPing { session_id, nonce }
                        if e2ee.accepts_session_id(session_id) =>
                    {
                        let _ = conn
                            .send(lane, &E2eePacket::SessionPong { session_id, nonce })
                            .await;
                    }
                    E2eePacket::RekeyInitV4 { .. } => {
                        match e2ee.accept_rekey_v4(&identity, pkt, Some(&replay_cache)) {
                            Ok(resp) => {
                                let _ = conn.send(LaneId::HANDSHAKE, &resp).await;
                            }
                            Err(e) => {
                                debug!("direct rekey rejected from {}: {e}", initiator_node);
                            }
                        }
                    }
                    E2eePacket::Cipher { .. } => match e2ee.open_on_lane(lane, pkt) {
                        Ok(msgs) => {
                            if !evicted_priors {
                                evicted_priors = true;
                                let stale: Vec<DirectPeerConn> = {
                                    let mut ad = active_direct.write().await;
                                    if let Some(list) = ad.get_mut(&initiator_node) {
                                        let mut to_close = Vec::new();
                                        list.retain(|(sid, c)| {
                                            if *sid != sub_id {
                                                to_close.push(c.clone());
                                                false
                                            } else {
                                                true
                                            }
                                        });
                                        to_close
                                    } else {
                                        Vec::new()
                                    }
                                };
                                for old_conn in stale {
                                    old_conn.close();
                                }
                            }
                            for (_l, msg) in msgs {
                                manager
                                    .handle_app_message_with_proto(
                                        &initiator_node,
                                        sub_id,
                                        peer_proto,
                                        peer_proto,
                                        msg,
                                        out_tx.clone(),
                                    )
                                    .await;
                            }
                        }
                        Err(E2eeError::LaneReorderOverflow(ov_lane)) => {
                            if ov_lane.priority() >= 3 {
                                warn!(
                                    "direct peer {} bulk lane {} reorder overflow; closing lane",
                                    initiator_node, ov_lane.0
                                );
                                e2ee.close_lane(ov_lane);
                            } else {
                                warn!(
                                    "direct peer {} critical lane {} (prio {}) reorder overflow; disconnecting peer",
                                    initiator_node,
                                    ov_lane.0,
                                    ov_lane.priority()
                                );
                                break;
                            }
                        }
                        Err(e) => debug!("direct decrypt error from {}: {e}", initiator_node),
                    },
                    _ => {}
                }
            }
        }
    }

    writer_task.abort();
    conn.close();
    {
        let mut ad = active_direct.write().await;
        if let Some(list) = ad.get_mut(&initiator_node) {
            list.retain(|(sid, c)| *sid != sub_id && !c.is_closed());
            if list.is_empty() {
                ad.remove(&initiator_node);
            }
        }
    }
    manager.detach_client_session(&initiator_node, sub_id).await;
}

struct RelayPeerHandle {
    session: Arc<E2eeSession>,
    sub_id: u64,
    out_tx: mpsc::Sender<(LaneId, AppMessage)>,
    in_tx: mpsc::Sender<AppMessage>,
    worker_task: tokio::task::JoinHandle<()>,
    writer_task: tokio::task::JoinHandle<()>,
}

fn jittered_backoff(base: Duration) -> Duration {
    let ms = base.as_millis() as f64;
    let rand_u16 = (ulid::Ulid::new().0 & 0xFFFF) as f64;
    let factor = 0.80 + (rand_u16 / 65535.0) * 0.40;
    Duration::from_millis((ms * factor).max(100.0) as u64)
}

#[allow(clippy::too_many_arguments)]
async fn run_relay_uplink(
    identity: Arc<NodeIdentity>,
    relay_url: String,
    insecure_skip_tls_verify: bool,
    tls_trust: TlsTrustMode,
    listen_port: u16,
    manager: HostManager,
    static_trusted: Arc<HashMap<NodeId, [u8; 32]>>,
    trusted_peers: Arc<RwLock<HashMap<NodeId, [u8; 32]>>>,
    active_direct: ActiveDirectMap,
    relay_status: Arc<RwLock<RelayRuntimeStatus>>,
    replay_cache: Arc<HandshakeReplayCache>,
    cancel: CancellationToken,
) {
    let mut backoff = Duration::from_secs(1);

    loop {
        if cancel.is_cancelled() {
            break;
        }
        let lan = discover_lan_endpoints(listen_port);
        let cfg = RelayConnectConfig {
            relay_url: relay_url.clone(),
            insecure_skip_tls_verify,
            capabilities: Capabilities {
                host: true,
                client: false,
            },
            lan_endpoints: lan,
            node_version: env!("CARGO_PKG_VERSION").to_string(),
        };

        let conn_res = tokio::select! {
            _ = cancel.cancelled() => break,
            res = connect_relay_with_trust(&identity, &cfg, Some(&tls_trust), Duration::from_secs(8)) => res,
        };

        match conn_res {
            Ok(conn) => {
                let connected_at = tokio::time::Instant::now();
                let relay_proto = conn.negotiated_protocol_version();
                info!(
                    "connected to relay {} via wss (proto v{})",
                    relay_url, relay_proto
                );
                {
                    let mut st = relay_status.write().await;
                    st.connected = true;
                    st.carrier = Some("wss".into());
                }
                let removed = if relay_proto >= 4 {
                    update_trusted_from_dir_v4(
                        &static_trusted,
                        &trusted_peers,
                        conn.initial_directory_v4(),
                    )
                    .await
                } else {
                    update_trusted_from_dir(
                        &static_trusted,
                        &trusted_peers,
                        conn.initial_directory(),
                    )
                    .await
                };
                disconnect_direct_peers(&active_direct, &removed).await;

                run_relay_session_loop(
                    &identity,
                    &conn,
                    &manager,
                    &static_trusted,
                    &trusted_peers,
                    &active_direct,
                    &replay_cache,
                    &cancel,
                )
                .await;

                {
                    let mut st = relay_status.write().await;
                    st.connected = false;
                    st.carrier = None;
                }

                if cancel.is_cancelled() {
                    break;
                }
                // Prevent zero-backoff reconnect storms if relay drops immediately post-auth!
                if connected_at.elapsed() >= Duration::from_secs(15) {
                    backoff = Duration::from_secs(1);
                } else {
                    let wait = jittered_backoff(backoff);
                    tokio::select! {
                        _ = cancel.cancelled() => break,
                        _ = tokio::time::sleep(wait) => {}
                    }
                    backoff = (backoff * 2).min(Duration::from_secs(30));
                }
            }
            Err(e) => {
                let wait = jittered_backoff(backoff);
                warn!(
                    "relay connect failed ({relay_url}): {e}; retrying in {:?}",
                    wait
                );
                tokio::select! {
                    _ = cancel.cancelled() => break,
                    _ = tokio::time::sleep(wait) => {}
                }
                backoff = (backoff * 2).min(Duration::from_secs(30));
            }
        }
    }
}

async fn disconnect_direct_peers(active_direct: &ActiveDirectMap, removed: &[NodeId]) {
    if removed.is_empty() {
        return;
    }
    let mut ad = active_direct.write().await;
    for nid in removed {
        if let Some(conns) = ad.remove(nid) {
            for (_, c) in conns {
                c.close();
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn run_relay_session_loop(
    identity: &Arc<NodeIdentity>,
    conn: &RelayConnection,
    manager: &HostManager,
    static_trusted: &Arc<HashMap<NodeId, [u8; 32]>>,
    trusted_peers: &Arc<RwLock<HashMap<NodeId, [u8; 32]>>>,
    active_direct: &ActiveDirectMap,
    replay_cache: &Arc<HandshakeReplayCache>,
    cancel: &CancellationToken,
) {
    let relay_proto = conn.negotiated_protocol_version();
    let mut last_dir_seq: u64 = conn.initial_directory_seq();
    let mut peers: HashMap<NodeId, RelayPeerHandle> = HashMap::new();
    let mut ping_interval = tokio::time::interval(Duration::from_secs(5));
    ping_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut ack_interval = tokio::time::interval(ACK_FLUSH_INTERVAL);
    ack_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut last_pong = tokio::time::Instant::now();
    let mut ping_nonce: u64 = 1;

    loop {
        tokio::select! {
            _ = cancel.cancelled() => {
                conn.close();
                break;
            }
            _ = ack_interval.tick() => {
                let mut dead_peers = Vec::new();
                for (nid, st) in &peers {
                    if st.out_tx.is_closed() || st.in_tx.is_closed() {
                        dead_peers.push(nid.clone());
                        continue;
                    }
                    if st.session.negotiated_protocol_version() >= 4 {
                        let acks = st.session.take_pending_acks();
                        if !acks.is_empty() {
                            let _ = st.out_tx.try_send((LaneId::CONTROL, AppMessage::LaneAckBatch { acks }));
                        }
                    }
                }
                for nid in dead_peers {
                    if let Some(st) = peers.remove(&nid) {
                        warn!("pruning dead relayed peer {nid} (writer or worker task exited)");
                        st.worker_task.abort();
                        st.writer_task.abort();
                        manager.detach_client_session(&nid, st.sub_id).await;
                    }
                }
            }
            msg = conn.recv() => {
                let Some(wire) = msg else { break; };
                match wire {
                    RelayWire::Pong { .. } => {
                        last_pong = tokio::time::Instant::now();
                    }
                    RelayWire::DirectoryUpdate { nodes } => {
                        let removed = update_trusted_from_dir(static_trusted, trusted_peers, &nodes).await;
                        disconnect_direct_peers(active_direct, &removed).await;
                        for nid in removed {
                            if let Some(st) = peers.remove(&nid) {
                                st.worker_task.abort();
                                st.writer_task.abort();
                                manager.detach_client_session(&nid, st.sub_id).await;
                            }
                        }
                    }
                    RelayWire::DirectoryUpdateV4 { seq, nodes } => {
                        if seq > 0 && seq <= last_dir_seq {
                            debug!("ignoring stale DirectoryUpdateV4 seq={seq} (last={last_dir_seq})");
                            continue;
                        }
                        if seq > 0 {
                            last_dir_seq = seq;
                        }
                        let removed = update_trusted_from_dir_v4(static_trusted, trusted_peers, &nodes).await;
                        disconnect_direct_peers(active_direct, &removed).await;
                        for nid in removed {
                            if let Some(st) = peers.remove(&nid) {
                                st.worker_task.abort();
                                st.writer_task.abort();
                                manager.detach_client_session(&nid, st.sub_id).await;
                            }
                        }
                    }
                    RelayWire::NodeRevoked { node_id } => {
                        info!("node {} revoked; terminating all sessions", node_id);
                        trusted_peers.write().await.remove(&node_id);
                        if let Some(st) = peers.remove(&node_id) {
                            st.worker_task.abort();
                            st.writer_task.abort();
                            manager.detach_client_session(&node_id, st.sub_id).await;
                        }
                        if let Some(conns) = active_direct.write().await.remove(&node_id) {
                            for (_, c) in conns {
                                c.close();
                            }
                        }
                    }
                    RelayWire::RelayEnvelope { src_node, lane, payload, .. } => {
                        let Ok(pkt) = decode_wire::<E2eePacket>(&payload) else {
                            continue;
                        };
                        match pkt {
                            E2eePacket::HandshakeInit {
                                ref initiator_node, ..
                            }
                            | E2eePacket::HandshakeInitV4 {
                                ref initiator_node, ..
                            } => {
                                if *initiator_node != src_node {
                                    warn!(
                                        "rejecting relayed handshake with mismatched initiator_node {} != src_node {}",
                                        initiator_node, src_node
                                    );
                                    continue;
                                }
                                let expected_x = trusted_peers.read().await.get(&src_node).copied();
                                let Some(expected_x) = expected_x else {
                                    warn!("ignoring relayed handshake from untrusted {}", src_node);
                                    continue;
                                };
                                match E2eeSession::accept_responder_with_replay_cache(
                                    identity,
                                    pkt,
                                    Some(expected_x),
                                    Some(replay_cache),
                                ) {
                                    Ok((e2ee, resp_pkt)) => {
                                        if let Ok(resp_bytes) = encode_wire(&resp_pkt) {
                                            let _ = conn.send(&RelayWire::RelayEnvelope {
                                                src_node: identity.node_id().clone(),
                                                dst_node: src_node.clone(),
                                                lane: LaneId::HANDSHAKE,
                                                payload: resp_bytes,
                                            }).await;
                                        }
                                        if let Some(prev) = peers.remove(&src_node) {
                                            prev.worker_task.abort();
                                            prev.writer_task.abort();
                                            manager.detach_client_session(&src_node, prev.sub_id).await;
                                        }
                                        let peer_proto = e2ee.negotiated_protocol_version();
                                        let sub_id = manager.next_sub_id();
                                        let (tx, mut rx) = mpsc::channel::<(LaneId, AppMessage)>(512);
                                        let conn_w = conn.clone();
                                        let my_id = identity.node_id().clone();
                                        let dst_id = src_node.clone();
                                        let e2ee_w = e2ee.clone();
                                        let writer_task = tokio::spawn(async move {
                                            while let Some((l, m)) = rx.recv().await {
                                                let sealed = match e2ee_w.seal(l, m) {
                                                    Ok(s) => s,
                                                    Err(e) => {
                                                        warn!(
                                                            "relayed seal failed for peer {}: {e}; disconnecting peer",
                                                            dst_id
                                                        );
                                                        break;
                                                    }
                                                };
                                                let Ok(b) = encode_wire(&sealed) else {
                                                    warn!(
                                                        "relayed encode_wire failed for peer {}; disconnecting peer",
                                                        dst_id
                                                    );
                                                    break;
                                                };
                                                if conn_w
                                                    .send(&RelayWire::RelayEnvelope {
                                                        src_node: my_id.clone(),
                                                        dst_node: dst_id.clone(),
                                                        lane: l,
                                                        payload: b,
                                                    })
                                                    .await
                                                    .is_err()
                                                {
                                                    break;
                                                }
                                            }
                                        });
                                        let (in_tx, mut in_rx) = mpsc::channel::<AppMessage>(256);
                                        let mgr_worker = manager.clone();
                                        let src_worker = src_node.clone();
                                        let tx_worker = tx.clone();
                                        let worker_task = tokio::spawn(async move {
                                            while let Some(m) = in_rx.recv().await {
                                                mgr_worker
                                                    .handle_app_message_with_proto(
                                                        &src_worker,
                                                        sub_id,
                                                        peer_proto,
                                                        relay_proto,
                                                        m,
                                                        tx_worker.clone(),
                                                    )
                                                    .await;
                                            }
                                        });
                                        peers.insert(src_node, RelayPeerHandle {
                                            session: e2ee,
                                            sub_id,
                                            out_tx: tx,
                                            in_tx,
                                            worker_task,
                                            writer_task,
                                        });
                                    }
                                    Err(e) => warn!("relayed Noise handshake failed from {}: {e}", src_node),
                                }
                            }
                            E2eePacket::RekeyInitV4 { .. } => {
                                if let Some(st) = peers.get(&src_node) {
                                    match st.session.accept_rekey_v4(identity, pkt, Some(replay_cache)) {
                                        Ok(resp) => {
                                            if let Ok(b) = encode_wire(&resp) {
                                                let _ = conn.send(&RelayWire::RelayEnvelope {
                                                    src_node: identity.node_id().clone(),
                                                    dst_node: src_node,
                                                    lane: LaneId::HANDSHAKE,
                                                    payload: b,
                                                }).await;
                                            }
                                        }
                                        Err(e) => {
                                            debug!("relayed rekey rejected from {}: {e}", src_node);
                                        }
                                    }
                                }
                            }
                            E2eePacket::SessionPing { session_id, nonce } => {
                                if let Some(st) = peers.get(&src_node)
                                    && st.session.accepts_session_id(session_id)
                                    && let Ok(b) = encode_wire(&E2eePacket::SessionPong { session_id, nonce })
                                {
                                    let _ = conn.send(&RelayWire::RelayEnvelope {
                                        src_node: identity.node_id().clone(),
                                        dst_node: src_node,
                                        lane,
                                        payload: b,
                                    }).await;
                                }
                            }
                            E2eePacket::Cipher { .. } => {
                                let mut disconnect_peer = false;
                                if let Some(st) = peers.get(&src_node) {
                                    if st.out_tx.is_closed() || st.in_tx.is_closed() {
                                        disconnect_peer = true;
                                    } else {
                                        match st.session.open_on_lane(lane, pkt) {
                                            Ok(msgs) => {
                                                for (_l, m) in msgs {
                                                    if st.in_tx.try_send(m).is_err() {
                                                        warn!(
                                                            "relayed peer {} inbound queue saturated (256) or closed; detaching peer",
                                                            src_node
                                                        );
                                                        disconnect_peer = true;
                                                        break;
                                                    }
                                                }
                                            }
                                            Err(E2eeError::LaneReorderOverflow(ov_lane)) => {
                                                if ov_lane.priority() >= 3 {
                                                    warn!(
                                                        "relayed peer {} bulk lane {} reorder overflow; closing lane",
                                                        src_node, ov_lane.0
                                                    );
                                                    st.session.close_lane(ov_lane);
                                                } else {
                                                    warn!(
                                                        "relayed peer {} critical lane {} (prio {}) reorder overflow; detaching peer",
                                                        src_node,
                                                        ov_lane.0,
                                                        ov_lane.priority()
                                                    );
                                                    disconnect_peer = true;
                                                }
                                            }
                                            Err(e) => {
                                                debug!("relayed decrypt error from {}: {e}", src_node);
                                            }
                                        }
                                    }
                                }
                                if disconnect_peer
                                    && let Some(st) = peers.remove(&src_node)
                                {
                                    st.worker_task.abort();
                                    st.writer_task.abort();
                                    manager.detach_client_session(&src_node, st.sub_id).await;
                                }
                            }
                            _ => {}
                        }
                    }
                    _ => {}
                }
            }
            _ = ping_interval.tick() => {
                if last_pong.elapsed() > Duration::from_secs(15) {
                    conn.close();
                    break;
                }
                ping_nonce += 1;
                let ts_ms = chrono::Utc::now().timestamp_millis() as u64;
                if conn.send(&RelayWire::Ping { nonce: ping_nonce, ts_ms }).await.is_err() {
                    break;
                }
            }
        }
    }

    for (pid, st) in peers {
        st.worker_task.abort();
        st.writer_task.abort();
        manager.detach_client_session(&pid, st.sub_id).await;
    }
}

/// Replaces directory-sourced trusted peers cleanly (preserving static local/test peers) and
/// returns any previously-trusted peer IDs that were revoked/removed while offline.
async fn update_trusted_from_dir(
    static_trusted: &HashMap<NodeId, [u8; 32]>,
    trusted: &Arc<RwLock<HashMap<NodeId, [u8; 32]>>>,
    nodes: &[NodeInfo],
) -> Vec<NodeId> {
    let mut next = static_trusted.clone();
    for n in nodes {
        next.insert(n.node_id.clone(), n.x25519_pubkey);
    }
    let mut map = trusted.write().await;
    let removed: Vec<NodeId> = map
        .keys()
        .filter(|id| !next.contains_key(*id))
        .cloned()
        .collect();
    *map = next;
    removed
}

/// Protocol v4 directory update enforcing Ed25519 `identity_binding_sig` verification for every
/// v4 peer so a compromised relay cannot substitute X25519 static keys.
async fn update_trusted_from_dir_v4(
    static_trusted: &HashMap<NodeId, [u8; 32]>,
    trusted: &Arc<RwLock<HashMap<NodeId, [u8; 32]>>>,
    nodes: &[NodeInfoV4],
) -> Vec<NodeId> {
    let mut next = static_trusted.clone();
    for entry in nodes {
        let info = &entry.info;
        if entry.protocol_version >= 4 {
            if !entry.identity_binding_sig.is_empty()
                && verify_identity_binding_sig(
                    &info.node_id,
                    &info.ed25519_pubkey,
                    &info.x25519_pubkey,
                    &entry.identity_binding_sig,
                )
                .is_ok()
            {
                next.insert(info.node_id.clone(), info.x25519_pubkey);
            } else {
                warn!(
                    "rejecting v4 directory peer {} with missing or invalid identity_binding_sig",
                    info.node_id
                );
            }
        } else {
            // Rolling-upgrade compatibility for v0.3.x nodes without binding sigs.
            next.insert(info.node_id.clone(), info.x25519_pubkey);
        }
    }
    let mut map = trusted.write().await;
    let removed: Vec<NodeId> = map
        .keys()
        .filter(|id| !next.contains_key(*id))
        .cloned()
        .collect();
    *map = next;
    removed
}

pub fn default_config_dir() -> PathBuf {
    dirs::config_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join("nyaterminal")
}

pub fn default_socket_path(config_dir: &Path) -> PathBuf {
    config_dir.join("nyaterminald.sock")
}

pub fn default_listen_addr(port: u16) -> SocketAddr {
    SocketAddr::from(([0, 0, 0, 0], port))
}

pub const fn default_port() -> u16 {
    DEFAULT_DAEMON_PORT
}

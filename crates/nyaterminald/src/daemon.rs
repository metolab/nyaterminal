use crate::manager::HostManager;
use crate::self_update::{SelfUpdateRuntimeConfig, UpgradeController};
use crate::upgrade::{
    acquire_socket_lock, exec_replace_with_env, resolve_stable_exe_path, validate_exec_binary,
    UpgradeHandoffState, ENV_NO_TRAMPOLINE, ENV_ROLLBACK_BINARY, ENV_ROLLBACK_RESTORE_DEST,
};
use anyhow::Result;
use nyaterminal_crypto::NodeIdentity;
use nyaterminal_proto::{
    decode_wire, encode_wire, AppMessage, AutoUpgradePolicy, Capabilities, E2eePacket, LaneId,
    LocalIpcRequest, LocalIpcResponse, NodeId, NodeInfo, RelayWire, StartUpgradeRequest,
    UpdateChannel, UpdateSource, UpgradeSource, DEFAULT_DAEMON_PORT,
};
use nyaterminal_transport::{
    connect_relay, discover_lan_endpoints, read_length_prefixed, write_length_prefixed,
    DirectPeerConn, DirectServer, E2eeSession, RelayConnectConfig, RelayConnection,
};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UnixListener;
use tokio::sync::{mpsc, RwLock};
use tracing::{debug, info, warn};

pub const UNIX_MAGIC_IPC: u8 = 0x01;
pub const UNIX_MAGIC_CLIENT: u8 = 0x02;

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
#[serde(default)]
pub struct DaemonStoredConfig {
    pub relay_url: Option<String>,
    pub insecure_skip_tls_verify: bool,
    pub display_name: Option<String>,
    pub listen_port: Option<u16>,
    pub update_channel: UpdateChannel,
    pub update_source: UpdateSource,
    pub trusted_release_pubkeys: Vec<String>,
    pub auto_upgrade: AutoUpgradePolicy,
    pub auto_upgrade_interval_secs: Option<u64>,
}

impl DaemonStoredConfig {
    pub fn load(path: &Path) -> Self {
        std::fs::read_to_string(path)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default()
    }

    pub fn save(&self, path: &Path) -> Result<()> {
        if let Some(p) = path.parent() {
            std::fs::create_dir_all(p)?;
        }
        std::fs::write(path, serde_json::to_string_pretty(self)?)?;
        Ok(())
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
    _socket_lock: std::fs::File,
    tasks: Vec<tokio::task::JoinHandle<()>>,
}

impl RunningDaemon {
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

        let handoff_windows = self.manager.freeze_all_for_upgrade().await?;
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

        // Abort listeners & drop flock so the new binary can rebind TCP + Unix socket immediately.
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
        ];

        let res = exec_replace_with_env(&target_bin, &args, &env_overrides);
        // Only reached if execve unexpectedly failed — remove stale state file cleanly.
        let _ = std::fs::remove_file(&state_path);
        res
    }

    pub fn shutdown(self) {
        for t in self.tasks {
            t.abort();
        }
        let _ = std::fs::remove_file(&self.socket_path);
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

    let manager = HostManager::new(node_id.clone(), opts.socket_path.clone())
        .with_browser_helper(browser_helper);

    let is_restoring = opts.restore_state.is_some();

    if let Some(parent) = opts.socket_path.parent() {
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
        acquired.ok_or_else(|| last_err.unwrap())?
    };
    let _ = std::fs::remove_file(&opts.socket_path);
    let unix_listener = UnixListener::bind(&opts.socket_path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ =
            std::fs::set_permissions(&opts.socket_path, std::fs::Permissions::from_mode(0o600));
    }

    // Retry direct TCP bind briefly in case an in-place execve upgrade is releasing the socket.
    // If a non-zero default port is still busy (e.g. shared-network containers or multiple users),
    // fall back cleanly to an ephemeral port instead of crash-looping.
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

    // Restore inherited live PTYs BEFORE spawning network/Unix acceptors so reconnecting clients
    // immediately observe every surviving window!
    if let Some(state) = opts.restore_state {
        let count = manager.restore_handoff_windows(state.windows).await?;
        info!(
            "hot upgrade complete (pid={}, generation={}, restored_windows={})",
            std::process::id(),
            generation,
            count
        );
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

    let active_direct: Arc<RwLock<HashMap<NodeId, Vec<DirectPeerConn>>>> =
        Arc::new(RwLock::new(HashMap::new()));
    let relay_status = Arc::new(RwLock::new(RelayRuntimeStatus {
        connected: false,
        carrier: None,
    }));
    let (upgrade_tx, upgrade_rx) = mpsc::channel::<UpgradeRequest>(4);
    let (shutdown_tx, shutdown_rx) = mpsc::channel::<()>(4);

    let stored_cfg = DaemonStoredConfig::load(&opts.config_dir.join("nyaterminald.json"));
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
            auto_upgrade_interval_secs: stored_cfg
                .auto_upgrade_interval_secs
                .unwrap_or(6 * 3600),
        },
        upgrade_tx.clone(),
        manager.events_sender(),
    );
    manager.set_upgrade_controller(upgrade_ctrl.clone()).await;

    let mut tasks = Vec::new();
    if let Some(auto_task) = upgrade_ctrl.spawn_auto_upgrade_loop() {
        tasks.push(auto_task);
    }

    // 1. Local Unix socket acceptor (IPC reports/status/upgrade/self-update/shutdown + local direct Apple/CLI clients)
    {
        let mgr = manager.clone();
        let nid = node_id.clone();
        let lan = lan_endpoints.clone();
        let rstat = relay_status.clone();
        let upg_tx = upgrade_tx.clone();
        let sht_tx = shutdown_tx.clone();
        let upg_ctrl = upgrade_ctrl.clone();
        tasks.push(tokio::spawn(async move {
            loop {
                match unix_listener.accept().await {
                    Ok((stream, _)) => {
                        let mgr = mgr.clone();
                        let nid = nid.clone();
                        let lan = lan.clone();
                        let rstat = rstat.clone();
                        let upg_tx = upg_tx.clone();
                        let sht_tx = sht_tx.clone();
                        let upg_ctrl = upg_ctrl.clone();
                        tokio::spawn(async move {
                            handle_unix_conn(
                                stream, mgr, nid, generation, lan, rstat, upg_tx, sht_tx, upg_ctrl,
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
        tasks.push(tokio::spawn(async move {
            while let Some(conn) = direct_server.accept().await {
                let id = id.clone();
                let mgr = mgr.clone();
                let tp = tp.clone();
                let ad = ad.clone();
                tokio::spawn(async move {
                    handle_direct_peer(conn, id, mgr, tp, ad).await;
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
        let insecure = opts.insecure_skip_tls_verify;
        let listen_port = direct_addr.port();

        tasks.push(tokio::spawn(async move {
            run_relay_uplink(
                id,
                relay_url,
                insecure,
                listen_port,
                mgr,
                stp,
                tp,
                ad,
                rstat,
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
        _socket_lock: socket_lock,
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
    upgrade_ctrl: UpgradeController,
) {
    let mut magic = [0u8; 1];
    if stream.read_exact(&mut magic).await.is_err() {
        return;
    }
    match magic[0] {
        UNIX_MAGIC_IPC => {
            let Ok(req_bytes) = read_length_prefixed(&mut stream).await else {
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
                Ok(LocalIpcRequest::UpgradeStatus) => {
                    LocalIpcResponse::UpgradeStatus(upgrade_ctrl.upgrade_status().await)
                }
                Ok(LocalIpcRequest::Shutdown) => {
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
                let _ = write_length_prefixed(&mut stream, &b).await;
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
                    if let Ok(bytes) = encode_wire(&(lane, msg)) {
                        if write_length_prefixed(&mut writer, &bytes).await.is_err() {
                            break;
                        }
                    }
                }
            });

            while let Ok(frame) = read_length_prefixed(&mut reader).await {
                if let Ok((_lane, msg)) = decode_wire::<(LaneId, AppMessage)>(&frame) {
                    manager
                        .handle_app_message(&local_client_id, sub_id, msg, tx.clone())
                        .await;
                } else {
                    break;
                }
            }

            writer_task.abort();
            manager.detach_client_session(&local_client_id, sub_id).await;
        }
        _ => {}
    }
}

async fn handle_direct_peer(
    conn: DirectPeerConn,
    identity: Arc<NodeIdentity>,
    manager: HostManager,
    trusted_peers: Arc<RwLock<HashMap<NodeId, [u8; 32]>>>,
    active_direct: Arc<RwLock<HashMap<NodeId, Vec<DirectPeerConn>>>>,
) {
    let Ok(Some((_lane, init_pkt))) =
        tokio::time::timeout(Duration::from_secs(5), conn.recv()).await
    else {
        conn.close();
        return;
    };

    let initiator_node = match &init_pkt {
        E2eePacket::HandshakeInit { initiator_node, .. } => initiator_node.clone(),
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

    let (e2ee, resp_pkt) = match E2eeSession::accept_responder(&identity, init_pkt, Some(expected_x))
    {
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

    info!(
        "accepted direct peer {} via {} ({})",
        initiator_node,
        conn.kind().as_str(),
        conn.remote_addr()
    );

    {
        let mut ad = active_direct.write().await;
        ad.entry(initiator_node.clone()).or_default().push(conn.clone());
    }

    let sub_id = manager.next_sub_id();
    let (out_tx, mut out_rx) = mpsc::channel::<(LaneId, AppMessage)>(512);
    let conn_writer = conn.clone();
    let e2ee_writer = e2ee.clone();
    let writer_task = tokio::spawn(async move {
        while let Some((lane, msg)) = out_rx.recv().await {
            if let Ok(pkt) = e2ee_writer.seal(lane, msg) {
                if conn_writer.send(lane, &pkt).await.is_err() {
                    break;
                }
            }
        }
    });

    while let Some((lane, pkt)) = conn.recv().await {
        match pkt {
            E2eePacket::SessionPing { session_id, nonce } => {
                let _ = conn
                    .send(lane, &E2eePacket::SessionPong { session_id, nonce })
                    .await;
            }
            E2eePacket::Cipher { .. } => match e2ee.open(pkt) {
                Ok(msgs) => {
                    for (_l, msg) in msgs {
                        manager
                            .handle_app_message(&initiator_node, sub_id, msg, out_tx.clone())
                            .await;
                    }
                }
                Err(e) => debug!("direct decrypt error from {}: {e}", initiator_node),
            },
            _ => {}
        }
    }

    writer_task.abort();
    conn.close();
    // Prune closed direct connections from active_direct so long-lived daemons never leak handles.
    {
        let mut ad = active_direct.write().await;
        if let Some(list) = ad.get_mut(&initiator_node) {
            list.retain(|c| !c.is_closed());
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
    in_tx: mpsc::UnboundedSender<AppMessage>,
    worker_task: tokio::task::JoinHandle<()>,
    writer_task: tokio::task::JoinHandle<()>,
}

#[allow(clippy::too_many_arguments)]
async fn run_relay_uplink(
    identity: Arc<NodeIdentity>,
    relay_url: String,
    insecure_skip_tls_verify: bool,
    listen_port: u16,
    manager: HostManager,
    static_trusted: Arc<HashMap<NodeId, [u8; 32]>>,
    trusted_peers: Arc<RwLock<HashMap<NodeId, [u8; 32]>>>,
    active_direct: Arc<RwLock<HashMap<NodeId, Vec<DirectPeerConn>>>>,
    relay_status: Arc<RwLock<RelayRuntimeStatus>>,
) {
    let mut backoff = Duration::from_secs(1);

    loop {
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

        match connect_relay(&identity, &cfg, Duration::from_secs(8)).await {
            Ok(conn) => {
                let connected_at = tokio::time::Instant::now();
                info!("connected to relay {} via wss", relay_url);
                {
                    let mut st = relay_status.write().await;
                    st.connected = true;
                    st.carrier = Some("wss".into());
                }
                let removed = update_trusted_from_dir(
                    &static_trusted,
                    &trusted_peers,
                    conn.initial_directory(),
                )
                .await;
                disconnect_direct_peers(&active_direct, &removed).await;

                run_relay_session_loop(
                    &identity,
                    &conn,
                    &manager,
                    &static_trusted,
                    &trusted_peers,
                    &active_direct,
                )
                .await;

                {
                    let mut st = relay_status.write().await;
                    st.connected = false;
                    st.carrier = None;
                }

                // Prevent zero-backoff reconnect storms if relay drops immediately post-auth!
                if connected_at.elapsed() >= Duration::from_secs(15) {
                    backoff = Duration::from_secs(1);
                } else {
                    tokio::time::sleep(backoff).await;
                    backoff = (backoff * 2).min(Duration::from_secs(30));
                }
            }
            Err(e) => {
                warn!("relay connect failed ({relay_url}): {e}; retrying in {:?}", backoff);
                tokio::time::sleep(backoff).await;
                backoff = (backoff * 2).min(Duration::from_secs(30));
            }
        }
    }
}

async fn disconnect_direct_peers(
    active_direct: &Arc<RwLock<HashMap<NodeId, Vec<DirectPeerConn>>>>,
    removed: &[NodeId],
) {
    if removed.is_empty() {
        return;
    }
    let mut ad = active_direct.write().await;
    for nid in removed {
        if let Some(conns) = ad.remove(nid) {
            for c in conns {
                c.close();
            }
        }
    }
}

async fn run_relay_session_loop(
    identity: &Arc<NodeIdentity>,
    conn: &RelayConnection,
    manager: &HostManager,
    static_trusted: &Arc<HashMap<NodeId, [u8; 32]>>,
    trusted_peers: &Arc<RwLock<HashMap<NodeId, [u8; 32]>>>,
    active_direct: &Arc<RwLock<HashMap<NodeId, Vec<DirectPeerConn>>>>,
) {
    let mut peers: HashMap<NodeId, RelayPeerHandle> = HashMap::new();
    let mut ping_interval = tokio::time::interval(Duration::from_secs(5));
    let mut last_pong = tokio::time::Instant::now();
    let mut ping_nonce: u64 = 1;

    loop {
        tokio::select! {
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
                    RelayWire::NodeRevoked { node_id } => {
                        info!("node {} revoked; terminating all sessions", node_id);
                        trusted_peers.write().await.remove(&node_id);
                        if let Some(st) = peers.remove(&node_id) {
                            st.worker_task.abort();
                            st.writer_task.abort();
                            manager.detach_client_session(&node_id, st.sub_id).await;
                        }
                        if let Some(conns) = active_direct.write().await.remove(&node_id) {
                            for c in conns {
                                c.close();
                            }
                        }
                    }
                    RelayWire::RelayEnvelope { src_node, lane, payload, .. } => {
                        let Ok(pkt) = decode_wire::<E2eePacket>(&payload) else {
                            continue;
                        };
                        match pkt {
                            E2eePacket::HandshakeInit { .. } => {
                                let expected_x = trusted_peers.read().await.get(&src_node).copied();
                                let Some(expected_x) = expected_x else {
                                    warn!("ignoring relayed handshake from untrusted {}", src_node);
                                    continue;
                                };
                                match E2eeSession::accept_responder(identity, pkt, Some(expected_x)) {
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
                                        let sub_id = manager.next_sub_id();
                                        let (tx, mut rx) = mpsc::channel::<(LaneId, AppMessage)>(512);
                                        let conn_w = conn.clone();
                                        let my_id = identity.node_id().clone();
                                        let dst_id = src_node.clone();
                                        let e2ee_w = e2ee.clone();
                                        let writer_task = tokio::spawn(async move {
                                            while let Some((l, m)) = rx.recv().await {
                                                if let Ok(sealed) = e2ee_w.seal(l, m) {
                                                    if let Ok(b) = encode_wire(&sealed) {
                                                        if conn_w.send(&RelayWire::RelayEnvelope {
                                                            src_node: my_id.clone(),
                                                            dst_node: dst_id.clone(),
                                                            lane: l,
                                                            payload: b,
                                                        }).await.is_err() {
                                                            break;
                                                        }
                                                    }
                                                }
                                            }
                                        });
                                        // Per-peer inbound worker prevents slow disk RPCs from one peer
                                        // from head-of-line blocking other peers or Relay Pong heartbeats,
                                        // while unbounded delivery prevents silently dropping large E2EE
                                        // FileChunk / FinishUpload bursts over RelayWss!
                                        let (in_tx, mut in_rx) = mpsc::unbounded_channel::<AppMessage>();
                                        let mgr_worker = manager.clone();
                                        let src_worker = src_node.clone();
                                        let tx_worker = tx.clone();
                                        let worker_task = tokio::spawn(async move {
                                            while let Some(m) = in_rx.recv().await {
                                                mgr_worker
                                                    .handle_app_message(&src_worker, sub_id, m, tx_worker.clone())
                                                    .await;
                                            }
                                        });
                                        peers.insert(src_node, RelayPeerHandle {
                                            session: e2ee,
                                            sub_id,
                                            in_tx,
                                            worker_task,
                                            writer_task,
                                        });
                                    }
                                    Err(e) => warn!("relayed Noise handshake failed from {}: {e}", src_node),
                                }
                            }
                            E2eePacket::SessionPing { session_id, nonce } => {
                                // Only answer SessionPing if this peer has an active E2EE session matching `session_id`!
                                if let Some(st) = peers.get(&src_node) {
                                    if st.session.session_id() == session_id {
                                        if let Ok(b) = encode_wire(&E2eePacket::SessionPong { session_id, nonce }) {
                                            let _ = conn.send(&RelayWire::RelayEnvelope {
                                                src_node: identity.node_id().clone(),
                                                dst_node: src_node,
                                                lane,
                                                payload: b,
                                            }).await;
                                        }
                                    }
                                }
                            }
                            E2eePacket::Cipher { .. } => {
                                if let Some(st) = peers.get(&src_node) {
                                    match st.session.open(pkt) {
                                        Ok(msgs) => {
                                            for (_l, m) in msgs {
                                                let _ = st.in_tx.send(m);
                                            }
                                        }
                                        Err(e) => debug!("relayed decrypt error from {}: {e}", src_node),
                                    }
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

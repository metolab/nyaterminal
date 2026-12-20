use crate::peer::{PeerClient, TerminalStreamEvent};
use anyhow::{anyhow, Result};
use nyaterminal_crypto::NodeIdentity;
use nyaterminal_proto::{
    AgentInfo, AgentStatus, BlockedKind, Capabilities, ConflictPolicy, DaemonUpgradeProgress,
    EnrollRequest, EnrollResponse, EnrollStatusResponse, HostEvent, HostRuntimeInfo, LabelPatch,
    LaneId, ListDirResult, NodeId, NodeInfo, Platform, ReadFileResult, RelayVersionInfo, RelayWire,
    StartUpgradeRequest, StartUpgradeResponse, UpgradeArchiveFormat, UpgradeSource, UpgradeStage,
    UploadResult, WindowId, WindowInfo,
};
use nyaterminal_transport::{connect_relay, CarrierKind, RelayConnectConfig, RelayConnection};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::{mpsc, Notify, RwLock};
use tracing::{debug, info, warn};

const RELAY_HEALTHY_RESET_SECS: u64 = 15;

#[derive(Debug, Clone)]
pub struct AgentAlert {
    pub node_id: NodeId,
    pub node_name: String,
    pub window_id: WindowId,
    pub window_title: String,
    pub status: AgentStatus,
    pub blocked_kind: Option<BlockedKind>,
    pub agent_name: Option<String>,
    pub summary: Option<String>,
}

#[derive(Debug, Clone)]
pub enum FleetUpdate {
    SnapshotChanged,
    AgentAlert(AgentAlert),
    RelayStatus {
        connected: bool,
        carrier: Option<String>,
        error: Option<String>,
    },
    NodeReconnected(NodeId),
    UpgradeProgress {
        node_id: NodeId,
        progress: DaemonUpgradeProgress,
    },
}

/// Downloaded GitHub release bundle ready for Mode 2 (Client E2EE Push) to one or more hosts
/// sharing the same `(os, arch)`.
#[derive(Debug, Clone)]
pub struct DownloadedReleaseBundle {
    pub tag: String,
    pub asset_name: String,
    pub archive_bytes: Vec<u8>,
    pub sha256_hex: String,
    pub checksums_txt: Vec<u8>,
    pub checksums_sig: Option<Vec<u8>>,
}

#[derive(Debug, Clone)]
pub struct FleetSnapshot {
    pub local_node_id: NodeId,
    pub relay_connected: bool,
    pub relay_carrier: Option<String>,
    pub nodes: Vec<FleetNodeState>,
}

#[derive(Debug, Clone)]
pub struct FleetNodeState {
    pub info: NodeInfo,
    pub connected: bool,
    pub active_carrier: Option<String>,
    pub windows: Vec<WindowInfo>,
    pub upgrade: Option<DaemonUpgradeProgress>,
}

struct ActiveStream {
    node_id: NodeId,
    window_id: WindowId,
    attach_id: u64,
    peer: PeerClient,
    pump_task: tokio::task::JoinHandle<()>,
}

struct AgentStateTracker {
    known: HashMap<(NodeId, WindowId), (AgentStatus, bool)>,
}

impl AgentStateTracker {
    fn new() -> Self {
        Self {
            known: HashMap::new(),
        }
    }

    fn seed(&mut self, node_id: &NodeId, windows: &[WindowInfo]) {
        for w in windows {
            self.known
                .entry((node_id.clone(), w.window_id.clone()))
                .or_insert((w.agent.status, w.agent.unread));
        }
    }

    fn observe(
        &mut self,
        node_id: &NodeId,
        node_name: &str,
        window: &WindowInfo,
    ) -> Option<AgentAlert> {
        let key = (node_id.clone(), window.window_id.clone());
        let new_state = (window.agent.status, window.agent.unread);
        let prev = self.known.insert(key, new_state);
        // Never fire alerts on the very first observation of an existing window.
        let (prev_status, prev_unread) = prev?;
        let transitioned_to_alert = window.agent.unread
            && matches!(
                window.agent.status,
                AgentStatus::Done | AgentStatus::Waiting | AgentStatus::Error
            )
            && (prev_status != window.agent.status || !prev_unread);
        if transitioned_to_alert {
            Some(AgentAlert {
                node_id: node_id.clone(),
                node_name: node_name.to_string(),
                window_id: window.window_id.clone(),
                window_title: window.title.clone(),
                status: window.agent.status,
                blocked_kind: window.agent.blocked_kind,
                agent_name: window.agent.agent_name.clone(),
                summary: window.agent.summary.clone(),
            })
        } else {
            None
        }
    }

    fn remove_window(&mut self, node_id: &NodeId, window_id: &WindowId) {
        self.known.remove(&(node_id.clone(), window_id.clone()));
    }
}

#[derive(Clone)]
pub struct FleetEngine {
    identity: Arc<NodeIdentity>,
    nodes: Arc<RwLock<HashMap<NodeId, NodeInfo>>>,
    peers: Arc<RwLock<HashMap<NodeId, PeerClient>>>,
    windows: Arc<RwLock<HashMap<NodeId, Vec<WindowInfo>>>>,
    connecting: Arc<tokio::sync::Mutex<HashSet<NodeId>>>,
    local_socket_info: Arc<RwLock<Option<(PathBuf, String)>>>,
    relay_conn: Arc<RwLock<Option<RelayConnection>>>,
    relay_envelopes: Arc<RwLock<HashMap<NodeId, mpsc::Sender<(LaneId, Vec<u8>)>>>>,
    relay_status: Arc<RwLock<(bool, Option<String>)>>,
    relay_wake: Arc<Notify>,
    host_event_tx: mpsc::Sender<(NodeId, HostEvent)>,
    peer_closed_tx: mpsc::UnboundedSender<NodeId>,
    update_tx: tokio::sync::broadcast::Sender<FleetUpdate>,
    streams: Arc<RwLock<HashMap<u64, ActiveStream>>>,
    next_stream_token: Arc<AtomicU64>,
    relay_task: Arc<tokio::sync::Mutex<Option<tokio::task::JoinHandle<()>>>>,
    agent_tracker: Arc<tokio::sync::Mutex<AgentStateTracker>>,
    upgrade_states: Arc<RwLock<HashMap<NodeId, DaemonUpgradeProgress>>>,
}

impl FleetEngine {
    pub fn new(identity: NodeIdentity) -> Self {
        let (host_event_tx, mut host_event_rx) = mpsc::channel::<(NodeId, HostEvent)>(512);
        let (peer_closed_tx, mut peer_closed_rx) = mpsc::unbounded_channel::<NodeId>();
        let (update_tx, _) = tokio::sync::broadcast::channel(256);

        let engine = Self {
            identity: Arc::new(identity),
            nodes: Arc::new(RwLock::new(HashMap::new())),
            peers: Arc::new(RwLock::new(HashMap::new())),
            windows: Arc::new(RwLock::new(HashMap::new())),
            connecting: Arc::new(tokio::sync::Mutex::new(HashSet::new())),
            local_socket_info: Arc::new(RwLock::new(None)),
            relay_conn: Arc::new(RwLock::new(None)),
            relay_envelopes: Arc::new(RwLock::new(HashMap::new())),
            relay_status: Arc::new(RwLock::new((false, None))),
            relay_wake: Arc::new(Notify::new()),
            host_event_tx,
            peer_closed_tx,
            update_tx,
            streams: Arc::new(RwLock::new(HashMap::new())),
            next_stream_token: Arc::new(AtomicU64::new(1)),
            relay_task: Arc::new(tokio::sync::Mutex::new(None)),
            agent_tracker: Arc::new(tokio::sync::Mutex::new(AgentStateTracker::new())),
            upgrade_states: Arc::new(RwLock::new(HashMap::new())),
        };

        // Background aggregator for incoming HostEvents from all connected PeerClients.
        let eng = engine.clone();
        tokio::spawn(async move {
            while let Some((node_id, ev)) = host_event_rx.recv().await {
                eng.apply_host_event(node_id, ev).await;
            }
        });

        // Background watcher for PeerClient disconnects (remote daemon hot upgrade, TCP drop,
        // local Unix daemon hot upgrade, keepalive expiry). Evicts dead peers immediately and
        // attempts automatic reconnect if the node is still online/local.
        let eng_disc = engine.clone();
        tokio::spawn(async move {
            while let Some(node_id) = peer_closed_rx.recv().await {
                eng_disc.handle_peer_disconnected(node_id).await;
            }
        });

        engine
    }

    pub fn identity(&self) -> &NodeIdentity {
        &self.identity
    }

    pub fn subscribe_updates(&self) -> tokio::sync::broadcast::Receiver<FleetUpdate> {
        self.update_tx.subscribe()
    }

    async fn handle_peer_disconnected(&self, node_id: NodeId) {
        let removed_dead = {
            let mut peers = self.peers.write().await;
            if peers.get(&node_id).map(|p| p.is_closed()).unwrap_or(false) {
                peers.remove(&node_id);
                true
            } else {
                false
            }
        };
        if !removed_dead {
            return;
        }
        self.relay_envelopes.write().await.remove(&node_id);
        let _ = self.update_tx.send(FleetUpdate::SnapshotChanged);

        // Auto-reconnect local daemon after hot upgrade or restart, or remote online host.
        if node_id.0 == "local" {
            let local_info = self.local_socket_info.read().await.clone();
            if let Some((sock, name)) = local_info {
                let eng = self.clone();
                tokio::spawn(async move {
                    for delay_ms in [150u64, 300, 600, 1200, 2000] {
                        tokio::time::sleep(Duration::from_millis(delay_ms)).await;
                        if eng
                            .peers
                            .read()
                            .await
                            .get(&NodeId("local".into()))
                            .map(|p| !p.is_closed())
                            .unwrap_or(false)
                        {
                            return;
                        }
                        if eng.connect_local_unix(&sock, &name).await.is_ok() {
                            info!("reconnected to local nyaterminald after disconnect/upgrade");
                            return;
                        }
                    }
                });
            }
            return;
        }

        let maybe_node = self.nodes.read().await.get(&node_id).cloned();
        if let Some(node) = maybe_node {
            if node.online && node.capabilities.host {
                let eng = self.clone();
                tokio::spawn(async move {
                    for delay_ms in [350u64, 1000, 2500] {
                        tokio::time::sleep(Duration::from_millis(delay_ms)).await;
                        let still_online = eng
                            .nodes
                            .read()
                            .await
                            .get(&node.node_id)
                            .map(|n| n.online && n.capabilities.host)
                            .unwrap_or(false);
                        if !still_online {
                            return;
                        }
                        if eng
                            .peers
                            .read()
                            .await
                            .get(&node.node_id)
                            .map(|p| !p.is_closed())
                            .unwrap_or(false)
                        {
                            return;
                        }
                        let latest = eng
                            .nodes
                            .read()
                            .await
                            .get(&node.node_id)
                            .cloned()
                            .unwrap_or_else(|| node.clone());
                        if eng.connect_host_peer(latest).await.is_ok() {
                            return;
                        }
                    }
                });
            }
        }
    }

    /// Wakes relay backoff & probes all active direct/relayed peers immediately (for macOS wake
    /// from sleep or network interface changes).
    pub async fn poke_connectivity(&self) {
        self.relay_wake.notify_waiters();

        // Trigger immediate keepalive probes on all live remote peers.
        let active_peers: Vec<(NodeId, PeerClient)> = {
            let peers = self.peers.read().await;
            peers
                .iter()
                .map(|(k, v)| (k.clone(), v.clone()))
                .collect()
        };
        for (nid, peer) in active_peers {
            if peer.is_closed() {
                self.handle_peer_disconnected(nid).await;
            } else if nid.0 != "local" {
                peer.trigger_keepalive_probe();
            }
        }

        // Also retry connecting any online host node that currently has no active peer.
        let candidates: Vec<NodeInfo> = {
            let nodes = self.nodes.read().await;
            let peers = self.peers.read().await;
            nodes
                .values()
                .filter(|n| {
                    n.node_id.0 != "local"
                        && n.online
                        && n.capabilities.host
                        && !peers
                            .get(&n.node_id)
                            .map(|p| !p.is_closed())
                            .unwrap_or(false)
                })
                .cloned()
                .collect()
        };
        for node in candidates {
            let eng = self.clone();
            tokio::spawn(async move {
                let _ = eng.connect_host_peer(node).await;
            });
        }
    }

    pub async fn start_enrollment(
        &self,
        relay_url: &str,
        display_name: &str,
        is_host: bool,
        insecure: bool,
    ) -> Result<EnrollResponse> {
        let client = reqwest::Client::builder()
            .danger_accept_invalid_certs(insecure)
            .timeout(Duration::from_secs(15))
            .build()?;
        let base = relay_url.trim_end_matches('/');
        let req = EnrollRequest {
            node_id: self.identity.node_id().clone(),
            display_name: display_name.to_string(),
            ed25519_pubkey_hex: hex::encode(self.identity.ed25519_pubkey()),
            x25519_pubkey_hex: hex::encode(self.identity.x25519_pubkey()),
            platform: Platform::current(),
            capabilities: Capabilities {
                host: is_host,
                client: true,
            },
        };
        let resp: EnrollResponse = client
            .post(format!("{base}/api/enroll"))
            .json(&req)
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        Ok(resp)
    }

    pub async fn poll_enrollment(
        &self,
        relay_url: &str,
        enrollment_id: &str,
        insecure: bool,
    ) -> Result<EnrollStatusResponse> {
        let client = reqwest::Client::builder()
            .danger_accept_invalid_certs(insecure)
            .timeout(Duration::from_secs(15))
            .build()?;
        let base = relay_url.trim_end_matches('/');
        let resp: EnrollStatusResponse = client
            .get(format!("{base}/api/enroll/{enrollment_id}/status"))
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        Ok(resp)
    }

    /// Connects to a locally running `nyaterminald` over Unix socket (macOS Local machine).
    pub async fn connect_local_unix(&self, socket_path: &Path, display_name: &str) -> Result<NodeId> {
        let local_id = NodeId("local".into());
        *self.local_socket_info.write().await =
            Some((socket_path.to_path_buf(), display_name.to_string()));
        let peer = PeerClient::connect_local_unix_with_notify(
            socket_path,
            local_id.clone(),
            self.host_event_tx.clone(),
            self.peer_closed_tx.clone(),
        )
        .await?;
        let wins = match peer.list_windows().await {
            Ok(w) => w,
            Err(e) => {
                peer.close();
                return Err(e);
            }
        };
        self.agent_tracker.lock().await.seed(&local_id, &wins);

        let existing_labels = self
            .nodes
            .read()
            .await
            .get(&local_id)
            .map(|n| n.labels.clone())
            .unwrap_or_else(|| {
                BTreeMap::from([(
                    nyaterminal_proto::LABEL_GROUP.to_string(),
                    "Local".to_string(),
                )])
            });

        let info = NodeInfo {
            node_id: local_id.clone(),
            display_name: display_name.to_string(),
            ed25519_pubkey: self.identity.ed25519_pubkey(),
            x25519_pubkey: self.identity.x25519_pubkey(),
            platform: Platform::current(),
            capabilities: Capabilities {
                host: true,
                client: true,
            },
            online: true,
            last_seen_unix: chrono::Utc::now().timestamp(),
            lan_endpoints: vec![],
            public_endpoints: vec![],
            labels: existing_labels,
            relay_carrier: Some("local-unix".into()),
            version: Some(nyaterminal_proto::APP_VERSION.to_string()),
        };
        self.nodes.write().await.insert(local_id.clone(), info);
        if let Some(old) = self.peers.write().await.insert(local_id.clone(), peer) {
            old.close();
        }
        self.windows.write().await.insert(local_id.clone(), wins);
        let _ = self
            .update_tx
            .send(FleetUpdate::NodeReconnected(local_id.clone()));
        let _ = self.update_tx.send(FleetUpdate::SnapshotChanged);
        Ok(local_id)
    }

    /// Starts (or restarts) the WSS Relay connection loop, automatically connecting to all online Host peers.
    pub async fn connect_relay_loop(&self, relay_url: String, insecure_skip_tls_verify: bool) {
        let mut guard = self.relay_task.lock().await;
        if let Some(prev) = guard.take() {
            prev.abort();
        }
        // Close any previous relay connection cleanly before starting a new loop.
        if let Some(prev_conn) = self.relay_conn.write().await.take() {
            prev_conn.close();
        }
        let eng = self.clone();
        *guard = Some(tokio::spawn(async move {
            eng.run_relay_loop(relay_url, insecure_skip_tls_verify).await;
        }));
    }

    async fn run_relay_loop(self, relay_url: String, insecure_skip_tls_verify: bool) {
        let mut backoff = Duration::from_secs(1);

        loop {
            let cfg = RelayConnectConfig {
                relay_url: relay_url.clone(),
                insecure_skip_tls_verify,
                capabilities: Capabilities {
                    host: false,
                    client: true,
                },
                lan_endpoints: vec![],
            };

            match connect_relay(&self.identity, &cfg, Duration::from_secs(8)).await {
                Ok(conn) => {
                    let connected_at = tokio::time::Instant::now();
                    let carrier_str = "wss".to_string();
                    info!("client connected to relay {} via wss", relay_url);
                    *self.relay_conn.write().await = Some(conn.clone());
                    *self.relay_status.write().await = (true, Some(carrier_str.clone()));
                    let _ = self.update_tx.send(FleetUpdate::RelayStatus {
                        connected: true,
                        carrier: Some(carrier_str),
                        error: None,
                    });

                    self.reconcile_directory(conn.initial_directory().to_vec())
                        .await;

                    let mut ping_interval = tokio::time::interval(Duration::from_secs(5));
                    ping_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
                    ping_interval.tick().await;
                    let mut last_pong = tokio::time::Instant::now();
                    let mut nonce = 1u64;
                    let mut probe_deadline: Option<tokio::time::Instant> = None;

                    loop {
                        let deadline = probe_deadline.unwrap_or_else(|| {
                            tokio::time::Instant::now() + Duration::from_secs(3600)
                        });
                        let has_probe = probe_deadline.is_some();

                        tokio::select! {
                            msg = conn.recv() => {
                                let Some(wire) = msg else { break; };
                                match wire {
                                    RelayWire::Pong { .. } => {
                                        last_pong = tokio::time::Instant::now();
                                        probe_deadline = None;
                                    }
                                    RelayWire::DirectoryUpdate { nodes } => {
                                        self.reconcile_directory(nodes).await;
                                    }
                                    RelayWire::NodeRevoked { node_id } => {
                                        self.nodes.write().await.remove(&node_id);
                                        if let Some(p) = self.peers.write().await.remove(&node_id) {
                                            p.close();
                                        }
                                        self.windows.write().await.remove(&node_id);
                                        self.relay_envelopes.write().await.remove(&node_id);
                                        let _ = self.update_tx.send(FleetUpdate::SnapshotChanged);
                                    }
                                    RelayWire::RelayEnvelope { src_node, lane, payload, .. } => {
                                        let tx = self.relay_envelopes.read().await.get(&src_node).cloned();
                                        if let Some(tx) = tx {
                                            let _ = tx.send((lane, payload)).await;
                                        }
                                    }
                                    _ => {}
                                }
                            }
                            _ = self.relay_wake.notified() => {
                                nonce = nonce.wrapping_add(1);
                                let ts_ms = chrono::Utc::now().timestamp_millis() as u64;
                                if conn.send(&RelayWire::Ping { nonce, ts_ms }).await.is_err() {
                                    break;
                                }
                                if probe_deadline.is_none() {
                                    probe_deadline = Some(tokio::time::Instant::now() + Duration::from_secs(4));
                                }
                            }
                            _ = tokio::time::sleep_until(deadline), if has_probe => {
                                warn!("relay wake probe timed out; reconnecting");
                                conn.close();
                                break;
                            }
                            _ = ping_interval.tick() => {
                                if last_pong.elapsed() > Duration::from_secs(15) {
                                    conn.close();
                                    break;
                                }
                                nonce = nonce.wrapping_add(1);
                                let ts_ms = chrono::Utc::now().timestamp_millis() as u64;
                                if conn.send(&RelayWire::Ping { nonce, ts_ms }).await.is_err() {
                                    break;
                                }
                            }
                        }
                    }

                    conn.close();
                    *self.relay_conn.write().await = None;
                    *self.relay_status.write().await = (false, None);

                    // Evict all relayed PeerClients & relay envelope channels immediately so no
                    // zombie RelayWss peers linger while disconnected (DirectTcp & LocalUnix stay!).
                    self.relay_envelopes.write().await.clear();
                    {
                        let mut peers = self.peers.write().await;
                        let relayed_ids: Vec<NodeId> = peers
                            .iter()
                            .filter(|(_, p)| p.carrier() == CarrierKind::RelayWss)
                            .map(|(id, _)| id.clone())
                            .collect();
                        for id in relayed_ids {
                            if let Some(p) = peers.remove(&id) {
                                p.close();
                            }
                        }
                    }

                    let _ = self.update_tx.send(FleetUpdate::RelayStatus {
                        connected: false,
                        carrier: None,
                        error: Some("disconnected".into()),
                    });
                    let _ = self.update_tx.send(FleetUpdate::SnapshotChanged);

                    if connected_at.elapsed() >= Duration::from_secs(RELAY_HEALTHY_RESET_SECS) {
                        backoff = Duration::from_secs(1);
                    } else {
                        tokio::select! {
                            _ = tokio::time::sleep(backoff) => {}
                            _ = self.relay_wake.notified() => {
                                backoff = Duration::from_secs(1);
                            }
                        }
                        backoff = (backoff * 2).min(Duration::from_secs(20));
                    }
                }
                Err(e) => {
                    warn!("client relay connect error: {e}");
                    let _ = self.update_tx.send(FleetUpdate::RelayStatus {
                        connected: false,
                        carrier: None,
                        error: Some(e.to_string()),
                    });
                    tokio::select! {
                        _ = tokio::time::sleep(backoff) => {
                            backoff = (backoff * 2).min(Duration::from_secs(20));
                        }
                        _ = self.relay_wake.notified() => {
                            backoff = Duration::from_secs(1);
                        }
                    }
                }
            }
        }
    }

    async fn reconcile_directory(&self, dir: Vec<NodeInfo>) {
        let mut to_connect = Vec::new();
        let mut to_close = Vec::new();
        let mut removed_nodes = Vec::new();
        let mut force_reconnect_relayed = Vec::new();
        let handoff_nodes: HashSet<NodeId> = {
            let upg = self.upgrade_states.read().await;
            upg.iter()
                .filter(|(_, p)| p.stage == UpgradeStage::Handoff)
                .map(|(id, _)| id.clone())
                .collect()
        };
        {
            let mut nodes = self.nodes.write().await;
            let prev_versions: HashMap<NodeId, Option<String>> = nodes
                .iter()
                .filter(|(id, _)| id.0 != "local")
                .map(|(id, n)| (id.clone(), n.version.clone()))
                .collect();
            let prev_remote_ids: HashSet<NodeId> = prev_versions.keys().cloned().collect();
            let local_entry = nodes.get(&NodeId("local".into())).cloned();
            nodes.clear();
            if let Some(l) = local_entry {
                nodes.insert(l.node_id.clone(), l);
            }
            let mut new_remote_ids = HashSet::new();
            for n in dir {
                if n.node_id == *self.identity.node_id() {
                    continue;
                }
                new_remote_ids.insert(n.node_id.clone());
                if n.online && n.capabilities.host {
                    let version_changed = prev_versions
                        .get(&n.node_id)
                        .map(|prev| prev != &n.version)
                        .unwrap_or(false);
                    if version_changed || handoff_nodes.contains(&n.node_id) {
                        force_reconnect_relayed.push(n.node_id.clone());
                    }
                    to_connect.push(n.clone());
                } else if !n.online {
                    to_close.push(n.node_id.clone());
                }
                nodes.insert(n.node_id.clone(), n);
            }
            for old_id in prev_remote_ids {
                if !new_remote_ids.contains(&old_id) {
                    removed_nodes.push(old_id);
                }
            }
        }

        // If a remote host completed an in-place execve upgrade faster than Relay detected old TCP
        // EOF, evict any stale RelayWss E2EE session so we immediately handshake with the new process.
        if !force_reconnect_relayed.is_empty() {
            let mut peers = self.peers.write().await;
            let mut envs = self.relay_envelopes.write().await;
            for id in &force_reconnect_relayed {
                let is_relayed = peers
                    .get(id)
                    .map(|p| p.carrier() == CarrierKind::RelayWss)
                    .unwrap_or(false);
                if is_relayed {
                    if let Some(p) = peers.remove(id) {
                        p.close();
                    }
                    envs.remove(id);
                }
            }
        }

        // Disconnect offline peers cleanly, while preserving cached `windows` during transient blips
        // so the sidebar doesn't flicker empty before quick reconnect.
        if !to_close.is_empty() {
            let mut peers = self.peers.write().await;
            let mut envs = self.relay_envelopes.write().await;
            for id in &to_close {
                if let Some(p) = peers.remove(id) {
                    p.close();
                }
                envs.remove(id);
            }
        }
        // Permanently removed nodes clear everything including cached windows.
        if !removed_nodes.is_empty() {
            let mut peers = self.peers.write().await;
            let mut envs = self.relay_envelopes.write().await;
            let mut wins = self.windows.write().await;
            for id in &removed_nodes {
                if let Some(p) = peers.remove(id) {
                    p.close();
                }
                envs.remove(id);
                wins.remove(id);
            }
        }

        let _ = self.update_tx.send(FleetUpdate::SnapshotChanged);

        for node in to_connect {
            let already_connected = {
                let peers = self.peers.read().await;
                peers
                    .get(&node.node_id)
                    .map(|p| !p.is_closed())
                    .unwrap_or(false)
            };
            if already_connected {
                continue;
            }
            let eng = self.clone();
            tokio::spawn(async move {
                if let Err(e) = eng.connect_host_peer(node.clone()).await {
                    debug!("connect_host_peer {} failed: {e}", node.node_id);
                }
            });
        }
    }

    /// Connects to a Host node using Direct-first (LAN + relay-configured public endpoints, 800ms)
    /// and seamless WSS Relay E2EE fallback. Concurrent attempts for the same node are deduplicated.
    pub async fn connect_host_peer(&self, node: NodeInfo) -> Result<PeerClient> {
        {
            let mut connecting = self.connecting.lock().await;
            if !connecting.insert(node.node_id.clone()) {
                return Err(anyhow!("connect already in progress for {}", node.node_id));
            }
        }

        let res = self.connect_host_peer_inner(node.clone()).await;
        self.connecting.lock().await.remove(&node.node_id);
        res
    }

    async fn connect_host_peer_inner(&self, node: NodeInfo) -> Result<PeerClient> {
        let direct_res = if !node.lan_endpoints.is_empty() || !node.public_endpoints.is_empty() {
            PeerClient::connect_direct_with_notify(
                &self.identity,
                &node,
                Duration::from_millis(800),
                self.host_event_tx.clone(),
                self.peer_closed_tx.clone(),
            )
            .await
        } else {
            Err(anyhow!("no direct endpoints"))
        };

        let peer = match direct_res {
            Ok(p) => p,
            Err(direct_err) => {
                debug!(
                    "direct dial to {} fell back to relay: {}",
                    node.node_id, direct_err
                );
                let relay = self
                    .relay_conn
                    .read()
                    .await
                    .clone()
                    .ok_or_else(|| anyhow!("relay not connected"))?;
                let (env_tx, env_rx) = mpsc::channel(512);
                self.relay_envelopes
                    .write()
                    .await
                    .insert(node.node_id.clone(), env_tx);
                match PeerClient::connect_relayed_with_notify(
                    &self.identity,
                    &node,
                    relay,
                    env_rx,
                    Duration::from_secs(6),
                    self.host_event_tx.clone(),
                    self.peer_closed_tx.clone(),
                )
                .await
                {
                    Ok(p) => p,
                    Err(e) => {
                        self.relay_envelopes.write().await.remove(&node.node_id);
                        return Err(e);
                    }
                }
            }
        };

        let initial_windows = match peer.list_windows().await {
            Ok(w) => w,
            Err(e) => {
                peer.close();
                return Err(e);
            }
        };
        self.agent_tracker
            .lock()
            .await
            .seed(&node.node_id, &initial_windows);
        if let Some(old) = self
            .peers
            .write()
            .await
            .insert(node.node_id.clone(), peer.clone())
        {
            old.close();
        }
        self.windows
            .write()
            .await
            .insert(node.node_id.clone(), initial_windows);
        {
            let mut upg = self.upgrade_states.write().await;
            if upg
                .get(&node.node_id)
                .map(|p| p.stage == UpgradeStage::Handoff)
                .unwrap_or(false)
            {
                upg.remove(&node.node_id);
            }
        }
        let _ = self
            .update_tx
            .send(FleetUpdate::NodeReconnected(node.node_id.clone()));
        let _ = self.update_tx.send(FleetUpdate::SnapshotChanged);
        Ok(peer)
    }

    async fn apply_host_event(&self, node_id: NodeId, event: HostEvent) {
        if let HostEvent::UpgradeProgress(progress) = event {
            self.upgrade_states
                .write()
                .await
                .insert(node_id.clone(), progress.clone());
            let _ = self.update_tx.send(FleetUpdate::UpgradeProgress {
                node_id,
                progress,
            });
            let _ = self.update_tx.send(FleetUpdate::SnapshotChanged);
            return;
        }

        let node_name = self
            .nodes
            .read()
            .await
            .get(&node_id)
            .map(|n| n.display_name.clone())
            .unwrap_or_else(|| node_id.0.clone());

        let mut alerts = Vec::new();
        {
            let mut wins_map = self.windows.write().await;
            let list = wins_map.entry(node_id.clone()).or_default();
            let mut tracker = self.agent_tracker.lock().await;

            match event {
                HostEvent::WindowSnapshot { windows } => {
                    for w in &windows {
                        if let Some(a) = tracker.observe(&node_id, &node_name, w) {
                            alerts.push(a);
                        }
                    }
                    *list = windows;
                }
                HostEvent::WindowUpserted(w) => {
                    if let Some(a) = tracker.observe(&node_id, &node_name, &w) {
                        alerts.push(a);
                    }
                    if let Some(existing) = list.iter_mut().find(|x| x.window_id == w.window_id) {
                        *existing = w;
                    } else {
                        list.push(w);
                    }
                }
                HostEvent::WindowRemoved { window_id } => {
                    tracker.remove_window(&node_id, &window_id);
                    list.retain(|x| x.window_id != window_id);
                }
                HostEvent::AgentUpdated { window_id, agent } => {
                    if let Some(existing) = list.iter_mut().find(|x| x.window_id == window_id) {
                        existing.agent = agent;
                        if let Some(a) = tracker.observe(&node_id, &node_name, existing) {
                            alerts.push(a);
                        }
                    }
                }
                HostEvent::UpgradeProgress(_) => unreachable!(),
            }
        }

        for alert in alerts {
            let _ = self.update_tx.send(FleetUpdate::AgentAlert(alert));
        }
        let _ = self.update_tx.send(FleetUpdate::SnapshotChanged);
    }

    pub async fn snapshot(&self) -> FleetSnapshot {
        let (relay_connected, relay_carrier) = self.relay_status.read().await.clone();
        let nodes_map = self.nodes.read().await;
        let peers_map = self.peers.read().await;
        let wins_map = self.windows.read().await;
        let upg_map = self.upgrade_states.read().await;

        let mut nodes: Vec<FleetNodeState> = nodes_map
            .values()
            .map(|info| {
                let peer = peers_map.get(&info.node_id).filter(|p| !p.is_closed());
                FleetNodeState {
                    info: info.clone(),
                    connected: peer.is_some(),
                    active_carrier: peer.map(|p| p.carrier().as_str().to_string()),
                    windows: wins_map.get(&info.node_id).cloned().unwrap_or_default(),
                    upgrade: upg_map.get(&info.node_id).cloned(),
                }
            })
            .collect();
        nodes.sort_by(|a, b| a.info.display_name.cmp(&b.info.display_name));

        FleetSnapshot {
            local_node_id: self.identity.node_id().clone(),
            relay_connected,
            relay_carrier,
            nodes,
        }
    }

    pub async fn peer_for(&self, node_id: &NodeId) -> Result<PeerClient> {
        self.peers
            .read()
            .await
            .get(node_id)
            .filter(|p| !p.is_closed())
            .cloned()
            .ok_or_else(|| anyhow!("host node '{}' is not connected", node_id))
    }

    pub async fn create_window(
        &self,
        node_id: &NodeId,
        cols: u16,
        rows: u16,
        cwd: Option<String>,
        command: Option<Vec<String>>,
        labels: BTreeMap<String, String>,
    ) -> Result<WindowInfo> {
        let peer = self.peer_for(node_id).await?;
        peer.create_window(cols, rows, cwd, command, labels).await
    }

    pub async fn close_window(&self, node_id: &NodeId, window_id: &WindowId) -> Result<()> {
        let peer = self.peer_for(node_id).await?;
        peer.close_window(window_id.clone()).await
    }

    pub async fn patch_node_labels(&self, node_id: &NodeId, patch: LabelPatch) -> Result<()> {
        if node_id.0 == "local" {
            if let Some(n) = self.nodes.write().await.get_mut(node_id) {
                patch.apply(&mut n.labels);
            }
            let _ = self.update_tx.send(FleetUpdate::SnapshotChanged);
            return Ok(());
        }
        let relay = self
            .relay_conn
            .read()
            .await
            .clone()
            .ok_or_else(|| anyhow!("relay not connected"))?;
        relay
            .send(&RelayWire::PatchNodeLabels {
                node_id: node_id.clone(),
                patch: patch.clone(),
            })
            .await?;
        // Optimistically update local cached node labels so immediate snapshot reads reflect the
        // change without waiting for the relay's broadcast DirectoryUpdate roundtrip.
        if let Some(n) = self.nodes.write().await.get_mut(node_id) {
            patch.apply(&mut n.labels);
        }
        let _ = self.update_tx.send(FleetUpdate::SnapshotChanged);
        Ok(())
    }

    pub async fn patch_window_labels(
        &self,
        node_id: &NodeId,
        window_id: &WindowId,
        patch: LabelPatch,
    ) -> Result<WindowInfo> {
        let peer = self.peer_for(node_id).await?;
        let updated = peer.patch_window_labels(window_id.clone(), patch).await?;
        {
            let mut wins_map = self.windows.write().await;
            let list = wins_map.entry(node_id.clone()).or_default();
            if let Some(existing) = list.iter_mut().find(|x| x.window_id == updated.window_id) {
                *existing = updated.clone();
            } else {
                list.push(updated.clone());
            }
        }
        let _ = self.update_tx.send(FleetUpdate::SnapshotChanged);
        Ok(updated)
    }

    pub async fn acknowledge_agent(&self, node_id: &NodeId, window_id: &WindowId) -> Result<()> {
        let peer = self.peer_for(node_id).await?;
        peer.acknowledge_agent(window_id.clone()).await
    }

    pub async fn list_dir(&self, node_id: &NodeId, path: String) -> Result<ListDirResult> {
        let peer = self.peer_for(node_id).await?;
        peer.list_dir(path).await
    }

    pub async fn read_file_range(
        &self,
        node_id: &NodeId,
        path: String,
        offset: u64,
        length: u32,
    ) -> Result<ReadFileResult> {
        let peer = self.peer_for(node_id).await?;
        peer.read_file_range(path, offset, length).await
    }

    pub async fn upload_file(
        &self,
        node_id: &NodeId,
        local_path: &Path,
        remote_path: String,
        policy: ConflictPolicy,
    ) -> Result<UploadResult> {
        let peer = self.peer_for(node_id).await?;
        peer.upload_file(local_path, remote_path, policy).await
    }

    pub async fn upload_bytes(
        &self,
        node_id: &NodeId,
        data: &[u8],
        remote_path: String,
        policy: ConflictPolicy,
    ) -> Result<UploadResult> {
        let peer = self.peer_for(node_id).await?;
        peer.upload_bytes(data, remote_path, policy).await
    }

    /// Forces a fresh reconnect to a specific Host node (including local Unix or remote).
    pub async fn reload_node(&self, node_id: &NodeId) -> Result<()> {
        if node_id.0 == "local" {
            let local_info = self.local_socket_info.read().await.clone();
            if let Some((sock, name)) = local_info {
                let _ = self.connect_local_unix(&sock, &name).await?;
            }
            return Ok(());
        }
        if let Some(prev) = self.peers.write().await.remove(node_id) {
            prev.close();
        }
        self.relay_envelopes.write().await.remove(node_id);
        let maybe_node = self.nodes.read().await.get(node_id).cloned();
        if let Some(node) = maybe_node {
            if node.online && node.capabilities.host {
                let _ = self.connect_host_peer(node).await?;
            }
        }
        let _ = self.update_tx.send(FleetUpdate::SnapshotChanged);
        Ok(())
    }

    pub async fn download_file(
        &self,
        node_id: &NodeId,
        remote_path: String,
        local_path: &Path,
    ) -> Result<u64> {
        let peer = self.peer_for(node_id).await?;
        peer.download_file(remote_path, local_path).await
    }

    /// Attaches a terminal stream and pumps events into the C-ABI fast-path registry (`fast_path.rs`).
    /// When `resume_epoch` and `last_seq` match the daemon's active ring buffer, `nyaterminald`
    /// streams only the missing delta bytes (no `\x1bc` RIS reset), preserving local scrollback
    /// and viewport scroll position across mobile backgrounding and transient reconnects.
    #[allow(clippy::too_many_arguments)]
    pub async fn attach_terminal_fast_path(
        &self,
        node_id: &NodeId,
        window_id: &WindowId,
        cols: u16,
        rows: u16,
        take_control: bool,
        resume_epoch: Option<u64>,
        last_seq: Option<u64>,
    ) -> Result<u64> {
        let peer = self.peer_for(node_id).await?;
        let (attach_id, mut rx) = peer
            .attach_terminal_tracked(
                window_id.clone(),
                cols,
                rows,
                last_seq,
                resume_epoch,
                take_control,
            )
            .await?;
        let token = self.next_stream_token.fetch_add(1, Ordering::Relaxed);
        let sink_ready = Arc::new(Notify::new());
        let pause_notify = Arc::new(Notify::new());
        crate::fast_path::register_stream_writer(
            token,
            peer.clone(),
            window_id.clone(),
            sink_ready.clone(),
            pause_notify.clone(),
        );

        let wid = window_id.clone();
        let peer_credit = peer.clone();
        let streams_ref = self.streams.clone();
        let pump_task = tokio::spawn(async move {
            // Wait until Swift registers its C-ABI sink (with 5s safety ceiling) so zero early
            // snapshot/output chunks are dropped or buffered unnecessarily.
            if !crate::fast_path::has_sink(token) {
                let _ = tokio::time::timeout(Duration::from_secs(5), sink_ready.notified()).await;
            }

            let mut owed_credits = 0u32;
            loop {
                let should_flush_on_resume = owed_credits > 0;
                tokio::select! {
                    biased;
                    _ = pause_notify.notified(), if should_flush_on_resume => {
                        if !crate::fast_path::is_stream_paused(token) && owed_credits > 0 {
                            if peer_credit.send_credit(wid.clone(), owed_credits).await.is_ok() {
                                owed_credits = 0;
                            }
                        }
                    }
                    maybe_ev = rx.recv() => {
                        let Some(ev) = maybe_ev else {
                            break;
                        };
                        match ev {
                            TerminalStreamEvent::Snapshot {
                                epoch,
                                seq,
                                init_vt_bytes,
                                cols,
                                rows,
                                active_controller,
                                resync,
                                ..
                            } => {
                                crate::fast_path::dispatch_resize(
                                    token,
                                    cols,
                                    rows,
                                    active_controller.as_ref().map(|n| n.as_str()),
                                );
                                crate::fast_path::dispatch_bytes(
                                    token,
                                    &init_vt_bytes,
                                    true,
                                    resync,
                                    epoch,
                                    seq,
                                );
                                if resync {
                                    // Resync snapshots consume 1 server credit; replenish accurately.
                                    owed_credits = owed_credits.saturating_add(1);
                                }
                            }
                            TerminalStreamEvent::Data {
                                epoch,
                                seq_end,
                                bytes,
                                ..
                            } => {
                                crate::fast_path::dispatch_bytes(
                                    token, &bytes, false, false, epoch, seq_end,
                                );
                                owed_credits = owed_credits.saturating_add(1);
                            }
                            TerminalStreamEvent::Resize {
                                cols,
                                rows,
                                active_controller,
                                ..
                            } => {
                                crate::fast_path::dispatch_resize(
                                    token,
                                    cols,
                                    rows,
                                    active_controller.as_ref().map(|n| n.as_str()),
                                );
                            }
                            TerminalStreamEvent::Closed { exit_code } => {
                                crate::fast_path::dispatch_closed(token, exit_code.unwrap_or(-1));
                                break;
                            }
                        }

                        if owed_credits >= 16 && !crate::fast_path::is_stream_paused(token) {
                            if peer_credit.send_credit(wid.clone(), owed_credits).await.is_ok() {
                                owed_credits = 0;
                            }
                        }
                    }
                }
            }
            crate::fast_path::unregister_stream_writer(token);
            streams_ref.write().await.remove(&token);
        });

        self.streams.write().await.insert(
            token,
            ActiveStream {
                node_id: node_id.clone(),
                window_id: window_id.clone(),
                attach_id,
                peer,
                pump_task,
            },
        );
        Ok(token)
    }

    pub async fn detach_terminal_fast_path(&self, token: u64) {
        crate::fast_path::unregister_stream_writer(token);
        if let Some(st) = self.streams.write().await.remove(&token) {
            st.pump_task.abort();
            st.peer
                .detach_terminal_tracked(&st.window_id, st.attach_id)
                .await;
            let _ = st.node_id;
        }
    }

    pub async fn resize_terminal_fast_path(
        &self,
        token: u64,
        cols: u16,
        rows: u16,
        take_control: bool,
    ) -> Result<()> {
        let (peer, wid) = {
            let map = self.streams.read().await;
            let st = map
                .get(&token)
                .ok_or_else(|| anyhow!("unknown stream token {token}"))?;
            (st.peer.clone(), st.window_id.clone())
        };
        peer.send_resize(wid, cols, rows, take_control).await
    }

    pub async fn upgrade_state(&self, node_id: &NodeId) -> Option<DaemonUpgradeProgress> {
        self.upgrade_states.read().await.get(node_id).cloned()
    }

    pub async fn get_host_info(&self, node_id: &NodeId) -> Result<HostRuntimeInfo> {
        let peer = self.peer_for(node_id).await?;
        peer.get_host_info().await
    }

    pub async fn start_node_upgrade(
        &self,
        node_id: &NodeId,
        req: StartUpgradeRequest,
    ) -> Result<StartUpgradeResponse> {
        let peer = self.peer_for(node_id).await?;
        peer.start_upgrade(req).await
    }

    pub async fn cancel_node_upgrade(&self, node_id: &NodeId) -> Result<()> {
        let peer = self.peer_for(node_id).await?;
        peer.cancel_upgrade().await
    }

    /// Mode 2 (Client E2EE Push): streams a local binary or `.tar.gz` archive from disk to the
    /// remote daemon's secure staging dir and starts a zero-downtime hot upgrade.
    #[allow(clippy::too_many_arguments)]
    pub async fn push_file_and_upgrade_node(
        &self,
        node_id: &NodeId,
        local_path: &Path,
        format: UpgradeArchiveFormat,
        target_version: Option<String>,
        checksums_txt: Option<Vec<u8>>,
        checksums_sig: Option<Vec<u8>>,
        force: bool,
    ) -> Result<StartUpgradeResponse> {
        let peer = self.peer_for(node_id).await?;
        let (uploaded, sha256_hex) = peer.push_upgrade_file(local_path).await?;
        peer.start_upgrade(StartUpgradeRequest {
            target_version,
            source: UpgradeSource::StagedUpload {
                staged_path: uploaded.final_path,
                format,
                expected_sha256: Some(sha256_hex),
                checksums_txt,
                checksums_sig,
            },
            force,
        })
        .await
    }

    /// Mode 2 (Client E2EE Push): pushes an in-memory downloaded release bundle over E2EE to the
    /// target daemon and triggers a zero-downtime hot upgrade.
    pub async fn push_release_bundle_and_upgrade_node(
        &self,
        node_id: &NodeId,
        bundle: &DownloadedReleaseBundle,
        force: bool,
    ) -> Result<StartUpgradeResponse> {
        let peer = self.peer_for(node_id).await?;
        let (uploaded, sha256_hex) = peer
            .push_upgrade_bytes(&bundle.asset_name, &bundle.archive_bytes)
            .await?;
        if sha256_hex != bundle.sha256_hex {
            anyhow::bail!(
                "internal push digest mismatch: expected {}, got {sha256_hex}",
                bundle.sha256_hex
            );
        }
        peer.start_upgrade(StartUpgradeRequest {
            target_version: Some(bundle.tag.clone()),
            source: UpgradeSource::StagedUpload {
                staged_path: uploaded.final_path,
                format: UpgradeArchiveFormat::TarGz,
                expected_sha256: Some(sha256_hex),
                checksums_txt: Some(bundle.checksums_txt.clone()),
                checksums_sig: bundle.checksums_sig.clone(),
            },
            force,
        })
        .await
    }

    pub async fn fetch_relay_version(
        &self,
        relay_url: &str,
        insecure: bool,
    ) -> Result<RelayVersionInfo> {
        let client = reqwest::Client::builder()
            .danger_accept_invalid_certs(insecure)
            .timeout(Duration::from_secs(15))
            .build()?;
        let url = format!("{}/api/version", relay_url.trim_end_matches('/'));
        let resp = client.get(&url).send().await?;
        if !resp.status().is_success() {
            anyhow::bail!("GET {url} failed: HTTP {}", resp.status());
        }
        Ok(resp.json::<RelayVersionInfo>().await?)
    }

    pub async fn resolve_latest_release_tag(
        &self,
        github_repo: &str,
        mirror: Option<&str>,
        insecure: bool,
    ) -> Result<String> {
        let client = reqwest::Client::builder()
            .danger_accept_invalid_certs(insecure)
            .timeout(Duration::from_secs(20))
            .build()?;
        let repo = github_repo.trim().trim_matches('/');
        let raw_url = format!("https://github.com/{repo}/releases/latest");
        let latest_url = match mirror.map(str::trim).filter(|m| !m.is_empty()) {
            Some(m) => format!("{}/{raw_url}", m.trim_end_matches('/')),
            None => raw_url,
        };
        let resp = client.get(&latest_url).send().await?;
        if !resp.status().is_success() {
            anyhow::bail!("GET {latest_url} failed: HTTP {}", resp.status());
        }
        let final_url = resp.url().as_str().trim_end_matches('/');
        let tag = final_url.rsplit('/').next().unwrap_or("");
        if !tag.starts_with('v') {
            anyhow::bail!("failed to resolve latest release tag from '{final_url}'");
        }
        Ok(tag.to_string())
    }

    /// Downloads a `nyaterminald-{tag}-{os}-{arch}.tar.gz` release bundle + `SHA256SUMS.txt`
    /// (+ optional `SHA256SUMS.txt.sig`) on the Client machine and verifies SHA-256 locally
    /// before pushing over E2EE (Mode 2).
    #[allow(clippy::too_many_arguments)]
    pub async fn fetch_release_bundle_for_push(
        &self,
        tag: &str,
        os: &str,
        arch: &str,
        github_repo: &str,
        download_base_url: Option<&str>,
        mirror: Option<&str>,
        insecure: bool,
    ) -> Result<DownloadedReleaseBundle> {
        let client = reqwest::Client::builder()
            .danger_accept_invalid_certs(insecure)
            .timeout(Duration::from_secs(120))
            .build()?;

        let norm_tag = if tag.starts_with('v') {
            tag.to_string()
        } else {
            format!("v{tag}")
        };
        let repo = github_repo.trim().trim_matches('/');
        let raw_base = download_base_url
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| s.trim_end_matches('/').to_string())
            .unwrap_or_else(|| format!("https://github.com/{repo}/releases/download"));
        let mirrored_base = match mirror.map(str::trim).filter(|m| !m.is_empty()) {
            Some(m) => format!("{}/{raw_base}", m.trim_end_matches('/')),
            None => raw_base,
        };
        let dir_url = format!("{}/{norm_tag}", mirrored_base.trim_end_matches('/'));
        let asset_name = format!("nyaterminald-{norm_tag}-{os}-{arch}.tar.gz");

        let sums_url = format!("{dir_url}/SHA256SUMS.txt");
        let sums_resp = client.get(&sums_url).send().await?;
        if !sums_resp.status().is_success() {
            anyhow::bail!("GET {sums_url} failed: HTTP {}", sums_resp.status());
        }
        let checksums_txt = sums_resp.bytes().await?.to_vec();

        let sig_url = format!("{dir_url}/SHA256SUMS.txt.sig");
        let sig_resp = client.get(&sig_url).send().await?;
        let checksums_sig = if sig_resp.status().is_success() {
            Some(sig_resp.bytes().await?.to_vec())
        } else if sig_resp.status() == reqwest::StatusCode::NOT_FOUND {
            None
        } else {
            anyhow::bail!("GET {sig_url} failed: HTTP {}", sig_resp.status());
        };

        let expected_sha = parse_checksums_entry(&checksums_txt, &asset_name)?;
        let archive_url = format!("{dir_url}/{asset_name}");
        let arch_resp = client.get(&archive_url).send().await?;
        if !arch_resp.status().is_success() {
            anyhow::bail!("GET {archive_url} failed: HTTP {}", arch_resp.status());
        }
        let archive_bytes = arch_resp.bytes().await?.to_vec();

        let actual_sha = hex::encode(Sha256::digest(&archive_bytes));
        if actual_sha != expected_sha {
            anyhow::bail!(
                "SHA-256 verification failed for {asset_name}: expected {expected_sha}, got {actual_sha}"
            );
        }

        Ok(DownloadedReleaseBundle {
            tag: norm_tag,
            asset_name,
            archive_bytes,
            sha256_hex: actual_sha,
            checksums_txt,
            checksums_sig,
        })
    }
}

fn parse_checksums_entry(sums_bytes: &[u8], asset_name: &str) -> Result<String> {
    let text = std::str::from_utf8(sums_bytes)?;
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let mut parts = trimmed.split_whitespace();
        let (Some(hash), Some(raw_name)) = (parts.next(), parts.next()) else {
            continue;
        };
        let clean = raw_name.trim_start_matches('*').trim_start_matches("./");
        if clean == asset_name {
            return Ok(hash.to_ascii_lowercase());
        }
    }
    anyhow::bail!("entry '{asset_name}' not found in SHA256SUMS.txt")
}

pub fn load_or_create_client_identity(data_dir: &Path) -> Result<NodeIdentity> {
    let path = data_dir.join("client-identity.json");
    Ok(NodeIdentity::load_or_create(&path)?)
}

pub fn default_client_data_dir() -> PathBuf {
    dirs::config_dir()
        .unwrap_or_else(|| PathBuf::from("."))
        .join("nyaterminal-client")
}

#[allow(dead_code)]
fn _keep_agent_info(_: AgentInfo) {}

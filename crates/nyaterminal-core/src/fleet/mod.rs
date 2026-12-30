pub mod agent_tracker;
pub mod directory;
pub mod relay_loop;
pub mod upgrade;

pub use agent_tracker::AgentAlert;
pub use upgrade::DownloadedReleaseBundle;

use crate::peer::{PeerClient, TerminalStreamEvent};
use agent_tracker::AgentStateTracker;
use anyhow::{Result, anyhow};
use nyaterminal_crypto::NodeIdentity;
use nyaterminal_proto::{
    Capabilities, ConflictPolicy, DaemonUpgradeProgress, HostEvent, LabelPatch, LaneId,
    ListDirResult, NodeId, NodeInfo, PROTOCOL_VERSION, Platform, ReadFileResult, RelayWire,
    UploadResult, WindowId, WindowInfo,
};
use nyaterminal_transport::{CarrierKind, RelayConnection};
use parking_lot::Mutex as SyncMutex;
use rand::Rng;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;
use tokio::sync::{Notify, RwLock, mpsc, watch};
use tokio_util::sync::CancellationToken;

const SNAPSHOT_THROTTLE_WINDOW: Duration = Duration::from_millis(60);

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
    OpenUrl {
        node_id: NodeId,
        window_id: WindowId,
        url: String,
    },
}

#[derive(Debug, Clone)]
pub struct FleetSnapshot {
    pub snapshot_version: u64,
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

pub(crate) struct ActiveStream {
    pub(crate) node_id: NodeId,
    pub(crate) window_id: WindowId,
    pub(crate) attach_id: u64,
    pub(crate) peer: PeerClient,
    pub(crate) stream_cancel: CancellationToken,
    pub(crate) pump_task: tokio::task::JoinHandle<()>,
}

type StreamOpLocksMap = Arc<SyncMutex<HashMap<(NodeId, WindowId), Arc<tokio::sync::Mutex<()>>>>>;

struct StreamOpLockPruneGuard {
    locks: StreamOpLocksMap,
    key: (NodeId, WindowId),
}

impl Drop for StreamOpLockPruneGuard {
    fn drop(&mut self) {
        let mut map = self.locks.lock();
        if let Some(existing) = map.get(&self.key)
            && Arc::strong_count(existing) == 1
        {
            map.remove(&self.key);
        }
    }
}

pub(crate) fn jittered_duration(base: Duration) -> Duration {
    let ms = base.as_millis() as f64;
    let factor: f64 = rand::thread_rng().gen_range(0.75..=1.25);
    Duration::from_millis((ms * factor).max(50.0) as u64)
}

pub(crate) type RelayEnvelopesMap = Arc<RwLock<HashMap<NodeId, mpsc::Sender<(LaneId, Vec<u8>)>>>>;

#[derive(Clone)]
pub struct FleetEngine {
    pub(crate) identity: Arc<NodeIdentity>,
    pub(crate) client_version: String,
    pub(crate) nodes: Arc<RwLock<HashMap<NodeId, NodeInfo>>>,
    pub(crate) node_protos: Arc<RwLock<HashMap<NodeId, u16>>>,
    pub(crate) peers: Arc<RwLock<HashMap<NodeId, PeerClient>>>,
    pub(crate) windows: Arc<RwLock<HashMap<NodeId, Vec<WindowInfo>>>>,
    pub(crate) connecting: Arc<tokio::sync::Mutex<HashSet<NodeId>>>,
    pub(crate) reconnecting: Arc<tokio::sync::Mutex<HashSet<NodeId>>>,
    pub(crate) local_socket_info: Arc<RwLock<Option<(PathBuf, String)>>>,
    pub(crate) local_unix_probe_path: Arc<RwLock<Option<PathBuf>>>,
    pub(crate) relay_conn: Arc<RwLock<Option<RelayConnection>>>,
    pub(crate) relay_envelopes: RelayEnvelopesMap,
    pub(crate) relay_status: Arc<RwLock<(bool, Option<String>)>>,
    pub(crate) relay_wake: Arc<Notify>,
    pub(crate) suspended: Arc<AtomicBool>,
    pub(crate) resume_tx: Arc<watch::Sender<u64>>,
    pub(crate) host_event_tx: mpsc::Sender<(NodeId, HostEvent)>,
    pub(crate) peer_closed_tx: mpsc::UnboundedSender<NodeId>,
    pub(crate) update_tx: tokio::sync::broadcast::Sender<FleetUpdate>,
    pub(crate) streams: Arc<RwLock<HashMap<u64, ActiveStream>>>,
    pub(crate) stream_op_locks: StreamOpLocksMap,
    pub(crate) snapshot_version: Arc<AtomicU64>,
    pub(crate) snapshot_dirty: Arc<AtomicBool>,
    pub(crate) snapshot_wake: Arc<Notify>,
    pub(crate) relay_task: Arc<tokio::sync::Mutex<Option<tokio::task::JoinHandle<()>>>>,
    pub(crate) agent_tracker: Arc<tokio::sync::Mutex<AgentStateTracker>>,
    pub(crate) upgrade_states: Arc<RwLock<HashMap<NodeId, DaemonUpgradeProgress>>>,
    pub(crate) shutdown_token: CancellationToken,
    http_clients: Arc<SyncMutex<(Option<reqwest::Client>, Option<reqwest::Client>)>>,
}

impl FleetEngine {
    pub fn new(identity: NodeIdentity, client_version: impl Into<String>) -> Self {
        let (host_event_tx, mut host_event_rx) = mpsc::channel::<(NodeId, HostEvent)>(512);
        let (peer_closed_tx, mut peer_closed_rx) = mpsc::unbounded_channel::<NodeId>();
        let (update_tx, _) = tokio::sync::broadcast::channel(1024);
        let (resume_tx, _) = watch::channel(0u64);
        let shutdown_token = CancellationToken::new();

        let engine = Self {
            identity: Arc::new(identity),
            client_version: client_version.into(),
            nodes: Arc::new(RwLock::new(HashMap::new())),
            node_protos: Arc::new(RwLock::new(HashMap::new())),
            peers: Arc::new(RwLock::new(HashMap::new())),
            windows: Arc::new(RwLock::new(HashMap::new())),
            connecting: Arc::new(tokio::sync::Mutex::new(HashSet::new())),
            reconnecting: Arc::new(tokio::sync::Mutex::new(HashSet::new())),
            local_socket_info: Arc::new(RwLock::new(None)),
            local_unix_probe_path: Arc::new(RwLock::new(default_local_unix_probe_path())),
            relay_conn: Arc::new(RwLock::new(None)),
            relay_envelopes: Arc::new(RwLock::new(HashMap::new())),
            relay_status: Arc::new(RwLock::new((false, None))),
            relay_wake: Arc::new(Notify::new()),
            suspended: Arc::new(AtomicBool::new(false)),
            resume_tx: Arc::new(resume_tx),
            host_event_tx,
            peer_closed_tx,
            update_tx,
            streams: Arc::new(RwLock::new(HashMap::new())),
            stream_op_locks: Arc::new(SyncMutex::new(HashMap::new())),
            snapshot_version: Arc::new(AtomicU64::new(1)),
            snapshot_dirty: Arc::new(AtomicBool::new(false)),
            snapshot_wake: Arc::new(Notify::new()),
            relay_task: Arc::new(tokio::sync::Mutex::new(None)),
            agent_tracker: Arc::new(tokio::sync::Mutex::new(AgentStateTracker::new())),
            upgrade_states: Arc::new(RwLock::new(HashMap::new())),
            shutdown_token: shutdown_token.clone(),
            http_clients: Arc::new(SyncMutex::new((None, None))),
        };

        // 1. Background aggregator for incoming HostEvents from all connected PeerClients.
        let eng = engine.clone();
        let cancel_ev = shutdown_token.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = cancel_ev.cancelled() => break,
                    item = host_event_rx.recv() => {
                        let Some((node_id, ev)) = item else { break; };
                        eng.apply_host_event(node_id, ev).await;
                    }
                }
            }
        });

        // 2. Background watcher for PeerClient disconnects.
        let eng_disc = engine.clone();
        let cancel_disc = shutdown_token.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = cancel_disc.cancelled() => break,
                    item = peer_closed_rx.recv() => {
                        let Some(node_id) = item else { break; };
                        eng_disc.handle_peer_disconnected(node_id).await;
                    }
                }
            }
        });

        // 3. 60ms coalescing emitter for `FleetUpdate::SnapshotChanged`.
        let dirty = engine.snapshot_dirty.clone();
        let wake = engine.snapshot_wake.clone();
        let utx = engine.update_tx.clone();
        let cancel_snap = shutdown_token;
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = cancel_snap.cancelled() => break,
                    _ = wake.notified() => {}
                }
                while dirty.swap(false, Ordering::AcqRel) {
                    let _ = utx.send(FleetUpdate::SnapshotChanged);
                    tokio::select! {
                        _ = cancel_snap.cancelled() => return,
                        _ = tokio::time::sleep(SNAPSHOT_THROTTLE_WINDOW) => {}
                    }
                }
            }
        });

        engine
    }

    pub fn identity(&self) -> &NodeIdentity {
        &self.identity
    }

    /// Overrides (or disables with `None`) the local `nyaterminald.sock` path probed for
    /// transparent zero-proxy Unix socket upgrades when connecting to a matching local Host node.
    pub async fn set_local_unix_probe_path(&self, path: Option<PathBuf>) {
        *self.local_unix_probe_path.write().await = path;
    }

    pub fn subscribe_updates(&self) -> tokio::sync::broadcast::Receiver<FleetUpdate> {
        self.update_tx.subscribe()
    }

    pub fn is_suspended(&self) -> bool {
        self.suspended.load(Ordering::Acquire)
    }

    /// Bumps the monotonic snapshot version and schedules a 60ms-coalesced `SnapshotChanged` notification.
    pub(crate) fn notify_snapshot_changed(&self) {
        self.snapshot_version.fetch_add(1, Ordering::Release);
        if !self.snapshot_dirty.swap(true, Ordering::AcqRel) {
            self.snapshot_wake.notify_one();
        }
    }

    /// Returns a cached `reqwest::Client` (avoids rebuilding TLS root stores & connection pools
    /// on every enrollment poll or version check).
    pub(crate) fn http_client_for(&self, insecure: bool) -> Result<reqwest::Client> {
        let mut cache = self.http_clients.lock();
        let slot = if insecure { &mut cache.1 } else { &mut cache.0 };
        if let Some(client) = slot {
            return Ok(client.clone());
        }
        let client = reqwest::Client::builder()
            .danger_accept_invalid_certs(insecure)
            .timeout(Duration::from_secs(15))
            .build()?;
        *slot = Some(client.clone());
        Ok(client)
    }

    /// Returns a `reqwest::Client` configured for the requested `TlsTrustMode` (`DefaultRoots`,
    /// `InsecureSkipCertOnly`, `PinnedSha256`, or `CustomCaPem`).
    pub(crate) fn http_client_for_trust(
        &self,
        trust: &nyaterminal_transport::TlsTrustMode,
    ) -> Result<reqwest::Client> {
        match trust {
            nyaterminal_transport::TlsTrustMode::DefaultRoots => self.http_client_for(false),
            nyaterminal_transport::TlsTrustMode::InsecureSkipCertOnly => self.http_client_for(true),
            nyaterminal_transport::TlsTrustMode::PinnedSha256(_)
            | nyaterminal_transport::TlsTrustMode::CustomCaPem(_) => {
                let tls_cfg = nyaterminal_transport::build_rustls_client_config_with_trust(trust)
                    .map_err(|e| anyhow!("failed building TLS config: {e}"))?;
                Ok(reqwest::Client::builder()
                    .use_preconfigured_tls(tls_cfg)
                    .timeout(Duration::from_secs(15))
                    .build()?)
            }
        }
    }

    /// Suspends or resumes background network/reconnect/stream-write activity (used on iOS when
    /// entering/leaving `.background`). Lock-free and safe to invoke synchronously from any thread.
    pub fn set_suspended(&self, suspended: bool) {
        let prev = self.suspended.swap(suspended, Ordering::AcqRel);
        if prev && !suspended {
            self.resume_tx
                .send_modify(|epoch| *epoch = epoch.wrapping_add(1));
        }
    }

    pub(crate) async fn wait_while_suspended(&self) {
        let mut rx = self.resume_tx.subscribe();
        while self.suspended.load(Ordering::Acquire) && !self.shutdown_token.is_cancelled() {
            tokio::select! {
                _ = self.shutdown_token.cancelled() => break,
                res = rx.changed() => {
                    if res.is_err() {
                        break;
                    }
                }
            }
        }
    }

    /// Signals cancellation immediately (safe from synchronous `Drop` on any thread).
    pub fn shutdown_sync(&self) {
        self.shutdown_token.cancel();
        self.relay_wake.notify_waiters();
    }

    /// Gracefully shuts down all background tasks, relay connection, peers, and active streams.
    pub async fn shutdown(&self) {
        self.shutdown_token.cancel();
        if let Some(t) = self.relay_task.lock().await.take() {
            t.abort();
        }
        if let Some(c) = self.relay_conn.write().await.take() {
            c.close();
        }
        self.relay_envelopes.write().await.clear();
        for (_, p) in self.peers.write().await.drain() {
            p.close();
        }
        for (token, st) in self.streams.write().await.drain() {
            st.stream_cancel.cancel();
            crate::fast_path::unregister_stream_writer(token);
            st.pump_task.abort();
        }
    }

    /// Wakes relay backoff, probes all active direct/relayed peers immediately, probes DirectTcp
    /// upgrade for RelayWss peers, and retries connecting offline-missing online hosts.
    pub async fn poke_connectivity(&self) {
        if self.is_suspended() || self.shutdown_token.is_cancelled() {
            return;
        }
        self.relay_wake.notify_waiters();

        let active_peers: Vec<(NodeId, PeerClient)> = {
            let peers = self.peers.read().await;
            peers.iter().map(|(k, v)| (k.clone(), v.clone())).collect()
        };
        let mut relayed_probe_candidates = Vec::new();
        for (nid, peer) in active_peers {
            if peer.is_closed() {
                self.handle_peer_disconnected(nid).await;
            } else if nid.0 != "local" {
                peer.trigger_keepalive_probe();
                if peer.carrier() == CarrierKind::RelayWss {
                    relayed_probe_candidates.push(nid);
                }
            }
        }

        // Probe LAN DirectTcp upgrade in background for peers currently on RelayWss!
        if !relayed_probe_candidates.is_empty() {
            let nodes_map = self.nodes.read().await;
            for nid in relayed_probe_candidates {
                if let Some(node) = nodes_map.get(&nid)
                    && node.online
                    && (!node.lan_endpoints.is_empty() || !node.public_endpoints.is_empty())
                {
                    self.spawn_direct_upgrade_probe(node.clone());
                }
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
                        && peers.get(&n.node_id).is_none_or(|p| p.is_closed())
                })
                .cloned()
                .collect()
        };
        for node in candidates {
            let eng = self.clone();
            tokio::spawn(async move {
                if eng.connect_host_peer(node.clone()).await.is_err() {
                    eng.spawn_peer_reconnect_loop(node.node_id);
                }
            });
        }
    }

    /// Connects to a locally running `nyaterminald` over Unix socket (macOS Local machine).
    pub async fn connect_local_unix(
        &self,
        socket_path: &Path,
        display_name: &str,
    ) -> Result<NodeId> {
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

        let host_version = peer.get_host_info().await.ok().map(|i| i.version);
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
            version: host_version,
        };
        self.nodes.write().await.insert(local_id.clone(), info);
        self.node_protos
            .write()
            .await
            .insert(local_id.clone(), PROTOCOL_VERSION);
        if let Some(old) = self.peers.write().await.insert(local_id.clone(), peer) {
            old.close();
        }
        self.windows.write().await.insert(local_id.clone(), wins);
        let _ = self
            .update_tx
            .send(FleetUpdate::NodeReconnected(local_id.clone()));
        self.notify_snapshot_changed();
        Ok(local_id)
    }

    pub async fn snapshot(&self) -> FleetSnapshot {
        let ver = self.snapshot_version.load(Ordering::Acquire);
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
            snapshot_version: ver,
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
            self.notify_snapshot_changed();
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
        if let Some(n) = self.nodes.write().await.get_mut(node_id) {
            patch.apply(&mut n.labels);
        }
        self.notify_snapshot_changed();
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
        self.notify_snapshot_changed();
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

    pub async fn list_dir_v2(
        &self,
        node_id: &NodeId,
        path: String,
        max_entries: u32,
    ) -> Result<(ListDirResult, bool)> {
        let peer = self.peer_for(node_id).await?;
        peer.list_dir_v2(path, max_entries).await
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

    pub async fn read_file_range_v2(
        &self,
        node_id: &NodeId,
        path: String,
        offset: u64,
        length: u32,
        confined_root: Option<String>,
    ) -> Result<ReadFileResult> {
        let peer = self.peer_for(node_id).await?;
        peer.read_file_range_v2(path, offset, length, confined_root)
            .await
    }

    pub async fn create_dir(&self, node_id: &NodeId, path: String) -> Result<()> {
        let peer = self.peer_for(node_id).await?;
        peer.create_dir(path).await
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

    pub async fn download_file(
        &self,
        node_id: &NodeId,
        remote_path: String,
        local_path: &Path,
    ) -> Result<u64> {
        let peer = self.peer_for(node_id).await?;
        peer.download_file(remote_path, local_path).await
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
        if let Some(node) = maybe_node
            && node.online
            && node.capabilities.host
        {
            let _ = self.connect_host_peer(node).await?;
        }
        self.notify_snapshot_changed();
        Ok(())
    }

    fn stream_op_lock_for(&self, key: &(NodeId, WindowId)) -> Arc<tokio::sync::Mutex<()>> {
        let mut map = self.stream_op_locks.lock();
        map.entry(key.clone())
            .or_insert_with(|| Arc::new(tokio::sync::Mutex::new(())))
            .clone()
    }

    /// Attaches a terminal stream and pumps events into the C-ABI fast-path registry (`fast_path.rs`).
    /// Uses `watch::Receiver<bool>` for `sink_ready` and `paused`, waiting for the Swift C-ABI sink
    /// BEFORE consuming `rx` so zero early events are dropped, and triggering a fresh snapshot
    /// resync automatically if pre-sink buffering ever overflowed 2 MiB.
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
        if self.is_suspended() || self.shutdown_token.is_cancelled() {
            return Err(anyhow!("fleet engine is suspended"));
        }

        let op_key = (node_id.clone(), window_id.clone());
        let _prune_guard = StreamOpLockPruneGuard {
            locks: self.stream_op_locks.clone(),
            key: op_key.clone(),
        };
        let op_lock = self.stream_op_lock_for(&op_key);
        let _op_guard = op_lock.lock().await;

        if self.is_suspended() || self.shutdown_token.is_cancelled() {
            return Err(anyhow!("fleet engine is suspended"));
        }

        // Clean up any stale ActiveStream referencing the exact same `(node_id, window_id)`.
        let stale_tokens: Vec<u64> = {
            let map = self.streams.read().await;
            map.iter()
                .filter(|(_, s)| &s.node_id == node_id && &s.window_id == window_id)
                .map(|(&tok, _)| tok)
                .collect()
        };
        for tok in stale_tokens {
            self.detach_terminal_fast_path_locked(tok).await;
        }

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
        // Stream tokens index a process-global C-ABI `fast_path` registry, so allocate them
        // from a process-global atomic counter to prevent cross-engine token collisions.
        static NEXT_STREAM_TOKEN: AtomicU64 = AtomicU64::new(1);
        let token = NEXT_STREAM_TOKEN.fetch_add(1, Ordering::Relaxed);
        let mut handles = crate::fast_path::register_stream_writer(
            token,
            peer.clone(),
            window_id.clone(),
            self.suspended.clone(),
            cols,
            rows,
        );

        let wid = window_id.clone();
        let peer_credit = peer.clone();
        let streams_ref = self.streams.clone();
        let shutdown = self.shutdown_token.clone();
        let stream_cancel = CancellationToken::new();
        let stream_cancel_task = stream_cancel.clone();
        let init_cols = cols;
        let init_rows = rows;

        // Hold `self.streams` write lock across spawn + insert so `pump_task` can never exit
        // and remove `token` before `ActiveStream` is inserted.
        let mut streams_guard = self.streams.write().await;
        let pump_task = tokio::spawn(async move {
            // RAII guard ensures global `fast_path` writer + control registration is ALWAYS
            // released even if `pump_task` is aborted on detach or `rt.shutdown_background()`.
            struct FastPathWriterGuard {
                token: u64,
                preserve_terminal: bool,
            }
            impl Drop for FastPathWriterGuard {
                fn drop(&mut self) {
                    if self.preserve_terminal {
                        crate::fast_path::finish_stream_writer_preserve_terminal(self.token);
                    } else {
                        crate::fast_path::unregister_stream_writer(self.token);
                    }
                }
            }
            let mut writer_guard = FastPathWriterGuard {
                token,
                preserve_terminal: false,
            };

            let mut sink_ready_open = true;
            let mut paused_open = true;

            // Wait until Swift registers its C-ABI sink (with 5s safety ceiling) BEFORE
            // consuming `rx`, while immediately exiting if stream_cancel or shutdown fires!
            if !*handles.sink_ready_rx.borrow() {
                let _ = tokio::time::timeout(Duration::from_secs(5), async {
                    while !*handles.sink_ready_rx.borrow() {
                        tokio::select! {
                            biased;
                            _ = stream_cancel_task.cancelled() => return,
                            _ = shutdown.cancelled() => return,
                            res = handles.sink_ready_rx.changed() => {
                                if res.is_err() {
                                    sink_ready_open = false;
                                    return;
                                }
                            }
                        }
                    }
                })
                .await;
            }
            if stream_cancel_task.is_cancelled() || shutdown.is_cancelled() {
                streams_ref.write().await.remove(&token);
                return;
            }

            let mut awaiting_snapshot = last_seq.is_none();
            let mut fast_resume_floor = resume_epoch.zip(last_seq);
            let mut owed_credits = 0u32;
            loop {
                let should_watch_unpause = owed_credits > 0;
                tokio::select! {
                    biased;
                    _ = stream_cancel_task.cancelled() => break,
                    _ = shutdown.cancelled() => break,
                    res = handles.sink_ready_rx.changed(), if sink_ready_open => {
                        if res.is_err() {
                            sink_ready_open = false;
                        } else if *handles.sink_ready_rx.borrow()
                            && crate::fast_path::take_resync_needed(token)
                        {
                            let (c, r) = crate::fast_path::current_stream_dims(token)
                                .unwrap_or((init_cols, init_rows));
                            if peer_credit
                                .request_terminal_resync(wid.clone(), attach_id, c, r)
                                .await
                            {
                                awaiting_snapshot = true;
                                fast_resume_floor = None;
                            }
                        }
                    }
                    res = handles.paused_rx.changed(), if paused_open && should_watch_unpause => {
                        if res.is_err() {
                            paused_open = false;
                        } else if !*handles.paused_rx.borrow()
                            && owed_credits > 0
                            && peer_credit.try_send_credit(wid.clone(), owed_credits)
                        {
                            owed_credits = 0;
                        }
                    }
                    maybe_ev = rx.recv() => {
                        let Some(ev) = maybe_ev else {
                            if !stream_cancel_task.is_cancelled() && !shutdown.is_cancelled() {
                                crate::fast_path::dispatch_disconnected(token);
                                writer_guard.preserve_terminal = true;
                            }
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
                                awaiting_snapshot = false;
                                fast_resume_floor = None;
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
                                    owed_credits = owed_credits.saturating_add(1);
                                }
                            }
                            TerminalStreamEvent::Data {
                                epoch,
                                seq_end,
                                bytes,
                                ..
                            } => {
                                if awaiting_snapshot {
                                    continue;
                                }
                                if fast_resume_floor
                                    .is_some_and(|(req_epoch, req_seq)| epoch == req_epoch && seq_end <= req_seq)
                                {
                                    continue;
                                }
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
                                if awaiting_snapshot {
                                    continue;
                                }
                                crate::fast_path::dispatch_resize(
                                    token,
                                    cols,
                                    rows,
                                    active_controller.as_ref().map(|n| n.as_str()),
                                );
                            }
                            TerminalStreamEvent::Closed { exit_code } => {
                                crate::fast_path::dispatch_closed(token, exit_code.unwrap_or(-1));
                                if !stream_cancel_task.is_cancelled() && !shutdown.is_cancelled() {
                                    writer_guard.preserve_terminal = true;
                                }
                                break;
                            }
                        }

                        if owed_credits >= 16
                            && !handles.paused.load(Ordering::Acquire)
                            && peer_credit.try_send_credit(wid.clone(), owed_credits)
                        {
                            owed_credits = 0;
                        }
                    }
                }
            }
            streams_ref.write().await.remove(&token);
        });

        streams_guard.insert(
            token,
            ActiveStream {
                node_id: node_id.clone(),
                window_id: window_id.clone(),
                attach_id,
                peer,
                stream_cancel,
                pump_task,
            },
        );
        drop(streams_guard);
        Ok(token)
    }

    async fn detach_terminal_fast_path_locked(&self, token: u64) {
        if let Some(st) = self.streams.write().await.remove(&token) {
            st.stream_cancel.cancel();
            crate::fast_path::unregister_stream_writer(token);
            st.pump_task.abort();
            st.peer
                .detach_terminal_tracked(&st.window_id, st.attach_id)
                .await;
        } else {
            crate::fast_path::unregister_stream_writer(token);
        }
    }

    pub async fn detach_terminal_fast_path(&self, token: u64) {
        let key = {
            let map = self.streams.read().await;
            map.get(&token)
                .map(|st| (st.node_id.clone(), st.window_id.clone()))
        };
        if let Some(op_key) = key {
            let _prune_guard = StreamOpLockPruneGuard {
                locks: self.stream_op_locks.clone(),
                key: op_key.clone(),
            };
            let op_lock = self.stream_op_lock_for(&op_key);
            let _op_guard = op_lock.lock().await;
            self.detach_terminal_fast_path_locked(token).await;
        } else {
            crate::fast_path::unregister_stream_writer(token);
        }
    }

    pub(crate) async fn detach_streams_for_node(&self, node_id: &NodeId) {
        let tokens: Vec<u64> = {
            let map = self.streams.read().await;
            map.iter()
                .filter(|(_, st)| &st.node_id == node_id)
                .map(|(&tok, _)| tok)
                .collect()
        };
        for tok in tokens {
            self.detach_terminal_fast_path(tok).await;
        }
    }

    pub async fn resize_terminal_fast_path(
        &self,
        token: u64,
        cols: u16,
        rows: u16,
        take_control: bool,
    ) -> Result<()> {
        if self.is_suspended() || cols == 0 || rows == 0 {
            return Ok(());
        }
        let (peer, wid) = {
            let map = self.streams.read().await;
            let st = map
                .get(&token)
                .ok_or_else(|| anyhow!("unknown stream token {token}"))?;
            (st.peer.clone(), st.window_id.clone())
        };
        crate::fast_path::update_stream_dims(token, cols, rows);
        peer.send_resize(wid, cols, rows, take_control).await
    }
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

/// Resolves the default co-located `nyaterminald.sock` path probed for transparent local Unix
/// socket upgrades (`NYATERMINAL_LOCAL_SOCKET` overrides; setting it empty / `"0"` / `"off"`
/// disables auto-probing).
pub(crate) fn default_local_unix_probe_path() -> Option<PathBuf> {
    if let Some(raw) = std::env::var_os("NYATERMINAL_LOCAL_SOCKET") {
        let s = raw.to_string_lossy();
        let trimmed = s.trim();
        if trimmed.is_empty() || trimmed == "0" || trimmed.eq_ignore_ascii_case("off") {
            return None;
        }
        return Some(PathBuf::from(trimmed));
    }
    #[cfg(all(unix, not(target_os = "ios")))]
    {
        dirs::config_dir().map(|d| d.join("nyaterminal").join("nyaterminald.sock"))
    }
    #[cfg(not(all(unix, not(target_os = "ios"))))]
    {
        None
    }
}

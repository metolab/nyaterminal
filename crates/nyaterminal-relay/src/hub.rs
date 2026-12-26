use crate::db::{ApprovedNodeRecord, RelayDb};
use chrono::Utc;
use nyaterminal_crypto::{
    auth_hello_sign_payload, auth_hello_v4_sign_payload, verify_ed25519,
    verify_identity_binding_sig,
};
use nyaterminal_proto::{
    Capabilities, LaneId, MAX_LAN_ENDPOINT_BYTES, MAX_LAN_ENDPOINTS,
    MIN_SUPPORTED_PROTOCOL_VERSION, NodeId, NodeInfo, NodeInfoV4, PROTOCOL_VERSION, Platform,
    RelayWire, encode_wire,
};
use nyaterminal_transport::PriorityQueue;
use parking_lot::Mutex as SyncMutex;
use sha2::{Digest, Sha256};
use std::collections::{HashMap, VecDeque};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};
use subtle::ConstantTimeEq;
use tokio::sync::{Mutex as AsyncMutex, Notify, RwLock};
use tokio::task::JoinHandle;
use tokio_util::sync::CancellationToken;
use tracing::{debug, info, warn};

/// Per-node WSS priority queue byte budgets (16 MiB total per node across P0..P3).
pub const RELAY_NODE_QUEUE_BUDGETS: [usize; 4] = [
    2 * 1024 * 1024, // P0: Control / Handshake / Input
    6 * 1024 * 1024, // P1: Terminal Output Streams
    2 * 1024 * 1024, // P2: Events / Bulk RPC
    6 * 1024 * 1024, // P3: File Transfers
];

const V3_AUTH_REPLAY_TTL: Duration = Duration::from_secs(600);
const V3_AUTH_REPLAY_MAX_ENTRIES: usize = 8192;

/// Bounded TTL cache preventing replay of legacy v3 `AuthHello` signatures within their ±5m window.
struct V3AuthReplayCache {
    seen: HashMap<[u8; 32], Instant>,
    order: VecDeque<([u8; 32], Instant)>,
}

impl V3AuthReplayCache {
    fn new() -> Self {
        Self {
            seen: HashMap::new(),
            order: VecDeque::new(),
        }
    }

    fn check_and_insert(&mut self, sig_bytes: &[u8]) -> bool {
        let digest: [u8; 32] = Sha256::digest(sig_bytes).into();
        let now = Instant::now();
        while let Some((old, ts)) = self.order.front().copied() {
            if now.saturating_duration_since(ts) > V3_AUTH_REPLAY_TTL {
                self.order.pop_front();
                if self.seen.get(&old) == Some(&ts) {
                    self.seen.remove(&old);
                }
            } else {
                break;
            }
        }
        if let Some(&ts) = self.seen.get(&digest)
            && now.saturating_duration_since(ts) <= V3_AUTH_REPLAY_TTL
        {
            return false;
        }
        while self.seen.len() >= V3_AUTH_REPLAY_MAX_ENTRIES {
            let Some((old, ts)) = self.order.pop_front() else {
                break;
            };
            if self.seen.get(&old) == Some(&ts) {
                self.seen.remove(&old);
            }
        }
        self.seen.insert(digest, now);
        self.order.push_back((digest, now));
        true
    }
}

/// Per-node WSS priority queue sink + shutdown trigger inside the relay's live memory switch.
pub struct NodeCarrierSink {
    queue: Arc<PriorityQueue<Arc<Vec<u8>>>>,
    cancel: CancellationToken,
}

impl NodeCarrierSink {
    pub fn new(queue: Arc<PriorityQueue<Arc<Vec<u8>>>>, cancel: CancellationToken) -> Self {
        Self { queue, cancel }
    }

    pub fn send_encoded(&self, priority: u8, bytes: Arc<Vec<u8>>) -> bool {
        self.queue.push(priority, bytes)
    }

    pub fn send_wire(&self, msg: &RelayWire) -> bool {
        let Ok(bytes) = encode_wire(msg) else {
            return false;
        };
        let priority = match msg {
            RelayWire::RelayEnvelope { lane, .. } => lane.priority(),
            _ => 0,
        };
        self.queue.push(priority, Arc::new(bytes))
    }

    pub fn close(&self) {
        self.queue.close();
        self.cancel.cancel();
    }

    pub fn cancel_token(&self) -> CancellationToken {
        self.cancel.clone()
    }
}

pub struct AuthResult {
    pub node_id: NodeId,
    pub conn_seq: u64,
    pub negotiated_proto: u16,
    pub directory_seq: u64,
    pub directory_v3: Vec<NodeInfo>,
    pub directory_v4: Vec<NodeInfoV4>,
}

struct LiveNode {
    conn_seq: u64,
    negotiated_proto: u16,
    capabilities: Capabilities,
    lan_endpoints: Vec<String>,
    version: Option<String>,
    sink: Arc<NodeCarrierSink>,
}

#[derive(Clone)]
pub struct RelayHub {
    db: RelayDb,
    live: Arc<RwLock<HashMap<NodeId, LiveNode>>>,
    next_conn_seq: Arc<AtomicU64>,
    revocation_seq: Arc<AtomicU64>,
    dir_seq: Arc<AtomicU64>,
    dir_broadcast_lock: Arc<AsyncMutex<()>>,
    dir_dirty: Arc<Notify>,
    dir_pending: Arc<AtomicBool>,
    broadcaster_active: Arc<AtomicBool>,
    v3_replay: Arc<SyncMutex<V3AuthReplayCache>>,
}

impl RelayHub {
    pub fn new(db: RelayDb) -> Self {
        Self {
            db,
            live: Arc::new(RwLock::new(HashMap::new())),
            next_conn_seq: Arc::new(AtomicU64::new(1)),
            revocation_seq: Arc::new(AtomicU64::new(0)),
            dir_seq: Arc::new(AtomicU64::new(1)),
            dir_broadcast_lock: Arc::new(AsyncMutex::new(())),
            dir_dirty: Arc::new(Notify::new()),
            dir_pending: Arc::new(AtomicBool::new(false)),
            broadcaster_active: Arc::new(AtomicBool::new(false)),
            v3_replay: Arc::new(SyncMutex::new(V3AuthReplayCache::new())),
        }
    }

    pub fn db(&self) -> &RelayDb {
        &self.db
    }

    /// Spawns background maintenance tasks:
    /// 1. Single coalescing directory broadcaster (monotonic `seq`, lazy v3/v4 encoding).
    /// 2. External CLI revocation detector polling SQLite `PRAGMA data_version` every 3s.
    /// 3. Periodic DB housekeeping purging expired sessions & enrollments every 5m.
    pub fn spawn_background_tasks(&self, cancel: CancellationToken) -> Vec<JoinHandle<()>> {
        let mut handles = Vec::new();
        self.broadcaster_active.store(true, Ordering::Release);

        // 1. Coalescing directory broadcaster
        let hub_bc = self.clone();
        let cancel_bc = cancel.clone();
        handles.push(tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = cancel_bc.cancelled() => break,
                    _ = hub_bc.dir_dirty.notified() => {}
                }
                while hub_bc.dir_pending.swap(false, Ordering::AcqRel) {
                    if cancel_bc.is_cancelled() {
                        break;
                    }
                    hub_bc.broadcast_directory_now().await;
                }
            }
            hub_bc.broadcaster_active.store(false, Ordering::Release);
        }));

        // 2. External CLI revocation watcher (`PRAGMA data_version` every 3s)
        let hub_rev = self.clone();
        let cancel_rev = cancel.clone();
        handles.push(tokio::spawn(async move {
            let mut last_ver = hub_rev
                .db
                .blocking(|db| db.data_version())
                .await
                .unwrap_or(0);
            let mut ticker = tokio::time::interval(Duration::from_secs(3));
            ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                tokio::select! {
                    _ = cancel_rev.cancelled() => break,
                    _ = ticker.tick() => {}
                }
                let Ok(cur_ver) = hub_rev.db.blocking(|db| db.data_version()).await else {
                    continue;
                };
                if cur_ver != last_ver {
                    last_ver = cur_ver;
                    hub_rev.reconcile_external_db_changes().await;
                }
            }
        }));

        // 3. Periodic DB cleanup (every 5 minutes)
        let hub_clean = self.clone();
        let cancel_clean = cancel;
        handles.push(tokio::spawn(async move {
            let mut ticker = tokio::time::interval(Duration::from_secs(300));
            ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                tokio::select! {
                    _ = cancel_clean.cancelled() => break,
                    _ = ticker.tick() => {}
                }
                if let Err(e) = hub_clean.db.blocking(|db| db.cleanup_expired()).await {
                    warn!("periodic relay db cleanup error: {e}");
                }
            }
        }));

        handles
    }

    async fn reconcile_external_db_changes(&self) {
        let Ok(approved_ids) = self.db.blocking(|db| db.list_approved_node_ids()).await else {
            return;
        };
        let mut kicked: Vec<(NodeId, Arc<NodeCarrierSink>)> = Vec::new();
        {
            let mut map = self.live.write().await;
            // Always bump `revocation_seq` on external DB mutations so any concurrent
            // `authenticate_and_register` that had not yet entered `live` must re-check SQLite
            // before inserting (eliminating CLI revocation TOCTOU windows).
            self.revocation_seq.fetch_add(1, Ordering::Release);
            let stale_ids: Vec<NodeId> = map
                .keys()
                .filter(|id| !approved_ids.contains(*id))
                .cloned()
                .collect();
            for id in stale_ids {
                if let Some(entry) = map.remove(&id) {
                    kicked.push((id, entry.sink));
                }
            }
        }
        if !kicked.is_empty() {
            let remaining_sinks: Vec<Arc<NodeCarrierSink>> = {
                let map = self.live.read().await;
                map.values().map(|n| n.sink.clone()).collect()
            };
            for (revoked_id, sink) in kicked {
                info!("kicking externally revoked node {}", revoked_id);
                sink.close();
                let revoke_msg = RelayWire::NodeRevoked {
                    node_id: revoked_id,
                };
                if let Ok(encoded) = encode_wire(&revoke_msg) {
                    let shared = Arc::new(encoded);
                    for s in &remaining_sinks {
                        s.send_encoded(0, shared.clone());
                    }
                }
            }
        }
        // Any external DB write (approve, revoke, edit) triggers a directory refresh.
        self.schedule_directory_broadcast().await;
    }

    pub async fn authenticate_and_register(
        &self,
        hello: RelayWire,
        expected_nonce: Option<[u8; 32]>,
        accepted_hosts: &[String],
        sink: Arc<NodeCarrierSink>,
    ) -> Result<AuthResult, String> {
        let rev_seq_before = self.revocation_seq.load(Ordering::Acquire);

        struct ParsedHello {
            negotiated_proto: u16,
            node_id: NodeId,
            ed25519_pubkey: [u8; 32],
            x25519_pubkey: [u8; 32],
            identity_binding_sig: Option<Vec<u8>>,
            capabilities: Capabilities,
            platform: Platform,
            version: Option<String>,
            lan_endpoints: Vec<String>,
            v3_sig_for_replay: Option<Vec<u8>>,
        }

        let parsed = match hello {
            RelayWire::AuthHello {
                protocol_version,
                node_id,
                ed25519_pubkey,
                x25519_pubkey,
                timestamp,
                signature,
                lan_endpoints,
                capabilities,
                platform,
                version,
                ..
            } => {
                if !(MIN_SUPPORTED_PROTOCOL_VERSION..=PROTOCOL_VERSION).contains(&protocol_version)
                {
                    return Err(format!(
                        "protocol version mismatch: node uses v{protocol_version}, relay supports v{MIN_SUPPORTED_PROTOCOL_VERSION}..=v{PROTOCOL_VERSION} (please upgrade via nyaterminald self-update or the relay install script)"
                    ));
                }
                let now = Utc::now().timestamp();
                if (now - timestamp).abs() > 300 {
                    return Err("clock skew exceeds 5 minutes".into());
                }
                let sign_payload =
                    auth_hello_sign_payload(&node_id, &ed25519_pubkey, &x25519_pubkey, timestamp);
                verify_ed25519(&ed25519_pubkey, &sign_payload, &signature)
                    .map_err(|_| "invalid Ed25519 signature".to_string())?;

                ParsedHello {
                    negotiated_proto: 3,
                    node_id,
                    ed25519_pubkey,
                    x25519_pubkey,
                    identity_binding_sig: None,
                    capabilities,
                    platform,
                    version: clean_version(&version),
                    lan_endpoints: sanitize_endpoints(lan_endpoints),
                    v3_sig_for_replay: Some(signature),
                }
            }
            RelayWire::AuthHelloV4 {
                protocol_version,
                min_protocol_version,
                node_id,
                ed25519_pubkey,
                x25519_pubkey,
                identity_binding_sig,
                capabilities,
                platform,
                carrier,
                version,
                lan_endpoints,
                timestamp,
                server_nonce,
                relay_host,
                signature,
            } => {
                let Some(exp_nonce) = expected_nonce else {
                    return Err("server nonce not issued for v4 auth".into());
                };
                if !bool::from(server_nonce.ct_eq(&exp_nonce)) {
                    return Err("server challenge nonce mismatch".into());
                }
                if protocol_version < 4
                    || min_protocol_version > PROTOCOL_VERSION
                    || min_protocol_version > protocol_version
                {
                    return Err(format!(
                        "protocol version mismatch: node v{min_protocol_version}..=v{protocol_version}, relay supports v{MIN_SUPPORTED_PROTOCOL_VERSION}..=v{PROTOCOL_VERSION}"
                    ));
                }
                let now = Utc::now().timestamp();
                if (now - timestamp).abs() > 300 {
                    return Err("clock skew exceeds 5 minutes".into());
                }
                let relay_host_lc = relay_host.trim().to_ascii_lowercase();
                if !accepted_hosts.is_empty() && !accepted_hosts.iter().any(|h| h == &relay_host_lc)
                {
                    return Err(format!(
                        "relay host mismatch: client signed for '{relay_host_lc}'"
                    ));
                }
                verify_identity_binding_sig(
                    &node_id,
                    &ed25519_pubkey,
                    &x25519_pubkey,
                    &identity_binding_sig,
                )
                .map_err(|_| "invalid identity binding signature".to_string())?;

                let sign_payload = auth_hello_v4_sign_payload(
                    &server_nonce,
                    &relay_host,
                    protocol_version,
                    min_protocol_version,
                    &node_id,
                    &ed25519_pubkey,
                    &x25519_pubkey,
                    capabilities,
                    platform,
                    &carrier,
                    &version,
                    &lan_endpoints,
                    timestamp,
                );
                verify_ed25519(&ed25519_pubkey, &sign_payload, &signature)
                    .map_err(|_| "invalid v4 Ed25519 signature".to_string())?;

                ParsedHello {
                    negotiated_proto: protocol_version.min(PROTOCOL_VERSION),
                    node_id,
                    ed25519_pubkey,
                    x25519_pubkey,
                    identity_binding_sig: Some(identity_binding_sig),
                    capabilities,
                    platform,
                    version: clean_version(&version),
                    lan_endpoints: sanitize_endpoints(lan_endpoints),
                    v3_sig_for_replay: None,
                }
            }
            _ => return Err("expected AuthHello or AuthHelloV4".into()),
        };

        let nid_lookup = parsed.node_id.clone();
        let Some(approved) = self
            .db
            .blocking(move |db| db.get_approved_node_v4(&nid_lookup))
            .await
            .map_err(|e| e.to_string())?
        else {
            return Err("node is not approved on this relay".into());
        };

        if approved.info.ed25519_pubkey != parsed.ed25519_pubkey
            || approved.info.x25519_pubkey != parsed.x25519_pubkey
        {
            return Err("public key mismatch with approved record".into());
        }

        // Strict capability check: nodes may NEVER self-escalate beyond their approved capabilities.
        if (parsed.capabilities.host && !approved.info.capabilities.host)
            || (parsed.capabilities.client && !approved.info.capabilities.client)
        {
            return Err("requested capabilities exceed approved node record".into());
        }

        // Legacy v3 signature replay protection (only recorded AFTER approved + signature verified).
        if let Some(ref sig) = parsed.v3_sig_for_replay
            && !self.v3_replay.lock().check_and_insert(sig)
        {
            return Err("replayed v3 AuthHello signature rejected".into());
        }

        let nid_touch = parsed.node_id.clone();
        let plat_touch = parsed.platform;
        let ver_touch = parsed.version.clone();
        let proto_touch = parsed.negotiated_proto;
        let bind_touch = parsed.identity_binding_sig.clone();
        let _ = self
            .db
            .blocking(move |db| {
                db.touch_node_seen(
                    &nid_touch,
                    plat_touch,
                    ver_touch.as_deref(),
                    proto_touch,
                    bind_touch.as_deref(),
                )
            })
            .await;

        let conn_seq = self.next_conn_seq.fetch_add(1, Ordering::Relaxed);
        let mut expected_rev_seq = rev_seq_before;
        let mut attempts = 0usize;
        loop {
            attempts += 1;
            {
                let mut map = self.live.write().await;
                let cur_rev = self.revocation_seq.load(Ordering::Acquire);
                if cur_rev == expected_rev_seq {
                    if let Some(prev) = map.insert(
                        parsed.node_id.clone(),
                        LiveNode {
                            conn_seq,
                            negotiated_proto: parsed.negotiated_proto,
                            capabilities: approved.info.capabilities,
                            lan_endpoints: parsed.lan_endpoints.clone(),
                            version: parsed.version.clone(),
                            sink,
                        },
                    ) {
                        prev.sink.close();
                    }
                    break;
                }
                expected_rev_seq = cur_rev;
            }
            if attempts >= 4 {
                return Err("concurrent revocation contention; retry connection".into());
            }
            // Re-verify approval outside `live.write()` (zero DB I/O under live lock!).
            let nid_recheck = parsed.node_id.clone();
            let still_approved = self
                .db
                .blocking(move |db| db.get_approved_node_v4(&nid_recheck))
                .await
                .map_err(|e| e.to_string())?;
            let Some(rec) = still_approved else {
                return Err("node was revoked during authentication".into());
            };
            if rec.info.ed25519_pubkey != parsed.ed25519_pubkey
                || rec.info.x25519_pubkey != parsed.x25519_pubkey
            {
                return Err("public key mismatch with approved record".into());
            }
        }

        info!(
            "node {} connected via wss (proto v{})",
            parsed.node_id, parsed.negotiated_proto
        );

        let dir_seq = self.dir_seq.load(Ordering::Acquire);
        let directory_v4 = self.build_directory_v4().await;
        let directory_v3: Vec<NodeInfo> = directory_v4.iter().map(|n| n.info.clone()).collect();
        self.schedule_directory_broadcast().await;

        Ok(AuthResult {
            node_id: parsed.node_id,
            conn_seq,
            negotiated_proto: parsed.negotiated_proto,
            directory_seq: dir_seq,
            directory_v3,
            directory_v4,
        })
    }

    pub async fn unregister(&self, node_id: &NodeId, conn_seq: u64) {
        let removed = {
            let mut map = self.live.write().await;
            if map.get(node_id).map(|n| n.conn_seq) == Some(conn_seq) {
                map.remove(node_id);
                true
            } else {
                false
            }
        };
        if removed {
            info!("node {} disconnected", node_id);
            self.schedule_directory_broadcast().await;
        }
    }

    pub async fn handle_wire(&self, sender: &NodeId, conn_seq: u64, msg: RelayWire) -> bool {
        // Verify this exact connection is still live & capture its approved capabilities.
        let sender_caps = {
            let map = self.live.read().await;
            let Some(entry) = map.get(sender) else {
                return false;
            };
            if entry.conn_seq != conn_seq {
                return false;
            }
            entry.capabilities
        };

        match msg {
            RelayWire::RelayEnvelope {
                dst_node,
                lane,
                payload,
                ..
            } => {
                let target_sink = {
                    let map = self.live.read().await;
                    map.get(&dst_node).map(|n| n.sink.clone())
                };
                if let Some(sink) = target_sink {
                    let fwd = RelayWire::RelayEnvelope {
                        src_node: sender.clone(),
                        dst_node: dst_node.clone(),
                        lane,
                        payload,
                    };
                    if !sink.send_wire(&fwd) {
                        debug!("failed forwarding envelope {} -> {}", sender, dst_node);
                    }
                } else {
                    let err_msg = RelayWire::RelayDeliveryError {
                        dst_node,
                        reason: "target node offline".into(),
                    };
                    self.send_to_node(sender, &err_msg).await;
                }
            }
            RelayWire::UpdateEndpoints { lan_endpoints } => {
                let clean = sanitize_endpoints(lan_endpoints);
                let changed = {
                    let mut map = self.live.write().await;
                    if let Some(n) = map.get_mut(sender)
                        && n.conn_seq == conn_seq
                        && n.lan_endpoints != clean
                    {
                        n.lan_endpoints = clean;
                        true
                    } else {
                        false
                    }
                };
                if changed {
                    self.schedule_directory_broadcast().await;
                }
            }
            RelayWire::PatchNodeLabels { node_id, patch } => {
                // Only approved client nodes may mutate node labels.
                if !sender_caps.client {
                    warn!("rejecting PatchNodeLabels from non-client node {}", sender);
                    return true;
                }
                match self
                    .db
                    .blocking(move |db| db.patch_node_labels(&node_id, &patch))
                    .await
                {
                    Ok(Some(_)) => {
                        self.schedule_directory_broadcast().await;
                    }
                    Ok(None) => {}
                    Err(e) => warn!("patch_node_labels rejected for {}: {e}", sender),
                }
            }
            RelayWire::Ping { nonce, ts_ms } => {
                self.send_to_node(sender, &RelayWire::Pong { nonce, ts_ms })
                    .await;
            }
            _ => {}
        }
        true
    }

    pub async fn send_to_node(&self, dst: &NodeId, msg: &RelayWire) {
        let sink = {
            let map = self.live.read().await;
            map.get(dst).map(|n| n.sink.clone())
        };
        if let Some(s) = sink {
            s.send_wire(msg);
        }
    }

    pub async fn build_directory_v4(&self) -> Vec<NodeInfoV4> {
        let records: Vec<ApprovedNodeRecord> = self
            .db
            .blocking(|db| db.list_approved_nodes_v4())
            .await
            .unwrap_or_default();
        let live = self.live.read().await;
        records
            .into_iter()
            .map(|mut rec| {
                if let Some(entry) = live.get(&rec.info.node_id) {
                    rec.info.online = true;
                    rec.info.lan_endpoints = entry.lan_endpoints.clone();
                    rec.info.relay_carrier = Some("wss".into());
                    if entry.version.is_some() {
                        rec.info.version = entry.version.clone();
                    }
                    rec.protocol_version = entry.negotiated_proto;
                } else {
                    rec.info.online = false;
                    rec.info.lan_endpoints.clear();
                    rec.info.relay_carrier = None;
                }
                NodeInfoV4 {
                    info: rec.info,
                    protocol_version: rec.protocol_version,
                    identity_binding_sig: rec.identity_binding_sig,
                }
            })
            .collect()
    }

    pub async fn build_directory(&self) -> Vec<NodeInfo> {
        self.build_directory_v4()
            .await
            .into_iter()
            .map(|n| n.info)
            .collect()
    }

    /// Triggers a coalesced directory broadcast (or runs immediately if background tasks aren't running).
    pub async fn schedule_directory_broadcast(&self) {
        if self.broadcaster_active.load(Ordering::Acquire) {
            self.dir_pending.store(true, Ordering::Release);
            self.dir_dirty.notify_one();
        } else {
            self.broadcast_directory_now().await;
        }
    }

    /// Serializes monotonic directory `seq` generation and lazily encodes v3/v4 wire payloads
    /// once per broadcast as shared `Arc<Vec<u8>>`.
    pub async fn broadcast_directory_now(&self) {
        let _serial = self.dir_broadcast_lock.lock().await;
        let seq = self.dir_seq.fetch_add(1, Ordering::AcqRel) + 1;
        let dir_v4 = self.build_directory_v4().await;

        let targets: Vec<(u16, Arc<NodeCarrierSink>)> = {
            let map = self.live.read().await;
            map.values()
                .map(|n| (n.negotiated_proto, n.sink.clone()))
                .collect()
        };
        if targets.is_empty() {
            return;
        }

        let mut encoded_v3: Option<Arc<Vec<u8>>> = None;
        let mut encoded_v4: Option<Arc<Vec<u8>>> = None;

        for (proto, sink) in targets {
            if proto >= 4 {
                let bytes = match &encoded_v4 {
                    Some(b) => b.clone(),
                    None => {
                        let msg = RelayWire::DirectoryUpdateV4 {
                            seq,
                            nodes: dir_v4.clone(),
                        };
                        let Ok(raw) = encode_wire(&msg) else {
                            continue;
                        };
                        let shared = Arc::new(raw);
                        encoded_v4 = Some(shared.clone());
                        shared
                    }
                };
                sink.send_encoded(0, bytes);
            } else {
                let bytes = match &encoded_v3 {
                    Some(b) => b.clone(),
                    None => {
                        let dir_v3: Vec<NodeInfo> = dir_v4.iter().map(|n| n.info.clone()).collect();
                        let msg = RelayWire::DirectoryUpdate { nodes: dir_v3 };
                        let Ok(raw) = encode_wire(&msg) else {
                            continue;
                        };
                        let shared = Arc::new(raw);
                        encoded_v3 = Some(shared.clone());
                        shared
                    }
                };
                sink.send_encoded(0, bytes);
            }
        }
    }

    pub async fn revoke_and_kick(&self, node_id: &NodeId) -> bool {
        let nid = node_id.clone();
        let removed = self
            .db
            .blocking(move |db| db.revoke_node(&nid))
            .await
            .unwrap_or(false);
        // Bump revocation_seq AFTER DB deletion so any concurrent auth that read `approved`
        // before deletion observes the bump and re-checks DB cleanly outside `live.write()`.
        self.revocation_seq.fetch_add(1, Ordering::Release);

        let kicked_sink = {
            let mut map = self.live.write().await;
            map.remove(node_id).map(|n| n.sink)
        };
        if let Some(sink) = kicked_sink {
            sink.close();
        }
        if removed {
            let revoke_msg = RelayWire::NodeRevoked {
                node_id: node_id.clone(),
            };
            if let Ok(encoded) = encode_wire(&revoke_msg) {
                let shared = Arc::new(encoded);
                let sinks: Vec<Arc<NodeCarrierSink>> = {
                    let map = self.live.read().await;
                    map.values().map(|n| n.sink.clone()).collect()
                };
                for sink in sinks {
                    sink.send_encoded(0, shared.clone());
                }
            }
            self.broadcast_directory_now().await;
        }
        removed
    }

    pub async fn online_count(&self) -> usize {
        self.live.read().await.len()
    }
}

fn clean_version(raw: &str) -> Option<String> {
    let trimmed: String = raw
        .trim()
        .chars()
        .filter(|c| !c.is_control())
        .take(64)
        .collect();
    (!trimmed.is_empty()).then_some(trimmed)
}

fn sanitize_endpoints(eps: Vec<String>) -> Vec<String> {
    let mut out = Vec::new();
    for ep in eps {
        if out.len() >= MAX_LAN_ENDPOINTS {
            break;
        }
        let t = ep.trim();
        if t.is_empty() || t.len() > MAX_LAN_ENDPOINT_BYTES || t.chars().any(|c| c.is_control()) {
            continue;
        }
        if !out.iter().any(|existing| existing == t) {
            out.push(t.to_string());
        }
    }
    out
}

#[allow(dead_code)]
fn _assert_types(_: Capabilities, _: Platform, _: LaneId) {}

#[cfg(test)]
mod tests {
    use super::*;
    use nyaterminal_crypto::NodeIdentity;
    use nyaterminal_proto::LabelPatch;
    use std::collections::BTreeMap;

    #[tokio::test]
    async fn patch_node_labels_restricted_to_clients_and_external_revoke_kicks() {
        let dir = std::env::temp_dir().join(format!("nyaterminal-hub-test-{}", ulid::Ulid::new()));
        let db_path = dir.join("relay.sqlite");
        let db = RelayDb::open(&db_path).unwrap();
        let hub = RelayHub::new(db.clone());

        let host = NodeIdentity::generate();
        let client = NodeIdentity::generate();
        for (id, name, cap) in [
            (
                &host,
                "host-1",
                Capabilities {
                    host: true,
                    client: false,
                },
            ),
            (
                &client,
                "client-1",
                Capabilities {
                    host: false,
                    client: true,
                },
            ),
        ] {
            db.approve_node_direct(&NodeInfo {
                node_id: id.node_id().clone(),
                display_name: name.into(),
                ed25519_pubkey: id.ed25519_pubkey(),
                x25519_pubkey: id.x25519_pubkey(),
                platform: Platform::Linux,
                capabilities: cap,
                online: false,
                last_seen_unix: 0,
                lan_endpoints: vec![],
                public_endpoints: vec![],
                labels: BTreeMap::new(),
                relay_carrier: None,
                version: None,
            })
            .unwrap();
        }

        let connect_v4 = |id: &NodeIdentity, cap: Capabilities| {
            let nonce = [7u8; 32];
            let ts = Utc::now().timestamp();
            let sig = id.sign(&auth_hello_v4_sign_payload(
                &nonce,
                "localhost",
                PROTOCOL_VERSION,
                MIN_SUPPORTED_PROTOCOL_VERSION,
                id.node_id(),
                &id.ed25519_pubkey(),
                &id.x25519_pubkey(),
                cap,
                Platform::Linux,
                "wss",
                "0.4.0",
                &[],
                ts,
            ));
            let hello = RelayWire::AuthHelloV4 {
                protocol_version: PROTOCOL_VERSION,
                min_protocol_version: MIN_SUPPORTED_PROTOCOL_VERSION,
                node_id: id.node_id().clone(),
                ed25519_pubkey: id.ed25519_pubkey(),
                x25519_pubkey: id.x25519_pubkey(),
                identity_binding_sig: id.identity_binding_sig(),
                capabilities: cap,
                platform: Platform::Linux,
                carrier: "wss".into(),
                version: "0.4.0".into(),
                lan_endpoints: vec![],
                timestamp: ts,
                server_nonce: nonce,
                relay_host: "localhost".into(),
                signature: sig,
            };
            (hello, nonce)
        };

        let host_cancel = CancellationToken::new();
        let host_sink = Arc::new(NodeCarrierSink::new(
            Arc::new(PriorityQueue::with_byte_budgets(RELAY_NODE_QUEUE_BUDGETS)),
            host_cancel.clone(),
        ));
        let (h_hello, h_nonce) = connect_v4(
            &host,
            Capabilities {
                host: true,
                client: false,
            },
        );
        let h_auth = hub
            .authenticate_and_register(h_hello, Some(h_nonce), &["localhost".into()], host_sink)
            .await
            .unwrap();

        let client_cancel = CancellationToken::new();
        let client_sink = Arc::new(NodeCarrierSink::new(
            Arc::new(PriorityQueue::with_byte_budgets(RELAY_NODE_QUEUE_BUDGETS)),
            client_cancel.clone(),
        ));
        let (c_hello, c_nonce) = connect_v4(
            &client,
            Capabilities {
                host: false,
                client: true,
            },
        );
        let c_auth = hub
            .authenticate_and_register(c_hello, Some(c_nonce), &["localhost".into()], client_sink)
            .await
            .unwrap();

        // Host attempting PatchNodeLabels MUST be ignored (no label mutation).
        let mut bad_set = BTreeMap::new();
        bad_set.insert("nyaterminal.group".into(), "Hacked".into());
        hub.handle_wire(
            host.node_id(),
            h_auth.conn_seq,
            RelayWire::PatchNodeLabels {
                node_id: host.node_id().clone(),
                patch: LabelPatch {
                    set: bad_set,
                    remove: vec![],
                },
            },
        )
        .await;
        assert!(
            db.get_approved_node(host.node_id())
                .unwrap()
                .unwrap()
                .labels
                .is_empty()
        );

        // Client performing PatchNodeLabels MUST succeed.
        let mut good_set = BTreeMap::new();
        good_set.insert("nyaterminal.group".into(), "Prod".into());
        hub.handle_wire(
            client.node_id(),
            c_auth.conn_seq,
            RelayWire::PatchNodeLabels {
                node_id: host.node_id().clone(),
                patch: LabelPatch {
                    set: good_set,
                    remove: vec![],
                },
            },
        )
        .await;
        assert_eq!(
            db.get_approved_node(host.node_id())
                .unwrap()
                .unwrap()
                .labels
                .get("nyaterminal.group")
                .map(String::as_str),
            Some("Prod")
        );

        // Simulate external CLI `nyaterminal-relay revoke` opening a second SQLite connection!
        let cli_db = RelayDb::open(&db_path).unwrap();
        assert!(cli_db.revoke_node(host.node_id()).unwrap());
        hub.reconcile_external_db_changes().await;
        assert!(
            host_cancel.is_cancelled(),
            "externally revoked host must be kicked immediately"
        );
        assert!(
            !client_cancel.is_cancelled(),
            "unrevoked client must stay connected"
        );

        let _ = std::fs::remove_dir_all(dir);
    }
}

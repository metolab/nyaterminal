pub mod agent_rpc;
pub mod direct;
pub mod files_rpc;
pub mod relayed;
pub mod terminal_stream;
pub mod unix;

use anyhow::{Result, anyhow};
use nyaterminal_crypto::NodeIdentity;
use nyaterminal_proto::{
    AgentHostEvent, AgentSessionId, AgentSessionSnapshot, AppMessage, HostEvent, LaneId, NodeId,
    NodeInfo, RpcOp, RpcValue, SequencedAgentEvent, WindowId, validate_external_http_url,
};
use nyaterminal_transport::{CarrierKind, DirectPeerConn, RelayConnection};
use parking_lot::Mutex as SyncMutex;
use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;
use tokio::sync::{Notify, mpsc, oneshot, watch};
use tokio_util::sync::CancellationToken;
use tracing::{debug, warn};

pub(crate) const UNIX_MAGIC_CLIENT: u8 = 0x02;
pub(crate) const DEFAULT_RPC_TIMEOUT: Duration = Duration::from_secs(15);
pub(crate) const FINISH_UPLOAD_TIMEOUT: Duration = Duration::from_secs(300);
pub(crate) const KEEPALIVE_INTERVAL: Duration = Duration::from_secs(10);
pub(crate) const KEEPALIVE_TIMEOUT_MS: u64 = 25_000;
pub(crate) const PROBE_TIMEOUT: Duration = Duration::from_secs(4);
pub(crate) const ACK_FLUSH_INTERVAL: Duration = Duration::from_millis(100);
pub(crate) const REKEY_TIMEOUT: Duration = Duration::from_secs(15);
pub(crate) const MAX_CONSECUTIVE_DECRYPT_ERRORS: u32 = 8;

#[derive(Debug, Clone)]
pub enum TerminalStreamEvent {
    Snapshot {
        epoch: u64,
        seq: u64,
        resize_gen: u64,
        cols: u16,
        rows: u16,
        active_controller: Option<NodeId>,
        init_vt_bytes: Vec<u8>,
        resync: bool,
    },
    Data {
        epoch: u64,
        seq_start: u64,
        seq_end: u64,
        bytes: Vec<u8>,
    },
    Resize {
        epoch: u64,
        seq: u64,
        resize_gen: u64,
        cols: u16,
        rows: u16,
        active_controller: Option<NodeId>,
    },
    Closed {
        exit_code: Option<i32>,
    },
}

#[derive(Debug, Clone)]
pub enum AgentStreamEvent {
    Snapshot {
        snapshot: Box<AgentSessionSnapshot>,
        resync: bool,
    },
    Events {
        epoch: u64,
        events: Vec<SequencedAgentEvent>,
    },
    Closed {
        reason: Option<String>,
    },
}

pub(crate) type PendingRpcsMap = Arc<SyncMutex<HashMap<u64, oneshot::Sender<Result<RpcValue>>>>>;
pub(crate) type TerminalSubsMap =
    Arc<SyncMutex<HashMap<WindowId, (u64, mpsc::Sender<TerminalStreamEvent>)>>>;
pub(crate) type AgentSubsMap =
    Arc<SyncMutex<HashMap<AgentSessionId, (u64, mpsc::Sender<AgentStreamEvent>)>>>;
pub(crate) type DownloadsMap = Arc<SyncMutex<HashMap<u64, mpsc::Sender<Result<(Vec<u8>, bool)>>>>>;

/// Shared runtime suspension & resume signal passed from `FleetEngine` to `PeerClient`
/// so keepalive timeouts pause cleanly while an iOS app is suspended in `.background`.
#[derive(Clone)]
pub struct PeerRuntimeHooks {
    pub suspended: Arc<AtomicBool>,
    pub resume_rx: watch::Receiver<u64>,
    pub on_disconnect: Option<mpsc::UnboundedSender<NodeId>>,
    pub agent_event_tx: Option<mpsc::Sender<(NodeId, AgentHostEvent)>>,
}

impl Default for PeerRuntimeHooks {
    fn default() -> Self {
        let (_tx, rx) = watch::channel(0u64);
        Self {
            suspended: Arc::new(AtomicBool::new(false)),
            resume_rx: rx,
            on_disconnect: None,
            agent_event_tx: None,
        }
    }
}

pub(crate) struct PeerLifecycle {
    pub(crate) closed: Arc<AtomicBool>,
    pub(crate) shutdown: CancellationToken,
    pub(crate) direct_conn: Option<DirectPeerConn>,
    pub(crate) tasks: SyncMutex<Vec<tokio::task::JoinHandle<()>>>,
}

impl Drop for PeerLifecycle {
    fn drop(&mut self) {
        self.closed.store(true, Ordering::Release);
        self.shutdown.cancel();
        if let Some(conn) = &self.direct_conn {
            conn.close();
        }
        for t in self.tasks.lock().drain(..) {
            t.abort();
        }
    }
}

#[derive(Clone)]
pub struct PeerClient {
    pub(crate) remote_node_id: NodeId,
    pub(crate) carrier: CarrierKind,
    pub(crate) peer_proto: u16,
    pub(crate) relay_proto: u16,
    pub(crate) ctrl_tx: mpsc::Sender<(LaneId, AppMessage)>,
    pub(crate) bulk_tx: mpsc::Sender<(LaneId, AppMessage)>,
    pub(crate) closed: Arc<AtomicBool>,
    pub(crate) shutdown: CancellationToken,
    pub(crate) probe_notify: Arc<Notify>,
    pub(crate) next_req_id: Arc<AtomicU64>,
    pub(crate) next_attach_id: Arc<AtomicU64>,
    pub(crate) pending_rpcs: PendingRpcsMap,
    pub(crate) terminal_subs: TerminalSubsMap,
    pub(crate) agent_subs: AgentSubsMap,
    pub(crate) agent_sessions_supported: Arc<AtomicBool>,
    pub(crate) downloads: DownloadsMap,
    pub(crate) lifecycle: Arc<PeerLifecycle>,
}

impl PeerClient {
    pub fn remote_node_id(&self) -> &NodeId {
        &self.remote_node_id
    }

    pub fn carrier(&self) -> CarrierKind {
        self.carrier
    }

    pub fn negotiated_protocol_version(&self) -> u16 {
        self.peer_proto
    }

    pub fn relay_protocol_version(&self) -> u16 {
        self.relay_proto
    }

    pub fn supports_agent_sessions(&self) -> bool {
        self.agent_sessions_supported.load(Ordering::Acquire)
    }

    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire)
            || self.shutdown.is_cancelled()
            || self.ctrl_tx.is_closed()
    }

    pub(crate) fn transfer_lane(&self, transfer_id: u64) -> LaneId {
        // v3 relays already map 32768..=65535 to P3, matching Plan §2.1 & nyaterminald.
        if self.peer_proto >= 4 {
            LaneId::for_transfer_v4(transfer_id)
        } else {
            LaneId::for_transfer(transfer_id)
        }
    }

    /// Explicitly terminates the peer connection and wakes all background tasks.
    pub fn close(&self) {
        self.closed.store(true, Ordering::Release);
        self.shutdown.cancel();
        if let Some(conn) = &self.lifecycle.direct_conn {
            conn.close();
        }
    }

    /// Triggers an immediate keepalive SessionPing probe (e.g. after macOS wake from sleep
    /// or network path change) with a tight 4-second dead-socket deadline.
    pub fn trigger_keepalive_probe(&self) {
        if !self.is_closed() {
            self.probe_notify.notify_waiters();
        }
    }

    /// Connects directly to a local `nyaterminald` Unix domain socket (macOS local host / CLI).
    pub async fn connect_local_unix(
        socket_path: &Path,
        local_node_id: NodeId,
        event_tx: mpsc::Sender<(NodeId, HostEvent)>,
    ) -> Result<Self> {
        unix::connect_local_unix_internal(socket_path, local_node_id, event_tx, None, None).await
    }

    pub async fn connect_local_unix_with_notify(
        socket_path: &Path,
        local_node_id: NodeId,
        event_tx: mpsc::Sender<(NodeId, HostEvent)>,
        on_disconnect: mpsc::UnboundedSender<NodeId>,
    ) -> Result<Self> {
        unix::connect_local_unix_internal(
            socket_path,
            local_node_id,
            event_tx,
            Some(on_disconnect),
            None,
        )
        .await
    }

    /// Connects directly to a local `nyaterminald` Unix domain socket and subscribes to
    /// Native Agent Session host events (best-effort for legacy daemon compatibility).
    pub async fn connect_local_unix_with_agent_events(
        socket_path: &Path,
        local_node_id: NodeId,
        event_tx: mpsc::Sender<(NodeId, HostEvent)>,
        agent_event_tx: mpsc::Sender<(NodeId, AgentHostEvent)>,
        on_disconnect: Option<mpsc::UnboundedSender<NodeId>>,
    ) -> Result<Self> {
        unix::connect_local_unix_internal(
            socket_path,
            local_node_id,
            event_tx,
            on_disconnect,
            Some(agent_event_tx),
        )
        .await
    }

    /// Connects directly to a `nyaterminald` over LAN / configured public endpoints (TCP).
    pub async fn connect_direct(
        identity: &NodeIdentity,
        target: &NodeInfo,
        timeout: Duration,
        event_tx: mpsc::Sender<(NodeId, HostEvent)>,
    ) -> Result<Self> {
        direct::connect_direct_internal(
            identity,
            target,
            nyaterminal_proto::PROTOCOL_VERSION,
            timeout,
            event_tx,
            PeerRuntimeHooks::default(),
        )
        .await
    }

    pub(crate) async fn connect_direct_with_hooks(
        identity: &NodeIdentity,
        target: &NodeInfo,
        target_proto: u16,
        timeout: Duration,
        event_tx: mpsc::Sender<(NodeId, HostEvent)>,
        hooks: PeerRuntimeHooks,
    ) -> Result<Self> {
        direct::connect_direct_internal(identity, target, target_proto, timeout, event_tx, hooks)
            .await
    }

    /// Connects to a `nyaterminald` through `nyaterminal-relay` (blind E2EE over WSS).
    pub async fn connect_relayed(
        identity: &NodeIdentity,
        target: &NodeInfo,
        relay: RelayConnection,
        envelope_rx: mpsc::Receiver<(LaneId, Vec<u8>)>,
        timeout: Duration,
        event_tx: mpsc::Sender<(NodeId, HostEvent)>,
    ) -> Result<Self> {
        let target_proto = relay.negotiated_protocol_version();
        relayed::connect_relayed_internal(
            identity,
            target,
            target_proto,
            relay,
            envelope_rx,
            timeout,
            event_tx,
            PeerRuntimeHooks::default(),
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) async fn connect_relayed_with_hooks(
        identity: &NodeIdentity,
        target: &NodeInfo,
        target_proto: u16,
        relay: RelayConnection,
        envelope_rx: mpsc::Receiver<(LaneId, Vec<u8>)>,
        timeout: Duration,
        event_tx: mpsc::Sender<(NodeId, HostEvent)>,
        hooks: PeerRuntimeHooks,
    ) -> Result<Self> {
        relayed::connect_relayed_internal(
            identity,
            target,
            target_proto,
            relay,
            envelope_rx,
            timeout,
            event_tx,
            hooks,
        )
        .await
    }

    pub async fn rpc(&self, op: RpcOp) -> Result<RpcValue> {
        self.rpc_on_lane_with_timeout(LaneId::CONTROL, op, DEFAULT_RPC_TIMEOUT)
            .await
    }

    pub async fn rpc_on_lane(&self, lane: LaneId, op: RpcOp) -> Result<RpcValue> {
        self.rpc_on_lane_with_timeout(lane, op, DEFAULT_RPC_TIMEOUT)
            .await
    }

    pub async fn rpc_on_lane_with_timeout(
        &self,
        lane: LaneId,
        op: RpcOp,
        timeout: Duration,
    ) -> Result<RpcValue> {
        if self.is_closed() {
            return Err(anyhow!("peer connection closed"));
        }
        let req_id = self.next_req_id.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = oneshot::channel();
        self.pending_rpcs.lock().insert(req_id, tx);

        let target_tx = if lane.priority() >= 3 {
            &self.bulk_tx
        } else {
            &self.ctrl_tx
        };
        if target_tx
            .send((lane, AppMessage::RpcRequest { req_id, op }))
            .await
            .is_err()
        {
            self.pending_rpcs.lock().remove(&req_id);
            return Err(anyhow!("peer connection closed"));
        }
        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(res)) => res,
            Ok(Err(_)) => {
                self.pending_rpcs.lock().remove(&req_id);
                Err(anyhow!("rpc channel closed"))
            }
            Err(_) => {
                self.pending_rpcs.lock().remove(&req_id);
                Err(anyhow!("rpc timeout"))
            }
        }
    }
}

pub(crate) fn mark_closed(
    closed: &AtomicBool,
    shutdown: &CancellationToken,
    notified_flag: &AtomicBool,
    on_disconnect: &Option<mpsc::UnboundedSender<NodeId>>,
    node_id: &NodeId,
) {
    closed.store(true, Ordering::Release);
    shutdown.cancel();
    if !notified_flag.swap(true, Ordering::AcqRel)
        && let Some(tx) = on_disconnect
    {
        let _ = tx.send(node_id.clone());
    }
}

pub(crate) fn is_unknown_variant_err(err: &anyhow::Error) -> bool {
    let lc = err.to_string().to_ascii_lowercase();
    lc.contains("codec error")
        || lc.contains("deserial")
        || lc.contains("variant")
        || lc.contains("hit the end")
}

#[allow(clippy::too_many_arguments)]
pub(crate) async fn dispatch_app_message(
    node_id: &NodeId,
    msg: AppMessage,
    pending_rpcs: &PendingRpcsMap,
    terminal_subs: &TerminalSubsMap,
    agent_subs: &AgentSubsMap,
    downloads: &DownloadsMap,
    event_tx: &mpsc::Sender<(NodeId, HostEvent)>,
    agent_event_tx: Option<&mpsc::Sender<(NodeId, AgentHostEvent)>>,
) {
    match msg {
        AppMessage::RpcResponse { req_id, result } => {
            if let Some(tx) = pending_rpcs.lock().remove(&req_id) {
                let _ = tx.send(result.map_err(|e| anyhow!(e.to_string())));
            }
        }
        AppMessage::TerminalSnapshot {
            window_id,
            epoch,
            seq,
            resize_gen,
            cols,
            rows,
            active_controller,
            init_vt_bytes,
            resync,
        } => {
            let tx = terminal_subs
                .lock()
                .get(&window_id)
                .map(|(_, tx)| tx.clone());
            if let Some(tx) = tx {
                let _ = tx
                    .send(TerminalStreamEvent::Snapshot {
                        epoch,
                        seq,
                        resize_gen,
                        cols,
                        rows,
                        active_controller,
                        init_vt_bytes,
                        resync,
                    })
                    .await;
            }
        }
        AppMessage::TerminalData {
            window_id,
            epoch,
            seq_start,
            seq_end,
            bytes,
        } => {
            let tx = terminal_subs
                .lock()
                .get(&window_id)
                .map(|(_, tx)| tx.clone());
            if let Some(tx) = tx {
                let _ = tx
                    .send(TerminalStreamEvent::Data {
                        epoch,
                        seq_start,
                        seq_end,
                        bytes,
                    })
                    .await;
            }
        }
        AppMessage::TerminalResizeMarker {
            window_id,
            epoch,
            seq,
            resize_gen,
            cols,
            rows,
            active_controller,
        } => {
            let tx = terminal_subs
                .lock()
                .get(&window_id)
                .map(|(_, tx)| tx.clone());
            if let Some(tx) = tx {
                let _ = tx
                    .send(TerminalStreamEvent::Resize {
                        epoch,
                        seq,
                        resize_gen,
                        cols,
                        rows,
                        active_controller,
                    })
                    .await;
            }
        }
        AppMessage::TerminalClosed {
            window_id,
            exit_code,
        } => {
            let tx = terminal_subs.lock().remove(&window_id).map(|(_, tx)| tx);
            if let Some(tx) = tx {
                let _ = tx.send(TerminalStreamEvent::Closed { exit_code }).await;
            }
        }
        AppMessage::EventPush(ev) => {
            let _ = event_tx.send((node_id.clone(), ev)).await;
        }
        AppMessage::FileChunk {
            transfer_id,
            data,
            eof,
            ..
        } => {
            let tx = downloads.lock().get(&transfer_id).cloned();
            if let Some(tx) = tx {
                let _ = tx.send(Ok((data, eof))).await;
            }
        }
        AppMessage::FileAbort {
            transfer_id,
            reason,
        } => {
            let tx = downloads.lock().remove(&transfer_id);
            if let Some(tx) = tx {
                let _ = tx.try_send(Err(anyhow!("download aborted: {reason}")));
            }
        }
        AppMessage::TerminalOpenUrl { window_id, url } => {
            if let Ok(valid_url) = validate_external_http_url(&url) {
                let _ = event_tx
                    .send((
                        node_id.clone(),
                        HostEvent::OpenUrl {
                            window_id,
                            url: valid_url,
                        },
                    ))
                    .await;
            } else {
                warn!("ignoring invalid remote open-url payload from {node_id}");
            }
        }
        AppMessage::LaneAckBatch { .. } => {
            // Already applied inside `E2eeSession::open_on_lane`.
        }
        AppMessage::AgentHostEventPush(ev) => {
            if let Some(tx) = agent_event_tx {
                let _ = tx.send((node_id.clone(), ev)).await;
            }
        }
        AppMessage::AgentSessionSnapshot {
            session_id,
            snapshot,
            resync,
        } => {
            let tx = agent_subs.lock().get(&session_id).map(|(_, tx)| tx.clone());
            if let Some(tx) = tx {
                let _ = tx
                    .send(AgentStreamEvent::Snapshot { snapshot, resync })
                    .await;
            }
        }
        AppMessage::AgentSessionEvents {
            session_id,
            epoch,
            events,
        } => {
            let tx = agent_subs.lock().get(&session_id).map(|(_, tx)| tx.clone());
            if let Some(tx) = tx {
                let _ = tx.send(AgentStreamEvent::Events { epoch, events }).await;
            }
        }
        AppMessage::AgentSessionClosed { session_id, reason } => {
            let tx = agent_subs.lock().remove(&session_id).map(|(_, tx)| tx);
            if let Some(tx) = tx {
                let _ = tx.send(AgentStreamEvent::Closed { reason }).await;
            }
        }
        other => {
            debug!("ignoring unexpected app message on client: {:?}", other);
        }
    }
}

/// Immediately fails every pending RPC and download without ever awaiting on a full channel.
pub(crate) fn fail_all_pending(
    pending_rpcs: &PendingRpcsMap,
    terminal_subs: &TerminalSubsMap,
    agent_subs: &AgentSubsMap,
    downloads: &DownloadsMap,
) {
    {
        let mut map = pending_rpcs.lock();
        for (_, tx) in map.drain() {
            let _ = tx.send(Err(anyhow!("peer disconnected")));
        }
    }
    {
        let mut map = downloads.lock();
        for (_, tx) in map.drain() {
            let _ = tx.try_send(Err(anyhow!("peer disconnected")));
        }
    }
    // Drop terminal & agent stream senders cleanly without synthesizing fake exit events;
    // pump tasks see channel EOF and clean up, while NodeReconnected triggers reattach.
    terminal_subs.lock().clear();
    agent_subs.lock().clear();
    warn!("peer client disconnected");
}

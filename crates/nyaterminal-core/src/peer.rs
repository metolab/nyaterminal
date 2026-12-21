use anyhow::{anyhow, Result};
use nyaterminal_crypto::NodeIdentity;
use nyaterminal_proto::{
    decode_wire, encode_wire, validate_external_http_url, AppMessage, ConflictPolicy, E2eePacket,
    HostEvent, HostRuntimeInfo, LabelPatch, LaneId, ListDirResult, NodeId, NodeInfo,
    ReadFileResult, RelayWire, RpcOp, RpcValue, StartUpgradeRequest, StartUpgradeResponse,
    UploadResult, WindowId, WindowInfo, FILE_CHUNK_SIZE,
};
use sha2::{Digest, Sha256};
use nyaterminal_transport::{
    dial_direct, parse_socket_addrs, read_length_prefixed, write_length_prefixed, CarrierKind,
    DirectPeerConn, E2eeSession, RelayConnection,
};
use std::collections::{BTreeMap, HashMap};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;
use tokio::io::AsyncWriteExt;
use tokio::net::UnixStream;
use tokio::sync::{mpsc, oneshot, Mutex, Notify};
use tracing::{debug, info, warn};

const UNIX_MAGIC_CLIENT: u8 = 0x02;
const DEFAULT_RPC_TIMEOUT: Duration = Duration::from_secs(15);
const FINISH_UPLOAD_TIMEOUT: Duration = Duration::from_secs(300);
const KEEPALIVE_INTERVAL: Duration = Duration::from_secs(10);
const KEEPALIVE_TIMEOUT_MS: u64 = 25_000;
const PROBE_TIMEOUT: Duration = Duration::from_secs(4);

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

type PendingRpcsMap = Arc<Mutex<HashMap<u64, oneshot::Sender<Result<RpcValue>>>>>;
type TerminalSubsMap = Arc<Mutex<HashMap<WindowId, (u64, mpsc::Sender<TerminalStreamEvent>)>>>;
type DownloadsMap = Arc<Mutex<HashMap<u64, mpsc::Sender<Result<(Vec<u8>, bool)>>>>>;

struct PeerLifecycle {
    closed: Arc<AtomicBool>,
    shutdown: Arc<Notify>,
    direct_conn: Option<DirectPeerConn>,
    tasks: std::sync::Mutex<Vec<tokio::task::JoinHandle<()>>>,
}

impl Drop for PeerLifecycle {
    fn drop(&mut self) {
        self.closed.store(true, Ordering::Release);
        self.shutdown.notify_waiters();
        if let Some(conn) = &self.direct_conn {
            conn.close();
        }
        if let Ok(mut tasks) = self.tasks.lock() {
            for t in tasks.drain(..) {
                t.abort();
            }
        }
    }
}

#[derive(Clone)]
pub struct PeerClient {
    remote_node_id: NodeId,
    carrier: CarrierKind,
    ctrl_tx: mpsc::Sender<(LaneId, AppMessage)>,
    bulk_tx: mpsc::Sender<(LaneId, AppMessage)>,
    closed: Arc<AtomicBool>,
    shutdown: Arc<Notify>,
    probe_notify: Arc<Notify>,
    next_req_id: Arc<AtomicU64>,
    next_attach_id: Arc<AtomicU64>,
    pending_rpcs: PendingRpcsMap,
    terminal_subs: TerminalSubsMap,
    downloads: DownloadsMap,
    lifecycle: Arc<PeerLifecycle>,
}

impl PeerClient {
    pub fn remote_node_id(&self) -> &NodeId {
        &self.remote_node_id
    }

    pub fn carrier(&self) -> CarrierKind {
        self.carrier
    }

    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire) || self.ctrl_tx.is_closed()
    }

    /// Explicitly terminates the peer connection and wakes all background tasks.
    pub fn close(&self) {
        self.closed.store(true, Ordering::Release);
        self.shutdown.notify_waiters();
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
        Self::connect_local_unix_internal(socket_path, local_node_id, event_tx, None).await
    }

    pub(crate) async fn connect_local_unix_with_notify(
        socket_path: &Path,
        local_node_id: NodeId,
        event_tx: mpsc::Sender<(NodeId, HostEvent)>,
        on_disconnect: mpsc::UnboundedSender<NodeId>,
    ) -> Result<Self> {
        Self::connect_local_unix_internal(socket_path, local_node_id, event_tx, Some(on_disconnect))
            .await
    }

    async fn connect_local_unix_internal(
        socket_path: &Path,
        local_node_id: NodeId,
        event_tx: mpsc::Sender<(NodeId, HostEvent)>,
        on_disconnect: Option<mpsc::UnboundedSender<NodeId>>,
    ) -> Result<Self> {
        let mut stream = UnixStream::connect(socket_path).await?;
        stream.write_all(&[UNIX_MAGIC_CLIENT]).await?;
        let (mut reader, mut writer) = stream.into_split();

        let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<(LaneId, AppMessage)>(512);
        let (bulk_tx, mut bulk_rx) = mpsc::channel::<(LaneId, AppMessage)>(64);
        let closed = Arc::new(AtomicBool::new(false));
        let shutdown = Arc::new(Notify::new());
        let probe_notify = Arc::new(Notify::new());
        let disconnect_notified = Arc::new(AtomicBool::new(false));
        let pending_rpcs: PendingRpcsMap = Arc::new(Mutex::new(HashMap::new()));
        let terminal_subs: TerminalSubsMap = Arc::new(Mutex::new(HashMap::new()));
        let downloads: DownloadsMap = Arc::new(Mutex::new(HashMap::new()));

        let w_closed = closed.clone();
        let w_shutdown = shutdown.clone();
        let w_disc_flag = disconnect_notified.clone();
        let w_on_disc = on_disconnect.clone();
        let w_nid = local_node_id.clone();
        let writer_task = tokio::spawn(async move {
            loop {
                let item = tokio::select! {
                    biased;
                    _ = w_shutdown.notified() => break,
                    m = ctrl_rx.recv() => m,
                    m = bulk_rx.recv() => m,
                };
                let Some((lane, msg)) = item else { break };
                if let Ok(b) = encode_wire(&(lane, msg)) {
                    if write_length_prefixed(&mut writer, &b).await.is_err() {
                        break;
                    }
                }
            }
            let _ = writer.shutdown().await;
            mark_closed(&w_closed, &w_shutdown, &w_disc_flag, &w_on_disc, &w_nid);
        });

        let r_closed = closed.clone();
        let r_shutdown = shutdown.clone();
        let r_disc_flag = disconnect_notified.clone();
        let r_on_disc = on_disconnect;
        let p_rpcs = pending_rpcs.clone();
        let t_subs = terminal_subs.clone();
        let dls = downloads.clone();
        let nid = local_node_id.clone();
        let reader_task = tokio::spawn(async move {
            loop {
                let frame = tokio::select! {
                    biased;
                    _ = r_shutdown.notified() => break,
                    res = read_length_prefixed(&mut reader) => match res {
                        Ok(f) => f,
                        Err(_) => break,
                    }
                };
                if let Ok((_lane, msg)) = decode_wire::<(LaneId, AppMessage)>(&frame) {
                    dispatch_app_message(&nid, msg, &p_rpcs, &t_subs, &dls, &event_tx).await;
                } else {
                    break;
                }
            }
            mark_closed(&r_closed, &r_shutdown, &r_disc_flag, &r_on_disc, &nid);
            fail_all_pending(&p_rpcs, &t_subs, &dls).await;
        });

        let lifecycle = Arc::new(PeerLifecycle {
            closed: closed.clone(),
            shutdown: shutdown.clone(),
            direct_conn: None,
            tasks: std::sync::Mutex::new(vec![writer_task, reader_task]),
        });

        let client = Self {
            remote_node_id: local_node_id,
            carrier: CarrierKind::LocalUnix,
            ctrl_tx,
            bulk_tx,
            closed,
            shutdown,
            probe_notify,
            next_req_id: Arc::new(AtomicU64::new(1)),
            next_attach_id: Arc::new(AtomicU64::new(1)),
            pending_rpcs,
            terminal_subs,
            downloads,
            lifecycle,
        };
        if let Err(e) = client.rpc(RpcOp::SubscribeEvents).await {
            client.close();
            return Err(e);
        }
        Ok(client)
    }

    /// Connects directly to a `nyaterminald` over LAN / configured public endpoints (TCP).
    /// Races TCP connect + Noise_IK handshake per candidate address so fake-IP / proxy SYN-acks
    /// on unreachable addresses can never hijack or stall a reachable LAN endpoint.
    pub async fn connect_direct(
        identity: &NodeIdentity,
        target: &NodeInfo,
        timeout: Duration,
        event_tx: mpsc::Sender<(NodeId, HostEvent)>,
    ) -> Result<Self> {
        Self::connect_direct_internal(identity, target, timeout, event_tx, None).await
    }

    pub(crate) async fn connect_direct_with_notify(
        identity: &NodeIdentity,
        target: &NodeInfo,
        timeout: Duration,
        event_tx: mpsc::Sender<(NodeId, HostEvent)>,
        on_disconnect: mpsc::UnboundedSender<NodeId>,
    ) -> Result<Self> {
        Self::connect_direct_internal(identity, target, timeout, event_tx, Some(on_disconnect))
            .await
    }

    async fn connect_direct_internal(
        identity: &NodeIdentity,
        target: &NodeInfo,
        timeout: Duration,
        event_tx: mpsc::Sender<(NodeId, HostEvent)>,
        on_disconnect: Option<mpsc::UnboundedSender<NodeId>>,
    ) -> Result<Self> {
        let mut raw_endpoints = target.lan_endpoints.clone();
        for pub_ep in &target.public_endpoints {
            if !raw_endpoints.contains(pub_ep) {
                raw_endpoints.push(pub_ep.clone());
            }
        }
        let addrs = parse_socket_addrs(&raw_endpoints);
        if addrs.is_empty() {
            return Err(anyhow!("no resolvable direct addresses for {}", target.node_id));
        }

        let (win_tx, mut win_rx) = mpsc::channel::<(DirectPeerConn, Arc<E2eeSession>)>(addrs.len().max(4));
        let mut racers = Vec::new();
        for addr in addrs {
            let id_clone = identity.clone();
            let target_id = target.node_id.clone();
            let target_x = target.x25519_pubkey;
            let tx = win_tx.clone();
            racers.push(tokio::spawn(async move {
                let Ok(conn) = dial_direct(&[addr], timeout).await else {
                    return;
                };
                let Ok((pending, init_pkt)) =
                    E2eeSession::start_initiator(&id_clone, target_id, target_x)
                else {
                    conn.close();
                    return;
                };
                if conn.send(LaneId::HANDSHAKE, &init_pkt).await.is_err() {
                    conn.close();
                    return;
                }
                let Ok(Some((_, resp_pkt))) = tokio::time::timeout(timeout, conn.recv()).await
                else {
                    conn.close();
                    return;
                };
                if let Ok(e2ee) = pending.finish(resp_pkt) {
                    if let Err(mpsc::error::SendError((extra_conn, _))) = tx.send((conn, e2ee)).await {
                        extra_conn.close();
                    }
                } else {
                    conn.close();
                }
            }));
        }
        drop(win_tx);

        let winner = tokio::time::timeout(timeout, win_rx.recv()).await;
        for h in racers {
            h.abort();
        }
        // Drain & close any losing connections that also raced into `win_rx` before abort.
        win_rx.close();
        while let Ok((loser_conn, _)) = win_rx.try_recv() {
            loser_conn.close();
        }
        let (conn, e2ee) = match winner {
            Ok(Some(pair)) => pair,
            _ => return Err(anyhow!("direct Noise handshake timed out for {}", target.node_id)),
        };

        info!(
            "established direct E2EE session to {} via {} ({})",
            target.node_id,
            conn.kind().as_str(),
            conn.remote_addr()
        );

        let carrier = conn.kind();
        let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<(LaneId, AppMessage)>(512);
        let (bulk_tx, mut bulk_rx) = mpsc::channel::<(LaneId, AppMessage)>(64);
        let closed = Arc::new(AtomicBool::new(false));
        let shutdown = Arc::new(Notify::new());
        let probe_notify = Arc::new(Notify::new());
        let disconnect_notified = Arc::new(AtomicBool::new(false));
        let pending_rpcs: PendingRpcsMap = Arc::new(Mutex::new(HashMap::new()));
        let terminal_subs: TerminalSubsMap = Arc::new(Mutex::new(HashMap::new()));
        let downloads: DownloadsMap = Arc::new(Mutex::new(HashMap::new()));

        let started_at = tokio::time::Instant::now();
        let last_rx_ms = Arc::new(AtomicU64::new(0));

        let conn_w = conn.clone();
        let e2ee_w = e2ee.clone();
        let w_closed = closed.clone();
        let w_shutdown = shutdown.clone();
        let w_probe = probe_notify.clone();
        let w_last_rx = last_rx_ms.clone();
        let w_disc_flag = disconnect_notified.clone();
        let w_on_disc = on_disconnect.clone();
        let w_nid = target.node_id.clone();
        let writer_task = tokio::spawn(async move {
            let mut ping_interval = tokio::time::interval(KEEPALIVE_INTERVAL);
            ping_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            ping_interval.tick().await;
            let mut ping_nonce = 1u64;
            let mut probe_check: Option<(u64, tokio::time::Instant)> = None;

            loop {
                let probe_deadline = probe_check
                    .map(|(_, at)| at + PROBE_TIMEOUT)
                    .unwrap_or_else(|| tokio::time::Instant::now() + Duration::from_secs(3600));
                let has_probe = probe_check.is_some();

                tokio::select! {
                    biased;
                    _ = w_shutdown.notified() => break,
                    ctrl = ctrl_rx.recv() => {
                        let Some((lane, msg)) = ctrl else { break };
                        if let Ok(pkt) = e2ee_w.seal(lane, msg) {
                            if conn_w.send(lane, &pkt).await.is_err() {
                                break;
                            }
                        }
                    }
                    bulk = bulk_rx.recv() => {
                        let Some((lane, msg)) = bulk else { break };
                        if let Ok(pkt) = e2ee_w.seal(lane, msg) {
                            if conn_w.send(lane, &pkt).await.is_err() {
                                break;
                            }
                        }
                    }
                    _ = w_probe.notified() => {
                        ping_nonce = ping_nonce.wrapping_add(1);
                        let ping = E2eePacket::SessionPing {
                            session_id: e2ee_w.session_id(),
                            nonce: ping_nonce,
                        };
                        if conn_w.send(LaneId::CONTROL, &ping).await.is_err() {
                            break;
                        }
                        if probe_check.is_none() {
                            probe_check = Some((
                                w_last_rx.load(Ordering::Acquire),
                                tokio::time::Instant::now(),
                            ));
                        }
                    }
                    _ = tokio::time::sleep_until(probe_deadline), if has_probe => {
                        if let Some((rx_before, _)) = probe_check.take() {
                            if w_last_rx.load(Ordering::Acquire) == rx_before {
                                warn!("direct peer {} failed wake keepalive probe; disconnecting", w_nid);
                                break;
                            }
                        }
                    }
                    _ = ping_interval.tick() => {
                        let now_ms = started_at.elapsed().as_millis() as u64;
                        let last = w_last_rx.load(Ordering::Acquire);
                        if now_ms.saturating_sub(last) > KEEPALIVE_TIMEOUT_MS {
                            warn!("direct peer {} keepalive timed out; disconnecting", w_nid);
                            break;
                        }
                        ping_nonce = ping_nonce.wrapping_add(1);
                        let ping = E2eePacket::SessionPing {
                            session_id: e2ee_w.session_id(),
                            nonce: ping_nonce,
                        };
                        if conn_w.send(LaneId::CONTROL, &ping).await.is_err() {
                            break;
                        }
                    }
                }
            }
            conn_w.close();
            mark_closed(&w_closed, &w_shutdown, &w_disc_flag, &w_on_disc, &w_nid);
        });

        let conn_r = conn.clone();
        let r_closed = closed.clone();
        let r_shutdown = shutdown.clone();
        let r_last_rx = last_rx_ms;
        let r_disc_flag = disconnect_notified;
        let r_on_disc = on_disconnect;
        let p_rpcs = pending_rpcs.clone();
        let t_subs = terminal_subs.clone();
        let dls = downloads.clone();
        let nid = target.node_id.clone();
        let reader_task = tokio::spawn(async move {
            loop {
                let pkt = tokio::select! {
                    biased;
                    _ = r_shutdown.notified() => break,
                    res = conn_r.recv() => match res {
                        Some((_lane, p)) => p,
                        None => break,
                    }
                };
                match pkt {
                    E2eePacket::SessionPong { session_id, .. }
                        if session_id == e2ee.session_id() =>
                    {
                        r_last_rx.store(started_at.elapsed().as_millis() as u64, Ordering::Release);
                    }
                    E2eePacket::SessionPing { session_id, nonce }
                        if session_id == e2ee.session_id() =>
                    {
                        r_last_rx.store(started_at.elapsed().as_millis() as u64, Ordering::Release);
                        let _ = conn_r
                            .send(LaneId::CONTROL, &E2eePacket::SessionPong { session_id, nonce })
                            .await;
                    }
                    other => {
                        if let Ok(msgs) = e2ee.open(other) {
                            r_last_rx
                                .store(started_at.elapsed().as_millis() as u64, Ordering::Release);
                            for (_l, msg) in msgs {
                                dispatch_app_message(&nid, msg, &p_rpcs, &t_subs, &dls, &event_tx)
                                    .await;
                            }
                        }
                    }
                }
            }
            conn_r.close();
            mark_closed(&r_closed, &r_shutdown, &r_disc_flag, &r_on_disc, &nid);
            fail_all_pending(&p_rpcs, &t_subs, &dls).await;
        });

        let lifecycle = Arc::new(PeerLifecycle {
            closed: closed.clone(),
            shutdown: shutdown.clone(),
            direct_conn: Some(conn),
            tasks: std::sync::Mutex::new(vec![writer_task, reader_task]),
        });

        let client = Self {
            remote_node_id: target.node_id.clone(),
            carrier,
            ctrl_tx,
            bulk_tx,
            closed,
            shutdown,
            probe_notify,
            next_req_id: Arc::new(AtomicU64::new(1)),
            next_attach_id: Arc::new(AtomicU64::new(1)),
            pending_rpcs,
            terminal_subs,
            downloads,
            lifecycle,
        };
        if let Err(e) = client.rpc(RpcOp::SubscribeEvents).await {
            client.close();
            return Err(e);
        }
        Ok(client)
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
        Self::connect_relayed_internal(identity, target, relay, envelope_rx, timeout, event_tx, None)
            .await
    }

    pub(crate) async fn connect_relayed_with_notify(
        identity: &NodeIdentity,
        target: &NodeInfo,
        relay: RelayConnection,
        envelope_rx: mpsc::Receiver<(LaneId, Vec<u8>)>,
        timeout: Duration,
        event_tx: mpsc::Sender<(NodeId, HostEvent)>,
        on_disconnect: mpsc::UnboundedSender<NodeId>,
    ) -> Result<Self> {
        Self::connect_relayed_internal(
            identity,
            target,
            relay,
            envelope_rx,
            timeout,
            event_tx,
            Some(on_disconnect),
        )
        .await
    }

    async fn connect_relayed_internal(
        identity: &NodeIdentity,
        target: &NodeInfo,
        relay: RelayConnection,
        mut envelope_rx: mpsc::Receiver<(LaneId, Vec<u8>)>,
        timeout: Duration,
        event_tx: mpsc::Sender<(NodeId, HostEvent)>,
        on_disconnect: Option<mpsc::UnboundedSender<NodeId>>,
    ) -> Result<Self> {
        let (pending, init_pkt) =
            E2eeSession::start_initiator(identity, target.node_id.clone(), target.x25519_pubkey)?;
        let expected_sid = pending.session_id();
        relay
            .send(&RelayWire::RelayEnvelope {
                src_node: identity.node_id().clone(),
                dst_node: target.node_id.clone(),
                lane: LaneId::HANDSHAKE,
                payload: encode_wire(&init_pkt)?,
            })
            .await?;

        let resp_pkt: E2eePacket = tokio::time::timeout(timeout, async {
            while let Some((_lane, bytes)) = envelope_rx.recv().await {
                if let Ok(pkt @ E2eePacket::HandshakeResp { session_id, .. }) =
                    decode_wire::<E2eePacket>(&bytes)
                {
                    if session_id == expected_sid {
                        return Ok(pkt);
                    }
                }
            }
            Err(anyhow!("relay channel closed during handshake"))
        })
        .await
        .map_err(|_| anyhow!("relayed Noise handshake timeout for {}", target.node_id))??;

        let e2ee = pending.finish(resp_pkt)?;
        let carrier = relay.kind();
        info!(
            "established relayed E2EE session to {} via {}",
            target.node_id,
            carrier.as_str()
        );

        let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<(LaneId, AppMessage)>(512);
        let (bulk_tx, mut bulk_rx) = mpsc::channel::<(LaneId, AppMessage)>(64);
        let closed = Arc::new(AtomicBool::new(false));
        let shutdown = Arc::new(Notify::new());
        let probe_notify = Arc::new(Notify::new());
        let disconnect_notified = Arc::new(AtomicBool::new(false));
        let pending_rpcs: PendingRpcsMap = Arc::new(Mutex::new(HashMap::new()));
        let terminal_subs: TerminalSubsMap = Arc::new(Mutex::new(HashMap::new()));
        let downloads: DownloadsMap = Arc::new(Mutex::new(HashMap::new()));

        let started_at = tokio::time::Instant::now();
        let last_rx_ms = Arc::new(AtomicU64::new(0));

        let my_id = identity.node_id().clone();
        let dst_id = target.node_id.clone();
        let relay_w = relay.clone();
        let e2ee_w = e2ee.clone();
        let w_closed = closed.clone();
        let w_shutdown = shutdown.clone();
        let w_probe = probe_notify.clone();
        let w_last_rx = last_rx_ms.clone();
        let w_disc_flag = disconnect_notified.clone();
        let w_on_disc = on_disconnect.clone();
        let w_nid = target.node_id.clone();
        let writer_task = tokio::spawn(async move {
            let mut ping_interval = tokio::time::interval(KEEPALIVE_INTERVAL);
            ping_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            ping_interval.tick().await;
            let mut ping_nonce = 1u64;
            let mut probe_check: Option<(u64, tokio::time::Instant)> = None;

            loop {
                let probe_deadline = probe_check
                    .map(|(_, at)| at + PROBE_TIMEOUT)
                    .unwrap_or_else(|| tokio::time::Instant::now() + Duration::from_secs(3600));
                let has_probe = probe_check.is_some();

                tokio::select! {
                    biased;
                    _ = w_shutdown.notified() => break,
                    ctrl = ctrl_rx.recv() => {
                        let Some((lane, msg)) = ctrl else { break };
                        if let Ok(pkt) = e2ee_w.seal(lane, msg) {
                            if let Ok(bytes) = encode_wire(&pkt) {
                                if relay_w
                                    .send(&RelayWire::RelayEnvelope {
                                        src_node: my_id.clone(),
                                        dst_node: dst_id.clone(),
                                        lane,
                                        payload: bytes,
                                    })
                                    .await
                                    .is_err()
                                {
                                    break;
                                }
                            }
                        }
                    }
                    bulk = bulk_rx.recv() => {
                        let Some((lane, msg)) = bulk else { break };
                        if let Ok(pkt) = e2ee_w.seal(lane, msg) {
                            if let Ok(bytes) = encode_wire(&pkt) {
                                if relay_w
                                    .send(&RelayWire::RelayEnvelope {
                                        src_node: my_id.clone(),
                                        dst_node: dst_id.clone(),
                                        lane,
                                        payload: bytes,
                                    })
                                    .await
                                    .is_err()
                                {
                                    break;
                                }
                            }
                        }
                    }
                    _ = w_probe.notified() => {
                        ping_nonce = ping_nonce.wrapping_add(1);
                        let ping = E2eePacket::SessionPing {
                            session_id: e2ee_w.session_id(),
                            nonce: ping_nonce,
                        };
                        if let Ok(bytes) = encode_wire(&ping) {
                            if relay_w
                                .send(&RelayWire::RelayEnvelope {
                                    src_node: my_id.clone(),
                                    dst_node: dst_id.clone(),
                                    lane: LaneId::CONTROL,
                                    payload: bytes,
                                })
                                .await
                                .is_err()
                            {
                                break;
                            }
                        }
                        if probe_check.is_none() {
                            probe_check = Some((
                                w_last_rx.load(Ordering::Acquire),
                                tokio::time::Instant::now(),
                            ));
                        }
                    }
                    _ = tokio::time::sleep_until(probe_deadline), if has_probe => {
                        if let Some((rx_before, _)) = probe_check.take() {
                            if w_last_rx.load(Ordering::Acquire) == rx_before {
                                warn!("relayed peer {} failed wake keepalive probe; disconnecting", w_nid);
                                break;
                            }
                        }
                    }
                    _ = ping_interval.tick() => {
                        let now_ms = started_at.elapsed().as_millis() as u64;
                        let last = w_last_rx.load(Ordering::Acquire);
                        if now_ms.saturating_sub(last) > KEEPALIVE_TIMEOUT_MS {
                            warn!("relayed peer {} keepalive timed out; disconnecting", w_nid);
                            break;
                        }
                        ping_nonce = ping_nonce.wrapping_add(1);
                        let ping = E2eePacket::SessionPing {
                            session_id: e2ee_w.session_id(),
                            nonce: ping_nonce,
                        };
                        if let Ok(bytes) = encode_wire(&ping) {
                            if relay_w
                                .send(&RelayWire::RelayEnvelope {
                                    src_node: my_id.clone(),
                                    dst_node: dst_id.clone(),
                                    lane: LaneId::CONTROL,
                                    payload: bytes,
                                })
                                .await
                                .is_err()
                            {
                                break;
                            }
                        }
                    }
                }
            }
            mark_closed(&w_closed, &w_shutdown, &w_disc_flag, &w_on_disc, &w_nid);
        });

        let relay_r = relay;
        let r_my_id = identity.node_id().clone();
        let r_closed = closed.clone();
        let r_shutdown = shutdown.clone();
        let r_last_rx = last_rx_ms;
        let r_disc_flag = disconnect_notified;
        let r_on_disc = on_disconnect;
        let p_rpcs = pending_rpcs.clone();
        let t_subs = terminal_subs.clone();
        let dls = downloads.clone();
        let nid = target.node_id.clone();
        let reader_task = tokio::spawn(async move {
            loop {
                let bytes = tokio::select! {
                    biased;
                    _ = r_shutdown.notified() => break,
                    res = envelope_rx.recv() => match res {
                        Some((_lane, b)) => b,
                        None => break,
                    }
                };
                if let Ok(pkt) = decode_wire::<E2eePacket>(&bytes) {
                    match pkt {
                        E2eePacket::SessionPong { session_id, .. }
                            if session_id == e2ee.session_id() =>
                        {
                            r_last_rx.store(
                                started_at.elapsed().as_millis() as u64,
                                Ordering::Release,
                            );
                        }
                        E2eePacket::SessionPing { session_id, nonce }
                            if session_id == e2ee.session_id() =>
                        {
                            r_last_rx.store(
                                started_at.elapsed().as_millis() as u64,
                                Ordering::Release,
                            );
                            if let Ok(b) = encode_wire(&E2eePacket::SessionPong { session_id, nonce })
                            {
                                let _ = relay_r
                                    .send(&RelayWire::RelayEnvelope {
                                        src_node: r_my_id.clone(),
                                        dst_node: nid.clone(),
                                        lane: LaneId::CONTROL,
                                        payload: b,
                                    })
                                    .await;
                            }
                        }
                        other => {
                            if let Ok(msgs) = e2ee.open(other) {
                                r_last_rx.store(
                                    started_at.elapsed().as_millis() as u64,
                                    Ordering::Release,
                                );
                                for (_l, msg) in msgs {
                                    dispatch_app_message(
                                        &nid, msg, &p_rpcs, &t_subs, &dls, &event_tx,
                                    )
                                    .await;
                                }
                            }
                        }
                    }
                }
            }
            mark_closed(&r_closed, &r_shutdown, &r_disc_flag, &r_on_disc, &nid);
            fail_all_pending(&p_rpcs, &t_subs, &dls).await;
        });

        let lifecycle = Arc::new(PeerLifecycle {
            closed: closed.clone(),
            shutdown: shutdown.clone(),
            direct_conn: None,
            tasks: std::sync::Mutex::new(vec![writer_task, reader_task]),
        });

        let client = Self {
            remote_node_id: target.node_id.clone(),
            carrier,
            ctrl_tx,
            bulk_tx,
            closed,
            shutdown,
            probe_notify,
            next_req_id: Arc::new(AtomicU64::new(1)),
            next_attach_id: Arc::new(AtomicU64::new(1)),
            pending_rpcs,
            terminal_subs,
            downloads,
            lifecycle,
        };
        if let Err(e) = client.rpc(RpcOp::SubscribeEvents).await {
            client.close();
            return Err(e);
        }
        Ok(client)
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
        {
            let mut map = self.pending_rpcs.lock().await;
            map.insert(req_id, tx);
        }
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
            self.pending_rpcs.lock().await.remove(&req_id);
            return Err(anyhow!("peer connection closed"));
        }
        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(res)) => res,
            Ok(Err(_)) => {
                self.pending_rpcs.lock().await.remove(&req_id);
                Err(anyhow!("rpc channel closed"))
            }
            Err(_) => {
                self.pending_rpcs.lock().await.remove(&req_id);
                Err(anyhow!("rpc timeout"))
            }
        }
    }

    pub async fn list_windows(&self) -> Result<Vec<WindowInfo>> {
        match self.rpc(RpcOp::ListWindows).await? {
            RpcValue::Windows(w) => Ok(w),
            other => Err(anyhow!("unexpected rpc value: {other:?}")),
        }
    }

    pub async fn create_window(
        &self,
        cols: u16,
        rows: u16,
        cwd: Option<String>,
        command: Option<Vec<String>>,
        labels: BTreeMap<String, String>,
    ) -> Result<WindowInfo> {
        match self
            .rpc(RpcOp::CreateWindow {
                cols,
                rows,
                cwd,
                command,
                labels,
            })
            .await?
        {
            RpcValue::Window(w) => Ok(w),
            other => Err(anyhow!("unexpected rpc value: {other:?}")),
        }
    }

    pub async fn close_window(&self, window_id: WindowId) -> Result<()> {
        self.rpc(RpcOp::CloseWindow { window_id }).await?;
        Ok(())
    }

    pub async fn patch_window_labels(
        &self,
        window_id: WindowId,
        patch: LabelPatch,
    ) -> Result<WindowInfo> {
        match self
            .rpc(RpcOp::PatchWindowLabels { window_id, patch })
            .await?
        {
            RpcValue::Window(w) => Ok(w),
            other => Err(anyhow!("unexpected rpc value: {other:?}")),
        }
    }

    pub async fn acknowledge_agent(&self, window_id: WindowId) -> Result<()> {
        self.rpc(RpcOp::AcknowledgeAgent { window_id }).await?;
        Ok(())
    }

    pub async fn get_host_info(&self) -> Result<HostRuntimeInfo> {
        match self.rpc(RpcOp::GetHostInfo).await? {
            RpcValue::HostInfo(info) => Ok(info),
            other => Err(anyhow!("unexpected host info reply: {other:?}")),
        }
    }

    pub async fn start_upgrade(&self, req: StartUpgradeRequest) -> Result<StartUpgradeResponse> {
        match self.rpc(RpcOp::StartUpgrade(req)).await? {
            RpcValue::UpgradeStarted(resp) => Ok(resp),
            other => Err(anyhow!("unexpected start_upgrade reply: {other:?}")),
        }
    }

    pub async fn cancel_upgrade(&self) -> Result<()> {
        self.rpc(RpcOp::CancelUpgrade).await?;
        Ok(())
    }

    /// Mode 2 (Client E2EE Push): streams a local binary or `.tar.gz` archive into the daemon's
    /// dedicated secure staging directory over E2EE, returning `(UploadResult, sha256_hex)`.
    pub async fn push_upgrade_file(&self, local_path: &Path) -> Result<(UploadResult, String)> {
        use tokio::io::AsyncReadExt;
        let meta = tokio::fs::metadata(local_path).await?;
        let total_size = meta.len();
        let filename = local_path
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_else(|| "nyaterminald".into());

        let transfer_id = self.next_req_id.fetch_add(1, Ordering::Relaxed);
        match self
            .rpc(RpcOp::PrepareUpgradeUpload {
                transfer_id,
                filename,
                total_size,
            })
            .await?
        {
            RpcValue::UpgradeUploadPrepared { .. } => {}
            other => return Err(anyhow!("unexpected prepare_upgrade_upload reply: {other:?}")),
        }

        let mut file = tokio::fs::File::open(local_path).await?;
        let mut buf = vec![0u8; FILE_CHUNK_SIZE];
        let mut offset = 0u64;
        let mut chunks_since_fence = 0u32;
        let mut hasher = Sha256::new();
        let lane = LaneId::for_transfer(transfer_id);

        loop {
            if self.is_closed() {
                return Err(anyhow!("connection closed during upgrade push"));
            }
            let n = file.read(&mut buf).await?;
            if n == 0 {
                break;
            }
            hasher.update(&buf[..n]);
            let eof = offset + n as u64 >= total_size;
            self.bulk_tx
                .send((
                    lane,
                    AppMessage::FileChunk {
                        transfer_id,
                        offset,
                        data: buf[..n].to_vec(),
                        eof,
                    },
                ))
                .await
                .map_err(|_| anyhow!("connection closed during upgrade push"))?;
            offset += n as u64;
            chunks_since_fence += 1;
            if self.carrier == CarrierKind::RelayWss && !eof && chunks_since_fence >= 64 {
                self.rpc_on_lane_with_timeout(lane, RpcOp::Ping, FINISH_UPLOAD_TIMEOUT)
                    .await?;
                chunks_since_fence = 0;
            }
        }

        let sha_hex = hex::encode(hasher.finalize());
        match self
            .rpc_on_lane_with_timeout(
                lane,
                RpcOp::FinishUpload { transfer_id },
                FINISH_UPLOAD_TIMEOUT,
            )
            .await?
        {
            RpcValue::Upload(res) => Ok((res, sha_hex)),
            other => Err(anyhow!("unexpected upgrade push finish reply: {other:?}")),
        }
    }

    /// Mode 2 (Client E2EE Push): streams in-memory bytes into the daemon's secure upgrade staging dir.
    pub async fn push_upgrade_bytes(
        &self,
        filename: &str,
        data: &[u8],
    ) -> Result<(UploadResult, String)> {
        let total_size = data.len() as u64;
        let transfer_id = self.next_req_id.fetch_add(1, Ordering::Relaxed);
        match self
            .rpc(RpcOp::PrepareUpgradeUpload {
                transfer_id,
                filename: filename.to_string(),
                total_size,
            })
            .await?
        {
            RpcValue::UpgradeUploadPrepared { .. } => {}
            other => return Err(anyhow!("unexpected prepare_upgrade_upload reply: {other:?}")),
        }

        let lane = LaneId::for_transfer(transfer_id);
        let mut offset = 0u64;
        let mut chunks_since_fence = 0u32;
        let mut hasher = Sha256::new();
        for chunk in data.chunks(FILE_CHUNK_SIZE) {
            if self.is_closed() {
                return Err(anyhow!("connection closed during upgrade push"));
            }
            hasher.update(chunk);
            let eof = offset + chunk.len() as u64 >= total_size;
            self.bulk_tx
                .send((
                    lane,
                    AppMessage::FileChunk {
                        transfer_id,
                        offset,
                        data: chunk.to_vec(),
                        eof,
                    },
                ))
                .await
                .map_err(|_| anyhow!("connection closed during upgrade push"))?;
            offset += chunk.len() as u64;
            chunks_since_fence += 1;
            if self.carrier == CarrierKind::RelayWss && !eof && chunks_since_fence >= 64 {
                self.rpc_on_lane_with_timeout(lane, RpcOp::Ping, FINISH_UPLOAD_TIMEOUT)
                    .await?;
                chunks_since_fence = 0;
            }
        }

        let sha_hex = hex::encode(hasher.finalize());
        match self
            .rpc_on_lane_with_timeout(
                lane,
                RpcOp::FinishUpload { transfer_id },
                FINISH_UPLOAD_TIMEOUT,
            )
            .await?
        {
            RpcValue::Upload(res) => Ok((res, sha_hex)),
            other => Err(anyhow!("unexpected upgrade push finish reply: {other:?}")),
        }
    }

    pub async fn list_dir(&self, path: String) -> Result<ListDirResult> {
        match self.rpc(RpcOp::ListDir { path }).await? {
            RpcValue::Dir(d) => Ok(d),
            other => Err(anyhow!("unexpected rpc value: {other:?}")),
        }
    }

    pub async fn read_file_range(
        &self,
        path: String,
        offset: u64,
        length: u32,
    ) -> Result<ReadFileResult> {
        match self
            .rpc(RpcOp::ReadFileRange {
                path,
                offset,
                length,
            })
            .await?
        {
            RpcValue::FileData(d) => Ok(d),
            other => Err(anyhow!("unexpected rpc value: {other:?}")),
        }
    }

    pub async fn upload_file(
        &self,
        local_path: &Path,
        remote_path: String,
        policy: ConflictPolicy,
    ) -> Result<UploadResult> {
        use tokio::io::AsyncReadExt;
        let meta = tokio::fs::metadata(local_path).await?;
        let total_size = meta.len();
        let transfer_id = self.next_req_id.fetch_add(1, Ordering::Relaxed);
        self.rpc(RpcOp::StartUpload {
            transfer_id,
            path: remote_path,
            total_size,
            policy,
        })
        .await?;

        let mut file = tokio::fs::File::open(local_path).await?;
        let mut buf = vec![0u8; FILE_CHUNK_SIZE];
        let mut offset = 0u64;
        let mut chunks_since_fence = 0u32;
        let lane = LaneId::for_transfer(transfer_id);
        loop {
            if self.is_closed() {
                return Err(anyhow!("connection closed during upload"));
            }
            let n = file.read(&mut buf).await?;
            if n == 0 {
                break;
            }
            let eof = offset + n as u64 >= total_size;
            self.bulk_tx
                .send((
                    lane,
                    AppMessage::FileChunk {
                        transfer_id,
                        offset,
                        data: buf[..n].to_vec(),
                        eof,
                    },
                ))
                .await
                .map_err(|_| anyhow!("connection closed during upload"))?;
            offset += n as u64;
            chunks_since_fence += 1;
            if self.carrier == CarrierKind::RelayWss && !eof && chunks_since_fence >= 64 {
                self.rpc_on_lane_with_timeout(lane, RpcOp::Ping, FINISH_UPLOAD_TIMEOUT)
                    .await?;
                chunks_since_fence = 0;
            }
        }

        // Send FinishUpload on the exact same P3 transfer lane so it strictly follows all FileChunks
        // without blocking P0 keystrokes or tripping a short 15s control RPC timeout.
        match self
            .rpc_on_lane_with_timeout(lane, RpcOp::FinishUpload { transfer_id }, FINISH_UPLOAD_TIMEOUT)
            .await?
        {
            RpcValue::Upload(res) => Ok(res),
            other => Err(anyhow!("unexpected upload reply: {other:?}")),
        }
    }

    /// Uploads in-memory bytes (e.g. pasted clipboard screenshot PNG) directly to a remote path.
    pub async fn upload_bytes(
        &self,
        data: &[u8],
        remote_path: String,
        policy: ConflictPolicy,
    ) -> Result<UploadResult> {
        let total_size = data.len() as u64;
        let transfer_id = self.next_req_id.fetch_add(1, Ordering::Relaxed);
        self.rpc(RpcOp::StartUpload {
            transfer_id,
            path: remote_path,
            total_size,
            policy,
        })
        .await?;

        let lane = LaneId::for_transfer(transfer_id);
        let mut offset = 0u64;
        let mut chunks_since_fence = 0u32;
        for chunk in data.chunks(FILE_CHUNK_SIZE) {
            if self.is_closed() {
                return Err(anyhow!("connection closed during upload"));
            }
            let eof = offset + chunk.len() as u64 >= total_size;
            self.bulk_tx
                .send((
                    lane,
                    AppMessage::FileChunk {
                        transfer_id,
                        offset,
                        data: chunk.to_vec(),
                        eof,
                    },
                ))
                .await
                .map_err(|_| anyhow!("connection closed during upload"))?;
            offset += chunk.len() as u64;
            chunks_since_fence += 1;
            if self.carrier == CarrierKind::RelayWss && !eof && chunks_since_fence >= 64 {
                self.rpc_on_lane_with_timeout(lane, RpcOp::Ping, FINISH_UPLOAD_TIMEOUT)
                    .await?;
                chunks_since_fence = 0;
            }
        }

        match self
            .rpc_on_lane_with_timeout(lane, RpcOp::FinishUpload { transfer_id }, FINISH_UPLOAD_TIMEOUT)
            .await?
        {
            RpcValue::Upload(res) => Ok(res),
            other => Err(anyhow!("unexpected upload reply: {other:?}")),
        }
    }

    pub async fn download_file(&self, remote_path: String, local_path: &Path) -> Result<u64> {
        use tokio::io::AsyncWriteExt;
        let transfer_id = self.next_req_id.fetch_add(1, Ordering::Relaxed);
        let (tx, mut rx) = mpsc::channel(64);
        {
            self.downloads.lock().await.insert(transfer_id, tx);
        }

        let res: Result<u64> = async {
            let _ = self
                .rpc(RpcOp::StartDownload {
                    transfer_id,
                    path: remote_path,
                    offset: 0,
                })
                .await?;

            if let Some(parent) = local_path.parent() {
                tokio::fs::create_dir_all(parent).await?;
            }
            let mut file = tokio::fs::File::create(local_path).await?;
            let mut written = 0u64;
            let mut got_eof = false;
            while let Some(item) = rx.recv().await {
                let (data, eof) = item?;
                if !data.is_empty() {
                    file.write_all(&data).await?;
                    written += data.len() as u64;
                }
                if eof {
                    got_eof = true;
                    break;
                }
            }
            if !got_eof {
                return Err(anyhow!("download interrupted before EOF"));
            }
            file.flush().await?;
            Ok(written)
        }
        .await;

        self.downloads.lock().await.remove(&transfer_id);
        if res.is_err() {
            let _ = tokio::fs::remove_file(local_path).await;
        }
        res
    }

    pub async fn attach_terminal(
        &self,
        window_id: WindowId,
        cols: u16,
        rows: u16,
        last_seq: Option<u64>,
        resume_epoch: Option<u64>,
        take_control: bool,
    ) -> Result<mpsc::Receiver<TerminalStreamEvent>> {
        let (_id, rx) = self
            .attach_terminal_tracked(window_id, cols, rows, last_seq, resume_epoch, take_control)
            .await?;
        Ok(rx)
    }

    pub(crate) async fn attach_terminal_tracked(
        &self,
        window_id: WindowId,
        cols: u16,
        rows: u16,
        last_seq: Option<u64>,
        resume_epoch: Option<u64>,
        take_control: bool,
    ) -> Result<(u64, mpsc::Receiver<TerminalStreamEvent>)> {
        if self.is_closed() {
            return Err(anyhow!("connection closed"));
        }
        let attach_id = self.next_attach_id.fetch_add(1, Ordering::Relaxed);
        let (tx, rx) = mpsc::channel(256);
        {
            self.terminal_subs
                .lock()
                .await
                .insert(window_id.clone(), (attach_id, tx));
        }
        if self
            .ctrl_tx
            .send((
                LaneId::CONTROL,
                AppMessage::TerminalAttach {
                    window_id: window_id.clone(),
                    cols,
                    rows,
                    last_seq,
                    resume_epoch,
                    take_control,
                },
            ))
            .await
            .is_err()
        {
            let mut subs = self.terminal_subs.lock().await;
            if subs.get(&window_id).map(|(id, _)| *id) == Some(attach_id) {
                subs.remove(&window_id);
            }
            return Err(anyhow!("connection closed"));
        }
        Ok((attach_id, rx))
    }

    pub async fn detach_terminal(&self, window_id: &WindowId) {
        self.terminal_subs.lock().await.remove(window_id);
        let _ = self
            .ctrl_tx
            .send((
                LaneId::CONTROL,
                AppMessage::TerminalDetach {
                    window_id: window_id.clone(),
                },
            ))
            .await;
    }

    /// Detaches only if `attach_id` still owns `window_id`, preventing a torn-down stream from
    /// killing a newer reattached stream for the same window.
    pub(crate) async fn detach_terminal_tracked(&self, window_id: &WindowId, attach_id: u64) {
        let should_send = {
            let mut subs = self.terminal_subs.lock().await;
            if subs.get(window_id).map(|(id, _)| *id) == Some(attach_id) {
                subs.remove(window_id);
                true
            } else {
                false
            }
        };
        if should_send {
            let _ = self
                .ctrl_tx
                .send((
                    LaneId::CONTROL,
                    AppMessage::TerminalDetach {
                        window_id: window_id.clone(),
                    },
                ))
                .await;
        }
    }

    pub fn try_send_input(&self, window_id: WindowId, data: Vec<u8>) -> bool {
        if self.is_closed() {
            return false;
        }
        self.ctrl_tx
            .try_send((LaneId::CONTROL, AppMessage::TerminalInput { window_id, data }))
            .is_ok()
    }

    pub async fn send_input(&self, window_id: WindowId, data: Vec<u8>) -> Result<()> {
        if self.is_closed() {
            return Err(anyhow!("connection closed"));
        }
        self.ctrl_tx
            .send((LaneId::CONTROL, AppMessage::TerminalInput { window_id, data }))
            .await
            .map_err(|_| anyhow!("connection closed"))
    }

    pub async fn send_resize(
        &self,
        window_id: WindowId,
        cols: u16,
        rows: u16,
        take_control: bool,
    ) -> Result<()> {
        if self.is_closed() {
            return Err(anyhow!("connection closed"));
        }
        self.ctrl_tx
            .send((
                LaneId::CONTROL,
                AppMessage::TerminalResize {
                    window_id,
                    cols,
                    rows,
                    take_control,
                },
            ))
            .await
            .map_err(|_| anyhow!("connection closed"))
    }

    pub fn try_send_credit(&self, window_id: WindowId, credits: u32) -> bool {
        if self.is_closed() {
            return false;
        }
        self.ctrl_tx
            .try_send((
                LaneId::CONTROL,
                AppMessage::TerminalCredit { window_id, credits },
            ))
            .is_ok()
    }

    pub async fn send_credit(&self, window_id: WindowId, credits: u32) -> Result<()> {
        if self.is_closed() {
            return Err(anyhow!("connection closed"));
        }
        self.ctrl_tx
            .send((
                LaneId::CONTROL,
                AppMessage::TerminalCredit { window_id, credits },
            ))
            .await
            .map_err(|_| anyhow!("connection closed"))
    }
}

fn mark_closed(
    closed: &AtomicBool,
    shutdown: &Notify,
    notified_flag: &AtomicBool,
    on_disconnect: &Option<mpsc::UnboundedSender<NodeId>>,
    node_id: &NodeId,
) {
    closed.store(true, Ordering::Release);
    shutdown.notify_waiters();
    if !notified_flag.swap(true, Ordering::AcqRel) {
        if let Some(tx) = on_disconnect {
            let _ = tx.send(node_id.clone());
        }
    }
}

async fn dispatch_app_message(
    node_id: &NodeId,
    msg: AppMessage,
    pending_rpcs: &PendingRpcsMap,
    terminal_subs: &TerminalSubsMap,
    downloads: &DownloadsMap,
    event_tx: &mpsc::Sender<(NodeId, HostEvent)>,
) {
    match msg {
        AppMessage::RpcResponse { req_id, result } => {
            if let Some(tx) = pending_rpcs.lock().await.remove(&req_id) {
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
            if let Some((_, tx)) = terminal_subs.lock().await.get(&window_id).cloned() {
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
            if let Some((_, tx)) = terminal_subs.lock().await.get(&window_id).cloned() {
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
            if let Some((_, tx)) = terminal_subs.lock().await.get(&window_id).cloned() {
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
            if let Some((_, tx)) = terminal_subs.lock().await.remove(&window_id) {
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
            if let Some(tx) = downloads.lock().await.get(&transfer_id).cloned() {
                let _ = tx.send(Ok((data, eof))).await;
            }
        }
        AppMessage::FileAbort {
            transfer_id,
            reason,
        } => {
            if let Some(tx) = downloads.lock().await.remove(&transfer_id) {
                let _ = tx.send(Err(anyhow!("download aborted: {reason}"))).await;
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
        other => {
            debug!("ignoring unexpected app message on client: {:?}", other);
        }
    }
}

async fn fail_all_pending(
    pending_rpcs: &PendingRpcsMap,
    terminal_subs: &TerminalSubsMap,
    downloads: &DownloadsMap,
) {
    {
        let mut map = pending_rpcs.lock().await;
        for (_, tx) in map.drain() {
            let _ = tx.send(Err(anyhow!("peer disconnected")));
        }
    }
    {
        let mut map = downloads.lock().await;
        for (_, tx) in map.drain() {
            let _ = tx.send(Err(anyhow!("peer disconnected")));
        }
    }
    {
        // Drop terminal stream senders cleanly without synthesizing a fake PTY exit event;
        // pump_task sees channel EOF and cleans up, while NodeReconnected triggers reattach.
        terminal_subs.lock().await.clear();
    }
    warn!("peer client disconnected");
}

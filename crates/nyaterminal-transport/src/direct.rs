use crate::framing::{
    MAX_FRAME_LEN, MAX_HANDSHAKE_FRAME_LEN, PriorityQueue, read_length_prefixed_with_limit,
    write_lane_frame,
};
use nyaterminal_proto::{E2eePacket, LaneId, decode_wire, encode_wire};
use parking_lot::Mutex as SyncMutex;
use std::collections::HashMap;
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;
use thiserror::Error;
use tokio::io::AsyncWriteExt;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{Mutex, OwnedSemaphorePermit, Semaphore, mpsc};
use tokio::task::JoinHandle;
use tokio_util::sync::CancellationToken;
use tracing::warn;

const MAX_DIRECT_CONNS: usize = 256;
const MAX_DIRECT_CONNS_PER_IP: usize = 32;
const MAX_DIRECT_CANDIDATES: usize = 16;
const DIRECT_WRITE_TIMEOUT: Duration = Duration::from_secs(20);
const DIRECT_DRAIN_TIMEOUT: Duration = Duration::from_secs(5);
const DIRECT_HANDSHAKE_READ_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Debug, Error)]
pub enum TransportError {
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("tls config error: {0}")]
    Config(String),
    #[error("connection failed: {0}")]
    Connect(String),
    #[error("connection closed")]
    Closed,
    #[error("codec error: {0}")]
    Codec(String),
    #[error("auth rejected: {0}")]
    AuthRejected(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CarrierKind {
    DirectTcp,
    RelayWss,
    LocalUnix,
}

impl CarrierKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::DirectTcp => "direct-tcp",
            Self::RelayWss => "relay-wss",
            Self::LocalUnix => "local-unix",
        }
    }
}

struct IpConnGuard {
    ip: IpAddr,
    counts: Arc<SyncMutex<HashMap<IpAddr, usize>>>,
    _global_permit: OwnedSemaphorePermit,
}

impl Drop for IpConnGuard {
    fn drop(&mut self) {
        let mut map = self.counts.lock();
        if let Some(c) = map.get_mut(&self.ip) {
            if *c <= 1 {
                map.remove(&self.ip);
            } else {
                *c -= 1;
            }
        }
    }
}

struct DirectPeerLifecycle {
    queue: Arc<PriorityQueue<(LaneId, Vec<u8>)>>,
    reader_cancel: CancellationToken,
    writer_cancel: CancellationToken,
    reader_task: SyncMutex<Option<JoinHandle<()>>>,
    writer_task: SyncMutex<Option<JoinHandle<()>>>,
    _server_guard: Option<Arc<IpConnGuard>>,
}

impl DirectPeerLifecycle {
    fn close(&self) {
        self.queue.close();
        self.reader_cancel.cancel();
        self.writer_cancel.cancel();
    }
}

impl Drop for DirectPeerLifecycle {
    fn drop(&mut self) {
        // Close queue so writer drains any final already-enqueued frame (bounded by
        // DIRECT_WRITE_TIMEOUT), shuts down TCP, and exits cleanly, while immediately
        // stopping the reader task so no idle socket lingers.
        self.queue.close();
        self.reader_cancel.cancel();
        if let Some(h) = self.reader_task.lock().take() {
            h.abort();
        }
        // Only abort writer if `close()` was explicitly invoked; otherwise allow clean drain.
        if self.writer_cancel.is_cancelled()
            && let Some(h) = self.writer_task.lock().take()
        {
            h.abort();
        }
    }
}

/// Peer-to-peer direct TCP connection with bounded 4-level priority queuing (P0 > P1 > P2 > P3),
/// zero-copy vectored framing, write timeouts, and race-free level-triggered teardown.
#[derive(Clone)]
pub struct DirectPeerConn {
    remote_addr: SocketAddr,
    lifecycle: Arc<DirectPeerLifecycle>,
    inbound: Arc<Mutex<mpsc::Receiver<(LaneId, E2eePacket)>>>,
}

impl DirectPeerConn {
    pub fn kind(&self) -> CarrierKind {
        CarrierKind::DirectTcp
    }

    pub fn remote_addr(&self) -> SocketAddr {
        self.remote_addr
    }

    pub fn is_closed(&self) -> bool {
        self.lifecycle.queue.is_closed() || self.lifecycle.reader_cancel.is_cancelled()
    }

    pub async fn send(&self, lane: LaneId, packet: &E2eePacket) -> Result<(), TransportError> {
        let bytes = encode_wire(packet).map_err(|e| TransportError::Codec(e.to_string()))?;
        if self
            .lifecycle
            .queue
            .push_async(lane.priority(), (lane, bytes))
            .await
        {
            Ok(())
        } else {
            Err(TransportError::Closed)
        }
    }

    pub async fn recv(&self) -> Option<(LaneId, E2eePacket)> {
        let mut rx = self.inbound.lock().await;
        rx.recv().await
    }

    /// Immediately terminates both reader and writer halves and shuts down the underlying TCP socket.
    pub fn close(&self) {
        self.lifecycle.close();
    }

    fn from_tcp(
        stream: TcpStream,
        remote_addr: SocketAddr,
        enforce_preauth_cap: bool,
        server_guard: Option<IpConnGuard>,
    ) -> Self {
        let _ = stream.set_nodelay(true);
        let (mut reader, mut writer) = stream.into_split();
        let queue = Arc::new(PriorityQueue::<(LaneId, Vec<u8>)>::new());
        let reader_cancel = CancellationToken::new();
        let writer_cancel = CancellationToken::new();
        let server_guard = server_guard.map(Arc::new);

        let queue_writer = queue.clone();
        let wc = writer_cancel.clone();
        let rc_from_writer = reader_cancel.clone();
        let writer_guard = server_guard.clone();
        let writer_handle = tokio::spawn(async move {
            let _keep_guard = writer_guard;
            let mut drain_deadline: Option<tokio::time::Instant> = None;
            loop {
                let item = tokio::select! {
                    biased;
                    _ = wc.cancelled() => None,
                    res = queue_writer.pop() => res,
                };
                let Some((lane, bytes)) = item else {
                    break;
                };
                let write_limit = if queue_writer.is_closed() {
                    let dl = *drain_deadline
                        .get_or_insert_with(|| tokio::time::Instant::now() + DIRECT_DRAIN_TIMEOUT);
                    let rem = dl.saturating_duration_since(tokio::time::Instant::now());
                    if rem.is_zero() {
                        break;
                    }
                    rem.min(DIRECT_WRITE_TIMEOUT)
                } else {
                    DIRECT_WRITE_TIMEOUT
                };
                let write_res = tokio::select! {
                    biased;
                    _ = wc.cancelled() => break,
                    res = tokio::time::timeout(
                        write_limit,
                        write_lane_frame(&mut writer, lane, &bytes),
                    ) => res,
                };
                match write_res {
                    Ok(Ok(())) => {}
                    _ => break,
                }
            }
            let _ = tokio::time::timeout(Duration::from_secs(2), writer.shutdown()).await;
            queue_writer.close();
            rc_from_writer.cancel();
        });

        let (tx, rx) = mpsc::channel(512);
        let queue_reader = queue.clone();
        let cancel_reader = reader_cancel.clone();
        let reader_handle = tokio::spawn(async move {
            let mut is_first_frame = enforce_preauth_cap;
            loop {
                let limit = if is_first_frame {
                    MAX_HANDSHAKE_FRAME_LEN
                } else {
                    MAX_FRAME_LEN
                };
                let read_res = if is_first_frame {
                    tokio::select! {
                        biased;
                        _ = cancel_reader.cancelled() => break,
                        res = tokio::time::timeout(
                            DIRECT_HANDSHAKE_READ_TIMEOUT,
                            read_length_prefixed_with_limit(&mut reader, limit),
                        ) => match res {
                            Ok(r) => r,
                            Err(_) => break,
                        },
                    }
                } else {
                    tokio::select! {
                        biased;
                        _ = cancel_reader.cancelled() => break,
                        res = read_length_prefixed_with_limit(&mut reader, limit) => res,
                    }
                };
                let Ok(frame) = read_res else {
                    break;
                };
                if frame.len() < 2 {
                    break;
                }
                let lane = LaneId(u16::from_be_bytes([frame[0], frame[1]]));
                match decode_wire::<E2eePacket>(&frame[2..]) {
                    Ok(pkt) => {
                        is_first_frame = false;
                        let sent = tokio::select! {
                            biased;
                            _ = cancel_reader.cancelled() => false,
                            r = tx.send((lane, pkt)) => r.is_ok(),
                        };
                        if !sent {
                            break;
                        }
                    }
                    Err(e) => {
                        warn!("direct tcp decode error: {e}");
                        break;
                    }
                }
            }
            queue_reader.close();
            cancel_reader.cancel();
        });

        let lifecycle = Arc::new(DirectPeerLifecycle {
            queue,
            reader_cancel,
            writer_cancel,
            reader_task: SyncMutex::new(Some(reader_handle)),
            writer_task: SyncMutex::new(Some(writer_handle)),
            _server_guard: server_guard,
        });

        Self {
            remote_addr,
            lifecycle,
            inbound: Arc::new(Mutex::new(rx)),
        }
    }
}

/// Direct LAN / configured-endpoint TCP server for `nyaterminald` with global and per-IP
/// connection limits plus pre-auth handshake frame size & timeout caps.
pub struct DirectServer {
    local_addr: SocketAddr,
    incoming_rx: mpsc::Receiver<DirectPeerConn>,
    accept_task: JoinHandle<()>,
}

impl Drop for DirectServer {
    fn drop(&mut self) {
        self.accept_task.abort();
    }
}

impl DirectServer {
    pub async fn bind(bind_addr: SocketAddr) -> Result<Self, TransportError> {
        let tcp_listener = TcpListener::bind(bind_addr).await?;
        let actual_addr = tcp_listener.local_addr()?;
        let (tx, rx) = mpsc::channel(128);
        let global_sem = Arc::new(Semaphore::new(MAX_DIRECT_CONNS));
        let ip_counts: Arc<SyncMutex<HashMap<IpAddr, usize>>> =
            Arc::new(SyncMutex::new(HashMap::new()));

        let accept_task = tokio::spawn(async move {
            loop {
                let Ok(permit) = global_sem.clone().acquire_owned().await else {
                    break;
                };
                match tcp_listener.accept().await {
                    Ok((stream, peer)) => {
                        let ip = peer.ip();
                        let allowed = {
                            let mut map = ip_counts.lock();
                            let entry = map.entry(ip).or_insert(0);
                            if *entry >= MAX_DIRECT_CONNS_PER_IP {
                                false
                            } else {
                                *entry += 1;
                                true
                            }
                        };
                        if !allowed {
                            warn!(peer = %peer, "direct tcp per-IP connection limit reached; rejecting");
                            drop(stream);
                            drop(permit);
                            continue;
                        }
                        let guard = IpConnGuard {
                            ip,
                            counts: ip_counts.clone(),
                            _global_permit: permit,
                        };
                        if tx
                            .send(DirectPeerConn::from_tcp(stream, peer, true, Some(guard)))
                            .await
                            .is_err()
                        {
                            break;
                        }
                    }
                    Err(e) => {
                        drop(permit);
                        warn!("direct tcp accept error: {e}");
                        tokio::time::sleep(Duration::from_millis(50)).await;
                    }
                }
            }
        });

        Ok(Self {
            local_addr: actual_addr,
            incoming_rx: rx,
            accept_task,
        })
    }

    pub fn local_addr(&self) -> SocketAddr {
        self.local_addr
    }

    pub async fn accept(&mut self) -> Option<DirectPeerConn> {
        self.incoming_rx.recv().await
    }
}

/// Races raw TCP connections across up to 16 candidate addresses and wraps only the single
/// winning stream into [`DirectPeerConn`], preventing spurious task spawns for losing dials.
pub async fn dial_direct(
    addrs: &[SocketAddr],
    timeout: Duration,
) -> Result<DirectPeerConn, TransportError> {
    if addrs.is_empty() {
        return Err(TransportError::Connect("no direct endpoints".into()));
    }

    let capped = &addrs[..addrs.len().min(MAX_DIRECT_CANDIDATES)];
    let (tx, mut rx) = mpsc::channel::<(TcpStream, SocketAddr)>(capped.len().max(4));
    let mut handles = Vec::with_capacity(capped.len());

    for &addr in capped {
        let tx_t = tx.clone();
        handles.push(tokio::spawn(async move {
            if let Ok(Ok(stream)) = tokio::time::timeout(timeout, TcpStream::connect(addr)).await {
                let _ = tx_t.send((stream, addr)).await;
            }
        }));
    }
    drop(tx);

    let winner = tokio::time::timeout(timeout, rx.recv()).await;
    for h in handles {
        h.abort();
    }
    rx.close();
    while rx.try_recv().is_ok() {}

    match winner {
        Ok(Some((stream, addr))) => Ok(DirectPeerConn::from_tcp(stream, addr, false, None)),
        _ => Err(TransportError::Connect(format!(
            "direct dial timed out or failed for {capped:?}"
        ))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn direct_tcp_priority_roundtrip() {
        let mut server = DirectServer::bind("127.0.0.1:0".parse().unwrap())
            .await
            .unwrap();
        let addr = server.local_addr();

        let srv_task = tokio::spawn(async move {
            let conn = server.accept().await.unwrap();
            let (lane, pkt) = conn.recv().await.unwrap();
            conn.send(lane, &pkt).await.unwrap();
        });

        let ping = E2eePacket::SessionPing {
            session_id: 7,
            nonce: 99,
        };
        let conn = dial_direct(&[addr], Duration::from_secs(3)).await.unwrap();
        assert_eq!(conn.kind(), CarrierKind::DirectTcp);
        conn.send(LaneId::CONTROL, &ping).await.unwrap();
        let (lane, echoed) = conn.recv().await.unwrap();
        assert_eq!(lane, LaneId::CONTROL);
        assert!(matches!(echoed, E2eePacket::SessionPing { nonce: 99, .. }));
        srv_task.await.unwrap();
    }
}

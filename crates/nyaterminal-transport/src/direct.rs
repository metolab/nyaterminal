use crate::framing::{read_length_prefixed, write_length_prefixed, PriorityQueue};
use nyaterminal_proto::{decode_wire, encode_wire, E2eePacket, LaneId};
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;
use thiserror::Error;
use tokio::io::AsyncWriteExt;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, Mutex, Notify};
use tokio::task::JoinHandle;
use tracing::warn;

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

struct DirectPeerLifecycle {
    queue: Arc<PriorityQueue<(LaneId, Vec<u8>)>>,
    reader_shutdown: Arc<Notify>,
    writer_shutdown: Arc<Notify>,
    reader_task: std::sync::Mutex<Option<JoinHandle<()>>>,
}

impl DirectPeerLifecycle {
    fn close(&self) {
        self.queue.close();
        self.reader_shutdown.notify_waiters();
        self.writer_shutdown.notify_waiters();
    }
}

impl Drop for DirectPeerLifecycle {
    fn drop(&mut self) {
        // Close queue so writer drains any final already-enqueued frame, shuts down TCP, and exits cleanly,
        // while immediately stopping the reader task so no socket stays open when all handles drop.
        self.queue.close();
        self.reader_shutdown.notify_waiters();
        if let Some(h) = self
            .reader_task
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()
        {
            h.abort();
        }
    }
}

/// Peer-to-peer direct TCP connection with bounded 4-level priority queuing (P0 > P1 > P2 > P3)
/// and deterministic active-reader teardown on `close()` or `Drop`.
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
        self.lifecycle.queue.is_closed()
    }

    pub async fn send(&self, lane: LaneId, packet: &E2eePacket) -> Result<(), TransportError> {
        let bytes = encode_wire(packet).map_err(|e| TransportError::Codec(e.to_string()))?;
        if self.lifecycle.queue.push_async(lane.priority(), (lane, bytes)).await {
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

    fn from_tcp(stream: TcpStream, remote_addr: SocketAddr) -> Self {
        let _ = stream.set_nodelay(true);
        let (mut reader, mut writer) = stream.into_split();
        let queue = Arc::new(PriorityQueue::<(LaneId, Vec<u8>)>::new());
        let reader_shutdown = Arc::new(Notify::new());
        let writer_shutdown = Arc::new(Notify::new());

        let queue_writer = queue.clone();
        let ws = writer_shutdown.clone();
        let rs_from_writer = reader_shutdown.clone();
        tokio::spawn(async move {
            loop {
                let item = tokio::select! {
                    biased;
                    _ = ws.notified() => None,
                    res = queue_writer.pop() => res,
                };
                let Some((lane, bytes)) = item else {
                    break;
                };
                let mut frame = Vec::with_capacity(2 + bytes.len());
                frame.extend_from_slice(&lane.0.to_be_bytes());
                frame.extend_from_slice(&bytes);
                if write_length_prefixed(&mut writer, &frame).await.is_err() {
                    break;
                }
            }
            let _ = writer.shutdown().await;
            queue_writer.close();
            rs_from_writer.notify_waiters();
        });

        let (tx, rx) = mpsc::channel(512);
        let queue_close = queue.clone();
        let rs = reader_shutdown.clone();
        let reader_handle = tokio::spawn(async move {
            loop {
                let read_res = tokio::select! {
                    _ = rs.notified() => break,
                    res = read_length_prefixed(&mut reader) => res,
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
                        let sent = tokio::select! {
                            _ = rs.notified() => false,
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
            queue_close.close();
            rs.notify_waiters();
        });

        let lifecycle = Arc::new(DirectPeerLifecycle {
            queue,
            reader_shutdown,
            writer_shutdown,
            reader_task: std::sync::Mutex::new(Some(reader_handle)),
        });

        Self {
            remote_addr,
            lifecycle,
            inbound: Arc::new(Mutex::new(rx)),
        }
    }
}

/// Direct LAN / configured-endpoint TCP server for `nyaterminald`.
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

        let accept_task = tokio::spawn(async move {
            loop {
                match tcp_listener.accept().await {
                    Ok((stream, peer)) => {
                        if tx.send(DirectPeerConn::from_tcp(stream, peer)).await.is_err() {
                            break;
                        }
                    }
                    Err(e) => {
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

/// Races direct TCP connection attempts across candidate LAN / relay-configured addresses,
/// cleanly closing all losing connections so no sockets or tasks leak.
pub async fn dial_direct(
    addrs: &[SocketAddr],
    timeout: Duration,
) -> Result<DirectPeerConn, TransportError> {
    if addrs.is_empty() {
        return Err(TransportError::Connect("no direct endpoints".into()));
    }

    let (tx, mut rx) = mpsc::channel::<DirectPeerConn>(addrs.len().max(4));
    let mut handles = Vec::new();

    for &addr in addrs {
        let tx_t = tx.clone();
        handles.push(tokio::spawn(async move {
            if let Ok(Ok(stream)) = tokio::time::timeout(timeout, TcpStream::connect(addr)).await {
                let conn = DirectPeerConn::from_tcp(stream, addr);
                if tx_t.send(conn.clone()).await.is_err() {
                    conn.close();
                }
            }
        }));
    }
    drop(tx);

    let winner = tokio::time::timeout(timeout, rx.recv()).await;
    for h in handles {
        h.abort();
    }
    // Drain and close any other connections that raced into `rx`.
    rx.close();
    while let Ok(loser) = rx.try_recv() {
        loser.close();
    }

    match winner {
        Ok(Some(conn)) => Ok(conn),
        _ => Err(TransportError::Connect(format!(
            "direct dial timed out or failed for {addrs:?}"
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

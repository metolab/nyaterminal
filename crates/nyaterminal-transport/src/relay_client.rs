use crate::direct::{CarrierKind, TransportError};
use crate::framing::PriorityQueue;
use crate::tls::build_rustls_client_config;
use futures::{SinkExt, StreamExt};
use nyaterminal_crypto::{auth_hello_sign_payload, NodeIdentity};
use nyaterminal_proto::{
    decode_wire, encode_wire, Capabilities, NodeInfo, Platform, RelayWire, PROTOCOL_VERSION,
};
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::{mpsc, Mutex, Notify};
use tokio::task::JoinHandle;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::Connector;
use tracing::warn;

#[derive(Debug, Clone)]
pub struct RelayConnectConfig {
    /// Base URL of `nyaterminal-relay`, e.g. `https://relay.example.com` or `http://127.0.0.1:8443`.
    pub relay_url: String,
    /// Allow self-signed TLS certs for dev/LAN deployments.
    pub insecure_skip_tls_verify: bool,
    pub capabilities: Capabilities,
    pub lan_endpoints: Vec<String>,
    /// Component's own version string reported to the relay directory (e.g. `0.3.0`).
    pub node_version: String,
}

enum OutboundWs {
    Binary(Vec<u8>),
    Pong(Vec<u8>),
}

struct RelayLifecycle {
    queue: Arc<PriorityQueue<OutboundWs>>,
    shutdown: Arc<Notify>,
    tasks: std::sync::Mutex<Vec<JoinHandle<()>>>,
}

impl RelayLifecycle {
    fn close(&self) {
        self.queue.close();
        self.shutdown.notify_waiters();
    }
}

impl Drop for RelayLifecycle {
    fn drop(&mut self) {
        self.close();
        for h in self.tasks.lock().unwrap_or_else(|e| e.into_inner()).drain(..) {
            h.abort();
        }
    }
}

/// Active authenticated WSS connection from a Node to `nyaterminal-relay`.
#[derive(Clone)]
pub struct RelayConnection {
    lifecycle: Arc<RelayLifecycle>,
    inbound: Arc<Mutex<mpsc::Receiver<RelayWire>>>,
    initial_directory: Vec<NodeInfo>,
}

impl RelayConnection {
    pub fn kind(&self) -> CarrierKind {
        CarrierKind::RelayWss
    }

    pub fn initial_directory(&self) -> &[NodeInfo] {
        &self.initial_directory
    }

    pub fn is_closed(&self) -> bool {
        self.lifecycle.queue.is_closed()
    }

    pub async fn send(&self, msg: &RelayWire) -> Result<(), TransportError> {
        let bytes = encode_wire(msg).map_err(|e| TransportError::Codec(e.to_string()))?;
        let priority = match msg {
            RelayWire::RelayEnvelope { lane, .. } => lane.priority(),
            _ => 0,
        };
        if self
            .lifecycle
            .queue
            .push_async(priority, OutboundWs::Binary(bytes))
            .await
        {
            Ok(())
        } else {
            Err(TransportError::Closed)
        }
    }

    pub async fn recv(&self) -> Option<RelayWire> {
        let mut rx = self.inbound.lock().await;
        rx.recv().await
    }

    pub fn close(&self) {
        self.lifecycle.close();
    }
}

/// Connects to `nyaterminal-relay` over WSS (or WS when behind local HTTP).
pub async fn connect_relay(
    identity: &NodeIdentity,
    cfg: &RelayConnectConfig,
    timeout: Duration,
) -> Result<RelayConnection, TransportError> {
    let (_host, _port, is_tls) = parse_relay_url(&cfg.relay_url)?;
    let base = cfg.relay_url.trim_end_matches('/');
    let ws_url = if let Some(rest) = base.strip_prefix("https://") {
        format!("wss://{rest}/ws/relay")
    } else if let Some(rest) = base.strip_prefix("http://") {
        format!("ws://{rest}/ws/relay")
    } else if base.starts_with("wss://") || base.starts_with("ws://") {
        format!("{base}/ws/relay")
    } else {
        format!("wss://{base}/ws/relay")
    };

    let connector = if is_tls {
        let tls_cfg = build_rustls_client_config(cfg.insecure_skip_tls_verify)
            .map_err(TransportError::Config)?;
        Some(Connector::Rustls(Arc::new(tls_cfg)))
    } else {
        None
    };

    let (mut ws_stream, _) = tokio::time::timeout(
        timeout,
        tokio_tungstenite::connect_async_tls_with_config(&ws_url, None, true, connector),
    )
    .await
    .map_err(|_| TransportError::Connect("relay wss connect timeout".into()))?
    .map_err(|e| TransportError::Connect(e.to_string()))?;

    let hello = make_auth_hello(identity, cfg);
    let hello_bytes = encode_wire(&hello).map_err(|e| TransportError::Codec(e.to_string()))?;
    tokio::time::timeout(timeout, ws_stream.send(Message::Binary(hello_bytes.into())))
        .await
        .map_err(|_| TransportError::Connect("relay wss auth send timeout".into()))?
        .map_err(|e| TransportError::Connect(e.to_string()))?;

    // Loop past proxy control frames (Ping/Pong) while awaiting the binary AuthAck.
    let deadline = tokio::time::Instant::now() + timeout;
    let ack_bytes = loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return Err(TransportError::Connect("relay wss auth timeout".into()));
        }
        let next = tokio::time::timeout(remaining, ws_stream.next())
            .await
            .map_err(|_| TransportError::Connect("relay wss auth timeout".into()))?
            .ok_or(TransportError::Closed)?
            .map_err(|e| TransportError::Connect(e.to_string()))?;
        match next {
            Message::Binary(b) => break b.to_vec(),
            Message::Ping(p) => {
                let _ = tokio::time::timeout(remaining, ws_stream.send(Message::Pong(p))).await;
            }
            Message::Pong(_) => continue,
            Message::Close(_) => return Err(TransportError::Closed),
            _ => return Err(TransportError::Connect("expected binary auth ack".into())),
        }
    };

    let ack: RelayWire =
        decode_wire(&ack_bytes).map_err(|e| TransportError::Codec(e.to_string()))?;
    let directory = match ack {
        RelayWire::AuthAck {
            ok: true,
            directory,
            ..
        } => directory,
        RelayWire::AuthAck {
            ok: false, error, ..
        } => {
            return Err(TransportError::AuthRejected(
                error.unwrap_or_else(|| "not approved".into()),
            ));
        }
        _ => return Err(TransportError::Connect("unexpected auth reply".into())),
    };

    let (mut ws_sink, mut ws_read) = ws_stream.split();
    let queue = Arc::new(PriorityQueue::<OutboundWs>::new());
    let shutdown = Arc::new(Notify::new());

    let queue_writer = queue.clone();
    let shutdown_writer = shutdown.clone();
    let writer_handle = tokio::spawn(async move {
        loop {
            let item = tokio::select! {
                _ = shutdown_writer.notified() => None,
                res = queue_writer.pop() => res,
            };
            let Some(msg) = item else {
                break;
            };
            let ws_msg = match msg {
                OutboundWs::Binary(b) => Message::Binary(b.into()),
                OutboundWs::Pong(p) => Message::Pong(p.into()),
            };
            if ws_sink.send(ws_msg).await.is_err() {
                break;
            }
        }
        let _ = ws_sink.send(Message::Close(None)).await;
        let _ = ws_sink.close().await;
        queue_writer.close();
        shutdown_writer.notify_waiters();
    });

    let (tx, rx) = mpsc::channel(1024);
    let queue_reader = queue.clone();
    let shutdown_reader = shutdown.clone();
    let reader_handle = tokio::spawn(async move {
        loop {
            let next = tokio::select! {
                _ = shutdown_reader.notified() => break,
                item = ws_read.next() => item,
            };
            let Some(item) = next else {
                break;
            };
            match item {
                Ok(Message::Binary(b)) => match decode_wire::<RelayWire>(&b) {
                    Ok(msg) => {
                        let sent = tokio::select! {
                            _ = shutdown_reader.notified() => false,
                            r = tx.send(msg) => r.is_ok(),
                        };
                        if !sent {
                            break;
                        }
                    }
                    Err(e) => {
                        warn!("relay wss decode error: {e}");
                        break;
                    }
                },
                Ok(Message::Ping(payload)) => {
                    // Explicitly flush Pong through the writer so reverse proxies never drop idle WSS!
                    let _ = queue_reader.push(0, OutboundWs::Pong(payload.to_vec()));
                }
                Ok(Message::Close(_)) | Err(_) => break,
                _ => {}
            }
        }
        queue_reader.close();
        shutdown_reader.notify_waiters();
    });

    let lifecycle = Arc::new(RelayLifecycle {
        queue,
        shutdown,
        tasks: std::sync::Mutex::new(vec![writer_handle, reader_handle]),
    });

    Ok(RelayConnection {
        lifecycle,
        inbound: Arc::new(Mutex::new(rx)),
        initial_directory: directory,
    })
}

fn make_auth_hello(identity: &NodeIdentity, cfg: &RelayConnectConfig) -> RelayWire {
    let ts = chrono::Utc::now().timestamp();
    let payload = auth_hello_sign_payload(
        identity.node_id(),
        &identity.ed25519_pubkey(),
        &identity.x25519_pubkey(),
        ts,
    );
    let sig = identity.sign(&payload);
    RelayWire::AuthHello {
        protocol_version: PROTOCOL_VERSION,
        node_id: identity.node_id().clone(),
        ed25519_pubkey: identity.ed25519_pubkey(),
        x25519_pubkey: identity.x25519_pubkey(),
        timestamp: ts,
        signature: sig,
        lan_endpoints: cfg.lan_endpoints.clone(),
        capabilities: cfg.capabilities,
        platform: Platform::current(),
        carrier: "wss".into(),
        version: cfg.node_version.clone(),
    }
}

pub fn parse_relay_url(url: &str) -> Result<(String, u16, bool), TransportError> {
    let trimmed = url.trim().trim_end_matches('/');
    let (is_tls, rest) = if let Some(r) = trimmed.strip_prefix("https://") {
        (true, r)
    } else if let Some(r) = trimmed.strip_prefix("wss://") {
        (true, r)
    } else if let Some(r) = trimmed.strip_prefix("http://") {
        (false, r)
    } else if let Some(r) = trimmed.strip_prefix("ws://") {
        (false, r)
    } else {
        (true, trimmed)
    };
    let authority = rest.split('/').next().unwrap_or(rest);
    if authority.is_empty() || authority.contains('@') {
        return Err(TransportError::Config("invalid relay host".into()));
    }
    if authority.starts_with('[') {
        if let Some(bracket_end) = authority.rfind(']') {
            if bracket_end > 1 {
                let host = authority[..=bracket_end].to_string();
                let port = authority[bracket_end + 1..]
                    .strip_prefix(':')
                    .and_then(|p| p.parse::<u16>().ok())
                    .unwrap_or(if is_tls { 443 } else { 80 });
                return Ok((host, port, is_tls));
            }
        }
        return Err(TransportError::Config("invalid IPv6 relay host".into()));
    }
    if let Some((host, port_s)) = authority.rsplit_once(':') {
        if let Ok(port) = port_s.parse::<u16>() {
            return Ok((host.to_string(), port, is_tls));
        }
    }
    Ok((authority.to_string(), if is_tls { 443 } else { 80 }, is_tls))
}

pub fn parse_socket_addrs(endpoints: &[String]) -> Vec<SocketAddr> {
    endpoints
        .iter()
        .filter_map(|s| s.parse::<SocketAddr>().ok())
        .collect()
}

use crate::direct::{CarrierKind, TransportError};
use crate::framing::{ByteSized, MAX_FRAME_LEN, PriorityQueue};
use crate::proxy::{connect_via_http_proxy, resolve_http_proxy};
use crate::tls::{TlsTrustMode, build_rustls_client_config_with_trust};
use futures::{SinkExt, StreamExt};
use nyaterminal_crypto::{
    NodeIdentity, auth_hello_sign_payload, auth_hello_v4_sign_payload, decode_32,
};
use nyaterminal_proto::{
    Capabilities, MIN_SUPPORTED_PROTOCOL_VERSION, NodeInfo, NodeInfoV4, PROTOCOL_VERSION, Platform,
    RelayWire, decode_wire, encode_wire,
};
use parking_lot::Mutex as SyncMutex;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::{Mutex, mpsc};
use tokio::task::JoinHandle;
use tokio_tungstenite::Connector;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::protocol::WebSocketConfig;
use tokio_util::sync::CancellationToken;
use tracing::warn;
use url::Url;

/// HTTP 101 Switching Protocols response header delivering a one-time 32-byte server challenge
/// nonce (64 hex chars) for zero-extra-RTT Protocol v4 Challenge-Response authentication.
pub const AUTH_NONCE_HEADER: &str = "x-nyaterminal-auth-nonce";

const RELAY_WRITE_TIMEOUT: Duration = Duration::from_secs(20);
const RELAY_CLOSE_TIMEOUT: Duration = Duration::from_secs(2);
const RELAY_IDLE_READ_TIMEOUT: Duration = Duration::from_secs(90);

#[derive(Debug, Clone)]
pub struct RelayConnectConfig {
    /// Base URL of `nyaterminal-relay`, e.g. `https://relay.example.com` or `http://127.0.0.1:8443`.
    pub relay_url: String,
    /// Allow self-signed TLS certs for dev/LAN deployments (ignored when `tls_trust` is `Some`).
    pub insecure_skip_tls_verify: bool,
    pub capabilities: Capabilities,
    pub lan_endpoints: Vec<String>,
    /// Component's own version string reported to the relay directory (e.g. `0.4.0`).
    pub node_version: String,
}

impl RelayConnectConfig {
    pub fn effective_tls_trust(&self, override_trust: Option<&TlsTrustMode>) -> TlsTrustMode {
        if let Some(t) = override_trust {
            return t.clone();
        }
        if self.insecure_skip_tls_verify {
            TlsTrustMode::InsecureSkipCertOnly
        } else {
            TlsTrustMode::DefaultRoots
        }
    }
}

struct OutboundBinary(Vec<u8>);

impl ByteSized for OutboundBinary {
    fn byte_len(&self) -> usize {
        self.0.len().max(1)
    }
}

struct RelayLifecycle {
    queue: Arc<PriorityQueue<OutboundBinary>>,
    cancel: CancellationToken,
    tasks: SyncMutex<Vec<JoinHandle<()>>>,
}

impl RelayLifecycle {
    fn close(&self) {
        self.queue.close();
        self.cancel.cancel();
    }
}

impl Drop for RelayLifecycle {
    fn drop(&mut self) {
        self.close();
        for h in self.tasks.lock().drain(..) {
            h.abort();
        }
    }
}

/// Active authenticated WSS connection from a Node to `nyaterminal-relay`.
#[derive(Clone)]
pub struct RelayConnection {
    lifecycle: Arc<RelayLifecycle>,
    inbound: Arc<Mutex<mpsc::Receiver<RelayWire>>>,
    negotiated_proto: u16,
    initial_directory_v4: Vec<NodeInfoV4>,
    initial_directory: Vec<NodeInfo>,
    initial_directory_seq: u64,
}

impl RelayConnection {
    pub fn kind(&self) -> CarrierKind {
        CarrierKind::RelayWss
    }

    pub fn negotiated_protocol_version(&self) -> u16 {
        self.negotiated_proto
    }

    pub fn initial_directory(&self) -> &[NodeInfo] {
        &self.initial_directory
    }

    pub fn initial_directory_v4(&self) -> &[NodeInfoV4] {
        &self.initial_directory_v4
    }

    pub fn initial_directory_seq(&self) -> u64 {
        self.initial_directory_seq
    }

    pub fn is_closed(&self) -> bool {
        self.lifecycle.queue.is_closed() || self.lifecycle.cancel.is_cancelled()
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
            .push_async(priority, OutboundBinary(bytes))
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

/// Normalizes a relay host/port pair into the canonical authority string used for v4 signature binding
/// (lowercase host, default 80/443 port stripped, bare IPv6 bracketed).
pub fn normalize_relay_host(host: &str, port: u16, is_tls: bool) -> String {
    let trimmed = host.trim().to_ascii_lowercase();
    let lower = if trimmed.contains(':') && !trimmed.starts_with('[') {
        format!("[{trimmed}]")
    } else {
        trimmed
    };
    let is_default = (is_tls && port == 443) || (!is_tls && port == 80);
    if is_default {
        lower
    } else {
        format!("{lower}:{port}")
    }
}

/// Connects to `nyaterminal-relay` over WSS (or WS when behind local HTTP).
pub async fn connect_relay(
    identity: &NodeIdentity,
    cfg: &RelayConnectConfig,
    timeout: Duration,
) -> Result<RelayConnection, TransportError> {
    connect_relay_with_trust(identity, cfg, None, timeout).await
}

/// Connects to `nyaterminal-relay` with an optional explicit [`TlsTrustMode`] override.
pub async fn connect_relay_with_trust(
    identity: &NodeIdentity,
    cfg: &RelayConnectConfig,
    tls_trust_override: Option<&TlsTrustMode>,
    timeout: Duration,
) -> Result<RelayConnection, TransportError> {
    let deadline = tokio::time::Instant::now() + timeout;
    let remaining = || -> Result<Duration, TransportError> {
        let r = deadline.saturating_duration_since(tokio::time::Instant::now());
        if r.is_zero() {
            Err(TransportError::Connect("relay wss connect timeout".into()))
        } else {
            Ok(r)
        }
    };

    let (host, port, is_tls, ws_url) = build_ws_relay_url(&cfg.relay_url)?;
    let normalized_host = normalize_relay_host(&host, port, is_tls);
    let trust = cfg.effective_tls_trust(tls_trust_override);

    let connector = if is_tls {
        let tls_cfg =
            build_rustls_client_config_with_trust(&trust).map_err(TransportError::Config)?;
        Some(Connector::Rustls(Arc::new(tls_cfg)))
    } else {
        None
    };

    let ws_cfg = WebSocketConfig::default()
        .max_message_size(Some(MAX_FRAME_LEN + 1024))
        .max_frame_size(Some(MAX_FRAME_LEN + 1024));

    let (mut ws_stream, http_resp) = if let Some((proxy_host, proxy_port, auth)) =
        resolve_http_proxy(&host, is_tls)
    {
        let tcp = tokio::time::timeout(
            remaining()?,
            connect_via_http_proxy(&proxy_host, proxy_port, auth.as_deref(), &host, port),
        )
        .await
        .map_err(|_| TransportError::Connect("relay proxy connect timeout".into()))??;
        tokio::time::timeout(
            remaining()?,
            tokio_tungstenite::client_async_tls_with_config(&ws_url, tcp, Some(ws_cfg), connector),
        )
        .await
        .map_err(|_| TransportError::Connect("relay wss handshake timeout".into()))?
        .map_err(|e| TransportError::Connect(e.to_string()))?
    } else {
        tokio::time::timeout(
            remaining()?,
            tokio_tungstenite::connect_async_tls_with_config(
                &ws_url,
                Some(ws_cfg),
                true,
                connector,
            ),
        )
        .await
        .map_err(|_| TransportError::Connect("relay wss connect timeout".into()))?
        .map_err(|e| TransportError::Connect(e.to_string()))?
    };

    // Inspect HTTP 101 response for Protocol v4 server challenge nonce.
    // If the header is present but malformed, reject strictly (never silently downgrade).
    let server_nonce = match http_resp.headers().get(AUTH_NONCE_HEADER) {
        Some(val) => {
            let s = val.to_str().map_err(|_| {
                TransportError::Connect(format!("malformed {AUTH_NONCE_HEADER} header"))
            })?;
            let nonce = decode_32(s.trim()).map_err(|_| {
                TransportError::Connect(format!("invalid {AUTH_NONCE_HEADER} hex nonce"))
            })?;
            Some(nonce)
        }
        None => None,
    };

    let (hello, expecting_v4) = if let Some(nonce) = server_nonce {
        (
            make_auth_hello_v4(identity, cfg, nonce, &normalized_host),
            true,
        )
    } else {
        warn!(
            relay_url = %cfg.relay_url,
            "relay 101 response missing {AUTH_NONCE_HEADER}; falling back to legacy Protocol v3 AuthHello"
        );
        (make_auth_hello_v3(identity, cfg), false)
    };

    let hello_bytes = encode_wire(&hello).map_err(|e| TransportError::Codec(e.to_string()))?;
    tokio::time::timeout(
        remaining()?,
        ws_stream.send(Message::Binary(hello_bytes.into())),
    )
    .await
    .map_err(|_| TransportError::Connect("relay wss auth send timeout".into()))?
    .map_err(|e| TransportError::Connect(e.to_string()))?;

    // Loop past proxy control frames (Ping/Pong) while awaiting the binary AuthAck(V4).
    let ack_bytes = loop {
        let rem = remaining()?;
        let next = tokio::time::timeout(rem, ws_stream.next())
            .await
            .map_err(|_| TransportError::Connect("relay wss auth timeout".into()))?
            .ok_or(TransportError::Closed)?
            .map_err(|e| TransportError::Connect(e.to_string()))?;
        match next {
            Message::Binary(b) => {
                if b.len() > MAX_FRAME_LEN {
                    return Err(TransportError::Codec(
                        "auth ack exceeds MAX_FRAME_LEN".into(),
                    ));
                }
                break b.to_vec();
            }
            Message::Ping(p) => {
                let _ = tokio::time::timeout(rem, ws_stream.send(Message::Pong(p))).await;
            }
            Message::Pong(_) => continue,
            Message::Close(_) => return Err(TransportError::Closed),
            _ => return Err(TransportError::Connect("expected binary auth ack".into())),
        }
    };

    let ack: RelayWire =
        decode_wire(&ack_bytes).map_err(|e| TransportError::Codec(e.to_string()))?;
    let (negotiated_proto, initial_directory_seq, initial_directory_v4) = match (expecting_v4, ack)
    {
        (
            true,
            RelayWire::AuthAckV4 {
                ok: true,
                negotiated_protocol_version,
                directory_seq,
                directory,
                ..
            },
        ) => {
            if !(4..=PROTOCOL_VERSION).contains(&negotiated_protocol_version) {
                return Err(TransportError::Connect(format!(
                    "invalid v4 negotiated protocol version {negotiated_protocol_version}"
                )));
            }
            (negotiated_protocol_version, directory_seq, directory)
        }
        (
            _,
            RelayWire::AuthAckV4 {
                ok: false, error, ..
            },
        ) => {
            return Err(TransportError::AuthRejected(
                error.unwrap_or_else(|| "not approved".into()),
            ));
        }
        (
            false,
            RelayWire::AuthAck {
                ok: true,
                directory,
                ..
            },
        ) => (
            3,
            0,
            directory.into_iter().map(NodeInfoV4::from_legacy).collect(),
        ),
        (
            _,
            RelayWire::AuthAck {
                ok: false, error, ..
            },
        ) => {
            return Err(TransportError::AuthRejected(
                error.unwrap_or_else(|| "not approved".into()),
            ));
        }
        _ => return Err(TransportError::Connect("unexpected auth reply".into())),
    };
    let initial_directory: Vec<NodeInfo> = initial_directory_v4
        .iter()
        .map(|n| n.info.clone())
        .collect();

    let (mut ws_sink, mut ws_read) = ws_stream.split();
    let queue = Arc::new(PriorityQueue::<OutboundBinary>::new());
    let cancel = CancellationToken::new();
    // Dedicated highest-priority Pong channel so reverse-proxy keepalives never stall behind P0 bursts.
    let (pong_tx, mut pong_rx) = mpsc::channel::<Vec<u8>>(16);

    let queue_writer = queue.clone();
    let cancel_writer = cancel.clone();
    let writer_handle = tokio::spawn(async move {
        loop {
            enum OutItem {
                Pong(Vec<u8>),
                Bin(Vec<u8>),
            }
            let item = tokio::select! {
                biased;
                _ = cancel_writer.cancelled() => None,
                Some(p) = pong_rx.recv() => Some(OutItem::Pong(p)),
                res = queue_writer.pop() => res.map(|b| OutItem::Bin(b.0)),
            };
            let Some(msg) = item else {
                break;
            };
            let ws_msg = match msg {
                OutItem::Pong(p) => Message::Pong(p.into()),
                OutItem::Bin(b) => Message::Binary(b.into()),
            };
            let send_res = tokio::select! {
                biased;
                _ = cancel_writer.cancelled() => break,
                res = tokio::time::timeout(RELAY_WRITE_TIMEOUT, ws_sink.send(ws_msg)) => res,
            };
            match send_res {
                Ok(Ok(())) => {}
                _ => break,
            }
        }
        let _ = tokio::time::timeout(RELAY_CLOSE_TIMEOUT, ws_sink.send(Message::Close(None))).await;
        let _ = tokio::time::timeout(RELAY_CLOSE_TIMEOUT, ws_sink.close()).await;
        queue_writer.close();
        cancel_writer.cancel();
    });

    let (tx, rx) = mpsc::channel(1024);
    let queue_reader = queue.clone();
    let cancel_reader = cancel.clone();
    let reader_handle = tokio::spawn(async move {
        loop {
            let next = tokio::select! {
                biased;
                _ = cancel_reader.cancelled() => break,
                item = tokio::time::timeout(RELAY_IDLE_READ_TIMEOUT, ws_read.next()) => match item {
                    Ok(v) => v,
                    Err(_) => {
                        warn!("relay wss idle read timeout; closing connection");
                        break;
                    }
                },
            };
            let Some(item) = next else {
                break;
            };
            match item {
                Ok(Message::Binary(b)) => {
                    if b.len() > MAX_FRAME_LEN {
                        warn!(
                            len = b.len(),
                            "relay wss binary frame exceeds MAX_FRAME_LEN"
                        );
                        break;
                    }
                    match decode_wire::<RelayWire>(&b) {
                        Ok(msg) => {
                            let sent = tokio::select! {
                                biased;
                                _ = cancel_reader.cancelled() => false,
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
                    }
                }
                Ok(Message::Ping(payload)) => {
                    let _ = pong_tx.try_send(payload.to_vec());
                }
                Ok(Message::Pong(_)) => {}
                Ok(Message::Close(_)) | Err(_) => break,
                _ => {}
            }
        }
        queue_reader.close();
        cancel_reader.cancel();
    });

    let lifecycle = Arc::new(RelayLifecycle {
        queue,
        cancel,
        tasks: SyncMutex::new(vec![writer_handle, reader_handle]),
    });

    Ok(RelayConnection {
        lifecycle,
        inbound: Arc::new(Mutex::new(rx)),
        negotiated_proto,
        initial_directory_v4,
        initial_directory,
        initial_directory_seq,
    })
}

/// Legacy Protocol v3 AuthHello (MUST advertise `protocol_version: 3` for v0.3.1 relay compat).
fn make_auth_hello_v3(identity: &NodeIdentity, cfg: &RelayConnectConfig) -> RelayWire {
    let ts = chrono::Utc::now().timestamp();
    let payload = auth_hello_sign_payload(
        identity.node_id(),
        &identity.ed25519_pubkey(),
        &identity.x25519_pubkey(),
        ts,
    );
    let sig = identity.sign(&payload);
    RelayWire::AuthHello {
        protocol_version: 3,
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

/// Protocol v4 Challenge-Response AuthHello signing all metadata, endpoints, capabilities,
/// relay host, and one-time server nonce.
fn make_auth_hello_v4(
    identity: &NodeIdentity,
    cfg: &RelayConnectConfig,
    server_nonce: [u8; 32],
    normalized_relay_host: &str,
) -> RelayWire {
    let ts = chrono::Utc::now().timestamp();
    let platform = Platform::current();
    let carrier = "wss".to_string();
    let payload = auth_hello_v4_sign_payload(
        &server_nonce,
        normalized_relay_host,
        PROTOCOL_VERSION,
        MIN_SUPPORTED_PROTOCOL_VERSION,
        identity.node_id(),
        &identity.ed25519_pubkey(),
        &identity.x25519_pubkey(),
        cfg.capabilities,
        platform,
        &carrier,
        &cfg.node_version,
        &cfg.lan_endpoints,
        ts,
    );
    let sig = identity.sign(&payload);
    RelayWire::AuthHelloV4 {
        protocol_version: PROTOCOL_VERSION,
        min_protocol_version: MIN_SUPPORTED_PROTOCOL_VERSION,
        node_id: identity.node_id().clone(),
        ed25519_pubkey: identity.ed25519_pubkey(),
        x25519_pubkey: identity.x25519_pubkey(),
        identity_binding_sig: identity.identity_binding_sig(),
        capabilities: cfg.capabilities,
        platform,
        carrier,
        version: cfg.node_version.clone(),
        lan_endpoints: cfg.lan_endpoints.clone(),
        timestamp: ts,
        server_nonce,
        relay_host: normalized_relay_host.to_string(),
        signature: sig,
    }
}

fn build_ws_relay_url(raw: &str) -> Result<(String, u16, bool, String), TransportError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(TransportError::Config("relay URL is empty".into()));
    }
    let with_scheme = if trimmed.contains("://") {
        trimmed.to_string()
    } else {
        format!("https://{trimmed}")
    };
    let mut parsed = Url::parse(&with_scheme)
        .map_err(|e| TransportError::Config(format!("invalid relay URL: {e}")))?;
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err(TransportError::Config(
            "relay URL must not contain embedded credentials".into(),
        ));
    }
    let is_tls = match parsed.scheme() {
        "https" | "wss" => true,
        "http" | "ws" => false,
        other => {
            return Err(TransportError::Config(format!(
                "unsupported relay scheme '{other}'"
            )));
        }
    };
    let host = parsed
        .host_str()
        .ok_or_else(|| TransportError::Config("relay URL missing host".into()))?
        .to_string();
    let port = parsed.port().unwrap_or(if is_tls { 443 } else { 80 });
    if port == 0 {
        return Err(TransportError::Config("relay port must be > 0".into()));
    }
    parsed
        .set_scheme(if is_tls { "wss" } else { "ws" })
        .map_err(|_| TransportError::Config("failed to set ws scheme".into()))?;
    parsed.set_query(None);
    parsed.set_fragment(None);
    let clean_path = parsed.path().trim_end_matches('/');
    let ws_path = if clean_path.ends_with("/ws/relay") {
        clean_path.to_string()
    } else {
        format!("{clean_path}/ws/relay")
    };
    parsed.set_path(&ws_path);
    Ok((host, port, is_tls, parsed.to_string()))
}

pub fn parse_relay_url(url: &str) -> Result<(String, u16, bool), TransportError> {
    let (host, port, is_tls, _) = build_ws_relay_url(url)?;
    Ok((host, port, is_tls))
}

pub fn parse_socket_addrs(endpoints: &[String]) -> Vec<SocketAddr> {
    endpoints
        .iter()
        .filter_map(|s| s.parse::<SocketAddr>().ok())
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_relay_url_handles_whitespace_ipv6_existing_path_and_rejects_bad_ports() {
        let (h, p, tls, ws) = build_ws_relay_url("  https://relay.example.com:8443/  ").unwrap();
        assert_eq!(h, "relay.example.com");
        assert_eq!(p, 8443);
        assert!(tls);
        assert_eq!(ws, "wss://relay.example.com:8443/ws/relay");

        let (_, _, _, ws2) = build_ws_relay_url("wss://relay.example.com/ws/relay?x=1").unwrap();
        assert_eq!(ws2, "wss://relay.example.com/ws/relay");

        let (h6, p6, tls6, _) = build_ws_relay_url("http://[::1]:8443").unwrap();
        assert_eq!(h6, "[::1]");
        assert_eq!(p6, 8443);
        assert!(!tls6);

        assert!(parse_relay_url("https://[::1]:bad").is_err());
        assert!(parse_relay_url("https://relay.example.com:99999").is_err());
        assert!(parse_relay_url("https://relay.example.com:0").is_err());
        assert!(parse_relay_url("https://user:pass@relay.example.com").is_err());
    }
}

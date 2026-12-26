use super::AppState;
use super::security::normalize_host_header;
use crate::hub::{NodeCarrierSink, RELAY_NODE_QUEUE_BUDGETS, RelayHub};
use axum::extract::ws::{Message as WsMessage, WebSocket};
use axum::extract::{State, WebSocketUpgrade};
use axum::http::header::HOST;
use axum::http::{HeaderMap, HeaderName, HeaderValue};
use axum::response::Response;
use futures::{SinkExt, StreamExt};
use nyaterminal_proto::{RelayWire, decode_wire, encode_wire};
use nyaterminal_transport::{AUTH_NONCE_HEADER, MAX_FRAME_LEN, PriorityQueue};
use rand::RngCore;
use std::sync::Arc;
use std::time::Duration;
use tokio_util::sync::CancellationToken;

const MAX_AUTH_FRAME_BYTES: usize = 64 * 1024;
const WS_AUTH_TIMEOUT: Duration = Duration::from_secs(10);
const WS_WRITE_TIMEOUT: Duration = Duration::from_secs(15);
const WS_PING_INTERVAL: Duration = Duration::from_secs(25);
const WS_READ_IDLE_TIMEOUT: Duration = Duration::from_secs(60);

pub async fn ws_relay_handler(
    ws: WebSocketUpgrade,
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Response {
    let mut server_nonce = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut server_nonce);
    let nonce_hex = hex::encode(server_nonce);

    let mut accepted_hosts = state.accepted_hosts.clone();
    // Only trust the incoming Host header when `--public-url` was not explicitly pinned.
    // When `--public-url` IS configured, `accepted_hosts` strictly locks to the configured host
    // (and local bind address), preventing cross-relay Host spoofing.
    if !state.has_explicit_public_url
        && let Some(host_hdr) = headers.get(HOST).and_then(|v| v.to_str().ok())
        && let Some(norm) = normalize_host_header(host_hdr, state.secure_cookie)
        && !accepted_hosts.iter().any(|h| h == &norm)
    {
        accepted_hosts.push(norm);
    }

    let hub = state.hub.clone();
    let shutdown = state.shutdown.clone();
    let mut resp = ws
        .max_message_size(MAX_FRAME_LEN + 1024)
        .max_frame_size(MAX_FRAME_LEN + 1024)
        .on_upgrade(move |socket| {
            handle_ws_node(hub, socket, server_nonce, accepted_hosts, shutdown)
        });

    if let (Ok(name), Ok(val)) = (
        HeaderName::from_bytes(AUTH_NONCE_HEADER.as_bytes()),
        HeaderValue::from_str(&nonce_hex),
    ) {
        resp.headers_mut().insert(name, val);
    }
    resp
}

async fn handle_ws_node(
    hub: RelayHub,
    socket: WebSocket,
    server_nonce: [u8; 32],
    accepted_hosts: Vec<String>,
    server_shutdown: CancellationToken,
) {
    let (mut ws_sink, mut ws_read) = socket.split();

    // Read first binary auth frame within deadline (ignoring control frames, capping at 64 KiB).
    let auth_deadline = tokio::time::Instant::now() + WS_AUTH_TIMEOUT;
    let first_bytes = loop {
        let rem = auth_deadline.saturating_duration_since(tokio::time::Instant::now());
        if rem.is_zero() {
            return;
        }
        let next = tokio::select! {
            _ = server_shutdown.cancelled() => return,
            res = tokio::time::timeout(rem, ws_read.next()) => res,
        };
        match next {
            Ok(Some(Ok(WsMessage::Binary(b)))) => {
                if b.len() > MAX_AUTH_FRAME_BYTES {
                    let _ = tokio::time::timeout(
                        Duration::from_secs(2),
                        ws_sink.send(WsMessage::Close(None)),
                    )
                    .await;
                    return;
                }
                break b;
            }
            Ok(Some(Ok(WsMessage::Ping(p)))) => {
                let _ = tokio::time::timeout(
                    rem.min(WS_WRITE_TIMEOUT),
                    ws_sink.send(WsMessage::Pong(p)),
                )
                .await;
            }
            Ok(Some(Ok(WsMessage::Pong(_)))) => continue,
            _ => return,
        }
    };

    let Ok(hello) = decode_wire::<RelayWire>(&first_bytes) else {
        return;
    };
    let is_v4_hello = matches!(hello, RelayWire::AuthHelloV4 { .. });

    let queue = Arc::new(PriorityQueue::<Arc<Vec<u8>>>::with_byte_budgets(
        RELAY_NODE_QUEUE_BUDGETS,
    ));
    let conn_cancel = server_shutdown.child_token();
    let sink = Arc::new(NodeCarrierSink::new(queue.clone(), conn_cancel.clone()));

    let auth = match hub
        .authenticate_and_register(hello, Some(server_nonce), &accepted_hosts, sink)
        .await
    {
        Ok(res) => res,
        Err(reason) => {
            let ack = if is_v4_hello {
                RelayWire::AuthAckV4 {
                    ok: false,
                    error: Some(reason),
                    negotiated_protocol_version: 0,
                    directory_seq: 0,
                    directory: Vec::new(),
                }
            } else {
                RelayWire::AuthAck {
                    ok: false,
                    error: Some(reason),
                    directory: Vec::new(),
                }
            };
            if let Ok(b) = encode_wire(&ack) {
                let _ = tokio::time::timeout(
                    WS_WRITE_TIMEOUT,
                    ws_sink.send(WsMessage::Binary(b.into())),
                )
                .await;
            }
            let _ =
                tokio::time::timeout(Duration::from_secs(2), ws_sink.send(WsMessage::Close(None)))
                    .await;
            return;
        }
    };

    let ack = if auth.negotiated_proto >= 4 {
        RelayWire::AuthAckV4 {
            ok: true,
            error: None,
            negotiated_protocol_version: auth.negotiated_proto,
            directory_seq: auth.directory_seq,
            directory: auth.directory_v4,
        }
    } else {
        RelayWire::AuthAck {
            ok: true,
            error: None,
            directory: auth.directory_v3,
        }
    };
    let Ok(ack_bytes) = encode_wire(&ack) else {
        hub.unregister(&auth.node_id, auth.conn_seq).await;
        return;
    };
    if tokio::time::timeout(
        WS_WRITE_TIMEOUT,
        ws_sink.send(WsMessage::Binary(ack_bytes.into())),
    )
    .await
    .map(|r| r.is_err())
    .unwrap_or(true)
    {
        hub.unregister(&auth.node_id, auth.conn_seq).await;
        return;
    }

    let node_id = auth.node_id;
    let conn_seq = auth.conn_seq;
    let queue_writer = queue.clone();
    let cancel_writer = conn_cancel.clone();
    let mut writer_task = tokio::spawn(async move {
        let mut ping_ticker = tokio::time::interval(WS_PING_INTERVAL);
        ping_ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        ping_ticker.tick().await; // skip immediate tick

        loop {
            tokio::select! {
                biased;
                _ = cancel_writer.cancelled() => break,
                _ = ping_ticker.tick() => {
                    let send_ok = matches!(
                        tokio::time::timeout(WS_WRITE_TIMEOUT, ws_sink.send(WsMessage::Ping(Vec::new().into()))).await,
                        Ok(Ok(()))
                    );
                    if !send_ok {
                        break;
                    }
                }
                item = queue_writer.pop() => {
                    let Some(bytes) = item else {
                        break;
                    };
                    let payload = match Arc::try_unwrap(bytes) {
                        Ok(owned) => owned,
                        Err(shared) => (*shared).clone(),
                    };
                    let send_ok = matches!(
                        tokio::time::timeout(WS_WRITE_TIMEOUT, ws_sink.send(WsMessage::Binary(payload.into()))).await,
                        Ok(Ok(()))
                    );
                    if !send_ok {
                        break;
                    }
                }
            }
        }
        let _ = tokio::time::timeout(Duration::from_secs(2), ws_sink.send(WsMessage::Close(None)))
            .await;
        let _ = tokio::time::timeout(Duration::from_secs(2), ws_sink.close()).await;
        queue_writer.close();
        cancel_writer.cancel();
    });

    loop {
        let next = tokio::select! {
            _ = conn_cancel.cancelled() => break,
            res = tokio::time::timeout(WS_READ_IDLE_TIMEOUT, ws_read.next()) => res,
        };
        let Ok(Some(item)) = next else {
            break;
        };
        match item {
            Ok(WsMessage::Binary(b)) => {
                if b.len() > MAX_FRAME_LEN {
                    break;
                }
                if let Ok(msg) = decode_wire::<RelayWire>(&b) {
                    if !hub.handle_wire(&node_id, conn_seq, msg).await {
                        break;
                    }
                } else {
                    break;
                }
            }
            Ok(WsMessage::Ping(_)) | Ok(WsMessage::Pong(_)) => {
                // Axum/tungstenite replies to Ping automatically; idle timer resets on any frame.
            }
            Ok(WsMessage::Close(_)) | Err(_) => break,
            _ => {}
        }
    }

    queue.close();
    conn_cancel.cancel();
    if tokio::time::timeout(Duration::from_secs(1), &mut writer_task)
        .await
        .is_err()
    {
        writer_task.abort();
    }
    hub.unregister(&node_id, conn_seq).await;
}

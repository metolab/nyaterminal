mod common;

use common::{TempDirGuard, approve, default_daemon_options, default_relay_config, wait_until};
use futures::{SinkExt, StreamExt};
use nyaterminal_core::PeerClient;
use nyaterminal_crypto::{NodeIdentity, auth_hello_sign_payload};
use nyaterminal_proto::{
    AppMessage, Capabilities, ChannelAsset, ChannelManifest, E2eePacket, LaneId,
    MANIFEST_SCHEMA_VERSION, MIN_SUPPORTED_PROTOCOL_VERSION, NodeId, PROTOCOL_VERSION, Platform,
    RelayWire, RpcOp, RpcValue, decode_wire, encode_wire,
};
use nyaterminal_relay::{RelayDb, start_relay_server};
use nyaterminal_transport::{
    AUTH_NONCE_HEADER, E2eeSession, RelayConnectConfig, TransportError, connect_relay, dial_direct,
};
use nyaterminald::start_daemon;
use std::collections::BTreeMap;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::Message;
use tokio_tungstenite::tungstenite::handshake::server::{Request, Response};
use tokio_tungstenite::tungstenite::http::HeaderValue;

/// Verifies Protocol v3/v4 dual-stack E2EE handshake interop, partitioned v4 priority framing,
/// encrypted `LaneAckBatch` pruning (zero unacked leftovers, zero ACK ping-pong), and lossless
/// WireGuard-style in-place v4 Rekey.
#[tokio::test]
async fn test_protocol_v3_and_v4_e2ee_dual_stack_and_rekey() {
    let alice = NodeIdentity::generate();
    let bob = NodeIdentity::generate();

    // 1. Legacy v3 initiator <-> v4 responder negotiates proto=3 and exchanges messages cleanly
    let (init_v3, init_pkt_v3) =
        E2eeSession::start_initiator(&alice, bob.node_id().clone(), bob.x25519_pubkey()).unwrap();
    let (bob_v3, resp_pkt_v3) =
        E2eeSession::accept_responder(&bob, init_pkt_v3, Some(alice.x25519_pubkey())).unwrap();
    let alice_v3 = init_v3.finish(resp_pkt_v3).unwrap();
    assert_eq!(alice_v3.negotiated_protocol_version(), 3);
    assert_eq!(bob_v3.negotiated_protocol_version(), 3);

    let sealed_v3 = alice_v3
        .seal(
            LaneId::CONTROL,
            AppMessage::RpcRequest {
                req_id: 1,
                op: RpcOp::Ping,
            },
        )
        .unwrap();
    let opened_v3 = bob_v3.open_on_lane(LaneId::CONTROL, sealed_v3).unwrap();
    assert_eq!(opened_v3.len(), 1);
    assert!(matches!(
        opened_v3[0],
        (
            LaneId::CONTROL,
            AppMessage::RpcRequest {
                req_id: 1,
                op: RpcOp::Ping
            }
        )
    ));

    // 2. Hardened v4 initiator <-> v4 responder negotiates proto=4, handles all 4 priorities,
    //    prunes unacked buffers via encrypted LaneAckBatch, and completes live in-place Rekey.
    let (init_v4, init_pkt_v4) =
        E2eeSession::start_initiator_v4(&alice, bob.node_id().clone(), bob.x25519_pubkey())
            .unwrap();
    let (bob_v4, resp_pkt_v4) =
        E2eeSession::accept_responder(&bob, init_pkt_v4, Some(alice.x25519_pubkey())).unwrap();
    let alice_v4 = init_v4.finish(resp_pkt_v4).unwrap();
    assert_eq!(alice_v4.negotiated_protocol_version(), 4);
    assert_eq!(bob_v4.negotiated_protocol_version(), 4);

    let old_sid = alice_v4.session_id();

    // Send frames across P0 (CONTROL), P2 (BULK_RPC), P3 (transfer_v4)
    let transfer_lane = LaneId::for_transfer_v4(42);
    assert_eq!(transfer_lane.priority(), 3);
    for (lane, req_id) in [
        (LaneId::CONTROL, 10u64),
        (LaneId::BULK_RPC, 11u64),
        (transfer_lane, 12u64),
    ] {
        let pkt = alice_v4
            .seal(
                lane,
                AppMessage::RpcRequest {
                    req_id,
                    op: RpcOp::Ping,
                },
            )
            .unwrap();
        let out = bob_v4.open_on_lane(lane, pkt).unwrap();
        assert_eq!(out.len(), 1);
    }

    // Drain & deliver encrypted LaneAckBatch -> unacked buffers must empty with zero ACK ping-pong!
    let acks = bob_v4.take_pending_acks();
    assert!(!acks.is_empty());
    let ack_pkt = bob_v4
        .seal(LaneId::CONTROL, AppMessage::LaneAckBatch { acks })
        .unwrap();
    let ack_msgs = alice_v4.open_on_lane(LaneId::CONTROL, ack_pkt).unwrap();
    assert!(
        ack_msgs.is_empty(),
        "LaneAckBatch must be consumed internally by E2eeSession"
    );
    assert!(
        alice_v4.replay_unacked().unwrap().is_empty(),
        "all unacked packets must be pruned after LaneAckBatch"
    );
    assert!(
        alice_v4.take_pending_acks().is_empty(),
        "consuming LaneAckBatch must not trigger ACK ping-pong"
    );

    // Execute WireGuard-style in-place v4 Rekey
    let (pending_rekey, rekey_init) = alice_v4.start_rekey_v4(&alice).unwrap();
    let new_sid = pending_rekey.new_session_id();
    assert_ne!(new_sid, old_sid);

    let rekey_resp = bob_v4.accept_rekey_v4(&bob, rekey_init, None).unwrap();
    alice_v4.finish_rekey_v4(pending_rekey, rekey_resp).unwrap();
    assert_eq!(alice_v4.session_id(), new_sid);

    // Before initiator sends its first post-rekey ciphertext, responder's outbound still works on old_sid!
    let pre_confirm_pkt = bob_v4
        .seal(
            LaneId::CONTROL,
            AppMessage::RpcResponse {
                req_id: 10,
                result: Ok(RpcValue::Pong),
            },
        )
        .unwrap();
    let got_pre = alice_v4
        .open_on_lane(LaneId::CONTROL, pre_confirm_pkt)
        .unwrap();
    assert_eq!(got_pre.len(), 1);

    // Initiator sends first packet encrypted with `new_sid` -> responder confirms & promotes `new_sid`!
    let post_rekey_pkt = alice_v4
        .seal(
            LaneId::CONTROL,
            AppMessage::RpcRequest {
                req_id: 99,
                op: RpcOp::Ping,
            },
        )
        .unwrap();
    let got_post = bob_v4
        .open_on_lane(LaneId::CONTROL, post_rekey_pkt)
        .unwrap();
    assert!(matches!(
        got_post.as_slice(),
        [(
            LaneId::CONTROL,
            AppMessage::RpcRequest {
                req_id: 99,
                op: RpcOp::Ping
            }
        )]
    ));
    assert_eq!(
        bob_v4.session_id(),
        new_sid,
        "responder must promote new_sid upon authenticating initiator's first post-rekey packet"
    );

    // Responder's subsequent packet now encrypts with `new_sid`
    let reply_pkt = bob_v4
        .seal(
            LaneId::CONTROL,
            AppMessage::RpcResponse {
                req_id: 99,
                result: Ok(RpcValue::Pong),
            },
        )
        .unwrap();
    let got_reply = alice_v4.open_on_lane(LaneId::CONTROL, reply_pkt).unwrap();
    assert_eq!(got_reply.len(), 1);
}

/// Simulates a legacy v0.3.x client speaking raw Protocol v3 (`HandshakeInit` + v3 `GetHostInfo`)
/// directly over TCP to a live v0.4.0 `nyaterminald` daemon, alongside a v4 client.
#[tokio::test]
async fn test_v3_direct_client_interop_with_live_v4_daemon_and_manifest_range() {
    let tmp = TempDirGuard::new("compat-v3v4");
    let host_id = NodeIdentity::generate();
    let v3_client_id = NodeIdentity::generate();
    let sock = tmp.path().join("nyaterminald.sock");

    let mut opts = default_daemon_options(
        host_id.clone(),
        tmp.path().join("daemon"),
        sock.clone(),
        None,
        true,
    );
    opts.extra_trusted_peers
        .push((v3_client_id.node_id().clone(), v3_client_id.x25519_pubkey()));
    let daemon = start_daemon(opts).await.unwrap();

    // Legacy v3 client connects over Direct TCP using legacy `HandshakeInit`
    let conn = dial_direct(&[daemon.direct_addr], Duration::from_secs(3))
        .await
        .unwrap();
    let (pending, init_pkt) = E2eeSession::start_initiator(
        &v3_client_id,
        host_id.node_id().clone(),
        host_id.x25519_pubkey(),
    )
    .unwrap();
    conn.send(LaneId::HANDSHAKE, &init_pkt).await.unwrap();

    let (_, resp_pkt) = tokio::time::timeout(Duration::from_secs(3), conn.recv())
        .await
        .unwrap()
        .unwrap();
    let v3_sess = pending.finish(resp_pkt).unwrap();
    assert_eq!(v3_sess.negotiated_protocol_version(), 3);

    // Send legacy v3 `GetHostInfo` RPC over framed lane wire format
    let ping_pkt = v3_sess
        .seal(
            LaneId::CONTROL,
            AppMessage::RpcRequest {
                req_id: 7,
                op: RpcOp::GetHostInfo,
            },
        )
        .unwrap();
    conn.send(LaneId::CONTROL, &ping_pkt).await.unwrap();

    let (reply_lane, reply_pkt) = tokio::time::timeout(Duration::from_secs(3), conn.recv())
        .await
        .unwrap()
        .unwrap();
    let msgs = v3_sess.open_on_lane(reply_lane, reply_pkt).unwrap();
    assert!(matches!(
        msgs.as_slice(),
        [(
            LaneId::CONTROL,
            AppMessage::RpcResponse {
                req_id: 7,
                result: Ok(RpcValue::HostInfo(_))
            }
        )]
    ));
    conn.close();

    // Meanwhile a v4 client connects to the same daemon and runs v4 `GetHostInfoV2`!
    let (ev_tx, _) = tokio::sync::mpsc::channel(16);
    let v4_client = PeerClient::connect_local_unix(&sock, NodeId("v4-local".into()), ev_tx)
        .await
        .unwrap();
    let (info_v4, rb) = v4_client.get_host_info_v2().await.unwrap();
    assert_eq!(info_v4.protocol_version, PROTOCOL_VERSION);
    assert!(rb.is_none());

    // Verify ChannelManifest protocol range compatibility checks for rolling upgrades
    let make_manifest = |min_v: u16, max_v: u16| ChannelManifest {
        schema: MANIFEST_SCHEMA_VERSION,
        component: "host".into(),
        channel: "stable".into(),
        version: "0.4.0".into(),
        tag: "host-v0.4.0".into(),
        protocol_version: max_v,
        min_protocol_version: min_v,
        published_at: "2026-12-26T00:00:00Z".into(),
        release_seq: Some(1),
        assets: BTreeMap::<String, ChannelAsset>::new(),
    };
    assert!(
        make_manifest(3, 3)
            .is_protocol_range_compatible(MIN_SUPPORTED_PROTOCOL_VERSION, PROTOCOL_VERSION)
    );
    assert!(
        make_manifest(3, 4)
            .is_protocol_range_compatible(MIN_SUPPORTED_PROTOCOL_VERSION, PROTOCOL_VERSION)
    );
    assert!(
        make_manifest(4, 4)
            .is_protocol_range_compatible(MIN_SUPPORTED_PROTOCOL_VERSION, PROTOCOL_VERSION)
    );
    assert!(
        !make_manifest(5, 6)
            .is_protocol_range_compatible(MIN_SUPPORTED_PROTOCOL_VERSION, PROTOCOL_VERSION)
    );

    daemon.shutdown();
}

/// Verifies Protocol v3/v4 Relay rolling-upgrade guarantees:
/// 1. v4 client connecting to a legacy `relay-v0.3.1` (HTTP 101 omitting `X-NyaTerminal-Auth-Nonce`)
///    sends `RelayWire::AuthHello` with `protocol_version == 3` and negotiates `proto == 3`.
/// 2. If `X-NyaTerminal-Auth-Nonce` IS present but malformed, v4 client FAILS CLOSED without downgrading.
/// 3. A legacy v3 client (`RelayWire::AuthHello { protocol_version: 3 }`) and a live v4 `nyaterminald`
///    coexist and exchange E2EE RPCs seamlessly through a live v4 `nyaterminal-relay`.
#[tokio::test]
async fn test_v4_client_relay_v031_fallback_malformed_nonce_and_v3_v4_coexistence() {
    let client_id = NodeIdentity::generate();

    // Part 1: Mock legacy `relay-v0.3.1` (no `X-NyaTerminal-Auth-Nonce` header on HTTP 101)
    let legacy_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let legacy_addr = legacy_listener.local_addr().unwrap();
    let legacy_task = tokio::spawn(async move {
        let (stream, _) = legacy_listener.accept().await.unwrap();
        let mut ws = tokio_tungstenite::accept_async(stream).await.unwrap();
        let Some(Ok(Message::Binary(bin))) = ws.next().await else {
            panic!("expected binary AuthHello from v4 client");
        };
        let hello: RelayWire = decode_wire(&bin).unwrap();
        match hello {
            RelayWire::AuthHello {
                protocol_version,
                node_id,
                ..
            } => {
                assert_eq!(
                    protocol_version, 3,
                    "v4 client falling back to relay-v0.3.1 MUST send protocol_version=3"
                );
                assert!(!node_id.0.is_empty());
            }
            other => panic!("expected legacy AuthHello fallback, got {other:?}"),
        }
        let ack = encode_wire(&RelayWire::AuthAck {
            ok: true,
            error: None,
            directory: vec![],
        })
        .unwrap();
        ws.send(Message::Binary(ack.into())).await.unwrap();
        // Hold stream briefly until client closes
        let _ = tokio::time::timeout(Duration::from_secs(2), ws.next()).await;
    });

    let conn_v3 = connect_relay(
        &client_id,
        &RelayConnectConfig {
            relay_url: format!("http://{legacy_addr}"),
            insecure_skip_tls_verify: false,
            capabilities: Capabilities {
                host: false,
                client: true,
            },
            lan_endpoints: vec![],
            node_version: "0.4.0".into(),
        },
        Duration::from_secs(3),
    )
    .await
    .expect("v4 client must seamlessly fall back to legacy relay-v0.3.1");
    assert_eq!(conn_v3.negotiated_protocol_version(), 3);
    conn_v3.close();
    legacy_task.await.unwrap();

    // Part 2: Mock relay returning MALFORMED `X-NyaTerminal-Auth-Nonce` -> MUST FAIL CLOSED!
    let bad_nonce_listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let bad_nonce_addr = bad_nonce_listener.local_addr().unwrap();
    let bad_nonce_task = tokio::spawn(async move {
        let (stream, _) = bad_nonce_listener.accept().await.unwrap();
        let _ws =
            tokio_tungstenite::accept_hdr_async(stream, |_req: &Request, mut resp: Response| {
                resp.headers_mut().insert(
                    AUTH_NONCE_HEADER,
                    HeaderValue::from_static("not-a-valid-64-char-hex-nonce"),
                );
                Ok(resp)
            })
            .await;
    });

    let bad_err = connect_relay(
        &client_id,
        &RelayConnectConfig {
            relay_url: format!("http://{bad_nonce_addr}"),
            insecure_skip_tls_verify: false,
            capabilities: Capabilities {
                host: false,
                client: true,
            },
            lan_endpoints: vec![],
            node_version: "0.4.0".into(),
        },
        Duration::from_secs(3),
    )
    .await
    .err()
    .expect("malformed X-NyaTerminal-Auth-Nonce must fail closed without downgrading to v3");
    assert!(matches!(
        bad_err,
        TransportError::Connect(_) | TransportError::Codec(_) | TransportError::AuthRejected(_)
    ));
    let _ = bad_nonce_task.await;

    // Part 3: Live v3 client + live v4 host coexisting on live v4 `nyaterminal-relay`!
    let tmp = TempDirGuard::new("relay-v3v4");
    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(db.clone(), default_relay_config(false, None, vec![]))
        .await
        .unwrap();
    let relay_http_url = format!("http://{}", relay.local_addr);
    let relay_ws_url = format!("ws://{}/ws/relay", relay.local_addr);

    let host_v4_id = NodeIdentity::generate();
    let client_v3_id = NodeIdentity::generate();
    approve(&db, &host_v4_id, "v4-host", true, false);
    approve(&db, &client_v3_id, "v3-client", false, true);

    let daemon = start_daemon(default_daemon_options(
        host_v4_id.clone(),
        tmp.path().join("daemon"),
        tmp.path().join("daemon/nyaterminald.sock"),
        Some(relay_http_url),
        true,
    ))
    .await
    .unwrap();

    // Wait until v4 daemon is online on v4 relay
    let host_online = wait_until(
        Duration::from_secs(5),
        Duration::from_millis(60),
        || async {
            relay
                .hub
                .build_directory()
                .await
                .into_iter()
                .find(|n| n.node_id == *host_v4_id.node_id() && n.online)
        },
    )
    .await
    .expect("v4 host did not come online on v4 relay");

    // Raw legacy v3 client connects over WS sending legacy `RelayWire::AuthHello { protocol_version: 3 }`
    let (mut ws, _resp) = tokio_tungstenite::connect_async(&relay_ws_url)
        .await
        .unwrap();
    let ts = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64;
    let payload = auth_hello_sign_payload(
        client_v3_id.node_id(),
        &client_v3_id.ed25519_pubkey(),
        &client_v3_id.x25519_pubkey(),
        ts,
    );
    let sig = client_v3_id.sign(&payload);
    let hello_v3 = RelayWire::AuthHello {
        protocol_version: 3,
        node_id: client_v3_id.node_id().clone(),
        ed25519_pubkey: client_v3_id.ed25519_pubkey(),
        x25519_pubkey: client_v3_id.x25519_pubkey(),
        capabilities: Capabilities {
            host: false,
            client: true,
        },
        platform: Platform::current(),
        carrier: "wss".into(),
        version: "0.3.6".into(),
        lan_endpoints: vec![],
        timestamp: ts,
        signature: sig,
    };
    ws.send(Message::Binary(encode_wire(&hello_v3).unwrap().into()))
        .await
        .unwrap();

    // Must receive legacy `RelayWire::AuthAck` listing our online v4 host!
    let ack_bin = match tokio::time::timeout(Duration::from_secs(3), ws.next()).await {
        Ok(Some(Ok(Message::Binary(b)))) => b,
        other => panic!("expected AuthAck from v4 relay for v3 client, got {other:?}"),
    };
    let ack: RelayWire = decode_wire(&ack_bin).unwrap();
    match ack {
        RelayWire::AuthAck {
            ok: true,
            directory,
            ..
        } => {
            assert!(
                directory
                    .iter()
                    .any(|n| n.node_id == host_online.node_id && n.online),
                "v4 relay must include online v4 host in v3 AuthAck directory"
            );
        }
        other => panic!("expected v3 AuthAck(ok=true), got {other:?}"),
    }

    // Complete v3 Noise_IK E2EE handshake + v3 Ping RPC through v4 blind relay to v4 host!
    let (pending, init_pkt) = E2eeSession::start_initiator(
        &client_v3_id,
        host_v4_id.node_id().clone(),
        host_v4_id.x25519_pubkey(),
    )
    .unwrap();
    let env_init = RelayWire::RelayEnvelope {
        src_node: client_v3_id.node_id().clone(),
        dst_node: host_v4_id.node_id().clone(),
        lane: LaneId::HANDSHAKE,
        payload: encode_wire(&init_pkt).unwrap(),
    };
    ws.send(Message::Binary(encode_wire(&env_init).unwrap().into()))
        .await
        .unwrap();

    let resp_pkt = tokio::time::timeout(Duration::from_secs(4), async {
        while let Some(Ok(Message::Binary(b))) = ws.next().await {
            if let Ok(RelayWire::RelayEnvelope {
                lane: LaneId::HANDSHAKE,
                payload,
                ..
            }) = decode_wire::<RelayWire>(&b)
            {
                return decode_wire::<E2eePacket>(&payload).unwrap();
            }
        }
        panic!("closed before HandshakeResp");
    })
    .await
    .expect("timed out awaiting HandshakeResp via v4 relay");

    let e2ee_v3 = pending.finish(resp_pkt).unwrap();
    assert_eq!(e2ee_v3.negotiated_protocol_version(), 3);

    let ping_pkt = e2ee_v3
        .seal(
            LaneId::CONTROL,
            AppMessage::RpcRequest {
                req_id: 55,
                op: RpcOp::Ping,
            },
        )
        .unwrap();
    let env_ping = RelayWire::RelayEnvelope {
        src_node: client_v3_id.node_id().clone(),
        dst_node: host_v4_id.node_id().clone(),
        lane: LaneId::CONTROL,
        payload: encode_wire(&ping_pkt).unwrap(),
    };
    ws.send(Message::Binary(encode_wire(&env_ping).unwrap().into()))
        .await
        .unwrap();

    let got_pong = tokio::time::timeout(Duration::from_secs(4), async {
        while let Some(Ok(Message::Binary(b))) = ws.next().await {
            if let Ok(RelayWire::RelayEnvelope {
                lane: LaneId::CONTROL,
                payload,
                ..
            }) = decode_wire::<RelayWire>(&b)
            {
                let pkt: E2eePacket = decode_wire(&payload).unwrap();
                for (_, msg) in e2ee_v3.open_on_lane(LaneId::CONTROL, pkt).unwrap() {
                    if matches!(
                        msg,
                        AppMessage::RpcResponse {
                            req_id: 55,
                            result: Ok(RpcValue::Pong)
                        }
                    ) {
                        return true;
                    }
                }
            }
        }
        false
    })
    .await
    .unwrap_or(false);
    assert!(
        got_pong,
        "legacy v3 client must complete E2EE RPC to v4 host through v4 relay"
    );

    let _ = ws.close(None).await;
    daemon.shutdown();
    relay.shutdown();
}

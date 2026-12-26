mod common;

use base64::Engine as _;
use common::{
    TempDirGuard, approve, default_daemon_options, default_relay_config, wait_peer_connected,
    wait_until,
};
use nyaterminal_core::{FleetEngine, PeerClient};
use nyaterminal_crypto::{
    CryptoError, HandshakeReplayCache, NodeIdentity, generate_release_keypair,
    sign_release_manifest, verify_channel_manifest,
};
use nyaterminal_proto::{
    Capabilities, ChannelAsset, ChannelManifest, EnrollRequest, EnrollResponse, EnrollStatusKind,
    EnrollStatusResponse, LABEL_ORDER, LabelPatch, MANIFEST_SCHEMA_VERSION,
    MIN_SUPPORTED_PROTOCOL_VERSION, NodeInfo, PROTOCOL_VERSION, Platform, RelayWire, RpcOp,
};
use nyaterminal_relay::db::PasskeyRow;
use nyaterminal_relay::{DecideEnrollmentError, RelayDb, start_relay_server};
use nyaterminal_transport::{
    E2eeError, E2eeSession, RelayConnectConfig, TlsTrustMode, TransportError, connect_relay,
    connect_relay_with_trust, generate_self_signed_cert,
};
use nyaterminald::start_daemon;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

fn encode_pem(label: &str, der: &[u8]) -> String {
    let b64 = base64::engine::general_purpose::STANDARD.encode(der);
    let mut out = format!("-----BEGIN {label}-----\n");
    for chunk in b64.as_bytes().chunks(64) {
        out.push_str(std::str::from_utf8(chunk).unwrap());
        out.push('\n');
    }
    out.push_str(&format!("-----END {label}-----\n"));
    out
}

/// 1. Security: unapproved rejection (Relay & Direct), enrollment reject/approve lifecycle,
/// live revocation kick, and proof that relay SQLite stores ZERO terminal/window business data.
#[tokio::test]
async fn test_01_security_enrollment_live_revocation_and_zero_storage() {
    let tmp = TempDirGuard::new("sec");
    let db_path = tmp.path().join("relay.sqlite");
    let db = RelayDb::open(&db_path).unwrap();
    let relay = start_relay_server(db.clone(), default_relay_config(true, None, vec![]))
        .await
        .unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());

    // 1a. Unapproved node rejected on Relay WSS AuthHelloV4
    let rogue = NodeIdentity::generate();
    let err = connect_relay(
        &rogue,
        &RelayConnectConfig {
            relay_url: relay_url.clone(),
            insecure_skip_tls_verify: true,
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
    .expect("unapproved node must be rejected");
    assert!(matches!(err, TransportError::AuthRejected(_)));

    // 1b. HTTP enrollment reject vs approve lifecycle (with v4 Proof-of-Possession)
    let http = reqwest::Client::builder()
        .no_proxy()
        .danger_accept_invalid_certs(true)
        .build()
        .unwrap();
    let now_ts = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64;
    let enr_rej: EnrollResponse = http
        .post(format!("{relay_url}/api/enroll"))
        .json(&EnrollRequest {
            node_id: rogue.node_id().clone(),
            display_name: "rogue".into(),
            ed25519_pubkey_hex: hex::encode(rogue.ed25519_pubkey()),
            x25519_pubkey_hex: hex::encode(rogue.x25519_pubkey()),
            platform: Platform::Linux,
            capabilities: Capabilities {
                host: false,
                client: true,
            },
            pop_signature_hex: Some(rogue.sign_enroll_pop(now_ts, None)),
            timestamp_unix: Some(now_ts),
        })
        .send()
        .await
        .unwrap()
        .error_for_status()
        .unwrap()
        .json()
        .await
        .unwrap();
    db.decide_enrollment(&enr_rej.enrollment_id, false, None, None, None)
        .unwrap()
        .unwrap();
    let st_rej: EnrollStatusResponse = http
        .get(format!(
            "{relay_url}/api/enroll/{}/status",
            enr_rej.enrollment_id
        ))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert!(matches!(st_rej.status, EnrollStatusKind::Rejected));

    // Approve host & client properly
    let host_id = NodeIdentity::generate();
    let client_id = NodeIdentity::generate();
    approve(&db, &host_id, "host-a", true, false);
    approve(&db, &client_id, "client-a", false, true);

    let daemon = start_daemon(default_daemon_options(
        host_id.clone(),
        tmp.path().join("daemon"),
        tmp.path().join("daemon/nyaterminald.sock"),
        Some(relay_url.clone()),
        true,
    ))
    .await
    .unwrap();

    // Rogue node must ALSO be rejected on Direct TCP Noise handshake
    let fake_host_info = NodeInfo {
        node_id: host_id.node_id().clone(),
        display_name: "host-a".into(),
        ed25519_pubkey: host_id.ed25519_pubkey(),
        x25519_pubkey: host_id.x25519_pubkey(),
        platform: Platform::current(),
        capabilities: Capabilities {
            host: true,
            client: false,
        },
        online: true,
        last_seen_unix: 0,
        lan_endpoints: vec![daemon.direct_addr.to_string()],
        public_endpoints: vec![],
        labels: BTreeMap::new(),
        relay_carrier: None,
        version: None,
    };
    let (ev_tx, _ev_rx) = tokio::sync::mpsc::channel(8);
    assert!(
        PeerClient::connect_direct(&rogue, &fake_host_info, Duration::from_secs(1), ev_tx)
            .await
            .is_err(),
        "unapproved node must be rejected by direct Noise responder"
    );

    // Approved client connects, creates a window, then gets LIVE REVOKED
    let fleet = FleetEngine::new(client_id.clone(), "0.4.0");
    fleet.connect_relay_loop(relay_url.clone(), true).await;
    let peer = wait_peer_connected(&fleet, host_id.node_id()).await;
    let win = peer
        .create_window(80, 24, None, None, BTreeMap::new())
        .await
        .unwrap();
    assert!(!win.window_id.0.is_empty());

    assert!(relay.hub.revoke_and_kick(client_id.node_id()).await);
    let kicked = wait_until(
        Duration::from_secs(3),
        Duration::from_millis(40),
        || async { peer.is_closed().then_some(()) },
    )
    .await;
    assert!(kicked.is_some(), "revoked client peer must close promptly");
    assert!(
        peer.rpc(RpcOp::Ping).await.is_err(),
        "revoked client session must be terminated immediately"
    );
    let reconnect_err = connect_relay(
        &client_id,
        &RelayConnectConfig {
            relay_url: relay_url.clone(),
            insecure_skip_tls_verify: true,
            capabilities: Capabilities {
                host: false,
                client: true,
            },
            lan_endpoints: vec![],
            node_version: "0.4.0".into(),
        },
        Duration::from_secs(2),
    )
    .await
    .err()
    .expect("revoked client must not reconnect");
    assert!(matches!(reconnect_err, TransportError::AuthRejected(_)));

    // Audit SQLite schema: strictly ZERO terminal/window/file tables
    let sql = rusqlite::Connection::open(&db_path).unwrap();
    let mut stmt = sql
        .prepare("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")
        .unwrap();
    let tables: Vec<String> = stmt
        .query_map([], |r| r.get(0))
        .unwrap()
        .map(|r| r.unwrap())
        .collect();
    assert_eq!(
        tables,
        vec![
            "admin_sessions",
            "approved_nodes",
            "enrollments",
            "join_tokens",
            "meta",
            "passkeys"
        ]
    );

    daemon.shutdown();
    relay.shutdown();
}

/// Negative security tests for Relay control plane:
/// - Bad/expired PoP signature rejected on `/api/enroll`
/// - Unauthenticated `/api/admin/state` leaks zero nodes/tokens/passkeys
/// - Authenticated CSRF defense: cross-origin `Origin`, `Sec-Fetch-Site: cross-site`, and
///   cookie-only mutation with missing fetch metadata ALL return strictly `403 FORBIDDEN`
///   while legitimate same-origin request with the exact same cookie succeeds (`200 OK`)
/// - Key conflict on existing `node_id` returns `KeyConflict` (prevents key overwrite)
/// - Host-only node attempting capability escalation or `PatchNodeLabels` is denied (verified via P0 Ping barrier)
#[tokio::test]
async fn test_sec_negative_enrollment_csrf_unauth_api_and_privilege_escalation() {
    let tmp = TempDirGuard::new("sec-neg-relay");
    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(db.clone(), default_relay_config(true, None, vec![]))
        .await
        .unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());

    let http = reqwest::Client::builder()
        .no_proxy()
        .danger_accept_invalid_certs(true)
        .build()
        .unwrap();

    let id = NodeIdentity::generate();
    let now_ts = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64;

    // 1. Forged PoP signature rejected (400)
    let bad_pop = http
        .post(format!("{relay_url}/api/enroll"))
        .json(&EnrollRequest {
            node_id: id.node_id().clone(),
            display_name: "bad-pop".into(),
            ed25519_pubkey_hex: hex::encode(id.ed25519_pubkey()),
            x25519_pubkey_hex: hex::encode(id.x25519_pubkey()),
            platform: Platform::Linux,
            capabilities: Capabilities {
                host: false,
                client: true,
            },
            pop_signature_hex: Some("00".repeat(64)),
            timestamp_unix: Some(now_ts),
        })
        .send()
        .await
        .unwrap();
    assert_eq!(bad_pop.status(), reqwest::StatusCode::BAD_REQUEST);

    // 2. Stale PoP timestamp (>300s skew) rejected (400)
    let stale_ts = now_ts - 600;
    let stale_pop = http
        .post(format!("{relay_url}/api/enroll"))
        .json(&EnrollRequest {
            node_id: id.node_id().clone(),
            display_name: "stale-pop".into(),
            ed25519_pubkey_hex: hex::encode(id.ed25519_pubkey()),
            x25519_pubkey_hex: hex::encode(id.x25519_pubkey()),
            platform: Platform::Linux,
            capabilities: Capabilities {
                host: false,
                client: true,
            },
            pop_signature_hex: Some(id.sign_enroll_pop(stale_ts, None)),
            timestamp_unix: Some(stale_ts),
        })
        .send()
        .await
        .unwrap();
    assert_eq!(stale_pop.status(), reqwest::StatusCode::BAD_REQUEST);

    // 3. Unauthenticated `/api/admin/state` leaks zero operational data
    let host_a = NodeIdentity::generate();
    approve(&db, &host_a, "secret-host", true, false);
    let state_json: serde_json::Value = http
        .get(format!("{relay_url}/api/admin/state"))
        .send()
        .await
        .unwrap()
        .error_for_status()
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(state_json["authenticated"], serde_json::json!(false));
    assert!(state_json.get("nodes").is_none());
    assert!(state_json.get("join_tokens").is_none());
    assert!(state_json.get("enrollments").is_none());

    // 4. Genuine authenticated CSRF middleware verification (valid session cookie!)
    assert!(
        db.insert_first_passkey_atomic(&PasskeyRow {
            credential_id: "cred-csrf-test".into(),
            label: "csrf-test".into(),
            alg: -8,
            public_key: vec![1u8; 32],
            sign_count: 0,
            created_at: now_ts,
            last_used_at: now_ts,
        })
        .unwrap()
    );
    let admin_session = db.create_admin_session("cred-csrf-test").unwrap();
    let cookie_hdr = format!("nyaterminal_relay_session={admin_session}");

    // 4a. Cross-origin Origin header -> strictly 403 FORBIDDEN
    let csrf_origin = http
        .post(format!("{relay_url}/api/admin/join-tokens"))
        .header("Cookie", &cookie_hdr)
        .header("Origin", "https://evil.example.com")
        .json(&serde_json::json!({"label": "stolen-origin"}))
        .send()
        .await
        .unwrap();
    assert_eq!(
        csrf_origin.status(),
        reqwest::StatusCode::FORBIDDEN,
        "authenticated cross-origin POST must be blocked with 403 by csrf_middleware"
    );

    // 4b. Sec-Fetch-Site: cross-site -> strictly 403 FORBIDDEN
    let csrf_fetch_site = http
        .post(format!("{relay_url}/api/admin/join-tokens"))
        .header("Cookie", &cookie_hdr)
        .header("Sec-Fetch-Site", "cross-site")
        .json(&serde_json::json!({"label": "stolen-fetch-site"}))
        .send()
        .await
        .unwrap();
    assert_eq!(
        csrf_fetch_site.status(),
        reqwest::StatusCode::FORBIDDEN,
        "authenticated Sec-Fetch-Site: cross-site POST must be blocked with 403"
    );

    // 4c. Cookie-authenticated POST missing Origin/Referer/Sec-Fetch-Site -> strictly 403 FORBIDDEN
    let csrf_missing = http
        .post(format!("{relay_url}/api/admin/join-tokens"))
        .header("Cookie", &cookie_hdr)
        .json(&serde_json::json!({"label": "stolen-no-origin"}))
        .send()
        .await
        .unwrap();
    assert_eq!(
        csrf_missing.status(),
        reqwest::StatusCode::FORBIDDEN,
        "cookie-authenticated POST without Origin/Referer/Sec-Fetch-Site must be blocked with 403"
    );
    assert!(
        db.list_join_tokens().unwrap().is_empty(),
        "no join tokens may be created by CSRF-rejected requests"
    );

    // 4d. Positive control: exact same cookie with matching Origin succeeds (proves session was valid!)
    let csrf_ok = http
        .post(format!("{relay_url}/api/admin/join-tokens"))
        .header("Cookie", &cookie_hdr)
        .header("Origin", &relay_url)
        .json(&serde_json::json!({"label": "legit-same-origin"}))
        .send()
        .await
        .unwrap();
    assert_eq!(
        csrf_ok.status(),
        reqwest::StatusCode::OK,
        "same-origin authenticated admin POST must succeed"
    );
    assert_eq!(db.list_join_tokens().unwrap().len(), 1);

    // 5. Key conflict protection: approving same node_id with a different X25519 key fails
    let mut forged_x = host_a.x25519_pubkey();
    forged_x[0] ^= 0xFF;
    let enr_conflict = db
        .create_enrollment(
            host_a.node_id(),
            "impersonator",
            host_a.ed25519_pubkey(),
            forged_x,
            Platform::Linux,
            Capabilities {
                host: false,
                client: true,
            },
        )
        .unwrap()
        .unwrap();
    let decide_res = db
        .decide_enrollment(&enr_conflict.enrollment_id, true, None, None, None)
        .unwrap();
    assert!(
        matches!(decide_res, Err(DecideEnrollmentError::KeyConflict)),
        "approving existing node_id with different public keys must fail with KeyConflict"
    );

    // 6. Capability escalation blocked: host-only node trying to connect claiming client=true
    let esc_err = connect_relay(
        &host_a,
        &RelayConnectConfig {
            relay_url: relay_url.clone(),
            insecure_skip_tls_verify: true,
            capabilities: Capabilities {
                host: true,
                client: true,
            },
            lan_endpoints: vec![],
            node_version: "0.4.0".into(),
        },
        Duration::from_secs(3),
    )
    .await
    .err()
    .expect("host-only node must not be allowed to escalate to client capability");
    assert!(matches!(esc_err, TransportError::AuthRejected(_)));

    // 7. Host-only node connected properly must NOT be able to mutate another node's labels.
    // Use an ordered P0 Ping/Pong barrier on the same WSS loop so we know PatchNodeLabels was processed!
    let host_b = NodeIdentity::generate();
    approve(&db, &host_b, "victim-host", true, false);
    let conn_a = connect_relay(
        &host_a,
        &RelayConnectConfig {
            relay_url: relay_url.clone(),
            insecure_skip_tls_verify: true,
            capabilities: Capabilities {
                host: true,
                client: false,
            },
            lan_endpoints: vec![],
            node_version: "0.4.0".into(),
        },
        Duration::from_secs(3),
    )
    .await
    .unwrap();
    let mut patch = LabelPatch::default();
    patch.set.insert(LABEL_ORDER.into(), "99999".into());
    conn_a
        .send(&RelayWire::PatchNodeLabels {
            node_id: host_b.node_id().clone(),
            patch,
        })
        .await
        .unwrap();
    conn_a
        .send(&RelayWire::Ping {
            nonce: 77,
            ts_ms: 0,
        })
        .await
        .unwrap();
    let got_pong = tokio::time::timeout(Duration::from_secs(3), async {
        loop {
            match conn_a.recv().await {
                Some(RelayWire::Pong { nonce: 77, .. }) => return true,
                Some(_) => continue,
                None => return false,
            }
        }
    })
    .await
    .unwrap_or(false);
    assert!(got_pong, "expected P0 Pong barrier from relay");

    let victim = db.get_approved_node(host_b.node_id()).unwrap().unwrap();
    assert!(
        !victim.labels.contains_key(LABEL_ORDER),
        "host-only node must not be permitted to patch other nodes' labels"
    );

    conn_a.close();
    relay.shutdown();
}

/// Negative & positive security tests for Noise v4, handshake replay, forged manifests,
/// and strict TLS `PinnedSha256` verification (both matching-pin pass and mismatched-pin fail-closed).
#[tokio::test]
async fn test_sec_negative_noise_replay_forged_manifest_and_tls_pin_fail_closed() {
    let initiator = NodeIdentity::generate();
    let responder = NodeIdentity::generate();
    let attacker = NodeIdentity::generate();

    // 1. Noise v4 handshake with wrong expected remote X25519 key fails
    let (_pending, init_pkt) = E2eeSession::start_initiator_v4(
        &initiator,
        responder.node_id().clone(),
        responder.x25519_pubkey(),
    )
    .unwrap();
    let wrong_key_res =
        E2eeSession::accept_responder(&responder, init_pkt.clone(), Some(attacker.x25519_pubkey()));
    assert!(
        wrong_key_res.is_err(),
        "v4 Noise responder must reject mismatched remote static key"
    );

    // 2. Replaying captured v4 HandshakeInitV4 is rejected by HandshakeReplayCache
    let replay_cache = HandshakeReplayCache::new(128, Duration::from_secs(120));
    let (_sess_ok, _resp_ok) = E2eeSession::accept_responder_with_replay_cache(
        &responder,
        init_pkt.clone(),
        Some(initiator.x25519_pubkey()),
        Some(&replay_cache),
    )
    .unwrap();
    let replay_err = E2eeSession::accept_responder_with_replay_cache(
        &responder,
        init_pkt,
        Some(initiator.x25519_pubkey()),
        Some(&replay_cache),
    )
    .err()
    .expect("replayed v4 handshake must be rejected");
    assert!(matches!(
        replay_err,
        E2eeError::Crypto(CryptoError::HandshakeReplay)
    ));

    // 3. Forged release manifest & malicious tag rejected by verify_channel_manifest
    let (sec_ok, pub_ok) = generate_release_keypair();
    let (sec_bad, _pub_bad) = generate_release_keypair();
    let mut assets = BTreeMap::new();
    assets.insert(
        "linux-x86_64".into(),
        ChannelAsset {
            filename: "nyaterminald-0.4.0-linux-x86_64.tar.gz".into(),
            sha256: "a".repeat(64),
            size: 1024,
        },
    );
    let good_manifest = ChannelManifest {
        schema: MANIFEST_SCHEMA_VERSION,
        component: "host".into(),
        channel: "stable".into(),
        version: "0.4.0".into(),
        tag: "host-v0.4.0".into(),
        protocol_version: PROTOCOL_VERSION,
        min_protocol_version: MIN_SUPPORTED_PROTOCOL_VERSION,
        published_at: "2026-12-26T00:00:00Z".into(),
        release_seq: Some(42),
        assets,
    };
    let good_bytes = serde_json::to_vec(&good_manifest).unwrap();
    let forged_sig = sign_release_manifest(&sec_bad, &good_bytes).unwrap();
    assert!(
        verify_channel_manifest(
            &good_bytes,
            forged_sig.as_bytes(),
            "host",
            "stable",
            std::slice::from_ref(&pub_ok),
        )
        .is_err(),
        "manifest signed by untrusted key must fail verification"
    );

    let bad_tag_manifest = ChannelManifest {
        tag: "../evil/tag".into(),
        ..good_manifest
    };
    let bad_tag_bytes = serde_json::to_vec(&bad_tag_manifest).unwrap();
    let bad_tag_sig = sign_release_manifest(&sec_ok, &bad_tag_bytes).unwrap();
    assert!(
        verify_channel_manifest(
            &bad_tag_bytes,
            bad_tag_sig.as_bytes(),
            "host",
            "stable",
            &[pub_ok],
        )
        .is_err(),
        "manifest with path-traversal tag must be rejected even with valid signature"
    );

    // 4. Relay TLS PinnedSha256: explicit self-signed cert -> exact pin SUCCEEDS, wrong pin FAILS
    //    even when `insecure_skip_tls_verify: true`!
    let tmp = TempDirGuard::new("sec-pin");
    let (certs, key) = generate_self_signed_cert(vec!["localhost".into(), "127.0.0.1".into()])
        .expect("generate self-signed cert");
    let actual_pin: [u8; 32] = Sha256::digest(certs[0].as_ref()).into();
    let mut wrong_pin = actual_pin;
    wrong_pin[0] ^= 0xFF;

    let cert_path = tmp.path().join("cert.pem");
    let key_path = tmp.path().join("key.pem");
    std::fs::write(&cert_path, encode_pem("CERTIFICATE", certs[0].as_ref())).unwrap();
    std::fs::write(&key_path, encode_pem("PRIVATE KEY", key.secret_der())).unwrap();

    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let mut cfg = default_relay_config(true, None, vec![]);
    cfg.tls_cert_pem = Some(cert_path.to_string_lossy().into());
    cfg.tls_key_pem = Some(key_path.to_string_lossy().into());
    let relay = start_relay_server(db.clone(), cfg).await.unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());
    approve(&db, &initiator, "pin-client", false, true);

    // 4a. Exact pin succeeds even with `insecure_skip_tls_verify: false` on self-signed cert
    let ok_conn = connect_relay_with_trust(
        &initiator,
        &RelayConnectConfig {
            relay_url: relay_url.clone(),
            insecure_skip_tls_verify: false,
            capabilities: Capabilities {
                host: false,
                client: true,
            },
            lan_endpoints: vec![],
            node_version: "0.4.0".into(),
        },
        Some(&TlsTrustMode::PinnedSha256(actual_pin)),
        Duration::from_secs(3),
    )
    .await
    .expect("matching TLS SHA-256 certificate pin must succeed on self-signed relay");
    ok_conn.close();

    // 4b. Mismatched pin fails closed even when `insecure_skip_tls_verify: true`
    let pin_err = connect_relay_with_trust(
        &initiator,
        &RelayConnectConfig {
            relay_url,
            insecure_skip_tls_verify: true,
            capabilities: Capabilities {
                host: false,
                client: true,
            },
            lan_endpoints: vec![],
            node_version: "0.4.0".into(),
        },
        Some(&TlsTrustMode::PinnedSha256(wrong_pin)),
        Duration::from_secs(3),
    )
    .await
    .err()
    .expect("mismatched TLS SHA-256 certificate pin must fail closed even if insecure=true");
    assert!(matches!(pin_err, TransportError::Connect(_)));

    relay.shutdown();
}

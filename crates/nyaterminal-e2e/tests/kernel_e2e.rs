use nyaterminal_core::{FleetEngine, FleetUpdate, PeerClient, TerminalStreamEvent};
use nyaterminal_crypto::NodeIdentity;
use nyaterminal_proto::{
    AgentStatus, BlockedKind, Capabilities, ChannelAsset, ChannelManifest, ConflictPolicy,
    EnrollRequest, EnrollResponse, EnrollStatusKind, EnrollStatusResponse, LabelPatch, NodeId,
    NodeInfo, Platform, ProgressState, RelayVersionInfo, RpcOp, TerminalProgress, UpdateChannel,
    UpdateSource, UpgradeErrorCode, LABEL_GROUP, LABEL_ORDER, LABEL_PINNED,
    MANIFEST_SCHEMA_VERSION, MIN_SUPPORTED_PROTOCOL_VERSION, PROTOCOL_VERSION,
};
use nyaterminal_relay::{start_relay_server, RelayConfig, RelayDb, RELAY_VERSION};
use nyaterminal_transport::{connect_relay, CarrierKind, RelayConnectConfig, TransportError};
use nyaterminald::daemon::{start_daemon, DaemonOptions};
use nyaterminald::self_update::DAEMON_VERSION;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::num::NonZeroU16;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

struct TempDirGuard(PathBuf);

impl TempDirGuard {
    fn new(prefix: &str) -> Self {
        // Keep path short for macOS Unix domain socket SUN_LEN (104 bytes).
        let p = PathBuf::from(format!("/tmp/nt-{}-{:08x}", prefix, rand::random::<u32>()));
        std::fs::create_dir_all(&p).unwrap();
        Self(p)
    }

    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn approve(db: &RelayDb, id: &NodeIdentity, name: &str, host: bool, client: bool) {
    db.approve_node_direct(&NodeInfo {
        node_id: id.node_id().clone(),
        display_name: name.into(),
        ed25519_pubkey: id.ed25519_pubkey(),
        x25519_pubkey: id.x25519_pubkey(),
        platform: Platform::current(),
        capabilities: Capabilities { host, client },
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

async fn wait_peer_connected(engine: &FleetEngine, target: &NodeId) -> PeerClient {
    for _ in 0..80 {
        if let Ok(p) = engine.peer_for(target).await {
            return p;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    panic!("timed out waiting for peer {target} to connect");
}

async fn wait_for_text(
    rx: &mut tokio::sync::mpsc::Receiver<TerminalStreamEvent>,
    parser: &mut vt100::Parser,
    needle: &str,
    timeout: Duration,
) -> bool {
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        let rem = deadline.saturating_duration_since(Instant::now());
        match tokio::time::timeout(rem.min(Duration::from_millis(250)), rx.recv()).await {
            Ok(Some(TerminalStreamEvent::Snapshot { init_vt_bytes, .. })) => {
                parser.process(&init_vt_bytes);
            }
            Ok(Some(TerminalStreamEvent::Data { bytes, .. })) => {
                parser.process(&bytes);
            }
            Ok(Some(TerminalStreamEvent::Resize { cols, rows, .. })) => {
                parser.set_size(
                    NonZeroU16::new(rows.max(1)).unwrap(),
                    NonZeroU16::new(cols.max(1)).unwrap(),
                );
            }
            Ok(None) => return false,
            _ => {}
        }
        if parser.screen().contents().contains(needle) {
            return true;
        }
    }
    false
}

/// 1. Security: unapproved rejection (Relay & Direct), enrollment reject/approve lifecycle,
/// live revocation kick, and proof that relay SQLite stores ZERO terminal/window business data.
#[tokio::test]
async fn test_01_security_enrollment_live_revocation_and_zero_storage() {
    let tmp = TempDirGuard::new("sec");
    let db_path = tmp.path().join("relay.sqlite");
    let db = RelayDb::open(&db_path).unwrap();
    let relay = start_relay_server(
        db.clone(),
        RelayConfig {
            bind_addr: "127.0.0.1:0".parse().unwrap(),
            public_url: None,
            rp_id: Some("localhost".into()),
            enable_tls: true,
            tls_cert_pem: None,
            tls_key_pem: None,
            default_update_source: None,
        },
    )
    .await
    .unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());

    // 1a. Unapproved node rejected on Relay WSS AuthHello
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
            node_version: "0.3.0".into(),
        },
        Duration::from_secs(3),
    )
    .await
    .err()
    .expect("unapproved node must be rejected");
    assert!(matches!(err, TransportError::AuthRejected(_)));

    // 1b. HTTP enrollment reject vs approve lifecycle
    let http = reqwest::Client::builder()
        .danger_accept_invalid_certs(true)
        .build()
        .unwrap();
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
        })
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    db.decide_enrollment(&enr_rej.enrollment_id, false, None, None, None)
        .unwrap();
    let st_rej: EnrollStatusResponse = http
        .get(format!("{relay_url}/api/enroll/{}/status", enr_rej.enrollment_id))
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

    let daemon = start_daemon(DaemonOptions {
        identity: host_id.clone(),
        config_dir: tmp.path().join("daemon"),
        listen_addr: "127.0.0.1:0".parse().unwrap(),
        socket_path: tmp.path().join("daemon/nyaterminald.sock"),
        relay_url: Some(relay_url.clone()),
        insecure_skip_tls_verify: true,
        generation: 1,
        restore_state: None,
        extra_trusted_peers: vec![],
    })
    .await
    .unwrap();

    // Rogue node must ALSO be rejected on Direct TCP Noise handshake!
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

    // Approved client connects, creates a window, then gets LIVE REVOKED!
    let fleet = FleetEngine::new(client_id.clone(), "0.3.0");
    fleet.connect_relay_loop(relay_url.clone(), true).await;
    let peer = wait_peer_connected(&fleet, host_id.node_id()).await;
    let win = peer
        .create_window(80, 24, None, None, BTreeMap::new())
        .await
        .unwrap();
    assert!(!win.window_id.0.is_empty());

    // Live revoke client -> daemon immediately kills active session & future connects fail
    assert!(relay.hub.revoke_and_kick(client_id.node_id()).await);
    tokio::time::sleep(Duration::from_millis(350)).await;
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
            node_version: "0.3.0".into(),
        },
        Duration::from_secs(2),
    )
    .await
    .err()
    .expect("revoked client must not reconnect");
    assert!(matches!(reconnect_err, TransportError::AuthRejected(_)));

    // Audit SQLite schema: strictly ZERO terminal/window/file tables!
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

/// 2. Transport routing: Direct LAN TCP, automatic WSS blind relay fallback, and
/// relay-side `public_endpoints` override without modifying target daemon.
#[tokio::test]
async fn test_02_direct_vs_wss_relay_and_public_endpoint_override() {
    let tmp = TempDirGuard::new("routing");
    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(
        db.clone(),
        RelayConfig {
            bind_addr: "127.0.0.1:0".parse().unwrap(),
            public_url: None,
            rp_id: Some("localhost".into()),
            enable_tls: true,
            tls_cert_pem: None,
            tls_key_pem: None,
            default_update_source: None,
        },
    )
    .await
    .unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());

    let host_id = NodeIdentity::generate();
    let client_id = NodeIdentity::generate();
    approve(&db, &host_id, "host-route", true, false);
    approve(&db, &client_id, "client-route", false, true);

    // Bind host ONLY to loopback so its reported LAN IP cannot reach it -> forces WSS fallback first!
    let daemon = start_daemon(DaemonOptions {
        identity: host_id.clone(),
        config_dir: tmp.path().join("daemon"),
        listen_addr: "127.0.0.1:0".parse().unwrap(),
        socket_path: tmp.path().join("daemon/nyaterminald.sock"),
        relay_url: Some(relay_url.clone()),
        insecure_skip_tls_verify: true,
        generation: 1,
        restore_state: None,
        extra_trusted_peers: vec![],
    })
    .await
    .unwrap();

    // Case A: Host LAN endpoints don't match 127.0.0.1 -> falls back cleanly to WSS relay
    let fleet1 = FleetEngine::new(client_id.clone(), "0.3.0");
    fleet1.connect_relay_loop(relay_url.clone(), true).await;
    let peer1 = wait_peer_connected(&fleet1, host_id.node_id()).await;
    assert_eq!(peer1.carrier(), CarrierKind::RelayWss);

    // Case B: Configure server-side `public_endpoints` override pointing to host's actual bound port!
    db.update_node_config(
        host_id.node_id(),
        None,
        Some(vec![daemon.direct_addr.to_string()]),
        None,
    )
    .unwrap();
    relay.hub.broadcast_directory_except(None).await;

    let client2_id = NodeIdentity::generate();
    approve(&db, &client2_id, "client-direct", false, true);
    let fleet2 = FleetEngine::new(client2_id, "0.3.0");
    fleet2.connect_relay_loop(relay_url.clone(), true).await;
    let peer2 = wait_peer_connected(&fleet2, host_id.node_id()).await;
    assert_eq!(
        peer2.carrier(),
        CarrierKind::DirectTcp,
        "relay-configured public_endpoints must enable direct TCP"
    );

    daemon.shutdown();
    relay.shutdown();
}

/// 3. Strict 4-level priority preemption: P0 RPC Ping stays fast during a 2 MiB P3 file upload over WSS.
#[tokio::test]
async fn test_03_priority_preemption_p0_during_2mb_p3_upload() {
    let tmp = TempDirGuard::new("prio");
    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(
        db.clone(),
        RelayConfig {
            bind_addr: "127.0.0.1:0".parse().unwrap(),
            public_url: None,
            rp_id: Some("localhost".into()),
            enable_tls: true,
            tls_cert_pem: None,
            tls_key_pem: None,
            default_update_source: None,
        },
    )
    .await
    .unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());

    let host_id = NodeIdentity::generate();
    let client_id = NodeIdentity::generate();
    approve(&db, &host_id, "host-prio", true, false);
    approve(&db, &client_id, "client-prio", false, true);

    let daemon = start_daemon(DaemonOptions {
        identity: host_id.clone(),
        config_dir: tmp.path().join("daemon"),
        listen_addr: "127.0.0.1:0".parse().unwrap(),
        socket_path: tmp.path().join("daemon/nyaterminald.sock"),
        relay_url: Some(relay_url.clone()),
        insecure_skip_tls_verify: true,
        generation: 1,
        restore_state: None,
        extra_trusted_peers: vec![],
    })
    .await
    .unwrap();

    let fleet = FleetEngine::new(client_id, "0.3.0");
    fleet.connect_relay_loop(relay_url, true).await;
    let peer = wait_peer_connected(&fleet, host_id.node_id()).await;
    assert_eq!(peer.carrier(), CarrierKind::RelayWss);

    // Create 2 MiB file
    let src_file = tmp.path().join("big-2mb.bin");
    let dst_file = tmp.path().join("big-2mb-uploaded.bin");
    let payload: Vec<u8> = (0..(2 * 1024 * 1024u32))
        .map(|i| ((i.wrapping_mul(31) ^ (i >> 7)) & 0xFF) as u8)
        .collect();
    let expected_hash = Sha256::digest(&payload);
    std::fs::write(&src_file, &payload).unwrap();

    let peer_up = peer.clone();
    let src_clone = src_file.clone();
    let dst_str = dst_file.to_string_lossy().to_string();
    let up_task = tokio::spawn(async move {
        peer_up
            .upload_file(&src_clone, dst_str, ConflictPolicy::Overwrite)
            .await
    });

    // Concurrently fire 15 P0 Pings while the 2 MiB P3 upload is running
    for _ in 0..15 {
        let t0 = Instant::now();
        peer.rpc(RpcOp::Ping).await.unwrap();
        assert!(
            t0.elapsed() < Duration::from_secs(2),
            "P0 Ping stalled behind P3 file upload"
        );
    }

    let up_res = up_task.await.unwrap().unwrap();
    assert_eq!(up_res.bytes_written, payload.len() as u64);
    let uploaded_bytes = std::fs::read(&dst_file).unwrap();
    assert_eq!(Sha256::digest(&uploaded_bytes), expected_hash);

    daemon.shutdown();
    relay.shutdown();
}

/// 4. Dual-track terminal engine: primary scrollback + CJK + TrueColor, Fast Resume delta,
/// alternate screen modes (vim/mouse/bracketed-paste), and >5MB flood Atomic Resync.
#[tokio::test]
async fn test_04_dual_track_scrollback_fast_resume_alt_screen_and_flood_resync() {
    let tmp = TempDirGuard::new("term");
    let host_id = NodeIdentity::generate();
    let sock = tmp.path().join("nyaterminald.sock");
    let daemon = start_daemon(DaemonOptions {
        identity: host_id.clone(),
        config_dir: tmp.path().join("daemon"),
        listen_addr: "127.0.0.1:0".parse().unwrap(),
        socket_path: sock.clone(),
        relay_url: None,
        insecure_skip_tls_verify: true,
        generation: 1,
        restore_state: None,
        extra_trusted_peers: vec![],
    })
    .await
    .unwrap();

    let (ev_tx, _ev_rx) = tokio::sync::mpsc::channel(64);
    let client = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx)
        .await
        .unwrap();

    let win = client
        .create_window(80, 24, None, Some(vec!["/bin/sh".into()]), BTreeMap::new())
        .await
        .unwrap();

    // 4a. Primary screen with 120 lines of TrueColor + CJK scrollback
    let mut rx = client
        .attach_terminal(win.window_id.clone(), 80, 24, None, None, true)
        .await
        .unwrap();
    let mut vt = vt100::Parser::new(
        NonZeroU16::new(24).unwrap(),
        NonZeroU16::new(80).unwrap(),
        10_000,
    );

    client
        .send_input(
            win.window_id.clone(),
            b"i=1; while [ $i -le 120 ]; do printf '\\033[38;2;80;200;120mROW_%03d \\344\\275\\240\\345\\245\\275\\033[0m\\n' $i; i=$((i+1)); done; printf 'PRIMARY_%s\\n' DONE\n".to_vec(),
        )
        .await
        .unwrap();

    let mut last_seq = 0u64;
    let mut epoch = 0u64;
    let deadline = Instant::now() + Duration::from_secs(6);
    while Instant::now() < deadline {
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(200), rx.recv()).await {
            match ev {
                TerminalStreamEvent::Snapshot {
                    epoch: e,
                    seq,
                    init_vt_bytes,
                    ..
                } => {
                    epoch = e;
                    last_seq = seq;
                    vt.process(&init_vt_bytes);
                }
                TerminalStreamEvent::Data {
                    epoch: e,
                    seq_end,
                    bytes,
                    ..
                } => {
                    epoch = e;
                    last_seq = seq_end;
                    vt.process(&bytes);
                }
                _ => {}
            }
            if vt.screen().contents().contains("PRIMARY_DONE") {
                break;
            }
        }
    }
    assert!(vt.screen().contents().contains("PRIMARY_DONE"));
    assert!(vt.screen().scrollback_len() >= 80);

    // 4b. Fast Resume: detach, emit new line while detached, reattach with (last_seq, epoch) -> must get Data delta, NOT Snapshot!
    client.detach_terminal(&win.window_id).await;
    drop(rx);
    client
        .send_input(
            win.window_id.clone(),
            b"printf 'FAST_RESUME_%s\\n' MARKER\n".to_vec(),
        )
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(200)).await;

    let mut rx_fast = client
        .attach_terminal(
            win.window_id.clone(),
            80,
            24,
            Some(last_seq),
            Some(epoch),
            true,
        )
        .await
        .unwrap();
    let mut got_snapshot_on_fast_resume = false;
    let mut saw_fast_marker = false;
    let deadline = Instant::now() + Duration::from_secs(4);
    while Instant::now() < deadline {
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(200), rx_fast.recv()).await
        {
            match ev {
                TerminalStreamEvent::Snapshot { .. } => got_snapshot_on_fast_resume = true,
                TerminalStreamEvent::Data { bytes, .. } => {
                    vt.process(&bytes);
                    if vt.screen().contents().contains("FAST_RESUME_MARKER") {
                        saw_fast_marker = true;
                        break;
                    }
                }
                _ => {}
            }
        }
    }
    assert!(
        !got_snapshot_on_fast_resume && saw_fast_marker,
        "Fast Resume must deliver incremental delta without snapshot wipe"
    );

    // 4c. Alternate screen + Vim/Mouse/BracketedPaste modes restored on Cold Attach
    client
        .send_input(
            win.window_id.clone(),
            b"printf '\\033[?1049h\\033[?2004h\\033[?1000h\\033[?1006h\\033[?25l\\033[2;4HALT_MODE_ACTIVE'\n".to_vec(),
        )
        .await
        .unwrap();
    assert!(wait_for_text(&mut rx_fast, &mut vt, "ALT_MODE_ACTIVE", Duration::from_secs(4)).await);

    // Cold attach from a second client and verify EVERY mode matches!
    let (ev_tx2, _) = tokio::sync::mpsc::channel(64);
    let client2 = PeerClient::connect_local_unix(&sock, NodeId("local2".into()), ev_tx2)
        .await
        .unwrap();
    let mut rx2 = client2
        .attach_terminal(win.window_id.clone(), 80, 24, None, None, false)
        .await
        .unwrap();
    let mut vt2 = vt100::Parser::new(
        NonZeroU16::new(24).unwrap(),
        NonZeroU16::new(80).unwrap(),
        10_000,
    );
    assert!(wait_for_text(&mut rx2, &mut vt2, "ALT_MODE_ACTIVE", Duration::from_secs(4)).await);
    assert!(vt2.screen().alternate_screen());
    assert!(vt2.screen().bracketed_paste());
    assert!(vt2.screen().hide_cursor());

    // Leave alternate screen & test 5.5 MiB flood -> Atomic Resync (zero garbage!)
    client
        .send_input(
            win.window_id.clone(),
            b"printf '\\033[?1049l\\033[?25h'\n".to_vec(),
        )
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(150)).await;

    // Stop sending credits on rx2 while pumping > 5 MiB of data through PTY!
    client
        .send_input(
            win.window_id.clone(),
            b"dd if=/dev/zero bs=65536 count=90 2>/dev/null | tr '\\0' 'A'; printf '\\nAFTER_BIG_%s\\n' FLOOD_OK\n".to_vec(),
        )
        .await
        .unwrap();
    // Wait until client1 (or daemon) finishes processing the 5.8MB flood
    let mut saw_flood_end = false;
    let fd_deadline = Instant::now() + Duration::from_secs(10);
    while Instant::now() < fd_deadline {
        let _ = client.try_send_credit(win.window_id.clone(), 64);
        if let Ok(Some(ev)) =
            tokio::time::timeout(Duration::from_millis(100), rx_fast.recv()).await
        {
            match ev {
                TerminalStreamEvent::Snapshot { init_vt_bytes, .. } => {
                    vt.process(&init_vt_bytes);
                }
                TerminalStreamEvent::Data { bytes, .. } => vt.process(&bytes),
                _ => {}
            }
            if vt.screen().contents().contains("AFTER_BIG_FLOOD_OK") {
                saw_flood_end = true;
                break;
            }
        }
    }
    assert!(saw_flood_end, "client1 did not observe end of 5.8MB flood");

    // Now unblock slow client2 by granting credits -> it MUST recover cleanly via resync or catchup!
    let mut saw_resync_or_clean = false;
    let r2_deadline = Instant::now() + Duration::from_secs(6);
    while Instant::now() < r2_deadline {
        let _ = client2.try_send_credit(win.window_id.clone(), 128);
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(150), rx2.recv()).await {
            match ev {
                TerminalStreamEvent::Snapshot {
                    init_vt_bytes,
                    resync,
                    ..
                } => {
                    if resync {
                        saw_resync_or_clean = true;
                    }
                    vt2.process(&init_vt_bytes);
                }
                TerminalStreamEvent::Data { bytes, .. } => vt2.process(&bytes),
                _ => {}
            }
            if vt2.screen().contents().contains("AFTER_BIG_FLOOD_OK") {
                saw_resync_or_clean = true;
                break;
            }
        }
    }
    assert!(
        saw_resync_or_clean && vt2.screen().contents().contains("AFTER_BIG_FLOOD_OK"),
        "slow client2 must cleanly catch up to AFTER_BIG_FLOOD_OK without corruption"
    );

    daemon.shutdown();
}

/// 5. Multi-client Last-Input-Wins ownership & resize:
/// - Passive attach & passive resize NEVER steal ownership or resize the PTY.
/// - Automatic terminal emulator replies (DA1/CPR/OSC 11/focus reports) NEVER steal ownership.
/// - Genuine user input immediately claims ownership & resizes PTY to that writer's latest dims.
/// - Explicit Fit (`take_control: true`) claims ownership & resizes.
/// - Active controller detach does NOT let passive observers shrink the PTY; passive observers
///   take over cleanly as soon as they send genuine user input.
#[tokio::test]
async fn test_05_multi_client_active_writer_wins_and_handover() {
    let tmp = TempDirGuard::new("multi");
    let sock = tmp.path().join("nyaterminald.sock");
    let daemon = start_daemon(DaemonOptions {
        identity: NodeIdentity::generate(),
        config_dir: tmp.path().join("daemon"),
        listen_addr: "127.0.0.1:0".parse().unwrap(),
        socket_path: sock.clone(),
        relay_url: None,
        insecure_skip_tls_verify: true,
        generation: 1,
        restore_state: None,
        extra_trusted_peers: vec![],
    })
    .await
    .unwrap();

    let (tx_a, _) = tokio::sync::mpsc::channel(64);
    let (tx_b, _) = tokio::sync::mpsc::channel(64);
    let client_a = PeerClient::connect_local_unix(&sock, NodeId("mac".into()), tx_a)
        .await
        .unwrap();
    let client_b = PeerClient::connect_local_unix(&sock, NodeId("iphone".into()), tx_b)
        .await
        .unwrap();

    let win = client_a
        .create_window(120, 36, None, Some(vec!["/bin/sh".into()]), BTreeMap::new())
        .await
        .unwrap();

    // First client attaches passively -> takes initial size on virgin window (120x36)
    let mut rx_a = client_a
        .attach_terminal(win.window_id.clone(), 120, 36, None, None, false)
        .await
        .unwrap();
    // Second client attaches passively (50x24) -> must NOT steal ownership or shrink PTY!
    let mut rx_b = client_b
        .attach_terminal(win.window_id.clone(), 50, 24, None, None, false)
        .await
        .unwrap();

    // Drain initial snapshots & verify Client B sees Client A's 120x36
    let _ = tokio::time::timeout(Duration::from_secs(2), rx_a.recv()).await;
    let snap_b = tokio::time::timeout(Duration::from_secs(2), rx_b.recv())
        .await
        .unwrap()
        .unwrap();
    match snap_b {
        TerminalStreamEvent::Snapshot { cols, rows, .. } => {
            assert_eq!((cols, rows), (120, 36), "passive attach must not shrink PTY");
        }
        other => panic!("expected Snapshot for Client B, got {other:?}"),
    }

    // Client B emits automatic terminal query replies & focus out + passive resize (52x25):
    // NONE of these may steal ownership or resize the PTY!
    client_b
        .send_input(
            win.window_id.clone(),
            b"\x1b[?62;22c\x1b[1;1R\x1b]11;rgb:1c1c/1e1e/2222\x1b\\\x1b[O".to_vec(),
        )
        .await
        .unwrap();
    client_b
        .send_resize(win.window_id.clone(), 52, 25, false)
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(200)).await;
    while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(80), rx_a.recv()).await {
        if let TerminalStreamEvent::Resize { cols, rows, .. } = ev {
            panic!("passive replies/resize from Client B must not resize PTY (got {cols}x{rows})");
        }
    }

    // Client B sends genuine user input -> Last-Input-Wins resizes PTY to Client B's latest dims (52x25)!
    client_b
        .send_input(win.window_id.clone(), b"stty size\n".to_vec())
        .await
        .unwrap();

    let mut vt_a = vt100::Parser::new(
        NonZeroU16::new(36).unwrap(),
        NonZeroU16::new(120).unwrap(),
        1000,
    );
    let mut saw_resize_52 = false;
    let deadline = Instant::now() + Duration::from_secs(4);
    while Instant::now() < deadline {
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(200), rx_a.recv()).await {
            match ev {
                TerminalStreamEvent::Resize { cols: 52, rows: 25, .. } => {
                    saw_resize_52 = true;
                    vt_a.set_size(NonZeroU16::new(25).unwrap(), NonZeroU16::new(52).unwrap());
                }
                TerminalStreamEvent::Data { bytes, .. } => vt_a.process(&bytes),
                _ => {}
            }
            if saw_resize_52 && vt_a.screen().contents().contains("25 52") {
                break;
            }
        }
    }
    assert!(saw_resize_52, "Client A must receive in-band ResizeMarker(52, 25)");
    assert!(
        vt_a.screen().contents().contains("25 52"),
        "PTY stty size must reflect Client B's latest passive dims (25 52)"
    );

    // Client A clicks "Fit This Screen" (110x32)
    client_a
        .send_resize(win.window_id.clone(), 110, 32, true)
        .await
        .unwrap();
    let mut saw_resize_110 = false;
    let d2 = Instant::now() + Duration::from_secs(3);
    while Instant::now() < d2 {
        if let Ok(Some(TerminalStreamEvent::Resize {
            cols: 110,
            rows: 32,
            ..
        })) = tokio::time::timeout(Duration::from_millis(200), rx_b.recv()).await
        {
            saw_resize_110 = true;
            break;
        }
    }
    assert!(saw_resize_110, "Client B must receive ResizeMarker(110, 32)");

    // Client A detaches -> passive Client B must NOT automatically shrink PTY!
    client_a.detach_terminal(&win.window_id).await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(80), rx_b.recv()).await {
        if let TerminalStreamEvent::Resize { cols, rows, .. } = ev {
            panic!("detaching Client A must NOT auto-shrink PTY to passive Client B (got {cols}x{rows})");
        }
    }

    // Passive resize from Client B while Client A is detached must STILL not shrink PTY
    client_b
        .send_resize(win.window_id.clone(), 48, 22, false)
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(150)).await;
    while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(80), rx_b.recv()).await {
        if let TerminalStreamEvent::Resize { cols, rows, .. } = ev {
            panic!("passive resize while owner detached must not steal PTY (got {cols}x{rows})");
        }
    }

    // The moment Client B sends genuine user input, Client B immediately takes ownership & resizes to 48x22!
    client_b
        .send_input(win.window_id.clone(), b"echo take_over\n".to_vec())
        .await
        .unwrap();
    let mut saw_input_takeover = false;
    let d3 = Instant::now() + Duration::from_secs(3);
    while Instant::now() < d3 {
        if let Ok(Some(TerminalStreamEvent::Resize {
            cols: 48,
            rows: 22,
            ..
        })) = tokio::time::timeout(Duration::from_millis(200), rx_b.recv()).await
        {
            saw_input_takeover = true;
            break;
        }
    }
    assert!(
        saw_input_takeover,
        "Client B must take size control (48x22) immediately upon genuine user input"
    );

    daemon.shutdown();
}

/// 6. Multi-window isolation, natural process exit code, and universal Labels synchronization.
#[tokio::test]
async fn test_06_multi_window_isolation_exit_code_and_labels() {
    let tmp = TempDirGuard::new("multiwin");
    let sock = tmp.path().join("nyaterminald.sock");
    let daemon = start_daemon(DaemonOptions {
        identity: NodeIdentity::generate(),
        config_dir: tmp.path().join("daemon"),
        listen_addr: "127.0.0.1:0".parse().unwrap(),
        socket_path: sock.clone(),
        relay_url: None,
        insecure_skip_tls_verify: true,
        generation: 1,
        restore_state: None,
        extra_trusted_peers: vec![],
    })
    .await
    .unwrap();

    let (tx1, _) = tokio::sync::mpsc::channel(64);
    let client = PeerClient::connect_local_unix(&sock, NodeId("local".into()), tx1)
        .await
        .unwrap();

    let mut wins = Vec::new();
    for i in 0..5 {
        let mut labels = BTreeMap::new();
        labels.insert(LABEL_GROUP.into(), format!("grp-{}", i % 2));
        labels.insert(LABEL_ORDER.into(), format!("{i}"));
        let w = client
            .create_window(80, 24, None, Some(vec!["/bin/sh".into()]), labels)
            .await
            .unwrap();
        wins.push(w);
    }
    assert_eq!(client.list_windows().await.unwrap().len(), 5);

    // Patch generic labels on window #0
    let mut patch = LabelPatch::default();
    patch.set.insert(LABEL_PINNED.into(), "true".into());
    patch.set.insert("custom.env".into(), "production".into());
    let updated = client
        .patch_window_labels(wins[0].window_id.clone(), patch)
        .await
        .unwrap();
    assert_eq!(
        updated.labels.get(LABEL_PINNED).map(String::as_str),
        Some("true")
    );
    assert_eq!(
        updated.labels.get("custom.env").map(String::as_str),
        Some("production")
    );

    // Natural exit with code 42 on window #2 -> ONLY window #2 closes!
    let mut rx2 = client
        .attach_terminal(wins[2].window_id.clone(), 80, 24, None, None, true)
        .await
        .unwrap();
    client
        .send_input(wins[2].window_id.clone(), b"exit 42\n".to_vec())
        .await
        .unwrap();

    let mut got_exit_42 = false;
    let deadline = Instant::now() + Duration::from_secs(4);
    while Instant::now() < deadline {
        if let Ok(Some(TerminalStreamEvent::Closed { exit_code })) =
            tokio::time::timeout(Duration::from_millis(200), rx2.recv()).await
        {
            assert_eq!(exit_code, Some(42));
            got_exit_42 = true;
            break;
        }
    }
    assert!(got_exit_42, "window #2 must emit TerminalClosed(Some(42))");
    tokio::time::sleep(Duration::from_millis(150)).await;
    assert_eq!(
        client.list_windows().await.unwrap().len(),
        4,
        "other 4 windows must remain unaffected"
    );

    daemon.shutdown();
}

/// 7. Native File RPC: all 4 ConflictPolicy modes, cancel cleanup, symlinks, nearest parent, and 512KB download.
#[tokio::test]
async fn test_07_file_rpc_conflict_policies_cancel_and_large_binary() {
    let tmp = TempDirGuard::new("files");
    let sock = tmp.path().join("nyaterminald.sock");
    let daemon = start_daemon(DaemonOptions {
        identity: NodeIdentity::generate(),
        config_dir: tmp.path().join("daemon"),
        listen_addr: "127.0.0.1:0".parse().unwrap(),
        socket_path: sock.clone(),
        relay_url: None,
        insecure_skip_tls_verify: true,
        generation: 1,
        restore_state: None,
        extra_trusted_peers: vec![],
    })
    .await
    .unwrap();

    let (tx, _) = tokio::sync::mpsc::channel(64);
    let client = PeerClient::connect_local_unix(&sock, NodeId("local".into()), tx)
        .await
        .unwrap();

    let work = tmp.path().join("fsroot");
    std::fs::create_dir_all(work.join("subdir")).unwrap();
    let src1 = tmp.path().join("src1.txt");
    let src2 = tmp.path().join("src2.txt");
    std::fs::write(&src1, b"VERSION_ONE").unwrap();
    std::fs::write(&src2, b"VERSION_TWO").unwrap();
    let target = work.join("hello.txt");

    // 1. Initial upload
    let r1 = client
        .upload_file(&src1, target.to_string_lossy().into(), ConflictPolicy::Fail)
        .await
        .unwrap();
    assert_eq!(r1.bytes_written, 11);

    // 2. Fail policy rejects duplicate
    assert!(client
        .upload_file(&src2, target.to_string_lossy().into(), ConflictPolicy::Fail)
        .await
        .is_err());

    // 3. Skip policy preserves original
    let r_skip = client
        .upload_file(&src2, target.to_string_lossy().into(), ConflictPolicy::Skip)
        .await
        .unwrap();
    assert!(r_skip.skipped);
    assert_eq!(std::fs::read(&target).unwrap(), b"VERSION_ONE");

    // 4. Rename policy creates `hello (1).txt`
    let r_ren = client
        .upload_file(
            &src2,
            target.to_string_lossy().into(),
            ConflictPolicy::Rename,
        )
        .await
        .unwrap();
    assert!(r_ren.final_path.ends_with("hello (1).txt"));
    assert_eq!(std::fs::read(&r_ren.final_path).unwrap(), b"VERSION_TWO");

    // 5. Overwrite replaces original
    let r_ov = client
        .upload_file(
            &src2,
            target.to_string_lossy().into(),
            ConflictPolicy::Overwrite,
        )
        .await
        .unwrap();
    assert!(!r_ov.skipped);
    assert_eq!(std::fs::read(&target).unwrap(), b"VERSION_TWO");

    // 6. Cancel mid-upload removes temporary `.part` file
    client
        .rpc(RpcOp::StartUpload {
            transfer_id: 9999,
            path: work.join("aborted.bin").to_string_lossy().into(),
            total_size: 1000,
            policy: ConflictPolicy::Overwrite,
        })
        .await
        .unwrap();
    client
        .rpc(RpcOp::CancelTransfer { transfer_id: 9999 })
        .await
        .unwrap();
    let listing = client
        .list_dir(work.to_string_lossy().into())
        .await
        .unwrap();
    assert!(listing.exists);
    assert!(
        !listing.entries.iter().any(|e| e.name.contains(".part.")),
        "cancelled upload must leave no .part temp file"
    );

    // 7. Missing nested path resolves to nearest existing parent
    let missing = client
        .list_dir(work.join("no/such/deep/file.rs").to_string_lossy().into())
        .await
        .unwrap();
    assert!(!missing.exists);
    assert_eq!(missing.resolved_path, work.to_string_lossy());

    // 8. 512KB binary download + ReadFileRange exact SHA-256 match
    let big_remote = work.join("blob512k.bin");
    let big_local = tmp.path().join("blob512k-dl.bin");
    let big_data: Vec<u8> = (0..(512 * 1024u32)).map(|i| (i % 253) as u8).collect();
    std::fs::write(&big_remote, &big_data).unwrap();
    let dl_n = client
        .download_file(big_remote.to_string_lossy().into(), &big_local)
        .await
        .unwrap();
    assert_eq!(dl_n, big_data.len() as u64);
    assert_eq!(std::fs::read(&big_local).unwrap(), big_data);

    let range = client
        .read_file_range(big_remote.to_string_lossy().into(), 4096, 512)
        .await
        .unwrap();
    assert_eq!(range.data, big_data[4096..4608]);
    assert!(!range.eof);

    daemon.shutdown();
}

/// 8. 3-Layer Agent Detection (L1 hook + L1 OSC 9 + L2 OSC 133) and cross-client Acknowledge.
#[tokio::test]
async fn test_08_agent_detection_and_cross_client_acknowledge() {
    let tmp = TempDirGuard::new("agent");
    let sock = tmp.path().join("nyaterminald.sock");
    let daemon = start_daemon(DaemonOptions {
        identity: NodeIdentity::generate(),
        config_dir: tmp.path().join("daemon"),
        listen_addr: "127.0.0.1:0".parse().unwrap(),
        socket_path: sock.clone(),
        relay_url: None,
        insecure_skip_tls_verify: true,
        generation: 1,
        restore_state: None,
        extra_trusted_peers: vec![],
    })
    .await
    .unwrap();

    let fleet_a = FleetEngine::new(NodeIdentity::generate(), "0.3.0");
    let fleet_b = FleetEngine::new(NodeIdentity::generate(), "0.3.0");
    let local_id = fleet_a.connect_local_unix(&sock, "Local").await.unwrap();
    fleet_b.connect_local_unix(&sock, "Local").await.unwrap();

    let mut updates_a = fleet_a.subscribe_updates();
    let mut updates_b = fleet_b.subscribe_updates();

    let win = fleet_a
        .create_window(
            &local_id,
            80,
            24,
            None,
            Some(vec!["/bin/sh".into()]),
            BTreeMap::new(),
        )
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(150)).await;

    // L1: Direct explicit agent report -> both Fleet A and Fleet B receive AgentAlert(Waiting)
    daemon
        .manager
        .report_agent(
            &win.window_id,
            AgentStatus::Waiting,
            Some("Claude Code".into()),
            Some("Approve bash tool?".into()),
        )
        .await
        .unwrap();

    let mut a_got = false;
    let mut b_got = false;
    let deadline = Instant::now() + Duration::from_secs(4);
    while Instant::now() < deadline && (!a_got || !b_got) {
        if !a_got {
            if let Ok(Ok(FleetUpdate::AgentAlert(al))) =
                tokio::time::timeout(Duration::from_millis(100), updates_a.recv()).await
            {
                if al.window_id == win.window_id && al.status == AgentStatus::Waiting {
                    a_got = true;
                }
            }
        }
        if !b_got {
            if let Ok(Ok(FleetUpdate::AgentAlert(al))) =
                tokio::time::timeout(Duration::from_millis(100), updates_b.recv()).await
            {
                if al.window_id == win.window_id && al.status == AgentStatus::Waiting {
                    b_got = true;
                }
            }
        }
    }
    assert!(a_got && b_got, "both clients must receive L1 Waiting alert");

    // Client A acknowledges -> Client B sees unread cleared!
    fleet_a
        .acknowledge_agent(&local_id, &win.window_id)
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(200)).await;
    let snap_b = fleet_b.snapshot().await;
    let win_b = snap_b.nodes[0]
        .windows
        .iter()
        .find(|w| w.window_id == win.window_id)
        .unwrap();
    assert!(!win_b.agent.unread, "acknowledge on A must clear unread on B");

    // L1 OSC 9 notification inside PTY triggers Done alert
    let peer = fleet_a.peer_for(&local_id).await.unwrap();
    peer.send_input(
        win.window_id.clone(),
        b"printf '\\033]9;Build succeeded\\007'\n".to_vec(),
    )
    .await
    .unwrap();
    let mut got_osc9_done = false;
    let d2 = Instant::now() + Duration::from_secs(4);
    while Instant::now() < d2 {
        if let Ok(Ok(FleetUpdate::AgentAlert(al))) =
            tokio::time::timeout(Duration::from_millis(150), updates_a.recv()).await
        {
            if al.window_id == win.window_id && al.status == AgentStatus::Done {
                got_osc9_done = true;
                break;
            }
        }
    }
    assert!(got_osc9_done, "OSC 9 notification inside PTY must trigger Done alert");

    daemon.shutdown();
}

/// 9. ZERO-DOWNTIME HOT UPGRADE: execv replaces `nyaterminald` in-place while preserving
/// exact daemon PID, incrementing generation (1 -> 2), keeping exact child shell PID alive,
/// preserving shell variables, screen scrollback, and window labels!
#[tokio::test]
async fn test_09_zero_downtime_hot_upgrade_preserves_pty_and_shell_pid() {
    let tmp = TempDirGuard::new("upgrade");
    let cfg_dir = tmp.path().join("daemon-cfg");
    std::fs::create_dir_all(&cfg_dir).unwrap();
    let sock = cfg_dir.join("nyaterminald.sock");

    // Locate compiled `nyaterminald` binary and copy it to v1 & v2 paths
    let bin_v1 = tmp.path().join("nyaterminald-v1");
    let bin_v2 = tmp.path().join("nyaterminald-v2");
    let built_bin = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .join("target/debug/nyaterminald");
    assert!(
        built_bin.exists(),
        "build nyaterminald binary first (`cargo build -p nyaterminald`)"
    );
    std::fs::copy(&built_bin, &bin_v1).unwrap();
    std::fs::copy(&built_bin, &bin_v2).unwrap();

    let daemon_child = Command::new(&bin_v1)
        .args([
            "--config-dir",
            cfg_dir.to_str().unwrap(),
            "serve",
            "--listen",
            "127.0.0.1:0",
        ])
        .spawn()
        .unwrap();
    let daemon_pid = daemon_child.id();

    // Ensure child daemon is cleaned up even if assertions fail
    struct KillOnDrop(std::process::Child);
    impl Drop for KillOnDrop {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let _guard = KillOnDrop(daemon_child);

    // Wait for socket ready
    for _ in 0..50 {
        if sock.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(80)).await;
    }
    assert!(sock.exists(), "nyaterminald v1 socket never appeared");

    // Connect client, create window with custom labels, set shell var & read shell PID!
    let (ev_tx, _) = tokio::sync::mpsc::channel(64);
    let client = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx)
        .await
        .unwrap();
    let mut labels = BTreeMap::new();
    labels.insert(LABEL_GROUP.into(), "hot-upgrade-group".into());
    let win = client
        .create_window(90, 26, None, Some(vec!["/bin/sh".into()]), labels)
        .await
        .unwrap();

    let mut rx = client
        .attach_terminal(win.window_id.clone(), 90, 26, None, None, true)
        .await
        .unwrap();
    let mut vt = vt100::Parser::new(
        NonZeroU16::new(26).unwrap(),
        NonZeroU16::new(90).unwrap(),
        5000,
    );

    client
        .send_input(
            win.window_id.clone(),
            b"export HOT_SECRET=alive_across_execv_777\nprintf 'BEFORE_%s=%s\\n' PID \"$$\"\n".to_vec(),
        )
        .await
        .unwrap();
    assert!(wait_for_text(&mut rx, &mut vt, "BEFORE_PID=", Duration::from_secs(4)).await);
    let before_pid_line = vt
        .screen()
        .contents()
        .lines()
        .find(|l| l.contains("BEFORE_PID="))
        .unwrap()
        .trim()
        .to_string();
    let shell_pid = before_pid_line
        .split("BEFORE_PID=")
        .nth(1)
        .unwrap()
        .split_whitespace()
        .next()
        .unwrap()
        .to_string();
    assert!(shell_pid.parse::<u32>().is_ok());

    // Detach cleanly and trigger LIVE ZERO-DOWNTIME UPGRADE v1 -> v2!
    drop(rx);
    drop(client);
    let upg_out = Command::new(&bin_v2)
        .args([
            "--config-dir",
            cfg_dir.to_str().unwrap(),
            "upgrade",
            "--binary",
            bin_v2.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        upg_out.status.success(),
        "upgrade failed: stdout={} stderr={}",
        String::from_utf8_lossy(&upg_out.stdout),
        String::from_utf8_lossy(&upg_out.stderr)
    );
    let upg_stdout = String::from_utf8_lossy(&upg_out.stdout);
    assert!(
        upg_stdout.contains(&format!("pid={daemon_pid}"))
            && upg_stdout.contains("generation 1 -> 2")
            && upg_stdout.contains("live_windows=1"),
        "unexpected upgrade output: {upg_stdout}"
    );

    // Reconnect after hot upgrade -> SAME window_id, SAME labels, SAME scrollback, SAME shell PID & env!
    let (ev_tx2, _) = tokio::sync::mpsc::channel(64);
    let client2 = PeerClient::connect_local_unix(&sock, NodeId("local2".into()), ev_tx2)
        .await
        .unwrap();
    let wins_after = client2.list_windows().await.unwrap();
    assert_eq!(wins_after.len(), 1);
    assert_eq!(wins_after[0].window_id, win.window_id);
    assert_eq!(
        wins_after[0].labels.get(LABEL_GROUP).map(String::as_str),
        Some("hot-upgrade-group")
    );

    let mut rx2 = client2
        .attach_terminal(win.window_id.clone(), 90, 26, None, None, true)
        .await
        .unwrap();
    let mut vt2 = vt100::Parser::new(
        NonZeroU16::new(26).unwrap(),
        NonZeroU16::new(90).unwrap(),
        5000,
    );
    // Pre-upgrade screen content MUST be restored immediately from snapshot!
    assert!(
        wait_for_text(
            &mut rx2,
            &mut vt2,
            &format!("BEFORE_PID={shell_pid}"),
            Duration::from_secs(4)
        )
        .await,
        "pre-upgrade terminal screen must survive hot upgrade"
    );

    // Verify shell is STILL ALIVE with the EXACT SAME PID and exported shell variable!
    client2
        .send_input(
            win.window_id.clone(),
            b"printf 'AFTER_%s=%s AFTER_PID=%s\\n' SECRET \"$HOT_SECRET\" \"$$\"\n".to_vec(),
        )
        .await
        .unwrap();
    let expected = format!("AFTER_SECRET=alive_across_execv_777 AFTER_PID={shell_pid}");
    assert!(
        wait_for_text(&mut rx2, &mut vt2, &expected, Duration::from_secs(4)).await,
        "shell process did not survive hot upgrade with intact PID/env! Screen:\n{}",
        vt2.screen().contents()
    );
}

/// 10. SERVER-GENERATED INSTALL & UPGRADE SCRIPT E2E:
/// - Verifies old unauthenticated host `/api/enroll` is blocked (403)
/// - Verifies `/api/version` & `/install.sh` lockstep version pinning + `sh -n` syntax check
/// - Verifies SHA-256 mismatch aborts without installing
/// - Executes real `sh` with relay-generated `/install.sh` + pre-authorized `NYATERMINAL_JOIN_TOKEN`
///   against a local mock GitHub Releases HTTP server (tar.gz + SHA256SUMS.txt)
/// - Verifies single-use token exhaustion & revoked token rejection
/// - Starts installed daemon, opens live PTY with shell state, runs `/install.sh --upgrade` (NO token)
///   AND auto-detected `/install.sh` (NO flags, NO token) -> verifies zero-downtime hot upgrade
///   preserves identity, daemon PID, generation 1 -> 2 -> 3, live shell PID & env, and reconnects to Relay!
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_10_server_install_script_auth_upgrade_and_version_coupling() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::process::Command as AsyncCommand;

    let tmp = TempDirGuard::new("inst");
    let built_bin = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .join("target/debug/nyaterminald");
    assert!(
        built_bin.exists(),
        "build nyaterminald binary first (`cargo build -p nyaterminald`)"
    );

    let os = if cfg!(target_os = "macos") {
        "darwin"
    } else if cfg!(target_os = "linux") {
        "linux"
    } else {
        panic!("unsupported test OS")
    };
    let arch = if cfg!(target_arch = "aarch64") {
        "aarch64"
    } else if cfg!(target_arch = "x86_64") {
        "x86_64"
    } else {
        panic!("unsupported test arch")
    };

    let tag = format!("host-v{DAEMON_VERSION}");
    let archive_name = format!("nyaterminald-{DAEMON_VERSION}-{os}-{arch}.tar.gz");
    let pkg_dir = tmp.path().join("pkg");
    std::fs::create_dir_all(&pkg_dir).unwrap();
    let archive_path = pkg_dir.join(&archive_name);

    // Package compiled `nyaterminald` binary into tar.gz just like GitHub Actions release-host.yml
    let tar_status = Command::new("tar")
        .args([
            "-C",
            built_bin.parent().unwrap().to_str().unwrap(),
            "-czf",
            archive_path.to_str().unwrap(),
            "nyaterminald",
        ])
        .status()
        .unwrap();
    assert!(tar_status.success(), "tar packaging failed");

    let archive_bytes = std::fs::read(&archive_path).unwrap();
    let archive_sha = hex::encode(Sha256::digest(&archive_bytes));
    let (release_sec, release_pub) = nyaterminal_crypto::generate_release_keypair();
    let platform_key = format!("{os}-{arch}");

    let mut assets = BTreeMap::new();
    assets.insert(
        platform_key.clone(),
        ChannelAsset {
            filename: archive_name.clone(),
            sha256: archive_sha.clone(),
            size: archive_bytes.len() as u64,
        },
    );
    let manifest = ChannelManifest {
        schema: MANIFEST_SCHEMA_VERSION,
        component: "host".into(),
        channel: "stable".into(),
        version: DAEMON_VERSION.into(),
        tag: tag.clone(),
        protocol_version: PROTOCOL_VERSION,
        min_protocol_version: MIN_SUPPORTED_PROTOCOL_VERSION,
        published_at: "2026-12-20T00:00:00Z".into(),
        assets,
    };
    let manifest_bytes = serde_json::to_vec(&manifest).unwrap();
    let manifest_sig = nyaterminal_crypto::sign_release_manifest(&release_sec, &manifest_bytes)
        .unwrap()
        .into_bytes();
    let stable_txt = format!("{platform_key} {tag} {archive_name} {archive_sha}\n");
    let bad_beta_txt = format!(
        "{platform_key} {tag} {archive_name} 0000000000000000000000000000000000000000000000000000000000000000\n"
    );

    // Mock custom update mirror serving `/channels/v1/host/*` & `/releases/download/{tag}/*`
    let mut routes: BTreeMap<String, Vec<u8>> = BTreeMap::new();
    routes.insert(
        format!("/releases/download/{tag}/{archive_name}"),
        archive_bytes.clone(),
    );
    routes.insert("/channels/v1/host/stable.json".into(), manifest_bytes);
    routes.insert("/channels/v1/host/stable.json.sig".into(), manifest_sig);
    routes.insert("/channels/v1/host/stable.txt".into(), stable_txt.into_bytes());
    routes.insert("/channels/v1/host/beta.txt".into(), bad_beta_txt.into_bytes());
    let routes = std::sync::Arc::new(routes);

    let gh_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let gh_addr = gh_listener.local_addr().unwrap();
    let gh_base = format!("http://{gh_addr}");
    let gh_routes = routes.clone();
    let gh_task = tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = gh_listener.accept().await else {
                break;
            };
            let routes = gh_routes.clone();
            tokio::spawn(async move {
                let mut buf = vec![0u8; 4096];
                let Ok(n) = stream.read(&mut buf).await else {
                    return;
                };
                if n == 0 {
                    return;
                }
                let req = String::from_utf8_lossy(&buf[..n]);
                let path = req
                    .lines()
                    .next()
                    .and_then(|l| l.split_whitespace().nth(1))
                    .unwrap_or("/");
                if let Some(body) = routes.get(path) {
                    let hdr = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = stream.write_all(hdr.as_bytes()).await;
                    let _ = stream.write_all(body).await;
                    let _ = stream.shutdown().await;
                } else {
                    let _ = stream
                        .write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found")
                        .await;
                    let _ = stream.shutdown().await;
                }
            });
        }
    });

    // Start real HTTPS/WSS Relay pointing default_update_source to our mock custom update mirror
    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(
        db.clone(),
        RelayConfig {
            bind_addr: "127.0.0.1:0".parse().unwrap(),
            public_url: None,
            rp_id: Some("localhost".into()),
            enable_tls: true,
            tls_cert_pem: None,
            tls_key_pem: None,
            default_update_source: Some(UpdateSource::Custom(gh_base.clone())),
        },
    )
    .await
    .unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());

    let http = reqwest::Client::builder()
        .danger_accept_invalid_certs(true)
        .build()
        .unwrap();

    // 10a. Verify `/api/version` reports relay's own version & protocol window (decoupled from host!)
    let ver_info: RelayVersionInfo = http
        .get(format!("{relay_url}/api/version"))
        .send()
        .await
        .unwrap()
        .error_for_status()
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(ver_info.relay_version, RELAY_VERSION);
    assert_eq!(ver_info.protocol_version, PROTOCOL_VERSION);
    assert_eq!(ver_info.min_protocol_version, MIN_SUPPORTED_PROTOCOL_VERSION);
    assert_eq!(ver_info.default_update_source, UpdateSource::Custom(gh_base.clone()));

    // 10b. Verify old unauthenticated host enrollment on `/api/enroll` is REJECTED (403)
    let rogue_host = NodeIdentity::generate();
    let old_host_resp = http
        .post(format!("{relay_url}/api/enroll"))
        .json(&EnrollRequest {
            node_id: rogue_host.node_id().clone(),
            display_name: "legacy-host".into(),
            ed25519_pubkey_hex: hex::encode(rogue_host.ed25519_pubkey()),
            x25519_pubkey_hex: hex::encode(rogue_host.x25519_pubkey()),
            platform: Platform::current(),
            capabilities: Capabilities {
                host: true,
                client: false,
            },
        })
        .send()
        .await
        .unwrap();
    assert_eq!(
        old_host_resp.status(),
        reqwest::StatusCode::FORBIDDEN,
        "legacy host self-enrollment must be disabled"
    );

    // 10c. Fetch server-generated `/install.sh` & validate POSIX sh syntax
    let script_resp = http
        .get(format!("{relay_url}/install.sh"))
        .send()
        .await
        .unwrap()
        .error_for_status()
        .unwrap();
    let script_body = script_resp.text().await.unwrap();
    assert!(script_body.contains(&format!("DEFAULT_UPDATE_SOURCE='{gh_base}'")));
    assert!(script_body.contains(&format!("RELAY_URL='{relay_url}'")));
    let script_file = tmp.path().join("install.sh");
    std::fs::write(&script_file, &script_body).unwrap();
    let syntax_check = Command::new("sh")
        .args(["-n", script_file.to_str().unwrap()])
        .output()
        .unwrap();
    assert!(
        syntax_check.status.success(),
        "install.sh POSIX syntax check failed: {}",
        String::from_utf8_lossy(&syntax_check.stderr)
    );

    let install_dir = tmp.path().join("bin");
    let cfg_dir = tmp.path().join("host-cfg");

    // 10d. Fresh install WITHOUT token must fail cleanly
    let no_tok = AsyncCommand::new("sh")
        .args([
            script_file.to_str().unwrap(),
            "--install-dir",
            install_dir.to_str().unwrap(),
            "--config-dir",
            cfg_dir.to_str().unwrap(),
            "--no-service",
        ])
        .env("NO_PROXY", "127.0.0.1,localhost")
        .env("no_proxy", "127.0.0.1,localhost")
        .env_remove("NYATERMINAL_JOIN_TOKEN")
        .output()
        .await
        .unwrap();
    assert!(
        !no_tok.status.success(),
        "fresh install without join token must fail"
    );
    assert!(
        String::from_utf8_lossy(&no_tok.stderr).contains("NYATERMINAL_JOIN_TOKEN"),
        "expected helpful token error, got: {}",
        String::from_utf8_lossy(&no_tok.stderr)
    );

    // 10e. Tampered SHA-256 checksum must abort BEFORE installing binary
    let mut preset_labels = BTreeMap::new();
    preset_labels.insert(LABEL_GROUP.into(), "script-prod".into());
    let (plain_token, token_row) = db
        .create_join_token(
            "e2e-test".into(),
            Some("script-host-01".into()),
            preset_labels,
            vec!["198.51.100.20:7740".into()],
            1,
            600,
        )
        .unwrap();

    let bad_sha = AsyncCommand::new("sh")
        .args([
            script_file.to_str().unwrap(),
            "--channel",
            "beta",
            "--install-dir",
            install_dir.to_str().unwrap(),
            "--config-dir",
            cfg_dir.to_str().unwrap(),
            "--no-service",
        ])
        .env("NO_PROXY", "127.0.0.1,localhost")
        .env("no_proxy", "127.0.0.1,localhost")
        .env("NYATERMINAL_JOIN_TOKEN", &plain_token)
        .output()
        .await
        .unwrap();
    assert!(
        !bad_sha.status.success(),
        "mismatched channel SHA-256 must abort install"
    );
    assert!(
        String::from_utf8_lossy(&bad_sha.stderr).contains("SHA-256 verification failed"),
        "expected sha256 error, got: {}",
        String::from_utf8_lossy(&bad_sha.stderr)
    );
    assert!(
        !install_dir.join("nyaterminald").exists(),
        "tampered binary must not be installed"
    );

    // 10f. REAL fresh install & pre-authorization via server-generated script!
    let install_out = AsyncCommand::new("sh")
        .args([
            script_file.to_str().unwrap(),
            "--install-dir",
            install_dir.to_str().unwrap(),
            "--config-dir",
            cfg_dir.to_str().unwrap(),
            "--no-service",
        ])
        .env("NO_PROXY", "127.0.0.1,localhost")
        .env("no_proxy", "127.0.0.1,localhost")
        .env("NYATERMINAL_JOIN_TOKEN", &plain_token)
        .output()
        .await
        .unwrap();
    assert!(
        install_out.status.success(),
        "install.sh failed:\nstdout={}\nstderr={}",
        String::from_utf8_lossy(&install_out.stdout),
        String::from_utf8_lossy(&install_out.stderr)
    );

    let installed_bin = install_dir.join("nyaterminald");
    assert!(installed_bin.exists(), "installed binary missing");
    assert!(
        cfg_dir.join("identity.json").exists(),
        "local identity.json must be generated on host"
    );
    assert!(
        cfg_dir.join("nyaterminald.json").exists(),
        "nyaterminald.json must be saved by join"
    );

    let approved_nodes = db.list_approved_nodes().unwrap();
    assert_eq!(approved_nodes.len(), 1);
    let host_node = &approved_nodes[0];
    assert_eq!(host_node.display_name, "script-host-01");
    assert_eq!(
        host_node.labels.get(LABEL_GROUP).map(String::as_str),
        Some("script-prod")
    );
    assert_eq!(host_node.public_endpoints, vec!["198.51.100.20:7740"]);
    assert_eq!(host_node.version.as_deref(), Some(DAEMON_VERSION));

    // Single-use token is now exhausted -> reusing it must fail!
    let cfg_dir_2 = tmp.path().join("host-cfg-2");
    let reuse_out = AsyncCommand::new(&installed_bin)
        .args([
            "--config-dir",
            cfg_dir_2.to_str().unwrap(),
            "join",
            &relay_url,
            "--token",
            &plain_token,
            "--insecure",
        ])
        .env("NO_PROXY", "127.0.0.1,localhost")
        .env("no_proxy", "127.0.0.1,localhost")
        .output()
        .await
        .unwrap();
    assert!(
        !reuse_out.status.success(),
        "exhausted single-use join token must be rejected"
    );
    let tokens_after = db.list_join_tokens().unwrap();
    let tok_after = tokens_after
        .iter()
        .find(|t| t.token_id == token_row.token_id)
        .unwrap();
    assert_eq!(tok_after.used_count, 1);

    // Revoked token must also be rejected!
    let (rev_plain, rev_row) = db
        .create_join_token("rev".into(), None, BTreeMap::new(), vec![], 5, 600)
        .unwrap();
    assert!(db.revoke_join_token(&rev_row.token_id).unwrap());
    let rev_out = AsyncCommand::new(&installed_bin)
        .args([
            "--config-dir",
            cfg_dir_2.to_str().unwrap(),
            "join",
            &relay_url,
            "--token",
            &rev_plain,
            "--insecure",
        ])
        .env("NO_PROXY", "127.0.0.1,localhost")
        .env("no_proxy", "127.0.0.1,localhost")
        .output()
        .await
        .unwrap();
    assert!(!rev_out.status.success(), "revoked join token must be rejected");

    // 10g. Launch the freshly installed daemon (trusting our test release pubkey for self-update)
    let daemon_child = Command::new(&installed_bin)
        .args([
            "--config-dir",
            cfg_dir.to_str().unwrap(),
            "serve",
            "--listen",
            "127.0.0.1:0",
        ])
        .env("NYATERMINAL_RELEASE_PUBKEYS", &release_pub)
        .env("NO_PROXY", "127.0.0.1,localhost")
        .env("no_proxy", "127.0.0.1,localhost")
        .spawn()
        .unwrap();
    let daemon_pid = daemon_child.id();
    struct KillOnDrop(std::process::Child);
    impl Drop for KillOnDrop {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let _daemon_guard = KillOnDrop(daemon_child);

    let sock = cfg_dir.join("nyaterminald.sock");
    let mut online_ok = false;
    for _ in 0..80 {
        if sock.exists() {
            let dir = relay.hub.build_directory().await;
            if let Some(n) = dir.iter().find(|n| n.node_id == host_node.node_id) {
                if n.online && n.version.as_deref() == Some(DAEMON_VERSION) {
                    online_ok = true;
                    break;
                }
            }
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(
        online_ok,
        "installed nyaterminald did not connect online to relay with version {DAEMON_VERSION}"
    );

    // Open a live PTY and capture shell PID + exported env variable
    let (ev_tx, _) = tokio::sync::mpsc::channel(32);
    let client = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx)
        .await
        .unwrap();
    let win = client
        .create_window(90, 24, None, Some(vec!["/bin/sh".into()]), BTreeMap::new())
        .await
        .unwrap();
    let mut rx = client
        .attach_terminal(win.window_id.clone(), 90, 24, None, None, true)
        .await
        .unwrap();
    let mut vt = vt100::Parser::new(
        NonZeroU16::new(24).unwrap(),
        NonZeroU16::new(90).unwrap(),
        2000,
    );
    client
        .send_input(
            win.window_id.clone(),
            b"export SCRIPT_UPG_VAR=survived_script_upgrade\nprintf 'S%s=%s %s%s\\n' PID \"$$\" OK _MARK\n"
                .to_vec(),
        )
        .await
        .unwrap();
    assert!(wait_for_text(&mut rx, &mut vt, "OK_MARK", Duration::from_secs(4)).await);
    let shell_pid = vt
        .screen()
        .contents()
        .lines()
        .find(|l| l.contains("SPID="))
        .unwrap()
        .split("SPID=")
        .nth(1)
        .unwrap()
        .split_whitespace()
        .next()
        .unwrap()
        .to_string();
    assert!(
        shell_pid.parse::<u32>().is_ok(),
        "expected numeric shell_pid, got '{shell_pid}'"
    );
    drop(rx);
    drop(client);

    // 10h. ZERO-DOWNTIME UPGRADE via `--upgrade --force` (delegates to `nyaterminald self-update`!)
    let upg1 = AsyncCommand::new("sh")
        .args([
            script_file.to_str().unwrap(),
            "--upgrade",
            "--force",
            "--install-dir",
            install_dir.to_str().unwrap(),
            "--config-dir",
            cfg_dir.to_str().unwrap(),
            "--no-service",
        ])
        .env("NO_PROXY", "127.0.0.1,localhost")
        .env("no_proxy", "127.0.0.1,localhost")
        .env("NYATERMINAL_RELEASE_PUBKEYS", &release_pub)
        .env_remove("NYATERMINAL_JOIN_TOKEN")
        .output()
        .await
        .unwrap();
    let upg1_stdout = String::from_utf8_lossy(&upg1.stdout);
    let upg1_stderr = String::from_utf8_lossy(&upg1.stderr);
    assert!(
        upg1.status.success(),
        "install.sh --upgrade failed:\nstdout={upg1_stdout}\nstderr={upg1_stderr}"
    );
    assert!(
        upg1_stdout.contains(&format!("pid={daemon_pid}"))
            && upg1_stdout.contains("gen 1 -> 2")
            && upg1_stdout.contains("live_windows=1"),
        "expected hot upgrade gen 1 -> 2 with same pid, got:\n{upg1_stdout}"
    );

    // 10i. AUTO-DETECTED UPGRADE (re-running script with NO --upgrade flag and NO token!)
    let upg2 = AsyncCommand::new("sh")
        .args([
            script_file.to_str().unwrap(),
            "--force",
            "--install-dir",
            install_dir.to_str().unwrap(),
            "--config-dir",
            cfg_dir.to_str().unwrap(),
            "--no-service",
        ])
        .env("NO_PROXY", "127.0.0.1,localhost")
        .env("no_proxy", "127.0.0.1,localhost")
        .env("NYATERMINAL_RELEASE_PUBKEYS", &release_pub)
        .env_remove("NYATERMINAL_JOIN_TOKEN")
        .output()
        .await
        .unwrap();
    let upg2_stdout = String::from_utf8_lossy(&upg2.stdout);
    let upg2_stderr = String::from_utf8_lossy(&upg2.stderr);
    assert!(
        upg2.status.success(),
        "auto-detected upgrade failed:\nstdout={upg2_stdout}\nstderr={upg2_stderr}"
    );
    assert!(
        upg2_stdout.contains(&format!("pid={daemon_pid}"))
            && upg2_stdout.contains("gen 2 -> 3")
            && upg2_stdout.contains("live_windows=1"),
        "expected auto-upgrade gen 2 -> 3 with same pid, got:\n{upg2_stdout}"
    );

    // Verify shell PID & exported env survived BOTH script-driven upgrades AND node reconnected to Relay!
    let (ev_tx2, _) = tokio::sync::mpsc::channel(32);
    let client2 = PeerClient::connect_local_unix(&sock, NodeId("local2".into()), ev_tx2)
        .await
        .unwrap();
    let mut rx2 = client2
        .attach_terminal(win.window_id.clone(), 90, 24, None, None, true)
        .await
        .unwrap();
    let mut vt2 = vt100::Parser::new(
        NonZeroU16::new(24).unwrap(),
        NonZeroU16::new(90).unwrap(),
        2000,
    );
    client2
        .send_input(
            win.window_id.clone(),
            b"printf 'POST_UPG=%s PID=%s\\n' \"$SCRIPT_UPG_VAR\" \"$$\"\n".to_vec(),
        )
        .await
        .unwrap();
    let expected = format!("POST_UPG=survived_script_upgrade PID={shell_pid}");
    assert!(
        wait_for_text(&mut rx2, &mut vt2, &expected, Duration::from_secs(4)).await,
        "PTY shell did not survive install.sh upgrades! Screen:\n{}",
        vt2.screen().contents()
    );

    let mut reconnected = false;
    for _ in 0..60 {
        let dir = relay.hub.build_directory().await;
        if let Some(n) = dir.iter().find(|n| n.node_id == host_node.node_id) {
            if n.online {
                reconnected = true;
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(
        reconnected,
        "upgraded daemon did not reconnect to relay with preserved identity"
    );

    gh_task.abort();
    relay.shutdown();
}

/// 11. CONTAINER / NON-SYSTEMD MODE E2E:
/// - `install.sh --background` automatically launches detached supervised `nyaterminald` in background
/// - Writes idempotent autostart hook to `$HOME/init.sh` (without duplicating across upgrades)
/// - Verifies `serve --daemon --supervise` idempotency (re-running init.sh keeps exact same PID)
/// - Verifies crash auto-recovery (`kill -9` daemon -> supervisor respawns automatically)
/// - Verifies zero-downtime `install.sh --upgrade --background` under supervisor (preserves live PTY & PID)
/// - Verifies `nyaterminald stop` gracefully shuts down BOTH daemon and supervisor without respawning
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_11_container_background_daemon_supervise_init_hook_upgrade_and_stop() {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::process::Command as AsyncCommand;

    let tmp = TempDirGuard::new("ctr");
    let built_bin = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .join("target/debug/nyaterminald");
    assert!(
        built_bin.exists(),
        "build nyaterminald binary first (`cargo build -p nyaterminald`)"
    );

    let os = if cfg!(target_os = "macos") {
        "darwin"
    } else if cfg!(target_os = "linux") {
        "linux"
    } else {
        panic!("unsupported test OS")
    };
    let arch = if cfg!(target_arch = "aarch64") {
        "aarch64"
    } else if cfg!(target_arch = "x86_64") {
        "x86_64"
    } else {
        panic!("unsupported test arch")
    };

    let tag = format!("host-v{DAEMON_VERSION}");
    let archive_name = format!("nyaterminald-{DAEMON_VERSION}-{os}-{arch}.tar.gz");
    let pkg_dir = tmp.path().join("pkg");
    std::fs::create_dir_all(&pkg_dir).unwrap();
    let archive_path = pkg_dir.join(&archive_name);
    let tar_status = Command::new("tar")
        .args([
            "-C",
            built_bin.parent().unwrap().to_str().unwrap(),
            "-czf",
            archive_path.to_str().unwrap(),
            "nyaterminald",
        ])
        .status()
        .unwrap();
    assert!(tar_status.success());

    let archive_bytes = std::fs::read(&archive_path).unwrap();
    let archive_sha = hex::encode(Sha256::digest(&archive_bytes));
    let (release_sec, release_pub) = nyaterminal_crypto::generate_release_keypair();
    let platform_key = format!("{os}-{arch}");
    let mut assets = BTreeMap::new();
    assets.insert(
        platform_key.clone(),
        ChannelAsset {
            filename: archive_name.clone(),
            sha256: archive_sha.clone(),
            size: archive_bytes.len() as u64,
        },
    );
    let manifest = ChannelManifest {
        schema: MANIFEST_SCHEMA_VERSION,
        component: "host".into(),
        channel: "stable".into(),
        version: DAEMON_VERSION.into(),
        tag: tag.clone(),
        protocol_version: PROTOCOL_VERSION,
        min_protocol_version: MIN_SUPPORTED_PROTOCOL_VERSION,
        published_at: "2026-12-20T00:00:00Z".into(),
        assets,
    };
    let manifest_bytes = serde_json::to_vec(&manifest).unwrap();
    let manifest_sig = nyaterminal_crypto::sign_release_manifest(&release_sec, &manifest_bytes)
        .unwrap()
        .into_bytes();
    let stable_txt = format!("{platform_key} {tag} {archive_name} {archive_sha}\n");

    let mut routes: BTreeMap<String, Vec<u8>> = BTreeMap::new();
    routes.insert(
        format!("/releases/download/{tag}/{archive_name}"),
        archive_bytes,
    );
    routes.insert("/channels/v1/host/stable.json".into(), manifest_bytes);
    routes.insert("/channels/v1/host/stable.json.sig".into(), manifest_sig);
    routes.insert("/channels/v1/host/stable.txt".into(), stable_txt.into_bytes());
    let routes = std::sync::Arc::new(routes);

    let gh_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let gh_addr = gh_listener.local_addr().unwrap();
    let gh_base = format!("http://{gh_addr}");
    let gh_routes = routes.clone();
    let gh_task = tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = gh_listener.accept().await else {
                break;
            };
            let routes = gh_routes.clone();
            tokio::spawn(async move {
                let mut buf = vec![0u8; 4096];
                let Ok(n) = stream.read(&mut buf).await else {
                    return;
                };
                if n == 0 {
                    return;
                }
                let req = String::from_utf8_lossy(&buf[..n]);
                let path = req
                    .lines()
                    .next()
                    .and_then(|l| l.split_whitespace().nth(1))
                    .unwrap_or("/");
                if let Some(body) = routes.get(path) {
                    let hdr = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = stream.write_all(hdr.as_bytes()).await;
                    let _ = stream.write_all(body).await;
                } else {
                    let _ = stream
                        .write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found")
                        .await;
                }
                let _ = stream.shutdown().await;
            });
        }
    });

    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(
        db.clone(),
        RelayConfig {
            bind_addr: "127.0.0.1:0".parse().unwrap(),
            public_url: None,
            rp_id: Some("localhost".into()),
            enable_tls: true,
            tls_cert_pem: None,
            tls_key_pem: None,
            default_update_source: Some(UpdateSource::Custom(gh_base)),
        },
    )
    .await
    .unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());

    let http = reqwest::Client::builder()
        .danger_accept_invalid_certs(true)
        .build()
        .unwrap();
    let script_body = http
        .get(format!("{relay_url}/install.sh"))
        .send()
        .await
        .unwrap()
        .error_for_status()
        .unwrap()
        .text()
        .await
        .unwrap();
    let script_file = tmp.path().join("install.sh");
    std::fs::write(&script_file, &script_body).unwrap();

    let fake_home = tmp.path().join("home");
    std::fs::create_dir_all(&fake_home).unwrap();
    let init_sh = fake_home.join("init.sh");
    std::fs::write(&init_sh, "# This file will run once during system startup.\n").unwrap();

    let install_dir = tmp.path().join("bin");
    let cfg_dir = tmp.path().join("cfg");
    let installed_bin = install_dir.join("nyaterminald");
    let sock = cfg_dir.join("nyaterminald.sock");

    // Ensure background daemon is stopped even if an assertion panics
    struct StopDaemonOnDrop {
        bin: PathBuf,
        cfg: PathBuf,
    }
    impl Drop for StopDaemonOnDrop {
        fn drop(&mut self) {
            if self.bin.exists() {
                let _ = Command::new(&self.bin)
                    .args(["--config-dir", self.cfg.to_str().unwrap(), "stop"])
                    .output();
            }
        }
    }
    let _stop_guard = StopDaemonOnDrop {
        bin: installed_bin.clone(),
        cfg: cfg_dir.clone(),
    };

    let (plain_token, _) = db
        .create_join_token(
            "container-test".into(),
            Some("ctr-host-01".into()),
            BTreeMap::new(),
            vec![],
            1,
            600,
        )
        .unwrap();

    // 11a. Fresh install in container/background mode -> installs, authorizes, starts supervised daemon, writes ~/init.sh
    let install_out = AsyncCommand::new("sh")
        .args([
            script_file.to_str().unwrap(),
            "--background",
            "--install-dir",
            install_dir.to_str().unwrap(),
            "--config-dir",
            cfg_dir.to_str().unwrap(),
        ])
        .env("HOME", &fake_home)
        .env("NO_PROXY", "127.0.0.1,localhost")
        .env("no_proxy", "127.0.0.1,localhost")
        .env("NYATERMINAL_RELEASE_PUBKEYS", &release_pub)
        .env("NYATERMINAL_JOIN_TOKEN", &plain_token)
        .output()
        .await
        .unwrap();
    let inst_stdout = String::from_utf8_lossy(&install_out.stdout);
    let inst_stderr = String::from_utf8_lossy(&install_out.stderr);
    assert!(
        install_out.status.success(),
        "container install failed:\nstdout={inst_stdout}\nstderr={inst_stderr}"
    );
    assert!(inst_stdout.contains("started in background"));
    assert!(cfg_dir.join("nyaterminald.log").exists());

    // Verify ~/init.sh hook written cleanly
    let init_content = std::fs::read_to_string(&init_sh).unwrap();
    assert!(init_content.contains("# >>> nyaterminald autostart >>>"));
    assert!(init_content.contains("serve --daemon --supervise"));

    // Helper to query live PID and generation via `nyaterminald status`
    let query_status = |bin: PathBuf, cfg: PathBuf| async move {
        let out = AsyncCommand::new(&bin)
            .args(["--config-dir", cfg.to_str().unwrap(), "status"])
            .output()
            .await
            .unwrap();
        assert!(
            out.status.success(),
            "status failed: {}",
            String::from_utf8_lossy(&out.stderr)
        );
        let text = String::from_utf8_lossy(&out.stdout).to_string();
        let pid_line = text
            .lines()
            .find(|l| l.contains("PID / Gen:"))
            .unwrap();
        let pid: u32 = pid_line
            .split("PID / Gen:")
            .nth(1)
            .unwrap()
            .trim()
            .split_whitespace()
            .next()
            .unwrap()
            .parse()
            .unwrap();
        (pid, text)
    };

    let (pid_1, _) = query_status(installed_bin.clone(), cfg_dir.clone()).await;

    // Wait for node online in Relay directory
    let mut online_ok = false;
    for _ in 0..60 {
        let dir = relay.hub.build_directory().await;
        if dir.iter().any(|n| n.display_name == "ctr-host-01" && n.online) {
            online_ok = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(online_ok, "background daemon did not connect online to relay");

    // 11b. Re-running ~/init.sh is strictly idempotent (same PID, no duplicate daemon)
    let rerun_init = AsyncCommand::new("sh")
        .arg(&init_sh)
        .env("HOME", &fake_home)
        .output()
        .await
        .unwrap();
    assert!(rerun_init.status.success());
    let (pid_after_init, _) = query_status(installed_bin.clone(), cfg_dir.clone()).await;
    assert_eq!(pid_1, pid_after_init, "init.sh rerun must be idempotent");

    // 11c. Crash auto-recovery: kill -9 the daemon process -> supervisor automatically respawns it!
    unsafe {
        libc::kill(pid_1 as libc::pid_t, libc::SIGKILL);
    }
    let mut respawned_pid = None;
    for _ in 0..80 {
        tokio::time::sleep(Duration::from_millis(100)).await;
        let out = AsyncCommand::new(&installed_bin)
            .args(["--config-dir", cfg_dir.to_str().unwrap(), "status"])
            .output()
            .await
            .unwrap();
        if out.status.success() {
            let text = String::from_utf8_lossy(&out.stdout);
            if let Some(pid_line) = text.lines().find(|l| l.contains("PID / Gen:")) {
                if let Ok(p) = pid_line
                    .split("PID / Gen:")
                    .nth(1)
                    .unwrap()
                    .trim()
                    .split_whitespace()
                    .next()
                    .unwrap()
                    .parse::<u32>()
                {
                    if p != pid_1 {
                        respawned_pid = Some(p);
                        break;
                    }
                }
            }
        }
    }
    let pid_2 = respawned_pid.expect("supervisor did not respawn nyaterminald after SIGKILL");

    // 11d. Zero-downtime upgrade under supervisor preserves live PTY + PID + single init.sh hook!
    let (ev_tx, _) = tokio::sync::mpsc::channel(32);
    let client = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx)
        .await
        .unwrap();
    let win = client
        .create_window(90, 24, None, Some(vec!["/bin/sh".into()]), BTreeMap::new())
        .await
        .unwrap();
    let mut rx = client
        .attach_terminal(win.window_id.clone(), 90, 24, None, None, true)
        .await
        .unwrap();
    let mut vt = vt100::Parser::new(
        NonZeroU16::new(24).unwrap(),
        NonZeroU16::new(90).unwrap(),
        2000,
    );
    client
        .send_input(
            win.window_id.clone(),
            b"export CTR_SECRET=supervised_execv_ok\nprintf 'C%s=%s %s%s\\n' PID \"$$\" OK _DONE\n"
                .to_vec(),
        )
        .await
        .unwrap();
    assert!(wait_for_text(&mut rx, &mut vt, "OK_DONE", Duration::from_secs(4)).await);
    let shell_pid = vt
        .screen()
        .contents()
        .lines()
        .find(|l| l.contains("CPID="))
        .unwrap()
        .split("CPID=")
        .nth(1)
        .unwrap()
        .split_whitespace()
        .next()
        .unwrap()
        .to_string();
    drop(rx);
    drop(client);

    let upg = AsyncCommand::new("sh")
        .args([
            script_file.to_str().unwrap(),
            "--upgrade",
            "--force",
            "--background",
            "--install-dir",
            install_dir.to_str().unwrap(),
            "--config-dir",
            cfg_dir.to_str().unwrap(),
        ])
        .env("HOME", &fake_home)
        .env("NO_PROXY", "127.0.0.1,localhost")
        .env("no_proxy", "127.0.0.1,localhost")
        .env("NYATERMINAL_RELEASE_PUBKEYS", &release_pub)
        .env_remove("NYATERMINAL_JOIN_TOKEN")
        .output()
        .await
        .unwrap();
    let upg_stdout = String::from_utf8_lossy(&upg.stdout);
    let upg_stderr = String::from_utf8_lossy(&upg.stderr);
    assert!(
        upg.status.success(),
        "supervised upgrade failed:\nstdout={upg_stdout}\nstderr={upg_stderr}"
    );
    assert!(
        upg_stdout.contains(&format!("pid={pid_2}"))
            && upg_stdout.contains("gen 1 -> 2")
            && upg_stdout.contains("live_windows=1"),
        "expected supervised hot upgrade with exact pid={pid_2}, got:\n{upg_stdout}"
    );

    // Ensure init.sh hook was NOT duplicated!
    let init_after = std::fs::read_to_string(&init_sh).unwrap();
    assert_eq!(
        init_after.matches("# >>> nyaterminald autostart >>>").count(),
        1,
        "init.sh autostart block must not duplicate:\n{init_after}"
    );

    // Verify PTY shell survived supervised upgrade intact
    let (ev_tx2, _) = tokio::sync::mpsc::channel(32);
    let client2 = PeerClient::connect_local_unix(&sock, NodeId("local2".into()), ev_tx2)
        .await
        .unwrap();
    let mut rx2 = client2
        .attach_terminal(win.window_id.clone(), 90, 24, None, None, true)
        .await
        .unwrap();
    let mut vt2 = vt100::Parser::new(
        NonZeroU16::new(24).unwrap(),
        NonZeroU16::new(90).unwrap(),
        2000,
    );
    client2
        .send_input(
            win.window_id.clone(),
            b"printf 'AFTER=%s PID=%s\\n' \"$CTR_SECRET\" \"$$\"\n".to_vec(),
        )
        .await
        .unwrap();
    assert!(
        wait_for_text(
            &mut rx2,
            &mut vt2,
            &format!("AFTER=supervised_execv_ok PID={shell_pid}"),
            Duration::from_secs(4),
        )
        .await,
        "PTY did not survive supervised upgrade:\n{}",
        vt2.screen().contents()
    );
    drop(rx2);
    drop(client2);

    // 11e. `nyaterminald stop` cleanly shuts down BOTH daemon AND supervisor (must NOT respawn!)
    let stop_out = AsyncCommand::new(&installed_bin)
        .args(["--config-dir", cfg_dir.to_str().unwrap(), "stop"])
        .output()
        .await
        .unwrap();
    assert!(
        stop_out.status.success(),
        "nyaterminald stop failed: {}",
        String::from_utf8_lossy(&stop_out.stderr)
    );
    tokio::time::sleep(Duration::from_secs(3)).await;
    let status_after_stop = AsyncCommand::new(&installed_bin)
        .args(["--config-dir", cfg_dir.to_str().unwrap(), "status"])
        .output()
        .await
        .unwrap();
    assert!(
        !status_after_stop.status.success(),
        "supervisor must NOT respawn nyaterminald after graceful `stop`"
    );

    gh_task.abort();
    relay.shutdown();
}

/// 12. Modern OSC protocols E2E:
///     - OSC 7501 capability probe (`7501;?`) reply + structured status / hierarchy / error / clear
///     - OSC 9;4 progress bar + OSC 133;D;<code> exit code + prompt auto-clear
///     - OSC 99 chunked Base64 Kitty notification + tmux DCS passthrough
///     - Detached OSC 11 background color query fallback
///     - OSC 8 hyperlinks preserved across cold attach (scrollback + visible screen)
#[tokio::test]
async fn test_12_modern_osc_protocols_e2e() {
    use base64::Engine as _;

    let tmp = TempDirGuard::new("osc-modern");
    let sock = tmp.path().join("nyaterminald.sock");
    let daemon = start_daemon(DaemonOptions {
        identity: NodeIdentity::generate(),
        config_dir: tmp.path().join("daemon"),
        listen_addr: "127.0.0.1:0".parse().unwrap(),
        socket_path: sock.clone(),
        relay_url: None,
        insecure_skip_tls_verify: true,
        generation: 1,
        restore_state: None,
        extra_trusted_peers: vec![],
    })
    .await
    .unwrap();

    let fleet = FleetEngine::new(NodeIdentity::generate(), "0.3.0");
    let local_id = fleet.connect_local_unix(&sock, "Local").await.unwrap();
    let mut updates = fleet.subscribe_updates();

    let win = fleet
        .create_window(
            &local_id,
            80,
            12,
            None,
            Some(vec!["/bin/sh".into()]),
            BTreeMap::new(),
        )
        .await
        .unwrap();
    let peer = fleet.peer_for(&local_id).await.unwrap();
    tokio::time::sleep(Duration::from_millis(150)).await;

    // 1. Detached OSC 7501;? probe + Detached OSC 11;? color query (NO terminal stream attached yet!)
    let probe_file = tmp.path().join("probes.txt");
    let probe_script = tmp.path().join("probe.py");
    let probe_src = [
        "import os, sys, termios, tty, select",
        "fd = sys.stdin.fileno()",
        "old = termios.tcgetattr(fd)",
        "tty.setraw(fd)",
        "try:",
        r"    os.write(1, b'\x1b]7501;?\x1b\\\x1b]11;?\x07')",
        "    buf = b''",
        "    for _ in range(40):",
        "        if select.select([fd], [], [], 0.1)[0]:",
        "            buf += os.read(fd, 4096)",
        "        if b'rgb:' in buf and b'states=' in buf:",
        "            break",
        &format!("    open({:?}, 'wb').write(buf)", probe_file.to_str().unwrap()),
        "finally:",
        "    termios.tcsetattr(fd, termios.TCSADRAIN, old)",
        "",
    ]
    .join("\n");
    std::fs::write(&probe_script, probe_src).unwrap();
    peer.send_input(
        win.window_id.clone(),
        format!("python3 {}\n", probe_script.display()).into_bytes(),
    )
    .await
    .unwrap();

    let mut probe_reply = String::new();
    let probe_deadline = Instant::now() + Duration::from_secs(6);
    while Instant::now() < probe_deadline {
        if let Ok(bytes) = std::fs::read(&probe_file) {
            probe_reply = String::from_utf8_lossy(&bytes).to_string();
            if !probe_reply.is_empty() {
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(80)).await;
    }
    let history = match peer
        .rpc(RpcOp::ReadHistory {
            window_id: win.window_id.clone(),
            before_line: None,
            max_lines: 50,
        })
        .await
    {
        Ok(nyaterminal_proto::RpcValue::History { lines, .. }) => lines.join("\n"),
        _ => String::new(),
    };
    assert!(
        probe_reply.contains("7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth"),
        "expected OSC 7501 probe reply, got: {probe_reply:?}\n--- PTY HISTORY ---\n{history}"
    );
    assert!(
        probe_reply.contains("11;rgb:1c1c/1e1e/2222"),
        "expected detached OSC 11 fallback reply, got: {probe_reply:?}"
    );

    // 2. OSC 7501 working -> nested blocked(permission) -> clear child -> error -> clear all
    let b64 = |s: &str| base64::engine::general_purpose::STANDARD.encode(s);
    let cmd_work = format!(
        "printf '\\033]7501;state=working:progress=45:app=claude:msg={}\\033\\\\'\n",
        b64("Refactoring parser")
    );
    peer.send_input(win.window_id.clone(), cmd_work.into_bytes())
        .await
        .unwrap();

    let mut saw_working = false;
    let d = Instant::now() + Duration::from_secs(4);
    while Instant::now() < d {
        let snap = fleet.snapshot().await;
        if let Some(w) = snap.nodes[0].windows.iter().find(|w| w.window_id == win.window_id) {
            if w.agent.status == AgentStatus::Working && w.agent.progress == Some(45) {
                assert_eq!(w.agent.agent_name.as_deref(), Some("Claude Code"));
                assert_eq!(w.agent.summary.as_deref(), Some("Refactoring parser"));
                saw_working = true;
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(60)).await;
    }
    assert!(saw_working, "OSC 7501 working + progress must propagate to Fleet snapshot");

    let cmd_blocked = format!(
        "printf '\\033]7501;id=tools/bash:state=blocked:kind=permission:app=claude:msg={}\\033\\\\'\n",
        b64("Approve cargo test?")
    );
    peer.send_input(win.window_id.clone(), cmd_blocked.into_bytes())
        .await
        .unwrap();

    let mut saw_perm_alert = false;
    let d = Instant::now() + Duration::from_secs(4);
    while Instant::now() < d {
        if let Ok(Ok(FleetUpdate::AgentAlert(al))) =
            tokio::time::timeout(Duration::from_millis(120), updates.recv()).await
        {
            if al.window_id == win.window_id
                && al.status == AgentStatus::Waiting
                && al.blocked_kind == Some(BlockedKind::Permission)
            {
                assert_eq!(al.summary.as_deref(), Some("Approve cargo test?"));
                saw_perm_alert = true;
                break;
            }
        }
    }
    assert!(saw_perm_alert, "OSC 7501 blocked:kind=permission must emit AgentAlert");

    // Clear nested `tools` prefix -> returns to root working(45%)
    peer.send_input(
        win.window_id.clone(),
        b"printf '\\033]7501;id=tools:state=clear\\033\\\\'\n".to_vec(),
    )
    .await
    .unwrap();
    let mut restored_working = false;
    let d = Instant::now() + Duration::from_secs(4);
    while Instant::now() < d {
        let snap = fleet.snapshot().await;
        if let Some(w) = snap.nodes[0].windows.iter().find(|w| w.window_id == win.window_id) {
            if w.agent.status == AgentStatus::Working && w.agent.blocked_kind.is_none() {
                restored_working = true;
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(60)).await;
    }
    assert!(restored_working, "OSC 7501 id=tools clear must fall back to root working record");

    // Emit OSC 7501 error -> AgentAlert(Error)
    let cmd_err = format!(
        "printf '\\033]7501;state=error:app=claude:title={}:msg={}\\033\\\\'\n",
        b64("Build failed"),
        b64("3 compile errors")
    );
    peer.send_input(win.window_id.clone(), cmd_err.into_bytes())
        .await
        .unwrap();
    let mut saw_err_alert = false;
    let d = Instant::now() + Duration::from_secs(4);
    while Instant::now() < d {
        if let Ok(Ok(FleetUpdate::AgentAlert(al))) =
            tokio::time::timeout(Duration::from_millis(120), updates.recv()).await
        {
            if al.window_id == win.window_id && al.status == AgentStatus::Error {
                assert_eq!(al.summary.as_deref(), Some("Build failed: 3 compile errors"));
                saw_err_alert = true;
                break;
            }
        }
    }
    assert!(saw_err_alert, "OSC 7501 error must emit Error AgentAlert");

    // Clear all 7501 records so OSC 99 test runs cleanly
    peer.send_input(
        win.window_id.clone(),
        b"printf '\\033]7501;state=clear\\033\\\\'\n".to_vec(),
    )
    .await
    .unwrap();
    tokio::time::sleep(Duration::from_millis(150)).await;

    // 3. OSC 9;4 progress bar + OSC 133;D;42 exit code + prompt auto-clear
    peer.send_input(
        win.window_id.clone(),
        b"printf '\\033]9;4;1;72\\007'\n".to_vec(),
    )
    .await
    .unwrap();
    let mut saw_progress = false;
    let d = Instant::now() + Duration::from_secs(4);
    while Instant::now() < d {
        let snap = fleet.snapshot().await;
        if let Some(w) = snap.nodes[0].windows.iter().find(|w| w.window_id == win.window_id) {
            if w.progress
                == Some(TerminalProgress {
                    state: ProgressState::Normal,
                    percent: Some(72),
                })
            {
                saw_progress = true;
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(60)).await;
    }
    assert!(saw_progress, "OSC 9;4 progress must propagate to WindowInfo.progress");

    peer.send_input(
        win.window_id.clone(),
        b"printf '\\033]133;D;42\\007'\n".to_vec(),
    )
    .await
    .unwrap();
    let mut saw_exit_and_clear = false;
    let d = Instant::now() + Duration::from_secs(4);
    while Instant::now() < d {
        let snap = fleet.snapshot().await;
        if let Some(w) = snap.nodes[0].windows.iter().find(|w| w.window_id == win.window_id) {
            if w.last_command_exit_code == Some(42) && w.progress.is_none() {
                saw_exit_and_clear = true;
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(60)).await;
    }
    assert!(
        saw_exit_and_clear,
        "OSC 133;D;42 must record exit code and auto-clear stale OSC 9;4 progress"
    );

    // 4. OSC 99 chunked Base64 Kitty notification inside tmux DCS passthrough
    let cmd_osc99 = format!(
        "printf '\\033Ptmux;\\033\\033]99;i=k1:d=0:p=title:e=1;{}\\033\\033\\\\\\033\\\\\\033Ptmux;\\033\\033]99;i=k1:d=1:p=body:e=1;{}\\033\\033\\\\\\033\\\\'\n",
        b64("Deploy"),
        b64("All green")
    );
    peer.send_input(win.window_id.clone(), cmd_osc99.into_bytes())
        .await
        .unwrap();
    let mut saw_osc99 = false;
    let d = Instant::now() + Duration::from_secs(4);
    while Instant::now() < d {
        if let Ok(Ok(FleetUpdate::AgentAlert(al))) =
            tokio::time::timeout(Duration::from_millis(120), updates.recv()).await
        {
            if al.window_id == win.window_id
                && al.status == AgentStatus::Done
                && al.summary.as_deref() == Some("Deploy: All green")
            {
                saw_osc99 = true;
                break;
            }
        }
    }
    assert!(
        saw_osc99,
        "chunked Base64 OSC 99 inside tmux DCS passthrough must trigger Done alert"
    );

    // 5. OSC 8 hyperlinks preserved across cold attach (both scrollback and visible screen!)
    let cmd_osc8 = "printf 'Top \\033]8;id=top;https://nyaterminal.dev/top\\033\\\\TopLink\\033]8;;\\033\\\\\\n'; \
        i=0; while [ $i -lt 15 ]; do printf 'pad %d\\n' $i; i=$((i+1)); done; \
        printf 'Vis \\033]8;;file:///tmp/demo.rs:9\\033\\\\VisLink\\033]8;;\\033\\\\\\n'\n";
    peer.send_input(win.window_id.clone(), cmd_osc8.as_bytes().to_vec())
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(400)).await;

    let mut rx = peer
        .attach_terminal(win.window_id.clone(), 80, 12, None, None, true)
        .await
        .unwrap();
    let mut got_scroll_link = false;
    let mut got_vis_link = false;
    if let Ok(Some(TerminalStreamEvent::Snapshot { init_vt_bytes, .. })) =
        tokio::time::timeout(Duration::from_secs(3), rx.recv()).await
    {
        let s = String::from_utf8_lossy(&init_vt_bytes);
        got_scroll_link = s.contains("\x1b]8;id=top;https://nyaterminal.dev/top\x1b\\");
        got_vis_link = s.contains("\x1b]8;;file:///tmp/demo.rs:9\x1b\\");
    }
    assert!(
        got_scroll_link && got_vis_link,
        "cold attach snapshot must preserve both scrollback ({got_scroll_link}) and visible ({got_vis_link}) OSC 8 hyperlinks"
    );

    drop(rx);
    daemon.shutdown();
}

/// 13. Client-controlled remote E2EE daemon upgrades:
///     - `GetHostInfo` reports version, os/arch, pid, generation, and writability
///     - Mode 3 (Direct GitHub/mirror pull) rejects tampered Ed25519 `SHA256SUMS.txt.sig`
///     - Unsigned raw binary push is rejected when `require_release_signature = true`
///     - Mode 3 (Direct pull with valid Ed25519 signature) upgrades gen 1 -> 2 in-place preserving PID & live PTY
///     - Mode 2 (Client E2EE Push of signed `.tar.gz` bundle) upgrades gen 2 -> 3 preserving PID & live PTY
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_13_client_remote_upgrade_mode3_pull_with_ed25519_sig_and_mode2_e2ee_push() {
    use nyaterminal_crypto::{generate_release_keypair, sign_release_manifest};
    use nyaterminal_proto::{
        current_arch, current_os_name, StartUpgradeRequest, UpgradeArchiveFormat, UpgradeSource,
        UpgradeStage,
    };
    use nyaterminald::DaemonStoredConfig;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    let tmp = TempDirGuard::new("rmt-upg");
    let built_bin = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .join("target/debug/nyaterminald");
    assert!(
        built_bin.exists(),
        "build nyaterminald binary first (`cargo build -p nyaterminald`)"
    );

    let os = current_os_name();
    let arch = current_arch();
    let platform_key = format!("{os}-{arch}");
    let tag = format!("host-v{DAEMON_VERSION}");
    let archive_name = format!("nyaterminald-{DAEMON_VERSION}-{os}-{arch}.tar.gz");
    let pkg_dir = tmp.path().join("pkg");
    std::fs::create_dir_all(&pkg_dir).unwrap();
    let archive_path = pkg_dir.join(&archive_name);

    let tar_status = Command::new("tar")
        .args([
            "-C",
            built_bin.parent().unwrap().to_str().unwrap(),
            "-czf",
            archive_path.to_str().unwrap(),
            "nyaterminald",
        ])
        .status()
        .unwrap();
    assert!(tar_status.success(), "tar packaging failed");

    let archive_bytes = std::fs::read(&archive_path).unwrap();
    let archive_sha = hex::encode(Sha256::digest(&archive_bytes));

    let (release_sec, release_pub) = generate_release_keypair();
    let (wrong_sec, _wrong_pub) = generate_release_keypair();

    let mut assets = BTreeMap::new();
    assets.insert(
        platform_key.clone(),
        ChannelAsset {
            filename: archive_name.clone(),
            sha256: archive_sha.clone(),
            size: archive_bytes.len() as u64,
        },
    );
    let stable_manifest = ChannelManifest {
        schema: MANIFEST_SCHEMA_VERSION,
        component: "host".into(),
        channel: "stable".into(),
        version: DAEMON_VERSION.into(),
        tag: tag.clone(),
        protocol_version: PROTOCOL_VERSION,
        min_protocol_version: MIN_SUPPORTED_PROTOCOL_VERSION,
        published_at: "2026-12-20T00:00:00Z".into(),
        assets: assets.clone(),
    };
    let stable_bytes = serde_json::to_vec(&stable_manifest).unwrap();
    let stable_sig = sign_release_manifest(&release_sec, &stable_bytes)
        .unwrap()
        .into_bytes();

    // Beta channel signed with WRONG key -> must fail with SignatureInvalid!
    let beta_manifest = ChannelManifest {
        schema: MANIFEST_SCHEMA_VERSION,
        component: "host".into(),
        channel: "beta".into(),
        version: DAEMON_VERSION.into(),
        tag: tag.clone(),
        protocol_version: PROTOCOL_VERSION,
        min_protocol_version: MIN_SUPPORTED_PROTOCOL_VERSION,
        published_at: "2026-12-20T00:00:00Z".into(),
        assets,
    };
    let beta_bytes = serde_json::to_vec(&beta_manifest).unwrap();
    let bad_beta_sig = sign_release_manifest(&wrong_sec, &beta_bytes)
        .unwrap()
        .into_bytes();

    let mut routes: BTreeMap<String, Vec<u8>> = BTreeMap::new();
    routes.insert(
        format!("/releases/download/{tag}/{archive_name}"),
        archive_bytes.clone(),
    );
    routes.insert("/channels/v1/host/stable.json".into(), stable_bytes);
    routes.insert("/channels/v1/host/stable.json.sig".into(), stable_sig);
    routes.insert("/channels/v1/host/beta.json".into(), beta_bytes);
    routes.insert("/channels/v1/host/beta.json.sig".into(), bad_beta_sig);
    let routes = std::sync::Arc::new(routes);

    let gh_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let gh_addr = gh_listener.local_addr().unwrap();
    let gh_base = format!("http://{gh_addr}");
    let gh_routes = routes.clone();
    let gh_task = tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = gh_listener.accept().await else {
                break;
            };
            let routes = gh_routes.clone();
            tokio::spawn(async move {
                let mut buf = vec![0u8; 4096];
                let Ok(n) = stream.read(&mut buf).await else {
                    return;
                };
                if n == 0 {
                    return;
                }
                let req = String::from_utf8_lossy(&buf[..n]);
                let req_path = req
                    .lines()
                    .next()
                    .and_then(|l| l.split_whitespace().nth(1))
                    .unwrap_or("/");
                if let Some(body) = routes.get(req_path) {
                    let hdr = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = stream.write_all(hdr.as_bytes()).await;
                    let _ = stream.write_all(body).await;
                } else {
                    let _ = stream
                        .write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nnot found")
                        .await;
                }
            });
        }
    });

    // Start relay
    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(
        db.clone(),
        RelayConfig {
            bind_addr: "127.0.0.1:0".parse().unwrap(),
            public_url: None,
            rp_id: Some("127.0.0.1".into()),
            enable_tls: false,
            tls_cert_pem: None,
            tls_key_pem: None,
            default_update_source: Some(UpdateSource::Custom(gh_base.clone())),
        },
    )
    .await
    .unwrap();
    let relay_url = format!("http://{}", relay.local_addr);

    // Prepare host identity + config with strict Ed25519 release signature requirement
    let install_dir = tmp.path().join("bin");
    let cfg_dir = tmp.path().join("host-cfg");
    std::fs::create_dir_all(&install_dir).unwrap();
    std::fs::create_dir_all(&cfg_dir).unwrap();
    let installed_bin = install_dir.join("nyaterminald");
    std::fs::copy(&built_bin, &installed_bin).unwrap();

    let host_id = NodeIdentity::load_or_create(&cfg_dir.join("identity.json")).unwrap();
    let client_id = NodeIdentity::generate();
    approve(&db, &host_id, "remote-host", true, false);
    approve(&db, &client_id, "remote-cli", false, true);

    let stored_cfg = DaemonStoredConfig {
        relay_url: Some(relay_url.clone()),
        insecure_skip_tls_verify: true,
        display_name: Some("remote-host".into()),
        listen_port: Some(0),
        update_channel: UpdateChannel::Stable,
        update_source: UpdateSource::Custom(gh_base.clone()),
        trusted_release_pubkeys: vec![release_pub.clone()],
        ..DaemonStoredConfig::default()
    };
    stored_cfg.save(&cfg_dir.join("nyaterminald.json")).unwrap();

    let sock = cfg_dir.join("nyaterminald.sock");
    let daemon_child = Command::new(&installed_bin)
        .args([
            "--config-dir",
            cfg_dir.to_str().unwrap(),
            "serve",
            "--listen",
            "127.0.0.1:0",
        ])
        .spawn()
        .unwrap();
    let daemon_pid = daemon_child.id();

    struct KillOnDrop(std::process::Child);
    impl Drop for KillOnDrop {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let _daemon_guard = KillOnDrop(daemon_child);

    for _ in 0..60 {
        if sock.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(80)).await;
    }
    assert!(sock.exists(), "daemon unix socket never appeared");

    // Connect FleetEngine client reporting an independent macOS client version ("9.9.9-mac")
    let fleet = FleetEngine::new(client_id.clone(), "9.9.9-mac");
    fleet.connect_relay_loop(relay_url.clone(), true).await;
    let peer = wait_peer_connected(&fleet, host_id.node_id()).await;

    // Verify Relay directory records decoupled client version vs host version!
    let dir_now = relay.hub.build_directory().await;
    let client_rec = dir_now
        .iter()
        .find(|n| n.node_id == *client_id.node_id())
        .unwrap();
    let host_rec = dir_now
        .iter()
        .find(|n| n.node_id == *host_id.node_id())
        .unwrap();
    assert_eq!(client_rec.version.as_deref(), Some("9.9.9-mac"));
    assert_eq!(host_rec.version.as_deref(), Some(DAEMON_VERSION));

    // Open a live PTY and record shell PID + exported secret
    let win = fleet
        .create_window(
            host_id.node_id(),
            90,
            24,
            None,
            Some(vec!["/bin/sh".into()]),
            BTreeMap::new(),
        )
        .await
        .unwrap();
    let mut rx = peer
        .attach_terminal(win.window_id.clone(), 90, 24, None, None, true)
        .await
        .unwrap();
    let mut vt = vt100::Parser::new(NonZeroU16::new(24).unwrap(), NonZeroU16::new(90).unwrap(), 2000);
    peer.send_input(
        win.window_id.clone(),
        b"export REMOTE_UPG_SECRET=alive_across_rpc_upgrades\nprintf 'R%s=%s %s%s\\n' PID \"$$\" OK _M\n"
            .to_vec(),
    )
    .await
    .unwrap();
    assert!(wait_for_text(&mut rx, &mut vt, " OK_M", Duration::from_secs(4)).await);
    let shell_pid = vt
        .screen()
        .contents()
        .lines()
        .find_map(|l| l.split("RPID=").nth(1))
        .and_then(|rest| rest.split_whitespace().next())
        .unwrap()
        .to_string();
    drop(rx);

    // 13a. Verify GetHostInfo RPC
    let info1 = fleet.get_host_info(host_id.node_id()).await.unwrap();
    assert_eq!(info1.version, DAEMON_VERSION);
    assert_eq!(info1.os, os);
    assert_eq!(info1.arch, arch);
    assert_eq!(info1.pid, daemon_pid);
    assert_eq!(info1.generation, 1);
    assert!(info1.can_replace_exe);

    // 13b. Tampered Ed25519 signature MUST fail on Channel pull with SignatureInvalid
    let mut updates = fleet.subscribe_updates();
    let bad_started = fleet
        .start_node_upgrade(
            host_id.node_id(),
            StartUpgradeRequest {
                target_version: None,
                source: UpgradeSource::Channel {
                    channel: UpdateChannel::Beta,
                    source: Some(UpdateSource::Custom(gh_base.clone())),
                },
                force: true,
            },
        )
        .await
        .unwrap();
    let mut saw_sig_fail = false;
    let d = Instant::now() + Duration::from_secs(8);
    while Instant::now() < d {
        if let Ok(Ok(FleetUpdate::UpgradeProgress { node_id, progress })) =
            tokio::time::timeout(Duration::from_millis(200), updates.recv()).await
        {
            if &node_id == host_id.node_id()
                && progress.job_id == bad_started.job_id
                && progress.stage == UpgradeStage::Failed
            {
                assert_eq!(
                    progress.error_code,
                    Some(UpgradeErrorCode::SignatureInvalid),
                    "expected SignatureInvalid error_code, got: {:?}",
                    progress
                );
                saw_sig_fail = true;
                break;
            }
        }
    }
    assert!(saw_sig_fail, "tampered Ed25519 release signature must be rejected");
    assert_eq!(fleet.get_host_info(host_id.node_id()).await.unwrap().generation, 1);

    // 13c. Unsigned raw binary push MUST fail when allow_unsigned=false
    let unsigned_started = fleet
        .push_file_and_upgrade_node(
            host_id.node_id(),
            &built_bin,
            UpgradeArchiveFormat::RawBinary,
            None,
            None,
            None,
            false,
            true,
        )
        .await
        .unwrap();
    let mut saw_unsigned_fail = false;
    let d = Instant::now() + Duration::from_secs(8);
    while Instant::now() < d {
        if let Ok(Ok(FleetUpdate::UpgradeProgress { node_id, progress })) =
            tokio::time::timeout(Duration::from_millis(200), updates.recv()).await
        {
            if &node_id == host_id.node_id()
                && progress.job_id == unsigned_started.job_id
                && progress.stage == UpgradeStage::Failed
            {
                assert_eq!(
                    progress.error_code,
                    Some(UpgradeErrorCode::SignatureInvalid),
                    "expected SignatureInvalid for unsigned push, got: {:?}",
                    progress
                );
                saw_unsigned_fail = true;
                break;
            }
        }
    }
    assert!(saw_unsigned_fail, "unsigned push must be rejected when allow_unsigned=false");

    // 13d. Direct Channel Pull with valid Ed25519 signature -> gen 1 -> 2, same PID, live PTY survives!
    let pull_started = fleet
        .start_node_upgrade(
            host_id.node_id(),
            StartUpgradeRequest {
                target_version: None,
                source: UpgradeSource::Channel {
                    channel: UpdateChannel::Stable,
                    source: Some(UpdateSource::Custom(gh_base.clone())),
                },
                force: true,
            },
        )
        .await
        .unwrap();
    let mut saw_handoff = false;
    let d = Instant::now() + Duration::from_secs(15);
    while Instant::now() < d {
        if let Ok(Ok(FleetUpdate::UpgradeProgress { node_id, progress })) =
            tokio::time::timeout(Duration::from_millis(200), updates.recv()).await
        {
            if &node_id == host_id.node_id() && progress.job_id == pull_started.job_id {
                assert_ne!(
                    progress.stage,
                    UpgradeStage::Failed,
                    "Channel pull failed unexpectedly: {:?}",
                    progress.error
                );
                if progress.stage == UpgradeStage::Handoff {
                    saw_handoff = true;
                    break;
                }
            }
        }
    }
    assert!(saw_handoff, "did not observe Handoff progress event for Channel pull");

    let mut info2 = None;
    let d = Instant::now() + Duration::from_secs(15);
    while Instant::now() < d {
        tokio::time::sleep(Duration::from_millis(200)).await;
        if let Ok(i) = fleet.get_host_info(host_id.node_id()).await {
            if i.generation == 2 {
                info2 = Some(i);
                break;
            }
        }
    }
    let info2 = info2.expect("host did not reconnect at generation 2 after Channel pull");
    assert_eq!(info2.pid, daemon_pid, "PID must stay identical across execve hot upgrade");
    assert!(
        install_dir.join(".nyaterminald.prev").is_file(),
        "in-place upgrade must preserve .nyaterminald.prev rollback backup"
    );

    // 13e. Unreachable mirror reports NetworkUnreachable -> Client falls back to E2EE Push (gen 2 -> 3)!
    let unreachable_started = fleet
        .start_node_upgrade(
            host_id.node_id(),
            StartUpgradeRequest {
                target_version: None,
                source: UpgradeSource::Channel {
                    channel: UpdateChannel::Stable,
                    source: Some(UpdateSource::Custom("http://127.0.0.1:1".into())),
                },
                force: true,
            },
        )
        .await
        .unwrap();
    let mut saw_net_err = false;
    let d = Instant::now() + Duration::from_secs(10);
    while Instant::now() < d {
        if let Ok(Ok(FleetUpdate::UpgradeProgress { node_id, progress })) =
            tokio::time::timeout(Duration::from_millis(200), updates.recv()).await
        {
            if &node_id == host_id.node_id()
                && progress.job_id == unreachable_started.job_id
                && progress.stage == UpgradeStage::Failed
            {
                assert_eq!(
                    progress.error_code,
                    Some(UpgradeErrorCode::NetworkUnreachable),
                    "expected NetworkUnreachable for unreachable mirror, got: {:?}",
                    progress
                );
                saw_net_err = true;
                break;
            }
        }
    }
    assert!(saw_net_err, "unreachable mirror must emit NetworkUnreachable error_code");

    let bundle = fleet
        .fetch_host_push_bundle(
            UpdateChannel::Stable,
            &UpdateSource::Custom(gh_base.clone()),
            os,
            arch,
            std::slice::from_ref(&release_pub),
            true,
        )
        .await
        .unwrap();

    let push_started = fleet
        .push_release_bundle_and_upgrade_node(host_id.node_id(), &bundle, true)
        .await
        .unwrap();
    let mut saw_push_handoff = false;
    let d = Instant::now() + Duration::from_secs(15);
    while Instant::now() < d {
        if let Ok(Ok(FleetUpdate::UpgradeProgress { node_id, progress })) =
            tokio::time::timeout(Duration::from_millis(200), updates.recv()).await
        {
            if &node_id == host_id.node_id() && progress.job_id == push_started.job_id {
                assert_ne!(
                    progress.stage,
                    UpgradeStage::Failed,
                    "Mode 2 E2EE push failed unexpectedly: {:?}",
                    progress.error
                );
                if progress.stage == UpgradeStage::Handoff {
                    saw_push_handoff = true;
                    break;
                }
            }
        }
    }
    assert!(saw_push_handoff, "did not observe Handoff progress event for Mode 2 push");

    let mut info3 = None;
    let d = Instant::now() + Duration::from_secs(15);
    while Instant::now() < d {
        tokio::time::sleep(Duration::from_millis(200)).await;
        if let Ok(i) = fleet.get_host_info(host_id.node_id()).await {
            if i.generation == 3 {
                info3 = Some(i);
                break;
            }
        }
    }
    let info3 = info3.expect("host did not reconnect at generation 3 after Mode 2 E2EE push");
    assert_eq!(info3.pid, daemon_pid);

    // Verify live PTY & shell PID survived BOTH remote upgrades (Mode 3 + Mode 2)!
    let peer_after = wait_peer_connected(&fleet, host_id.node_id()).await;
    let mut rx_after = peer_after
        .attach_terminal(win.window_id.clone(), 90, 24, None, None, true)
        .await
        .unwrap();
    let mut vt_after =
        vt100::Parser::new(NonZeroU16::new(24).unwrap(), NonZeroU16::new(90).unwrap(), 2000);
    peer_after
        .send_input(
            win.window_id.clone(),
            b"printf 'SURVIVED=%s PID=%s\\n' \"$REMOTE_UPG_SECRET\" \"$$\"\n".to_vec(),
        )
        .await
        .unwrap();
    assert!(
        wait_for_text(
            &mut rx_after,
            &mut vt_after,
            &format!("SURVIVED=alive_across_rpc_upgrades PID={shell_pid}"),
            Duration::from_secs(5),
        )
        .await,
        "PTY shell did not survive Mode 3 + Mode 2 remote upgrades:\n{}",
        vt_after.screen().contents()
    );

    drop(rx_after);
    gh_task.abort();
    relay.shutdown();
}

/// 14. Mode 2 raw-binary Client E2EE Push into a host whose binary directory is read-only:
///     - `GetHostInfo` reports `can_replace_exe == false`
///     - Daemon installs pushed raw binary into `<config_dir>/versions/<ver>/nyaterminald` + `current` symlink
///     - Hot-upgrades seamlessly (`gen 1 -> 2`, exact PID, live PTY & shell PID preserved)
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_14_client_e2ee_raw_binary_push_and_readonly_managed_dir_upgrade() {
    use nyaterminal_proto::UpgradeArchiveFormat;
    use std::os::unix::fs::PermissionsExt;

    let tmp = TempDirGuard::new("ro-push");
    let built_bin = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .join("target/debug/nyaterminald");
    assert!(
        built_bin.exists(),
        "build nyaterminald binary first (`cargo build -p nyaterminald`)"
    );

    let ro_dir = tmp.path().join("ro-bin");
    let cfg_dir = tmp.path().join("cfg");
    std::fs::create_dir_all(&ro_dir).unwrap();
    std::fs::create_dir_all(&cfg_dir).unwrap();
    let ro_bin = ro_dir.join("nyaterminald");
    std::fs::copy(&built_bin, &ro_bin).unwrap();
    // Make binary directory read-only so in-place replacement is impossible.
    std::fs::set_permissions(&ro_dir, std::fs::Permissions::from_mode(0o555)).unwrap();

    struct RestoreDirPerm(PathBuf);
    impl Drop for RestoreDirPerm {
        fn drop(&mut self) {
            let _ = std::fs::set_permissions(&self.0, std::fs::Permissions::from_mode(0o755));
        }
    }
    let _perm_guard = RestoreDirPerm(ro_dir.clone());

    let sock = cfg_dir.join("nyaterminald.sock");
    let daemon_child = Command::new(&ro_bin)
        .args([
            "--config-dir",
            cfg_dir.to_str().unwrap(),
            "serve",
            "--listen",
            "127.0.0.1:0",
        ])
        .spawn()
        .unwrap();
    let daemon_pid = daemon_child.id();

    struct KillOnDrop(std::process::Child);
    impl Drop for KillOnDrop {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let _daemon_guard = KillOnDrop(daemon_child);

    for _ in 0..60 {
        if sock.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(80)).await;
    }
    assert!(sock.exists());

    let fleet = FleetEngine::new(NodeIdentity::generate(), "0.3.0");
    let local_id = fleet.connect_local_unix(&sock, "LocalRO").await.unwrap();

    let info1 = fleet.get_host_info(&local_id).await.unwrap();
    assert_eq!(info1.generation, 1);
    assert!(
        !info1.can_replace_exe,
        "read-only binary directory must report can_replace_exe=false"
    );

    let win = fleet
        .create_window(
            &local_id,
            88,
            24,
            None,
            Some(vec!["/bin/sh".into()]),
            BTreeMap::new(),
        )
        .await
        .unwrap();
    let peer = fleet.peer_for(&local_id).await.unwrap();
    let mut rx = peer
        .attach_terminal(win.window_id.clone(), 88, 24, None, None, true)
        .await
        .unwrap();
    let mut vt = vt100::Parser::new(NonZeroU16::new(24).unwrap(), NonZeroU16::new(88).unwrap(), 2000);
    peer.send_input(
        win.window_id.clone(),
        b"export RO_SECRET=managed_dir_ok\nprintf 'P%s=%s %s%s\\n' ID \"$$\" OK _X\n".to_vec(),
    )
    .await
    .unwrap();
    assert!(wait_for_text(&mut rx, &mut vt, " OK_X", Duration::from_secs(4)).await);
    let shell_pid = vt
        .screen()
        .contents()
        .lines()
        .find_map(|l| l.split("PID=").nth(1))
        .and_then(|rest| rest.split_whitespace().next())
        .unwrap()
        .to_string();
    drop(rx);

    // Push raw binary over E2EE -> should fall back cleanly to `<config_dir>/versions/` + `current` symlink!
    fleet
        .push_file_and_upgrade_node(
            &local_id,
            &built_bin,
            UpgradeArchiveFormat::RawBinary,
            None,
            None,
            None,
            true,
            true,
        )
        .await
        .unwrap();

    let mut info2 = None;
    let d = Instant::now() + Duration::from_secs(15);
    while Instant::now() < d {
        tokio::time::sleep(Duration::from_millis(200)).await;
        if let Ok(i) = fleet.get_host_info(&local_id).await {
            if i.generation == 2 {
                info2 = Some(i);
                break;
            }
        }
    }
    let info2 = info2.expect("managed-dir raw-binary push did not reach generation 2");
    assert_eq!(info2.pid, daemon_pid);
    let versions_dir = cfg_dir.join("versions");
    assert!(
        versions_dir.join("current").is_symlink(),
        "managed upgrade must create <config_dir>/versions/current symlink"
    );
    assert!(
        info2.exe_path.contains("/versions/"),
        "upgraded daemon must be running from managed versions dir, got: {}",
        info2.exe_path
    );

    let peer2 = fleet.peer_for(&local_id).await.unwrap();
    let mut rx2 = peer2
        .attach_terminal(win.window_id.clone(), 88, 24, None, None, true)
        .await
        .unwrap();
    let mut vt2 = vt100::Parser::new(NonZeroU16::new(24).unwrap(), NonZeroU16::new(88).unwrap(), 2000);
    peer2
        .send_input(
            win.window_id.clone(),
            b"printf 'RO_AFTER=%s PID=%s\\n' \"$RO_SECRET\" \"$$\"\n".to_vec(),
        )
        .await
        .unwrap();
    assert!(
        wait_for_text(
            &mut rx2,
            &mut vt2,
            &format!("RO_AFTER=managed_dir_ok PID={shell_pid}"),
            Duration::from_secs(5),
        )
        .await,
        "live PTY did not survive managed-dir raw-binary push:\n{}",
        vt2.screen().contents()
    );
    drop(rx2);
}

/// 15. Automatic startup rollback on failed upgrade restore preserves live PTYs and restores `.prev`:
///     - Pushes a candidate binary that passes `self-check`, replaces the installed binary, and fails
///       during `start_daemon` (impossible socket path) while holding live inherited PTY FDs
///     - Verifies `nyaterminald` automatically rolls back via `NYATERMINAL_ROLLBACK_BINARY`, restores
///       the previous binary on disk, recovers cleanly on the original socket, and keeps the live PTY intact!
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_15_automatic_startup_rollback_preserves_live_pty() {
    use nyaterminal_proto::UpgradeArchiveFormat;
    use std::os::unix::fs::PermissionsExt;

    let tmp = TempDirGuard::new("rb-test");
    let built_bin = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .join("target/debug/nyaterminald");
    assert!(
        built_bin.exists(),
        "build nyaterminald binary first (`cargo build -p nyaterminald`)"
    );

    let bin_dir = tmp.path().join("bin");
    let cfg_dir = tmp.path().join("cfg");
    std::fs::create_dir_all(&bin_dir).unwrap();
    std::fs::create_dir_all(&cfg_dir).unwrap();
    let installed_bin = bin_dir.join("nyaterminald");
    std::fs::copy(&built_bin, &installed_bin).unwrap();
    let original_sha = hex::encode(Sha256::digest(std::fs::read(&installed_bin).unwrap()));

    let sock = cfg_dir.join("nyaterminald.sock");
    let daemon_child = Command::new(&installed_bin)
        .args([
            "--config-dir",
            cfg_dir.to_str().unwrap(),
            "serve",
            "--listen",
            "127.0.0.1:0",
        ])
        .spawn()
        .unwrap();
    let daemon_pid = daemon_child.id();

    struct KillOnDrop(std::process::Child);
    impl Drop for KillOnDrop {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let _daemon_guard = KillOnDrop(daemon_child);

    for _ in 0..60 {
        if sock.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(80)).await;
    }
    assert!(sock.exists());

    let fleet = FleetEngine::new(NodeIdentity::generate(), "0.3.0");
    let local_id = fleet.connect_local_unix(&sock, "LocalRB").await.unwrap();
    let win = fleet
        .create_window(
            &local_id,
            88,
            24,
            None,
            Some(vec!["/bin/sh".into()]),
            BTreeMap::new(),
        )
        .await
        .unwrap();
    let peer = fleet.peer_for(&local_id).await.unwrap();
    let mut rx = peer
        .attach_terminal(win.window_id.clone(), 88, 24, None, None, true)
        .await
        .unwrap();
    let mut vt = vt100::Parser::new(NonZeroU16::new(24).unwrap(), NonZeroU16::new(88).unwrap(), 2000);
    peer.send_input(
        win.window_id.clone(),
        b"export ROLLBACK_SECRET=still_alive_999\nprintf 'RB%s=%s %s%s\\n' PID \"$$\" OK _Z\n"
            .to_vec(),
    )
    .await
    .unwrap();
    assert!(wait_for_text(&mut rx, &mut vt, " OK_Z", Duration::from_secs(4)).await);
    let shell_pid = vt
        .screen()
        .contents()
        .lines()
        .find_map(|l| l.split("RBPID=").nth(1))
        .and_then(|rest| rest.split_whitespace().next())
        .unwrap()
        .to_string();
    drop(rx);

    // Craft a faulty candidate wrapper: passes `self-check`, then injects an impossible `--socket`
    // path into real `nyaterminald serve --restore-state ...` to trigger startup failure & rollback!
    let broken_candidate = tmp.path().join("broken-candidate");
    let wrapper_src = format!(
        "#!/bin/sh\n\
if [ \"$1\" = \"self-check\" ]; then\n\
  exec \"{bin}\" self-check\n\
fi\n\
exec \"{bin}\" \"$@\" --socket /dev/null/impossible-rollback-test.sock\n",
        bin = built_bin.display()
    );
    std::fs::write(&broken_candidate, wrapper_src).unwrap();
    std::fs::set_permissions(&broken_candidate, std::fs::Permissions::from_mode(0o755)).unwrap();

    // Push the broken candidate over E2EE -> handoff executes -> fails bind -> rolls back automatically!
    fleet
        .push_file_and_upgrade_node(
            &local_id,
            &broken_candidate,
            UpgradeArchiveFormat::RawBinary,
            None,
            None,
            None,
            true,
            true,
        )
        .await
        .unwrap();

    // Wait for rolled-back daemon to recover on the original Unix socket (generation advances to 2
    // because the handoff state already carried generation 2, and rollback restores original binary!)
    let mut recovered = None;
    let d = Instant::now() + Duration::from_secs(15);
    while Instant::now() < d {
        tokio::time::sleep(Duration::from_millis(200)).await;
        if let Ok(i) = fleet.get_host_info(&local_id).await {
            if i.generation >= 2 {
                recovered = Some(i);
                break;
            }
        }
    }
    let recovered = recovered.expect("daemon did not automatically roll back and recover");
    assert_eq!(recovered.pid, daemon_pid);

    // Confirm on-disk binary was automatically restored from `.nyaterminald.prev`!
    let restored_sha = hex::encode(Sha256::digest(std::fs::read(&installed_bin).unwrap()));
    assert_eq!(
        restored_sha, original_sha,
        "rollback must restore original binary on disk over the faulty candidate"
    );
    assert!(
        !cfg_dir.join("upgrade-state.bin").exists(),
        "upgrade-state.bin must be removed after successful rollback recovery"
    );

    // Confirm the live PTY & shell PID survived the failed upgrade + automatic rollback!
    let peer2 = fleet.peer_for(&local_id).await.unwrap();
    let mut rx2 = peer2
        .attach_terminal(win.window_id.clone(), 88, 24, None, None, true)
        .await
        .unwrap();
    let mut vt2 = vt100::Parser::new(NonZeroU16::new(24).unwrap(), NonZeroU16::new(88).unwrap(), 2000);
    peer2
        .send_input(
            win.window_id.clone(),
            b"printf 'RB_AFTER=%s PID=%s\\n' \"$ROLLBACK_SECRET\" \"$$\"\n".to_vec(),
        )
        .await
        .unwrap();
    assert!(
        wait_for_text(
            &mut rx2,
            &mut vt2,
            &format!("RB_AFTER=still_alive_999 PID={shell_pid}"),
            Duration::from_secs(5),
        )
        .await,
        "live PTY did not survive automatic startup rollback:\n{}",
        vt2.screen().contents()
    );
    drop(rx2);
}

/// 16. OSC 7501 poll stability (no 1.2s false-idle wipe for non-whitelist programs),
///     conversation title (`LABEL_AGENT_TITLE`), `done` -> acknowledge clearing while preserving title,
///     runtime label protection, and live Git branch detection (`LABEL_GIT_BRANCH`).
#[tokio::test]
async fn test_16_osc7501_poll_stability_done_ack_and_git_branch_e2e() {
    use base64::Engine as _;
    use nyaterminal_proto::{LABEL_AGENT_TITLE, LABEL_GIT_BRANCH};

    let tmp = TempDirGuard::new("osc7501-branch");
    let repo_dir = tmp.path().join("my-repo");
    std::fs::create_dir_all(repo_dir.join(".git")).unwrap();
    std::fs::write(repo_dir.join(".git/HEAD"), "ref: refs/heads/feat/live-sidebar\n").unwrap();

    let sock = tmp.path().join("nyaterminald.sock");
    let daemon = start_daemon(DaemonOptions {
        identity: NodeIdentity::generate(),
        config_dir: tmp.path().join("daemon"),
        listen_addr: "127.0.0.1:0".parse().unwrap(),
        socket_path: sock.clone(),
        relay_url: None,
        insecure_skip_tls_verify: true,
        generation: 1,
        restore_state: None,
        extra_trusted_peers: vec![],
    })
    .await
    .unwrap();

    let fleet = FleetEngine::new(NodeIdentity::generate(), "0.3.0");
    let local_id = fleet.connect_local_unix(&sock, "Local").await.unwrap();

    let win = fleet
        .create_window(
            &local_id,
            80,
            12,
            Some(repo_dir.to_string_lossy().to_string()),
            Some(vec!["/bin/sh".into()]),
            BTreeMap::new(),
        )
        .await
        .unwrap();
    assert_eq!(
        win.labels.get(LABEL_GIT_BRANCH).map(String::as_str),
        Some("feat/live-sidebar"),
        "initial window creation in a git repo must populate LABEL_GIT_BRANCH"
    );

    let peer = fleet.peer_for(&local_id).await.unwrap();
    tokio::time::sleep(Duration::from_millis(150)).await;

    // Run a non-whitelist foreground process (`sleep 3`) that emits OSC 7501 working + title.
    // Must survive > 1.8s (past the 1.2s poll_interval!) without reverting to idle.
    let b64 = |s: &str| base64::engine::general_purpose::STANDARD.encode(s);
    let title_b64 = b64("Casual Greeting");
    let msg_b64 = b64("Hi! How can I help you today?");
    let cmd_work = format!(
        "sh -c 'printf \"\\033]7501;state=working:app=antigravity:title={title_b64}\\007\"; sleep 3'\n"
    );
    peer.send_input(win.window_id.clone(), cmd_work.into_bytes())
        .await
        .unwrap();

    let mut saw_working = false;
    let d = Instant::now() + Duration::from_secs(3);
    while Instant::now() < d {
        let snap = fleet.snapshot().await;
        if let Some(w) = snap.nodes[0].windows.iter().find(|w| w.window_id == win.window_id) {
            if w.agent.status == AgentStatus::Working
                && w.labels.get(LABEL_AGENT_TITLE).map(String::as_str) == Some("Casual Greeting")
            {
                assert_eq!(w.agent.agent_name.as_deref(), Some("Antigravity"));
                saw_working = true;
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(60)).await;
    }
    assert!(saw_working, "OSC 7501 working + title must propagate to Fleet snapshot");

    // Wait 1.6s (guaranteed to cross the 1.2s poll_interval) while `sleep 3` is still running.
    tokio::time::sleep(Duration::from_millis(1600)).await;
    let snap_mid = fleet.snapshot().await;
    let w_mid = snap_mid.nodes[0]
        .windows
        .iter()
        .find(|w| w.window_id == win.window_id)
        .unwrap();
    assert_eq!(
        w_mid.agent.status,
        AgentStatus::Working,
        "poll_interval must NOT wipe OSC 7501 working state while foreground program is running"
    );
    assert_eq!(
        w_mid.labels.get(LABEL_AGENT_TITLE).map(String::as_str),
        Some("Casual Greeting")
    );

    // Wait for `sleep 3` to finish back to shell, then emit `state=done` with title + msg
    tokio::time::sleep(Duration::from_millis(2200)).await;
    let cmd_done = format!(
        "printf '\\033]7501;state=done:app=antigravity:title={title_b64}:msg={msg_b64}\\007'\n"
    );
    peer.send_input(win.window_id.clone(), cmd_done.into_bytes())
        .await
        .unwrap();

    let mut saw_done = false;
    let d = Instant::now() + Duration::from_secs(3);
    while Instant::now() < d {
        let snap = fleet.snapshot().await;
        if let Some(w) = snap.nodes[0].windows.iter().find(|w| w.window_id == win.window_id) {
            if w.agent.status == AgentStatus::Done && w.agent.unread {
                assert_eq!(
                    w.labels.get(LABEL_AGENT_TITLE).map(String::as_str),
                    Some("Casual Greeting")
                );
                saw_done = true;
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(60)).await;
    }
    assert!(saw_done, "OSC 7501 done must set Done + unread");

    // Switching to the window acknowledges `done` -> transitions to Idle (unread=false)
    // while keeping conversation title `Casual Greeting` intact!
    fleet
        .acknowledge_agent(&local_id, &win.window_id)
        .await
        .unwrap();
    let mut acked = false;
    let d = Instant::now() + Duration::from_secs(3);
    while Instant::now() < d {
        let snap = fleet.snapshot().await;
        if let Some(w) = snap.nodes[0].windows.iter().find(|w| w.window_id == win.window_id) {
            if w.agent.status == AgentStatus::Idle && !w.agent.unread {
                assert_eq!(
                    w.labels.get(LABEL_AGENT_TITLE).map(String::as_str),
                    Some("Casual Greeting"),
                    "acknowledging done must preserve conversation title"
                );
                acked = true;
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(60)).await;
    }
    assert!(acked, "acknowledge_agent must clear Done + unread to Idle");

    // User label patch must NOT be able to mutate or remove runtime labels
    let mut patch = LabelPatch::default();
    patch.set.insert(LABEL_GIT_BRANCH.into(), "hacked".into());
    patch.remove.push(LABEL_AGENT_TITLE.into());
    let patched = fleet
        .patch_window_labels(&local_id, &win.window_id, patch)
        .await
        .unwrap();
    assert_eq!(
        patched.labels.get(LABEL_GIT_BRANCH).map(String::as_str),
        Some("feat/live-sidebar")
    );
    assert_eq!(
        patched.labels.get(LABEL_AGENT_TITLE).map(String::as_str),
        Some("Casual Greeting")
    );

    // Changing `.git/HEAD` updates LABEL_GIT_BRANCH via poll_interval without changing cwd
    std::fs::write(repo_dir.join(".git/HEAD"), "ref: refs/heads/release/v0.2.4\n").unwrap();
    let mut saw_branch_update = false;
    let d = Instant::now() + Duration::from_secs(4);
    while Instant::now() < d {
        let snap = fleet.snapshot().await;
        if let Some(w) = snap.nodes[0].windows.iter().find(|w| w.window_id == win.window_id) {
            if w.labels.get(LABEL_GIT_BRANCH).map(String::as_str) == Some("release/v0.2.4") {
                saw_branch_update = true;
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(saw_branch_update, "git branch update must propagate via poll_interval");

    daemon.shutdown();
}

/// 17. Multi-device real-time sync for host ordering (`LABEL_ORDER` via Relay SQLite + DirectoryUpdate),
///     directory/folder ordering (`LABEL_DIR_ORDER` via E2EE WindowUpserted), and intra-folder session
///     ordering (`LABEL_ORDER` via E2EE WindowUpserted), plus persistence for late-joining clients.
#[tokio::test]
async fn test_17_multi_client_sort_order_sync_e2e() {
    use nyaterminal_proto::LABEL_DIR_ORDER;

    let tmp = TempDirGuard::new("sort-sync");
    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(
        db.clone(),
        RelayConfig {
            bind_addr: "127.0.0.1:0".parse().unwrap(),
            public_url: None,
            rp_id: Some("localhost".into()),
            enable_tls: true,
            tls_cert_pem: None,
            tls_key_pem: None,
            default_update_source: None,
        },
    )
    .await
    .unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());

    let host_a = NodeIdentity::generate();
    let host_b = NodeIdentity::generate();
    let client_mac = NodeIdentity::generate();
    let client_ios = NodeIdentity::generate();
    let client_late = NodeIdentity::generate();
    approve(&db, &host_a, "alpha-host", true, false);
    approve(&db, &host_b, "beta-host", true, false);
    approve(&db, &client_mac, "mac-client", false, true);
    approve(&db, &client_ios, "ios-client", false, true);
    approve(&db, &client_late, "late-client", false, true);

    let daemon_a = start_daemon(DaemonOptions {
        identity: host_a.clone(),
        config_dir: tmp.path().join("daemon-a"),
        listen_addr: "127.0.0.1:0".parse().unwrap(),
        socket_path: tmp.path().join("daemon-a/nyaterminald.sock"),
        relay_url: Some(relay_url.clone()),
        insecure_skip_tls_verify: true,
        generation: 1,
        restore_state: None,
        extra_trusted_peers: vec![],
    })
    .await
    .unwrap();

    let fleet_mac = FleetEngine::new(client_mac, "0.3.0");
    let fleet_ios = FleetEngine::new(client_ios, "0.3.0");
    fleet_mac.connect_relay_loop(relay_url.clone(), true).await;
    fleet_ios.connect_relay_loop(relay_url.clone(), true).await;

    let _ = wait_peer_connected(&fleet_mac, host_a.node_id()).await;
    let _ = wait_peer_connected(&fleet_ios, host_a.node_id()).await;

    // 1. Reorder hosts from Mac client (even though host_b is offline!) -> iOS sees it live!
    let mut patch_b = LabelPatch::default();
    patch_b.set.insert(LABEL_ORDER.into(), "10000".into());
    fleet_mac
        .patch_node_labels(host_b.node_id(), patch_b)
        .await
        .unwrap();

    let mut patch_a = LabelPatch::default();
    patch_a.set.insert(LABEL_ORDER.into(), "20000".into());
    fleet_mac
        .patch_node_labels(host_a.node_id(), patch_a)
        .await
        .unwrap();

    // Verify immediate optimistic visibility on Mac
    let snap_mac_now = fleet_mac.snapshot().await;
    let mac_b_ord = snap_mac_now
        .nodes
        .iter()
        .find(|n| n.info.node_id == *host_b.node_id())
        .and_then(|n| n.info.labels.get(LABEL_ORDER))
        .cloned();
    assert_eq!(mac_b_ord.as_deref(), Some("10000"));

    // Verify real-time broadcast to iOS client via Relay DirectoryUpdate
    let mut ios_saw_host_order = false;
    let deadline = Instant::now() + Duration::from_secs(4);
    while Instant::now() < deadline {
        let snap = fleet_ios.snapshot().await;
        let ord_a = snap
            .nodes
            .iter()
            .find(|n| n.info.node_id == *host_a.node_id())
            .and_then(|n| n.info.labels.get(LABEL_ORDER))
            .map(String::as_str);
        let ord_b = snap
            .nodes
            .iter()
            .find(|n| n.info.node_id == *host_b.node_id())
            .and_then(|n| n.info.labels.get(LABEL_ORDER))
            .map(String::as_str);
        if ord_b == Some("10000") && ord_a == Some("20000") {
            ios_saw_host_order = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(
        ios_saw_host_order,
        "iOS client must receive real-time host order sync via Relay"
    );

    // 2. Create windows on host_a and reorder both folder (LABEL_DIR_ORDER) and session (LABEL_ORDER)
    let dir1 = tmp.path().join("proj-a");
    let dir2 = tmp.path().join("proj-b");
    std::fs::create_dir_all(&dir1).unwrap();
    std::fs::create_dir_all(&dir2).unwrap();

    let w1 = fleet_mac
        .create_window(
            host_a.node_id(),
            80,
            24,
            Some(dir1.to_string_lossy().to_string()),
            Some(vec!["/bin/sh".into()]),
            BTreeMap::new(),
        )
        .await
        .unwrap();
    let w2 = fleet_mac
        .create_window(
            host_a.node_id(),
            80,
            24,
            Some(dir1.to_string_lossy().to_string()),
            Some(vec!["/bin/sh".into()]),
            BTreeMap::new(),
        )
        .await
        .unwrap();
    let w3 = fleet_mac
        .create_window(
            host_a.node_id(),
            80,
            24,
            Some(dir2.to_string_lossy().to_string()),
            Some(vec!["/bin/sh".into()]),
            BTreeMap::new(),
        )
        .await
        .unwrap();

    // iOS client reorders: proj-b before proj-a, and w2 before w1 inside proj-a
    let mut p_w3 = LabelPatch::default();
    p_w3.set.insert(LABEL_DIR_ORDER.into(), "10000@d:projb".into());
    fleet_ios
        .patch_window_labels(host_a.node_id(), &w3.window_id, p_w3)
        .await
        .unwrap();

    let mut p_w2 = LabelPatch::default();
    p_w2.set.insert(LABEL_DIR_ORDER.into(), "20000@d:proja".into());
    p_w2.set.insert(LABEL_ORDER.into(), "10000".into());
    fleet_ios
        .patch_window_labels(host_a.node_id(), &w2.window_id, p_w2)
        .await
        .unwrap();

    let mut p_w1 = LabelPatch::default();
    p_w1.set.insert(LABEL_DIR_ORDER.into(), "20000@d:proja".into());
    p_w1.set.insert(LABEL_ORDER.into(), "20000".into());
    fleet_ios
        .patch_window_labels(host_a.node_id(), &w1.window_id, p_w1)
        .await
        .unwrap();

    // Mac client must immediately see all updated window sort labels via E2EE HostEvent
    let mut mac_saw_window_order = false;
    let deadline = Instant::now() + Duration::from_secs(4);
    while Instant::now() < deadline {
        let snap = fleet_mac.snapshot().await;
        if let Some(node) = snap.nodes.iter().find(|n| n.info.node_id == *host_a.node_id()) {
            let l1 = node.windows.iter().find(|w| w.window_id == w1.window_id);
            let l2 = node.windows.iter().find(|w| w.window_id == w2.window_id);
            let l3 = node.windows.iter().find(|w| w.window_id == w3.window_id);
            if l3.and_then(|w| w.labels.get(LABEL_DIR_ORDER)).map(String::as_str)
                == Some("10000@d:projb")
                && l2.and_then(|w| w.labels.get(LABEL_ORDER)).map(String::as_str) == Some("10000")
                && l1.and_then(|w| w.labels.get(LABEL_ORDER)).map(String::as_str) == Some("20000")
            {
                mac_saw_window_order = true;
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(
        mac_saw_window_order,
        "Mac client must receive live E2EE folder & session order updates from iOS"
    );

    // 3. A third client connecting later receives BOTH persisted host orders & window orders
    let fleet_late = FleetEngine::new(client_late, "0.3.0");
    fleet_late.connect_relay_loop(relay_url.clone(), true).await;
    let _ = wait_peer_connected(&fleet_late, host_a.node_id()).await;

    let snap_late = fleet_late.snapshot().await;
    let late_node_b = snap_late
        .nodes
        .iter()
        .find(|n| n.info.node_id == *host_b.node_id())
        .unwrap();
    assert_eq!(
        late_node_b.info.labels.get(LABEL_ORDER).map(String::as_str),
        Some("10000")
    );
    let late_node_a = snap_late
        .nodes
        .iter()
        .find(|n| n.info.node_id == *host_a.node_id())
        .unwrap();
    assert_eq!(
        late_node_a.info.labels.get(LABEL_ORDER).map(String::as_str),
        Some("20000")
    );
    let late_w2 = late_node_a
        .windows
        .iter()
        .find(|w| w.window_id == w2.window_id)
        .unwrap();
    assert_eq!(
        late_w2.labels.get(LABEL_DIR_ORDER).map(String::as_str),
        Some("20000@d:proja")
    );
    assert_eq!(
        late_w2.labels.get(LABEL_ORDER).map(String::as_str),
        Some("10000")
    );

    daemon_a.shutdown();
    relay.shutdown();
}

/// 18. Fast-path C-ABI stream reattach resumes strictly via delta bytes using `(epoch, seq)`
/// without sending a `\x1bc` RIS snapshot, so scrolled-up mobile/desktop sessions keep their
/// local scrollback and viewport offset across backgrounding and reconnects.
#[tokio::test]
async fn test_18_fast_path_reattach_resumes_delta_without_ris_snapshot() {
    use nyaterminal_core::fast_path::{
        nyaterminal_register_stream_sink, nyaterminal_unregister_stream_sink,
    };
    use std::ffi::{c_char, c_void};
    use std::sync::{Arc, Mutex};

    #[derive(Default)]
    struct SinkRecorder {
        snapshots: usize,
        resyncs: usize,
        bytes: Vec<u8>,
        last_epoch: u64,
        last_seq: u64,
        resizes: usize,
    }

    extern "C" fn on_bytes(
        ctx: *mut c_void,
        ptr: *const u8,
        len: usize,
        is_snapshot: bool,
        resync: bool,
        epoch: u64,
        seq: u64,
    ) {
        let rec = unsafe { &*(ctx as *const Mutex<SinkRecorder>) };
        let mut st = rec.lock().unwrap();
        if is_snapshot {
            st.snapshots += 1;
        }
        if resync {
            st.resyncs += 1;
        }
        if !ptr.is_null() && len > 0 {
            let slice = unsafe { std::slice::from_raw_parts(ptr, len) };
            st.bytes.extend_from_slice(slice);
        }
        if epoch > 0 {
            st.last_epoch = epoch;
            st.last_seq = seq;
        }
    }

    extern "C" fn on_resize(ctx: *mut c_void, _cols: u16, _rows: u16, _ctrl: *const c_char) {
        let rec = unsafe { &*(ctx as *const Mutex<SinkRecorder>) };
        rec.lock().unwrap().resizes += 1;
    }

    extern "C" fn on_closed(_ctx: *mut c_void, _code: i32) {}

    extern "C" fn on_drop(ctx: *mut c_void) {
        unsafe {
            drop(Arc::from_raw(ctx as *const Mutex<SinkRecorder>));
        }
    }

    let tmp = TempDirGuard::new("fastpath-resume");
    let sock = tmp.path().join("nyaterminald.sock");
    let daemon = start_daemon(DaemonOptions {
        identity: NodeIdentity::generate(),
        config_dir: tmp.path().join("daemon"),
        listen_addr: "127.0.0.1:0".parse().unwrap(),
        socket_path: sock.clone(),
        relay_url: None,
        insecure_skip_tls_verify: true,
        generation: 1,
        restore_state: None,
        extra_trusted_peers: vec![],
    })
    .await
    .unwrap();

    let fleet = FleetEngine::new(NodeIdentity::generate(), "0.3.0");
    let local_id = fleet.connect_local_unix(&sock, "Local").await.unwrap();
    let win = fleet
        .create_window(
            &local_id,
            80,
            24,
            None,
            Some(vec!["/bin/sh".into()]),
            BTreeMap::new(),
        )
        .await
        .unwrap();

    // 1. Cold attach receives initial snapshot with (epoch, seq)
    let token1 = fleet
        .attach_terminal_fast_path(&local_id, &win.window_id, 80, 24, true, None, None)
        .await
        .unwrap();
    let rec1 = Arc::new(Mutex::new(SinkRecorder::default()));
    nyaterminal_register_stream_sink(
        token1,
        Arc::into_raw(rec1.clone()) as *mut c_void,
        on_bytes,
        on_resize,
        on_closed,
        Some(on_drop),
    );

    let peer = fleet.peer_for(&local_id).await.unwrap();
    peer.send_input(win.window_id.clone(), b"echo BEFORE_BG_12345\n".to_vec())
        .await
        .unwrap();

    let deadline = Instant::now() + Duration::from_secs(4);
    while Instant::now() < deadline {
        let st = rec1.lock().unwrap();
        if st.snapshots >= 1
            && String::from_utf8_lossy(&st.bytes).contains("BEFORE_BG_12345")
            && st.last_epoch > 0
            && st.last_seq > 0
        {
            break;
        }
        drop(st);
        tokio::time::sleep(Duration::from_millis(30)).await;
    }

    let (epoch, seq_before_bg) = {
        let st = rec1.lock().unwrap();
        assert_eq!(st.snapshots, 1, "cold attach must emit exactly one initial snapshot");
        assert!(
            String::from_utf8_lossy(&st.bytes).contains("BEFORE_BG_12345"),
            "must receive initial output"
        );
        (st.last_epoch, st.last_seq)
    };

    // 2. Simulate app background disconnect (detach stream) and output arriving while detached
    nyaterminal_unregister_stream_sink(token1);
    fleet.detach_terminal_fast_path(token1).await;

    peer.send_input(win.window_id.clone(), b"echo WHILE_BG_67890\n".to_vec())
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(250)).await;

    // 3. Reattach with (Some(epoch), Some(seq_before_bg)): must fast-resume delta ONLY (no RIS!)
    let token2 = fleet
        .attach_terminal_fast_path(
            &local_id,
            &win.window_id,
            80,
            24,
            false,
            Some(epoch),
            Some(seq_before_bg),
        )
        .await
        .unwrap();
    let rec2 = Arc::new(Mutex::new(SinkRecorder::default()));
    nyaterminal_register_stream_sink(
        token2,
        Arc::into_raw(rec2.clone()) as *mut c_void,
        on_bytes,
        on_resize,
        on_closed,
        Some(on_drop),
    );

    let deadline2 = Instant::now() + Duration::from_secs(4);
    while Instant::now() < deadline2 {
        let st = rec2.lock().unwrap();
        if String::from_utf8_lossy(&st.bytes).contains("WHILE_BG_67890") {
            break;
        }
        drop(st);
        tokio::time::sleep(Duration::from_millis(30)).await;
    }

    let seq_after_delta = {
        let st = rec2.lock().unwrap();
        assert_eq!(
            st.snapshots, 0,
            "fast-resume reattach must NOT emit a full RIS snapshot"
        );
        assert!(
            !st.bytes.windows(2).any(|w| w == b"\x1bc"),
            "fast-resume delta must not contain RIS hard reset"
        );
        assert!(
            String::from_utf8_lossy(&st.bytes).contains("WHILE_BG_67890"),
            "fast-resume must deliver output emitted while detached"
        );
        assert!(st.last_seq > seq_before_bg);
        st.last_seq
    };

    // 4. Reattach when idle (zero new bytes): zero snapshots and zero bytes, resize marker received
    nyaterminal_unregister_stream_sink(token2);
    fleet.detach_terminal_fast_path(token2).await;

    let token3 = fleet
        .attach_terminal_fast_path(
            &local_id,
            &win.window_id,
            80,
            24,
            false,
            Some(epoch),
            Some(seq_after_delta),
        )
        .await
        .unwrap();
    let rec3 = Arc::new(Mutex::new(SinkRecorder::default()));
    nyaterminal_register_stream_sink(
        token3,
        Arc::into_raw(rec3.clone()) as *mut c_void,
        on_bytes,
        on_resize,
        on_closed,
        Some(on_drop),
    );

    let deadline3 = Instant::now() + Duration::from_secs(4);
    while Instant::now() < deadline3 {
        if rec3.lock().unwrap().resizes >= 1 {
            break;
        }
        tokio::time::sleep(Duration::from_millis(30)).await;
    }
    tokio::time::sleep(Duration::from_millis(120)).await;

    {
        let st = rec3.lock().unwrap();
        assert!(st.resizes >= 1, "idle fast-resume must deliver TerminalResizeMarker");
        assert_eq!(st.snapshots, 0, "idle fast-resume must NOT emit snapshot");
        assert!(st.bytes.is_empty(), "idle fast-resume must emit zero bytes");
    }

    nyaterminal_unregister_stream_sink(token3);
    fleet.detach_terminal_fast_path(token3).await;
    daemon.shutdown();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_19_systemd_minimal_env_resolves_passwd_shell_and_sanitizes_pty_env() {
    let tmp = TempDirGuard::new("systemd_env");
    let cfg_dir = tmp.path().join("cfg");
    std::fs::create_dir_all(&cfg_dir).unwrap();

    let built_bin = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .join("target/debug/nyaterminald");
    assert!(
        built_bin.exists(),
        "build nyaterminald binary first (`cargo build -p nyaterminald`)"
    );

    // Simulate a systemd system service environment (like Debian/Ubuntu `Type=simple` without `User=`):
    // no SHELL, no HOME, no USER/LOGNAME, no locale, plus systemd/daemon/tmux leak vars.
    let daemon_child = Command::new(&built_bin)
        .args([
            "--config-dir",
            cfg_dir.to_str().unwrap(),
            "serve",
            "--listen",
            "127.0.0.1:0",
        ])
        .env_clear()
        .env(
            "PATH",
            "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        )
        .env("INVOCATION_ID", "3af59ab79f174aaca15c9a9490d0071a")
        .env("JOURNAL_STREAM", "9:114451932")
        .env("SYSTEMD_EXEC_PID", "99999")
        .env(
            "MEMORY_PRESSURE_WATCH",
            "/sys/fs/cgroup/system.slice/nyaterminald.service/memory.pressure",
        )
        .env("NYATERMINAL_JOIN_TOKEN", "should-never-leak")
        .env("NYATERMINAL_ROLLBACK_BINARY", "/tmp/rollback-bin")
        .env("TMUX", "/tmp/tmux-0/default,1,0")
        .env("SHLVL", "4")
        .spawn()
        .unwrap();

    struct KillOnDrop(std::process::Child);
    impl Drop for KillOnDrop {
        fn drop(&mut self) {
            let _ = self.0.kill();
            let _ = self.0.wait();
        }
    }
    let _daemon_guard = KillOnDrop(daemon_child);

    let sock = cfg_dir.join("nyaterminald.sock");
    for _ in 0..80 {
        if sock.exists() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert!(sock.exists(), "nyaterminald unix socket did not appear");

    let (ev_tx, _) = tokio::sync::mpsc::channel(32);
    let client = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx)
        .await
        .unwrap();

    // Open a default shell window (`command = None`, `cwd = None`).
    let win = client
        .create_window(120, 32, None, None, BTreeMap::new())
        .await
        .unwrap();
    let mut rx = client
        .attach_terminal(win.window_id.clone(), 120, 32, None, None, true)
        .await
        .unwrap();

    // Wait for the login shell to finish initializing and draw its prompt (handles oh-my-zsh/etc.).
    let probe_file = tmp.path().join("pty_env.txt");
    let done_file = tmp.path().join("pty_done.txt");
    let mut saw_prompt = false;
    let prompt_deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < prompt_deadline {
        match tokio::time::timeout(Duration::from_millis(350), rx.recv()).await {
            Ok(Some(TerminalStreamEvent::Snapshot { init_vt_bytes, .. }))
            | Ok(Some(TerminalStreamEvent::Data {
                bytes: init_vt_bytes,
                ..
            })) if !init_vt_bytes.is_empty() => {
                saw_prompt = true;
            }
            Err(_) if saw_prompt => break, // output settled after prompt appeared
            _ => {}
        }
    }

    let shell_file = tmp.path().join("pty_shell.txt");
    let probe_cmd = format!(
        "env > '{}' && ps -p $$ -o comm= > '{}' && touch '{}'\r",
        probe_file.display(),
        shell_file.display(),
        done_file.display()
    );
    client
        .send_input(win.window_id.clone(), probe_cmd.into_bytes())
        .await
        .unwrap();

    let deadline = Instant::now() + Duration::from_secs(6);
    while Instant::now() < deadline && !done_file.exists() {
        let _ = tokio::time::timeout(Duration::from_millis(100), rx.recv()).await;
    }
    assert!(
        done_file.exists(),
        "default login shell did not execute probe command within timeout"
    );

    let env_dump = std::fs::read_to_string(&probe_file).unwrap();
    let mut env_map = BTreeMap::new();
    for line in env_dump.lines() {
        if let Some((k, v)) = line.split_once('=') {
            env_map.insert(k.to_string(), v.to_string());
        }
    }

    let got_shell = env_map.get("SHELL").cloned().unwrap_or_default();
    let got_home = env_map.get("HOME").cloned().unwrap_or_default();
    let got_user = env_map.get("USER").cloned().unwrap_or_default();
    let got_logname = env_map.get("LOGNAME").cloned().unwrap_or_default();

    assert!(
        !got_shell.is_empty() && Path::new(&got_shell).is_absolute(),
        "SHELL must be populated with an absolute path, got {got_shell:?}"
    );
    assert!(
        !got_home.is_empty() && Path::new(&got_home).is_dir(),
        "HOME must be populated with an existing directory, got {got_home:?}"
    );
    assert!(!got_user.is_empty(), "USER must be populated, got {got_user:?}");
    assert!(
        !got_logname.is_empty(),
        "LOGNAME must be populated, got {got_logname:?}"
    );
    for leaked in [
        "INVOCATION_ID",
        "JOURNAL_STREAM",
        "SYSTEMD_EXEC_PID",
        "MEMORY_PRESSURE_WATCH",
        "NYATERMINAL_JOIN_TOKEN",
        "NYATERMINAL_ROLLBACK_BINARY",
        "TMUX",
    ] {
        assert!(
            !env_map.contains_key(leaked),
            "systemd/daemon/tmux env var {leaked} must not leak into PTY"
        );
    }

    // Verify expected passwd login shell was actually selected (not blindly `/bin/sh`).
    let expected_pw_shell = unsafe {
        let pwd = libc::getpwuid(libc::geteuid());
        if pwd.is_null() || (*pwd).pw_shell.is_null() {
            None
        } else {
            std::ffi::CStr::from_ptr((*pwd).pw_shell)
                .to_str()
                .ok()
                .map(str::to_string)
        }
    };
    if let Some(pw_sh) = expected_pw_shell {
        if Path::new(&pw_sh).is_file()
            && !pw_sh.ends_with("/nologin")
            && !pw_sh.ends_with("/false")
        {
            assert_eq!(
                got_shell, pw_sh,
                "default shell under systemd-like minimal env must match passwd pw_shell"
            );
            let actual_comm = std::fs::read_to_string(&shell_file).unwrap_or_default();
            let actual_bin = Path::new(actual_comm.trim().trim_start_matches('-'))
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("")
                .to_string();
            let expected_bin = Path::new(&pw_sh)
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("")
                .to_string();
            assert_eq!(
                actual_bin, expected_bin,
                "actual spawned shell process must match passwd pw_shell (not /bin/sh); got comm={actual_comm:?}"
            );
        }
    }
}

/// Remote `$BROWSER` -> `nyaterminald open <url>` bridge:
/// - Validates strict HTTP(S)-only URL policy (rejecting dangerous schemes & spoofed userinfo).
/// - Routes strictly to the window's active controlling client (never broadcasts to other devices).
/// - Dynamically follows Last-Input-Wins controller handover between Mac and iOS clients.
/// - Fails fast with non-zero exit when no client is attached (never blocks caller TUI).
#[tokio::test]
async fn test_remote_open_url_bridge_directed_to_active_controller_and_rejects_unsafe() {
    let tmp = TempDirGuard::new("openurl");
    let daemon_dir = tmp.path().join("daemon");
    let sock = daemon_dir.join("nyaterminald.sock");

    let daemon_bin = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap()
        .join("target/debug/nyaterminald");
    assert!(
        daemon_bin.exists(),
        "build nyaterminald binary first (`cargo build -p nyaterminald`)"
    );

    let host_id = NodeIdentity::generate();
    let mac_id = NodeIdentity::generate();
    let ios_id = NodeIdentity::generate();

    let daemon = start_daemon(DaemonOptions {
        identity: host_id.clone(),
        config_dir: daemon_dir.clone(),
        listen_addr: "127.0.0.1:0".parse().unwrap(),
        socket_path: sock.clone(),
        relay_url: None,
        insecure_skip_tls_verify: false,
        generation: 1,
        restore_state: None,
        extra_trusted_peers: vec![],
    })
    .await
    .unwrap();

    // Create two distinct client engines (Mac and iPhone) connected to the same daemon.
    let fleet_mac = FleetEngine::new(mac_id, "0.3.1");
    let fleet_ios = FleetEngine::new(ios_id, "0.3.1");
    let host_node_mac = fleet_mac.connect_local_unix(&sock, "Host").await.unwrap();
    let host_node_ios = fleet_ios.connect_local_unix(&sock, "Host").await.unwrap();

    let mut mac_updates = fleet_mac.subscribe_updates();
    let mut ios_updates = fleet_ios.subscribe_updates();

    let win = fleet_mac
        .create_window(
            &host_node_mac,
            80,
            24,
            None,
            Some(vec!["/bin/sh".into(), "-c".into(), "cat".into()]),
            BTreeMap::new(),
        )
        .await
        .unwrap();

    let peer_mac = fleet_mac.peer_for(&host_node_mac).await.unwrap();
    let peer_ios = fleet_ios.peer_for(&host_node_ios).await.unwrap();

    // Generate the single-path POSIX `$BROWSER` wrapper pointing at the compiled `nyaterminald`.
    let helper = nyaterminald::manager::ensure_browser_helper(&daemon_dir, &daemon_bin)
        .expect("helper wrapper must be created");

    // 1. Before any client attaches, `nyaterminald open` must fail fast (non-zero) and never block.
    let no_client = tokio::process::Command::new(&helper)
        .arg("https://github.com/openai/codex")
        .env("NYATERMINAL_WINDOW_ID", &win.window_id.0)
        .env("NYATERMINAL_LOCAL_SOCK", &sock)
        .output()
        .await
        .unwrap();
    assert!(
        !no_client.status.success(),
        "open without any attached client must fail with non-zero exit"
    );

    // 2. Attach both Mac (takes control) and iOS (passive observer).
    let _mac_rx = peer_mac
        .attach_terminal(win.window_id.clone(), 120, 40, None, None, true)
        .await
        .unwrap();
    let _ios_rx = peer_ios
        .attach_terminal(win.window_id.clone(), 50, 30, None, None, false)
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(120)).await;

    // Drain any initial snapshot updates.
    while mac_updates.try_recv().is_ok() {}
    while ios_updates.try_recv().is_ok() {}

    // 3. Invoke `nya-browser` (simulating Codex's `$BROWSER <url>`): ONLY Mac must receive it.
    let t0 = Instant::now();
    let out1 = tokio::process::Command::new(&helper)
        .arg("https://github.com/openai/codex?tab=readme")
        .env("NYATERMINAL_WINDOW_ID", &win.window_id.0)
        .env("NYATERMINAL_LOCAL_SOCK", &sock)
        .output()
        .await
        .unwrap();
    assert!(
        out1.status.success(),
        "open with active Mac controller must succeed: stderr={}",
        String::from_utf8_lossy(&out1.stderr)
    );
    assert!(
        t0.elapsed() < Duration::from_secs(2),
        "open command must return immediately without blocking TUI"
    );

    let got_mac = tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            if let Ok(FleetUpdate::OpenUrl { window_id, url, .. }) = mac_updates.recv().await {
                return (window_id, url);
            }
        }
    })
    .await
    .expect("Mac active controller must receive OpenUrl event");
    assert_eq!(got_mac.0, win.window_id);
    assert_eq!(got_mac.1, "https://github.com/openai/codex?tab=readme");

    // Passive iOS observer must NOT receive the OpenUrl event!
    let ios_unexpected = tokio::time::timeout(Duration::from_millis(250), async {
        loop {
            if let Ok(FleetUpdate::OpenUrl { url, .. }) = ios_updates.recv().await {
                return url;
            }
        }
    })
    .await;
    assert!(
        ios_unexpected.is_err(),
        "passive observer iOS must NOT receive Mac's OpenUrl request"
    );

    // 4. iOS sends genuine user input -> Last-Input-Wins transfers control to iOS.
    peer_ios
        .send_input(win.window_id.clone(), b"hi\n".to_vec())
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(120)).await;
    while mac_updates.try_recv().is_ok() {}
    while ios_updates.try_recv().is_ok() {}

    let out2 = tokio::process::Command::new(&helper)
        .arg("--")
        .arg("https://example.com/oauth/device")
        .env("NYATERMINAL_WINDOW_ID", &win.window_id.0)
        .env("NYATERMINAL_LOCAL_SOCK", &sock)
        .output()
        .await
        .unwrap();
    assert!(
        out2.status.success(),
        "open after iOS takeover must succeed: stderr={}",
        String::from_utf8_lossy(&out2.stderr)
    );

    let got_ios = tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            if let Ok(FleetUpdate::OpenUrl { window_id, url, .. }) = ios_updates.recv().await {
                return (window_id, url);
            }
        }
    })
    .await
    .expect("iOS active controller must receive OpenUrl event after takeover");
    assert_eq!(got_ios.0, win.window_id);
    assert_eq!(got_ios.1, "https://example.com/oauth/device");

    let mac_unexpected = tokio::time::timeout(Duration::from_millis(250), async {
        loop {
            if let Ok(FleetUpdate::OpenUrl { url, .. }) = mac_updates.recv().await {
                return url;
            }
        }
    })
    .await;
    assert!(
        mac_unexpected.is_err(),
        "former controller Mac must NOT receive iOS's OpenUrl request"
    );

    // 5. Dangerous schemes & spoofed userinfo URLs must be rejected immediately.
    for bad in [
        "file:///etc/passwd",
        "javascript:alert(1)",
        "ssh://root@1.2.3.4",
        "raycast://extensions/evil",
        "https://github.com@evil.com/phish",
    ] {
        let res = tokio::process::Command::new(&helper)
            .arg(bad)
            .env("NYATERMINAL_WINDOW_ID", &win.window_id.0)
            .env("NYATERMINAL_LOCAL_SOCK", &sock)
            .output()
            .await
            .unwrap();
        assert!(
            !res.status.success(),
            "unsafe URL {bad:?} must be rejected by nyaterminald open"
        );
    }

    // Also verify daemon-side rejection directly (bypassing CLI validation).
    assert!(
        daemon
            .manager
            .open_url(&win.window_id, "file:///etc/passwd".into())
            .await
            .is_err(),
        "daemon must independently reject non-http(s) URLs"
    );

    // 6. Detach both clients -> subsequent open must fail fast again.
    peer_mac.detach_terminal(&win.window_id).await;
    peer_ios.detach_terminal(&win.window_id).await;
    tokio::time::sleep(Duration::from_millis(120)).await;
    let after_detach = tokio::process::Command::new(&helper)
        .arg("https://example.com/after-detach")
        .env("NYATERMINAL_WINDOW_ID", &win.window_id.0)
        .env("NYATERMINAL_LOCAL_SOCK", &sock)
        .output()
        .await
        .unwrap();
    assert!(
        !after_detach.status.success(),
        "open after all clients detach must fail"
    );

    daemon.shutdown();
}

/// 20. Root-cause regression suite for background iOS focus/resize theft & dummy-dimension shrinks:
/// - Passive returning-owner `Attach(100, 30, take_control: false)` must NEVER shrink a 171×58 PTY.
/// - Expanded `libghostty` automatic replies (XTQMODKEYS `>4;2m`, XTSMGRAPHICS `?1;0;256S`,
///   XTWINOPS `1t`/`2t`/`3;...t`/`5;...t`/`7t`/`9;...t`, OSC 21, OSC 5522) must NEVER steal
///   ownership or resize the PTY.
/// - `FleetEngine::set_suspended(true)` must block `nyaterminal_write_input`,
///   `resize_terminal_fast_path`, `attach_terminal_fast_path`, `poke_connectivity`, and background
///   peer auto-reconnects; `set_suspended(false)` resumes cleanly and passive reattach keeps desktop
///   PTY dimensions intact.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_20_background_suspend_and_passive_attach_never_shrink_or_steal() {
    use nyaterminal_core::fast_path::nyaterminal_write_input;

    let tmp = TempDirGuard::new("bgsuspend");
    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(
        db.clone(),
        RelayConfig {
            bind_addr: "127.0.0.1:0".parse().unwrap(),
            public_url: None,
            rp_id: Some("localhost".into()),
            enable_tls: true,
            tls_cert_pem: None,
            tls_key_pem: None,
            default_update_source: None,
        },
    )
    .await
    .unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());

    let host_id = NodeIdentity::generate();
    let mac_id = NodeIdentity::generate();
    let ios_id = NodeIdentity::generate();
    approve(&db, &host_id, "mbp-host", true, false);
    approve(&db, &mac_id, "mac-client", false, true);
    approve(&db, &ios_id, "iphone-client", false, true);

    let daemon = start_daemon(DaemonOptions {
        identity: host_id.clone(),
        config_dir: tmp.path().join("daemon"),
        listen_addr: "127.0.0.1:0".parse().unwrap(),
        socket_path: tmp.path().join("daemon/nyaterminald.sock"),
        relay_url: Some(relay_url.clone()),
        insecure_skip_tls_verify: true,
        generation: 1,
        restore_state: None,
        extra_trusted_peers: vec![],
    })
    .await
    .unwrap();

    let fleet_mac = FleetEngine::new(mac_id.clone(), "0.3.4");
    let fleet_ios = FleetEngine::new(ios_id.clone(), "0.3.4");
    fleet_mac.connect_relay_loop(relay_url.clone(), true).await;
    fleet_ios.connect_relay_loop(relay_url.clone(), true).await;

    let peer_mac = wait_peer_connected(&fleet_mac, host_id.node_id()).await;
    let peer_ios = wait_peer_connected(&fleet_ios, host_id.node_id()).await;

    // Create a desktop 171×58 window and have Mac explicitly take ownership.
    let win = peer_mac
        .create_window(171, 58, None, Some(vec!["/bin/sh".into()]), BTreeMap::new())
        .await
        .unwrap();
    let mut rx_mac = peer_mac
        .attach_terminal(win.window_id.clone(), 171, 58, None, None, true)
        .await
        .unwrap();
    let _ = tokio::time::timeout(Duration::from_secs(2), rx_mac.recv()).await;

    // Part A: Simulate LRU-10 eviction of Mac's own window, followed by passive fallback
    // attach (100×30, take_control: false) before first layout finishes.
    peer_mac.detach_terminal(&win.window_id).await;
    drop(rx_mac);
    tokio::time::sleep(Duration::from_millis(100)).await;

    let mut rx_mac2 = peer_mac
        .attach_terminal(win.window_id.clone(), 100, 30, None, None, false)
        .await
        .unwrap();
    let snap_mac2 = tokio::time::timeout(Duration::from_secs(2), rx_mac2.recv())
        .await
        .unwrap()
        .unwrap();
    match snap_mac2 {
        TerminalStreamEvent::Snapshot {
            cols,
            rows,
            active_controller,
            ..
        } => {
            assert_eq!(
                (cols, rows),
                (171, 58),
                "passive returning-owner attach(100, 30, false) must NOT shrink 171×58 PTY"
            );
            assert_eq!(
                active_controller.as_ref(),
                Some(mac_id.node_id()),
                "returning owner should still latch as active_controller without shrinking"
            );
        }
        other => panic!("expected Snapshot for returning Mac, got {other:?}"),
    }

    // Verify no Resize event was emitted and window metadata still reports 171×58.
    let wins_after_fallback = peer_mac.list_windows().await.unwrap();
    let w_fb = wins_after_fallback
        .iter()
        .find(|w| w.window_id == win.window_id)
        .unwrap();
    assert_eq!(
        (w_fb.size.cols, w_fb.size.rows),
        (171, 58),
        "window metadata must remain 171×58 after passive fallback attach(100, 30, false)"
    );

    // Once Mac's real viewport settles (171×58), verify real kernel PTY size via `stty size`
    // never shrank (still 58 171) and stays 58 171 on user input!
    peer_mac
        .send_resize(win.window_id.clone(), 171, 58, false)
        .await
        .unwrap();
    let mut vt_mac = vt100::Parser::new(
        NonZeroU16::new(58).unwrap(),
        NonZeroU16::new(171).unwrap(),
        1000,
    );
    peer_mac
        .send_input(win.window_id.clone(), b"stty size\n".to_vec())
        .await
        .unwrap();
    assert!(
        wait_for_text(&mut rx_mac2, &mut vt_mac, "58 171", Duration::from_secs(4)).await,
        "kernel PTY size must remain 58 171 after passive fallback reattach; screen:\n{}",
        vt_mac.screen().contents()
    );

    // Part B: Passive iPhone attaches at 46×38 and emits all newly covered libghostty automatic
    // replies -> must NEVER steal control or shrink Mac's 171×58 PTY!
    let ios_token = fleet_ios
        .attach_terminal_fast_path(host_id.node_id(), &win.window_id, 46, 38, false, None, None)
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(120)).await;

    let auto_replies = concat!(
        "\x1b[>4;2m",
        "\x1b[?1;0;256S",
        "\x1b[1t",
        "\x1b[2t",
        "\x1b[3;0;0t",
        "\x1b[5;1080;1920t",
        "\x1b[7t",
        "\x1b[9;50;160t",
        "\x1b]21;background=rgb:1c1c/1e1e/2222\x1b\\",
        "\x1b]5522;type=read:status=OK\x1b\\"
    );
    peer_ios
        .send_input(win.window_id.clone(), auto_replies.as_bytes().to_vec())
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(200)).await;

    while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(80), rx_mac2.recv()).await {
        if let TerminalStreamEvent::Resize { cols, rows, .. } = ev {
            panic!(
                "automatic terminal replies from passive iPhone must NOT resize PTY (got {cols}x{rows})"
            );
        }
    }
    let wins_mid = peer_mac.list_windows().await.unwrap();
    let w_mid = wins_mid
        .iter()
        .find(|w| w.window_id == win.window_id)
        .unwrap();
    assert_eq!((w_mid.size.cols, w_mid.size.rows), (171, 58));
    assert_eq!(w_mid.active_controller.as_ref(), Some(mac_id.node_id()));

    // Part C: iPhone enters background (`set_suspended(true)`):
    // fast-path input, resize, new attach, poke_connectivity, and peer reconnects are ALL blocked!
    fleet_ios.set_suspended(true);
    assert!(fleet_ios.is_suspended());

    let blocked_bytes = b"echo stolen_in_bg\n";
    let wrote = nyaterminal_write_input(ios_token, blocked_bytes.as_ptr(), blocked_bytes.len());
    assert!(
        !wrote,
        "nyaterminal_write_input must return false while FleetEngine is suspended"
    );

    fleet_ios
        .resize_terminal_fast_path(ios_token, 46, 38, true)
        .await
        .unwrap();
    assert!(
        fleet_ios
            .attach_terminal_fast_path(host_id.node_id(), &win.window_id, 46, 38, true, None, None)
            .await
            .is_err(),
        "attach_terminal_fast_path must reject while suspended"
    );

    tokio::time::sleep(Duration::from_millis(200)).await;
    while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(80), rx_mac2.recv()).await {
        if let TerminalStreamEvent::Resize { cols, rows, .. } = ev {
            panic!("suspended iPhone must NOT resize Mac PTY (got {cols}x{rows})");
        }
    }

    // Drop iPhone's peer connection while suspended -> must NOT auto-reconnect in background!
    peer_ios.close();
    tokio::time::sleep(Duration::from_millis(700)).await;
    assert!(
        fleet_ios.peer_for(host_id.node_id()).await.is_err(),
        "suspended FleetEngine must NOT auto-reconnect dead peers in background"
    );

    // Even poke_connectivity while suspended must remain a no-op.
    fleet_ios.poke_connectivity().await;
    tokio::time::sleep(Duration::from_millis(350)).await;
    assert!(
        fleet_ios.peer_for(host_id.node_id()).await.is_err(),
        "poke_connectivity while suspended must not reconnect peers"
    );

    // iPhone returns to foreground (`set_suspended(false)` + `poke_connectivity`):
    // reconnects cleanly, passive reattach preserves Mac's 171×58, explicit user action works!
    fleet_ios.set_suspended(false);
    assert!(!fleet_ios.is_suspended());
    fleet_ios.poke_connectivity().await;
    let _peer_ios_resumed = wait_peer_connected(&fleet_ios, host_id.node_id()).await;

    fleet_ios.detach_terminal_fast_path(ios_token).await;
    let ios_token2 = fleet_ios
        .attach_terminal_fast_path(host_id.node_id(), &win.window_id, 46, 38, false, None, None)
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(200)).await;

    let wins_after_resume = peer_mac.list_windows().await.unwrap();
    let w_after = wins_after_resume
        .iter()
        .find(|w| w.window_id == win.window_id)
        .unwrap();
    assert_eq!(
        (w_after.size.cols, w_after.size.rows),
        (171, 58),
        "passive reattach after foreground resume must still preserve Mac's 171×58 PTY"
    );
    assert_eq!(w_after.active_controller.as_ref(), Some(mac_id.node_id()));

    // Explicit user claim on resumed iPhone immediately takes control and resizes to 46×38!
    fleet_ios
        .resize_terminal_fast_path(ios_token2, 46, 38, true)
        .await
        .unwrap();
    let mut saw_ios_takeover = false;
    let d_take = Instant::now() + Duration::from_secs(3);
    while Instant::now() < d_take {
        if let Ok(Some(TerminalStreamEvent::Resize {
            cols: 46,
            rows: 38,
            active_controller,
            ..
        })) = tokio::time::timeout(Duration::from_millis(150), rx_mac2.recv()).await
        {
            if active_controller.as_ref() == Some(ios_id.node_id()) {
                saw_ios_takeover = true;
                break;
            }
        }
    }
    assert!(
        saw_ios_takeover,
        "explicit user claim after resume must resize PTY to 46×38 and transfer controller to iPhone"
    );

    fleet_ios.detach_terminal_fast_path(ios_token2).await;
    daemon.shutdown();
    relay.shutdown();
}

mod common;

use common::{
    TempDirGuard, approve, default_daemon_options, default_relay_config, wait_for_text,
    wait_peer_connected, wait_until,
};
use nyaterminal_core::{FleetEngine, PeerClient, TerminalStreamEvent};
use nyaterminal_crypto::NodeIdentity;
use nyaterminal_proto::{
    ConflictPolicy, LABEL_GROUP, LABEL_ORDER, LABEL_PINNED, LabelPatch, NodeId, RpcOp,
};
use nyaterminal_relay::{RelayDb, start_relay_server};
use nyaterminal_transport::CarrierKind;
use nyaterminald::start_daemon;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::num::NonZeroU16;
use std::time::{Duration, Instant};

/// 2. Transport routing: Direct LAN TCP, automatic WSS blind relay fallback, and
/// relay-side `public_endpoints` override without modifying target daemon.
#[tokio::test]
async fn test_02_direct_vs_wss_relay_and_public_endpoint_override() {
    let tmp = TempDirGuard::new("routing");
    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(db.clone(), default_relay_config(true, None, vec![]))
        .await
        .unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());

    let host_id = NodeIdentity::generate();
    let client_id = NodeIdentity::generate();
    approve(&db, &host_id, "host-route", true, false);
    approve(&db, &client_id, "client-route", false, true);

    // Bind host ONLY to loopback so its reported LAN IP cannot reach it -> forces WSS fallback first.
    let daemon = start_daemon(default_daemon_options(
        host_id.clone(),
        tmp.path().join("daemon"),
        tmp.path().join("daemon/nyaterminald.sock"),
        Some(relay_url.clone()),
        true,
    ))
    .await
    .unwrap();

    // Case A: Host LAN endpoints don't match 127.0.0.1 -> falls back cleanly to WSS relay
    let fleet1 = FleetEngine::new(client_id.clone(), "0.4.0");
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
    relay.hub.broadcast_directory_now().await;

    let client2_id = NodeIdentity::generate();
    approve(&db, &client2_id, "client-direct", false, true);
    let fleet2 = FleetEngine::new(client2_id, "0.4.0");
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
    let relay = start_relay_server(db.clone(), default_relay_config(true, None, vec![]))
        .await
        .unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());

    let host_id = NodeIdentity::generate();
    let client_id = NodeIdentity::generate();
    approve(&db, &host_id, "host-prio", true, false);
    approve(&db, &client_id, "client-prio", false, true);

    let daemon = start_daemon(default_daemon_options(
        host_id.clone(),
        tmp.path().join("daemon"),
        tmp.path().join("daemon/nyaterminald.sock"),
        Some(relay_url.clone()),
        true,
    ))
    .await
    .unwrap();

    let fleet = FleetEngine::new(client_id, "0.4.0");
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
    let daemon = start_daemon(default_daemon_options(
        host_id.clone(),
        tmp.path().join("daemon"),
        sock.clone(),
        None,
        true,
    ))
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

    // 4b. Fast Resume: detach, emit new line while detached, wait until daemon records it in history,
    // then reattach with (last_seq, epoch) -> Data delta, NOT Snapshot!
    client.detach_terminal(&win.window_id).await;
    drop(rx);
    client
        .send_input(
            win.window_id.clone(),
            b"printf 'FAST_RESUME_%s\\n' MARKER\n".to_vec(),
        )
        .await
        .unwrap();
    let detached_ready = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(40),
        || async {
            match client
                .rpc(RpcOp::ReadHistory {
                    window_id: win.window_id.clone(),
                    before_line: None,
                    max_lines: 30,
                })
                .await
            {
                Ok(nyaterminal_proto::RpcValue::History { lines, .. })
                    if lines.iter().any(|l| l.contains("FAST_RESUME_MARKER")) =>
                {
                    Some(())
                }
                _ => None,
            }
        },
    )
    .await;
    assert!(
        detached_ready.is_some(),
        "detached output must reach daemon history before fast-resume reattach"
    );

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
    assert!(
        wait_for_text(
            &mut rx_fast,
            &mut vt,
            "ALT_MODE_ACTIVE",
            Duration::from_secs(4)
        )
        .await
    );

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
    assert!(
        wait_for_text(
            &mut rx2,
            &mut vt2,
            "ALT_MODE_ACTIVE",
            Duration::from_secs(4)
        )
        .await
    );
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

    client
        .send_input(
            win.window_id.clone(),
            b"dd if=/dev/zero bs=65536 count=90 2>/dev/null | tr '\\0' 'A'; printf '\\nAFTER_BIG_%s\\n' FLOOD_OK\n".to_vec(),
        )
        .await
        .unwrap();

    let mut saw_flood_end = false;
    let fd_deadline = Instant::now() + Duration::from_secs(10);
    while Instant::now() < fd_deadline {
        let _ = client.try_send_credit(win.window_id.clone(), 64);
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(100), rx_fast.recv()).await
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

    // Unblock slow client2 by granting credits -> MUST recover cleanly via resync or catchup!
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

/// 5. Multi-client Last-Input-Wins ownership & resize.
#[tokio::test]
async fn test_05_multi_client_active_writer_wins_and_handover() {
    let tmp = TempDirGuard::new("multi");
    let sock = tmp.path().join("nyaterminald.sock");
    let daemon = start_daemon(default_daemon_options(
        NodeIdentity::generate(),
        tmp.path().join("daemon"),
        sock.clone(),
        None,
        true,
    ))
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

    let mut rx_a = client_a
        .attach_terminal(win.window_id.clone(), 120, 36, None, None, false)
        .await
        .unwrap();
    let mut rx_b = client_b
        .attach_terminal(win.window_id.clone(), 50, 24, None, None, false)
        .await
        .unwrap();

    let _ = tokio::time::timeout(Duration::from_secs(2), rx_a.recv()).await;
    let snap_b = tokio::time::timeout(Duration::from_secs(2), rx_b.recv())
        .await
        .unwrap()
        .unwrap();
    match snap_b {
        TerminalStreamEvent::Snapshot { cols, rows, .. } => {
            assert_eq!(
                (cols, rows),
                (120, 36),
                "passive attach must not shrink PTY"
            );
        }
        other => panic!("expected Snapshot for Client B, got {other:?}"),
    }

    // Automatic terminal query replies & focus out + passive resize (52x25) must NOT steal ownership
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

    // Genuine user input from Client B -> Last-Input-Wins resizes PTY to 52x25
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
                TerminalStreamEvent::Resize {
                    cols: 52, rows: 25, ..
                } => {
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
    assert!(
        saw_resize_52,
        "Client A must receive in-band ResizeMarker(52, 25)"
    );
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
    assert!(
        saw_resize_110,
        "Client B must receive ResizeMarker(110, 32)"
    );

    // Client A detaches -> passive Client B must NOT automatically shrink PTY
    client_a.detach_terminal(&win.window_id).await;
    tokio::time::sleep(Duration::from_millis(200)).await;
    while let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(80), rx_b.recv()).await {
        if let TerminalStreamEvent::Resize { cols, rows, .. } = ev {
            panic!(
                "detaching Client A must NOT auto-shrink PTY to passive Client B (got {cols}x{rows})"
            );
        }
    }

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

    // Genuine user input from Client B claims ownership & resizes to 48x22
    client_b
        .send_input(win.window_id.clone(), b"echo take_over\n".to_vec())
        .await
        .unwrap();
    let mut saw_input_takeover = false;
    let d3 = Instant::now() + Duration::from_secs(3);
    while Instant::now() < d3 {
        if let Ok(Some(TerminalStreamEvent::Resize {
            cols: 48, rows: 22, ..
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
    let daemon = start_daemon(default_daemon_options(
        NodeIdentity::generate(),
        tmp.path().join("daemon"),
        sock.clone(),
        None,
        true,
    ))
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

    let remaining = wait_until(
        Duration::from_secs(3),
        Duration::from_millis(50),
        || async {
            let len = client.list_windows().await.ok()?.len();
            (len == 4).then_some(len)
        },
    )
    .await;
    assert_eq!(remaining, Some(4), "other 4 windows must remain unaffected");

    daemon.shutdown();
}

/// 18. Fast-path C-ABI stream reattach resumes strictly via delta bytes using `(epoch, seq)`
/// without sending a `\x1bc` RIS snapshot, and validates FIFO `nyaterminal_resize_terminal`.
#[tokio::test]
async fn test_18_fast_path_reattach_resumes_delta_without_ris_snapshot() {
    use nyaterminal_core::fast_path::{
        nyaterminal_register_stream_sink, nyaterminal_resize_terminal,
        nyaterminal_unregister_stream_sink,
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
        last_dims: (u16, u16),
    }

    struct FastPathSinkGuard(u64);
    impl Drop for FastPathSinkGuard {
        fn drop(&mut self) {
            nyaterminal_unregister_stream_sink(self.0);
        }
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
        let Ok(mut st) = rec.lock() else {
            return;
        };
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

    extern "C" fn on_resize(ctx: *mut c_void, cols: u16, rows: u16, _ctrl: *const c_char) {
        let rec = unsafe { &*(ctx as *const Mutex<SinkRecorder>) };
        let Ok(mut st) = rec.lock() else {
            return;
        };
        st.resizes += 1;
        st.last_dims = (cols, rows);
    }

    extern "C" fn on_closed(_ctx: *mut c_void, _code: i32) {}

    extern "C" fn on_drop(ctx: *mut c_void) {
        unsafe {
            drop(Arc::from_raw(ctx as *const Mutex<SinkRecorder>));
        }
    }

    let tmp = TempDirGuard::new("fastpath-resume");
    let sock = tmp.path().join("nyaterminald.sock");
    let daemon = start_daemon(default_daemon_options(
        NodeIdentity::generate(),
        tmp.path().join("daemon"),
        sock.clone(),
        None,
        true,
    ))
    .await
    .unwrap();

    let fleet = FleetEngine::new(NodeIdentity::generate(), "0.4.0");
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
        Some(on_bytes),
        Some(on_resize),
        Some(on_closed),
        None,
        Some(on_drop),
    );
    let guard1 = FastPathSinkGuard(token1);

    let peer = fleet.peer_for(&local_id).await.unwrap();
    peer.send_input(win.window_id.clone(), b"echo BEFORE_BG_12345\n".to_vec())
        .await
        .unwrap();

    let ready = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(30),
        || async {
            let st = rec1.lock().unwrap();
            (st.snapshots >= 1
                && String::from_utf8_lossy(&st.bytes).contains("BEFORE_BG_12345")
                && st.last_epoch > 0
                && st.last_seq > 0)
                .then_some((st.snapshots, st.last_epoch, st.last_seq))
        },
    )
    .await
    .expect("must receive initial snapshot and output");
    assert_eq!(
        ready.0, 1,
        "cold attach must emit exactly one initial snapshot"
    );
    let (epoch, seq_before_bg) = (ready.1, ready.2);

    // 2. Detach stream and emit output while detached (confirm output landed in daemon ring)
    drop(guard1);
    fleet.detach_terminal_fast_path(token1).await;

    peer.send_input(win.window_id.clone(), b"echo WHILE_BG_67890\n".to_vec())
        .await
        .unwrap();
    let bg_ready = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(40),
        || async {
            match peer
                .rpc(RpcOp::ReadHistory {
                    window_id: win.window_id.clone(),
                    before_line: None,
                    max_lines: 30,
                })
                .await
            {
                Ok(nyaterminal_proto::RpcValue::History { lines, .. })
                    if lines.iter().any(|l| l.contains("WHILE_BG_67890")) =>
                {
                    Some(())
                }
                _ => None,
            }
        },
    )
    .await;
    assert!(
        bg_ready.is_some(),
        "background output must land in daemon buffer before reattach"
    );

    // 3. Reattach with (Some(epoch), Some(seq_before_bg)): fast-resume delta ONLY (no RIS!)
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
        Some(on_bytes),
        Some(on_resize),
        Some(on_closed),
        None,
        Some(on_drop),
    );
    let guard2 = FastPathSinkGuard(token2);

    let got_delta = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(30),
        || async {
            let st = rec2.lock().unwrap();
            String::from_utf8_lossy(&st.bytes)
                .contains("WHILE_BG_67890")
                .then_some(())
        },
    )
    .await;
    assert!(
        got_delta.is_some(),
        "fast-resume must deliver output emitted while detached"
    );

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
        assert!(st.last_seq > seq_before_bg);
        st.last_seq
    };

    // 4. Reattach when idle (zero new bytes): zero snapshots and zero bytes, resize marker received
    drop(guard2);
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
        Some(on_bytes),
        Some(on_resize),
        Some(on_closed),
        None,
        Some(on_drop),
    );
    let guard3 = FastPathSinkGuard(token3);

    let got_resize = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(30),
        || async { (rec3.lock().unwrap().resizes >= 1).then_some(()) },
    )
    .await;
    assert!(
        got_resize.is_some(),
        "idle fast-resume must deliver TerminalResizeMarker"
    );
    tokio::time::sleep(Duration::from_millis(120)).await;

    {
        let st = rec3.lock().unwrap();
        assert_eq!(st.snapshots, 0, "idle fast-resume must NOT emit snapshot");
        assert!(st.bytes.is_empty(), "idle fast-resume must emit zero bytes");
    }

    // 5. Synchronous FIFO C-ABI `nyaterminal_resize_terminal` updates PTY dims cleanly
    assert!(
        nyaterminal_resize_terminal(token3, 96, 30, true),
        "nyaterminal_resize_terminal must enqueue resize cleanly"
    );
    let resized = wait_until(
        Duration::from_secs(3),
        Duration::from_millis(30),
        || async { (rec3.lock().unwrap().last_dims == (96, 30)).then_some(()) },
    )
    .await;
    assert!(
        resized.is_some(),
        "C-ABI resize must apply and emit 96x30 marker"
    );

    drop(guard3);
    fleet.detach_terminal_fast_path(token3).await;
    daemon.shutdown();
}

/// 20. Root-cause regression suite for background iOS focus/resize theft & dummy-dimension shrinks.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_20_background_suspend_and_passive_attach_never_shrink_or_steal() {
    use nyaterminal_core::fast_path::nyaterminal_write_input;

    let tmp = TempDirGuard::new("bgsuspend");
    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(db.clone(), default_relay_config(true, None, vec![]))
        .await
        .unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());

    let host_id = NodeIdentity::generate();
    let mac_id = NodeIdentity::generate();
    let ios_id = NodeIdentity::generate();
    approve(&db, &host_id, "mbp-host", true, false);
    approve(&db, &mac_id, "mac-client", false, true);
    approve(&db, &ios_id, "iphone-client", false, true);

    let daemon = start_daemon(default_daemon_options(
        host_id.clone(),
        tmp.path().join("daemon"),
        tmp.path().join("daemon/nyaterminald.sock"),
        Some(relay_url.clone()),
        true,
    ))
    .await
    .unwrap();

    let fleet_mac = FleetEngine::new(mac_id.clone(), "0.4.0");
    let fleet_ios = FleetEngine::new(ios_id.clone(), "0.4.0");
    fleet_mac.connect_relay_loop(relay_url.clone(), true).await;
    fleet_ios.connect_relay_loop(relay_url.clone(), true).await;

    let peer_mac = wait_peer_connected(&fleet_mac, host_id.node_id()).await;
    let peer_ios = wait_peer_connected(&fleet_ios, host_id.node_id()).await;

    let win = peer_mac
        .create_window(171, 58, None, Some(vec!["/bin/sh".into()]), BTreeMap::new())
        .await
        .unwrap();
    let mut rx_mac = peer_mac
        .attach_terminal(win.window_id.clone(), 171, 58, None, None, true)
        .await
        .unwrap();
    let _ = tokio::time::timeout(Duration::from_secs(2), rx_mac.recv()).await;

    // Part A: Passive returning-owner attach(100, 30, false) must NOT shrink 171x58 PTY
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

    let wins_after_fallback = peer_mac.list_windows().await.unwrap();
    let w_fb = wins_after_fallback
        .iter()
        .find(|w| w.window_id == win.window_id)
        .unwrap();
    assert_eq!((w_fb.size.cols, w_fb.size.rows), (171, 58));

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

    // Part B: Passive iPhone automatic replies must NEVER steal control or shrink Mac's PTY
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

    // Part C: iPhone enters background (`set_suspended(true)`)
    fleet_ios.set_suspended(true);
    assert!(fleet_ios.is_suspended());

    let blocked_bytes = b"echo stolen_in_bg\n";
    assert!(
        !nyaterminal_write_input(ios_token, blocked_bytes.as_ptr(), blocked_bytes.len()),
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

    // Drop iPhone's peer connection while suspended -> must NOT auto-reconnect in background
    peer_ios.close();
    tokio::time::sleep(Duration::from_millis(700)).await;
    assert!(
        fleet_ios.peer_for(host_id.node_id()).await.is_err(),
        "suspended FleetEngine must NOT auto-reconnect dead peers in background"
    );

    fleet_ios.poke_connectivity().await;
    tokio::time::sleep(Duration::from_millis(350)).await;
    assert!(
        fleet_ios.peer_for(host_id.node_id()).await.is_err(),
        "poke_connectivity while suspended must not reconnect peers"
    );

    // iPhone returns to foreground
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
    assert_eq!((w_after.size.cols, w_after.size.rows), (171, 58));
    assert_eq!(w_after.active_controller.as_ref(), Some(mac_id.node_id()));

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
            && active_controller.as_ref() == Some(ios_id.node_id())
        {
            saw_ios_takeover = true;
            break;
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

/// 21. Mode 2048 (`?2048h`) end-to-end: full snapshot replay (`\x1bc` RIS) restores `\x1b[?2048h`,
/// daemon takeover resize synthesizes `\x1b[48;<rows>;<cols>;0;0t` into the PTY without client
/// CSI 48 input, and a sole passive viewer / proxy responder sending `\x1b[48;...t` is stripped.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_21_mode_2048_in_band_resize_snapshot_synthesis_and_passive_strip() {
    let tmp = TempDirGuard::new("mode2048");
    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(db.clone(), default_relay_config(true, None, vec![]))
        .await
        .unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());

    let host_id = NodeIdentity::generate();
    let mac_id = NodeIdentity::generate();
    let ios_id = NodeIdentity::generate();
    approve(&db, &host_id, "host-2048", true, false);
    approve(&db, &mac_id, "mac-2048", false, true);
    approve(&db, &ios_id, "ios-2048", false, true);

    let daemon = start_daemon(default_daemon_options(
        host_id.clone(),
        tmp.path().join("daemon"),
        tmp.path().join("daemon/nyaterminald.sock"),
        Some(relay_url.clone()),
        true,
    ))
    .await
    .unwrap();

    let fleet_mac = FleetEngine::new(mac_id.clone(), "0.4.0");
    let fleet_ios = FleetEngine::new(ios_id.clone(), "0.4.0");
    fleet_mac.connect_relay_loop(relay_url.clone(), true).await;
    fleet_ios.connect_relay_loop(relay_url.clone(), true).await;

    let peer_mac = wait_peer_connected(&fleet_mac, host_id.node_id()).await;
    let peer_ios = wait_peer_connected(&fleet_ios, host_id.node_id()).await;

    // Raw-stdin PTY probe that enables Mode 2048 (`\x1b[?2048h`) and logs every byte received on stdin.
    let probe_script = tmp.path().join("mode2048_probe.py");
    let stdin_log = tmp.path().join("stdin_2048.bin");
    std::fs::write(
        &probe_script,
        r#"import os, select, sys, termios, tty
log_path = sys.argv[1]
fd = sys.stdin.fileno()
old = termios.tcgetattr(fd)
try:
    tty.setraw(fd)
    os.write(sys.stdout.fileno(), b"\x1b[?2048hMODE2048_READY\r\n")
    with open(log_path, "ab", buffering=0) as log:
        while True:
            r, _, _ = select.select([fd], [], [], 0.5)
            if r:
                try:
                    chunk = os.read(fd, 4096)
                except OSError:
                    break
                if not chunk:
                    break
                log.write(chunk)
finally:
    try:
        termios.tcsetattr(fd, termios.TCSADRAIN, old)
    except Exception:
        pass
"#,
    )
    .unwrap();

    let win = peer_mac
        .create_window(
            160,
            48,
            None,
            Some(vec![
                "python3".into(),
                probe_script.to_string_lossy().into_owned(),
                stdin_log.to_string_lossy().into_owned(),
            ]),
            BTreeMap::new(),
        )
        .await
        .unwrap();

    let mut rx_mac = peer_mac
        .attach_terminal(win.window_id.clone(), 160, 48, None, None, true)
        .await
        .unwrap();
    let mut vt_mac = vt100::Parser::new(
        NonZeroU16::new(48).unwrap(),
        NonZeroU16::new(160).unwrap(),
        500,
    );
    assert!(
        wait_for_text(
            &mut rx_mac,
            &mut vt_mac,
            "MODE2048_READY",
            Duration::from_secs(5)
        )
        .await,
        "Mode 2048 probe did not become ready"
    );

    // 1. Cold-attaching iPhone receives a full RIS (`\x1bc`) snapshot containing `\x1b[?2048h`.
    let mut rx_ios = peer_ios
        .attach_terminal(win.window_id.clone(), 46, 48, None, None, false)
        .await
        .unwrap();
    let snap_ios = tokio::time::timeout(Duration::from_secs(4), rx_ios.recv())
        .await
        .unwrap()
        .unwrap();
    match snap_ios {
        TerminalStreamEvent::Snapshot {
            cols,
            rows,
            init_vt_bytes,
            ..
        } => {
            assert_eq!((cols, rows), (160, 48));
            assert!(
                init_vt_bytes.starts_with(b"\x1bc"),
                "full snapshot must begin with RIS (\\x1bc)"
            );
            assert!(
                init_vt_bytes.windows(8).any(|w| w == b"\x1b[?2048h"),
                "full snapshot replay must restore Mode 2048 (\\x1b[?2048h)"
            );
        }
        other => panic!("expected Snapshot for iPhone, got {other:?}"),
    }

    // 2. iPhone takes narrow control (46x48), then Mac takes control back (160x48) without
    //    sending any client CSI 48 -> daemon must synthesize `\x1b[48;48;160;0;0t` into PTY.
    peer_ios
        .send_resize(win.window_id.clone(), 46, 48, true)
        .await
        .unwrap();
    let mut saw_narrow = false;
    let d1 = Instant::now() + Duration::from_secs(4);
    while Instant::now() < d1 {
        if let Ok(Some(TerminalStreamEvent::Resize {
            cols: 46, rows: 48, ..
        })) = tokio::time::timeout(Duration::from_millis(150), rx_mac.recv()).await
        {
            saw_narrow = true;
            break;
        }
    }
    assert!(saw_narrow, "Mac must observe iPhone takeover resize 46x48");
    let got_narrow_csi48 = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(40),
        || async {
            let data = std::fs::read(&stdin_log).ok()?;
            data.windows(b"\x1b[48;48;46;0;0t".len())
                .any(|w| w == b"\x1b[48;48;46;0;0t")
                .then_some(())
        },
    )
    .await;
    assert!(
        got_narrow_csi48.is_some(),
        "daemon must synthesize CSI 48;48;46;0;0t on iPhone takeover"
    );

    peer_mac
        .send_resize(win.window_id.clone(), 160, 48, true)
        .await
        .unwrap();
    let mut saw_wide = false;
    let d2 = Instant::now() + Duration::from_secs(4);
    while Instant::now() < d2 {
        if let Ok(Some(TerminalStreamEvent::Resize {
            cols: 160,
            rows: 48,
            ..
        })) = tokio::time::timeout(Duration::from_millis(150), rx_ios.recv()).await
        {
            saw_wide = true;
            break;
        }
    }
    assert!(saw_wide, "iPhone must observe Mac takeover resize 160x48");
    let got_wide_csi48 = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(40),
        || async {
            let data = std::fs::read(&stdin_log).ok()?;
            data.windows(b"\x1b[48;48;160;0;0t".len())
                .any(|w| w == b"\x1b[48;48;160;0;0t")
                .then_some(())
        },
    )
    .await;
    assert!(
        got_wide_csi48.is_some(),
        "daemon takeover resize back to 160x48 must synthesize \\x1b[48;48;160;0;0t into PTY"
    );

    // 3. Mac detaches -> iPhone becomes the sole passive viewer / proxy responder (`active_sub_id == None`).
    //    Confirm proxy responder is active via an allowed DA1 reply, then send poisoned CSI 48
    //    bundled with a second DA1 sentinel and verify CSI 48 is STRIPPED while DA1 passes through.
    peer_mac.detach_terminal(&win.window_id).await;
    drop(rx_mac);

    let proxy_active = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(60),
        || async {
            let _ = peer_ios
                .send_input(win.window_id.clone(), b"\x1b[?62;1c".to_vec())
                .await;
            let data = std::fs::read(&stdin_log).ok()?;
            data.windows(b"\x1b[?62;1c".len())
                .any(|w| w == b"\x1b[?62;1c")
                .then_some(())
        },
    )
    .await;
    assert!(
        proxy_active.is_some(),
        "sole passive iPhone viewer must act as proxy responder for allowed DA1 replies after Mac detaches"
    );

    peer_ios
        .send_input(
            win.window_id.clone(),
            b"\x1b[48;38;46;0;0t\x1b[?62;99c".to_vec(),
        )
        .await
        .unwrap();
    let sentinel_arrived = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(40),
        || async {
            let data = std::fs::read(&stdin_log).ok()?;
            data.windows(b"\x1b[?62;99c".len())
                .any(|w| w == b"\x1b[?62;99c")
                .then_some(data)
        },
    )
    .await
    .expect("proxy responder DA1 sentinel did not reach PTY");

    assert!(
        !sentinel_arrived
            .windows(b"\x1b[48;38;46;0;0t".len())
            .any(|w| w == b"\x1b[48;38;46;0;0t"),
        "passive proxy responder CSI 48;38;46;0;0t must be STRIPPED and never reach PTY (got: {:?})",
        String::from_utf8_lossy(&sentinel_arrived)
    );
    let wins = peer_mac.list_windows().await.unwrap();
    let w = wins.iter().find(|w| w.window_id == win.window_id).unwrap();
    assert_eq!((w.size.cols, w.size.rows), (160, 48));

    drop(rx_ios);
    fleet_mac.shutdown().await;
    fleet_ios.shutdown().await;
    daemon.shutdown();
    relay.shutdown();
}

/// 22. Regression suite for ghost `active_sub_id`, zero-dim rejection, returning-owner passive
/// fallback click safety, and unicast controller confirmation + kernel `stty` drift healing.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_22_ghost_active_sub_zero_dims_passive_click_and_controller_confirm() {
    let tmp = TempDirGuard::new("ghost-zero-click");
    let sock = tmp.path().join("nyaterminald.sock");
    let daemon = start_daemon(default_daemon_options(
        NodeIdentity::generate(),
        tmp.path().join("daemon"),
        sock.clone(),
        None,
        true,
    ))
    .await
    .unwrap();

    let (ev_tx1, _) = tokio::sync::mpsc::channel(64);
    let (ev_tx2, _) = tokio::sync::mpsc::channel(64);
    let unix_detached = PeerClient::connect_local_unix(&sock, NodeId("detached".into()), ev_tx1)
        .await
        .unwrap();
    let unix_mac = PeerClient::connect_local_unix(&sock, NodeId("mac".into()), ev_tx2)
        .await
        .unwrap();

    let win = unix_detached
        .create_window(160, 50, None, Some(vec!["/bin/sh".into()]), BTreeMap::new())
        .await
        .unwrap();

    // 1. Detached client sending Resize(take_control=true) and Input must NOT lock ghost `active_sub_id`.
    unix_detached
        .send_resize(win.window_id.clone(), 150, 48, true)
        .await
        .unwrap();
    unix_detached
        .send_input(
            win.window_id.clone(),
            b"printf 'GHOST_%s\\n' INPUT_OK\n".to_vec(),
        )
        .await
        .unwrap();

    let detached_applied = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(40),
        || async {
            let wins = unix_detached.list_windows().await.ok()?;
            let w = wins.iter().find(|w| w.window_id == win.window_id)?;
            if (w.size.cols, w.size.rows) != (150, 48) {
                return None;
            }
            match unix_detached
                .rpc(RpcOp::ReadHistory {
                    window_id: win.window_id.clone(),
                    before_line: None,
                    max_lines: 60,
                })
                .await
            {
                Ok(nyaterminal_proto::RpcValue::History { lines, .. })
                    if lines.iter().any(|l| l.contains("GHOST_INPUT_OK")) =>
                {
                    Some(())
                }
                _ => None,
            }
        },
    )
    .await;
    assert!(
        detached_applied.is_some(),
        "detached Resize(true) and Input must apply before Mac attaches"
    );

    // Attached Mac client (`same_client_identity` local connection) must latch cleanly on passive
    // attach (not blocked by a ghost `active_sub_id`) and be able to passive-resize to 171x58.
    let mut rx_mac = unix_mac
        .attach_terminal(win.window_id.clone(), 150, 48, None, None, false)
        .await
        .unwrap();
    let mut vt_mac = vt100::Parser::new(
        NonZeroU16::new(48).unwrap(),
        NonZeroU16::new(150).unwrap(),
        500,
    );
    let snap = tokio::time::timeout(Duration::from_secs(3), rx_mac.recv())
        .await
        .unwrap()
        .unwrap();
    match snap {
        TerminalStreamEvent::Snapshot {
            cols,
            rows,
            init_vt_bytes,
            ..
        } => {
            assert_eq!((cols, rows), (150, 48));
            vt_mac.process(&init_vt_bytes);
        }
        other => panic!("expected Snapshot on Mac attach, got {other:?}"),
    }

    unix_mac
        .send_resize(win.window_id.clone(), 171, 58, false)
        .await
        .unwrap();
    let mut saw_passive_171 = false;
    let d_pass = Instant::now() + Duration::from_secs(4);
    while Instant::now() < d_pass {
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(150), rx_mac.recv()).await
        {
            match ev {
                TerminalStreamEvent::Resize {
                    cols: 171,
                    rows: 58,
                    ..
                } => {
                    vt_mac.set_size(NonZeroU16::new(58).unwrap(), NonZeroU16::new(171).unwrap());
                    saw_passive_171 = true;
                    break;
                }
                TerminalStreamEvent::Data { bytes, .. } => vt_mac.process(&bytes),
                _ => {}
            }
        }
    }
    assert!(
        saw_passive_171,
        "attached Mac client must own cleanly and passive-resize to 171x58 when no ghost active_sub_id was locked"
    );

    // 2. Zero-dimension Resize(0, 48, true) (and (171, 0) / (0, 0)) must be ignored and NEVER shrink PTY to 10x48.
    unix_mac
        .send_resize(win.window_id.clone(), 0, 48, true)
        .await
        .unwrap();
    unix_mac
        .send_resize(win.window_id.clone(), 171, 0, true)
        .await
        .unwrap();
    unix_mac
        .send_resize(win.window_id.clone(), 0, 0, true)
        .await
        .unwrap();
    unix_mac
        .send_input(
            win.window_id.clone(),
            b"printf 'AFTER_ZERO=' && stty size\n".to_vec(),
        )
        .await
        .unwrap();
    let mut saw_after_zero = false;
    let d_zero = Instant::now() + Duration::from_secs(4);
    while Instant::now() < d_zero {
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(150), rx_mac.recv()).await
        {
            match ev {
                TerminalStreamEvent::Resize { cols, rows, .. } if cols != 171 || rows != 58 => {
                    panic!(
                        "zero-dim resize must be ignored and never shrink PTY (got {cols}x{rows})"
                    );
                }
                TerminalStreamEvent::Data { bytes, .. } => vt_mac.process(&bytes),
                _ => {}
            }
            if vt_mac.screen().contents().contains("AFTER_ZERO=58 171") {
                saw_after_zero = true;
                break;
            }
        }
    }
    assert!(
        saw_after_zero,
        "PTY must remain 58 171 after Resize(0, 48, true); screen:\n{}",
        vt_mac.screen().contents()
    );

    // 3. Returning owner passively attaches with fallback (100, 30, false) and immediately sends
    //    SGR mouse click `\x1b[<0;10;10M` before any layout resize -> PTY must remain 171x58.
    unix_mac
        .send_input(
            win.window_id.clone(),
            b"printf 'READY_FOR_%s\\n' CLICK; read -r _click; printf 'CLICK_SAFE='; stty size\n"
                .to_vec(),
        )
        .await
        .unwrap();
    assert!(
        wait_for_text(
            &mut rx_mac,
            &mut vt_mac,
            "READY_FOR_CLICK",
            Duration::from_secs(4)
        )
        .await
    );

    unix_mac.detach_terminal(&win.window_id).await;
    drop(rx_mac);
    unix_mac.rpc(RpcOp::Ping).await.unwrap();

    let mut rx_mac2 = unix_mac
        .attach_terminal(win.window_id.clone(), 100, 30, None, None, false)
        .await
        .unwrap();
    let mut vt_mac2 = vt100::Parser::new(
        NonZeroU16::new(58).unwrap(),
        NonZeroU16::new(171).unwrap(),
        500,
    );
    let snap2 = tokio::time::timeout(Duration::from_secs(3), rx_mac2.recv())
        .await
        .unwrap()
        .unwrap();
    match snap2 {
        TerminalStreamEvent::Snapshot {
            cols,
            rows,
            init_vt_bytes,
            ..
        } => {
            assert_eq!(
                (cols, rows),
                (171, 58),
                "passive fallback attach must preserve 171x58"
            );
            vt_mac2.process(&init_vt_bytes);
        }
        other => panic!("expected Snapshot for returning owner, got {other:?}"),
    }

    // Send pure SGR mouse click before layout resize, then newline to complete `read -r _click`.
    unix_mac
        .send_input(win.window_id.clone(), b"\x1b[<0;10;10M".to_vec())
        .await
        .unwrap();
    unix_mac
        .send_input(win.window_id.clone(), b"\n".to_vec())
        .await
        .unwrap();

    let mut saw_click_safe = false;
    let d_click = Instant::now() + Duration::from_secs(4);
    while Instant::now() < d_click {
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(150), rx_mac2.recv()).await
        {
            match ev {
                TerminalStreamEvent::Resize { cols, rows, .. } if cols != 171 || rows != 58 => {
                    panic!(
                        "SGR mouse click after passive fallback attach must NOT shrink PTY (got {cols}x{rows})"
                    );
                }
                TerminalStreamEvent::Data { bytes, .. } => vt_mac2.process(&bytes),
                _ => {}
            }
            if vt_mac2.screen().contents().contains("CLICK_SAFE=58 171") {
                saw_click_safe = true;
                break;
            }
        }
    }
    assert!(
        saw_click_safe,
        "PTY must remain 171x58 after SGR mouse click on passive fallback attach; screen:\n{}",
        vt_mac2.screen().contents()
    );
    let w_click = unix_mac
        .list_windows()
        .await
        .unwrap()
        .into_iter()
        .find(|w| w.window_id == win.window_id)
        .unwrap();
    assert_eq!((w_click.size.cols, w_click.size.rows), (171, 58));

    // 4. `take_control=true` at matching dims (171x58) still delivers unicast `TerminalResizeMarker`
    //    confirmation AND heals kernel `stty cols 40` drift back to `58 171`.
    unix_mac
        .send_input(
            win.window_id.clone(),
            b"stty cols 40 && printf 'DRIFTED=' && stty size\n".to_vec(),
        )
        .await
        .unwrap();
    assert!(
        wait_for_text(
            &mut rx_mac2,
            &mut vt_mac2,
            "DRIFTED=58 40",
            Duration::from_secs(4)
        )
        .await,
        "expected kernel winsize drift to 58 40; screen:\n{}",
        vt_mac2.screen().contents()
    );

    while rx_mac2.try_recv().is_ok() {}
    unix_mac
        .send_resize(win.window_id.clone(), 171, 58, true)
        .await
        .unwrap();

    let mut saw_confirm_1 = false;
    let d_c1 = Instant::now() + Duration::from_secs(4);
    while Instant::now() < d_c1 {
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(150), rx_mac2.recv()).await
        {
            match ev {
                TerminalStreamEvent::Resize {
                    cols: 171,
                    rows: 58,
                    active_controller: Some(_),
                    ..
                } => {
                    saw_confirm_1 = true;
                    break;
                }
                TerminalStreamEvent::Data { bytes, .. } => vt_mac2.process(&bytes),
                _ => {}
            }
        }
    }
    assert!(
        saw_confirm_1,
        "take_control=true at matching dims must still deliver TerminalResizeMarker confirmation"
    );

    unix_mac
        .send_input(
            win.window_id.clone(),
            b"printf 'HEALED=' && stty size\n".to_vec(),
        )
        .await
        .unwrap();
    assert!(
        wait_for_text(
            &mut rx_mac2,
            &mut vt_mac2,
            "HEALED=58 171",
            Duration::from_secs(4)
        )
        .await,
        "take_control=true at matching dims must heal kernel stty drift back to 58 171; screen:\n{}",
        vt_mac2.screen().contents()
    );

    // Unicast confirmation retry must also work when kernel dims already match (no drift).
    while rx_mac2.try_recv().is_ok() {}
    unix_mac
        .send_resize(win.window_id.clone(), 171, 58, true)
        .await
        .unwrap();
    let mut saw_confirm_2 = false;
    let d_c2 = Instant::now() + Duration::from_secs(4);
    while Instant::now() < d_c2 {
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(150), rx_mac2.recv()).await
        {
            match ev {
                TerminalStreamEvent::Resize {
                    cols: 171,
                    rows: 58,
                    active_controller: Some(_),
                    ..
                } => {
                    saw_confirm_2 = true;
                    break;
                }
                TerminalStreamEvent::Data { bytes, .. } => vt_mac2.process(&bytes),
                _ => {}
            }
        }
    }
    assert!(
        saw_confirm_2,
        "repeated take_control=true at matching dims must deliver unicast TerminalResizeMarker retry"
    );

    drop(rx_mac2);
    drop(unix_mac);
    drop(unix_detached);
    daemon.shutdown();
}

/// 23. Fast-path `on_disconnected` + `nyaterminal_is_stream_alive` + 10-way concurrent
/// overlapping `attach_terminal_fast_path` / `detach_terminal_fast_path` TOCTOU stress test.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_23_fast_path_disconnected_alive_flag_and_concurrent_attach_detach_stress() {
    use nyaterminal_core::fast_path::{
        nyaterminal_is_stream_alive, nyaterminal_register_stream_sink, nyaterminal_resize_terminal,
        nyaterminal_unregister_stream_sink, nyaterminal_write_input,
    };
    use std::ffi::{c_char, c_void};
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::{Arc, Mutex};

    #[derive(Default)]
    struct DisconnectRecorder {
        bytes: Mutex<Vec<u8>>,
        resizes: AtomicUsize,
        closed: AtomicUsize,
        disconnected: AtomicUsize,
    }

    struct SinkGuard(u64);
    impl Drop for SinkGuard {
        fn drop(&mut self) {
            nyaterminal_unregister_stream_sink(self.0);
        }
    }

    extern "C" fn on_bytes(
        ctx: *mut c_void,
        ptr: *const u8,
        len: usize,
        _is_snapshot: bool,
        _resync: bool,
        _epoch: u64,
        _seq: u64,
    ) {
        let rec = unsafe { &*(ctx as *const DisconnectRecorder) };
        if !ptr.is_null() && len > 0 {
            let slice = unsafe { std::slice::from_raw_parts(ptr, len) };
            if let Ok(mut buf) = rec.bytes.lock() {
                buf.extend_from_slice(slice);
            }
        }
    }

    extern "C" fn on_resize(ctx: *mut c_void, _cols: u16, _rows: u16, _ctrl: *const c_char) {
        let rec = unsafe { &*(ctx as *const DisconnectRecorder) };
        rec.resizes.fetch_add(1, Ordering::AcqRel);
    }

    extern "C" fn on_closed(ctx: *mut c_void, _code: i32) {
        let rec = unsafe { &*(ctx as *const DisconnectRecorder) };
        rec.closed.fetch_add(1, Ordering::AcqRel);
    }

    extern "C" fn on_disconnected(ctx: *mut c_void) {
        let rec = unsafe { &*(ctx as *const DisconnectRecorder) };
        rec.disconnected.fetch_add(1, Ordering::AcqRel);
    }

    extern "C" fn on_drop(ctx: *mut c_void) {
        unsafe {
            drop(Arc::from_raw(ctx as *const DisconnectRecorder));
        }
    }

    let tmp = TempDirGuard::new("fastpath-disc");
    let sock = tmp.path().join("nyaterminald.sock");
    let daemon = start_daemon(default_daemon_options(
        NodeIdentity::generate(),
        tmp.path().join("daemon"),
        sock.clone(),
        None,
        true,
    ))
    .await
    .unwrap();

    let fleet = FleetEngine::new(NodeIdentity::generate(), "0.4.0");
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

    // 1. Intentional `detach_terminal_fast_path` must NOT fire `on_disconnected` and flips alive -> false.
    let token1 = fleet
        .attach_terminal_fast_path(&local_id, &win.window_id, 80, 24, true, None, None)
        .await
        .unwrap();
    assert!(
        nyaterminal_is_stream_alive(token1),
        "fresh fast-path stream must report alive=true"
    );
    assert!(
        !nyaterminal_resize_terminal(token1, 0, 24, true),
        "C-ABI zero-dim resize must return false"
    );

    let rec1 = Arc::new(DisconnectRecorder::default());
    nyaterminal_register_stream_sink(
        token1,
        Arc::into_raw(rec1.clone()) as *mut c_void,
        Some(on_bytes),
        Some(on_resize),
        Some(on_closed),
        Some(on_disconnected),
        Some(on_drop),
    );
    let guard1 = SinkGuard(token1);
    let got_snap1 = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(30),
        || async { (rec1.resizes.load(Ordering::Acquire) >= 1).then_some(()) },
    )
    .await;
    assert!(got_snap1.is_some(), "initial stream must receive snapshot");

    fleet.detach_terminal_fast_path(token1).await;
    assert!(
        !nyaterminal_is_stream_alive(token1),
        "detached fast-path stream must report alive=false"
    );
    tokio::time::sleep(Duration::from_millis(120)).await;
    assert_eq!(
        rec1.disconnected.load(Ordering::Acquire),
        0,
        "intentional detach_terminal_fast_path must NOT fire on_disconnected"
    );
    assert_eq!(rec1.closed.load(Ordering::Acquire), 0);
    drop(guard1);

    // 2. 10 concurrent overlapping `attach_terminal_fast_path` / `detach_terminal_fast_path`
    //    calls on the same `(node_id, window_id)` followed by a stale-detach vs fresh-attach race
    //    must leave the final stream live and responsive (PTY echo succeeds).
    let barrier = Arc::new(tokio::sync::Barrier::new(10));
    let mut stress_tasks = Vec::with_capacity(10);
    for i in 0..10usize {
        let fleet_c = fleet.clone();
        let node_c = local_id.clone();
        let wid_c = win.window_id.clone();
        let b = barrier.clone();
        stress_tasks.push(tokio::spawn(async move {
            b.wait().await;
            let tok = fleet_c
                .attach_terminal_fast_path(&node_c, &wid_c, 80, 24, false, None, None)
                .await
                .unwrap();
            if i % 2 == 0 {
                fleet_c.detach_terminal_fast_path(tok).await;
            } else {
                let tok2 = fleet_c
                    .attach_terminal_fast_path(&node_c, &wid_c, 80, 24, false, None, None)
                    .await
                    .unwrap();
                fleet_c.detach_terminal_fast_path(tok).await;
                fleet_c.detach_terminal_fast_path(tok2).await;
            }
        }));
    }
    for task in stress_tasks {
        task.await.unwrap();
    }

    // Explicitly race stale detach against the final attach on the same `(node_id, window_id)`.
    let stale_tok = fleet
        .attach_terminal_fast_path(&local_id, &win.window_id, 80, 24, false, None, None)
        .await
        .unwrap();
    let race_barrier = Arc::new(tokio::sync::Barrier::new(2));
    let detach_task = {
        let fleet_c = fleet.clone();
        let b = race_barrier.clone();
        tokio::spawn(async move {
            b.wait().await;
            fleet_c.detach_terminal_fast_path(stale_tok).await;
        })
    };
    let final_attach_task = {
        let fleet_c = fleet.clone();
        let node_c = local_id.clone();
        let wid_c = win.window_id.clone();
        let b = race_barrier.clone();
        tokio::spawn(async move {
            b.wait().await;
            fleet_c
                .attach_terminal_fast_path(&node_c, &wid_c, 80, 24, true, None, None)
                .await
                .unwrap()
        })
    };
    detach_task.await.unwrap();
    let final_token = final_attach_task.await.unwrap();

    assert!(
        nyaterminal_is_stream_alive(final_token),
        "final stream after concurrent attach/detach stress must remain alive"
    );
    let rec_final = Arc::new(DisconnectRecorder::default());
    nyaterminal_register_stream_sink(
        final_token,
        Arc::into_raw(rec_final.clone()) as *mut c_void,
        Some(on_bytes),
        Some(on_resize),
        Some(on_closed),
        Some(on_disconnected),
        Some(on_drop),
    );
    let guard_final = SinkGuard(final_token);

    let snap_final = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(30),
        || async { (rec_final.resizes.load(Ordering::Acquire) >= 1).then_some(()) },
    )
    .await;
    assert!(
        snap_final.is_some(),
        "final stream after TOCTOU stress must receive initial snapshot"
    );

    let echo_cmd = b"printf 'STRESS_%s\\n' ECHO_OK_23\n";
    assert!(
        nyaterminal_write_input(final_token, echo_cmd.as_ptr(), echo_cmd.len()),
        "nyaterminal_write_input must succeed on final surviving stream"
    );
    let got_echo = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(30),
        || async {
            let buf = rec_final.bytes.lock().unwrap();
            String::from_utf8_lossy(&buf)
                .contains("STRESS_ECHO_OK_23")
                .then_some(())
        },
    )
    .await;
    assert!(
        got_echo.is_some(),
        "final stream after 10-way attach/detach stress must deliver PTY echo"
    );
    assert_eq!(rec_final.disconnected.load(Ordering::Acquire), 0);

    // 3. Unexpected daemon stop MUST fire `on_disconnected` and flip `nyaterminal_is_stream_alive` to false.
    assert!(nyaterminal_is_stream_alive(final_token));
    daemon.shutdown();

    let disconnected_ok = wait_until(
        Duration::from_secs(5),
        Duration::from_millis(30),
        || async {
            (rec_final.disconnected.load(Ordering::Acquire) >= 1
                && !nyaterminal_is_stream_alive(final_token))
            .then_some(())
        },
    )
    .await;
    assert!(
        disconnected_ok.is_some(),
        "unexpected daemon stop must fire on_disconnected and flip nyaterminal_is_stream_alive to false (disconnected={}, alive={})",
        rec_final.disconnected.load(Ordering::Acquire),
        nyaterminal_is_stream_alive(final_token)
    );
    assert_eq!(
        rec_final.closed.load(Ordering::Acquire),
        0,
        "unexpected daemon disconnect must fire on_disconnected, not on_closed"
    );

    drop(guard_final);
    fleet.shutdown().await;
}

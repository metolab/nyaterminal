mod common;

use common::{
    TempDirGuard, approve, default_daemon_options, default_relay_config, wait_peer_connected,
    wait_until,
};
use nyaterminal_core::{FleetEngine, TerminalStreamEvent};
use nyaterminal_crypto::NodeIdentity;
use nyaterminal_proto::RpcOp;
use nyaterminal_relay::{RelayDb, start_relay_server};
use nyaterminal_transport::CarrierKind;
use nyaterminald::start_daemon;
use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::num::NonZeroU16;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::time::{Duration, Instant};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::broadcast;

/// Controllable local TCP fault-injection proxy: can refuse new connections and forcibly
/// sever all in-flight TCP streams on demand (simulating Wi-Fi/cellular mid-stream drops).
struct FaultProxy {
    addr: SocketAddr,
    accepting: Arc<AtomicBool>,
    kill_tx: broadcast::Sender<()>,
    task: tokio::task::JoinHandle<()>,
}

impl FaultProxy {
    async fn start(upstream: SocketAddr) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let accepting = Arc::new(AtomicBool::new(true));
        let (kill_tx, _) = broadcast::channel::<()>(16);

        let acc_clone = accepting.clone();
        let ktx_clone = kill_tx.clone();
        let task = tokio::spawn(async move {
            loop {
                let Ok((mut client_stream, _)) = listener.accept().await else {
                    break;
                };
                if !acc_clone.load(Ordering::Acquire) {
                    drop(client_stream);
                    continue;
                }
                let mut kill_rx = ktx_clone.subscribe();
                tokio::spawn(async move {
                    let Ok(mut upstream_stream) = TcpStream::connect(upstream).await else {
                        return;
                    };
                    tokio::select! {
                        _ = tokio::io::copy_bidirectional(&mut client_stream, &mut upstream_stream) => {}
                        _ = kill_rx.recv() => {}
                    }
                });
            }
        });
        Self {
            addr,
            accepting,
            kill_tx,
            task,
        }
    }

    fn sever_and_pause(&self) {
        self.accepting.store(false, Ordering::Release);
        let _ = self.kill_tx.send(());
    }

    fn resume(&self) {
        self.accepting.store(true, Ordering::Release);
    }

    fn shutdown(self) {
        // Handled cleanly by Drop (kills all active copy_bidirectional tasks + acceptor).
    }
}

impl Drop for FaultProxy {
    fn drop(&mut self) {
        self.accepting.store(false, Ordering::Release);
        let _ = self.kill_tx.send(());
        self.task.abort();
    }
}

/// Fault-injection test 1: severing the TCP link between Client and Relay mid-stream
/// triggers automatic reconnect and lossless `(epoch, seq)` delta fast-resume with zero corruption.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_fault_proxy_midstream_tcp_drop_recovers_with_delta_fast_resume() {
    let tmp = TempDirGuard::new("fault-drop");
    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(db.clone(), default_relay_config(false, None, vec![]))
        .await
        .unwrap();
    let direct_relay_url = format!("http://{}", relay.local_addr);

    let proxy = FaultProxy::start(relay.local_addr).await;
    let proxy_relay_url = format!("http://{}", proxy.addr);

    let host_id = NodeIdentity::generate();
    let client_id = NodeIdentity::generate();
    approve(&db, &host_id, "fault-host", true, false);
    approve(&db, &client_id, "fault-client", false, true);

    let daemon = start_daemon(default_daemon_options(
        host_id.clone(),
        tmp.path().join("daemon"),
        tmp.path().join("daemon/nyaterminald.sock"),
        Some(direct_relay_url),
        true,
    ))
    .await
    .unwrap();

    let fleet = FleetEngine::new(client_id, "0.4.0");
    fleet.connect_relay_loop(proxy_relay_url, true).await;
    let peer = wait_peer_connected(&fleet, host_id.node_id()).await;
    assert_eq!(peer.carrier(), CarrierKind::RelayWss);

    let win = peer
        .create_window(80, 24, None, Some(vec!["/bin/sh".into()]), BTreeMap::new())
        .await
        .unwrap();
    let mut rx = peer
        .attach_terminal(win.window_id.clone(), 80, 24, None, None, true)
        .await
        .unwrap();
    let mut vt = vt100::Parser::new(
        NonZeroU16::new(24).unwrap(),
        NonZeroU16::new(80).unwrap(),
        5000,
    );

    peer.send_input(
        win.window_id.clone(),
        b"echo BEFORE_FAULT_DROP_111\n".to_vec(),
    )
    .await
    .unwrap();

    let mut epoch = 0u64;
    let mut last_seq = 0u64;
    let deadline = Instant::now() + Duration::from_secs(5);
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
            if vt.screen().contents().contains("BEFORE_FAULT_DROP_111") {
                break;
            }
        }
    }
    assert!(vt.screen().contents().contains("BEFORE_FAULT_DROP_111"));
    assert!(epoch > 0 && last_seq > 0);

    // 1. Sever TCP connection mid-stream via fault proxy
    proxy.sever_and_pause();
    drop(rx);

    peer.trigger_keepalive_probe();
    let dropped = wait_until(
        Duration::from_secs(6),
        Duration::from_millis(80),
        || async { peer.is_closed().then_some(()) },
    )
    .await;
    assert!(dropped.is_some(), "peer must detect mid-stream TCP drop");

    // 2. Restore network through proxy and poke connectivity
    proxy.resume();
    fleet.poke_connectivity().await;

    let peer2 = wait_until(
        Duration::from_secs(10),
        Duration::from_millis(80),
        || async {
            fleet
                .peer_for(host_id.node_id())
                .await
                .ok()
                .filter(|p| !p.is_closed())
        },
    )
    .await
    .expect("FleetEngine did not recover after fault proxy resumed");

    // 3. Reattach using `(last_seq, epoch)` -> MUST fast-resume delta without Snapshot wipe
    let mut rx2 = peer2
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
    peer2
        .send_input(
            win.window_id.clone(),
            b"echo AFTER_FAULT_RECOVERY_222\n".to_vec(),
        )
        .await
        .unwrap();

    let mut saw_snapshot = false;
    let mut saw_after = false;
    let d2 = Instant::now() + Duration::from_secs(5);
    while Instant::now() < d2 {
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(200), rx2.recv()).await {
            match ev {
                TerminalStreamEvent::Snapshot { .. } => saw_snapshot = true,
                TerminalStreamEvent::Data { bytes, .. } => {
                    vt.process(&bytes);
                    if vt.screen().contents().contains("AFTER_FAULT_RECOVERY_222") {
                        saw_after = true;
                        break;
                    }
                }
                _ => {}
            }
        }
    }
    assert!(
        !saw_snapshot && saw_after,
        "reattach after mid-stream TCP drop must resume cleanly via delta without RIS snapshot"
    );

    proxy.shutdown();
    daemon.shutdown();
    relay.shutdown();
}

/// Fault-injection test 2: when a host's `public_endpoints` points at a blackholed/stalled
/// TCP listener (accepts socket, never responds), `FleetEngine` actually attempts the direct
/// endpoint (`hits >= 1`), times out promptly, and falls back transparently to WSS relay.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_fault_proxy_blackholed_direct_tcp_falls_back_to_wss_relay() {
    let tmp = TempDirGuard::new("fault-blackhole");
    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(db.clone(), default_relay_config(true, None, vec![]))
        .await
        .unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());

    let blackhole = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let blackhole_addr = blackhole.local_addr().unwrap();
    let blackhole_hits = Arc::new(AtomicUsize::new(0));
    let hits_clone = blackhole_hits.clone();
    let blackhole_task = tokio::spawn(async move {
        let mut held = Vec::new();
        while let Ok((stream, _)) = blackhole.accept().await {
            hits_clone.fetch_add(1, Ordering::Release);
            held.push(stream);
        }
    });

    let host_id = NodeIdentity::generate();
    let client_id = NodeIdentity::generate();
    approve(&db, &host_id, "blackholed-host", true, false);
    approve(&db, &client_id, "fallback-client", false, true);

    db.update_node_config(
        host_id.node_id(),
        None,
        Some(vec![blackhole_addr.to_string()]),
        None,
    )
    .unwrap();

    let daemon = start_daemon(default_daemon_options(
        host_id.clone(),
        tmp.path().join("daemon"),
        tmp.path().join("daemon/nyaterminald.sock"),
        Some(relay_url.clone()),
        true,
    ))
    .await
    .unwrap();

    // Ensure host daemon is online on relay BEFORE measuring client fallback latency
    let host_online = wait_until(
        Duration::from_secs(6),
        Duration::from_millis(60),
        || async {
            relay
                .hub
                .build_directory()
                .await
                .into_iter()
                .any(|n| n.node_id == *host_id.node_id() && n.online)
                .then_some(())
        },
    )
    .await;
    assert!(host_online.is_some(), "host must be online on relay");

    let t0 = Instant::now();
    let fleet = FleetEngine::new(client_id, "0.4.0");
    fleet.connect_relay_loop(relay_url, true).await;
    let peer = wait_peer_connected(&fleet, host_id.node_id()).await;
    assert_eq!(
        peer.carrier(),
        CarrierKind::RelayWss,
        "stalled direct TCP endpoint must fall back cleanly to WSS relay"
    );
    assert!(
        blackhole_hits.load(Ordering::Acquire) >= 1,
        "client must actually have attempted the blackholed direct TCP endpoint before falling back"
    );
    assert!(
        t0.elapsed() < Duration::from_secs(8),
        "fallback to WSS relay took too long: {:?}",
        t0.elapsed()
    );
    peer.rpc(RpcOp::Ping).await.unwrap();

    blackhole_task.abort();
    daemon.shutdown();
    relay.shutdown();
}

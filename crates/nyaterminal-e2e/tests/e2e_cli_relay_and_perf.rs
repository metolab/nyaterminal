mod common;

use common::{
    TempDirGuard, approve, default_daemon_options, default_relay_config, start_mock_http_server,
    wait_until, workspace_bin,
};
use nyaterminal_core::load_or_create_client_identity;
use nyaterminal_crypto::{
    NodeIdentity, generate_release_keypair, sign_release_manifest, verify_release_manifest,
};
use nyaterminal_proto::{
    ChannelAsset, ChannelManifest, MANIFEST_SCHEMA_VERSION, MIN_SUPPORTED_PROTOCOL_VERSION,
    PROTOCOL_VERSION, current_arch, current_os_name,
};
use nyaterminal_relay::{RelayDb, start_relay_server};
use nyaterminal_transport::E2eeSession;
use nyaterminald::osc::StreamScanner;
use nyaterminald::start_daemon;
use nyaterminald::terminal::RawRingBuffer;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};
use tokio::io::AsyncWriteExt;

/// End-to-end integration test for `nyaterminal-cli`:
/// Exercises `nodes`, `host-info`, `create`, `windows`, `ls`, `upload --policy rename`,
/// `download`, `label`, `release-keygen`, and `release-sign --key-stdin` against live servers.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_cli_end_to_end_commands_and_release_signing() {
    use tokio::process::Command as AsyncCommand;

    let tmp = TempDirGuard::new("cli-e2e");
    let cli_bin = workspace_bin("nyaterminal-cli");

    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(db.clone(), default_relay_config(true, None, vec![]))
        .await
        .unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());

    let host_id = NodeIdentity::generate();
    let cli_data_dir = tmp.path().join("cli-data");
    std::fs::create_dir_all(&cli_data_dir).unwrap();
    let cli_id = load_or_create_client_identity(&cli_data_dir).unwrap();

    approve(&db, &host_id, "cli-test-host", true, false);
    approve(&db, &cli_id, "cli-test-client", false, true);

    let sock = tmp.path().join("daemon/nyaterminald.sock");
    let daemon = start_daemon(default_daemon_options(
        host_id.clone(),
        tmp.path().join("daemon"),
        sock.clone(),
        Some(relay_url.clone()),
        true,
    ))
    .await
    .unwrap();

    // Wait for daemon to connect to relay
    let online = wait_until(
        Duration::from_secs(8),
        Duration::from_millis(60),
        || async {
            let dir = relay.hub.build_directory().await;
            dir.iter()
                .any(|n| n.node_id == *host_id.node_id() && n.online)
                .then_some(())
        },
    )
    .await;
    assert!(
        online.is_some(),
        "daemon must appear online in relay directory"
    );

    let run_cli = |args: &[&str]| {
        let mut cmd = AsyncCommand::new(&cli_bin);
        cmd.arg("--data-dir")
            .arg(&cli_data_dir)
            .arg("--relay")
            .arg(&relay_url)
            .arg("--insecure")
            .args(args)
            .env("NO_PROXY", "127.0.0.1,localhost")
            .env("no_proxy", "127.0.0.1,localhost");
        cmd
    };

    // 1. `nodes` lists our online host
    let nodes_out = run_cli(&["nodes"]).output().await.unwrap();
    let nodes_stdout = String::from_utf8_lossy(&nodes_out.stdout);
    assert!(
        nodes_out.status.success(),
        "cli nodes failed: stderr={}",
        String::from_utf8_lossy(&nodes_out.stderr)
    );
    assert!(
        nodes_stdout.contains("cli-test-host") && nodes_stdout.contains(host_id.node_id().as_str()),
        "expected host in cli nodes output: {nodes_stdout}"
    );

    // 2. `host-info` queries live daemon runtime metadata
    let host_info_out = run_cli(&["host-info", host_id.node_id().as_str()])
        .output()
        .await
        .unwrap();
    let host_info_stdout = String::from_utf8_lossy(&host_info_out.stdout);
    assert!(
        host_info_out.status.success(),
        "cli host-info failed: stderr={}",
        String::from_utf8_lossy(&host_info_out.stderr)
    );
    assert!(
        host_info_stdout.contains(&format!("(proto v{PROTOCOL_VERSION})")),
        "expected (proto v{PROTOCOL_VERSION}) in host-info output: {host_info_stdout}"
    );

    // 3. `create` -> `windows` -> `label` via local Unix socket
    let work_dir = tmp.path().join("cli-work");
    std::fs::create_dir_all(&work_dir).unwrap();

    let create_out = AsyncCommand::new(&cli_bin)
        .args([
            "--local-socket",
            sock.to_str().unwrap(),
            "create",
            "local",
            "--group",
            "cli-grp",
            "--cwd",
            work_dir.to_str().unwrap(),
        ])
        .output()
        .await
        .unwrap();
    let create_stdout = String::from_utf8_lossy(&create_out.stdout);
    assert!(
        create_out.status.success(),
        "cli create failed: stderr={}",
        String::from_utf8_lossy(&create_out.stderr)
    );
    let win_id = create_stdout
        .lines()
        .find_map(|l| l.strip_prefix("Created window "))
        .and_then(|rest| rest.split_whitespace().next())
        .unwrap_or_else(|| panic!("expected Created window ID in output: {create_stdout}"))
        .to_string();

    let label_out = AsyncCommand::new(&cli_bin)
        .args([
            "--local-socket",
            sock.to_str().unwrap(),
            "label",
            "local",
            &win_id,
            "env=staging",
        ])
        .output()
        .await
        .unwrap();
    assert!(
        label_out.status.success(),
        "cli label failed: stderr={}",
        String::from_utf8_lossy(&label_out.stderr)
    );

    let wins_out = AsyncCommand::new(&cli_bin)
        .args(["--local-socket", sock.to_str().unwrap(), "windows", "local"])
        .output()
        .await
        .unwrap();
    let wins_stdout = String::from_utf8_lossy(&wins_out.stdout);
    assert!(wins_out.status.success());
    assert!(wins_stdout.contains(&win_id) && wins_stdout.contains("cli-grp"));

    // 4. `upload --policy rename`, `ls`, and `download`
    let local_src = tmp.path().join("hello-cli.txt");
    std::fs::write(&local_src, b"CLI_E2E_PAYLOAD_V1").unwrap();
    let remote_dst = work_dir.join("uploaded.txt");

    for _ in 0..2 {
        let up_out = AsyncCommand::new(&cli_bin)
            .args([
                "--local-socket",
                sock.to_str().unwrap(),
                "upload",
                "local",
                local_src.to_str().unwrap(),
                remote_dst.to_str().unwrap(),
                "--policy",
                "rename",
            ])
            .output()
            .await
            .unwrap();
        assert!(
            up_out.status.success(),
            "cli upload failed: stderr={}",
            String::from_utf8_lossy(&up_out.stderr)
        );
    }
    assert!(work_dir.join("uploaded.txt").is_file());
    assert!(work_dir.join("uploaded (1).txt").is_file());

    let ls_out = AsyncCommand::new(&cli_bin)
        .args([
            "--local-socket",
            sock.to_str().unwrap(),
            "ls",
            "local",
            work_dir.to_str().unwrap(),
        ])
        .output()
        .await
        .unwrap();
    assert!(ls_out.status.success());
    assert!(String::from_utf8_lossy(&ls_out.stdout).contains("uploaded (1).txt"));

    let dl_path = tmp.path().join("downloaded.txt");
    let dl_out = AsyncCommand::new(&cli_bin)
        .args([
            "--local-socket",
            sock.to_str().unwrap(),
            "download",
            "local",
            remote_dst.to_str().unwrap(),
            dl_path.to_str().unwrap(),
        ])
        .output()
        .await
        .unwrap();
    assert!(dl_out.status.success());
    assert_eq!(std::fs::read(&dl_path).unwrap(), b"CLI_E2E_PAYLOAD_V1");

    // 5. `release-keygen` and `release-sign --key-stdin` (no secret exposed in argv!)
    let keygen_out = AsyncCommand::new(&cli_bin)
        .arg("release-keygen")
        .output()
        .await
        .unwrap();
    assert!(keygen_out.status.success());
    let keygen_stdout = String::from_utf8_lossy(&keygen_out.stdout);
    let hex_keys: Vec<String> = keygen_stdout
        .lines()
        .map(str::trim)
        .filter(|l| l.len() == 64 && l.bytes().all(|b| b.is_ascii_hexdigit()))
        .map(str::to_string)
        .collect();
    assert_eq!(
        hex_keys.len(),
        2,
        "expected secret seed + pubkey 64-hex lines in release-keygen output:\n{keygen_stdout}"
    );
    let seed_hex = hex_keys[0].clone();
    let pub_hex = hex_keys[1].clone();

    let manifest_file = tmp.path().join("manifest.json");
    let sig_file = tmp.path().join("manifest.json.sig");
    std::fs::write(&manifest_file, b"{\"test\":\"release-sign-stdin\"}\n").unwrap();

    let mut sign_child = AsyncCommand::new(&cli_bin)
        .args([
            "release-sign",
            manifest_file.to_str().unwrap(),
            "--key-stdin",
            "--out",
            sig_file.to_str().unwrap(),
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    if let Some(mut stdin) = sign_child.stdin.take() {
        stdin
            .write_all(format!("{seed_hex}\n").as_bytes())
            .await
            .unwrap();
        stdin.shutdown().await.unwrap();
    }
    let sign_out = sign_child.wait_with_output().await.unwrap();
    assert!(
        sign_out.status.success(),
        "release-sign --key-stdin failed: stderr={}",
        String::from_utf8_lossy(&sign_out.stderr)
    );
    let sig_bytes = std::fs::read(&sig_file).unwrap();
    verify_release_manifest(
        &std::fs::read(&manifest_file).unwrap(),
        &sig_bytes,
        &[pub_hex],
    )
    .expect("signature emitted by release-sign --key-stdin must verify");

    daemon.shutdown();
    relay.shutdown();
}

/// End-to-end test for `nyaterminal-relay self-update`:
/// - Rejects untrusted / forged Ed25519 manifest signature
/// - `--dry-run` detects signed `99.0.0` release without replacing binary
/// - Real `self-update` downloads `.tar.gz`, verifies Ed25519 + SHA-256, atomically replaces binary,
///   runs post-install `--version` check, and leaves zero `.bak`/`.new` leftovers.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_relay_self_update_signed_manifest_and_atomic_replace() {
    use tokio::process::Command as AsyncCommand;

    let tmp = TempDirGuard::new("relay-upd");
    let built_relay = workspace_bin("nyaterminal-relay");

    let os = current_os_name();
    let arch = current_arch();
    let platform_key = format!("{os}-{arch}");
    let target_ver = "99.0.0";
    let tag = format!("relay-v{target_ver}");
    let archive_name = format!("nyaterminal-relay-{target_ver}-{os}-{arch}.tar.gz");

    let pkg_dir = tmp.path().join("pkg");
    std::fs::create_dir_all(&pkg_dir).unwrap();
    let archive_path = pkg_dir.join(&archive_name);
    let tar_status = Command::new("tar")
        .args([
            "-C",
            built_relay.parent().unwrap().to_str().unwrap(),
            "-czf",
            archive_path.to_str().unwrap(),
            "nyaterminal-relay",
        ])
        .status()
        .unwrap();
    assert!(tar_status.success());

    let archive_bytes = std::fs::read(&archive_path).unwrap();
    let archive_sha = hex::encode(Sha256::digest(&archive_bytes));
    let (sec_key, pub_key) = generate_release_keypair();
    let (_wrong_sec, wrong_pub) = generate_release_keypair();

    let mut assets = BTreeMap::new();
    assets.insert(
        platform_key,
        ChannelAsset {
            filename: archive_name.clone(),
            sha256: archive_sha,
            size: archive_bytes.len() as u64,
        },
    );
    let manifest = ChannelManifest {
        schema: MANIFEST_SCHEMA_VERSION,
        component: "relay".into(),
        channel: "stable".into(),
        version: target_ver.into(),
        tag: tag.clone(),
        protocol_version: PROTOCOL_VERSION,
        min_protocol_version: MIN_SUPPORTED_PROTOCOL_VERSION,
        published_at: "2026-12-26T00:00:00Z".into(),
        release_seq: Some(99),
        assets,
    };
    let manifest_bytes = serde_json::to_vec(&manifest).unwrap();
    let manifest_sig = sign_release_manifest(&sec_key, &manifest_bytes)
        .unwrap()
        .into_bytes();

    // Also serve a beta channel whose archive bytes are corrupted (SHA-256 mismatch)
    let beta_manifest = ChannelManifest {
        channel: "beta".into(),
        ..manifest.clone()
    };
    let beta_bytes = serde_json::to_vec(&beta_manifest).unwrap();
    let beta_sig = sign_release_manifest(&sec_key, &beta_bytes)
        .unwrap()
        .into_bytes();

    let mut routes: BTreeMap<String, Vec<u8>> = BTreeMap::new();
    routes.insert(
        format!("/releases/download/{tag}/{archive_name}"),
        archive_bytes,
    );
    routes.insert("/channels/v1/relay/stable.json".into(), manifest_bytes);
    routes.insert("/channels/v1/relay/stable.json.sig".into(), manifest_sig);
    let (mirror_url, mirror_task) = start_mock_http_server(routes).await;

    let mut bad_routes: BTreeMap<String, Vec<u8>> = BTreeMap::new();
    bad_routes.insert(
        format!("/releases/download/{tag}/{archive_name}"),
        b"corrupted-tar-gz-bytes".to_vec(),
    );
    bad_routes.insert("/channels/v1/relay/beta.json".into(), beta_bytes);
    bad_routes.insert("/channels/v1/relay/beta.json.sig".into(), beta_sig);
    let (bad_mirror_url, bad_mirror_task) = start_mock_http_server(bad_routes).await;

    // Copy relay binary into an isolated writable directory so self-update replaces ONLY the copy!
    let install_dir = tmp.path().join("relay-install");
    std::fs::create_dir_all(&install_dir).unwrap();
    let relay_copy = install_dir.join("nyaterminal-relay");
    std::fs::copy(&built_relay, &relay_copy).unwrap();
    #[cfg(unix)]
    let before_ino = {
        use std::os::unix::fs::MetadataExt;
        std::fs::metadata(&relay_copy).unwrap().ino()
    };

    // 1. Untrusted pubkey must FAIL signature verification!
    let bad_key_out = AsyncCommand::new(&relay_copy)
        .args([
            "--data-dir",
            tmp.path().join("db").to_str().unwrap(),
            "self-update",
            "--source",
            &mirror_url,
            "--trusted-pubkey",
            &wrong_pub,
            "--dry-run",
        ])
        .env("NO_PROXY", "127.0.0.1,localhost")
        .env("no_proxy", "127.0.0.1,localhost")
        .output()
        .await
        .unwrap();
    assert!(
        !bad_key_out.status.success(),
        "relay self-update must reject manifest signed by untrusted key"
    );

    // 1b. Corrupted archive (SHA-256 mismatch) must FAIL without touching binary or leaving leftovers!
    let bad_sha_out = AsyncCommand::new(&relay_copy)
        .args([
            "--data-dir",
            tmp.path().join("db").to_str().unwrap(),
            "self-update",
            "--channel",
            "beta",
            "--source",
            &bad_mirror_url,
            "--trusted-pubkey",
            &pub_key,
        ])
        .env("NO_PROXY", "127.0.0.1,localhost")
        .env("no_proxy", "127.0.0.1,localhost")
        .output()
        .await
        .unwrap();
    assert!(
        !bad_sha_out.status.success(),
        "relay self-update must abort on corrupted archive SHA-256 mismatch"
    );
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        assert_eq!(
            std::fs::metadata(&relay_copy).unwrap().ino(),
            before_ino,
            "failed self-update must leave original binary inode untouched"
        );
    }

    // 2. `--dry-run` with trusted pubkey detects update cleanly
    let dry_out = AsyncCommand::new(&relay_copy)
        .args([
            "--data-dir",
            tmp.path().join("db").to_str().unwrap(),
            "self-update",
            "--source",
            &mirror_url,
            "--trusted-pubkey",
            &pub_key,
            "--dry-run",
        ])
        .env("NO_PROXY", "127.0.0.1,localhost")
        .env("no_proxy", "127.0.0.1,localhost")
        .output()
        .await
        .unwrap();
    let dry_stdout = String::from_utf8_lossy(&dry_out.stdout);
    assert!(
        dry_out.status.success(),
        "relay self-update --dry-run failed: stderr={}",
        String::from_utf8_lossy(&dry_out.stderr)
    );
    assert!(dry_stdout.contains("v99.0.0"));

    // 3. Real `self-update` downloads, verifies, replaces atomically (new inode!), and cleans up `.bak`/`.new`
    let real_out = AsyncCommand::new(&relay_copy)
        .args([
            "--data-dir",
            tmp.path().join("db").to_str().unwrap(),
            "self-update",
            "--source",
            &mirror_url,
            "--trusted-pubkey",
            &pub_key,
        ])
        .env("NO_PROXY", "127.0.0.1,localhost")
        .env("no_proxy", "127.0.0.1,localhost")
        .output()
        .await
        .unwrap();
    let real_stdout = String::from_utf8_lossy(&real_out.stdout);
    assert!(
        real_out.status.success(),
        "relay self-update failed:\nstdout={real_stdout}\nstderr={}",
        String::from_utf8_lossy(&real_out.stderr)
    );
    assert!(real_stdout.contains("Verified Ed25519 manifest signature"));
    assert!(real_stdout.contains("Installed nyaterminal-relay v99.0.0"));
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        assert_ne!(
            std::fs::metadata(&relay_copy).unwrap().ino(),
            before_ino,
            "atomic self-update rename must replace the on-disk binary with a new inode"
        );
    }

    let leftovers: Vec<_> = std::fs::read_dir(&install_dir)
        .unwrap()
        .filter_map(|e| e.ok())
        .map(|e| e.file_name().to_string_lossy().to_string())
        .collect();
    assert_eq!(
        leftovers,
        vec!["nyaterminal-relay".to_string()],
        "self-update must leave no .new or .bak leftover files"
    );

    // Replaced binary executes cleanly
    let ver_check = Command::new(&relay_copy).arg("--version").output().unwrap();
    assert!(ver_check.status.success());

    bad_mirror_task.abort();
    mirror_task.abort();
}

/// Lightweight deterministic performance regression tests on core hot paths:
/// - `StreamScanner` (ECMA-48 + OSC 8/7501/9;4 + memchr3 fast path) over 4 MiB mixed VT stream
/// - `RawRingBuffer` (16 KiB -> 4 MiB doubling contiguous circular buffer) including circular wrap-around
/// - `NoiseSession` (`AuthenticatedV4`) over 1,000 × 4 KiB frames across priorities P0..P3
#[test]
fn test_perf_hot_path_osc_scanner_ring_buffer_and_noise_v4() {
    #[cfg(debug_assertions)]
    let (osc_budget, ring_budget, noise_budget) = (
        Duration::from_secs(15),
        Duration::from_secs(5),
        Duration::from_secs(15),
    );
    #[cfg(not(debug_assertions))]
    let (osc_budget, ring_budget, noise_budget) = (
        Duration::from_secs(1),
        Duration::from_millis(500),
        Duration::from_secs(1),
    );

    // 1. StreamScanner 4 MiB mixed ANSI/TrueColor/OSC stream
    let sample_line = b"\x1b[38;2;80;200;120m[INFO]\x1b[0m Processing \x1b]8;;https://nyaterminal.dev/doc\x1b\\link\x1b]8;;\x1b\\ output line 1234567890 abcdefghijklmnopqrstuvwxyz\r\n";
    let mut payload = Vec::with_capacity(4 * 1024 * 1024 + sample_line.len());
    while payload.len() < 4 * 1024 * 1024 {
        payload.extend_from_slice(sample_line);
    }
    let mut scanner = StreamScanner::new();
    let t0 = Instant::now();
    let mut event_count = 0usize;
    for chunk in payload.chunks(4096) {
        event_count += scanner.feed(chunk).len();
    }
    let osc_elapsed = t0.elapsed();
    assert!(event_count > 10_000, "scanner must parse all OSC 8 events");
    assert!(
        osc_elapsed < osc_budget,
        "StreamScanner 4 MiB throughput regressed: {:?} (budget {:?})",
        osc_elapsed,
        osc_budget
    );

    // 2. RawRingBuffer 20,000 interactive 16-byte pushes + circular wrap-around past 4 MiB
    let mut ring = RawRingBuffer::new(4 * 1024 * 1024);
    let t1 = Instant::now();
    for i in 0..20_000u64 {
        let mut msg = [b'x'; 16];
        msg[..8].copy_from_slice(&i.to_be_bytes());
        let (s, e) = ring.push(&msg);
        assert_eq!(e - s, 16);
    }
    assert_eq!(ring.start_seq(), 0);
    assert_eq!(ring.end_seq(), 320_000);
    let read_back = ring.read_from(0).unwrap();
    assert_eq!(read_back.len(), 320_000);

    // Push an additional 5 MiB to exercise doubling + circular wrap-around eviction
    let wrap_chunk = vec![b'W'; 64 * 1024];
    for _ in 0..80 {
        ring.push(&wrap_chunk);
    }
    let sentinel = b"RING_WRAP_TAIL_OK";
    let (tail_start, tail_end) = ring.push(sentinel);
    assert!(
        ring.start_seq() > 0,
        "ring buffer must evict oldest bytes after exceeding 4 MiB capacity"
    );
    assert!(
        ring.read_from(0).is_none(),
        "evicted seq=0 must return None"
    );
    assert_eq!(ring.read_from(tail_start).unwrap(), sentinel);
    assert_eq!(ring.end_seq(), tail_end);
    let ring_elapsed = t1.elapsed();
    assert!(
        ring_elapsed < ring_budget,
        "RawRingBuffer throughput regression: {:?} (budget {:?})",
        ring_elapsed,
        ring_budget
    );

    // 3. Noise v4 E2EE 1,000 × 4 KiB frames across all 4 priorities
    let a = NodeIdentity::generate();
    let b = NodeIdentity::generate();
    let (init, init_pkt) =
        E2eeSession::start_initiator_v4(&a, b.node_id().clone(), b.x25519_pubkey()).unwrap();
    let (sess_b, resp_pkt) =
        E2eeSession::accept_responder(&b, init_pkt, Some(a.x25519_pubkey())).unwrap();
    let sess_a = init.finish(resp_pkt).unwrap();

    let block = vec![0x5Au8; 4096];
    let t2 = Instant::now();
    for i in 0..1_000u64 {
        let lane = match i % 4 {
            0 => nyaterminal_proto::LaneId::CONTROL,
            1 => nyaterminal_proto::LaneId(16),
            2 => nyaterminal_proto::LaneId::BULK_RPC,
            _ => nyaterminal_proto::LaneId::for_transfer_v4(i),
        };
        let pkt = sess_a
            .seal(
                lane,
                nyaterminal_proto::AppMessage::FileChunk {
                    transfer_id: i,
                    offset: 0,
                    data: block.clone(),
                    eof: true,
                },
            )
            .unwrap();
        let out = sess_b.open_on_lane(lane, pkt).unwrap();
        assert_eq!(out.len(), 1);
    }
    let noise_elapsed = t2.elapsed();
    assert!(
        noise_elapsed < noise_budget,
        "Noise v4 4 MiB encrypt+decrypt regression: {:?} (budget {:?})",
        noise_elapsed,
        noise_budget
    );
}

#[test]
fn test_resolve_profile_dir_classic_and_build_dir_layouts() {
    use std::path::{Path, PathBuf};

    assert_eq!(
        common::resolve_profile_dir(Path::new("/repo/target/debug/deps/e2e_agent_osc-deadbeef")),
        Some(PathBuf::from("/repo/target/debug"))
    );
    assert_eq!(
        common::resolve_profile_dir(Path::new(
            "/repo/target/debug/build/nyaterminal-e2e/0bce753ab8212ac0/out/e2e_agent_osc-0bce753ab8212ac0"
        )),
        Some(PathBuf::from("/repo/target/debug"))
    );
    assert_eq!(
        common::resolve_profile_dir(Path::new(
            "/repo/target/x86_64-unknown-linux-gnu/release/build/nyaterminal-e2e/abc123/out/e2e_agent_osc-abc123"
        )),
        Some(PathBuf::from(
            "/repo/target/x86_64-unknown-linux-gnu/release"
        ))
    );
    assert_eq!(
        common::resolve_profile_dir(Path::new("/repo/target/release/e2e_bin")),
        Some(PathBuf::from("/repo/target/release"))
    );
    assert_eq!(
        common::resolve_profile_dir(Path::new("/repo/target/out/e2e_bin")),
        Some(PathBuf::from("/repo/target/out"))
    );
    assert_eq!(
        common::resolve_profile_dir(Path::new(
            "/repo/target/x86_64-unknown-linux-gnu/release/deps/e2e_agent_osc-deadbeef"
        )),
        Some(PathBuf::from(
            "/repo/target/x86_64-unknown-linux-gnu/release"
        ))
    );
}

/// Verifies transparent co-located Unix socket fast-path in `FleetEngine::connect_host_peer`:
/// - When `local_unix_probe_path` points to a daemon whose `Status` IPC `NodeId` matches the
///   target host, `connect_host_peer` transparently connects over `CarrierKind::LocalUnix`
///   (bypassing TCP/E2EE/proxies) with zero duplicate nodes in the fleet snapshot.
/// - When the socket belongs to a different `NodeId`, `connect_host_peer` cleanly falls back to
///   `CarrierKind::DirectTcp`.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_local_unix_fast_path_upgrades_only_matching_node_id() {
    use nyaterminal_core::FleetEngine;
    use nyaterminal_proto::{Capabilities, NodeInfo, Platform};
    use nyaterminal_transport::CarrierKind;

    let tmp = TempDirGuard::new("local-unix-fast-path");
    let host_id = NodeIdentity::generate();
    let other_host_id = NodeIdentity::generate();
    let client_id = NodeIdentity::generate();

    let sock_a = tmp.path().join("daemon-a/nyaterminald.sock");
    let mut opts_a = default_daemon_options(
        host_id.clone(),
        tmp.path().join("daemon-a"),
        sock_a.clone(),
        None,
        true,
    );
    opts_a.extra_trusted_peers = vec![(client_id.node_id().clone(), client_id.x25519_pubkey())];
    let daemon_a = start_daemon(opts_a).await.unwrap();

    let sock_b = tmp.path().join("daemon-b/nyaterminald.sock");
    let mut opts_b = default_daemon_options(
        other_host_id.clone(),
        tmp.path().join("daemon-b"),
        sock_b.clone(),
        None,
        true,
    );
    opts_b.extra_trusted_peers = vec![(client_id.node_id().clone(), client_id.x25519_pubkey())];
    let daemon_b = start_daemon(opts_b).await.unwrap();

    let info_a = NodeInfo {
        node_id: host_id.node_id().clone(),
        display_name: "local-mac".into(),
        ed25519_pubkey: host_id.ed25519_pubkey(),
        x25519_pubkey: host_id.x25519_pubkey(),
        platform: Platform::current(),
        capabilities: Capabilities {
            host: true,
            client: false,
        },
        online: true,
        last_seen_unix: 0,
        lan_endpoints: vec![format!("127.0.0.1:{}", daemon_a.direct_addr.port())],
        public_endpoints: vec![],
        labels: BTreeMap::new(),
        relay_carrier: None,
        version: None,
    };
    let info_b = NodeInfo {
        node_id: other_host_id.node_id().clone(),
        display_name: "remote-host".into(),
        ed25519_pubkey: other_host_id.ed25519_pubkey(),
        x25519_pubkey: other_host_id.x25519_pubkey(),
        platform: Platform::current(),
        capabilities: Capabilities {
            host: true,
            client: false,
        },
        online: true,
        last_seen_unix: 0,
        lan_endpoints: vec![format!("127.0.0.1:{}", daemon_b.direct_addr.port())],
        public_endpoints: vec![],
        labels: BTreeMap::new(),
        relay_carrier: None,
        version: None,
    };

    let engine = FleetEngine::new(client_id, "0.4.2-test");
    engine.set_local_unix_probe_path(Some(sock_a.clone())).await;

    // Seed both online hosts into the directory as if discovered via relay.
    engine
        .reconcile_directory_for_test(vec![info_a.clone(), info_b.clone()])
        .await;

    // Wait for both peers to connect and verify carriers:
    // - host A matches `sock_a` -> transparently upgraded to `local-unix`
    // - host B does not match `sock_a` -> stays on `direct-tcp`
    let connected = wait_until(
        Duration::from_secs(6),
        Duration::from_millis(40),
        || async {
            let snap = engine.snapshot().await;
            let na = snap
                .nodes
                .iter()
                .find(|n| n.info.node_id == *host_id.node_id())?;
            let nb = snap
                .nodes
                .iter()
                .find(|n| n.info.node_id == *other_host_id.node_id())?;
            if na.connected && nb.connected {
                Some((
                    snap.nodes.len(),
                    na.active_carrier.clone(),
                    nb.active_carrier.clone(),
                ))
            } else {
                None
            }
        },
    )
    .await
    .expect("both hosts must connect");

    assert_eq!(
        connected.0, 2,
        "must not duplicate local node in fleet snapshot"
    );
    assert_eq!(
        connected.1.as_deref(),
        Some(CarrierKind::LocalUnix.as_str()),
        "matching local daemon must transparently upgrade to LocalUnix"
    );
    assert_eq!(
        connected.2.as_deref(),
        Some(CarrierKind::DirectTcp.as_str()),
        "non-matching daemon must fall back cleanly to DirectTcp"
    );

    engine.shutdown_sync();
    drop(daemon_a);
    drop(daemon_b);
}

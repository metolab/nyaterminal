mod common;

use common::{
    KillOnDrop, TempDirGuard, approve, default_relay_config, start_mock_http_server, wait_for_text,
    wait_peer_connected, wait_socket_ready, wait_until, workspace_bin,
};
use nyaterminal_core::{FleetEngine, FleetUpdate, PeerClient, TerminalStreamEvent};
use nyaterminal_crypto::{NodeIdentity, generate_release_keypair, sign_release_manifest};
use nyaterminal_proto::{
    Capabilities, ChannelAsset, ChannelManifest, EnrollRequest, LABEL_GROUP,
    MANIFEST_SCHEMA_VERSION, MIN_SUPPORTED_PROTOCOL_VERSION, NodeId, PROTOCOL_VERSION, Platform,
    RelayVersionInfo, StartUpgradeRequest, UpdateChannel, UpdateSource, UpgradeArchiveFormat,
    UpgradeErrorCode, UpgradeSource, UpgradeStage, current_arch, current_os_name,
};
use nyaterminal_relay::{RELAY_VERSION, RelayDb, start_relay_server};
use nyaterminald::DaemonStoredConfig;
use nyaterminald::self_update::DAEMON_VERSION;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::num::NonZeroU16;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

/// 9. ZERO-DOWNTIME HOT UPGRADE: execv replaces `nyaterminald` in-place while preserving
/// exact daemon PID, incrementing generation (1 -> 2), keeping exact child shell PID alive,
/// preserving shell variables, screen scrollback, and window labels.
#[tokio::test]
async fn test_09_zero_downtime_hot_upgrade_preserves_pty_and_shell_pid() {
    let tmp = TempDirGuard::new("upgrade");
    let cfg_dir = tmp.path().join("daemon-cfg");
    std::fs::create_dir_all(&cfg_dir).unwrap();
    let sock = cfg_dir.join("nyaterminald.sock");

    let bin_v1 = tmp.path().join("nyaterminald-v1");
    let bin_v2 = tmp.path().join("nyaterminald-v2");
    let built_bin = workspace_bin("nyaterminald");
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
    let _guard = KillOnDrop(daemon_child);

    wait_socket_ready(&sock, Duration::from_secs(5)).await;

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
            b"export HOT_SECRET=alive_across_execv_777\nprintf 'BEFORE_%s=%s\\n' PID \"$$\"\n"
                .to_vec(),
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
/// - Unauthenticated host `/api/enroll` is blocked (403)
/// - Relay prefetches & verifies Ed25519 manifest and bakes verified hashes into `/install.sh`
/// - Fail-closed when channel has no verified baked manifest (unless `--allow-unverified-index`)
/// - Tampered SHA-256 checksum aborts BEFORE installing
/// - Real fresh install + pre-authorized `NYATERMINAL_JOIN_TOKEN` + token exhaustion/revocation
/// - Zero-downtime `--upgrade --force` and auto-detected upgrade preserve PID, gen 1->2->3, PTY
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_10_server_install_script_auth_upgrade_and_version_coupling() {
    use tokio::process::Command as AsyncCommand;

    let tmp = TempDirGuard::new("inst");
    let built_bin = workspace_bin("nyaterminald");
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
        published_at: "2026-12-26T00:00:00Z".into(),
        release_seq: Some(10),
        assets,
    };
    let manifest_bytes = serde_json::to_vec(&manifest).unwrap();
    let manifest_sig = sign_release_manifest(&release_sec, &manifest_bytes)
        .unwrap()
        .into_bytes();
    let stable_txt = format!("{platform_key} {tag} {archive_name} {archive_sha}\n");
    let bad_beta_txt = format!(
        "{platform_key} {tag} {archive_name} 0000000000000000000000000000000000000000000000000000000000000000\n"
    );

    let mut routes: BTreeMap<String, Vec<u8>> = BTreeMap::new();
    routes.insert(
        format!("/releases/download/{tag}/{archive_name}"),
        archive_bytes,
    );
    routes.insert("/channels/v1/host/stable.json".into(), manifest_bytes);
    routes.insert("/channels/v1/host/stable.json.sig".into(), manifest_sig);
    routes.insert(
        "/channels/v1/host/stable.txt".into(),
        stable_txt.into_bytes(),
    );
    routes.insert(
        "/channels/v1/host/beta.txt".into(),
        bad_beta_txt.into_bytes(),
    );
    let (gh_base, gh_task) = start_mock_http_server(routes).await;

    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(
        db.clone(),
        default_relay_config(
            true,
            Some(UpdateSource::Custom(gh_base.clone())),
            vec![release_pub.clone()],
        ),
    )
    .await
    .unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());

    let http = reqwest::Client::builder()
        .no_proxy()
        .danger_accept_invalid_certs(true)
        .build()
        .unwrap();

    // 10a. Verify `/api/version` reports relay's own version & protocol window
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
    assert_eq!(
        ver_info.min_protocol_version,
        MIN_SUPPORTED_PROTOCOL_VERSION
    );
    assert_eq!(
        ver_info.default_update_source,
        UpdateSource::Custom(gh_base.clone())
    );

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
            pop_signature_hex: None,
            timestamp_unix: None,
        })
        .send()
        .await
        .unwrap();
    assert_eq!(old_host_resp.status(), reqwest::StatusCode::FORBIDDEN);

    // 10c. Wait until Relay's background Ed25519 manifest prefetch populates `/install.sh`
    let script_body = wait_until(
        Duration::from_secs(6),
        Duration::from_millis(80),
        || async {
            let body = http
                .get(format!("{relay_url}/install.sh"))
                .send()
                .await
                .ok()?
                .text()
                .await
                .ok()?;
            body.contains(&archive_sha).then_some(body)
        },
    )
    .await
    .expect("relay did not prefetch and bake Ed25519-verified host manifest into /install.sh");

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
    assert!(!no_tok.status.success());
    assert!(String::from_utf8_lossy(&no_tok.stderr).contains("NYATERMINAL_JOIN_TOKEN"));

    // 10e. Unverified beta channel FAILS CLOSED by default, and tampered SHA-256 aborts even with --allow-unverified-index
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

    let fail_closed_beta = AsyncCommand::new("sh")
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
        !fail_closed_beta.status.success(),
        "unverified beta channel without baked Ed25519 manifest must fail closed"
    );
    assert!(
        String::from_utf8_lossy(&fail_closed_beta.stderr).contains("Ed25519-verified"),
        "expected fail-closed Ed25519 error, got: {}",
        String::from_utf8_lossy(&fail_closed_beta.stderr)
    );

    let bad_sha = AsyncCommand::new("sh")
        .args([
            script_file.to_str().unwrap(),
            "--channel",
            "beta",
            "--allow-unverified-index",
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
    assert!(!bad_sha.status.success());
    assert!(String::from_utf8_lossy(&bad_sha.stderr).contains("SHA-256 verification failed"));
    assert!(!install_dir.join("nyaterminald").exists());

    // 10f. REAL fresh install & pre-authorization via Relay-verified Ed25519 baked manifest!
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
    assert!(
        String::from_utf8_lossy(&install_out.stdout).contains("trust=relay-ed25519"),
        "fresh install must use Relay Ed25519-verified manifest"
    );

    let installed_bin = install_dir.join("nyaterminald");
    assert!(installed_bin.exists());
    assert!(cfg_dir.join("identity.json").exists());
    assert!(cfg_dir.join("nyaterminald.json").exists());

    // Add our test release pubkey to nyaterminald.json so self-update verifies under release builds too
    let mut host_cfg = DaemonStoredConfig::load(&cfg_dir.join("nyaterminald.json"));
    host_cfg.trusted_release_pubkeys.push(release_pub.clone());
    host_cfg.save(&cfg_dir.join("nyaterminald.json")).unwrap();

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

    // Single-use token exhaustion & revoked token rejection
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
    assert!(!reuse_out.status.success());
    let tok_after = db
        .list_join_tokens()
        .unwrap()
        .into_iter()
        .find(|t| t.token_id == token_row.token_id)
        .unwrap();
    assert_eq!(tok_after.used_count, 1);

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
    assert!(!rev_out.status.success());

    // 10g. Launch the freshly installed daemon
    let daemon_child = Command::new(&installed_bin)
        .args([
            "--config-dir",
            cfg_dir.to_str().unwrap(),
            "serve",
            "--listen",
            "127.0.0.1:0",
        ])
        .env("NO_PROXY", "127.0.0.1,localhost")
        .env("no_proxy", "127.0.0.1,localhost")
        .spawn()
        .unwrap();
    let daemon_pid = daemon_child.id();
    let _daemon_guard = KillOnDrop(daemon_child);

    let sock = cfg_dir.join("nyaterminald.sock");
    let online_ok = wait_until(
        Duration::from_secs(8),
        Duration::from_millis(80),
        || async {
            if !sock.exists() {
                return None;
            }
            let dir = relay.hub.build_directory().await;
            dir.iter()
                .find(|n| n.node_id == host_node.node_id)
                .is_some_and(|n| n.online && n.version.as_deref() == Some(DAEMON_VERSION))
                .then_some(())
        },
    )
    .await;
    assert!(online_ok.is_some());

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
    assert!(shell_pid.parse::<u32>().is_ok());
    drop(rx);
    drop(client);

    // 10h. ZERO-DOWNTIME UPGRADE via `--upgrade --force`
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
        .env_remove("NYATERMINAL_JOIN_TOKEN")
        .output()
        .await
        .unwrap();
    let upg1_stdout = String::from_utf8_lossy(&upg1.stdout);
    assert!(
        upg1.status.success(),
        "install.sh --upgrade failed:\nstdout={upg1_stdout}\nstderr={}",
        String::from_utf8_lossy(&upg1.stderr)
    );
    assert!(
        upg1_stdout.contains(&format!("pid={daemon_pid}"))
            && upg1_stdout.contains("gen 1 -> 2")
            && upg1_stdout.contains("live_windows=1")
    );

    // 10i. AUTO-DETECTED UPGRADE (no --upgrade flag, no token)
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
        .env_remove("NYATERMINAL_JOIN_TOKEN")
        .output()
        .await
        .unwrap();
    let upg2_stdout = String::from_utf8_lossy(&upg2.stdout);
    assert!(
        upg2.status.success(),
        "auto-detected upgrade failed:\nstdout={upg2_stdout}\nstderr={}",
        String::from_utf8_lossy(&upg2.stderr)
    );
    assert!(
        upg2_stdout.contains(&format!("pid={daemon_pid}"))
            && upg2_stdout.contains("gen 2 -> 3")
            && upg2_stdout.contains("live_windows=1")
    );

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
    assert!(wait_for_text(&mut rx2, &mut vt2, &expected, Duration::from_secs(4)).await);

    let reconnected = wait_until(
        Duration::from_secs(6),
        Duration::from_millis(80),
        || async {
            let dir = relay.hub.build_directory().await;
            dir.iter()
                .find(|n| n.node_id == host_node.node_id)
                .is_some_and(|n| n.online)
                .then_some(())
        },
    )
    .await;
    assert!(reconnected.is_some());

    gh_task.abort();
    relay.shutdown();
}

/// 11. CONTAINER / NON-SYSTEMD MODE E2E.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_11_container_background_daemon_supervise_init_hook_upgrade_and_stop() {
    use tokio::process::Command as AsyncCommand;

    let tmp = TempDirGuard::new("ctr");
    let built_bin = workspace_bin("nyaterminald");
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
    assert!(tar_status.success());

    let archive_bytes = std::fs::read(&archive_path).unwrap();
    let archive_sha = hex::encode(Sha256::digest(&archive_bytes));
    let (release_sec, release_pub) = generate_release_keypair();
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
        published_at: "2026-12-26T00:00:00Z".into(),
        release_seq: Some(11),
        assets,
    };
    let manifest_bytes = serde_json::to_vec(&manifest).unwrap();
    let manifest_sig = sign_release_manifest(&release_sec, &manifest_bytes)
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
    routes.insert(
        "/channels/v1/host/stable.txt".into(),
        stable_txt.into_bytes(),
    );
    let (gh_base, gh_task) = start_mock_http_server(routes).await;

    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(
        db.clone(),
        default_relay_config(
            true,
            Some(UpdateSource::Custom(gh_base)),
            vec![release_pub.clone()],
        ),
    )
    .await
    .unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());

    let http = reqwest::Client::builder()
        .no_proxy()
        .danger_accept_invalid_certs(true)
        .build()
        .unwrap();
    let script_body = wait_until(
        Duration::from_secs(6),
        Duration::from_millis(80),
        || async {
            let body = http
                .get(format!("{relay_url}/install.sh"))
                .send()
                .await
                .ok()?
                .text()
                .await
                .ok()?;
            body.contains(&archive_sha).then_some(body)
        },
    )
    .await
    .expect("relay must prefetch and bake verified host manifest");
    let script_file = tmp.path().join("install.sh");
    std::fs::write(&script_file, &script_body).unwrap();

    let fake_home = tmp.path().join("home");
    std::fs::create_dir_all(&fake_home).unwrap();
    let init_sh = fake_home.join("init.sh");
    std::fs::write(
        &init_sh,
        "# This file will run once during system startup.\n",
    )
    .unwrap();

    let install_dir = tmp.path().join("bin");
    let cfg_dir = tmp.path().join("cfg");
    let installed_bin = install_dir.join("nyaterminald");
    let sock = cfg_dir.join("nyaterminald.sock");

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
            // Also terminate supervisor directly if socket was absent mid-respawn.
            if let Ok(pid_str) =
                std::fs::read_to_string(self.cfg.join("nyaterminald-supervisor.pid"))
                && let Ok(sup_pid) = pid_str.trim().parse::<u32>()
                && sup_pid > 1
                && sup_pid <= libc::pid_t::MAX as u32
            {
                unsafe {
                    libc::kill(sup_pid as libc::pid_t, libc::SIGTERM);
                }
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

    // 11a. Fresh install in container/background mode (uses Relay-baked Ed25519 manifest; no env pubkey override)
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
        .env("NYATERMINAL_JOIN_TOKEN", &plain_token)
        .output()
        .await
        .unwrap();
    let inst_stdout = String::from_utf8_lossy(&install_out.stdout);
    assert!(
        install_out.status.success(),
        "container install failed:\nstdout={inst_stdout}\nstderr={}",
        String::from_utf8_lossy(&install_out.stderr)
    );
    assert!(inst_stdout.contains("started in background"));
    assert!(cfg_dir.join("nyaterminald.log").exists());

    // Persist test pubkey in nyaterminald.json as well (works in release builds too)
    let mut host_cfg = DaemonStoredConfig::load(&cfg_dir.join("nyaterminald.json"));
    host_cfg.trusted_release_pubkeys.push(release_pub.clone());
    host_cfg.save(&cfg_dir.join("nyaterminald.json")).unwrap();

    let init_content = std::fs::read_to_string(&init_sh).unwrap();
    assert!(init_content.contains("# >>> nyaterminald autostart >>>"));
    assert!(init_content.contains("serve --daemon --supervise"));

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
        let pid_line = text.lines().find(|l| l.contains("PID / Gen:")).unwrap();
        let pid: u32 = pid_line
            .split("PID / Gen:")
            .nth(1)
            .unwrap()
            .split_whitespace()
            .next()
            .unwrap()
            .parse()
            .unwrap();
        (pid, text)
    };

    let (pid_1, _) = query_status(installed_bin.clone(), cfg_dir.clone()).await;

    let online_ok = wait_until(
        Duration::from_secs(6),
        Duration::from_millis(80),
        || async {
            let dir = relay.hub.build_directory().await;
            dir.iter()
                .any(|n| n.display_name == "ctr-host-01" && n.online)
                .then_some(())
        },
    )
    .await;
    assert!(online_ok.is_some());

    // 11b. Re-running ~/init.sh is strictly idempotent
    let rerun_init = AsyncCommand::new("sh")
        .arg(&init_sh)
        .env("HOME", &fake_home)
        .output()
        .await
        .unwrap();
    assert!(rerun_init.status.success());
    let (pid_after_init, _) = query_status(installed_bin.clone(), cfg_dir.clone()).await;
    assert_eq!(pid_1, pid_after_init, "init.sh rerun must be idempotent");

    // 11c. Crash auto-recovery: kill -9 daemon -> supervisor automatically respawns it
    assert!(
        pid_1 > 1 && pid_1 <= libc::pid_t::MAX as u32,
        "invalid daemon pid {pid_1}"
    );
    let kill_rc = unsafe { libc::kill(pid_1 as libc::pid_t, libc::SIGKILL) };
    assert_eq!(
        kill_rc,
        0,
        "kill(SIGKILL) failed: {}",
        std::io::Error::last_os_error()
    );
    let pid_2 = wait_until(
        Duration::from_secs(8),
        Duration::from_millis(100),
        || async {
            let out = AsyncCommand::new(&installed_bin)
                .args(["--config-dir", cfg_dir.to_str().unwrap(), "status"])
                .output()
                .await
                .ok()?;
            if !out.status.success() {
                return None;
            }
            let text = String::from_utf8_lossy(&out.stdout);
            let pid_line = text.lines().find(|l| l.contains("PID / Gen:"))?;
            let p: u32 = pid_line
                .split("PID / Gen:")
                .nth(1)?
                .split_whitespace()
                .next()?
                .parse()
                .ok()?;
            (p != pid_1).then_some(p)
        },
    )
    .await
    .expect("supervisor did not respawn nyaterminald after SIGKILL");

    // 11d. Zero-downtime upgrade under supervisor preserves live PTY + PID + single init.sh hook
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
        .env_remove("NYATERMINAL_JOIN_TOKEN")
        .output()
        .await
        .unwrap();
    let upg_stdout = String::from_utf8_lossy(&upg.stdout);
    assert!(
        upg.status.success(),
        "supervised upgrade failed:\nstdout={upg_stdout}\nstderr={}",
        String::from_utf8_lossy(&upg.stderr)
    );
    assert!(
        upg_stdout.contains(&format!("pid={pid_2}"))
            && upg_stdout.contains("gen 1 -> 2")
            && upg_stdout.contains("live_windows=1")
    );

    let init_after = std::fs::read_to_string(&init_sh).unwrap();
    assert_eq!(
        init_after
            .matches("# >>> nyaterminald autostart >>>")
            .count(),
        1
    );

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
        .await
    );
    drop(rx2);
    drop(client2);

    // 11e. `nyaterminald stop` cleanly shuts down BOTH daemon AND supervisor
    let stop_out = AsyncCommand::new(&installed_bin)
        .args(["--config-dir", cfg_dir.to_str().unwrap(), "stop"])
        .output()
        .await
        .unwrap();
    assert!(stop_out.status.success());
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

/// 13. Client-controlled remote E2EE daemon upgrades (Mode 3 Pull + Mode 2 Push + fail-closed unsigned).
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_13_client_remote_upgrade_mode3_pull_with_ed25519_sig_and_mode2_e2ee_push() {
    let tmp = TempDirGuard::new("rmt-upg");
    let built_bin = workspace_bin("nyaterminald");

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
    assert!(tar_status.success());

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
        published_at: "2026-12-26T00:00:00Z".into(),
        release_seq: Some(20),
        assets: assets.clone(),
    };
    let stable_bytes = serde_json::to_vec(&stable_manifest).unwrap();
    let stable_sig = sign_release_manifest(&release_sec, &stable_bytes)
        .unwrap()
        .into_bytes();

    let beta_manifest = ChannelManifest {
        schema: MANIFEST_SCHEMA_VERSION,
        component: "host".into(),
        channel: "beta".into(),
        version: DAEMON_VERSION.into(),
        tag: tag.clone(),
        protocol_version: PROTOCOL_VERSION,
        min_protocol_version: MIN_SUPPORTED_PROTOCOL_VERSION,
        published_at: "2026-12-26T00:00:00Z".into(),
        release_seq: Some(21),
        assets,
    };
    let beta_bytes = serde_json::to_vec(&beta_manifest).unwrap();
    let bad_beta_sig = sign_release_manifest(&wrong_sec, &beta_bytes)
        .unwrap()
        .into_bytes();

    let mut routes: BTreeMap<String, Vec<u8>> = BTreeMap::new();
    routes.insert(
        format!("/releases/download/{tag}/{archive_name}"),
        archive_bytes,
    );
    routes.insert("/channels/v1/host/stable.json".into(), stable_bytes);
    routes.insert("/channels/v1/host/stable.json.sig".into(), stable_sig);
    routes.insert("/channels/v1/host/beta.json".into(), beta_bytes);
    routes.insert("/channels/v1/host/beta.json.sig".into(), bad_beta_sig);
    let (gh_base, gh_task) = start_mock_http_server(routes).await;

    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(
        db.clone(),
        default_relay_config(
            false,
            Some(UpdateSource::Custom(gh_base.clone())),
            vec![release_pub.clone()],
        ),
    )
    .await
    .unwrap();
    let relay_url = format!("http://{}", relay.local_addr);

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

    // Note: `allow_unsigned_push` stays `false` (secure default)!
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
    let _daemon_guard = KillOnDrop(daemon_child);

    wait_socket_ready(&sock, Duration::from_secs(5)).await;

    let fleet = FleetEngine::new(client_id.clone(), "9.9.9-mac");
    fleet.connect_relay_loop(relay_url.clone(), true).await;
    let peer = wait_peer_connected(&fleet, host_id.node_id()).await;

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
    let mut vt = vt100::Parser::new(
        NonZeroU16::new(24).unwrap(),
        NonZeroU16::new(90).unwrap(),
        2000,
    );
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
            && &node_id == host_id.node_id()
            && progress.job_id == bad_started.job_id
            && progress.stage == UpgradeStage::Failed
        {
            assert_eq!(
                progress.error_code,
                Some(UpgradeErrorCode::SignatureInvalid)
            );
            saw_sig_fail = true;
            break;
        }
    }
    assert!(saw_sig_fail);
    assert_eq!(
        fleet
            .get_host_info(host_id.node_id())
            .await
            .unwrap()
            .generation,
        1
    );

    // 13c. Unsigned raw binary push MUST fail even if client requests `allow_unsigned=true`
    // because host `allow_unsigned_push` defaults to `false`!
    let unsigned_started = fleet
        .push_file_and_upgrade_node(
            host_id.node_id(),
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
    let mut saw_unsigned_fail = false;
    let d = Instant::now() + Duration::from_secs(8);
    while Instant::now() < d {
        if let Ok(Ok(FleetUpdate::UpgradeProgress { node_id, progress })) =
            tokio::time::timeout(Duration::from_millis(200), updates.recv()).await
            && &node_id == host_id.node_id()
            && progress.job_id == unsigned_started.job_id
            && progress.stage == UpgradeStage::Failed
        {
            assert_eq!(
                progress.error_code,
                Some(UpgradeErrorCode::SignatureInvalid)
            );
            saw_unsigned_fail = true;
            break;
        }
    }
    assert!(
        saw_unsigned_fail,
        "host must reject unsigned push by default when allow_unsigned_push=false"
    );
    assert_eq!(
        fleet
            .get_host_info(host_id.node_id())
            .await
            .unwrap()
            .generation,
        1
    );

    // 13d. Direct Channel Pull with valid Ed25519 signature -> gen 1 -> 2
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
            && &node_id == host_id.node_id()
            && progress.job_id == pull_started.job_id
        {
            assert_ne!(
                progress.stage,
                UpgradeStage::Failed,
                "Channel pull failed: {:?}",
                progress.error
            );
            if progress.stage == UpgradeStage::Handoff {
                saw_handoff = true;
                break;
            }
        }
    }
    assert!(saw_handoff);

    let info2 = wait_until(
        Duration::from_secs(15),
        Duration::from_millis(150),
        || async {
            fleet
                .get_host_info(host_id.node_id())
                .await
                .ok()
                .filter(|i| i.generation == 2)
        },
    )
    .await
    .expect("host did not reconnect at generation 2 after Channel pull");
    assert_eq!(info2.pid, daemon_pid);
    assert!(install_dir.join(".nyaterminald.prev").is_file());

    // 13e. Unreachable mirror -> NetworkUnreachable -> Client falls back to E2EE Push (gen 2 -> 3)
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
            && &node_id == host_id.node_id()
            && progress.job_id == unreachable_started.job_id
            && progress.stage == UpgradeStage::Failed
        {
            assert_eq!(
                progress.error_code,
                Some(UpgradeErrorCode::NetworkUnreachable)
            );
            saw_net_err = true;
            break;
        }
    }
    assert!(saw_net_err);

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
            && &node_id == host_id.node_id()
            && progress.job_id == push_started.job_id
        {
            assert_ne!(
                progress.stage,
                UpgradeStage::Failed,
                "Mode 2 push failed: {:?}",
                progress.error
            );
            if progress.stage == UpgradeStage::Handoff {
                saw_push_handoff = true;
                break;
            }
        }
    }
    assert!(saw_push_handoff);

    let info3 = wait_until(
        Duration::from_secs(15),
        Duration::from_millis(150),
        || async {
            fleet
                .get_host_info(host_id.node_id())
                .await
                .ok()
                .filter(|i| i.generation == 3)
        },
    )
    .await
    .expect("host did not reconnect at generation 3 after Mode 2 E2EE push");
    assert_eq!(info3.pid, daemon_pid);

    let peer_after = wait_peer_connected(&fleet, host_id.node_id()).await;
    let mut rx_after = peer_after
        .attach_terminal(win.window_id.clone(), 90, 24, None, None, true)
        .await
        .unwrap();
    let mut vt_after = vt100::Parser::new(
        NonZeroU16::new(24).unwrap(),
        NonZeroU16::new(90).unwrap(),
        2000,
    );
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
        .await
    );

    drop(rx_after);
    gh_task.abort();
    relay.shutdown();
}

/// 14. Mode 2 raw-binary Client E2EE Push into a host whose binary directory is read-only.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_14_client_e2ee_raw_binary_push_and_readonly_managed_dir_upgrade() {
    use std::os::unix::fs::PermissionsExt;

    let tmp = TempDirGuard::new("ro-push");
    let built_bin = workspace_bin("nyaterminald");

    let ro_dir = tmp.path().join("ro-bin");
    let cfg_dir = tmp.path().join("cfg");
    std::fs::create_dir_all(&ro_dir).unwrap();
    std::fs::create_dir_all(&cfg_dir).unwrap();
    let ro_bin = ro_dir.join("nyaterminald");
    std::fs::copy(&built_bin, &ro_bin).unwrap();
    std::fs::set_permissions(&ro_dir, std::fs::Permissions::from_mode(0o555)).unwrap();

    // Explicitly opt in to local dev unsigned push in host config
    let dev_cfg = DaemonStoredConfig {
        allow_unsigned_push: true,
        ..DaemonStoredConfig::default()
    };
    dev_cfg.save(&cfg_dir.join("nyaterminald.json")).unwrap();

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
    let _daemon_guard = KillOnDrop(daemon_child);

    wait_socket_ready(&sock, Duration::from_secs(5)).await;

    let fleet = FleetEngine::new(NodeIdentity::generate(), "0.4.0");
    let local_id = fleet.connect_local_unix(&sock, "LocalRO").await.unwrap();

    let info1 = fleet.get_host_info(&local_id).await.unwrap();
    assert_eq!(info1.generation, 1);
    assert!(!info1.can_replace_exe);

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
    let mut vt = vt100::Parser::new(
        NonZeroU16::new(24).unwrap(),
        NonZeroU16::new(88).unwrap(),
        2000,
    );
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

    let info2 = wait_until(
        Duration::from_secs(15),
        Duration::from_millis(150),
        || async {
            fleet
                .get_host_info(&local_id)
                .await
                .ok()
                .filter(|i| i.generation == 2)
        },
    )
    .await
    .expect("managed-dir raw-binary push did not reach generation 2");
    assert_eq!(info2.pid, daemon_pid);
    let versions_dir = cfg_dir.join("versions");
    assert!(versions_dir.join("current").is_symlink());
    assert!(info2.exe_path.contains("/versions/"));

    let peer2 = fleet.peer_for(&local_id).await.unwrap();
    let mut rx2 = peer2
        .attach_terminal(win.window_id.clone(), 88, 24, None, None, true)
        .await
        .unwrap();
    let mut vt2 = vt100::Parser::new(
        NonZeroU16::new(24).unwrap(),
        NonZeroU16::new(88).unwrap(),
        2000,
    );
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
        .await
    );
    drop(rx2);
}

/// 15. Automatic startup rollback on failed upgrade restore preserves live PTYs, restores `.prev`,
///     and exposes `last_rollback` via v4 `GetHostInfoV2`.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_15_automatic_startup_rollback_preserves_live_pty() {
    use std::os::unix::fs::PermissionsExt;

    let tmp = TempDirGuard::new("rb-test");
    let built_bin = workspace_bin("nyaterminald");

    let bin_dir = tmp.path().join("bin");
    let cfg_dir = tmp.path().join("cfg");
    std::fs::create_dir_all(&bin_dir).unwrap();
    std::fs::create_dir_all(&cfg_dir).unwrap();
    let installed_bin = bin_dir.join("nyaterminald");
    std::fs::copy(&built_bin, &installed_bin).unwrap();
    let original_sha = hex::encode(Sha256::digest(std::fs::read(&installed_bin).unwrap()));

    let dev_cfg = DaemonStoredConfig {
        allow_unsigned_push: true,
        ..DaemonStoredConfig::default()
    };
    dev_cfg.save(&cfg_dir.join("nyaterminald.json")).unwrap();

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
    let _daemon_guard = KillOnDrop(daemon_child);

    wait_socket_ready(&sock, Duration::from_secs(5)).await;

    let fleet = FleetEngine::new(NodeIdentity::generate(), "0.4.0");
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
    let mut vt = vt100::Parser::new(
        NonZeroU16::new(24).unwrap(),
        NonZeroU16::new(88).unwrap(),
        2000,
    );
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

    let (recovered, last_rollback) = wait_until(
        Duration::from_secs(15),
        Duration::from_millis(150),
        || async {
            fleet
                .get_host_info_v2(&local_id)
                .await
                .ok()
                .filter(|(i, _)| i.generation >= 2)
        },
    )
    .await
    .expect("daemon did not automatically roll back and recover");
    assert_eq!(recovered.pid, daemon_pid);
    let rb_notice = last_rollback
        .expect("GetHostInfoV2 must report RollbackNotice after automatic startup rollback");
    assert!(
        !rb_notice.reason.is_empty(),
        "RollbackNotice reason must be populated"
    );

    let restored_sha = hex::encode(Sha256::digest(std::fs::read(&installed_bin).unwrap()));
    assert_eq!(restored_sha, original_sha);
    assert!(!cfg_dir.join("upgrade-state.bin").exists());

    let peer2 = fleet.peer_for(&local_id).await.unwrap();
    let mut rx2 = peer2
        .attach_terminal(win.window_id.clone(), 88, 24, None, None, true)
        .await
        .unwrap();
    let mut vt2 = vt100::Parser::new(
        NonZeroU16::new(24).unwrap(),
        NonZeroU16::new(88).unwrap(),
        2000,
    );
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
        .await
    );
    drop(rx2);
}

/// 19. Minimal systemd-like environment resolves passwd login shell and sanitizes leaked env vars.
#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn test_19_systemd_minimal_env_resolves_passwd_shell_and_sanitizes_pty_env() {
    let tmp = TempDirGuard::new("systemd_env");
    let cfg_dir = tmp.path().join("cfg");
    std::fs::create_dir_all(&cfg_dir).unwrap();
    let built_bin = workspace_bin("nyaterminald");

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
    let _daemon_guard = KillOnDrop(daemon_child);

    let sock = cfg_dir.join("nyaterminald.sock");
    wait_socket_ready(&sock, Duration::from_secs(5)).await;

    let (ev_tx, _) = tokio::sync::mpsc::channel(32);
    let client = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx)
        .await
        .unwrap();

    let win = client
        .create_window(120, 32, None, None, BTreeMap::new())
        .await
        .unwrap();
    let mut rx = client
        .attach_terminal(win.window_id.clone(), 120, 32, None, None, true)
        .await
        .unwrap();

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
            Err(_) if saw_prompt => break,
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
    assert!(done_file.exists());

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

    assert!(!got_shell.is_empty() && Path::new(&got_shell).is_absolute());
    assert!(!got_home.is_empty() && Path::new(&got_home).is_dir());
    assert!(!got_user.is_empty());
    assert!(!got_logname.is_empty());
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

    let expected_pw_shell = {
        let uid = unsafe { libc::geteuid() };
        let mut buf_len = 1024usize;
        let mut found = None;
        for _ in 0..6 {
            let mut pwd = std::mem::MaybeUninit::<libc::passwd>::uninit();
            let mut buf = vec![0u8; buf_len];
            let mut res: *mut libc::passwd = std::ptr::null_mut();
            let rc = unsafe {
                libc::getpwuid_r(
                    uid,
                    pwd.as_mut_ptr(),
                    buf.as_mut_ptr() as *mut libc::c_char,
                    buf.len(),
                    &mut res,
                )
            };
            if rc == libc::ERANGE {
                buf_len *= 2;
                continue;
            }
            if rc == 0 && !res.is_null() {
                let pwd_ref = unsafe { &*res };
                if !pwd_ref.pw_shell.is_null() {
                    found = unsafe { std::ffi::CStr::from_ptr(pwd_ref.pw_shell) }
                        .to_str()
                        .ok()
                        .map(str::to_string);
                }
            }
            break;
        }
        found
    };
    if let Some(pw_sh) = expected_pw_shell
        && Path::new(&pw_sh).is_file()
        && !pw_sh.ends_with("/nologin")
        && !pw_sh.ends_with("/false")
    {
        assert_eq!(got_shell, pw_sh);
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
        assert_eq!(actual_bin, expected_bin);
    }
}

/// 20. Mode 2048 (`?2048h`) preservation across zero-downtime hot upgrade:
/// a live window enabling `\x1b[?2048h` keeps Mode 2048 across `execve`, reattaching client's
/// snapshot restores `\x1b[?2048h`, and post-upgrade daemon resize still synthesizes `\x1b[48;...t`.
#[tokio::test]
async fn test_20_hot_upgrade_preserves_mode_2048_snapshot_and_in_band_resize_synthesis() {
    let tmp = TempDirGuard::new("upg-2048");
    let cfg_dir = tmp.path().join("daemon-cfg");
    std::fs::create_dir_all(&cfg_dir).unwrap();
    let sock = cfg_dir.join("nyaterminald.sock");

    let bin_v1 = tmp.path().join("nyaterminald-v1");
    let bin_v2 = tmp.path().join("nyaterminald-v2");
    let built_bin = workspace_bin("nyaterminald");
    std::fs::copy(&built_bin, &bin_v1).unwrap();
    std::fs::copy(&built_bin, &bin_v2).unwrap();

    let probe_script = tmp.path().join("mode2048_upg_probe.py");
    let stdin_log = tmp.path().join("stdin_upg_2048.bin");
    std::fs::write(
        &probe_script,
        r#"import os, select, sys, termios, tty
log_path = sys.argv[1]
fd = sys.stdin.fileno()
old = termios.tcgetattr(fd)
try:
    tty.setraw(fd)
    os.write(sys.stdout.fileno(), b"\x1b[?2048hUPG2048_READY\r\n")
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
    let _guard = KillOnDrop(daemon_child);

    wait_socket_ready(&sock, Duration::from_secs(5)).await;

    let (ev_tx1, _) = tokio::sync::mpsc::channel(64);
    let client1 = PeerClient::connect_local_unix(&sock, NodeId("local1".into()), ev_tx1)
        .await
        .unwrap();
    let win = client1
        .create_window(
            90,
            26,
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

    let mut rx1 = client1
        .attach_terminal(win.window_id.clone(), 90, 26, None, None, true)
        .await
        .unwrap();
    let mut vt1 = vt100::Parser::new(
        NonZeroU16::new(26).unwrap(),
        NonZeroU16::new(90).unwrap(),
        500,
    );
    assert!(
        wait_for_text(&mut rx1, &mut vt1, "UPG2048_READY", Duration::from_secs(5)).await,
        "Mode 2048 probe did not become ready before hot upgrade"
    );

    drop(rx1);
    drop(client1);

    // Zero-downtime hot upgrade (generation 1 -> 2)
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
        "hot upgrade failed: stdout={} stderr={}",
        String::from_utf8_lossy(&upg_out.stdout),
        String::from_utf8_lossy(&upg_out.stderr)
    );
    let upg_stdout = String::from_utf8_lossy(&upg_out.stdout);
    assert!(
        upg_stdout.contains(&format!("pid={daemon_pid}"))
            && upg_stdout.contains("generation 1 -> 2")
            && upg_stdout.contains("live_windows=1"),
        "unexpected hot upgrade output: {upg_stdout}"
    );

    // Reattach after hot upgrade -> snapshot must contain `\x1b[?2048h`!
    let (ev_tx2, _) = tokio::sync::mpsc::channel(64);
    let client2 = PeerClient::connect_local_unix(&sock, NodeId("local2".into()), ev_tx2)
        .await
        .unwrap();
    let mut rx2 = client2
        .attach_terminal(win.window_id.clone(), 90, 26, None, None, true)
        .await
        .unwrap();
    let snap2 = tokio::time::timeout(Duration::from_secs(4), rx2.recv())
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
            assert_eq!((cols, rows), (90, 26));
            assert!(
                init_vt_bytes.starts_with(b"\x1bc"),
                "post-upgrade snapshot must begin with RIS (\\x1bc)"
            );
            assert!(
                init_vt_bytes.windows(8).any(|w| w == b"\x1b[?2048h"),
                "post-upgrade snapshot must preserve Mode 2048 (\\x1b[?2048h)"
            );
        }
        other => panic!("expected Snapshot after hot upgrade, got {other:?}"),
    }

    // Post-upgrade daemon resize must still synthesize `\x1b[48;42;140;0;0t` into the surviving PTY!
    client2
        .send_resize(win.window_id.clone(), 140, 42, true)
        .await
        .unwrap();
    let mut saw_post_upgrade_resize = false;
    let deadline = Instant::now() + Duration::from_secs(4);
    while Instant::now() < deadline {
        if let Ok(Some(TerminalStreamEvent::Resize {
            cols: 140,
            rows: 42,
            ..
        })) = tokio::time::timeout(Duration::from_millis(150), rx2.recv()).await
        {
            saw_post_upgrade_resize = true;
            break;
        }
    }
    assert!(
        saw_post_upgrade_resize,
        "client must observe post-upgrade ResizeMarker(140, 42)"
    );

    let synthesized = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(40),
        || async {
            let data = std::fs::read(&stdin_log).ok()?;
            data.windows(b"\x1b[48;42;140;0;0t".len())
                .any(|w| w == b"\x1b[48;42;140;0;0t")
                .then_some(())
        },
    )
    .await;
    assert!(
        synthesized.is_some(),
        "post-upgrade daemon resize must still synthesize \\x1b[48;42;140;0;0t into PTY"
    );

    drop(rx2);
    drop(client2);
}

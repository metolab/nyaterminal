mod common;

use base64::Engine as _;
use common::{
    TempDirGuard, approve, default_daemon_options, default_relay_config, wait_peer_connected,
    wait_until, workspace_bin,
};
use nyaterminal_core::{FleetEngine, FleetUpdate, TerminalStreamEvent};
use nyaterminal_crypto::NodeIdentity;
use nyaterminal_proto::{
    AgentStatus, BlockedKind, LABEL_AGENT_TITLE, LABEL_DIR_ORDER, LABEL_GIT_BRANCH, LABEL_ORDER,
    LabelPatch, ProgressState, RpcOp, TerminalProgress,
};
use nyaterminal_relay::{RelayDb, start_relay_server};
use nyaterminald::start_daemon;
use std::collections::BTreeMap;
use std::time::{Duration, Instant};

/// 8. 3-Layer Agent Detection (L1 hook + L1 OSC 9) and cross-client Acknowledge.
#[tokio::test]
async fn test_08_agent_detection_and_cross_client_acknowledge() {
    let tmp = TempDirGuard::new("agent");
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

    let fleet_a = FleetEngine::new(NodeIdentity::generate(), "0.4.0");
    let fleet_b = FleetEngine::new(NodeIdentity::generate(), "0.4.0");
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
        if !a_got
            && let Ok(Ok(FleetUpdate::AgentAlert(al))) =
                tokio::time::timeout(Duration::from_millis(100), updates_a.recv()).await
            && al.window_id == win.window_id
            && al.status == AgentStatus::Waiting
        {
            a_got = true;
        }
        if !b_got
            && let Ok(Ok(FleetUpdate::AgentAlert(al))) =
                tokio::time::timeout(Duration::from_millis(100), updates_b.recv()).await
            && al.window_id == win.window_id
            && al.status == AgentStatus::Waiting
        {
            b_got = true;
        }
    }
    assert!(a_got && b_got, "both clients must receive L1 Waiting alert");

    // Client A acknowledges -> Client B sees unread cleared!
    fleet_a
        .acknowledge_agent(&local_id, &win.window_id)
        .await
        .unwrap();
    let cleared = wait_until(
        Duration::from_secs(3),
        Duration::from_millis(50),
        || async {
            let snap_b = fleet_b.snapshot().await;
            snap_b
                .nodes
                .first()
                .and_then(|n| n.windows.iter().find(|w| w.window_id == win.window_id))
                .is_some_and(|w| !w.agent.unread)
                .then_some(())
        },
    )
    .await;
    assert!(cleared.is_some(), "acknowledge on A must clear unread on B");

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
            && al.window_id == win.window_id
            && al.status == AgentStatus::Done
        {
            got_osc9_done = true;
            break;
        }
    }
    assert!(
        got_osc9_done,
        "OSC 9 notification inside PTY must trigger Done alert"
    );

    daemon.shutdown();
}

/// 12. Modern OSC protocols E2E:
///     - OSC 7501 capability probe (`7501;?`) reply + structured status / hierarchy / error / clear
///     - OSC 9;4 progress bar + OSC 133;D;<code> exit code + prompt auto-clear
///     - OSC 99 chunked Base64 Kitty notification + tmux DCS passthrough
///     - Detached OSC 11 background color query fallback
///     - OSC 8 hyperlinks preserved across cold attach (scrollback + visible screen)
#[tokio::test]
async fn test_12_modern_osc_protocols_e2e() {
    let tmp = TempDirGuard::new("osc-modern");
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

    // 1. Detached OSC 7501;? probe + Detached OSC 11;? color query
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
        &format!(
            "    open({:?}, 'wb').write(buf)",
            probe_file.to_str().unwrap()
        ),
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

    let probe_reply = wait_until(
        Duration::from_secs(6),
        Duration::from_millis(80),
        || async {
            std::fs::read(&probe_file).ok().and_then(|bytes| {
                let s = String::from_utf8_lossy(&bytes).to_string();
                (!s.is_empty()).then_some(s)
            })
        },
    )
    .await
    .unwrap_or_default();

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
        probe_reply.contains(
            "7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth"
        ),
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

    let saw_working = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(60),
        || async {
            let snap = fleet.snapshot().await;
            snap.nodes[0]
                .windows
                .iter()
                .find(|w| w.window_id == win.window_id)
                .filter(|w| w.agent.status == AgentStatus::Working && w.agent.progress == Some(45))
                .cloned()
        },
    )
    .await
    .expect("OSC 7501 working + progress must propagate to Fleet snapshot");
    assert_eq!(saw_working.agent.agent_name.as_deref(), Some("Claude Code"));
    assert_eq!(
        saw_working.agent.summary.as_deref(),
        Some("Refactoring parser")
    );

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
            && al.window_id == win.window_id
            && al.status == AgentStatus::Waiting
            && al.blocked_kind == Some(BlockedKind::Permission)
        {
            assert_eq!(al.summary.as_deref(), Some("Approve cargo test?"));
            saw_perm_alert = true;
            break;
        }
    }
    assert!(
        saw_perm_alert,
        "OSC 7501 blocked:kind=permission must emit AgentAlert"
    );

    peer.send_input(
        win.window_id.clone(),
        b"printf '\\033]7501;id=tools:state=clear\\033\\\\'\n".to_vec(),
    )
    .await
    .unwrap();
    let restored_working = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(60),
        || async {
            let snap = fleet.snapshot().await;
            snap.nodes[0]
                .windows
                .iter()
                .find(|w| w.window_id == win.window_id)
                .is_some_and(|w| {
                    w.agent.status == AgentStatus::Working && w.agent.blocked_kind.is_none()
                })
                .then_some(())
        },
    )
    .await;
    assert!(
        restored_working.is_some(),
        "OSC 7501 id=tools clear must fall back to root working record"
    );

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
            && al.window_id == win.window_id
            && al.status == AgentStatus::Error
        {
            assert_eq!(
                al.summary.as_deref(),
                Some("Build failed: 3 compile errors")
            );
            saw_err_alert = true;
            break;
        }
    }
    assert!(saw_err_alert, "OSC 7501 error must emit Error AgentAlert");

    peer.send_input(
        win.window_id.clone(),
        b"printf '\\033]7501;state=clear\\033\\\\'\n".to_vec(),
    )
    .await
    .unwrap();
    let cleared_7501 = wait_until(
        Duration::from_secs(3),
        Duration::from_millis(50),
        || async {
            let snap = fleet.snapshot().await;
            snap.nodes[0]
                .windows
                .iter()
                .find(|w| w.window_id == win.window_id)
                .is_some_and(|w| w.agent.status == AgentStatus::Idle)
                .then_some(())
        },
    )
    .await;
    assert!(cleared_7501.is_some(), "OSC 7501 clear must return to Idle");

    // 3. OSC 9;4 progress bar + OSC 133;D;42 exit code + prompt auto-clear
    peer.send_input(
        win.window_id.clone(),
        b"printf '\\033]9;4;1;72\\007'\n".to_vec(),
    )
    .await
    .unwrap();
    let saw_progress = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(60),
        || async {
            let snap = fleet.snapshot().await;
            snap.nodes[0]
                .windows
                .iter()
                .find(|w| w.window_id == win.window_id)
                .is_some_and(|w| {
                    w.progress
                        == Some(TerminalProgress {
                            state: ProgressState::Normal,
                            percent: Some(72),
                        })
                })
                .then_some(())
        },
    )
    .await;
    assert!(
        saw_progress.is_some(),
        "OSC 9;4 progress must propagate to WindowInfo.progress"
    );

    peer.send_input(
        win.window_id.clone(),
        b"printf '\\033]133;D;42\\007'\n".to_vec(),
    )
    .await
    .unwrap();
    let saw_exit_and_clear = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(60),
        || async {
            let snap = fleet.snapshot().await;
            snap.nodes[0]
                .windows
                .iter()
                .find(|w| w.window_id == win.window_id)
                .is_some_and(|w| w.last_command_exit_code == Some(42) && w.progress.is_none())
                .then_some(())
        },
    )
    .await;
    assert!(
        saw_exit_and_clear.is_some(),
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
            && al.window_id == win.window_id
            && al.status == AgentStatus::Done
            && al.summary.as_deref() == Some("Deploy: All green")
        {
            saw_osc99 = true;
            break;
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
    let osc8_ready = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(50),
        || async {
            match peer
                .rpc(RpcOp::ReadHistory {
                    window_id: win.window_id.clone(),
                    before_line: None,
                    max_lines: 60,
                })
                .await
            {
                Ok(nyaterminal_proto::RpcValue::History { lines, .. })
                    if lines.iter().any(|l| l.contains("VisLink")) =>
                {
                    Some(())
                }
                _ => None,
            }
        },
    )
    .await;
    assert!(
        osc8_ready.is_some(),
        "VisLink did not appear in PTY history"
    );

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

/// 16. OSC 7501 poll stability, conversation title, done -> acknowledge clearing while preserving
/// title, runtime label protection, and live Git branch detection.
#[tokio::test]
async fn test_16_osc7501_poll_stability_done_ack_and_git_branch_e2e() {
    let tmp = TempDirGuard::new("osc7501-branch");
    let repo_dir = tmp.path().join("my-repo");
    std::fs::create_dir_all(repo_dir.join(".git")).unwrap();
    std::fs::write(
        repo_dir.join(".git/HEAD"),
        "ref: refs/heads/feat/live-sidebar\n",
    )
    .unwrap();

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

    let b64 = |s: &str| base64::engine::general_purpose::STANDARD.encode(s);
    let title_b64 = b64("Casual Greeting");
    let msg_b64 = b64("Hi! How can I help you today?");
    let gate_file = tmp.path().join("release_gate");
    let cmd_work = format!(
        "sh -c 'printf \"\\033]7501;state=working:app=antigravity:title={title_b64}\\007\"; while [ ! -f \"{}\" ]; do sleep 0.05; done'\n",
        gate_file.display()
    );
    peer.send_input(win.window_id.clone(), cmd_work.into_bytes())
        .await
        .unwrap();

    let saw_working = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(60),
        || async {
            let snap = fleet.snapshot().await;
            snap.nodes[0]
                .windows
                .iter()
                .find(|w| w.window_id == win.window_id)
                .filter(|w| {
                    w.agent.status == AgentStatus::Working
                        && w.labels.get(LABEL_AGENT_TITLE).map(String::as_str)
                            == Some("Casual Greeting")
                })
                .cloned()
        },
    )
    .await
    .expect("OSC 7501 working + title must propagate to Fleet snapshot");
    assert_eq!(saw_working.agent.agent_name.as_deref(), Some("Antigravity"));

    // Cross the 1.2s poll_interval deterministically while gated foreground subshell is still alive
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

    // Release foreground subshell cleanly via sentinel file and emit `state=done`
    std::fs::write(&gate_file, b"go").unwrap();
    let cmd_done = format!(
        "printf '\\033]7501;state=done:app=antigravity:title={title_b64}:msg={msg_b64}\\007'\n"
    );
    peer.send_input(win.window_id.clone(), cmd_done.into_bytes())
        .await
        .unwrap();

    let saw_done = wait_until(
        Duration::from_secs(3),
        Duration::from_millis(60),
        || async {
            let snap = fleet.snapshot().await;
            snap.nodes[0]
                .windows
                .iter()
                .find(|w| w.window_id == win.window_id)
                .filter(|w| w.agent.status == AgentStatus::Done && w.agent.unread)
                .cloned()
        },
    )
    .await
    .expect("OSC 7501 done must set Done + unread");
    assert_eq!(
        saw_done.labels.get(LABEL_AGENT_TITLE).map(String::as_str),
        Some("Casual Greeting")
    );

    fleet
        .acknowledge_agent(&local_id, &win.window_id)
        .await
        .unwrap();
    let acked = wait_until(
        Duration::from_secs(3),
        Duration::from_millis(60),
        || async {
            let snap = fleet.snapshot().await;
            snap.nodes[0]
                .windows
                .iter()
                .find(|w| w.window_id == win.window_id)
                .filter(|w| w.agent.status == AgentStatus::Idle && !w.agent.unread)
                .cloned()
        },
    )
    .await
    .expect("acknowledge_agent must clear Done + unread to Idle");
    assert_eq!(
        acked.labels.get(LABEL_AGENT_TITLE).map(String::as_str),
        Some("Casual Greeting"),
        "acknowledging done must preserve conversation title"
    );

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

    std::fs::write(
        repo_dir.join(".git/HEAD"),
        "ref: refs/heads/release/v0.4.0\n",
    )
    .unwrap();
    let saw_branch_update = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(100),
        || async {
            let snap = fleet.snapshot().await;
            snap.nodes[0]
                .windows
                .iter()
                .find(|w| w.window_id == win.window_id)
                .is_some_and(|w| {
                    w.labels.get(LABEL_GIT_BRANCH).map(String::as_str) == Some("release/v0.4.0")
                })
                .then_some(())
        },
    )
    .await;
    assert!(
        saw_branch_update.is_some(),
        "git branch update must propagate via poll_interval"
    );

    daemon.shutdown();
}

/// 17. Multi-device real-time sync for host ordering, folder ordering, and session ordering.
#[tokio::test]
async fn test_17_multi_client_sort_order_sync_e2e() {
    let tmp = TempDirGuard::new("sort-sync");
    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(db.clone(), default_relay_config(true, None, vec![]))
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

    let daemon_a = start_daemon(default_daemon_options(
        host_a.clone(),
        tmp.path().join("daemon-a"),
        tmp.path().join("daemon-a/nyaterminald.sock"),
        Some(relay_url.clone()),
        true,
    ))
    .await
    .unwrap();

    let fleet_mac = FleetEngine::new(client_mac, "0.4.0");
    let fleet_ios = FleetEngine::new(client_ios, "0.4.0");
    fleet_mac.connect_relay_loop(relay_url.clone(), true).await;
    fleet_ios.connect_relay_loop(relay_url.clone(), true).await;

    let _ = wait_peer_connected(&fleet_mac, host_a.node_id()).await;
    let _ = wait_peer_connected(&fleet_ios, host_a.node_id()).await;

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

    let snap_mac_now = fleet_mac.snapshot().await;
    let mac_b_ord = snap_mac_now
        .nodes
        .iter()
        .find(|n| n.info.node_id == *host_b.node_id())
        .and_then(|n| n.info.labels.get(LABEL_ORDER))
        .cloned();
    assert_eq!(mac_b_ord.as_deref(), Some("10000"));

    let ios_saw_host_order = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(50),
        || async {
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
            (ord_b == Some("10000") && ord_a == Some("20000")).then_some(())
        },
    )
    .await;
    assert!(
        ios_saw_host_order.is_some(),
        "iOS client must receive real-time host order sync via Relay"
    );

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

    let mut p_w3 = LabelPatch::default();
    p_w3.set
        .insert(LABEL_DIR_ORDER.into(), "10000@d:projb".into());
    fleet_ios
        .patch_window_labels(host_a.node_id(), &w3.window_id, p_w3)
        .await
        .unwrap();

    let mut p_w2 = LabelPatch::default();
    p_w2.set
        .insert(LABEL_DIR_ORDER.into(), "20000@d:proja".into());
    p_w2.set.insert(LABEL_ORDER.into(), "10000".into());
    fleet_ios
        .patch_window_labels(host_a.node_id(), &w2.window_id, p_w2)
        .await
        .unwrap();

    let mut p_w1 = LabelPatch::default();
    p_w1.set
        .insert(LABEL_DIR_ORDER.into(), "20000@d:proja".into());
    p_w1.set.insert(LABEL_ORDER.into(), "20000".into());
    fleet_ios
        .patch_window_labels(host_a.node_id(), &w1.window_id, p_w1)
        .await
        .unwrap();

    let mac_saw_window_order = wait_until(
        Duration::from_secs(4),
        Duration::from_millis(50),
        || async {
            let snap = fleet_mac.snapshot().await;
            let node = snap
                .nodes
                .iter()
                .find(|n| n.info.node_id == *host_a.node_id())?;
            let l1 = node.windows.iter().find(|w| w.window_id == w1.window_id);
            let l2 = node.windows.iter().find(|w| w.window_id == w2.window_id);
            let l3 = node.windows.iter().find(|w| w.window_id == w3.window_id);
            (l3.and_then(|w| w.labels.get(LABEL_DIR_ORDER))
                .map(String::as_str)
                == Some("10000@d:projb")
                && l2
                    .and_then(|w| w.labels.get(LABEL_ORDER))
                    .map(String::as_str)
                    == Some("10000")
                && l1
                    .and_then(|w| w.labels.get(LABEL_ORDER))
                    .map(String::as_str)
                    == Some("20000"))
            .then_some(())
        },
    )
    .await;
    assert!(
        mac_saw_window_order.is_some(),
        "Mac client must receive live E2EE folder & session order updates from iOS"
    );

    let fleet_late = FleetEngine::new(client_late, "0.4.0");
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

/// Remote `$BROWSER` -> `nyaterminald open <url>` bridge.
#[tokio::test]
async fn test_remote_open_url_bridge_directed_to_active_controller_and_rejects_unsafe() {
    let tmp = TempDirGuard::new("openurl");
    let daemon_dir = tmp.path().join("daemon");
    let sock = daemon_dir.join("nyaterminald.sock");
    let daemon_bin = workspace_bin("nyaterminald");

    let host_id = NodeIdentity::generate();
    let mac_id = NodeIdentity::generate();
    let ios_id = NodeIdentity::generate();

    let daemon = start_daemon(default_daemon_options(
        host_id.clone(),
        daemon_dir.clone(),
        sock.clone(),
        None,
        false,
    ))
    .await
    .unwrap();

    let fleet_mac = FleetEngine::new(mac_id, "0.4.0");
    let fleet_ios = FleetEngine::new(ios_id, "0.4.0");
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

    let helper = nyaterminald::manager::ensure_browser_helper(&daemon_dir, &daemon_bin)
        .expect("helper wrapper must be created");

    // 1. Before any client attaches, `nyaterminald open` must fail fast
    let no_client = tokio::process::Command::new(&helper)
        .arg("https://github.com/openai/codex")
        .env("NYATERMINAL_WINDOW_ID", &win.window_id.0)
        .env("NYATERMINAL_LOCAL_SOCK", &sock)
        .output()
        .await
        .unwrap();
    assert!(!no_client.status.success());

    // 2. Attach both Mac (active) and iOS (passive) and wait for initial snapshots
    let mut mac_rx = peer_mac
        .attach_terminal(win.window_id.clone(), 120, 40, None, None, true)
        .await
        .unwrap();
    let mut ios_rx = peer_ios
        .attach_terminal(win.window_id.clone(), 50, 30, None, None, false)
        .await
        .unwrap();
    assert!(
        tokio::time::timeout(Duration::from_secs(3), mac_rx.recv())
            .await
            .is_ok_and(|ev| matches!(ev, Some(TerminalStreamEvent::Snapshot { .. }))),
        "Mac attach must complete initial snapshot"
    );
    assert!(
        tokio::time::timeout(Duration::from_secs(3), ios_rx.recv())
            .await
            .is_ok_and(|ev| matches!(ev, Some(TerminalStreamEvent::Snapshot { .. }))),
        "iOS attach must complete initial snapshot"
    );

    while mac_updates.try_recv().is_ok() {}
    while ios_updates.try_recv().is_ok() {}

    // 3. Invoke `nya-browser`: ONLY Mac must receive it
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
    assert!(t0.elapsed() < Duration::from_secs(2));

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

    let ios_unexpected = tokio::time::timeout(Duration::from_millis(250), async {
        loop {
            if let Ok(FleetUpdate::OpenUrl { url, .. }) = ios_updates.recv().await {
                return url;
            }
        }
    })
    .await;
    assert!(ios_unexpected.is_err());

    // 4. iOS sends genuine user input -> Last-Input-Wins transfers control to iOS
    peer_ios
        .send_input(win.window_id.clone(), b"hi\n".to_vec())
        .await
        .unwrap();
    let ios_took_control = wait_until(
        Duration::from_secs(3),
        Duration::from_millis(40),
        || async {
            let wins = peer_ios.list_windows().await.ok()?;
            wins.iter()
                .find(|w| w.window_id == win.window_id)
                .is_some_and(|w| (w.size.cols, w.size.rows) == (50, 30))
                .then_some(())
        },
    )
    .await;
    assert!(
        ios_took_control.is_some(),
        "iOS input must transfer active_controller"
    );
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
    assert!(out2.status.success());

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
    assert!(mac_unexpected.is_err());

    // 5. Dangerous schemes, BiDi spoofing, and userinfo URLs rejected
    for bad in [
        "file:///etc/passwd",
        "javascript:alert(1)",
        "ssh://root@1.2.3.4",
        "raycast://extensions/evil",
        "https://github.com@evil.com/phish",
        "https://example.com/\u{202E}exe",
    ] {
        let res = tokio::process::Command::new(&helper)
            .arg(bad)
            .env("NYATERMINAL_WINDOW_ID", &win.window_id.0)
            .env("NYATERMINAL_LOCAL_SOCK", &sock)
            .output()
            .await
            .unwrap();
        assert!(!res.status.success(), "unsafe URL {bad:?} must be rejected");
    }

    assert!(
        daemon
            .manager
            .open_url(&win.window_id, "file:///etc/passwd".into())
            .await
            .is_err()
    );

    // 6. Detach both clients -> subsequent open fails fast again
    peer_mac.detach_terminal(&win.window_id).await;
    peer_ios.detach_terminal(&win.window_id).await;
    let failed_after_detach = wait_until(
        Duration::from_secs(3),
        Duration::from_millis(50),
        || async {
            let res = tokio::process::Command::new(&helper)
                .arg("https://example.com/after-detach")
                .env("NYATERMINAL_WINDOW_ID", &win.window_id.0)
                .env("NYATERMINAL_LOCAL_SOCK", &sock)
                .output()
                .await
                .ok()?;
            (!res.status.success()).then_some(())
        },
    )
    .await;
    assert!(
        failed_after_detach.is_some(),
        "open after all clients detach must fail"
    );

    daemon.shutdown();
}

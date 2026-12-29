mod common;

use common::{
    KillOnDrop, TempDirGuard, wait_for_text, wait_socket_ready, wait_until, workspace_bin,
};
use nyaterminal_core::{PeerClient, TerminalStreamEvent};
use nyaterminal_proto::{LABEL_COLOR, LABEL_GROUP, NodeId, WindowId};
use nyaterminald::{
    DaemonStoredConfig, PersistedResume, PersistedSessionState, PersistedWindow, SessionStore,
    default_sessions_path,
};
use std::collections::BTreeMap;
use std::num::NonZeroU16;
use std::path::Path;
use std::process::Command;
use std::time::Duration;

fn spawn_daemon(bin: &Path, cfg_dir: &Path, extra_args: &[&str]) -> KillOnDrop {
    // Isolate HOME & SHELL so host user dotfiles (.zshrc / .bash_profile / oh-my-zsh / tmux)
    // can never slow down or hijack cold-restored login shells in CI.
    let test_home = cfg_dir.join("test-home");
    let _ = std::fs::create_dir_all(&test_home);
    for rc in [
        ".zshrc",
        ".zprofile",
        ".bash_profile",
        ".bashrc",
        ".profile",
    ] {
        let p = test_home.join(rc);
        if !p.exists() {
            let _ = std::fs::write(&p, b"");
        }
    }
    let test_shell = if Path::new("/bin/bash").is_file() {
        "/bin/bash"
    } else {
        "/bin/zsh"
    };
    let mut cmd = Command::new(bin);
    cmd.env("HOME", &test_home)
        .env("SHELL", test_shell)
        .args([
            "--config-dir",
            cfg_dir.to_str().unwrap(),
            "serve",
            "--listen",
            "127.0.0.1:0",
        ])
        .args(extra_args);
    KillOnDrop(cmd.spawn().expect("spawn nyaterminald"))
}

fn stop_daemon(bin: &Path, cfg_dir: &Path, clear_sessions: bool) {
    let mut cmd = Command::new(bin);
    cmd.args(["--config-dir", cfg_dir.to_str().unwrap(), "stop"]);
    if clear_sessions {
        cmd.arg("--clear-sessions");
    }
    let out = cmd.output().expect("run nyaterminald stop");
    assert!(
        out.status.success(),
        "nyaterminald stop failed: stdout={} stderr={}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
}

fn canonical_path_str(p: &Path) -> String {
    std::fs::canonicalize(p)
        .unwrap_or_else(|_| p.to_path_buf())
        .to_string_lossy()
        .to_string()
}

/// Writes a self-contained POSIX helper script that signs and emits OSC 7577 using `$OSC7577_TOKEN`
/// and Python 3's standard library (`hashlib` + `base64`), avoiding any shell quoting pitfalls.
fn write_osc7577_helper_script(dir: &Path) -> std::path::PathBuf {
    let script_path = dir.join("emit_7577.py");
    let script = r#"#!/usr/bin/env python3
import base64, hashlib, os, sys, time

mode = sys.argv[1]
pid = int(sys.argv[2])
token = os.environ.get("OSC7577_TOKEN", "")
ts = int(time.time())

if mode == "set":
    cwd = sys.argv[3]
    argv = sys.argv[4:]
    b64_argv = ",".join(base64.b64encode(a.encode()).decode() for a in argv)
    parts = [f"pid={pid}", f"time={ts}", f"argv={b64_argv}"]
    if cwd:
        parts.append("cwd=" + base64.b64encode(cwd.encode()).decode())
    body = ":".join(parts)
elif mode == "clear":
    body = f"pid={pid}:time={ts}:clear=1"
elif mode == "spoof_bad_mac":
    body = f"pid={pid}:time={ts}:argv=" + base64.b64encode(b"/bin/echo").decode()
    sys.stdout.write(f"\x1b]7577;{body}:mac={'0'*64}\x1b\\")
    sys.stdout.flush()
    sys.exit(0)
elif mode == "spoof_expired":
    body = f"pid={pid}:time={ts - 3600}:argv=" + base64.b64encode(b"/bin/echo").decode()
elif mode == "spoof_need":
    body = f"pid={pid}:time={ts}:argv=" + base64.b64encode(b"/bin/echo").decode() + ":need=pid,unknown_cap"
else:
    sys.exit(2)

mac = hashlib.sha256((body + ":" + token).encode()).hexdigest()
sys.stdout.write(f"\x1b]7577;{body}:mac={mac}\x1b\\")
sys.stdout.flush()
"#;
    std::fs::write(&script_path, script).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&script_path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    script_path
}

/// 1. Plain shells without OSC 7577: cold restart preserves exact `window_id`, `cwd` (both OSC 7
///    and non-OSC-7 `cd`), user `labels`, and bumps `epoch` so clients fetch fresh snapshots.
#[tokio::test]
async fn test_cold_restore_plain_shells_preserves_cwd_labels_id_and_bumps_epoch() {
    let tmp = TempDirGuard::new("cold-cwd");
    let cfg_dir = tmp.path().join("cfg");
    let dir_a = tmp.path().join("proj-alpha");
    let dir_b = tmp.path().join("proj-beta");
    std::fs::create_dir_all(&cfg_dir).unwrap();
    std::fs::create_dir_all(&dir_a).unwrap();
    std::fs::create_dir_all(&dir_b).unwrap();
    let dir_a_canon = canonical_path_str(&dir_a);
    let dir_b_canon = canonical_path_str(&dir_b);
    let sock = cfg_dir.join("nyaterminald.sock");
    let bin = workspace_bin("nyaterminald");

    let mut d1 = spawn_daemon(&bin, &cfg_dir, &[]);
    wait_socket_ready(&sock, Duration::from_secs(5)).await;

    let (ev_tx, _) = tokio::sync::mpsc::channel(64);
    let client = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx)
        .await
        .unwrap();

    let mut labels_a = BTreeMap::new();
    labels_a.insert(LABEL_GROUP.into(), "backend".into());
    labels_a.insert(LABEL_COLOR.into(), "blue".into());
    let win_a = client
        .create_window(96, 28, None, Some(vec!["/bin/sh".into()]), labels_a)
        .await
        .unwrap();

    let mut labels_b = BTreeMap::new();
    labels_b.insert(LABEL_GROUP.into(), "frontend".into());
    let win_b = client
        .create_window(88, 25, None, Some(vec!["/bin/sh".into()]), labels_b)
        .await
        .unwrap();

    // Window A: plain `cd` without OSC 7 (tests shutdown OS cwd refresh / poll)
    let mut rx_a = client
        .attach_terminal(win_a.window_id.clone(), 96, 28, None, None, true)
        .await
        .unwrap();
    let mut vt_a = vt100::Parser::new(
        NonZeroU16::new(28).unwrap(),
        NonZeroU16::new(96).unwrap(),
        500,
    );
    assert!(wait_for_text(&mut rx_a, &mut vt_a, "$", Duration::from_secs(4)).await);
    client
        .send_input(
            win_a.window_id.clone(),
            format!("cd '{}' && printf 'CD_%s_OK\\n' A\n", dir_a_canon).into_bytes(),
        )
        .await
        .unwrap();
    assert!(wait_for_text(&mut rx_a, &mut vt_a, "CD_A_OK", Duration::from_secs(4)).await);

    // Window B: `cd` + OSC 7
    let mut rx_b = client
        .attach_terminal(win_b.window_id.clone(), 88, 25, None, None, true)
        .await
        .unwrap();
    let mut vt_b = vt100::Parser::new(
        NonZeroU16::new(25).unwrap(),
        NonZeroU16::new(88).unwrap(),
        500,
    );
    assert!(wait_for_text(&mut rx_b, &mut vt_b, "$", Duration::from_secs(4)).await);
    client
        .send_input(
            win_b.window_id.clone(),
            format!(
                "cd '{}' && printf '\\033]7;file://localhost{}\\007' && printf 'CD_%s_OK\\n' B\n",
                dir_b_canon, dir_b_canon
            )
            .into_bytes(),
        )
        .await
        .unwrap();
    assert!(wait_for_text(&mut rx_b, &mut vt_b, "CD_B_OK", Duration::from_secs(4)).await);

    drop(rx_a);
    drop(rx_b);
    drop(client);

    stop_daemon(&bin, &cfg_dir, false);
    let _ = d1.0.wait();

    // Verify sessions.json persisted cleanly
    let persisted = SessionStore::load(&default_sessions_path(&cfg_dir))
        .unwrap()
        .expect("sessions.json should exist");
    assert_eq!(persisted.windows.len(), 2);

    // Cold restart daemon
    let mut d2 = spawn_daemon(&bin, &cfg_dir, &[]);
    wait_socket_ready(&sock, Duration::from_secs(5)).await;

    let (ev_tx2, _) = tokio::sync::mpsc::channel(64);
    let client2 = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx2)
        .await
        .unwrap();
    let wins = client2.list_windows().await.unwrap();
    assert_eq!(wins.len(), 2, "expected 2 cold-restored windows");

    let ra = wins
        .iter()
        .find(|w| w.window_id == win_a.window_id)
        .expect("win_a restored");
    let rb = wins
        .iter()
        .find(|w| w.window_id == win_b.window_id)
        .expect("win_b restored");
    assert_eq!(
        ra.labels.get(LABEL_GROUP).map(String::as_str),
        Some("backend")
    );
    assert_eq!(ra.labels.get(LABEL_COLOR).map(String::as_str), Some("blue"));
    assert_eq!(
        rb.labels.get(LABEL_GROUP).map(String::as_str),
        Some("frontend")
    );

    // Attach to restored window A, verify epoch bumped (>= 2) and actual shell `pwd` matches dir_a!
    let mut rx_ra = client2
        .attach_terminal(win_a.window_id.clone(), 96, 28, Some(0), Some(1), true)
        .await
        .unwrap();
    let mut seen_epoch = None;
    let mut vt_ra = vt100::Parser::new(
        NonZeroU16::new(28).unwrap(),
        NonZeroU16::new(96).unwrap(),
        500,
    );
    if let Ok(Some(TerminalStreamEvent::Snapshot {
        epoch,
        init_vt_bytes,
        ..
    })) = tokio::time::timeout(Duration::from_secs(4), rx_ra.recv()).await
    {
        seen_epoch = Some(epoch);
        vt_ra.process(&init_vt_bytes);
    }
    assert!(
        seen_epoch.is_some_and(|e| e >= 2),
        "cold-restored window must bump epoch (got {seen_epoch:?})"
    );
    assert!(wait_for_text(&mut rx_ra, &mut vt_ra, "$", Duration::from_secs(4)).await);
    client2
        .send_input(
            win_a.window_id.clone(),
            b"printf 'PWD_A=%s\\n' \"$PWD\"\n".to_vec(),
        )
        .await
        .unwrap();
    assert!(
        wait_for_text(
            &mut rx_ra,
            &mut vt_ra,
            &format!("PWD_A={dir_a_canon}"),
            Duration::from_secs(5)
        )
        .await,
        "window A did not restore into {dir_a_canon}: {}",
        vt_ra.screen().contents()
    );

    let mut rx_rb = client2
        .attach_terminal(win_b.window_id.clone(), 88, 25, None, None, true)
        .await
        .unwrap();
    let mut vt_rb = vt100::Parser::new(
        NonZeroU16::new(25).unwrap(),
        NonZeroU16::new(88).unwrap(),
        500,
    );
    assert!(wait_for_text(&mut rx_rb, &mut vt_rb, "$", Duration::from_secs(4)).await);
    client2
        .send_input(
            win_b.window_id.clone(),
            b"printf 'PWD_B=%s\\n' \"$PWD\"\n".to_vec(),
        )
        .await
        .unwrap();
    assert!(
        wait_for_text(
            &mut rx_rb,
            &mut vt_rb,
            &format!("PWD_B={dir_b_canon}"),
            Duration::from_secs(5)
        )
        .await,
        "window B did not restore into {dir_b_canon}: {}",
        vt_rb.screen().contents()
    );

    drop(rx_ra);
    drop(rx_rb);
    drop(client2);
    stop_daemon(&bin, &cfg_dir, false);
    let _ = d2.0.wait();
}

/// 2. OSC 7577 end-to-end: program reads `$OSC7577_TOKEN`, emits signed resume argv + cwd,
///    cold restart executes the resume command in `resume.cwd` with a fresh `$OSC7577_TOKEN`
///    (and never leaks token into `sessions.json`), then falls back to an interactive shell.
#[tokio::test]
async fn test_cold_restore_osc7577_executes_resume_and_falls_back_to_shell() {
    let tmp = TempDirGuard::new("cold-7577");
    let cfg_dir = tmp.path().join("cfg");
    let resume_dir = tmp.path().join("agent-work");
    std::fs::create_dir_all(&cfg_dir).unwrap();
    std::fs::create_dir_all(&resume_dir).unwrap();
    let resume_dir_canon = canonical_path_str(&resume_dir);
    let helper = write_osc7577_helper_script(tmp.path());
    let marker_file = tmp.path().join("resumed-marker.txt");
    let sock = cfg_dir.join("nyaterminald.sock");
    let bin = workspace_bin("nyaterminald");

    let mut d1 = spawn_daemon(&bin, &cfg_dir, &[]);
    wait_socket_ready(&sock, Duration::from_secs(5)).await;

    let (ev_tx, _) = tokio::sync::mpsc::channel(64);
    let client = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx)
        .await
        .unwrap();
    let win = client
        .create_window(100, 30, None, Some(vec!["/bin/sh".into()]), BTreeMap::new())
        .await
        .unwrap();
    let mut rx = client
        .attach_terminal(win.window_id.clone(), 100, 30, None, None, true)
        .await
        .unwrap();
    let mut vt = vt100::Parser::new(
        NonZeroU16::new(30).unwrap(),
        NonZeroU16::new(100).unwrap(),
        500,
    );
    assert!(wait_for_text(&mut rx, &mut vt, "$", Duration::from_secs(4)).await);

    // Emit valid OSC 7577 from the live shell (`$$`) registering a resume command with spaces & quotes.
    let orig_token_file = tmp.path().join("orig-token.txt");
    let resume_script = tmp.path().join("resumed_prog.sh");
    std::fs::write(
        &resume_script,
        format!(
            "#!/bin/sh\nprintf 'RESUMED_OK arg=%s pwd=%s tok=%s toklen=%d\\n' \"$1\" \"$PWD\" \"$OSC7577_TOKEN\" \"${{#OSC7577_TOKEN}}\" | tee '{}'\n",
            marker_file.display()
        ),
    )
    .unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&resume_script, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let cmd = format!(
        "printf '%s' \"$OSC7577_TOKEN\" > '{}' && python3 '{}' set \"$$\" '{}' '{}' \"hello 'world' 7577\" && printf 'REGISTERED_%s\\n' 7577\n",
        orig_token_file.display(),
        helper.display(),
        resume_dir_canon,
        resume_script.display(),
    );
    client
        .send_input(win.window_id.clone(), cmd.into_bytes())
        .await
        .unwrap();
    assert!(
        wait_for_text(&mut rx, &mut vt, "REGISTERED_7577", Duration::from_secs(5)).await,
        "expected REGISTERED_7577: {}",
        vt.screen().contents()
    );

    // Give WindowActor a moment to process the OSC 7577 report before stopping.
    tokio::time::sleep(Duration::from_millis(150)).await;
    drop(rx);
    drop(client);

    stop_daemon(&bin, &cfg_dir, false);
    let _ = d1.0.wait();

    // Ensure sessions.json has the verified resume record and NEVER leaks the secret token.
    let orig_token = std::fs::read_to_string(&orig_token_file).unwrap();
    assert_eq!(orig_token.len(), 43);
    let sessions_raw = std::fs::read_to_string(default_sessions_path(&cfg_dir)).unwrap();
    assert!(!sessions_raw.contains(&orig_token));
    assert!(!sessions_raw.contains("\"osc7577_token\""));
    let persisted = SessionStore::load(&default_sessions_path(&cfg_dir))
        .unwrap()
        .unwrap();
    assert_eq!(persisted.windows.len(), 1);
    let res = persisted.windows[0]
        .resume
        .as_ref()
        .expect("OSC 7577 resume record must be persisted");
    assert_eq!(res.cwd.as_deref(), Some(resume_dir_canon.as_str()));
    assert_eq!(
        res.argv.last().map(String::as_str),
        Some("hello 'world' 7577")
    );

    // Cold restart daemon: resume command should execute automatically!
    let mut d2 = spawn_daemon(&bin, &cfg_dir, &[]);
    wait_socket_ready(&sock, Duration::from_secs(5)).await;

    let marker_content = wait_until(
        Duration::from_secs(6),
        Duration::from_millis(100),
        || async {
            std::fs::read_to_string(&marker_file)
                .ok()
                .filter(|s| s.contains("RESUMED_OK") && s.contains("toklen=43"))
        },
    )
    .await
    .expect("resumed OSC 7577 command did not run after cold restart");
    assert!(
        marker_content.contains("arg=hello 'world' 7577"),
        "unexpected marker content: {marker_content}"
    );
    assert!(
        marker_content.contains(&format!("pwd={resume_dir_canon}")),
        "unexpected cwd in marker: {marker_content}"
    );
    assert!(
        marker_content.contains("toklen=43"),
        "expected fresh 43-char OSC7577_TOKEN in resumed command: {marker_content}"
    );
    assert!(
        !marker_content.contains(&orig_token),
        "cold-restored window must receive a fresh rotated OSC7577_TOKEN, not the old one"
    );

    // Attach to restored window and verify the fallback interactive login shell is alive in `resume_dir`!
    let (ev_tx2, _) = tokio::sync::mpsc::channel(64);
    let client2 = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx2)
        .await
        .unwrap();
    let mut rx2 = client2
        .attach_terminal(win.window_id.clone(), 100, 30, None, None, true)
        .await
        .unwrap();
    let mut vt2 = vt100::Parser::new(
        NonZeroU16::new(30).unwrap(),
        NonZeroU16::new(100).unwrap(),
        500,
    );
    tokio::time::sleep(Duration::from_millis(300)).await;
    client2
        .send_input(
            win.window_id.clone(),
            b"printf 'FALLBACK_SHELL_PWD=%s\\n' \"$PWD\"\n".to_vec(),
        )
        .await
        .unwrap();
    assert!(
        wait_for_text(
            &mut rx2,
            &mut vt2,
            &format!("FALLBACK_SHELL_PWD={resume_dir_canon}"),
            Duration::from_secs(5)
        )
        .await,
        "fallback interactive shell not responsive in {resume_dir_canon}: {}",
        vt2.screen().contents()
    );

    drop(rx2);
    drop(client2);
    stop_daemon(&bin, &cfg_dir, false);
    let _ = d2.0.wait();
}

/// 3. `clear=1` emitted right before child exit AND dead-PID pruning both remove stale resume
///    commands; spoofed / tampered / expired / unknown-`need` / foreign-PID reports are rejected.
#[tokio::test]
async fn test_osc7577_clear_dead_pid_pruning_and_spoof_rejection() {
    let tmp = TempDirGuard::new("cold-clear");
    let cfg_dir = tmp.path().join("cfg");
    let work_dir = tmp.path().join("work");
    std::fs::create_dir_all(&cfg_dir).unwrap();
    std::fs::create_dir_all(&work_dir).unwrap();
    let work_canon = canonical_path_str(&work_dir);
    let helper = write_osc7577_helper_script(tmp.path());
    let sock = cfg_dir.join("nyaterminald.sock");
    let bin = workspace_bin("nyaterminald");

    let mut d1 = spawn_daemon(&bin, &cfg_dir, &[]);
    wait_socket_ready(&sock, Duration::from_secs(5)).await;

    let (ev_tx, _) = tokio::sync::mpsc::channel(64);
    let client = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx)
        .await
        .unwrap();

    // Window 1: child registers OSC 7577, then immediately emits `clear=1` and exits.
    let w_clear = client
        .create_window(
            90,
            24,
            Some(work_canon.clone()),
            Some(vec!["/bin/sh".into()]),
            BTreeMap::new(),
        )
        .await
        .unwrap();
    let mut rx1 = client
        .attach_terminal(w_clear.window_id.clone(), 90, 24, None, None, true)
        .await
        .unwrap();
    let mut vt1 = vt100::Parser::new(
        NonZeroU16::new(24).unwrap(),
        NonZeroU16::new(90).unwrap(),
        500,
    );
    assert!(wait_for_text(&mut rx1, &mut vt1, "$", Duration::from_secs(4)).await);
    let cmd1 = format!(
        "/bin/sh -c 'python3 \"{}\" set \"$$\" \"{}\" /bin/echo SHOULD_NOT_RUN_CLEAR; sleep 0.2; python3 \"{}\" clear \"$$\"' && printf 'CLEAR_%s\\n' DONE\n",
        helper.display(),
        work_canon,
        helper.display()
    );
    client
        .send_input(w_clear.window_id.clone(), cmd1.into_bytes())
        .await
        .unwrap();
    assert!(wait_for_text(&mut rx1, &mut vt1, "CLEAR_DONE", Duration::from_secs(5)).await);

    // Window 2: child registers OSC 7577 and exits WITHOUT `clear=1`; poll pruner must remove it.
    let w_dead = client
        .create_window(
            90,
            24,
            Some(work_canon.clone()),
            Some(vec!["/bin/sh".into()]),
            BTreeMap::new(),
        )
        .await
        .unwrap();
    let mut rx2 = client
        .attach_terminal(w_dead.window_id.clone(), 90, 24, None, None, true)
        .await
        .unwrap();
    let mut vt2 = vt100::Parser::new(
        NonZeroU16::new(24).unwrap(),
        NonZeroU16::new(90).unwrap(),
        500,
    );
    assert!(wait_for_text(&mut rx2, &mut vt2, "$", Duration::from_secs(4)).await);
    let cmd2 = format!(
        "/bin/sh -c 'python3 \"{}\" set \"$$\" \"{}\" /bin/echo SHOULD_NOT_RUN_DEAD; sleep 0.2' && printf 'DEAD_%s\\n' DONE\n",
        helper.display(),
        work_canon
    );
    client
        .send_input(w_dead.window_id.clone(), cmd2.into_bytes())
        .await
        .unwrap();
    assert!(wait_for_text(&mut rx2, &mut vt2, "DEAD_DONE", Duration::from_secs(5)).await);

    // Window 3: spoofed MAC, expired time, unknown `need=`, and foreign PID (PID 1).
    let w_spoof = client
        .create_window(
            90,
            24,
            Some(work_canon.clone()),
            Some(vec!["/bin/sh".into()]),
            BTreeMap::new(),
        )
        .await
        .unwrap();
    let mut rx3 = client
        .attach_terminal(w_spoof.window_id.clone(), 90, 24, None, None, true)
        .await
        .unwrap();
    let mut vt3 = vt100::Parser::new(
        NonZeroU16::new(24).unwrap(),
        NonZeroU16::new(90).unwrap(),
        500,
    );
    assert!(wait_for_text(&mut rx3, &mut vt3, "$", Duration::from_secs(4)).await);
    let cmd3 = format!(
        "python3 '{}' spoof_bad_mac \"$$\"; python3 '{}' spoof_expired \"$$\"; python3 '{}' spoof_need \"$$\"; python3 '{}' set 1 '{}' /bin/echo FOREIGN_PID; printf 'SPOOF_%s\\n' DONE\n",
        helper.display(),
        helper.display(),
        helper.display(),
        helper.display(),
        work_canon
    );
    client
        .send_input(w_spoof.window_id.clone(), cmd3.into_bytes())
        .await
        .unwrap();
    assert!(wait_for_text(&mut rx3, &mut vt3, "SPOOF_DONE", Duration::from_secs(5)).await);

    // Wait deterministically for the 1.2s poll cycle + debouncer to prune Window 2's dead child PID
    // and persist all 3 windows with `resume == None` (no fixed sleep race under heavy CI load).
    let pruned_ok = wait_until(
        Duration::from_secs(6),
        Duration::from_millis(150),
        || async {
            SessionStore::load(&default_sessions_path(&cfg_dir))
                .ok()
                .flatten()
                .filter(|s| s.windows.len() == 3 && s.windows.iter().all(|w| w.resume.is_none()))
        },
    )
    .await;
    assert!(
        pruned_ok.is_some(),
        "timed out waiting for dead-PID pruning & debounced sessions.json persistence"
    );
    drop(rx1);
    drop(rx2);
    drop(rx3);
    drop(client);

    stop_daemon(&bin, &cfg_dir, false);
    let _ = d1.0.wait();

    let persisted = SessionStore::load(&default_sessions_path(&cfg_dir))
        .unwrap()
        .unwrap();
    assert_eq!(persisted.windows.len(), 3);
    for w in &persisted.windows {
        assert!(
            w.resume.is_none(),
            "window {} should have NO persisted resume record, got {:?}",
            w.window_id,
            w.resume
        );
    }
}

/// 4. Hot upgrade (`execve`) preserves `OSC7577_TOKEN` so a report emitted AFTER hot upgrade is
///    accepted and executed across a subsequent cold restart!
#[tokio::test]
async fn test_hot_upgrade_preserves_osc7577_token_for_subsequent_cold_restore() {
    let tmp = TempDirGuard::new("hot-to-cold");
    let cfg_dir = tmp.path().join("cfg");
    let work_dir = tmp.path().join("work");
    std::fs::create_dir_all(&cfg_dir).unwrap();
    std::fs::create_dir_all(&work_dir).unwrap();
    let work_canon = canonical_path_str(&work_dir);
    let helper = write_osc7577_helper_script(tmp.path());
    let marker_file = tmp.path().join("post-upgrade-marker.txt");
    let sock = cfg_dir.join("nyaterminald.sock");
    let bin = workspace_bin("nyaterminald");

    let mut d1 = spawn_daemon(&bin, &cfg_dir, &[]);
    wait_socket_ready(&sock, Duration::from_secs(5)).await;

    let (ev_tx, _) = tokio::sync::mpsc::channel(64);
    let client = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx)
        .await
        .unwrap();
    let win = client
        .create_window(
            90,
            24,
            Some(work_canon.clone()),
            Some(vec!["/bin/sh".into()]),
            BTreeMap::new(),
        )
        .await
        .unwrap();
    drop(client);

    // Perform in-place hot upgrade (gen 1 -> gen 2)
    let upg = Command::new(&bin)
        .args([
            "--config-dir",
            cfg_dir.to_str().unwrap(),
            "upgrade",
            "--binary",
            bin.to_str().unwrap(),
        ])
        .output()
        .unwrap();
    assert!(
        upg.status.success(),
        "hot upgrade failed: stdout={} stderr={}",
        String::from_utf8_lossy(&upg.stdout),
        String::from_utf8_lossy(&upg.stderr)
    );

    // Reconnect after hot upgrade and emit OSC 7577 using the shell's original `$OSC7577_TOKEN`
    let (ev_tx2, _) = tokio::sync::mpsc::channel(64);
    let client2 = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx2)
        .await
        .unwrap();
    let mut rx = client2
        .attach_terminal(win.window_id.clone(), 90, 24, None, None, true)
        .await
        .unwrap();
    let mut vt = vt100::Parser::new(
        NonZeroU16::new(24).unwrap(),
        NonZeroU16::new(90).unwrap(),
        500,
    );
    assert!(wait_for_text(&mut rx, &mut vt, "$", Duration::from_secs(4)).await);
    let cmd = format!(
        "python3 '{}' set \"$$\" '{}' /bin/sh -c 'echo POST_HOT_UPGRADE_RESUMED > \"{}\"' && printf 'POST_UPG_%s\\n' REG\n",
        helper.display(),
        work_canon,
        marker_file.display()
    );
    client2
        .send_input(win.window_id.clone(), cmd.into_bytes())
        .await
        .unwrap();
    assert!(wait_for_text(&mut rx, &mut vt, "POST_UPG_REG", Duration::from_secs(5)).await);
    tokio::time::sleep(Duration::from_millis(150)).await;
    drop(rx);
    drop(client2);

    // Now perform a full COLD restart!
    stop_daemon(&bin, &cfg_dir, false);
    let _ = d1.0.wait();

    let mut d2 = spawn_daemon(&bin, &cfg_dir, &[]);
    wait_socket_ready(&sock, Duration::from_secs(5)).await;

    let marker = wait_until(
        Duration::from_secs(6),
        Duration::from_millis(100),
        || async {
            std::fs::read_to_string(&marker_file)
                .ok()
                .filter(|s| s.contains("POST_HOT_UPGRADE_RESUMED"))
        },
    )
    .await;
    assert!(
        marker.is_some(),
        "OSC 7577 report emitted after hot upgrade must survive subsequent cold restart"
    );

    stop_daemon(&bin, &cfg_dir, false);
    let _ = d2.0.wait();
}

/// 5. Deleted-directory ancestor fallback, `--no-restore`, `stop --clear-sessions`, and
///    crash-loop breaker degradation to directory-only shell.
#[tokio::test]
async fn test_ancestor_fallback_cli_flags_and_crash_loop_breaker() {
    let tmp = TempDirGuard::new("cold-edge");
    let cfg_dir = tmp.path().join("cfg");
    let parent_dir = tmp.path().join("existing-parent");
    let deleted_child = parent_dir.join("will-be-deleted");
    std::fs::create_dir_all(&cfg_dir).unwrap();
    std::fs::create_dir_all(&deleted_child).unwrap();
    let parent_canon = canonical_path_str(&parent_dir);
    let deleted_canon = canonical_path_str(&deleted_child);
    let sock = cfg_dir.join("nyaterminald.sock");
    let bin = workspace_bin("nyaterminald");

    // Remove the child directory so cold restore must fall back to `existing-parent`.
    std::fs::remove_dir_all(&deleted_child).unwrap();
    let crash_marker = tmp.path().join("should-not-exec.txt");
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64;
    let seeded = PersistedSessionState {
        schema_version: 1,
        saved_at: now,
        consecutive_rapid_restores: 2, // Next rapid restore is #3 -> trips breaker!
        last_restore_started_at: Some(now),
        windows: vec![PersistedWindow {
            window_id: WindowId("W_BREAKER".into()),
            title: "breaker-win".into(),
            cwd: Some(deleted_canon),
            cols: 90,
            rows: 24,
            epoch: 1,
            created_at: now,
            last_activity_at: now,
            labels: BTreeMap::new(),
            resume: Some(PersistedResume {
                argv: vec![
                    "/bin/sh".into(),
                    "-c".into(),
                    format!("echo TRIPPED > '{}'", crash_marker.display()),
                ],
                cwd: None,
                reported_at: now,
            }),
        }],
    };
    SessionStore::write_state_blocking(&default_sessions_path(&cfg_dir), &seeded).unwrap();

    // 5a. Start with `--no-restore`: starts with 0 windows (does not run marker).
    let mut d_norestore = spawn_daemon(&bin, &cfg_dir, &["--no-restore"]);
    wait_socket_ready(&sock, Duration::from_secs(5)).await;
    let (ev_tx, _) = tokio::sync::mpsc::channel(64);
    let c0 = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx)
        .await
        .unwrap();
    assert_eq!(c0.list_windows().await.unwrap().len(), 0);
    drop(c0);
    stop_daemon(&bin, &cfg_dir, false);
    let _ = d_norestore.0.wait();

    // Re-seed `sessions.json` and test crash-loop breaker + ancestor fallback!
    SessionStore::write_state_blocking(&default_sessions_path(&cfg_dir), &seeded).unwrap();
    let mut d1 = spawn_daemon(&bin, &cfg_dir, &[]);
    wait_socket_ready(&sock, Duration::from_secs(5)).await;
    let (ev_tx1, _) = tokio::sync::mpsc::channel(64);
    let c1 = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx1)
        .await
        .unwrap();
    let wins = c1.list_windows().await.unwrap();
    assert_eq!(wins.len(), 1);
    assert_eq!(wins[0].window_id.0, "W_BREAKER");
    assert_eq!(wins[0].cwd.as_deref(), Some(parent_canon.as_str()));
    tokio::time::sleep(Duration::from_millis(400)).await;
    assert!(
        !crash_marker.exists(),
        "crash-loop breaker must degrade OSC 7577 execution to directory-only shell"
    );
    drop(c1);

    // 5b. `stop --clear-sessions` deletes `sessions.json`, next cold start has 0 windows.
    stop_daemon(&bin, &cfg_dir, true);
    let _ = d1.0.wait();
    assert!(!default_sessions_path(&cfg_dir).exists());

    let mut d2 = spawn_daemon(&bin, &cfg_dir, &[]);
    wait_socket_ready(&sock, Duration::from_secs(5)).await;
    let (ev_tx2, _) = tokio::sync::mpsc::channel(64);
    let c2 = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx2)
        .await
        .unwrap();
    assert_eq!(c2.list_windows().await.unwrap().len(), 0);
    drop(c2);
    stop_daemon(&bin, &cfg_dir, false);
    let _ = d2.0.wait();
}

/// 6. Ctrl+C (`\x03`) interrupts a long-running restored OSC 7577 command and falls back to the
///    interactive login shell without closing the window; `restore_osc7577_programs: false` and
///    corrupt `sessions.json` degrade safely.
#[tokio::test]
async fn test_ctrl_c_on_restored_command_config_disable_and_corrupt_sessions() {
    let tmp = TempDirGuard::new("cold-sig");
    let cfg_dir = tmp.path().join("cfg");
    let work_dir = tmp.path().join("work");
    std::fs::create_dir_all(&cfg_dir).unwrap();
    std::fs::create_dir_all(&work_dir).unwrap();
    let work_canon = canonical_path_str(&work_dir);
    let sock = cfg_dir.join("nyaterminald.sock");
    let bin = workspace_bin("nyaterminald");
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64;

    // 6a. Seed a long-running restored OSC 7577 command and send Ctrl+C to interrupt it.
    let seeded = PersistedSessionState {
        schema_version: 1,
        saved_at: now,
        consecutive_rapid_restores: 0,
        last_restore_started_at: None,
        windows: vec![PersistedWindow {
            window_id: WindowId("W_CTRLC".into()),
            title: "ctrlc-win".into(),
            cwd: Some(work_canon.clone()),
            cols: 90,
            rows: 24,
            epoch: 1,
            created_at: now,
            last_activity_at: now,
            labels: BTreeMap::new(),
            resume: Some(PersistedResume {
                argv: vec![
                    "/bin/sh".into(),
                    "-c".into(),
                    "echo CTRL_C_WAITING; sleep 30".into(),
                ],
                cwd: Some(work_canon.clone()),
                reported_at: now,
            }),
        }],
    };
    SessionStore::write_state_blocking(&default_sessions_path(&cfg_dir), &seeded).unwrap();

    let mut d1 = spawn_daemon(&bin, &cfg_dir, &[]);
    wait_socket_ready(&sock, Duration::from_secs(5)).await;
    let (ev_tx1, _) = tokio::sync::mpsc::channel(64);
    let c1 = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx1)
        .await
        .unwrap();
    let mut rx1 = c1
        .attach_terminal(WindowId("W_CTRLC".into()), 90, 24, None, None, true)
        .await
        .unwrap();
    let mut vt1 = vt100::Parser::new(
        NonZeroU16::new(24).unwrap(),
        NonZeroU16::new(90).unwrap(),
        500,
    );
    assert!(wait_for_text(&mut rx1, &mut vt1, "CTRL_C_WAITING", Duration::from_secs(5)).await);

    // Send Ctrl+C -> restored command exits non-zero, fallback login shell stays alive in work_dir!
    c1.send_input(WindowId("W_CTRLC".into()), vec![0x03])
        .await
        .unwrap();
    assert!(
        wait_for_text(
            &mut rx1,
            &mut vt1,
            "restored command exited",
            Duration::from_secs(5)
        )
        .await,
        "expected restored command exit notice after Ctrl+C: {}",
        vt1.screen().contents()
    );
    tokio::time::sleep(Duration::from_millis(250)).await;
    c1.send_input(
        WindowId("W_CTRLC".into()),
        b"printf 'ALIVE_AFTER_CTRLC=%s\\n' \"$PWD\"\n".to_vec(),
    )
    .await
    .unwrap();
    assert!(
        wait_for_text(
            &mut rx1,
            &mut vt1,
            &format!("ALIVE_AFTER_CTRLC={work_canon}"),
            Duration::from_secs(5)
        )
        .await,
        "fallback shell did not recover after Ctrl+C: {}",
        vt1.screen().contents()
    );
    drop(rx1);
    drop(c1);
    stop_daemon(&bin, &cfg_dir, false);
    let _ = d1.0.wait();

    // 6b. `restore_osc7577_programs: false` restores directory without executing `resume.argv`.
    let blocked_marker = tmp.path().join("blocked-by-config.txt");
    let cfg = DaemonStoredConfig {
        restore_osc7577_programs: false,
        ..DaemonStoredConfig::default()
    };
    cfg.save(&cfg_dir.join("nyaterminald.json")).unwrap();
    let seeded_disabled = PersistedSessionState {
        schema_version: 1,
        saved_at: now,
        consecutive_rapid_restores: 0,
        last_restore_started_at: None,
        windows: vec![PersistedWindow {
            window_id: WindowId("W_NOEXEC".into()),
            title: "noexec-win".into(),
            cwd: Some(work_canon.clone()),
            cols: 90,
            rows: 24,
            epoch: 1,
            created_at: now,
            last_activity_at: now,
            labels: BTreeMap::new(),
            resume: Some(PersistedResume {
                argv: vec![
                    "/bin/sh".into(),
                    "-c".into(),
                    format!("echo RAN > '{}'", blocked_marker.display()),
                ],
                cwd: Some(work_canon.clone()),
                reported_at: now,
            }),
        }],
    };
    SessionStore::write_state_blocking(&default_sessions_path(&cfg_dir), &seeded_disabled).unwrap();

    let mut d2 = spawn_daemon(&bin, &cfg_dir, &[]);
    wait_socket_ready(&sock, Duration::from_secs(5)).await;
    let (ev_tx2, _) = tokio::sync::mpsc::channel(64);
    let c2 = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx2)
        .await
        .unwrap();
    let wins = c2.list_windows().await.unwrap();
    assert_eq!(wins.len(), 1);
    assert_eq!(wins[0].cwd.as_deref(), Some(work_canon.as_str()));
    tokio::time::sleep(Duration::from_millis(350)).await;
    assert!(!blocked_marker.exists());
    drop(c2);
    stop_daemon(&bin, &cfg_dir, false);
    let _ = d2.0.wait();

    // 6c. Corrupt `sessions.json` never prevents daemon startup (degrades cleanly to 0 windows).
    std::fs::write(default_sessions_path(&cfg_dir), b"{not-valid-json").unwrap();
    let mut d3 = spawn_daemon(&bin, &cfg_dir, &[]);
    wait_socket_ready(&sock, Duration::from_secs(5)).await;
    let (ev_tx3, _) = tokio::sync::mpsc::channel(64);
    let c3 = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx3)
        .await
        .unwrap();
    assert_eq!(c3.list_windows().await.unwrap().len(), 0);
    drop(c3);
    stop_daemon(&bin, &cfg_dir, false);
    let _ = d3.0.wait();
}

/// 7. Passive attach (`take_control: false`) on a cold-restored window with fallback `(100, 30)`
///    preserves restored dimensions (even across input), and explicit `Resize(160, 48, take_control: true)`
///    cleanly resizes the kernel PTY to `48 160`.
#[tokio::test]
async fn test_cold_restore_passive_attach_preserves_dims_and_explicit_takeover_resizes_pty() {
    let tmp = TempDirGuard::new("cold-passive-dims");
    let cfg_dir = tmp.path().join("cfg");
    std::fs::create_dir_all(&cfg_dir).unwrap();
    let sock = cfg_dir.join("nyaterminald.sock");
    let bin = workspace_bin("nyaterminald");

    let mut d1 = spawn_daemon(&bin, &cfg_dir, &[]);
    wait_socket_ready(&sock, Duration::from_secs(5)).await;

    let (ev_tx1, _) = tokio::sync::mpsc::channel(64);
    let client1 = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx1)
        .await
        .unwrap();
    let win = client1
        .create_window(142, 44, None, Some(vec!["/bin/sh".into()]), BTreeMap::new())
        .await
        .unwrap();
    let mut rx1 = client1
        .attach_terminal(win.window_id.clone(), 142, 44, None, None, true)
        .await
        .unwrap();
    let mut vt1 = vt100::Parser::new(
        NonZeroU16::new(44).unwrap(),
        NonZeroU16::new(142).unwrap(),
        500,
    );
    assert!(wait_for_text(&mut rx1, &mut vt1, "$", Duration::from_secs(4)).await);
    drop(rx1);
    drop(client1);

    stop_daemon(&bin, &cfg_dir, false);
    let _ = d1.0.wait();

    let persisted = SessionStore::load(&default_sessions_path(&cfg_dir))
        .unwrap()
        .expect("sessions.json should exist");
    assert_eq!(persisted.windows.len(), 1);
    assert_eq!(
        (persisted.windows[0].cols, persisted.windows[0].rows),
        (142, 44)
    );

    // Cold restart daemon
    let mut d2 = spawn_daemon(&bin, &cfg_dir, &[]);
    wait_socket_ready(&sock, Duration::from_secs(5)).await;

    let (ev_tx2, _) = tokio::sync::mpsc::channel(64);
    let client2 = PeerClient::connect_local_unix(&sock, NodeId("local".into()), ev_tx2)
        .await
        .unwrap();
    let wins = client2.list_windows().await.unwrap();
    assert_eq!(wins.len(), 1);
    assert_eq!(wins[0].window_id, win.window_id);
    assert_eq!((wins[0].size.cols, wins[0].size.rows), (142, 44));

    // Passive attach with fallback `(100, 30, take_control: false)` must preserve restored `142x44`.
    let mut rx2 = client2
        .attach_terminal(win.window_id.clone(), 100, 30, None, None, false)
        .await
        .unwrap();
    let mut vt2 = vt100::Parser::new(
        NonZeroU16::new(44).unwrap(),
        NonZeroU16::new(142).unwrap(),
        500,
    );
    let snap = tokio::time::timeout(Duration::from_secs(4), rx2.recv())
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
            assert_eq!(
                (cols, rows),
                (142, 44),
                "passive attach with fallback (100, 30) must preserve cold-restored 142x44 dims"
            );
            vt2.process(&init_vt_bytes);
        }
        other => panic!("expected Snapshot on passive attach, got {other:?}"),
    }

    let wins_after_passive = client2.list_windows().await.unwrap();
    assert_eq!(
        (
            wins_after_passive[0].size.cols,
            wins_after_passive[0].size.rows
        ),
        (142, 44)
    );

    // Wait briefly for restored shell prompt, then verify kernel PTY `stty size` is still `44 142`.
    let _ = wait_for_text(&mut rx2, &mut vt2, "$", Duration::from_secs(2)).await;
    client2
        .send_input(
            win.window_id.clone(),
            b"printf 'RESTORED_SIZE=' && stty size\n".to_vec(),
        )
        .await
        .unwrap();
    assert!(
        wait_for_text(
            &mut rx2,
            &mut vt2,
            "RESTORED_SIZE=44 142",
            Duration::from_secs(5)
        )
        .await,
        "kernel PTY must remain 44 142 after passive fallback attach; screen:\n{}",
        vt2.screen().contents()
    );

    // Explicit `Resize(160, 48, take_control: true)` cleanly resizes kernel PTY to `48 160`.
    client2
        .send_resize(win.window_id.clone(), 160, 48, true)
        .await
        .unwrap();
    let mut saw_160 = false;
    let deadline = std::time::Instant::now() + Duration::from_secs(4);
    while std::time::Instant::now() < deadline {
        if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(150), rx2.recv()).await {
            match ev {
                TerminalStreamEvent::Resize {
                    cols: 160,
                    rows: 48,
                    ..
                } => {
                    vt2.set_size(NonZeroU16::new(48).unwrap(), NonZeroU16::new(160).unwrap());
                    saw_160 = true;
                    break;
                }
                TerminalStreamEvent::Data { bytes, .. } => vt2.process(&bytes),
                _ => {}
            }
        }
    }
    assert!(
        saw_160,
        "explicit Resize(160, 48, take_control: true) must emit TerminalResizeMarker(160, 48)"
    );

    client2
        .send_input(
            win.window_id.clone(),
            b"printf 'TAKEN_SIZE=' && stty size\n".to_vec(),
        )
        .await
        .unwrap();
    assert!(
        wait_for_text(
            &mut rx2,
            &mut vt2,
            "TAKEN_SIZE=48 160",
            Duration::from_secs(5)
        )
        .await,
        "explicit Resize(160, 48, true) must resize kernel PTY to 48 160; screen:\n{}",
        vt2.screen().contents()
    );

    let wins_final = client2.list_windows().await.unwrap();
    assert_eq!(
        (wins_final[0].size.cols, wins_final[0].size.rows),
        (160, 48)
    );

    drop(rx2);
    drop(client2);
    stop_daemon(&bin, &cfg_dir, false);
    let _ = d2.0.wait();
}

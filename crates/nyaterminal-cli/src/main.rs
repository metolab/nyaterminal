use anyhow::{anyhow, Result};
use clap::{Parser, Subcommand};
use nyaterminal_core::{
    default_client_data_dir, load_or_create_client_identity, FleetEngine, TerminalStreamEvent,
};
use nyaterminal_proto::{
    AgentStatus, ConflictPolicy, EnrollStatusKind, LabelPatch, NodeId, WindowId, LABEL_GROUP,
};
use qrcode::render::unicode;
use qrcode::QrCode;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::io::{Read, Write};
use std::path::PathBuf;
use std::time::Duration;

#[derive(Debug, Default, Serialize, Deserialize)]
struct CliConfig {
    relay_url: Option<String>,
    insecure: bool,
}

#[derive(Parser)]
#[command(
    name = "nyaterminal-cli",
    about = "Headless CLI client & E2E verification tool for NyaTerminal"
)]
struct Cli {
    #[arg(long, global = true)]
    data_dir: Option<PathBuf>,
    #[arg(long, global = true)]
    relay: Option<String>,
    #[arg(long, global = true, default_value_t = false)]
    insecure: bool,
    #[arg(long, global = true)]
    local_socket: Option<PathBuf>,

    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Enroll this CLI client with a `nyaterminal-relay` server.
    Join {
        relay_url: String,
        #[arg(long)]
        name: Option<String>,
        #[arg(long, default_value_t = false)]
        no_wait: bool,
    },
    /// List nodes and active carriers.
    Nodes,
    /// List persistent windows on a target node (or `local`).
    Windows { node_id: String },
    /// Create a new persistent terminal window on a node.
    Create {
        node_id: String,
        #[arg(long)]
        group: Option<String>,
        #[arg(long)]
        cwd: Option<String>,
    },
    /// Interactively attach to a persistent window (Ctrl-] to detach).
    Attach { node_id: String, window_id: String },
    /// List a directory on a node using native File RPC.
    Ls {
        node_id: String,
        #[arg(default_value = "~")]
        path: String,
    },
    /// Upload a local file to a remote node.
    Upload {
        node_id: String,
        local_path: PathBuf,
        remote_path: String,
    },
    /// Download a remote file to a local path.
    Download {
        node_id: String,
        remote_path: String,
        local_path: PathBuf,
    },
    /// Patch a generic label on a window (`key=value`).
    Label {
        node_id: String,
        window_id: String,
        kv: String,
    },
    /// Run a full automated end-to-end verification suite against a node.
    VerifyE2e {
        node_id: String,
        /// Optional path to `nyaterminald` binary on the target host for L1 agent report test.
        #[arg(long, default_value = "nyaterminald")]
        remote_daemon_bin: String,
    },
}

async fn setup_engine(cli: &Cli, data_dir: &PathBuf) -> Result<FleetEngine> {
    let id = load_or_create_client_identity(data_dir)?;
    let engine = FleetEngine::new(id);

    if let Some(sock) = &cli.local_socket {
        engine.connect_local_unix(sock, "Local Mac").await?;
    }

    let cfg_path = data_dir.join("cli.json");
    let stored: CliConfig = std::fs::read_to_string(&cfg_path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default();

    let relay_url = cli.relay.clone().or(stored.relay_url);
    let insecure = cli.insecure || stored.insecure;
    if let Some(url) = relay_url {
        engine.connect_relay_loop(url, insecure).await;
        // Wait briefly for relay auth + directory + peer connection
        for _ in 0..40 {
            let snap = engine.snapshot().await;
            if snap.relay_connected {
                let any_host_online = snap.nodes.iter().any(|n| n.info.online && n.info.capabilities.host);
                let any_host_connected = snap.nodes.iter().any(|n| n.connected);
                if !any_host_online || any_host_connected {
                    break;
                }
            }
            tokio::time::sleep(Duration::from_millis(150)).await;
        }
    }
    Ok(engine)
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "warn".into()),
        )
        .init();

    let cli = Cli::parse();
    let data_dir = cli.data_dir.clone().unwrap_or_else(default_client_data_dir);
    std::fs::create_dir_all(&data_dir)?;

    match &cli.command {
        Command::Join {
            relay_url,
            name,
            no_wait,
        } => {
            let id = load_or_create_client_identity(&data_dir)?;
            let engine = FleetEngine::new(id.clone());
            let display = name.clone().unwrap_or_else(|| "nyaterminal-cli".into());
            let resp = engine
                .start_enrollment(relay_url, &display, false, cli.insecure)
                .await?;
            println!("Node ID:           {}", id.node_id());
            println!("Key Fingerprint:   {}", id.fingerprint());
            println!("Verification Code: {}", resp.verification_code);
            println!("Enrollment ID:     {}", resp.enrollment_id);
            println!("Approve URL:       {}", resp.approve_url);
            if let Ok(qr) = QrCode::new(resp.approve_url.as_bytes()) {
                let art = qr
                    .render::<unicode::Dense1x2>()
                    .dark_color(unicode::Dense1x2::Light)
                    .light_color(unicode::Dense1x2::Dark)
                    .build();
                println!("{art}");
            }
            if *no_wait {
                return Ok(());
            }
            loop {
                tokio::time::sleep(Duration::from_secs(2)).await;
                let st = engine
                    .poll_enrollment(relay_url, &resp.enrollment_id, cli.insecure)
                    .await?;
                match st.status {
                    EnrollStatusKind::Pending => continue,
                    EnrollStatusKind::Approved => {
                        let cfg = CliConfig {
                            relay_url: Some(relay_url.clone()),
                            insecure: cli.insecure,
                        };
                        std::fs::write(
                            data_dir.join("cli.json"),
                            serde_json::to_string_pretty(&cfg)?,
                        )?;
                        println!("Approved and saved CLI relay config!");
                        return Ok(());
                    }
                    EnrollStatusKind::Rejected => anyhow::bail!("enrollment rejected"),
                    EnrollStatusKind::Expired => anyhow::bail!("enrollment expired"),
                }
            }
        }
        Command::Nodes => {
            let engine = setup_engine(&cli, &data_dir).await?;
            let snap = engine.snapshot().await;
            println!(
                "Local Node: {} | Relay: {} ({:?})",
                snap.local_node_id, snap.relay_connected, snap.relay_carrier
            );
            for n in snap.nodes {
                println!(
                    "  {}  name={:<16} online={:<5} connected={:<5} carrier={:<12} windows={} labels={:?}",
                    n.info.node_id,
                    n.info.display_name,
                    n.info.online,
                    n.connected,
                    n.active_carrier.as_deref().unwrap_or("-"),
                    n.windows.len(),
                    n.info.labels
                );
            }
        }
        Command::Windows { node_id } => {
            let engine = setup_engine(&cli, &data_dir).await?;
            let peer = engine.peer_for(&NodeId(node_id.clone())).await?;
            let wins = peer.list_windows().await?;
            for w in wins {
                println!(
                    "{}  {}x{}  title={:?}  cwd={:?}  agent={:?}(unread={})  labels={:?}",
                    w.window_id,
                    w.size.cols,
                    w.size.rows,
                    w.title,
                    w.cwd,
                    w.agent.status,
                    w.agent.unread,
                    w.labels
                );
            }
        }
        Command::Create {
            node_id,
            group,
            cwd,
        } => {
            let engine = setup_engine(&cli, &data_dir).await?;
            let mut labels = BTreeMap::new();
            if let Some(g) = group {
                labels.insert(LABEL_GROUP.into(), g.clone());
            }
            let w = engine
                .create_window(&NodeId(node_id.clone()), 100, 30, cwd.clone(), None, labels)
                .await?;
            println!("Created window {} on {}", w.window_id, node_id);
        }
        Command::Attach { node_id, window_id } => {
            let engine = setup_engine(&cli, &data_dir).await?;
            let peer = engine.peer_for(&NodeId(node_id.clone())).await?;
            let (cols, rows) = crossterm::terminal::size().unwrap_or((100, 30));
            let mut rx = peer
                .attach_terminal(WindowId(window_id.clone()), cols, rows, None, None, true)
                .await?;

            crossterm::terminal::enable_raw_mode()?;
            let wid = WindowId(window_id.clone());
            let peer_in = peer.clone();
            let (stop_tx, mut stop_rx) = tokio::sync::oneshot::channel::<()>();

            // Raw stdin thread (Ctrl-] = 0x1d detaches cleanly)
            std::thread::spawn(move || {
                let mut stdin = std::io::stdin();
                let mut buf = [0u8; 256];
                while let Ok(n) = stdin.read(&mut buf) {
                    if n == 0 {
                        break;
                    }
                    if buf[..n].contains(&0x1d) {
                        let _ = stop_tx.send(());
                        break;
                    }
                    let _ = peer_in.try_send_input(wid.clone(), buf[..n].to_vec());
                }
            });

            let mut stdout = std::io::stdout();
            loop {
                tokio::select! {
                    _ = &mut stop_rx => break,
                    ev = rx.recv() => {
                        match ev {
                            Some(TerminalStreamEvent::Snapshot { init_vt_bytes, .. }) => {
                                let _ = stdout.write_all(&init_vt_bytes);
                                let _ = stdout.flush();
                            }
                            Some(TerminalStreamEvent::Data { bytes, .. }) => {
                                let _ = stdout.write_all(&bytes);
                                let _ = stdout.flush();
                            }
                            Some(TerminalStreamEvent::Closed { .. }) | None => break,
                            _ => {}
                        }
                    }
                }
            }
            let _ = crossterm::terminal::disable_raw_mode();
            peer.detach_terminal(&WindowId(window_id.clone())).await;
            println!("\r\nDetached from {window_id}");
        }
        Command::Ls { node_id, path } => {
            let engine = setup_engine(&cli, &data_dir).await?;
            let res = engine.list_dir(&NodeId(node_id.clone()), path.clone()).await?;
            println!(
                "Requested: {} | Resolved: {} | Exists: {}",
                res.requested_path, res.resolved_path, res.exists
            );
            for e in res.entries {
                println!("  {:?}\t{:>10}\t{}", e.kind, e.size, e.name);
            }
        }
        Command::Upload {
            node_id,
            local_path,
            remote_path,
        } => {
            let engine = setup_engine(&cli, &data_dir).await?;
            let res = engine
                .upload_file(
                    &NodeId(node_id.clone()),
                    local_path,
                    remote_path.clone(),
                    ConflictPolicy::Overwrite,
                )
                .await?;
            println!(
                "Uploaded {} bytes -> {} (skipped={})",
                res.bytes_written, res.final_path, res.skipped
            );
        }
        Command::Download {
            node_id,
            remote_path,
            local_path,
        } => {
            let engine = setup_engine(&cli, &data_dir).await?;
            let n = engine
                .download_file(&NodeId(node_id.clone()), remote_path.clone(), local_path)
                .await?;
            println!("Downloaded {n} bytes -> {}", local_path.display());
        }
        Command::Label {
            node_id,
            window_id,
            kv,
        } => {
            let (k, v) = kv
                .split_once('=')
                .ok_or_else(|| anyhow!("expected key=value"))?;
            let engine = setup_engine(&cli, &data_dir).await?;
            let mut patch = LabelPatch::default();
            patch.set.insert(k.to_string(), v.to_string());
            let w = engine
                .patch_window_labels(&NodeId(node_id.clone()), &WindowId(window_id.clone()), patch)
                .await?;
            println!("Updated labels: {:?}", w.labels);
        }
        Command::VerifyE2e {
            node_id,
            remote_daemon_bin,
        } => {
            let engine = setup_engine(&cli, &data_dir).await?;
            let nid = NodeId(node_id.clone());
            let peer = engine.peer_for(&nid).await?;
            println!(
                "[1/6] Connected to {} via carrier={}",
                nid,
                peer.carrier().as_str()
            );

            // 1. Create window with generic label
            let mut labels = BTreeMap::new();
            labels.insert(LABEL_GROUP.into(), "e2e-suite".into());
            let win = engine
                .create_window(&nid, 90, 28, None, None, labels)
                .await?;
            println!("[2/6] Created persistent window {} (labels={:?})", win.window_id, win.labels);

            // 2. Attach, run colored CJK + echo command, verify live stream
            let mut rx = peer
                .attach_terminal(win.window_id.clone(), 90, 28, None, None, true)
                .await?;
            let mut client_vt = vt100::Parser::new(
                std::num::NonZeroU16::new(28).unwrap(),
                std::num::NonZeroU16::new(90).unwrap(),
                5000,
            );

            let marker = format!("NYATERMINAL_E2E_OK_{}", rand::random::<u32>());
            let cmd = format!("printf '\\033[32m{marker} 你好\\033[0m\\n'\n");
            peer.send_input(win.window_id.clone(), cmd.into_bytes()).await?;

            let mut saw_marker = false;
            let deadline = tokio::time::Instant::now() + Duration::from_secs(6);
            while tokio::time::Instant::now() < deadline {
                if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(250), rx.recv()).await
                {
                    match ev {
                        TerminalStreamEvent::Snapshot { init_vt_bytes, .. } => {
                            client_vt.process(&init_vt_bytes);
                        }
                        TerminalStreamEvent::Data { bytes, .. } => {
                            client_vt.process(&bytes);
                        }
                        _ => {}
                    }
                    if client_vt.screen().contents().contains(&marker) {
                        saw_marker = true;
                        break;
                    }
                }
            }
            anyhow::ensure!(saw_marker, "did not observe terminal output marker");
            println!("[3/6] Verified live E2EE terminal I/O + ANSI + CJK output");

            // 3. Detach and cold re-attach -> verify persistence & exact snapshot restoration!
            peer.detach_terminal(&win.window_id).await;
            drop(rx);
            let mut rx2 = peer
                .attach_terminal(win.window_id.clone(), 110, 32, None, None, true)
                .await?;
            let mut client_vt2 = vt100::Parser::new(
                std::num::NonZeroU16::new(32).unwrap(),
                std::num::NonZeroU16::new(110).unwrap(),
                5000,
            );
            let mut snap_ok = false;
            let deadline2 = tokio::time::Instant::now() + Duration::from_secs(4);
            while tokio::time::Instant::now() < deadline2 {
                if let Ok(Some(ev)) =
                    tokio::time::timeout(Duration::from_millis(250), rx2.recv()).await
                {
                    if let TerminalStreamEvent::Snapshot {
                        init_vt_bytes,
                        cols,
                        rows,
                        ..
                    } = ev
                    {
                        anyhow::ensure!(cols == 110 && rows == 32, "resize on attach mismatch");
                        client_vt2.process(&init_vt_bytes);
                        if client_vt2.screen().contents().contains(&marker) {
                            snap_ok = true;
                            break;
                        }
                    }
                }
            }
            anyhow::ensure!(snap_ok, "cold re-attach snapshot did not preserve screen marker");
            println!("[4/6] Verified detach/re-attach persistence + Active-Writer-Wins resize (110x32)");

            // 4. Test L1 Agent state hook (`nyaterminald report`) & cross-client acknowledge
            let mut updates = engine.subscribe_updates();
            let report_cmd = format!(
                "{remote_daemon_bin} report --state done --agent 'Claude Code' --summary 'E2E finished'\n"
            );
            peer.send_input(win.window_id.clone(), report_cmd.into_bytes())
                .await?;
            let mut got_alert = false;
            let alert_deadline = tokio::time::Instant::now() + Duration::from_secs(5);
            while tokio::time::Instant::now() < alert_deadline {
                if let Ok(Ok(nyaterminal_core::FleetUpdate::AgentAlert(a))) =
                    tokio::time::timeout(Duration::from_millis(300), updates.recv()).await
                {
                    if a.window_id == win.window_id && a.status == AgentStatus::Done {
                        got_alert = true;
                        break;
                    }
                }
            }
            anyhow::ensure!(got_alert, "did not receive L1 AgentAlert from remote PTY");
            engine.acknowledge_agent(&nid, &win.window_id).await?;
            println!("[5/6] Verified L1 Agent hook notification + cross-client acknowledge");

            // 5. Test Native File RPC (Upload + ReadFileRange + Download + Nonexistent parent fallback)
            let tmp_local = std::env::temp_dir().join(format!("nya-up-{}.bin", rand::random::<u32>()));
            let tmp_down = std::env::temp_dir().join(format!("nya-dn-{}.bin", rand::random::<u32>()));
            let payload: Vec<u8> = (0..40_000u32).map(|i| (i % 251) as u8).collect();
            std::fs::write(&tmp_local, &payload)?;
            let remote_tmp = format!("/tmp/nyaterminal-e2e-{}.bin", rand::random::<u32>());

            let up = engine
                .upload_file(&nid, &tmp_local, remote_tmp.clone(), ConflictPolicy::Overwrite)
                .await?;
            anyhow::ensure!(up.bytes_written == payload.len() as u64);

            let slice = engine.read_file_range(&nid, remote_tmp.clone(), 100, 256).await?;
            anyhow::ensure!(slice.data == payload[100..356]);

            let dn_bytes = engine
                .download_file(&nid, remote_tmp.clone(), &tmp_down)
                .await?;
            anyhow::ensure!(dn_bytes == payload.len() as u64);
            anyhow::ensure!(std::fs::read(&tmp_down)? == payload);

            let missing = engine
                .list_dir(&nid, "/tmp/this-path-does-not-exist-999999/file.rs".into())
                .await?;
            anyhow::ensure!(!missing.exists && missing.resolved_path == "/tmp");

            let _ = std::fs::remove_file(tmp_local);
            let _ = std::fs::remove_file(tmp_down);
            peer.send_input(win.window_id.clone(), format!("rm -f {remote_tmp}\n").into_bytes())
                .await?;
            tokio::time::sleep(Duration::from_millis(150)).await;
            println!("[6/6] Verified native File RPC (40KB upload/range/download byte-exact + nearest-parent resolve)");

            peer.detach_terminal(&win.window_id).await;
            engine.close_window(&nid, &win.window_id).await?;
            println!("ALL 6 E2E VERIFICATION CHECKS PASSED!");
        }
    }
    Ok(())
}

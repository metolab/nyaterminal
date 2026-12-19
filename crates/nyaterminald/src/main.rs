use anyhow::Result;
use clap::{Parser, Subcommand};
use nyaterminal_crypto::NodeIdentity;
use nyaterminal_proto::{
    decode_wire, encode_wire, AgentStatus, Capabilities, LocalIpcRequest, LocalIpcResponse,
    Platform, TokenEnrollRequest, TokenEnrollResponse, WindowId, APP_VERSION, ENV_LOCAL_SOCK,
    ENV_WINDOW_ID,
};
use nyaterminal_transport::{read_length_prefixed, write_length_prefixed};
use nyaterminald::daemon::{
    default_config_dir, default_listen_addr, default_port, default_socket_path, start_daemon,
    DaemonOptions, DaemonStoredConfig, UNIX_MAGIC_IPC,
};
use nyaterminald::UpgradeHandoffState;
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::{Duration, Instant};
use tokio::io::AsyncWriteExt;
use tokio::net::UnixStream;
use tracing::{info, warn};

#[derive(Parser)]
#[command(
    name = "nyaterminald",
    version,
    about = "NyaTerminal persistent terminal daemon (zero-downtime upgrade, file RPC, agent detection, LAN+WSS E2EE)"
)]
struct Cli {
    #[arg(long, global = true)]
    config_dir: Option<PathBuf>,

    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Start the persistent terminal daemon.
    Serve {
        #[arg(long)]
        listen: Option<SocketAddr>,
        #[arg(long)]
        socket: Option<PathBuf>,
        #[arg(long)]
        relay: Option<String>,
        #[arg(long, default_value_t = false)]
        insecure: bool,
        /// Detach into the background (`setsid`), write logs to `--log-file`, and wait until ready.
        /// Idempotent: exits 0 cleanly if `nyaterminald` is already running.
        #[arg(short = 'd', long, default_value_t = false)]
        daemon: bool,
        /// Run a lightweight supervisor that restarts `nyaterminald` on unexpected crashes.
        /// Compatible with zero-downtime `upgrade` (`execv`) and graceful `stop`.
        #[arg(long, default_value_t = false)]
        supervise: bool,
        /// Log file path used with `--daemon` (defaults to `<config_dir>/nyaterminald.log`).
        #[arg(long)]
        log_file: Option<PathBuf>,
        /// Internal flag used during zero-downtime `execv` hot upgrade handoff.
        #[arg(long, hide = true)]
        restore_state: Option<PathBuf>,
    },
    /// Gracefully stop the locally running `nyaterminald` daemon (and its supervisor, if any).
    Stop {
        #[arg(long)]
        socket: Option<PathBuf>,
    },
    /// Authorize this host into a `nyaterminal-relay` trust mesh using a server-issued join token.
    Join {
        relay_url: String,
        /// Pre-authorized join token issued by `nyaterminal-relay` (falls back to NYATERMINAL_JOIN_TOKEN).
        #[arg(long)]
        token: Option<String>,
        #[arg(long)]
        name: Option<String>,
        #[arg(long, default_value_t = false)]
        insecure: bool,
    },
    /// Trigger zero-downtime in-place upgrade of a running `nyaterminald` without interrupting PTYs.
    Upgrade {
        /// Optional path to a replacement `nyaterminald` binary (defaults to re-execing current binary path).
        #[arg(long)]
        binary: Option<PathBuf>,
        #[arg(long)]
        socket: Option<PathBuf>,
    },
    /// Report explicit AI agent state for the current managed terminal window (L1 hook).
    Report {
        #[arg(long)]
        state: String,
        #[arg(long)]
        agent: Option<String>,
        #[arg(long)]
        summary: Option<String>,
        #[arg(long)]
        window_id: Option<String>,
        #[arg(long)]
        socket: Option<PathBuf>,
    },
    /// Query status from the locally running `nyaterminald` daemon.
    Status {
        #[arg(long)]
        socket: Option<PathBuf>,
    },
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "nyaterminald=info,nyaterminal_transport=info".into()),
        )
        .init();

    let cli = Cli::parse();
    let cfg_dir = cli.config_dir.unwrap_or_else(default_config_dir);
    let identity_path = cfg_dir.join("identity.json");
    let config_path = cfg_dir.join("nyaterminald.json");

    match cli.command {
        Command::Serve {
            listen,
            socket,
            relay,
            insecure,
            daemon,
            supervise,
            log_file,
            restore_state,
        } => {
            if daemon {
                let effective_sock = socket
                    .clone()
                    .unwrap_or_else(|| default_socket_path(&cfg_dir));
                let effective_log = log_file
                    .clone()
                    .unwrap_or_else(|| cfg_dir.join("nyaterminald.log"));
                return spawn_detached_daemon(
                    &cfg_dir,
                    &effective_sock,
                    &effective_log,
                    listen,
                    socket.as_ref(),
                    relay.as_deref(),
                    insecure,
                    supervise,
                )
                .await;
            }

            if supervise && restore_state.is_none() {
                let effective_sock = socket
                    .clone()
                    .unwrap_or_else(|| default_socket_path(&cfg_dir));
                return run_supervisor(
                    &cfg_dir,
                    &effective_sock,
                    listen,
                    socket.as_ref(),
                    relay.as_deref(),
                    insecure,
                )
                .await;
            }

            let identity = NodeIdentity::load_or_create(&identity_path)?;
            let stored = DaemonStoredConfig::load(&config_path);

            let restored = match restore_state {
                Some(path) => Some(UpgradeHandoffState::load_and_remove(&path)?),
                None => None,
            };

            let listen_addr = listen
                .or_else(|| restored.as_ref().and_then(|s| s.listen_addr.parse().ok()))
                .unwrap_or_else(|| {
                    default_listen_addr(stored.listen_port.unwrap_or(default_port()))
                });
            let socket_path = socket
                .or_else(|| restored.as_ref().map(|s| PathBuf::from(&s.socket_path)))
                .unwrap_or_else(|| default_socket_path(&cfg_dir));
            let relay_url = relay
                .or(stored.relay_url)
                .or_else(|| restored.as_ref().and_then(|s| s.relay_url.clone()));
            let insecure_tls = insecure
                || restored
                    .as_ref()
                    .map(|s| s.insecure_skip_tls_verify)
                    .unwrap_or(false)
                || stored.insecure_skip_tls_verify;
            let generation = restored.as_ref().map(|s| s.generation).unwrap_or(1);

            let mut running = start_daemon(DaemonOptions {
                identity,
                config_dir: cfg_dir,
                listen_addr,
                socket_path,
                relay_url,
                insecure_skip_tls_verify: insecure_tls,
                generation,
                restore_state: restored,
                extra_trusted_peers: Vec::new(),
            })
            .await?;

            info!(
                "nyaterminald ready (node_id={}, pid={}, gen={})",
                running.node_id,
                std::process::id(),
                running.generation
            );

            #[cfg(unix)]
            let mut sigusr2 =
                tokio::signal::unix::signal(tokio::signal::unix::SignalKind::user_defined2())?;
            #[cfg(unix)]
            let mut sigterm =
                tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;

            enum ExitReason {
                Shutdown,
                Upgrade(Option<PathBuf>),
            }

            let reason = tokio::select! {
                _ = tokio::signal::ctrl_c() => ExitReason::Shutdown,
                _ = async {
                    #[cfg(unix)]
                    { sigterm.recv().await; }
                    #[cfg(not(unix))]
                    { std::future::pending::<()>().await; }
                } => ExitReason::Shutdown,
                Some(()) = running.shutdown_rx.recv() => ExitReason::Shutdown,
                Some(req) = running.upgrade_rx.recv() => ExitReason::Upgrade(req.binary_path),
                _ = async {
                    #[cfg(unix)]
                    { sigusr2.recv().await; }
                    #[cfg(not(unix))]
                    { std::future::pending::<()>().await; }
                } => ExitReason::Upgrade(None),
            };

            match reason {
                ExitReason::Shutdown => {
                    info!("shutting down nyaterminald");
                    running.shutdown();
                }
                ExitReason::Upgrade(bin) => {
                    running.execute_hot_upgrade(bin).await?;
                }
            }
        }
        Command::Stop { socket } => {
            let sock = socket.unwrap_or_else(|| default_socket_path(&cfg_dir));
            match send_ipc(&sock, &LocalIpcRequest::Shutdown).await {
                Ok(LocalIpcResponse::Ok) => {
                    for _ in 0..30 {
                        tokio::time::sleep(Duration::from_millis(100)).await;
                        if send_ipc(&sock, &LocalIpcRequest::Status).await.is_err() {
                            println!("nyaterminald stopped.");
                            return Ok(());
                        }
                    }
                    anyhow::bail!("timed out waiting for nyaterminald to shut down");
                }
                Ok(LocalIpcResponse::Error(e)) => anyhow::bail!(e),
                Ok(_) => println!("nyaterminald stopped."),
                Err(_) => println!("nyaterminald is not running."),
            }
        }
        Command::Upgrade { binary, socket } => {
            let sock = socket
                .or_else(|| std::env::var(ENV_LOCAL_SOCK).ok().map(PathBuf::from))
                .unwrap_or_else(|| default_socket_path(&cfg_dir));
            let bin_str = match binary {
                Some(p) => Some(std::fs::canonicalize(&p)?.to_string_lossy().to_string()),
                None => None,
            };
            let before = send_ipc(&sock, &LocalIpcRequest::Status).await?;
            let before_gen = match before {
                LocalIpcResponse::Status { generation, .. } => generation,
                _ => 0,
            };
            let resp = send_ipc(
                &sock,
                &LocalIpcRequest::Upgrade {
                    binary_path: bin_str,
                },
            )
            .await?;
            match resp {
                LocalIpcResponse::Ok => {}
                LocalIpcResponse::Error(e) => anyhow::bail!(e),
                _ => {}
            }
            // Wait for upgraded daemon to come back online on the same socket.
            for _ in 0..40 {
                tokio::time::sleep(Duration::from_millis(100)).await;
                if let Ok(LocalIpcResponse::Status {
                    pid,
                    generation,
                    window_count,
                    ..
                }) = send_ipc(&sock, &LocalIpcRequest::Status).await
                {
                    if generation > before_gen {
                        println!(
                            "Hot upgrade succeeded (pid={pid}, generation {before_gen} -> {generation}, live_windows={window_count})"
                        );
                        return Ok(());
                    }
                }
            }
            anyhow::bail!("timed out waiting for upgraded nyaterminald to come back online");
        }
        Command::Join {
            relay_url,
            token,
            name,
            insecure,
        } => {
            let join_token = token
                .or_else(|| std::env::var("NYATERMINAL_JOIN_TOKEN").ok())
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .ok_or_else(|| {
                    anyhow::anyhow!(
                        "missing join token: pass --token <TOKEN> or set NYATERMINAL_JOIN_TOKEN (generate one via the Relay install script UI)"
                    )
                })?;

            let identity = NodeIdentity::load_or_create(&identity_path)?;
            let display_name = name.unwrap_or_else(default_hostname);
            let client = reqwest::Client::builder()
                .danger_accept_invalid_certs(insecure)
                .timeout(Duration::from_secs(20))
                .build()?;

            let base = relay_url.trim_end_matches('/');
            let req = TokenEnrollRequest {
                token: join_token,
                node_id: identity.node_id().clone(),
                display_name: display_name.clone(),
                ed25519_pubkey_hex: hex::encode(identity.ed25519_pubkey()),
                x25519_pubkey_hex: hex::encode(identity.x25519_pubkey()),
                platform: Platform::current(),
                capabilities: Capabilities {
                    host: true,
                    client: false,
                },
                version: Some(APP_VERSION.to_string()),
            };

            let http_resp = client
                .post(format!("{base}/api/enroll/token"))
                .json(&req)
                .send()
                .await?;
            let status = http_resp.status();
            if !status.is_success() {
                let text = http_resp.text().await.unwrap_or_default();
                let msg = serde_json::from_str::<serde_json::Value>(&text)
                    .ok()
                    .and_then(|v| v.get("error").and_then(|e| e.as_str()).map(String::from))
                    .unwrap_or_else(|| {
                        if text.is_empty() {
                            format!("HTTP {status}")
                        } else {
                            text
                        }
                    });
                anyhow::bail!("relay authorization failed ({status}): {msg}");
            }

            let resp: TokenEnrollResponse = http_resp.json().await?;
            if !resp.approved {
                anyhow::bail!("relay did not approve host enrollment");
            }

            let mut stored = DaemonStoredConfig::load(&config_path);
            stored.relay_url = Some(base.to_string());
            stored.insecure_skip_tls_verify = insecure;
            stored.display_name = Some(resp.node.display_name.clone());
            stored.save(&config_path)?;

            println!("============================================================");
            println!(" Authorized with relay: {}", base);
            println!(" Node ID:               {}", identity.node_id());
            println!(" Display Name:          {}", resp.node.display_name);
            println!(" Key Fingerprint:       {}", identity.fingerprint());
            println!(" Daemon Version:        v{}", APP_VERSION);
            println!(" Config Saved:          {}", config_path.display());
            println!("============================================================");
        }
        Command::Report {
            state,
            agent,
            summary,
            window_id,
            socket,
        } => {
            let wid = window_id
                .or_else(|| std::env::var(ENV_WINDOW_ID).ok())
                .ok_or_else(|| {
                    anyhow::anyhow!("missing --window-id and {ENV_WINDOW_ID} is not set")
                })?;
            let sock = socket
                .or_else(|| std::env::var(ENV_LOCAL_SOCK).ok().map(PathBuf::from))
                .unwrap_or_else(|| default_socket_path(&cfg_dir));

            let status = match state.to_lowercase().as_str() {
                "idle" => AgentStatus::Idle,
                "working" => AgentStatus::Working,
                "waiting" | "blocked" => AgentStatus::Waiting,
                "done" | "finished" => AgentStatus::Done,
                "error" | "failed" => AgentStatus::Error,
                other => {
                    anyhow::bail!(
                        "unknown state '{other}'; expected idle|working|waiting|done|error"
                    )
                }
            };

            let resp = send_ipc(
                &sock,
                &LocalIpcRequest::ReportAgent {
                    window_id: WindowId(wid),
                    status,
                    agent_name: agent,
                    summary,
                },
            )
            .await?;
            match resp {
                LocalIpcResponse::Ok => {}
                LocalIpcResponse::Error(e) => anyhow::bail!(e),
                _ => {}
            }
        }
        Command::Status { socket } => {
            let sock = socket.unwrap_or_else(|| default_socket_path(&cfg_dir));
            let resp = send_ipc(&sock, &LocalIpcRequest::Status).await?;
            match resp {
                LocalIpcResponse::Status {
                    node_id,
                    pid,
                    generation,
                    version,
                    window_count,
                    lan_endpoints,
                    relay_connected,
                    relay_carrier,
                } => {
                    println!("Node ID:         {node_id}");
                    println!("PID / Gen:       {pid} (generation {generation}, v{version})");
                    println!("Windows:         {window_count}");
                    println!("LAN Endpoints:   {lan_endpoints:?}");
                    println!("Relay Connected: {relay_connected}");
                    if let Some(c) = relay_carrier {
                        println!("Relay Carrier:   {c}");
                    }
                }
                LocalIpcResponse::Error(e) => anyhow::bail!(e),
                _ => {}
            }
        }
    }

    Ok(())
}

async fn send_ipc(sock: &PathBuf, req: &LocalIpcRequest) -> Result<LocalIpcResponse> {
    let mut stream = UnixStream::connect(sock).await?;
    stream.write_all(&[UNIX_MAGIC_IPC]).await?;
    let bytes = encode_wire(req)?;
    write_length_prefixed(&mut stream, &bytes).await?;
    let resp_bytes = read_length_prefixed(&mut stream).await?;
    Ok(decode_wire(&resp_bytes)?)
}

fn resolve_stable_exe_path() -> Result<PathBuf> {
    let cur = std::env::current_exe()?;
    let s = cur.to_string_lossy();
    if let Some(stripped) = s.strip_suffix(" (deleted)") {
        return Ok(PathBuf::from(stripped));
    }
    Ok(cur)
}

fn build_serve_child_args(
    cfg_dir: &Path,
    listen: Option<SocketAddr>,
    socket: Option<&PathBuf>,
    relay: Option<&str>,
    insecure: bool,
    supervise: bool,
) -> Vec<String> {
    let mut args = vec![
        "--config-dir".to_string(),
        cfg_dir.to_string_lossy().to_string(),
        "serve".to_string(),
    ];
    if let Some(addr) = listen {
        args.push("--listen".into());
        args.push(addr.to_string());
    }
    if let Some(sock) = socket {
        args.push("--socket".into());
        args.push(sock.to_string_lossy().to_string());
    }
    if let Some(r) = relay {
        args.push("--relay".into());
        args.push(r.to_string());
    }
    if insecure {
        args.push("--insecure".into());
    }
    if supervise {
        args.push("--supervise".into());
    }
    args
}

fn open_rotated_log_file(log_path: &Path) -> Result<std::fs::File> {
    if let Some(parent) = log_path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    const MAX_LOG_BYTES: u64 = 10 * 1024 * 1024;
    if let Ok(meta) = std::fs::metadata(log_path) {
        if meta.len() >= MAX_LOG_BYTES {
            let backup = PathBuf::from(format!("{}.1", log_path.display()));
            let _ = std::fs::rename(log_path, backup);
        }
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        Ok(std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .mode(0o600)
            .open(log_path)?)
    }
    #[cfg(not(unix))]
    {
        Ok(std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(log_path)?)
    }
}

#[allow(clippy::too_many_arguments)]
async fn spawn_detached_daemon(
    cfg_dir: &Path,
    effective_sock: &PathBuf,
    log_path: &Path,
    listen: Option<SocketAddr>,
    socket: Option<&PathBuf>,
    relay: Option<&str>,
    insecure: bool,
    supervise: bool,
) -> Result<()> {
    // Idempotent check: if already running on target socket, report status and exit 0.
    if let Ok(LocalIpcResponse::Status {
        node_id,
        pid,
        generation,
        version,
        ..
    }) = send_ipc(effective_sock, &LocalIpcRequest::Status).await
    {
        println!(
            "nyaterminald is already running (node_id={node_id}, pid={pid}, gen={generation}, v{version})"
        );
        return Ok(());
    }

    let exe = resolve_stable_exe_path()?;
    let log_out = open_rotated_log_file(log_path)?;
    let log_err = log_out.try_clone()?;

    let args = build_serve_child_args(cfg_dir, listen, socket, relay, insecure, supervise);
    let mut cmd = std::process::Command::new(&exe);
    cmd.args(&args)
        .stdin(Stdio::null())
        .stdout(Stdio::from(log_out))
        .stderr(Stdio::from(log_err));

    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        // Detach into a brand-new session without controlling TTY so SSH exit never sends SIGHUP,
        // while keeping SIGHUP=SIG_DFL intact for PTY child shells.
        unsafe {
            cmd.pre_exec(|| {
                if libc::setsid() < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
    }

    let mut child = cmd.spawn()?;
    for _ in 0..50 {
        tokio::time::sleep(Duration::from_millis(100)).await;
        if let Ok(LocalIpcResponse::Status {
            node_id,
            pid,
            generation,
            version,
            ..
        }) = send_ipc(effective_sock, &LocalIpcRequest::Status).await
        {
            println!(
                "nyaterminald started in background (node_id={node_id}, pid={pid}, gen={generation}, v{version}, supervised={supervise}, log={})",
                log_path.display()
            );
            return Ok(());
        }
        if let Some(status) = child.try_wait()? {
            let tail = std::fs::read_to_string(log_path)
                .ok()
                .map(|s| {
                    s.lines()
                        .rev()
                        .take(15)
                        .collect::<Vec<_>>()
                        .into_iter()
                        .rev()
                        .collect::<Vec<_>>()
                        .join("\n")
                })
                .unwrap_or_default();
            anyhow::bail!(
                "nyaterminald exited immediately ({status}); log {}:\n{tail}",
                log_path.display()
            );
        }
    }

    anyhow::bail!(
        "timed out waiting for nyaterminald socket '{}' (see log: {})",
        effective_sock.display(),
        log_path.display()
    )
}

async fn run_supervisor(
    cfg_dir: &Path,
    effective_sock: &PathBuf,
    listen: Option<SocketAddr>,
    socket: Option<&PathBuf>,
    relay: Option<&str>,
    insecure: bool,
) -> Result<()> {
    if send_ipc(effective_sock, &LocalIpcRequest::Status)
        .await
        .is_ok()
    {
        info!("supervisor: nyaterminald is already running on {}; exiting", effective_sock.display());
        return Ok(());
    }

    let exec_path = resolve_stable_exe_path()?;
    let args = build_serve_child_args(cfg_dir, listen, socket, relay, insecure, false);
    let mut backoff_secs: u64 = 2;

    #[cfg(unix)]
    let mut sigterm =
        tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;

    loop {
        let started_at = Instant::now();
        let mut child = tokio::process::Command::new(&exec_path)
            .args(&args)
            .stdin(Stdio::null())
            .spawn()?;
        let child_pid = child.id();
        info!(
            "supervisor (pid={}) spawned nyaterminald (pid={:?})",
            std::process::id(),
            child_pid
        );

        enum SuperEvent {
            Exited(std::io::Result<std::process::ExitStatus>),
            StopSignal,
        }

        let ev = tokio::select! {
            res = child.wait() => SuperEvent::Exited(res),
            _ = tokio::signal::ctrl_c() => SuperEvent::StopSignal,
            _ = async {
                #[cfg(unix)]
                { sigterm.recv().await; }
                #[cfg(not(unix))]
                { std::future::pending::<()>().await; }
            } => SuperEvent::StopSignal,
        };

        match ev {
            SuperEvent::StopSignal => {
                info!("supervisor received stop signal; terminating nyaterminald");
                #[cfg(unix)]
                if let Some(pid) = child_pid {
                    unsafe {
                        libc::kill(pid as libc::pid_t, libc::SIGTERM);
                    }
                }
                let _ = tokio::time::timeout(Duration::from_secs(5), child.wait()).await;
                return Ok(());
            }
            SuperEvent::Exited(Ok(status)) if status.success() => {
                info!("supervisor: nyaterminald exited cleanly; stopping supervisor");
                return Ok(());
            }
            SuperEvent::Exited(res) => {
                if started_at.elapsed() >= Duration::from_secs(30) {
                    backoff_secs = 2;
                }
                warn!(
                    "supervisor: nyaterminald exited unexpectedly ({:?}); restarting in {}s",
                    res, backoff_secs
                );
                tokio::select! {
                    _ = tokio::time::sleep(Duration::from_secs(backoff_secs)) => {}
                    _ = tokio::signal::ctrl_c() => return Ok(()),
                    _ = async {
                        #[cfg(unix)]
                        { sigterm.recv().await; }
                        #[cfg(not(unix))]
                        { std::future::pending::<()>().await; }
                    } => return Ok(()),
                }
                backoff_secs = (backoff_secs * 2).min(30);
            }
        }
    }
}

fn default_hostname() -> String {
    std::env::var("HOSTNAME")
        .or_else(|_| {
            std::process::Command::new("hostname")
                .output()
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        })
        .unwrap_or_else(|_| "nyaterminal-host".into())
}

use anyhow::Result;
use clap::{Parser, Subcommand};
use nyaterminal_crypto::NodeIdentity;
use nyaterminal_proto::{
    current_arch, current_os_name, decode_wire, encode_wire, validate_external_http_url,
    AgentStatus, Capabilities, LocalIpcRequest, LocalIpcResponse, Platform, TokenEnrollRequest,
    TokenEnrollResponse, UpdateChannel, UpdateSource, UpgradeStage, WindowId, ENV_LOCAL_SOCK,
    ENV_WINDOW_ID, PROTOCOL_VERSION,
};
use nyaterminal_transport::{read_length_prefixed, write_length_prefixed};
use nyaterminald::daemon::{
    default_config_dir, default_listen_addr, default_port, default_socket_path, start_daemon,
    DaemonOptions, DaemonStoredConfig, UpgradeRequest, UNIX_MAGIC_IPC,
};
use nyaterminald::self_update::{download_and_install_local_self_update, DAEMON_VERSION};
use nyaterminald::upgrade::{
    exec_replace_with_env, resolve_active_managed_binary, resolve_stable_exe_path,
    try_rollback_exec, SelfCheckReport, ENV_NO_TRAMPOLINE, ENV_ROLLBACK_BINARY,
    ENV_ROLLBACK_RESTORE_DEST,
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
    /// Download, verify, install, and zero-downtime hot-upgrade `nyaterminald` from signed channels.
    SelfUpdate {
        /// Release channel (`stable` or `beta`). Defaults to stored config (`stable`).
        #[arg(long)]
        channel: Option<String>,
        /// Update source (`auto`, `github`, `cnb`, or custom `https://...` mirror URL).
        #[arg(long)]
        source: Option<String>,
        /// Expected version guard (e.g. `0.3.1`); errors if the channel offers a different version.
        #[arg(long)]
        version: Option<String>,
        /// Skip TLS certificate verification (dev / self-signed mirror).
        #[arg(long, default_value_t = false)]
        insecure: bool,
        /// Allow reinstalling the same version or downgrading.
        #[arg(long, default_value_t = false)]
        force: bool,
        /// Check for updates without downloading or installing.
        #[arg(long, default_value_t = false)]
        dry_run: bool,
        #[arg(long)]
        socket: Option<PathBuf>,
    },
    /// Emit machine-readable runtime metadata for upgrade pre-flight validation.
    SelfCheck,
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
    /// Request the active attached NyaTerminal client to prompt opening an HTTP(S) URL.
    Open {
        /// Target HTTP(S) URL to open in the client's local browser after user confirmation.
        url: String,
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
    let explicit_config_dir = cli.config_dir.is_some();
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

            // Cold-start trampoline: if a previous upgrade installed a newer verified binary in
            // `<config_dir>/versions/current` (because system bin dir was read-only), exec into it.
            if restore_state.is_none()
                && std::env::var(ENV_NO_TRAMPOLINE).as_deref() != Ok("1")
            {
                if let Ok(cur_exe) = resolve_stable_exe_path() {
                    if let Some(managed_bin) =
                        resolve_active_managed_binary(&cfg_dir, &cur_exe, DAEMON_VERSION).await
                    {
                        info!(
                            "trampoline: switching cold start -> newer managed binary {}",
                            managed_bin.display()
                        );
                        let mut next_args = vec![managed_bin.to_string_lossy().to_string()];
                        next_args.extend(std::env::args().skip(1));
                        let _ = exec_replace_with_env(
                            &managed_bin,
                            &next_args,
                            &[(ENV_NO_TRAMPOLINE, Some("1"))],
                        );
                    }
                }
            }

            let identity = NodeIdentity::load_or_create(&identity_path)?;
            let stored = DaemonStoredConfig::load(&config_path);

            let rollback_binary = std::env::var_os(ENV_ROLLBACK_BINARY).map(PathBuf::from);
            let rollback_restore_dest =
                std::env::var_os(ENV_ROLLBACK_RESTORE_DEST).map(PathBuf::from);

            let restore_state_path = restore_state.clone();
            let restored = match &restore_state_path {
                Some(path) => match UpgradeHandoffState::load(path) {
                    Ok(state) => Some(state),
                    Err(e) => {
                        warn!(
                            "failed to load upgrade handoff state '{}': {e}",
                            path.display()
                        );
                        if let Some(rb) = &rollback_binary {
                            warn!(
                                "rolling back failed upgrade handoff to '{}'",
                                rb.display()
                            );
                            let _ = try_rollback_exec(
                                rb,
                                rollback_restore_dest.as_deref(),
                                &cfg_dir,
                                path,
                                None,
                            );
                        }
                        return Err(e);
                    }
                },
                None => None,
            };
            let rollback_windows = restored.as_ref().map(|s| s.windows.clone());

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

            let mut running = match start_daemon(DaemonOptions {
                identity,
                config_dir: cfg_dir.clone(),
                listen_addr,
                socket_path,
                relay_url,
                insecure_skip_tls_verify: insecure_tls,
                generation,
                restore_state: restored,
                extra_trusted_peers: Vec::new(),
            })
            .await
            {
                Ok(r) => {
                    // Only remove handoff state file AFTER new daemon has restored PTYs & bound listeners!
                    if let Some(path) = &restore_state_path {
                        let _ = std::fs::remove_file(path);
                    }
                    r
                }
                Err(e) => {
                    if let (Some(rb), Some(sp)) = (&rollback_binary, &restore_state_path) {
                        warn!(
                            "startup failed during hot upgrade restore ({e}); rolling back to '{}'",
                            rb.display()
                        );
                        let _ = try_rollback_exec(
                            rb,
                            rollback_restore_dest.as_deref(),
                            &cfg_dir,
                            sp,
                            rollback_windows.as_deref(),
                        );
                    }
                    return Err(e);
                }
            };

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
                Upgrade(UpgradeRequest),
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
                Some(req) = running.upgrade_rx.recv() => ExitReason::Upgrade(req),
                _ = async {
                    #[cfg(unix)]
                    { sigusr2.recv().await; }
                    #[cfg(not(unix))]
                    { std::future::pending::<()>().await; }
                } => ExitReason::Upgrade(UpgradeRequest::default()),
            };

            match reason {
                ExitReason::Shutdown => {
                    info!("shutting down nyaterminald");
                    running.shutdown();
                }
                ExitReason::Upgrade(req) => {
                    running.execute_hot_upgrade_with_plan(req).await?;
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
            let sock = resolve_ipc_socket(socket, explicit_config_dir, &cfg_dir);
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
        Command::SelfUpdate {
            channel,
            source,
            version,
            insecure,
            force,
            dry_run,
            socket,
        } => {
            let stored = DaemonStoredConfig::load(&config_path);
            let parsed_channel = channel
                .as_deref()
                .map(UpdateChannel::parse_str)
                .transpose()?;
            let parsed_source = source
                .as_deref()
                .map(UpdateSource::parse_str)
                .transpose()?;

            let eff_channel = parsed_channel.unwrap_or(stored.update_channel);
            let eff_source = parsed_source
                .clone()
                .unwrap_or_else(|| stored.update_source.clone());

            let sock = resolve_ipc_socket(socket, explicit_config_dir, &cfg_dir);

            // When daemon is running (and not --dry-run), delegate to the running daemon's unified
            // UpgradeController so pre-flight, atomic replacement, and startup rollback stay in one path.
            if !dry_run {
                if let Ok(LocalIpcResponse::Status {
                    generation: before_gen,
                    version: before_ver,
                    ..
                }) = send_ipc(&sock, &LocalIpcRequest::Status).await
                {
                    let started = match send_ipc(
                        &sock,
                        &LocalIpcRequest::StartSelfUpdate {
                            channel: Some(eff_channel),
                            source: parsed_source,
                            target_version: version.clone(),
                            force,
                        },
                    )
                    .await?
                    {
                        LocalIpcResponse::UpgradeStarted(s) => s,
                        LocalIpcResponse::Error(e) => anyhow::bail!(e),
                        _ => anyhow::bail!("unexpected IPC response starting self-update"),
                    };
                    println!(
                        "Self-update job {} started on running daemon (current v{before_ver}, gen {before_gen})...",
                        started.job_id
                    );

                    let mut last_line = String::new();
                    let mut saw_handoff = false;
                    let deadline = Instant::now() + Duration::from_secs(240);
                    while Instant::now() < deadline {
                        tokio::time::sleep(Duration::from_millis(250)).await;
                        match send_ipc(&sock, &LocalIpcRequest::UpgradeStatus).await {
                            Ok(LocalIpcResponse::UpgradeStatus(Some(prog)))
                                if prog.job_id == started.job_id =>
                            {
                                match prog.stage {
                                    UpgradeStage::Downloading => {
                                        let line = if let Some(tot) = prog.total_bytes.filter(|&t| t > 0) {
                                            let pct = (prog.downloaded_bytes * 100) / tot;
                                            format!(
                                                "Downloading: {}/{} bytes ({pct}%)",
                                                prog.downloaded_bytes, tot
                                            )
                                        } else {
                                            format!("Downloading: {} bytes", prog.downloaded_bytes)
                                        };
                                        if line != last_line {
                                            println!("{line}");
                                            last_line = line;
                                        }
                                    }
                                    UpgradeStage::Handoff => {
                                        println!("Executing zero-downtime hot upgrade (preserving live PTYs)...");
                                        saw_handoff = true;
                                        break;
                                    }
                                    UpgradeStage::Failed => {
                                        let msg = prog
                                            .error
                                            .unwrap_or_else(|| "self-update failed".into());
                                        anyhow::bail!("{msg}");
                                    }
                                    UpgradeStage::Cancelled => {
                                        anyhow::bail!("self-update cancelled");
                                    }
                                    stage => {
                                        let line = format!(
                                            "{:?}: {}",
                                            stage,
                                            prog.message.as_deref().unwrap_or("")
                                        );
                                        if line != last_line {
                                            println!("{line}");
                                            last_line = line;
                                        }
                                    }
                                }
                            }
                            Err(_) => {
                                // Socket briefly closed during `execve` handoff!
                                saw_handoff = true;
                                break;
                            }
                            _ => {}
                        }
                    }

                    if !saw_handoff {
                        anyhow::bail!("timed out waiting for daemon self-update handoff");
                    }

                    for _ in 0..80 {
                        tokio::time::sleep(Duration::from_millis(150)).await;
                        if let Ok(LocalIpcResponse::Status {
                            pid,
                            generation,
                            version: live_ver,
                            window_count,
                            ..
                        }) = send_ipc(&sock, &LocalIpcRequest::Status).await
                        {
                            if generation > before_gen || live_ver != before_ver {
                                println!(
                                    "Self-update complete: v{before_ver} -> v{live_ver} (pid={pid}, gen {before_gen} -> {generation}, live_windows={window_count})"
                                );
                                return Ok(());
                            }
                        }
                    }
                    anyhow::bail!("handoff triggered, but timed out waiting for upgraded daemon to come online");
                }
            }

            // Stopped daemon or --dry-run: perform offline manifest check / binary replacement.
            let installed = download_and_install_local_self_update(
                &cfg_dir,
                eff_channel,
                &eff_source,
                version.as_deref(),
                &stored.trusted_release_pubkeys,
                insecure || stored.insecure_skip_tls_verify,
                force,
                dry_run,
            )
            .await?;

            if let Some((new_ver, _plan)) = installed {
                println!("No running daemon found; binary upgraded in place to v{new_ver}.");
            }
        }
        Command::SelfCheck => {
            let report = SelfCheckReport {
                name: "nyaterminald".into(),
                version: DAEMON_VERSION.into(),
                protocol_version: PROTOCOL_VERSION,
                os: current_os_name().into(),
                arch: current_arch().into(),
            };
            println!("{}", serde_json::to_string(&report)?);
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
                version: Some(DAEMON_VERSION.to_string()),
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
            println!(" Daemon Version:        v{}", DAEMON_VERSION);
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
            let sock = resolve_ipc_socket(socket, explicit_config_dir, &cfg_dir);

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
        Command::Open {
            url,
            window_id,
            socket,
        } => {
            let valid_url =
                validate_external_http_url(&url).map_err(|e| anyhow::anyhow!("{e}"))?;
            let wid = window_id
                .or_else(|| std::env::var(ENV_WINDOW_ID).ok())
                .ok_or_else(|| {
                    anyhow::anyhow!("missing --window-id and {ENV_WINDOW_ID} is not set")
                })?;
            let sock = resolve_ipc_socket(socket, explicit_config_dir, &cfg_dir);

            let resp = send_ipc(
                &sock,
                &LocalIpcRequest::OpenUrl {
                    window_id: WindowId(wid),
                    url: valid_url,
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
        let active_bin = resolve_active_managed_binary(cfg_dir, &exec_path, DAEMON_VERSION)
            .await
            .unwrap_or_else(|| exec_path.clone());
        let started_at = Instant::now();
        let mut child = tokio::process::Command::new(&active_bin)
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

fn resolve_ipc_socket(
    explicit_socket: Option<PathBuf>,
    explicit_config_dir: bool,
    cfg_dir: &Path,
) -> PathBuf {
    if let Some(sock) = explicit_socket {
        return sock;
    }
    if explicit_config_dir {
        return default_socket_path(cfg_dir);
    }
    std::env::var(ENV_LOCAL_SOCK)
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| default_socket_path(cfg_dir))
}

fn default_hostname() -> String {
    if let Ok(h) = std::env::var("HOSTNAME") {
        let trimmed = h.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    #[cfg(unix)]
    {
        let mut buf = [0u8; 256];
        if unsafe { libc::gethostname(buf.as_mut_ptr().cast::<libc::c_char>(), buf.len()) } == 0 {
            let len = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
            if let Ok(name) = std::str::from_utf8(&buf[..len]) {
                let trimmed = name.trim();
                if !trimmed.is_empty() {
                    return trimmed.to_string();
                }
            }
        }
    }
    std::process::Command::new("hostname")
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "nyaterminal-host".into())
}

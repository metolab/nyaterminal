use anyhow::Result;
use chrono::Utc;
use clap::{Parser, Subcommand};
use nyaterminal_crypto::NodeIdentity;
use nyaterminal_proto::{
    AgentStatus, Capabilities, ENV_LOCAL_SOCK, ENV_WINDOW_ID, LocalIpcRequest, LocalIpcResponse,
    PROTOCOL_VERSION, Platform, RollbackNotice, TokenEnrollRequest, TokenEnrollResponse,
    UpdateChannel, UpdateSource, UpgradeStage, WindowId, current_arch, current_os_name,
    decode_wire, encode_wire, validate_external_http_url,
};
use nyaterminal_transport::{read_length_prefixed, sha256_bytes, write_length_prefixed};
use nyaterminald::UpgradeHandoffState;
use nyaterminald::daemon::{
    AlreadyRunningError, DaemonOptions, DaemonStoredConfig, UNIX_MAGIC_IPC, UpgradeRequest,
    default_config_dir, default_listen_addr, default_port, default_socket_path, start_daemon,
};
use nyaterminald::self_update::{DAEMON_VERSION, download_and_install_local_self_update};
use nyaterminald::session_store::{default_sessions_path, remove_session_file};
use nyaterminald::upgrade::{
    ENV_NO_TRAMPOLINE, ENV_ROLLBACK_BINARY, ENV_ROLLBACK_RESTORE_DEST, ENV_ROLLED_BACK_FROM,
    ENV_ROLLED_BACK_REASON, SelfCheckReport, exec_replace_with_env, resolve_active_managed_binary,
    resolve_stable_exe_path, try_rollback_exec,
};
use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::{Duration, Instant};
use tokio::io::AsyncWriteExt;
use tokio::net::UnixStream;
use tracing::{info, warn};

const EXIT_ALREADY_RUNNING: i32 = 75;
const IPC_CLIENT_TIMEOUT: Duration = Duration::from_secs(15);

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
        /// Log file path used with `--daemon` / `--supervise` (defaults to `<config_dir>/nyaterminald.log`).
        #[arg(long)]
        log_file: Option<PathBuf>,
        /// Skip restoring persisted cold-restart sessions from `<config_dir>/sessions.json` on this startup.
        #[arg(long, default_value_t = false)]
        no_restore: bool,
        /// Internal flag used during zero-downtime `execv` hot upgrade handoff.
        #[arg(long, hide = true)]
        restore_state: Option<PathBuf>,
    },
    /// Gracefully stop the locally running `nyaterminald` daemon (and its supervisor, if any).
    Stop {
        #[arg(long)]
        socket: Option<PathBuf>,
        /// Also delete `<config_dir>/sessions.json` so the next cold start begins with 0 windows.
        #[arg(long, default_value_t = false)]
        clear_sessions: bool,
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
        /// Expected version guard (e.g. `0.4.0`); errors if the channel offers a different version.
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
            no_restore,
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
                    no_restore,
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
                    log_file.as_deref(),
                    listen,
                    socket.as_ref(),
                    relay.as_deref(),
                    insecure,
                    no_restore,
                )
                .await;
            }

            // Cold-start trampoline: if a previous upgrade installed a newer verified binary in
            // `<config_dir>/versions/current` (because system bin dir was read-only), exec into it.
            if restore_state.is_none()
                && std::env::var(ENV_NO_TRAMPOLINE).as_deref() != Ok("1")
                && let Ok(cur_exe) = resolve_stable_exe_path()
                && let Some(managed_bin) =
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
                    &[
                        (ENV_NO_TRAMPOLINE, Some("1")),
                        (ENV_ROLLED_BACK_FROM, None),
                        (ENV_ROLLED_BACK_REASON, None),
                    ],
                );
            }

            let last_rollback = read_rollback_notice_from_env();
            if let Some(ref notice) = last_rollback {
                warn!(
                    failed_version = ?notice.failed_version,
                    reason = %notice.reason,
                    "nyaterminald recovered via automatic startup rollback"
                );
            }

            let identity = match NodeIdentity::load_or_create(&identity_path) {
                Ok(id) => id,
                Err(e) => {
                    if let Some(path) = &restore_state {
                        let _ = std::fs::remove_file(path);
                    }
                    return Err(e.into());
                }
            };
            let stored = DaemonStoredConfig::load(&config_path);

            let rollback_binary = std::env::var_os(ENV_ROLLBACK_BINARY).map(PathBuf::from);
            let rollback_restore_dest =
                std::env::var_os(ENV_ROLLBACK_RESTORE_DEST).map(PathBuf::from);

            let restore_state_path = restore_state.clone();
            let restored = match &restore_state_path {
                Some(path) => match UpgradeHandoffState::load(path) {
                    Ok(state) => Some(state),
                    Err(e) => {
                        let reason = format!("handoff load failed: {e}");
                        warn!(
                            "failed to load upgrade handoff state '{}': {e}",
                            path.display()
                        );
                        if let Some(rb) = &rollback_binary {
                            warn!("rolling back failed upgrade handoff to '{}'", rb.display());
                            let _ = try_rollback_exec(
                                rb,
                                rollback_restore_dest.as_deref(),
                                &cfg_dir,
                                path,
                                None,
                                DAEMON_VERSION,
                                &reason,
                            );
                        }
                        // Only reached if rollback wasn't configured or `try_rollback_exec` failed:
                        // unlink handoff file so per-window OSC 7577 tokens do not linger on disk.
                        let _ = std::fs::remove_file(path);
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
            // On restore, preserve the live daemon's active `relay_url` before falling back to
            // stored config (only explicit CLI `--relay` overrides it).
            let relay_url = relay
                .or_else(|| restored.as_ref().and_then(|s| s.relay_url.clone()))
                .or(stored.relay_url);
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
                restore_sessions: !no_restore,
                last_rollback,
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
                    if e.downcast_ref::<AlreadyRunningError>().is_some()
                        && restore_state_path.is_none()
                    {
                        warn!("{e}");
                        std::process::exit(EXIT_ALREADY_RUNNING);
                    }
                    if let (Some(rb), Some(sp)) = (&rollback_binary, &restore_state_path) {
                        let reason = format!("startup restore failed: {e}");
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
                            DAEMON_VERSION,
                            &reason,
                        );
                    }
                    // Unconditionally clean up handoff file (may contain OSC 7577 tokens) whenever
                    // we are returning an error rather than replacing the process via rollback.
                    if let Some(path) = &restore_state_path {
                        let _ = std::fs::remove_file(path);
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
                    let clear = running.should_clear_sessions_on_shutdown();
                    info!("shutting down nyaterminald (clear_sessions={clear})");
                    running.shutdown_gracefully(clear).await;
                }
                ExitReason::Upgrade(req) => {
                    running.execute_hot_upgrade_with_plan(req).await?;
                }
            }
        }
        Command::Stop {
            socket,
            clear_sessions,
        } => {
            let sock = socket.unwrap_or_else(|| default_socket_path(&cfg_dir));
            let sessions_path = default_sessions_path(&cfg_dir);

            let mut used_legacy_shutdown = false;
            let stop_resp = if clear_sessions {
                match send_ipc(&sock, &LocalIpcRequest::ShutdownAndClear).await {
                    Ok(LocalIpcResponse::Error(e)) if is_ipc_codec_compat_error(&e) => {
                        used_legacy_shutdown = true;
                        send_ipc(&sock, &LocalIpcRequest::Shutdown).await
                    }
                    other => other,
                }
            } else {
                send_ipc(&sock, &LocalIpcRequest::Shutdown).await
            };

            match stop_resp {
                Ok(LocalIpcResponse::Ok) => {
                    for _ in 0..50 {
                        tokio::time::sleep(Duration::from_millis(100)).await;
                        let ipc_down = send_ipc(&sock, &LocalIpcRequest::Status).await.is_err();
                        let sock_gone = !sock.exists();
                        let lock_free = is_socket_lock_free(&sock);
                        if ipc_down && sock_gone && lock_free {
                            if clear_sessions && used_legacy_shutdown {
                                let _ = remove_session_file(&sessions_path);
                            }
                            if clear_sessions {
                                println!("nyaterminald stopped (persisted sessions cleared).");
                            } else {
                                println!("nyaterminald stopped.");
                            }
                            return Ok(());
                        }
                    }
                    anyhow::bail!("timed out waiting for nyaterminald to shut down");
                }
                Ok(LocalIpcResponse::Error(e)) => anyhow::bail!(e),
                Ok(_) => {
                    if clear_sessions {
                        let _ = remove_session_file(&sessions_path);
                    }
                    println!("nyaterminald stopped.");
                }
                Err(_) => {
                    if clear_sessions {
                        remove_session_file(&sessions_path)?;
                        println!("nyaterminald is not running (persisted sessions cleared).");
                    } else {
                        println!("nyaterminald is not running.");
                    }
                }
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
            for _ in 0..40 {
                tokio::time::sleep(Duration::from_millis(100)).await;
                if let Ok(LocalIpcResponse::Status {
                    pid,
                    generation,
                    window_count,
                    ..
                }) = send_ipc(&sock, &LocalIpcRequest::Status).await
                    && generation > before_gen
                {
                    println!(
                        "Hot upgrade succeeded (pid={pid}, generation {before_gen} -> {generation}, live_windows={window_count})"
                    );
                    return Ok(());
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
            let parsed_source = source.as_deref().map(UpdateSource::parse_str).transpose()?;

            let eff_channel = parsed_channel.unwrap_or(stored.update_channel);
            let eff_source = parsed_source
                .clone()
                .unwrap_or_else(|| stored.update_source.clone());

            let sock = resolve_ipc_socket(socket, explicit_config_dir, &cfg_dir);

            if !dry_run
                && let Ok(LocalIpcResponse::Status {
                    generation: before_gen,
                    version: before_ver,
                    ..
                }) = send_ipc(&sock, &LocalIpcRequest::Status).await
            {
                // Prefer StartSelfUpdateV2 (forwarding `--insecure`), falling back to legacy
                // StartSelfUpdate when upgrading an older v0.3.x daemon!
                let v2_resp = send_ipc(
                    &sock,
                    &LocalIpcRequest::StartSelfUpdateV2 {
                        channel: Some(eff_channel),
                        source: parsed_source.clone(),
                        target_version: version.clone(),
                        force,
                        insecure: insecure.then_some(true),
                    },
                )
                .await;
                let started_resp = match v2_resp {
                    Ok(LocalIpcResponse::UpgradeStarted(s)) => Ok(s),
                    Ok(LocalIpcResponse::Error(e)) => {
                        // Retry with legacy StartSelfUpdate if an older v0.3.x daemon couldn't decode V2.
                        let e_lc = e.to_ascii_lowercase();
                        if e_lc.contains("codec error")
                            || e_lc.contains("deserial")
                            || e_lc.contains("variant")
                            || e_lc.contains("hit the end")
                        {
                            match send_ipc(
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
                                LocalIpcResponse::UpgradeStarted(s) => Ok(s),
                                LocalIpcResponse::Error(e2) => Err(anyhow::anyhow!(e2)),
                                _ => Err(anyhow::anyhow!(
                                    "unexpected IPC response starting self-update"
                                )),
                            }
                        } else {
                            Err(anyhow::anyhow!(e))
                        }
                    }
                    Ok(_) => Err(anyhow::anyhow!(
                        "unexpected IPC response starting self-update"
                    )),
                    Err(e) => Err(e),
                }?;
                let started = started_resp;
                println!(
                    "Self-update job {} started on running daemon (current v{before_ver}, gen {before_gen})...",
                    started.job_id
                );

                let mut last_line = String::new();
                let mut saw_handoff = false;
                let deadline = Instant::now() + Duration::from_secs(240);
                while Instant::now() < deadline {
                    tokio::time::sleep(Duration::from_millis(150)).await;
                    match send_ipc(&sock, &LocalIpcRequest::UpgradeStatus).await {
                        Ok(LocalIpcResponse::UpgradeStatus(Some(prog)))
                            if prog.job_id == started.job_id =>
                        {
                            match prog.stage {
                                UpgradeStage::Downloading => {
                                    let line =
                                        if let Some(tot) = prog.total_bytes.filter(|&t| t > 0) {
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
                                    println!(
                                        "Executing zero-downtime hot upgrade (preserving live PTYs)..."
                                    );
                                    saw_handoff = true;
                                    break;
                                }
                                UpgradeStage::Failed => {
                                    let msg =
                                        prog.error.unwrap_or_else(|| "self-update failed".into());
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
                        Ok(LocalIpcResponse::UpgradeStatus(None)) => {
                            // `UpgradeStatus` is populated synchronously before `StartSelfUpdate`
                            // / `StartSelfUpdateV2` returns and never cleared within the same
                            // daemon process. Seeing `None` therefore means the daemon already
                            // execve'd / restarted between poll ticks.
                            saw_handoff = true;
                            break;
                        }
                        Ok(LocalIpcResponse::UpgradeStatus(Some(other))) => {
                            if let Ok(
                                LocalIpcResponse::StatusV2 {
                                    generation,
                                    version: live_ver,
                                    ..
                                }
                                | LocalIpcResponse::Status {
                                    generation,
                                    version: live_ver,
                                    ..
                                },
                            ) = query_status_prefer_v2(&sock).await
                                && (generation > before_gen || live_ver != before_ver)
                            {
                                saw_handoff = true;
                                break;
                            }
                            anyhow::bail!(
                                "self-update job {} was superseded by job {}",
                                started.job_id,
                                other.job_id
                            );
                        }
                        Err(_) => {
                            saw_handoff = true;
                            break;
                        }
                        _ => {}
                    }
                }

                if !saw_handoff {
                    anyhow::bail!("timed out waiting for daemon self-update handoff");
                }

                for attempt in 0..80 {
                    if attempt > 0 {
                        tokio::time::sleep(Duration::from_millis(150)).await;
                    }
                    if let Ok(resp) = query_status_prefer_v2(&sock).await {
                        match resp {
                            LocalIpcResponse::StatusV2 {
                                pid,
                                generation,
                                version: live_ver,
                                window_count,
                                last_rollback,
                                ..
                            } if generation > before_gen || live_ver != before_ver => {
                                if let Some(rb) = last_rollback {
                                    anyhow::bail!(
                                        "self-update to v{} failed during startup and automatically rolled back to v{live_ver}: {}",
                                        rb.failed_version.as_deref().unwrap_or("unknown"),
                                        rb.reason
                                    );
                                }
                                println!(
                                    "Self-update complete: v{before_ver} -> v{live_ver} (pid={pid}, gen {before_gen} -> {generation}, live_windows={window_count})"
                                );
                                return Ok(());
                            }
                            LocalIpcResponse::Status {
                                pid,
                                generation,
                                version: live_ver,
                                window_count,
                                ..
                            } if generation > before_gen || live_ver != before_ver => {
                                println!(
                                    "Self-update complete: v{before_ver} -> v{live_ver} (pid={pid}, gen {before_gen} -> {generation}, live_windows={window_count})"
                                );
                                return Ok(());
                            }
                            _ => {}
                        }
                    }
                }
                anyhow::bail!(
                    "handoff triggered, but timed out waiting for upgraded daemon to come online"
                );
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
            let ts = Utc::now().timestamp();
            let token_sha = sha256_bytes(join_token.as_bytes());
            let pop_sig = identity.sign_enroll_pop(ts, Some(&token_sha));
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
                timestamp_unix: Some(ts),
                pop_signature_hex: Some(pop_sig),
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
            println!(" Dual Fingerprint:      {}", identity.dual_fingerprint());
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
            let valid_url = validate_external_http_url(&url).map_err(|e| anyhow::anyhow!("{e}"))?;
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
            let resp = query_status_prefer_v2(&sock).await?;
            match resp {
                LocalIpcResponse::StatusV2 {
                    node_id,
                    pid,
                    generation,
                    version,
                    window_count,
                    lan_endpoints,
                    relay_connected,
                    relay_carrier,
                    last_rollback,
                } => {
                    println!("Node ID:         {node_id}");
                    println!("PID / Gen:       {pid} (generation {generation}, v{version})");
                    println!("Windows:         {window_count}");
                    println!("LAN Endpoints:   {lan_endpoints:?}");
                    println!("Relay Connected: {relay_connected}");
                    if let Some(c) = relay_carrier {
                        println!("Relay Carrier:   {c}");
                    }
                    if let Some(rb) = last_rollback {
                        println!(
                            "Last Rollback:   from v{} ({})",
                            rb.failed_version.as_deref().unwrap_or("unknown"),
                            rb.reason
                        );
                    }
                }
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

fn read_rollback_notice_from_env() -> Option<RollbackNotice> {
    let from_ver = std::env::var(ENV_ROLLED_BACK_FROM)
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let reason = std::env::var(ENV_ROLLED_BACK_REASON)
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    if from_ver.is_none() && reason.is_none() {
        return None;
    }
    Some(RollbackNotice {
        failed_version: from_ver,
        reason: reason.unwrap_or_else(|| "hot upgrade startup check failed".into()),
        rolled_back_at: Utc::now().timestamp(),
    })
}

async fn query_status_prefer_v2(sock: &PathBuf) -> Result<LocalIpcResponse> {
    match send_ipc(sock, &LocalIpcRequest::StatusV2).await {
        Ok(resp @ LocalIpcResponse::StatusV2 { .. }) => Ok(resp),
        _ => send_ipc(sock, &LocalIpcRequest::Status).await,
    }
}

async fn send_ipc(sock: &PathBuf, req: &LocalIpcRequest) -> Result<LocalIpcResponse> {
    tokio::time::timeout(IPC_CLIENT_TIMEOUT, async move {
        let mut stream = UnixStream::connect(sock).await?;
        stream.write_all(&[UNIX_MAGIC_IPC]).await?;
        let bytes = encode_wire(req)?;
        write_length_prefixed(&mut stream, &bytes).await?;
        let resp_bytes = read_length_prefixed(&mut stream).await?;
        Ok(decode_wire(&resp_bytes)?)
    })
    .await
    .map_err(|_| anyhow::anyhow!("IPC request timed out on '{}'", sock.display()))?
}

fn is_ipc_codec_compat_error(msg: &str) -> bool {
    let lc = msg.to_ascii_lowercase();
    lc.contains("codec error")
        || lc.contains("deserial")
        || lc.contains("variant")
        || lc.contains("hit the end")
}

/// Checks non-destructively whether the daemon's exclusive socket flock has been released
/// (guaranteeing `sessions.json` flush & teardown completed, even if the exited daemon is a zombie).
fn is_socket_lock_free(socket_path: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::fd::AsRawFd;
        use std::os::unix::fs::OpenOptionsExt;
        let lock_path = socket_path.with_extension("lock");
        let file = match std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&lock_path)
        {
            Ok(f) => f,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return true,
            Err(_) => return false,
        };
        let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
        rc == 0
    }
    #[cfg(not(unix))]
    {
        let _ = socket_path;
        true
    }
}

#[allow(clippy::too_many_arguments)]
fn build_serve_child_args(
    cfg_dir: &Path,
    listen: Option<SocketAddr>,
    socket: Option<&PathBuf>,
    relay: Option<&str>,
    insecure: bool,
    supervise: bool,
    log_file: Option<&Path>,
    no_restore: bool,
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
    if no_restore {
        args.push("--no-restore".into());
    }
    if supervise {
        args.push("--supervise".into());
        if let Some(lf) = log_file {
            args.push("--log-file".into());
            args.push(lf.to_string_lossy().to_string());
        }
    }
    args
}

struct RotatingLogSink {
    path: PathBuf,
    file: std::fs::File,
    written: u64,
}

impl RotatingLogSink {
    const MAX_LOG_BYTES: u64 = 10 * 1024 * 1024;

    fn open(path: PathBuf) -> Result<Self> {
        let file = open_rotated_log_file(&path)?;
        let written = file.metadata().map(|m| m.len()).unwrap_or(0);
        Ok(Self {
            path,
            file,
            written,
        })
    }

    fn write_chunk(&mut self, bytes: &[u8]) {
        use std::io::Write;
        if self.written.saturating_add(bytes.len() as u64) >= Self::MAX_LOG_BYTES {
            let _ = self.file.flush();
            let backup = PathBuf::from(format!("{}.1", self.path.display()));
            let _ = std::fs::rename(&self.path, backup);
            if let Ok(new_file) = open_rotated_log_file(&self.path) {
                self.file = new_file;
                self.written = 0;
            }
        }
        if self.file.write_all(bytes).is_ok() {
            self.written = self.written.saturating_add(bytes.len() as u64);
        }
    }
}

fn spawn_log_pump<R>(
    mut reader: R,
    sink: std::sync::Arc<parking_lot::Mutex<RotatingLogSink>>,
) -> tokio::task::JoinHandle<()>
where
    R: tokio::io::AsyncRead + Unpin + Send + 'static,
{
    tokio::spawn(async move {
        use tokio::io::AsyncReadExt;
        let mut buf = vec![0u8; 8192];
        loop {
            match reader.read(&mut buf).await {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    let chunk = buf[..n].to_vec();
                    let sink_c = sink.clone();
                    let _ = tokio::task::spawn_blocking(move || {
                        sink_c.lock().write_chunk(&chunk);
                    })
                    .await;
                }
            }
        }
    })
}

fn open_rotated_log_file(log_path: &Path) -> Result<std::fs::File> {
    if let Some(parent) = log_path.parent()
        && !parent.as_os_str().is_empty()
    {
        std::fs::create_dir_all(parent)?;
    }
    const MAX_LOG_BYTES: u64 = 10 * 1024 * 1024;
    if let Ok(meta) = std::fs::metadata(log_path)
        && meta.len() >= MAX_LOG_BYTES
    {
        let backup = PathBuf::from(format!("{}.1", log_path.display()));
        let _ = std::fs::rename(log_path, backup);
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        Ok(std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW)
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
    no_restore: bool,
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

    let args = build_serve_child_args(
        cfg_dir,
        listen,
        socket,
        relay,
        insecure,
        supervise,
        Some(log_path),
        no_restore,
    );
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

struct SupervisorLockGuard {
    _lock_file: std::fs::File,
    pid_path: PathBuf,
}

impl Drop for SupervisorLockGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.pid_path);
    }
}

fn acquire_supervisor_lock(cfg_dir: &Path) -> Result<Option<SupervisorLockGuard>> {
    std::fs::create_dir_all(cfg_dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(cfg_dir, std::fs::Permissions::from_mode(0o700));
    }
    let lock_path = cfg_dir.join("nyaterminald-supervisor.lock");
    let pid_path = cfg_dir.join("nyaterminald-supervisor.pid");

    let mut opts = std::fs::OpenOptions::new();
    opts.create(true).read(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    }
    let lock_file = opts.open(&lock_path)?;
    #[cfg(unix)]
    {
        use std::os::fd::AsRawFd;
        let rc = unsafe { libc::flock(lock_file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
        if rc != 0 {
            return Ok(None);
        }
    }
    let _ = std::fs::write(&pid_path, format!("{}\n", std::process::id()));
    Ok(Some(SupervisorLockGuard {
        _lock_file: lock_file,
        pid_path,
    }))
}

#[allow(clippy::too_many_arguments)]
async fn run_supervisor(
    cfg_dir: &Path,
    effective_sock: &PathBuf,
    log_file: Option<&Path>,
    listen: Option<SocketAddr>,
    socket: Option<&PathBuf>,
    relay: Option<&str>,
    insecure: bool,
    initial_no_restore: bool,
) -> Result<()> {
    let Some(_sup_lock) = acquire_supervisor_lock(cfg_dir)? else {
        info!(
            "supervisor: another supervisor already holds lock in {}; exiting",
            cfg_dir.display()
        );
        return Ok(());
    };

    if send_ipc(effective_sock, &LocalIpcRequest::Status)
        .await
        .is_ok()
    {
        info!(
            "supervisor: nyaterminald is already running on {}; exiting",
            effective_sock.display()
        );
        return Ok(());
    }

    let exec_path = resolve_stable_exe_path()?;
    let first_args = build_serve_child_args(
        cfg_dir,
        listen,
        socket,
        relay,
        insecure,
        false,
        None,
        initial_no_restore,
    );
    let restart_args =
        build_serve_child_args(cfg_dir, listen, socket, relay, insecure, false, None, false);
    let mut first_launch = true;
    let mut backoff_secs: u64 = 2;

    #[cfg(unix)]
    let mut sigterm = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    #[cfg(unix)]
    let mut sighup = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::hangup())?;

    loop {
        let active_bin = resolve_active_managed_binary(cfg_dir, &exec_path, DAEMON_VERSION)
            .await
            .unwrap_or_else(|| exec_path.clone());
        let started_at = Instant::now();
        let mut cmd = tokio::process::Command::new(&active_bin);
        let child_args = if first_launch {
            first_launch = false;
            &first_args
        } else {
            &restart_args
        };
        cmd.args(child_args).stdin(Stdio::null());
        let use_rotating_pipe = log_file.is_some();
        if use_rotating_pipe {
            cmd.stdout(Stdio::piped()).stderr(Stdio::piped());
        }

        let mut child = cmd.spawn()?;
        let child_pid = child.id();

        // Runtime log rotation: pump child stdout/stderr through a rotating writer task (10 MiB
        // cap -> `.log.1`). Because the pipe write FDs are inherited across in-place `execve`
        // hot upgrades, log rotation continues seamlessly without restarting the supervisor!
        let mut log_pump_tasks: Vec<tokio::task::JoinHandle<()>> = Vec::new();
        if let Some(lp) = log_file {
            let log_writer = std::sync::Arc::new(parking_lot::Mutex::new(RotatingLogSink::open(
                lp.to_path_buf(),
            )?));
            if let Some(stdout) = child.stdout.take() {
                log_pump_tasks.push(spawn_log_pump(stdout, log_writer.clone()));
            }
            if let Some(stderr) = child.stderr.take() {
                log_pump_tasks.push(spawn_log_pump(stderr, log_writer));
            }
        }
        info!(
            "supervisor (pid={}) spawned nyaterminald (pid={:?})",
            std::process::id(),
            child_pid
        );

        enum SuperEvent {
            Exited(std::io::Result<std::process::ExitStatus>),
            StopSignal,
        }

        let ev = loop {
            tokio::select! {
                res = child.wait() => break SuperEvent::Exited(res),
                _ = tokio::signal::ctrl_c() => break SuperEvent::StopSignal,
                _ = async {
                    #[cfg(unix)]
                    { sigterm.recv().await; }
                    #[cfg(not(unix))]
                    { std::future::pending::<()>().await; }
                } => break SuperEvent::StopSignal,
                _ = async {
                    #[cfg(unix)]
                    { sighup.recv().await; }
                    #[cfg(not(unix))]
                    { std::future::pending::<()>().await; }
                } => {
                    // Ignore SIGHUP in supervisor so terminal disconnects never kill the daemon.
                    continue;
                }
            }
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
                if tokio::time::timeout(Duration::from_secs(5), child.wait())
                    .await
                    .is_err()
                {
                    warn!(
                        "supervisor: nyaterminald did not exit within 5s after SIGTERM; sending SIGKILL"
                    );
                    let _ = child.kill().await;
                    let _ = tokio::time::timeout(Duration::from_secs(2), child.wait()).await;
                }
                for t in log_pump_tasks {
                    let _ = tokio::time::timeout(Duration::from_millis(500), t).await;
                }
                return Ok(());
            }
            SuperEvent::Exited(Ok(status)) if status.success() => {
                for t in log_pump_tasks {
                    let _ = tokio::time::timeout(Duration::from_millis(500), t).await;
                }
                info!("supervisor: nyaterminald exited cleanly; stopping supervisor");
                return Ok(());
            }
            SuperEvent::Exited(Ok(status)) if status.code() == Some(EXIT_ALREADY_RUNNING) => {
                for t in log_pump_tasks {
                    let _ = tokio::time::timeout(Duration::from_millis(500), t).await;
                }
                info!(
                    "supervisor: nyaterminald reported already running (exit {EXIT_ALREADY_RUNNING}); stopping supervisor"
                );
                return Ok(());
            }
            SuperEvent::Exited(res) => {
                for t in log_pump_tasks {
                    let _ = tokio::time::timeout(Duration::from_millis(500), t).await;
                }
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

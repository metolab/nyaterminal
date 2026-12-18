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
use std::path::PathBuf;
use std::time::Duration;
use tokio::io::AsyncWriteExt;
use tokio::net::UnixStream;
use tracing::info;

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
        /// Internal flag used during zero-downtime `execv` hot upgrade handoff.
        #[arg(long, hide = true)]
        restore_state: Option<PathBuf>,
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
            restore_state,
        } => {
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
                .or_else(|| restored.as_ref().and_then(|s| s.relay_url.clone()))
                .or(stored.relay_url);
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
                other => {
                    anyhow::bail!("unknown state '{other}'; expected idle|working|waiting|done")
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

fn default_hostname() -> String {
    std::env::var("HOSTNAME")
        .or_else(|_| {
            std::process::Command::new("hostname")
                .output()
                .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        })
        .unwrap_or_else(|_| "nyaterminal-host".into())
}

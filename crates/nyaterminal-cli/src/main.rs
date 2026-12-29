use anyhow::{Result, anyhow};
use clap::{Parser, Subcommand};
use nyaterminal_core::{
    DownloadedReleaseBundle, FleetEngine, FleetUpdate, TerminalStreamEvent,
    default_client_data_dir, load_or_create_client_identity,
};
use nyaterminal_crypto::{decode_32, generate_release_keypair, sign_release_manifest};
use nyaterminal_proto::{
    AgentProviderId, AgentSessionId, AgentStatus, ConflictPolicy, EnrollStatusKind, LABEL_GROUP,
    LabelPatch, NodeId, StartUpgradeRequest, UpdateChannel, UpdateSource, UpgradeArchiveFormat,
    UpgradeErrorCode, UpgradeSource, UpgradeStage, WindowId, normalize_version_str,
};
use nyaterminal_transport::TlsTrustMode;
use qrcode::QrCode;
use qrcode::render::unicode;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::time::Duration;

const ENROLL_WAIT_TIMEOUT: Duration = Duration::from_secs(600);
const TERMINAL_RESET_MODES: &[u8] =
    b"\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l\x1b[?2004l\x1b[?1004l\x1b[?25h";

#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(default)]
struct CliConfig {
    relay_url: Option<String>,
    insecure: bool,
    pinned_cert_sha256: Option<String>,
    custom_ca_pem: Option<String>,
}

#[derive(Parser)]
#[command(
    name = "nyaterminal-cli",
    version,
    about = "Headless CLI client & E2E verification tool for NyaTerminal"
)]
struct Cli {
    #[arg(long, global = true)]
    data_dir: Option<PathBuf>,
    #[arg(long, global = true)]
    relay: Option<String>,
    #[arg(long, global = true, default_value_t = false)]
    insecure: bool,
    /// Pin the relay TLS leaf certificate's 64-hex SHA-256 fingerprint.
    #[arg(long, global = true)]
    pinned_cert: Option<String>,
    /// Path to a custom PEM root CA bundle for the relay TLS connection.
    #[arg(long, global = true)]
    ca_cert: Option<PathBuf>,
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
    /// Query runtime version, OS/arch, install path, and upgrade status of a host daemon.
    HostInfo { node_id: String },
    /// Remotely upgrade one or all online `nyaterminald` host daemons (zero-downtime E2EE).
    Upgrade {
        /// Target node_id (or omit when using `--all`).
        node_id: Option<String>,
        /// Rolling upgrade all online host nodes.
        #[arg(long, default_value_t = false)]
        all: bool,
        /// Release channel (`stable` or `beta`).
        #[arg(long, default_value = "stable")]
        channel: String,
        /// Update source (`auto`, `github`, `cnb`, or custom `https://...`).
        #[arg(long, default_value = "auto")]
        source: String,
        /// Always download on this client and push over E2EE (default automatically falls back to push only if host cannot reach network).
        #[arg(long, default_value_t = false)]
        push: bool,
        /// Disable automatic E2EE push fallback when host reports network unreachable.
        #[arg(long, default_value_t = false)]
        no_fallback: bool,
        /// Push a local `nyaterminald` binary directly over E2EE (requires `--allow-unsigned`).
        #[arg(long, conflicts_with_all = ["archive", "push", "all"])]
        binary: Option<PathBuf>,
        /// Push a local `.tar.gz` release archive directly over E2EE.
        #[arg(long, conflicts_with_all = ["binary", "push", "all"])]
        archive: Option<PathBuf>,
        /// Signed manifest JSON (`stable.json`) to accompany `--archive` (must be paired with `--signature`).
        #[arg(long)]
        manifest: Option<PathBuf>,
        /// Ed25519 signature (`stable.json.sig`) to accompany `--manifest`.
        #[arg(long)]
        signature: Option<PathBuf>,
        /// Explicitly allow pushing an unsigned local `--binary` or `--archive` (host must also enable `allow_unsigned_push`).
        #[arg(long, default_value_t = false)]
        allow_unsigned: bool,
        /// Allow reinstalling the same version or downgrading.
        #[arg(long, default_value_t = false)]
        force: bool,
        /// Do not wait for hot upgrade completion & reconnection.
        #[arg(long, default_value_t = false)]
        no_wait: bool,
    },
    /// Generate a fresh Ed25519 keypair for signing release manifests.
    ReleaseKeygen,
    /// Sign a release manifest using an Ed25519 signing seed.
    ReleaseSign {
        /// Path to manifest file (`stable.json` / `SHA256SUMS.txt`).
        manifest: PathBuf,
        /// 64-char hex Ed25519 secret seed (discouraged in CLI args; prefer `--key-file`, `--key-stdin`, or env `NYATERMINAL_RELEASE_SIGNING_KEY`).
        #[arg(long)]
        key_hex: Option<String>,
        /// Read the 64-char hex Ed25519 secret seed from a private file.
        #[arg(long, conflicts_with_all = ["key_hex", "key_stdin"])]
        key_file: Option<PathBuf>,
        /// Read the 64-char hex Ed25519 secret seed from standard input.
        #[arg(long, default_value_t = false, conflicts_with_all = ["key_hex", "key_file"])]
        key_stdin: bool,
        /// Output signature path (defaults to `<manifest>.sig`).
        #[arg(long)]
        out: Option<PathBuf>,
    },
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
        /// Conflict handling policy (`overwrite`, `rename`, `skip`, `fail`).
        #[arg(long, default_value = "overwrite")]
        policy: String,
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
    /// Manage Native Agent Sessions (`agy`, `claude`, `codex`) on a host node.
    Agent {
        #[command(subcommand)]
        action: AgentCommand,
    },
    /// Run a full automated end-to-end verification suite against a node.
    VerifyE2e {
        node_id: String,
        /// Optional path to `nyaterminald` binary on the target host for L1 agent report test.
        #[arg(long, default_value = "nyaterminald")]
        remote_daemon_bin: String,
    },
}

#[derive(Subcommand)]
enum AgentCommand {
    /// Probe installed native coding-agent providers on a host node.
    Providers { node_id: String },
    /// List active Native Agent Sessions on a host node.
    List { node_id: String },
    /// Create a new Native Agent Session on a host node.
    Create {
        node_id: String,
        /// Agent provider (`agy`, `claude`, or `codex`).
        #[arg(long)]
        provider: String,
        #[arg(long)]
        cwd: Option<String>,
        #[arg(long)]
        model: Option<String>,
        #[arg(long)]
        mode: Option<String>,
        #[arg(long)]
        effort: Option<String>,
        #[arg(long)]
        resume: Option<String>,
    },
    /// Send a prompt to an active Native Agent Session.
    Prompt {
        node_id: String,
        session_id: String,
        text: String,
        #[arg(long, default_value_t = false)]
        steer: bool,
    },
    /// Refresh and display account/subscription quota for a provider or session.
    Quota {
        node_id: String,
        /// Agent provider (`agy`, `claude`, or `codex`).
        #[arg(long)]
        provider: String,
        #[arg(long)]
        session: Option<String>,
    },
    /// Close an active Native Agent Session.
    Close { node_id: String, session_id: String },
}

fn build_tls_trust(insecure: bool, pin: Option<&str>, ca: Option<&str>) -> Result<TlsTrustMode> {
    if let Some(pin_hex) = pin.map(str::trim).filter(|s| !s.is_empty()) {
        let bytes =
            decode_32(pin_hex).map_err(|e| anyhow!("invalid --pinned-cert SHA-256 hex: {e}"))?;
        Ok(TlsTrustMode::PinnedSha256(bytes))
    } else if let Some(ca_src) = ca.map(str::trim).filter(|s| !s.is_empty()) {
        let pem = if ca_src.contains("BEGIN CERTIFICATE") {
            ca_src.as_bytes().to_vec()
        } else {
            std::fs::read(ca_src)
                .map_err(|e| anyhow!("failed reading --ca-cert '{ca_src}': {e}"))?
        };
        Ok(TlsTrustMode::CustomCaPem(pem))
    } else if insecure {
        Ok(TlsTrustMode::InsecureSkipCertOnly)
    } else {
        Ok(TlsTrustMode::DefaultRoots)
    }
}

fn resolve_relay_settings(
    cli: &Cli,
    data_dir: &Path,
) -> Result<(Option<String>, bool, TlsTrustMode)> {
    let cfg_path = data_dir.join("cli.json");
    let stored: CliConfig = std::fs::read_to_string(&cfg_path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default();
    let relay_url = cli.relay.clone().or(stored.relay_url);
    let insecure = cli.insecure || stored.insecure;
    let pin = cli.pinned_cert.clone().or(stored.pinned_cert_sha256);
    let ca = cli
        .ca_cert
        .as_ref()
        .map(|p| p.to_string_lossy().to_string())
        .or(stored.custom_ca_pem);

    let trust = build_tls_trust(insecure, pin.as_deref(), ca.as_deref())?;
    Ok((relay_url, insecure, trust))
}

fn save_cli_config_atomic(cfg_path: &Path, cfg: &CliConfig) -> Result<()> {
    if let Some(parent) = cfg_path.parent()
        && !parent.as_os_str().is_empty()
    {
        std::fs::create_dir_all(parent)?;
    }
    let payload = serde_json::to_string_pretty(cfg)?;
    let tmp = cfg_path.with_extension(format!("tmp.{}", ulid::Ulid::new()));
    let mut opts = std::fs::OpenOptions::new();
    opts.create_new(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    }
    let res = (|| -> Result<()> {
        let mut f = opts.open(&tmp)?;
        f.write_all(payload.as_bytes())?;
        f.sync_all()?;
        std::fs::rename(&tmp, cfg_path)?;
        Ok(())
    })();
    if res.is_err() {
        let _ = std::fs::remove_file(&tmp);
    }
    res
}

async fn setup_engine(
    cli: &Cli,
    data_dir: &Path,
    target_node: Option<&str>,
) -> Result<FleetEngine> {
    let id = load_or_create_client_identity(data_dir)?;
    let engine = FleetEngine::new(id, env!("CARGO_PKG_VERSION"));

    if let Some(sock) = &cli.local_socket {
        engine.connect_local_unix(sock, "Local Mac").await?;
    }

    let (relay_url, insecure, tls_trust) = resolve_relay_settings(cli, data_dir)?;
    if let Some(url) = relay_url {
        engine
            .connect_relay_loop_with_trust(url, insecure, tls_trust)
            .await;
        let mut dir_seen_at: Option<tokio::time::Instant> = None;
        for _ in 0..45 {
            let snap = engine.snapshot().await;
            if snap.relay_connected {
                if let Some(target) = target_node {
                    if target == "local" {
                        break;
                    }
                    if let Some(node) = snap.nodes.iter().find(|n| n.info.node_id.0 == target) {
                        if node.connected || !node.info.online {
                            break;
                        }
                    } else if !snap.nodes.is_empty() {
                        let seen = *dir_seen_at.get_or_insert_with(tokio::time::Instant::now);
                        if seen.elapsed() >= Duration::from_secs(2) {
                            break;
                        }
                    }
                } else if !snap.nodes.is_empty() {
                    let seen = *dir_seen_at.get_or_insert_with(tokio::time::Instant::now);
                    let online_hosts_connected = snap
                        .nodes
                        .iter()
                        .filter(|n| n.info.online && n.info.capabilities.host)
                        .all(|n| n.connected);
                    if online_hosts_connected || seen.elapsed() >= Duration::from_secs(3) {
                        break;
                    }
                }
            }
            tokio::time::sleep(Duration::from_millis(150)).await;
        }
    }
    Ok(engine)
}

fn shell_single_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\"'\"'"))
}

struct RawModeGuard;

impl RawModeGuard {
    fn enter() -> Result<Self> {
        crossterm::terminal::enable_raw_mode()?;
        Ok(Self)
    }
}

impl Drop for RawModeGuard {
    fn drop(&mut self) {
        let _ = crossterm::terminal::disable_raw_mode();
        let mut out = std::io::stdout();
        let _ = out.write_all(TERMINAL_RESET_MODES);
        let _ = out.flush();
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env().unwrap_or_else(|_| "warn".into()),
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
            let trust = build_tls_trust(
                cli.insecure,
                cli.pinned_cert.as_deref(),
                cli.ca_cert
                    .as_ref()
                    .map(|p| p.to_string_lossy().to_string())
                    .as_deref(),
            )?;
            let id = load_or_create_client_identity(&data_dir)?;
            let engine = FleetEngine::new(id.clone(), env!("CARGO_PKG_VERSION"));
            let display = name.clone().unwrap_or_else(|| "nyaterminal-cli".into());
            let resp = engine
                .start_enrollment_with_trust(relay_url, &display, false, &trust)
                .await?;
            println!("Node ID:           {}", id.node_id());
            println!("Key Fingerprint:   {}", id.fingerprint());
            println!("Dual Fingerprint:  {}", id.dual_fingerprint());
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
            let deadline = tokio::time::Instant::now() + ENROLL_WAIT_TIMEOUT;
            loop {
                if tokio::time::Instant::now() >= deadline {
                    anyhow::bail!(
                        "timed out waiting {}s for enrollment approval",
                        ENROLL_WAIT_TIMEOUT.as_secs()
                    );
                }
                tokio::time::sleep(Duration::from_secs(2)).await;
                let st = engine
                    .poll_enrollment_with_trust(relay_url, &resp.enrollment_id, &trust)
                    .await?;
                match st.status {
                    EnrollStatusKind::Pending => continue,
                    EnrollStatusKind::Approved => {
                        let cfg = CliConfig {
                            relay_url: Some(relay_url.clone()),
                            insecure: cli.insecure,
                            pinned_cert_sha256: cli.pinned_cert.clone(),
                            custom_ca_pem: cli
                                .ca_cert
                                .as_ref()
                                .map(|p| p.to_string_lossy().to_string()),
                        };
                        save_cli_config_atomic(&data_dir.join("cli.json"), &cfg)?;
                        println!("Approved and saved CLI relay config!");
                        return Ok(());
                    }
                    EnrollStatusKind::Rejected => anyhow::bail!("enrollment rejected"),
                    EnrollStatusKind::Expired => anyhow::bail!("enrollment expired"),
                }
            }
        }
        Command::Nodes => {
            let engine = setup_engine(&cli, &data_dir, None).await?;
            let snap = engine.snapshot().await;
            println!(
                "Local Node: {} | Relay: {} ({:?})",
                snap.local_node_id, snap.relay_connected, snap.relay_carrier
            );
            for n in snap.nodes {
                println!(
                    "  {}  name={:<16} ver={:<8} online={:<5} connected={:<5} carrier={:<12} windows={} labels={:?}",
                    n.info.node_id,
                    n.info.display_name,
                    n.info
                        .version
                        .as_deref()
                        .map(|v| format!("v{}", v.trim_start_matches('v')))
                        .unwrap_or_else(|| "-".into()),
                    n.info.online,
                    n.connected,
                    n.active_carrier.as_deref().unwrap_or("-"),
                    n.windows.len(),
                    n.info.labels
                );
            }
        }
        Command::HostInfo { node_id } => {
            let engine = setup_engine(&cli, &data_dir, Some(node_id)).await?;
            let (info, last_rollback) = engine.get_host_info_v2(&NodeId(node_id.clone())).await?;
            println!("Node ID:              {node_id}");
            println!(
                "Version:              v{} (proto v{})",
                info.version, info.protocol_version
            );
            println!("Platform:             {}/{}", info.os, info.arch);
            println!(
                "PID / Generation:     {} (gen {})",
                info.pid, info.generation
            );
            println!("Executable:           {}", info.exe_path);
            println!("In-Place Writable:    {}", info.can_replace_exe);
            println!("Managed Versions Dir: {}", info.managed_versions_dir);
            println!(
                "Relay URL:            {}",
                info.relay_url.as_deref().unwrap_or("-")
            );
            println!("Auto-Upgrade Policy:  {:?}", info.auto_upgrade);
            println!(
                "Update Channel/Src:   {} / {}",
                info.update_channel.as_str(),
                info.update_source.as_config_str()
            );
            if let Some(upg) = info.active_upgrade {
                println!(
                    "Active Upgrade:       job={} stage={:?} target={:?} msg={:?} err={:?} code={:?}",
                    upg.job_id,
                    upg.stage,
                    upg.target_version,
                    upg.message,
                    upg.error,
                    upg.error_code
                );
            }
            if let Some(rb) = last_rollback {
                println!(
                    "Last Rollback:        from v{} ({})",
                    rb.failed_version.as_deref().unwrap_or("unknown"),
                    rb.reason
                );
            }
        }
        Command::Upgrade {
            node_id,
            all,
            channel,
            source,
            push,
            no_fallback,
            binary,
            archive,
            manifest,
            signature,
            allow_unsigned,
            force,
            no_wait,
        } => {
            if !all && node_id.is_none() {
                anyhow::bail!("specify a <node_id> or pass --all");
            }
            if manifest.is_some() != signature.is_some() {
                anyhow::bail!("--manifest and --signature must be specified together");
            }
            if binary.is_some() && !*allow_unsigned {
                anyhow::bail!(
                    "pushing a raw unsigned --binary requires explicitly passing --allow-unsigned"
                );
            }
            if archive.is_some() && manifest.is_none() && !*allow_unsigned {
                anyhow::bail!(
                    "pushing --archive without --manifest + --signature requires --allow-unsigned"
                );
            }

            let eff_channel = UpdateChannel::parse_str(channel)?;
            let eff_source = UpdateSource::parse_str(source)?;
            let (_relay_url, insecure, _) = resolve_relay_settings(&cli, &data_dir)?;
            let wait_target = if *all { None } else { node_id.as_deref() };
            let engine = setup_engine(&cli, &data_dir, wait_target).await?;

            let targets: Vec<NodeId> = if *all {
                let snap = engine.snapshot().await;
                let list: Vec<NodeId> = snap
                    .nodes
                    .into_iter()
                    .filter(|n| n.info.online && n.info.capabilities.host)
                    .map(|n| n.info.node_id)
                    .collect();
                if list.is_empty() {
                    println!("No online host nodes found.");
                    return Ok(());
                }
                list
            } else {
                vec![NodeId(node_id.clone().unwrap())]
            };

            let mut bundle_cache: HashMap<(String, String), DownloadedReleaseBundle> =
                HashMap::new();
            let mut failures = Vec::new();

            for target_id in &targets {
                let before = match engine.get_host_info(target_id).await {
                    Ok(i) => i,
                    Err(e) => {
                        eprintln!("[{target_id}] failed to query host info: {e}");
                        failures.push(target_id.0.clone());
                        continue;
                    }
                };
                println!(
                    "[{target_id}] current: v{} (gen {}, {}/{}, writable={})",
                    before.version,
                    before.generation,
                    before.os,
                    before.arch,
                    before.can_replace_exe
                );

                // Subscribe BEFORE issuing the start/push RPC so fast Failed/Handoff events
                // are NEVER missed!
                let mut updates_rx = engine.subscribe_updates();
                let mut expected_target_ver: Option<String> = None;

                let start_res = if let Some(bin_path) = binary {
                    println!(
                        "[{target_id}] pushing local binary '{}' over E2EE...",
                        bin_path.display()
                    );
                    engine
                        .push_file_and_upgrade_node(
                            target_id,
                            bin_path,
                            UpgradeArchiveFormat::RawBinary,
                            None,
                            None,
                            None,
                            true,
                            *force,
                        )
                        .await
                } else if let Some(arch_path) = archive {
                    let m_bytes = manifest.as_ref().map(std::fs::read).transpose()?;
                    let s_bytes = signature.as_ref().map(std::fs::read).transpose()?;
                    let unsigned = m_bytes.is_none() || s_bytes.is_none();
                    println!(
                        "[{target_id}] pushing local archive '{}' over E2EE...",
                        arch_path.display()
                    );
                    engine
                        .push_file_and_upgrade_node(
                            target_id,
                            arch_path,
                            UpgradeArchiveFormat::TarGz,
                            None,
                            m_bytes,
                            s_bytes,
                            unsigned,
                            *force,
                        )
                        .await
                } else if *push {
                    let key = (before.os.clone(), before.arch.clone());
                    if !bundle_cache.contains_key(&key) {
                        println!(
                            "[{target_id}] downloading {} ({}/{}) on client for E2EE push...",
                            eff_channel.as_str(),
                            before.os,
                            before.arch
                        );
                        match engine
                            .fetch_host_push_bundle(
                                eff_channel,
                                &eff_source,
                                &before.os,
                                &before.arch,
                                &[],
                                insecure,
                            )
                            .await
                        {
                            Ok(b) => {
                                bundle_cache.insert(key.clone(), b);
                            }
                            Err(e) => {
                                eprintln!("[{target_id}] client download failed: {e}");
                                failures.push(target_id.0.clone());
                                continue;
                            }
                        }
                    }
                    let bundle = bundle_cache.get(&key).unwrap();
                    expected_target_ver = Some(normalize_version_str(&bundle.version));
                    println!(
                        "[{target_id}] pushing {} ({} bytes) over E2EE...",
                        bundle.asset_name, bundle.archive_size
                    );
                    engine
                        .push_release_bundle_and_upgrade_node(target_id, bundle, *force)
                        .await
                } else {
                    println!(
                        "[{target_id}] starting channel upgrade (channel={}, source={})...",
                        eff_channel.as_str(),
                        eff_source.as_config_str()
                    );
                    engine
                        .start_node_upgrade(
                            target_id,
                            StartUpgradeRequest {
                                target_version: None,
                                source: UpgradeSource::Channel {
                                    channel: eff_channel,
                                    source: Some(eff_source.clone()),
                                },
                                force: *force,
                            },
                        )
                        .await
                };

                let mut active_job = match start_res {
                    Ok(s) => s,
                    Err(e) => {
                        eprintln!("[{target_id}] failed to start upgrade: {e}");
                        failures.push(target_id.0.clone());
                        continue;
                    }
                };
                println!("[{target_id}] job {} started.", active_job.job_id);
                if *no_wait {
                    continue;
                }

                let mut attempted_fallback =
                    *push || *no_fallback || binary.is_some() || archive.is_some();
                let mut succeeded = false;

                loop {
                    let mut saw_handoff = false;
                    let mut failed_reason: Option<(Option<UpgradeErrorCode>, String)> = None;
                    let progress_deadline = tokio::time::Instant::now() + Duration::from_secs(180);

                    while tokio::time::Instant::now() < progress_deadline {
                        match tokio::time::timeout(Duration::from_millis(400), updates_rx.recv())
                            .await
                        {
                            Ok(Ok(FleetUpdate::UpgradeProgress {
                                node_id: ev_nid,
                                progress,
                            })) if &ev_nid == target_id && progress.job_id == active_job.job_id => {
                                if let Some(ref tv) = progress.target_version {
                                    expected_target_ver = Some(normalize_version_str(tv));
                                }
                                match progress.stage {
                                    UpgradeStage::Downloading => {
                                        if let Some(tot) = progress.total_bytes {
                                            let pct = (progress.downloaded_bytes * 100)
                                                .checked_div(tot)
                                                .unwrap_or(0);
                                            println!(
                                                "[{target_id}] downloading: {}/{} bytes ({pct}%)",
                                                progress.downloaded_bytes, tot
                                            );
                                        } else {
                                            println!(
                                                "[{target_id}] downloading: {} bytes",
                                                progress.downloaded_bytes
                                            );
                                        }
                                    }
                                    UpgradeStage::Handoff => {
                                        println!(
                                            "[{target_id}] handoff: {}",
                                            progress
                                                .message
                                                .as_deref()
                                                .unwrap_or("executing execve")
                                        );
                                        saw_handoff = true;
                                        break;
                                    }
                                    UpgradeStage::Failed => {
                                        failed_reason = Some((
                                            progress.error_code,
                                            progress
                                                .error
                                                .unwrap_or_else(|| "unknown upgrade error".into()),
                                        ));
                                        break;
                                    }
                                    UpgradeStage::Cancelled => {
                                        failed_reason = Some((
                                            Some(UpgradeErrorCode::Cancelled),
                                            "upgrade cancelled".into(),
                                        ));
                                        break;
                                    }
                                    stage => {
                                        println!(
                                            "[{target_id}] {:?}: {}",
                                            stage,
                                            progress.message.as_deref().unwrap_or("")
                                        );
                                    }
                                }
                            }
                            Ok(Ok(FleetUpdate::NodeReconnected(ev_nid)))
                                if &ev_nid == target_id =>
                            {
                                if let Ok((after, _)) = engine.get_host_info_v2(target_id).await
                                    && (after.generation > before.generation
                                        || after.version != before.version)
                                {
                                    saw_handoff = true;
                                    break;
                                }
                            }
                            Ok(Err(tokio::sync::broadcast::error::RecvError::Closed)) => break,
                            _ => {
                                if let Some(active) = engine.upgrade_state(target_id).await
                                    && active.job_id == active_job.job_id
                                {
                                    if active.stage == UpgradeStage::Failed {
                                        failed_reason = Some((
                                            active.error_code,
                                            active.error.unwrap_or_else(|| "upgrade failed".into()),
                                        ));
                                        break;
                                    }
                                    if active.stage == UpgradeStage::Cancelled {
                                        failed_reason = Some((
                                            Some(UpgradeErrorCode::Cancelled),
                                            "upgrade cancelled".into(),
                                        ));
                                        break;
                                    }
                                    if active.stage == UpgradeStage::Handoff {
                                        saw_handoff = true;
                                        break;
                                    }
                                }
                            }
                        }
                    }

                    if let Some((code, reason)) = failed_reason {
                        if code == Some(UpgradeErrorCode::NetworkUnreachable) && !attempted_fallback
                        {
                            attempted_fallback = true;
                            println!(
                                "[{target_id}] host cannot reach update source ({reason}); automatically falling back to Client E2EE Push..."
                            );
                            let key = (before.os.clone(), before.arch.clone());
                            if !bundle_cache.contains_key(&key) {
                                match engine
                                    .fetch_host_push_bundle(
                                        eff_channel,
                                        &eff_source,
                                        &before.os,
                                        &before.arch,
                                        &[],
                                        insecure,
                                    )
                                    .await
                                {
                                    Ok(b) => {
                                        bundle_cache.insert(key.clone(), b);
                                    }
                                    Err(e) => {
                                        eprintln!(
                                            "[{target_id}] fallback client download failed: {e}"
                                        );
                                        break;
                                    }
                                }
                            }
                            let bundle = bundle_cache.get(&key).unwrap();
                            expected_target_ver = Some(normalize_version_str(&bundle.version));
                            println!(
                                "[{target_id}] pushing {} ({} bytes) over E2EE...",
                                bundle.asset_name, bundle.archive_size
                            );
                            // Re-subscribe before fallback push to avoid missing events.
                            updates_rx = engine.subscribe_updates();
                            match engine
                                .push_release_bundle_and_upgrade_node(target_id, bundle, *force)
                                .await
                            {
                                Ok(next_job) => {
                                    active_job = next_job;
                                    continue;
                                }
                                Err(e) => {
                                    eprintln!("[{target_id}] fallback push failed: {e}");
                                    break;
                                }
                            }
                        }
                        eprintln!("[{target_id}] upgrade failed: {reason}");
                        break;
                    }

                    if !saw_handoff {
                        eprintln!("[{target_id}] timed out waiting for upgrade handoff");
                        break;
                    }

                    tokio::time::sleep(Duration::from_millis(600)).await;
                    let mut verified = None;
                    let mut rolled_back = None;
                    let reconnect_deadline = tokio::time::Instant::now() + Duration::from_secs(25);
                    while tokio::time::Instant::now() < reconnect_deadline {
                        tokio::time::sleep(Duration::from_millis(600)).await;
                        if let Ok((after, last_rb)) = engine.get_host_info_v2(target_id).await
                            && (after.generation > before.generation
                                || after.version != before.version)
                        {
                            if let Some(rb) = last_rb {
                                rolled_back = Some((after, rb));
                            } else {
                                verified = Some(after);
                            }
                            break;
                        }
                    }
                    if let Some((after, rb)) = rolled_back {
                        eprintln!(
                            "[{target_id}] upgrade to v{} ROLLED BACK to v{} (gen {}): {}",
                            rb.failed_version.as_deref().unwrap_or("unknown"),
                            after.version,
                            after.generation,
                            rb.reason
                        );
                    } else if let Some(after) = verified {
                        if let Some(ref exp_ver) = expected_target_ver {
                            let got_norm = normalize_version_str(&after.version);
                            if !exp_ver.is_empty() && got_norm != *exp_ver {
                                eprintln!(
                                    "[{target_id}] upgraded version mismatch: expected v{exp_ver}, host reports v{got_norm}"
                                );
                                break;
                            }
                        }
                        println!(
                            "[{target_id}] upgraded successfully: v{} -> v{} (pid={}, gen {} -> {})",
                            before.version,
                            after.version,
                            after.pid,
                            before.generation,
                            after.generation
                        );
                        succeeded = true;
                    } else {
                        eprintln!(
                            "[{target_id}] handoff triggered, but timed out confirming reconnected host generation"
                        );
                    }
                    break;
                }

                if !succeeded {
                    failures.push(target_id.0.clone());
                }
            }

            if !failures.is_empty() {
                anyhow::bail!("upgrade failed for node(s): {}", failures.join(", "));
            }
        }
        Command::ReleaseKeygen => {
            let (secret_hex, pubkey_hex) = generate_release_keypair();
            println!("Ed25519 Release Signing Keypair Generated:");
            println!("  Secret Seed (GitHub Secret NYATERMINAL_RELEASE_SIGNING_KEY):");
            println!("    {secret_hex}");
            println!(
                "  Public Key (nyaterminald.json trusted_release_pubkeys / BUILTIN_RELEASE_PUBKEYS):"
            );
            println!("    {pubkey_hex}");
        }
        Command::ReleaseSign {
            manifest,
            key_hex,
            key_file,
            key_stdin,
            out,
        } => {
            let secret = if let Some(kf) = key_file {
                std::fs::read_to_string(kf)?.trim().to_string()
            } else if *key_stdin {
                let mut buf = String::new();
                std::io::stdin().read_to_string(&mut buf)?;
                buf.trim().to_string()
            } else {
                key_hex
                    .clone()
                    .or_else(|| std::env::var("NYATERMINAL_RELEASE_SIGNING_KEY").ok())
                    .map(|s| s.trim().to_string())
                    .unwrap_or_default()
            };
            if secret.is_empty() {
                anyhow::bail!(
                    "missing signing key: pass --key-file <PATH>, --key-stdin, or set NYATERMINAL_RELEASE_SIGNING_KEY"
                );
            }
            let bytes = std::fs::read(manifest)?;
            let sig_text = sign_release_manifest(&secret, &bytes)?;
            let out_path = out
                .clone()
                .unwrap_or_else(|| PathBuf::from(format!("{}.sig", manifest.display())));
            std::fs::write(&out_path, sig_text)?;
            println!("Wrote Ed25519 release signature -> {}", out_path.display());
        }
        Command::Windows { node_id } => {
            let engine = setup_engine(&cli, &data_dir, Some(node_id)).await?;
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
            let engine = setup_engine(&cli, &data_dir, Some(node_id)).await?;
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
            let engine = setup_engine(&cli, &data_dir, Some(node_id)).await?;
            let peer = engine.peer_for(&NodeId(node_id.clone())).await?;
            let wid = WindowId(window_id.clone());
            let (cols, rows) = crossterm::terminal::size().unwrap_or((100, 30));
            let mut rx = peer
                .attach_terminal(wid.clone(), cols, rows, None, None, true)
                .await?;

            // Install panic hook restoring terminal raw mode & modes even on panic!
            let prev_hook = std::panic::take_hook();
            std::panic::set_hook(Box::new(move |info| {
                let _ = crossterm::terminal::disable_raw_mode();
                let mut out = std::io::stdout();
                let _ = out.write_all(TERMINAL_RESET_MODES);
                let _ = out.flush();
                prev_hook(info);
            }));
            let _raw_guard = RawModeGuard::enter()?;

            let wid_in = wid.clone();
            let peer_in = peer.clone();
            let (stop_tx, mut stop_rx) = tokio::sync::oneshot::channel::<()>();

            // Raw stdin thread (Ctrl-] = 0x1d detaches cleanly; retry on EINTR from SIGWINCH)
            std::thread::spawn(move || {
                let mut stdin = std::io::stdin();
                let mut buf = [0u8; 256];
                loop {
                    match stdin.read(&mut buf) {
                        Ok(0) => {
                            let _ = stop_tx.send(());
                            break;
                        }
                        Ok(n) => {
                            if buf[..n].contains(&0x1d) {
                                let _ = stop_tx.send(());
                                break;
                            }
                            let _ = peer_in.try_send_input(wid_in.clone(), buf[..n].to_vec());
                        }
                        Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                        Err(_) => {
                            let _ = stop_tx.send(());
                            break;
                        }
                    }
                }
            });

            #[cfg(unix)]
            let mut sigwinch =
                tokio::signal::unix::signal(tokio::signal::unix::SignalKind::window_change())?;
            #[cfg(unix)]
            let mut sigterm =
                tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
            #[cfg(unix)]
            let mut sighup =
                tokio::signal::unix::signal(tokio::signal::unix::SignalKind::hangup())?;

            let mut stdout = std::io::stdout();
            let mut owed_credits = 0u32;
            loop {
                tokio::select! {
                    _ = &mut stop_rx => break,
                    _ = async {
                        #[cfg(unix)]
                        { sigterm.recv().await; }
                        #[cfg(not(unix))]
                        { std::future::pending::<()>().await; }
                    } => break,
                    _ = async {
                        #[cfg(unix)]
                        { sighup.recv().await; }
                        #[cfg(not(unix))]
                        { std::future::pending::<()>().await; }
                    } => break,
                    _ = async {
                        #[cfg(unix)]
                        { sigwinch.recv().await; }
                        #[cfg(not(unix))]
                        { std::future::pending::<()>().await; }
                    } => {
                        if let Ok((new_c, new_r)) = crossterm::terminal::size() {
                            let _ = peer.send_resize(wid.clone(), new_c, new_r, true).await;
                        }
                    }
                    ev = rx.recv() => {
                        match ev {
                            Some(TerminalStreamEvent::Snapshot { init_vt_bytes, resync, .. }) => {
                                let _ = stdout.write_all(&init_vt_bytes);
                                let _ = stdout.flush();
                                if resync {
                                    owed_credits = owed_credits.saturating_add(1);
                                }
                            }
                            Some(TerminalStreamEvent::Data { bytes, .. }) => {
                                let _ = stdout.write_all(&bytes);
                                let _ = stdout.flush();
                                owed_credits = owed_credits.saturating_add(1);
                            }
                            Some(TerminalStreamEvent::Closed { .. }) | None => break,
                            _ => {}
                        }
                        if owed_credits >= 16 {
                            let _ = peer.send_credit(wid.clone(), owed_credits).await;
                            owed_credits = 0;
                        }
                    }
                }
            }
            drop(_raw_guard);
            peer.detach_terminal(&wid).await;
            println!("\r\nDetached from {window_id}");
        }
        Command::Ls { node_id, path } => {
            let engine = setup_engine(&cli, &data_dir, Some(node_id)).await?;
            let (res, truncated) = engine
                .list_dir_v2(&NodeId(node_id.clone()), path.clone(), 10_000)
                .await?;
            println!(
                "Requested: {} | Resolved: {} | Exists: {} | Truncated: {}",
                res.requested_path, res.resolved_path, res.exists, truncated
            );
            for e in res.entries {
                println!("  {:?}\t{:>10}\t{}", e.kind, e.size, e.name);
            }
        }
        Command::Upload {
            node_id,
            local_path,
            remote_path,
            policy,
        } => {
            let pol = match policy.to_ascii_lowercase().as_str() {
                "overwrite" => ConflictPolicy::Overwrite,
                "rename" => ConflictPolicy::Rename,
                "skip" => ConflictPolicy::Skip,
                "fail" => ConflictPolicy::Fail,
                other => anyhow::bail!(
                    "unknown conflict policy '{other}'; expected overwrite|rename|skip|fail"
                ),
            };
            let meta = std::fs::metadata(local_path)?;
            println!(
                "Uploading '{}' ({} bytes) -> {}:{} (policy={policy})...",
                local_path.display(),
                meta.len(),
                node_id,
                remote_path
            );
            let engine = setup_engine(&cli, &data_dir, Some(node_id)).await?;
            let res = engine
                .upload_file(
                    &NodeId(node_id.clone()),
                    local_path,
                    remote_path.clone(),
                    pol,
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
            let engine = setup_engine(&cli, &data_dir, Some(node_id)).await?;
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
            let engine = setup_engine(&cli, &data_dir, Some(node_id)).await?;
            let mut patch = LabelPatch::default();
            patch.set.insert(k.to_string(), v.to_string());
            let w = engine
                .patch_window_labels(
                    &NodeId(node_id.clone()),
                    &WindowId(window_id.clone()),
                    patch,
                )
                .await?;
            println!("Updated labels: {:?}", w.labels);
        }
        Command::Agent { action } => match action {
            AgentCommand::Providers { node_id } => {
                let engine = setup_engine(&cli, &data_dir, Some(node_id)).await?;
                let providers = engine
                    .list_agent_providers(&NodeId(node_id.clone()))
                    .await?;
                for p in providers {
                    println!(
                        "{:<8} {:<14} installed={:<5} version={:<16} path={} detail={}",
                        p.provider.as_str(),
                        p.provider.display_name(),
                        p.installed,
                        p.version.as_deref().unwrap_or("-"),
                        p.binary_path.as_deref().unwrap_or("-"),
                        p.detail.as_deref().unwrap_or("-"),
                    );
                }
            }
            AgentCommand::List { node_id } => {
                let engine = setup_engine(&cli, &data_dir, Some(node_id)).await?;
                let sessions = engine.list_agent_sessions(&NodeId(node_id.clone())).await?;
                if sessions.is_empty() {
                    println!("No active agent sessions on {node_id}.");
                } else {
                    for s in sessions {
                        println!(
                            "{}  provider={:<6} status={:?}(unread={})  model={}  mode={}  subagents={}  pending={}  ctx={}/{}  title={:?}  cwd={:?}",
                            s.session_id,
                            s.provider.as_str(),
                            s.agent.status,
                            s.agent.unread,
                            s.current_model.as_deref().unwrap_or("-"),
                            s.current_mode.as_deref().unwrap_or("-"),
                            s.active_subagents,
                            s.pending_interactions,
                            s.context_used,
                            s.context_window,
                            s.title,
                            s.cwd,
                        );
                    }
                }
            }
            AgentCommand::Create {
                node_id,
                provider,
                cwd,
                model,
                mode,
                effort,
                resume,
            } => {
                let provider_id: AgentProviderId = provider.parse()?;
                let engine = setup_engine(&cli, &data_dir, Some(node_id)).await?;
                let info = engine
                    .create_agent_session(
                        &NodeId(node_id.clone()),
                        provider_id,
                        cwd.clone(),
                        model.clone(),
                        mode.clone(),
                        effort.clone(),
                        resume.clone(),
                        BTreeMap::new(),
                    )
                    .await?;
                println!(
                    "Created {} session {} on {} (cwd={}, model={}, mode={}, external_id={})",
                    info.provider.display_name(),
                    info.session_id,
                    node_id,
                    info.cwd,
                    info.current_model.as_deref().unwrap_or("-"),
                    info.current_mode.as_deref().unwrap_or("-"),
                    info.external_session_id.as_deref().unwrap_or("-"),
                );
            }
            AgentCommand::Prompt {
                node_id,
                session_id,
                text,
                steer,
            } => {
                let engine = setup_engine(&cli, &data_dir, Some(node_id)).await?;
                engine
                    .send_agent_prompt(
                        &NodeId(node_id.clone()),
                        AgentSessionId(session_id.clone()),
                        text.clone(),
                        Vec::new(),
                        *steer,
                    )
                    .await?;
                println!("Sent prompt to agent session {session_id} on {node_id} (steer={steer}).");
            }
            AgentCommand::Quota {
                node_id,
                provider,
                session,
            } => {
                let provider_id: AgentProviderId = provider.parse()?;
                let engine = setup_engine(&cli, &data_dir, Some(node_id)).await?;
                let quota = engine
                    .refresh_agent_quota(
                        &NodeId(node_id.clone()),
                        session.clone().map(AgentSessionId),
                        provider_id,
                    )
                    .await?;
                if let Some(credits) = quota.credits_summary {
                    println!("Credits: {credits}");
                }
                if quota.buckets.is_empty() {
                    println!(
                        "No quota buckets reported for {}.",
                        provider_id.display_name()
                    );
                } else {
                    for b in quota.buckets {
                        println!(
                            "  [{}/{}] {:<24} window={:<8} used={:>5.1}%  reset={}  detail={}",
                            b.group,
                            b.id,
                            b.name,
                            b.window,
                            b.used_fraction * 100.0,
                            b.reset_time.as_deref().unwrap_or("-"),
                            b.detail.as_deref().unwrap_or("-"),
                        );
                    }
                }
            }
            AgentCommand::Close {
                node_id,
                session_id,
            } => {
                let engine = setup_engine(&cli, &data_dir, Some(node_id)).await?;
                engine
                    .close_agent_session(
                        &NodeId(node_id.clone()),
                        AgentSessionId(session_id.clone()),
                    )
                    .await?;
                println!("Closed agent session {session_id} on {node_id}.");
            }
        },
        Command::VerifyE2e {
            node_id,
            remote_daemon_bin,
        } => {
            let engine = setup_engine(&cli, &data_dir, Some(node_id)).await?;
            let nid = NodeId(node_id.clone());
            let peer = engine.peer_for(&nid).await?;
            println!(
                "[1/6] Connected to {} via carrier={} (proto v{})",
                nid,
                peer.carrier().as_str(),
                peer.negotiated_protocol_version()
            );

            let mut labels = BTreeMap::new();
            labels.insert(LABEL_GROUP.into(), "e2e-suite".into());
            let win = engine
                .create_window(&nid, 90, 28, None, None, labels)
                .await?;
            println!(
                "[2/6] Created persistent window {} (labels={:?})",
                win.window_id, win.labels
            );

            let tmp_local =
                std::env::temp_dir().join(format!("nya-up-{}.bin", rand::random::<u32>()));
            let tmp_down =
                std::env::temp_dir().join(format!("nya-dn-{}.bin", rand::random::<u32>()));
            let remote_tmp = format!("/tmp/nyaterminal-e2e-{}.bin", rand::random::<u32>());

            let test_res: Result<()> = async {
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
                peer.send_input(win.window_id.clone(), cmd.into_bytes())
                    .await?;

                let mut saw_marker = false;
                let deadline = tokio::time::Instant::now() + Duration::from_secs(6);
                while tokio::time::Instant::now() < deadline {
                    if let Ok(Some(ev)) =
                        tokio::time::timeout(Duration::from_millis(250), rx.recv()).await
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
                        && let TerminalStreamEvent::Snapshot {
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
                anyhow::ensure!(
                    snap_ok,
                    "cold re-attach snapshot did not preserve screen marker"
                );
                println!(
                    "[4/6] Verified detach/re-attach persistence + Active-Writer-Wins resize (110x32)"
                );

                let mut updates = engine.subscribe_updates();
                let quoted_bin = shell_single_quote(remote_daemon_bin);
                let report_cmd = format!(
                    "{quoted_bin} report --state done --agent 'Claude Code' --summary 'E2E finished'\n"
                );
                peer.send_input(win.window_id.clone(), report_cmd.into_bytes())
                    .await?;
                let mut got_alert = false;
                let alert_deadline = tokio::time::Instant::now() + Duration::from_secs(5);
                while tokio::time::Instant::now() < alert_deadline {
                    if let Ok(Ok(FleetUpdate::AgentAlert(a))) =
                        tokio::time::timeout(Duration::from_millis(300), updates.recv()).await
                        && a.window_id == win.window_id
                        && a.status == AgentStatus::Done
                    {
                        got_alert = true;
                        break;
                    }
                }
                anyhow::ensure!(got_alert, "did not receive L1 AgentAlert from remote PTY");
                engine.acknowledge_agent(&nid, &win.window_id).await?;
                println!("[5/6] Verified L1 Agent hook notification + cross-client acknowledge");

                let payload: Vec<u8> = (0..40_000u32).map(|i| (i % 251) as u8).collect();
                std::fs::write(&tmp_local, &payload)?;

                let up = engine
                    .upload_file(
                        &nid,
                        &tmp_local,
                        remote_tmp.clone(),
                        ConflictPolicy::Overwrite,
                    )
                    .await?;
                anyhow::ensure!(up.bytes_written == payload.len() as u64);

                let slice = engine
                    .read_file_range(&nid, remote_tmp.clone(), 100, 256)
                    .await?;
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
                println!(
                    "[6/6] Verified native File RPC (40KB upload/range/download byte-exact + nearest-parent resolve)"
                );
                Ok(())
            }
            .await;

            // Guaranteed cleanup on both success and failure!
            let _ = std::fs::remove_file(&tmp_local);
            let _ = std::fs::remove_file(&tmp_down);
            let rm_cmd = format!("rm -f {}\n", shell_single_quote(&remote_tmp));
            let _ = peer
                .send_input(win.window_id.clone(), rm_cmd.into_bytes())
                .await;
            tokio::time::sleep(Duration::from_millis(150)).await;
            peer.detach_terminal(&win.window_id).await;
            let _ = engine.close_window(&nid, &win.window_id).await;

            test_res?;
            println!("ALL 6 E2E VERIFICATION CHECKS PASSED!");
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cli_parses_all_agent_subcommands() {
        let cli = Cli::try_parse_from(["nyaterminal-cli", "agent", "providers", "local"]).unwrap();
        assert!(matches!(
            cli.command,
            Command::Agent {
                action: AgentCommand::Providers { ref node_id }
            } if node_id == "local"
        ));

        let cli = Cli::try_parse_from(["nyaterminal-cli", "agent", "list", "ntn_1"]).unwrap();
        assert!(matches!(
            cli.command,
            Command::Agent {
                action: AgentCommand::List { ref node_id }
            } if node_id == "ntn_1"
        ));

        let cli = Cli::try_parse_from([
            "nyaterminal-cli",
            "agent",
            "create",
            "ntn_1",
            "--provider",
            "agy",
            "--cwd",
            "/repo",
            "--model",
            "gemini-4-neon",
            "--mode",
            "plan",
            "--effort",
            "high",
            "--resume",
            "ext-1",
        ])
        .unwrap();
        assert!(matches!(
            cli.command,
            Command::Agent {
                action: AgentCommand::Create {
                    ref node_id,
                    ref provider,
                    cwd: Some(ref cwd),
                    model: Some(ref model),
                    mode: Some(ref mode),
                    effort: Some(ref effort),
                    resume: Some(ref resume),
                }
            } if node_id == "ntn_1"
                && provider == "agy"
                && cwd == "/repo"
                && model == "gemini-4-neon"
                && mode == "plan"
                && effort == "high"
                && resume == "ext-1"
        ));

        let cli = Cli::try_parse_from([
            "nyaterminal-cli",
            "agent",
            "prompt",
            "ntn_1",
            "sess-1",
            "hello world",
            "--steer",
        ])
        .unwrap();
        assert!(matches!(
            cli.command,
            Command::Agent {
                action: AgentCommand::Prompt {
                    ref node_id,
                    ref session_id,
                    ref text,
                    steer: true,
                }
            } if node_id == "ntn_1" && session_id == "sess-1" && text == "hello world"
        ));

        let cli = Cli::try_parse_from([
            "nyaterminal-cli",
            "agent",
            "quota",
            "ntn_1",
            "--provider",
            "codex",
            "--session",
            "sess-1",
        ])
        .unwrap();
        assert!(matches!(
            cli.command,
            Command::Agent {
                action: AgentCommand::Quota {
                    ref node_id,
                    ref provider,
                    session: Some(ref sess),
                }
            } if node_id == "ntn_1" && provider == "codex" && sess == "sess-1"
        ));

        let cli =
            Cli::try_parse_from(["nyaterminal-cli", "agent", "close", "ntn_1", "sess-1"]).unwrap();
        assert!(matches!(
            cli.command,
            Command::Agent {
                action: AgentCommand::Close {
                    ref node_id,
                    ref session_id,
                }
            } if node_id == "ntn_1" && session_id == "sess-1"
        ));
    }
}

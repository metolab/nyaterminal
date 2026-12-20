use anyhow::{anyhow, Result};
use clap::{Parser, Subcommand};
use nyaterminal_core::{
    default_client_data_dir, load_or_create_client_identity, DownloadedReleaseBundle, FleetEngine,
    FleetUpdate, TerminalStreamEvent,
};
use nyaterminal_crypto::{generate_release_keypair, sign_release_manifest};
use nyaterminal_proto::{
    AgentStatus, ConflictPolicy, EnrollStatusKind, LabelPatch, NodeId, StartUpgradeRequest,
    UpdateChannel, UpdateSource, UpgradeArchiveFormat, UpgradeErrorCode, UpgradeSource,
    UpgradeStage, WindowId, LABEL_GROUP,
};
use qrcode::render::unicode;
use qrcode::QrCode;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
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
        /// Push a local `nyaterminald` binary directly over E2EE (dev / unsigned).
        #[arg(long, conflicts_with_all = ["archive", "push", "all"])]
        binary: Option<PathBuf>,
        /// Push a local `.tar.gz` release archive directly over E2EE.
        #[arg(long, conflicts_with_all = ["binary", "push", "all"])]
        archive: Option<PathBuf>,
        /// Optional signed manifest JSON (`stable.json`) to accompany `--archive`.
        #[arg(long)]
        manifest: Option<PathBuf>,
        /// Optional Ed25519 signature (`stable.json.sig`) to accompany `--manifest`.
        #[arg(long)]
        signature: Option<PathBuf>,
        /// Allow reinstalling the same version or downgrading.
        #[arg(long, default_value_t = false)]
        force: bool,
        /// Do not wait for hot upgrade completion & reconnection.
        #[arg(long, default_value_t = false)]
        no_wait: bool,
    },
    /// Generate a fresh Ed25519 keypair for signing release `SHA256SUMS.txt` manifests.
    ReleaseKeygen,
    /// Sign a `SHA256SUMS.txt` manifest using an Ed25519 release signing seed.
    ReleaseSign {
        /// Path to `SHA256SUMS.txt`.
        manifest: PathBuf,
        /// 64-char hex Ed25519 secret seed (falls back to env `NYATERMINAL_RELEASE_SIGNING_KEY`).
        #[arg(long)]
        key_hex: Option<String>,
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

fn resolve_relay_settings(cli: &Cli, data_dir: &PathBuf) -> (Option<String>, bool) {
    let cfg_path = data_dir.join("cli.json");
    let stored: CliConfig = std::fs::read_to_string(&cfg_path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default();
    let relay_url = cli.relay.clone().or(stored.relay_url);
    let insecure = cli.insecure || stored.insecure;
    (relay_url, insecure)
}

async fn setup_engine(
    cli: &Cli,
    data_dir: &PathBuf,
    target_node: Option<&str>,
) -> Result<FleetEngine> {
    let id = load_or_create_client_identity(data_dir)?;
    let engine = FleetEngine::new(id, env!("CARGO_PKG_VERSION"));

    if let Some(sock) = &cli.local_socket {
        engine.connect_local_unix(sock, "Local Mac").await?;
    }

    let (relay_url, insecure) = resolve_relay_settings(cli, data_dir);
    if let Some(url) = relay_url {
        engine.connect_relay_loop(url, insecure).await;
        // Wait for relay auth + directory + requested host peer connection(s).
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
            let engine = FleetEngine::new(id.clone(), env!("CARGO_PKG_VERSION"));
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
            let info = engine.get_host_info(&NodeId(node_id.clone())).await?;
            println!("Node ID:              {node_id}");
            println!("Version:              v{} (proto v{})", info.version, info.protocol_version);
            println!("Platform:             {}/{}", info.os, info.arch);
            println!("PID / Generation:     {} (gen {})", info.pid, info.generation);
            println!("Executable:           {}", info.exe_path);
            println!("In-Place Writable:    {}", info.can_replace_exe);
            println!("Managed Versions Dir: {}", info.managed_versions_dir);
            println!("Relay URL:            {}", info.relay_url.as_deref().unwrap_or("-"));
            println!("Auto-Upgrade Policy:  {:?}", info.auto_upgrade);
            println!(
                "Update Channel/Src:   {} / {}",
                info.update_channel.as_str(),
                info.update_source.as_config_str()
            );
            if let Some(upg) = info.active_upgrade {
                println!(
                    "Active Upgrade:       job={} stage={:?} target={:?} msg={:?} err={:?} code={:?}",
                    upg.job_id, upg.stage, upg.target_version, upg.message, upg.error, upg.error_code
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
            force,
            no_wait,
        } => {
            if !all && node_id.is_none() {
                anyhow::bail!("specify a <node_id> or pass --all");
            }
            let eff_channel = UpdateChannel::parse_str(channel)?;
            let eff_source = UpdateSource::parse_str(source)?;
            let (_relay_url, insecure) = resolve_relay_settings(&cli, &data_dir);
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

            let mut bundle_cache: HashMap<(String, String), DownloadedReleaseBundle> = HashMap::new();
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
                    before.version, before.generation, before.os, before.arch, before.can_replace_exe
                );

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
                    let allow_unsigned = m_bytes.is_none() || s_bytes.is_none();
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
                            allow_unsigned,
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
                    println!(
                        "[{target_id}] pushing {} ({} bytes) over E2EE...",
                        bundle.asset_name,
                        bundle.archive_bytes.len()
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

                let mut attempted_fallback = *push || *no_fallback || binary.is_some() || archive.is_some();
                let mut succeeded = false;

                loop {
                    let mut updates_rx = engine.subscribe_updates();
                    let mut saw_handoff = false;
                    let mut failed_reason: Option<(Option<UpgradeErrorCode>, String)> = None;
                    let progress_deadline = tokio::time::Instant::now() + Duration::from_secs(180);

                    while tokio::time::Instant::now() < progress_deadline {
                        match tokio::time::timeout(Duration::from_millis(400), updates_rx.recv()).await {
                            Ok(Ok(FleetUpdate::UpgradeProgress {
                                node_id: ev_nid,
                                progress,
                            })) if &ev_nid == target_id && progress.job_id == active_job.job_id =>
                            {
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
                                            progress.message.as_deref().unwrap_or("executing execve")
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
                            Ok(Ok(FleetUpdate::NodeReconnected(ev_nid))) if &ev_nid == target_id => {
                                if let Ok(after) = engine.get_host_info(target_id).await {
                                    if after.generation > before.generation
                                        || after.version != before.version
                                    {
                                        saw_handoff = true;
                                        break;
                                    }
                                }
                            }
                            Ok(Err(tokio::sync::broadcast::error::RecvError::Closed)) => break,
                            _ => {
                                if let Some(active) = engine.upgrade_state(target_id).await {
                                    if active.job_id == active_job.job_id {
                                        if active.stage == UpgradeStage::Failed {
                                            failed_reason = Some((
                                                active.error_code,
                                                active
                                                    .error
                                                    .unwrap_or_else(|| "upgrade failed".into()),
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
                    }

                    if let Some((code, reason)) = failed_reason {
                        if code == Some(UpgradeErrorCode::NetworkUnreachable) && !attempted_fallback {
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
                                        eprintln!("[{target_id}] fallback client download failed: {e}");
                                        break;
                                    }
                                }
                            }
                            let bundle = bundle_cache.get(&key).unwrap();
                            println!(
                                "[{target_id}] pushing {} ({} bytes) over E2EE...",
                                bundle.asset_name,
                                bundle.archive_bytes.len()
                            );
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

                    // Wait for the upgraded daemon to reconnect and report incremented generation.
                    tokio::time::sleep(Duration::from_millis(600)).await;
                    let mut verified = None;
                    let reconnect_deadline = tokio::time::Instant::now() + Duration::from_secs(25);
                    while tokio::time::Instant::now() < reconnect_deadline {
                        tokio::time::sleep(Duration::from_millis(600)).await;
                        if let Ok(after) = engine.get_host_info(target_id).await {
                            if after.generation > before.generation || after.version != before.version {
                                verified = Some(after);
                                break;
                            }
                        }
                    }
                    match verified {
                        Some(after) => {
                            println!(
                                "[{target_id}] upgraded successfully: v{} -> v{} (pid={}, gen {} -> {})",
                                before.version,
                                after.version,
                                after.pid,
                                before.generation,
                                after.generation
                            );
                            succeeded = true;
                        }
                        None => {
                            eprintln!(
                                "[{target_id}] handoff triggered, but timed out confirming reconnected host generation"
                            );
                        }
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
            println!("  Public Key (nyaterminald.json trusted_release_pubkeys / BUILTIN_RELEASE_PUBKEYS):");
            println!("    {pubkey_hex}");
        }
        Command::ReleaseSign {
            manifest,
            key_hex,
            out,
        } => {
            let secret = key_hex
                .clone()
                .or_else(|| std::env::var("NYATERMINAL_RELEASE_SIGNING_KEY").ok())
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .ok_or_else(|| {
                    anyhow!(
                        "missing signing key: pass --key-hex <64-hex> or set NYATERMINAL_RELEASE_SIGNING_KEY"
                    )
                })?;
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
            let (cols, rows) = crossterm::terminal::size().unwrap_or((100, 30));
            let mut rx = peer
                .attach_terminal(WindowId(window_id.clone()), cols, rows, None, None, false)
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
            let engine = setup_engine(&cli, &data_dir, Some(node_id)).await?;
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
            let engine = setup_engine(&cli, &data_dir, Some(node_id)).await?;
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
                .patch_window_labels(&NodeId(node_id.clone()), &WindowId(window_id.clone()), patch)
                .await?;
            println!("Updated labels: {:?}", w.labels);
        }
        Command::VerifyE2e {
            node_id,
            remote_daemon_bin,
        } => {
            let engine = setup_engine(&cli, &data_dir, Some(node_id)).await?;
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

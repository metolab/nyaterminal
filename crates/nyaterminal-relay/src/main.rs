use anyhow::Result;
use clap::{Parser, Subcommand};
use ipnet::IpNet;
use nyaterminal_proto::{NodeId, UpdateChannel, UpdateSource};
use nyaterminal_relay::{
    DecideEnrollmentError, RelayConfig, RelayDb, format_install_command, format_upgrade_command,
    run_relay_self_update, start_relay_server,
};
use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::path::PathBuf;
use tracing::info;

#[derive(Parser)]
#[command(
    name = "nyaterminal-relay",
    version,
    about = "Single-user Passkey control plane & E2EE WSS blind relay"
)]
struct Cli {
    #[arg(long, global = true)]
    data_dir: Option<PathBuf>,

    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Run the relay server (HTTPS/HTTP + WSS + embedded React admin UI).
    Serve {
        #[arg(long, default_value = "0.0.0.0:8443")]
        bind: SocketAddr,
        #[arg(long)]
        public_url: Option<String>,
        #[arg(long)]
        rp_id: Option<String>,
        /// Enable built-in TLS (auto-generates self-signed cert if cert/key omitted).
        #[arg(long, default_value_t = false)]
        tls: bool,
        #[arg(long)]
        tls_cert: Option<String>,
        #[arg(long)]
        tls_key: Option<String>,
        /// Default update source injected into `/install.sh` & `/api/version` (`auto`, `github`, `cnb`, or custom URL).
        #[arg(long)]
        update_source: Option<String>,
        /// Trusted reverse-proxy CIDRs allowed to set X-Forwarded-For / X-Real-IP (repeatable, e.g. 127.0.0.1/32).
        #[arg(long = "trusted-proxy")]
        trusted_proxies: Vec<IpNet>,
        /// Allow WebAuthn authenticators without hardware User Verification (UV) bit (falls back to `preferred`).
        #[arg(long, default_value_t = false)]
        allow_uv_preferred: bool,
        /// Optional internal bind address serving Prometheus `/metrics` (e.g. 127.0.0.1:9090).
        #[arg(long)]
        metrics_bind: Option<SocketAddr>,
        /// Additional trusted Ed25519 release signing public keys (64-hex, repeatable).
        #[arg(long = "trusted-pubkey")]
        trusted_pubkeys: Vec<String>,
        /// Disable background prefetching of signed host release manifests for `/install.sh`.
        #[arg(long, default_value_t = false)]
        disable_manifest_prefetch: bool,
    },
    /// Download, verify (Ed25519 + SHA-256), and replace the `nyaterminal-relay` binary.
    SelfUpdate {
        /// Release channel (`stable` or `beta`).
        #[arg(long, default_value = "stable")]
        channel: String,
        /// Update source (`auto`, `github`, `cnb`, or custom `https://...`).
        #[arg(long, default_value = "auto")]
        source: String,
        #[arg(long, default_value_t = false)]
        insecure: bool,
        #[arg(long, default_value_t = false)]
        force: bool,
        #[arg(long, default_value_t = false)]
        dry_run: bool,
        /// Additional trusted Ed25519 release signing public keys (64-hex, repeatable).
        #[arg(long = "trusted-pubkey")]
        trusted_pubkeys: Vec<String>,
    },
    /// Issue a pre-authorized join token & one-line install script command for a host machine.
    IssueToken {
        /// Optional description label for managing this token.
        #[arg(long, default_value = "")]
        label: String,
        /// Optional preset display name for the host (used when max-uses = 1).
        #[arg(long)]
        name: Option<String>,
        /// Optional group label (`nyaterminal.group`).
        #[arg(long)]
        group: Option<String>,
        /// Optional public direct TCP endpoint(s) (repeatable).
        #[arg(long = "public-endpoint")]
        public_endpoints: Vec<String>,
        /// Maximum number of hosts that may enroll with this token.
        #[arg(long, default_value_t = 1)]
        max_uses: u32,
        /// Token validity in minutes.
        #[arg(long, default_value_t = 30)]
        ttl_minutes: i64,
        /// Relay public URL used to print a ready-to-paste curl install command.
        #[arg(long)]
        public_url: Option<String>,
        /// Include `-k` in the printed curl command for self-signed TLS deployments.
        #[arg(long, default_value_t = false)]
        self_signed: bool,
    },
    /// List issued host join tokens stored in SQLite.
    Tokens,
    /// Revoke a host join token by token_id.
    RevokeToken { token_id: String },
    /// Approve a pending client enrollment directly from the relay host CLI.
    Approve {
        enrollment_id: String,
        #[arg(long)]
        name: Option<String>,
        #[arg(long)]
        group: Option<String>,
        #[arg(long = "public-endpoint")]
        public_endpoints: Vec<String>,
    },
    /// List approved nodes stored in SQLite.
    Nodes,
    /// Revoke an approved node by node_id.
    Revoke { node_id: String },
    /// Clear all Passkeys and issue a new one-time bootstrap token.
    ResetPasskey,
}

fn resolve_db_path(data_dir: Option<PathBuf>) -> PathBuf {
    let dir = data_dir.unwrap_or_else(|| {
        dirs::data_local_dir()
            .unwrap_or_else(|| PathBuf::from("."))
            .join("nyaterminal-relay")
    });
    dir.join("relay.sqlite")
}

async fn wait_for_shutdown_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let mut sigterm = signal(SignalKind::terminate()).ok();
        let ctrl_c = tokio::signal::ctrl_c();
        if let Some(ref mut term) = sigterm {
            tokio::select! {
                _ = ctrl_c => {},
                _ = term.recv() => {},
            }
        } else {
            let _ = ctrl_c.await;
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "nyaterminal_relay=info,nyaterminal_transport=info".into()),
        )
        .init();

    let cli = Cli::parse();
    let db_path = resolve_db_path(cli.data_dir);
    let db = RelayDb::open(&db_path)?;

    match cli.command {
        Command::Serve {
            bind,
            public_url,
            rp_id,
            tls,
            tls_cert,
            tls_key,
            update_source,
            trusted_proxies,
            allow_uv_preferred,
            metrics_bind,
            trusted_pubkeys,
            disable_manifest_prefetch,
        } => {
            let parsed_source = update_source
                .as_deref()
                .map(UpdateSource::parse_str)
                .transpose()?;
            let running = start_relay_server(
                db,
                RelayConfig {
                    bind_addr: bind,
                    public_url,
                    rp_id,
                    enable_tls: tls || tls_cert.is_some() || tls_key.is_some(),
                    tls_cert_pem: tls_cert,
                    tls_key_pem: tls_key,
                    default_update_source: parsed_source,
                    trusted_proxies,
                    allow_uv_preferred,
                    metrics_bind,
                    trusted_release_pubkeys: trusted_pubkeys,
                    disable_manifest_prefetch,
                },
            )
            .await?;

            if let Some(tok) = &running.bootstrap_token {
                println!("============================================================");
                println!(" FIRST-TIME PASSKEY BOOTSTRAP TOKEN:");
                println!("   {tok}");
                println!(" Open the web UI and enter this token to register your Passkey.");
                println!("============================================================");
            }
            info!("nyaterminal-relay running on {} (WSS)", running.local_addr);
            wait_for_shutdown_signal().await;
            info!("shutting down nyaterminal-relay");
            running.shutdown();
        }
        Command::SelfUpdate {
            channel,
            source,
            insecure,
            force,
            dry_run,
            trusted_pubkeys,
        } => {
            let ch = UpdateChannel::parse_str(&channel)?;
            let src = UpdateSource::parse_str(&source)?;
            run_relay_self_update(ch, &src, insecure, force, dry_run, &trusted_pubkeys).await?;
        }
        Command::IssueToken {
            label,
            name,
            group,
            public_endpoints,
            max_uses,
            ttl_minutes,
            public_url,
            self_signed,
        } => {
            let mut labels = BTreeMap::new();
            if let Some(g) = group {
                labels.insert(nyaterminal_proto::LABEL_GROUP.into(), g);
            }
            let (token, row) = db.create_join_token(
                label,
                name,
                labels,
                public_endpoints,
                max_uses,
                ttl_minutes.saturating_mul(60),
            )?;
            println!("Token ID:   {}", row.token_id);
            println!("Join Token: {token}");
            println!("Max Uses:   {}", row.max_uses);
            println!("Expires At: {}", row.expires_at);
            if let Some(url) = public_url {
                println!(
                    "\nInstall & Authorize:\n  {}",
                    format_install_command(&url, &token, self_signed)
                );
                println!(
                    "\nZero-Downtime Upgrade (existing hosts):\n  {}",
                    format_upgrade_command(&url, self_signed)
                );
            }
        }
        Command::Tokens => {
            for t in db.list_join_tokens()? {
                println!(
                    "{}\tused={}/{}\trevoked={}\texpires={}\tname={:?}\tlabel={:?}",
                    t.token_id,
                    t.used_count,
                    t.max_uses,
                    t.revoked,
                    t.expires_at,
                    t.display_name,
                    t.label
                );
            }
        }
        Command::RevokeToken { token_id } => {
            if db.revoke_join_token(&token_id)? {
                println!("Revoked token {token_id}");
            } else {
                println!("Token {token_id} not found or already revoked");
            }
        }
        Command::Approve {
            enrollment_id,
            name,
            group,
            public_endpoints,
        } => {
            let mut labels = BTreeMap::new();
            if let Some(g) = group {
                labels.insert(nyaterminal_proto::LABEL_GROUP.into(), g);
            }
            let pub_eps = if public_endpoints.is_empty() {
                None
            } else {
                Some(public_endpoints)
            };
            match db.decide_enrollment(
                &enrollment_id,
                true,
                name,
                if labels.is_empty() {
                    None
                } else {
                    Some(labels)
                },
                pub_eps,
            )? {
                Ok(Some(node)) => {
                    println!("Approved node {} ({})", node.display_name, node.node_id)
                }
                Ok(None) => anyhow::bail!("enrollment '{enrollment_id}' not found or not pending"),
                Err(DecideEnrollmentError::KeyConflict) => anyhow::bail!(
                    "node_id is already approved with different public keys; revoke it first"
                ),
            }
        }
        Command::Nodes => {
            for n in db.list_approved_nodes()? {
                println!(
                    "{}\t{}\t{:?}\tpublic={:?}\tlabels={:?}",
                    n.node_id, n.display_name, n.platform, n.public_endpoints, n.labels
                );
            }
        }
        Command::Revoke { node_id } => {
            if db.revoke_node(&NodeId(node_id.clone()))? {
                println!("Revoked {node_id}");
            } else {
                println!("Node {node_id} not found");
            }
        }
        Command::ResetPasskey => {
            let tok = db.reset_passkeys()?;
            println!("Passkeys cleared. New bootstrap token:\n  {tok}");
        }
    }
    Ok(())
}

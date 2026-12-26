use super::AppState;
use crate::db::RelayDb;
use crate::self_update::RELAY_VERSION;
use axum::extract::State;
use axum::http::header::{CACHE_CONTROL, CONTENT_TYPE};
use axum::response::{IntoResponse, Response};
use nyaterminal_crypto::effective_trusted_release_pubkeys;
use nyaterminal_proto::{ChannelManifest, UpdateChannel, UpdateSource};
use nyaterminal_transport::fetch_verified_manifest;
use parking_lot::RwLock;
use std::sync::Arc;
use std::time::Duration;
use tokio::task::JoinHandle;
use tokio_util::sync::CancellationToken;
use tracing::{debug, info, warn};

const INSTALL_SCRIPT_TEMPLATE: &str = include_str!("../install.sh");
const MANIFEST_REFRESH_INTERVAL: Duration = Duration::from_secs(15 * 60);
const MANIFEST_COLD_RETRY_INTERVAL: Duration = Duration::from_secs(30);

/// Holds Relay-side Ed25519-verified host channel tables (`<platform> <tag> <filename> <sha256>`)
/// baked into `/install.sh` so fresh installs verify binary integrity without needing OpenSSL Ed25519.
#[derive(Default)]
pub struct VerifiedHostManifestCache {
    inner: RwLock<CachedChannels>,
}

#[derive(Default)]
struct CachedChannels {
    stable_table: String,
    beta_table: String,
}

impl VerifiedHostManifestCache {
    /// Hydrates cached verified tables from SQLite `meta` (survives restarts & offline boots).
    pub fn load_from_db(db: &RelayDb) -> Arc<Self> {
        let mut channels = CachedChannels::default();
        if let Ok(Some(json_str)) = db.load_verified_manifest_cache("stable")
            && let Ok(manifest) = serde_json::from_str::<ChannelManifest>(&json_str)
        {
            channels.stable_table = format_manifest_table(&manifest);
        }
        if let Ok(Some(json_str)) = db.load_verified_manifest_cache("beta")
            && let Ok(manifest) = serde_json::from_str::<ChannelManifest>(&json_str)
        {
            channels.beta_table = format_manifest_table(&manifest);
        }
        Arc::new(Self {
            inner: RwLock::new(channels),
        })
    }

    pub fn set_manifest(&self, channel: UpdateChannel, manifest: &ChannelManifest) {
        let table = format_manifest_table(manifest);
        let mut g = self.inner.write();
        match channel {
            UpdateChannel::Stable => g.stable_table = table,
            UpdateChannel::Beta => g.beta_table = table,
        }
    }

    pub fn snapshot(&self) -> (String, String) {
        let g = self.inner.read();
        (g.stable_table.clone(), g.beta_table.clone())
    }

    pub fn is_empty(&self) -> bool {
        self.inner.read().stable_table.is_empty()
    }
}

fn format_manifest_table(manifest: &ChannelManifest) -> String {
    let mut lines = Vec::new();
    for (platform, asset) in &manifest.assets {
        // Strict sanity filter before embedding in shell template.
        if platform
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
            && manifest
                .tag
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-' | b'+'))
            && asset
                .filename
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-' | b'+'))
            && asset.sha256.len() == 64
            && asset.sha256.bytes().all(|b| b.is_ascii_hexdigit())
        {
            lines.push(format!(
                "{} {} {} {}",
                platform,
                manifest.tag,
                asset.filename,
                asset.sha256.to_ascii_lowercase()
            ));
        }
    }
    lines.join("\n")
}

/// Spawns background task fetching & Ed25519-verifying `v1/host/{stable,beta}.json` + `.sig`,
/// caching verified hashes in memory and persisting them to SQLite `meta`.
pub fn spawn_manifest_prefetch_task(
    db: RelayDb,
    cache: Arc<VerifiedHostManifestCache>,
    source: UpdateSource,
    extra_trusted_pubkeys: Vec<String>,
    shutdown: CancellationToken,
) -> JoinHandle<()> {
    tokio::spawn(async move {
        let trusted_keys = effective_trusted_release_pubkeys(&extra_trusted_pubkeys);
        let user_agent = format!("nyaterminal-relay/{RELAY_VERSION}");

        loop {
            for channel in [UpdateChannel::Stable, UpdateChannel::Beta] {
                if shutdown.is_cancelled() {
                    break;
                }
                match fetch_verified_manifest(
                    "host",
                    channel,
                    &source,
                    &trusted_keys,
                    &user_agent,
                    false, // NEVER skip TLS verification for public release channel prefetch
                )
                .await
                {
                    Ok(bundle) => {
                        info!(
                            channel = channel.as_str(),
                            version = %bundle.manifest.version,
                            mirror = bundle.resolved_mirror.label(),
                            "cached Ed25519-verified host channel manifest for /install.sh"
                        );
                        cache.set_manifest(channel, &bundle.manifest);
                        if let Ok(json_str) = serde_json::to_string(&bundle.manifest) {
                            let ch_name = channel.as_str().to_string();
                            let _ = db
                                .blocking(move |db| {
                                    db.save_verified_manifest_cache(&ch_name, &json_str)
                                })
                                .await;
                        }
                    }
                    Err(e) => {
                        debug!(
                            channel = channel.as_str(),
                            error = %e,
                            "host channel manifest prefetch skipped/unavailable"
                        );
                    }
                }
            }
            let wait = if cache.is_empty() {
                MANIFEST_COLD_RETRY_INTERVAL
            } else {
                MANIFEST_REFRESH_INTERVAL
            };
            tokio::select! {
                _ = shutdown.cancelled() => break,
                _ = tokio::time::sleep(wait) => {}
            }
        }
        warn!("host channel manifest prefetch task stopped");
    })
}

pub async fn serve_install_script(State(state): State<AppState>) -> Response {
    let body = render_install_script(&state);
    (
        [
            (CONTENT_TYPE, "text/x-shellscript; charset=utf-8"),
            (CACHE_CONTROL, "no-store"),
        ],
        body,
    )
        .into_response()
}

pub fn render_install_script(state: &AppState) -> String {
    let (stable_table, beta_table) = state.manifest_cache.snapshot();
    INSTALL_SCRIPT_TEMPLATE
        .replace(
            "__NYATERMINAL_RELAY_URL__",
            &shell_single_quote(&state.public_url),
        )
        .replace(
            "__NYATERMINAL_UPDATE_SOURCE__",
            &shell_single_quote(&state.default_update_source.as_config_str()),
        )
        .replace(
            "__NYATERMINAL_GITHUB_REPO__",
            &shell_single_quote(&state.github_repo),
        )
        .replace(
            "__NYATERMINAL_CNB_REPO__",
            &shell_single_quote(&state.cnb_repo),
        )
        .replace(
            "__NYATERMINAL_INSECURE__",
            &shell_single_quote(if state.self_signed_tls { "1" } else { "0" }),
        )
        .replace(
            "__NYATERMINAL_BAKED_STABLE__",
            &shell_single_quote(&stable_table),
        )
        .replace(
            "__NYATERMINAL_BAKED_BETA__",
            &shell_single_quote(&beta_table),
        )
}

fn shell_single_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\"'\"'"))
}

pub fn format_install_command(public_url: &str, token: &str, self_signed_tls: bool) -> String {
    let flags = if self_signed_tls { "-fsSLk" } else { "-fsSL" };
    let base = public_url.trim_end_matches('/');
    format!("curl {flags} {base}/install.sh | NYATERMINAL_JOIN_TOKEN={token} sh")
}

pub fn format_upgrade_command(public_url: &str, self_signed_tls: bool) -> String {
    let flags = if self_signed_tls { "-fsSLk" } else { "-fsSL" };
    let base = public_url.trim_end_matches('/');
    format!("curl {flags} {base}/install.sh | sh -s -- --upgrade")
}

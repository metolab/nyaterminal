//! Shared signed channel manifest fetcher & multi-source (GitHub / CNB / Custom) asset
//! downloader used uniformly by `nyaterminald`, `nyaterminal-relay`, and `nyaterminal-core`.
//!
//! Features:
//! - Happy Eyeballs concurrent racing on cold start for `UpdateSource::Auto` (GitHub vs CNB),
//!   caching the fastest verified mirror in-process (sticky preference) with instant fallback.
//! - Mandatory Ed25519 signature verification (`verify_channel_manifest`) against built-in and
//!   configured trusted public keys before trusting any manifest or asset metadata.
//! - Exact byte-size and SHA-256 streaming verification with cancellation support and structured
//!   error classification (`NetworkUnreachable` vs `SignatureInvalid` vs `ChecksumMismatch`).

use futures::StreamExt;
use nyaterminal_crypto::{verify_channel_manifest, CryptoError};
use nyaterminal_proto::{
    ChannelAsset, ChannelManifest, UpdateChannel, UpdateSource, UpgradeErrorCode, CHANNEL_BRANCH,
    DEFAULT_CNB_REPO, DEFAULT_GITHUB_REPO,
};
use sha2::{Digest, Sha256};
use std::io::Read;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{OnceLock, RwLock};
use std::time::{Duration, Instant};
use thiserror::Error;
use tokio::io::AsyncWriteExt;

const MAX_MANIFEST_BYTES: u64 = 1024 * 1024; // 1 MiB
const MAX_SIG_BYTES: u64 = 64 * 1024; // 64 KiB
const MANIFEST_TIMEOUT_SECS: u64 = 12;
const ASSET_TIMEOUT_SECS: u64 = 180;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MirrorKind {
    GitHub,
    Cnb,
    Custom(String),
}

impl MirrorKind {
    pub fn label(&self) -> String {
        match self {
            Self::GitHub => "github".into(),
            Self::Cnb => "cnb".into(),
            Self::Custom(u) => format!("custom({u})"),
        }
    }

    fn github_repo() -> String {
        std::env::var("NYATERMINAL_GITHUB_REPO")
            .ok()
            .map(|s| s.trim().trim_matches('/').to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| DEFAULT_GITHUB_REPO.to_string())
    }

    fn cnb_repo() -> String {
        std::env::var("NYATERMINAL_CNB_REPO")
            .ok()
            .map(|s| s.trim().trim_matches('/').to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| DEFAULT_CNB_REPO.to_string())
    }

    pub fn manifest_url(&self, component: &str, channel: UpdateChannel) -> String {
        let ch = channel.as_str();
        match self {
            Self::GitHub => {
                let repo = Self::github_repo();
                format!(
                    "https://raw.githubusercontent.com/{repo}/{CHANNEL_BRANCH}/v1/{component}/{ch}.json"
                )
            }
            Self::Cnb => {
                let repo = Self::cnb_repo();
                format!(
                    "https://cnb.cool/{repo}/-/git/raw/{CHANNEL_BRANCH}/v1/{component}/{ch}.json"
                )
            }
            Self::Custom(base) => {
                format!(
                    "{}/channels/v1/{component}/{ch}.json",
                    base.trim_end_matches('/')
                )
            }
        }
    }

    pub fn manifest_sig_url(&self, component: &str, channel: UpdateChannel) -> String {
        format!("{}.sig", self.manifest_url(component, channel))
    }

    pub fn asset_url(&self, tag: &str, filename: &str) -> String {
        match self {
            Self::GitHub => {
                let repo = Self::github_repo();
                format!("https://github.com/{repo}/releases/download/{tag}/{filename}")
            }
            Self::Cnb => {
                let repo = Self::cnb_repo();
                format!("https://cnb.cool/{repo}/-/releases/download/{tag}/{filename}")
            }
            Self::Custom(base) => {
                format!(
                    "{}/releases/download/{tag}/{filename}",
                    base.trim_end_matches('/')
                )
            }
        }
    }

    fn alternate_auto(&self) -> Option<Self> {
        match self {
            Self::GitHub => Some(Self::Cnb),
            Self::Cnb => Some(Self::GitHub),
            Self::Custom(_) => None,
        }
    }
}

#[derive(Debug, Clone)]
pub struct VerifiedManifestBundle {
    pub manifest: ChannelManifest,
    pub manifest_bytes: Vec<u8>,
    pub sig_bytes: Vec<u8>,
    pub resolved_mirror: MirrorKind,
}

#[derive(Debug, Error)]
pub enum UpdateFetchError {
    #[error("update source unreachable: {0}")]
    NetworkUnreachable(String),
    #[error("release signature verification failed: {0}")]
    SignatureInvalid(String),
    #[error("invalid channel manifest: {0}")]
    InvalidManifest(String),
    #[error("asset missing from manifest: {0}")]
    AssetMissing(String),
    #[error("SHA-256 mismatch: expected {expected}, got {actual}")]
    ChecksumMismatch { expected: String, actual: String },
    #[error("asset size mismatch: expected {expected} bytes, got {actual} bytes")]
    SizeMismatch { expected: u64, actual: u64 },
    #[error("download cancelled")]
    Cancelled,
    #[error("io error: {0}")]
    Io(String),
}

impl UpdateFetchError {
    pub fn error_code(&self) -> UpgradeErrorCode {
        match self {
            Self::NetworkUnreachable(_) => UpgradeErrorCode::NetworkUnreachable,
            Self::SignatureInvalid(_) => UpgradeErrorCode::SignatureInvalid,
            Self::ChecksumMismatch { .. } | Self::SizeMismatch { .. } => {
                UpgradeErrorCode::ChecksumMismatch
            }
            Self::Cancelled => UpgradeErrorCode::Cancelled,
            Self::InvalidManifest(_) | Self::AssetMissing(_) | Self::Io(_) => {
                UpgradeErrorCode::Internal
            }
        }
    }
}

static STICKY_MIRROR: OnceLock<RwLock<Option<MirrorKind>>> = OnceLock::new();

fn sticky_lock() -> &'static RwLock<Option<MirrorKind>> {
    STICKY_MIRROR.get_or_init(|| RwLock::new(None))
}

pub fn cached_fast_mirror() -> Option<MirrorKind> {
    sticky_lock().read().ok().and_then(|g| g.clone())
}

fn remember_fast_mirror(mirror: &MirrorKind) {
    if matches!(mirror, MirrorKind::GitHub | MirrorKind::Cnb) {
        if let Ok(mut g) = sticky_lock().write() {
            *g = Some(mirror.clone());
        }
    }
}

pub fn build_update_http_client(
    user_agent: &str,
    insecure_tls: bool,
    timeout_secs: u64,
) -> Result<reqwest::Client, UpdateFetchError> {
    reqwest::Client::builder()
        .danger_accept_invalid_certs(insecure_tls)
        .user_agent(user_agent)
        .connect_timeout(Duration::from_secs(8))
        .timeout(Duration::from_secs(timeout_secs))
        .build()
        .map_err(|e| UpdateFetchError::NetworkUnreachable(e.to_string()))
}

async fn fetch_single_verified_manifest(
    client: &reqwest::Client,
    mirror: MirrorKind,
    component: &str,
    channel: UpdateChannel,
    trusted_pubkeys: &[String],
) -> Result<VerifiedManifestBundle, UpdateFetchError> {
    let manifest_url = mirror.manifest_url(component, channel);
    let sig_url = mirror.manifest_sig_url(component, channel);

    let (manifest_res, sig_res) = tokio::join!(
        fetch_bytes_checked(client, &manifest_url, MAX_MANIFEST_BYTES),
        fetch_bytes_checked(client, &sig_url, MAX_SIG_BYTES),
    );
    let manifest_bytes = manifest_res?;
    let sig_bytes = sig_res?;

    let manifest = verify_channel_manifest(
        &manifest_bytes,
        &sig_bytes,
        component,
        channel.as_str(),
        trusted_pubkeys,
    )
    .map_err(|e| match e {
        CryptoError::SignatureInvalid => UpdateFetchError::SignatureInvalid(format!(
            "Ed25519 signature invalid for {manifest_url}"
        )),
        CryptoError::InvalidKey(msg) => {
            if msg.contains("no trusted") {
                UpdateFetchError::SignatureInvalid(msg)
            } else {
                UpdateFetchError::InvalidManifest(msg)
            }
        }
        other => UpdateFetchError::InvalidManifest(other.to_string()),
    })?;

    Ok(VerifiedManifestBundle {
        manifest,
        manifest_bytes,
        sig_bytes,
        resolved_mirror: mirror,
    })
}

/// Fetches and cryptographically verifies `v1/<component>/<channel>.json` (+ `.sig`).
/// In `UpdateSource::Auto` mode:
/// - If a sticky fastest mirror was previously discovered, tries it first and falls back on error.
/// - Otherwise runs Happy Eyeballs concurrent racing between GitHub and CNB, taking the first
///   verified response and caching that mirror as sticky.
pub async fn fetch_verified_manifest(
    component: &str,
    channel: UpdateChannel,
    source: &UpdateSource,
    trusted_pubkeys: &[String],
    user_agent: &str,
    insecure_tls: bool,
) -> Result<VerifiedManifestBundle, UpdateFetchError> {
    let client = build_update_http_client(user_agent, insecure_tls, MANIFEST_TIMEOUT_SECS)?;

    match source {
        UpdateSource::GitHub => {
            fetch_single_verified_manifest(
                &client,
                MirrorKind::GitHub,
                component,
                channel,
                trusted_pubkeys,
            )
            .await
        }
        UpdateSource::Cnb => {
            fetch_single_verified_manifest(
                &client,
                MirrorKind::Cnb,
                component,
                channel,
                trusted_pubkeys,
            )
            .await
        }
        UpdateSource::Custom(base) => {
            fetch_single_verified_manifest(
                &client,
                MirrorKind::Custom(base.clone()),
                component,
                channel,
                trusted_pubkeys,
            )
            .await
        }
        UpdateSource::Auto => {
            if let Some(sticky) = cached_fast_mirror() {
                match fetch_single_verified_manifest(
                    &client,
                    sticky.clone(),
                    component,
                    channel,
                    trusted_pubkeys,
                )
                .await
                {
                    Ok(bundle) => return Ok(bundle),
                    Err(first_err) => {
                        if let Some(alt) = sticky.alternate_auto() {
                            match fetch_single_verified_manifest(
                                &client,
                                alt.clone(),
                                component,
                                channel,
                                trusted_pubkeys,
                            )
                            .await
                            {
                                Ok(bundle) => {
                                    remember_fast_mirror(&bundle.resolved_mirror);
                                    return Ok(bundle);
                                }
                                Err(second_err) => {
                                    return Err(combine_auto_errors(first_err, second_err));
                                }
                            }
                        }
                        return Err(first_err);
                    }
                }
            }

            // Cold start: Happy Eyeballs concurrent race between GitHub and CNB.
            let gh_fut = Box::pin(fetch_single_verified_manifest(
                &client,
                MirrorKind::GitHub,
                component,
                channel,
                trusted_pubkeys,
            ));
            let cnb_fut = Box::pin(fetch_single_verified_manifest(
                &client,
                MirrorKind::Cnb,
                component,
                channel,
                trusted_pubkeys,
            ));

            match futures::future::select_ok([gh_fut, cnb_fut]).await {
                Ok((bundle, _remaining)) => {
                    remember_fast_mirror(&bundle.resolved_mirror);
                    Ok(bundle)
                }
                Err(last_err) => Err(last_err),
            }
        }
    }
}

fn combine_auto_errors(a: UpdateFetchError, b: UpdateFetchError) -> UpdateFetchError {
    match (&a, &b) {
        (UpdateFetchError::SignatureInvalid(_), _) => a,
        (_, UpdateFetchError::SignatureInvalid(_)) => b,
        _ => UpdateFetchError::NetworkUnreachable(format!("{a}; fallback failed: {b}")),
    }
}

/// Streams the verified platform asset referenced by `bundle` to `dest_path`, checking both exact
/// byte size and SHA-256 digest. In `UpdateSource::Auto`, automatically retries the alternate
/// mirror if the primary mirror hits a network failure.
#[allow(clippy::too_many_arguments)]
pub async fn download_verified_asset_to_file<F>(
    bundle: &VerifiedManifestBundle,
    source: &UpdateSource,
    os: &str,
    arch: &str,
    dest_path: &Path,
    max_bytes: u64,
    user_agent: &str,
    insecure_tls: bool,
    cancel: &AtomicBool,
    on_progress: F,
) -> Result<ChannelAsset, UpdateFetchError>
where
    F: Fn(u64, Option<u64>) + Clone + Send + Sync + 'static,
{
    let asset = bundle
        .manifest
        .asset_for(os, arch)
        .ok_or_else(|| {
            UpdateFetchError::AssetMissing(format!(
                "no release asset for {os}-{arch} in {} v{}",
                bundle.manifest.component, bundle.manifest.version
            ))
        })?
        .clone();

    if asset.size == 0 || asset.size > max_bytes {
        return Err(UpdateFetchError::InvalidManifest(format!(
            "asset '{}' size {} out of bounds (1..={max_bytes})",
            asset.filename, asset.size
        )));
    }

    let client = build_update_http_client(user_agent, insecure_tls, ASSET_TIMEOUT_SECS)?;
    let mut mirrors = vec![bundle.resolved_mirror.clone()];
    if matches!(source, UpdateSource::Auto) {
        if let Some(alt) = bundle.resolved_mirror.alternate_auto() {
            mirrors.push(alt);
        }
    }

    let mut last_err: Option<UpdateFetchError> = None;
    for mirror in mirrors {
        let url = mirror.asset_url(&bundle.manifest.tag, &asset.filename);
        match stream_and_verify_to_file(
            &client,
            &url,
            dest_path,
            &asset,
            max_bytes,
            cancel,
            on_progress.clone(),
        )
        .await
        {
            Ok(()) => {
                remember_fast_mirror(&mirror);
                return Ok(asset);
            }
            Err(UpdateFetchError::Cancelled) => return Err(UpdateFetchError::Cancelled),
            Err(e @ UpdateFetchError::NetworkUnreachable(_)) => {
                let _ = tokio::fs::remove_file(dest_path).await;
                last_err = Some(e);
            }
            Err(e) => {
                let _ = tokio::fs::remove_file(dest_path).await;
                return Err(e);
            }
        }
    }

    Err(last_err.unwrap_or_else(|| {
        UpdateFetchError::NetworkUnreachable("all update mirrors failed".into())
    }))
}

/// Downloads the verified platform asset into memory (used by Client E2EE Push fallback).
pub async fn download_verified_asset_bytes(
    bundle: &VerifiedManifestBundle,
    source: &UpdateSource,
    os: &str,
    arch: &str,
    max_bytes: u64,
    user_agent: &str,
    insecure_tls: bool,
) -> Result<(ChannelAsset, Vec<u8>), UpdateFetchError> {
    let asset = bundle
        .manifest
        .asset_for(os, arch)
        .ok_or_else(|| {
            UpdateFetchError::AssetMissing(format!(
                "no release asset for {os}-{arch} in {} v{}",
                bundle.manifest.component, bundle.manifest.version
            ))
        })?
        .clone();

    if asset.size == 0 || asset.size > max_bytes {
        return Err(UpdateFetchError::InvalidManifest(format!(
            "asset '{}' size {} out of bounds (1..={max_bytes})",
            asset.filename, asset.size
        )));
    }

    let client = build_update_http_client(user_agent, insecure_tls, ASSET_TIMEOUT_SECS)?;
    let mut mirrors = vec![bundle.resolved_mirror.clone()];
    if matches!(source, UpdateSource::Auto) {
        if let Some(alt) = bundle.resolved_mirror.alternate_auto() {
            mirrors.push(alt);
        }
    }

    let mut last_err: Option<UpdateFetchError> = None;
    for mirror in mirrors {
        let url = mirror.asset_url(&bundle.manifest.tag, &asset.filename);
        match fetch_bytes_checked(&client, &url, max_bytes).await {
            Ok(bytes) => {
                if bytes.len() as u64 != asset.size {
                    return Err(UpdateFetchError::SizeMismatch {
                        expected: asset.size,
                        actual: bytes.len() as u64,
                    });
                }
                let actual_sha = hex::encode(Sha256::digest(&bytes));
                let expected_sha = asset.sha256.trim().to_ascii_lowercase();
                if actual_sha != expected_sha {
                    return Err(UpdateFetchError::ChecksumMismatch {
                        expected: expected_sha,
                        actual: actual_sha,
                    });
                }
                remember_fast_mirror(&mirror);
                return Ok((asset, bytes));
            }
            Err(e @ UpdateFetchError::NetworkUnreachable(_)) => {
                last_err = Some(e);
            }
            Err(e) => return Err(e),
        }
    }

    Err(last_err.unwrap_or_else(|| {
        UpdateFetchError::NetworkUnreachable("all update mirrors failed".into())
    }))
}

async fn fetch_bytes_checked(
    client: &reqwest::Client,
    url: &str,
    max_bytes: u64,
) -> Result<Vec<u8>, UpdateFetchError> {
    let resp = client
        .get(url)
        .send()
        .await
        .map_err(|e| UpdateFetchError::NetworkUnreachable(format!("GET {url}: {e}")))?;
    if !resp.status().is_success() {
        return Err(UpdateFetchError::NetworkUnreachable(format!(
            "HTTP {} for {url}",
            resp.status()
        )));
    }
    if let Some(len) = resp.content_length() {
        if len > max_bytes {
            return Err(UpdateFetchError::InvalidManifest(format!(
                "response too large ({len} bytes) for {url}"
            )));
        }
    }
    let bytes = resp
        .bytes()
        .await
        .map_err(|e| UpdateFetchError::NetworkUnreachable(format!("read {url}: {e}")))?;
    if bytes.len() as u64 > max_bytes {
        return Err(UpdateFetchError::InvalidManifest(format!(
            "response exceeded {max_bytes} bytes for {url}"
        )));
    }
    Ok(bytes.to_vec())
}

async fn stream_and_verify_to_file<F>(
    client: &reqwest::Client,
    url: &str,
    dest_path: &Path,
    asset: &ChannelAsset,
    max_bytes: u64,
    cancel: &AtomicBool,
    on_progress: F,
) -> Result<(), UpdateFetchError>
where
    F: Fn(u64, Option<u64>),
{
    let resp = client
        .get(url)
        .send()
        .await
        .map_err(|e| UpdateFetchError::NetworkUnreachable(format!("GET {url}: {e}")))?;
    if !resp.status().is_success() {
        return Err(UpdateFetchError::NetworkUnreachable(format!(
            "HTTP {} downloading {url}",
            resp.status()
        )));
    }
    let total = resp.content_length().or(Some(asset.size));
    if let Some(len) = total {
        if len > max_bytes {
            return Err(UpdateFetchError::InvalidManifest(format!(
                "archive size {len} exceeds limit {max_bytes}"
            )));
        }
    }

    let mut file = tokio::fs::File::create(dest_path)
        .await
        .map_err(|e| UpdateFetchError::Io(e.to_string()))?;
    let mut stream = resp.bytes_stream();
    let mut hasher = Sha256::new();
    let mut downloaded = 0u64;
    let mut last_emit = Instant::now();
    let mut last_bytes = 0u64;

    while let Some(chunk_res) = stream.next().await {
        if cancel.load(Ordering::Acquire) {
            return Err(UpdateFetchError::Cancelled);
        }
        let chunk = chunk_res
            .map_err(|e| UpdateFetchError::NetworkUnreachable(format!("download read error: {e}")))?;
        downloaded = downloaded.saturating_add(chunk.len() as u64);
        if downloaded > max_bytes {
            return Err(UpdateFetchError::SizeMismatch {
                expected: asset.size,
                actual: downloaded,
            });
        }
        hasher.update(&chunk);
        file.write_all(&chunk)
            .await
            .map_err(|e| UpdateFetchError::Io(e.to_string()))?;

        if downloaded.saturating_sub(last_bytes) >= 256 * 1024
            || last_emit.elapsed() >= Duration::from_millis(200)
        {
            on_progress(downloaded, total);
            last_bytes = downloaded;
            last_emit = Instant::now();
        }
    }

    file.flush()
        .await
        .map_err(|e| UpdateFetchError::Io(e.to_string()))?;
    on_progress(downloaded, total);

    if downloaded != asset.size {
        return Err(UpdateFetchError::SizeMismatch {
            expected: asset.size,
            actual: downloaded,
        });
    }
    let actual_sha = hex::encode(hasher.finalize());
    let expected_sha = asset.sha256.trim().to_ascii_lowercase();
    if actual_sha != expected_sha {
        return Err(UpdateFetchError::ChecksumMismatch {
            expected: expected_sha,
            actual: actual_sha,
        });
    }
    Ok(())
}

pub fn sha256_file_hex(path: &Path) -> Result<String, UpdateFetchError> {
    let mut file = std::fs::File::open(path).map_err(|e| UpdateFetchError::Io(e.to_string()))?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 32 * 1024];
    loop {
        let n = file
            .read(&mut buf)
            .map_err(|e| UpdateFetchError::Io(e.to_string()))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex::encode(hasher.finalize()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mirror_url_templates_match_github_cnb_and_custom() {
        let gh = MirrorKind::GitHub;
        assert!(gh
            .manifest_url("host", UpdateChannel::Stable)
            .ends_with("/channels/v1/host/stable.json"));
        assert!(gh
            .asset_url("host-v0.3.0", "nyaterminald-0.3.0-linux-x86_64.tar.gz")
            .ends_with("/releases/download/host-v0.3.0/nyaterminald-0.3.0-linux-x86_64.tar.gz"));

        let cnb = MirrorKind::Cnb;
        assert!(cnb
            .manifest_url("host", UpdateChannel::Beta)
            .ends_with("/-/git/raw/channels/v1/host/beta.json"));
        assert!(cnb
            .asset_url("host-v0.3.0-beta.1", "nyaterminald-0.3.0-beta.1-darwin-aarch64.tar.gz")
            .ends_with("/-/releases/download/host-v0.3.0-beta.1/nyaterminald-0.3.0-beta.1-darwin-aarch64.tar.gz"));

        let custom = MirrorKind::Custom("http://127.0.0.1:9000/".into());
        assert_eq!(
            custom.manifest_url("relay", UpdateChannel::Stable),
            "http://127.0.0.1:9000/channels/v1/relay/stable.json"
        );
        assert_eq!(
            custom.asset_url("relay-v0.3.0", "nyaterminal-relay-0.3.0-linux-x86_64.tar.gz"),
            "http://127.0.0.1:9000/releases/download/relay-v0.3.0/nyaterminal-relay-0.3.0-linux-x86_64.tar.gz"
        );
    }
}

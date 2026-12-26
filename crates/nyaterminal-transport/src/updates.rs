//! Shared signed channel manifest fetcher & multi-source (GitHub / CNB / Custom) asset
//! downloader used uniformly by `nyaterminald`, `nyaterminal-relay`, and `nyaterminal-core`.
//!
//! Security & reliability guarantees:
//! - Public mirrors (`GitHub` / `Cnb`) ALWAYS enforce strict TLS verification and reject
//!   HTTPS -> HTTP redirect downgrades regardless of any local self-signed relay flag.
//! - `UpdateSource::Auto` queries both mirrors concurrently (within a short 800ms freshness window)
//!   and picks the newest verified manifest (`release_seq` / SemVer) rather than blindly locking
//!   onto a stale fast mirror; sticky mirror preference expires after 30 minutes and clears on error.
//! - Streaming byte-cap enforcement prevents chunked-encoding OOM; asset downloads write to a unique
//!   temporary file with RAII cleanup, exact size cap, `sync_all()`, and atomic `rename()`.

use futures::StreamExt;
use nyaterminal_crypto::{CryptoError, verify_channel_manifest};
use nyaterminal_proto::{
    CHANNEL_BRANCH, ChannelAsset, ChannelManifest, DEFAULT_CNB_REPO, DEFAULT_GITHUB_REPO,
    UpdateChannel, UpdateSource, UpgradeErrorCode, compare_semver,
};
use parking_lot::RwLock;
use sha2::{Digest, Sha256};
use std::cmp::Ordering as CmpOrdering;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};
use thiserror::Error;
use tokio::io::AsyncWriteExt;

const MAX_MANIFEST_BYTES: u64 = 1024 * 1024; // 1 MiB
const MAX_SIG_BYTES: u64 = 64 * 1024; // 64 KiB
const MANIFEST_TIMEOUT_SECS: u64 = 12;
const ASSET_READ_TIMEOUT_SECS: u64 = 25;
const AUTO_FRESHNESS_GRACE_MS: u64 = 800;
const STICKY_MIRROR_TTL: Duration = Duration::from_secs(30 * 60);

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MirrorKind {
    GitHub,
    Cnb,
    Custom(String),
}

fn is_valid_repo_slug(slug: &str) -> bool {
    let Some((owner, repo)) = slug.split_once('/') else {
        return false;
    };
    let valid_part = |p: &str| {
        !p.is_empty()
            && p != "."
            && p != ".."
            && !p.contains("..")
            && p.bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
    };
    !repo.contains('/') && valid_part(owner) && valid_part(repo)
}

impl MirrorKind {
    pub fn label(&self) -> String {
        match self {
            Self::GitHub => "github".into(),
            Self::Cnb => "cnb".into(),
            Self::Custom(u) => format!("custom({u})"),
        }
    }

    pub fn is_public_mirror(&self) -> bool {
        matches!(self, Self::GitHub | Self::Cnb)
    }

    fn github_repo() -> String {
        std::env::var("NYATERMINAL_GITHUB_REPO")
            .ok()
            .map(|s| s.trim().trim_matches('/').to_string())
            .filter(|s| is_valid_repo_slug(s))
            .unwrap_or_else(|| DEFAULT_GITHUB_REPO.to_string())
    }

    fn cnb_repo() -> String {
        std::env::var("NYATERMINAL_CNB_REPO")
            .ok()
            .map(|s| s.trim().trim_matches('/').to_string())
            .filter(|s| is_valid_repo_slug(s))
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

struct StickyEntry {
    mirror: MirrorKind,
    recorded_at: Instant,
}

static STICKY_MIRROR: OnceLock<RwLock<Option<StickyEntry>>> = OnceLock::new();

fn sticky_lock() -> &'static RwLock<Option<StickyEntry>> {
    STICKY_MIRROR.get_or_init(|| RwLock::new(None))
}

pub fn cached_fast_mirror() -> Option<MirrorKind> {
    let guard = sticky_lock().read();
    guard.as_ref().and_then(|e| {
        if e.recorded_at.elapsed() <= STICKY_MIRROR_TTL {
            Some(e.mirror.clone())
        } else {
            None
        }
    })
}

pub fn clear_sticky_mirror() {
    *sticky_lock().write() = None;
}

fn remember_fast_mirror(mirror: &MirrorKind) {
    if mirror.is_public_mirror() {
        *sticky_lock().write() = Some(StickyEntry {
            mirror: mirror.clone(),
            recorded_at: Instant::now(),
        });
    }
}

fn no_https_downgrade_redirect() -> reqwest::redirect::Policy {
    reqwest::redirect::Policy::custom(|attempt| {
        if attempt.previous().len() >= 8 {
            return attempt.error("too many redirects");
        }
        if let Some(prev) = attempt.previous().last()
            && prev.scheme() == "https"
            && attempt.url().scheme() != "https"
        {
            return attempt.error("refusing HTTPS to HTTP redirect downgrade");
        }
        attempt.follow()
    })
}

static SHARED_STRICT_MANIFEST_CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
static SHARED_STRICT_ASSET_CLIENT: OnceLock<reqwest::Client> = OnceLock::new();

fn shared_public_client(is_asset: bool) -> Result<reqwest::Client, UpdateFetchError> {
    if is_asset {
        if let Some(c) = SHARED_STRICT_ASSET_CLIENT.get() {
            return Ok(c.clone());
        }
        let c = reqwest::Client::builder()
            .danger_accept_invalid_certs(false)
            .redirect(no_https_downgrade_redirect())
            .user_agent("nyaterminal-updater")
            .connect_timeout(Duration::from_secs(8))
            .read_timeout(Duration::from_secs(ASSET_READ_TIMEOUT_SECS))
            .build()
            .map_err(|e| UpdateFetchError::NetworkUnreachable(e.to_string()))?;
        let _ = SHARED_STRICT_ASSET_CLIENT.set(c.clone());
        Ok(c)
    } else {
        if let Some(c) = SHARED_STRICT_MANIFEST_CLIENT.get() {
            return Ok(c.clone());
        }
        let c = reqwest::Client::builder()
            .danger_accept_invalid_certs(false)
            .redirect(no_https_downgrade_redirect())
            .user_agent("nyaterminal-updater")
            .connect_timeout(Duration::from_secs(8))
            .read_timeout(Duration::from_secs(MANIFEST_TIMEOUT_SECS))
            .timeout(Duration::from_secs(MANIFEST_TIMEOUT_SECS))
            .build()
            .map_err(|e| UpdateFetchError::NetworkUnreachable(e.to_string()))?;
        let _ = SHARED_STRICT_MANIFEST_CLIENT.set(c.clone());
        Ok(c)
    }
}

pub fn build_update_http_client(
    user_agent: &str,
    insecure_tls: bool,
    timeout_secs: u64,
) -> Result<reqwest::Client, UpdateFetchError> {
    reqwest::Client::builder()
        .danger_accept_invalid_certs(insecure_tls)
        .redirect(no_https_downgrade_redirect())
        .user_agent(user_agent)
        .connect_timeout(Duration::from_secs(8))
        .read_timeout(Duration::from_secs(
            timeout_secs.min(ASSET_READ_TIMEOUT_SECS),
        ))
        .timeout(Duration::from_secs(timeout_secs))
        .build()
        .map_err(|e| UpdateFetchError::NetworkUnreachable(e.to_string()))
}

fn client_for_mirror(
    mirror: &MirrorKind,
    user_agent: &str,
    insecure_tls: bool,
    is_asset: bool,
) -> Result<reqwest::Client, UpdateFetchError> {
    // Public mirrors (GitHub/CNB) NEVER honor `insecure_tls`!
    if mirror.is_public_mirror() {
        return shared_public_client(is_asset);
    }
    let timeout = if is_asset { 300 } else { MANIFEST_TIMEOUT_SECS };
    build_update_http_client(user_agent, insecure_tls, timeout)
}

fn compare_manifest_freshness(a: &ChannelManifest, b: &ChannelManifest) -> CmpOrdering {
    if let (Some(sa), Some(sb)) = (a.release_seq, b.release_seq) {
        let ord = sa.cmp(&sb);
        if ord != CmpOrdering::Equal {
            return ord;
        }
    }
    if let Some(ord) = compare_semver(&a.version, &b.version)
        && ord != CmpOrdering::Equal
    {
        return ord;
    }
    a.published_at.cmp(&b.published_at)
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
/// In `UpdateSource::Auto`, queries GitHub and CNB concurrently within a short grace window
/// and picks the **newest** verified manifest (preventing a fast-but-stale mirror from pinning
/// users to an outdated release), while preserving `SignatureInvalid` errors.
pub async fn fetch_verified_manifest(
    component: &str,
    channel: UpdateChannel,
    source: &UpdateSource,
    trusted_pubkeys: &[String],
    user_agent: &str,
    insecure_tls: bool,
) -> Result<VerifiedManifestBundle, UpdateFetchError> {
    match source {
        UpdateSource::GitHub => {
            let client = client_for_mirror(&MirrorKind::GitHub, user_agent, false, false)?;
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
            let client = client_for_mirror(&MirrorKind::Cnb, user_agent, false, false)?;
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
            let mirror = MirrorKind::Custom(base.clone());
            let client = client_for_mirror(&mirror, user_agent, insecure_tls, false)?;
            fetch_single_verified_manifest(&client, mirror, component, channel, trusted_pubkeys)
                .await
        }
        UpdateSource::Auto => {
            let client = shared_public_client(false)?;
            type ManifestFuture<'a> = std::pin::Pin<
                Box<
                    dyn std::future::Future<
                            Output = Result<VerifiedManifestBundle, UpdateFetchError>,
                        > + Send
                        + 'a,
                >,
            >;
            let mut gh_fut: ManifestFuture<'_> = Box::pin(fetch_single_verified_manifest(
                &client,
                MirrorKind::GitHub,
                component,
                channel,
                trusted_pubkeys,
            ));
            let mut cnb_fut: ManifestFuture<'_> = Box::pin(fetch_single_verified_manifest(
                &client,
                MirrorKind::Cnb,
                component,
                channel,
                trusted_pubkeys,
            ));

            // Race both mirrors; when the first finishes, wait briefly (<= 800ms) for the second
            // so we pick the newest verified manifest if one mirror is lagging behind.
            let (first_res, second_fut) = tokio::select! {
                r = &mut gh_fut => (r, cnb_fut),
                r = &mut cnb_fut => (r, gh_fut),
            };

            match first_res {
                Ok(first_bundle) => {
                    let second_opt = tokio::time::timeout(
                        Duration::from_millis(AUTO_FRESHNESS_GRACE_MS),
                        second_fut,
                    )
                    .await
                    .ok();
                    if let Some(Ok(second_bundle)) = second_opt {
                        let cmp = compare_manifest_freshness(
                            &second_bundle.manifest,
                            &first_bundle.manifest,
                        );
                        if cmp == CmpOrdering::Greater {
                            remember_fast_mirror(&second_bundle.resolved_mirror);
                            return Ok(second_bundle);
                        }
                    }
                    remember_fast_mirror(&first_bundle.resolved_mirror);
                    Ok(first_bundle)
                }
                Err(first_err) => match second_fut.await {
                    Ok(second_bundle) => {
                        remember_fast_mirror(&second_bundle.resolved_mirror);
                        Ok(second_bundle)
                    }
                    Err(second_err) => {
                        clear_sticky_mirror();
                        Err(combine_auto_errors(first_err, second_err))
                    }
                },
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

struct TempFileGuard(Option<PathBuf>);

impl TempFileGuard {
    fn new(path: PathBuf) -> Self {
        Self(Some(path))
    }

    fn disarm(&mut self) {
        self.0 = None;
    }
}

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        if let Some(p) = self.0.take() {
            let _ = std::fs::remove_file(p);
        }
    }
}

/// Streams the verified platform asset referenced by `bundle` to `dest_path` atomically via a
/// unique sibling temp file, checking exact byte size and SHA-256 digest. In `UpdateSource::Auto`,
/// automatically retries the alternate mirror on network or checksum/size mismatch errors.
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

    // Always try the mirror that served the verified manifest first so we never hit a lagging
    // mirror with a 404 before falling back to the alternate mirror.
    let mut mirrors = vec![bundle.resolved_mirror.clone()];
    if matches!(source, UpdateSource::Auto)
        && let Some(alt) = bundle.resolved_mirror.alternate_auto()
    {
        mirrors.push(alt);
    }

    let mut last_err: Option<UpdateFetchError> = None;
    for mirror in mirrors {
        let client = client_for_mirror(&mirror, user_agent, insecure_tls, true)?;
        let url = mirror.asset_url(&bundle.manifest.tag, &asset.filename);
        match stream_and_verify_to_file(
            &client,
            &url,
            dest_path,
            &asset,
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
            Err(
                e @ (UpdateFetchError::NetworkUnreachable(_)
                | UpdateFetchError::ChecksumMismatch { .. }
                | UpdateFetchError::SizeMismatch { .. }),
            ) => {
                clear_sticky_mirror();
                last_err = Some(e);
            }
            Err(e) => return Err(e),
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

    let mut mirrors = vec![bundle.resolved_mirror.clone()];
    if matches!(source, UpdateSource::Auto)
        && let Some(alt) = bundle.resolved_mirror.alternate_auto()
    {
        mirrors.push(alt);
    }

    let mut last_err: Option<UpdateFetchError> = None;
    for mirror in mirrors {
        let client = client_for_mirror(&mirror, user_agent, insecure_tls, true)?;
        let url = mirror.asset_url(&bundle.manifest.tag, &asset.filename);
        match fetch_bytes_checked(&client, &url, asset.size).await {
            Ok(bytes) => {
                if bytes.len() as u64 != asset.size {
                    clear_sticky_mirror();
                    last_err = Some(UpdateFetchError::SizeMismatch {
                        expected: asset.size,
                        actual: bytes.len() as u64,
                    });
                    continue;
                }
                let actual_sha = hex::encode(Sha256::digest(&bytes));
                let expected_sha = asset.sha256.trim().to_ascii_lowercase();
                if actual_sha != expected_sha {
                    clear_sticky_mirror();
                    last_err = Some(UpdateFetchError::ChecksumMismatch {
                        expected: expected_sha,
                        actual: actual_sha,
                    });
                    continue;
                }
                remember_fast_mirror(&mirror);
                return Ok((asset, bytes));
            }
            Err(UpdateFetchError::InvalidManifest(_)) => {
                // `fetch_bytes_checked` only returns `InvalidManifest` when the mirror body
                // exceeds `asset.size` (e.g., an HTTP 200 CDN/portal error page); fall back
                // to the alternate mirror consistently with `stream_and_verify_to_file`.
                clear_sticky_mirror();
                last_err = Some(UpdateFetchError::SizeMismatch {
                    expected: asset.size,
                    actual: asset.size.saturating_add(1),
                });
            }
            Err(
                e @ (UpdateFetchError::NetworkUnreachable(_)
                | UpdateFetchError::SizeMismatch { .. }),
            ) => {
                clear_sticky_mirror();
                last_err = Some(e);
            }
            Err(e) => return Err(e),
        }
    }

    Err(last_err.unwrap_or_else(|| {
        UpdateFetchError::NetworkUnreachable("all update mirrors failed".into())
    }))
}

/// Streams an HTTP response body into memory while strictly enforcing `max_bytes` on every chunk
/// (prevents OOM DoS from chunked responses without `Content-Length`).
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
    if let Some(len) = resp.content_length()
        && len > max_bytes
    {
        return Err(UpdateFetchError::InvalidManifest(format!(
            "response too large ({len} bytes) for {url}"
        )));
    }
    let initial_cap = resp
        .content_length()
        .map(|l| (l as usize).min(64 * 1024))
        .unwrap_or(4096);
    let mut out = Vec::with_capacity(initial_cap);
    let mut stream = resp.bytes_stream();
    while let Some(chunk_res) = stream.next().await {
        let chunk = chunk_res
            .map_err(|e| UpdateFetchError::NetworkUnreachable(format!("read {url}: {e}")))?;
        let next_len = (out.len() as u64).saturating_add(chunk.len() as u64);
        if next_len > max_bytes {
            return Err(UpdateFetchError::InvalidManifest(format!(
                "response exceeded {max_bytes} bytes for {url}"
            )));
        }
        out.extend_from_slice(&chunk);
    }
    Ok(out)
}

async fn poll_cancelled(cancel: &AtomicBool) {
    while !cancel.load(Ordering::Acquire) {
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

async fn stream_and_verify_to_file<F>(
    client: &reqwest::Client,
    url: &str,
    dest_path: &Path,
    asset: &ChannelAsset,
    cancel: &AtomicBool,
    on_progress: F,
) -> Result<(), UpdateFetchError>
where
    F: Fn(u64, Option<u64>),
{
    if cancel.load(Ordering::Acquire) {
        return Err(UpdateFetchError::Cancelled);
    }
    let resp = tokio::select! {
        biased;
        _ = poll_cancelled(cancel) => return Err(UpdateFetchError::Cancelled),
        res = client.get(url).send() => res
            .map_err(|e| UpdateFetchError::NetworkUnreachable(format!("GET {url}: {e}")))?,
    };
    if !resp.status().is_success() {
        return Err(UpdateFetchError::NetworkUnreachable(format!(
            "HTTP {} downloading {url}",
            resp.status()
        )));
    }
    if let Some(len) = resp.content_length()
        && len != asset.size
    {
        return Err(UpdateFetchError::SizeMismatch {
            expected: asset.size,
            actual: len,
        });
    }

    let parent = dest_path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let fname = dest_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("asset.bin");
    let tmp_path = parent.join(format!(".{fname}.dl.{}", ulid::Ulid::new()));
    let mut guard = TempFileGuard::new(tmp_path.clone());

    let mut open_opts = tokio::fs::OpenOptions::new();
    open_opts.create_new(true).write(true);
    #[cfg(unix)]
    {
        open_opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    }
    let mut file = open_opts
        .open(&tmp_path)
        .await
        .map_err(|e| UpdateFetchError::Io(e.to_string()))?;

    let mut stream = resp.bytes_stream();
    let mut hasher = Sha256::new();
    let mut downloaded = 0u64;
    let mut last_emit = Instant::now();
    let mut last_bytes = 0u64;
    let cancelled = poll_cancelled(cancel);
    tokio::pin!(cancelled);

    loop {
        let next = tokio::select! {
            biased;
            _ = &mut cancelled => return Err(UpdateFetchError::Cancelled),
            item = stream.next() => item,
        };
        let Some(chunk_res) = next else {
            break;
        };
        let chunk = chunk_res.map_err(|e| {
            UpdateFetchError::NetworkUnreachable(format!("download read error: {e}"))
        })?;
        downloaded = downloaded.saturating_add(chunk.len() as u64);
        if downloaded > asset.size {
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
            on_progress(downloaded, Some(asset.size));
            last_bytes = downloaded;
            last_emit = Instant::now();
        }
    }

    file.sync_all()
        .await
        .map_err(|e| UpdateFetchError::Io(e.to_string()))?;
    drop(file);
    on_progress(downloaded, Some(asset.size));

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

    tokio::fs::rename(&tmp_path, dest_path)
        .await
        .map_err(|e| UpdateFetchError::Io(e.to_string()))?;
    guard.disarm();
    Ok(())
}

/// Synchronous SHA-256 file helper (call inside `spawn_blocking` from async contexts!).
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

/// Non-blocking async wrapper for [`sha256_file_hex`] running on Tokio's blocking pool.
pub async fn sha256_file_hex_async(path: PathBuf) -> Result<String, UpdateFetchError> {
    tokio::task::spawn_blocking(move || sha256_file_hex(&path))
        .await
        .map_err(|e| UpdateFetchError::Io(format!("sha256 task failed: {e}")))?
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mirror_url_templates_match_github_cnb_and_custom() {
        let gh = MirrorKind::GitHub;
        assert!(
            gh.manifest_url("host", UpdateChannel::Stable)
                .ends_with("/channels/v1/host/stable.json")
        );
        assert!(
            gh.asset_url("host-v0.3.0", "nyaterminald-0.3.0-linux-x86_64.tar.gz")
                .ends_with("/releases/download/host-v0.3.0/nyaterminald-0.3.0-linux-x86_64.tar.gz")
        );

        let cnb = MirrorKind::Cnb;
        assert!(
            cnb.manifest_url("host", UpdateChannel::Beta)
                .ends_with("/-/git/raw/channels/v1/host/beta.json")
        );
        assert!(cnb
            .asset_url(
                "host-v0.3.0-beta.1",
                "nyaterminald-0.3.0-beta.1-darwin-aarch64.tar.gz"
            )
            .ends_with(
                "/-/releases/download/host-v0.3.0-beta.1/nyaterminald-0.3.0-beta.1-darwin-aarch64.tar.gz"
            ));

        let custom = MirrorKind::Custom("http://127.0.0.1:9000/".into());
        assert_eq!(
            custom.manifest_url("relay", UpdateChannel::Stable),
            "http://127.0.0.1:9000/channels/v1/relay/stable.json"
        );
        assert_eq!(
            custom.asset_url(
                "relay-v0.3.0",
                "nyaterminal-relay-0.3.0-linux-x86_64.tar.gz"
            ),
            "http://127.0.0.1:9000/releases/download/relay-v0.3.0/nyaterminal-relay-0.3.0-linux-x86_64.tar.gz"
        );
    }

    #[test]
    fn repo_slug_validation_rejects_injection() {
        assert!(is_valid_repo_slug("metolab/nyaterminal"));
        assert!(!is_valid_repo_slug("evil.com/foo/bar"));
        assert!(!is_valid_repo_slug("metolab/../evil"));
        assert!(!is_valid_repo_slug("metolab/repo?x=1"));
    }
}

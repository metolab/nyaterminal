//! Client-side daemon upgrade orchestration with seamless backward compatibility:
//! - For `nyaterminald >= 0.2.3`: uses native E2EE RPCs (`GetHostInfo`, `PrepareUpgradeUpload`,
//!   `StartUpgrade`, `CancelUpgrade`) with zero-downtime CBOR handoff and automatic rollback.
//! - For legacy `nyaterminald < 0.2.3` (e.g. deployed `v0.2.2` hosts that predate native upgrade
//!   RPCs): NEVER sends unknown `RpcOp` variants (which would fail `LaneFrame` postcard decoding
//!   and wedge `LaneId::CONTROL`); instead performs an automatic E2EE bootstrap upgrade over
//!   `v0.2.2`-compatible `CreateWindow` + paced `StartUpload` + zero-downtime `nyaterminald upgrade`.

use crate::fleet::{DownloadedReleaseBundle, FleetEngine};
use crate::peer::TerminalStreamEvent;
use anyhow::{anyhow, Result};
use nyaterminal_proto::{
    AutoUpgradePolicy, ConflictPolicy, DaemonUpgradeProgress, HostRuntimeInfo, NodeId,
    StartUpgradeRequest, StartUpgradeResponse, UpgradeArchiveFormat, UpgradeSource, UpgradeStage,
    LABEL_GROUP, PROTOCOL_VERSION,
};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::path::Path;
use std::time::Duration;
use tracing::{info, warn};

/// First daemon version implementing native `RpcOp::GetHostInfo`, `PrepareUpgradeUpload`,
/// `StartUpgrade`, and `CancelUpgrade`.
pub const NATIVE_UPGRADE_MIN_VERSION: &str = "0.2.3";
pub const DEFAULT_GITHUB_REPO: &str = "metolab/nyaterminal";

pub fn normalize_version_str(raw: &str) -> String {
    raw.trim()
        .trim_start_matches('v')
        .trim_start_matches('V')
        .to_string()
}

pub fn compare_semver_str(a: &str, b: &str) -> Option<std::cmp::Ordering> {
    fn parse(raw: &str) -> Option<(u64, u64, u64, Option<String>)> {
        let norm = normalize_version_str(raw);
        if norm.is_empty() {
            return None;
        }
        let no_build = norm.split('+').next().unwrap_or(&norm);
        let (core, pre) = match no_build.split_once('-') {
            Some((c, p)) => (c, Some(p.to_string())),
            None => (no_build, None),
        };
        let mut parts = core.split('.');
        let major = parts.next()?.parse::<u64>().ok()?;
        let minor = parts.next()?.parse::<u64>().ok()?;
        let patch = parts.next()?.parse::<u64>().ok()?;
        if parts.next().is_some() {
            return None;
        }
        Some((major, minor, patch, pre))
    }

    let va = parse(a)?;
    let vb = parse(b)?;
    let core_ord = (va.0, va.1, va.2).cmp(&(vb.0, vb.1, vb.2));
    if core_ord != std::cmp::Ordering::Equal {
        return Some(core_ord);
    }
    Some(match (&va.3, &vb.3) {
        (None, None) => std::cmp::Ordering::Equal,
        (None, Some(_)) => std::cmp::Ordering::Greater,
        (Some(_), None) => std::cmp::Ordering::Less,
        (Some(pa), Some(pb)) => pa.cmp(pb),
    })
}

/// Returns true iff `version` is `>= NATIVE_UPGRADE_MIN_VERSION` (`0.2.3`).
pub fn node_supports_native_upgrade(version: Option<&str>) -> bool {
    let Some(ver) = version else {
        return false;
    };
    matches!(
        compare_semver_str(ver, NATIVE_UPGRADE_MIN_VERSION),
        Some(std::cmp::Ordering::Equal | std::cmp::Ordering::Greater)
    )
}

fn shell_single_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\"'\"'"))
}

fn strip_ansi(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == 0x1b {
            i += 1;
            if i < bytes.len() && bytes[i] == b'[' {
                i += 1;
                while i < bytes.len() && !(0x40..=0x7e).contains(&bytes[i]) {
                    i += 1;
                }
                if i < bytes.len() {
                    i += 1;
                }
            } else if i < bytes.len() && bytes[i] == b']' {
                i += 1;
                while i < bytes.len() {
                    if bytes[i] == 0x07 {
                        i += 1;
                        break;
                    }
                    if bytes[i] == 0x1b && i + 1 < bytes.len() && bytes[i + 1] == b'\\' {
                        i += 2;
                        break;
                    }
                    i += 1;
                }
            }
            continue;
        }
        if bytes[i] != b'\r' {
            out.push(bytes[i]);
        }
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn extract_last_meaningful_line(output: &str) -> String {
    let clean = strip_ansi(output);
    clean
        .lines()
        .map(str::trim)
        .rev()
        .find(|l| !l.is_empty() && !l.starts_with("NYA_"))
        .unwrap_or("upgrade script exited with error")
        .to_string()
}

#[derive(Debug, Clone)]
struct LegacyHostProbe {
    os: String,
    arch: String,
    exe_path: String,
    version: String,
    pid: u32,
    generation: u64,
    can_replace_exe: bool,
}

impl FleetEngine {
    pub async fn supports_native_upgrade(&self, node_id: &NodeId) -> bool {
        if node_id.0 == "local" {
            return true;
        }
        let ver = self
            .node_info_cached(node_id)
            .await
            .and_then(|n| n.version);
        node_supports_native_upgrade(ver.as_deref())
    }

    /// Queries host runtime info using native `RpcOp::GetHostInfo` on `>= 0.2.3` hosts and
    /// a non-invasive ephemeral shell probe on legacy `< 0.2.3` hosts (never sending unknown RPCs).
    pub async fn get_host_info_compat(&self, node_id: &NodeId) -> Result<HostRuntimeInfo> {
        if self.supports_native_upgrade(node_id).await {
            match self.get_host_info(node_id).await {
                Ok(info) => return Ok(info),
                Err(e) if e.to_string().contains("rpc timeout") => {
                    // Safety net: if a dev host claiming >=0.2.3 unexpectedly lacked the RPC and
                    // wedged LaneId::CONTROL, evict the peer so subsequent traffic recovers.
                    warn!(
                        "GetHostInfo timed out on {}; resetting peer connection to avoid wedged control lane",
                        node_id
                    );
                    self.evict_peer_if_stale(node_id).await;
                    return Err(e);
                }
                Err(e) => return Err(e),
            }
        }

        self.probe_legacy_host_info(node_id).await
    }

    /// Probes host runtime info strictly using v0.2.2-compatible E2EE `CreateWindow` (never sends
    /// `RpcOp::GetHostInfo`). Used automatically for `< 0.2.3` hosts.
    pub async fn probe_legacy_host_info(&self, node_id: &NodeId) -> Result<HostRuntimeInfo> {
        let probe = self.probe_legacy_host(node_id).await?;
        let active_upgrade = self.upgrade_state(node_id).await;
        Ok(HostRuntimeInfo {
            version: probe.version,
            protocol_version: PROTOCOL_VERSION,
            os: probe.os,
            arch: probe.arch,
            pid: probe.pid,
            generation: probe.generation,
            exe_path: probe.exe_path,
            can_replace_exe: probe.can_replace_exe,
            managed_versions_dir: String::new(),
            relay_url: None,
            auto_upgrade: AutoUpgradePolicy::Off,
            active_upgrade,
        })
    }

    /// Resolves `(target_tag, github_repo, download_base_url)` cleanly even when the Relay server
    /// is still on an older version than GitHub's latest release.
    #[allow(clippy::too_many_arguments)]
    async fn resolve_upgrade_release_params(
        &self,
        host_current_version: Option<&str>,
        target_version: Option<&str>,
        relay_url: Option<&str>,
        github_repo: Option<&str>,
        download_base_url: Option<&str>,
        mirror: Option<&str>,
        insecure: bool,
    ) -> Result<(String, String, Option<String>)> {
        let relay_info = match relay_url.map(str::trim).filter(|s| !s.is_empty()) {
            Some(url) => self.fetch_relay_version(url, insecure).await.ok(),
            None => None,
        };
        let repo = github_repo
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .or_else(|| relay_info.as_ref().map(|r| r.github_repo.clone()))
            .unwrap_or_else(|| DEFAULT_GITHUB_REPO.to_string());
        let base = download_base_url
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from)
            .or_else(|| relay_info.as_ref().map(|r| r.download_base_url.clone()));

        let requested = target_version
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(String::from);

        let tag = if let Some(raw) = requested {
            if raw.eq_ignore_ascii_case("latest") {
                self.resolve_latest_release_tag(&repo, mirror, insecure)
                    .await?
            } else if raw.starts_with('v') {
                raw
            } else {
                format!("v{raw}")
            }
        } else {
            let relay_rec = relay_info
                .as_ref()
                .map(|r| r.recommended_daemon_version.trim().to_string())
                .filter(|s| !s.is_empty());

            let relay_is_newer = match (relay_rec.as_deref(), host_current_version) {
                (Some(rec), Some(cur)) if !rec.eq_ignore_ascii_case("latest") => {
                    compare_semver_str(rec, cur) == Some(std::cmp::Ordering::Greater)
                }
                _ => false,
            };

            if relay_is_newer {
                let rec = relay_rec.unwrap();
                if rec.starts_with('v') {
                    rec
                } else {
                    format!("v{rec}")
                }
            } else {
                // Relay may still be on an older release; check GitHub `releases/latest` directly!
                match self
                    .resolve_latest_release_tag(&repo, mirror, insecure)
                    .await
                {
                    Ok(latest) => latest,
                    Err(e) => {
                        if let Some(rec) = relay_rec.filter(|s| !s.eq_ignore_ascii_case("latest")) {
                            if rec.starts_with('v') {
                                rec
                            } else {
                                format!("v{rec}")
                            }
                        } else {
                            return Err(e);
                        }
                    }
                }
            }
        };

        Ok((tag, repo, base))
    }

    /// Mode 3 (Direct GitHub Releases / mirror pull) supporting BOTH native `>= 0.2.3` hosts and
    /// legacy `< 0.2.3` hosts (automatic E2EE bootstrap upgrade, zero manual SSH!).
    #[allow(clippy::too_many_arguments)]
    pub async fn upgrade_host_pull_compat(
        &self,
        node_id: &NodeId,
        target_version: Option<String>,
        relay_url: Option<String>,
        github_repo: Option<String>,
        download_base_url: Option<String>,
        mirror: Option<String>,
        insecure: bool,
        force: bool,
    ) -> Result<StartUpgradeResponse> {
        let host_ver = self
            .node_info_cached(node_id)
            .await
            .and_then(|n| n.version);

        if self.supports_native_upgrade(node_id).await {
            let resolved_target = if target_version.is_some() {
                target_version
            } else {
                self.resolve_upgrade_release_params(
                    host_ver.as_deref(),
                    None,
                    relay_url.as_deref(),
                    github_repo.as_deref(),
                    download_base_url.as_deref(),
                    mirror.as_deref(),
                    insecure,
                )
                .await
                .ok()
                .map(|(tag, _, _)| tag)
            };
            return self
                .start_node_upgrade(
                    node_id,
                    StartUpgradeRequest {
                        target_version: resolved_target,
                        source: UpgradeSource::GitHubReleases {
                            github_repo,
                            download_base_url,
                            mirror,
                        },
                        force,
                    },
                )
                .await;
        }

        self.upgrade_host_pull_legacy(
            node_id,
            target_version,
            relay_url,
            github_repo,
            download_base_url,
            mirror,
            insecure,
            force,
        )
        .await
    }

    /// Legacy (< 0.2.3) Mode 3 Pull bootstrap over v0.2.2-compatible E2EE PTY + `nyaterminald upgrade`.
    #[allow(clippy::too_many_arguments)]
    pub async fn upgrade_host_pull_legacy(
        &self,
        node_id: &NodeId,
        target_version: Option<String>,
        relay_url: Option<String>,
        github_repo: Option<String>,
        download_base_url: Option<String>,
        mirror: Option<String>,
        insecure: bool,
        force: bool,
    ) -> Result<StartUpgradeResponse> {
        let host_ver = self
            .node_info_cached(node_id)
            .await
            .and_then(|n| n.version);
        let (tag, repo, base) = self
            .resolve_upgrade_release_params(
                host_ver.as_deref(),
                target_version.as_deref(),
                relay_url.as_deref(),
                github_repo.as_deref(),
                download_base_url.as_deref(),
                mirror.as_deref(),
                insecure,
            )
            .await?;

        if !force {
            if let Some(cur) = host_ver.as_deref() {
                if compare_semver_str(&tag, cur) != Some(std::cmp::Ordering::Greater) {
                    anyhow::bail!(
                        "Host is already at v{} (latest available release is {tag}). Use 'Force Reinstall' or 'Push Local Binary' if a newer release tag is not published yet.",
                        normalize_version_str(cur)
                    );
                }
            }
        }

        let job_id = ulid::Ulid::new().to_string();
        let effective_base = base
            .unwrap_or_else(|| format!("https://github.com/{repo}/releases/download"));
        let release_dir_url = match mirror.as_deref().map(str::trim).filter(|m| !m.is_empty()) {
            Some(m) => format!(
                "{}/{}/{}",
                m.trim_end_matches('/'),
                effective_base.trim_end_matches('/'),
                tag
            ),
            None => format!("{}/{}", effective_base.trim_end_matches('/'), tag),
        };

        self.emit_upgrade_progress(
            node_id,
            DaemonUpgradeProgress {
                job_id: job_id.clone(),
                stage: UpgradeStage::Downloading,
                target_version: Some(tag.clone()),
                downloaded_bytes: 0,
                total_bytes: None,
                message: Some(format!(
                    "Bootstrapping v0.2.2 host -> {tag} (direct pull)…"
                )),
                error: None,
            },
        )
        .await;

        let eng = self.clone();
        let nid = node_id.clone();
        let jid = job_id.clone();
        tokio::spawn(async move {
            let script = build_legacy_pull_script(&tag, &release_dir_url, insecure);
            match eng
                .run_ephemeral_command(&nid, script, Duration::from_secs(120))
                .await
            {
                Ok((code, output)) if output.contains("NYA_HANDOFF_OK") || code == Some(0) => {
                    info!("legacy bootstrap pull handoff triggered on {} -> {}", nid, tag);
                    eng.emit_upgrade_progress(
                        &nid,
                        DaemonUpgradeProgress {
                            job_id: jid,
                            stage: UpgradeStage::Handoff,
                            target_version: Some(tag),
                            downloaded_bytes: 0,
                            total_bytes: None,
                            message: Some("Switching daemon in-place (zero downtime)…".into()),
                            error: None,
                        },
                    )
                    .await;
                }
                Ok((_, output)) => {
                    let msg = extract_last_meaningful_line(&output);
                    eng.emit_upgrade_progress(
                        &nid,
                        DaemonUpgradeProgress {
                            job_id: jid,
                            stage: UpgradeStage::Failed,
                            target_version: Some(tag),
                            downloaded_bytes: 0,
                            total_bytes: None,
                            message: None,
                            error: Some(msg),
                        },
                    )
                    .await;
                }
                Err(e) => {
                    eng.emit_upgrade_progress(
                        &nid,
                        DaemonUpgradeProgress {
                            job_id: jid,
                            stage: UpgradeStage::Failed,
                            target_version: Some(tag),
                            downloaded_bytes: 0,
                            total_bytes: None,
                            message: None,
                            error: Some(e.to_string()),
                        },
                    )
                    .await;
                }
            }
        });

        Ok(StartUpgradeResponse {
            job_id,
            accepted: true,
            message: "Legacy bootstrap pull upgrade started".into(),
        })
    }

    /// Mode 2 (Client downloads release & pushes over E2EE) supporting BOTH native `>= 0.2.3`
    /// hosts and legacy `< 0.2.3` hosts seamlessly.
    #[allow(clippy::too_many_arguments)]
    pub async fn upgrade_host_push_release_compat(
        &self,
        node_id: &NodeId,
        target_version: Option<String>,
        relay_url: Option<String>,
        github_repo: Option<String>,
        download_base_url: Option<String>,
        mirror: Option<String>,
        insecure: bool,
        force: bool,
    ) -> Result<StartUpgradeResponse> {
        let host_info = self.get_host_info_compat(node_id).await?;
        let (tag, repo, base) = self
            .resolve_upgrade_release_params(
                Some(&host_info.version),
                target_version.as_deref(),
                relay_url.as_deref(),
                github_repo.as_deref(),
                download_base_url.as_deref(),
                mirror.as_deref(),
                insecure,
            )
            .await?;

        if !force
            && compare_semver_str(&tag, &host_info.version) != Some(std::cmp::Ordering::Greater)
        {
            anyhow::bail!(
                "Host is already at v{} (latest available release is {tag}). Use 'Force Push' or 'Push Local Binary' if a newer release tag is not published yet.",
                normalize_version_str(&host_info.version)
            );
        }

        let bundle = self
            .fetch_release_bundle_for_push(
                &tag,
                &host_info.os,
                &host_info.arch,
                &repo,
                base.as_deref(),
                mirror.as_deref(),
                insecure,
            )
            .await?;

        if self.supports_native_upgrade(node_id).await {
            return self
                .push_release_bundle_and_upgrade_node(node_id, &bundle, force)
                .await;
        }

        self.legacy_push_bundle_and_upgrade(node_id, &bundle).await
    }

    /// Mode 2 (Push a pre-downloaded release bundle over E2EE) supporting BOTH native `>= 0.2.3`
    /// and legacy `< 0.2.3` hosts.
    pub async fn push_release_bundle_and_upgrade_compat(
        &self,
        node_id: &NodeId,
        bundle: &DownloadedReleaseBundle,
        force: bool,
    ) -> Result<StartUpgradeResponse> {
        if self.supports_native_upgrade(node_id).await {
            return self
                .push_release_bundle_and_upgrade_node(node_id, bundle, force)
                .await;
        }
        self.legacy_push_bundle_and_upgrade(node_id, bundle).await
    }

    /// Mode 2 (Client pushes local binary or `.tar.gz` file over E2EE) supporting BOTH native
    /// `>= 0.2.3` and legacy `< 0.2.3` hosts seamlessly!
    #[allow(clippy::too_many_arguments)]
    pub async fn upgrade_host_push_file_compat(
        &self,
        node_id: &NodeId,
        local_path: &Path,
        format: UpgradeArchiveFormat,
        target_version: Option<String>,
        checksums_txt: Option<Vec<u8>>,
        checksums_sig: Option<Vec<u8>>,
        force: bool,
    ) -> Result<StartUpgradeResponse> {
        if self.supports_native_upgrade(node_id).await {
            return self
                .push_file_and_upgrade_node(
                    node_id,
                    local_path,
                    format,
                    target_version,
                    checksums_txt,
                    checksums_sig,
                    force,
                )
                .await;
        }

        self.upgrade_host_push_file_legacy(node_id, local_path, format, target_version)
            .await
    }

    /// Legacy (< 0.2.3) Mode 2 E2EE Push over v0.2.2-compatible paced `StartUpload` + ephemeral PTY.
    pub async fn upgrade_host_push_file_legacy(
        &self,
        node_id: &NodeId,
        local_path: &Path,
        format: UpgradeArchiveFormat,
        target_version: Option<String>,
    ) -> Result<StartUpgradeResponse> {
        let job_id = ulid::Ulid::new().to_string();
        let filename = local_path
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_else(|| "nyaterminald".into());
        let file_bytes = tokio::fs::read(local_path).await?;
        let sha_hex = hex::encode(Sha256::digest(&file_bytes));

        self.emit_upgrade_progress(
            node_id,
            DaemonUpgradeProgress {
                job_id: job_id.clone(),
                stage: UpgradeStage::Downloading,
                target_version: target_version.clone(),
                downloaded_bytes: 0,
                total_bytes: Some(file_bytes.len() as u64),
                message: Some(format!(
                    "Uploading {} ({} KB) via E2EE…",
                    filename,
                    file_bytes.len() / 1024
                )),
                error: None,
            },
        )
        .await;

        let remote_tmp_dir = format!("/tmp/.nyaterminal-push-{job_id}");
        let remote_staged = format!("{remote_tmp_dir}/{filename}");
        let peer = self.peer_for(node_id).await?;
        peer.upload_bytes(&file_bytes, remote_staged.clone(), ConflictPolicy::Overwrite)
            .await?;

        self.spawn_legacy_install_and_handoff(
            node_id,
            job_id,
            target_version,
            remote_tmp_dir,
            remote_staged,
            format,
            sha_hex,
        )
        .await
    }

    async fn legacy_push_bundle_and_upgrade(
        &self,
        node_id: &NodeId,
        bundle: &DownloadedReleaseBundle,
    ) -> Result<StartUpgradeResponse> {
        let job_id = ulid::Ulid::new().to_string();
        self.emit_upgrade_progress(
            node_id,
            DaemonUpgradeProgress {
                job_id: job_id.clone(),
                stage: UpgradeStage::Downloading,
                target_version: Some(bundle.tag.clone()),
                downloaded_bytes: 0,
                total_bytes: Some(bundle.archive_bytes.len() as u64),
                message: Some(format!(
                    "Uploading {} ({} KB) via E2EE…",
                    bundle.asset_name,
                    bundle.archive_bytes.len() / 1024
                )),
                error: None,
            },
        )
        .await;

        let remote_tmp_dir = format!("/tmp/.nyaterminal-push-{job_id}");
        let remote_staged = format!("{remote_tmp_dir}/{}", bundle.asset_name);
        let peer = self.peer_for(node_id).await?;
        peer.upload_bytes(
            &bundle.archive_bytes,
            remote_staged.clone(),
            ConflictPolicy::Overwrite,
        )
        .await?;

        self.spawn_legacy_install_and_handoff(
            node_id,
            job_id,
            Some(bundle.tag.clone()),
            remote_tmp_dir,
            remote_staged,
            UpgradeArchiveFormat::TarGz,
            bundle.sha256_hex.clone(),
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    async fn spawn_legacy_install_and_handoff(
        &self,
        node_id: &NodeId,
        job_id: String,
        target_version: Option<String>,
        remote_tmp_dir: String,
        remote_staged: String,
        format: UpgradeArchiveFormat,
        sha256_hex: String,
    ) -> Result<StartUpgradeResponse> {
        self.emit_upgrade_progress(
            node_id,
            DaemonUpgradeProgress {
                job_id: job_id.clone(),
                stage: UpgradeStage::Staging,
                target_version: target_version.clone(),
                downloaded_bytes: 0,
                total_bytes: None,
                message: Some("Verifying, staging & triggering hot upgrade…".into()),
                error: None,
            },
        )
        .await;

        let eng = self.clone();
        let nid = node_id.clone();
        let jid = job_id.clone();
        let tgt = target_version.clone();
        tokio::spawn(async move {
            let script = build_legacy_staged_install_script(
                &remote_tmp_dir,
                &remote_staged,
                matches!(format, UpgradeArchiveFormat::TarGz),
                &sha256_hex,
            );
            match eng
                .run_ephemeral_command(&nid, script, Duration::from_secs(60))
                .await
            {
                Ok((code, output)) if output.contains("NYA_HANDOFF_OK") || code == Some(0) => {
                    info!("legacy E2EE push handoff triggered on {}", nid);
                    eng.emit_upgrade_progress(
                        &nid,
                        DaemonUpgradeProgress {
                            job_id: jid,
                            stage: UpgradeStage::Handoff,
                            target_version: tgt,
                            downloaded_bytes: 0,
                            total_bytes: None,
                            message: Some("Switching daemon in-place (zero downtime)…".into()),
                            error: None,
                        },
                    )
                    .await;
                }
                Ok((_, output)) => {
                    let msg = extract_last_meaningful_line(&output);
                    eng.emit_upgrade_progress(
                        &nid,
                        DaemonUpgradeProgress {
                            job_id: jid,
                            stage: UpgradeStage::Failed,
                            target_version: tgt,
                            downloaded_bytes: 0,
                            total_bytes: None,
                            message: None,
                            error: Some(msg),
                        },
                    )
                    .await;
                }
                Err(e) => {
                    eng.emit_upgrade_progress(
                        &nid,
                        DaemonUpgradeProgress {
                            job_id: jid,
                            stage: UpgradeStage::Failed,
                            target_version: tgt,
                            downloaded_bytes: 0,
                            total_bytes: None,
                            message: None,
                            error: Some(e.to_string()),
                        },
                    )
                    .await;
                }
            }
        });

        Ok(StartUpgradeResponse {
            job_id,
            accepted: true,
            message: "Legacy E2EE push upgrade started".into(),
        })
    }

    async fn probe_legacy_host(&self, node_id: &NodeId) -> Result<LegacyHostProbe> {
        let script = r#"
DAEMON_PID="$PPID"
RAW_OS="$(uname -s 2>/dev/null || echo unknown)"
RAW_ARCH="$(uname -m 2>/dev/null || echo unknown)"
BIN=""
if [ -r "/proc/${DAEMON_PID}/exe" ]; then
  BIN="$(readlink "/proc/${DAEMON_PID}/exe" 2>/dev/null || true)"
  BIN="${BIN% (deleted)}"
fi
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  BIN="$(command -v nyaterminald 2>/dev/null || true)"
fi
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  for cand in "$HOME/.local/bin/nyaterminald" "/usr/local/bin/nyaterminald" "/opt/homebrew/bin/nyaterminald"; do
    if [ -x "$cand" ]; then BIN="$cand"; break; fi
  done
fi
if [ -z "$BIN" ] && [ "$RAW_OS" = "Darwin" ]; then
  C="$(ps -p "$DAEMON_PID" -o comm= 2>/dev/null | sed 's/^ *//;s/ *$//' || true)"
  if [ -n "$C" ] && [ -x "$C" ]; then BIN="$C"; fi
fi
VER=""
GEN="1"
if [ -n "$BIN" ] && [ -x "$BIN" ]; then
  VER="$("$BIN" --version 2>/dev/null | awk '{print $2}' || true)"
  if [ -n "${NYATERMINAL_LOCAL_SOCK:-}" ]; then
    ST="$("$BIN" status --socket "$NYATERMINAL_LOCAL_SOCK" 2>/dev/null || true)"
  else
    ST="$("$BIN" status 2>/dev/null || true)"
  fi
  G="$(printf '%s\n' "$ST" | sed -n 's/.*generation \([0-9][0-9]*\).*/\1/p' | head -n 1 || true)"
  [ -n "$G" ] && GEN="$G"
fi
WRITABLE="0"
if [ -n "$BIN" ]; then
  D="$(dirname "$BIN")"
  [ -w "$D" ] && WRITABLE="1"
fi
printf 'NYA_PROBE|%s|%s|%s|%s|%s|%s|%s\n' "$RAW_OS" "$RAW_ARCH" "$BIN" "$VER" "$DAEMON_PID" "$GEN" "$WRITABLE"
"#;
        let (_code, raw_output) = self
            .run_ephemeral_command(node_id, script.to_string(), Duration::from_secs(12))
            .await?;
        let clean = strip_ansi(&raw_output);
        let line = clean
            .lines()
            .find_map(|l| l.split("NYA_PROBE|").nth(1))
            .ok_or_else(|| {
                anyhow!(
                    "failed to probe legacy host platform/arch (output: {})",
                    extract_last_meaningful_line(&raw_output)
                )
            })?;
        let parts: Vec<&str> = line.split('|').collect();
        if parts.len() < 7 {
            anyhow::bail!("malformed legacy host probe reply: {line}");
        }
        let os = match parts[0].trim() {
            "Linux" => "linux".to_string(),
            "Darwin" => "darwin".to_string(),
            other => other.to_ascii_lowercase(),
        };
        let arch = match parts[1].trim() {
            "x86_64" | "amd64" => "x86_64".to_string(),
            "aarch64" | "arm64" => "aarch64".to_string(),
            other => other.to_string(),
        };
        let exe_path = parts[2].trim().to_string();
        let cached_ver = self
            .node_info_cached(node_id)
            .await
            .and_then(|n| n.version)
            .unwrap_or_default();
        let probed_ver = normalize_version_str(parts[3]);
        let version = if !probed_ver.is_empty() {
            probed_ver
        } else {
            normalize_version_str(&cached_ver)
        };
        let pid = parts[4].trim().parse::<u32>().unwrap_or(0);
        let generation = parts[5].trim().parse::<u64>().unwrap_or(1);
        let can_replace_exe = parts[6].trim() == "1";

        Ok(LegacyHostProbe {
            os,
            arch,
            exe_path,
            version,
            pid,
            generation,
            can_replace_exe,
        })
    }

    async fn run_ephemeral_command(
        &self,
        node_id: &NodeId,
        script: String,
        timeout: Duration,
    ) -> Result<(Option<i32>, String)> {
        let peer = self.peer_for(node_id).await?;
        let mut labels = BTreeMap::new();
        labels.insert(LABEL_GROUP.into(), "__upgrade__".into());
        let win = peer
            .create_window(
                120,
                30,
                None,
                Some(vec!["/bin/sh".into(), "-c".into(), script]),
                labels,
            )
            .await?;

        let mut rx = peer
            .attach_terminal(win.window_id.clone(), 120, 30, None, None, false)
            .await?;

        let mut collected = Vec::new();
        let mut exit_code = None;
        let deadline = tokio::time::Instant::now() + timeout;

        loop {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                peer.detach_terminal(&win.window_id).await;
                let _ = peer.close_window(win.window_id.clone()).await;
                anyhow::bail!(
                    "legacy upgrade command timed out (output: {})",
                    extract_last_meaningful_line(&String::from_utf8_lossy(&collected))
                );
            }
            match tokio::time::timeout(remaining, rx.recv()).await {
                Ok(Some(TerminalStreamEvent::Snapshot { init_vt_bytes, .. })) => {
                    collected.extend_from_slice(&init_vt_bytes);
                }
                Ok(Some(TerminalStreamEvent::Data { bytes, .. })) => {
                    collected.extend_from_slice(&bytes);
                }
                Ok(Some(TerminalStreamEvent::Closed { exit_code: code })) => {
                    exit_code = code;
                    break;
                }
                Ok(None) => break,
                Ok(_) => {}
                Err(_) => {
                    peer.detach_terminal(&win.window_id).await;
                    let _ = peer.close_window(win.window_id.clone()).await;
                    anyhow::bail!(
                        "legacy upgrade command timed out (output: {})",
                        extract_last_meaningful_line(&String::from_utf8_lossy(&collected))
                    );
                }
            }
        }

        peer.detach_terminal(&win.window_id).await;
        let _ = peer.close_window(win.window_id).await;
        Ok((exit_code, String::from_utf8_lossy(&collected).into_owned()))
    }
}

fn build_legacy_pull_script(tag: &str, release_dir_url: &str, insecure: bool) -> String {
    let tag_q = shell_single_quote(tag);
    let dir_q = shell_single_quote(release_dir_url);
    let curl_flags = if insecure { "-fsSLk" } else { "-fsSL" };

    format!(
        r#"set -eu
DAEMON_PID="$PPID"
TAG={tag_q}
BASE={dir_q}
RAW_OS="$(uname -s)"
case "$RAW_OS" in
  Linux) OS="linux" ;;
  Darwin) OS="darwin" ;;
  *) echo "Unsupported OS: $RAW_OS" >&2; exit 1 ;;
esac
RAW_ARCH="$(uname -m)"
case "$RAW_ARCH" in
  x86_64|amd64) ARCH="x86_64" ;;
  aarch64|arm64) ARCH="aarch64" ;;
  *) echo "Unsupported arch: $RAW_ARCH" >&2; exit 1 ;;
esac

BIN=""
if [ -r "/proc/${{DAEMON_PID}}/exe" ]; then
  BIN="$(readlink "/proc/${{DAEMON_PID}}/exe" 2>/dev/null || true)"
  BIN="${{BIN% (deleted)}}"
fi
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  BIN="$(command -v nyaterminald 2>/dev/null || true)"
fi
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  for cand in "$HOME/.local/bin/nyaterminald" "/usr/local/bin/nyaterminald" "/opt/homebrew/bin/nyaterminald"; do
    if [ -x "$cand" ]; then BIN="$cand"; break; fi
  done
fi
if [ -z "$BIN" ] && [ "$OS" = "darwin" ]; then
  C="$(ps -p "$DAEMON_PID" -o comm= 2>/dev/null | sed 's/^ *//;s/ *$//' || true)"
  if [ -n "$C" ] && [ -x "$C" ]; then BIN="$C"; fi
fi
[ -n "$BIN" ] || BIN="$HOME/.local/bin/nyaterminald"

ARCHIVE="nyaterminald-${{TAG}}-${{OS}}-${{ARCH}}.tar.gz"
TMP="$(mktemp -d "${{TMPDIR:-/tmp}}/nyaterminal-boot.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT INT TERM

curl {curl_flags} "${{BASE}}/SHA256SUMS.txt" -o "$TMP/SHA256SUMS.txt"
curl {curl_flags} "${{BASE}}/${{ARCHIVE}}" -o "$TMP/${{ARCHIVE}}"

EXPECTED="$(awk -v t="$ARCHIVE" '$2 == t || $2 == ("*" t) || $2 == ("./" t) {{ print $1; exit }}' "$TMP/SHA256SUMS.txt")"
[ -n "$EXPECTED" ] || {{ echo "Asset $ARCHIVE not found in SHA256SUMS.txt" >&2; exit 1; }}

if command -v sha256sum >/dev/null 2>&1; then
  ACTUAL="$(sha256sum "$TMP/${{ARCHIVE}}" | awk '{{print $1}}')"
elif command -v shasum >/dev/null 2>&1; then
  ACTUAL="$(shasum -a 256 "$TMP/${{ARCHIVE}}" | awk '{{print $1}}')"
elif command -v openssl >/dev/null 2>&1; then
  ACTUAL="$(openssl dgst -sha256 "$TMP/${{ARCHIVE}}" | awk '{{print $NF}}')"
else
  echo "No sha256 tool found" >&2; exit 1
fi
EXP_LC="$(printf '%s' "$EXPECTED" | tr 'A-Z' 'a-z')"
ACT_LC="$(printf '%s' "$ACTUAL" | tr 'A-Z' 'a-z')"
[ "$EXP_LC" = "$ACT_LC" ] || {{ echo "SHA-256 mismatch: expected=$EXP_LC actual=$ACT_LC" >&2; exit 1; }}

tar -xzf "$TMP/${{ARCHIVE}}" -C "$TMP"
EXTRACTED="$(find "$TMP" -maxdepth 3 -type f -name nyaterminald | head -n 1 || true)"
[ -n "$EXTRACTED" ] && [ -f "$EXTRACTED" ] || {{ echo "Archive missing nyaterminald binary" >&2; exit 1; }}
chmod 0755 "$EXTRACTED"
"$EXTRACTED" --version >/dev/null

TARGET_BIN="$BIN"
BIN_DIR="$(dirname "$BIN")"
if [ -d "$BIN_DIR" ] && [ -w "$BIN_DIR" ]; then
  if [ -f "$BIN" ]; then
    cp "$BIN" "${{BIN_DIR}}/.nyaterminald.prev" 2>/dev/null || true
    chmod 0755 "${{BIN_DIR}}/.nyaterminald.prev" 2>/dev/null || true
  fi
  STAGED="${{BIN}}.new.$$"
  cp "$EXTRACTED" "$STAGED"
  chmod 0755 "$STAGED"
  mv -f "$STAGED" "$BIN"
else
  if [ "$OS" = "darwin" ]; then
    CFG_DIR="$HOME/Library/Application Support/nyaterminal"
  else
    CFG_DIR="${{XDG_CONFIG_HOME:-$HOME/.config}}/nyaterminal"
  fi
  SLOT="$CFG_DIR/versions/${{TAG}}-$$"
  mkdir -p "$SLOT"
  TARGET_BIN="$SLOT/nyaterminald"
  cp "$EXTRACTED" "$TARGET_BIN"
  chmod 0755 "$TARGET_BIN"
  ln -sfn "$TARGET_BIN" "$CFG_DIR/versions/current"
fi

echo "NYA_HANDOFF_OK"
SOCK="${{NYATERMINAL_LOCAL_SOCK:-}}"
(trap '' HUP; sleep 0.3; if [ -n "$SOCK" ]; then exec "$TARGET_BIN" upgrade --binary "$TARGET_BIN" --socket "$SOCK"; else exec "$TARGET_BIN" upgrade --binary "$TARGET_BIN"; fi) </dev/null >/dev/null 2>&1 &
exit 0
"#
    )
}

fn build_legacy_staged_install_script(
    remote_tmp_dir: &str,
    remote_staged: &str,
    is_tar_gz: bool,
    expected_sha256: &str,
) -> String {
    let dir_q = shell_single_quote(remote_tmp_dir);
    let staged_q = shell_single_quote(remote_staged);
    let sha_q = shell_single_quote(expected_sha256);
    let is_tar = if is_tar_gz { "1" } else { "0" };

    format!(
        r#"set -eu
DAEMON_PID="$PPID"
PUSH_DIR={dir_q}
PUSH_FILE={staged_q}
EXPECTED_SHA={sha_q}
IS_TAR={is_tar}
TMP="$(mktemp -d "${{TMPDIR:-/tmp}}/nyaterminal-push-ext.XXXXXX")"
trap 'rm -rf "$TMP" "$PUSH_DIR"' EXIT INT TERM

[ -f "$PUSH_FILE" ] || {{ echo "Uploaded upgrade file missing: $PUSH_FILE" >&2; exit 1; }}

if command -v sha256sum >/dev/null 2>&1; then
  ACTUAL="$(sha256sum "$PUSH_FILE" | awk '{{print $1}}')"
elif command -v shasum >/dev/null 2>&1; then
  ACTUAL="$(shasum -a 256 "$PUSH_FILE" | awk '{{print $1}}')"
elif command -v openssl >/dev/null 2>&1; then
  ACTUAL="$(openssl dgst -sha256 "$PUSH_FILE" | awk '{{print $NF}}')"
else
  echo "No sha256 tool found" >&2; exit 1
fi
EXP_LC="$(printf '%s' "$EXPECTED_SHA" | tr 'A-Z' 'a-z')"
ACT_LC="$(printf '%s' "$ACTUAL" | tr 'A-Z' 'a-z')"
[ "$EXP_LC" = "$ACT_LC" ] || {{ echo "Uploaded SHA-256 mismatch: expected=$EXP_LC actual=$ACT_LC" >&2; exit 1; }}

if [ "$IS_TAR" = "1" ]; then
  tar -xzf "$PUSH_FILE" -C "$TMP"
  EXTRACTED="$(find "$TMP" -maxdepth 3 -type f -name nyaterminald | head -n 1 || true)"
  [ -n "$EXTRACTED" ] && [ -f "$EXTRACTED" ] || {{ echo "Archive did not contain nyaterminald" >&2; exit 1; }}
else
  EXTRACTED="$TMP/nyaterminald"
  cp "$PUSH_FILE" "$EXTRACTED"
fi
chmod 0755 "$EXTRACTED"
VER="$("$EXTRACTED" --version 2>/dev/null | awk '{{print $2}}' || true)"
[ -n "$VER" ] || {{ echo "Pre-flight --version check failed on pushed binary" >&2; exit 1; }}

RAW_OS="$(uname -s)"
BIN=""
if [ -r "/proc/${{DAEMON_PID}}/exe" ]; then
  BIN="$(readlink "/proc/${{DAEMON_PID}}/exe" 2>/dev/null || true)"
  BIN="${{BIN% (deleted)}}"
fi
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  BIN="$(command -v nyaterminald 2>/dev/null || true)"
fi
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  for cand in "$HOME/.local/bin/nyaterminald" "/usr/local/bin/nyaterminald" "/opt/homebrew/bin/nyaterminald"; do
    if [ -x "$cand" ]; then BIN="$cand"; break; fi
  done
fi
if [ -z "$BIN" ] && [ "$RAW_OS" = "Darwin" ]; then
  C="$(ps -p "$DAEMON_PID" -o comm= 2>/dev/null | sed 's/^ *//;s/ *$//' || true)"
  if [ -n "$C" ] && [ -x "$C" ]; then BIN="$C"; fi
fi
[ -n "$BIN" ] || BIN="$HOME/.local/bin/nyaterminald"

TARGET_BIN="$BIN"
BIN_DIR="$(dirname "$BIN")"
if [ -d "$BIN_DIR" ] && [ -w "$BIN_DIR" ]; then
  if [ -f "$BIN" ]; then
    cp "$BIN" "${{BIN_DIR}}/.nyaterminald.prev" 2>/dev/null || true
    chmod 0755 "${{BIN_DIR}}/.nyaterminald.prev" 2>/dev/null || true
  fi
  STAGED="${{BIN}}.new.$$"
  cp "$EXTRACTED" "$STAGED"
  chmod 0755 "$STAGED"
  mv -f "$STAGED" "$BIN"
else
  if [ "$RAW_OS" = "Darwin" ]; then
    CFG_DIR="$HOME/Library/Application Support/nyaterminal"
  else
    CFG_DIR="${{XDG_CONFIG_HOME:-$HOME/.config}}/nyaterminal"
  fi
  SLOT="$CFG_DIR/versions/v${{VER}}-$$"
  mkdir -p "$SLOT"
  TARGET_BIN="$SLOT/nyaterminald"
  cp "$EXTRACTED" "$TARGET_BIN"
  chmod 0755 "$TARGET_BIN"
  ln -sfn "$TARGET_BIN" "$CFG_DIR/versions/current"
fi

echo "NYA_HANDOFF_OK"
SOCK="${{NYATERMINAL_LOCAL_SOCK:-}}"
(trap '' HUP; sleep 0.3; if [ -n "$SOCK" ]; then exec "$TARGET_BIN" upgrade --binary "$TARGET_BIN" --socket "$SOCK"; else exec "$TARGET_BIN" upgrade --binary "$TARGET_BIN"; fi) </dev/null >/dev/null 2>&1 &
exit 0
"#
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_upgrade_version_gate() {
        assert!(!node_supports_native_upgrade(None));
        assert!(!node_supports_native_upgrade(Some("0.2.0")));
        assert!(!node_supports_native_upgrade(Some("0.2.1")));
        assert!(!node_supports_native_upgrade(Some("0.2.2")));
        assert!(!node_supports_native_upgrade(Some("v0.2.2")));
        assert!(node_supports_native_upgrade(Some("0.2.3")));
        assert!(node_supports_native_upgrade(Some("v0.2.3")));
        assert!(node_supports_native_upgrade(Some("0.3.0")));
    }

    #[test]
    fn strip_ansi_cleans_probe_output() {
        let raw = "\x1b[32mNYA_PROBE|Linux|x86_64|/usr/local/bin/nyaterminald|0.2.2|123|4|1\x1b[0m\r\n";
        assert_eq!(
            strip_ansi(raw),
            "NYA_PROBE|Linux|x86_64|/usr/local/bin/nyaterminald|0.2.2|123|4|1\n"
        );
    }
}

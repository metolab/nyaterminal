//! Built-in daemon self-upgrade engine supporting:
//! - Mode 2: Client E2EE Push (`PrepareUpgradeUpload` -> `FileChunk` -> `FinishUpload` -> `StartUpgrade`)
//! - Mode 3: Direct GitHub Releases / Mirror Pull (`StartUpgrade` RPC, local `self-update` CLI, opt-in auto-upgrade)
//!
//! Includes Ed25519 release manifest signature verification, SHA-256 integrity checks, pure-Rust
//! tar.gz extraction with zip-bomb/traversal protection, pre-flight binary validation, atomic
//! replacement with `.prev` backup (or managed `versions/current` fallback), and live progress events.

use crate::daemon::UpgradeRequest;
use crate::upgrade::{
    compare_semver, install_verified_binary, is_dir_writable, managed_versions_dir,
    normalize_version_str, policy_allows_upgrade, resolve_stable_exe_path, verify_candidate_binary,
    InstalledBinaryPlan,
};
use anyhow::{anyhow, Result};
use futures::StreamExt;
use nyaterminal_crypto::verify_release_manifest;
use nyaterminal_proto::{
    current_arch, current_os_name, AutoUpgradePolicy, DaemonUpgradeProgress, HostEvent,
    HostRuntimeInfo, ProtoError, RelayVersionInfo, StartUpgradeRequest, StartUpgradeResponse,
    UpgradeArchiveFormat, UpgradeSource, UpgradeStage, APP_VERSION, PROTOCOL_VERSION,
};
use sha2::{Digest, Sha256};
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::io::AsyncWriteExt;
use tokio::sync::{broadcast, mpsc, Mutex};
use tracing::{info, warn};

pub const DEFAULT_GITHUB_REPO: &str = "metolab/nyaterminal";
// 512 MiB cap still guards against zip-bombs / disk exhaustion while allowing unstripped
// Linux debug builds (~150 MiB) to be pushed directly via Mode 2 (`--binary`) and E2E tests.
pub const MAX_UPGRADE_ARCHIVE_BYTES: u64 = 512 * 1024 * 1024; // 512 MiB
pub const MAX_UPGRADE_BINARY_BYTES: u64 = 512 * 1024 * 1024; // 512 MiB

/// Optional compile-time trusted Ed25519 release signing public keys (64-char hex each).
/// Additional keys can be configured in `nyaterminald.json` (`trusted_release_pubkeys`) or via
/// the `NYATERMINAL_RELEASE_PUBKEYS` environment variable.
pub const BUILTIN_RELEASE_PUBKEYS: &[&str] = &[];

#[derive(Debug, Clone)]
pub struct SelfUpdateRuntimeConfig {
    pub config_dir: PathBuf,
    pub generation: u64,
    pub relay_url: Option<String>,
    pub insecure_skip_tls_verify: bool,
    pub github_repo: Option<String>,
    pub download_base_url: Option<String>,
    pub github_mirror: Option<String>,
    pub trusted_release_pubkeys: Vec<String>,
    pub require_release_signature: Option<bool>,
    pub auto_upgrade: AutoUpgradePolicy,
    pub auto_upgrade_interval_secs: u64,
}

impl Default for SelfUpdateRuntimeConfig {
    fn default() -> Self {
        Self {
            config_dir: PathBuf::from("."),
            generation: 1,
            relay_url: None,
            insecure_skip_tls_verify: false,
            github_repo: None,
            download_base_url: None,
            github_mirror: None,
            trusted_release_pubkeys: Vec::new(),
            require_release_signature: None,
            auto_upgrade: AutoUpgradePolicy::Off,
            auto_upgrade_interval_secs: 6 * 3600,
        }
    }
}

struct UpgradeJobState {
    in_flight: bool,
    cancellable: bool,
    cancel_flag: Arc<AtomicBool>,
    progress: Option<DaemonUpgradeProgress>,
}

impl Default for UpgradeJobState {
    fn default() -> Self {
        Self {
            in_flight: false,
            cancellable: false,
            cancel_flag: Arc::new(AtomicBool::new(false)),
            progress: None,
        }
    }
}

/// Coordinates remote & automated daemon upgrades with single-flight locking and event broadcasting.
#[derive(Clone)]
pub struct UpgradeController {
    cfg: Arc<SelfUpdateRuntimeConfig>,
    upgrade_tx: mpsc::Sender<UpgradeRequest>,
    events_tx: broadcast::Sender<HostEvent>,
    state: Arc<Mutex<UpgradeJobState>>,
}

impl UpgradeController {
    pub fn new(
        cfg: SelfUpdateRuntimeConfig,
        upgrade_tx: mpsc::Sender<UpgradeRequest>,
        events_tx: broadcast::Sender<HostEvent>,
    ) -> Self {
        // Clean up stale staging/temp files left by prior interrupted attempts.
        cleanup_upgrade_workdirs(&cfg.config_dir);
        Self {
            cfg: Arc::new(cfg),
            upgrade_tx,
            events_tx,
            state: Arc::new(Mutex::new(UpgradeJobState::default())),
        }
    }

    pub fn config(&self) -> &SelfUpdateRuntimeConfig {
        &self.cfg
    }

    pub fn staging_root(&self) -> PathBuf {
        self.cfg.config_dir.join("upgrade-staging")
    }

    pub fn temp_root(&self) -> PathBuf {
        self.cfg.config_dir.join("upgrade-tmp")
    }

    pub async fn host_info(&self) -> HostRuntimeInfo {
        let exe_path = resolve_stable_exe_path().unwrap_or_else(|_| PathBuf::from("nyaterminald"));
        let can_replace = exe_path.parent().map(is_dir_writable).unwrap_or(false);
        let active_upgrade = self.state.lock().await.progress.clone();

        HostRuntimeInfo {
            version: APP_VERSION.to_string(),
            protocol_version: PROTOCOL_VERSION,
            os: current_os_name().to_string(),
            arch: current_arch().to_string(),
            pid: std::process::id(),
            generation: self.cfg.generation,
            exe_path: exe_path.to_string_lossy().to_string(),
            can_replace_exe: can_replace,
            managed_versions_dir: managed_versions_dir(&self.cfg.config_dir)
                .to_string_lossy()
                .to_string(),
            relay_url: self.cfg.relay_url.clone(),
            auto_upgrade: self.cfg.auto_upgrade,
            active_upgrade,
        }
    }

    /// Allocates a secure, daemon-owned staging path inside `<config_dir>/upgrade-staging/`
    /// for Mode 2 (Client E2EE Push) chunked uploads.
    pub fn prepare_staged_upload_path(
        &self,
        transfer_id: u64,
        filename: &str,
        total_size: u64,
    ) -> Result<PathBuf, ProtoError> {
        if total_size == 0 || total_size > MAX_UPGRADE_ARCHIVE_BYTES {
            return Err(ProtoError::InvalidArgument(format!(
                "upgrade artifact size {total_size} out of bounds (1..={MAX_UPGRADE_ARCHIVE_BYTES})"
            )));
        }
        let sanitized: String = Path::new(filename)
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_else(|| "nyaterminald-upload".into())
            .chars()
            .map(|c| {
                if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') {
                    c
                } else {
                    '_'
                }
            })
            .collect();
        let safe_name = if sanitized.is_empty() || sanitized == "." || sanitized == ".." {
            "nyaterminald-upload".to_string()
        } else {
            sanitized
        };

        let root = self.staging_root();
        std::fs::create_dir_all(&root).map_err(|e| ProtoError::Internal(e.to_string()))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(&root, std::fs::Permissions::from_mode(0o700));
        }

        let dir = root.join(format!("push-{transfer_id}-{}", ulid::Ulid::new()));
        std::fs::create_dir_all(&dir).map_err(|e| ProtoError::Internal(e.to_string()))?;
        Ok(dir.join(safe_name))
    }

    pub async fn cancel_upgrade(&self) -> Result<(), ProtoError> {
        let st = self.state.lock().await;
        if !st.in_flight {
            return Ok(());
        }
        if !st.cancellable {
            return Err(ProtoError::InvalidArgument(
                "upgrade already entered staging/handoff and can no longer be cancelled".into(),
            ));
        }
        st.cancel_flag.store(true, Ordering::Release);
        Ok(())
    }

    /// Starts a non-blocking single-flight upgrade job. Progress updates are broadcast as
    /// `HostEvent::UpgradeProgress`.
    pub async fn start_upgrade(
        &self,
        req: StartUpgradeRequest,
    ) -> Result<StartUpgradeResponse, ProtoError> {
        let job_id = ulid::Ulid::new().to_string();
        let cancel_flag = Arc::new(AtomicBool::new(false));
        {
            let mut st = self.state.lock().await;
            if st.in_flight {
                return Err(ProtoError::AlreadyExists(
                    "another daemon upgrade is already in progress".into(),
                ));
            }
            st.in_flight = true;
            st.cancellable = true;
            st.cancel_flag = cancel_flag.clone();
            st.progress = Some(DaemonUpgradeProgress {
                job_id: job_id.clone(),
                stage: UpgradeStage::Checking,
                target_version: req.target_version.clone(),
                downloaded_bytes: 0,
                total_bytes: None,
                message: Some("Starting upgrade job".into()),
                error: None,
            });
        }

        let initial_progress = self.state.lock().await.progress.clone();
        if let Some(p) = initial_progress {
            let _ = self.events_tx.send(HostEvent::UpgradeProgress(p));
        }

        let ctrl = self.clone();
        let jid = job_id.clone();
        tokio::spawn(async move {
            let res = ctrl.run_upgrade_job(&jid, req, cancel_flag).await;
            match res {
                Ok(plan) => {
                    ctrl.emit_progress(DaemonUpgradeProgress {
                        job_id: jid.clone(),
                        stage: UpgradeStage::Handoff,
                        target_version: None,
                        downloaded_bytes: 0,
                        total_bytes: None,
                        message: Some(format!(
                            "Executing zero-downtime hot upgrade -> {}",
                            plan.target_bin.display()
                        )),
                        error: None,
                    })
                    .await;
                    // Give E2EE writers a brief moment to flush the Handoff event to connected clients.
                    tokio::time::sleep(Duration::from_millis(80)).await;
                    if ctrl
                        .upgrade_tx
                        .send(UpgradeRequest {
                            binary_path: Some(plan.target_bin),
                            rollback_binary: plan.rollback_bin,
                            restore_dest_on_rollback: plan.restore_dest_on_rollback,
                        })
                        .await
                        .is_err()
                    {
                        ctrl.finish_error(&jid, "daemon main loop channel closed").await;
                    }
                }
                Err(JobOutcome::Cancelled) => {
                    let mut st = ctrl.state.lock().await;
                    st.in_flight = false;
                    st.cancellable = false;
                    let prog = DaemonUpgradeProgress {
                        job_id: jid,
                        stage: UpgradeStage::Cancelled,
                        target_version: st
                            .progress
                            .as_ref()
                            .and_then(|p| p.target_version.clone()),
                        downloaded_bytes: 0,
                        total_bytes: None,
                        message: Some("Upgrade cancelled".into()),
                        error: None,
                    };
                    st.progress = Some(prog.clone());
                    drop(st);
                    let _ = ctrl.events_tx.send(HostEvent::UpgradeProgress(prog));
                }
                Err(JobOutcome::Failed(err_msg)) => {
                    warn!("daemon upgrade job {} failed: {}", jid, err_msg);
                    ctrl.finish_error(&jid, &err_msg).await;
                }
            }
        });

        Ok(StartUpgradeResponse {
            job_id,
            accepted: true,
            message: "Upgrade job started".into(),
        })
    }

    async fn emit_progress(&self, mut progress: DaemonUpgradeProgress) {
        let mut st = self.state.lock().await;
        if progress.target_version.is_none() {
            progress.target_version = st
                .progress
                .as_ref()
                .and_then(|p| p.target_version.clone());
        }
        st.progress = Some(progress.clone());
        drop(st);
        let _ = self.events_tx.send(HostEvent::UpgradeProgress(progress));
    }

    async fn set_cancellable(&self, cancellable: bool) {
        self.state.lock().await.cancellable = cancellable;
    }

    async fn finish_error(&self, job_id: &str, err_msg: &str) {
        let mut st = self.state.lock().await;
        st.in_flight = false;
        st.cancellable = false;
        let prog = DaemonUpgradeProgress {
            job_id: job_id.to_string(),
            stage: UpgradeStage::Failed,
            target_version: st
                .progress
                .as_ref()
                .and_then(|p| p.target_version.clone()),
            downloaded_bytes: 0,
            total_bytes: None,
            message: None,
            error: Some(err_msg.to_string()),
        };
        st.progress = Some(prog.clone());
        drop(st);
        let _ = self.events_tx.send(HostEvent::UpgradeProgress(prog));
    }

    async fn run_upgrade_job(
        &self,
        job_id: &str,
        req: StartUpgradeRequest,
        cancel: Arc<AtomicBool>,
    ) -> std::result::Result<InstalledBinaryPlan, JobOutcome> {
        let work_dir = self.temp_root().join(format!("job-{job_id}"));
        std::fs::create_dir_all(&work_dir).map_err(|e| JobOutcome::Failed(e.to_string()))?;
        let _cleanup = TempDirDropGuard(work_dir.clone());

        let trusted_keys = effective_trusted_release_pubkeys(&self.cfg.trusted_release_pubkeys);
        let require_sig =
            effective_require_signature(self.cfg.require_release_signature, &trusted_keys)
                .map_err(|e| JobOutcome::Failed(e.to_string()))?;

        let (staged_bin, expected_version) = match req.source {
            UpgradeSource::GitHubReleases {
                github_repo,
                download_base_url,
                mirror,
            } => {
                let effective_repo = github_repo
                    .or_else(|| self.cfg.github_repo.clone())
                    .unwrap_or_else(|| DEFAULT_GITHUB_REPO.to_string());
                let effective_base = download_base_url.or_else(|| self.cfg.download_base_url.clone());
                let effective_mirror = mirror.or_else(|| self.cfg.github_mirror.clone());

                let (tag, base_url) = resolve_release_target(
                    req.target_version.as_deref(),
                    self.cfg.relay_url.as_deref(),
                    self.cfg.insecure_skip_tls_verify,
                    &effective_repo,
                    effective_base.as_deref(),
                    effective_mirror.as_deref(),
                )
                .await
                .map_err(|e| JobOutcome::Failed(e.to_string()))?;

                check_cancelled(&cancel)?;

                let target_norm = normalize_version_str(&tag);
                if !req.force
                    && compare_semver(&target_norm, APP_VERSION) != Some(std::cmp::Ordering::Greater)
                {
                    return Err(JobOutcome::Failed(format!(
                        "already at v{APP_VERSION} (target v{target_norm}); pass force=true to reinstall or downgrade"
                    )));
                }

                self.emit_progress(DaemonUpgradeProgress {
                    job_id: job_id.to_string(),
                    stage: UpgradeStage::Downloading,
                    target_version: Some(tag.clone()),
                    downloaded_bytes: 0,
                    total_bytes: None,
                    message: Some(format!("Downloading {tag} ({}/{})", current_os_name(), current_arch())),
                    error: None,
                })
                .await;

                let asset_name = release_archive_name(&tag, current_os_name(), current_arch());
                let archive_url = format!("{}/{asset_name}", base_url.trim_end_matches('/'));
                let sums_url = format!("{}/SHA256SUMS.txt", base_url.trim_end_matches('/'));
                let sig_url = format!("{}/SHA256SUMS.txt.sig", base_url.trim_end_matches('/'));

                let client = build_http_client(self.cfg.insecure_skip_tls_verify, 120)
                    .map_err(|e| JobOutcome::Failed(e.to_string()))?;

                let sums_bytes = fetch_bytes_checked(&client, &sums_url, 1024 * 1024)
                    .await
                    .map_err(|e| JobOutcome::Failed(format!("download SHA256SUMS.txt failed: {e}")))?;
                check_cancelled(&cancel)?;

                let sig_bytes = fetch_optional_bytes(&client, &sig_url, 64 * 1024)
                    .await
                    .map_err(|e| JobOutcome::Failed(format!("download SHA256SUMS.txt.sig failed: {e}")))?;
                check_cancelled(&cancel)?;

                verify_manifest_signature_policy(
                    &sums_bytes,
                    sig_bytes.as_deref(),
                    &trusted_keys,
                    require_sig,
                )
                .map_err(|e| JobOutcome::Failed(e.to_string()))?;

                let expected_sha = parse_sha256sums_entry(&sums_bytes, &asset_name)
                    .map_err(|e| JobOutcome::Failed(e.to_string()))?;

                let archive_path = work_dir.join(&asset_name);
                let ctrl_prog = self.clone();
                let jid_prog = job_id.to_string();
                let tag_prog = tag.clone();
                download_file_streaming(
                    &client,
                    &archive_url,
                    &archive_path,
                    MAX_UPGRADE_ARCHIVE_BYTES,
                    &cancel,
                    move |dl, total| {
                        let c = ctrl_prog.clone();
                        let j = jid_prog.clone();
                        let t = tag_prog.clone();
                        tokio::spawn(async move {
                            c.emit_progress(DaemonUpgradeProgress {
                                job_id: j,
                                stage: UpgradeStage::Downloading,
                                target_version: Some(t),
                                downloaded_bytes: dl,
                                total_bytes: total,
                                message: None,
                                error: None,
                            })
                            .await;
                        });
                    },
                )
                .await?;

                self.emit_progress(DaemonUpgradeProgress {
                    job_id: job_id.to_string(),
                    stage: UpgradeStage::Verifying,
                    target_version: Some(tag.clone()),
                    downloaded_bytes: 0,
                    total_bytes: None,
                    message: Some("Verifying SHA-256 checksum".into()),
                    error: None,
                })
                .await;

                verify_file_sha256(&archive_path, &expected_sha)
                    .map_err(|e| JobOutcome::Failed(e.to_string()))?;
                check_cancelled(&cancel)?;

                self.emit_progress(DaemonUpgradeProgress {
                    job_id: job_id.to_string(),
                    stage: UpgradeStage::Extracting,
                    target_version: Some(tag.clone()),
                    downloaded_bytes: 0,
                    total_bytes: None,
                    message: Some("Extracting nyaterminald archive".into()),
                    error: None,
                })
                .await;

                let extracted = work_dir.join("nyaterminald");
                extract_daemon_from_tar_gz(&archive_path, &extracted)
                    .map_err(|e| JobOutcome::Failed(e.to_string()))?;
                (extracted, Some(target_norm))
            }
            UpgradeSource::StagedUpload {
                staged_path,
                format,
                expected_sha256,
                checksums_txt,
                checksums_sig,
            } => {
                // Strictly verify staged_path lives inside daemon's own staging root (no path traversal!).
                let staging_root = std::fs::canonicalize(self.staging_root()).map_err(|e| {
                    JobOutcome::Failed(format!("upgrade staging root unavailable: {e}"))
                })?;
                let uploaded_path = std::fs::canonicalize(&staged_path).map_err(|e| {
                    JobOutcome::Failed(format!("staged upload '{}' not found: {e}", staged_path))
                })?;
                if !uploaded_path.starts_with(&staging_root) {
                    return Err(JobOutcome::Failed(
                        "rejected staged upload outside daemon upgrade staging directory".into(),
                    ));
                }
                let _staged_cleanup = uploaded_path
                    .parent()
                    .filter(|p| *p != staging_root.as_path())
                    .map(|p| TempDirDropGuard(p.to_path_buf()));

                self.emit_progress(DaemonUpgradeProgress {
                    job_id: job_id.to_string(),
                    stage: UpgradeStage::Verifying,
                    target_version: req.target_version.clone(),
                    downloaded_bytes: 0,
                    total_bytes: None,
                    message: Some("Verifying pushed upgrade artifact".into()),
                    error: None,
                })
                .await;

                let actual_sha = sha256_file_hex(&uploaded_path)
                    .map_err(|e| JobOutcome::Failed(e.to_string()))?;

                if let Some(exp) = &expected_sha256 {
                    let exp_lc = exp.trim().to_ascii_lowercase();
                    if actual_sha != exp_lc {
                        return Err(JobOutcome::Failed(format!(
                            "pushed artifact SHA-256 mismatch: expected {exp_lc}, got {actual_sha}"
                        )));
                    }
                }

                if let Some(sums) = checksums_txt.as_deref() {
                    verify_manifest_signature_policy(
                        sums,
                        checksums_sig.as_deref(),
                        &trusted_keys,
                        require_sig,
                    )
                    .map_err(|e| JobOutcome::Failed(e.to_string()))?;

                    let fname = uploaded_path
                        .file_name()
                        .map(|s| s.to_string_lossy().to_string())
                        .unwrap_or_default();
                    let manifest_sha = parse_sha256sums_entry(sums, &fname)
                        .map_err(|e| JobOutcome::Failed(e.to_string()))?;
                    if actual_sha != manifest_sha {
                        return Err(JobOutcome::Failed(format!(
                            "pushed artifact SHA-256 does not match SHA256SUMS.txt: expected {manifest_sha}, got {actual_sha}"
                        )));
                    }
                } else if require_sig {
                    return Err(JobOutcome::Failed(
                        "host requires signed release manifest (checksums_txt + checksums_sig) for pushed upgrades".into(),
                    ));
                }

                check_cancelled(&cancel)?;

                let extracted = work_dir.join("nyaterminald");
                match format {
                    UpgradeArchiveFormat::TarGz => {
                        self.emit_progress(DaemonUpgradeProgress {
                            job_id: job_id.to_string(),
                            stage: UpgradeStage::Extracting,
                            target_version: req.target_version.clone(),
                            downloaded_bytes: 0,
                            total_bytes: None,
                            message: Some("Extracting pushed tar.gz archive".into()),
                            error: None,
                        })
                        .await;
                        extract_daemon_from_tar_gz(&uploaded_path, &extracted)
                            .map_err(|e| JobOutcome::Failed(e.to_string()))?;
                    }
                    UpgradeArchiveFormat::RawBinary => {
                        copy_file_executable(&uploaded_path, &extracted)
                            .map_err(|e| JobOutcome::Failed(e.to_string()))?;
                    }
                }
                (
                    extracted,
                    req.target_version.as_deref().map(normalize_version_str),
                )
            }
        };

        check_cancelled(&cancel)?;

        self.emit_progress(DaemonUpgradeProgress {
            job_id: job_id.to_string(),
            stage: UpgradeStage::Preflight,
            target_version: expected_version.clone(),
            downloaded_bytes: 0,
            total_bytes: None,
            message: Some("Running pre-flight binary check".into()),
            error: None,
        })
        .await;

        let candidate_info = verify_candidate_binary(&staged_bin, expected_version.as_deref())
            .await
            .map_err(|e| JobOutcome::Failed(e.to_string()))?;

        if !req.force
            && compare_semver(&candidate_info.version, APP_VERSION)
                != Some(std::cmp::Ordering::Greater)
        {
            return Err(JobOutcome::Failed(format!(
                "candidate v{} is not newer than current v{APP_VERSION} (pass force=true to allow reinstall/downgrade)",
                candidate_info.version
            )));
        }

        check_cancelled(&cancel)?;

        // Point of no return: atomically stage & replace binary before triggering `execve`.
        self.set_cancellable(false).await;
        self.emit_progress(DaemonUpgradeProgress {
            job_id: job_id.to_string(),
            stage: UpgradeStage::Staging,
            target_version: Some(format!("v{}", candidate_info.version)),
            downloaded_bytes: 0,
            total_bytes: None,
            message: Some(format!(
                "Installing verified nyaterminald v{}",
                candidate_info.version
            )),
            error: None,
        })
        .await;

        let current_exe =
            resolve_stable_exe_path().map_err(|e| JobOutcome::Failed(e.to_string()))?;
        let plan = install_verified_binary(
            &staged_bin,
            &current_exe,
            &self.cfg.config_dir,
            &candidate_info.version,
        )
        .map_err(|e| JobOutcome::Failed(e.to_string()))?;

        info!(
            "staged verified nyaterminald v{} -> {} (managed_dir={})",
            candidate_info.version,
            plan.target_bin.display(),
            plan.used_managed_dir
        );
        Ok(plan)
    }

    /// Optional opt-in background auto-upgrade loop (inactive unless `auto_upgrade != Off`).
    pub fn spawn_auto_upgrade_loop(&self) -> Option<tokio::task::JoinHandle<()>> {
        if matches!(self.cfg.auto_upgrade, AutoUpgradePolicy::Off) {
            return None;
        }
        let ctrl = self.clone();
        let interval_secs = self.cfg.auto_upgrade_interval_secs.max(60);
        Some(tokio::spawn(async move {
            // Brief initial delay so daemon settles after startup/relay auth.
            tokio::time::sleep(Duration::from_secs(30)).await;
            let mut ticker = tokio::time::interval(Duration::from_secs(interval_secs));
            ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            loop {
                ticker.tick().await;
                if let Err(e) = ctrl.check_and_apply_auto_upgrade().await {
                    warn!("auto-upgrade check failed: {e}");
                }
            }
        }))
    }

    async fn check_and_apply_auto_upgrade(&self) -> Result<()> {
        let repo = self
            .cfg
            .github_repo
            .clone()
            .unwrap_or_else(|| DEFAULT_GITHUB_REPO.to_string());
        let (tag, _base) = resolve_release_target(
            None,
            self.cfg.relay_url.as_deref(),
            self.cfg.insecure_skip_tls_verify,
            &repo,
            self.cfg.download_base_url.as_deref(),
            self.cfg.github_mirror.as_deref(),
        )
        .await?;
        let target_norm = normalize_version_str(&tag);
        if !policy_allows_upgrade(self.cfg.auto_upgrade, APP_VERSION, &target_norm) {
            return Ok(());
        }
        info!(
            "auto-upgrade policy ({:?}) triggered: v{} -> v{}",
            self.cfg.auto_upgrade, APP_VERSION, target_norm
        );
        let _ = self
            .start_upgrade(StartUpgradeRequest {
                target_version: Some(tag),
                source: UpgradeSource::GitHubReleases {
                    github_repo: self.cfg.github_repo.clone(),
                    download_base_url: self.cfg.download_base_url.clone(),
                    mirror: self.cfg.github_mirror.clone(),
                },
                force: false,
            })
            .await;
        Ok(())
    }
}

/// Standalone local CLI self-update (`nyaterminald self-update`) reusing the exact same
/// verification, extraction, pre-flight, and atomic install pipeline.
#[allow(clippy::too_many_arguments)]
pub async fn download_and_install_local_self_update(
    config_dir: &Path,
    relay_url: Option<&str>,
    insecure_skip_tls_verify: bool,
    target_version: Option<&str>,
    github_repo: Option<&str>,
    download_base_url: Option<&str>,
    mirror: Option<&str>,
    trusted_pubkeys: &[String],
    require_sig_override: Option<bool>,
    force: bool,
    dry_run: bool,
) -> Result<Option<(String, InstalledBinaryPlan)>> {
    let repo = github_repo.unwrap_or(DEFAULT_GITHUB_REPO);
    let (tag, base_url) = resolve_release_target(
        target_version,
        relay_url,
        insecure_skip_tls_verify,
        repo,
        download_base_url,
        mirror,
    )
    .await?;
    let target_norm = normalize_version_str(&tag);

    if !force && compare_semver(&target_norm, APP_VERSION) != Some(std::cmp::Ordering::Greater) {
        println!("nyaterminald is already up to date (current v{APP_VERSION}, target v{target_norm}).");
        return Ok(None);
    }

    if dry_run {
        println!(
            "Update available: v{APP_VERSION} -> v{target_norm} (asset: {}/{})",
            base_url.trim_end_matches('/'),
            release_archive_name(&tag, current_os_name(), current_arch())
        );
        return Ok(None);
    }

    let keys = effective_trusted_release_pubkeys(trusted_pubkeys);
    let require_sig = effective_require_signature(require_sig_override, &keys)?;

    let work_dir = config_dir
        .join("upgrade-tmp")
        .join(format!("cli-{}", ulid::Ulid::new()));
    std::fs::create_dir_all(&work_dir)?;
    let _cleanup = TempDirDropGuard(work_dir.clone());

    let asset_name = release_archive_name(&tag, current_os_name(), current_arch());
    let archive_url = format!("{}/{asset_name}", base_url.trim_end_matches('/'));
    let sums_url = format!("{}/SHA256SUMS.txt", base_url.trim_end_matches('/'));
    let sig_url = format!("{}/SHA256SUMS.txt.sig", base_url.trim_end_matches('/'));

    let client = build_http_client(insecure_skip_tls_verify, 120)?;
    println!("Downloading {archive_url}...");
    let sums_bytes = fetch_bytes_checked(&client, &sums_url, 1024 * 1024).await?;
    let sig_bytes = fetch_optional_bytes(&client, &sig_url, 64 * 1024).await?;
    verify_manifest_signature_policy(&sums_bytes, sig_bytes.as_deref(), &keys, require_sig)?;

    let expected_sha = parse_sha256sums_entry(&sums_bytes, &asset_name)?;
    let archive_path = work_dir.join(&asset_name);
    let cancel = AtomicBool::new(false);
    download_file_streaming(
        &client,
        &archive_url,
        &archive_path,
        MAX_UPGRADE_ARCHIVE_BYTES,
        &cancel,
        |_, _| {},
    )
    .await
    .map_err(|e| match e {
        JobOutcome::Cancelled => anyhow!("cancelled"),
        JobOutcome::Failed(s) => anyhow!(s),
    })?;

    verify_file_sha256(&archive_path, &expected_sha)?;
    println!("Verified SHA-256 ({expected_sha}).");

    let extracted = work_dir.join("nyaterminald");
    extract_daemon_from_tar_gz(&archive_path, &extracted)?;
    let info = verify_candidate_binary(&extracted, Some(&target_norm)).await?;
    println!("Pre-flight check passed: nyaterminald v{}", info.version);

    let current_exe = resolve_stable_exe_path()?;
    let plan = install_verified_binary(&extracted, &current_exe, config_dir, &info.version)?;
    println!(
        "Installed nyaterminald v{} -> {}{}",
        info.version,
        plan.target_bin.display(),
        if plan.used_managed_dir {
            " (managed versions dir)"
        } else {
            ""
        }
    );
    Ok(Some((info.version, plan)))
}

enum JobOutcome {
    Cancelled,
    Failed(String),
}

fn check_cancelled(cancel: &AtomicBool) -> std::result::Result<(), JobOutcome> {
    if cancel.load(Ordering::Acquire) {
        Err(JobOutcome::Cancelled)
    } else {
        Ok(())
    }
}

struct TempDirDropGuard(PathBuf);
impl Drop for TempDirDropGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

pub fn cleanup_upgrade_workdirs(config_dir: &Path) {
    for sub in ["upgrade-tmp", "upgrade-staging"] {
        let dir = config_dir.join(sub);
        if dir.is_dir() {
            let _ = std::fs::remove_dir_all(&dir);
        }
    }
}

pub fn release_archive_name(tag: &str, os: &str, arch: &str) -> String {
    let tag_v = if tag.starts_with('v') {
        tag.to_string()
    } else {
        format!("v{tag}")
    };
    format!("nyaterminald-{tag_v}-{os}-{arch}.tar.gz")
}

pub fn effective_trusted_release_pubkeys(config_keys: &[String]) -> Vec<String> {
    let mut out = Vec::new();
    for k in BUILTIN_RELEASE_PUBKEYS {
        let t = k.trim();
        if !t.is_empty() && !out.iter().any(|x| x == t) {
            out.push(t.to_string());
        }
    }
    for k in config_keys {
        let t = k.trim();
        if !t.is_empty() && !out.iter().any(|x| x == t) {
            out.push(t.to_string());
        }
    }
    if let Ok(env_val) = std::env::var("NYATERMINAL_RELEASE_PUBKEYS") {
        for part in env_val.split(|c: char| c == ',' || c.is_whitespace()) {
            let t = part.trim();
            if !t.is_empty() && !out.iter().any(|x| x == t) {
                out.push(t.to_string());
            }
        }
    }
    out
}

pub fn effective_require_signature(
    explicit_override: Option<bool>,
    trusted_keys: &[String],
) -> Result<bool> {
    match explicit_override {
        Some(true) => {
            if trusted_keys.is_empty() {
                return Err(anyhow!(
                    "require_release_signature is enabled, but no trusted_release_pubkeys are configured"
                ));
            }
            Ok(true)
        }
        Some(false) => Ok(false),
        None => Ok(!trusted_keys.is_empty()),
    }
}

pub fn verify_manifest_signature_policy(
    sums_bytes: &[u8],
    sig_bytes: Option<&[u8]>,
    trusted_keys: &[String],
    require_sig: bool,
) -> Result<()> {
    match (sig_bytes, trusted_keys.is_empty()) {
        (Some(sig), false) => {
            verify_release_manifest(sums_bytes, sig, trusted_keys)
                .map_err(|e| anyhow!("Ed25519 release signature verification failed: {e}"))?;
            Ok(())
        }
        (None, _) if require_sig => Err(anyhow!(
            "release signature (SHA256SUMS.txt.sig) is required by policy but missing"
        )),
        (Some(_), true) if require_sig => Err(anyhow!(
            "release signature is required by policy but no trusted public keys are configured"
        )),
        _ => Ok(()),
    }
}

pub fn parse_sha256sums_entry(sums_bytes: &[u8], asset_name: &str) -> Result<String> {
    let text = std::str::from_utf8(sums_bytes)
        .map_err(|_| anyhow!("SHA256SUMS.txt is not valid UTF-8"))?;
    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let mut parts = trimmed.split_whitespace();
        let Some(hash) = parts.next() else {
            continue;
        };
        let Some(raw_name) = parts.next() else {
            continue;
        };
        let clean_name = raw_name.trim_start_matches('*').trim_start_matches("./");
        if clean_name == asset_name {
            if hash.len() != 64 || !hash.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err(anyhow!("invalid SHA-256 digest in SHA256SUMS.txt for '{asset_name}'"));
            }
            return Ok(hash.to_ascii_lowercase());
        }
    }
    Err(anyhow!("entry '{asset_name}' not found in SHA256SUMS.txt"))
}

pub fn sha256_file_hex(path: &Path) -> Result<String> {
    let mut file = std::fs::File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 32 * 1024];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex::encode(hasher.finalize()))
}

pub fn verify_file_sha256(path: &Path, expected_hex: &str) -> Result<()> {
    let actual = sha256_file_hex(path)?;
    let expected = expected_hex.trim().to_ascii_lowercase();
    if actual != expected {
        return Err(anyhow!(
            "SHA-256 verification failed for '{}': expected {expected}, actual {actual}",
            path.display()
        ));
    }
    Ok(())
}

/// Pure-Rust `.tar.gz` extractor for `nyaterminald` with strict path-traversal & size guards.
pub fn extract_daemon_from_tar_gz(archive_path: &Path, dest_bin: &Path) -> Result<()> {
    let file = std::fs::File::open(archive_path)?;
    let gz = flate2::read::GzDecoder::new(file);
    let mut archive = tar::Archive::new(gz);

    for entry_res in archive.entries()? {
        let mut entry = entry_res?;
        if !entry.header().entry_type().is_file() {
            continue;
        }
        let path = entry.path()?.into_owned();
        if path.components().any(|c| {
            matches!(
                c,
                Component::ParentDir | Component::RootDir | Component::Prefix(_)
            )
        }) {
            return Err(anyhow!(
                "rejected unsafe archive path '{}'",
                path.display()
            ));
        }
        if path.file_name().and_then(|s| s.to_str()) != Some("nyaterminald") {
            continue;
        }

        if let Some(parent) = dest_bin.parent() {
            std::fs::create_dir_all(parent)?;
        }
        #[cfg(unix)]
        let mut out = {
            use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
            let f = std::fs::OpenOptions::new()
                .create(true)
                .truncate(true)
                .write(true)
                .mode(0o755)
                .open(dest_bin)?;
            let _ = f.set_permissions(std::fs::Permissions::from_mode(0o755));
            f
        };
        #[cfg(not(unix))]
        let mut out = std::fs::OpenOptions::new()
            .create(true)
            .truncate(true)
            .write(true)
            .open(dest_bin)?;

        let mut limited = (&mut entry).take(MAX_UPGRADE_BINARY_BYTES + 1);
        let written = std::io::copy(&mut limited, &mut out)?;
        if written == 0 || written > MAX_UPGRADE_BINARY_BYTES {
            let _ = std::fs::remove_file(dest_bin);
            return Err(anyhow!(
                "extracted nyaterminald size {written} bytes is out of bounds"
            ));
        }
        out.flush()?;
        out.sync_all()?;
        return Ok(());
    }

    Err(anyhow!(
        "archive '{}' did not contain a regular 'nyaterminald' binary",
        archive_path.display()
    ))
}

fn copy_file_executable(src: &Path, dst: &Path) -> Result<()> {
    let meta = std::fs::metadata(src)?;
    if !meta.is_file() || meta.len() == 0 || meta.len() > MAX_UPGRADE_BINARY_BYTES {
        return Err(anyhow!(
            "binary '{}' size {} out of bounds",
            src.display(),
            meta.len()
        ));
    }
    let mut reader = std::fs::File::open(src)?;
    #[cfg(unix)]
    let mut writer = {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let f = std::fs::OpenOptions::new()
            .create(true)
            .truncate(true)
            .write(true)
            .mode(0o755)
            .open(dst)?;
        let _ = f.set_permissions(std::fs::Permissions::from_mode(0o755));
        f
    };
    #[cfg(not(unix))]
    let mut writer = std::fs::OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .open(dst)?;
    std::io::copy(&mut reader, &mut writer)?;
    writer.sync_all()?;
    Ok(())
}

fn build_http_client(insecure: bool, timeout_secs: u64) -> Result<reqwest::Client> {
    Ok(reqwest::Client::builder()
        .danger_accept_invalid_certs(insecure)
        .user_agent(format!("nyaterminald/{APP_VERSION}"))
        .timeout(Duration::from_secs(timeout_secs))
        .build()?)
}

fn apply_mirror(url: &str, mirror: Option<&str>) -> String {
    match mirror.map(str::trim).filter(|m| !m.is_empty()) {
        Some(m) => format!("{}/{url}", m.trim_end_matches('/')),
        None => url.to_string(),
    }
}

/// Resolves `(release_tag, effective_release_dir_url)` using relay metadata when available and
/// GitHub `/releases/latest` redirect fallback (zero GitHub API rate-limit usage).
pub async fn resolve_release_target(
    requested_version: Option<&str>,
    relay_url: Option<&str>,
    insecure: bool,
    github_repo: &str,
    download_base_url: Option<&str>,
    mirror: Option<&str>,
) -> Result<(String, String)> {
    let client = build_http_client(insecure, 20)?;

    let mut effective_repo = github_repo.trim().trim_matches('/').to_string();
    let mut effective_base = download_base_url
        .map(|s| s.trim().trim_end_matches('/').to_string())
        .filter(|s| !s.is_empty());
    let mut resolved_ver = requested_version
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from);

    if resolved_ver.is_none() || effective_base.is_none() {
        if let Some(rurl) = relay_url.map(str::trim).filter(|s| !s.is_empty()) {
            let ver_url = format!("{}/api/version", rurl.trim_end_matches('/'));
            if let Ok(resp) = client.get(&ver_url).send().await {
                if resp.status().is_success() {
                    if let Ok(info) = resp.json::<RelayVersionInfo>().await {
                        if resolved_ver.is_none()
                            && !info.recommended_daemon_version.trim().is_empty()
                            && (info.recommended_daemon_version.eq_ignore_ascii_case("latest")
                                || crate::upgrade::compare_semver(
                                    &info.recommended_daemon_version,
                                    APP_VERSION,
                                ) == Some(std::cmp::Ordering::Greater))
                        {
                            resolved_ver = Some(info.recommended_daemon_version);
                        }
                        if effective_base.is_none() && !info.download_base_url.trim().is_empty() {
                            effective_base =
                                Some(info.download_base_url.trim_end_matches('/').to_string());
                        }
                        if effective_repo.is_empty() && !info.github_repo.trim().is_empty() {
                            effective_repo = info.github_repo.trim_matches('/').to_string();
                        }
                    }
                }
            }
        }
    }

    if effective_repo.is_empty() {
        effective_repo = DEFAULT_GITHUB_REPO.to_string();
    }

    let raw_tag = resolved_ver.unwrap_or_else(|| "latest".into());
    let tag = if raw_tag.eq_ignore_ascii_case("latest") {
        let latest_url = apply_mirror(
            &format!("https://github.com/{effective_repo}/releases/latest"),
            mirror,
        );
        let resp = client.get(&latest_url).send().await?;
        if !resp.status().is_success() {
            return Err(anyhow!(
                "failed to resolve latest release from {latest_url}: HTTP {}",
                resp.status()
            ));
        }
        let final_url = resp.url().as_str().trim_end_matches('/');
        let candidate = final_url.rsplit('/').next().unwrap_or("");
        if !candidate.starts_with('v') {
            return Err(anyhow!(
                "failed to resolve latest release tag (got '{candidate}' from '{final_url}')"
            ));
        }
        candidate.to_string()
    } else if raw_tag.starts_with('v') {
        raw_tag
    } else {
        format!("v{raw_tag}")
    };

    let raw_base = effective_base
        .unwrap_or_else(|| format!("https://github.com/{effective_repo}/releases/download"));
    let release_dir_url = format!("{}/{tag}", apply_mirror(&raw_base, mirror).trim_end_matches('/'));
    Ok((tag, release_dir_url))
}

async fn fetch_bytes_checked(client: &reqwest::Client, url: &str, max_bytes: u64) -> Result<Vec<u8>> {
    let resp = client.get(url).send().await?;
    if !resp.status().is_success() {
        return Err(anyhow!("HTTP {} for {url}", resp.status()));
    }
    if let Some(len) = resp.content_length() {
        if len > max_bytes {
            return Err(anyhow!("response too large ({len} bytes) for {url}"));
        }
    }
    let bytes = resp.bytes().await?;
    if bytes.len() as u64 > max_bytes {
        return Err(anyhow!("response exceeded {max_bytes} bytes for {url}"));
    }
    Ok(bytes.to_vec())
}

async fn fetch_optional_bytes(
    client: &reqwest::Client,
    url: &str,
    max_bytes: u64,
) -> Result<Option<Vec<u8>>> {
    let resp = client.get(url).send().await?;
    if resp.status() == reqwest::StatusCode::NOT_FOUND {
        return Ok(None);
    }
    if !resp.status().is_success() {
        return Err(anyhow!("HTTP {} for {url}", resp.status()));
    }
    let bytes = resp.bytes().await?;
    if bytes.len() as u64 > max_bytes {
        return Err(anyhow!("response exceeded {max_bytes} bytes for {url}"));
    }
    Ok(Some(bytes.to_vec()))
}

async fn download_file_streaming<F>(
    client: &reqwest::Client,
    url: &str,
    dest: &Path,
    max_bytes: u64,
    cancel: &AtomicBool,
    on_progress: F,
) -> std::result::Result<u64, JobOutcome>
where
    F: Fn(u64, Option<u64>),
{
    let resp = client
        .get(url)
        .send()
        .await
        .map_err(|e| JobOutcome::Failed(format!("GET {url} failed: {e}")))?;
    if !resp.status().is_success() {
        return Err(JobOutcome::Failed(format!(
            "HTTP {} downloading {url}",
            resp.status()
        )));
    }
    let total = resp.content_length();
    if let Some(len) = total {
        if len > max_bytes {
            return Err(JobOutcome::Failed(format!(
                "archive size {len} exceeds maximum {max_bytes} bytes"
            )));
        }
    }

    let mut file = tokio::fs::File::create(dest)
        .await
        .map_err(|e| JobOutcome::Failed(e.to_string()))?;
    let mut stream = resp.bytes_stream();
    let mut downloaded = 0u64;
    let mut last_emit = Instant::now();
    let mut last_bytes = 0u64;

    while let Some(chunk_res) = stream.next().await {
        check_cancelled(cancel)?;
        let chunk = chunk_res.map_err(|e| JobOutcome::Failed(format!("download read error: {e}")))?;
        downloaded = downloaded.saturating_add(chunk.len() as u64);
        if downloaded > max_bytes {
            return Err(JobOutcome::Failed(format!(
                "download exceeded maximum {max_bytes} bytes"
            )));
        }
        file.write_all(&chunk)
            .await
            .map_err(|e| JobOutcome::Failed(e.to_string()))?;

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
        .map_err(|e| JobOutcome::Failed(e.to_string()))?;
    on_progress(downloaded, total);
    Ok(downloaded)
}

#[cfg(test)]
mod tests {
    use super::*;
    use nyaterminal_crypto::{generate_release_keypair, sign_release_manifest};

    #[test]
    fn parse_sha256sums_handles_gnu_and_bsd_formats() {
        let hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
        let sums = format!(
            "# comment\n{hash}  nyaterminald-v0.2.3-linux-x86_64.tar.gz\n{hash} *./nyaterminald-v0.2.3-darwin-aarch64.tar.gz\n"
        );
        assert_eq!(
            parse_sha256sums_entry(sums.as_bytes(), "nyaterminald-v0.2.3-linux-x86_64.tar.gz")
                .unwrap(),
            hash
        );
        assert_eq!(
            parse_sha256sums_entry(sums.as_bytes(), "nyaterminald-v0.2.3-darwin-aarch64.tar.gz")
                .unwrap(),
            hash
        );
        assert!(parse_sha256sums_entry(sums.as_bytes(), "missing.tar.gz").is_err());
    }

    #[test]
    fn signature_policy_enforcement_matrix() {
        let (sec, pk) = generate_release_keypair();
        let sums = b"deadbeef  nyaterminald-v0.2.3-linux-x86_64.tar.gz\n";
        let sig = sign_release_manifest(&sec, sums).unwrap();

        // No keys configured + policy not required -> allows unsigned
        verify_manifest_signature_policy(sums, None, &[], false).unwrap();
        // Required but missing -> error
        assert!(verify_manifest_signature_policy(sums, None, std::slice::from_ref(&pk), true).is_err());
        // Valid signature -> ok
        verify_manifest_signature_policy(sums, Some(sig.as_bytes()), std::slice::from_ref(&pk), true)
            .unwrap();
        // Tampered manifest -> error even when require_sig is false if sig + keys are both present
        let tampered = b"cafebabe  nyaterminald-v0.2.3-linux-x86_64.tar.gz\n";
        assert!(
            verify_manifest_signature_policy(tampered, Some(sig.as_bytes()), &[pk], false).is_err()
        );
    }

    #[test]
    fn extract_tar_gz_valid_and_rejects_path_traversal() {
        let dir = std::env::temp_dir().join(format!("nyaterminal-tar-test-{}", ulid::Ulid::new()));
        std::fs::create_dir_all(&dir).unwrap();
        let _guard = TempDirDropGuard(dir.clone());

        // 1. Valid tar.gz containing nyaterminald
        let good_tar = dir.join("good.tar.gz");
        {
            let f = std::fs::File::create(&good_tar).unwrap();
            let enc = flate2::write::GzEncoder::new(f, flate2::Compression::default());
            let mut builder = tar::Builder::new(enc);
            let payload = b"#!/bin/sh\necho ok\n";
            let mut hdr = tar::Header::new_gnu();
            hdr.set_size(payload.len() as u64);
            hdr.set_mode(0o755);
            hdr.set_cksum();
            builder
                .append_data(&mut hdr, "nyaterminald", &payload[..])
                .unwrap();
            builder.into_inner().unwrap().finish().unwrap();
        }
        let out_bin = dir.join("extracted");
        extract_daemon_from_tar_gz(&good_tar, &out_bin).unwrap();
        assert_eq!(std::fs::read(&out_bin).unwrap(), b"#!/bin/sh\necho ok\n");

        // 2. Malicious tar.gz with path traversal `../nyaterminald`
        let bad_tar = dir.join("bad.tar.gz");
        {
            let f = std::fs::File::create(&bad_tar).unwrap();
            let enc = flate2::write::GzEncoder::new(f, flate2::Compression::default());
            let mut builder = tar::Builder::new(enc);
            let payload = b"evil";
            let mut hdr = tar::Header::new_gnu();
            // Write raw header bytes to bypass tar::Builder's own parent-dir safety check
            hdr.set_size(payload.len() as u64);
            hdr.set_mode(0o755);
            let name_bytes = b"../nyaterminald";
            hdr.as_gnu_mut().unwrap().name[..name_bytes.len()].copy_from_slice(name_bytes);
            hdr.set_cksum();
            builder.append(&hdr, &payload[..]).unwrap();
            builder.into_inner().unwrap().finish().unwrap();
        }
        let bad_out = dir.join("should-not-exist");
        assert!(extract_daemon_from_tar_gz(&bad_tar, &bad_out).is_err());
        assert!(!bad_out.exists());
    }
}

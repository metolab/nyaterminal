//! Unified daemon self-upgrade engine supporting:
//! - Direct signed channel manifest pull (`UpgradeSource::Channel` -> Auto/GitHub/CNB/Custom)
//! - Client E2EE fallback push (`UpgradeSource::StagedPush` -> for offline/intranet hosts or local dev binaries)
//!
//! Enforces mandatory Ed25519 manifest signature verification against built-in + configured public
//! keys, exact asset size & SHA-256 checks, pure-Rust `.tar.gz` extraction with zip-bomb/traversal
//! guards, pre-flight `<binary> self-check` validation, atomic installation with `.prev` backup
//! (or managed `versions/current` fallback), and zero-downtime `execve` PTY handoff.

use crate::daemon::UpgradeRequest;
use crate::upgrade::{
    InstalledBinaryPlan, compare_semver, install_verified_binary, is_dir_writable,
    managed_versions_dir, normalize_version_str, policy_allows_upgrade, resolve_stable_exe_path,
    verify_candidate_binary,
};
use anyhow::{Result, anyhow};
use nyaterminal_crypto::{effective_trusted_release_pubkeys, verify_channel_manifest};
use nyaterminal_proto::{
    AutoUpgradePolicy, DaemonUpgradeProgress, HostEvent, HostRuntimeInfo,
    MIN_SUPPORTED_PROTOCOL_VERSION, PROTOCOL_VERSION, ProtoError, RollbackNotice,
    StartUpgradeRequest, StartUpgradeResponse, UpdateChannel, UpdateSource, UpgradeArchiveFormat,
    UpgradeErrorCode, UpgradeSource, UpgradeStage, current_arch, current_os_name,
};
use nyaterminal_transport::{
    UpdateFetchError, download_verified_asset_to_file, fetch_verified_manifest,
    sha256_file_hex_async,
};
use parking_lot::Mutex as SyncMutex;
use std::collections::HashMap;
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;
use tokio::sync::{Mutex, broadcast, mpsc};
use tracing::{info, warn};

pub const DAEMON_VERSION: &str = env!("CARGO_PKG_VERSION");
pub const MAX_UPGRADE_ARCHIVE_BYTES: u64 = 512 * 1024 * 1024; // 512 MiB
pub const MAX_UPGRADE_BINARY_BYTES: u64 = 512 * 1024 * 1024; // 512 MiB
const MAX_DECOMPRESSED_STREAM_BYTES: u64 = 1024 * 1024 * 1024; // 1 GiB gzip-bomb cap

#[derive(Debug, Clone)]
pub struct SelfUpdateRuntimeConfig {
    pub config_dir: PathBuf,
    pub generation: u64,
    pub relay_url: Option<String>,
    pub insecure_skip_tls_verify: bool,
    pub update_channel: UpdateChannel,
    pub update_source: UpdateSource,
    pub trusted_release_pubkeys: Vec<String>,
    pub auto_upgrade: AutoUpgradePolicy,
    pub auto_upgrade_interval_secs: u64,
    /// Must be explicitly enabled in `nyaterminald.json` to permit `allow_unsigned: true` pushes.
    pub allow_unsigned_push: bool,
    /// Present when this process booted via automatic startup rollback from a failed hot upgrade.
    pub last_rollback: Option<RollbackNotice>,
}

impl Default for SelfUpdateRuntimeConfig {
    fn default() -> Self {
        Self {
            config_dir: PathBuf::from("."),
            generation: 1,
            relay_url: None,
            insecure_skip_tls_verify: false,
            update_channel: UpdateChannel::Stable,
            update_source: UpdateSource::Auto,
            trusted_release_pubkeys: Vec::new(),
            auto_upgrade: AutoUpgradePolicy::Off,
            auto_upgrade_interval_secs: 6 * 3600,
            allow_unsigned_push: false,
            last_rollback: None,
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

/// Coordinates remote, local IPC, and background automated daemon upgrades with single-flight
/// locking and live `HostEvent::UpgradeProgress` broadcasting.
#[derive(Clone)]
pub struct UpgradeController {
    cfg: Arc<SelfUpdateRuntimeConfig>,
    upgrade_tx: mpsc::Sender<UpgradeRequest>,
    events_tx: broadcast::Sender<HostEvent>,
    state: Arc<Mutex<UpgradeJobState>>,
    staged_uploads: Arc<SyncMutex<HashMap<(u64, u64), PathBuf>>>,
}

impl UpgradeController {
    pub fn new(
        cfg: SelfUpdateRuntimeConfig,
        upgrade_tx: mpsc::Sender<UpgradeRequest>,
        events_tx: broadcast::Sender<HostEvent>,
    ) -> Self {
        cleanup_upgrade_workdirs(&cfg.config_dir);
        Self {
            cfg: Arc::new(cfg),
            upgrade_tx,
            events_tx,
            state: Arc::new(Mutex::new(UpgradeJobState::default())),
            staged_uploads: Arc::new(SyncMutex::new(HashMap::new())),
        }
    }

    pub fn config(&self) -> &SelfUpdateRuntimeConfig {
        &self.cfg
    }

    pub fn last_rollback(&self) -> Option<RollbackNotice> {
        self.cfg.last_rollback.clone()
    }

    pub fn staging_root(&self) -> PathBuf {
        self.cfg.config_dir.join("upgrade-staging")
    }

    pub fn temp_root(&self) -> PathBuf {
        self.cfg.config_dir.join("upgrade-tmp")
    }

    pub async fn upgrade_status(&self) -> Option<DaemonUpgradeProgress> {
        self.state.lock().await.progress.clone()
    }

    pub async fn host_info(&self) -> HostRuntimeInfo {
        let exe_path = resolve_stable_exe_path().unwrap_or_else(|_| PathBuf::from("nyaterminald"));
        let can_replace = exe_path.parent().map(is_dir_writable).unwrap_or(false);
        let active_upgrade = self.state.lock().await.progress.clone();

        HostRuntimeInfo {
            version: DAEMON_VERSION.to_string(),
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
            update_channel: self.cfg.update_channel,
            update_source: self.cfg.update_source.clone(),
            active_upgrade,
        }
    }

    /// Allocates a secure, daemon-owned staging path inside `<config_dir>/upgrade-staging/`
    /// for Client E2EE Push chunked uploads and tracks it under `(sub_id, transfer_id)` so
    /// abandoned transfers are cleaned up when the client disconnects.
    pub fn prepare_staged_upload_path(
        &self,
        sub_id: u64,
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

        let dir = root.join(format!("push-{sub_id}-{transfer_id}-{}", ulid::Ulid::new()));
        std::fs::create_dir_all(&dir).map_err(|e| ProtoError::Internal(e.to_string()))?;
        let full = dir.join(safe_name);
        if let Some(prev) = self
            .staged_uploads
            .lock()
            .insert((sub_id, transfer_id), full.clone())
        {
            self.remove_staged_upload_dir(&prev);
        }
        Ok(full)
    }

    pub fn peek_staged_upload_path(&self, sub_id: u64, transfer_id: u64) -> Option<PathBuf> {
        self.staged_uploads
            .lock()
            .get(&(sub_id, transfer_id))
            .cloned()
    }

    pub fn take_staged_upload_path(&self, sub_id: u64, transfer_id: u64) -> Option<PathBuf> {
        self.staged_uploads.lock().remove(&(sub_id, transfer_id))
    }

    pub fn discard_staged_upload_path(&self, sub_id: u64, transfer_id: u64) {
        if let Some(p) = self.staged_uploads.lock().remove(&(sub_id, transfer_id)) {
            self.remove_staged_upload_dir(&p);
        }
    }

    pub fn cleanup_session_staged_uploads(&self, sub_id: u64) {
        let abandoned: Vec<PathBuf> = {
            let mut map = self.staged_uploads.lock();
            let keys: Vec<(u64, u64)> = map
                .keys()
                .filter(|&&(sid, _)| sid == sub_id)
                .copied()
                .collect();
            keys.into_iter().filter_map(|k| map.remove(&k)).collect()
        };
        for p in abandoned {
            self.remove_staged_upload_dir(&p);
        }
    }

    fn remove_staged_upload_dir(&self, staged_file: &Path) {
        let Ok(root) = std::fs::canonicalize(self.staging_root()) else {
            return;
        };
        if let Some(parent) = staged_file.parent()
            && let Ok(canon_parent) = std::fs::canonicalize(parent)
            && canon_parent.starts_with(&root)
            && canon_parent != root
        {
            let _ = std::fs::remove_dir_all(canon_parent);
        }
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
    /// `HostEvent::UpgradeProgress` and readable via `upgrade_status()`.
    pub async fn start_upgrade(
        &self,
        req: StartUpgradeRequest,
    ) -> Result<StartUpgradeResponse, ProtoError> {
        self.start_upgrade_with_opts(req, None, None).await
    }

    pub async fn start_upgrade_with_opts(
        &self,
        req: StartUpgradeRequest,
        insecure_override: Option<bool>,
        expected_channel_override: Option<UpdateChannel>,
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
                message: Some("Checking release manifest…".into()),
                error: None,
                error_code: None,
            });
        }

        let initial_progress = self.state.lock().await.progress.clone();
        if let Some(p) = initial_progress {
            let _ = self.events_tx.send(HostEvent::UpgradeProgress(p));
        }

        let ctrl = self.clone();
        let jid = job_id.clone();
        tokio::spawn(async move {
            let res = ctrl
                .run_upgrade_job(
                    &jid,
                    req,
                    cancel_flag,
                    insecure_override,
                    expected_channel_override,
                )
                .await;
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
                        error_code: None,
                    })
                    .await;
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
                        ctrl.finish_error(
                            &jid,
                            UpgradeErrorCode::Internal,
                            "daemon main loop channel closed",
                        )
                        .await;
                    }
                }
                Err(JobOutcome::Cancelled) => {
                    let mut st = ctrl.state.lock().await;
                    st.in_flight = false;
                    st.cancellable = false;
                    let prog = DaemonUpgradeProgress {
                        job_id: jid,
                        stage: UpgradeStage::Cancelled,
                        target_version: st.progress.as_ref().and_then(|p| p.target_version.clone()),
                        downloaded_bytes: 0,
                        total_bytes: None,
                        message: Some("Upgrade cancelled".into()),
                        error: None,
                        error_code: Some(UpgradeErrorCode::Cancelled),
                    };
                    st.progress = Some(prog.clone());
                    drop(st);
                    let _ = ctrl.events_tx.send(HostEvent::UpgradeProgress(prog));
                }
                Err(JobOutcome::Failed(code, err_msg)) => {
                    warn!(
                        "daemon upgrade job {} failed ({:?}): {}",
                        jid, code, err_msg
                    );
                    ctrl.finish_error(&jid, code, &err_msg).await;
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
            progress.target_version = st.progress.as_ref().and_then(|p| p.target_version.clone());
        }
        st.progress = Some(progress.clone());
        drop(st);
        let _ = self.events_tx.send(HostEvent::UpgradeProgress(progress));
    }

    async fn set_cancellable(&self, cancellable: bool) {
        self.state.lock().await.cancellable = cancellable;
    }

    async fn finish_error(&self, job_id: &str, code: UpgradeErrorCode, err_msg: &str) {
        let mut st = self.state.lock().await;
        st.in_flight = false;
        st.cancellable = false;
        let prog = DaemonUpgradeProgress {
            job_id: job_id.to_string(),
            stage: UpgradeStage::Failed,
            target_version: st.progress.as_ref().and_then(|p| p.target_version.clone()),
            downloaded_bytes: 0,
            total_bytes: None,
            message: None,
            error: Some(err_msg.to_string()),
            error_code: Some(code),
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
        insecure_override: Option<bool>,
        expected_channel_override: Option<UpdateChannel>,
    ) -> std::result::Result<InstalledBinaryPlan, JobOutcome> {
        let work_dir = self.temp_root().join(format!("job-{job_id}"));
        std::fs::create_dir_all(&work_dir)
            .map_err(|e| JobOutcome::Failed(UpgradeErrorCode::InstallFailed, e.to_string()))?;
        let _cleanup = TempDirDropGuard(work_dir.clone());

        let trusted_keys = effective_trusted_release_pubkeys(&self.cfg.trusted_release_pubkeys);
        let user_agent = format!("nyaterminald/{DAEMON_VERSION}");
        let effective_insecure = insecure_override.unwrap_or(self.cfg.insecure_skip_tls_verify);

        let (staged_bin, expected_version) = match req.source {
            UpgradeSource::Channel { channel, source } => {
                let effective_source = source.unwrap_or_else(|| self.cfg.update_source.clone());

                let bundle = fetch_verified_manifest(
                    "host",
                    channel,
                    &effective_source,
                    &trusted_keys,
                    &user_agent,
                    effective_insecure,
                )
                .await
                .map_err(|e| JobOutcome::Failed(e.error_code(), e.to_string()))?;

                check_cancelled(&cancel)?;

                let target_norm = normalize_version_str(&bundle.manifest.version);
                if let Some(wanted) = req.target_version.as_deref() {
                    let wanted_norm = normalize_version_str(wanted);
                    if !wanted_norm.is_empty()
                        && !wanted_norm.eq_ignore_ascii_case("latest")
                        && wanted_norm != target_norm
                    {
                        return Err(JobOutcome::Failed(
                            UpgradeErrorCode::Internal,
                            format!(
                                "channel '{}' currently offers v{target_norm}, not requested v{wanted_norm}",
                                channel.as_str()
                            ),
                        ));
                    }
                }

                if !req.force
                    && compare_semver(&target_norm, DAEMON_VERSION)
                        != Some(std::cmp::Ordering::Greater)
                {
                    return Err(JobOutcome::Failed(
                        UpgradeErrorCode::AlreadyUpToDate,
                        format!(
                            "already at v{DAEMON_VERSION} (channel '{}' latest is v{target_norm}); pass force=true to reinstall",
                            channel.as_str()
                        ),
                    ));
                }

                self.emit_progress(DaemonUpgradeProgress {
                    job_id: job_id.to_string(),
                    stage: UpgradeStage::Downloading,
                    target_version: Some(format!("v{target_norm}")),
                    downloaded_bytes: 0,
                    total_bytes: bundle
                        .manifest
                        .asset_for(current_os_name(), current_arch())
                        .map(|a| a.size),
                    message: Some(format!(
                        "Downloading v{target_norm} via {} ({}/{})",
                        bundle.resolved_mirror.label(),
                        current_os_name(),
                        current_arch()
                    )),
                    error: None,
                    error_code: None,
                })
                .await;

                let archive_path = work_dir.join("archive.tar.gz");
                // Monotonic, bounded progress channel — never spawns per-chunk tasks or reorders updates.
                let (prog_tx, mut prog_rx) = mpsc::channel::<(u64, Option<u64>)>(4);
                let high_water = Arc::new(AtomicU64::new(0));
                let ctrl_prog = self.clone();
                let jid_prog = job_id.to_string();
                let ver_prog = format!("v{target_norm}");
                let prog_task = tokio::spawn(async move {
                    while let Some((dl, total)) = prog_rx.recv().await {
                        ctrl_prog
                            .emit_progress(DaemonUpgradeProgress {
                                job_id: jid_prog.clone(),
                                stage: UpgradeStage::Downloading,
                                target_version: Some(ver_prog.clone()),
                                downloaded_bytes: dl,
                                total_bytes: total,
                                message: None,
                                error: None,
                                error_code: None,
                            })
                            .await;
                    }
                });

                let hw_cb = high_water.clone();
                let dl_res = download_verified_asset_to_file(
                    &bundle,
                    &effective_source,
                    current_os_name(),
                    current_arch(),
                    &archive_path,
                    MAX_UPGRADE_ARCHIVE_BYTES,
                    &user_agent,
                    effective_insecure,
                    &cancel,
                    move |dl, total| {
                        let prev = hw_cb.fetch_max(dl, Ordering::Relaxed);
                        if dl >= prev {
                            let _ = prog_tx.try_send((dl, total));
                        }
                    },
                )
                .await;
                let _ = prog_task.await;
                dl_res.map_err(|e| match e {
                    UpdateFetchError::Cancelled => JobOutcome::Cancelled,
                    other => JobOutcome::Failed(other.error_code(), other.to_string()),
                })?;

                check_cancelled(&cancel)?;

                self.emit_progress(DaemonUpgradeProgress {
                    job_id: job_id.to_string(),
                    stage: UpgradeStage::Extracting,
                    target_version: Some(format!("v{target_norm}")),
                    downloaded_bytes: 0,
                    total_bytes: None,
                    message: Some("Extracting verified nyaterminald archive".into()),
                    error: None,
                    error_code: None,
                })
                .await;

                let extracted = work_dir.join("nyaterminald");
                let arch_c = archive_path.clone();
                let ext_c = extracted.clone();
                tokio::task::spawn_blocking(move || extract_daemon_from_tar_gz(&arch_c, &ext_c))
                    .await
                    .map_err(|e| {
                        JobOutcome::Failed(
                            UpgradeErrorCode::InstallFailed,
                            format!("extract panicked: {e}"),
                        )
                    })?
                    .map_err(|e| {
                        JobOutcome::Failed(UpgradeErrorCode::InstallFailed, e.to_string())
                    })?;
                (extracted, Some(target_norm))
            }
            UpgradeSource::StagedPush {
                staged_path,
                format,
                manifest_json,
                manifest_sig,
                expected_sha256,
                allow_unsigned,
            } => {
                // Strictly verify staged_path lives inside a subdirectory of daemon's own staging root!
                let staging_root = std::fs::canonicalize(self.staging_root()).map_err(|e| {
                    JobOutcome::Failed(
                        UpgradeErrorCode::InstallFailed,
                        format!("upgrade staging root unavailable: {e}"),
                    )
                })?;
                let uploaded_path = std::fs::canonicalize(&staged_path).map_err(|e| {
                    JobOutcome::Failed(
                        UpgradeErrorCode::InstallFailed,
                        format!("staged upload '{}' not found: {e}", staged_path),
                    )
                })?;
                let uploaded_parent = uploaded_path.parent().ok_or_else(|| {
                    JobOutcome::Failed(
                        UpgradeErrorCode::SignatureInvalid,
                        "invalid staged upload path".into(),
                    )
                })?;
                if !uploaded_path.starts_with(&staging_root)
                    || uploaded_parent == staging_root.as_path()
                {
                    return Err(JobOutcome::Failed(
                        UpgradeErrorCode::SignatureInvalid,
                        "rejected staged upload outside daemon upgrade staging subdirectory".into(),
                    ));
                }
                let _staged_cleanup = TempDirDropGuard(uploaded_parent.to_path_buf());

                self.emit_progress(DaemonUpgradeProgress {
                    job_id: job_id.to_string(),
                    stage: UpgradeStage::Verifying,
                    target_version: req.target_version.clone(),
                    downloaded_bytes: 0,
                    total_bytes: None,
                    message: Some("Verifying pushed upgrade artifact".into()),
                    error: None,
                    error_code: None,
                })
                .await;

                let actual_sha = sha256_file_hex_async(uploaded_path.clone())
                    .await
                    .map_err(|e| JobOutcome::Failed(e.error_code(), e.to_string()))?;
                let actual_size = tokio::fs::metadata(&uploaded_path)
                    .await
                    .map(|m| m.len())
                    .map_err(|e| {
                        JobOutcome::Failed(UpgradeErrorCode::InstallFailed, e.to_string())
                    })?;

                if let Some(exp) = &expected_sha256 {
                    let exp_lc = exp.trim().to_ascii_lowercase();
                    if actual_sha != exp_lc {
                        return Err(JobOutcome::Failed(
                            UpgradeErrorCode::ChecksumMismatch,
                            format!(
                                "pushed artifact SHA-256 mismatch: expected {exp_lc}, got {actual_sha}"
                            ),
                        ));
                    }
                }

                let verified_ver = match (manifest_json.as_deref(), manifest_sig.as_deref()) {
                    (Some(m_bytes), Some(s_bytes)) => {
                        let expected_channel = if let Some(ch) = expected_channel_override {
                            ch.as_str().to_string()
                        } else {
                            let parsed_channel =
                                serde_json::from_slice::<serde_json::Value>(m_bytes)
                                    .ok()
                                    .and_then(|v| {
                                        v.get("channel").and_then(|c| c.as_str()).map(String::from)
                                    })
                                    .unwrap_or_else(|| "stable".into());
                            if !matches!(parsed_channel.as_str(), "stable" | "beta") {
                                return Err(JobOutcome::Failed(
                                    UpgradeErrorCode::SignatureInvalid,
                                    format!(
                                        "invalid channel '{parsed_channel}' in pushed manifest"
                                    ),
                                ));
                            }
                            parsed_channel
                        };
                        let manifest = verify_channel_manifest(
                            m_bytes,
                            s_bytes,
                            "host",
                            &expected_channel,
                            &trusted_keys,
                        )
                        .map_err(|e| {
                            JobOutcome::Failed(
                                UpgradeErrorCode::SignatureInvalid,
                                format!("pushed manifest verification failed: {e}"),
                            )
                        })?;

                        let asset = manifest
                            .asset_for(current_os_name(), current_arch())
                            .ok_or_else(|| {
                                JobOutcome::Failed(
                                    UpgradeErrorCode::Internal,
                                    format!(
                                        "pushed manifest has no asset for {}/{}",
                                        current_os_name(),
                                        current_arch()
                                    ),
                                )
                            })?;
                        if actual_size != asset.size {
                            return Err(JobOutcome::Failed(
                                UpgradeErrorCode::ChecksumMismatch,
                                format!(
                                    "pushed artifact size mismatch: expected {}, got {actual_size}",
                                    asset.size
                                ),
                            ));
                        }
                        let exp_sha = asset.sha256.trim().to_ascii_lowercase();
                        if actual_sha != exp_sha {
                            return Err(JobOutcome::Failed(
                                UpgradeErrorCode::ChecksumMismatch,
                                format!(
                                    "pushed artifact SHA-256 does not match signed manifest: expected {exp_sha}, got {actual_sha}"
                                ),
                            ));
                        }
                        Some(normalize_version_str(&manifest.version))
                    }
                    _ if allow_unsigned => {
                        if !self.cfg.allow_unsigned_push {
                            return Err(JobOutcome::Failed(
                                UpgradeErrorCode::SignatureInvalid,
                                "unsigned push upgrades are disabled on this host (enable allow_unsigned_push in nyaterminald.json to permit local dev builds)".into(),
                            ));
                        }
                        req.target_version.as_deref().map(normalize_version_str)
                    }
                    _ => {
                        return Err(JobOutcome::Failed(
                            UpgradeErrorCode::SignatureInvalid,
                            "pushed upgrade requires a signed channel manifest".into(),
                        ));
                    }
                };

                check_cancelled(&cancel)?;

                let extracted = work_dir.join("nyaterminald");
                match format {
                    UpgradeArchiveFormat::TarGz => {
                        self.emit_progress(DaemonUpgradeProgress {
                            job_id: job_id.to_string(),
                            stage: UpgradeStage::Extracting,
                            target_version: verified_ver.as_ref().map(|v| format!("v{v}")),
                            downloaded_bytes: 0,
                            total_bytes: None,
                            message: Some("Extracting pushed tar.gz archive".into()),
                            error: None,
                            error_code: None,
                        })
                        .await;
                        let up_c = uploaded_path.clone();
                        let ext_c = extracted.clone();
                        tokio::task::spawn_blocking(move || {
                            extract_daemon_from_tar_gz(&up_c, &ext_c)
                        })
                        .await
                        .map_err(|e| {
                            JobOutcome::Failed(
                                UpgradeErrorCode::InstallFailed,
                                format!("extract panicked: {e}"),
                            )
                        })?
                        .map_err(|e| {
                            JobOutcome::Failed(UpgradeErrorCode::InstallFailed, e.to_string())
                        })?;
                    }
                    UpgradeArchiveFormat::RawBinary => {
                        let up_c = uploaded_path.clone();
                        let ext_c = extracted.clone();
                        tokio::task::spawn_blocking(move || copy_file_executable(&up_c, &ext_c))
                            .await
                            .map_err(|e| {
                                JobOutcome::Failed(
                                    UpgradeErrorCode::InstallFailed,
                                    format!("copy panicked: {e}"),
                                )
                            })?
                            .map_err(|e| {
                                JobOutcome::Failed(UpgradeErrorCode::InstallFailed, e.to_string())
                            })?;
                    }
                }
                (extracted, verified_ver)
            }
        };

        check_cancelled(&cancel)?;

        self.emit_progress(DaemonUpgradeProgress {
            job_id: job_id.to_string(),
            stage: UpgradeStage::Preflight,
            target_version: expected_version.as_ref().map(|v| format!("v{v}")),
            downloaded_bytes: 0,
            total_bytes: None,
            message: Some("Running pre-flight binary check".into()),
            error: None,
            error_code: None,
        })
        .await;

        let candidate_info = verify_candidate_binary(&staged_bin, expected_version.as_deref())
            .await
            .map_err(|e| JobOutcome::Failed(UpgradeErrorCode::PreflightFailed, e.to_string()))?;

        if !req.force
            && compare_semver(&candidate_info.version, DAEMON_VERSION)
                != Some(std::cmp::Ordering::Greater)
        {
            return Err(JobOutcome::Failed(
                UpgradeErrorCode::AlreadyUpToDate,
                format!(
                    "candidate v{} is not newer than current v{DAEMON_VERSION} (pass force=true to reinstall/downgrade)",
                    candidate_info.version
                ),
            ));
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
            error_code: None,
        })
        .await;

        let current_exe = resolve_stable_exe_path()
            .map_err(|e| JobOutcome::Failed(UpgradeErrorCode::InstallFailed, e.to_string()))?;
        let cfg_dir_c = self.cfg.config_dir.clone();
        let ver_c = candidate_info.version.clone();
        let plan = tokio::task::spawn_blocking(move || {
            install_verified_binary(&staged_bin, &current_exe, &cfg_dir_c, &ver_c)
        })
        .await
        .map_err(|e| {
            JobOutcome::Failed(
                UpgradeErrorCode::InstallFailed,
                format!("install task panicked: {e}"),
            )
        })?
        .map_err(|e| JobOutcome::Failed(UpgradeErrorCode::InstallFailed, e.to_string()))?;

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
        let trusted_keys = effective_trusted_release_pubkeys(&self.cfg.trusted_release_pubkeys);
        let user_agent = format!("nyaterminald/{DAEMON_VERSION}");
        let bundle = fetch_verified_manifest(
            "host",
            self.cfg.update_channel,
            &self.cfg.update_source,
            &trusted_keys,
            &user_agent,
            self.cfg.insecure_skip_tls_verify,
        )
        .await?;
        let target_norm = normalize_version_str(&bundle.manifest.version);
        if !policy_allows_upgrade(self.cfg.auto_upgrade, DAEMON_VERSION, &target_norm) {
            return Ok(());
        }
        if !bundle
            .manifest
            .is_protocol_range_compatible(MIN_SUPPORTED_PROTOCOL_VERSION, PROTOCOL_VERSION)
        {
            warn!(
                "skipping auto-upgrade to v{target_norm}: protocol v{}..=v{} incompatible with running v{MIN_SUPPORTED_PROTOCOL_VERSION}..=v{PROTOCOL_VERSION}",
                bundle.manifest.min_protocol_version, bundle.manifest.protocol_version
            );
            return Ok(());
        }
        info!(
            "auto-upgrade policy ({:?}) triggered: v{} -> v{}",
            self.cfg.auto_upgrade, DAEMON_VERSION, target_norm
        );
        let _ = self
            .start_upgrade(StartUpgradeRequest {
                target_version: Some(target_norm),
                source: UpgradeSource::Channel {
                    channel: self.cfg.update_channel,
                    source: Some(self.cfg.update_source.clone()),
                },
                force: false,
            })
            .await;
        Ok(())
    }
}

/// Offline / stopped-daemon local CLI self-update (`nyaterminald self-update` when no daemon is
/// running, or `--dry-run`). Uses the exact same signed channel manifest verification pipeline.
#[allow(clippy::too_many_arguments)]
pub async fn download_and_install_local_self_update(
    config_dir: &Path,
    channel: UpdateChannel,
    source: &UpdateSource,
    target_version: Option<&str>,
    trusted_pubkeys: &[String],
    insecure_skip_tls_verify: bool,
    force: bool,
    dry_run: bool,
) -> Result<Option<(String, InstalledBinaryPlan)>> {
    let keys = effective_trusted_release_pubkeys(trusted_pubkeys);
    let user_agent = format!("nyaterminald/{DAEMON_VERSION}");
    let bundle = fetch_verified_manifest(
        "host",
        channel,
        source,
        &keys,
        &user_agent,
        insecure_skip_tls_verify,
    )
    .await?;

    let target_norm = normalize_version_str(&bundle.manifest.version);
    if let Some(wanted) = target_version {
        let wanted_norm = normalize_version_str(wanted);
        if !wanted_norm.is_empty()
            && !wanted_norm.eq_ignore_ascii_case("latest")
            && wanted_norm != target_norm
        {
            anyhow::bail!(
                "channel '{}' currently offers v{target_norm}, not requested v{wanted_norm}",
                channel.as_str()
            );
        }
    }

    if !force && compare_semver(&target_norm, DAEMON_VERSION) != Some(std::cmp::Ordering::Greater) {
        println!(
            "nyaterminald is already up to date (current v{DAEMON_VERSION}, channel '{}' latest v{target_norm}).",
            channel.as_str()
        );
        return Ok(None);
    }

    let asset = bundle
        .manifest
        .asset_for(current_os_name(), current_arch())
        .ok_or_else(|| {
            anyhow!(
                "no release asset for {}/{} in host v{target_norm}",
                current_os_name(),
                current_arch()
            )
        })?;

    if dry_run {
        println!(
            "Update available: v{DAEMON_VERSION} -> v{target_norm} (channel={}, mirror={}, asset={})",
            channel.as_str(),
            bundle.resolved_mirror.label(),
            asset.filename
        );
        return Ok(None);
    }

    let work_dir = config_dir
        .join("upgrade-tmp")
        .join(format!("cli-{}", ulid::Ulid::new()));
    std::fs::create_dir_all(&work_dir)?;
    let _cleanup = TempDirDropGuard(work_dir.clone());

    let archive_path = work_dir.join("archive.tar.gz");
    let cancel = AtomicBool::new(false);
    println!(
        "Downloading nyaterminald v{target_norm} via {} ({} bytes)...",
        bundle.resolved_mirror.label(),
        asset.size
    );
    download_verified_asset_to_file(
        &bundle,
        source,
        current_os_name(),
        current_arch(),
        &archive_path,
        MAX_UPGRADE_ARCHIVE_BYTES,
        &user_agent,
        insecure_skip_tls_verify,
        &cancel,
        |_, _| {},
    )
    .await?;
    println!(
        "Verified Ed25519 manifest signature & SHA-256 ({}).",
        asset.sha256
    );

    let extracted = work_dir.join("nyaterminald");
    let arch_c = archive_path.clone();
    let ext_c = extracted.clone();
    tokio::task::spawn_blocking(move || extract_daemon_from_tar_gz(&arch_c, &ext_c))
        .await
        .map_err(|e| anyhow!("extract panicked: {e}"))??;
    let info = verify_candidate_binary(&extracted, Some(&target_norm)).await?;
    println!("Pre-flight check passed: nyaterminald v{}", info.version);

    let current_exe = resolve_stable_exe_path()?;
    let cfg_dir_c = config_dir.to_path_buf();
    let ver_c = info.version.clone();
    let plan = tokio::task::spawn_blocking(move || {
        install_verified_binary(&extracted, &current_exe, &cfg_dir_c, &ver_c)
    })
    .await
    .map_err(|e| anyhow!("install panicked: {e}"))??;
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
    Failed(UpgradeErrorCode, String),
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

/// Pure-Rust `.tar.gz` extractor for `nyaterminald` with strict path-traversal, gzip-bomb, & size guards.
pub fn extract_daemon_from_tar_gz(archive_path: &Path, dest_bin: &Path) -> Result<()> {
    let file = std::fs::File::open(archive_path)?;
    let gz = flate2::read::GzDecoder::new(file).take(MAX_DECOMPRESSED_STREAM_BYTES);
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
            return Err(anyhow!("rejected unsafe archive path '{}'", path.display()));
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

#[cfg(test)]
mod tests {
    use super::*;
    use nyaterminal_crypto::{generate_release_keypair, sign_release_manifest};
    use nyaterminal_proto::{ChannelAsset, ChannelManifest, MANIFEST_SCHEMA_VERSION};
    use std::collections::BTreeMap;

    #[test]
    fn channel_manifest_verification_blocks_component_and_channel_swaps() {
        let (sec, pk) = generate_release_keypair();
        let mut assets = BTreeMap::new();
        assets.insert(
            "linux-x86_64".into(),
            ChannelAsset {
                filename: "nyaterminald-0.3.1-linux-x86_64.tar.gz".into(),
                sha256: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef".into(),
                size: 1024,
            },
        );
        let manifest = ChannelManifest {
            schema: MANIFEST_SCHEMA_VERSION,
            component: "host".into(),
            channel: "beta".into(),
            version: "0.3.1-beta.1".into(),
            tag: "host-v0.3.1-beta.1".into(),
            protocol_version: PROTOCOL_VERSION,
            min_protocol_version: PROTOCOL_VERSION,
            published_at: "2026-12-20T00:00:00Z".into(),
            release_seq: None,
            assets,
        };
        let bytes = serde_json::to_vec(&manifest).unwrap();
        let sig = sign_release_manifest(&sec, &bytes).unwrap();

        // Matches expected component + channel
        let verified = verify_channel_manifest(
            &bytes,
            sig.as_bytes(),
            "host",
            "beta",
            std::slice::from_ref(&pk),
        )
        .unwrap();
        assert_eq!(verified.version, "0.3.1-beta.1");

        // Rejects channel swap (beta fed to stable)
        assert!(
            verify_channel_manifest(
                &bytes,
                sig.as_bytes(),
                "host",
                "stable",
                std::slice::from_ref(&pk)
            )
            .is_err()
        );

        // Rejects component swap (host fed to relay)
        assert!(verify_channel_manifest(&bytes, sig.as_bytes(), "relay", "beta", &[pk]).is_err());
    }

    #[test]
    fn extract_tar_gz_valid_and_rejects_path_traversal() {
        let dir = std::env::temp_dir().join(format!("nyaterminal-tar-test-{}", ulid::Ulid::new()));
        std::fs::create_dir_all(&dir).unwrap();
        let _guard = TempDirDropGuard(dir.clone());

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

        let bad_tar = dir.join("bad.tar.gz");
        {
            let f = std::fs::File::create(&bad_tar).unwrap();
            let enc = flate2::write::GzEncoder::new(f, flate2::Compression::default());
            let mut builder = tar::Builder::new(enc);
            let payload = b"evil";
            let mut hdr = tar::Header::new_gnu();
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

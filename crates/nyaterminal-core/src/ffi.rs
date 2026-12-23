use crate::fleet::{load_or_create_client_identity, FleetEngine, FleetUpdate};
use nyaterminal_proto::{
    AgentStatus, BlockedKind, ConflictPolicy, DaemonUpgradeProgress, EnrollStatusKind, FileKind,
    LabelPatch, NodeId, ProgressState, StartUpgradeRequest, UpdateChannel, UpdateSource,
    UpgradeArchiveFormat, UpgradeSource, UpgradeStage, WindowId, LABEL_AGENT_TITLE,
    LABEL_GIT_BRANCH, PROTOCOL_VERSION,
};
use std::collections::{BTreeMap, HashMap};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use tokio::runtime::Runtime;

#[derive(Debug, thiserror::Error, uniffi::Error)]
#[uniffi(flat_error)]
pub enum CoreError {
    #[error("{0}")]
    Message(String),
}

impl From<anyhow::Error> for CoreError {
    fn from(value: anyhow::Error) -> Self {
        Self::Message(value.to_string())
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreEnrollmentTicket {
    pub enrollment_id: String,
    pub verification_code: String,
    pub approve_url: String,
    pub expires_at: i64,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreAgentInfo {
    pub status: String, // "idle" | "working" | "waiting" | "done" | "error"
    pub agent_name: Option<String>,
    pub title: Option<String>,
    pub summary: Option<String>,
    pub updated_at: i64,
    pub unread: bool,
    pub blocked_kind: Option<String>, // "permission" | "question" | "auth"
    pub progress: Option<u8>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreWindowInfo {
    pub window_id: String,
    pub node_id: String,
    pub title: String,
    pub cwd: Option<String>,
    pub git_branch: Option<String>,
    pub foreground_process: Option<String>,
    pub cols: u16,
    pub rows: u16,
    pub active_controller: Option<String>,
    pub agent: CoreAgentInfo,
    pub progress_state: Option<String>, // "normal" | "error" | "indeterminate" | "paused"
    pub progress_percent: Option<u8>,
    pub last_command_exit_code: Option<i32>,
    pub exited: bool,
    pub created_at: i64,
    pub last_activity_at: i64,
    pub labels: HashMap<String, String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreDaemonUpgradeProgress {
    pub job_id: String,
    pub stage: String,
    pub target_version: Option<String>,
    pub downloaded_bytes: u64,
    pub total_bytes: Option<u64>,
    pub message: Option<String>,
    pub error: Option<String>,
    pub error_code: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreHostRuntimeInfo {
    pub version: String,
    pub protocol_version: u16,
    pub os: String,
    pub arch: String,
    pub pid: u32,
    pub generation: u64,
    pub exe_path: String,
    pub can_replace_exe: bool,
    pub managed_versions_dir: String,
    pub relay_url: Option<String>,
    pub update_channel: String,
    pub update_source: String,
    pub active_upgrade: Option<CoreDaemonUpgradeProgress>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreRelayVersionInfo {
    pub relay_version: String,
    pub protocol_version: u16,
    pub min_protocol_version: u16,
    pub default_update_source: String,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreHostChannelManifest {
    pub version: String,
    pub tag: String,
    pub channel: String,
    pub protocol_version: u16,
    pub min_protocol_version: u16,
    pub published_at: String,
    pub resolved_mirror: String,
    pub protocol_compatible: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreNodeInfo {
    pub node_id: String,
    pub display_name: String,
    pub platform: String,
    pub is_host: bool,
    pub is_client: bool,
    pub online: bool,
    pub connected: bool,
    pub active_carrier: Option<String>,
    pub last_seen_unix: i64,
    pub lan_endpoints: Vec<String>,
    pub public_endpoints: Vec<String>,
    pub labels: HashMap<String, String>,
    pub version: Option<String>,
    pub upgrade: Option<CoreDaemonUpgradeProgress>,
    pub windows: Vec<CoreWindowInfo>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreFleetSnapshot {
    pub local_node_id: String,
    pub relay_connected: bool,
    pub relay_carrier: Option<String>,
    pub nodes: Vec<CoreNodeInfo>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreAgentAlert {
    pub node_id: String,
    pub node_name: String,
    pub window_id: String,
    pub window_title: String,
    pub status: String,
    pub blocked_kind: Option<String>,
    pub agent_name: Option<String>,
    pub summary: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreFileEntry {
    pub name: String,
    pub path: String,
    pub kind: String, // "file" | "directory" | "symlink" | "other"
    pub size: u64,
    pub modified_unix: i64,
    pub mode: u32,
    pub symlink_target: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreListDirResult {
    pub requested_path: String,
    pub resolved_path: String,
    pub exists: bool,
    pub entries: Vec<CoreFileEntry>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreReadFileResult {
    pub path: String,
    pub offset: u64,
    pub total_size: u64,
    pub data: Vec<u8>,
    pub eof: bool,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreUploadResult {
    pub final_path: String,
    pub bytes_written: u64,
    pub skipped: bool,
}

#[uniffi::export(callback_interface)]
pub trait FleetEventCallback: Send + Sync {
    fn on_fleet_changed(&self);
    fn on_agent_alert(&self, alert: CoreAgentAlert);
    fn on_relay_status(&self, connected: bool, carrier: Option<String>, error: Option<String>);
    fn on_node_reconnected(&self, node_id: String);
    fn on_open_url(&self, node_id: String, window_id: String, url: String);
}

#[derive(uniffi::Object)]
pub struct NyaTerminalClient {
    rt: Arc<Runtime>,
    engine: FleetEngine,
}

#[uniffi::export]
impl NyaTerminalClient {
    #[uniffi::constructor]
    pub fn new(data_dir: String, client_version: String) -> Result<Arc<Self>, CoreError> {
        let rt = Arc::new(
            tokio::runtime::Builder::new_multi_thread()
                .enable_all()
                .worker_threads(2)
                .build()
                .map_err(|e| CoreError::Message(e.to_string()))?,
        );
        let identity = load_or_create_client_identity(&PathBuf::from(data_dir))?;
        let engine = rt.block_on(async { FleetEngine::new(identity, client_version) });
        Ok(Arc::new(Self { rt, engine }))
    }

    pub fn node_id(&self) -> String {
        self.engine.identity().node_id().0.clone()
    }

    pub fn fingerprint(&self) -> String {
        self.engine.identity().fingerprint()
    }

    pub fn protocol_version(&self) -> u16 {
        PROTOCOL_VERSION
    }

    /// Subscribes to fleet updates on a dedicated non-Tokio OS thread so Swift callbacks can
    /// safely call back into UniFFI (`rt.block_on`) without panicking or starving the Tokio pool.
    pub fn subscribe_events(&self, callback: Box<dyn FleetEventCallback>) {
        let mut rx = self.engine.subscribe_updates();
        let (tx, std_rx) = std::sync::mpsc::channel::<FleetUpdate>();
        let snapshot_pending = Arc::new(AtomicBool::new(false));
        let snapshot_pending_worker = snapshot_pending.clone();

        let _ = std::thread::Builder::new()
            .name("nyaterminal-ffi-events".into())
            .spawn(move || {
                while let Ok(update) = std_rx.recv() {
                    match update {
                        FleetUpdate::SnapshotChanged => {
                            snapshot_pending_worker.store(false, Ordering::Release);
                            callback.on_fleet_changed();
                        }
                        FleetUpdate::AgentAlert(a) => callback.on_agent_alert(CoreAgentAlert {
                            node_id: a.node_id.0,
                            node_name: a.node_name,
                            window_id: a.window_id.0,
                            window_title: a.window_title,
                            status: agent_status_str(a.status).into(),
                            blocked_kind: a.blocked_kind.map(|k| blocked_kind_str(k).into()),
                            agent_name: a.agent_name,
                            summary: a.summary,
                        }),
                        FleetUpdate::RelayStatus {
                            connected,
                            carrier,
                            error,
                        } => callback.on_relay_status(connected, carrier, error),
                        FleetUpdate::NodeReconnected(nid) => callback.on_node_reconnected(nid.0),
                        FleetUpdate::OpenUrl {
                            node_id,
                            window_id,
                            url,
                        } => callback.on_open_url(node_id.0, window_id.0, url),
                        FleetUpdate::UpgradeProgress { .. } => {}
                    }
                }
            });

        self.rt.spawn(async move {
            loop {
                match rx.recv().await {
                    Ok(FleetUpdate::SnapshotChanged) => {
                        if !snapshot_pending.swap(true, Ordering::AcqRel) {
                            if tx.send(FleetUpdate::SnapshotChanged).is_err() {
                                break;
                            }
                        }
                    }
                    Ok(other) => {
                        if tx.send(other).is_err() {
                            break;
                        }
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                        if !snapshot_pending.swap(true, Ordering::AcqRel) {
                            if tx.send(FleetUpdate::SnapshotChanged).is_err() {
                                break;
                            }
                        }
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                }
            }
        });
    }

    pub fn poke_connectivity(&self) {
        self.rt.block_on(self.engine.poke_connectivity());
    }

    pub fn set_suspended(&self, suspended: bool) {
        self.engine.set_suspended(suspended);
    }

    pub fn start_enrollment(
        &self,
        relay_url: String,
        display_name: String,
        insecure: bool,
    ) -> Result<CoreEnrollmentTicket, CoreError> {
        let resp = self.rt.block_on(self.engine.start_enrollment(
            &relay_url,
            &display_name,
            false,
            insecure,
        ))?;
        Ok(CoreEnrollmentTicket {
            enrollment_id: resp.enrollment_id,
            verification_code: resp.verification_code,
            approve_url: resp.approve_url,
            expires_at: resp.expires_at,
        })
    }

    pub fn poll_enrollment(
        &self,
        relay_url: String,
        enrollment_id: String,
        insecure: bool,
    ) -> Result<String, CoreError> {
        let st = self
            .rt
            .block_on(self.engine.poll_enrollment(&relay_url, &enrollment_id, insecure))?;
        let s = match st.status {
            EnrollStatusKind::Pending => "pending",
            EnrollStatusKind::Approved => "approved",
            EnrollStatusKind::Rejected => "rejected",
            EnrollStatusKind::Expired => "expired",
        };
        Ok(s.into())
    }

    pub fn connect_relay(&self, relay_url: String, insecure: bool) {
        self.rt
            .block_on(self.engine.connect_relay_loop(relay_url, insecure));
    }

    pub fn snapshot(&self) -> CoreFleetSnapshot {
        let snap = self.rt.block_on(self.engine.snapshot());
        CoreFleetSnapshot {
            local_node_id: snap.local_node_id.0,
            relay_connected: snap.relay_connected,
            relay_carrier: snap.relay_carrier,
            nodes: snap
                .nodes
                .into_iter()
                .map(|n| CoreNodeInfo {
                    node_id: n.info.node_id.0,
                    display_name: n.info.display_name,
                    platform: format!("{:?}", n.info.platform).to_lowercase(),
                    is_host: n.info.capabilities.host,
                    is_client: n.info.capabilities.client,
                    online: n.info.online,
                    connected: n.connected,
                    active_carrier: n.active_carrier,
                    last_seen_unix: n.info.last_seen_unix,
                    lan_endpoints: n.info.lan_endpoints,
                    public_endpoints: n.info.public_endpoints,
                    labels: n.info.labels.into_iter().collect(),
                    version: n.info.version,
                    upgrade: n.upgrade.map(to_core_upgrade_progress),
                    windows: n.windows.into_iter().map(to_core_window).collect(),
                })
                .collect(),
        }
    }

    pub fn create_window(
        &self,
        node_id: String,
        cols: u16,
        rows: u16,
        cwd: Option<String>,
        labels: HashMap<String, String>,
    ) -> Result<CoreWindowInfo, CoreError> {
        let btree: BTreeMap<String, String> = labels.into_iter().collect();
        let w = self.rt.block_on(self.engine.create_window(
            &NodeId(node_id),
            cols,
            rows,
            cwd,
            None,
            btree,
        ))?;
        Ok(to_core_window(w))
    }

    pub fn close_window(&self, node_id: String, window_id: String) -> Result<(), CoreError> {
        self.rt
            .block_on(self.engine.close_window(&NodeId(node_id), &WindowId(window_id)))?;
        Ok(())
    }

    pub fn patch_node_labels(
        &self,
        node_id: String,
        set: HashMap<String, String>,
        remove: Vec<String>,
    ) -> Result<(), CoreError> {
        let patch = LabelPatch {
            set: set.into_iter().collect(),
            remove,
        };
        self.rt
            .block_on(self.engine.patch_node_labels(&NodeId(node_id), patch))?;
        Ok(())
    }

    pub fn patch_window_labels(
        &self,
        node_id: String,
        window_id: String,
        set: HashMap<String, String>,
        remove: Vec<String>,
    ) -> Result<CoreWindowInfo, CoreError> {
        let patch = LabelPatch {
            set: set.into_iter().collect(),
            remove,
        };
        let w = self.rt.block_on(self.engine.patch_window_labels(
            &NodeId(node_id),
            &WindowId(window_id),
            patch,
        ))?;
        Ok(to_core_window(w))
    }

    pub fn acknowledge_agent(&self, node_id: String, window_id: String) -> Result<(), CoreError> {
        self.rt.block_on(
            self.engine
                .acknowledge_agent(&NodeId(node_id), &WindowId(window_id)),
        )?;
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn attach_terminal(
        &self,
        node_id: String,
        window_id: String,
        cols: u16,
        rows: u16,
        take_control: bool,
        resume_epoch: Option<u64>,
        last_seq: Option<u64>,
    ) -> Result<u64, CoreError> {
        let token = self.rt.block_on(self.engine.attach_terminal_fast_path(
            &NodeId(node_id),
            &WindowId(window_id),
            cols,
            rows,
            take_control,
            resume_epoch,
            last_seq,
        ))?;
        Ok(token)
    }

    pub fn detach_terminal(&self, stream_token: u64) {
        self.rt
            .block_on(self.engine.detach_terminal_fast_path(stream_token));
    }

    pub fn resize_terminal(
        &self,
        stream_token: u64,
        cols: u16,
        rows: u16,
        take_control: bool,
    ) -> Result<(), CoreError> {
        self.rt.block_on(
            self.engine
                .resize_terminal_fast_path(stream_token, cols, rows, take_control),
        )?;
        Ok(())
    }

    pub fn list_dir(&self, node_id: String, path: String) -> Result<CoreListDirResult, CoreError> {
        let res = self.rt.block_on(self.engine.list_dir(&NodeId(node_id), path))?;
        Ok(CoreListDirResult {
            requested_path: res.requested_path,
            resolved_path: res.resolved_path,
            exists: res.exists,
            entries: res
                .entries
                .into_iter()
                .map(|e| CoreFileEntry {
                    name: e.name,
                    path: e.path,
                    kind: match e.kind {
                        FileKind::File => "file".into(),
                        FileKind::Directory => "directory".into(),
                        FileKind::Symlink => "symlink".into(),
                        FileKind::Other => "other".into(),
                    },
                    size: e.size,
                    modified_unix: e.modified_unix,
                    mode: e.mode,
                    symlink_target: e.symlink_target,
                })
                .collect(),
        })
    }

    pub fn read_file_range(
        &self,
        node_id: String,
        path: String,
        offset: u64,
        length: u32,
    ) -> Result<CoreReadFileResult, CoreError> {
        let res = self
            .rt
            .block_on(self.engine.read_file_range(&NodeId(node_id), path, offset, length))?;
        Ok(CoreReadFileResult {
            path: res.path,
            offset: res.offset,
            total_size: res.total_size,
            data: res.data,
            eof: res.eof,
        })
    }

    pub fn upload_file(
        &self,
        node_id: String,
        local_path: String,
        remote_path: String,
        policy: String,
    ) -> Result<CoreUploadResult, CoreError> {
        let pol = match policy.to_lowercase().as_str() {
            "overwrite" => ConflictPolicy::Overwrite,
            "skip" => ConflictPolicy::Skip,
            "fail" => ConflictPolicy::Fail,
            _ => ConflictPolicy::Rename,
        };
        let res = self.rt.block_on(self.engine.upload_file(
            &NodeId(node_id),
            &PathBuf::from(local_path),
            remote_path,
            pol,
        ))?;
        Ok(CoreUploadResult {
            final_path: res.final_path,
            bytes_written: res.bytes_written,
            skipped: res.skipped,
        })
    }

    pub fn upload_bytes(
        &self,
        node_id: String,
        data: Vec<u8>,
        remote_path: String,
        policy: String,
    ) -> Result<CoreUploadResult, CoreError> {
        let pol = match policy.to_lowercase().as_str() {
            "overwrite" => ConflictPolicy::Overwrite,
            "skip" => ConflictPolicy::Skip,
            "fail" => ConflictPolicy::Fail,
            _ => ConflictPolicy::Rename,
        };
        let res = self.rt.block_on(self.engine.upload_bytes(
            &NodeId(node_id),
            &data,
            remote_path,
            pol,
        ))?;
        Ok(CoreUploadResult {
            final_path: res.final_path,
            bytes_written: res.bytes_written,
            skipped: res.skipped,
        })
    }

    pub fn reload_node(&self, node_id: String) -> Result<(), CoreError> {
        self.rt
            .block_on(self.engine.reload_node(&NodeId(node_id)))?;
        Ok(())
    }

    pub fn download_file(
        &self,
        node_id: String,
        remote_path: String,
        local_path: String,
    ) -> Result<u64, CoreError> {
        let n = self.rt.block_on(self.engine.download_file(
            &NodeId(node_id),
            remote_path,
            &PathBuf::from(local_path),
        ))?;
        Ok(n)
    }

    pub fn fetch_relay_version(
        &self,
        relay_url: String,
        insecure: bool,
    ) -> Result<CoreRelayVersionInfo, CoreError> {
        let info = self
            .rt
            .block_on(self.engine.fetch_relay_version(&relay_url, insecure))?;
        Ok(CoreRelayVersionInfo {
            relay_version: info.relay_version,
            protocol_version: info.protocol_version,
            min_protocol_version: info.min_protocol_version,
            default_update_source: info.default_update_source.as_config_str(),
        })
    }

    pub fn fetch_host_channel_manifest(
        &self,
        channel: String,
        source: String,
        insecure: bool,
    ) -> Result<CoreHostChannelManifest, CoreError> {
        let ch = UpdateChannel::parse_str(&channel).map_err(|e| CoreError::Message(e.to_string()))?;
        let src = UpdateSource::parse_str(&source).map_err(|e| CoreError::Message(e.to_string()))?;
        let bundle = self
            .rt
            .block_on(self.engine.fetch_host_channel_manifest(ch, &src, &[], insecure))?;
        let compatible = bundle.manifest.is_protocol_compatible_with(PROTOCOL_VERSION);
        Ok(CoreHostChannelManifest {
            version: bundle.manifest.version,
            tag: bundle.manifest.tag,
            channel: bundle.manifest.channel,
            protocol_version: bundle.manifest.protocol_version,
            min_protocol_version: bundle.manifest.min_protocol_version,
            published_at: bundle.manifest.published_at,
            resolved_mirror: bundle.resolved_mirror.label(),
            protocol_compatible: compatible,
        })
    }

    pub fn get_host_info(&self, node_id: String) -> Result<CoreHostRuntimeInfo, CoreError> {
        let info = self
            .rt
            .block_on(self.engine.get_host_info(&NodeId(node_id)))?;
        Ok(CoreHostRuntimeInfo {
            version: info.version,
            protocol_version: info.protocol_version,
            os: info.os,
            arch: info.arch,
            pid: info.pid,
            generation: info.generation,
            exe_path: info.exe_path,
            can_replace_exe: info.can_replace_exe,
            managed_versions_dir: info.managed_versions_dir,
            relay_url: info.relay_url,
            update_channel: info.update_channel.as_str().into(),
            update_source: info.update_source.as_config_str(),
            active_upgrade: info.active_upgrade.map(to_core_upgrade_progress),
        })
    }

    /// Triggers direct channel upgrade on a remote Host (`UpgradeSource::Channel`).
    pub fn upgrade_remote_daemon(
        &self,
        node_id: String,
        channel: String,
        source: Option<String>,
        force: bool,
    ) -> Result<String, CoreError> {
        let ch = UpdateChannel::parse_str(&channel).map_err(|e| CoreError::Message(e.to_string()))?;
        let src = source
            .as_deref()
            .map(UpdateSource::parse_str)
            .transpose()
            .map_err(|e| CoreError::Message(e.to_string()))?;
        let resp = self.rt.block_on(self.engine.start_node_upgrade(
            &NodeId(node_id),
            StartUpgradeRequest {
                target_version: None,
                source: UpgradeSource::Channel {
                    channel: ch,
                    source: src,
                },
                force,
            },
        ))?;
        Ok(resp.job_id)
    }

    /// Offline/intranet fallback: downloads verified release archive + signed manifest on this
    /// Client and pushes over E2EE to the remote daemon, then triggers zero-downtime hot upgrade.
    pub fn upgrade_remote_daemon_push(
        &self,
        node_id: String,
        channel: String,
        source: String,
        insecure: bool,
        force: bool,
    ) -> Result<String, CoreError> {
        let ch = UpdateChannel::parse_str(&channel).map_err(|e| CoreError::Message(e.to_string()))?;
        let src = UpdateSource::parse_str(&source).map_err(|e| CoreError::Message(e.to_string()))?;
        let nid = NodeId(node_id);
        let resp = self.rt.block_on(async {
            let host = self.engine.get_host_info(&nid).await?;
            let bundle = self
                .engine
                .fetch_host_push_bundle(ch, &src, &host.os, &host.arch, &[], insecure)
                .await?;
            self.engine
                .push_release_bundle_and_upgrade_node(&nid, &bundle, force)
                .await
        })?;
        Ok(resp.job_id)
    }

    /// Developer option: pushes a local binary or `.tar.gz` archive from disk over E2EE.
    pub fn upgrade_remote_daemon_push_file(
        &self,
        node_id: String,
        local_path: String,
        is_archive: bool,
        force: bool,
    ) -> Result<String, CoreError> {
        let format = if is_archive {
            UpgradeArchiveFormat::TarGz
        } else {
            UpgradeArchiveFormat::RawBinary
        };
        let resp = self.rt.block_on(self.engine.push_file_and_upgrade_node(
            &NodeId(node_id),
            &PathBuf::from(local_path),
            format,
            None,
            None,
            None,
            true,
            force,
        ))?;
        Ok(resp.job_id)
    }

    pub fn cancel_remote_upgrade(&self, node_id: String) -> Result<(), CoreError> {
        self.rt
            .block_on(self.engine.cancel_node_upgrade(&NodeId(node_id)))?;
        Ok(())
    }
}

fn upgrade_stage_str(s: UpgradeStage) -> &'static str {
    match s {
        UpgradeStage::Idle => "idle",
        UpgradeStage::Checking => "checking",
        UpgradeStage::Downloading => "downloading",
        UpgradeStage::Verifying => "verifying",
        UpgradeStage::Extracting => "extracting",
        UpgradeStage::Preflight => "preflight",
        UpgradeStage::Staging => "staging",
        UpgradeStage::Handoff => "handoff",
        UpgradeStage::Failed => "failed",
        UpgradeStage::Cancelled => "cancelled",
    }
}

fn to_core_upgrade_progress(p: DaemonUpgradeProgress) -> CoreDaemonUpgradeProgress {
    CoreDaemonUpgradeProgress {
        job_id: p.job_id,
        stage: upgrade_stage_str(p.stage).into(),
        target_version: p.target_version,
        downloaded_bytes: p.downloaded_bytes,
        total_bytes: p.total_bytes,
        message: p.message,
        error: p.error,
        error_code: p.error_code.map(|c| c.as_str().into()),
    }
}

fn agent_status_str(s: AgentStatus) -> &'static str {
    match s {
        AgentStatus::Idle => "idle",
        AgentStatus::Working => "working",
        AgentStatus::Waiting => "waiting",
        AgentStatus::Done => "done",
        AgentStatus::Error => "error",
    }
}

fn blocked_kind_str(k: BlockedKind) -> &'static str {
    match k {
        BlockedKind::Permission => "permission",
        BlockedKind::Question => "question",
        BlockedKind::Auth => "auth",
    }
}

fn progress_state_str(s: ProgressState) -> &'static str {
    match s {
        ProgressState::Normal => "normal",
        ProgressState::Error => "error",
        ProgressState::Indeterminate => "indeterminate",
        ProgressState::Paused => "paused",
    }
}

fn to_core_window(w: nyaterminal_proto::WindowInfo) -> CoreWindowInfo {
    let git_branch = w
        .labels
        .get(LABEL_GIT_BRANCH)
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let agent_title = w
        .labels
        .get(LABEL_AGENT_TITLE)
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    CoreWindowInfo {
        window_id: w.window_id.0,
        node_id: w.node_id.0,
        title: w.title,
        cwd: w.cwd,
        git_branch,
        foreground_process: w.foreground_process,
        cols: w.size.cols,
        rows: w.size.rows,
        active_controller: w.active_controller.map(|n| n.0),
        agent: CoreAgentInfo {
            status: agent_status_str(w.agent.status).into(),
            agent_name: w.agent.agent_name,
            title: agent_title,
            summary: w.agent.summary,
            updated_at: w.agent.updated_at,
            unread: w.agent.unread,
            blocked_kind: w.agent.blocked_kind.map(|k| blocked_kind_str(k).into()),
            progress: w.agent.progress,
        },
        progress_state: w.progress.map(|p| progress_state_str(p.state).into()),
        progress_percent: w.progress.and_then(|p| p.percent),
        last_command_exit_code: w.last_command_exit_code,
        exited: w.exited,
        created_at: w.created_at,
        last_activity_at: w.last_activity_at,
        labels: w.labels.into_iter().collect(),
    }
}

use crate::fleet::{load_or_create_client_identity, FleetEngine, FleetUpdate};
use nyaterminal_proto::{
    decode_wire, encode_wire, AgentStatus, BlockedKind, ConflictPolicy, DaemonUpgradeProgress,
    EnrollStatusKind, FileKind, LabelPatch, LocalIpcRequest, LocalIpcResponse, NodeId,
    ProgressState, StartUpgradeRequest, UpgradeArchiveFormat, UpgradeSource, UpgradeStage,
    WindowId, APP_VERSION, LABEL_AGENT_TITLE, LABEL_GIT_BRANCH,
};
use nyaterminal_transport::{read_length_prefixed, write_length_prefixed};
use std::collections::{BTreeMap, HashMap};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;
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
    pub active_upgrade: Option<CoreDaemonUpgradeProgress>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreRelayVersionInfo {
    pub relay_version: String,
    pub recommended_daemon_version: String,
    pub protocol_version: u16,
    pub github_repo: String,
    pub download_base_url: String,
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

#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreLocalDaemonStatus {
    pub node_id: String,
    pub pid: u32,
    pub generation: u64,
    pub version: String,
    pub window_count: u64,
    pub lan_endpoints: Vec<String>,
    pub relay_connected: bool,
    pub relay_carrier: Option<String>,
}

#[uniffi::export(callback_interface)]
pub trait FleetEventCallback: Send + Sync {
    fn on_fleet_changed(&self);
    fn on_agent_alert(&self, alert: CoreAgentAlert);
    fn on_relay_status(&self, connected: bool, carrier: Option<String>, error: Option<String>);
    fn on_node_reconnected(&self, node_id: String);
}

#[derive(uniffi::Object)]
pub struct NyaTerminalClient {
    rt: Arc<Runtime>,
    engine: FleetEngine,
}

#[uniffi::export]
impl NyaTerminalClient {
    #[uniffi::constructor]
    pub fn new(data_dir: String) -> Result<Arc<Self>, CoreError> {
        let rt = Arc::new(
            tokio::runtime::Builder::new_multi_thread()
                .enable_all()
                .worker_threads(2)
                .build()
                .map_err(|e| CoreError::Message(e.to_string()))?,
        );
        let identity = load_or_create_client_identity(&PathBuf::from(data_dir))?;
        let engine = rt.block_on(async { FleetEngine::new(identity) });
        Ok(Arc::new(Self { rt, engine }))
    }

    pub fn node_id(&self) -> String {
        self.engine.identity().node_id().0.clone()
    }

    pub fn fingerprint(&self) -> String {
        self.engine.identity().fingerprint()
    }

    pub fn app_version(&self) -> String {
        APP_VERSION.to_string()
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

    pub fn connect_local(
        &self,
        socket_path: String,
        display_name: String,
    ) -> Result<String, CoreError> {
        let id = self.rt.block_on(
            self.engine
                .connect_local_unix(&PathBuf::from(socket_path), &display_name),
        )?;
        Ok(id.0)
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

    pub fn attach_terminal(
        &self,
        node_id: String,
        window_id: String,
        cols: u16,
        rows: u16,
        take_control: bool,
    ) -> Result<u64, CoreError> {
        let token = self.rt.block_on(self.engine.attach_terminal_fast_path(
            &NodeId(node_id),
            &WindowId(window_id),
            cols,
            rows,
            take_control,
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

    pub fn local_daemon_status(
        &self,
        socket_path: String,
    ) -> Result<CoreLocalDaemonStatus, CoreError> {
        let resp = self
            .rt
            .block_on(send_local_ipc(&socket_path, &LocalIpcRequest::Status))?;
        match resp {
            LocalIpcResponse::Status {
                node_id,
                pid,
                generation,
                version,
                window_count,
                lan_endpoints,
                relay_connected,
                relay_carrier,
            } => Ok(CoreLocalDaemonStatus {
                node_id: node_id.0,
                pid,
                generation,
                version,
                window_count: window_count as u64,
                lan_endpoints,
                relay_connected,
                relay_carrier,
            }),
            LocalIpcResponse::Error(e) => Err(CoreError::Message(e)),
            _ => Err(CoreError::Message("unexpected daemon status reply".into())),
        }
    }

    pub fn upgrade_local_daemon(
        &self,
        socket_path: String,
        binary_path: Option<String>,
    ) -> Result<(), CoreError> {
        let resp = self.rt.block_on(send_local_ipc(
            &socket_path,
            &LocalIpcRequest::Upgrade { binary_path },
        ))?;
        match resp {
            LocalIpcResponse::Ok => Ok(()),
            LocalIpcResponse::Error(e) => Err(CoreError::Message(e)),
            _ => Ok(()),
        }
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
            recommended_daemon_version: info.recommended_daemon_version,
            protocol_version: info.protocol_version,
            github_repo: info.github_repo,
            download_base_url: info.download_base_url,
        })
    }

    pub fn resolve_latest_release_tag(
        &self,
        github_repo: String,
        mirror: Option<String>,
        insecure: bool,
    ) -> Result<String, CoreError> {
        let tag = self.rt.block_on(self.engine.resolve_latest_release_tag(
            &github_repo,
            mirror.as_deref(),
            insecure,
        ))?;
        Ok(tag)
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
            active_upgrade: info.active_upgrade.map(to_core_upgrade_progress),
        })
    }

    /// Mode 3: Triggers remote daemon direct pull upgrade from GitHub Releases / mirror.
    pub fn upgrade_remote_daemon_pull(
        &self,
        node_id: String,
        target_version: Option<String>,
        github_repo: Option<String>,
        download_base_url: Option<String>,
        mirror: Option<String>,
        force: bool,
    ) -> Result<String, CoreError> {
        let resp = self.rt.block_on(self.engine.start_node_upgrade(
            &NodeId(node_id),
            StartUpgradeRequest {
                target_version,
                source: UpgradeSource::GitHubReleases {
                    github_repo,
                    download_base_url,
                    mirror,
                },
                force,
            },
        ))?;
        Ok(resp.job_id)
    }

    /// Mode 2: Downloads matching release archive + checksums/sig on this Client and pushes over
    /// E2EE to the remote daemon, then triggers zero-downtime hot upgrade.
    #[allow(clippy::too_many_arguments)]
    pub fn upgrade_remote_daemon_push_release(
        &self,
        node_id: String,
        target_version: Option<String>,
        relay_url: Option<String>,
        github_repo: Option<String>,
        download_base_url: Option<String>,
        mirror: Option<String>,
        insecure: bool,
        force: bool,
    ) -> Result<String, CoreError> {
        let nid = NodeId(node_id);
        let resp = self.rt.block_on(async {
            let host = self.engine.get_host_info(&nid).await?;
            let relay_info = match relay_url.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
                Some(url) => self.engine.fetch_relay_version(url, insecure).await.ok(),
                None => None,
            };
            let repo = github_repo
                .filter(|s| !s.trim().is_empty())
                .or_else(|| relay_info.as_ref().map(|r| r.github_repo.clone()))
                .unwrap_or_else(|| "metolab/nyaterminal".into());
            let base = download_base_url
                .filter(|s| !s.trim().is_empty())
                .or_else(|| relay_info.as_ref().map(|r| r.download_base_url.clone()));
            let raw_tag = target_version
                .filter(|s| !s.trim().is_empty())
                .unwrap_or_else(|| "latest".into());
            let tag = if raw_tag.eq_ignore_ascii_case("latest") {
                self.engine
                    .resolve_latest_release_tag(&repo, mirror.as_deref(), insecure)
                    .await?
            } else if raw_tag.starts_with('v') {
                raw_tag
            } else {
                format!("v{raw_tag}")
            };

            let bundle = self
                .engine
                .fetch_release_bundle_for_push(
                    &tag,
                    &host.os,
                    &host.arch,
                    &repo,
                    base.as_deref(),
                    mirror.as_deref(),
                    insecure,
                )
                .await?;
            self.engine
                .push_release_bundle_and_upgrade_node(&nid, &bundle, force)
                .await
        })?;
        Ok(resp.job_id)
    }

    /// Mode 2: Pushes a local binary or `.tar.gz` archive from disk over E2EE to the remote daemon.
    pub fn upgrade_remote_daemon_push_file(
        &self,
        node_id: String,
        local_path: String,
        is_archive: bool,
        target_version: Option<String>,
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
            target_version,
            None,
            None,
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

async fn send_local_ipc(socket_path: &str, req: &LocalIpcRequest) -> anyhow::Result<LocalIpcResponse> {
    use tokio::io::AsyncWriteExt;
    tokio::time::timeout(Duration::from_secs(5), async {
        let mut stream = tokio::net::UnixStream::connect(socket_path).await?;
        stream.write_all(&[0x01u8]).await?;
        let bytes = encode_wire(req)?;
        write_length_prefixed(&mut stream, &bytes).await?;
        let resp = read_length_prefixed(&mut stream).await?;
        Ok(decode_wire(&resp)?)
    })
    .await
    .map_err(|_| anyhow::anyhow!("local daemon IPC timed out"))?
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

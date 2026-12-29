use crate::fleet::{FleetEngine, FleetUpdate, load_or_create_client_identity};
use crate::logging::{export_core_logs, init_core_logging, set_core_log_forwarder_for};
use crate::peer::AgentStreamEvent;
use nyaterminal_crypto::decode_32;
use nyaterminal_proto::{
    AgentAttachment, AgentProviderId, AgentSessionId, AgentSessionInfo, AgentStatus, BlockedKind,
    ConflictPolicy, DaemonUpgradeProgress, EnrollStatusKind, FileKind, InteractionReply,
    LABEL_AGENT_TITLE, LABEL_GIT_BRANCH, LabelPatch, MIN_SUPPORTED_PROTOCOL_VERSION, NodeId,
    PROTOCOL_VERSION, ProgressState, ProviderAvailability, RollbackNotice, StartUpgradeRequest,
    UpdateChannel, UpdateSource, UpgradeArchiveFormat, UpgradeSource, UpgradeStage, WindowId,
};
use nyaterminal_transport::TlsTrustMode;
use parking_lot::Mutex as SyncMutex;
use std::collections::{BTreeMap, HashMap};
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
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
pub struct CoreRollbackNotice {
    pub failed_version: Option<String>,
    pub reason: String,
    pub rolled_back_at: i64,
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
    pub last_rollback: Option<CoreRollbackNotice>,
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
pub struct CoreProviderAvailability {
    pub provider: String,
    pub display_name: String,
    pub installed: bool,
    pub binary_path: Option<String>,
    pub version: Option<String>,
    pub detail: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreAgentSessionInfo {
    pub session_id: String,
    pub node_id: String,
    pub provider: String,
    pub provider_display_name: String,
    pub title: String,
    pub cwd: String,
    pub external_session_id: Option<String>,
    pub agent: CoreAgentInfo,
    pub capabilities_json: String,
    pub current_model: Option<String>,
    pub current_mode: Option<String>,
    pub active_subagents: u32,
    pub pending_interactions: u32,
    pub context_used: u64,
    pub context_window: u64,
    pub labels: HashMap<String, String>,
    pub created_at: i64,
    pub last_activity_at: i64,
    pub epoch: u64,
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
    pub agent_sessions: Vec<CoreAgentSessionInfo>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreFleetSnapshot {
    pub snapshot_version: u64,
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
    pub truncated: bool,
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

#[uniffi::export(callback_interface)]
pub trait CoreLogCallback: Send + Sync {
    fn on_log(&self, level: String, target: String, message: String);
}

#[uniffi::export(callback_interface)]
pub trait AgentSessionStreamCallback: Send + Sync {
    fn on_snapshot(&self, snapshot_json: String, resync: bool);
    fn on_events(&self, epoch: u64, events_json: String);
    fn on_closed(&self, reason: Option<String>);
    fn on_error(&self, message: String);
}

type AgentStreamDetachedMap = Arc<SyncMutex<HashMap<u64, (String, String, Arc<AtomicBool>)>>>;

/// UniFFI 0.28 Client handle.
///
/// NOTE: Intentionally does NOT use `#[uniffi::export(async_runtime = "tokio")]` (which pulls in
/// `async_compat` and spawns a second single-thread runtime). Instead, every `pub async fn`
/// explicitly dispatches onto `self.rt.spawn(...)`, keeping a single Multi-Thread Tokio Runtime
/// across the entire process with zero Swift Concurrency / GCD thread starvation.
#[derive(uniffi::Object)]
pub struct NyaTerminalClient {
    client_id: u64,
    rt: Option<Runtime>,
    engine: FleetEngine,
    agent_stream_detached: AgentStreamDetachedMap,
}

impl Drop for NyaTerminalClient {
    fn drop(&mut self) {
        self.engine.shutdown_sync();
        set_core_log_forwarder_for(self.client_id, None);
        if let Some(rt) = self.rt.take() {
            rt.shutdown_background();
        }
    }
}

impl NyaTerminalClient {
    fn runtime(&self) -> Result<&Runtime, CoreError> {
        self.rt
            .as_ref()
            .ok_or_else(|| CoreError::Message("client runtime shut down".into()))
    }
}

#[uniffi::export]
impl NyaTerminalClient {
    #[uniffi::constructor]
    pub fn new(data_dir: String, client_version: String) -> Result<Arc<Self>, CoreError> {
        static NEXT_CLIENT_ID: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
        init_core_logging();
        let rt = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .worker_threads(2)
            .build()
            .map_err(|e| CoreError::Message(e.to_string()))?;
        let identity = load_or_create_client_identity(&PathBuf::from(data_dir))?;
        let engine = rt.block_on(async { FleetEngine::new(identity, client_version) });
        Ok(Arc::new(Self {
            client_id: NEXT_CLIENT_ID.fetch_add(1, Ordering::Relaxed),
            rt: Some(rt),
            engine,
            agent_stream_detached: Arc::new(SyncMutex::new(HashMap::new())),
        }))
    }

    pub fn node_id(&self) -> String {
        self.engine.identity().node_id().0.clone()
    }

    pub fn fingerprint(&self) -> String {
        self.engine.identity().fingerprint()
    }

    pub fn dual_fingerprint(&self) -> String {
        self.engine.identity().dual_fingerprint()
    }

    pub fn protocol_version(&self) -> u16 {
        PROTOCOL_VERSION
    }

    pub fn set_suspended(&self, suspended: bool) {
        self.engine.set_suspended(suspended);
    }

    pub fn set_log_callback(&self, callback: Option<Box<dyn CoreLogCallback>>) {
        match callback {
            Some(cb) => {
                let shared: Arc<dyn CoreLogCallback> = Arc::from(cb);
                set_core_log_forwarder_for(
                    self.client_id,
                    Some(Arc::new(move |level, target, msg| {
                        shared.on_log(level, target, msg);
                    })),
                );
            }
            None => set_core_log_forwarder_for(self.client_id, None),
        }
    }

    pub fn export_core_logs(&self) -> String {
        export_core_logs()
    }

    pub fn shutdown(&self) {
        self.engine.shutdown_sync();
        if let Some(rt) = &self.rt {
            let eng = self.engine.clone();
            rt.spawn(async move {
                eng.shutdown().await;
            });
        }
    }

    /// Subscribes to fleet updates on a dedicated non-Tokio OS thread so Swift callbacks never
    /// contend with or starve the Tokio worker pool.
    pub fn subscribe_events(&self, callback: Box<dyn FleetEventCallback>) {
        let Ok(rt) = self.runtime() else {
            return;
        };
        let mut rx = self.engine.subscribe_updates();
        let shutdown = self.engine.shutdown_token.clone();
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

        rt.spawn(async move {
            loop {
                let ev = tokio::select! {
                    _ = shutdown.cancelled() => break,
                    res = rx.recv() => res,
                };
                match ev {
                    Ok(FleetUpdate::SnapshotChanged) => {
                        if !snapshot_pending.swap(true, Ordering::AcqRel)
                            && tx.send(FleetUpdate::SnapshotChanged).is_err()
                        {
                            break;
                        }
                    }
                    Ok(other) => {
                        if tx.send(other).is_err() {
                            break;
                        }
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                        if !snapshot_pending.swap(true, Ordering::AcqRel)
                            && tx.send(FleetUpdate::SnapshotChanged).is_err()
                        {
                            break;
                        }
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                }
            }
        });
    }

    // --- Synchronous blocking bridges specifically for `FileMaterializer.materializeBlocking` ---

    pub fn list_dir_blocking(
        &self,
        node_id: String,
        path: String,
    ) -> Result<CoreListDirResult, CoreError> {
        let rt = self.runtime()?;
        let (res, truncated) =
            rt.block_on(self.engine.list_dir_v2(&NodeId(node_id), path, 10_000))?;
        Ok(to_core_list_dir(res, truncated))
    }

    pub fn download_file_blocking(
        &self,
        node_id: String,
        remote_path: String,
        local_path: String,
    ) -> Result<u64, CoreError> {
        let rt = self.runtime()?;
        let n = rt.block_on(self.engine.download_file(
            &NodeId(node_id),
            remote_path,
            &PathBuf::from(local_path),
        ))?;
        Ok(n)
    }

    // --- Native Async UniFFI APIs (zero Swift cooperative thread blocking!) ---

    pub async fn poke_connectivity(&self) {
        let Ok(rt) = self.runtime() else {
            return;
        };
        let eng = self.engine.clone();
        let _ = rt
            .spawn(async move {
                eng.poke_connectivity().await;
            })
            .await;
    }

    pub async fn start_enrollment(
        &self,
        relay_url: String,
        display_name: String,
        insecure: bool,
    ) -> Result<CoreEnrollmentTicket, CoreError> {
        self.start_enrollment_with_tls(relay_url, display_name, insecure, None, None)
            .await
    }

    pub async fn start_enrollment_with_tls(
        &self,
        relay_url: String,
        display_name: String,
        insecure: bool,
        pinned_cert_sha256: Option<String>,
        custom_ca_pem: Option<String>,
    ) -> Result<CoreEnrollmentTicket, CoreError> {
        let rt = self.runtime()?;
        let trust = resolve_ffi_tls_trust(
            insecure,
            pinned_cert_sha256.as_deref(),
            custom_ca_pem.as_deref(),
        )?;
        let eng = self.engine.clone();
        let resp = rt
            .spawn(async move {
                eng.start_enrollment_with_trust(&relay_url, &display_name, false, &trust)
                    .await
            })
            .await
            .map_err(|e| CoreError::Message(format!("enrollment task failed: {e}")))??;
        Ok(CoreEnrollmentTicket {
            enrollment_id: resp.enrollment_id,
            verification_code: resp.verification_code,
            approve_url: resp.approve_url,
            expires_at: resp.expires_at,
        })
    }

    pub async fn poll_enrollment(
        &self,
        relay_url: String,
        enrollment_id: String,
        insecure: bool,
    ) -> Result<String, CoreError> {
        self.poll_enrollment_with_tls(relay_url, enrollment_id, insecure, None, None)
            .await
    }

    pub async fn poll_enrollment_with_tls(
        &self,
        relay_url: String,
        enrollment_id: String,
        insecure: bool,
        pinned_cert_sha256: Option<String>,
        custom_ca_pem: Option<String>,
    ) -> Result<String, CoreError> {
        let rt = self.runtime()?;
        let trust = resolve_ffi_tls_trust(
            insecure,
            pinned_cert_sha256.as_deref(),
            custom_ca_pem.as_deref(),
        )?;
        let eng = self.engine.clone();
        let st = rt
            .spawn(async move {
                eng.poll_enrollment_with_trust(&relay_url, &enrollment_id, &trust)
                    .await
            })
            .await
            .map_err(|e| CoreError::Message(format!("poll task failed: {e}")))??;
        let s = match st.status {
            EnrollStatusKind::Pending => "pending",
            EnrollStatusKind::Approved => "approved",
            EnrollStatusKind::Rejected => "rejected",
            EnrollStatusKind::Expired => "expired",
        };
        Ok(s.into())
    }

    pub async fn connect_relay(&self, relay_url: String, insecure: bool) {
        self.connect_relay_with_tls(relay_url, insecure, None, None)
            .await;
    }

    pub async fn connect_relay_with_tls(
        &self,
        relay_url: String,
        insecure: bool,
        pinned_cert_sha256: Option<String>,
        custom_ca_pem: Option<String>,
    ) {
        let Ok(rt) = self.runtime() else {
            return;
        };
        let tls_trust = match resolve_ffi_tls_trust(
            insecure,
            pinned_cert_sha256.as_deref(),
            custom_ca_pem.as_deref(),
        ) {
            Ok(trust) => trust,
            Err(e) => {
                let eng = self.engine.clone();
                let msg = e.to_string();
                let _ = rt
                    .spawn(async move {
                        eng.fail_relay_config(msg).await;
                    })
                    .await;
                return;
            }
        };
        let eng = self.engine.clone();
        let _ = rt
            .spawn(async move {
                eng.connect_relay_loop_with_trust(relay_url, insecure, tls_trust)
                    .await;
            })
            .await;
    }

    pub async fn connect_local_unix(
        &self,
        socket_path: String,
        display_name: String,
    ) -> Result<String, CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        let node_id = rt
            .spawn(async move {
                eng.connect_local_unix(std::path::Path::new(&socket_path), &display_name)
                    .await
            })
            .await
            .map_err(|e| CoreError::Message(format!("connect_local_unix task failed: {e}")))??;
        Ok(node_id.0)
    }

    pub async fn snapshot(&self) -> CoreFleetSnapshot {
        let Ok(rt) = self.runtime() else {
            return CoreFleetSnapshot {
                snapshot_version: 0,
                local_node_id: self.node_id(),
                relay_connected: false,
                relay_carrier: None,
                nodes: Vec::new(),
            };
        };
        let eng = self.engine.clone();
        let Ok(snap) = rt.spawn(async move { eng.snapshot().await }).await else {
            return CoreFleetSnapshot {
                snapshot_version: 0,
                local_node_id: self.node_id(),
                relay_connected: false,
                relay_carrier: None,
                nodes: Vec::new(),
            };
        };
        CoreFleetSnapshot {
            snapshot_version: snap.snapshot_version,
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
                    agent_sessions: n
                        .agent_sessions
                        .into_iter()
                        .map(to_core_agent_session)
                        .collect(),
                })
                .collect(),
        }
    }

    pub async fn create_window(
        &self,
        node_id: String,
        cols: u16,
        rows: u16,
        cwd: Option<String>,
        labels: HashMap<String, String>,
    ) -> Result<CoreWindowInfo, CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        let btree: BTreeMap<String, String> = labels.into_iter().collect();
        let w = rt
            .spawn(async move {
                eng.create_window(&NodeId(node_id), cols, rows, cwd, None, btree)
                    .await
            })
            .await
            .map_err(|e| CoreError::Message(format!("create_window task failed: {e}")))??;
        Ok(to_core_window(w))
    }

    pub async fn close_window(&self, node_id: String, window_id: String) -> Result<(), CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        rt.spawn(async move {
            eng.close_window(&NodeId(node_id), &WindowId(window_id))
                .await
        })
        .await
        .map_err(|e| CoreError::Message(format!("close_window task failed: {e}")))??;
        Ok(())
    }

    pub async fn patch_node_labels(
        &self,
        node_id: String,
        set: HashMap<String, String>,
        remove: Vec<String>,
    ) -> Result<(), CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        let patch = LabelPatch {
            set: set.into_iter().collect(),
            remove,
        };
        rt.spawn(async move { eng.patch_node_labels(&NodeId(node_id), patch).await })
            .await
            .map_err(|e| CoreError::Message(format!("patch_node_labels task failed: {e}")))??;
        Ok(())
    }

    pub async fn patch_window_labels(
        &self,
        node_id: String,
        window_id: String,
        set: HashMap<String, String>,
        remove: Vec<String>,
    ) -> Result<CoreWindowInfo, CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        let patch = LabelPatch {
            set: set.into_iter().collect(),
            remove,
        };
        let w = rt
            .spawn(async move {
                eng.patch_window_labels(&NodeId(node_id), &WindowId(window_id), patch)
                    .await
            })
            .await
            .map_err(|e| CoreError::Message(format!("patch_window_labels task failed: {e}")))??;
        Ok(to_core_window(w))
    }

    pub async fn acknowledge_agent(
        &self,
        node_id: String,
        window_id: String,
    ) -> Result<(), CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        rt.spawn(async move {
            eng.acknowledge_agent(&NodeId(node_id), &WindowId(window_id))
                .await
        })
        .await
        .map_err(|e| CoreError::Message(format!("acknowledge_agent task failed: {e}")))??;
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn attach_terminal(
        &self,
        node_id: String,
        window_id: String,
        cols: u16,
        rows: u16,
        take_control: bool,
        resume_epoch: Option<u64>,
        last_seq: Option<u64>,
    ) -> Result<u64, CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        let token = rt
            .spawn(async move {
                eng.attach_terminal_fast_path(
                    &NodeId(node_id),
                    &WindowId(window_id),
                    cols,
                    rows,
                    take_control,
                    resume_epoch,
                    last_seq,
                )
                .await
            })
            .await
            .map_err(|e| CoreError::Message(format!("attach_terminal task failed: {e}")))??;
        Ok(token)
    }

    pub async fn detach_terminal(&self, stream_token: u64) {
        let Ok(rt) = self.runtime() else {
            return;
        };
        let eng = self.engine.clone();
        let _ = rt
            .spawn(async move {
                eng.detach_terminal_fast_path(stream_token).await;
            })
            .await;
    }

    pub async fn resize_terminal(
        &self,
        stream_token: u64,
        cols: u16,
        rows: u16,
        take_control: bool,
    ) -> Result<(), CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        rt.spawn(async move {
            eng.resize_terminal_fast_path(stream_token, cols, rows, take_control)
                .await
        })
        .await
        .map_err(|e| CoreError::Message(format!("resize_terminal task failed: {e}")))??;
        Ok(())
    }

    pub async fn list_dir(
        &self,
        node_id: String,
        path: String,
    ) -> Result<CoreListDirResult, CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        let (res, truncated) = rt
            .spawn(async move { eng.list_dir_v2(&NodeId(node_id), path, 10_000).await })
            .await
            .map_err(|e| CoreError::Message(format!("list_dir task failed: {e}")))??;
        Ok(to_core_list_dir(res, truncated))
    }

    pub async fn read_file_range(
        &self,
        node_id: String,
        path: String,
        offset: u64,
        length: u32,
        confined_root: Option<String>,
    ) -> Result<CoreReadFileResult, CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        let res = rt
            .spawn(async move {
                eng.read_file_range_v2(&NodeId(node_id), path, offset, length, confined_root)
                    .await
            })
            .await
            .map_err(|e| CoreError::Message(format!("read_file_range task failed: {e}")))??;
        Ok(CoreReadFileResult {
            path: res.path,
            offset: res.offset,
            total_size: res.total_size,
            data: res.data,
            eof: res.eof,
        })
    }

    pub async fn create_dir(&self, node_id: String, path: String) -> Result<(), CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        rt.spawn(async move { eng.create_dir(&NodeId(node_id), path).await })
            .await
            .map_err(|e| CoreError::Message(format!("create_dir task failed: {e}")))??;
        Ok(())
    }

    pub async fn upload_file(
        &self,
        node_id: String,
        local_path: String,
        remote_path: String,
        policy: String,
    ) -> Result<CoreUploadResult, CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        let pol = parse_conflict_policy(&policy);
        let res = rt
            .spawn(async move {
                eng.upload_file(
                    &NodeId(node_id),
                    &PathBuf::from(local_path),
                    remote_path,
                    pol,
                )
                .await
            })
            .await
            .map_err(|e| CoreError::Message(format!("upload_file task failed: {e}")))??;
        Ok(CoreUploadResult {
            final_path: res.final_path,
            bytes_written: res.bytes_written,
            skipped: res.skipped,
        })
    }

    pub async fn upload_bytes(
        &self,
        node_id: String,
        data: Vec<u8>,
        remote_path: String,
        policy: String,
    ) -> Result<CoreUploadResult, CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        let pol = parse_conflict_policy(&policy);
        let res = rt
            .spawn(async move {
                eng.upload_bytes(&NodeId(node_id), &data, remote_path, pol)
                    .await
            })
            .await
            .map_err(|e| CoreError::Message(format!("upload_bytes task failed: {e}")))??;
        Ok(CoreUploadResult {
            final_path: res.final_path,
            bytes_written: res.bytes_written,
            skipped: res.skipped,
        })
    }

    pub async fn reload_node(&self, node_id: String) -> Result<(), CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        rt.spawn(async move { eng.reload_node(&NodeId(node_id)).await })
            .await
            .map_err(|e| CoreError::Message(format!("reload_node task failed: {e}")))??;
        Ok(())
    }

    pub async fn download_file(
        &self,
        node_id: String,
        remote_path: String,
        local_path: String,
    ) -> Result<u64, CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        let n = rt
            .spawn(async move {
                eng.download_file(&NodeId(node_id), remote_path, &PathBuf::from(local_path))
                    .await
            })
            .await
            .map_err(|e| CoreError::Message(format!("download_file task failed: {e}")))??;
        Ok(n)
    }

    pub async fn fetch_relay_version(
        &self,
        relay_url: String,
        insecure: bool,
    ) -> Result<CoreRelayVersionInfo, CoreError> {
        self.fetch_relay_version_with_tls(relay_url, insecure, None, None)
            .await
    }

    pub async fn fetch_relay_version_with_tls(
        &self,
        relay_url: String,
        insecure: bool,
        pinned_cert_sha256: Option<String>,
        custom_ca_pem: Option<String>,
    ) -> Result<CoreRelayVersionInfo, CoreError> {
        let rt = self.runtime()?;
        let trust = resolve_ffi_tls_trust(
            insecure,
            pinned_cert_sha256.as_deref(),
            custom_ca_pem.as_deref(),
        )?;
        let eng = self.engine.clone();
        let info = rt
            .spawn(async move { eng.fetch_relay_version_with_trust(&relay_url, &trust).await })
            .await
            .map_err(|e| CoreError::Message(format!("fetch_relay_version task failed: {e}")))??;
        Ok(CoreRelayVersionInfo {
            relay_version: info.relay_version,
            protocol_version: info.protocol_version,
            min_protocol_version: info.min_protocol_version,
            default_update_source: info.default_update_source.as_config_str(),
        })
    }

    pub async fn fetch_host_channel_manifest(
        &self,
        channel: String,
        source: String,
        insecure: bool,
    ) -> Result<CoreHostChannelManifest, CoreError> {
        let rt = self.runtime()?;
        let ch =
            UpdateChannel::parse_str(&channel).map_err(|e| CoreError::Message(e.to_string()))?;
        let src =
            UpdateSource::parse_str(&source).map_err(|e| CoreError::Message(e.to_string()))?;
        let eng = self.engine.clone();
        let bundle = rt
            .spawn(async move {
                eng.fetch_host_channel_manifest(ch, &src, &[], insecure)
                    .await
            })
            .await
            .map_err(|e| {
                CoreError::Message(format!("fetch_host_channel_manifest task failed: {e}"))
            })??;
        let compatible = bundle
            .manifest
            .is_protocol_range_compatible(MIN_SUPPORTED_PROTOCOL_VERSION, PROTOCOL_VERSION);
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

    pub async fn get_host_info(&self, node_id: String) -> Result<CoreHostRuntimeInfo, CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        let (info, last_rollback) = rt
            .spawn(async move { eng.get_host_info_v2(&NodeId(node_id)).await })
            .await
            .map_err(|e| CoreError::Message(format!("get_host_info task failed: {e}")))??;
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
            last_rollback: last_rollback.map(to_core_rollback_notice),
        })
    }

    /// Triggers direct channel upgrade on a remote Host (`UpgradeSource::Channel`).
    pub async fn upgrade_remote_daemon(
        &self,
        node_id: String,
        channel: String,
        source: Option<String>,
        force: bool,
    ) -> Result<String, CoreError> {
        let rt = self.runtime()?;
        let ch =
            UpdateChannel::parse_str(&channel).map_err(|e| CoreError::Message(e.to_string()))?;
        let src = source
            .as_deref()
            .map(UpdateSource::parse_str)
            .transpose()
            .map_err(|e| CoreError::Message(e.to_string()))?;
        let eng = self.engine.clone();
        let resp = rt
            .spawn(async move {
                eng.start_node_upgrade(
                    &NodeId(node_id),
                    StartUpgradeRequest {
                        target_version: None,
                        source: UpgradeSource::Channel {
                            channel: ch,
                            source: src,
                        },
                        force,
                    },
                )
                .await
            })
            .await
            .map_err(|e| CoreError::Message(format!("upgrade_remote_daemon task failed: {e}")))??;
        Ok(resp.job_id)
    }

    /// Offline/intranet fallback: downloads verified release archive + signed manifest on this
    /// Client and pushes over E2EE to the remote daemon, then triggers zero-downtime hot upgrade.
    pub async fn upgrade_remote_daemon_push(
        &self,
        node_id: String,
        channel: String,
        source: String,
        insecure: bool,
        force: bool,
    ) -> Result<String, CoreError> {
        let rt = self.runtime()?;
        let ch =
            UpdateChannel::parse_str(&channel).map_err(|e| CoreError::Message(e.to_string()))?;
        let src =
            UpdateSource::parse_str(&source).map_err(|e| CoreError::Message(e.to_string()))?;
        let eng = self.engine.clone();
        let resp = rt
            .spawn(async move {
                let nid = NodeId(node_id);
                let host = eng.get_host_info(&nid).await?;
                let bundle = eng
                    .fetch_host_push_bundle(ch, &src, &host.os, &host.arch, &[], insecure)
                    .await?;
                eng.push_release_bundle_and_upgrade_node(&nid, &bundle, force)
                    .await
            })
            .await
            .map_err(|e| {
                CoreError::Message(format!("upgrade_remote_daemon_push task failed: {e}"))
            })??;
        Ok(resp.job_id)
    }

    /// Developer option: pushes a local binary or `.tar.gz` archive from disk over E2EE.
    pub async fn upgrade_remote_daemon_push_file(
        &self,
        node_id: String,
        local_path: String,
        is_archive: bool,
        force: bool,
    ) -> Result<String, CoreError> {
        let rt = self.runtime()?;
        let format = if is_archive {
            UpgradeArchiveFormat::TarGz
        } else {
            UpgradeArchiveFormat::RawBinary
        };
        let eng = self.engine.clone();
        let resp = rt
            .spawn(async move {
                eng.push_file_and_upgrade_node(
                    &NodeId(node_id),
                    &PathBuf::from(local_path),
                    format,
                    None,
                    None,
                    None,
                    true,
                    force,
                )
                .await
            })
            .await
            .map_err(|e| {
                CoreError::Message(format!("upgrade_remote_daemon_push_file task failed: {e}"))
            })??;
        Ok(resp.job_id)
    }

    pub async fn cancel_remote_upgrade(&self, node_id: String) -> Result<(), CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        rt.spawn(async move { eng.cancel_node_upgrade(&NodeId(node_id)).await })
            .await
            .map_err(|e| CoreError::Message(format!("cancel_remote_upgrade task failed: {e}")))??;
        Ok(())
    }

    // --- Native Agent Session UniFFI APIs ---

    pub async fn list_agent_providers(
        &self,
        node_id: String,
    ) -> Result<Vec<CoreProviderAvailability>, CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        let providers = rt
            .spawn(async move { eng.list_agent_providers(&NodeId(node_id)).await })
            .await
            .map_err(|e| CoreError::Message(format!("list_agent_providers task failed: {e}")))??;
        Ok(providers
            .into_iter()
            .map(to_core_provider_availability)
            .collect())
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn create_agent_session(
        &self,
        node_id: String,
        provider: String,
        cwd: Option<String>,
        model: Option<String>,
        mode: Option<String>,
        effort: Option<String>,
        resume_external_id: Option<String>,
        labels: HashMap<String, String>,
    ) -> Result<CoreAgentSessionInfo, CoreError> {
        let rt = self.runtime()?;
        let provider_id: AgentProviderId = provider
            .parse()
            .map_err(|e: nyaterminal_proto::ProtoError| CoreError::Message(e.to_string()))?;
        let eng = self.engine.clone();
        let btree: BTreeMap<String, String> = labels.into_iter().collect();
        let info = rt
            .spawn(async move {
                eng.create_agent_session(
                    &NodeId(node_id),
                    provider_id,
                    cwd,
                    model,
                    mode,
                    effort,
                    resume_external_id,
                    btree,
                )
                .await
            })
            .await
            .map_err(|e| CoreError::Message(format!("create_agent_session task failed: {e}")))??;
        Ok(to_core_agent_session(info))
    }

    pub async fn close_agent_session(
        &self,
        node_id: String,
        session_id: String,
    ) -> Result<(), CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        rt.spawn(async move {
            eng.close_agent_session(&NodeId(node_id), AgentSessionId(session_id))
                .await
        })
        .await
        .map_err(|e| CoreError::Message(format!("close_agent_session task failed: {e}")))??;
        Ok(())
    }

    pub async fn patch_agent_session_labels(
        &self,
        node_id: String,
        session_id: String,
        set: HashMap<String, String>,
        remove: Vec<String>,
    ) -> Result<CoreAgentSessionInfo, CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        let patch = LabelPatch {
            set: set.into_iter().collect(),
            remove,
        };
        let info = rt
            .spawn(async move {
                eng.patch_agent_session_labels(&NodeId(node_id), AgentSessionId(session_id), patch)
                    .await
            })
            .await
            .map_err(|e| {
                CoreError::Message(format!("patch_agent_session_labels task failed: {e}"))
            })??;
        Ok(to_core_agent_session(info))
    }

    pub async fn acknowledge_agent_session(
        &self,
        node_id: String,
        session_id: String,
    ) -> Result<(), CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        rt.spawn(async move {
            eng.acknowledge_agent_session(&NodeId(node_id), AgentSessionId(session_id))
                .await
        })
        .await
        .map_err(|e| CoreError::Message(format!("acknowledge_agent_session task failed: {e}")))??;
        Ok(())
    }

    /// Attaches to a Native Agent Session event stream, delivering callbacks on a dedicated
    /// non-Tokio OS thread so Swift callbacks never block Tokio worker threads.
    pub async fn attach_agent_session(
        &self,
        node_id: String,
        session_id: String,
        resume_epoch: Option<u64>,
        last_seq: Option<u64>,
        callback: Box<dyn AgentSessionStreamCallback>,
    ) -> Result<u64, CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        let shutdown = self.engine.shutdown_token.clone();

        // Mark any previously attached stream for the exact same `(node_id, session_id)` as
        // explicitly detached before `FleetEngine` replaces it so its OS thread exits silently.
        {
            let map = self.agent_stream_detached.lock();
            for (nid, sid, flag) in map.values() {
                if nid == &node_id && sid == &session_id {
                    flag.store(true, Ordering::Release);
                }
            }
        }

        let detached_flag = Arc::new(AtomicBool::new(false));
        let nid_for_attach = node_id.clone();
        let sid_for_attach = session_id.clone();

        // Use the bounded Tokio channel (`attach_agent_session`) so `pump_task` applies
        // real credit backpressure instead of flooding an unbounded `std::sync::mpsc` queue.
        let (token, mut stream_rx) = rt
            .spawn(async move {
                eng.attach_agent_session(
                    &NodeId(nid_for_attach),
                    AgentSessionId(sid_for_attach),
                    resume_epoch,
                    last_seq,
                )
                .await
            })
            .await
            .map_err(|e| CoreError::Message(format!("attach_agent_session task failed: {e}")))??;

        self.agent_stream_detached
            .lock()
            .insert(token, (node_id, session_id, detached_flag.clone()));
        let detached_map_cleanup = self.agent_stream_detached.clone();

        let spawn_res = std::thread::Builder::new()
            .name(format!("nyaterminal-agent-stream-{token}"))
            .spawn(move || {
                let mut saw_closed = false;
                while let Some(ev) = stream_rx.blocking_recv() {
                    if detached_flag.load(Ordering::Acquire) || shutdown.is_cancelled() {
                        break;
                    }
                    match ev {
                        AgentStreamEvent::Snapshot { snapshot, resync } => {
                            match serde_json::to_string(&snapshot) {
                                Ok(json) => callback.on_snapshot(json, resync),
                                Err(e) => callback
                                    .on_error(format!("failed to serialize agent snapshot: {e}")),
                            }
                        }
                        AgentStreamEvent::Events { epoch, events } => {
                            match serde_json::to_string(&events) {
                                Ok(json) => callback.on_events(epoch, json),
                                Err(e) => callback
                                    .on_error(format!("failed to serialize agent events: {e}")),
                            }
                        }
                        AgentStreamEvent::Closed { reason } => {
                            saw_closed = true;
                            callback.on_closed(reason);
                            break;
                        }
                    }
                }
                detached_map_cleanup.lock().remove(&token);
                if !saw_closed && !detached_flag.load(Ordering::Acquire) && !shutdown.is_cancelled()
                {
                    callback.on_error("agent session stream disconnected".into());
                }
            });

        if let Err(e) = spawn_res {
            self.agent_stream_detached.lock().remove(&token);
            let eng_cleanup = self.engine.clone();
            let _ = rt
                .spawn(async move {
                    eng_cleanup.detach_agent_session(token).await;
                })
                .await;
            return Err(CoreError::Message(format!(
                "failed to spawn agent stream delivery thread: {e}"
            )));
        }

        Ok(token)
    }

    pub async fn detach_agent_session(&self, token: u64) {
        if let Some((_, _, flag)) = self.agent_stream_detached.lock().remove(&token) {
            flag.store(true, Ordering::Release);
        }
        let Ok(rt) = self.runtime() else {
            return;
        };
        let eng = self.engine.clone();
        let _ = rt
            .spawn(async move {
                eng.detach_agent_session(token).await;
            })
            .await;
    }

    pub async fn send_agent_prompt(
        &self,
        node_id: String,
        session_id: String,
        text: String,
        attachments_json: Option<String>,
        steer: bool,
    ) -> Result<(), CoreError> {
        let rt = self.runtime()?;
        let attachments = parse_attachments_json(attachments_json.as_deref())?;
        let eng = self.engine.clone();
        rt.spawn(async move {
            eng.send_agent_prompt(
                &NodeId(node_id),
                AgentSessionId(session_id),
                text,
                attachments,
                steer,
            )
            .await
        })
        .await
        .map_err(|e| CoreError::Message(format!("send_agent_prompt task failed: {e}")))??;
        Ok(())
    }

    pub async fn respond_agent_interaction(
        &self,
        node_id: String,
        session_id: String,
        reply_json: String,
    ) -> Result<(), CoreError> {
        let rt = self.runtime()?;
        let reply = parse_interaction_reply_json(&reply_json)?;
        let eng = self.engine.clone();
        rt.spawn(async move {
            eng.respond_agent_interaction(&NodeId(node_id), AgentSessionId(session_id), reply)
                .await
        })
        .await
        .map_err(|e| CoreError::Message(format!("respond_agent_interaction task failed: {e}")))??;
        Ok(())
    }

    pub async fn set_agent_config(
        &self,
        node_id: String,
        session_id: String,
        option_id: String,
        value: String,
    ) -> Result<(), CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        rt.spawn(async move {
            eng.set_agent_config(
                &NodeId(node_id),
                AgentSessionId(session_id),
                option_id,
                value,
            )
            .await
        })
        .await
        .map_err(|e| CoreError::Message(format!("set_agent_config task failed: {e}")))??;
        Ok(())
    }

    pub async fn cancel_agent_turn(
        &self,
        node_id: String,
        session_id: String,
        subagent_node_id: Option<String>,
    ) -> Result<(), CoreError> {
        let rt = self.runtime()?;
        let eng = self.engine.clone();
        rt.spawn(async move {
            eng.cancel_agent_turn(
                &NodeId(node_id),
                AgentSessionId(session_id),
                subagent_node_id,
            )
            .await
        })
        .await
        .map_err(|e| CoreError::Message(format!("cancel_agent_turn task failed: {e}")))??;
        Ok(())
    }

    pub async fn refresh_agent_quota(
        &self,
        node_id: String,
        session_id: Option<String>,
        provider: String,
    ) -> Result<String, CoreError> {
        let rt = self.runtime()?;
        let provider_id: AgentProviderId = provider
            .parse()
            .map_err(|e: nyaterminal_proto::ProtoError| CoreError::Message(e.to_string()))?;
        let eng = self.engine.clone();
        let quota = rt
            .spawn(async move {
                eng.refresh_agent_quota(
                    &NodeId(node_id),
                    session_id.map(AgentSessionId),
                    provider_id,
                )
                .await
            })
            .await
            .map_err(|e| CoreError::Message(format!("refresh_agent_quota task failed: {e}")))??;
        serde_json::to_string(&quota)
            .map_err(|e| CoreError::Message(format!("failed to serialize agent quota: {e}")))
    }
}

fn resolve_ffi_tls_trust(
    insecure: bool,
    pinned_cert_sha256: Option<&str>,
    custom_ca_pem: Option<&str>,
) -> Result<TlsTrustMode, CoreError> {
    if let Some(pin) = pinned_cert_sha256.map(str::trim).filter(|s| !s.is_empty()) {
        let bytes = decode_32(pin)
            .map_err(|e| CoreError::Message(format!("invalid pinned_cert_sha256 '{pin}': {e}")))?;
        return Ok(TlsTrustMode::PinnedSha256(bytes));
    }
    if let Some(ca) = custom_ca_pem.map(str::trim).filter(|s| !s.is_empty()) {
        let pem_bytes = if ca.contains("BEGIN CERTIFICATE") {
            ca.as_bytes().to_vec()
        } else {
            std::fs::read(ca).map_err(|e| {
                CoreError::Message(format!("failed reading custom CA PEM '{ca}': {e}"))
            })?
        };
        let mode = TlsTrustMode::CustomCaPem(pem_bytes);
        nyaterminal_transport::build_rustls_client_config_with_trust(&mode)
            .map_err(|e| CoreError::Message(format!("invalid custom CA PEM certificate: {e}")))?;
        return Ok(mode);
    }
    if insecure {
        Ok(TlsTrustMode::InsecureSkipCertOnly)
    } else {
        Ok(TlsTrustMode::DefaultRoots)
    }
}

fn parse_conflict_policy(policy: &str) -> ConflictPolicy {
    match policy.to_lowercase().as_str() {
        "overwrite" => ConflictPolicy::Overwrite,
        "skip" => ConflictPolicy::Skip,
        "fail" => ConflictPolicy::Fail,
        _ => ConflictPolicy::Rename,
    }
}

fn to_core_list_dir(res: nyaterminal_proto::ListDirResult, truncated: bool) -> CoreListDirResult {
    CoreListDirResult {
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
        truncated,
    }
}

fn to_core_rollback_notice(r: RollbackNotice) -> CoreRollbackNotice {
    CoreRollbackNotice {
        failed_version: r.failed_version,
        reason: r.reason,
        rolled_back_at: r.rolled_back_at,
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

fn parse_attachments_json(raw: Option<&str>) -> Result<Vec<AgentAttachment>, CoreError> {
    match raw.map(str::trim).filter(|s| !s.is_empty()) {
        Some(json) => serde_json::from_str(json)
            .map_err(|e| CoreError::Message(format!("invalid attachments_json: {e}"))),
        None => Ok(Vec::new()),
    }
}

fn parse_interaction_reply_json(raw: &str) -> Result<InteractionReply, CoreError> {
    serde_json::from_str(raw).map_err(|e| CoreError::Message(format!("invalid reply_json: {e}")))
}

fn to_core_provider_availability(p: ProviderAvailability) -> CoreProviderAvailability {
    CoreProviderAvailability {
        provider: p.provider.as_str().into(),
        display_name: p.provider.display_name().into(),
        installed: p.installed,
        binary_path: p.binary_path,
        version: p.version,
        detail: p.detail,
    }
}

fn to_core_agent_session(s: AgentSessionInfo) -> CoreAgentSessionInfo {
    let agent_title = s
        .labels
        .get(LABEL_AGENT_TITLE)
        .map(|v| v.trim())
        .filter(|v| !v.is_empty())
        .map(str::to_string)
        .or_else(|| Some(s.title.clone()).filter(|t| !t.is_empty()));
    let capabilities_json =
        serde_json::to_string(&s.capabilities).unwrap_or_else(|_| "{}".to_string());
    CoreAgentSessionInfo {
        session_id: s.session_id.0,
        node_id: s.node_id.0,
        provider: s.provider.as_str().into(),
        provider_display_name: s.provider.display_name().into(),
        title: s.title,
        cwd: s.cwd,
        external_session_id: s.external_session_id,
        agent: CoreAgentInfo {
            status: agent_status_str(s.agent.status).into(),
            agent_name: s
                .agent
                .agent_name
                .or_else(|| Some(s.provider.display_name().to_string())),
            title: agent_title,
            summary: s.agent.summary,
            updated_at: s.agent.updated_at,
            unread: s.agent.unread,
            blocked_kind: s.agent.blocked_kind.map(|k| blocked_kind_str(k).into()),
            progress: s.agent.progress,
        },
        capabilities_json,
        current_model: s.current_model,
        current_mode: s.current_mode,
        active_subagents: s.active_subagents,
        pending_interactions: s.pending_interactions,
        context_used: s.context_used,
        context_window: s.context_window,
        labels: s.labels.into_iter().collect(),
        created_at: s.created_at,
        last_activity_at: s.last_activity_at,
        epoch: s.epoch,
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolve_ffi_tls_trust_rejects_malformed_pin_and_bad_ca_instead_of_bypassing() {
        // Malformed hex / colon-separated pin must fail closed with an error, NOT fall back to DefaultRoots.
        assert!(resolve_ffi_tls_trust(false, Some("AA:BB:CC"), None).is_err());
        assert!(resolve_ffi_tls_trust(true, Some("not-hex"), None).is_err());

        // Nonexistent CA path and invalid inline PEM must both return Err.
        assert!(resolve_ffi_tls_trust(false, None, Some("/nonexistent/ca.pem")).is_err());
        assert!(
            resolve_ffi_tls_trust(
                false,
                None,
                Some("-----BEGIN CERTIFICATE-----\nINVALID\n-----END CERTIFICATE-----")
            )
            .is_err()
        );

        // Valid 32-byte hex pin succeeds as PinnedSha256 even when insecure=true.
        let valid_pin = "11".repeat(32);
        assert!(matches!(
            resolve_ffi_tls_trust(true, Some(&valid_pin), None).unwrap(),
            TlsTrustMode::PinnedSha256(_)
        ));
        assert!(matches!(
            resolve_ffi_tls_trust(false, None, None).unwrap(),
            TlsTrustMode::DefaultRoots
        ));
        assert!(matches!(
            resolve_ffi_tls_trust(true, None, None).unwrap(),
            TlsTrustMode::InsecureSkipCertOnly
        ));
    }

    #[test]
    fn agent_session_ffi_conversions_and_json_parsers() {
        use nyaterminal_proto::{AgentAttachmentKind, AgentCapabilities, AgentInfo};

        let avail = to_core_provider_availability(ProviderAvailability {
            provider: AgentProviderId::Agy,
            installed: true,
            binary_path: Some("/usr/local/bin/agy".into()),
            version: Some("1.2.3".into()),
            detail: None,
        });
        assert_eq!(avail.provider, "agy");
        assert_eq!(avail.display_name, "Antigravity");
        assert!(avail.installed);

        let session = to_core_agent_session(AgentSessionInfo {
            session_id: AgentSessionId("s-42".into()),
            node_id: NodeId("ntn_host".into()),
            provider: AgentProviderId::Claude,
            title: "Fix tests".into(),
            cwd: "/workspace".into(),
            external_session_id: Some("ext-99".into()),
            agent: AgentInfo {
                status: AgentStatus::Waiting,
                agent_name: None,
                summary: Some("Approve bash".into()),
                updated_at: 1234,
                unread: true,
                blocked_kind: Some(BlockedKind::Permission),
                progress: Some(50),
            },
            capabilities: AgentCapabilities {
                supports_thinking: true,
                supports_subagents: true,
                supports_quota: true,
                ..Default::default()
            },
            current_model: Some("claude-sonnet".into()),
            current_mode: Some("default".into()),
            active_subagents: 2,
            pending_interactions: 1,
            context_used: 4000,
            context_window: 200_000,
            labels: BTreeMap::from([("env".into(), "dev".into())]),
            created_at: 1000,
            last_activity_at: 1234,
            epoch: 3,
        });
        assert_eq!(session.session_id, "s-42");
        assert_eq!(session.provider, "claude");
        assert_eq!(session.provider_display_name, "Claude Code");
        assert_eq!(session.agent.status, "waiting");
        assert_eq!(session.agent.agent_name.as_deref(), Some("Claude Code"));
        assert_eq!(session.agent.blocked_kind.as_deref(), Some("permission"));
        let parsed_caps: AgentCapabilities =
            serde_json::from_str(&session.capabilities_json).expect("valid capabilities json");
        assert!(parsed_caps.supports_thinking && parsed_caps.supports_subagents);

        assert!(parse_attachments_json(None).unwrap().is_empty());
        assert!(parse_attachments_json(Some("   ")).unwrap().is_empty());
        let atts = parse_attachments_json(Some(
            r#"[{"kind":"image","path":"/tmp/a.png","mime_type":"image/png"}]"#,
        ))
        .unwrap();
        assert_eq!(atts.len(), 1);
        assert_eq!(atts[0].kind, AgentAttachmentKind::Image);
        assert!(parse_attachments_json(Some("not-json")).is_err());

        let reply = parse_interaction_reply_json(
            r#"{"request_id":"req-1","selected_option_id":"allow_once","answers":{},"free_text":null,"allow":true}"#,
        )
        .unwrap();
        assert_eq!(reply.request_id, "req-1");
        assert!(reply.allow);
        assert!(parse_interaction_reply_json("{bad").is_err());
    }
}

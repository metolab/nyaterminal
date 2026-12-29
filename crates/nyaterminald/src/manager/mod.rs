pub mod agent_sessions;
pub mod pty_spawn;
pub mod rpc;
pub mod transfers;
pub mod window_actor;

pub use pty_spawn::ensure_browser_helper;

use crate::agent::{AgentDetector, detect_git_branch, read_process_cwd};
use crate::agent_runtime::{AgentSessionCommand, AgentSessionHandle};
use crate::resume::{RESTORED_RESUME_GRACE, ResumeTracker};
use crate::self_update::UpgradeController;
use crate::session_store::{
    PersistedWindow, SessionStore, WindowPersistMeta, next_cold_restore_epoch,
    sanitize_persisted_labels,
};
use crate::terminal::{DEFAULT_RING_CAPACITY, DualTrackTerminal};
use crate::upgrade::{HandoffWindow, adopt_inherited_pty_fds};
use anyhow::{Result, anyhow};
use chrono::Utc;
use nyaterminal_proto::{
    AgentHostEvent, AgentInfo, AgentProviderId, AgentSessionId, AgentStatus, AppMessage, HostEvent,
    LABEL_AGENT_TITLE, LABEL_GIT_BRANCH, LabelPatch, LaneId, NodeId, ProtoError, TerminalSize,
    WindowId, WindowInfo, validate_external_http_url,
};
use parking_lot::{Mutex as SyncMutex, RwLock as SyncRwLock};
use pty_spawn::{SpawnPtyOptions, spawn_pty_window_sync, spawn_pty_window_with_opts};
use std::collections::{BTreeMap, HashMap};
use std::os::fd::OwnedFd;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};
use tokio::io::Interest;
use tokio::io::unix::AsyncFd;
use tokio::sync::{RwLock, Semaphore, broadcast, mpsc, oneshot};
use tokio_util::sync::CancellationToken;
use tracing::{info, warn};
use transfers::TransferRegistry;
use window_actor::{run_window_actor, sync_opt_label};

pub const MAX_WINDOWS: usize = 128;
const MAX_CONCURRENT_RPC_PER_SESSION: usize = 8;
const MAX_PENDING_RPC_PER_SESSION: usize = 64;
const FREEZE_WINDOW_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(3);

pub type ClientSink = mpsc::Sender<(LaneId, AppMessage)>;

pub(crate) fn window_lane(window_id: &WindowId, peer_proto: u16, relay_proto: u16) -> LaneId {
    if peer_proto >= 4 && relay_proto >= 4 {
        LaneId::for_window_v4(window_id)
    } else {
        LaneId::for_window(window_id)
    }
}

pub(crate) fn transfer_lane(transfer_id: u64, peer_proto: u16) -> LaneId {
    if peer_proto >= 4 {
        LaneId::for_transfer_v4(transfer_id)
    } else {
        LaneId::for_transfer(transfer_id)
    }
}

pub(crate) enum WindowCommand {
    Attach {
        client_id: NodeId,
        sub_id: u64,
        lane: LaneId,
        sink: ClientSink,
        cols: u16,
        rows: u16,
        last_seq: Option<u64>,
        resume_epoch: Option<u64>,
        take_control: bool,
    },
    Detach {
        sub_id: u64,
    },
    Input {
        client_id: NodeId,
        sub_id: u64,
        data: Vec<u8>,
    },
    Resize {
        client_id: NodeId,
        sub_id: u64,
        cols: u16,
        rows: u16,
        take_control: bool,
    },
    Credit {
        sub_id: u64,
        credits: u32,
    },
    PatchLabels {
        patch: LabelPatch,
        reply: oneshot::Sender<Result<WindowInfo, ProtoError>>,
    },
    AcknowledgeAgent,
    ReportAgent {
        status: AgentStatus,
        agent_name: Option<String>,
        summary: Option<String>,
    },
    OpenUrl {
        url: String,
        reply: oneshot::Sender<Result<(), ProtoError>>,
    },
    ReadHistory {
        before_line: Option<usize>,
        max_lines: usize,
        reply: oneshot::Sender<(Vec<String>, usize)>,
    },
    FreezeForUpgrade {
        reply: oneshot::Sender<Result<HandoffWindow>>,
    },
    Close,
}

pub(crate) struct WindowHandle {
    pub tx: mpsc::Sender<WindowCommand>,
    pub info: Arc<RwLock<WindowInfo>>,
    pub child_pid: Option<u32>,
    pub has_osc7_cwd: Arc<AtomicBool>,
    pub persist_meta: Arc<SyncRwLock<WindowPersistMeta>>,
}

/// Manages all persistent PTY windows, file transfers, hot upgrades, and event subscribers.
#[derive(Clone)]
pub struct HostManager {
    node_id: NodeId,
    local_sock_path: PathBuf,
    browser_helper: Option<PathBuf>,
    session_store: Option<Arc<SessionStore>>,
    window_shutdown_cancel: CancellationToken,
    windows: Arc<RwLock<HashMap<WindowId, WindowHandle>>>,
    events_tx: broadcast::Sender<HostEvent>,
    pub(crate) agent_sessions: Arc<RwLock<HashMap<AgentSessionId, AgentSessionHandle>>>,
    pub(crate) agent_events_tx: broadcast::Sender<AgentHostEvent>,
    pub(crate) agent_event_subs: Arc<SyncMutex<HashMap<u64, Arc<CancellationToken>>>>,
    pub(crate) agent_binary_overrides: Arc<SyncRwLock<HashMap<AgentProviderId, PathBuf>>>,
    pub(crate) transfers: TransferRegistry,
    pub(crate) event_subs: Arc<SyncMutex<HashMap<u64, Arc<CancellationToken>>>>,
    rpc_exec_sems: Arc<SyncMutex<HashMap<u64, Arc<Semaphore>>>>,
    rpc_pending_sems: Arc<SyncMutex<HashMap<u64, Arc<Semaphore>>>>,
    next_sub_id: Arc<AtomicU64>,
    pub(crate) upgrade_ctrl: Arc<RwLock<Option<UpgradeController>>>,
}

impl HostManager {
    pub fn new(node_id: NodeId, local_sock_path: PathBuf) -> Self {
        let (events_tx, _) = broadcast::channel(512);
        let (agent_events_tx, _) = broadcast::channel(512);
        Self {
            node_id,
            local_sock_path,
            browser_helper: None,
            session_store: None,
            window_shutdown_cancel: CancellationToken::new(),
            windows: Arc::new(RwLock::new(HashMap::new())),
            events_tx,
            agent_sessions: Arc::new(RwLock::new(HashMap::new())),
            agent_events_tx,
            agent_event_subs: Arc::new(SyncMutex::new(HashMap::new())),
            agent_binary_overrides: Arc::new(SyncRwLock::new(HashMap::new())),
            transfers: TransferRegistry::new(),
            event_subs: Arc::new(SyncMutex::new(HashMap::new())),
            rpc_exec_sems: Arc::new(SyncMutex::new(HashMap::new())),
            rpc_pending_sems: Arc::new(SyncMutex::new(HashMap::new())),
            next_sub_id: Arc::new(AtomicU64::new(1)),
            upgrade_ctrl: Arc::new(RwLock::new(None)),
        }
    }

    pub fn with_browser_helper(mut self, helper: Option<PathBuf>) -> Self {
        self.browser_helper = helper;
        self
    }

    pub fn with_session_store(mut self, store: Arc<SessionStore>) -> Self {
        self.session_store = Some(store);
        self
    }

    pub fn session_store(&self) -> Option<&Arc<SessionStore>> {
        self.session_store.as_ref()
    }

    /// Signals all live window actors to stop cleanly (SIGHUPing child process groups without
    /// modifying persisted `sessions.json`).
    pub fn cancel_window_actors(&self) {
        self.window_shutdown_cancel.cancel();
    }

    pub fn events_sender(&self) -> broadcast::Sender<HostEvent> {
        self.events_tx.clone()
    }

    pub async fn set_upgrade_controller(&self, ctrl: UpgradeController) {
        *self.upgrade_ctrl.write().await = Some(ctrl);
    }

    pub fn node_id(&self) -> &NodeId {
        &self.node_id
    }

    pub fn next_sub_id(&self) -> u64 {
        self.next_sub_id.fetch_add(1, Ordering::Relaxed)
    }

    pub fn subscribe_events(&self) -> broadcast::Receiver<HostEvent> {
        self.events_tx.subscribe()
    }

    pub fn subscribe_agent_events(&self) -> broadcast::Receiver<AgentHostEvent> {
        self.agent_events_tx.subscribe()
    }

    pub async fn window_count(&self) -> usize {
        self.windows.read().await.len()
    }

    pub(crate) fn session_rpc_semaphores(&self, sub_id: u64) -> (Arc<Semaphore>, Arc<Semaphore>) {
        let pending = self
            .rpc_pending_sems
            .lock()
            .entry(sub_id)
            .or_insert_with(|| Arc::new(Semaphore::new(MAX_PENDING_RPC_PER_SESSION)))
            .clone();
        let exec = self
            .rpc_exec_sems
            .lock()
            .entry(sub_id)
            .or_insert_with(|| Arc::new(Semaphore::new(MAX_CONCURRENT_RPC_PER_SESSION)))
            .clone();
        (pending, exec)
    }

    pub async fn list_windows(&self) -> Vec<WindowInfo> {
        let handles: Vec<Arc<RwLock<WindowInfo>>> = {
            let map = self.windows.read().await;
            map.values().map(|h| h.info.clone()).collect()
        };
        let mut out = Vec::with_capacity(handles.len());
        for h in handles {
            out.push(h.read().await.clone());
        }
        out.sort_by_key(|w| w.created_at);
        out
    }

    /// Snapshots all live non-exited windows into `PersistedWindow` records for `<config_dir>/sessions.json`.
    /// When `refresh_os_cwd` is `true` (used during graceful shutdown), performs a bounded (500ms)
    /// OS `cwd` refresh for non-OSC-7 shells so recent `cd` commands are not lost.
    pub async fn snapshot_persisted_windows(&self, refresh_os_cwd: bool) -> Vec<PersistedWindow> {
        struct PersistHandle {
            info: Arc<RwLock<WindowInfo>>,
            child_pid: Option<u32>,
            has_osc7_cwd: Arc<AtomicBool>,
            persist_meta: Arc<SyncRwLock<WindowPersistMeta>>,
        }

        let handles: Vec<PersistHandle> = {
            let map = self.windows.read().await;
            map.values()
                .map(|h| PersistHandle {
                    info: h.info.clone(),
                    child_pid: h.child_pid,
                    has_osc7_cwd: h.has_osc7_cwd.clone(),
                    persist_meta: h.persist_meta.clone(),
                })
                .collect()
        };

        let now = Instant::now();
        let mut pending_refresh: Vec<(usize, u32)> = Vec::new();
        let mut out = Vec::with_capacity(handles.len());

        for PersistHandle {
            info: info_lock,
            child_pid,
            has_osc7_cwd: has_osc7,
            persist_meta,
        } in handles
        {
            let info = info_lock.read().await.clone();
            if info.exited {
                continue;
            }
            let (epoch, resume) = {
                let pm = persist_meta.read();
                (pm.epoch, pm.effective_resume(now))
            };
            if refresh_os_cwd
                && !has_osc7.load(Ordering::Acquire)
                && let Some(pid) = child_pid
            {
                pending_refresh.push((out.len(), pid));
            }
            out.push(PersistedWindow {
                window_id: info.window_id,
                title: info.title,
                cwd: info.cwd,
                cols: info.size.cols,
                rows: info.size.rows,
                epoch,
                created_at: info.created_at,
                last_activity_at: info.last_activity_at,
                labels: sanitize_persisted_labels(info.labels),
                resume,
            });
        }

        if refresh_os_cwd && !pending_refresh.is_empty() {
            let refreshed = tokio::time::timeout(
                Duration::from_millis(500),
                tokio::task::spawn_blocking(move || {
                    pending_refresh
                        .into_iter()
                        .filter_map(|(idx, pid)| read_process_cwd(pid).map(|cwd| (idx, cwd)))
                        .collect::<Vec<(usize, String)>>()
                }),
            )
            .await
            .ok()
            .and_then(|r| r.ok())
            .unwrap_or_default();

            for (idx, cwd) in refreshed {
                if let Some(w) = out.get_mut(idx) {
                    w.cwd = Some(cwd);
                }
            }
        }

        out.sort_by_key(|w| w.created_at);
        out
    }

    /// Cold-restores persisted windows from `sessions.json` with bounded concurrency (`Semaphore(8)`),
    /// preserving original `window_id`, `created_at`, user `labels`, `title`, and bumping `epoch`.
    pub async fn restore_persisted_sessions(
        &self,
        windows: Vec<PersistedWindow>,
        allow_osc7577_exec: bool,
    ) -> usize {
        if windows.is_empty() {
            return 0;
        }
        let sem = Arc::new(Semaphore::new(8));
        let mut join_set = tokio::task::JoinSet::new();
        let sock_path = self.local_sock_path.clone();
        let helper = self.browser_helper.clone();

        for (order_idx, persisted) in windows.into_iter().take(MAX_WINDOWS).enumerate() {
            let sem = sem.clone();
            let sock = sock_path.clone();
            let helper = helper.clone();
            join_set.spawn(async move {
                let Ok(_permit) = sem.acquire_owned().await else {
                    return None;
                };
                let (primary_cwd, secondary_cwd, resume_argv, resume_for_grace) =
                    if allow_osc7577_exec && let Some(ref res) = persisted.resume {
                        (
                            res.cwd.clone().or_else(|| persisted.cwd.clone()),
                            persisted.cwd.clone(),
                            Some(res.argv.clone()),
                            Some(res.clone()),
                        )
                    } else {
                        (persisted.cwd.clone(), None, None, None)
                    };

                let wid_str = persisted.window_id.0.clone();
                let cols = persisted.cols;
                let rows = persisted.rows;
                let labels = persisted.labels.clone();

                let spawned = tokio::task::spawn_blocking(move || {
                    spawn_pty_window_with_opts(SpawnPtyOptions {
                        window_id_str: wid_str,
                        cols,
                        rows,
                        cwd: primary_cwd,
                        secondary_cwd,
                        ancestor_cwd_fallback: true,
                        command: None,
                        resume_argv,
                        labels,
                        local_sock_path: sock,
                        browser_helper: helper,
                        skip_git_detect: true,
                    })
                })
                .await
                .ok()
                .and_then(|r| match r {
                    Ok(s) => Some(s),
                    Err(e) => {
                        warn!(
                            window_id = %persisted.window_id,
                            "failed cold-restoring window: {e}"
                        );
                        None
                    }
                })?;

                Some((order_idx, persisted, spawned, resume_for_grace))
            });
        }

        let mut ready = Vec::new();
        while let Some(res) = join_set.join_next().await {
            if let Ok(Some(item)) = res {
                ready.push(item);
            }
        }
        ready.sort_by_key(|(idx, _, _, _)| *idx);

        let mut restored = 0usize;
        let now_ts = Utc::now().timestamp();
        for (_, persisted, spawned, resume_for_grace) in ready {
            let epoch = next_cold_restore_epoch(persisted.epoch);
            let title = if persisted.title.trim().is_empty() {
                spawned.initial_title
            } else {
                persisted.title
            };
            let created_at = if persisted.created_at > 0 {
                persisted.created_at
            } else {
                now_ts
            };
            let last_activity_at = if persisted.last_activity_at > 0 {
                persisted.last_activity_at
            } else {
                now_ts
            };

            let info = WindowInfo {
                window_id: persisted.window_id.clone(),
                node_id: self.node_id.clone(),
                title,
                cwd: spawned.cwd_str,
                foreground_process: None,
                size: TerminalSize {
                    cols: spawned.cols,
                    rows: spawned.rows,
                },
                active_controller: None,
                agent: AgentInfo::default(),
                progress: None,
                last_command_exit_code: None,
                exited: false,
                exit_code: None,
                created_at,
                last_activity_at,
                labels: spawned.labels,
            };

            let term = DualTrackTerminal::new_with_epoch(
                spawned.cols,
                spawned.rows,
                epoch,
                DEFAULT_RING_CAPACITY,
            );
            let agent = AgentDetector::new();
            let resume_tracker = match (spawned.used_resume_command, resume_for_grace) {
                (true, Some(res)) => ResumeTracker::with_restored_grace(res, RESTORED_RESUME_GRACE),
                _ => ResumeTracker::new(),
            };

            if let Err(e) = self
                .spawn_actor_for_fd(
                    persisted.window_id.clone(),
                    spawned.owned_fd,
                    spawned.child_pid,
                    term,
                    agent,
                    Some(spawned.osc7577_token),
                    resume_tracker,
                    false,
                    info,
                    true,
                    false,
                )
                .await
            {
                if let Some(pid) = spawned.child_pid {
                    if pid > 1 {
                        unsafe {
                            libc::kill(-(pid as libc::pid_t), libc::SIGHUP);
                        }
                    }
                    crate::upgrade::register_orphan_pid(pid);
                }
                warn!(
                    window_id = %persisted.window_id,
                    "failed starting actor for cold-restored window: {e}"
                );
                continue;
            }
            info!(
                "cold-restored window {} (epoch={}, resume_cmd={})",
                persisted.window_id, epoch, spawned.used_resume_command
            );
            restored += 1;
        }
        restored
    }

    /// Freezes every live window atomically and prepares its PTY FD + state for `execve` handoff.
    /// If ANY live window fails to freeze (or times out), closes any already-duped handoff FDs,
    /// cleans up already-exited window handles from `self.windows`, and aborts the upgrade cleanly!
    pub async fn freeze_all_for_upgrade(&self) -> Result<Vec<HandoffWindow>> {
        let entries: Vec<(WindowId, mpsc::Sender<WindowCommand>)> = {
            let map = self.windows.read().await;
            map.iter()
                .map(|(id, h)| (id.clone(), h.tx.clone()))
                .collect()
        };
        let mut handoffs = Vec::with_capacity(entries.len());
        let mut frozen_ids = Vec::with_capacity(entries.len());
        for (wid, tx) in entries {
            let (reply_tx, reply_rx) = oneshot::channel();
            if tx
                .send(WindowCommand::FreezeForUpgrade { reply: reply_tx })
                .await
                .is_err()
            {
                // Window closed concurrently right before freeze; safe to skip.
                continue;
            }
            match tokio::time::timeout(FREEZE_WINDOW_TIMEOUT, reply_rx).await {
                Ok(Ok(Ok(hw))) => {
                    frozen_ids.push(wid);
                    handoffs.push(hw);
                }
                Ok(Ok(Err(e))) => {
                    self.abort_partial_freeze(handoffs, frozen_ids).await;
                    return Err(anyhow!("failed to freeze window {wid} for upgrade: {e}"));
                }
                Ok(Err(_)) => {
                    // Actor exited concurrently.
                }
                Err(_) => {
                    self.abort_partial_freeze(handoffs, frozen_ids).await;
                    return Err(anyhow!(
                        "timed out waiting to freeze window {wid} for upgrade"
                    ));
                }
            }
        }
        Ok(handoffs)
    }

    async fn abort_partial_freeze(&self, handoffs: Vec<HandoffWindow>, frozen_ids: Vec<WindowId>) {
        for hw in handoffs {
            if hw.pty_fd >= 3 {
                unsafe { libc::close(hw.pty_fd) };
            }
        }
        if !frozen_ids.is_empty() {
            let mut map = self.windows.write().await;
            for wid in &frozen_ids {
                map.remove(wid);
            }
        }
        for wid in frozen_ids {
            let _ = self
                .events_tx
                .send(HostEvent::WindowRemoved { window_id: wid });
        }
    }

    /// Restores live windows whose PTY master FDs survived an in-place `execve` hot upgrade.
    /// Validates and deduplicates all inherited FDs before adopting ownership; if an error occurs
    /// mid-loop, any not-yet-spawned inherited FDs are intentionally leaked (not closed) so
    /// emergency `try_rollback_exec` still inherits them intact!
    pub async fn restore_handoff_windows(&self, handoffs: Vec<HandoffWindow>) -> Result<usize> {
        let adopted_fds = adopt_inherited_pty_fds(&handoffs);
        let mut iter = handoffs.into_iter().zip(adopted_fds);
        let mut restored = 0usize;
        while let Some((hw, fd_res)) = iter.next() {
            let owned_fd = match fd_res {
                Ok(fd) => fd,
                Err(e) => {
                    warn!(
                        "skipping unrecoverable window {} after upgrade: {e}",
                        hw.window_id
                    );
                    continue;
                }
            };
            let mut labels = hw.labels;
            let saved_title = labels.get(LABEL_AGENT_TITLE).cloned();
            let mut agent = AgentDetector::new();
            agent.restore_from_handoff(
                hw.agent.clone(),
                saved_title,
                hw.foreground_process.as_deref(),
                hw.agent_handoff,
                &hw.ring_bytes,
            );
            sync_opt_label(&mut labels, LABEL_AGENT_TITLE, agent.title());
            if let Some(ref cwd) = hw.cwd {
                let cwd_clone = cwd.clone();
                let branch = tokio::task::spawn_blocking(move || detect_git_branch(&cwd_clone))
                    .await
                    .ok()
                    .flatten();
                sync_opt_label(&mut labels, LABEL_GIT_BRANCH, branch.as_deref());
            }
            let term = DualTrackTerminal::from_handoff(
                hw.cols,
                hw.rows,
                hw.epoch,
                hw.seq,
                hw.resize_gen,
                &hw.snapshot_vt,
                hw.ring_start_seq,
                hw.ring_bytes,
                DEFAULT_RING_CAPACITY,
            );

            let has_osc7_cwd = term.cwd().is_some();
            let resume_tracker = hw
                .resume_handoff
                .map(|rh| ResumeTracker::from_handoff(rh, Instant::now()))
                .unwrap_or_default();

            let info = WindowInfo {
                window_id: hw.window_id.clone(),
                node_id: self.node_id.clone(),
                title: hw.title,
                cwd: hw.cwd,
                foreground_process: hw.foreground_process,
                size: TerminalSize {
                    cols: term.cols(),
                    rows: term.rows(),
                },
                active_controller: hw.active_controller,
                agent: agent.info().clone(),
                progress: term.progress(),
                last_command_exit_code: None,
                exited: false,
                exit_code: None,
                created_at: hw.created_at,
                last_activity_at: hw.last_activity_at,
                labels,
            };

            if let Err(e) = self
                .spawn_actor_for_fd(
                    hw.window_id.clone(),
                    owned_fd,
                    hw.child_pid,
                    term,
                    agent,
                    hw.osc7577_token,
                    resume_tracker,
                    has_osc7_cwd,
                    info,
                    false,
                    false,
                )
                .await
            {
                // Preserve any remaining inherited FDs for emergency `try_rollback_exec`!
                for (_, rem_fd) in iter {
                    if let Ok(fd) = rem_fd {
                        use std::os::fd::IntoRawFd;
                        let _ = fd.into_raw_fd();
                    }
                }
                return Err(e);
            }
            info!("restored live window {} after hot upgrade", hw.window_id);
            restored += 1;
        }
        Ok(restored)
    }

    pub async fn create_window(
        &self,
        cols: u16,
        rows: u16,
        cwd: Option<String>,
        command: Option<Vec<String>>,
        labels: BTreeMap<String, String>,
    ) -> Result<WindowInfo, ProtoError> {
        if self.windows.read().await.len() >= MAX_WINDOWS {
            return Err(ProtoError::InvalidArgument(format!(
                "maximum active windows ({MAX_WINDOWS}) reached"
            )));
        }

        let window_id = WindowId::new();
        let wid_str = window_id.0.clone();
        let sock_path = self.local_sock_path.clone();
        let helper = self.browser_helper.clone();

        let spawned = tokio::task::spawn_blocking(move || {
            spawn_pty_window_sync(wid_str, cols, rows, cwd, command, labels, sock_path, helper)
        })
        .await
        .map_err(|e| ProtoError::Internal(format!("spawn window task panicked: {e}")))??;

        let now = Utc::now().timestamp();
        let initial_info = WindowInfo {
            window_id: window_id.clone(),
            node_id: self.node_id.clone(),
            title: spawned.initial_title,
            cwd: spawned.cwd_str,
            foreground_process: None,
            size: TerminalSize {
                cols: spawned.cols,
                rows: spawned.rows,
            },
            active_controller: None,
            agent: AgentInfo::default(),
            progress: None,
            last_command_exit_code: None,
            exited: false,
            exit_code: None,
            created_at: now,
            last_activity_at: now,
            labels: spawned.labels,
        };

        let term = DualTrackTerminal::new(spawned.cols, spawned.rows, DEFAULT_RING_CAPACITY);
        let agent = AgentDetector::new();

        if let Err(e) = self
            .spawn_actor_for_fd(
                window_id.clone(),
                spawned.owned_fd,
                spawned.child_pid,
                term,
                agent,
                Some(spawned.osc7577_token),
                ResumeTracker::new(),
                false,
                initial_info.clone(),
                true,
                true,
            )
            .await
        {
            if let Some(pid) = spawned.child_pid {
                if pid > 1 {
                    unsafe {
                        libc::kill(-(pid as libc::pid_t), libc::SIGHUP);
                    }
                }
                crate::upgrade::register_orphan_pid(pid);
            }
            return Err(ProtoError::Internal(e.to_string()));
        }

        if let Some(ref store) = self.session_store {
            store.mark_dirty();
        }
        info!(
            "created persistent window {} (pid={:?})",
            window_id, spawned.child_pid
        );
        Ok(initial_info)
    }

    #[allow(clippy::too_many_arguments)]
    async fn spawn_actor_for_fd(
        &self,
        window_id: WindowId,
        owned_fd: OwnedFd,
        child_pid: Option<u32>,
        term: DualTrackTerminal,
        agent: AgentDetector,
        osc7577_token: Option<String>,
        resume_tracker: ResumeTracker,
        has_osc7_cwd_initial: bool,
        initial_info: WindowInfo,
        enforce_quota: bool,
        emit_upserted: bool,
    ) -> Result<()> {
        // SAFETY: `owned_fd` exclusively owns the underlying PTY master file descriptor
        // (Tokio 1.50+ deprecated `AsyncFd::with_interest` in favor of `register_with_interest`).
        let async_fd = unsafe {
            AsyncFd::register_with_interest(owned_fd, Interest::READABLE | Interest::WRITABLE)?
        };
        let info_shared = Arc::new(RwLock::new(initial_info.clone()));
        let has_osc7_cwd = Arc::new(AtomicBool::new(has_osc7_cwd_initial));
        let mut init_meta = WindowPersistMeta::new(term.epoch());
        init_meta.live_resume = resume_tracker.live_resume();
        init_meta.grace_resume = resume_tracker.grace_pair();
        let persist_meta = Arc::new(SyncRwLock::new(init_meta));
        let (cmd_tx, cmd_rx) = mpsc::channel::<WindowCommand>(256);

        // Insert into `self.windows` (atomically enforcing `MAX_WINDOWS`) and emit initial
        // `WindowUpserted` BEFORE spawning the actor so short-lived commands exiting immediately
        // can NEVER run `windows.remove` / `WindowRemoved` before insertion!
        {
            let mut map = self.windows.write().await;
            if enforce_quota && map.len() >= MAX_WINDOWS {
                return Err(anyhow!("maximum active windows ({MAX_WINDOWS}) reached"));
            }
            map.insert(
                window_id.clone(),
                WindowHandle {
                    tx: cmd_tx,
                    info: info_shared.clone(),
                    child_pid,
                    has_osc7_cwd: has_osc7_cwd.clone(),
                    persist_meta: persist_meta.clone(),
                },
            );
        }
        if emit_upserted {
            let _ = self.events_tx.send(HostEvent::WindowUpserted(initial_info));
        }

        let windows_map = self.windows.clone();
        let events_tx = self.events_tx.clone();
        let session_store = self.session_store.clone();
        let shutdown_cancel = self.window_shutdown_cancel.child_token();
        tokio::spawn(async move {
            run_window_actor(
                window_id,
                async_fd,
                child_pid,
                term,
                agent,
                osc7577_token,
                resume_tracker,
                persist_meta,
                has_osc7_cwd,
                session_store,
                shutdown_cancel,
                cmd_rx,
                info_shared,
                events_tx,
                windows_map,
            )
            .await;
        });
        Ok(())
    }

    pub async fn report_agent(
        &self,
        window_id: &WindowId,
        status: AgentStatus,
        agent_name: Option<String>,
        summary: Option<String>,
    ) -> Result<(), ProtoError> {
        let tx = self.get_window_tx(window_id).await?;
        tx.send(WindowCommand::ReportAgent {
            status,
            agent_name,
            summary,
        })
        .await
        .map_err(|_| ProtoError::NotFound(window_id.0.clone()))
    }

    pub async fn open_url(&self, window_id: &WindowId, url: String) -> Result<(), ProtoError> {
        let valid_url = validate_external_http_url(&url)?;
        let tx = self.get_window_tx(window_id).await?;
        let (reply_tx, reply_rx) = oneshot::channel();
        tx.send(WindowCommand::OpenUrl {
            url: valid_url,
            reply: reply_tx,
        })
        .await
        .map_err(|_| ProtoError::NotFound(window_id.0.clone()))?;
        reply_rx
            .await
            .map_err(|_| ProtoError::Internal("window actor closed".into()))?
    }

    pub(crate) async fn get_window_tx(
        &self,
        window_id: &WindowId,
    ) -> Result<mpsc::Sender<WindowCommand>, ProtoError> {
        let map = self.windows.read().await;
        map.get(window_id)
            .map(|h| h.tx.clone())
            .ok_or_else(|| ProtoError::NotFound(format!("window {}", window_id)))
    }

    pub async fn detach_client_session(&self, _client_id: &NodeId, sub_id: u64) {
        if let Some(cancel) = self.event_subs.lock().remove(&sub_id) {
            cancel.cancel();
        }
        if let Some(cancel) = self.agent_event_subs.lock().remove(&sub_id) {
            cancel.cancel();
        }
        self.rpc_pending_sems.lock().remove(&sub_id);
        self.rpc_exec_sems.lock().remove(&sub_id);

        let txs: Vec<mpsc::Sender<WindowCommand>> = {
            let map = self.windows.read().await;
            map.values().map(|h| h.tx.clone()).collect()
        };
        for tx in txs {
            let _ = tx.send(WindowCommand::Detach { sub_id }).await;
        }

        let agent_txs: Vec<mpsc::Sender<AgentSessionCommand>> = {
            let map = self.agent_sessions.read().await;
            map.values().map(|h| h.tx.clone()).collect()
        };
        for tx in agent_txs {
            let _ = tx.send(AgentSessionCommand::Detach { sub_id }).await;
        }

        self.transfers.detach_session(sub_id);
        if let Some(ctrl) = self.upgrade_ctrl.read().await.clone() {
            ctrl.cleanup_session_staged_uploads(sub_id);
        }
    }
}

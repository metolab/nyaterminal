pub mod pty_spawn;
pub mod rpc;
pub mod transfers;
pub mod window_actor;

pub use pty_spawn::ensure_browser_helper;

use crate::agent::{AgentDetector, detect_git_branch};
use crate::self_update::UpgradeController;
use crate::terminal::{DEFAULT_RING_CAPACITY, DualTrackTerminal};
use crate::upgrade::{HandoffWindow, adopt_inherited_pty_fds};
use anyhow::{Result, anyhow};
use chrono::Utc;
use nyaterminal_proto::{
    AgentInfo, AgentStatus, AppMessage, HostEvent, LABEL_AGENT_TITLE, LABEL_GIT_BRANCH, LabelPatch,
    LaneId, NodeId, ProtoError, TerminalSize, WindowId, WindowInfo, validate_external_http_url,
};
use parking_lot::Mutex as SyncMutex;
use pty_spawn::spawn_pty_window_sync;
use std::collections::{BTreeMap, HashMap};
use std::os::fd::OwnedFd;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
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
}

/// Manages all persistent PTY windows, file transfers, hot upgrades, and event subscribers.
#[derive(Clone)]
pub struct HostManager {
    node_id: NodeId,
    local_sock_path: PathBuf,
    browser_helper: Option<PathBuf>,
    windows: Arc<RwLock<HashMap<WindowId, WindowHandle>>>,
    events_tx: broadcast::Sender<HostEvent>,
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
        Self {
            node_id,
            local_sock_path,
            browser_helper: None,
            windows: Arc::new(RwLock::new(HashMap::new())),
            events_tx,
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
                },
            );
        }
        if emit_upserted {
            let _ = self.events_tx.send(HostEvent::WindowUpserted(initial_info));
        }

        let windows_map = self.windows.clone();
        let events_tx = self.events_tx.clone();
        tokio::spawn(async move {
            run_window_actor(
                window_id,
                async_fd,
                child_pid,
                term,
                agent,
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
        self.rpc_pending_sems.lock().remove(&sub_id);
        self.rpc_exec_sems.lock().remove(&sub_id);

        let txs: Vec<mpsc::Sender<WindowCommand>> = {
            let map = self.windows.read().await;
            map.values().map(|h| h.tx.clone()).collect()
        };
        for tx in txs {
            let _ = tx.send(WindowCommand::Detach { sub_id }).await;
        }

        self.transfers.detach_session(sub_id);
        if let Some(ctrl) = self.upgrade_ctrl.read().await.clone() {
            ctrl.cleanup_session_staged_uploads(sub_id);
        }
    }
}

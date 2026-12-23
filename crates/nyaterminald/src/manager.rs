use crate::agent::{
    detect_git_branch, inspect_foreground_process, is_interactive_shell, AgentDetector,
};
use crate::files::{list_dir, read_file_range, UploadStore};
use crate::osc::{
    format_osc7501_probe_reply, is_genuine_user_input, strip_client_osc7501_replies,
    ColorQueryCache, OscEvent, ShellMarker,
};
use crate::self_update::UpgradeController;
use crate::terminal::{DualTrackTerminal, DEFAULT_RING_CAPACITY};
use crate::upgrade::{
    adopt_inherited_pty_fd, dup_cloexec_nonblock, dup_for_exec_handoff, reap_any_zombies,
    resize_pty_fd, try_reap_child, HandoffWindow,
};
use anyhow::Result;
use chrono::Utc;
use nyaterminal_proto::{
    current_arch, current_os_name, is_runtime_label, validate_external_http_url, AgentInfo,
    AgentStatus, AppMessage, AutoUpgradePolicy, ConflictPolicy, HostEvent, HostRuntimeInfo,
    LabelPatch, LaneId, NodeId, ProtoError, RpcOp, RpcValue, TerminalSize, UpdateChannel,
    UpdateSource, WindowId, WindowInfo, ENV_LOCAL_SOCK, ENV_WINDOW_ID, LABEL_AGENT_TITLE,
    LABEL_GIT_BRANCH, PROTOCOL_VERSION,
};
use portable_pty::{native_pty_system, CommandBuilder, PtySize};
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::os::fd::{AsRawFd, OwnedFd};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use tokio::io::unix::AsyncFd;
use tokio::io::Interest;
use tokio::sync::{broadcast, mpsc, oneshot, Mutex, RwLock};
use tracing::{debug, info, warn};

const INITIAL_SUBSCRIBER_CREDITS: u32 = 128;
const STREAM_CHUNK_MAX: usize = 16 * 1024;
const MAX_PTY_INPUT_QUEUE_BYTES: usize = 2 * 1024 * 1024;
/// Debounce window for OSC 0/2 terminal titles so transient shell `preexec` commands (`ls`, `pwd`,
/// `cat`, `git status`, `cd`) never flash in the sidebar before `precmd` restores the prompt title.
const TITLE_SETTLE_DELAY: std::time::Duration = std::time::Duration::from_millis(500);

pub type ClientSink = mpsc::Sender<(LaneId, AppMessage)>;

enum WindowCommand {
    Attach {
        client_id: NodeId,
        sub_id: u64,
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
        reply: oneshot::Sender<WindowInfo>,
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
    /// Atomically stops PTY reads, snapshots VT + ring buffer, and dups PTY master FD without CLOEXEC.
    FreezeForUpgrade {
        reply: oneshot::Sender<Result<HandoffWindow>>,
    },
    Close,
}

struct Subscriber {
    sink: ClientSink,
    cols: u16,
    rows: u16,
    credits: u32,
    sent_seq: u64,
}

struct WindowHandle {
    tx: mpsc::Sender<WindowCommand>,
    info: Arc<RwLock<WindowInfo>>,
}

/// Manages all persistent PTY windows, file transfers, hot upgrades, and event subscribers.
#[derive(Clone)]
pub struct HostManager {
    node_id: NodeId,
    local_sock_path: PathBuf,
    browser_helper: Option<PathBuf>,
    windows: Arc<RwLock<HashMap<WindowId, WindowHandle>>>,
    events_tx: broadcast::Sender<HostEvent>,
    /// Per-session upload stores (`sub_id -> Arc<Mutex<UploadStore>>`) so disk I/O does not block
    /// other sessions and disconnecting one session never wipes another session's active uploads.
    uploads: Arc<Mutex<HashMap<u64, Arc<Mutex<UploadStore>>>>>,
    /// Active download cancellation flags keyed by `(sub_id, transfer_id)`.
    downloads: Arc<Mutex<HashMap<(u64, u64), Arc<AtomicBool>>>>,
    next_sub_id: Arc<std::sync::atomic::AtomicU64>,
    upgrade_ctrl: Arc<RwLock<Option<UpgradeController>>>,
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
            uploads: Arc::new(Mutex::new(HashMap::new())),
            downloads: Arc::new(Mutex::new(HashMap::new())),
            next_sub_id: Arc::new(std::sync::atomic::AtomicU64::new(1)),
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
        self.next_sub_id
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed)
    }

    pub fn subscribe_events(&self) -> broadcast::Receiver<HostEvent> {
        self.events_tx.subscribe()
    }

    pub async fn window_count(&self) -> usize {
        self.windows.read().await.len()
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

    /// Freezes every live window atomically and prepares its PTY FD + state for `execv` handoff.
    pub async fn freeze_all_for_upgrade(&self) -> Result<Vec<HandoffWindow>> {
        let txs: Vec<mpsc::Sender<WindowCommand>> = {
            let map = self.windows.read().await;
            map.values().map(|h| h.tx.clone()).collect()
        };
        let mut handoffs = Vec::with_capacity(txs.len());
        for tx in txs {
            let (reply_tx, reply_rx) = oneshot::channel();
            if tx
                .send(WindowCommand::FreezeForUpgrade { reply: reply_tx })
                .await
                .is_ok()
            {
                if let Ok(Ok(hw)) = reply_rx.await {
                    handoffs.push(hw);
                }
            }
        }
        Ok(handoffs)
    }

    /// Restores live windows whose PTY master FDs survived an in-place `execv` hot upgrade.
    pub async fn restore_handoff_windows(&self, handoffs: Vec<HandoffWindow>) -> Result<usize> {
        let mut restored = 0usize;
        for hw in handoffs {
            let owned_fd = match adopt_inherited_pty_fd(hw.pty_fd) {
                Ok(fd) => fd,
                Err(e) => {
                    warn!("skipping unrecoverable window {} after upgrade: {e}", hw.window_id);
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
                sync_opt_label(
                    &mut labels,
                    LABEL_GIT_BRANCH,
                    detect_git_branch(cwd).as_deref(),
                );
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
                    cols: hw.cols,
                    rows: hw.rows,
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

            self.spawn_actor_for_fd(hw.window_id.clone(), owned_fd, hw.child_pid, term, agent, info)
                .await?;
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
        let cols = cols.max(10);
        let rows = rows.max(4);
        let window_id = WindowId::new();

        let pty_system = native_pty_system();
        let pair = pty_system
            .openpty(PtySize {
                rows,
                cols,
                pixel_width: 0,
                pixel_height: 0,
            })
            .map_err(|e| ProtoError::Internal(format!("openpty failed: {e}")))?;

        let raw_master_fd = pair
            .master
            .as_raw_fd()
            .ok_or_else(|| ProtoError::Internal("pty master missing raw fd".into()))?;
        enable_pty_utf8(raw_master_fd);

        let passwd = lookup_current_passwd();
        let default_shell = resolve_default_shell(&passwd);

        let mut cmd = if let Some(args) = command.filter(|a| !a.is_empty()) {
            let mut c = CommandBuilder::new(&args[0]);
            for arg in &args[1..] {
                c.arg(arg);
            }
            c
        } else {
            let mut c = CommandBuilder::new(&default_shell);
            apply_login_shell_arg(&mut c, &default_shell);
            c
        };

        let fallback_home = resolve_home_dir(&passwd);
        let resolved_cwd = cwd
            .as_deref()
            .map(crate::files::expand_path)
            .filter(|p| p.is_dir())
            .or_else(|| fallback_home.clone().filter(|p| p.is_dir()))
            .or_else(|| Some(PathBuf::from("/")));
        if let Some(dir) = &resolved_cwd {
            cmd.cwd(dir);
        }

        configure_pty_env(
            &mut cmd,
            &default_shell,
            &passwd,
            resolved_cwd.as_deref(),
            window_id.as_str(),
            self.local_sock_path.to_string_lossy().as_ref(),
            self.browser_helper.as_deref(),
        );

        let child = pair
            .slave
            .spawn_command(cmd)
            .map_err(|e| ProtoError::Internal(format!("spawn shell failed: {e}")))?;
        let child_pid = child.process_id();
        drop(pair.slave);

        // Take our own clean OwnedFd (CLOEXEC + NONBLOCK) without calling take_writer()
        // so dropping portable-pty's master never injects accidental Ctrl-D EOF.
        let owned_fd = dup_cloexec_nonblock(raw_master_fd)
            .map_err(|e| ProtoError::Internal(format!("dup pty master failed: {e}")))?;
        drop(pair.master);
        // Intentionally drop `child` handle without killing; we reap via waitpid(WNOHANG) cleanly.
        drop(child);

        let now = Utc::now().timestamp();
        let mut labels = labels;
        labels.retain(|k, _| !is_runtime_label(k));
        let cwd_str = resolved_cwd.as_ref().map(|p| p.to_string_lossy().to_string());
        if let Some(ref cwd) = cwd_str {
            sync_opt_label(
                &mut labels,
                LABEL_GIT_BRANCH,
                detect_git_branch(cwd).as_deref(),
            );
        }
        let initial_info = WindowInfo {
            window_id: window_id.clone(),
            node_id: self.node_id.clone(),
            title: resolved_cwd
                .as_ref()
                .and_then(|p| p.file_name())
                .map(|s| s.to_string_lossy().to_string())
                .unwrap_or_else(|| "Terminal".into()),
            cwd: cwd_str,
            foreground_process: None,
            size: TerminalSize { cols, rows },
            active_controller: None,
            agent: AgentInfo::default(),
            progress: None,
            last_command_exit_code: None,
            exited: false,
            exit_code: None,
            created_at: now,
            last_activity_at: now,
            labels,
        };

        let term = DualTrackTerminal::new(cols, rows, DEFAULT_RING_CAPACITY);
        let agent = AgentDetector::new();

        self.spawn_actor_for_fd(
            window_id.clone(),
            owned_fd,
            child_pid,
            term,
            agent,
            initial_info.clone(),
        )
        .await
        .map_err(|e| ProtoError::Internal(e.to_string()))?;

        let _ = self
            .events_tx
            .send(HostEvent::WindowUpserted(initial_info.clone()));
        info!("created persistent window {} (pid={:?})", window_id, child_pid);
        Ok(initial_info)
    }

    async fn spawn_actor_for_fd(
        &self,
        window_id: WindowId,
        owned_fd: OwnedFd,
        child_pid: Option<u32>,
        term: DualTrackTerminal,
        agent: AgentDetector,
        initial_info: WindowInfo,
    ) -> Result<()> {
        // SAFETY: `owned_fd` exclusively owns the underlying PTY master file descriptor.
        let async_fd = unsafe {
            AsyncFd::register_with_interest(owned_fd, Interest::READABLE | Interest::WRITABLE)?
        };
        let info_shared = Arc::new(RwLock::new(initial_info));
        let (cmd_tx, cmd_rx) = mpsc::channel::<WindowCommand>(256);

        let windows_map = self.windows.clone();
        let events_tx = self.events_tx.clone();
        let wid_actor = window_id.clone();
        let info_actor = info_shared.clone();
        tokio::spawn(async move {
            run_window_actor(
                wid_actor,
                async_fd,
                child_pid,
                term,
                agent,
                cmd_rx,
                info_actor,
                events_tx,
                windows_map,
            )
            .await;
        });

        let mut map = self.windows.write().await;
        map.insert(
            window_id,
            WindowHandle {
                tx: cmd_tx,
                info: info_shared,
            },
        );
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

    async fn get_window_tx(
        &self,
        window_id: &WindowId,
    ) -> Result<mpsc::Sender<WindowCommand>, ProtoError> {
        let map = self.windows.read().await;
        map.get(window_id)
            .map(|h| h.tx.clone())
            .ok_or_else(|| ProtoError::NotFound(format!("window {}", window_id)))
    }

    pub async fn detach_client_session(&self, _client_id: &NodeId, sub_id: u64) {
        let txs: Vec<mpsc::Sender<WindowCommand>> = {
            let map = self.windows.read().await;
            map.values().map(|h| h.tx.clone()).collect()
        };
        for tx in txs {
            let _ = tx.send(WindowCommand::Detach { sub_id }).await;
        }
        // Dropping the per-session UploadStore automatically cleans up any unfinished `.part` files!
        {
            let mut ups = self.uploads.lock().await;
            ups.remove(&sub_id);
        }
        // Cancel all active downloads belonging to this disconnected session.
        {
            let mut dls = self.downloads.lock().await;
            dls.retain(|&(sid, _), flag| {
                if sid == sub_id {
                    flag.store(true, Ordering::Release);
                    false
                } else {
                    true
                }
            });
        }
    }

    async fn session_upload_store(&self, sub_id: u64) -> Arc<Mutex<UploadStore>> {
        let mut ups = self.uploads.lock().await;
        ups.entry(sub_id)
            .or_insert_with(|| Arc::new(Mutex::new(UploadStore::default())))
            .clone()
    }

    pub async fn handle_app_message(
        &self,
        client_id: &NodeId,
        sub_id: u64,
        msg: AppMessage,
        sink: ClientSink,
    ) {
        match msg {
            AppMessage::RpcRequest { req_id, op } => {
                let res = self.handle_rpc(sub_id, op, sink.clone()).await;
                let _ = sink
                    .send((
                        LaneId::CONTROL,
                        AppMessage::RpcResponse {
                            req_id,
                            result: res,
                        },
                    ))
                    .await;
            }
            AppMessage::TerminalAttach {
                window_id,
                cols,
                rows,
                last_seq,
                resume_epoch,
                take_control,
            } => {
                if let Ok(tx) = self.get_window_tx(&window_id).await {
                    let _ = tx
                        .send(WindowCommand::Attach {
                            client_id: client_id.clone(),
                            sub_id,
                            sink,
                            cols: cols.max(10),
                            rows: rows.max(4),
                            last_seq,
                            resume_epoch,
                            take_control,
                        })
                        .await;
                } else {
                    let _ = sink
                        .send((
                            LaneId::for_window(&window_id),
                            AppMessage::TerminalClosed {
                                window_id,
                                exit_code: None,
                            },
                        ))
                        .await;
                }
            }
            AppMessage::TerminalDetach { window_id } => {
                if let Ok(tx) = self.get_window_tx(&window_id).await {
                    let _ = tx.send(WindowCommand::Detach { sub_id }).await;
                }
            }
            AppMessage::TerminalInput { window_id, data } => {
                if let Ok(tx) = self.get_window_tx(&window_id).await {
                    let _ = tx
                        .send(WindowCommand::Input {
                            client_id: client_id.clone(),
                            sub_id,
                            data,
                        })
                        .await;
                }
            }
            AppMessage::TerminalResize {
                window_id,
                cols,
                rows,
                take_control,
            } => {
                if let Ok(tx) = self.get_window_tx(&window_id).await {
                    let _ = tx
                        .send(WindowCommand::Resize {
                            client_id: client_id.clone(),
                            sub_id,
                            cols: cols.max(10),
                            rows: rows.max(4),
                            take_control,
                        })
                        .await;
                }
            }
            AppMessage::TerminalCredit { window_id, credits } => {
                if let Ok(tx) = self.get_window_tx(&window_id).await {
                    let _ = tx.send(WindowCommand::Credit { sub_id, credits }).await;
                }
            }
            AppMessage::FileChunk {
                transfer_id,
                offset,
                data,
                ..
            } => {
                let store = self.session_upload_store(sub_id).await;
                let res = store.lock().await.write_chunk(transfer_id, offset, &data).await;
                if let Err(e) = res {
                    let _ = sink
                        .send((
                            LaneId::for_transfer(transfer_id),
                            AppMessage::FileAbort {
                                transfer_id,
                                reason: e.to_string(),
                            },
                        ))
                        .await;
                }
            }
            AppMessage::FileAbort { transfer_id, .. } => {
                let store = self.session_upload_store(sub_id).await;
                store.lock().await.cancel(transfer_id).await;
                if let Some(flag) = self.downloads.lock().await.remove(&(sub_id, transfer_id)) {
                    flag.store(true, Ordering::Release);
                }
            }
            _ => {}
        }
    }

    async fn handle_rpc(
        &self,
        sub_id: u64,
        op: RpcOp,
        sink: ClientSink,
    ) -> Result<RpcValue, ProtoError> {
        match op {
            RpcOp::Ping => Ok(RpcValue::Pong),
            RpcOp::ListWindows => Ok(RpcValue::Windows(self.list_windows().await)),
            RpcOp::CreateWindow {
                cols,
                rows,
                cwd,
                command,
                labels,
            } => {
                let info = self.create_window(cols, rows, cwd, command, labels).await?;
                Ok(RpcValue::Window(info))
            }
            RpcOp::CloseWindow { window_id } => {
                let tx = self.get_window_tx(&window_id).await?;
                let _ = tx.send(WindowCommand::Close).await;
                Ok(RpcValue::Ok)
            }
            RpcOp::PatchWindowLabels { window_id, patch } => {
                let tx = self.get_window_tx(&window_id).await?;
                let (reply_tx, reply_rx) = oneshot::channel();
                tx.send(WindowCommand::PatchLabels {
                    patch,
                    reply: reply_tx,
                })
                .await
                .map_err(|_| ProtoError::NotFound(window_id.0.clone()))?;
                let info = reply_rx
                    .await
                    .map_err(|_| ProtoError::Internal("window actor closed".into()))?;
                Ok(RpcValue::Window(info))
            }
            RpcOp::AcknowledgeAgent { window_id } => {
                let tx = self.get_window_tx(&window_id).await?;
                let _ = tx.send(WindowCommand::AcknowledgeAgent).await;
                Ok(RpcValue::Ok)
            }
            RpcOp::ReadHistory {
                window_id,
                before_line,
                max_lines,
            } => {
                let tx = self.get_window_tx(&window_id).await?;
                let (reply_tx, reply_rx) = oneshot::channel();
                tx.send(WindowCommand::ReadHistory {
                    before_line,
                    max_lines,
                    reply: reply_tx,
                })
                .await
                .map_err(|_| ProtoError::NotFound(window_id.0.clone()))?;
                let (lines, total_lines) = reply_rx
                    .await
                    .map_err(|_| ProtoError::Internal("window actor closed".into()))?;
                Ok(RpcValue::History { lines, total_lines })
            }
            RpcOp::ListDir { path } => Ok(RpcValue::Dir(list_dir(&path).await?)),
            RpcOp::ReadFileRange {
                path,
                offset,
                length,
            } => Ok(RpcValue::FileData(
                read_file_range(&path, offset, length).await?,
            )),
            RpcOp::StartUpload {
                transfer_id,
                path,
                policy,
                ..
            } => {
                let store = self.session_upload_store(sub_id).await;
                store.lock().await.start(transfer_id, &path, policy).await?;
                Ok(RpcValue::Ok)
            }
            RpcOp::FinishUpload { transfer_id } => {
                let store = self.session_upload_store(sub_id).await;
                let res = store.lock().await.finish(transfer_id).await?;
                Ok(RpcValue::Upload(res))
            }
            RpcOp::StartDownload {
                transfer_id,
                path,
                offset,
            } => {
                let expanded = crate::files::expand_path(&path);
                let meta = tokio::fs::metadata(&expanded)
                    .await
                    .map_err(|e| ProtoError::NotFound(format!("{}: {e}", expanded.display())))?;
                if !meta.is_file() {
                    return Err(ProtoError::InvalidArgument(format!(
                        "'{}' is not a regular file",
                        expanded.display()
                    )));
                }
                let total_size = meta.len();
                let lane = LaneId::for_transfer(transfer_id);
                let cancel_flag = Arc::new(AtomicBool::new(false));
                {
                    self.downloads
                        .lock()
                        .await
                        .insert((sub_id, transfer_id), cancel_flag.clone());
                }
                let downloads_ref = self.downloads.clone();
                tokio::spawn(async move {
                    use tokio::io::{AsyncReadExt, AsyncSeekExt};
                    struct CleanupGuard {
                        map: Arc<Mutex<HashMap<(u64, u64), Arc<AtomicBool>>>>,
                        key: (u64, u64),
                    }
                    impl Drop for CleanupGuard {
                        fn drop(&mut self) {
                            let map = self.map.clone();
                            let key = self.key;
                            tokio::spawn(async move {
                                map.lock().await.remove(&key);
                            });
                        }
                    }
                    let _cleanup = CleanupGuard {
                        map: downloads_ref,
                        key: (sub_id, transfer_id),
                    };

                    let Ok(mut file) = tokio::fs::File::open(&expanded).await else {
                        let _ = sink
                            .send((
                                lane,
                                AppMessage::FileAbort {
                                    transfer_id,
                                    reason: "open failed".into(),
                                },
                            ))
                            .await;
                        return;
                    };
                    if offset > 0 {
                        if let Err(e) = file.seek(std::io::SeekFrom::Start(offset)).await {
                            let _ = sink
                                .send((
                                    lane,
                                    AppMessage::FileAbort {
                                        transfer_id,
                                        reason: format!("seek failed: {e}"),
                                    },
                                ))
                                .await;
                            return;
                        }
                    }
                    let mut pos = offset;
                    let mut buf = vec![0u8; nyaterminal_proto::FILE_CHUNK_SIZE];
                    loop {
                        if cancel_flag.load(Ordering::Acquire) {
                            let _ = sink
                                .send((
                                    lane,
                                    AppMessage::FileAbort {
                                        transfer_id,
                                        reason: "cancelled".into(),
                                    },
                                ))
                                .await;
                            break;
                        }
                        match file.read(&mut buf).await {
                            Ok(0) => {
                                let _ = sink
                                    .send((
                                        lane,
                                        AppMessage::FileChunk {
                                            transfer_id,
                                            offset: pos,
                                            data: Vec::new(),
                                            eof: true,
                                        },
                                    ))
                                    .await;
                                break;
                            }
                            Ok(n) => {
                                let chunk = buf[..n].to_vec();
                                let cur = pos;
                                pos += n as u64;
                                let eof = pos >= total_size;
                                if sink
                                    .send((
                                        lane,
                                        AppMessage::FileChunk {
                                            transfer_id,
                                            offset: cur,
                                            data: chunk,
                                            eof,
                                        },
                                    ))
                                    .await
                                    .is_err()
                                {
                                    break;
                                }
                                if eof {
                                    break;
                                }
                            }
                            Err(e) => {
                                let _ = sink
                                    .send((
                                        lane,
                                        AppMessage::FileAbort {
                                            transfer_id,
                                            reason: e.to_string(),
                                        },
                                    ))
                                    .await;
                                break;
                            }
                        }
                    }
                });
                Ok(RpcValue::DownloadStarted { total_size })
            }
            RpcOp::CancelTransfer { transfer_id } => {
                let store = self.session_upload_store(sub_id).await;
                store.lock().await.cancel(transfer_id).await;
                if let Some(flag) = self.downloads.lock().await.remove(&(sub_id, transfer_id)) {
                    flag.store(true, Ordering::Release);
                }
                Ok(RpcValue::Ok)
            }
            RpcOp::SubscribeEvents => {
                // Subscribe BEFORE taking the initial snapshot so concurrent window creations
                // are never lost in between!
                let mut rx = self.subscribe_events();
                let snapshot = self.list_windows().await;
                let _ = sink
                    .send((
                        LaneId::EVENTS,
                        AppMessage::EventPush(HostEvent::WindowSnapshot { windows: snapshot }),
                    ))
                    .await;
                let mgr_resync = self.clone();
                tokio::spawn(async move {
                    loop {
                        match rx.recv().await {
                            Ok(ev) => {
                                if sink
                                    .send((LaneId::EVENTS, AppMessage::EventPush(ev)))
                                    .await
                                    .is_err()
                                {
                                    break;
                                }
                            }
                            Err(broadcast::error::RecvError::Lagged(_)) => {
                                let snap = mgr_resync.list_windows().await;
                                if sink
                                    .send((
                                        LaneId::EVENTS,
                                        AppMessage::EventPush(HostEvent::WindowSnapshot {
                                            windows: snap,
                                        }),
                                    ))
                                    .await
                                    .is_err()
                                {
                                    break;
                                }
                            }
                            Err(broadcast::error::RecvError::Closed) => break,
                        }
                    }
                });
                Ok(RpcValue::Ok)
            }
            RpcOp::GetHostInfo => {
                if let Some(ctrl) = self.upgrade_ctrl.read().await.clone() {
                    Ok(RpcValue::HostInfo(ctrl.host_info().await))
                } else {
                    let exe_path = crate::upgrade::resolve_stable_exe_path()
                        .unwrap_or_else(|_| PathBuf::from("nyaterminald"));
                    let can_replace = exe_path
                        .parent()
                        .map(crate::upgrade::is_dir_writable)
                        .unwrap_or(false);
                    Ok(RpcValue::HostInfo(HostRuntimeInfo {
                        version: env!("CARGO_PKG_VERSION").to_string(),
                        protocol_version: PROTOCOL_VERSION,
                        os: current_os_name().to_string(),
                        arch: current_arch().to_string(),
                        pid: std::process::id(),
                        generation: 1,
                        exe_path: exe_path.to_string_lossy().to_string(),
                        can_replace_exe: can_replace,
                        managed_versions_dir: String::new(),
                        relay_url: None,
                        auto_upgrade: AutoUpgradePolicy::Off,
                        update_channel: UpdateChannel::Stable,
                        update_source: UpdateSource::Auto,
                        active_upgrade: None,
                    }))
                }
            }
            RpcOp::PrepareUpgradeUpload {
                transfer_id,
                filename,
                total_size,
            } => {
                let ctrl = self
                    .upgrade_ctrl
                    .read()
                    .await
                    .clone()
                    .ok_or_else(|| ProtoError::Internal("upgrade controller unavailable".into()))?;
                let staged_path =
                    ctrl.prepare_staged_upload_path(transfer_id, &filename, total_size)?;
                let staged_str = staged_path.to_string_lossy().to_string();
                let store = self.session_upload_store(sub_id).await;
                store
                    .lock()
                    .await
                    .start(transfer_id, &staged_str, ConflictPolicy::Overwrite)
                    .await?;
                Ok(RpcValue::UpgradeUploadPrepared {
                    staged_path: staged_str,
                })
            }
            RpcOp::StartUpgrade(req) => {
                let ctrl = self
                    .upgrade_ctrl
                    .read()
                    .await
                    .clone()
                    .ok_or_else(|| ProtoError::Internal("upgrade controller unavailable".into()))?;
                let resp = ctrl.start_upgrade(req).await?;
                Ok(RpcValue::UpgradeStarted(resp))
            }
            RpcOp::CancelUpgrade => {
                let ctrl = self
                    .upgrade_ctrl
                    .read()
                    .await
                    .clone()
                    .ok_or_else(|| ProtoError::Internal("upgrade controller unavailable".into()))?;
                ctrl.cancel_upgrade().await?;
                Ok(RpcValue::Ok)
            }
        }
    }
}

/// Strictly serialized single-actor task owning one persistent PTY window (via `AsyncFd`).
/// Because PTY reading lives inside this select loop, `FreezeForUpgrade` stops reads atomically
/// with zero lost or torn bytes!
#[allow(clippy::too_many_arguments)]
async fn run_window_actor(
    window_id: WindowId,
    pty_fd: AsyncFd<OwnedFd>,
    child_pid: Option<u32>,
    mut term: DualTrackTerminal,
    mut agent: AgentDetector,
    mut cmd_rx: mpsc::Receiver<WindowCommand>,
    info_shared: Arc<RwLock<WindowInfo>>,
    events_tx: broadcast::Sender<HostEvent>,
    windows_map: Arc<RwLock<HashMap<WindowId, WindowHandle>>>,
) {
    let lane = LaneId::for_window(&window_id);
    let raw_fd = pty_fd.as_raw_fd();
    let mut subs: HashMap<u64, Subscriber> = HashMap::new();
    let mut active_sub_id: Option<u64> = None;
    let mut last_input_client_id: Option<NodeId> = info_shared.read().await.active_controller.clone();
    let mut poll_interval = tokio::time::interval(std::time::Duration::from_millis(1200));
    let mut flush_retry_interval = tokio::time::interval(std::time::Duration::from_millis(60));
    let mut read_buf = [0u8; 8192];
    let mut input_queue: VecDeque<u8> = VecDeque::new();
    let mut pending_title: Option<(String, tokio::time::Instant)> = None;
    let mut color_cache = ColorQueryCache::new();
    let mut frozen_for_upgrade = false;

    loop {
        let has_pending_input = !input_queue.is_empty();
        let has_pending_title = pending_title.is_some();
        let title_deadline = pending_title
            .as_ref()
            .map(|(_, at)| *at)
            .unwrap_or_else(|| tokio::time::Instant::now() + std::time::Duration::from_secs(3600));
        tokio::select! {
            biased;

            Some(cmd) = cmd_rx.recv() => {
                match cmd {
                    WindowCommand::FreezeForUpgrade { reply } => {
                        // Drain bounded immediately available non-blocking bytes (<= 64 KiB)
                        // so actively flooding PTYs never hang upgrade!
                        let mut drained = 0usize;
                        while drained < 64 * 1024 {
                            let n = unsafe {
                                libc::read(
                                    raw_fd,
                                    read_buf.as_mut_ptr() as *mut libc::c_void,
                                    read_buf.len(),
                                )
                            };
                            if n > 0 {
                                drained += n as usize;
                                let _ = term.process_pty_bytes(&read_buf[..n as usize]);
                            } else if n < 0 {
                                let err = std::io::Error::last_os_error();
                                if err.kind() == std::io::ErrorKind::Interrupted {
                                    continue;
                                }
                                break;
                            } else {
                                break;
                            }
                        }
                        // Async read (never blocking_read() inside Tokio!)
                        let info = info_shared.read().await.clone();
                        let res = dup_for_exec_handoff(raw_fd).map(|handoff_fd| {
                            let ring_start_seq = term.ring_start_seq();
                            let ring_bytes = term.read_ring_from(ring_start_seq).unwrap_or_default();
                            let snapshot_vt = term.build_atomic_snapshot_vt();
                            HandoffWindow {
                                window_id: window_id.clone(),
                                pty_fd: handoff_fd,
                                child_pid,
                                cols: term.cols(),
                                rows: term.rows(),
                                epoch: term.epoch(),
                                seq: term.seq(),
                                resize_gen: term.resize_gen(),
                                title: info.title,
                                cwd: info.cwd,
                                foreground_process: info.foreground_process,
                                active_controller: info.active_controller,
                                agent: agent.info().clone(),
                                agent_handoff: Some(agent.export_handoff_state()),
                                created_at: info.created_at,
                                last_activity_at: info.last_activity_at,
                                labels: info.labels,
                                snapshot_vt,
                                ring_start_seq,
                                ring_bytes,
                            }
                        });
                        frozen_for_upgrade = true;
                        let _ = reply.send(res);
                        break;
                    }

                    WindowCommand::Attach {
                        client_id,
                        sub_id,
                        sink,
                        cols,
                        rows,
                        last_seq,
                        resume_epoch,
                        take_control,
                    } => {
                        let is_virgin_window =
                            active_sub_id.is_none() && last_input_client_id.is_none();
                        let is_returning_owner = last_input_client_id.as_ref().is_some_and(|owner| {
                            if active_sub_id.is_none() {
                                same_client_identity(owner, &client_id)
                            } else {
                                // Exact same client_id reconnecting (e.g. overlapping WSS/Direct
                                // reconnect before stale socket times out) inherits active_sub_id,
                                // while two distinct concurrent sessions on the same host do not steal.
                                owner == &client_id
                            }
                        });
                        let should_latch_owner =
                            take_control || is_virgin_window || is_returning_owner;
                        if should_latch_owner {
                            let prev_controller = last_input_client_id.clone();
                            let prev_cols = term.cols();
                            let prev_rows = term.rows();
                            active_sub_id = Some(sub_id);
                            last_input_client_id = Some(client_id.clone());
                            // Passive attach (`take_control == false`) — including returning-owner
                            // reconnects and virgin-window initial attaches — must NEVER resize
                            // the PTY so fallback/stale attach dimensions (e.g. 100×30 before
                            // first layout) cannot shrink an active session.
                            if take_control && (cols != prev_cols || rows != prev_rows) {
                                info!(
                                    window_id = %window_id,
                                    trigger = "attach",
                                    client_id = %client_id,
                                    take_control,
                                    old_cols = prev_cols,
                                    old_rows = prev_rows,
                                    new_cols = cols,
                                    new_rows = rows,
                                    old_controller = ?prev_controller,
                                    "terminal ownership/resize update"
                                );
                                let _ = resize_pty_fd(raw_fd, cols, rows);
                                apply_resize(
                                    &window_id,
                                    lane,
                                    &mut term,
                                    cols,
                                    rows,
                                    Some(client_id.clone()),
                                    &info_shared,
                                    &mut subs,
                                    &events_tx,
                                ).await;
                            } else {
                                if prev_controller.as_ref() != Some(&client_id) {
                                    info!(
                                        window_id = %window_id,
                                        trigger = "attach",
                                        client_id = %client_id,
                                        take_control,
                                        cols = prev_cols,
                                        rows = prev_rows,
                                        old_controller = ?prev_controller,
                                        "terminal controller latched without resize"
                                    );
                                }
                                update_controller_and_notify(
                                    &window_id,
                                    lane,
                                    &term,
                                    Some(client_id.clone()),
                                    &info_shared,
                                    &mut subs,
                                    &events_tx,
                                ).await;
                            }
                        }

                        let can_fast_resume = resume_epoch == Some(term.epoch())
                            && last_seq.and_then(|s| term.read_ring_from(s)).is_some();

                        let mut sent_seq = term.seq();
                        if can_fast_resume {
                            let controller = info_shared.read().await.active_controller.clone();
                            let _ = sink.send((lane, AppMessage::TerminalResizeMarker {
                                window_id: window_id.clone(),
                                epoch: term.epoch(),
                                seq: term.seq(),
                                resize_gen: term.resize_gen(),
                                cols: term.cols(),
                                rows: term.rows(),
                                active_controller: controller,
                            })).await;
                            let from = last_seq.unwrap();
                            let delta = term.read_ring_from(from).unwrap();
                            if !delta.is_empty() {
                                let mut cur = from;
                                for piece in delta.chunks(STREAM_CHUNK_MAX) {
                                    let end = cur + piece.len() as u64;
                                    let _ = sink.send((lane, AppMessage::TerminalData {
                                        window_id: window_id.clone(),
                                        epoch: term.epoch(),
                                        seq_start: cur,
                                        seq_end: end,
                                        bytes: piece.to_vec(),
                                    })).await;
                                    cur = end;
                                }
                            }
                        } else {
                            let init_vt_bytes = term.build_atomic_snapshot_vt();
                            let controller = info_shared.read().await.active_controller.clone();
                            sent_seq = term.seq();
                            let _ = sink.send((lane, AppMessage::TerminalSnapshot {
                                window_id: window_id.clone(),
                                epoch: term.epoch(),
                                seq: sent_seq,
                                resize_gen: term.resize_gen(),
                                cols: term.cols(),
                                rows: term.rows(),
                                active_controller: controller,
                                init_vt_bytes,
                                resync: false,
                            })).await;
                        }

                        subs.insert(sub_id, Subscriber {
                            sink,
                            cols,
                            rows,
                            credits: INITIAL_SUBSCRIBER_CREDITS,
                            sent_seq,
                        });
                    }

                    WindowCommand::Detach { sub_id } => {
                        subs.remove(&sub_id);
                        // Under strict Last-Input-Wins, detaching the active controller does NOT
                        // let passive observers shrink or hijack the PTY. Preserve `last_input_client_id`
                        // and current PTY dimensions until the owner reconnects or another device
                        // sends genuine user input (or explicitly triggers Fit).
                        if active_sub_id == Some(sub_id) {
                            active_sub_id = None;
                        }
                    }

                    WindowCommand::Input { client_id, sub_id, data } => {
                        let genuine_user_input = is_genuine_user_input(&data);
                        if genuine_user_input {
                            let prev_controller = last_input_client_id.clone();
                            let prev_cols = term.cols();
                            let prev_rows = term.rows();
                            let writer_dims = subs.get(&sub_id).map(|s| (s.cols, s.rows));
                            let controller_changed = active_sub_id != Some(sub_id);
                            let dims_mismatch =
                                writer_dims.is_some_and(|(c, r)| c != prev_cols || r != prev_rows);
                            last_input_client_id = Some(client_id.clone());
                            if controller_changed || dims_mismatch {
                                active_sub_id = Some(sub_id);
                                if let Some((c, r)) = writer_dims {
                                    if c != prev_cols || r != prev_rows {
                                        info!(
                                            window_id = %window_id,
                                            trigger = "input",
                                            client_id = %client_id,
                                            old_cols = prev_cols,
                                            old_rows = prev_rows,
                                            new_cols = c,
                                            new_rows = r,
                                            old_controller = ?prev_controller,
                                            data_len = data.len(),
                                            "terminal ownership/resize update"
                                        );
                                        let _ = resize_pty_fd(raw_fd, c, r);
                                        apply_resize(
                                            &window_id, lane, &mut term, c, r,
                                            Some(client_id.clone()), &info_shared, &mut subs, &events_tx,
                                        ).await;
                                    } else {
                                        if prev_controller.as_ref() != Some(&client_id) {
                                            info!(
                                                window_id = %window_id,
                                                trigger = "input",
                                                client_id = %client_id,
                                                cols = prev_cols,
                                                rows = prev_rows,
                                                old_controller = ?prev_controller,
                                                data_len = data.len(),
                                                "terminal ownership transferred without resize"
                                            );
                                        }
                                        update_controller_and_notify(
                                            &window_id, lane, &term, Some(client_id.clone()),
                                            &info_shared, &mut subs, &events_tx,
                                        ).await;
                                    }
                                } else {
                                    if prev_controller.as_ref() != Some(&client_id) {
                                        info!(
                                            window_id = %window_id,
                                            trigger = "input",
                                            client_id = %client_id,
                                            cols = prev_cols,
                                            rows = prev_rows,
                                            old_controller = ?prev_controller,
                                            data_len = data.len(),
                                            "terminal ownership transferred without resize"
                                        );
                                    }
                                    update_controller_and_notify(
                                        &window_id, lane, &term, Some(client_id.clone()),
                                        &info_shared, &mut subs, &events_tx,
                                    ).await;
                                }
                            }
                        }

                        if !data.is_empty() {
                            // Passively learn attached clients' actual OSC 10/11/12 colors for
                            // detached query fallbacks.
                            color_cache.observe_client_input(&data);

                            // Only allow automatic terminal writeback (DA/DSR/CPR/DECRQM/OSC color/
                            // focus reports) from the active controller (or sole attached client when
                            // no controller is currently attached) so passive observers never cause
                            // duplicate query replies or ownership thrashing.
                            let allow_pty_write = genuine_user_input
                                || active_sub_id == Some(sub_id)
                                || (active_sub_id.is_none() && subs.len() <= 1);
                            if allow_pty_write {
                                let cleaned = strip_client_osc7501_replies(&data);
                                if !cleaned.is_empty() {
                                    // Queue into async non-blocking PTY writer queue (never block Tokio worker!).
                                    let avail = MAX_PTY_INPUT_QUEUE_BYTES.saturating_sub(input_queue.len());
                                    if avail > 0 {
                                        let take = cleaned.len().min(avail);
                                        input_queue.extend(&cleaned[..take]);
                                    }
                                    // Attempt immediate non-blocking write for minimum latency.
                                    drain_pty_input_nonblocking(raw_fd, &mut input_queue);
                                }
                            }
                        }
                        if genuine_user_input && agent.on_user_input() {
                            publish_agent(
                                &window_id,
                                agent.info().clone(),
                                agent.title(),
                                &info_shared,
                                &events_tx,
                            )
                            .await;
                        }
                    }

                    WindowCommand::Resize { client_id, sub_id, cols, rows, take_control } => {
                        if let Some(s) = subs.get_mut(&sub_id) {
                            s.cols = cols;
                            s.rows = rows;
                        }
                        let is_virgin_window =
                            active_sub_id.is_none() && last_input_client_id.is_none();
                        let can_resize = take_control
                            || active_sub_id == Some(sub_id)
                            || is_virgin_window;
                        if can_resize {
                            let prev_controller = last_input_client_id.clone();
                            let prev_cols = term.cols();
                            let prev_rows = term.rows();
                            active_sub_id = Some(sub_id);
                            if take_control || is_virgin_window {
                                last_input_client_id = Some(client_id.clone());
                            }
                            if cols != prev_cols || rows != prev_rows {
                                info!(
                                    window_id = %window_id,
                                    trigger = "resize",
                                    client_id = %client_id,
                                    take_control,
                                    old_cols = prev_cols,
                                    old_rows = prev_rows,
                                    new_cols = cols,
                                    new_rows = rows,
                                    old_controller = ?prev_controller,
                                    "terminal ownership/resize update"
                                );
                                let _ = resize_pty_fd(raw_fd, cols, rows);
                                apply_resize(
                                    &window_id, lane, &mut term, cols, rows,
                                    Some(client_id), &info_shared, &mut subs, &events_tx,
                                ).await;
                            } else if take_control {
                                if prev_controller.as_ref() != Some(&client_id) {
                                    info!(
                                        window_id = %window_id,
                                        trigger = "resize",
                                        client_id = %client_id,
                                        take_control,
                                        cols = prev_cols,
                                        rows = prev_rows,
                                        old_controller = ?prev_controller,
                                        "terminal ownership transferred without resize"
                                    );
                                }
                                update_controller_and_notify(
                                    &window_id, lane, &term, Some(client_id),
                                    &info_shared, &mut subs, &events_tx,
                                ).await;
                            }
                        }
                    }

                    WindowCommand::Credit { sub_id, credits } => {
                        if let Some(sub) = subs.get_mut(&sub_id) {
                            sub.credits = sub.credits.saturating_add(credits).min(512);
                        }
                        flush_subscriber(&window_id, lane, sub_id, &mut term, &mut subs, &info_shared).await;
                    }

                    WindowCommand::PatchLabels { mut patch, reply } => {
                        patch.set.retain(|k, _| !is_runtime_label(k));
                        patch.remove.retain(|k| !is_runtime_label(k));
                        let updated = {
                            let mut info = info_shared.write().await;
                            patch.apply(&mut info.labels);
                            info.clone()
                        };
                        let _ = events_tx.send(HostEvent::WindowUpserted(updated.clone()));
                        let _ = reply.send(updated);
                    }

                    WindowCommand::AcknowledgeAgent => {
                        if agent.acknowledge() {
                            publish_agent(
                                &window_id,
                                agent.info().clone(),
                                agent.title(),
                                &info_shared,
                                &events_tx,
                            )
                            .await;
                        }
                    }

                    WindowCommand::ReportAgent { status, agent_name, summary } => {
                        if agent.on_explicit_report(status, agent_name, summary) {
                            publish_agent(
                                &window_id,
                                agent.info().clone(),
                                agent.title(),
                                &info_shared,
                                &events_tx,
                            )
                            .await;
                        }
                    }

                    WindowCommand::OpenUrl { url, reply } => {
                        // Direct strictly to the window's active controller (or sole attached client
                        // when no explicit controller is latched yet); never broadcast across devices.
                        let target_sink = active_sub_id
                            .and_then(|sid| subs.get(&sid).map(|s| s.sink.clone()))
                            .or_else(|| {
                                if subs.len() == 1 {
                                    subs.values().next().map(|s| s.sink.clone())
                                } else {
                                    None
                                }
                            });
                        let res = match target_sink {
                            None => Err(ProtoError::NotFound(
                                "no active client attached to window".into(),
                            )),
                            Some(sink) => {
                                let msg = (
                                    LaneId::CONTROL,
                                    AppMessage::TerminalOpenUrl {
                                        window_id: window_id.clone(),
                                        url,
                                    },
                                );
                                match sink.try_send(msg) {
                                    Ok(()) => Ok(()),
                                    Err(mpsc::error::TrySendError::Closed(_)) => Err(
                                        ProtoError::NotFound("active client disconnected".into()),
                                    ),
                                    Err(mpsc::error::TrySendError::Full(item)) => {
                                        match tokio::time::timeout(
                                            std::time::Duration::from_millis(100),
                                            sink.send(item),
                                        )
                                        .await
                                        {
                                            Ok(Ok(())) => Ok(()),
                                            _ => Err(ProtoError::Internal(
                                                "active client busy or disconnected".into(),
                                            )),
                                        }
                                    }
                                }
                            }
                        };
                        let _ = reply.send(res);
                    }

                    WindowCommand::ReadHistory { before_line, max_lines, reply } => {
                        let res = term.read_history(before_line, max_lines);
                        let _ = reply.send(res);
                    }

                    WindowCommand::Close => {
                        debug!("closing window {}", window_id);
                        if let Some(pid) = child_pid {
                            unsafe { libc::kill(-(pid as libc::pid_t), libc::SIGHUP); }
                            // Reap child asynchronously (escalating SIGHUP -> SIGTERM -> SIGKILL) so
                            // closed windows never leave permanent `<defunct>` zombie processes!
                            tokio::spawn(async move {
                                for attempt in 0..40 {
                                    if try_reap_child(pid).is_some() {
                                        return;
                                    }
                                    if attempt == 15 {
                                        unsafe { libc::kill(-(pid as libc::pid_t), libc::SIGTERM); }
                                    } else if attempt == 30 {
                                        unsafe { libc::kill(-(pid as libc::pid_t), libc::SIGKILL); }
                                    }
                                    tokio::time::sleep(std::time::Duration::from_millis(25)).await;
                                }
                                reap_any_zombies();
                            });
                        }
                        break;
                    }
                }
            }

            writable = pty_fd.writable(), if has_pending_input => {
                if let Ok(mut guard) = writable {
                    if !drain_pty_input_nonblocking(raw_fd, &mut input_queue) {
                        guard.clear_ready();
                    }
                }
            }

            readable = pty_fd.readable() => {
                let Ok(mut guard) = readable else {
                    break;
                };
                let mut eof_or_closed = false;
                let mut batch = Vec::new();
                loop {
                    let n = unsafe {
                        libc::read(
                            raw_fd,
                            read_buf.as_mut_ptr() as *mut libc::c_void,
                            read_buf.len(),
                        )
                    };
                    if n > 0 {
                        batch.extend_from_slice(&read_buf[..n as usize]);
                        if batch.len() >= 64 * 1024 {
                            break;
                        }
                    } else if n == 0 {
                        eof_or_closed = true;
                        break;
                    } else {
                        let err = std::io::Error::last_os_error();
                        if err.kind() == std::io::ErrorKind::WouldBlock {
                            guard.clear_ready();
                            break;
                        } else if err.kind() == std::io::ErrorKind::Interrupted {
                            continue;
                        } else {
                            // EIO on Linux PTY master when slave closes
                            eof_or_closed = true;
                            break;
                        }
                    }
                }

                if !batch.is_empty() {
                    let (_range, signals) = term.process_pty_bytes(&batch);
                    let now = Utc::now().timestamp();
                    let mut meta_changed = false;
                    let mut pty_replies: Vec<Vec<u8>> = Vec::new();
                    {
                        let mut info = info_shared.write().await;
                        info.last_activity_at = now;
                        for sig in &signals {
                            match sig {
                                OscEvent::Title(t) => {
                                    schedule_pending_title(
                                        &info.title,
                                        t,
                                        tokio::time::Instant::now(),
                                        &mut pending_title,
                                    );
                                }
                                OscEvent::Cwd(c) => {
                                    if info.cwd.as_deref() != Some(c.as_str()) {
                                        info.cwd = Some(c.clone());
                                        meta_changed = true;
                                    }
                                    let branch = detect_git_branch(c);
                                    meta_changed |= sync_opt_label(
                                        &mut info.labels,
                                        LABEL_GIT_BRANCH,
                                        branch.as_deref(),
                                    );
                                }
                                OscEvent::Progress(p) => {
                                    if info.progress != *p {
                                        info.progress = *p;
                                        meta_changed = true;
                                    }
                                }
                                OscEvent::ShellIntegration(marker) => match marker {
                                    ShellMarker::CommandEnd { exit_code } => {
                                        if let Some(code) = *exit_code {
                                            if info.last_command_exit_code != Some(code) {
                                                info.last_command_exit_code = Some(code);
                                                meta_changed = true;
                                            }
                                        }
                                        if info.progress.take().is_some() {
                                            meta_changed = true;
                                        }
                                    }
                                    ShellMarker::PromptStart => {
                                        if info.progress.take().is_some() {
                                            meta_changed = true;
                                        }
                                    }
                                    _ => {}
                                },
                                OscEvent::ProgramStatusQuery(terminator) => {
                                    pty_replies.push(format_osc7501_probe_reply(*terminator));
                                }
                                OscEvent::ColorQuery { code, terminator } => {
                                    // Only answer theme queries when no interactive client is attached;
                                    // attached clients (libghostty) reply directly with live palette colors.
                                    if subs.is_empty() {
                                        pty_replies.push(color_cache.format_reply(*code, *terminator));
                                    }
                                }
                                _ => {}
                            }
                        }
                    }
                    if !pty_replies.is_empty() {
                        for reply in pty_replies {
                            let avail = MAX_PTY_INPUT_QUEUE_BYTES.saturating_sub(input_queue.len());
                            if avail >= reply.len() {
                                input_queue.extend(reply);
                            }
                        }
                        drain_pty_input_nonblocking(raw_fd, &mut input_queue);
                    }
                    if meta_changed {
                        let snapshot = info_shared.read().await.clone();
                        let _ = events_tx.send(HostEvent::WindowUpserted(snapshot));
                    }

                    let mut agent_changed = agent.on_pty_output();
                    for sig in signals {
                        match sig {
                            OscEvent::ProgramStatus(report) => {
                                agent_changed |= agent.on_program_status(report);
                            }
                            OscEvent::Notification(notif) => {
                                agent_changed |= agent.on_osc_notification(notif);
                            }
                            OscEvent::ShellIntegration(marker) => {
                                agent_changed |= agent.on_osc_133(marker);
                            }
                            _ => {}
                        }
                    }
                    if agent_changed {
                        publish_agent(
                            &window_id,
                            agent.info().clone(),
                            agent.title(),
                            &info_shared,
                            &events_tx,
                        )
                        .await;
                    }

                    let ids: Vec<u64> = subs.keys().copied().collect();
                    for sid in ids {
                        flush_subscriber(&window_id, lane, sid, &mut term, &mut subs, &info_shared).await;
                    }
                }

                if eof_or_closed {
                    let mut exit_code = None;
                    if let Some(pid) = child_pid {
                        for _ in 0..20 {
                            if let Some(code) = try_reap_child(pid) {
                                exit_code = Some(code);
                                break;
                            }
                            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
                        }
                    }
                    {
                        let mut info = info_shared.write().await;
                        info.exited = true;
                        info.exit_code = exit_code;
                    }
                    break;
                }
            }

            _ = tokio::time::sleep_until(title_deadline), if has_pending_title => {
                if let Some((settled, _)) = pending_title.take() {
                    let updated = {
                        let mut info = info_shared.write().await;
                        if info.title != settled {
                            info.title = settled;
                            Some(info.clone())
                        } else {
                            None
                        }
                    };
                    if let Some(snapshot) = updated {
                        let _ = events_tx.send(HostEvent::WindowUpserted(snapshot));
                    }
                }
            }

            _ = flush_retry_interval.tick() => {
                // Retry any subscriber whose sink was transiently full when PTY output arrived.
                let needs_flush: Vec<u64> = subs
                    .iter()
                    .filter(|(_, s)| s.sent_seq < term.seq() && s.credits > 0)
                    .map(|(&id, _)| id)
                    .collect();
                for sid in needs_flush {
                    flush_subscriber(&window_id, lane, sid, &mut term, &mut subs, &info_shared).await;
                }
            }

            _ = poll_interval.tick() => {
                reap_any_zombies();
                if let Some(pid) = child_pid {
                    if let Some(code) = try_reap_child(pid) {
                        {
                            let mut info = info_shared.write().await;
                            info.exited = true;
                            info.exit_code = Some(code);
                        }
                        break;
                    }
                    let osc_cwd = term.cwd().map(str::to_string);
                    let known_cwd = info_shared.read().await.cwd.clone();
                    let (fg, proc_cwd, git_branch) = tokio::task::spawn_blocking(move || {
                        let (fg, proc_cwd) = inspect_foreground_process(pid);
                        let eff_cwd = osc_cwd
                            .as_deref()
                            .or(proc_cwd.as_deref())
                            .or(known_cwd.as_deref());
                        let branch = eff_cwd.and_then(detect_git_branch);
                        (fg, proc_cwd, branch)
                    })
                    .await
                    .unwrap_or((None, None, None));
                    let bottom = term.bottom_text(5);
                    if agent.on_poll_tick(fg.as_deref(), &bottom) {
                        publish_agent(
                            &window_id,
                            agent.info().clone(),
                            agent.title(),
                            &info_shared,
                            &events_tx,
                        )
                        .await;
                    }
                    let mut changed = false;
                    {
                        let mut info = info_shared.write().await;
                        let prev_was_non_shell = info
                            .foreground_process
                            .as_deref()
                            .map(|p| !is_interactive_shell(p))
                            .unwrap_or(false);
                        let now_is_shell = fg.as_deref().map(is_interactive_shell).unwrap_or(true);
                        if prev_was_non_shell && now_is_shell {
                            if term.progress().is_some() || info.progress.is_some() {
                                term.clear_progress();
                                info.progress = None;
                                changed = true;
                            }
                        }
                        if info.foreground_process != fg {
                            info.foreground_process = fg;
                            changed = true;
                        }
                        if term.cwd().is_none() && proc_cwd.is_some() && info.cwd != proc_cwd {
                            info.cwd = proc_cwd;
                            changed = true;
                        }
                        changed |= sync_opt_label(
                            &mut info.labels,
                            LABEL_GIT_BRANCH,
                            git_branch.as_deref(),
                        );
                    }
                    if changed {
                        let snap = info_shared.read().await.clone();
                        let _ = events_tx.send(HostEvent::WindowUpserted(snap));
                    }
                }
            }
        }
    }

    if frozen_for_upgrade {
        // Do NOT remove window or emit WindowRemoved during zero-downtime upgrade!
        // Keep `pty_fd` dropped only after handoff FD is already open without CLOEXEC.
        return;
    }

    {
        let mut map = windows_map.write().await;
        map.remove(&window_id);
    }
    let _ = events_tx.send(HostEvent::WindowRemoved {
        window_id: window_id.clone(),
    });
    let exit_code = info_shared.read().await.exit_code;
    for sub in subs.values() {
        let _ = sub
            .sink
            .send((
                lane,
                AppMessage::TerminalClosed {
                    window_id: window_id.clone(),
                    exit_code,
                },
            ))
            .await;
    }
    info!("window {} terminated (exit={:?})", window_id, exit_code);
}

/// Drains queued stdin bytes onto the non-blocking PTY master FD.
/// Returns `true` if the queue is now empty or writable progress can continue, `false` on `WouldBlock`.
fn drain_pty_input_nonblocking(raw_fd: i32, queue: &mut VecDeque<u8>) -> bool {
    while !queue.is_empty() {
        let (front, _) = queue.as_slices();
        let slice = if front.is_empty() {
            queue.make_contiguous();
            queue.as_slices().0
        } else {
            front
        };
        let n = unsafe {
            libc::write(
                raw_fd,
                slice.as_ptr() as *const libc::c_void,
                slice.len(),
            )
        };
        if n > 0 {
            queue.drain(..n as usize);
        } else {
            let err = std::io::Error::last_os_error();
            if err.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            if err.kind() == std::io::ErrorKind::WouldBlock {
                return false;
            }
            // Broken/closed PTY — discard remaining queued input.
            queue.clear();
            return true;
        }
    }
    true
}

#[allow(clippy::too_many_arguments)]
async fn apply_resize(
    window_id: &WindowId,
    lane: LaneId,
    term: &mut DualTrackTerminal,
    cols: u16,
    rows: u16,
    controller: Option<NodeId>,
    info_shared: &Arc<RwLock<WindowInfo>>,
    subs: &mut HashMap<u64, Subscriber>,
    events_tx: &broadcast::Sender<HostEvent>,
) {
    let resize_gen = term.resize(cols, rows);
    let seq = term.seq();
    let updated = {
        let mut info = info_shared.write().await;
        info.size = TerminalSize { cols, rows };
        info.active_controller = controller.clone();
        info.clone()
    };
    let _ = events_tx.send(HostEvent::WindowUpserted(updated));

    let marker = AppMessage::TerminalResizeMarker {
        window_id: window_id.clone(),
        epoch: term.epoch(),
        seq,
        resize_gen,
        cols,
        rows,
        active_controller: controller,
    };
    let sids: Vec<(u64, ClientSink)> = subs.iter().map(|(&id, s)| (id, s.sink.clone())).collect();
    let mut dead = Vec::new();
    for (sid, sink) in sids {
        // Send resize markers reliably (with short timeout so a slow peer never blocks the actor).
        match sink.try_send((lane, marker.clone())) {
            Ok(()) => {}
            Err(mpsc::error::TrySendError::Closed(_)) => dead.push(sid),
            Err(mpsc::error::TrySendError::Full(item)) => {
                if tokio::time::timeout(std::time::Duration::from_millis(100), sink.send(item))
                    .await
                    .is_err()
                    && sink.is_closed()
                {
                    dead.push(sid);
                }
            }
        }
    }
    for sid in dead {
        subs.remove(&sid);
    }
}

fn same_client_identity(a: &NodeId, b: &NodeId) -> bool {
    if a == b {
        return true;
    }
    if let (Some((pa, _)), Some((pb, _))) = (a.0.split_once("-local-"), b.0.split_once("-local-")) {
        return !pa.is_empty() && pa == pb;
    }
    false
}

#[allow(clippy::too_many_arguments)]
async fn update_controller_and_notify(
    window_id: &WindowId,
    lane: LaneId,
    term: &DualTrackTerminal,
    controller: Option<NodeId>,
    info_shared: &Arc<RwLock<WindowInfo>>,
    subs: &mut HashMap<u64, Subscriber>,
    events_tx: &broadcast::Sender<HostEvent>,
) {
    let updated = {
        let mut info = info_shared.write().await;
        if info.active_controller == controller {
            return;
        }
        info.active_controller = controller.clone();
        info.clone()
    };
    let _ = events_tx.send(HostEvent::WindowUpserted(updated));

    let marker = AppMessage::TerminalResizeMarker {
        window_id: window_id.clone(),
        epoch: term.epoch(),
        seq: term.seq(),
        resize_gen: term.resize_gen(),
        cols: term.cols(),
        rows: term.rows(),
        active_controller: controller,
    };
    let sids: Vec<(u64, ClientSink)> = subs.iter().map(|(&id, s)| (id, s.sink.clone())).collect();
    let mut dead = Vec::new();
    for (sid, sink) in sids {
        match sink.try_send((lane, marker.clone())) {
            Ok(()) => {}
            Err(mpsc::error::TrySendError::Closed(_)) => dead.push(sid),
            Err(mpsc::error::TrySendError::Full(item)) => {
                if tokio::time::timeout(std::time::Duration::from_millis(100), sink.send(item))
                    .await
                    .is_err()
                    && sink.is_closed()
                {
                    dead.push(sid);
                }
            }
        }
    }
    for sid in dead {
        subs.remove(&sid);
    }
}

fn sync_opt_label(
    labels: &mut BTreeMap<String, String>,
    key: &str,
    value: Option<&str>,
) -> bool {
    match value.map(str::trim).filter(|s| !s.is_empty()) {
        Some(v) => {
            if labels.get(key).map(String::as_str) == Some(v) {
                false
            } else {
                labels.insert(key.to_string(), v.to_string());
                true
            }
        }
        None => labels.remove(key).is_some(),
    }
}

async fn publish_agent(
    window_id: &WindowId,
    agent: AgentInfo,
    agent_title: Option<&str>,
    info_shared: &Arc<RwLock<WindowInfo>>,
    events_tx: &broadcast::Sender<HostEvent>,
) {
    let upserted = {
        let mut info = info_shared.write().await;
        info.agent = agent.clone();
        if sync_opt_label(&mut info.labels, LABEL_AGENT_TITLE, agent_title) {
            Some(info.clone())
        } else {
            None
        }
    };
    if let Some(snapshot) = upserted {
        let _ = events_tx.send(HostEvent::WindowUpserted(snapshot));
    }
    let _ = events_tx.send(HostEvent::AgentUpdated {
        window_id: window_id.clone(),
        agent,
    });
}

async fn flush_subscriber(
    window_id: &WindowId,
    lane: LaneId,
    sub_id: u64,
    term: &mut DualTrackTerminal,
    subs: &mut HashMap<u64, Subscriber>,
    info_shared: &Arc<RwLock<WindowInfo>>,
) {
    let (sent_seq, credits, sink) = match subs.get(&sub_id) {
        Some(s) => (s.sent_seq, s.credits, s.sink.clone()),
        None => return,
    };
    if sent_seq >= term.seq() || credits == 0 {
        return;
    }

    if sent_seq < term.ring_start_seq() {
        let init_vt_bytes = term.build_atomic_snapshot_vt();
        let controller = info_shared.read().await.active_controller.clone();
        let new_seq = term.seq();
        let msg = AppMessage::TerminalSnapshot {
            window_id: window_id.clone(),
            epoch: term.epoch(),
            seq: new_seq,
            resize_gen: term.resize_gen(),
            cols: term.cols(),
            rows: term.rows(),
            active_controller: controller,
            init_vt_bytes,
            resync: true,
        };
        if sink.send((lane, msg)).await.is_ok() {
            if let Some(s) = subs.get_mut(&sub_id) {
                s.sent_seq = new_seq;
                s.credits = s.credits.saturating_sub(1);
            }
        } else {
            subs.remove(&sub_id);
        }
        return;
    }

    let Some(pending) = term.read_ring_from(sent_seq) else {
        return;
    };
    let mut cursor = sent_seq;
    let mut rem_credits = credits;
    let mut dead = false;
    for piece in pending.chunks(STREAM_CHUNK_MAX) {
        if rem_credits == 0 {
            break;
        }
        let seq_end = cursor + piece.len() as u64;
        let msg = AppMessage::TerminalData {
            window_id: window_id.clone(),
            epoch: term.epoch(),
            seq_start: cursor,
            seq_end,
            bytes: piece.to_vec(),
        };
        if sink.try_send((lane, msg)).is_err() {
            if sink.is_closed() {
                dead = true;
            }
            break;
        }
        cursor = seq_end;
        rem_credits -= 1;
    }

    if dead {
        subs.remove(&sub_id);
    } else if let Some(s) = subs.get_mut(&sub_id) {
        s.sent_seq = cursor;
        s.credits = rem_credits;
    }
}

/// Schedules an OSC 0/2 title update with a settle delay (`TITLE_SETTLE_DELAY`) to suppress
/// transient shell `preexec` flicker (`ls`, `pwd`), while keeping the original deadline when a
/// title is already pending so animated titles (e.g. 200ms progress/status updates) flush at a
/// bounded cadence instead of starving forever.
fn schedule_pending_title(
    current_title: &str,
    raw_osc_title: &str,
    now: tokio::time::Instant,
    pending_title: &mut Option<(String, tokio::time::Instant)>,
) {
    let clean = normalize_osc_title(raw_osc_title);
    if clean.is_empty() {
        return;
    }
    if current_title == clean {
        // Transient command finished & shell restored prompt title:
        // cancel pending debounce with zero flicker or event!
        *pending_title = None;
    } else {
        let deadline = pending_title
            .as_ref()
            .map(|(_, at)| *at)
            .unwrap_or_else(|| now + TITLE_SETTLE_DELAY);
        *pending_title = Some((clean, deadline));
    }
}

/// Strips leading animated spinner decorations (Braille patterns `U+2800..=U+28FF`, CLI glyphs)
/// so AI agents and build tools don't cause 10Hz sidebar title updates.
fn normalize_osc_title(raw: &str) -> String {
    let trimmed = raw.trim();
    let stripped = trimmed.trim_start_matches(|c: char| {
        ('\u{2800}'..='\u{28FF}').contains(&c)
            || matches!(
                c,
                '✳' | '✶' | '✢' | '✽' | '✻' | '◐' | '◑' | '◒' | '◓' | '·' | '•'
            )
            || c.is_whitespace()
    });
    stripped.trim().to_string()
}

/// Internal daemon, systemd service, and parent multiplexer variables that must never leak
/// into newly spawned interactive PTY sessions.
const STRIP_PTY_ENV_VARS: &[&str] = &[
    // Daemon bootstrap / hot-upgrade internal variables
    "NYATERMINAL_JOIN_TOKEN",
    "NYATERMINAL_ROLLBACK_BINARY",
    "NYATERMINAL_ROLLBACK_RESTORE_DEST",
    "NYATERMINAL_NO_TRAMPOLINE",
    // systemd service-internal variables
    "INVOCATION_ID",
    "JOURNAL_STREAM",
    "SYSTEMD_EXEC_PID",
    "NOTIFY_SOCKET",
    "WATCHDOG_PID",
    "WATCHDOG_USEC",
    "LISTEN_PID",
    "LISTEN_FDS",
    "LISTEN_FDNAMES",
    "MEMORY_PRESSURE_WATCH",
    "MEMORY_PRESSURE_WRITE",
    // Stale parent shell / multiplexer session variables
    "SHLVL",
    "OLDPWD",
    "TMUX",
    "TMUX_PANE",
    "STY",
];

const DEFAULT_FALLBACK_PATH: &str = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct UserPasswdInfo {
    username: Option<String>,
    home_dir: Option<String>,
    shell: Option<String>,
}

/// Thread-safe effective-UID passwd lookup (`getpwuid_r` with `ERANGE` retry).
/// Works identically on macOS, Linux glibc, and static Linux musl binaries.
#[cfg(unix)]
fn lookup_current_passwd() -> UserPasswdInfo {
    use std::ffi::CStr;

    let uid = unsafe { libc::geteuid() };
    let mut buf_len = match unsafe { libc::sysconf(libc::_SC_GETPW_R_SIZE_MAX) } {
        n if n > 0 => (n as usize).clamp(1024, 65_536),
        _ => 4096,
    };

    for _ in 0..5 {
        let mut buf = vec![0u8; buf_len];
        let mut pwd: libc::passwd = unsafe { std::mem::zeroed() };
        let mut result: *mut libc::passwd = std::ptr::null_mut();
        let rc = unsafe {
            libc::getpwuid_r(
                uid,
                &mut pwd,
                buf.as_mut_ptr().cast::<libc::c_char>(),
                buf.len(),
                &mut result,
            )
        };
        if rc == libc::ERANGE {
            buf_len = buf_len.saturating_mul(2).min(1024 * 1024);
            continue;
        }
        if rc != 0 || result.is_null() {
            return UserPasswdInfo::default();
        }
        let cstr_opt = |ptr: *const libc::c_char| -> Option<String> {
            if ptr.is_null() {
                return None;
            }
            unsafe { CStr::from_ptr(ptr) }
                .to_str()
                .ok()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
        };
        return UserPasswdInfo {
            username: cstr_opt(pwd.pw_name),
            home_dir: cstr_opt(pwd.pw_dir),
            shell: cstr_opt(pwd.pw_shell),
        };
    }

    UserPasswdInfo::default()
}

#[cfg(not(unix))]
fn lookup_current_passwd() -> UserPasswdInfo {
    UserPasswdInfo::default()
}

fn nonempty_env_var(key: &str) -> Option<String> {
    std::env::var(key)
        .ok()
        .map(|v| v.trim().to_string())
        .filter(|v| !v.is_empty())
}

fn nonempty_cmd_env(cmd: &CommandBuilder, key: &str) -> Option<String> {
    cmd.get_env(key)
        .and_then(|v| v.to_str())
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .map(str::to_string)
}

fn resolve_home_dir(passwd: &UserPasswdInfo) -> Option<PathBuf> {
    nonempty_env_var("HOME")
        .map(PathBuf::from)
        .or_else(|| passwd.home_dir.as_deref().map(PathBuf::from))
        .or_else(dirs::home_dir)
}

fn is_nologin_shell(path: &str) -> bool {
    let Some(bin) = std::path::Path::new(path)
        .file_name()
        .and_then(|s| s.to_str())
    else {
        return true;
    };
    matches!(bin.to_ascii_lowercase().as_str(), "nologin" | "false" | "true")
}

fn is_minimal_posix_sh(path: &str) -> bool {
    std::path::Path::new(path)
        .file_name()
        .and_then(|s| s.to_str())
        .map(|s| s == "sh")
        .unwrap_or(false)
}

fn is_executable_file(path: &str) -> bool {
    let p = std::path::Path::new(path);
    if !p.is_absolute() {
        return false;
    }
    let Ok(meta) = std::fs::metadata(p) else {
        return false;
    };
    if !meta.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

fn is_usable_shell_with<F>(path: &str, is_exec: &F) -> bool
where
    F: Fn(&str) -> bool,
{
    let trimmed = path.trim();
    !trimmed.is_empty() && !is_nologin_shell(trimmed) && is_exec(trimmed)
}

fn resolve_default_shell_with<F>(
    env_shell: Option<&str>,
    pw_shell: Option<&str>,
    fallbacks: &[&str],
    is_exec: F,
) -> String
where
    F: Fn(&str) -> bool,
{
    let env_clean = env_shell.map(str::trim).filter(|s| !s.is_empty());
    let pw_clean = pw_shell.map(str::trim).filter(|s| !s.is_empty());

    // 1. Respect an explicit, usable, non-minimal `$SHELL` override (e.g. zsh/bash/fish).
    if let Some(sh) = env_clean {
        if !is_minimal_posix_sh(sh) && is_usable_shell_with(sh, &is_exec) {
            return sh.to_string();
        }
    }

    // 2. Otherwise consult the user's configured login shell in `/etc/passwd` (`pw_shell`).
    //    This handles systemd/launchd/container services where `$SHELL` is unset or empty,
    //    as well as cron/`#!/bin/sh` wrappers where `$SHELL=/bin/sh`.
    if let Some(sh) = pw_clean {
        if is_usable_shell_with(sh, &is_exec) {
            return sh.to_string();
        }
    }

    // 3. Accept minimal `/bin/sh` from `$SHELL` if `pw_shell` was missing or unusable.
    if let Some(sh) = env_clean {
        if is_usable_shell_with(sh, &is_exec) {
            return sh.to_string();
        }
    }

    // 4. Probe common interactive shells before falling back to `/bin/sh`.
    for &cand in fallbacks {
        if is_usable_shell_with(cand, &is_exec) {
            return cand.to_string();
        }
    }

    "/bin/sh".to_string()
}

fn resolve_default_shell(passwd: &UserPasswdInfo) -> String {
    let env_shell = nonempty_env_var("SHELL");
    #[cfg(target_os = "macos")]
    let fallbacks = &["/bin/zsh", "/bin/bash", "/bin/sh"];
    #[cfg(not(target_os = "macos"))]
    let fallbacks = &["/bin/bash", "/usr/bin/bash", "/bin/zsh", "/usr/bin/zsh", "/bin/sh"];

    resolve_default_shell_with(
        env_shell.as_deref(),
        passwd.shell.as_deref(),
        fallbacks,
        is_executable_file,
    )
}

fn apply_login_shell_arg(cmd: &mut CommandBuilder, shell: &str) {
    let bin = std::path::Path::new(shell)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(shell)
        .to_ascii_lowercase();
    match bin.as_str() {
        "elvish" => {}
        "pwsh" => cmd.arg("-Login"),
        _ => cmd.arg("-l"),
    }
}

/// Creates or refreshes an executable single-path POSIX `$BROWSER` wrapper (`<config_dir>/nya-browser`)
/// that delegates URL launches to `<exe_path> open "$@"`.
///
/// Returns `None` if `config_dir` contains whitespace or `:`, since POSIX `$BROWSER` consumers
/// split on colons (and some split on whitespace).
pub fn ensure_browser_helper(
    config_dir: &std::path::Path,
    exe_path: &std::path::Path,
) -> Option<PathBuf> {
    let helper_path = config_dir.join("nya-browser");
    let helper_str = helper_path.to_str()?;
    if helper_str.is_empty()
        || helper_str.contains(':')
        || helper_str.chars().any(char::is_whitespace)
    {
        return None;
    }
    let exe_str = exe_path.to_str()?;
    if exe_str.is_empty() || exe_str.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return None;
    }

    if std::fs::create_dir_all(config_dir).is_err() {
        return None;
    }
    let escaped_exe = exe_str.replace('\'', "'\\''");
    let script = format!("#!/bin/sh\nexec '{escaped_exe}' open \"$@\"\n");

    let tmp_path = config_dir.join(format!(".nya-browser.tmp.{}", std::process::id()));
    if std::fs::write(&tmp_path, script.as_bytes()).is_err() {
        let _ = std::fs::remove_file(&tmp_path);
        return None;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if std::fs::set_permissions(&tmp_path, std::fs::Permissions::from_mode(0o755)).is_err() {
            let _ = std::fs::remove_file(&tmp_path);
            return None;
        }
    }
    if std::fs::rename(&tmp_path, &helper_path).is_err() {
        let _ = std::fs::remove_file(&tmp_path);
        return None;
    }
    Some(helper_path)
}

fn configure_pty_env(
    cmd: &mut CommandBuilder,
    resolved_shell: &str,
    passwd: &UserPasswdInfo,
    resolved_cwd: Option<&std::path::Path>,
    window_id: &str,
    local_sock_path: &str,
    browser_helper: Option<&std::path::Path>,
) {
    for &var in STRIP_PTY_ENV_VARS {
        cmd.env_remove(var);
    }

    // Always set SHELL explicitly because `portable-pty`'s base env blindly overwrites SHELL
    // with `getpwuid(getuid())->pw_shell` (ignoring `$SHELL` overrides and `nologin` filters).
    cmd.env("SHELL", resolved_shell);

    if nonempty_cmd_env(cmd, "HOME").is_none() {
        if let Some(home) = passwd
            .home_dir
            .as_deref()
            .map(PathBuf::from)
            .or_else(dirs::home_dir)
        {
            cmd.env("HOME", home);
        }
    }

    let eff_user = nonempty_cmd_env(cmd, "USER").or_else(|| passwd.username.clone());
    if nonempty_cmd_env(cmd, "USER").is_none() {
        if let Some(ref user) = eff_user {
            cmd.env("USER", user);
        }
    }
    if nonempty_cmd_env(cmd, "LOGNAME").is_none() {
        if let Some(ref user) = eff_user {
            cmd.env("LOGNAME", user);
        }
    }

    if nonempty_cmd_env(cmd, "PATH").is_none() {
        cmd.env("PATH", DEFAULT_FALLBACK_PATH);
    }

    let has_locale = nonempty_cmd_env(cmd, "LANG").is_some()
        || nonempty_cmd_env(cmd, "LC_ALL").is_some()
        || nonempty_cmd_env(cmd, "LC_CTYPE").is_some();
    if !has_locale {
        #[cfg(target_os = "macos")]
        {
            cmd.env("LC_CTYPE", "UTF-8");
        }
        #[cfg(target_os = "linux")]
        {
            if std::path::Path::new("/usr/lib/locale/C.utf8").exists()
                || std::path::Path::new("/usr/lib/locale/C.UTF-8").exists()
                || std::path::Path::new("/etc/alpine-release").exists()
            {
                cmd.env("LANG", "C.UTF-8");
            }
        }
    }

    if let Some(dir) = resolved_cwd {
        cmd.env("PWD", dir);
    } else {
        cmd.env_remove("PWD");
    }

    cmd.env("TERM", "xterm-256color");
    cmd.env("COLORTERM", "truecolor");
    cmd.env(ENV_WINDOW_ID, window_id);
    cmd.env(ENV_LOCAL_SOCK, local_sock_path);
    if let Some(helper) = browser_helper {
        if nonempty_cmd_env(cmd, "BROWSER").is_none() {
            cmd.env("BROWSER", helper);
        }
    }
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
fn enable_pty_utf8(fd: std::os::fd::RawFd) {
    let mut termios: libc::termios = unsafe { std::mem::zeroed() };
    if unsafe { libc::tcgetattr(fd, &mut termios) } == 0 {
        termios.c_iflag |= libc::IUTF8;
        let _ = unsafe { libc::tcsetattr(fd, libc::TCSANOW, &termios) };
    }
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn enable_pty_utf8(_fd: std::os::fd::RawFd) {}

#[cfg(test)]
mod title_tests {
    use super::*;
    use std::path::Path;

    #[test]
    fn strips_braille_and_agent_spinner_prefixes() {
        assert_eq!(normalize_osc_title("⠋ Claude Code"), "Claude Code");
        assert_eq!(normalize_osc_title("✳ Working on auth "), "Working on auth");
        assert_eq!(normalize_osc_title("  nyaterminal  "), "nyaterminal");
        assert_eq!(normalize_osc_title("⠋⠙⠹"), "");
        assert_eq!(
            normalize_osc_title("Lua Logic Hotfix - ✅ Ready"),
            "Lua Logic Hotfix - ✅ Ready"
        );
        assert_eq!(
            normalize_osc_title("Lua Logic Hotfix - ⏳ Working ···"),
            "Lua Logic Hotfix - ⏳ Working ···"
        );
    }

    #[test]
    fn pending_title_suppresses_transient_commands_without_starving_animations() {
        let t0 = tokio::time::Instant::now();
        let mut pending = None;

        // 1. Transient shell command restored within TITLE_SETTLE_DELAY cancels cleanly.
        schedule_pending_title("root@host: ~/repo", "ls", t0, &mut pending);
        assert_eq!(
            pending.as_ref().map(|(s, _)| s.as_str()),
            Some("ls")
        );
        schedule_pending_title(
            "root@host: ~/repo",
            "root@host: ~/repo",
            t0 + std::time::Duration::from_millis(40),
            &mut pending,
        );
        assert!(pending.is_none());

        // 2. Continuously animated 200ms title updates keep the initial 500ms deadline
        //    instead of pushing it forward forever and starving updates.
        schedule_pending_title(
            "Lua Logic Hotfix - ✅ Ready",
            "Lua Logic Hotfix - ⏳ Working ···",
            t0,
            &mut pending,
        );
        let initial_deadline = pending.as_ref().unwrap().1;
        assert_eq!(initial_deadline, t0 + TITLE_SETTLE_DELAY);

        schedule_pending_title(
            "Lua Logic Hotfix - ✅ Ready",
            "Lua Logic Hotfix - ⏳ Working .··",
            t0 + std::time::Duration::from_millis(200),
            &mut pending,
        );
        assert_eq!(
            pending.as_ref().map(|(s, at)| (s.as_str(), *at)),
            Some(("Lua Logic Hotfix - ⏳ Working .··", initial_deadline))
        );

        schedule_pending_title(
            "Lua Logic Hotfix - ✅ Ready",
            "Lua Logic Hotfix - ⏳ Working ..·",
            t0 + std::time::Duration::from_millis(400),
            &mut pending,
        );
        assert_eq!(
            pending.as_ref().map(|(s, at)| (s.as_str(), *at)),
            Some(("Lua Logic Hotfix - ⏳ Working ..·", initial_deadline))
        );
    }

    #[test]
    fn default_shell_prefers_passwd_when_env_missing_empty_or_minimal_sh() {
        let exec_all = |p: &str| {
            matches!(
                p,
                "/bin/bash" | "/bin/zsh" | "/bin/sh" | "/usr/bin/fish" | "/usr/sbin/nologin"
            )
        };
        let fallbacks = &["/bin/bash", "/bin/sh"];

        // Systemd system service (nbdev case): SHELL unset, /etc/passwd has /bin/bash
        assert_eq!(
            resolve_default_shell_with(None, Some("/bin/bash"), fallbacks, exec_all),
            "/bin/bash"
        );
        // Empty SHELL env falls through to /etc/passwd
        assert_eq!(
            resolve_default_shell_with(Some("   "), Some("/bin/zsh"), fallbacks, exec_all),
            "/bin/zsh"
        );
        // cron / init.sh wrapper sets SHELL=/bin/sh while /etc/passwd has /bin/bash
        assert_eq!(
            resolve_default_shell_with(Some("/bin/sh"), Some("/bin/bash"), fallbacks, exec_all),
            "/bin/bash"
        );
        // Explicit interactive SHELL override wins over /etc/passwd
        assert_eq!(
            resolve_default_shell_with(
                Some("/usr/bin/fish"),
                Some("/bin/bash"),
                fallbacks,
                exec_all
            ),
            "/usr/bin/fish"
        );
        // Broken/missing SHELL env falls back to /etc/passwd
        assert_eq!(
            resolve_default_shell_with(
                Some("/opt/missing/zsh"),
                Some("/bin/bash"),
                fallbacks,
                exec_all
            ),
            "/bin/bash"
        );
        // Service account with nologin shell skips nologin and uses interactive fallback
        assert_eq!(
            resolve_default_shell_with(None, Some("/usr/sbin/nologin"), fallbacks, exec_all),
            "/bin/bash"
        );
        // Minimal Alpine-like environment where only /bin/sh exists
        let only_sh = |p: &str| p == "/bin/sh";
        assert_eq!(
            resolve_default_shell_with(None, Some("/bin/sh"), fallbacks, only_sh),
            "/bin/sh"
        );
    }

    #[test]
    fn configure_pty_env_populates_missing_login_vars_and_strips_leaks() {
        let mut cmd = CommandBuilder::new("/bin/bash");
        // Simulate a systemd service environment missing HOME/LOGNAME/PATH and carrying leaks
        cmd.env_clear();
        cmd.env("USER", "root");
        cmd.env("INVOCATION_ID", "abc123");
        cmd.env("JOURNAL_STREAM", "9:12345");
        cmd.env("SYSTEMD_EXEC_PID", "42");
        cmd.env("MEMORY_PRESSURE_WATCH", "/sys/fs/cgroup/...");
        cmd.env("NYATERMINAL_JOIN_TOKEN", "secret");
        cmd.env("NYATERMINAL_ROLLBACK_BINARY", "/tmp/old");
        cmd.env("TMUX", "/tmp/tmux-0/default,1,0");
        cmd.env("SHLVL", "3");
        cmd.env("OLDPWD", "/stale");

        let passwd = UserPasswdInfo {
            username: Some("root".into()),
            home_dir: Some("/root".into()),
            shell: Some("/bin/bash".into()),
        };

        configure_pty_env(
            &mut cmd,
            "/bin/bash",
            &passwd,
            Some(Path::new("/root")),
            "01WIN",
            "/root/.config/nyaterminal/nyaterminald.sock",
            Some(Path::new("/root/.config/nyaterminal/nya-browser")),
        );

        assert_eq!(cmd.get_env("SHELL").and_then(|s| s.to_str()), Some("/bin/bash"));
        assert_eq!(cmd.get_env("HOME").and_then(|s| s.to_str()), Some("/root"));
        assert_eq!(cmd.get_env("USER").and_then(|s| s.to_str()), Some("root"));
        assert_eq!(cmd.get_env("LOGNAME").and_then(|s| s.to_str()), Some("root"));
        assert_eq!(cmd.get_env("PWD").and_then(|s| s.to_str()), Some("/root"));
        assert_eq!(
            cmd.get_env("PATH").and_then(|s| s.to_str()),
            Some(DEFAULT_FALLBACK_PATH)
        );
        assert_eq!(cmd.get_env("TERM").and_then(|s| s.to_str()), Some("xterm-256color"));
        assert_eq!(cmd.get_env("COLORTERM").and_then(|s| s.to_str()), Some("truecolor"));
        assert_eq!(cmd.get_env(ENV_WINDOW_ID).and_then(|s| s.to_str()), Some("01WIN"));
        assert_eq!(
            cmd.get_env("BROWSER").and_then(|s| s.to_str()),
            Some("/root/.config/nyaterminal/nya-browser")
        );

        // Explicit BROWSER env must not be overwritten.
        let mut custom_browser = CommandBuilder::new("/bin/bash");
        custom_browser.env_clear();
        custom_browser.env("BROWSER", "/usr/bin/custom-browser");
        configure_pty_env(
            &mut custom_browser,
            "/bin/bash",
            &passwd,
            Some(Path::new("/root")),
            "01WIN",
            "/root/.config/nyaterminal/nyaterminald.sock",
            Some(Path::new("/root/.config/nyaterminal/nya-browser")),
        );
        assert_eq!(
            custom_browser.get_env("BROWSER").and_then(|s| s.to_str()),
            Some("/usr/bin/custom-browser")
        );

        for leaked in [
            "INVOCATION_ID",
            "JOURNAL_STREAM",
            "SYSTEMD_EXEC_PID",
            "MEMORY_PRESSURE_WATCH",
            "NYATERMINAL_JOIN_TOKEN",
            "NYATERMINAL_ROLLBACK_BINARY",
            "TMUX",
            "SHLVL",
            "OLDPWD",
        ] {
            assert!(
                cmd.get_env(leaked).is_none(),
                "expected leaked env var {leaked} to be stripped"
            );
        }
    }

    #[test]
    fn login_flag_adapts_to_shell_variants() {
        let mut bash = CommandBuilder::new("/bin/bash");
        apply_login_shell_arg(&mut bash, "/bin/bash");
        assert_eq!(bash.get_argv().len(), 2);
        assert_eq!(bash.get_argv()[1], "-l");

        let mut pwsh = CommandBuilder::new("/usr/local/bin/pwsh");
        apply_login_shell_arg(&mut pwsh, "/usr/local/bin/pwsh");
        assert_eq!(pwsh.get_argv()[1], "-Login");

        let mut elvish = CommandBuilder::new("/usr/bin/elvish");
        apply_login_shell_arg(&mut elvish, "/usr/bin/elvish");
        assert_eq!(elvish.get_argv().len(), 1);
    }

    #[test]
    fn lookup_current_passwd_returns_valid_user_info() {
        let pw = lookup_current_passwd();
        assert!(pw.username.is_some(), "expected current user username");
        assert!(pw.home_dir.is_some(), "expected current user home_dir");
        assert!(pw.shell.is_some(), "expected current user shell");
    }

    #[test]
    fn ensure_browser_helper_creates_executable_script_and_rejects_unsafe_paths() {
        let base = PathBuf::from(format!("/tmp/nt-browser-helper-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);

        // Space or colon in config_dir must be skipped cleanly.
        assert!(ensure_browser_helper(&base.join("dir with space"), Path::new("/usr/bin/nyaterminald")).is_none());
        assert!(ensure_browser_helper(&base.join("dir:colon"), Path::new("/usr/bin/nyaterminald")).is_none());

        // Normal path creates an executable POSIX wrapper properly escaping single quotes in exe path.
        let cfg = base.join("cfg");
        let helper = ensure_browser_helper(&cfg, Path::new("/opt/it's/nyaterminald"))
            .expect("helper script should be created");
        assert_eq!(helper, cfg.join("nya-browser"));
        let body = std::fs::read_to_string(&helper).unwrap();
        assert_eq!(body, "#!/bin/sh\nexec '/opt/it'\\''s/nyaterminald' open \"$@\"\n");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&helper).unwrap().permissions().mode();
            assert_eq!(mode & 0o111, 0o111);
        }

        let _ = std::fs::remove_dir_all(&base);
    }
}

use crate::agent::{
    AgentDetector, ForegroundProcessInfo, detect_git_branch, inspect_foreground_process_pty,
    inspect_process_in_subtree, is_interactive_shell, is_process_alive_with_start_token,
};
use crate::manager::{ClientSink, WindowCommand, WindowHandle};
use crate::osc::{
    ColorQueryCache, OscEvent, ShellMarker, format_osc7501_probe_reply,
    is_genuine_user_input_with_context, strip_client_osc7501_replies, strip_in_band_resize_reports,
};
use crate::resume::{Osc7577Report, ResumeTracker, verify_osc7577_report};
use crate::session_store::{SessionStore, WindowPersistMeta};
use crate::terminal::{DualTrackTerminal, clamp_terminal_size};
use crate::upgrade::{
    HandoffWindow, ReapOutcome, dup_cloexec_nonblock, dup_for_exec_handoff, get_pty_winsize,
    reap_orphan_pids, register_orphan_pid, resize_pty_fd, try_reap_child_status,
};
use chrono::Utc;
use nyaterminal_proto::{
    AgentInfo, AppMessage, HostEvent, LABEL_AGENT_TITLE, LABEL_GIT_BRANCH, LaneId, NodeId,
    ProtoError, TerminalSize, WindowId, WindowInfo, is_runtime_label,
};
use parking_lot::RwLock as SyncRwLock;
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::os::fd::{AsRawFd, OwnedFd};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};
use tokio::io::unix::AsyncFd;
use tokio::sync::{RwLock, broadcast, mpsc};
use tokio_util::sync::CancellationToken;
use tracing::{debug, info, warn};

const INITIAL_SUBSCRIBER_CREDITS: u32 = 256;
const MAX_SUBSCRIBER_CREDITS: u32 = 1024;
const FLUSH_RETRY_DELAY: Duration = Duration::from_millis(5);
const STREAM_CHUNK_MAX: usize = 16 * 1024;
const MAX_PTY_INPUT_QUEUE_BYTES: usize = 2 * 1024 * 1024;
const MAX_SUBSCRIBERS_PER_WINDOW: usize = 64;
const TITLE_SETTLE_DELAY: Duration = Duration::from_millis(500);
const CPR_EXPECT_WINDOW: Duration = Duration::from_secs(2);
const ACTOR_CONTROL_SEND_TIMEOUT: Duration = Duration::from_millis(80);
const IN_BAND_RESIZE_DEDUP_WINDOW: Duration = Duration::from_millis(250);

#[derive(Default)]
struct WindowPollResult {
    fg_info: ForegroundProcessInfo,
    git_branch: Option<String>,
    dead_pids: Vec<(u32, Option<u64>)>,
}

struct Subscriber {
    sink: ClientSink,
    lane: LaneId,
    cols: u16,
    rows: u16,
    dims_explicit: bool,
    dims_valid: bool,
    credits: u32,
    sent_seq: u64,
    sent_resize_gen: u64,
}

/// Strictly serialized single-actor task owning one persistent PTY window (via `AsyncFd`).
/// Zero unbounded `.await` sends inside this actor: slow/disconnected subscribers are pruned
/// immediately and never stall PTY I/O, input echo, or other attached devices.
#[allow(clippy::too_many_arguments)]
pub(crate) async fn run_window_actor(
    window_id: WindowId,
    pty_fd: AsyncFd<OwnedFd>,
    child_pid: Option<u32>,
    mut term: DualTrackTerminal,
    mut agent: AgentDetector,
    osc7577_token: Option<String>,
    mut resume_tracker: ResumeTracker,
    persist_meta: Arc<SyncRwLock<WindowPersistMeta>>,
    has_osc7_cwd: Arc<AtomicBool>,
    session_store: Option<Arc<SessionStore>>,
    shutdown_cancel: CancellationToken,
    mut cmd_rx: mpsc::Receiver<WindowCommand>,
    info_shared: Arc<RwLock<WindowInfo>>,
    events_tx: broadcast::Sender<HostEvent>,
    windows_map: Arc<RwLock<HashMap<WindowId, WindowHandle>>>,
) {
    let raw_fd = pty_fd.as_raw_fd();
    let mut subs: HashMap<u64, Subscriber> = HashMap::new();
    let mut active_sub_id: Option<u64> = None;
    let mut last_input_client_id: Option<NodeId> =
        info_shared.read().await.active_controller.clone();
    let mut poll_interval = tokio::time::interval(Duration::from_millis(1200));
    let mut pending_flush_deadline: Option<tokio::time::Instant> = None;
    let mut read_buf = [0u8; 8192];
    let mut input_queue: VecDeque<u8> = VecDeque::new();
    let mut pending_title: Option<(String, tokio::time::Instant)> = None;
    let mut pending_cpr_until: Option<Instant> = None;
    let mut last_client_in_band_resize: Option<(u16, u16, Instant)> = None;
    let mut color_cache = ColorQueryCache::new();
    let mut frozen_for_upgrade = false;
    let mut shutting_down = false;
    let mut saw_non_shell_after_restore = false;
    // Non-blocking channels carrying async `detect_git_branch` & foreground poll results
    // from detached `spawn_blocking` tasks so slow/hung NFS mounts NEVER freeze `WindowActor`!
    let (git_tx, mut git_rx) = mpsc::channel::<(String, Option<String>)>(4);
    let (poll_tx, mut poll_rx) = mpsc::channel::<WindowPollResult>(2);
    let mut poll_in_flight = false;
    let mut poll_requested_early = false;

    loop {
        let has_pending_input = !input_queue.is_empty();
        let has_pending_title = pending_title.is_some();
        let title_deadline = pending_title
            .as_ref()
            .map(|(_, at)| *at)
            .unwrap_or_else(|| tokio::time::Instant::now() + Duration::from_secs(3600));
        let has_pending_flush = subs.values().any(|s| {
            (s.sent_seq < term.seq() && s.credits > 0)
                || (s.sent_resize_gen < term.resize_gen()
                    && (s.credits > 0
                        || term
                            .next_resize_after(s.sent_seq, s.sent_resize_gen)
                            .is_some_and(|ev| ev.seq == s.sent_seq)))
        });
        let flush_deadline = if has_pending_flush {
            *pending_flush_deadline
                .get_or_insert_with(|| tokio::time::Instant::now() + FLUSH_RETRY_DELAY)
        } else {
            pending_flush_deadline = None;
            tokio::time::Instant::now() + Duration::from_secs(3600)
        };

        tokio::select! {
            biased;

            _ = shutdown_cancel.cancelled() => {
                shutting_down = true;
                if let Some(pid) = child_pid
                    && pid > 1
                {
                    unsafe {
                        libc::kill(-(pid as libc::pid_t), libc::SIGHUP);
                    }
                    register_orphan_pid(pid);
                }
                break;
            }

            Some(cmd) = cmd_rx.recv() => {
                match cmd {
                    WindowCommand::FreezeForUpgrade { reply } => {
                        // Drain bounded immediately available bytes (<= 64 KiB) AND apply their
                        // OSC events to `agent` + `info_shared` so final events aren't lost!
                        let mut tail_batch = Vec::new();
                        while tail_batch.len() < 64 * 1024 {
                            let n = unsafe {
                                libc::read(
                                    raw_fd,
                                    read_buf.as_mut_ptr() as *mut libc::c_void,
                                    read_buf.len(),
                                )
                            };
                            if n > 0 {
                                tail_batch.extend_from_slice(&read_buf[..n as usize]);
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
                        if !tail_batch.is_empty() {
                            let (_range, signals) = term.process_pty_bytes(&tail_batch);
                            let mut info = info_shared.write().await;
                            info.last_activity_at = Utc::now().timestamp();
                            for sig in signals {
                                match sig {
                                    OscEvent::Title(t) => {
                                        let clean = normalize_osc_title(&t);
                                        if !clean.is_empty() {
                                            info.title = clean;
                                        }
                                    }
                                    OscEvent::Cwd(c) => {
                                        has_osc7_cwd.store(true, Ordering::Release);
                                        info.cwd = Some(c);
                                    }
                                    OscEvent::Progress(p) => info.progress = p,
                                    OscEvent::ProgramStatus(r) => {
                                        agent.on_program_status(r);
                                    }
                                    OscEvent::ProgramResume(raw_body) => {
                                        process_osc7577_event(
                                            &raw_body,
                                            osc7577_token.as_deref(),
                                            child_pid,
                                            &mut resume_tracker,
                                        );
                                    }
                                    OscEvent::Notification(n) => {
                                        agent.on_osc_notification(n);
                                    }
                                    OscEvent::ShellIntegration(m) => {
                                        if let ShellMarker::CommandEnd { exit_code: Some(code) } = m {
                                            info.last_command_exit_code = Some(code);
                                        }
                                        agent.on_osc_133(m);
                                    }
                                    _ => {}
                                }
                            }
                            info.agent = agent.info().clone();
                            sync_opt_label(&mut info.labels, LABEL_AGENT_TITLE, agent.title());
                        }
                        sync_persist_meta(&persist_meta, &resume_tracker);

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
                                osc7577_token: osc7577_token.clone(),
                                resume_handoff: Some(resume_tracker.export_handoff(Instant::now())),
                                in_band_resize: term.in_band_resize_enabled(),
                            }
                        });
                        if res.is_ok() {
                            frozen_for_upgrade = true;
                        }
                        let _ = reply.send(res);
                        if frozen_for_upgrade {
                            break;
                        }
                    }

                    WindowCommand::Attach {
                        client_id,
                        sub_id,
                        lane,
                        sink,
                        cols,
                        rows,
                        last_seq,
                        resume_epoch,
                        take_control,
                    } => {
                        if !subs.contains_key(&sub_id) && subs.len() >= MAX_SUBSCRIBERS_PER_WINDOW {
                            warn!(window_id = %window_id, "rejecting attach: max subscribers ({MAX_SUBSCRIBERS_PER_WINDOW}) reached");
                            continue;
                        }

                        // Check existing subscriber FIRST so passive `0x0` or stale resync attaches
                        // never clobber previously confirmed explicit dimensions.
                        let (eff_cols, eff_rows, dims_valid, dims_explicit) = if !take_control
                            && let Some(existing) = subs.get(&sub_id)
                            && existing.dims_explicit
                            && existing.dims_valid
                        {
                            (existing.cols, existing.rows, true, true)
                        } else if cols == 0 || rows == 0 {
                            (0, 0, false, false)
                        } else {
                            let (c, r) = clamp_terminal_size(cols, rows);
                            (c, r, true, take_control)
                        };

                        let is_virgin_window =
                            active_sub_id.is_none() && last_input_client_id.is_none();
                        let is_returning_owner = last_input_client_id.as_ref().is_some_and(|owner| {
                            if active_sub_id.is_none() {
                                same_client_identity(owner, &client_id)
                            } else {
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
                            if take_control
                                && dims_valid
                                && (eff_cols != prev_cols || eff_rows != prev_rows)
                            {
                                info!(
                                    window_id = %window_id,
                                    trigger = "attach",
                                    client_id = %client_id,
                                    old_cols = prev_cols,
                                    old_rows = prev_rows,
                                    new_cols = eff_cols,
                                    new_rows = eff_rows,
                                    old_controller = ?prev_controller,
                                    "terminal ownership/resize update"
                                );
                                if let Err(e) = resize_pty_fd(raw_fd, eff_cols, eff_rows) {
                                    warn!(window_id = %window_id, "resize_pty_fd failed on attach: {e}");
                                }
                                apply_resize(
                                    &window_id,
                                    &mut term,
                                    eff_cols,
                                    eff_rows,
                                    Some(client_id.clone()),
                                    &info_shared,
                                    &mut subs,
                                    &mut active_sub_id,
                                    &events_tx,
                                    &session_store,
                                )
                                .await;
                                maybe_synthesize_in_band_resize(
                                    &term,
                                    raw_fd,
                                    eff_cols,
                                    eff_rows,
                                    &last_client_in_band_resize,
                                    &mut input_queue,
                                );
                            } else {
                                update_controller_and_notify(
                                    &window_id,
                                    &mut term,
                                    Some(client_id.clone()),
                                    &info_shared,
                                    &mut subs,
                                    &mut active_sub_id,
                                    &events_tx,
                                    None,
                                )
                                .await;
                            }
                        }

                        // Only allow fast-resume if `last_seq` is inside the ring AND no resize
                        // happened at or after `last_seq` (otherwise degrade cleanly to full snapshot!).
                        let can_fast_resume = resume_epoch == Some(term.epoch())
                            && last_seq.is_some_and(|s| {
                                !term.has_resize_at_or_after(s)
                                    && term.read_ring_from_bounded(s, 1).is_some()
                            });

                        let sent_resize_gen = term.resize_gen();
                        let (attach_ok, initial_sent_seq) = if can_fast_resume {
                            let from = last_seq.unwrap_or_else(|| term.seq());
                            let controller = info_shared.read().await.active_controller.clone();
                            let ok = send_control_bounded(
                                &sink,
                                (
                                    lane,
                                    AppMessage::TerminalResizeMarker {
                                        window_id: window_id.clone(),
                                        epoch: term.epoch(),
                                        seq: from,
                                        resize_gen: sent_resize_gen,
                                        cols: term.cols(),
                                        rows: term.rows(),
                                        active_controller: controller,
                                    },
                                ),
                            )
                            .await;
                            // Leave delta streaming to `flush_subscriber` immediately below so
                            // credit accounting and non-blocking `try_send` are strictly enforced!
                            (ok, from)
                        } else {
                            let init_vt_bytes = term.build_atomic_snapshot_vt();
                            let controller = info_shared.read().await.active_controller.clone();
                            let seq = term.seq();
                            let ok = send_control_bounded(
                                &sink,
                                (
                                    lane,
                                    AppMessage::TerminalSnapshot {
                                        window_id: window_id.clone(),
                                        epoch: term.epoch(),
                                        seq,
                                        resize_gen: sent_resize_gen,
                                        cols: term.cols(),
                                        rows: term.rows(),
                                        active_controller: controller,
                                        init_vt_bytes,
                                        resync: false,
                                    },
                                ),
                            )
                            .await;
                            (ok, seq)
                        };

                        if attach_ok {
                            subs.insert(
                                sub_id,
                                Subscriber {
                                    sink,
                                    lane,
                                    cols: eff_cols,
                                    rows: eff_rows,
                                    dims_explicit,
                                    dims_valid,
                                    credits: INITIAL_SUBSCRIBER_CREDITS,
                                    sent_seq: initial_sent_seq,
                                    sent_resize_gen,
                                },
                            );
                            if can_fast_resume && initial_sent_seq < term.seq() {
                                flush_subscriber(
                                    &window_id,
                                    sub_id,
                                    &mut term,
                                    &mut subs,
                                    &mut active_sub_id,
                                    &info_shared,
                                )
                                .await;
                            }
                        } else {
                            remove_subscriber(sub_id, &mut subs, &mut active_sub_id);
                        }
                    }

                    WindowCommand::Detach { sub_id } => {
                        remove_subscriber(sub_id, &mut subs, &mut active_sub_id);
                    }

                    WindowCommand::Input { client_id, sub_id, data } => {
                        let expect_cpr = pending_cpr_until
                            .is_some_and(|until| Instant::now() <= until);
                        let genuine_user_input =
                            is_genuine_user_input_with_context(&data, expect_cpr);
                        let is_subscribed = subs.contains_key(&sub_id);
                        if genuine_user_input {
                            let prev_controller = last_input_client_id.clone();
                            let prev_cols = term.cols();
                            let prev_rows = term.rows();
                            let sub_dims = subs
                                .get(&sub_id)
                                .filter(|s| s.dims_valid)
                                .map(|s| (s.cols, s.rows, s.dims_explicit));
                            let controller_changed = active_sub_id != Some(sub_id);
                            let should_resize_dims = sub_dims.and_then(|(c, r, explicit)| {
                                ((c != prev_cols || r != prev_rows)
                                    && (controller_changed || explicit))
                                    .then_some((c, r))
                            });
                            last_input_client_id = Some(client_id.clone());
                            if controller_changed || should_resize_dims.is_some() {
                                if is_subscribed {
                                    active_sub_id = Some(sub_id);
                                } else if controller_changed {
                                    active_sub_id = None;
                                }
                                if let Some((c, r)) = should_resize_dims {
                                    info!(
                                        window_id = %window_id,
                                        trigger = "input",
                                        client_id = %client_id,
                                        old_cols = prev_cols,
                                        old_rows = prev_rows,
                                        new_cols = c,
                                        new_rows = r,
                                        old_controller = ?prev_controller,
                                        "terminal ownership/resize update"
                                    );
                                    if let Err(e) = resize_pty_fd(raw_fd, c, r) {
                                        warn!(window_id = %window_id, "resize_pty_fd failed on input: {e}");
                                    }
                                    apply_resize(
                                        &window_id,
                                        &mut term,
                                        c,
                                        r,
                                        Some(client_id.clone()),
                                        &info_shared,
                                        &mut subs,
                                        &mut active_sub_id,
                                        &events_tx,
                                        &session_store,
                                    )
                                    .await;
                                    maybe_synthesize_in_band_resize(
                                        &term,
                                        raw_fd,
                                        c,
                                        r,
                                        &last_client_in_band_resize,
                                        &mut input_queue,
                                    );
                                } else {
                                    update_controller_and_notify(
                                        &window_id,
                                        &mut term,
                                        Some(client_id.clone()),
                                        &info_shared,
                                        &mut subs,
                                        &mut active_sub_id,
                                        &events_tx,
                                        None,
                                    )
                                    .await;
                                }
                            }
                        }

                        if !data.is_empty() {
                            color_cache.observe_client_input(&data);

                            // When no explicit controller is latched (`active_sub_id == None`),
                            // designate the deterministic lowest `sub_id` as proxy responder so
                            // 2+ passive viewers never create a query blackhole for vim/fzf!
                            let is_proxy_responder = active_sub_id.is_none()
                                && subs.keys().min().copied() == Some(sub_id);
                            let allow_pty_write = genuine_user_input
                                || active_sub_id == Some(sub_id)
                                || is_proxy_responder;
                            if allow_pty_write {
                                let mut cleaned = strip_client_osc7501_replies(&data);
                                if !cleaned.is_empty()
                                    && cleaned.windows(5).any(|w| w == b"\x1b[48;")
                                {
                                    let (stripped, reports) =
                                        strip_in_band_resize_reports(&cleaned);
                                    if !reports.is_empty() {
                                        let allow_csi48 = active_sub_id == Some(sub_id)
                                            && (subs.get(&sub_id).is_some_and(|s| s.dims_explicit)
                                                || reports.iter().all(|&(c, r)| {
                                                    c == term.cols() && r == term.rows()
                                                }));
                                        if allow_csi48 {
                                            if let Some(&(c, r)) = reports
                                                .iter()
                                                .rev()
                                                .find(|&&(c, r)| c > 0 && r > 0)
                                            {
                                                last_client_in_band_resize =
                                                    Some((c, r, Instant::now()));
                                            }
                                        } else {
                                            cleaned = std::borrow::Cow::Owned(stripped);
                                        }
                                    }
                                }
                                if !cleaned.is_empty() {
                                    let avail =
                                        MAX_PTY_INPUT_QUEUE_BYTES.saturating_sub(input_queue.len());
                                    if avail > 0 {
                                        let take = safe_utf8_truncate_len(&cleaned, avail);
                                        if take > 0 {
                                            input_queue.extend(&cleaned[..take]);
                                        }
                                    }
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
                        if cols == 0 || rows == 0 {
                            debug!(
                                window_id = %window_id,
                                client_id = %client_id,
                                sub_id,
                                cols,
                                rows,
                                "ignoring zero-dimension resize request"
                            );
                            continue;
                        }
                        let (cols, rows) = clamp_terminal_size(cols, rows);
                        let is_subscribed = subs.contains_key(&sub_id);
                        if let Some(s) = subs.get_mut(&sub_id) {
                            s.cols = cols;
                            s.rows = rows;
                            s.dims_explicit = true;
                            s.dims_valid = true;
                        }
                        if !is_subscribed && !take_control {
                            continue;
                        }
                        let is_virgin_window =
                            active_sub_id.is_none() && last_input_client_id.is_none();
                        let can_resize = take_control
                            || (is_subscribed
                                && (active_sub_id == Some(sub_id) || is_virgin_window));
                        if can_resize {
                            let prev_cols = term.cols();
                            let prev_rows = term.rows();
                            let controller_changed =
                                active_sub_id != Some(sub_id) || is_virgin_window;
                            if is_subscribed {
                                active_sub_id = Some(sub_id);
                            } else {
                                active_sub_id = None;
                            }
                            if take_control || is_virgin_window {
                                last_input_client_id = Some(client_id.clone());
                            }
                            if cols != prev_cols || rows != prev_rows {
                                if let Err(e) = resize_pty_fd(raw_fd, cols, rows) {
                                    warn!(window_id = %window_id, "resize_pty_fd failed on resize: {e}");
                                }
                                apply_resize(
                                    &window_id,
                                    &mut term,
                                    cols,
                                    rows,
                                    Some(client_id),
                                    &info_shared,
                                    &mut subs,
                                    &mut active_sub_id,
                                    &events_tx,
                                    &session_store,
                                )
                                .await;
                                maybe_synthesize_in_band_resize(
                                    &term,
                                    raw_fd,
                                    cols,
                                    rows,
                                    &last_client_in_band_resize,
                                    &mut input_queue,
                                );
                            } else {
                                if take_control
                                    && let Ok((kc, kr)) = get_pty_winsize(raw_fd)
                                    && (kc, kr) != (cols, rows)
                                {
                                    warn!(
                                        window_id = %window_id,
                                        kernel_cols = kc,
                                        kernel_rows = kr,
                                        target_cols = cols,
                                        target_rows = rows,
                                        "kernel PTY winsize drifted; re-issuing TIOCSWINSZ"
                                    );
                                    if let Err(e) = resize_pty_fd(raw_fd, cols, rows) {
                                        warn!(window_id = %window_id, "resize_pty_fd re-issue failed: {e}");
                                    }
                                    maybe_synthesize_in_band_resize(
                                        &term,
                                        raw_fd,
                                        cols,
                                        rows,
                                        &last_client_in_band_resize,
                                        &mut input_queue,
                                    );
                                }
                                if take_control || controller_changed {
                                    update_controller_and_notify(
                                        &window_id,
                                        &mut term,
                                        Some(client_id),
                                        &info_shared,
                                        &mut subs,
                                        &mut active_sub_id,
                                        &events_tx,
                                        if take_control && is_subscribed {
                                            Some(sub_id)
                                        } else {
                                            None
                                        },
                                    )
                                    .await;
                                }
                            }
                        }
                    }

                    WindowCommand::Credit { sub_id, credits } => {
                        if let Some(sub) = subs.get_mut(&sub_id) {
                            sub.credits = sub
                                .credits
                                .saturating_add(credits)
                                .min(MAX_SUBSCRIBER_CREDITS);
                        }
                        flush_subscriber(
                            &window_id,
                            sub_id,
                            &mut term,
                            &mut subs,
                            &mut active_sub_id,
                            &info_shared,
                        )
                        .await;
                    }

                    WindowCommand::PatchLabels { mut patch, reply } => {
                        patch.set.retain(|k, _| !is_runtime_label(k));
                        patch.remove.retain(|k| !is_runtime_label(k));
                        let (res, labels_changed) = {
                            let mut info = info_shared.write().await;
                            match patch.validate_for(&info.labels) {
                                Ok(()) => {
                                    let prev = info.labels.clone();
                                    patch.apply(&mut info.labels);
                                    let changed = info.labels != prev;
                                    (Ok(info.clone()), changed)
                                }
                                Err(e) => (Err(e), false),
                            }
                        };
                        if let Ok(ref updated) = res {
                            let _ = events_tx.send(HostEvent::WindowUpserted(updated.clone()));
                            if labels_changed {
                                mark_session_dirty(&session_store);
                            }
                        }
                        let _ = reply.send(res);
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
                                if send_control_bounded(&sink, msg).await {
                                    Ok(())
                                } else {
                                    Err(ProtoError::Internal(
                                        "active client busy or disconnected".into(),
                                    ))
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
                        {
                            let mut info = info_shared.write().await;
                            info.exited = true;
                        }
                        if let Some(pid) = child_pid
                            && pid > 1
                        {
                            unsafe {
                                libc::kill(-(pid as libc::pid_t), libc::SIGHUP);
                            }
                            tokio::spawn(async move {
                                for attempt in 0..40 {
                                    if !matches!(try_reap_child_status(pid), ReapOutcome::Running) {
                                        return;
                                    }
                                    if attempt == 15 {
                                        unsafe {
                                            libc::kill(-(pid as libc::pid_t), libc::SIGTERM);
                                        }
                                    } else if attempt == 30 {
                                        unsafe {
                                            libc::kill(-(pid as libc::pid_t), libc::SIGKILL);
                                        }
                                    }
                                    tokio::time::sleep(Duration::from_millis(25)).await;
                                }
                                // Register stubborn PID for targeted reaping (NEVER call waitpid(-1)!).
                                register_orphan_pid(pid);
                            });
                        }
                        break;
                    }
                }
            }

            Some((cwd_for_git, branch)) = git_rx.recv() => {
                let updated = {
                    let mut info = info_shared.write().await;
                    if info.cwd.as_deref() == Some(cwd_for_git.as_str())
                        && sync_opt_label(&mut info.labels, LABEL_GIT_BRANCH, branch.as_deref())
                    {
                        Some(info.clone())
                    } else {
                        None
                    }
                };
                if let Some(snap) = updated {
                    let _ = events_tx.send(HostEvent::WindowUpserted(snap));
                }
            }

            writable = pty_fd.writable(), if has_pending_input => {
                if let Ok(mut guard) = writable
                    && !drain_pty_input_nonblocking(raw_fd, &mut input_queue)
                {
                    guard.clear_ready();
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
                            eof_or_closed = true;
                            break;
                        }
                    }
                }

                if !batch.is_empty() {
                    let (_range, signals) = term.process_pty_bytes(&batch);
                    let now = Utc::now().timestamp();
                    let mut meta_changed = false;
                    let mut cwd_changed = false;
                    let mut resume_changed = false;
                    let mut saw_prompt_start = false;
                    let mut saw_command_end = false;
                    let mut pty_replies: Vec<Vec<u8>> = Vec::new();
                    let mut new_cwd_for_git: Option<String> = None;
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
                                    has_osc7_cwd.store(true, Ordering::Release);
                                    if info.cwd.as_deref() != Some(c.as_str()) {
                                        info.cwd = Some(c.clone());
                                        meta_changed = true;
                                        cwd_changed = true;
                                    }
                                    // Defer `detect_git_branch` outside `info_shared` write lock
                                    // via `spawn_blocking` so slow NFS never blocks `list_windows`!
                                    new_cwd_for_git = Some(c.clone());
                                }
                                OscEvent::Progress(p) if info.progress != *p => {
                                    info.progress = *p;
                                    meta_changed = true;
                                }
                                OscEvent::ShellIntegration(marker) => match marker {
                                    ShellMarker::CommandEnd { exit_code } => {
                                        saw_command_end = true;
                                        if let Some(code) = *exit_code
                                            && info.last_command_exit_code != Some(code)
                                        {
                                            info.last_command_exit_code = Some(code);
                                            meta_changed = true;
                                        }
                                        if info.progress.take().is_some() {
                                            meta_changed = true;
                                        }
                                    }
                                    ShellMarker::PromptStart => {
                                        saw_prompt_start = true;
                                        if info.progress.take().is_some() {
                                            meta_changed = true;
                                        }
                                    }
                                    _ => {}
                                },
                                OscEvent::ProgramStatusQuery(terminator) => {
                                    pty_replies.push(format_osc7501_probe_reply(*terminator));
                                }
                                OscEvent::ColorQuery { code, terminator } if subs.is_empty() => {
                                    pty_replies.push(color_cache.format_reply(*code, *terminator));
                                }
                                OscEvent::CprQuery => {
                                    pending_cpr_until = Some(Instant::now() + CPR_EXPECT_WINDOW);
                                }
                                _ => {}
                            }
                        }
                    }

                    if let Some(cwd_path) = new_cwd_for_git {
                        let tx = git_tx.clone();
                        tokio::spawn(async move {
                            let cwd_clone = cwd_path.clone();
                            let branch = tokio::task::spawn_blocking(move || {
                                detect_git_branch(&cwd_clone)
                            })
                            .await
                            .ok()
                            .flatten();
                            let _ = tx.try_send((cwd_path, branch));
                        });
                    }

                    if !pty_replies.is_empty() {
                        for reply in pty_replies {
                            let avail =
                                MAX_PTY_INPUT_QUEUE_BYTES.saturating_sub(input_queue.len());
                            if avail >= reply.len() {
                                input_queue.extend(reply);
                            }
                        }
                        drain_pty_input_nonblocking(raw_fd, &mut input_queue);
                    }
                    // Process OSC 7577 outside `info_shared.write()` so SHA-256 + kernel subtree
                    // verification never contend with concurrent `list_windows` snapshots.
                    for sig in &signals {
                        if let OscEvent::ProgramResume(raw_body) = sig {
                            resume_changed |= process_osc7577_event(
                                raw_body,
                                osc7577_token.as_deref(),
                                child_pid,
                                &mut resume_tracker,
                            );
                        }
                    }

                    if resume_changed {
                        sync_persist_meta(&persist_meta, &resume_tracker);
                        mark_session_dirty(&session_store);
                    } else if cwd_changed {
                        mark_session_dirty(&session_store);
                    }
                    let trigger_early_poll = (saw_prompt_start && resume_tracker.has_entries())
                        || ((saw_prompt_start || saw_command_end) && agent.has_active_l2_agent());
                    if trigger_early_poll && let Some(pid) = child_pid {
                        if poll_in_flight {
                            poll_requested_early = true;
                        } else {
                            poll_in_flight = true;
                            spawn_window_poll(
                                pid,
                                raw_fd,
                                term.cwd().map(str::to_string),
                                info_shared.read().await.cwd.clone(),
                                resume_tracker.tracked_pids(),
                                poll_tx.clone(),
                            );
                        }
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
                        flush_subscriber(
                            &window_id,
                            sid,
                            &mut term,
                            &mut subs,
                            &mut active_sub_id,
                            &info_shared,
                        )
                        .await;
                    }
                }

                if eof_or_closed {
                    let mut exit_code = None;
                    if let Some(pid) = child_pid {
                        let mut still_running = false;
                        for _ in 0..20 {
                            match try_reap_child_status(pid) {
                                ReapOutcome::Exited(code) => {
                                    exit_code = Some(code);
                                    still_running = false;
                                    break;
                                }
                                ReapOutcome::NoChild => {
                                    still_running = false;
                                    break;
                                }
                                ReapOutcome::Running => {
                                    still_running = true;
                                    tokio::time::sleep(Duration::from_millis(10)).await;
                                }
                            }
                        }
                        if still_running {
                            register_orphan_pid(pid);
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
                        mark_session_dirty(&session_store);
                    }
                }
            }

            _ = tokio::time::sleep_until(flush_deadline), if has_pending_flush => {
                pending_flush_deadline = None;
                let needs_flush: Vec<u64> = subs
                    .iter()
                    .filter(|(_, s)| {
                        (s.sent_seq < term.seq() && s.credits > 0)
                            || (s.sent_resize_gen < term.resize_gen()
                                && (s.credits > 0
                                    || term
                                        .next_resize_after(s.sent_seq, s.sent_resize_gen)
                                        .is_some_and(|ev| ev.seq == s.sent_seq)))
                    })
                    .map(|(&id, _)| id)
                    .collect();
                for sid in needs_flush {
                    flush_subscriber(
                        &window_id,
                        sid,
                        &mut term,
                        &mut subs,
                        &mut active_sub_id,
                        &info_shared,
                    )
                    .await;
                }
            }

            Some(WindowPollResult {
                fg_info,
                git_branch,
                dead_pids,
            }) = poll_rx.recv() => {
                poll_in_flight = false;
                if fg_info
                    .cmdline
                    .as_deref()
                    .is_some_and(|c| !is_interactive_shell(c))
                {
                    saw_non_shell_after_restore = true;
                }
                let mut resume_changed = resume_tracker.prune_dead(&dead_pids);
                if resume_tracker.has_grace()
                    && saw_non_shell_after_restore
                    && fg_info.cmdline.as_deref().is_some_and(is_interactive_shell)
                {
                    resume_changed |= resume_tracker.clear_grace();
                }
                if resume_changed {
                    sync_persist_meta(&persist_meta, &resume_tracker);
                    mark_session_dirty(&session_store);
                }

                let bottom = term.bottom_text(5);
                if agent.on_poll_tick_with_agent(
                    fg_info.cmdline.as_deref(),
                    fg_info.detected_agent,
                    &bottom,
                ) {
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
                let mut cwd_changed = false;
                {
                    let mut info = info_shared.write().await;
                    let prev_was_non_shell = info
                        .foreground_process
                        .as_deref()
                        .map(|p| !is_interactive_shell(p))
                        .unwrap_or(false);
                    let now_is_shell = fg_info
                        .cmdline
                        .as_deref()
                        .map(is_interactive_shell)
                        .unwrap_or(true);
                    if prev_was_non_shell
                        && now_is_shell
                        && (term.progress().is_some() || info.progress.is_some())
                    {
                        term.clear_progress();
                        info.progress = None;
                        changed = true;
                    }
                    if info.foreground_process != fg_info.cmdline {
                        info.foreground_process = fg_info.cmdline;
                        changed = true;
                    }
                    if term.cwd().is_none()
                        && fg_info.cwd.is_some()
                        && info.cwd != fg_info.cwd
                    {
                        info.cwd = fg_info.cwd;
                        changed = true;
                        cwd_changed = true;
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
                if cwd_changed {
                    mark_session_dirty(&session_store);
                }
                if poll_requested_early {
                    poll_requested_early = false;
                    if let Some(pid) = child_pid
                        && (resume_tracker.has_entries() || agent.has_active_l2_agent())
                    {
                        poll_in_flight = true;
                        spawn_window_poll(
                            pid,
                            raw_fd,
                            term.cwd().map(str::to_string),
                            info_shared.read().await.cwd.clone(),
                            resume_tracker.tracked_pids(),
                            poll_tx.clone(),
                        );
                    }
                }
            }

            _ = poll_interval.tick() => {
                reap_orphan_pids();
                if resume_tracker.expire_grace_if_needed(Instant::now()) {
                    sync_persist_meta(&persist_meta, &resume_tracker);
                    mark_session_dirty(&session_store);
                }
                if let Some(pid) = child_pid {
                    if let ReapOutcome::Exited(code) = try_reap_child_status(pid) {
                        {
                            let mut info = info_shared.write().await;
                            info.exited = true;
                            info.exit_code = Some(code);
                        }
                        break;
                    }
                    if !poll_in_flight {
                        poll_in_flight = true;
                        spawn_window_poll(
                            pid,
                            raw_fd,
                            term.cwd().map(str::to_string),
                            info_shared.read().await.cwd.clone(),
                            resume_tracker.tracked_pids(),
                            poll_tx.clone(),
                        );
                    }
                }
            }
        }
    }

    if frozen_for_upgrade || shutting_down {
        return;
    }

    {
        let mut map = windows_map.write().await;
        map.remove(&window_id);
    }
    mark_session_dirty(&session_store);
    let _ = events_tx.send(HostEvent::WindowRemoved {
        window_id: window_id.clone(),
    });
    let exit_code = info_shared.read().await.exit_code;
    for sub in subs.values() {
        let _ = send_control_bounded(
            &sub.sink,
            (
                sub.lane,
                AppMessage::TerminalClosed {
                    window_id: window_id.clone(),
                    exit_code,
                },
            ),
        )
        .await;
    }
    info!("window {} terminated (exit={:?})", window_id, exit_code);
}

fn mark_session_dirty(session_store: &Option<Arc<SessionStore>>) {
    if let Some(store) = session_store {
        store.mark_dirty();
    }
}

fn sync_persist_meta(persist_meta: &Arc<SyncRwLock<WindowPersistMeta>>, tracker: &ResumeTracker) {
    let mut guard = persist_meta.write();
    guard.live_resume = tracker.live_resume();
    guard.grace_resume = tracker.grace_pair();
}

/// Cryptographically verifies an incoming OSC 7577 payload and updates `resume_tracker`.
/// For `Set`, runs synchronous kernel process-subtree inspection strictly AFTER MAC passes.
/// For `Clear`, skips OS liveness checks so clean exits emitting `clear=1` before `exit(0)` succeed.
fn process_osc7577_event(
    raw_body: &str,
    osc7577_token: Option<&str>,
    child_pid: Option<u32>,
    resume_tracker: &mut ResumeTracker,
) -> bool {
    let Some(token) = osc7577_token else {
        return false;
    };
    let now_unix = Utc::now().timestamp();
    let Some(report) = verify_osc7577_report(raw_body, token, now_unix) else {
        debug!("rejected invalid or unauthenticated OSC 7577 report");
        return false;
    };
    match report {
        Osc7577Report::Clear { pid, time } => resume_tracker.apply_clear(pid, time),
        Osc7577Report::Set {
            pid,
            time,
            argv,
            cwd,
        } => {
            let Some(root_pid) = child_pid else {
                return false;
            };
            let Some(proc_id) = inspect_process_in_subtree(root_pid, pid) else {
                debug!(
                    pid,
                    root_pid, "rejected OSC 7577 Set from PID outside window process tree"
                );
                return false;
            };
            resume_tracker.apply_set(pid, time, proc_id.start_token, argv, cwd)
        }
    }
}

fn spawn_window_poll(
    pid: u32,
    raw_fd: i32,
    osc_cwd: Option<String>,
    known_cwd: Option<String>,
    tracked_pids: Vec<(u32, Option<u64>)>,
    tx: mpsc::Sender<WindowPollResult>,
) {
    let dup_pty = dup_cloexec_nonblock(raw_fd).ok();
    tokio::spawn(async move {
        let res = tokio::task::spawn_blocking(move || {
            let fd_opt = dup_pty.as_ref().map(|f| f.as_raw_fd());
            let fg_info = inspect_foreground_process_pty(pid, fd_opt);
            drop(dup_pty);
            let eff_cwd = osc_cwd
                .as_deref()
                .or(fg_info.cwd.as_deref())
                .or(known_cwd.as_deref());
            let branch = eff_cwd.and_then(detect_git_branch);
            let dead_pids: Vec<(u32, Option<u64>)> = tracked_pids
                .into_iter()
                .filter(|&(tp, st)| !is_process_alive_with_start_token(tp, st))
                .collect();
            WindowPollResult {
                fg_info,
                git_branch: branch,
                dead_pids,
            }
        })
        .await
        .unwrap_or_default();
        let _ = tx.try_send(res);
    });
}

fn remove_subscriber(
    sub_id: u64,
    subs: &mut HashMap<u64, Subscriber>,
    active_sub_id: &mut Option<u64>,
) {
    subs.remove(&sub_id);
    if *active_sub_id == Some(sub_id) {
        *active_sub_id = None;
    }
}

/// Bounded send helper guaranteeing the window actor NEVER blocks indefinitely on a slow client.
async fn send_control_bounded(sink: &ClientSink, item: (LaneId, AppMessage)) -> bool {
    match sink.try_send(item) {
        Ok(()) => true,
        Err(mpsc::error::TrySendError::Closed(_)) => false,
        Err(mpsc::error::TrySendError::Full(item)) => {
            matches!(
                tokio::time::timeout(ACTOR_CONTROL_SEND_TIMEOUT, sink.send(item)).await,
                Ok(Ok(()))
            )
        }
    }
}

fn safe_utf8_truncate_len(bytes: &[u8], max_len: usize) -> usize {
    if bytes.len() <= max_len {
        return bytes.len();
    }
    if max_len == 0 {
        return 0;
    }
    let mut end = max_len;
    // If we cut inside a UTF-8 continuation sequence (10xxxxxx), back up to the start of the char.
    let mut stepped = 0usize;
    while end > 0 && stepped < 4 && (bytes[end] & 0xC0) == 0x80 {
        end -= 1;
        stepped += 1;
    }
    if end == 0 {
        // Never slice a valid multibyte UTF-8 leader byte in half when `max_len < char_len`.
        if bytes[0] >= 0xC0 { 0 } else { max_len }
    } else {
        end
    }
}

fn maybe_synthesize_in_band_resize(
    term: &DualTrackTerminal,
    raw_fd: i32,
    cols: u16,
    rows: u16,
    last_client_in_band_resize: &Option<(u16, u16, Instant)>,
    input_queue: &mut VecDeque<u8>,
) {
    if !term.in_band_resize_enabled() {
        return;
    }
    if let Some((lc, lr, at)) = *last_client_in_band_resize
        && lc == cols
        && lr == rows
        && at.elapsed() <= IN_BAND_RESIZE_DEDUP_WINDOW
    {
        return;
    }
    let seq = format!("\x1b[48;{rows};{cols};0;0t");
    let avail = MAX_PTY_INPUT_QUEUE_BYTES.saturating_sub(input_queue.len());
    if avail >= seq.len() {
        input_queue.extend(seq.as_bytes());
        drain_pty_input_nonblocking(raw_fd, input_queue);
    }
}

fn drain_pty_input_nonblocking(raw_fd: i32, queue: &mut VecDeque<u8>) -> bool {
    while !queue.is_empty() {
        let (front, _) = queue.as_slices();
        let slice = if front.is_empty() {
            queue.make_contiguous();
            queue.as_slices().0
        } else {
            front
        };
        let n = unsafe { libc::write(raw_fd, slice.as_ptr() as *const libc::c_void, slice.len()) };
        if n > 0 {
            queue.drain(..n as usize);
        } else if n == 0 {
            return false;
        } else {
            let err = std::io::Error::last_os_error();
            if err.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            if err.kind() == std::io::ErrorKind::WouldBlock {
                return false;
            }
            queue.clear();
            return true;
        }
    }
    true
}

#[allow(clippy::too_many_arguments)]
async fn apply_resize(
    window_id: &WindowId,
    term: &mut DualTrackTerminal,
    cols: u16,
    rows: u16,
    controller: Option<NodeId>,
    info_shared: &Arc<RwLock<WindowInfo>>,
    subs: &mut HashMap<u64, Subscriber>,
    active_sub_id: &mut Option<u64>,
    events_tx: &broadcast::Sender<HostEvent>,
    session_store: &Option<Arc<SessionStore>>,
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
    mark_session_dirty(session_store);

    // Only immediately push the ResizeMarker to subscribers already caught up to `seq`;
    // behind subscribers will receive it strictly interleaved at `seq` via `flush_subscriber`!
    let marker = AppMessage::TerminalResizeMarker {
        window_id: window_id.clone(),
        epoch: term.epoch(),
        seq,
        resize_gen,
        cols,
        rows,
        active_controller: controller,
    };
    let targets: Vec<(u64, LaneId, ClientSink)> = subs
        .iter()
        .filter(|(_, s)| s.sent_seq >= seq)
        .map(|(&id, s)| (id, s.lane, s.sink.clone()))
        .collect();
    let mut dead = Vec::new();
    for (sid, lane, sink) in targets {
        if send_control_bounded(&sink, (lane, marker.clone())).await {
            if let Some(s) = subs.get_mut(&sid) {
                s.sent_resize_gen = resize_gen;
            }
        } else if sink.is_closed() {
            dead.push(sid);
        }
    }
    for sid in dead {
        remove_subscriber(sid, subs, active_sub_id);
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
    term: &mut DualTrackTerminal,
    controller: Option<NodeId>,
    info_shared: &Arc<RwLock<WindowInfo>>,
    subs: &mut HashMap<u64, Subscriber>,
    active_sub_id: &mut Option<u64>,
    events_tx: &broadcast::Sender<HostEvent>,
    force_unicast_sub: Option<u64>,
) {
    let changed_snapshot = {
        let mut info = info_shared.write().await;
        if info.active_controller != controller {
            info.active_controller = controller.clone();
            Some(info.clone())
        } else {
            None
        }
    };

    if let Some(updated) = changed_snapshot {
        let resize_gen = term.bump_controller_gen();
        let seq = term.seq();
        let _ = events_tx.send(HostEvent::WindowUpserted(updated));

        let marker = AppMessage::TerminalResizeMarker {
            window_id: window_id.clone(),
            epoch: term.epoch(),
            seq,
            resize_gen,
            cols: term.cols(),
            rows: term.rows(),
            active_controller: controller,
        };
        let targets: Vec<(u64, LaneId, ClientSink)> = subs
            .iter()
            .filter(|(_, s)| s.sent_seq >= seq)
            .map(|(&id, s)| (id, s.lane, s.sink.clone()))
            .collect();
        let mut dead = Vec::new();
        for (sid, lane, sink) in targets {
            if send_control_bounded(&sink, (lane, marker.clone())).await {
                if let Some(s) = subs.get_mut(&sid) {
                    s.sent_resize_gen = resize_gen;
                }
            } else if sink.is_closed() {
                dead.push(sid);
            }
        }
        for sid in dead {
            remove_subscriber(sid, subs, active_sub_id);
        }
    } else if let Some(req_sid) = force_unicast_sub {
        let seq = term.seq();
        let target = subs
            .get(&req_sid)
            .map(|s| (s.sent_seq >= seq, s.lane, s.sink.clone()));
        if let Some((caught_up, lane, sink)) = target {
            if caught_up {
                let resize_gen = term.resize_gen();
                let marker = AppMessage::TerminalResizeMarker {
                    window_id: window_id.clone(),
                    epoch: term.epoch(),
                    seq,
                    resize_gen,
                    cols: term.cols(),
                    rows: term.rows(),
                    active_controller: controller,
                };
                if send_control_bounded(&sink, (lane, marker)).await {
                    if let Some(s) = subs.get_mut(&req_sid) {
                        s.sent_resize_gen = resize_gen;
                    }
                } else if sink.is_closed() {
                    remove_subscriber(req_sid, subs, active_sub_id);
                } else {
                    let _ = term.bump_controller_gen();
                }
            } else {
                let _ = term.bump_controller_gen();
            }
        }
    }
}

pub(crate) fn sync_opt_label(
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

/// Flushes pending terminal bytes and strictly `seq`-interleaved `TerminalResizeMarker`s to a
/// subscriber using bounded ring reads and zero unbounded `.await` sends.
async fn flush_subscriber(
    window_id: &WindowId,
    sub_id: u64,
    term: &mut DualTrackTerminal,
    subs: &mut HashMap<u64, Subscriber>,
    active_sub_id: &mut Option<u64>,
    info_shared: &Arc<RwLock<WindowInfo>>,
) {
    let (mut cursor, mut sent_resize_gen, mut rem_credits, lane, sink) = match subs.get(&sub_id) {
        Some(s) => (
            s.sent_seq,
            s.sent_resize_gen,
            s.credits,
            s.lane,
            s.sink.clone(),
        ),
        None => return,
    };
    if cursor >= term.seq() && sent_resize_gen >= term.resize_gen() {
        return;
    }
    let pending_resize_at_cursor = term
        .next_resize_after(cursor, sent_resize_gen)
        .is_some_and(|ev| ev.seq == cursor);
    if rem_credits == 0 && !pending_resize_at_cursor {
        return;
    }
    // Fast bail-out if the channel is already full (avoids unnecessary ring copies!).
    if sink.capacity() == 0 {
        if sink.is_closed() {
            remove_subscriber(sub_id, subs, active_sub_id);
        }
        return;
    }

    if cursor < term.ring_start_seq() || sent_resize_gen < term.evicted_resize_gen() {
        if rem_credits == 0 {
            return;
        }
        let init_vt_bytes = term.build_atomic_snapshot_vt();
        let controller = info_shared.read().await.active_controller.clone();
        let new_seq = term.seq();
        let new_gen = term.resize_gen();
        let msg = AppMessage::TerminalSnapshot {
            window_id: window_id.clone(),
            epoch: term.epoch(),
            seq: new_seq,
            resize_gen: new_gen,
            cols: term.cols(),
            rows: term.rows(),
            active_controller: controller,
            init_vt_bytes,
            resync: true,
        };
        if send_control_bounded(&sink, (lane, msg)).await {
            if let Some(s) = subs.get_mut(&sub_id) {
                s.sent_seq = new_seq;
                s.sent_resize_gen = new_gen;
                s.credits = s.credits.saturating_sub(1);
            }
        } else if sink.is_closed() {
            remove_subscriber(sub_id, subs, active_sub_id);
        }
        return;
    }

    let mut dead = false;
    while cursor < term.seq() || sent_resize_gen < term.resize_gen() {
        // Check if a resize occurred at or ahead of `cursor`!
        let next_resize = term.next_resize_after(cursor, sent_resize_gen);
        if let Some(ev) = next_resize
            && ev.seq == cursor
        {
            let controller = info_shared.read().await.active_controller.clone();
            let marker = AppMessage::TerminalResizeMarker {
                window_id: window_id.clone(),
                epoch: term.epoch(),
                seq: ev.seq,
                resize_gen: ev.resize_gen,
                cols: ev.cols,
                rows: ev.rows,
                active_controller: controller,
            };
            if sink.try_send((lane, marker)).is_err() {
                if sink.is_closed() {
                    dead = true;
                }
                break;
            }
            sent_resize_gen = ev.resize_gen;
            continue;
        }
        if rem_credits == 0 || cursor >= term.seq() {
            break;
        }

        if cursor >= term.seq() {
            break;
        }

        let max_until_resize = next_resize
            .map(|ev| (ev.seq.saturating_sub(cursor)) as usize)
            .unwrap_or(usize::MAX);
        let max_by_credits = (rem_credits as usize).saturating_mul(STREAM_CHUNK_MAX);
        let budget = max_until_resize.min(max_by_credits).min(512 * 1024);
        let Some(pending) = term.read_ring_from_bounded(cursor, budget) else {
            break;
        };
        if pending.is_empty() {
            break;
        }

        let mut blocked = false;
        for piece in pending.chunks(STREAM_CHUNK_MAX) {
            if rem_credits == 0 {
                blocked = true;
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
                blocked = true;
                break;
            }
            cursor = seq_end;
            rem_credits -= 1;
        }
        if dead || blocked {
            break;
        }
    }

    if dead {
        remove_subscriber(sub_id, subs, active_sub_id);
    } else if let Some(s) = subs.get_mut(&sub_id) {
        s.sent_seq = cursor;
        s.sent_resize_gen = sent_resize_gen;
        s.credits = rem_credits;
    }
}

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
        *pending_title = None;
    } else {
        let deadline = pending_title
            .as_ref()
            .map(|(_, at)| *at)
            .unwrap_or_else(|| now + TITLE_SETTLE_DELAY);
        *pending_title = Some((clean, deadline));
    }
}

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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn safe_utf8_truncate_never_splits_multibyte_chars() {
        let s = "abc你好"; // 3 + 3 + 3 = 9 bytes
        assert_eq!(safe_utf8_truncate_len(s.as_bytes(), 5), 3); // backs up before '你'
        assert_eq!(safe_utf8_truncate_len(s.as_bytes(), 6), 6); // exact end of '你'
        assert_eq!(safe_utf8_truncate_len(s.as_bytes(), 8), 6); // backs up before '好'
        assert_eq!(safe_utf8_truncate_len(s.as_bytes(), 9), 9);
        // Never slices a multibyte UTF-8 leader when max_len is 1..2 bytes.
        assert_eq!(safe_utf8_truncate_len("你好".as_bytes(), 1), 0);
        assert_eq!(safe_utf8_truncate_len("你好".as_bytes(), 2), 0);
        assert_eq!(safe_utf8_truncate_len("你好".as_bytes(), 3), 3);
    }

    #[test]
    fn pending_title_suppresses_transient_commands_without_starving_animations() {
        let t0 = tokio::time::Instant::now();
        let mut pending = None;
        schedule_pending_title("root@host: ~/repo", "ls", t0, &mut pending);
        assert_eq!(pending.as_ref().map(|(s, _)| s.as_str()), Some("ls"));
        schedule_pending_title(
            "root@host: ~/repo",
            "root@host: ~/repo",
            t0 + Duration::from_millis(40),
            &mut pending,
        );
        assert!(pending.is_none());
    }
}

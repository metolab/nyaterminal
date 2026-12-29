//! Single-Actor runner for a Native Agent Session.
//!
//! Mirrors `manager/window_actor.rs`:
//! - Exclusively owns `AgentSessionState` (no inner locks).
//! - Streams credit-gated `AppMessage::AgentSessionEvents` batches on `LaneId::AGENT_STREAM`.
//! - Sends atomic `AppMessage::AgentSessionSnapshot` on cold attach or slow-consumer resync.
//! - Keeps `AgentSessionHandle.info` & host-wide `AgentHostEvent` catalog in sync.

use crate::agent_runtime::driver::{DriverCommand, DriverEvent, DriverHandle};
use crate::agent_runtime::state::AgentSessionState;
use crate::manager::ClientSink;
use nyaterminal_proto::{
    AgentAttachment, AgentHostEvent, AgentQuotaState, AgentSessionId, AgentSessionInfo,
    AgentSessionSnapshot, AppMessage, InteractionReply, LabelPatch, LaneId, ProtoError,
    SequencedAgentEvent,
};
use parking_lot::RwLock as SyncRwLock;
use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::{RwLock, broadcast, mpsc, oneshot};
use tokio_util::sync::CancellationToken;

const INITIAL_CREDITS: u32 = 128;
const MAX_CREDITS: u32 = 512;
const MAX_EVENTS_PER_BATCH: usize = 64;
const CONTROL_SEND_TIMEOUT: Duration = Duration::from_millis(80);
const FLUSH_RETRY_INTERVAL: Duration = Duration::from_millis(60);

/// Metadata snapshotted by `SessionStore` without blocking actor mailboxes.
#[derive(Debug, Clone)]
pub struct AgentPersistMeta {
    pub external_session_id: Option<String>,
    pub title: String,
    pub cwd: String,
    pub epoch: u64,
    pub last_activity_at: i64,
}

#[derive(Clone)]
pub struct AgentSessionHandle {
    pub tx: mpsc::Sender<AgentSessionCommand>,
    pub info: Arc<RwLock<AgentSessionInfo>>,
    pub child_pid: Option<u32>,
    pub persist_meta: Arc<SyncRwLock<AgentPersistMeta>>,
}

pub enum AgentSessionCommand {
    Attach {
        sub_id: u64,
        resume_epoch: Option<u64>,
        last_seq: Option<u64>,
        sink: ClientSink,
    },
    Detach {
        sub_id: u64,
    },
    Credit {
        sub_id: u64,
        credits: u32,
    },
    SendPrompt {
        text: String,
        attachments: Vec<AgentAttachment>,
        steer: bool,
        reply: oneshot::Sender<Result<(), ProtoError>>,
    },
    RespondInteraction {
        reply_payload: InteractionReply,
        reply: oneshot::Sender<Result<(), ProtoError>>,
    },
    SetConfig {
        option_id: String,
        value: String,
        reply: oneshot::Sender<Result<(), ProtoError>>,
    },
    CancelTurn {
        subagent_node_id: Option<String>,
        reply: oneshot::Sender<Result<(), ProtoError>>,
    },
    RefreshQuota {
        reply: oneshot::Sender<Result<AgentQuotaState, ProtoError>>,
    },
    PatchLabels {
        patch: LabelPatch,
        reply: oneshot::Sender<Result<AgentSessionInfo, ProtoError>>,
    },
    Acknowledge {
        reply: oneshot::Sender<()>,
    },
    FreezeForUpgrade {
        reply: oneshot::Sender<AgentSessionSnapshot>,
    },
    Close,
}

struct AgentSubscriber {
    sink: ClientSink,
    sent_seq: u64,
    credits: u32,
}

#[allow(clippy::too_many_arguments)]
pub async fn run_agent_session_actor(
    session_id: AgentSessionId,
    mut state: AgentSessionState,
    driver: DriverHandle,
    mut cmd_rx: mpsc::Receiver<AgentSessionCommand>,
    shared_info: Arc<RwLock<AgentSessionInfo>>,
    persist_meta: Arc<SyncRwLock<AgentPersistMeta>>,
    sessions_map: Arc<RwLock<HashMap<AgentSessionId, AgentSessionHandle>>>,
    agent_events_tx: broadcast::Sender<AgentHostEvent>,
    shutdown_cancel: CancellationToken,
    on_dirty: Arc<dyn Fn() + Send + Sync>,
) {
    let DriverHandle {
        cmd_tx: driver_tx,
        event_rx,
        ..
    } = driver;
    let mut event_rx = Some(event_rx);

    let mut subs: HashMap<u64, AgentSubscriber> = HashMap::new();
    let mut flush_tick = tokio::time::interval(FLUSH_RETRY_INTERVAL);
    flush_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

    let (cancel_ack_tx, mut cancel_ack_rx) = mpsc::channel::<(
        bool,
        Result<(), String>,
        oneshot::Sender<Result<(), ProtoError>>,
    )>(16);

    let mut frozen_for_upgrade = false;
    let mut driver_exited = false;
    let mut close_reason: Option<String> = None;

    loop {
        tokio::select! {
            biased;
            _ = shutdown_cancel.cancelled() => {
                let _ = driver_tx.try_send(DriverCommand::Shutdown);
                return;
            }
            Some((is_root_cancel, res, reply)) = cancel_ack_rx.recv() => {
                match res {
                    Ok(()) => {
                        if is_root_cancel && state.mark_interrupting().is_some() {
                            sync_shared_info(&state, &shared_info, &persist_meta, &agent_events_tx).await;
                            flush_all_subscribers(&session_id, &state, &mut subs).await;
                        }
                        let _ = reply.send(Ok(()));
                    }
                    Err(e) => {
                        let _ = reply.send(Err(ProtoError::Internal(e)));
                    }
                }
            }
            maybe_cmd = cmd_rx.recv() => {
                let Some(cmd) = maybe_cmd else {
                    break;
                };
                match cmd {
                    AgentSessionCommand::Attach { sub_id, resume_epoch, last_seq, sink } => {
                        if state.can_fast_resume(resume_epoch, last_seq) {
                            let cursor = last_seq.unwrap_or(state.seq());
                            subs.insert(sub_id, AgentSubscriber {
                                sink,
                                sent_seq: cursor,
                                credits: INITIAL_CREDITS,
                            });
                            flush_subscriber(&session_id, &state, sub_id, &mut subs).await;
                        } else {
                            let snap = state.build_snapshot();
                            let sent_seq = snap.seq;
                            let ok = send_control_bounded(
                                &sink,
                                LaneId::AGENT_STREAM,
                                AppMessage::AgentSessionSnapshot {
                                    session_id: session_id.clone(),
                                    snapshot: Box::new(snap),
                                    resync: false,
                                },
                            ).await;
                            if ok {
                                subs.insert(sub_id, AgentSubscriber {
                                    sink,
                                    sent_seq,
                                    credits: INITIAL_CREDITS,
                                });
                            }
                        }
                    }
                    AgentSessionCommand::Detach { sub_id } => {
                        subs.remove(&sub_id);
                    }
                    AgentSessionCommand::Credit { sub_id, credits } => {
                        if let Some(sub) = subs.get_mut(&sub_id) {
                            sub.credits = sub.credits.saturating_add(credits).min(MAX_CREDITS);
                        }
                        flush_subscriber(&session_id, &state, sub_id, &mut subs).await;
                    }
                    AgentSessionCommand::SendPrompt { text, attachments, steer, reply } => {
                        let (dtx, drx) = oneshot::channel();
                        if driver_tx.send(DriverCommand::SendPrompt {
                            text,
                            attachments,
                            steer,
                            reply: dtx,
                        }).await.is_err() {
                            let _ = reply.send(Err(ProtoError::Internal("agent driver exited".into())));
                            continue;
                        }
                        tokio::spawn(async move {
                            match drx.await {
                                Ok(Ok(())) => { let _ = reply.send(Ok(())); }
                                Ok(Err(e)) => { let _ = reply.send(Err(ProtoError::Internal(e))); }
                                Err(_) => { let _ = reply.send(Err(ProtoError::Internal("driver dropped prompt reply".into()))); }
                            }
                        });
                    }
                    AgentSessionCommand::RespondInteraction { reply_payload, reply } => {
                        let (dtx, drx) = oneshot::channel();
                        if driver_tx.send(DriverCommand::RespondInteraction {
                            reply_payload,
                            reply: dtx,
                        }).await.is_err() {
                            let _ = reply.send(Err(ProtoError::Internal("agent driver exited".into())));
                            continue;
                        }
                        tokio::spawn(async move {
                            match drx.await {
                                Ok(Ok(())) => { let _ = reply.send(Ok(())); }
                                Ok(Err(e)) => { let _ = reply.send(Err(ProtoError::Internal(e))); }
                                Err(_) => { let _ = reply.send(Err(ProtoError::Internal("driver dropped interaction reply".into()))); }
                            }
                        });
                    }
                    AgentSessionCommand::SetConfig { option_id, value, reply } => {
                        let (dtx, drx) = oneshot::channel();
                        if driver_tx.send(DriverCommand::SetConfig {
                            option_id,
                            value,
                            reply: dtx,
                        }).await.is_err() {
                            let _ = reply.send(Err(ProtoError::Internal("agent driver exited".into())));
                            continue;
                        }
                        tokio::spawn(async move {
                            match drx.await {
                                Ok(Ok(())) => { let _ = reply.send(Ok(())); }
                                Ok(Err(e)) => { let _ = reply.send(Err(ProtoError::Internal(e))); }
                                Err(_) => { let _ = reply.send(Err(ProtoError::Internal("driver dropped config reply".into()))); }
                            }
                        });
                    }
                    AgentSessionCommand::CancelTurn { subagent_node_id, reply } => {
                        let is_root_cancel = subagent_node_id
                            .as_deref()
                            .map(str::trim)
                            .is_none_or(|s| s.is_empty() || s == nyaterminal_proto::ROOT_AGENT_NODE_ID);
                        let (dtx, drx) = oneshot::channel();
                        if driver_tx.send(DriverCommand::CancelTurn {
                            subagent_node_id,
                            reply: dtx,
                        }).await.is_err() {
                            let _ = reply.send(Err(ProtoError::Internal("agent driver exited".into())));
                            continue;
                        }
                        let ack_tx = cancel_ack_tx.clone();
                        tokio::spawn(async move {
                            let res = match drx.await {
                                Ok(r) => r,
                                Err(_) => Err("driver dropped cancel reply".into()),
                            };
                            if let Err(mpsc::error::SendError((_, _, r))) =
                                ack_tx.send((is_root_cancel, res, reply)).await
                            {
                                let _ = r.send(Err(ProtoError::Internal("agent actor exited".into())));
                            }
                        });
                    }
                    AgentSessionCommand::RefreshQuota { reply } => {
                        let (dtx, drx) = oneshot::channel();
                        if driver_tx.send(DriverCommand::RefreshQuota { reply: dtx }).await.is_err() {
                            let _ = reply.send(Err(ProtoError::Internal("agent driver exited".into())));
                            continue;
                        }
                        tokio::spawn(async move {
                            match drx.await {
                                Ok(Ok(q)) => { let _ = reply.send(Ok(q)); }
                                Ok(Err(e)) => { let _ = reply.send(Err(ProtoError::Internal(e))); }
                                Err(_) => { let _ = reply.send(Err(ProtoError::Internal("driver dropped quota reply".into()))); }
                            }
                        });
                    }
                    AgentSessionCommand::PatchLabels { patch, reply } => {
                        if let Some(bad_key) = patch
                            .set
                            .keys()
                            .chain(patch.remove.iter())
                            .find(|k| nyaterminal_proto::is_runtime_label(k))
                        {
                            let _ = reply.send(Err(ProtoError::InvalidArgument(format!(
                                "cannot mutate runtime label '{bad_key}'"
                            ))));
                            continue;
                        }
                        if let Err(e) = patch.validate_for(&state.info().labels) {
                            let _ = reply.send(Err(e));
                            continue;
                        }
                        patch.apply(&mut state.info_mut().labels);
                        let info = state.info().clone();
                        sync_shared_info(&state, &shared_info, &persist_meta, &agent_events_tx).await;
                        on_dirty();
                        let _ = reply.send(Ok(info));
                    }
                    AgentSessionCommand::Acknowledge { reply } => {
                        if state.acknowledge() {
                            sync_shared_info(&state, &shared_info, &persist_meta, &agent_events_tx).await;
                            flush_all_subscribers(&session_id, &state, &mut subs).await;
                        }
                        let _ = reply.send(());
                    }
                    AgentSessionCommand::FreezeForUpgrade { reply } => {
                        let snap = state.build_snapshot();
                        let _ = driver_tx.try_send(DriverCommand::Shutdown);
                        frozen_for_upgrade = true;
                        let _ = reply.send(snap);
                        break;
                    }
                    AgentSessionCommand::Close => {
                        close_reason = Some("closed by client".into());
                        let _ = driver_tx.try_send(DriverCommand::Shutdown);
                        break;
                    }
                }
            }
            maybe_ev = async {
                match event_rx.as_mut() {
                    Some(rx) => rx.recv().await,
                    None => std::future::pending().await,
                }
            } => {
                match maybe_ev {
                    Some(ev) => {
                        let is_exit = matches!(&ev, DriverEvent::Exited { .. });
                        if let DriverEvent::Exited { reason } = &ev {
                            driver_exited = true;
                            close_reason = reason.clone();
                        }
                        let (emitted, info_changed) = state.apply_driver_event(ev);
                        if info_changed {
                            sync_shared_info(&state, &shared_info, &persist_meta, &agent_events_tx).await;
                            on_dirty();
                        }
                        if !emitted.is_empty() {
                            flush_all_subscribers(&session_id, &state, &mut subs).await;
                        }
                        if is_exit {
                            tracing::info!(session_id = %session_id, reason = ?close_reason, "agent driver stream ended");
                        }
                    }
                    None => {
                        event_rx = None;
                        if !driver_exited {
                            driver_exited = true;
                            let (emitted, info_changed) = state.apply_driver_event(DriverEvent::Exited {
                                reason: Some("agent backend disconnected".into()),
                            });
                            if info_changed {
                                sync_shared_info(&state, &shared_info, &persist_meta, &agent_events_tx).await;
                            }
                            if !emitted.is_empty() {
                                flush_all_subscribers(&session_id, &state, &mut subs).await;
                            }
                        }
                    }
                }
            }
            _ = flush_tick.tick() => {
                flush_all_subscribers(&session_id, &state, &mut subs).await;
            }
        }
    }

    if frozen_for_upgrade {
        return;
    }

    sessions_map.write().await.remove(&session_id);
    on_dirty();
    let _ = agent_events_tx.send(AgentHostEvent::SessionRemoved {
        session_id: session_id.clone(),
    });
    for (_, sub) in subs.drain() {
        let _ = send_control_bounded(
            &sub.sink,
            LaneId::AGENT_STREAM,
            AppMessage::AgentSessionClosed {
                session_id: session_id.clone(),
                reason: close_reason.clone(),
            },
        )
        .await;
    }
}

async fn sync_shared_info(
    state: &AgentSessionState,
    shared_info: &Arc<RwLock<AgentSessionInfo>>,
    persist_meta: &Arc<SyncRwLock<AgentPersistMeta>>,
    agent_events_tx: &broadcast::Sender<AgentHostEvent>,
) {
    let info = state.info().clone();
    *shared_info.write().await = info.clone();
    {
        let mut pm = persist_meta.write();
        pm.external_session_id = info.external_session_id.clone();
        pm.title = info.title.clone();
        pm.cwd = info.cwd.clone();
        pm.epoch = info.epoch;
        pm.last_activity_at = info.last_activity_at;
    }
    let _ = agent_events_tx.send(AgentHostEvent::SessionUpserted(info));
}

async fn flush_all_subscribers(
    session_id: &AgentSessionId,
    state: &AgentSessionState,
    subs: &mut HashMap<u64, AgentSubscriber>,
) {
    let ids: Vec<u64> = subs.keys().copied().collect();
    for id in ids {
        flush_subscriber(session_id, state, id, subs).await;
    }
}

async fn flush_subscriber(
    session_id: &AgentSessionId,
    state: &AgentSessionState,
    sub_id: u64,
    subs: &mut HashMap<u64, AgentSubscriber>,
) {
    let Some(sub) = subs.get_mut(&sub_id) else {
        return;
    };
    if sub.sent_seq >= state.seq() {
        return;
    }

    match state.events_after(sub.sent_seq) {
        None => {
            // Subscriber fell behind event ring -> send atomic resync snapshot.
            let snap = state.build_snapshot();
            let new_seq = snap.seq;
            let sink = sub.sink.clone();
            let ok = send_control_bounded(
                &sink,
                LaneId::AGENT_STREAM,
                AppMessage::AgentSessionSnapshot {
                    session_id: session_id.clone(),
                    snapshot: Box::new(snap),
                    resync: true,
                },
            )
            .await;
            if ok {
                if let Some(s) = subs.get_mut(&sub_id) {
                    s.sent_seq = new_seq;
                }
            } else {
                subs.remove(&sub_id);
            }
        }
        Some(pending) => {
            let mut cursor = sub.sent_seq;
            let mut credits = sub.credits;
            let mut dead = false;
            for chunk in pending.chunks(MAX_EVENTS_PER_BATCH) {
                if credits == 0 {
                    break;
                }
                let batch: Vec<SequencedAgentEvent> = chunk.to_vec();
                let last = batch.last().map(|e| e.seq).unwrap_or(cursor);
                match sub.sink.try_send((
                    LaneId::AGENT_STREAM,
                    AppMessage::AgentSessionEvents {
                        session_id: session_id.clone(),
                        epoch: state.epoch(),
                        events: batch,
                    },
                )) {
                    Ok(()) => {
                        cursor = last;
                        credits = credits.saturating_sub(1);
                    }
                    Err(mpsc::error::TrySendError::Full(_)) => break,
                    Err(mpsc::error::TrySendError::Closed(_)) => {
                        dead = true;
                        break;
                    }
                }
            }
            if dead {
                subs.remove(&sub_id);
            } else if let Some(s) = subs.get_mut(&sub_id) {
                s.sent_seq = cursor;
                s.credits = credits;
            }
        }
    }
}

async fn send_control_bounded(sink: &ClientSink, lane: LaneId, msg: AppMessage) -> bool {
    match sink.try_send((lane, msg)) {
        Ok(()) => true,
        Err(mpsc::error::TrySendError::Closed(_)) => false,
        Err(mpsc::error::TrySendError::Full(item)) => {
            tokio::time::timeout(CONTROL_SEND_TIMEOUT, sink.send(item))
                .await
                .is_ok_and(|res| res.is_ok())
        }
    }
}

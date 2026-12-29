use crate::agent_runtime::AgentSessionCommand;
use crate::files::{create_dir, list_dir, list_dir_v2, read_file_range, read_file_range_v2};
use crate::manager::{ClientSink, HostManager, WindowCommand, window_lane};
use nyaterminal_proto::{
    AgentHostEvent, AppMessage, AutoUpgradePolicy, ConflictPolicy, HostEvent, HostRuntimeInfo,
    LaneId, NodeId, PROTOCOL_VERSION, ProtoError, RpcOp, RpcValue, StartUpgradeRequest,
    UpdateChannel, UpdateSource, UpgradeSource, current_arch, current_os_name,
};
use std::path::PathBuf;
use std::sync::Arc;
use tokio::sync::{broadcast, oneshot};
use tokio_util::sync::CancellationToken;

impl HostManager {
    /// Handles an incoming application message on a peer session.
    /// Stateless/read-only heavy RPCs are spawned onto the session's `Semaphore(8)` pool so
    /// slow directory listings or reads never block interactive terminal input or pings, while
    /// uploads remain strictly serialized per `transfer_id` via `TransferRegistry`.
    pub async fn handle_app_message_with_proto(
        &self,
        client_id: &NodeId,
        sub_id: u64,
        peer_proto: u16,
        relay_proto: u16,
        msg: AppMessage,
        sink: ClientSink,
    ) {
        match msg {
            AppMessage::RpcRequest { req_id, op } => {
                let is_bulk_resp = matches!(
                    op,
                    RpcOp::ListDir { .. }
                        | RpcOp::ListDirV2 { .. }
                        | RpcOp::ReadFileRange { .. }
                        | RpcOp::ReadFileRangeV2 { .. }
                        | RpcOp::ReadHistory { .. }
                );
                let resp_lane = if is_bulk_resp && peer_proto >= 4 {
                    LaneId::BULK_RPC
                } else {
                    LaneId::CONTROL
                };

                // Concurrent pool ONLY for stateless / read-only heavy RPCs (NEVER for uploads!).
                let run_concurrent = matches!(
                    op,
                    RpcOp::ListDir { .. }
                        | RpcOp::ListDirV2 { .. }
                        | RpcOp::ReadFileRange { .. }
                        | RpcOp::ReadFileRangeV2 { .. }
                        | RpcOp::ReadHistory { .. }
                        | RpcOp::CreateWindow { .. }
                        | RpcOp::CreateDir { .. }
                        | RpcOp::ListAgentProviders
                        | RpcOp::CreateAgentSession { .. }
                        | RpcOp::RefreshAgentQuota { .. }
                );

                if run_concurrent {
                    let (pending_sem, exec_sem) = self.session_rpc_semaphores(sub_id);
                    // Non-blocking pending cap check prevents HoL blocking the session reader loop
                    // while bounding spawned tasks cleanly; actual execution concurrency (`Semaphore(8)`)
                    // is acquired INSIDE the spawned task!
                    let Ok(pending_permit) = pending_sem.try_acquire_owned() else {
                        let _ = sink.try_send((
                            resp_lane,
                            AppMessage::RpcResponse {
                                req_id,
                                result: Err(ProtoError::Internal(
                                    "too many pending concurrent RPCs for session".into(),
                                )),
                            },
                        ));
                        return;
                    };
                    let mgr = self.clone();
                    tokio::spawn(async move {
                        let _pending_permit = pending_permit;
                        let Ok(_exec_permit) = exec_sem.acquire_owned().await else {
                            return;
                        };
                        let res = mgr.handle_rpc(sub_id, peer_proto, op, sink.clone()).await;
                        let _ = sink
                            .send((
                                resp_lane,
                                AppMessage::RpcResponse {
                                    req_id,
                                    result: res,
                                },
                            ))
                            .await;
                    });
                } else {
                    let res = self.handle_rpc(sub_id, peer_proto, op, sink.clone()).await;
                    let _ = sink
                        .send((
                            resp_lane,
                            AppMessage::RpcResponse {
                                req_id,
                                result: res,
                            },
                        ))
                        .await;
                }
            }
            AppMessage::TerminalAttach {
                window_id,
                cols,
                rows,
                last_seq,
                resume_epoch,
                take_control,
            } => {
                let lane = window_lane(&window_id, peer_proto, relay_proto);
                if let Ok(tx) = self.get_window_tx(&window_id).await {
                    let _ = tx
                        .send(WindowCommand::Attach {
                            client_id: client_id.clone(),
                            sub_id,
                            lane,
                            sink,
                            cols,
                            rows,
                            last_seq,
                            resume_epoch,
                            take_control,
                        })
                        .await;
                } else {
                    let _ = sink
                        .send((
                            lane,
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
                            cols,
                            rows,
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
                self.transfers
                    .push_upload_chunk(sub_id, transfer_id, offset, data, sink, peer_proto)
                    .await;
            }
            AppMessage::FileAbort { transfer_id, .. } => {
                self.transfers.cancel_transfer(sub_id, transfer_id);
            }
            AppMessage::AgentSessionAttach {
                session_id,
                resume_epoch,
                last_seq,
            } => {
                if let Ok(tx) = self.get_agent_session_tx(&session_id).await {
                    let _ = tx
                        .send(AgentSessionCommand::Attach {
                            sub_id,
                            resume_epoch,
                            last_seq,
                            sink,
                        })
                        .await;
                } else {
                    let _ = sink
                        .send((
                            LaneId::AGENT_STREAM,
                            AppMessage::AgentSessionClosed {
                                session_id,
                                reason: Some("agent session not found".into()),
                            },
                        ))
                        .await;
                }
            }
            AppMessage::AgentSessionDetach { session_id } => {
                if let Ok(tx) = self.get_agent_session_tx(&session_id).await {
                    let _ = tx.send(AgentSessionCommand::Detach { sub_id }).await;
                }
            }
            AppMessage::AgentSessionCredit {
                session_id,
                credits,
            } => {
                if let Ok(tx) = self.get_agent_session_tx(&session_id).await {
                    let _ = tx
                        .send(AgentSessionCommand::Credit { sub_id, credits })
                        .await;
                }
            }
            _ => {}
        }
    }

    pub async fn handle_app_message(
        &self,
        client_id: &NodeId,
        sub_id: u64,
        msg: AppMessage,
        sink: ClientSink,
    ) {
        self.handle_app_message_with_proto(client_id, sub_id, 3, 3, msg, sink)
            .await;
    }

    pub(crate) async fn handle_rpc(
        &self,
        sub_id: u64,
        peer_proto: u16,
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
                    .map_err(|_| ProtoError::Internal("window actor closed".into()))??;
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
            RpcOp::ListDirV2 { path, max_entries } => {
                let (listing, truncated) = list_dir_v2(&path, max_entries).await?;
                Ok(RpcValue::DirV2 {
                    requested_path: listing.requested_path,
                    resolved_path: listing.resolved_path,
                    exists: listing.exists,
                    entries: listing.entries,
                    truncated,
                })
            }
            RpcOp::ReadFileRange {
                path,
                offset,
                length,
            } => Ok(RpcValue::FileData(
                read_file_range(&path, offset, length).await?,
            )),
            RpcOp::ReadFileRangeV2 {
                path,
                offset,
                length,
                confined_root,
            } => Ok(RpcValue::FileData(
                read_file_range_v2(&path, offset, length, confined_root.as_deref()).await?,
            )),
            RpcOp::CreateDir { path } => {
                create_dir(&path).await?;
                Ok(RpcValue::Ok)
            }
            RpcOp::StartUpload {
                transfer_id,
                path,
                total_size,
                policy,
            } => {
                let _ = self
                    .transfers
                    .start_upload(sub_id, transfer_id, path, Some(total_size), policy, false)
                    .await?;
                Ok(RpcValue::Ok)
            }
            RpcOp::StartUploadV2 {
                transfer_id,
                path,
                total_size,
                policy,
            } => {
                let (skipped, final_path) = self
                    .transfers
                    .start_upload(sub_id, transfer_id, path, Some(total_size), policy, false)
                    .await?;
                Ok(RpcValue::UploadStarted {
                    skipped,
                    final_path,
                })
            }
            RpcOp::FinishUpload { transfer_id } => {
                let res = self.transfers.finish_upload(sub_id, transfer_id).await?;
                Ok(RpcValue::Upload(res))
            }
            RpcOp::StartDownload {
                transfer_id,
                path,
                offset,
            } => {
                let total_size = self
                    .transfers
                    .start_download(sub_id, transfer_id, path, offset, sink, peer_proto)
                    .await?;
                Ok(RpcValue::DownloadStarted { total_size })
            }
            RpcOp::CancelTransfer { transfer_id } => {
                self.transfers.cancel_transfer(sub_id, transfer_id);
                Ok(RpcValue::Ok)
            }
            RpcOp::SubscribeEvents => {
                // Deduplicate per-session event subscriptions cleanly via `Arc<CancellationToken>`,
                // and monitor `sink.closed()` so idle disconnected clients never leak tasks!
                let cancel = Arc::new(CancellationToken::new());
                if let Some(prev) = self.event_subs.lock().insert(sub_id, cancel.clone()) {
                    prev.cancel();
                }

                let mut rx = self.subscribe_events();
                let snapshot = self.list_windows().await;
                if sink
                    .send((
                        LaneId::EVENTS,
                        AppMessage::EventPush(HostEvent::WindowSnapshot { windows: snapshot }),
                    ))
                    .await
                    .is_err()
                {
                    cancel.cancel();
                    let mut map = self.event_subs.lock();
                    if map
                        .get(&sub_id)
                        .is_some_and(|cur| Arc::ptr_eq(cur, &cancel))
                    {
                        map.remove(&sub_id);
                    }
                    return Ok(RpcValue::Ok);
                }

                let mgr_resync = self.clone();
                let event_subs_ref = self.event_subs.clone();
                tokio::spawn(async move {
                    loop {
                        let ev_res = tokio::select! {
                            _ = cancel.cancelled() => break,
                            _ = sink.closed() => break,
                            res = rx.recv() => res,
                        };
                        match ev_res {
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
                    let mut map = event_subs_ref.lock();
                    if map
                        .get(&sub_id)
                        .is_some_and(|cur| Arc::ptr_eq(cur, &cancel))
                    {
                        map.remove(&sub_id);
                    }
                });
                Ok(RpcValue::Ok)
            }
            RpcOp::GetHostInfo => {
                let info = self.build_host_info().await;
                Ok(RpcValue::HostInfo(info))
            }
            RpcOp::GetHostInfoV2 => {
                let info = self.build_host_info().await;
                let last_rollback = match self.upgrade_ctrl.read().await.clone() {
                    Some(ctrl) => ctrl.last_rollback(),
                    None => None,
                };
                Ok(RpcValue::HostInfoV2 {
                    info,
                    last_rollback,
                })
            }
            RpcOp::PrepareUpgradeUpload {
                transfer_id,
                filename,
                total_size,
            } => {
                let ctrl =
                    self.upgrade_ctrl.read().await.clone().ok_or_else(|| {
                        ProtoError::Internal("upgrade controller unavailable".into())
                    })?;
                let staged_path =
                    ctrl.prepare_staged_upload_path(sub_id, transfer_id, &filename, total_size)?;
                let staged_str = staged_path.to_string_lossy().to_string();
                if let Err(e) = self
                    .transfers
                    .start_upload(
                        sub_id,
                        transfer_id,
                        staged_str.clone(),
                        Some(total_size),
                        ConflictPolicy::Overwrite,
                        true,
                    )
                    .await
                {
                    ctrl.discard_staged_upload_path(sub_id, transfer_id);
                    return Err(e);
                }
                Ok(RpcValue::UpgradeUploadPrepared {
                    staged_path: staged_str,
                })
            }
            RpcOp::StartUpgrade(req) => {
                let ctrl =
                    self.upgrade_ctrl.read().await.clone().ok_or_else(|| {
                        ProtoError::Internal("upgrade controller unavailable".into())
                    })?;
                let resp = ctrl.start_upgrade(req).await?;
                Ok(RpcValue::UpgradeStarted(resp))
            }
            RpcOp::StartUpgradeStagedV2 {
                transfer_id,
                format,
                target_version,
                expected_sha256,
                manifest_json,
                manifest_sig,
                channel,
                force,
                allow_unsigned,
            } => {
                let ctrl =
                    self.upgrade_ctrl.read().await.clone().ok_or_else(|| {
                        ProtoError::Internal("upgrade controller unavailable".into())
                    })?;
                let staged_path = ctrl
                    .peek_staged_upload_path(sub_id, transfer_id)
                    .ok_or_else(|| {
                        ProtoError::NotFound(format!(
                            "no prepared upgrade upload for transfer_id {transfer_id}"
                        ))
                    })?;
                let req = StartUpgradeRequest {
                    target_version,
                    source: UpgradeSource::StagedPush {
                        staged_path: staged_path.to_string_lossy().to_string(),
                        format,
                        manifest_json,
                        manifest_sig,
                        expected_sha256,
                        allow_unsigned,
                    },
                    force,
                };
                let resp = ctrl.start_upgrade_with_opts(req, None, channel).await?;
                // Only untrack after the upgrade job has accepted ownership (so rejected starts
                // still get cleaned up on retry or session disconnect).
                let _ = ctrl.take_staged_upload_path(sub_id, transfer_id);
                Ok(RpcValue::UpgradeStarted(resp))
            }
            RpcOp::CancelUpgrade => {
                let ctrl =
                    self.upgrade_ctrl.read().await.clone().ok_or_else(|| {
                        ProtoError::Internal("upgrade controller unavailable".into())
                    })?;
                ctrl.cancel_upgrade().await?;
                Ok(RpcValue::Ok)
            }
            RpcOp::ListAgentProviders => {
                Ok(RpcValue::AgentProviders(self.list_agent_providers().await))
            }
            RpcOp::ListAgentSessions => {
                Ok(RpcValue::AgentSessions(self.list_agent_sessions().await))
            }
            RpcOp::CreateAgentSession {
                provider,
                cwd,
                model,
                mode,
                effort,
                resume_external_id,
                labels,
            } => {
                let info = self
                    .create_agent_session(
                        provider,
                        cwd,
                        model,
                        mode,
                        effort,
                        resume_external_id,
                        labels,
                    )
                    .await?;
                Ok(RpcValue::AgentSession(info))
            }
            RpcOp::CloseAgentSession { session_id } => {
                self.close_agent_session(&session_id).await?;
                Ok(RpcValue::Ok)
            }
            RpcOp::PatchAgentSessionLabels { session_id, patch } => {
                let info = self.patch_agent_session_labels(&session_id, patch).await?;
                Ok(RpcValue::AgentSession(info))
            }
            RpcOp::AcknowledgeAgentSession { session_id } => {
                self.acknowledge_agent_session(&session_id).await?;
                Ok(RpcValue::Ok)
            }
            RpcOp::SendAgentPrompt {
                session_id,
                text,
                attachments,
                steer,
            } => {
                self.send_agent_prompt(&session_id, text, attachments, steer)
                    .await?;
                Ok(RpcValue::Ok)
            }
            RpcOp::RespondAgentInteraction { session_id, reply } => {
                self.respond_agent_interaction(&session_id, reply).await?;
                Ok(RpcValue::Ok)
            }
            RpcOp::SetAgentConfig {
                session_id,
                option_id,
                value,
            } => {
                self.set_agent_config(&session_id, option_id, value).await?;
                Ok(RpcValue::Ok)
            }
            RpcOp::CancelAgentTurn {
                session_id,
                subagent_node_id,
            } => {
                self.cancel_agent_turn(&session_id, subagent_node_id)
                    .await?;
                Ok(RpcValue::Ok)
            }
            RpcOp::RefreshAgentQuota {
                session_id,
                provider,
            } => {
                let quota = self
                    .refresh_agent_quota(session_id.as_ref(), provider)
                    .await?;
                Ok(RpcValue::AgentQuota(quota))
            }
            RpcOp::SubscribeAgentSessions => {
                let cancel = Arc::new(CancellationToken::new());
                if let Some(prev) = self.agent_event_subs.lock().insert(sub_id, cancel.clone()) {
                    prev.cancel();
                }

                let mut rx = self.subscribe_agent_events();
                let snapshot = self.list_agent_sessions().await;
                if sink
                    .send((
                        LaneId::EVENTS,
                        AppMessage::AgentHostEventPush(AgentHostEvent::SessionSnapshot {
                            sessions: snapshot,
                        }),
                    ))
                    .await
                    .is_err()
                {
                    cancel.cancel();
                    let mut map = self.agent_event_subs.lock();
                    if map
                        .get(&sub_id)
                        .is_some_and(|cur| Arc::ptr_eq(cur, &cancel))
                    {
                        map.remove(&sub_id);
                    }
                    return Ok(RpcValue::Ok);
                }

                let mgr_resync = self.clone();
                let event_subs_ref = self.agent_event_subs.clone();
                tokio::spawn(async move {
                    loop {
                        let ev_res = tokio::select! {
                            _ = cancel.cancelled() => break,
                            _ = sink.closed() => break,
                            res = rx.recv() => res,
                        };
                        match ev_res {
                            Ok(ev) => {
                                if sink
                                    .send((LaneId::EVENTS, AppMessage::AgentHostEventPush(ev)))
                                    .await
                                    .is_err()
                                {
                                    break;
                                }
                            }
                            Err(broadcast::error::RecvError::Lagged(_)) => {
                                let snap = mgr_resync.list_agent_sessions().await;
                                if sink
                                    .send((
                                        LaneId::EVENTS,
                                        AppMessage::AgentHostEventPush(
                                            AgentHostEvent::SessionSnapshot { sessions: snap },
                                        ),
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
                    let mut map = event_subs_ref.lock();
                    if map
                        .get(&sub_id)
                        .is_some_and(|cur| Arc::ptr_eq(cur, &cancel))
                    {
                        map.remove(&sub_id);
                    }
                });
                Ok(RpcValue::Ok)
            }
        }
    }

    async fn build_host_info(&self) -> HostRuntimeInfo {
        if let Some(ctrl) = self.upgrade_ctrl.read().await.clone() {
            ctrl.host_info().await
        } else {
            let exe_path = crate::upgrade::resolve_stable_exe_path()
                .unwrap_or_else(|_| PathBuf::from("nyaterminald"));
            let can_replace = exe_path
                .parent()
                .map(crate::upgrade::is_dir_writable)
                .unwrap_or(false);
            HostRuntimeInfo {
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
            }
        }
    }
}

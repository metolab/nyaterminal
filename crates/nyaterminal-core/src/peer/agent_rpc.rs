use super::{AgentStreamEvent, PeerClient};
use anyhow::{Result, anyhow};
use nyaterminal_proto::{
    AgentAttachment, AgentProviderId, AgentQuotaState, AgentSessionId, AgentSessionInfo,
    AppMessage, InteractionReply, LabelPatch, LaneId, ProviderAvailability, RpcOp, RpcValue,
};
use std::collections::BTreeMap;
use std::sync::atomic::Ordering;
use std::time::Duration;
use tokio::sync::mpsc;

const AGENT_PROVIDER_RPC_TIMEOUT: Duration = Duration::from_secs(30);
const AGENT_CREATE_TIMEOUT: Duration = Duration::from_secs(60);

impl PeerClient {
    pub async fn subscribe_agent_sessions(&self) -> Result<()> {
        match self.rpc(RpcOp::SubscribeAgentSessions).await? {
            RpcValue::Ok => Ok(()),
            other => Err(anyhow!(
                "unexpected subscribe_agent_sessions reply: {other:?}"
            )),
        }
    }

    pub async fn list_agent_providers(&self) -> Result<Vec<ProviderAvailability>> {
        match self
            .rpc_on_lane_with_timeout(
                LaneId::CONTROL,
                RpcOp::ListAgentProviders,
                AGENT_PROVIDER_RPC_TIMEOUT,
            )
            .await?
        {
            RpcValue::AgentProviders(providers) => Ok(providers),
            other => Err(anyhow!("unexpected list_agent_providers reply: {other:?}")),
        }
    }

    pub async fn list_agent_sessions(&self) -> Result<Vec<AgentSessionInfo>> {
        match self.rpc(RpcOp::ListAgentSessions).await? {
            RpcValue::AgentSessions(sessions) => Ok(sessions),
            other => Err(anyhow!("unexpected list_agent_sessions reply: {other:?}")),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn create_agent_session(
        &self,
        provider: AgentProviderId,
        cwd: Option<String>,
        model: Option<String>,
        mode: Option<String>,
        effort: Option<String>,
        resume_external_id: Option<String>,
        labels: BTreeMap<String, String>,
    ) -> Result<AgentSessionInfo> {
        match self
            .rpc_on_lane_with_timeout(
                LaneId::CONTROL,
                RpcOp::CreateAgentSession {
                    provider,
                    cwd,
                    model,
                    mode,
                    effort,
                    resume_external_id,
                    labels,
                },
                AGENT_CREATE_TIMEOUT,
            )
            .await?
        {
            RpcValue::AgentSession(info) => Ok(info),
            other => Err(anyhow!("unexpected create_agent_session reply: {other:?}")),
        }
    }

    pub async fn close_agent_session(&self, session_id: AgentSessionId) -> Result<()> {
        match self.rpc(RpcOp::CloseAgentSession { session_id }).await? {
            RpcValue::Ok => Ok(()),
            other => Err(anyhow!("unexpected close_agent_session reply: {other:?}")),
        }
    }

    pub async fn patch_agent_session_labels(
        &self,
        session_id: AgentSessionId,
        patch: LabelPatch,
    ) -> Result<AgentSessionInfo> {
        match self
            .rpc(RpcOp::PatchAgentSessionLabels { session_id, patch })
            .await?
        {
            RpcValue::AgentSession(info) => Ok(info),
            other => Err(anyhow!(
                "unexpected patch_agent_session_labels reply: {other:?}"
            )),
        }
    }

    pub async fn acknowledge_agent_session(&self, session_id: AgentSessionId) -> Result<()> {
        match self
            .rpc(RpcOp::AcknowledgeAgentSession { session_id })
            .await?
        {
            RpcValue::Ok => Ok(()),
            other => Err(anyhow!(
                "unexpected acknowledge_agent_session reply: {other:?}"
            )),
        }
    }

    pub async fn send_agent_prompt(
        &self,
        session_id: AgentSessionId,
        text: String,
        attachments: Vec<AgentAttachment>,
        steer: bool,
    ) -> Result<()> {
        match self
            .rpc(RpcOp::SendAgentPrompt {
                session_id,
                text,
                attachments,
                steer,
            })
            .await?
        {
            RpcValue::Ok => Ok(()),
            other => Err(anyhow!("unexpected send_agent_prompt reply: {other:?}")),
        }
    }

    pub async fn respond_agent_interaction(
        &self,
        session_id: AgentSessionId,
        reply: InteractionReply,
    ) -> Result<()> {
        match self
            .rpc(RpcOp::RespondAgentInteraction { session_id, reply })
            .await?
        {
            RpcValue::Ok => Ok(()),
            other => Err(anyhow!(
                "unexpected respond_agent_interaction reply: {other:?}"
            )),
        }
    }

    pub async fn set_agent_config(
        &self,
        session_id: AgentSessionId,
        option_id: String,
        value: String,
    ) -> Result<()> {
        match self
            .rpc(RpcOp::SetAgentConfig {
                session_id,
                option_id,
                value,
            })
            .await?
        {
            RpcValue::Ok => Ok(()),
            other => Err(anyhow!("unexpected set_agent_config reply: {other:?}")),
        }
    }

    pub async fn cancel_agent_turn(
        &self,
        session_id: AgentSessionId,
        subagent_node_id: Option<String>,
    ) -> Result<()> {
        match self
            .rpc(RpcOp::CancelAgentTurn {
                session_id,
                subagent_node_id,
            })
            .await?
        {
            RpcValue::Ok => Ok(()),
            other => Err(anyhow!("unexpected cancel_agent_turn reply: {other:?}")),
        }
    }

    pub async fn refresh_agent_quota(
        &self,
        session_id: Option<AgentSessionId>,
        provider: AgentProviderId,
    ) -> Result<AgentQuotaState> {
        match self
            .rpc_on_lane_with_timeout(
                LaneId::CONTROL,
                RpcOp::RefreshAgentQuota {
                    session_id,
                    provider,
                },
                AGENT_PROVIDER_RPC_TIMEOUT,
            )
            .await?
        {
            RpcValue::AgentQuota(quota) => Ok(quota),
            other => Err(anyhow!("unexpected refresh_agent_quota reply: {other:?}")),
        }
    }

    pub async fn attach_agent_session(
        &self,
        session_id: AgentSessionId,
        resume_epoch: Option<u64>,
        last_seq: Option<u64>,
    ) -> Result<(u64, mpsc::Receiver<AgentStreamEvent>)> {
        if self.is_closed() {
            return Err(anyhow!("connection closed"));
        }
        let attach_id = self.next_attach_id.fetch_add(1, Ordering::Relaxed);
        // Capacity 1024 exceeds daemon `MAX_CREDITS` (512), mathematically guaranteeing the
        // peer `reader_task` can never deadlock awaiting `agent_subs` delivery.
        let (tx, rx) = mpsc::channel(1024);
        self.agent_subs
            .lock()
            .insert(session_id.clone(), (attach_id, tx));

        if self
            .ctrl_tx
            .send((
                LaneId::CONTROL,
                AppMessage::AgentSessionAttach {
                    session_id: session_id.clone(),
                    resume_epoch,
                    last_seq,
                },
            ))
            .await
            .is_err()
        {
            let mut subs = self.agent_subs.lock();
            if subs.get(&session_id).map(|(id, _)| *id) == Some(attach_id) {
                subs.remove(&session_id);
            }
            return Err(anyhow!("connection closed"));
        }
        Ok((attach_id, rx))
    }

    /// Detaches only if `attach_id` still owns `session_id`, preventing a torn-down stream from
    /// killing a newer reattached stream for the same native agent session.
    pub async fn detach_agent_session_tracked(
        &self,
        session_id: AgentSessionId,
        attach_id: u64,
    ) -> Result<()> {
        let should_send = {
            let mut subs = self.agent_subs.lock();
            if subs.get(&session_id).map(|(id, _)| *id) == Some(attach_id) {
                subs.remove(&session_id);
                true
            } else {
                false
            }
        };
        if should_send && !self.is_closed() {
            self.ctrl_tx
                .send((
                    LaneId::CONTROL,
                    AppMessage::AgentSessionDetach { session_id },
                ))
                .await
                .map_err(|_| anyhow!("connection closed"))?;
        }
        Ok(())
    }

    pub async fn send_agent_credit(&self, session_id: AgentSessionId, credits: u32) -> Result<()> {
        if self.is_closed() {
            return Err(anyhow!("connection closed"));
        }
        self.ctrl_tx
            .send((
                LaneId::CONTROL,
                AppMessage::AgentSessionCredit {
                    session_id,
                    credits,
                },
            ))
            .await
            .map_err(|_| anyhow!("connection closed"))
    }
}

#[cfg(test)]
mod tests {
    use super::super::{
        AgentStreamEvent, AgentSubsMap, DownloadsMap, PendingRpcsMap, TerminalSubsMap,
        dispatch_app_message, fail_all_pending,
    };
    use nyaterminal_proto::{
        AgentCapabilities, AgentEventKind, AgentHostEvent, AgentInfo, AgentProviderId,
        AgentSessionId, AgentSessionInfo, AgentSessionSnapshot, AgentStatus, AgentUsageState,
        AppMessage, HostEvent, NodeId, SequencedAgentEvent,
    };
    use parking_lot::Mutex as SyncMutex;
    use std::collections::{BTreeMap, HashMap};
    use std::sync::Arc;
    use tokio::sync::mpsc;

    fn sample_session_info(sid: &AgentSessionId) -> AgentSessionInfo {
        AgentSessionInfo {
            session_id: sid.clone(),
            node_id: NodeId("host-1".into()),
            provider: AgentProviderId::Agy,
            title: "Build core".into(),
            cwd: "/tmp/repo".into(),
            external_session_id: None,
            agent: AgentInfo {
                status: AgentStatus::Idle,
                agent_name: Some("Antigravity".into()),
                summary: None,
                updated_at: 100,
                unread: false,
                blocked_kind: None,
                progress: None,
            },
            capabilities: AgentCapabilities::default(),
            current_model: Some("gemini-4-neon".into()),
            current_mode: Some("default".into()),
            active_subagents: 0,
            pending_interactions: 0,
            context_used: 0,
            context_window: 0,
            labels: BTreeMap::new(),
            created_at: 100,
            last_activity_at: 100,
            epoch: 1,
        }
    }

    #[tokio::test]
    async fn dispatch_routes_agent_host_and_stream_messages_and_clears_on_fail() {
        let node_id = NodeId("host-1".into());
        let pending_rpcs: PendingRpcsMap = Arc::new(SyncMutex::new(HashMap::new()));
        let terminal_subs: TerminalSubsMap = Arc::new(SyncMutex::new(HashMap::new()));
        let agent_subs: AgentSubsMap = Arc::new(SyncMutex::new(HashMap::new()));
        let downloads: DownloadsMap = Arc::new(SyncMutex::new(HashMap::new()));
        let (event_tx, _event_rx) = mpsc::channel::<(NodeId, HostEvent)>(8);
        let (agent_ev_tx, mut agent_ev_rx) = mpsc::channel::<(NodeId, AgentHostEvent)>(8);

        let sid = AgentSessionId("sess-1".into());
        let info = sample_session_info(&sid);

        dispatch_app_message(
            &node_id,
            AppMessage::AgentHostEventPush(AgentHostEvent::SessionUpserted(info.clone())),
            &pending_rpcs,
            &terminal_subs,
            &agent_subs,
            &downloads,
            &event_tx,
            Some(&agent_ev_tx),
        )
        .await;

        let (ev_nid, ev) = agent_ev_rx.recv().await.expect("expected host event");
        assert_eq!(ev_nid, node_id);
        assert!(matches!(ev, AgentHostEvent::SessionUpserted(s) if s.session_id == sid));

        let (sub_tx, mut sub_rx) = mpsc::channel::<AgentStreamEvent>(8);
        agent_subs.lock().insert(sid.clone(), (1, sub_tx));

        let snap = AgentSessionSnapshot {
            info: info.clone(),
            seq: 3,
            items: Vec::new(),
            subagents: Vec::new(),
            pending_interactions: Vec::new(),
            config_options: Vec::new(),
            commands: Vec::new(),
            usage: AgentUsageState::default(),
            quota: None,
            prompt_suggestions: Vec::new(),
        };
        dispatch_app_message(
            &node_id,
            AppMessage::AgentSessionSnapshot {
                session_id: sid.clone(),
                snapshot: Box::new(snap),
                resync: false,
            },
            &pending_rpcs,
            &terminal_subs,
            &agent_subs,
            &downloads,
            &event_tx,
            Some(&agent_ev_tx),
        )
        .await;
        assert!(matches!(
            sub_rx.recv().await,
            Some(AgentStreamEvent::Snapshot { snapshot, resync: false }) if snapshot.seq == 3
        ));

        dispatch_app_message(
            &node_id,
            AppMessage::AgentSessionEvents {
                session_id: sid.clone(),
                epoch: 1,
                events: vec![SequencedAgentEvent {
                    seq: 4,
                    timestamp: 101,
                    event: AgentEventKind::PromptSuggestionsUpdated(vec!["Run tests".into()]),
                }],
            },
            &pending_rpcs,
            &terminal_subs,
            &agent_subs,
            &downloads,
            &event_tx,
            Some(&agent_ev_tx),
        )
        .await;
        assert!(matches!(
            sub_rx.recv().await,
            Some(AgentStreamEvent::Events { epoch: 1, events }) if events.len() == 1 && events[0].seq == 4
        ));

        dispatch_app_message(
            &node_id,
            AppMessage::AgentSessionClosed {
                session_id: sid.clone(),
                reason: Some("done".into()),
            },
            &pending_rpcs,
            &terminal_subs,
            &agent_subs,
            &downloads,
            &event_tx,
            Some(&agent_ev_tx),
        )
        .await;
        assert!(matches!(
            sub_rx.recv().await,
            Some(AgentStreamEvent::Closed { reason: Some(r) }) if r == "done"
        ));
        assert!(agent_subs.lock().is_empty());

        let (sub_tx2, mut sub_rx2) = mpsc::channel::<AgentStreamEvent>(8);
        agent_subs.lock().insert(sid, (2, sub_tx2));
        fail_all_pending(&pending_rpcs, &terminal_subs, &agent_subs, &downloads);
        assert!(agent_subs.lock().is_empty());
        assert!(sub_rx2.recv().await.is_none());
    }
}

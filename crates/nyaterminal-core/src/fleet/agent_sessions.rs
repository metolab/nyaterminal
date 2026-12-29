use super::{ActiveAgentStream, FleetEngine, FleetUpdate};
use crate::peer::AgentStreamEvent;
use anyhow::{Result, anyhow};
use nyaterminal_proto::{
    AgentAttachment, AgentHostEvent, AgentProviderId, AgentQuotaState, AgentSessionId,
    AgentSessionInfo, InteractionReply, LabelPatch, NodeId, ProviderAvailability,
};
use std::collections::{BTreeMap, HashSet};
use std::sync::atomic::Ordering;
use tokio::sync::mpsc;

const AGENT_CREDIT_REPLENISH_BATCHES: u32 = 32;

impl FleetEngine {
    pub(crate) async fn apply_agent_host_event(&self, node_id: NodeId, event: AgentHostEvent) {
        let node_name = self
            .nodes
            .read()
            .await
            .get(&node_id)
            .map(|n| n.display_name.clone())
            .unwrap_or_else(|| node_id.0.clone());

        let mut alerts = Vec::new();
        {
            let mut map = self.agent_sessions.write().await;
            let list = map.entry(node_id.clone()).or_default();
            let mut tracker = self.agent_tracker.lock().await;

            match event {
                AgentHostEvent::SessionSnapshot { sessions } => {
                    let incoming_ids: HashSet<AgentSessionId> =
                        sessions.iter().map(|s| s.session_id.clone()).collect();
                    for old in list.iter() {
                        if !incoming_ids.contains(&old.session_id) {
                            tracker.remove_agent_session(&node_id, &old.session_id);
                        }
                    }
                    for s in &sessions {
                        if let Some(a) = tracker.observe_agent_session(&node_id, &node_name, s) {
                            alerts.push(a);
                        }
                    }
                    *list = sessions;
                }
                AgentHostEvent::SessionUpserted(session) => {
                    if let Some(a) = tracker.observe_agent_session(&node_id, &node_name, &session) {
                        alerts.push(a);
                    }
                    if let Some(existing) =
                        list.iter_mut().find(|x| x.session_id == session.session_id)
                    {
                        *existing = session;
                    } else {
                        list.push(session);
                    }
                }
                AgentHostEvent::SessionRemoved { session_id } => {
                    tracker.remove_agent_session(&node_id, &session_id);
                    list.retain(|x| x.session_id != session_id);
                }
            }
        }

        for alert in alerts {
            let _ = self.update_tx.send(FleetUpdate::AgentAlert(alert));
        }
        self.notify_snapshot_changed();
    }

    pub async fn list_agent_providers(
        &self,
        node_id: &NodeId,
    ) -> Result<Vec<ProviderAvailability>> {
        let peer = self.peer_for(node_id).await?;
        peer.list_agent_providers().await
    }

    pub async fn list_agent_sessions(&self, node_id: &NodeId) -> Result<Vec<AgentSessionInfo>> {
        let peer = self.peer_for(node_id).await?;
        peer.list_agent_sessions().await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn create_agent_session(
        &self,
        node_id: &NodeId,
        provider: AgentProviderId,
        cwd: Option<String>,
        model: Option<String>,
        mode: Option<String>,
        effort: Option<String>,
        resume_external_id: Option<String>,
        labels: BTreeMap<String, String>,
    ) -> Result<AgentSessionInfo> {
        let peer = self.peer_for(node_id).await?;
        let created = peer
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
        {
            let mut map = self.agent_sessions.write().await;
            let list = map.entry(node_id.clone()).or_default();
            if let Some(existing) = list.iter_mut().find(|x| x.session_id == created.session_id) {
                *existing = created.clone();
            } else {
                list.push(created.clone());
            }
        }
        self.notify_snapshot_changed();
        Ok(created)
    }

    pub async fn close_agent_session(
        &self,
        node_id: &NodeId,
        session_id: AgentSessionId,
    ) -> Result<()> {
        let peer = self.peer_for(node_id).await?;
        peer.close_agent_session(session_id.clone()).await?;
        {
            let mut map = self.agent_sessions.write().await;
            if let Some(list) = map.get_mut(node_id) {
                list.retain(|x| x.session_id != session_id);
            }
        }
        self.agent_tracker
            .lock()
            .await
            .remove_agent_session(node_id, &session_id);
        self.notify_snapshot_changed();
        Ok(())
    }

    pub async fn patch_agent_session_labels(
        &self,
        node_id: &NodeId,
        session_id: AgentSessionId,
        patch: LabelPatch,
    ) -> Result<AgentSessionInfo> {
        let peer = self.peer_for(node_id).await?;
        let updated = peer.patch_agent_session_labels(session_id, patch).await?;
        {
            let mut map = self.agent_sessions.write().await;
            let list = map.entry(node_id.clone()).or_default();
            if let Some(existing) = list.iter_mut().find(|x| x.session_id == updated.session_id) {
                *existing = updated.clone();
            } else {
                list.push(updated.clone());
            }
        }
        self.notify_snapshot_changed();
        Ok(updated)
    }

    pub async fn acknowledge_agent_session(
        &self,
        node_id: &NodeId,
        session_id: AgentSessionId,
    ) -> Result<()> {
        let peer = self.peer_for(node_id).await?;
        peer.acknowledge_agent_session(session_id).await
    }

    pub async fn send_agent_prompt(
        &self,
        node_id: &NodeId,
        session_id: AgentSessionId,
        text: String,
        attachments: Vec<AgentAttachment>,
        steer: bool,
    ) -> Result<()> {
        let peer = self.peer_for(node_id).await?;
        peer.send_agent_prompt(session_id, text, attachments, steer)
            .await
    }

    pub async fn respond_agent_interaction(
        &self,
        node_id: &NodeId,
        session_id: AgentSessionId,
        reply: InteractionReply,
    ) -> Result<()> {
        let peer = self.peer_for(node_id).await?;
        peer.respond_agent_interaction(session_id, reply).await
    }

    pub async fn set_agent_config(
        &self,
        node_id: &NodeId,
        session_id: AgentSessionId,
        option_id: String,
        value: String,
    ) -> Result<()> {
        let peer = self.peer_for(node_id).await?;
        peer.set_agent_config(session_id, option_id, value).await
    }

    pub async fn cancel_agent_turn(
        &self,
        node_id: &NodeId,
        session_id: AgentSessionId,
        subagent_node_id: Option<String>,
    ) -> Result<()> {
        let peer = self.peer_for(node_id).await?;
        peer.cancel_agent_turn(session_id, subagent_node_id).await
    }

    pub async fn refresh_agent_quota(
        &self,
        node_id: &NodeId,
        session_id: Option<AgentSessionId>,
        provider: AgentProviderId,
    ) -> Result<AgentQuotaState> {
        let peer = self.peer_for(node_id).await?;
        peer.refresh_agent_quota(session_id, provider).await
    }

    /// Attaches to a Native Agent Session stream, delivering every `AgentStreamEvent` to
    /// `on_event` and automatically replenishing flow-control credits every 32 event batches.
    pub async fn attach_agent_session_with_callback(
        &self,
        node_id: &NodeId,
        session_id: AgentSessionId,
        resume_epoch: Option<u64>,
        last_seq: Option<u64>,
        on_event: impl Fn(AgentStreamEvent) + Send + 'static,
    ) -> Result<u64> {
        if self.is_suspended() || self.shutdown_token.is_cancelled() {
            return Err(anyhow!("fleet engine is suspended"));
        }
        self.detach_stale_agent_streams(node_id, &session_id).await;

        let peer = self.peer_for(node_id).await?;
        let (attach_id, mut rx) = peer
            .attach_agent_session(session_id.clone(), resume_epoch, last_seq)
            .await?;
        let token = self.next_stream_token.fetch_add(1, Ordering::Relaxed);

        let sid = session_id.clone();
        let peer_credit = peer.clone();
        let streams_ref = self.agent_streams.clone();
        let shutdown = self.shutdown_token.clone();

        let mut streams_guard = self.agent_streams.write().await;
        let pump_task = tokio::spawn(async move {
            let mut owed_credits = 0u32;
            loop {
                tokio::select! {
                    biased;
                    _ = shutdown.cancelled() => break,
                    maybe_ev = rx.recv() => {
                        let Some(ev) = maybe_ev else {
                            break;
                        };
                        let is_closed = matches!(ev, AgentStreamEvent::Closed { .. });
                        if matches!(ev, AgentStreamEvent::Events { .. }) {
                            owed_credits = owed_credits.saturating_add(1);
                        }
                        on_event(ev);
                        if is_closed {
                            break;
                        }
                        if owed_credits >= AGENT_CREDIT_REPLENISH_BATCHES
                            && peer_credit
                                .send_agent_credit(sid.clone(), owed_credits)
                                .await
                                .is_ok()
                        {
                            owed_credits = 0;
                        }
                    }
                }
            }
            streams_ref.write().await.remove(&token);
        });

        streams_guard.insert(
            token,
            ActiveAgentStream {
                node_id: node_id.clone(),
                session_id,
                attach_id,
                peer,
                pump_task,
            },
        );
        drop(streams_guard);
        Ok(token)
    }

    /// Channel-based Native Agent Session attachment helper for CLI and E2E tests.
    /// Automatically replenishes credits every 32 event batches while propagating backpressure.
    pub async fn attach_agent_session(
        &self,
        node_id: &NodeId,
        session_id: AgentSessionId,
        resume_epoch: Option<u64>,
        last_seq: Option<u64>,
    ) -> Result<(u64, mpsc::Receiver<AgentStreamEvent>)> {
        if self.is_suspended() || self.shutdown_token.is_cancelled() {
            return Err(anyhow!("fleet engine is suspended"));
        }
        self.detach_stale_agent_streams(node_id, &session_id).await;

        let peer = self.peer_for(node_id).await?;
        let (attach_id, mut rx) = peer
            .attach_agent_session(session_id.clone(), resume_epoch, last_seq)
            .await?;
        let token = self.next_stream_token.fetch_add(1, Ordering::Relaxed);
        let (out_tx, out_rx) = mpsc::channel(256);

        let sid = session_id.clone();
        let peer_credit = peer.clone();
        let streams_ref = self.agent_streams.clone();
        let shutdown = self.shutdown_token.clone();

        let mut streams_guard = self.agent_streams.write().await;
        let pump_task = tokio::spawn(async move {
            let mut owed_credits = 0u32;
            loop {
                tokio::select! {
                    biased;
                    _ = shutdown.cancelled() => break,
                    maybe_ev = rx.recv() => {
                        let Some(ev) = maybe_ev else {
                            break;
                        };
                        let is_closed = matches!(ev, AgentStreamEvent::Closed { .. });
                        if matches!(ev, AgentStreamEvent::Events { .. }) {
                            owed_credits = owed_credits.saturating_add(1);
                        }
                        if out_tx.send(ev).await.is_err() {
                            break;
                        }
                        if is_closed {
                            break;
                        }
                        if owed_credits >= AGENT_CREDIT_REPLENISH_BATCHES
                            && peer_credit
                                .send_agent_credit(sid.clone(), owed_credits)
                                .await
                                .is_ok()
                        {
                            owed_credits = 0;
                        }
                    }
                }
            }
            streams_ref.write().await.remove(&token);
        });

        streams_guard.insert(
            token,
            ActiveAgentStream {
                node_id: node_id.clone(),
                session_id,
                attach_id,
                peer,
                pump_task,
            },
        );
        drop(streams_guard);
        Ok((token, out_rx))
    }

    pub async fn detach_agent_session(&self, token: u64) {
        if let Some(st) = self.agent_streams.write().await.remove(&token) {
            st.pump_task.abort();
            let _ = st
                .peer
                .detach_agent_session_tracked(st.session_id, st.attach_id)
                .await;
        }
    }

    pub(crate) async fn detach_agent_streams_for_node(&self, node_id: &NodeId) {
        let tokens: Vec<u64> = {
            let map = self.agent_streams.read().await;
            map.iter()
                .filter(|(_, st)| &st.node_id == node_id)
                .map(|(&tok, _)| tok)
                .collect()
        };
        for tok in tokens {
            self.detach_agent_session(tok).await;
        }
    }

    async fn detach_stale_agent_streams(&self, node_id: &NodeId, session_id: &AgentSessionId) {
        let stale_tokens: Vec<u64> = {
            let map = self.agent_streams.read().await;
            map.iter()
                .filter(|(_, s)| &s.node_id == node_id && &s.session_id == session_id)
                .map(|(&tok, _)| tok)
                .collect()
        };
        for tok in stale_tokens {
            self.detach_agent_session(tok).await;
        }
    }
}

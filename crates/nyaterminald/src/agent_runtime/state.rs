//! Pure, deterministic state machine for a Native Agent Session.
//!
//! Mirrors `DualTrackTerminal` in `terminal.rs`:
//! - Exclusively owned by `AgentSessionActor` (no internal locks).
//! - Assigns strictly monotonic `seq` numbers to every canonical event.
//! - Retains a bounded event ring buffer for fast incremental delta catch-up.
//! - Produces an atomic [`AgentSessionSnapshot`] at exact `(epoch, seq)` on
//!   cold attach or slow-consumer resync.

use crate::agent_runtime::driver::DriverEvent;
use chrono::Utc;
use nyaterminal_proto::{
    AgentCapabilities, AgentConfigCategory, AgentConfigOption, AgentEventKind, AgentInfo,
    AgentProviderId, AgentQuotaState, AgentSessionId, AgentSessionInfo, AgentSessionSnapshot,
    AgentSlashCommand, AgentStatus, AgentTimelineItem, AgentUsageState, BlockedKind, NodeId,
    NoticeLevel, PendingInteraction, ROOT_AGENT_NODE_ID, SequencedAgentEvent, SubagentInfo,
    SubagentStatus,
};
use std::collections::{BTreeMap, HashMap, VecDeque};

const MAX_EVENT_RING: usize = 4096;
const MAX_TIMELINE_ITEMS: usize = 2000;
const MAX_MESSAGE_BYTES: usize = 512 * 1024;
const MAX_TOOL_OUTPUT_BYTES: usize = 256 * 1024;

pub struct AgentSessionState {
    info: AgentSessionInfo,
    seq: u64,
    ring_start_seq: u64,
    event_ring: VecDeque<SequencedAgentEvent>,
    items: Vec<AgentTimelineItem>,
    item_index: HashMap<String, usize>,
    subagents: Vec<SubagentInfo>,
    subagent_index: HashMap<String, usize>,
    pending_interactions: Vec<PendingInteraction>,
    config_options: Vec<AgentConfigOption>,
    commands: Vec<AgentSlashCommand>,
    usage: AgentUsageState,
    quota: Option<AgentQuotaState>,
    prompt_suggestions: Vec<String>,
    notice_counter: u64,
}

impl AgentSessionState {
    pub fn new(
        session_id: AgentSessionId,
        node_id: NodeId,
        provider: AgentProviderId,
        cwd: String,
        labels: BTreeMap<String, String>,
        epoch: u64,
    ) -> Self {
        let now = Utc::now().timestamp();
        let title = default_title_for_cwd(&cwd, provider);
        Self {
            info: AgentSessionInfo {
                session_id,
                node_id,
                provider,
                title,
                cwd,
                external_session_id: None,
                agent: AgentInfo {
                    status: AgentStatus::Idle,
                    agent_name: Some(provider.display_name().to_string()),
                    summary: None,
                    updated_at: now,
                    unread: false,
                    blocked_kind: None,
                    progress: None,
                },
                capabilities: AgentCapabilities::default(),
                current_model: None,
                current_mode: None,
                active_subagents: 0,
                pending_interactions: 0,
                context_used: 0,
                context_window: 0,
                labels,
                created_at: now,
                last_activity_at: now,
                epoch,
            },
            seq: 0,
            ring_start_seq: 1,
            event_ring: VecDeque::with_capacity(256),
            items: Vec::new(),
            item_index: HashMap::new(),
            subagents: Vec::new(),
            subagent_index: HashMap::new(),
            pending_interactions: Vec::new(),
            config_options: Vec::new(),
            commands: Vec::new(),
            usage: AgentUsageState::default(),
            quota: None,
            prompt_suggestions: Vec::new(),
            notice_counter: 0,
        }
    }

    pub fn from_snapshot(mut snapshot: AgentSessionSnapshot, new_epoch: u64) -> Self {
        snapshot.info.epoch = new_epoch;
        let mut item_index = HashMap::with_capacity(snapshot.items.len());
        for (idx, item) in snapshot.items.iter().enumerate() {
            item_index.insert(item.id().to_string(), idx);
        }
        let mut subagent_index = HashMap::with_capacity(snapshot.subagents.len());
        for (idx, sub) in snapshot.subagents.iter().enumerate() {
            subagent_index.insert(sub.node_id.clone(), idx);
        }
        Self {
            info: snapshot.info,
            seq: snapshot.seq,
            ring_start_seq: snapshot.seq.saturating_add(1),
            event_ring: VecDeque::with_capacity(256),
            items: snapshot.items,
            item_index,
            subagents: snapshot.subagents,
            subagent_index,
            pending_interactions: snapshot.pending_interactions,
            config_options: snapshot.config_options,
            commands: snapshot.commands,
            usage: snapshot.usage,
            quota: snapshot.quota,
            prompt_suggestions: snapshot.prompt_suggestions,
            notice_counter: 0,
        }
    }

    pub fn info(&self) -> &AgentSessionInfo {
        &self.info
    }

    pub fn info_mut(&mut self) -> &mut AgentSessionInfo {
        &mut self.info
    }

    pub fn epoch(&self) -> u64 {
        self.info.epoch
    }

    pub fn seq(&self) -> u64 {
        self.seq
    }

    pub fn ring_start_seq(&self) -> u64 {
        self.ring_start_seq
    }

    pub fn can_fast_resume(&self, resume_epoch: Option<u64>, last_seq: Option<u64>) -> bool {
        let Some(ep) = resume_epoch else {
            return false;
        };
        let Some(ls) = last_seq else {
            return false;
        };
        if ep != self.info.epoch || ls > self.seq {
            return false;
        }
        if ls == self.seq {
            return true;
        }
        ls.saturating_add(1) >= self.ring_start_seq
    }

    pub fn events_after(&self, last_seq: u64) -> Option<Vec<SequencedAgentEvent>> {
        if last_seq == self.seq {
            return Some(Vec::new());
        }
        if last_seq > self.seq || last_seq.saturating_add(1) < self.ring_start_seq {
            return None;
        }
        Some(
            self.event_ring
                .iter()
                .filter(|ev| ev.seq > last_seq)
                .cloned()
                .collect(),
        )
    }

    pub fn build_snapshot(&self) -> AgentSessionSnapshot {
        AgentSessionSnapshot {
            info: self.info.clone(),
            seq: self.seq,
            items: self.items.clone(),
            subagents: self.subagents.clone(),
            pending_interactions: self.pending_interactions.clone(),
            config_options: self.config_options.clone(),
            commands: self.commands.clone(),
            usage: self.usage.clone(),
            quota: self.quota.clone(),
            prompt_suggestions: self.prompt_suggestions.clone(),
        }
    }

    pub fn acknowledge(&mut self) -> bool {
        if self.info.agent.unread {
            self.info.agent.unread = false;
            self.push_event(AgentEventKind::StatusUpdated {
                agent: self.info.agent.clone(),
                title: None,
                external_session_id: None,
            });
            return true;
        }
        false
    }

    pub fn record_user_prompt(&mut self, text: &str) -> Vec<SequencedAgentEvent> {
        self.record_user_prompt_with_mode(text, false)
    }

    pub fn record_user_prompt_with_mode(
        &mut self,
        text: &str,
        steer: bool,
    ) -> Vec<SequencedAgentEvent> {
        let now = Utc::now().timestamp();
        self.info.last_activity_at = now;
        self.info.agent.unread = false;
        self.prompt_suggestions.clear();

        let item_id = format!("user-{}", self.seq.saturating_add(1));
        let item = AgentTimelineItem::Message {
            item_id,
            node_id: ROOT_AGENT_NODE_ID.to_string(),
            role: nyaterminal_proto::AgentMessageRole::User,
            kind: nyaterminal_proto::AgentBlockKind::Text,
            text: text.to_string(),
            streaming: false,
            created_at: now,
        };
        self.upsert_item(item.clone());
        let mut emitted = Vec::with_capacity(3);
        emitted.push(self.push_event(AgentEventKind::ItemUpsert(item)));
        emitted.push(self.push_event(AgentEventKind::PromptSuggestionsUpdated(Vec::new())));

        // When steering, never force an already-finished turn back into `Working`.
        if !steer
            || matches!(
                self.info.agent.status,
                AgentStatus::Working | AgentStatus::Waiting
            )
        {
            self.info.agent.status = AgentStatus::Working;
            self.info.agent.blocked_kind = None;
            self.info.agent.summary = Some(truncate_summary(text));
            self.info.agent.updated_at = now;
            emitted.push(self.push_event(AgentEventKind::StatusUpdated {
                agent: self.info.agent.clone(),
                title: None,
                external_session_id: None,
            }));
        }
        emitted
    }

    pub fn mark_interrupting(&mut self) -> Option<SequencedAgentEvent> {
        if !matches!(
            self.info.agent.status,
            AgentStatus::Working | AgentStatus::Waiting
        ) {
            return None;
        }
        let now = Utc::now().timestamp();
        self.info.last_activity_at = now;
        self.info.agent.summary = Some("Interrupting…".to_string());
        self.info.agent.updated_at = now;
        Some(self.push_event(AgentEventKind::StatusUpdated {
            agent: self.info.agent.clone(),
            title: None,
            external_session_id: None,
        }))
    }

    /// Applies one canonical [`DriverEvent`], returning newly sequenced events
    /// and a boolean indicating whether summary `AgentSessionInfo` changed.
    pub fn apply_driver_event(&mut self, event: DriverEvent) -> (Vec<SequencedAgentEvent>, bool) {
        let now = Utc::now().timestamp();
        self.info.last_activity_at = now;
        let prev_info = self.info.clone();
        let mut out = Vec::new();

        match event {
            DriverEvent::UserPromptAccepted { text, steer } => {
                out.extend(self.record_user_prompt_with_mode(&text, steer));
            }
            DriverEvent::SessionReady {
                external_session_id,
                title,
                capabilities,
                config_options,
                commands,
            } => {
                self.info.capabilities = capabilities;
                if let Some(ext) = external_session_id.clone()
                    && !ext.is_empty()
                {
                    self.info.external_session_id = Some(ext);
                }
                if let Some(t) = title.clone()
                    && !t.trim().is_empty()
                {
                    self.info.title = t;
                }
                if !config_options.is_empty() {
                    self.apply_config_options(config_options.clone());
                    out.push(self.push_event(AgentEventKind::ConfigOptionsUpdated(config_options)));
                }
                if !commands.is_empty() {
                    self.commands = commands.clone();
                    out.push(self.push_event(AgentEventKind::CommandsUpdated(commands)));
                }
                out.push(self.push_event(AgentEventKind::StatusUpdated {
                    agent: self.info.agent.clone(),
                    title: Some(self.info.title.clone()),
                    external_session_id: self.info.external_session_id.clone(),
                }));
            }
            DriverEvent::ItemUpsert(item) => {
                self.upsert_item(item.clone());
                out.push(self.push_event(AgentEventKind::ItemUpsert(item)));
            }
            DriverEvent::MessageAppend {
                item_id,
                node_id,
                role,
                kind,
                delta,
                finished,
            } => {
                self.append_message(&item_id, &node_id, role, kind, &delta, finished, now);
                out.push(self.push_event(AgentEventKind::MessageAppend {
                    item_id,
                    node_id,
                    role,
                    kind,
                    delta,
                    finished,
                }));
            }
            DriverEvent::ToolOutputAppend {
                call_id,
                node_id,
                delta,
            } => {
                self.append_tool_output(&call_id, &delta, now);
                out.push(self.push_event(AgentEventKind::ToolOutputAppend {
                    call_id,
                    node_id,
                    delta,
                }));
            }
            DriverEvent::ToolDiffUpdated { call_id, diff } => {
                if let Some(&idx) = self.item_index.get(&call_id)
                    && let Some(AgentTimelineItem::ToolCall {
                        diff: existing_diff,
                        updated_at,
                        ..
                    }) = self.items.get_mut(idx)
                {
                    *existing_diff = Some(diff);
                    *updated_at = now;
                    let updated = self.items[idx].clone();
                    out.push(self.push_event(AgentEventKind::ItemUpsert(updated)));
                }
            }
            DriverEvent::SubagentUpsert(sub) => {
                self.upsert_subagent(sub.clone());
                self.recompute_counts();
                out.push(self.push_event(AgentEventKind::SubagentUpsert(sub)));
            }
            DriverEvent::InteractionRequested(interaction) => {
                let blocked = match interaction.kind {
                    nyaterminal_proto::InteractionKind::Permission => BlockedKind::Permission,
                    nyaterminal_proto::InteractionKind::Question
                    | nyaterminal_proto::InteractionKind::PlanApproval
                    | nyaterminal_proto::InteractionKind::Elicitation => BlockedKind::Question,
                };
                self.pending_interactions
                    .retain(|p| p.request_id != interaction.request_id);
                let summary = Some(interaction.title.clone());
                self.pending_interactions.push(interaction.clone());
                self.recompute_counts();
                self.info.agent.status = AgentStatus::Waiting;
                self.info.agent.blocked_kind = Some(blocked);
                self.info.agent.summary = summary;
                self.info.agent.unread = true;
                self.info.agent.updated_at = now;

                out.push(self.push_event(AgentEventKind::InteractionRequested(interaction)));
                out.push(self.push_event(AgentEventKind::StatusUpdated {
                    agent: self.info.agent.clone(),
                    title: None,
                    external_session_id: None,
                }));
            }
            DriverEvent::InteractionResolved { request_id } => {
                self.pending_interactions
                    .retain(|p| p.request_id != request_id);
                self.recompute_counts();
                if self.pending_interactions.is_empty()
                    && self.info.agent.status == AgentStatus::Waiting
                {
                    self.info.agent.status = AgentStatus::Working;
                    self.info.agent.blocked_kind = None;
                    self.info.agent.updated_at = now;
                }
                out.push(self.push_event(AgentEventKind::InteractionResolved { request_id }));
                out.push(self.push_event(AgentEventKind::StatusUpdated {
                    agent: self.info.agent.clone(),
                    title: None,
                    external_session_id: None,
                }));
            }
            DriverEvent::UsageUpdated(usage) => {
                self.info.context_used = usage.context_used;
                if usage.context_window > 0 {
                    self.info.context_window = usage.context_window;
                }
                self.usage = usage.clone();
                out.push(self.push_event(AgentEventKind::UsageUpdated(usage)));
            }
            DriverEvent::QuotaUpdated(quota) => {
                self.quota = Some(quota.clone());
                out.push(self.push_event(AgentEventKind::QuotaUpdated(quota)));
            }
            DriverEvent::ConfigOptionsUpdated(opts) => {
                self.apply_config_options(opts.clone());
                out.push(self.push_event(AgentEventKind::ConfigOptionsUpdated(opts)));
            }
            DriverEvent::CommandsUpdated(cmds) => {
                self.commands = cmds.clone();
                out.push(self.push_event(AgentEventKind::CommandsUpdated(cmds)));
            }
            DriverEvent::StatusChanged {
                status,
                blocked_kind,
                summary,
                title,
                external_session_id,
            } => {
                let prev_status = self.info.agent.status;
                self.info.agent.status = status;
                self.info.agent.blocked_kind = blocked_kind;
                if let Some(s) = summary {
                    self.info.agent.summary = Some(s);
                }
                if matches!(
                    status,
                    AgentStatus::Done | AgentStatus::Error | AgentStatus::Waiting
                ) && prev_status != status
                {
                    self.info.agent.unread = true;
                }
                self.info.agent.updated_at = now;
                if let Some(t) = title.clone()
                    && !t.trim().is_empty()
                {
                    self.info.title = t;
                }
                if let Some(ext) = external_session_id.clone()
                    && !ext.is_empty()
                {
                    self.info.external_session_id = Some(ext);
                }
                out.push(self.push_event(AgentEventKind::StatusUpdated {
                    agent: self.info.agent.clone(),
                    title,
                    external_session_id,
                }));
            }
            DriverEvent::PromptSuggestionsUpdated(suggestions) => {
                self.prompt_suggestions = suggestions.clone();
                out.push(self.push_event(AgentEventKind::PromptSuggestionsUpdated(suggestions)));
            }
            DriverEvent::Error { message } => {
                self.notice_counter += 1;
                let notice = AgentTimelineItem::Notice {
                    item_id: format!("err-{}", self.notice_counter),
                    node_id: ROOT_AGENT_NODE_ID.to_string(),
                    level: NoticeLevel::Error,
                    text: message.clone(),
                    created_at: now,
                };
                self.upsert_item(notice.clone());
                self.info.agent.status = AgentStatus::Error;
                self.info.agent.summary = Some(truncate_summary(&message));
                self.info.agent.unread = true;
                self.info.agent.updated_at = now;
                out.push(self.push_event(AgentEventKind::ItemUpsert(notice)));
                out.push(self.push_event(AgentEventKind::SessionError { message }));
                out.push(self.push_event(AgentEventKind::StatusUpdated {
                    agent: self.info.agent.clone(),
                    title: None,
                    external_session_id: None,
                }));
            }
            DriverEvent::Exited { reason } => {
                // Resolve any pending interactions and finalize open tool calls so nothing hangs.
                let pending_ids: Vec<String> = self
                    .pending_interactions
                    .drain(..)
                    .map(|p| p.request_id)
                    .collect();
                self.info.pending_interactions = 0;
                for req_id in pending_ids {
                    out.push(
                        self.push_event(AgentEventKind::InteractionResolved { request_id: req_id }),
                    );
                }

                let mut cancelled_tools = Vec::new();
                for item in &mut self.items {
                    if let AgentTimelineItem::ToolCall {
                        status, updated_at, ..
                    } = item
                        && matches!(
                            status,
                            nyaterminal_proto::ToolCallStatus::Pending
                                | nyaterminal_proto::ToolCallStatus::Running
                                | nyaterminal_proto::ToolCallStatus::WaitingApproval
                        )
                    {
                        *status = nyaterminal_proto::ToolCallStatus::Cancelled;
                        *updated_at = now;
                        cancelled_tools.push(item.clone());
                    }
                }
                for tool in cancelled_tools {
                    out.push(self.push_event(AgentEventKind::ItemUpsert(tool)));
                }

                if let Some(msg) = reason {
                    self.notice_counter += 1;
                    let notice = AgentTimelineItem::Notice {
                        item_id: format!("exit-{}", self.notice_counter),
                        node_id: ROOT_AGENT_NODE_ID.to_string(),
                        level: NoticeLevel::Warning,
                        text: msg.clone(),
                        created_at: now,
                    };
                    self.upsert_item(notice.clone());
                    out.push(self.push_event(AgentEventKind::ItemUpsert(notice)));
                    self.info.agent.status = AgentStatus::Error;
                    self.info.agent.blocked_kind = None;
                    self.info.agent.summary = Some(truncate_summary(&msg));
                    self.info.agent.updated_at = now;
                    out.push(self.push_event(AgentEventKind::StatusUpdated {
                        agent: self.info.agent.clone(),
                        title: None,
                        external_session_id: None,
                    }));
                } else if matches!(
                    self.info.agent.status,
                    AgentStatus::Working | AgentStatus::Waiting
                ) {
                    self.info.agent.status = AgentStatus::Done;
                    self.info.agent.blocked_kind = None;
                    self.info.agent.updated_at = now;
                    out.push(self.push_event(AgentEventKind::StatusUpdated {
                        agent: self.info.agent.clone(),
                        title: None,
                        external_session_id: None,
                    }));
                }
            }
        }

        let info_changed = self.info != prev_info;
        (out, info_changed)
    }

    fn push_event(&mut self, event: AgentEventKind) -> SequencedAgentEvent {
        self.seq = self.seq.saturating_add(1);
        let sequenced = SequencedAgentEvent {
            seq: self.seq,
            timestamp: Utc::now().timestamp(),
            event,
        };
        if self.event_ring.len() >= MAX_EVENT_RING {
            self.event_ring.pop_front();
            if let Some(front) = self.event_ring.front() {
                self.ring_start_seq = front.seq;
            }
        }
        self.event_ring.push_back(sequenced.clone());
        sequenced
    }

    fn upsert_item(&mut self, item: AgentTimelineItem) {
        let id = item.id().to_string();
        if let Some(&idx) = self.item_index.get(&id) {
            self.items[idx] = item;
            return;
        }
        if self.items.len() >= MAX_TIMELINE_ITEMS {
            self.items.remove(0);
            self.rebuild_item_index();
        }
        let idx = self.items.len();
        self.items.push(item);
        self.item_index.insert(id, idx);
    }

    fn rebuild_item_index(&mut self) {
        self.item_index.clear();
        for (idx, item) in self.items.iter().enumerate() {
            self.item_index.insert(item.id().to_string(), idx);
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn append_message(
        &mut self,
        item_id: &str,
        node_id: &str,
        role: nyaterminal_proto::AgentMessageRole,
        kind: nyaterminal_proto::AgentBlockKind,
        delta: &str,
        finished: bool,
        now: i64,
    ) {
        if let Some(&idx) = self.item_index.get(item_id)
            && let Some(AgentTimelineItem::Message {
                text, streaming, ..
            }) = self.items.get_mut(idx)
        {
            if text.len() < MAX_MESSAGE_BYTES {
                let remaining = MAX_MESSAGE_BYTES - text.len();
                let chunk = truncate_utf8(delta, remaining);
                text.push_str(chunk);
            }
            *streaming = !finished;
            return;
        }

        let item = AgentTimelineItem::Message {
            item_id: item_id.to_string(),
            node_id: node_id.to_string(),
            role,
            kind,
            text: truncate_utf8(delta, MAX_MESSAGE_BYTES).to_string(),
            streaming: !finished,
            created_at: now,
        };
        self.upsert_item(item);
    }

    fn append_tool_output(&mut self, call_id: &str, delta: &str, now: i64) {
        if let Some(&idx) = self.item_index.get(call_id)
            && let Some(AgentTimelineItem::ToolCall {
                output, updated_at, ..
            }) = self.items.get_mut(idx)
        {
            let buf = output.get_or_insert_with(String::new);
            if buf.len() < MAX_TOOL_OUTPUT_BYTES {
                let remaining = MAX_TOOL_OUTPUT_BYTES - buf.len();
                buf.push_str(truncate_utf8(delta, remaining));
            }
            *updated_at = now;
        }
    }

    fn upsert_subagent(&mut self, sub: SubagentInfo) {
        if let Some(&idx) = self.subagent_index.get(&sub.node_id) {
            self.subagents[idx] = sub;
            return;
        }
        let idx = self.subagents.len();
        self.subagent_index.insert(sub.node_id.clone(), idx);
        self.subagents.push(sub);
    }

    fn apply_config_options(&mut self, opts: Vec<AgentConfigOption>) {
        for opt in &opts {
            match opt.category {
                AgentConfigCategory::Model => {
                    let display = opt
                        .options
                        .iter()
                        .find(|c| c.value == opt.current_value)
                        .map(|c| c.name.clone())
                        .unwrap_or_else(|| opt.current_value.clone());
                    self.info.current_model = Some(display);
                }
                AgentConfigCategory::Mode => {
                    self.info.current_mode = Some(opt.current_value.clone());
                }
                _ => {}
            }
        }
        self.config_options = opts;
    }

    fn recompute_counts(&mut self) {
        self.info.active_subagents = self
            .subagents
            .iter()
            .filter(|s| matches!(s.status, SubagentStatus::Running | SubagentStatus::Waiting))
            .count() as u32;
        self.info.pending_interactions = self.pending_interactions.len() as u32;
    }
}

fn default_title_for_cwd(cwd: &str, provider: AgentProviderId) -> String {
    let dir_name = std::path::Path::new(cwd)
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty());
    match dir_name {
        Some(name) => format!("{} · {}", provider.display_name(), name),
        None => provider.display_name().to_string(),
    }
}

fn truncate_summary(s: &str) -> String {
    let line = s.lines().next().unwrap_or("").trim();
    if line.chars().count() <= 96 {
        line.to_string()
    } else {
        let mut out: String = line.chars().take(95).collect();
        out.push('…');
        out
    }
}

fn truncate_utf8(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

#[cfg(test)]
mod tests {
    use super::*;
    use nyaterminal_proto::{
        AgentBlockKind, AgentMessageRole, InteractionKind, InteractionOption, TokenUsage,
    };

    #[test]
    fn state_machine_tracks_streaming_subagents_interactions_and_resync() {
        let mut st = AgentSessionState::new(
            AgentSessionId::new(),
            NodeId("ntn_test".into()),
            AgentProviderId::Agy,
            "/tmp/myproj".into(),
            BTreeMap::new(),
            1,
        );

        let user_evs = st.record_user_prompt("Hello agent");
        assert_eq!(user_evs.len(), 3);
        assert_eq!(st.info().agent.status, AgentStatus::Working);

        let (evs, _) = st.apply_driver_event(DriverEvent::MessageAppend {
            item_id: "m1".into(),
            node_id: ROOT_AGENT_NODE_ID.into(),
            role: AgentMessageRole::Assistant,
            kind: AgentBlockKind::Text,
            delta: "Hi ".into(),
            finished: false,
        });
        assert_eq!(evs.len(), 1);
        st.apply_driver_event(DriverEvent::MessageAppend {
            item_id: "m1".into(),
            node_id: ROOT_AGENT_NODE_ID.into(),
            role: AgentMessageRole::Assistant,
            kind: AgentBlockKind::Text,
            delta: "there!".into(),
            finished: true,
        });

        st.apply_driver_event(DriverEvent::SubagentUpsert(SubagentInfo {
            node_id: "sub-1".into(),
            parent_node_id: ROOT_AGENT_NODE_ID.into(),
            role: "Researcher".into(),
            agent_type: Some("research".into()),
            title: None,
            status: SubagentStatus::Running,
            summary: None,
            tool_uses: 2,
            usage: Some(TokenUsage {
                input_tokens: 500,
                output_tokens: 100,
                total_tokens: 600,
                ..Default::default()
            }),
            started_at: 100,
            updated_at: 101,
        }));
        assert_eq!(st.info().active_subagents, 1);

        st.apply_driver_event(DriverEvent::InteractionRequested(PendingInteraction {
            request_id: "perm-1".into(),
            node_id: ROOT_AGENT_NODE_ID.into(),
            kind: InteractionKind::Permission,
            title: "Run tests".into(),
            detail: None,
            tool_name: Some("Bash".into()),
            tool_input_json: None,
            diff: None,
            options: vec![InteractionOption {
                id: "allow".into(),
                label: "Allow".into(),
                description: None,
                style: Some("allow".into()),
            }],
            questions: vec![],
            created_at: 102,
        }));
        assert_eq!(st.info().pending_interactions, 1);
        assert_eq!(st.info().agent.status, AgentStatus::Waiting);
        assert_eq!(st.info().agent.blocked_kind, Some(BlockedKind::Permission));

        st.apply_driver_event(DriverEvent::InteractionResolved {
            request_id: "perm-1".into(),
        });
        assert_eq!(st.info().pending_interactions, 0);
        assert_eq!(st.info().agent.status, AgentStatus::Working);

        let snap = st.build_snapshot();
        assert_eq!(snap.items.len(), 2);
        match &snap.items[1] {
            AgentTimelineItem::Message {
                text, streaming, ..
            } => {
                assert_eq!(text, "Hi there!");
                assert!(!streaming);
            }
            _ => panic!("expected message"),
        }

        // Fast resume works for recent seq, fails on wrong epoch.
        assert!(st.can_fast_resume(Some(1), Some(3)));
        assert!(!st.can_fast_resume(Some(2), Some(3)));
        let delta = st.events_after(3).unwrap();
        assert!(!delta.is_empty());
        assert_eq!(delta.first().unwrap().seq, 4);
    }
}

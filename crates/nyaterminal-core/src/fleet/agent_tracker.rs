use nyaterminal_proto::{
    AgentInfo, AgentSessionId, AgentSessionInfo, AgentStatus, BlockedKind, NodeId, WindowId,
    WindowInfo,
};
use std::collections::HashMap;

#[derive(Debug, Clone)]
pub struct AgentAlert {
    pub node_id: NodeId,
    pub node_name: String,
    pub window_id: WindowId,
    pub window_title: String,
    pub status: AgentStatus,
    pub blocked_kind: Option<BlockedKind>,
    pub agent_name: Option<String>,
    pub summary: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct TrackedAgentState {
    status: AgentStatus,
    unread: bool,
    blocked_kind: Option<BlockedKind>,
    summary: Option<String>,
}

impl TrackedAgentState {
    fn from_window(w: &WindowInfo) -> Self {
        Self::from_agent_info(&w.agent)
    }

    fn from_agent_info(agent: &AgentInfo) -> Self {
        Self {
            status: agent.status,
            unread: agent.unread,
            blocked_kind: agent.blocked_kind,
            summary: agent.summary.clone(),
        }
    }
}

pub(crate) struct AgentStateTracker {
    known: HashMap<(NodeId, WindowId), TrackedAgentState>,
}

impl AgentStateTracker {
    pub(crate) fn new() -> Self {
        Self {
            known: HashMap::new(),
        }
    }

    pub(crate) fn seed(&mut self, node_id: &NodeId, windows: &[WindowInfo]) {
        for w in windows {
            self.known
                .entry((node_id.clone(), w.window_id.clone()))
                .or_insert_with(|| TrackedAgentState::from_window(w));
        }
    }

    pub(crate) fn observe(
        &mut self,
        node_id: &NodeId,
        node_name: &str,
        window: &WindowInfo,
    ) -> Option<AgentAlert> {
        let key = (node_id.clone(), window.window_id.clone());
        let new_state = TrackedAgentState::from_window(window);
        let prev = self.known.insert(key, new_state.clone());
        // Never fire alerts on the very first observation of an existing window.
        let prev = prev?;
        let is_alert_status = matches!(
            window.agent.status,
            AgentStatus::Done | AgentStatus::Waiting | AgentStatus::Error
        );
        let transitioned_to_alert = window.agent.unread
            && is_alert_status
            && (prev.status != new_state.status
                || !prev.unread
                || prev.blocked_kind != new_state.blocked_kind
                || prev.summary != new_state.summary);
        if transitioned_to_alert {
            Some(AgentAlert {
                node_id: node_id.clone(),
                node_name: node_name.to_string(),
                window_id: window.window_id.clone(),
                window_title: window.title.clone(),
                status: window.agent.status,
                blocked_kind: window.agent.blocked_kind,
                agent_name: window.agent.agent_name.clone(),
                summary: window.agent.summary.clone(),
            })
        } else {
            None
        }
    }

    pub(crate) fn seed_agent_sessions(&mut self, node_id: &NodeId, sessions: &[AgentSessionInfo]) {
        for s in sessions {
            self.known
                .entry((node_id.clone(), WindowId(s.session_id.0.clone())))
                .or_insert_with(|| TrackedAgentState::from_agent_info(&s.agent));
        }
    }

    pub(crate) fn observe_agent_session(
        &mut self,
        node_id: &NodeId,
        node_name: &str,
        session: &AgentSessionInfo,
    ) -> Option<AgentAlert> {
        let wid = WindowId(session.session_id.0.clone());
        let key = (node_id.clone(), wid.clone());
        let new_state = TrackedAgentState::from_agent_info(&session.agent);
        let prev = self.known.insert(key, new_state.clone());
        // Never fire alerts on the very first observation of an existing session.
        let prev = prev?;
        let is_alert_status = matches!(
            session.agent.status,
            AgentStatus::Done | AgentStatus::Waiting | AgentStatus::Error
        );
        let transitioned_to_alert = session.agent.unread
            && is_alert_status
            && (prev.status != new_state.status
                || !prev.unread
                || prev.blocked_kind != new_state.blocked_kind
                || prev.summary != new_state.summary);
        if transitioned_to_alert {
            Some(AgentAlert {
                node_id: node_id.clone(),
                node_name: node_name.to_string(),
                window_id: wid,
                window_title: session.title.clone(),
                status: session.agent.status,
                blocked_kind: session.agent.blocked_kind,
                agent_name: session
                    .agent
                    .agent_name
                    .clone()
                    .or_else(|| Some(session.provider.display_name().to_string())),
                summary: session.agent.summary.clone(),
            })
        } else {
            None
        }
    }

    pub(crate) fn remove_window(&mut self, node_id: &NodeId, window_id: &WindowId) {
        self.known.remove(&(node_id.clone(), window_id.clone()));
    }

    pub(crate) fn remove_agent_session(&mut self, node_id: &NodeId, session_id: &AgentSessionId) {
        self.known
            .remove(&(node_id.clone(), WindowId(session_id.0.clone())));
    }

    pub(crate) fn remove_node(&mut self, node_id: &NodeId) {
        self.known.retain(|(nid, _), _| nid != node_id);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use nyaterminal_proto::{AgentInfo, TerminalSize};
    use std::collections::BTreeMap;

    fn sample_window(
        node_id: &str,
        window_id: &str,
        status: AgentStatus,
        unread: bool,
        blocked_kind: Option<BlockedKind>,
        summary: Option<&str>,
    ) -> WindowInfo {
        WindowInfo {
            window_id: WindowId(window_id.to_string()),
            node_id: NodeId(node_id.to_string()),
            title: "zsh".to_string(),
            cwd: Some("/tmp".to_string()),
            foreground_process: None,
            size: TerminalSize { cols: 80, rows: 24 },
            active_controller: None,
            agent: AgentInfo {
                status,
                agent_name: Some("Claude Code".to_string()),
                summary: summary.map(str::to_string),
                updated_at: 100,
                unread,
                blocked_kind,
                progress: None,
            },
            progress: None,
            last_command_exit_code: None,
            exited: false,
            exit_code: None,
            created_at: 1,
            last_activity_at: 100,
            labels: BTreeMap::new(),
        }
    }

    #[test]
    fn tracker_suppresses_initial_observation_and_dedups_identical_events() {
        let mut tracker = AgentStateTracker::new();
        let node = NodeId("host-1".into());

        let initial_done =
            sample_window("host-1", "w-1", AgentStatus::Done, true, None, Some("Old"));
        tracker.seed(&node, std::slice::from_ref(&initial_done));
        assert!(tracker.observe(&node, "Mac", &initial_done).is_none());

        let w2_idle = sample_window("host-1", "w-2", AgentStatus::Idle, false, None, None);
        assert!(tracker.observe(&node, "Mac", &w2_idle).is_none());

        let w2_working = sample_window("host-1", "w-2", AgentStatus::Working, false, None, None);
        assert!(tracker.observe(&node, "Mac", &w2_working).is_none());

        let w2_done = sample_window(
            "host-1",
            "w-2",
            AgentStatus::Done,
            true,
            None,
            Some("Build finished"),
        );
        let first = tracker.observe(&node, "Mac", &w2_done);
        assert!(first.is_some());
        assert_eq!(first.unwrap().summary.as_deref(), Some("Build finished"));
        assert!(tracker.observe(&node, "Mac", &w2_done).is_none());
    }

    #[test]
    fn tracker_emits_alert_for_distinct_consecutive_unread_notifications() {
        let mut tracker = AgentStateTracker::new();
        let node = NodeId("host-1".into());

        let idle = sample_window("host-1", "w-1", AgentStatus::Idle, false, None, None);
        assert!(tracker.observe(&node, "Mac", &idle).is_none());

        let done1 = sample_window(
            "host-1",
            "w-1",
            AgentStatus::Done,
            true,
            None,
            Some("Task 1 finished"),
        );
        assert!(tracker.observe(&node, "Mac", &done1).is_some());

        let done2 = sample_window(
            "host-1",
            "w-1",
            AgentStatus::Done,
            true,
            None,
            Some("Task 2 finished"),
        );
        let alert2 = tracker.observe(&node, "Mac", &done2);
        assert!(alert2.is_some());
        assert_eq!(alert2.unwrap().summary.as_deref(), Some("Task 2 finished"));

        let wait_perm = sample_window(
            "host-1",
            "w-1",
            AgentStatus::Waiting,
            true,
            Some(BlockedKind::Permission),
            Some("Run bash?"),
        );
        assert!(tracker.observe(&node, "Mac", &wait_perm).is_some());

        let wait_q = sample_window(
            "host-1",
            "w-1",
            AgentStatus::Waiting,
            true,
            Some(BlockedKind::Question),
            Some("Pick an option"),
        );
        let q_alert = tracker.observe(&node, "Mac", &wait_q);
        assert!(q_alert.is_some());
        assert_eq!(q_alert.unwrap().blocked_kind, Some(BlockedKind::Question));

        tracker.remove_node(&node);
        assert!(tracker.observe(&node, "Mac", &wait_q).is_none());
    }

    #[test]
    fn tracker_fires_once_after_reconnect_if_finished_while_offline() {
        let mut tracker = AgentStateTracker::new();
        let node = NodeId("host-1".into());

        let working = sample_window("host-1", "w-1", AgentStatus::Working, false, None, None);
        tracker.seed(&node, std::slice::from_ref(&working));

        let done = sample_window(
            "host-1",
            "w-1",
            AgentStatus::Done,
            true,
            None,
            Some("Finished offline"),
        );
        tracker.seed(&node, std::slice::from_ref(&done));
        assert!(tracker.observe(&node, "Mac", &done).is_some());
        assert!(tracker.observe(&node, "Mac", &done).is_none());
    }

    #[test]
    fn tracker_observes_native_agent_session_transitions() {
        use nyaterminal_proto::{AgentCapabilities, AgentProviderId};

        let make_session = |sid: &str,
                            status: AgentStatus,
                            unread: bool,
                            blocked_kind: Option<BlockedKind>,
                            summary: Option<&str>| {
            AgentSessionInfo {
                session_id: AgentSessionId(sid.to_string()),
                node_id: NodeId("host-1".into()),
                provider: AgentProviderId::Codex,
                title: "Refactor tests".into(),
                cwd: "/tmp/repo".into(),
                external_session_id: None,
                agent: AgentInfo {
                    status,
                    agent_name: None,
                    summary: summary.map(str::to_string),
                    updated_at: 200,
                    unread,
                    blocked_kind,
                    progress: None,
                },
                capabilities: AgentCapabilities::default(),
                current_model: None,
                current_mode: None,
                active_subagents: 0,
                pending_interactions: 0,
                context_used: 0,
                context_window: 0,
                labels: BTreeMap::new(),
                created_at: 100,
                last_activity_at: 200,
                epoch: 1,
            }
        };

        let mut tracker = AgentStateTracker::new();
        let node = NodeId("host-1".into());

        // Initial seed suppresses historical Done session alert.
        let s0 = make_session("as-0", AgentStatus::Done, true, None, Some("Old"));
        tracker.seed_agent_sessions(&node, std::slice::from_ref(&s0));
        assert!(tracker.observe_agent_session(&node, "Mac", &s0).is_none());

        // New session starts Working -> transitions to Waiting -> fires alert using session_id as WindowId.
        let s1_work = make_session("as-1", AgentStatus::Working, false, None, None);
        assert!(
            tracker
                .observe_agent_session(&node, "Mac", &s1_work)
                .is_none()
        );

        let s1_wait = make_session(
            "as-1",
            AgentStatus::Waiting,
            true,
            Some(BlockedKind::Permission),
            Some("Approve tool"),
        );
        let alert = tracker
            .observe_agent_session(&node, "Mac", &s1_wait)
            .expect("expected alert on Waiting transition");
        assert_eq!(alert.window_id, WindowId("as-1".into()));
        assert_eq!(alert.agent_name.as_deref(), Some("Codex"));
        assert_eq!(alert.blocked_kind, Some(BlockedKind::Permission));

        // Dedup identical Waiting state.
        assert!(
            tracker
                .observe_agent_session(&node, "Mac", &s1_wait)
                .is_none()
        );

        // Removing clears state so a later observation behaves like first-seen.
        tracker.remove_agent_session(&node, &AgentSessionId("as-1".into()));
        assert!(
            tracker
                .observe_agent_session(&node, "Mac", &s1_wait)
                .is_none()
        );
    }
}

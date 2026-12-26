use nyaterminal_proto::{AgentStatus, BlockedKind, NodeId, WindowId, WindowInfo};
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
        Self {
            status: w.agent.status,
            unread: w.agent.unread,
            blocked_kind: w.agent.blocked_kind,
            summary: w.agent.summary.clone(),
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

    pub(crate) fn remove_window(&mut self, node_id: &NodeId, window_id: &WindowId) {
        self.known.remove(&(node_id.clone(), window_id.clone()));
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
}

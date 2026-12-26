use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum AgentStatus {
    #[default]
    Idle,
    Working,
    Waiting,
    Done,
    Error,
}

/// Optional OSC 7501 sub-kind explaining why an agent is blocked/waiting.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum BlockedKind {
    Permission,
    Question,
    Auth,
}

/// Terminal task progress state (OSC 9;4).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ProgressState {
    Normal,
    Error,
    Indeterminate,
    Paused,
}

/// Structured terminal progress report (OSC 9;4).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct TerminalProgress {
    pub state: ProgressState,
    /// Percentage `0..=100` when determinate; `None` for indeterminate or unspecified.
    pub percent: Option<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct AgentInfo {
    pub status: AgentStatus,
    pub agent_name: Option<String>,
    pub summary: Option<String>,
    pub updated_at: i64,
    pub unread: bool,
    #[serde(default)]
    pub blocked_kind: Option<BlockedKind>,
    #[serde(default)]
    pub progress: Option<u8>,
}

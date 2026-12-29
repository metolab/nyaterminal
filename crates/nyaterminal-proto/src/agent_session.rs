//! Canonical protocol types for first-class Native Agent Sessions.
//!
//! All types in this module are strictly vendor-agnostic so `nyaterminald`,
//! `nyaterminal-core`, CLI, and Apple UI render Claude Code, Codex, and
//! Antigravity (`agy`) uniformly without vendor special-casing.
//!
//! IMPORTANT: Every type here must round-trip cleanly through BOTH `postcard`
//! (wire framing — no `#[serde(flatten)]`, no internally tagged enums, no
//! `serde_json::Value`) and `serde_json` (UniFFI / Swift `Codable`).

use crate::{AgentInfo, NodeId, ProtoError};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fmt;
use std::str::FromStr;

pub const ROOT_AGENT_NODE_ID: &str = "root";

/// Unique identifier for a Native Agent Session (ULID).
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct AgentSessionId(pub String);

impl AgentSessionId {
    pub fn new() -> Self {
        Self(ulid::Ulid::new().to_string())
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl Default for AgentSessionId {
    fn default() -> Self {
        Self::new()
    }
}

impl fmt::Display for AgentSessionId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// Supported native coding-agent vendors.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AgentProviderId {
    Agy,
    Claude,
    Codex,
}

impl AgentProviderId {
    pub const ALL: [Self; 3] = [Self::Agy, Self::Claude, Self::Codex];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Agy => "agy",
            Self::Claude => "claude",
            Self::Codex => "codex",
        }
    }

    pub fn display_name(self) -> &'static str {
        match self {
            Self::Agy => "Antigravity",
            Self::Claude => "Claude Code",
            Self::Codex => "Codex",
        }
    }

    pub fn default_binary_name(self) -> &'static str {
        match self {
            Self::Agy => "agy",
            Self::Claude => "claude",
            Self::Codex => "codex",
        }
    }
}

impl fmt::Display for AgentProviderId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.as_str())
    }
}

impl FromStr for AgentProviderId {
    type Err = ProtoError;

    fn from_str(s: &str) -> Result<Self, Self::Err> {
        match s.trim().to_ascii_lowercase().as_str() {
            "agy" | "antigravity" => Ok(Self::Agy),
            "claude" | "claude-code" | "claudecode" => Ok(Self::Claude),
            "codex" | "openai-codex" => Ok(Self::Codex),
            other => Err(ProtoError::InvalidArgument(format!(
                "unknown agent provider '{other}' (expected agy, claude, or codex)"
            ))),
        }
    }
}

/// Host-side availability probe for an agent provider binary.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderAvailability {
    pub provider: AgentProviderId,
    pub installed: bool,
    pub binary_path: Option<String>,
    pub version: Option<String>,
    pub detail: Option<String>,
}

/// Capability flags negotiated by a provider session. UI affordances read these
/// flags instead of switching on vendor names.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct AgentCapabilities {
    pub supports_thinking: bool,
    pub supports_subagents: bool,
    pub supports_steer: bool,
    pub supports_rewind: bool,
    pub supports_context_breakdown: bool,
    pub supports_quota: bool,
    pub supports_images: bool,
    pub supports_slash_commands: bool,
    pub supports_session_resume: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentConfigCategory {
    Model,
    Mode,
    Effort,
    Other,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentConfigChoice {
    pub value: String,
    pub name: String,
    pub description: Option<String>,
}

/// Data-driven session option (model, reasoning effort, execution/permission mode, etc.).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentConfigOption {
    pub id: String,
    pub name: String,
    pub category: AgentConfigCategory,
    pub current_value: String,
    pub options: Vec<AgentConfigChoice>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentSlashCommand {
    pub name: String,
    pub description: String,
    pub argument_hint: Option<String>,
}

/// Attachment included with a user prompt (e.g., workspace file or uploaded image path).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentAttachment {
    pub kind: AgentAttachmentKind,
    pub path: String,
    pub mime_type: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentAttachmentKind {
    File,
    Image,
}

/// Token metrics for a single turn, subagent, or cumulative session total.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct TokenUsage {
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cached_read_tokens: u64,
    pub cached_write_tokens: u64,
    pub reasoning_tokens: u64,
    pub total_tokens: u64,
}

impl TokenUsage {
    pub fn accumulate(&mut self, other: &Self) {
        self.input_tokens = self.input_tokens.saturating_add(other.input_tokens);
        self.output_tokens = self.output_tokens.saturating_add(other.output_tokens);
        self.cached_read_tokens = self
            .cached_read_tokens
            .saturating_add(other.cached_read_tokens);
        self.cached_write_tokens = self
            .cached_write_tokens
            .saturating_add(other.cached_write_tokens);
        self.reasoning_tokens = self.reasoning_tokens.saturating_add(other.reasoning_tokens);
        self.total_tokens = self.total_tokens.saturating_add(other.total_tokens);
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContextBreakdownItem {
    pub category: String,
    pub tokens: u64,
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct AgentUsageState {
    pub context_used: u64,
    pub context_window: u64,
    pub last_turn: TokenUsage,
    pub cumulative: TokenUsage,
    pub cost_usd: Option<f64>,
    pub breakdown: Vec<ContextBreakdownItem>,
    pub updated_at: i64,
}

/// Standardized subscription/account quota window bucket (`used_fraction` in `0.0..=1.0`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct QuotaBucket {
    pub id: String,
    pub group: String,
    pub name: String,
    pub window: String,
    pub used_fraction: f64,
    pub reset_time: Option<String>,
    pub detail: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct AgentQuotaState {
    pub buckets: Vec<QuotaBucket>,
    pub credits_summary: Option<String>,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SubagentStatus {
    Running,
    Waiting,
    Completed,
    Failed,
    Cancelled,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SubagentInfo {
    pub node_id: String,
    pub parent_node_id: String,
    pub role: String,
    pub agent_type: Option<String>,
    pub title: Option<String>,
    pub status: SubagentStatus,
    pub summary: Option<String>,
    pub tool_uses: u32,
    pub usage: Option<TokenUsage>,
    pub started_at: i64,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ToolCategory {
    Shell,
    FileRead,
    FileEdit,
    Search,
    Web,
    Mcp,
    Subagent,
    Plan,
    Question,
    Other,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ToolCallStatus {
    Pending,
    Running,
    WaitingApproval,
    Completed,
    Failed,
    Cancelled,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ToolDiff {
    pub path: String,
    pub old_text: Option<String>,
    pub new_text: Option<String>,
    pub unified_diff: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentMessageRole {
    User,
    Assistant,
    System,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentBlockKind {
    Text,
    Thinking,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PlanEntry {
    pub content: String,
    pub status: String,
    pub priority: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum NoticeLevel {
    Info,
    Warning,
    Error,
}

/// Canonical timeline element belonging to either `"root"` or a subagent `node_id`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AgentTimelineItem {
    Message {
        item_id: String,
        node_id: String,
        role: AgentMessageRole,
        kind: AgentBlockKind,
        text: String,
        streaming: bool,
        created_at: i64,
    },
    ToolCall {
        call_id: String,
        node_id: String,
        name: String,
        title: String,
        category: ToolCategory,
        status: ToolCallStatus,
        input_json: Option<String>,
        output: Option<String>,
        diff: Option<ToolDiff>,
        child_node_id: Option<String>,
        started_at: i64,
        updated_at: i64,
    },
    Plan {
        item_id: String,
        node_id: String,
        entries: Vec<PlanEntry>,
        updated_at: i64,
    },
    Notice {
        item_id: String,
        node_id: String,
        level: NoticeLevel,
        text: String,
        created_at: i64,
    },
}

impl AgentTimelineItem {
    pub fn id(&self) -> &str {
        match self {
            Self::Message { item_id, .. }
            | Self::Plan { item_id, .. }
            | Self::Notice { item_id, .. } => item_id,
            Self::ToolCall { call_id, .. } => call_id,
        }
    }

    pub fn node_id(&self) -> &str {
        match self {
            Self::Message { node_id, .. }
            | Self::ToolCall { node_id, .. }
            | Self::Plan { node_id, .. }
            | Self::Notice { node_id, .. } => node_id,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum InteractionKind {
    Permission,
    Question,
    PlanApproval,
    Elicitation,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InteractionOption {
    pub id: String,
    pub label: String,
    pub description: Option<String>,
    /// Semantic hint: `"allow"`, `"allow_always"`, `"deny"`, `"default"`.
    pub style: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InteractionQuestion {
    pub id: String,
    pub header: Option<String>,
    pub question: String,
    pub multi_select: bool,
    pub options: Vec<InteractionOption>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PendingInteraction {
    pub request_id: String,
    pub node_id: String,
    pub kind: InteractionKind,
    pub title: String,
    pub detail: Option<String>,
    pub tool_name: Option<String>,
    pub tool_input_json: Option<String>,
    pub diff: Option<ToolDiff>,
    pub options: Vec<InteractionOption>,
    pub questions: Vec<InteractionQuestion>,
    pub created_at: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InteractionReply {
    pub request_id: String,
    pub selected_option_id: Option<String>,
    pub answers: BTreeMap<String, Vec<String>>,
    pub free_text: Option<String>,
    pub allow: bool,
}

/// Summary record for fleet & sidebar presentation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentSessionInfo {
    pub session_id: AgentSessionId,
    pub node_id: NodeId,
    pub provider: AgentProviderId,
    pub title: String,
    pub cwd: String,
    pub external_session_id: Option<String>,
    pub agent: AgentInfo,
    pub capabilities: AgentCapabilities,
    pub current_model: Option<String>,
    pub current_mode: Option<String>,
    pub active_subagents: u32,
    pub pending_interactions: u32,
    pub context_used: u64,
    pub context_window: u64,
    pub labels: BTreeMap<String, String>,
    pub created_at: i64,
    pub last_activity_at: i64,
    pub epoch: u64,
}

/// Atomic state snapshot sent on cold attach or slow-consumer resync at exact `(epoch, seq)`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AgentSessionSnapshot {
    pub info: AgentSessionInfo,
    pub seq: u64,
    pub items: Vec<AgentTimelineItem>,
    pub subagents: Vec<SubagentInfo>,
    pub pending_interactions: Vec<PendingInteraction>,
    pub config_options: Vec<AgentConfigOption>,
    pub commands: Vec<AgentSlashCommand>,
    pub usage: AgentUsageState,
    pub quota: Option<AgentQuotaState>,
    pub prompt_suggestions: Vec<String>,
}

/// Incremental canonical event emitted by `AgentSessionActor` with monotonic `seq`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SequencedAgentEvent {
    pub seq: u64,
    pub timestamp: i64,
    pub event: AgentEventKind,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[allow(clippy::large_enum_variant)]
pub enum AgentEventKind {
    ItemUpsert(AgentTimelineItem),
    MessageAppend {
        item_id: String,
        node_id: String,
        role: AgentMessageRole,
        kind: AgentBlockKind,
        delta: String,
        finished: bool,
    },
    ToolOutputAppend {
        call_id: String,
        node_id: String,
        delta: String,
    },
    SubagentUpsert(SubagentInfo),
    InteractionRequested(PendingInteraction),
    InteractionResolved {
        request_id: String,
    },
    UsageUpdated(AgentUsageState),
    QuotaUpdated(AgentQuotaState),
    ConfigOptionsUpdated(Vec<AgentConfigOption>),
    CommandsUpdated(Vec<AgentSlashCommand>),
    StatusUpdated {
        agent: AgentInfo,
        title: Option<String>,
        external_session_id: Option<String>,
    },
    PromptSuggestionsUpdated(Vec<String>),
    SessionError {
        message: String,
    },
}

/// Host-wide native agent session catalog events pushed only to clients that
/// explicitly subscribed via `RpcOp::SubscribeAgentSessions`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
#[allow(clippy::large_enum_variant)]
pub enum AgentHostEvent {
    SessionSnapshot { sessions: Vec<AgentSessionInfo> },
    SessionUpserted(AgentSessionInfo),
    SessionRemoved { session_id: AgentSessionId },
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{AgentStatus, BlockedKind, decode_wire, encode_wire};

    #[test]
    fn provider_id_parsing_and_display() {
        assert_eq!(
            "agy".parse::<AgentProviderId>().unwrap(),
            AgentProviderId::Agy
        );
        assert_eq!(
            "Antigravity".parse::<AgentProviderId>().unwrap(),
            AgentProviderId::Agy
        );
        assert_eq!(
            "claude-code".parse::<AgentProviderId>().unwrap(),
            AgentProviderId::Claude
        );
        assert_eq!(
            "codex".parse::<AgentProviderId>().unwrap(),
            AgentProviderId::Codex
        );
        assert!("unknown".parse::<AgentProviderId>().is_err());
    }

    #[test]
    fn snapshot_and_events_roundtrip_postcard_and_json() {
        let sid = AgentSessionId::new();
        let snapshot = AgentSessionSnapshot {
            info: AgentSessionInfo {
                session_id: sid.clone(),
                node_id: NodeId("ntn_host".into()),
                provider: AgentProviderId::Agy,
                title: "Refactor protocol".into(),
                cwd: "/tmp/repo".into(),
                external_session_id: Some("ext-123".into()),
                agent: AgentInfo {
                    status: AgentStatus::Waiting,
                    agent_name: Some("Antigravity".into()),
                    summary: Some("Needs approval".into()),
                    updated_at: 1_700_000_000,
                    unread: true,
                    blocked_kind: Some(BlockedKind::Permission),
                    progress: Some(42),
                },
                capabilities: AgentCapabilities {
                    supports_thinking: true,
                    supports_subagents: true,
                    supports_quota: true,
                    ..Default::default()
                },
                current_model: Some("gemini-4-neon".into()),
                current_mode: Some("default".into()),
                active_subagents: 1,
                pending_interactions: 1,
                context_used: 12_000,
                context_window: 1_048_576,
                labels: BTreeMap::new(),
                created_at: 1_700_000_000,
                last_activity_at: 1_700_000_010,
                epoch: 1,
            },
            seq: 5,
            items: vec![
                AgentTimelineItem::Message {
                    item_id: "m1".into(),
                    node_id: ROOT_AGENT_NODE_ID.into(),
                    role: AgentMessageRole::Assistant,
                    kind: AgentBlockKind::Thinking,
                    text: "Inspecting files".into(),
                    streaming: false,
                    created_at: 1_700_000_001,
                },
                AgentTimelineItem::ToolCall {
                    call_id: "t1".into(),
                    node_id: ROOT_AGENT_NODE_ID.into(),
                    name: "edit_file".into(),
                    title: "Edit main.rs".into(),
                    category: ToolCategory::FileEdit,
                    status: ToolCallStatus::Completed,
                    input_json: Some("{\"path\":\"src/main.rs\"}".into()),
                    output: Some("ok".into()),
                    diff: Some(ToolDiff {
                        path: "src/main.rs".into(),
                        old_text: Some("old".into()),
                        new_text: Some("new".into()),
                        unified_diff: Some("@@ -1 +1 @@\n-old\n+new".into()),
                    }),
                    child_node_id: None,
                    started_at: 1_700_000_002,
                    updated_at: 1_700_000_003,
                },
                AgentTimelineItem::Plan {
                    item_id: "p1".into(),
                    node_id: ROOT_AGENT_NODE_ID.into(),
                    entries: vec![PlanEntry {
                        content: "Add tests".into(),
                        status: "in_progress".into(),
                        priority: Some("high".into()),
                    }],
                    updated_at: 1_700_000_004,
                },
                AgentTimelineItem::Notice {
                    item_id: "n1".into(),
                    node_id: ROOT_AGENT_NODE_ID.into(),
                    level: NoticeLevel::Info,
                    text: "Compacted".into(),
                    created_at: 1_700_000_005,
                },
            ],
            subagents: vec![SubagentInfo {
                node_id: "sub-1".into(),
                parent_node_id: ROOT_AGENT_NODE_ID.into(),
                role: "Codebase Researcher".into(),
                agent_type: Some("research".into()),
                title: Some("Survey crate".into()),
                status: SubagentStatus::Running,
                summary: None,
                tool_uses: 3,
                usage: Some(TokenUsage {
                    input_tokens: 1000,
                    output_tokens: 200,
                    cached_read_tokens: 500,
                    cached_write_tokens: 0,
                    reasoning_tokens: 50,
                    total_tokens: 1200,
                }),
                started_at: 1_700_000_002,
                updated_at: 1_700_000_005,
            }],
            pending_interactions: vec![PendingInteraction {
                request_id: "req-1".into(),
                node_id: ROOT_AGENT_NODE_ID.into(),
                kind: InteractionKind::Permission,
                title: "Run cargo test".into(),
                detail: Some("Workspace test".into()),
                tool_name: Some("run_command".into()),
                tool_input_json: Some("{\"cmd\":\"cargo test\"}".into()),
                diff: None,
                options: vec![InteractionOption {
                    id: "allow_once".into(),
                    label: "Allow once".into(),
                    description: None,
                    style: Some("allow".into()),
                }],
                questions: vec![],
                created_at: 1_700_000_005,
            }],
            config_options: vec![AgentConfigOption {
                id: "model".into(),
                name: "Model".into(),
                category: AgentConfigCategory::Model,
                current_value: "gemini-4-neon".into(),
                options: vec![AgentConfigChoice {
                    value: "gemini-4-neon".into(),
                    name: "Gemini Neon".into(),
                    description: None,
                }],
            }],
            commands: vec![AgentSlashCommand {
                name: "compact".into(),
                description: "Compact context".into(),
                argument_hint: None,
            }],
            usage: AgentUsageState {
                context_used: 12_000,
                context_window: 1_048_576,
                last_turn: TokenUsage {
                    input_tokens: 11_000,
                    output_tokens: 1_000,
                    cached_read_tokens: 5_000,
                    cached_write_tokens: 0,
                    reasoning_tokens: 300,
                    total_tokens: 12_000,
                },
                cumulative: TokenUsage {
                    input_tokens: 11_000,
                    output_tokens: 1_000,
                    cached_read_tokens: 5_000,
                    cached_write_tokens: 0,
                    reasoning_tokens: 300,
                    total_tokens: 12_000,
                },
                cost_usd: Some(0.012),
                breakdown: vec![ContextBreakdownItem {
                    category: "system".into(),
                    tokens: 2000,
                }],
                updated_at: 1_700_000_005,
            },
            quota: Some(AgentQuotaState {
                buckets: vec![QuotaBucket {
                    id: "5h".into(),
                    group: "Gemini".into(),
                    name: "5-hour window".into(),
                    window: "5h".into(),
                    used_fraction: 0.25,
                    reset_time: Some("2026-12-29T17:00:00Z".into()),
                    detail: None,
                }],
                credits_summary: None,
                updated_at: 1_700_000_005,
            }),
            prompt_suggestions: vec!["Run cargo clippy".into()],
        };

        let wire = encode_wire(&snapshot).unwrap();
        let decoded: AgentSessionSnapshot = decode_wire(&wire).unwrap();
        assert_eq!(decoded, snapshot);

        let json = serde_json::to_string(&snapshot).unwrap();
        let json_decoded: AgentSessionSnapshot = serde_json::from_str(&json).unwrap();
        assert_eq!(json_decoded, snapshot);

        let ev = SequencedAgentEvent {
            seq: 6,
            timestamp: 1_700_000_006,
            event: AgentEventKind::MessageAppend {
                item_id: "m2".into(),
                node_id: "sub-1".into(),
                role: AgentMessageRole::Assistant,
                kind: AgentBlockKind::Text,
                delta: "Hello".into(),
                finished: false,
            },
        };
        let ev_wire = encode_wire(&ev).unwrap();
        let ev_dec: SequencedAgentEvent = decode_wire(&ev_wire).unwrap();
        assert_eq!(ev_dec, ev);

        let ev_json = serde_json::to_string(&ev).unwrap();
        let ev_json_dec: SequencedAgentEvent = serde_json::from_str(&ev_json).unwrap();
        assert_eq!(ev_json_dec, ev);
    }
}

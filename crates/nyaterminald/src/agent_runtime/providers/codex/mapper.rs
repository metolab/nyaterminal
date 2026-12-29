//! Canonical event & state mapper for OpenAI Codex (`codex app-server` v2).
//!
//! Pure deterministic translation from Codex JSON-RPC notifications, server
//! requests, discovery results, and thread snapshots into vendor-agnostic
//! [`DriverEvent`] and `nyaterminal-proto` canonical structures.

use super::protocol::{
    self, CodexCollaborationMode, CodexCollaborationModeSelection, CodexModelInfo, CodexSkillInfo,
    bool_field, f64_field, humanize_token, i64_field, rpc_id_to_string, str_field, u64_field,
    val_field,
};
use crate::agent_runtime::driver::DriverEvent;
use chrono::{DateTime, SecondsFormat, Utc};
use nyaterminal_proto::{
    AgentBlockKind, AgentCapabilities, AgentConfigCategory, AgentConfigChoice, AgentConfigOption,
    AgentMessageRole, AgentQuotaState, AgentSlashCommand, AgentStatus, AgentTimelineItem,
    AgentUsageState, BlockedKind, InteractionKind, InteractionOption, InteractionQuestion,
    InteractionReply, NoticeLevel, PendingInteraction, PlanEntry, QuotaBucket, ROOT_AGENT_NODE_ID,
    SubagentInfo, SubagentStatus, TokenUsage, ToolCallStatus, ToolCategory, ToolDiff,
};
use serde_json::{Map, Value, json};
use std::collections::{BTreeMap, HashMap, HashSet};

const MAX_CACHED_TOOL_OUTPUT_BYTES: usize = 256 * 1024;
const DEFAULT_EFFORTS: [&str; 4] = ["low", "medium", "high", "xhigh"];
const APPROVAL_POLICIES: [(&str, &str, &str); 4] = [
    (
        "on-request",
        "On Request",
        "Ask for approval when commands or edits require escalation",
    ),
    (
        "untrusted",
        "Untrusted Only",
        "Approve every untrusted command or file edit",
    ),
    (
        "on-failure",
        "On Failure",
        "Run inside sandbox and ask only if a command fails",
    ),
    ("never", "Never", "Never prompt for interactive approvals"),
];

pub fn codex_capabilities() -> AgentCapabilities {
    AgentCapabilities {
        supports_thinking: true,
        supports_subagents: true,
        supports_steer: true,
        supports_rewind: false,
        supports_context_breakdown: false,
        supports_quota: true,
        supports_images: true,
        supports_slash_commands: true,
        supports_session_resume: true,
    }
}

pub fn is_approval_policy_value(value: &str) -> bool {
    APPROVAL_POLICIES.iter().any(|(v, _, _)| *v == value)
}

// ── Session Config & Slash Commands ──────────────────────────────────────────

#[derive(Debug, Clone)]
pub struct CodexSessionConfig {
    models: Vec<CodexModelInfo>,
    modes: Vec<CodexCollaborationMode>,
    selected_model: Option<String>,
    selected_effort: Option<String>,
    selected_mode: String,
    approval_policy: String,
}

impl CodexSessionConfig {
    pub fn new(
        models: Vec<CodexModelInfo>,
        modes: Vec<CodexCollaborationMode>,
        initial_model: Option<String>,
        initial_effort: Option<String>,
        initial_mode: Option<String>,
        initial_approval_policy: Option<String>,
    ) -> Self {
        let selected_model = initial_model.filter(|s| !s.trim().is_empty()).or_else(|| {
            models
                .iter()
                .find(|m| m.is_default)
                .or_else(|| models.first())
                .map(|m| m.id.clone())
        });

        let selected_effort = initial_effort
            .filter(|s| !s.trim().is_empty())
            .or_else(|| {
                selected_model
                    .as_deref()
                    .and_then(|mid| models.iter().find(|m| m.id == mid))
                    .and_then(|m| m.default_effort.clone())
            })
            .or_else(|| Some("medium".to_string()));

        let mut resolved_mode = None;
        let mut resolved_policy = initial_approval_policy.filter(|s| !s.trim().is_empty());

        if let Some(m) = initial_mode.filter(|s| !s.trim().is_empty()) {
            if is_approval_policy_value(&m) && !modes.iter().any(|cm| cm.mode == m) {
                resolved_policy = Some(m);
            } else {
                resolved_mode = Some(m);
            }
        }

        let selected_mode = resolved_mode
            .or_else(|| {
                modes
                    .iter()
                    .find(|m| m.mode == "default")
                    .or_else(|| modes.first())
                    .map(|m| m.mode.clone())
            })
            .unwrap_or_else(|| "default".to_string());

        let approval_policy = resolved_policy.unwrap_or_else(|| "on-request".to_string());

        Self {
            models,
            modes,
            selected_model,
            selected_effort,
            selected_mode,
            approval_policy,
        }
    }

    pub fn selected_model(&self) -> Option<&str> {
        self.selected_model.as_deref()
    }

    pub fn selected_effort(&self) -> Option<&str> {
        self.selected_effort.as_deref()
    }

    pub fn selected_approval_policy(&self) -> Option<&str> {
        Some(self.approval_policy.as_str())
    }

    pub fn collaboration_mode_selection(&self) -> Option<CodexCollaborationModeSelection> {
        let mask = self.modes.iter().find(|m| m.mode == self.selected_mode);
        // Only send collaborationMode when we have a model or non-default mode / discovered mask.
        if mask.is_none() && self.selected_mode == "default" && self.selected_model.is_none() {
            return None;
        }
        Some(CodexCollaborationModeSelection {
            mode: self.selected_mode.clone(),
            model: self
                .selected_model
                .clone()
                .or_else(|| mask.and_then(|m| m.model.clone())),
            reasoning_effort: self
                .selected_effort
                .clone()
                .or_else(|| mask.and_then(|m| m.reasoning_effort.clone())),
            developer_instructions: mask.and_then(|m| m.developer_instructions.clone()),
        })
    }

    pub fn build_config_options(&self) -> Vec<AgentConfigOption> {
        let mut opts = Vec::with_capacity(4);

        // 1. Model option
        let mut model_choices: Vec<AgentConfigChoice> = self
            .models
            .iter()
            .map(|m| AgentConfigChoice {
                value: m.id.clone(),
                name: m.display_name.clone(),
                description: m.description.clone(),
            })
            .collect();
        if let Some(sel) = &self.selected_model
            && !model_choices.iter().any(|c| c.value == *sel)
        {
            model_choices.insert(
                0,
                AgentConfigChoice {
                    value: sel.clone(),
                    name: sel.clone(),
                    description: None,
                },
            );
        }
        opts.push(AgentConfigOption {
            id: "model".into(),
            name: "Model".into(),
            category: AgentConfigCategory::Model,
            current_value: self.selected_model.clone().unwrap_or_default(),
            options: model_choices,
        });

        // 2. Reasoning effort option
        let mut effort_choices: Vec<AgentConfigChoice> = self
            .selected_model
            .as_deref()
            .and_then(|mid| self.models.iter().find(|m| m.id == mid))
            .filter(|m| !m.supported_efforts.is_empty())
            .map(|m| {
                m.supported_efforts
                    .iter()
                    .map(|e| AgentConfigChoice {
                        value: e.value.clone(),
                        name: effort_display_name(&e.value),
                        description: e.description.clone(),
                    })
                    .collect()
            })
            .unwrap_or_else(|| {
                DEFAULT_EFFORTS
                    .iter()
                    .map(|v| AgentConfigChoice {
                        value: (*v).to_string(),
                        name: effort_display_name(v),
                        description: None,
                    })
                    .collect()
            });
        let current_effort = self
            .selected_effort
            .clone()
            .unwrap_or_else(|| "medium".to_string());
        if !current_effort.is_empty() && !effort_choices.iter().any(|c| c.value == current_effort) {
            effort_choices.push(AgentConfigChoice {
                value: current_effort.clone(),
                name: effort_display_name(&current_effort),
                description: None,
            });
        }
        opts.push(AgentConfigOption {
            id: "effort".into(),
            name: "Reasoning Effort".into(),
            category: AgentConfigCategory::Effort,
            current_value: current_effort,
            options: effort_choices,
        });

        // 3. Collaboration mode option
        let mut mode_choices: Vec<AgentConfigChoice> = if self.modes.is_empty() {
            vec![
                AgentConfigChoice {
                    value: "default".into(),
                    name: "Default".into(),
                    description: Some("Standard collaborative coding mode".into()),
                },
                AgentConfigChoice {
                    value: "plan".into(),
                    name: "Plan".into(),
                    description: Some("Create an execution plan before applying edits".into()),
                },
            ]
        } else {
            self.modes
                .iter()
                .map(|m| AgentConfigChoice {
                    value: m.mode.clone(),
                    name: m.name.clone(),
                    description: m.description.clone(),
                })
                .collect()
        };
        if !mode_choices.iter().any(|c| c.value == self.selected_mode) {
            mode_choices.push(AgentConfigChoice {
                value: self.selected_mode.clone(),
                name: humanize_token(&self.selected_mode),
                description: None,
            });
        }
        opts.push(AgentConfigOption {
            id: "mode".into(),
            name: "Mode".into(),
            category: AgentConfigCategory::Mode,
            current_value: self.selected_mode.clone(),
            options: mode_choices,
        });

        // 4. Approval policy option (category Other so it does not overwrite Mode)
        let mut policy_choices: Vec<AgentConfigChoice> = APPROVAL_POLICIES
            .iter()
            .map(|(val, label, desc)| AgentConfigChoice {
                value: (*val).to_string(),
                name: (*label).to_string(),
                description: Some((*desc).to_string()),
            })
            .collect();
        if !policy_choices
            .iter()
            .any(|c| c.value == self.approval_policy)
        {
            policy_choices.push(AgentConfigChoice {
                value: self.approval_policy.clone(),
                name: humanize_token(&self.approval_policy),
                description: None,
            });
        }
        opts.push(AgentConfigOption {
            id: "approval_policy".into(),
            name: "Approval Policy".into(),
            category: AgentConfigCategory::Other,
            current_value: self.approval_policy.clone(),
            options: policy_choices,
        });

        opts
    }

    pub fn set_config(
        &mut self,
        option_id: &str,
        value: String,
    ) -> Result<Vec<AgentConfigOption>, String> {
        let trimmed = value.trim().to_string();
        if trimmed.is_empty() {
            return Err(format!(
                "config option '{option_id}' requires a non-empty value"
            ));
        }
        match option_id {
            "model" => {
                self.selected_model = Some(trimmed.clone());
                if let Some(model) = self.models.iter().find(|m| m.id == trimmed)
                    && !model.supported_efforts.is_empty()
                    && self
                        .selected_effort
                        .as_deref()
                        .is_some_and(|cur| !model.supported_efforts.iter().any(|e| e.value == cur))
                    && let Some(def) = &model.default_effort
                {
                    self.selected_effort = Some(def.clone());
                }
            }
            "effort" | "reasoning_effort" | "reasoningEffort" => {
                self.selected_effort = Some(trimmed);
            }
            "mode" | "collaboration_mode" | "collaborationMode" => {
                self.selected_mode = trimmed;
            }
            "approval_policy" | "approvalPolicy" => {
                self.approval_policy = trimmed;
            }
            other => {
                return Err(format!("unsupported Codex config option '{other}'"));
            }
        }
        Ok(self.build_config_options())
    }
}

pub fn build_slash_commands(skills: &[CodexSkillInfo]) -> Vec<AgentSlashCommand> {
    let mut cmds = vec![
        AgentSlashCommand {
            name: "compact".into(),
            description: "Compact conversation history to free up context window".into(),
            argument_hint: None,
        },
        AgentSlashCommand {
            name: "review".into(),
            description: "Run an automated Codex code review".into(),
            argument_hint: Some("[instructions]".into()),
        },
    ];
    let mut seen: HashSet<String> = cmds.iter().map(|c| c.name.clone()).collect();
    for skill in skills {
        let name = skill.name.trim().trim_start_matches('/').to_string();
        if name.is_empty() || !seen.insert(name.clone()) {
            continue;
        }
        cmds.push(AgentSlashCommand {
            name,
            description: if skill.description.is_empty() {
                "Codex skill".into()
            } else {
                skill.description.clone()
            },
            argument_hint: skill.argument_hint.clone(),
        });
    }
    cmds
}

// ── Rate Limits / Quota Mapping ──────────────────────────────────────────────

pub fn map_rate_limits(value: &Value) -> AgentQuotaState {
    let now = Utc::now().timestamp();
    let mut snapshots: Vec<(String, &Value)> = Vec::new();
    let mut seen_ids: HashSet<String> = HashSet::new();

    if let Some(primary_snap) = val_field(value, &["rateLimits", "rate_limits"]) {
        let id = str_field(primary_snap, &["limitId", "limit_id"])
            .unwrap_or("codex")
            .to_string();
        seen_ids.insert(id.clone());
        snapshots.push((id, primary_snap));
    } else if val_field(value, &["primary", "secondary", "credits"]).is_some() {
        let id = str_field(value, &["limitId", "limit_id"])
            .unwrap_or("codex")
            .to_string();
        seen_ids.insert(id.clone());
        snapshots.push((id, value));
    }

    if let Some(by_id) = val_field(value, &["rateLimitsByLimitId", "rate_limits_by_limit_id"])
        .and_then(Value::as_object)
    {
        let mut keys: Vec<&String> = by_id.keys().collect();
        keys.sort();
        for key in keys {
            if let Some(snap) = by_id.get(key)
                && snap.is_object()
            {
                let id = str_field(snap, &["limitId", "limit_id"])
                    .unwrap_or(key.as_str())
                    .to_string();
                if seen_ids.insert(id.clone()) {
                    snapshots.push((id, snap));
                }
            }
        }
    }

    let mut buckets = Vec::new();
    let mut credits_summary: Option<String> = None;

    for (limit_id, snap) in snapshots {
        let group = str_field(snap, &["limitName", "limit_name"])
            .map(str::to_string)
            .unwrap_or_else(|| {
                if limit_id.eq_ignore_ascii_case("codex") {
                    "Codex".to_string()
                } else {
                    humanize_token(&limit_id)
                }
            });
        let plan_detail = str_field(snap, &["planType", "plan_type"])
            .filter(|s| !s.trim().is_empty())
            .map(|p| format!("Plan: {}", humanize_token(p)));

        for (slot, keys) in [
            ("primary", &["primary"][..]),
            ("secondary", &["secondary"][..]),
        ] {
            if let Some(win) = val_field(snap, keys)
                && let Some(bucket) =
                    map_rate_limit_window(&limit_id, &group, slot, win, plan_detail.as_deref())
            {
                buckets.push(bucket);
            }
        }

        if credits_summary.is_none()
            && let Some(credits) = val_field(snap, &["credits"])
        {
            credits_summary = format_credits_summary(credits);
        }
    }

    AgentQuotaState {
        buckets,
        credits_summary,
        updated_at: now,
    }
}

fn map_rate_limit_window(
    limit_id: &str,
    group: &str,
    slot: &str,
    win: &Value,
    detail: Option<&str>,
) -> Option<QuotaBucket> {
    let used_percent = f64_field(win, &["usedPercent", "used_percent"])?;
    let used_fraction = (used_percent / 100.0).clamp(0.0, 1.0);
    let mins = u64_field(win, &["windowDurationMins", "window_duration_mins"]);
    let (window, name) = match mins {
        Some(m) if m > 0 && m % 1440 == 0 => {
            let days = m / 1440;
            (format!("{days}d"), format!("{days}-day window"))
        }
        Some(m) if m > 0 && m % 60 == 0 => {
            let hours = m / 60;
            (format!("{hours}h"), format!("{hours}-hour window"))
        }
        Some(m) if m > 0 => (format!("{m}m"), format!("{m}-minute window")),
        _ => (slot.to_string(), format!("{} window", humanize_token(slot))),
    };
    let reset_time = format_reset_time(val_field(win, &["resetsAt", "resets_at"]));
    Some(QuotaBucket {
        id: format!("{limit_id}:{slot}"),
        group: group.to_string(),
        name,
        window,
        used_fraction,
        reset_time,
        detail: detail.map(str::to_string),
    })
}

fn format_reset_time(val: Option<&Value>) -> Option<String> {
    let val = val?;
    if let Some(s) = val.as_str() {
        let trimmed = s.trim();
        if !trimmed.is_empty() {
            return Some(trimmed.to_string());
        }
    }
    let raw = val
        .as_i64()
        .or_else(|| val.as_u64().and_then(|u| i64::try_from(u).ok()))
        .or_else(|| val.as_f64().map(|f| f as i64))?;
    if raw <= 0 {
        return None;
    }
    // Support both Unix seconds and Unix milliseconds.
    let secs = if raw > 10_000_000_000 {
        raw / 1000
    } else {
        raw
    };
    DateTime::<Utc>::from_timestamp(secs, 0).map(|dt| dt.to_rfc3339_opts(SecondsFormat::Secs, true))
}

fn format_credits_summary(credits: &Value) -> Option<String> {
    if bool_field(credits, &["unlimited"]) == Some(true) {
        return Some("Unlimited credits".to_string());
    }
    if let Some(bal) = val_field(credits, &["balance"]) {
        if let Some(s) = bal.as_str().map(str::trim).filter(|s| !s.is_empty()) {
            return Some(format!("Credits: {s}"));
        }
        if let Some(n) = bal.as_f64() {
            return Some(format!("Credits: {n:.2}"));
        }
    }
    if bool_field(credits, &["hasCredits", "has_credits"]) == Some(true) {
        return Some("Credits active".to_string());
    }
    None
}

// ── Server Request Tracking & Response Formatting ────────────────────────────

#[derive(Debug, Clone)]
pub enum CodexServerRequestKind {
    CommandApproval,
    FileChangeApproval,
    PermissionsApproval {
        requested_permissions: Option<Value>,
    },
    UserInput {
        question_ids: Vec<String>,
    },
    McpElicitation {
        mode: String,
    },
}

#[derive(Debug, Clone)]
pub struct PendingServerRequest {
    pub rpc_id: Value,
    pub kind: CodexServerRequestKind,
}

#[derive(Debug, Default)]
pub struct MappedNotification {
    pub events: Vec<DriverEvent>,
    pub child_threads_to_read: Vec<String>,
    pub resolved_request_id: Option<String>,
}

// ── Stateful Codex Mapper ────────────────────────────────────────────────────

pub struct CodexMapper {
    root_thread_id: String,
    root_status: AgentStatus,
    active_turns: HashMap<String, String>,
    latest_file_change_call_id: HashMap<String, String>,
    cached_file_diffs: HashMap<String, ToolDiff>,
    streamed_items: HashSet<String>,
    streamed_tool_outputs: HashMap<String, String>,
    item_timestamps: HashMap<String, i64>,
    subagents: HashMap<String, SubagentInfo>,
    root_usage: AgentUsageState,
    synthetic_seq: u64,
}

impl CodexMapper {
    pub fn new(root_thread_id: String) -> Self {
        Self {
            root_thread_id,
            root_status: AgentStatus::Idle,
            active_turns: HashMap::new(),
            latest_file_change_call_id: HashMap::new(),
            cached_file_diffs: HashMap::new(),
            streamed_items: HashSet::new(),
            streamed_tool_outputs: HashMap::new(),
            item_timestamps: HashMap::new(),
            subagents: HashMap::new(),
            root_usage: AgentUsageState::default(),
            synthetic_seq: 0,
        }
    }

    pub fn root_thread_id(&self) -> &str {
        &self.root_thread_id
    }

    pub fn set_active_turn(&mut self, thread_id: &str, turn_id: String) {
        if !turn_id.is_empty() {
            self.active_turns.insert(thread_id.to_string(), turn_id);
        }
    }

    pub fn active_turn_id(&self, thread_id: &str) -> Option<&str> {
        self.active_turns.get(thread_id).map(String::as_str)
    }

    pub fn resolve_node_id(&self, thread_id: Option<&str>) -> String {
        match thread_id.map(str::trim).filter(|s| !s.is_empty()) {
            None => ROOT_AGENT_NODE_ID.to_string(),
            Some(tid) if tid == self.root_thread_id => ROOT_AGENT_NODE_ID.to_string(),
            Some(child) => child.to_string(),
        }
    }

    fn next_synthetic_id(&mut self, prefix: &str) -> String {
        self.synthetic_seq += 1;
        format!("{prefix}-{}", self.synthetic_seq)
    }

    fn item_started_at(&mut self, id: &str, now: i64) -> i64 {
        *self.item_timestamps.entry(id.to_string()).or_insert(now)
    }

    /// Maps an inbound Codex JSON-RPC notification into canonical [`DriverEvent`]s.
    pub fn map_notification(&mut self, method: &str, params: &Value) -> MappedNotification {
        let now = Utc::now().timestamp();
        let mut out = MappedNotification::default();

        match method {
            protocol::NOTIF_THREAD_STATUS_CHANGED => {
                self.handle_thread_status_changed(params, now, &mut out);
            }
            protocol::NOTIF_THREAD_NAME_UPDATED => {
                self.handle_thread_name_updated(params, now, &mut out);
            }
            protocol::NOTIF_THREAD_TOKEN_USAGE_UPDATED => {
                self.handle_token_usage_updated(params, now, &mut out);
            }
            protocol::NOTIF_RATE_LIMITS_UPDATED => {
                out.events
                    .push(DriverEvent::QuotaUpdated(map_rate_limits(params)));
            }
            protocol::NOTIF_TURN_STARTED => {
                self.handle_turn_started(params, now, &mut out);
            }
            protocol::NOTIF_TURN_COMPLETED => {
                self.handle_turn_completed(params, now, &mut out);
            }
            protocol::NOTIF_TURN_PLAN_UPDATED => {
                self.handle_turn_plan_updated(params, now, &mut out);
            }
            protocol::NOTIF_TURN_DIFF_UPDATED => {
                self.handle_turn_diff_updated(params, now, &mut out);
            }
            protocol::NOTIF_ITEM_STARTED => {
                self.handle_item_event(params, false, false, now, &mut out);
            }
            protocol::NOTIF_ITEM_COMPLETED => {
                self.handle_item_event(params, true, false, now, &mut out);
            }
            protocol::NOTIF_AGENT_MESSAGE_DELTA => {
                self.handle_message_delta(params, AgentBlockKind::Text, &mut out);
            }
            protocol::NOTIF_REASONING_SUMMARY_DELTA | protocol::NOTIF_REASONING_TEXT_DELTA => {
                self.handle_message_delta(params, AgentBlockKind::Thinking, &mut out);
            }
            protocol::NOTIF_REASONING_SUMMARY_PART_ADDED => {
                let idx = u64_field(params, &["summaryIndex", "summary_index"]).unwrap_or(0);
                if idx > 0
                    && let Some(item_id) = str_field(params, &["itemId", "item_id"])
                    && self.streamed_items.contains(item_id)
                {
                    let node_id = self.resolve_node_id(extract_thread_id(params));
                    out.events.push(DriverEvent::MessageAppend {
                        item_id: item_id.to_string(),
                        node_id,
                        role: AgentMessageRole::Assistant,
                        kind: AgentBlockKind::Thinking,
                        delta: "\n\n".to_string(),
                        finished: false,
                    });
                }
            }
            protocol::NOTIF_PLAN_DELTA => {
                self.handle_message_delta(params, AgentBlockKind::Text, &mut out);
            }
            protocol::NOTIF_COMMAND_OUTPUT_DELTA | protocol::NOTIF_FILE_CHANGE_OUTPUT_DELTA => {
                self.handle_tool_output_delta(params, &mut out);
            }
            protocol::NOTIF_MCP_TOOL_PROGRESS => {
                self.handle_mcp_progress(params, &mut out);
            }
            protocol::NOTIF_SERVER_REQUEST_RESOLVED => {
                if let Some(req_val) = val_field(params, &["requestId", "request_id"]) {
                    let req_id = rpc_id_to_string(req_val);
                    out.resolved_request_id = Some(req_id.clone());
                    out.events
                        .push(DriverEvent::InteractionResolved { request_id: req_id });
                }
            }
            protocol::NOTIF_ERROR => {
                self.handle_error_notification(params, now, &mut out);
            }
            _ => {}
        }

        out
    }

    /// Maps an inbound Codex JSON-RPC server request into a canonical
    /// [`PendingInteraction`] and internal tracking metadata.
    pub fn map_server_request(
        &mut self,
        id: Value,
        method: &str,
        params: &Value,
    ) -> Option<(PendingInteraction, PendingServerRequest)> {
        let now = Utc::now().timestamp();
        let request_id = rpc_id_to_string(&id);
        let node_id = self.resolve_node_id(extract_thread_id(params));

        match method {
            protocol::REQ_COMMAND_APPROVAL => {
                let command = str_field(params, &["command"]);
                let cwd = str_field(params, &["cwd"]);
                let reason = str_field(params, &["reason"]);
                let item_id = str_field(params, &["itemId", "item_id"]);

                let title = match command {
                    Some(cmd) if !cmd.trim().is_empty() => {
                        format!("Run command: {}", truncate_single_line(cmd, 96))
                    }
                    _ => "Approve command execution".to_string(),
                };
                let mut detail_parts = Vec::new();
                if let Some(r) = reason.filter(|s| !s.trim().is_empty()) {
                    detail_parts.push(r.to_string());
                }
                if let Some(dir) = cwd.filter(|s| !s.trim().is_empty()) {
                    detail_parts.push(format!("cwd: {dir}"));
                }
                let detail = if detail_parts.is_empty() {
                    None
                } else {
                    Some(detail_parts.join("\n"))
                };

                let mut input_obj = Map::new();
                if let Some(cmd) = command {
                    input_obj.insert("command".into(), Value::String(cmd.to_string()));
                }
                if let Some(dir) = cwd {
                    input_obj.insert("cwd".into(), Value::String(dir.to_string()));
                }
                if let Some(iid) = item_id {
                    input_obj.insert("itemId".into(), Value::String(iid.to_string()));
                }
                let tool_input_json = if input_obj.is_empty() {
                    None
                } else {
                    Some(Value::Object(input_obj).to_string())
                };

                Some((
                    PendingInteraction {
                        request_id,
                        node_id,
                        kind: InteractionKind::Permission,
                        title,
                        detail,
                        tool_name: Some("command_execution".into()),
                        tool_input_json,
                        diff: None,
                        options: standard_approval_options(),
                        questions: Vec::new(),
                        created_at: now,
                    },
                    PendingServerRequest {
                        rpc_id: id,
                        kind: CodexServerRequestKind::CommandApproval,
                    },
                ))
            }
            protocol::REQ_FILE_CHANGE_APPROVAL => {
                let reason = str_field(params, &["reason"]);
                let grant_root = str_field(params, &["grantRoot", "grant_root"]);
                let item_id = str_field(params, &["itemId", "item_id"]);

                let diff = extract_file_change_diff(params)
                    .or_else(|| item_id.and_then(|iid| self.cached_file_diffs.get(iid).cloned()))
                    .or_else(|| {
                        self.latest_file_change_call_id
                            .get(&node_id)
                            .and_then(|cid| self.cached_file_diffs.get(cid).cloned())
                    });

                let title = if let Some(d) = &diff {
                    format!("Approve file changes: {}", d.path)
                } else if let Some(root) = grant_root.filter(|s| !s.trim().is_empty()) {
                    format!("Approve file changes in {root}")
                } else {
                    "Approve file changes".to_string()
                };

                let mut detail_parts = Vec::new();
                if let Some(r) = reason.filter(|s| !s.trim().is_empty()) {
                    detail_parts.push(r.to_string());
                }
                if let Some(root) = grant_root.filter(|s| !s.trim().is_empty()) {
                    detail_parts.push(format!("Grant root: {root}"));
                }
                let detail = if detail_parts.is_empty() {
                    None
                } else {
                    Some(detail_parts.join("\n"))
                };

                Some((
                    PendingInteraction {
                        request_id,
                        node_id,
                        kind: InteractionKind::Permission,
                        title,
                        detail,
                        tool_name: Some("file_change".into()),
                        tool_input_json: Some(params.to_string()),
                        diff,
                        options: standard_approval_options(),
                        questions: Vec::new(),
                        created_at: now,
                    },
                    PendingServerRequest {
                        rpc_id: id,
                        kind: CodexServerRequestKind::FileChangeApproval,
                    },
                ))
            }
            protocol::REQ_PERMISSIONS_APPROVAL => {
                let reason = str_field(params, &["reason"]);
                let requested_permissions = val_field(params, &["permissions"]).cloned();
                let title = reason
                    .filter(|s| !s.trim().is_empty())
                    .map(|r| truncate_single_line(r, 96))
                    .unwrap_or_else(|| "Approve requested permissions".to_string());
                let detail = requested_permissions
                    .as_ref()
                    .and_then(|p| serde_json::to_string_pretty(p).ok());

                Some((
                    PendingInteraction {
                        request_id,
                        node_id,
                        kind: InteractionKind::Permission,
                        title,
                        detail,
                        tool_name: Some("permissions".into()),
                        tool_input_json: requested_permissions.as_ref().map(Value::to_string),
                        diff: None,
                        options: standard_approval_options(),
                        questions: Vec::new(),
                        created_at: now,
                    },
                    PendingServerRequest {
                        rpc_id: id,
                        kind: CodexServerRequestKind::PermissionsApproval {
                            requested_permissions,
                        },
                    },
                ))
            }
            protocol::REQ_USER_INPUT => {
                let raw_questions = val_field(params, &["questions"])
                    .and_then(Value::as_array)
                    .cloned()
                    .unwrap_or_default();
                let mut questions = Vec::with_capacity(raw_questions.len());
                let mut question_ids = Vec::with_capacity(raw_questions.len());

                for (idx, q) in raw_questions.iter().enumerate() {
                    let q_id = str_field(q, &["id"])
                        .map(str::to_string)
                        .unwrap_or_else(|| format!("q_{idx}"));
                    let header = str_field(q, &["header"])
                        .filter(|s| !s.trim().is_empty())
                        .map(str::to_string);
                    let question_text = str_field(q, &["question", "prompt", "text"])
                        .unwrap_or("Input required")
                        .to_string();
                    let multi_select =
                        bool_field(q, &["multiSelect", "multi_select"]).unwrap_or(false);
                    let options = val_field(q, &["options"])
                        .and_then(Value::as_array)
                        .map(|arr| {
                            arr.iter()
                                .filter_map(|opt| {
                                    let label = str_field(opt, &["label", "name", "value"])?;
                                    let opt_id = str_field(opt, &["id", "value"])
                                        .unwrap_or(label)
                                        .to_string();
                                    let description = str_field(opt, &["description"])
                                        .filter(|s| !s.trim().is_empty())
                                        .map(str::to_string);
                                    Some(InteractionOption {
                                        id: opt_id,
                                        label: label.to_string(),
                                        description,
                                        style: Some("default".into()),
                                    })
                                })
                                .collect()
                        })
                        .unwrap_or_default();

                    question_ids.push(q_id.clone());
                    questions.push(InteractionQuestion {
                        id: q_id,
                        header,
                        question: question_text,
                        multi_select,
                        options,
                    });
                }

                let title = questions
                    .first()
                    .and_then(|q| q.header.clone().or_else(|| Some(q.question.clone())))
                    .unwrap_or_else(|| "Agent question".to_string());
                let detail = if questions.len() == 1 {
                    questions
                        .first()
                        .filter(|q| q.header.is_some())
                        .map(|q| q.question.clone())
                } else if questions.len() > 1 {
                    Some(format!("{} questions awaiting input", questions.len()))
                } else {
                    None
                };

                Some((
                    PendingInteraction {
                        request_id,
                        node_id,
                        kind: InteractionKind::Question,
                        title,
                        detail,
                        tool_name: Some("request_user_input".into()),
                        tool_input_json: None,
                        diff: None,
                        options: Vec::new(),
                        questions,
                        created_at: now,
                    },
                    PendingServerRequest {
                        rpc_id: id,
                        kind: CodexServerRequestKind::UserInput { question_ids },
                    },
                ))
            }
            protocol::REQ_MCP_ELICITATION => {
                let server_name = str_field(params, &["serverName", "server_name"]);
                let mode = str_field(params, &["mode"]).unwrap_or("form").to_string();
                let message = str_field(params, &["message"]);
                let url = str_field(params, &["url"]);
                let schema = val_field(params, &["requestedSchema", "requested_schema"]);

                let title = match server_name {
                    Some(s) if !s.trim().is_empty() => format!("{s}: input requested"),
                    _ => message
                        .map(|m| truncate_single_line(m, 96))
                        .unwrap_or_else(|| "MCP elicitation request".to_string()),
                };
                let mut detail_parts = Vec::new();
                if let Some(m) = message.filter(|s| !s.trim().is_empty()) {
                    detail_parts.push(m.to_string());
                }
                if let Some(u) = url.filter(|s| !s.trim().is_empty()) {
                    detail_parts.push(format!("URL: {u}"));
                }
                let detail = if detail_parts.is_empty() {
                    None
                } else {
                    Some(detail_parts.join("\n"))
                };

                let questions = schema
                    .map(extract_elicitation_schema_questions)
                    .unwrap_or_default();

                let options = vec![
                    InteractionOption {
                        id: "accept".into(),
                        label: "Submit".into(),
                        description: None,
                        style: Some("allow".into()),
                    },
                    InteractionOption {
                        id: "decline".into(),
                        label: "Decline".into(),
                        description: None,
                        style: Some("deny".into()),
                    },
                    InteractionOption {
                        id: "cancel".into(),
                        label: "Cancel".into(),
                        description: None,
                        style: Some("deny".into()),
                    },
                ];

                Some((
                    PendingInteraction {
                        request_id,
                        node_id,
                        kind: InteractionKind::Elicitation,
                        title,
                        detail,
                        tool_name: server_name.map(str::to_string),
                        tool_input_json: schema.map(Value::to_string),
                        diff: None,
                        options,
                        questions,
                        created_at: now,
                    },
                    PendingServerRequest {
                        rpc_id: id,
                        kind: CodexServerRequestKind::McpElicitation { mode },
                    },
                ))
            }
            _ => None,
        }
    }

    /// Hydrates timeline items (and optional subagent metadata) from a `thread/read`
    /// or `thread/resume` `Thread` object.
    pub fn map_thread_snapshot(&mut self, thread_val: &Value, is_child: bool) -> Vec<DriverEvent> {
        let now = Utc::now().timestamp();
        let thread_obj = thread_val.get("thread").unwrap_or(thread_val);
        let thread_id = str_field(thread_obj, &["id", "threadId", "thread_id"]);
        let node_id = if is_child {
            thread_id
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .unwrap_or_else(|| ROOT_AGENT_NODE_ID.to_string())
        } else {
            self.resolve_node_id(thread_id)
        };

        let mut events = Vec::new();
        let mut tool_calls_counted: u32 = 0;

        if let Some(turns) = val_field(thread_obj, &["turns"]).and_then(Value::as_array) {
            for turn in turns {
                let turn_completed = str_field(turn, &["status"])
                    .is_none_or(|s| !s.eq_ignore_ascii_case("inProgress"));
                if let Some(items) = val_field(turn, &["items"]).and_then(Value::as_array) {
                    for item in items {
                        let mut synthetic_params = Map::new();
                        if let Some(tid) = thread_id {
                            synthetic_params
                                .insert("threadId".into(), Value::String(tid.to_string()));
                        }
                        synthetic_params.insert("item".into(), item.clone());
                        let mut mapped = MappedNotification::default();
                        self.handle_item_event(
                            &Value::Object(synthetic_params),
                            turn_completed,
                            true,
                            now,
                            &mut mapped,
                        );
                        for ev in mapped.events {
                            if matches!(
                                &ev,
                                DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall { .. })
                            ) {
                                tool_calls_counted = tool_calls_counted.saturating_add(1);
                            }
                            events.push(ev);
                        }
                    }
                }
            }
        }

        if is_child && node_id != ROOT_AGENT_NODE_ID {
            let nickname = str_field(thread_obj, &["agentNickname", "agent_nickname", "nickname"]);
            let agent_role = str_field(thread_obj, &["agentRole", "agent_role", "role"]);
            let preview = str_field(thread_obj, &["name", "preview"])
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(|s| truncate_single_line(s, 96));
            let thread_status =
                val_field(thread_obj, &["status"]).and_then(map_subagent_thread_status);

            let entry = self
                .subagents
                .entry(node_id.clone())
                .or_insert_with(|| SubagentInfo {
                    node_id: node_id.clone(),
                    parent_node_id: ROOT_AGENT_NODE_ID.to_string(),
                    role: "Subagent".to_string(),
                    agent_type: None,
                    title: None,
                    status: SubagentStatus::Running,
                    summary: None,
                    tool_uses: 0,
                    usage: None,
                    started_at: now,
                    updated_at: now,
                });

            if let Some(nick) = nickname.filter(|s| !s.trim().is_empty()) {
                entry.role = nick.to_string();
            } else if entry.role == "Subagent"
                && let Some(r) = agent_role.filter(|s| !s.trim().is_empty())
            {
                entry.role = r.to_string();
            }
            if let Some(r) = agent_role.filter(|s| !s.trim().is_empty()) {
                entry.agent_type = Some(r.to_string());
            }
            if entry.title.is_none()
                && let Some(p) = preview
            {
                entry.title = Some(p);
            }
            if tool_calls_counted > entry.tool_uses {
                entry.tool_uses = tool_calls_counted;
            }
            if let Some(st) = thread_status
                && !matches!(
                    entry.status,
                    SubagentStatus::Completed | SubagentStatus::Failed
                )
            {
                entry.status = st;
            }
            entry.updated_at = now;
            let snapshot_sub = entry.clone();
            events.insert(0, DriverEvent::SubagentUpsert(snapshot_sub));
        }

        events
    }

    // ── Notification Handlers ────────────────────────────────────────────────

    fn handle_thread_status_changed(
        &mut self,
        params: &Value,
        now: i64,
        out: &mut MappedNotification,
    ) {
        let node_id = self.resolve_node_id(extract_thread_id(params));
        let Some(status_val) = val_field(params, &["status"]) else {
            return;
        };

        if node_id == ROOT_AGENT_NODE_ID {
            let (status, blocked_kind) = map_root_thread_status(status_val);
            self.root_status = status;
            out.events.push(DriverEvent::StatusChanged {
                status,
                blocked_kind,
                summary: None,
                title: None,
                external_session_id: None,
            });
        } else if let Some(sub_status) = map_subagent_thread_status(status_val)
            && let Some(sub) = self.subagents.get_mut(&node_id)
        {
            sub.status = sub_status;
            sub.updated_at = now;
            out.events.push(DriverEvent::SubagentUpsert(sub.clone()));
        }
    }

    fn handle_thread_name_updated(
        &mut self,
        params: &Value,
        now: i64,
        out: &mut MappedNotification,
    ) {
        let Some(name) = str_field(params, &["threadName", "thread_name", "name"])
            .map(str::trim)
            .filter(|s| !s.is_empty())
        else {
            return;
        };
        let node_id = self.resolve_node_id(extract_thread_id(params));
        if node_id == ROOT_AGENT_NODE_ID {
            out.events.push(DriverEvent::StatusChanged {
                status: self.root_status,
                blocked_kind: None,
                summary: None,
                title: Some(name.to_string()),
                external_session_id: None,
            });
        } else if let Some(sub) = self.subagents.get_mut(&node_id) {
            sub.title = Some(name.to_string());
            sub.updated_at = now;
            out.events.push(DriverEvent::SubagentUpsert(sub.clone()));
        }
    }

    fn handle_token_usage_updated(
        &mut self,
        params: &Value,
        now: i64,
        out: &mut MappedNotification,
    ) {
        let Some(usage_obj) = val_field(params, &["tokenUsage", "token_usage"]).or(Some(params))
        else {
            return;
        };
        let total = val_field(usage_obj, &["total"])
            .map(parse_token_usage_breakdown)
            .unwrap_or_default();
        let last = val_field(usage_obj, &["last"])
            .map(parse_token_usage_breakdown)
            .unwrap_or(total);
        let context_window =
            u64_field(usage_obj, &["modelContextWindow", "model_context_window"]).unwrap_or(0);

        let node_id = self.resolve_node_id(extract_thread_id(params));
        if node_id == ROOT_AGENT_NODE_ID {
            let context_used = if last.total_tokens > 0 {
                last.total_tokens
            } else if last.input_tokens > 0 || last.output_tokens > 0 {
                last.input_tokens.saturating_add(last.output_tokens)
            } else {
                total.total_tokens
            };
            let effective_window = if context_window > 0 {
                context_window
            } else {
                self.root_usage.context_window
            };
            self.root_usage = AgentUsageState {
                context_used,
                context_window: effective_window,
                last_turn: last,
                cumulative: total,
                cost_usd: self.root_usage.cost_usd,
                breakdown: Vec::new(),
                updated_at: now,
            };
            out.events
                .push(DriverEvent::UsageUpdated(self.root_usage.clone()));
        } else {
            let entry = self
                .subagents
                .entry(node_id.clone())
                .or_insert_with(|| SubagentInfo {
                    node_id: node_id.clone(),
                    parent_node_id: ROOT_AGENT_NODE_ID.to_string(),
                    role: "Subagent".to_string(),
                    agent_type: None,
                    title: None,
                    status: SubagentStatus::Running,
                    summary: None,
                    tool_uses: 0,
                    usage: None,
                    started_at: now,
                    updated_at: now,
                });
            entry.usage = Some(total);
            entry.updated_at = now;
            out.events.push(DriverEvent::SubagentUpsert(entry.clone()));
        }
    }

    fn handle_turn_started(&mut self, params: &Value, now: i64, out: &mut MappedNotification) {
        let raw_tid = extract_thread_id(params)
            .unwrap_or(&self.root_thread_id)
            .to_string();
        let node_id = self.resolve_node_id(Some(&raw_tid));
        if let Some(turn_id) = protocol::extract_turn_id(params) {
            self.active_turns.insert(raw_tid, turn_id);
        }
        self.latest_file_change_call_id.remove(&node_id);

        if node_id == ROOT_AGENT_NODE_ID {
            self.root_status = AgentStatus::Working;
            out.events.push(DriverEvent::StatusChanged {
                status: AgentStatus::Working,
                blocked_kind: None,
                summary: None,
                title: None,
                external_session_id: None,
            });
        } else if let Some(sub) = self.subagents.get_mut(&node_id) {
            sub.status = SubagentStatus::Running;
            sub.updated_at = now;
            out.events.push(DriverEvent::SubagentUpsert(sub.clone()));
        }
    }

    fn handle_turn_completed(&mut self, params: &Value, now: i64, out: &mut MappedNotification) {
        let raw_tid = extract_thread_id(params)
            .unwrap_or(&self.root_thread_id)
            .to_string();
        let node_id = self.resolve_node_id(Some(&raw_tid));
        self.active_turns.remove(&raw_tid);

        let turn_obj = params.get("turn").unwrap_or(params);
        let status_str = str_field(turn_obj, &["status"]).unwrap_or("completed");
        let err_msg = val_field(turn_obj, &["error"]).and_then(extract_error_message);

        if node_id == ROOT_AGENT_NODE_ID {
            if status_str.eq_ignore_ascii_case("failed") {
                self.root_status = AgentStatus::Error;
                out.events.push(DriverEvent::StatusChanged {
                    status: AgentStatus::Error,
                    blocked_kind: None,
                    summary: err_msg.clone(),
                    title: None,
                    external_session_id: None,
                });
                if let Some(msg) = err_msg {
                    let item_id = self.next_synthetic_id("turn-err");
                    out.events
                        .push(DriverEvent::ItemUpsert(AgentTimelineItem::Notice {
                            item_id,
                            node_id: ROOT_AGENT_NODE_ID.to_string(),
                            level: NoticeLevel::Error,
                            text: msg,
                            created_at: now,
                        }));
                }
            } else {
                self.root_status = AgentStatus::Done;
                let summary = if status_str.eq_ignore_ascii_case("interrupted") {
                    Some("Turn interrupted".to_string())
                } else {
                    None
                };
                out.events.push(DriverEvent::StatusChanged {
                    status: AgentStatus::Done,
                    blocked_kind: None,
                    summary,
                    title: None,
                    external_session_id: None,
                });
            }
        } else if let Some(sub) = self.subagents.get_mut(&node_id) {
            sub.status = if status_str.eq_ignore_ascii_case("failed") {
                SubagentStatus::Failed
            } else if status_str.eq_ignore_ascii_case("interrupted") {
                SubagentStatus::Cancelled
            } else {
                SubagentStatus::Completed
            };
            if let Some(msg) = err_msg {
                sub.summary = Some(msg);
            }
            sub.updated_at = now;
            out.events.push(DriverEvent::SubagentUpsert(sub.clone()));
        }
    }

    fn handle_turn_plan_updated(&mut self, params: &Value, now: i64, out: &mut MappedNotification) {
        let node_id = self.resolve_node_id(extract_thread_id(params));
        let turn_id = str_field(params, &["turnId", "turn_id"]).unwrap_or("current");
        let entries = parse_plan_entries(val_field(params, &["plan", "steps", "entries"]));
        if entries.is_empty() {
            return;
        }
        out.events
            .push(DriverEvent::ItemUpsert(AgentTimelineItem::Plan {
                item_id: format!("plan-{node_id}-{turn_id}"),
                node_id,
                entries,
                updated_at: now,
            }));
    }

    fn handle_turn_diff_updated(&mut self, params: &Value, now: i64, out: &mut MappedNotification) {
        let Some(diff_text) = str_field(params, &["diff", "unifiedDiff", "unified_diff"])
            .filter(|s| !s.trim().is_empty())
        else {
            return;
        };
        let node_id = self.resolve_node_id(extract_thread_id(params));
        let path = extract_primary_diff_path(diff_text);
        let diff = ToolDiff {
            path: path.clone(),
            old_text: None,
            new_text: None,
            unified_diff: Some(diff_text.to_string()),
        };

        if let Some(call_id) = self.latest_file_change_call_id.get(&node_id).cloned() {
            self.cached_file_diffs.insert(call_id.clone(), diff.clone());
            out.events
                .push(DriverEvent::ToolDiffUpdated { call_id, diff });
        } else {
            let turn_id = str_field(params, &["turnId", "turn_id"]).unwrap_or("current");
            let call_id = format!("diff-{node_id}-{turn_id}");
            let started_at = self.item_started_at(&call_id, now);
            self.cached_file_diffs.insert(call_id.clone(), diff.clone());
            out.events
                .push(DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                    call_id,
                    node_id,
                    name: "file_diff".into(),
                    title: format!("Diff: {path}"),
                    category: ToolCategory::FileEdit,
                    status: ToolCallStatus::Completed,
                    input_json: None,
                    output: None,
                    diff: Some(diff),
                    child_node_id: None,
                    started_at,
                    updated_at: now,
                }));
        }
    }

    fn handle_item_event(
        &mut self,
        params: &Value,
        is_completed: bool,
        is_replay: bool,
        now: i64,
        out: &mut MappedNotification,
    ) {
        let Some(item) = val_field(params, &["item"]) else {
            return;
        };
        let Some(item_type) = str_field(item, &["type"]) else {
            return;
        };
        let item_id = str_field(item, &["id", "itemId", "item_id"])
            .map(str::to_string)
            .unwrap_or_else(|| self.next_synthetic_id("codex-item"));
        let thread_id = extract_thread_id(params)
            .or_else(|| str_field(item, &["senderThreadId", "sender_thread_id"]));
        let node_id = self.resolve_node_id(thread_id);
        let started_at = self.item_started_at(&item_id, now);

        match item_type {
            "userMessage" => {
                // On live root turns, AgentSessionActor already records the user prompt;
                // include userMessage for child subagent threads and resume/read replays.
                if !is_replay && node_id == ROOT_AGENT_NODE_ID {
                    return;
                }
                let text = extract_user_message_text(item);
                if text.is_empty() {
                    return;
                }
                out.events
                    .push(DriverEvent::ItemUpsert(AgentTimelineItem::Message {
                        item_id,
                        node_id,
                        role: AgentMessageRole::User,
                        kind: AgentBlockKind::Text,
                        text,
                        streaming: false,
                        created_at: started_at,
                    }));
            }
            "agentMessage" => {
                let text = extract_agent_message_text(item);
                if is_completed && text.is_empty() && self.streamed_items.remove(&item_id) {
                    out.events.push(DriverEvent::MessageAppend {
                        item_id,
                        node_id,
                        role: AgentMessageRole::Assistant,
                        kind: AgentBlockKind::Text,
                        delta: String::new(),
                        finished: true,
                    });
                    return;
                }
                if is_completed {
                    self.streamed_items.remove(&item_id);
                }
                out.events
                    .push(DriverEvent::ItemUpsert(AgentTimelineItem::Message {
                        item_id,
                        node_id,
                        role: AgentMessageRole::Assistant,
                        kind: AgentBlockKind::Text,
                        text,
                        streaming: !is_completed,
                        created_at: started_at,
                    }));
            }
            "reasoning" => {
                let text = extract_reasoning_text(item);
                if is_completed && text.is_empty() && self.streamed_items.remove(&item_id) {
                    out.events.push(DriverEvent::MessageAppend {
                        item_id,
                        node_id,
                        role: AgentMessageRole::Assistant,
                        kind: AgentBlockKind::Thinking,
                        delta: String::new(),
                        finished: true,
                    });
                    return;
                }
                if is_completed {
                    self.streamed_items.remove(&item_id);
                }
                out.events
                    .push(DriverEvent::ItemUpsert(AgentTimelineItem::Message {
                        item_id,
                        node_id,
                        role: AgentMessageRole::Assistant,
                        kind: AgentBlockKind::Thinking,
                        text,
                        streaming: !is_completed,
                        created_at: started_at,
                    }));
            }
            "plan" => {
                if let Some(plan_val) = val_field(item, &["plan", "entries", "steps"]) {
                    let entries = parse_plan_entries(Some(plan_val));
                    if !entries.is_empty() {
                        out.events
                            .push(DriverEvent::ItemUpsert(AgentTimelineItem::Plan {
                                item_id,
                                node_id,
                                entries,
                                updated_at: now,
                            }));
                        return;
                    }
                }
                let text = str_field(item, &["text"]).unwrap_or("").to_string();
                if is_completed && text.is_empty() && self.streamed_items.remove(&item_id) {
                    out.events.push(DriverEvent::MessageAppend {
                        item_id,
                        node_id,
                        role: AgentMessageRole::Assistant,
                        kind: AgentBlockKind::Text,
                        delta: String::new(),
                        finished: true,
                    });
                    return;
                }
                if is_completed {
                    self.streamed_items.remove(&item_id);
                }
                out.events
                    .push(DriverEvent::ItemUpsert(AgentTimelineItem::Message {
                        item_id,
                        node_id,
                        role: AgentMessageRole::Assistant,
                        kind: AgentBlockKind::Text,
                        text,
                        streaming: !is_completed,
                        created_at: started_at,
                    }));
            }
            "commandExecution" => {
                let command = str_field(item, &["command"]).unwrap_or("");
                let cwd = str_field(item, &["cwd"]);
                let exit_code = i64_field(item, &["exitCode", "exit_code"]);
                let duration_ms = u64_field(item, &["durationMs", "duration_ms"]);
                let aggregated =
                    str_field(item, &["aggregatedOutput", "aggregated_output"]).map(str::to_string);

                let status =
                    map_command_status(str_field(item, &["status"]), exit_code, is_completed);
                let title = if command.trim().is_empty() {
                    "Run command".to_string()
                } else {
                    truncate_single_line(command, 120)
                };

                let mut input_obj = Map::new();
                if !command.is_empty() {
                    input_obj.insert("command".into(), Value::String(command.to_string()));
                }
                if let Some(dir) = cwd {
                    input_obj.insert("cwd".into(), Value::String(dir.to_string()));
                }
                if let Some(code) = exit_code {
                    input_obj.insert("exitCode".into(), Value::Number(code.into()));
                }
                if let Some(ms) = duration_ms {
                    input_obj.insert("durationMs".into(), Value::Number(ms.into()));
                }
                let input_json = if input_obj.is_empty() {
                    None
                } else {
                    Some(Value::Object(input_obj).to_string())
                };

                let output = if is_completed {
                    let cached = self.streamed_tool_outputs.remove(&item_id);
                    aggregated.or(cached).or_else(|| {
                        exit_code
                            .filter(|c| *c != 0)
                            .map(|c| format!("Command exited with status {c}"))
                    })
                } else {
                    aggregated
                };

                if !is_completed && !is_replay {
                    self.increment_subagent_tool_uses(&node_id, now, out);
                }

                out.events
                    .push(DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                        call_id: item_id,
                        node_id,
                        name: "command_execution".into(),
                        title,
                        category: ToolCategory::Shell,
                        status,
                        input_json,
                        output,
                        diff: None,
                        child_node_id: None,
                        started_at,
                        updated_at: now,
                    }));
            }
            "fileChange" => {
                let diff = extract_file_change_diff(item)
                    .or_else(|| self.cached_file_diffs.get(&item_id).cloned());
                if let Some(d) = &diff {
                    self.cached_file_diffs.insert(item_id.clone(), d.clone());
                }
                self.latest_file_change_call_id
                    .insert(node_id.clone(), item_id.clone());

                let changes = val_field(item, &["changes"]).and_then(Value::as_array);
                let title = build_file_change_title(changes, diff.as_ref());
                let status = map_tool_status(str_field(item, &["status"]), is_completed);
                let input_json = changes.map(|arr| {
                    let summary: Vec<Value> = arr
                        .iter()
                        .filter_map(|c| {
                            let path = str_field(c, &["path"])?;
                            let kind = extract_change_kind(c);
                            Some(json!({ "path": path, "kind": kind }))
                        })
                        .collect();
                    Value::Array(summary).to_string()
                });
                let output = if is_completed {
                    self.streamed_tool_outputs.remove(&item_id)
                } else {
                    None
                };

                if !is_completed && !is_replay {
                    self.increment_subagent_tool_uses(&node_id, now, out);
                }

                out.events
                    .push(DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                        call_id: item_id,
                        node_id,
                        name: "file_change".into(),
                        title,
                        category: ToolCategory::FileEdit,
                        status,
                        input_json,
                        output,
                        diff,
                        child_node_id: None,
                        started_at,
                        updated_at: now,
                    }));
            }
            "mcpToolCall" => {
                let server = str_field(item, &["server"]).unwrap_or("");
                let tool = str_field(item, &["tool"]).unwrap_or("mcp_tool");
                let name = if server.is_empty() {
                    tool.to_string()
                } else {
                    format!("{server}/{tool}")
                };
                let title = if server.is_empty() {
                    tool.to_string()
                } else {
                    format!("{server}: {tool}")
                };
                let status = map_tool_status(str_field(item, &["status"]), is_completed);
                let input_json = val_field(item, &["arguments"]).map(Value::to_string);
                let output = extract_mcp_output(item).or_else(|| {
                    if is_completed {
                        self.streamed_tool_outputs.remove(&item_id)
                    } else {
                        None
                    }
                });

                if !is_completed && !is_replay {
                    self.increment_subagent_tool_uses(&node_id, now, out);
                }

                out.events
                    .push(DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                        call_id: item_id,
                        node_id,
                        name,
                        title,
                        category: ToolCategory::Mcp,
                        status,
                        input_json,
                        output,
                        diff: None,
                        child_node_id: None,
                        started_at,
                        updated_at: now,
                    }));
            }
            "dynamicToolCall" => {
                let tool = str_field(item, &["tool"]).unwrap_or("dynamic_tool");
                let success = bool_field(item, &["success"]);
                let status = if success == Some(false) {
                    ToolCallStatus::Failed
                } else {
                    map_tool_status(str_field(item, &["status"]), is_completed)
                };
                let input_json = val_field(item, &["arguments"]).map(Value::to_string);
                let output = extract_dynamic_tool_output(item).or_else(|| {
                    if is_completed {
                        self.streamed_tool_outputs.remove(&item_id)
                    } else {
                        None
                    }
                });

                if !is_completed && !is_replay {
                    self.increment_subagent_tool_uses(&node_id, now, out);
                }

                out.events
                    .push(DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                        call_id: item_id,
                        node_id,
                        name: tool.to_string(),
                        title: tool.to_string(),
                        category: ToolCategory::Mcp,
                        status,
                        input_json,
                        output,
                        diff: None,
                        child_node_id: None,
                        started_at,
                        updated_at: now,
                    }));
            }
            "webSearch" => {
                let query = str_field(item, &["query"]).unwrap_or("");
                let title = if query.trim().is_empty() {
                    "Web search".to_string()
                } else {
                    format!("Search: {}", truncate_single_line(query, 96))
                };
                let mut input_obj = Map::new();
                if !query.is_empty() {
                    input_obj.insert("query".into(), Value::String(query.to_string()));
                }
                if let Some(action) = val_field(item, &["action"]) {
                    input_obj.insert("action".into(), action.clone());
                }
                let status = if is_completed {
                    ToolCallStatus::Completed
                } else {
                    ToolCallStatus::Running
                };

                if !is_completed && !is_replay {
                    self.increment_subagent_tool_uses(&node_id, now, out);
                }

                out.events
                    .push(DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                        call_id: item_id,
                        node_id,
                        name: "web_search".into(),
                        title,
                        category: ToolCategory::Web,
                        status,
                        input_json: if input_obj.is_empty() {
                            None
                        } else {
                            Some(Value::Object(input_obj).to_string())
                        },
                        output: None,
                        diff: None,
                        child_node_id: None,
                        started_at,
                        updated_at: now,
                    }));
            }
            "imageView" => {
                let path = str_field(item, &["path"]).unwrap_or("");
                let title = if path.trim().is_empty() {
                    "View image".to_string()
                } else {
                    format!("View image: {path}")
                };
                let status = if is_completed {
                    ToolCallStatus::Completed
                } else {
                    ToolCallStatus::Running
                };

                if !is_completed && !is_replay {
                    self.increment_subagent_tool_uses(&node_id, now, out);
                }

                out.events
                    .push(DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                        call_id: item_id,
                        node_id,
                        name: "image_view".into(),
                        title,
                        category: ToolCategory::FileRead,
                        status,
                        input_json: if path.is_empty() {
                            None
                        } else {
                            Some(json!({ "path": path }).to_string())
                        },
                        output: None,
                        diff: None,
                        child_node_id: None,
                        started_at,
                        updated_at: now,
                    }));
            }
            "contextCompaction" => {
                out.events
                    .push(DriverEvent::ItemUpsert(AgentTimelineItem::Notice {
                        item_id,
                        node_id,
                        level: NoticeLevel::Info,
                        text: if is_completed {
                            "Context compacted".into()
                        } else {
                            "Compacting context…".into()
                        },
                        created_at: started_at,
                    }));
            }
            "enteredReviewMode" | "exitedReviewMode" => {
                let review = str_field(item, &["review"]).unwrap_or("");
                let text = if item_type == "enteredReviewMode" {
                    if review.is_empty() {
                        "Entered review mode".to_string()
                    } else {
                        format!("Review started: {review}")
                    }
                } else if review.is_empty() {
                    "Review completed".to_string()
                } else {
                    review.to_string()
                };
                out.events
                    .push(DriverEvent::ItemUpsert(AgentTimelineItem::Notice {
                        item_id,
                        node_id,
                        level: NoticeLevel::Info,
                        text,
                        created_at: started_at,
                    }));
            }
            "collabAgentToolCall" => {
                self.handle_collab_agent_tool_call(
                    item,
                    item_id,
                    node_id,
                    is_completed,
                    is_replay,
                    started_at,
                    now,
                    out,
                );
            }
            _ => {}
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn handle_collab_agent_tool_call(
        &mut self,
        item: &Value,
        call_id: String,
        node_id: String,
        is_completed: bool,
        is_replay: bool,
        started_at: i64,
        now: i64,
        out: &mut MappedNotification,
    ) {
        let tool = str_field(item, &["tool"]).unwrap_or("collabAgent");
        let status = map_tool_status(str_field(item, &["status"]), is_completed);
        let prompt = str_field(item, &["prompt"])
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let sender_tid = str_field(item, &["senderThreadId", "sender_thread_id"]);
        let parent_node_id = if sender_tid.is_some() {
            self.resolve_node_id(sender_tid)
        } else {
            node_id.clone()
        };

        let mut receiver_ids: Vec<String> =
            val_field(item, &["receiverThreadIds", "receiver_thread_ids"])
                .and_then(Value::as_array)
                .map(|arr| {
                    arr.iter()
                        .filter_map(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_string)
                        .collect()
                })
                .unwrap_or_default();

        let agents_states =
            val_field(item, &["agentsStates", "agents_states"]).and_then(Value::as_object);

        if let Some(states_map) = agents_states {
            let mut extra_keys: Vec<&String> = states_map
                .keys()
                .filter(|k| !receiver_ids.iter().any(|r| r == *k))
                .collect();
            extra_keys.sort();
            for k in extra_keys {
                receiver_ids.push(k.clone());
            }
        }

        let primary_child_id = receiver_ids.first().cloned();
        let item_role_hint = str_field(item, &["agentRole", "agent_role", "role"]);
        let item_nick_hint = str_field(item, &["nickname", "agentNickname", "agent_nickname"]);

        // Upsert SubagentInfo for every child receiver thread.
        let mut output_lines = Vec::new();
        let mut primary_label: Option<String> = None;

        for child_id in &receiver_ids {
            let state_val = agents_states.and_then(|m| m.get(child_id));
            let state_status_str = state_val.and_then(|v| str_field(v, &["status"]));
            let state_message = state_val
                .and_then(|v| str_field(v, &["message", "summary"]))
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            let state_nickname = state_val
                .and_then(|v| {
                    str_field(v, &["nickname", "agentNickname", "agent_nickname", "name"])
                })
                .or(item_nick_hint)
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let state_role = state_val
                .and_then(|v| str_field(v, &["role", "agentRole", "agent_role"]))
                .or(item_role_hint)
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let state_agent_type = state_val
                .and_then(|v| str_field(v, &["agentType", "agent_type"]))
                .or(state_role)
                .map(str::trim)
                .filter(|s| !s.is_empty());

            let prev_status = self.subagents.get(child_id).map(|s| s.status);
            let sub_status = map_collab_agent_status(state_status_str, tool, status, prev_status);

            let entry = self
                .subagents
                .entry(child_id.clone())
                .or_insert_with(|| SubagentInfo {
                    node_id: child_id.clone(),
                    parent_node_id: parent_node_id.clone(),
                    role: "Subagent".to_string(),
                    agent_type: None,
                    title: None,
                    status: sub_status,
                    summary: None,
                    tool_uses: 0,
                    usage: None,
                    started_at: now,
                    updated_at: now,
                });

            entry.parent_node_id = parent_node_id.clone();
            if let Some(nick) = state_nickname {
                entry.role = nick.to_string();
            } else if let Some(r) = state_role
                && entry.role == "Subagent"
            {
                entry.role = r.to_string();
            }
            if let Some(at) = state_agent_type {
                entry.agent_type = Some(at.to_string());
            }
            if let Some(p) = prompt
                && (entry.title.is_none() || tool.eq_ignore_ascii_case("spawnAgent"))
            {
                entry.title = Some(truncate_single_line(p, 96));
            }
            entry.status = sub_status;
            if let Some(msg) = &state_message {
                entry.summary = Some(msg.clone());
                output_lines.push(format!("{}: {}", entry.role, msg));
            }
            entry.updated_at = now;

            if primary_label.is_none() {
                primary_label = Some(entry.role.clone());
            }
            out.events.push(DriverEvent::SubagentUpsert(entry.clone()));
            if !is_replay && child_id != &self.root_thread_id {
                out.child_threads_to_read.push(child_id.clone());
            }
        }

        let label = primary_label
            .filter(|l| l != "Subagent")
            .or_else(|| primary_child_id.clone())
            .unwrap_or_else(|| "subagent".to_string());

        let title = match tool {
            "spawnAgent" => match prompt {
                Some(p) => format!("Spawn {label}: {}", truncate_single_line(p, 72)),
                None => format!("Spawn {label}"),
            },
            "sendInput" => format!("Send input to {label}"),
            "resumeAgent" => format!("Resume {label}"),
            "closeAgent" => format!("Close {label}"),
            "wait" => {
                if receiver_ids.len() > 1 {
                    format!("Wait for {} subagents", receiver_ids.len())
                } else {
                    format!("Wait for {label}")
                }
            }
            other => format!("{other}: {label}"),
        };

        let mut input_obj = Map::new();
        input_obj.insert("tool".into(), Value::String(tool.to_string()));
        if !receiver_ids.is_empty() {
            input_obj.insert(
                "receiverThreadIds".into(),
                Value::Array(receiver_ids.iter().cloned().map(Value::String).collect()),
            );
        }
        if let Some(p) = prompt {
            input_obj.insert("prompt".into(), Value::String(p.to_string()));
        }
        if let Some(m) = str_field(item, &["model"]) {
            input_obj.insert("model".into(), Value::String(m.to_string()));
        }
        if let Some(e) = str_field(item, &["reasoningEffort", "reasoning_effort"]) {
            input_obj.insert("reasoningEffort".into(), Value::String(e.to_string()));
        }

        let output = if output_lines.is_empty() {
            None
        } else {
            Some(output_lines.join("\n"))
        };

        if !is_completed && !is_replay {
            self.increment_subagent_tool_uses(&node_id, now, out);
        }

        out.events
            .push(DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                call_id,
                node_id,
                name: tool.to_string(),
                title,
                category: ToolCategory::Subagent,
                status,
                input_json: Some(Value::Object(input_obj).to_string()),
                output,
                diff: None,
                child_node_id: primary_child_id,
                started_at,
                updated_at: now,
            }));
    }

    fn handle_message_delta(
        &mut self,
        params: &Value,
        kind: AgentBlockKind,
        out: &mut MappedNotification,
    ) {
        let Some(item_id) = str_field(params, &["itemId", "item_id"]) else {
            return;
        };
        let Some(delta) = str_field(params, &["delta"]) else {
            return;
        };
        if delta.is_empty() {
            return;
        }
        let node_id = self.resolve_node_id(extract_thread_id(params));
        self.streamed_items.insert(item_id.to_string());
        out.events.push(DriverEvent::MessageAppend {
            item_id: item_id.to_string(),
            node_id,
            role: AgentMessageRole::Assistant,
            kind,
            delta: delta.to_string(),
            finished: false,
        });
    }

    fn handle_tool_output_delta(&mut self, params: &Value, out: &mut MappedNotification) {
        let Some(call_id) = str_field(params, &["itemId", "item_id", "callId", "call_id"]) else {
            return;
        };
        let Some(delta) = str_field(params, &["delta"]) else {
            return;
        };
        if delta.is_empty() {
            return;
        }
        let node_id = self.resolve_node_id(extract_thread_id(params));
        let buf = self
            .streamed_tool_outputs
            .entry(call_id.to_string())
            .or_default();
        if buf.len() < MAX_CACHED_TOOL_OUTPUT_BYTES {
            let remaining = MAX_CACHED_TOOL_OUTPUT_BYTES - buf.len();
            buf.push_str(truncate_utf8(delta, remaining));
        }
        out.events.push(DriverEvent::ToolOutputAppend {
            call_id: call_id.to_string(),
            node_id,
            delta: delta.to_string(),
        });
    }

    fn handle_mcp_progress(&mut self, params: &Value, out: &mut MappedNotification) {
        let Some(call_id) = str_field(params, &["itemId", "item_id"]) else {
            return;
        };
        let Some(raw_msg) = str_field(params, &["message", "delta"]) else {
            return;
        };
        if raw_msg.is_empty() {
            return;
        }
        let delta = if raw_msg.ends_with('\n') {
            raw_msg.to_string()
        } else {
            format!("{raw_msg}\n")
        };
        let node_id = self.resolve_node_id(extract_thread_id(params));
        let buf = self
            .streamed_tool_outputs
            .entry(call_id.to_string())
            .or_default();
        if buf.len() < MAX_CACHED_TOOL_OUTPUT_BYTES {
            let remaining = MAX_CACHED_TOOL_OUTPUT_BYTES - buf.len();
            buf.push_str(truncate_utf8(&delta, remaining));
        }
        out.events.push(DriverEvent::ToolOutputAppend {
            call_id: call_id.to_string(),
            node_id,
            delta,
        });
    }

    fn handle_error_notification(
        &mut self,
        params: &Value,
        now: i64,
        out: &mut MappedNotification,
    ) {
        let msg = val_field(params, &["error"])
            .and_then(extract_error_message)
            .or_else(|| str_field(params, &["message"]).map(str::to_string))
            .unwrap_or_else(|| "Codex runtime error".to_string());
        let will_retry = bool_field(params, &["willRetry", "will_retry"]).unwrap_or(false);
        if will_retry {
            let item_id = self.next_synthetic_id("retry-warn");
            let node_id = self.resolve_node_id(extract_thread_id(params));
            out.events
                .push(DriverEvent::ItemUpsert(AgentTimelineItem::Notice {
                    item_id,
                    node_id,
                    level: NoticeLevel::Warning,
                    text: format!("Retrying after error: {msg}"),
                    created_at: now,
                }));
        } else {
            self.root_status = AgentStatus::Error;
            out.events.push(DriverEvent::Error { message: msg });
        }
    }

    fn increment_subagent_tool_uses(
        &mut self,
        node_id: &str,
        now: i64,
        out: &mut MappedNotification,
    ) {
        if node_id == ROOT_AGENT_NODE_ID {
            return;
        }
        if let Some(sub) = self.subagents.get_mut(node_id) {
            sub.tool_uses = sub.tool_uses.saturating_add(1);
            sub.updated_at = now;
            out.events.push(DriverEvent::SubagentUpsert(sub.clone()));
        }
    }
}

// ── Interaction Reply -> Exact Codex JSON-RPC Result Builder ─────────────────

pub fn build_interaction_rpc_response(
    pending: &PendingServerRequest,
    reply: &InteractionReply,
) -> Value {
    match &pending.kind {
        CodexServerRequestKind::CommandApproval | CodexServerRequestKind::FileChangeApproval => {
            let decision = resolve_approval_decision(reply);
            json!({ "decision": decision })
        }
        CodexServerRequestKind::PermissionsApproval {
            requested_permissions,
        } => {
            let decision = resolve_approval_decision(reply);
            if let Some(req_perms) = requested_permissions {
                let (granted, scope) = match decision {
                    "acceptForSession" => (req_perms.clone(), "session"),
                    "accept" => (req_perms.clone(), "turn"),
                    _ => (json!({}), "turn"),
                };
                json!({
                    "permissions": granted,
                    "scope": scope,
                })
            } else {
                json!({ "decision": decision })
            }
        }
        CodexServerRequestKind::UserInput { question_ids } => {
            let mut answers_obj = Map::new();
            for (q_id, vals) in &reply.answers {
                answers_obj.insert(q_id.clone(), json!({ "answers": vals }));
            }
            if answers_obj.is_empty()
                && let Some(first_q_id) = question_ids.first()
            {
                let mut vals = Vec::new();
                if let Some(sel) = reply
                    .selected_option_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    vals.push(sel.to_string());
                }
                if let Some(ft) = reply
                    .free_text
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    vals.push(ft.to_string());
                }
                answers_obj.insert(first_q_id.clone(), json!({ "answers": vals }));
            }
            json!({ "answers": Value::Object(answers_obj) })
        }
        CodexServerRequestKind::McpElicitation { mode } => {
            let action = match reply.selected_option_id.as_deref() {
                Some("cancel") => "cancel",
                Some("decline" | "deny" | "reject") => "decline",
                Some("accept" | "allow" | "submit") => "accept",
                _ if reply.allow => "accept",
                _ => "decline",
            };
            let content = if action == "accept" {
                build_elicitation_content(&reply.answers, reply.free_text.as_deref(), mode)
            } else {
                Value::Null
            };
            json!({
                "action": action,
                "content": content,
            })
        }
    }
}

fn resolve_approval_decision(reply: &InteractionReply) -> &'static str {
    match reply.selected_option_id.as_deref() {
        Some("accept" | "allow" | "allow_once") => "accept",
        Some("acceptForSession" | "allow_always" | "allow_session") => "acceptForSession",
        Some("decline" | "deny" | "reject") => "decline",
        Some("cancel" | "abort" | "interrupt") => "cancel",
        _ if reply.allow => "accept",
        _ => "decline",
    }
}

fn build_elicitation_content(
    answers: &BTreeMap<String, Vec<String>>,
    free_text: Option<&str>,
    mode: &str,
) -> Value {
    if !answers.is_empty() {
        let mut obj = Map::new();
        for (k, vals) in answers {
            if vals.len() == 1 {
                obj.insert(k.clone(), Value::String(vals[0].clone()));
            } else {
                obj.insert(
                    k.clone(),
                    Value::Array(vals.iter().cloned().map(Value::String).collect()),
                );
            }
        }
        return Value::Object(obj);
    }
    if let Some(ft) = free_text.map(str::trim).filter(|s| !s.is_empty()) {
        if let Ok(parsed @ Value::Object(_)) = serde_json::from_str::<Value>(ft) {
            return parsed;
        }
        return json!({ "value": ft });
    }
    if mode.eq_ignore_ascii_case("form") {
        json!({})
    } else {
        Value::Null
    }
}

// ── Internal Parsing Helpers ─────────────────────────────────────────────────

fn extract_thread_id(params: &Value) -> Option<&str> {
    str_field(params, &["threadId", "thread_id"])
        .or_else(|| params.get("thread").and_then(|t| str_field(t, &["id"])))
}

fn effort_display_name(value: &str) -> String {
    match value.to_ascii_lowercase().as_str() {
        "none" => "None".into(),
        "minimal" => "Minimal".into(),
        "low" => "Low".into(),
        "medium" => "Medium".into(),
        "high" => "High".into(),
        "xhigh" => "Extra High".into(),
        _ => humanize_token(value),
    }
}

fn standard_approval_options() -> Vec<InteractionOption> {
    vec![
        InteractionOption {
            id: "accept".into(),
            label: "Allow once".into(),
            description: Some("Approve this action once".into()),
            style: Some("allow".into()),
        },
        InteractionOption {
            id: "acceptForSession".into(),
            label: "Allow for session".into(),
            description: Some("Approve similar actions for the remainder of this session".into()),
            style: Some("allow_always".into()),
        },
        InteractionOption {
            id: "decline".into(),
            label: "Decline".into(),
            description: Some("Reject this action and let the agent continue".into()),
            style: Some("deny".into()),
        },
        InteractionOption {
            id: "cancel".into(),
            label: "Cancel turn".into(),
            description: Some("Reject this action and interrupt the current turn".into()),
            style: Some("deny".into()),
        },
    ]
}

fn map_root_thread_status(status: &Value) -> (AgentStatus, Option<BlockedKind>) {
    if let Some(s) = status.as_str() {
        return match s.to_ascii_lowercase().as_str() {
            "active" | "working" | "running" | "inprogress" => (AgentStatus::Working, None),
            "waiting" => (AgentStatus::Waiting, Some(BlockedKind::Permission)),
            "done" | "completed" => (AgentStatus::Done, None),
            "error" | "systemerror" | "failed" => (AgentStatus::Error, None),
            _ => (AgentStatus::Idle, None),
        };
    }

    let kind = str_field(status, &["type"]).unwrap_or("idle");
    match kind {
        "active" => {
            if let Some(flags) =
                val_field(status, &["activeFlags", "active_flags"]).and_then(Value::as_array)
            {
                for f in flags.iter().filter_map(Value::as_str) {
                    if f.eq_ignore_ascii_case("waitingOnApproval") {
                        return (AgentStatus::Waiting, Some(BlockedKind::Permission));
                    }
                    if f.eq_ignore_ascii_case("waitingOnUserInput") {
                        return (AgentStatus::Waiting, Some(BlockedKind::Question));
                    }
                }
            }
            (AgentStatus::Working, None)
        }
        "systemError" => (AgentStatus::Error, None),
        "idle" | "notLoaded" => (AgentStatus::Idle, None),
        _ => (AgentStatus::Idle, None),
    }
}

fn map_subagent_thread_status(status: &Value) -> Option<SubagentStatus> {
    if let Some(s) = status.as_str() {
        return match s.to_ascii_lowercase().as_str() {
            "active" | "running" | "working" | "inprogress" => Some(SubagentStatus::Running),
            "waiting" => Some(SubagentStatus::Waiting),
            "idle" | "done" | "completed" => Some(SubagentStatus::Completed),
            "error" | "systemerror" | "failed" | "errored" => Some(SubagentStatus::Failed),
            "cancelled" | "interrupted" | "shutdown" => Some(SubagentStatus::Cancelled),
            _ => None,
        };
    }
    let kind = str_field(status, &["type"])?;
    match kind {
        "active" => {
            let waiting = val_field(status, &["activeFlags", "active_flags"])
                .and_then(Value::as_array)
                .is_some_and(|flags| !flags.is_empty());
            if waiting {
                Some(SubagentStatus::Waiting)
            } else {
                Some(SubagentStatus::Running)
            }
        }
        "idle" => Some(SubagentStatus::Completed),
        "systemError" => Some(SubagentStatus::Failed),
        _ => None,
    }
}

fn map_collab_agent_status(
    raw_status: Option<&str>,
    tool: &str,
    tool_status: ToolCallStatus,
    prev_status: Option<SubagentStatus>,
) -> SubagentStatus {
    if let Some(s) = raw_status {
        return match s {
            "pendingInit" | "running" => SubagentStatus::Running,
            "completed" => SubagentStatus::Completed,
            "errored" | "notFound" | "failed" => SubagentStatus::Failed,
            "interrupted" => SubagentStatus::Cancelled,
            "shutdown" | "closed" => {
                if prev_status == Some(SubagentStatus::Completed) {
                    SubagentStatus::Completed
                } else {
                    SubagentStatus::Cancelled
                }
            }
            _ => prev_status.unwrap_or(SubagentStatus::Running),
        };
    }
    if tool.eq_ignore_ascii_case("closeAgent") {
        if prev_status == Some(SubagentStatus::Completed) {
            SubagentStatus::Completed
        } else {
            SubagentStatus::Cancelled
        }
    } else if tool_status == ToolCallStatus::Failed {
        SubagentStatus::Failed
    } else {
        prev_status.unwrap_or(SubagentStatus::Running)
    }
}

fn parse_token_usage_breakdown(v: &Value) -> TokenUsage {
    let input_tokens = u64_field(v, &["inputTokens", "input_tokens"]).unwrap_or(0);
    let output_tokens = u64_field(v, &["outputTokens", "output_tokens"]).unwrap_or(0);
    let cached_read_tokens =
        u64_field(v, &["cachedInputTokens", "cached_input_tokens"]).unwrap_or(0);
    let reasoning_tokens =
        u64_field(v, &["reasoningOutputTokens", "reasoning_output_tokens"]).unwrap_or(0);
    let raw_total = u64_field(v, &["totalTokens", "total_tokens"]).unwrap_or(0);
    let total_tokens = if raw_total > 0 {
        raw_total
    } else {
        input_tokens.saturating_add(output_tokens)
    };
    TokenUsage {
        input_tokens,
        output_tokens,
        cached_read_tokens,
        cached_write_tokens: 0,
        reasoning_tokens,
        total_tokens,
    }
}

fn parse_plan_entries(val: Option<&Value>) -> Vec<PlanEntry> {
    let Some(arr) = val.and_then(Value::as_array) else {
        return Vec::new();
    };
    arr.iter()
        .filter_map(|item| {
            let content = str_field(item, &["step", "content", "title", "text"])?;
            let raw_status = str_field(item, &["status"]).unwrap_or("pending");
            let status = match raw_status {
                "inProgress" | "in_progress" => "in_progress".to_string(),
                "completed" | "done" => "completed".to_string(),
                "pending" => "pending".to_string(),
                other => other.to_ascii_lowercase(),
            };
            let priority = str_field(item, &["priority"]).map(str::to_string);
            Some(PlanEntry {
                content: content.to_string(),
                status,
                priority,
            })
        })
        .collect()
}

fn extract_error_message(err: &Value) -> Option<String> {
    if let Some(s) = err.as_str() {
        let trimmed = s.trim();
        return if trimmed.is_empty() {
            None
        } else {
            Some(trimmed.to_string())
        };
    }
    let msg = str_field(err, &["message"])
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let details = str_field(err, &["additionalDetails", "additional_details"])
        .map(str::trim)
        .filter(|s| !s.is_empty());
    match (msg, details) {
        (Some(m), Some(d)) => Some(format!("{m}: {d}")),
        (Some(m), None) => Some(m.to_string()),
        (None, Some(d)) => Some(d.to_string()),
        (None, None) => None,
    }
}

fn extract_user_message_text(item: &Value) -> String {
    if let Some(text) = str_field(item, &["text"]) {
        return text.to_string();
    }
    let Some(arr) = val_field(item, &["content"]).and_then(Value::as_array) else {
        return String::new();
    };
    let mut parts = Vec::new();
    for entry in arr {
        if let Some(s) = entry.as_str() {
            parts.push(s.to_string());
            continue;
        }
        match str_field(entry, &["type"]) {
            Some("text") => {
                if let Some(t) = str_field(entry, &["text"]) {
                    parts.push(t.to_string());
                }
            }
            Some("localImage") => {
                if let Some(p) = str_field(entry, &["path"]) {
                    parts.push(format!("[image: {p}]"));
                }
            }
            Some("image") => {
                if let Some(u) = str_field(entry, &["url"]) {
                    parts.push(format!("[image: {u}]"));
                }
            }
            Some("mention") => {
                if let Some(n) = str_field(entry, &["name", "path"]) {
                    parts.push(format!("@{n}"));
                }
            }
            Some("skill") => {
                if let Some(n) = str_field(entry, &["name"]) {
                    parts.push(format!("/{n}"));
                }
            }
            _ => {
                if let Some(t) = str_field(entry, &["text"]) {
                    parts.push(t.to_string());
                }
            }
        }
    }
    parts.join("\n")
}

fn extract_agent_message_text(item: &Value) -> String {
    if let Some(text) = str_field(item, &["text"]) {
        return text.to_string();
    }
    if let Some(arr) = val_field(item, &["content"]).and_then(Value::as_array) {
        let parts: Vec<&str> = arr
            .iter()
            .filter_map(|p| p.as_str().or_else(|| str_field(p, &["text"])))
            .collect();
        if !parts.is_empty() {
            return parts.join("");
        }
    }
    String::new()
}

fn extract_reasoning_text(item: &Value) -> String {
    let summary_parts = collect_string_array(val_field(item, &["summary"]));
    let content_parts = collect_string_array(val_field(item, &["content"]));
    match (summary_parts.is_empty(), content_parts.is_empty()) {
        (false, true) => summary_parts.join("\n"),
        (true, false) => content_parts.join("\n"),
        (false, false) => {
            let s = summary_parts.join("\n");
            let c = content_parts.join("\n");
            if c.contains(&s) {
                c
            } else {
                format!("{s}\n\n{c}")
            }
        }
        (true, true) => str_field(item, &["text"]).unwrap_or("").to_string(),
    }
}

fn collect_string_array(val: Option<&Value>) -> Vec<String> {
    let Some(val) = val else {
        return Vec::new();
    };
    if let Some(s) = val.as_str() {
        return if s.is_empty() {
            Vec::new()
        } else {
            vec![s.to_string()]
        };
    }
    let Some(arr) = val.as_array() else {
        return Vec::new();
    };
    arr.iter()
        .filter_map(|entry| entry.as_str().or_else(|| str_field(entry, &["text"])))
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .collect()
}

fn map_tool_status(raw: Option<&str>, is_completed: bool) -> ToolCallStatus {
    match raw {
        Some("inProgress" | "in_progress" | "running") => ToolCallStatus::Running,
        Some("completed" | "done") => ToolCallStatus::Completed,
        Some("failed" | "error" | "errored") => ToolCallStatus::Failed,
        Some("declined" | "cancelled" | "interrupted") => ToolCallStatus::Cancelled,
        Some("pending") => ToolCallStatus::Pending,
        _ if is_completed => ToolCallStatus::Completed,
        _ => ToolCallStatus::Running,
    }
}

fn map_command_status(
    raw: Option<&str>,
    exit_code: Option<i64>,
    is_completed: bool,
) -> ToolCallStatus {
    let mapped = map_tool_status(raw, is_completed);
    if mapped == ToolCallStatus::Completed && exit_code.is_some_and(|c| c != 0) {
        ToolCallStatus::Failed
    } else {
        mapped
    }
}

fn extract_change_kind(change: &Value) -> &str {
    if let Some(kind_val) = val_field(change, &["kind"]) {
        if let Some(s) = kind_val.as_str() {
            return s;
        }
        if let Some(t) = str_field(kind_val, &["type"]) {
            return t;
        }
    }
    "update"
}

fn build_file_change_title(changes: Option<&Vec<Value>>, diff: Option<&ToolDiff>) -> String {
    if let Some(arr) = changes {
        if arr.len() == 1
            && let Some(path) = str_field(&arr[0], &["path"])
        {
            let verb = match extract_change_kind(&arr[0]) {
                "add" | "create" => "Create",
                "delete" | "remove" => "Delete",
                _ => "Edit",
            };
            return format!("{verb} {path}");
        }
        if arr.len() > 1 {
            return format!("Edit {} files", arr.len());
        }
    }
    if let Some(d) = diff {
        return format!("Edit {}", d.path);
    }
    "File change".to_string()
}

fn extract_file_change_diff(value: &Value) -> Option<ToolDiff> {
    if let Some(changes) = val_field(value, &["changes"]).and_then(Value::as_array)
        && !changes.is_empty()
    {
        if changes.len() == 1 {
            let ch = &changes[0];
            let path = str_field(ch, &["path"]).unwrap_or("changes").to_string();
            let diff_str = str_field(ch, &["diff", "unifiedDiff", "unified_diff"])
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            return Some(ToolDiff {
                path,
                old_text: None,
                new_text: None,
                unified_diff: diff_str,
            });
        }
        let first_path = str_field(&changes[0], &["path"]).unwrap_or("changes");
        let path = format!("{first_path} (+{} more)", changes.len() - 1);
        let mut combined = Vec::new();
        for ch in changes {
            let ch_path = str_field(ch, &["path"]).unwrap_or("file");
            if let Some(d) =
                str_field(ch, &["diff", "unifiedDiff", "unified_diff"]).filter(|s| !s.is_empty())
            {
                if d.starts_with("--- ") || d.starts_with("diff --git ") {
                    combined.push(d.to_string());
                } else {
                    combined.push(format!("--- a/{ch_path}\n+++ b/{ch_path}\n{d}"));
                }
            }
        }
        return Some(ToolDiff {
            path,
            old_text: None,
            new_text: None,
            unified_diff: if combined.is_empty() {
                None
            } else {
                Some(combined.join("\n"))
            },
        });
    }

    if let Some(raw_diff) =
        str_field(value, &["diff", "unifiedDiff", "unified_diff"]).filter(|s| !s.trim().is_empty())
    {
        let path = str_field(value, &["path"])
            .map(str::to_string)
            .unwrap_or_else(|| extract_primary_diff_path(raw_diff));
        return Some(ToolDiff {
            path,
            old_text: None,
            new_text: None,
            unified_diff: Some(raw_diff.to_string()),
        });
    }
    None
}

fn extract_primary_diff_path(unified_diff: &str) -> String {
    for line in unified_diff.lines() {
        if let Some(rest) = line.strip_prefix("+++ b/") {
            let p = rest.trim();
            if !p.is_empty() {
                return p.to_string();
            }
        }
        if let Some(rest) = line.strip_prefix("+++ ") {
            let p = rest.trim();
            if !p.is_empty() && p != "/dev/null" {
                return p.trim_start_matches("b/").to_string();
            }
        }
        if let Some(rest) = line.strip_prefix("diff --git ")
            && let Some((_, b_part)) = rest.rsplit_once(" b/")
        {
            let p = b_part.trim();
            if !p.is_empty() {
                return p.to_string();
            }
        }
    }
    "changes".to_string()
}

fn extract_mcp_output(item: &Value) -> Option<String> {
    if let Some(err) = val_field(item, &["error"]).and_then(extract_error_message) {
        return Some(err);
    }
    let result = val_field(item, &["result"])?;
    if let Some(content) = val_field(result, &["content"]).and_then(Value::as_array) {
        let parts: Vec<String> = content
            .iter()
            .filter_map(|c| {
                c.as_str()
                    .map(str::to_string)
                    .or_else(|| str_field(c, &["text"]).map(str::to_string))
                    .or_else(|| Some(c.to_string()))
            })
            .collect();
        if !parts.is_empty() {
            return Some(parts.join("\n"));
        }
    }
    if let Some(structured) = val_field(result, &["structuredContent", "structured_content"]) {
        return serde_json::to_string_pretty(structured).ok();
    }
    serde_json::to_string_pretty(result).ok()
}

fn extract_dynamic_tool_output(item: &Value) -> Option<String> {
    let items = val_field(item, &["contentItems", "content_items"]).and_then(Value::as_array)?;
    let parts: Vec<String> = items
        .iter()
        .filter_map(|entry| {
            str_field(entry, &["text"]).map(str::to_string).or_else(|| {
                str_field(entry, &["imageUrl", "image_url"]).map(|u| format!("[image: {u}]"))
            })
        })
        .collect();
    if parts.is_empty() {
        None
    } else {
        Some(parts.join("\n"))
    }
}

fn extract_elicitation_schema_questions(schema: &Value) -> Vec<InteractionQuestion> {
    let Some(props) = val_field(schema, &["properties"]).and_then(Value::as_object) else {
        return Vec::new();
    };
    let mut keys: Vec<&String> = props.keys().collect();
    keys.sort();
    let mut questions = Vec::with_capacity(keys.len());
    for key in keys {
        let Some(prop) = props.get(key) else {
            continue;
        };
        let header = str_field(prop, &["title"]).map(str::to_string);
        let question = str_field(prop, &["description"])
            .or_else(|| str_field(prop, &["title"]))
            .unwrap_or(key.as_str())
            .to_string();
        let options = val_field(prop, &["enum"])
            .and_then(Value::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(Value::as_str)
                    .map(|v| InteractionOption {
                        id: v.to_string(),
                        label: v.to_string(),
                        description: None,
                        style: Some("default".into()),
                    })
                    .collect()
            })
            .unwrap_or_default();
        questions.push(InteractionQuestion {
            id: key.clone(),
            header,
            question,
            multi_select: false,
            options,
        });
    }
    questions
}

fn truncate_single_line(s: &str, max_chars: usize) -> String {
    let line = s.lines().next().unwrap_or("").trim();
    if line.chars().count() <= max_chars {
        line.to_string()
    } else {
        let mut out: String = line.chars().take(max_chars.saturating_sub(1)).collect();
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

// ── Unit Tests ───────────────────────────────────────────────────────────────

#[cfg(test)]
mod tests {
    use super::*;
    use crate::agent_runtime::providers::codex::protocol::{
        parse_collaboration_mode_list, parse_model_list, parse_skills_list,
    };

    #[test]
    fn maps_discovery_models_modes_skills_and_config_updates() {
        let models_json = json!({
            "data": [
                {
                    "id": "gpt-5.3-codex",
                    "model": "gpt-5.3-codex",
                    "displayName": "GPT-5.3 Codex",
                    "description": "Frontier agentic coding model",
                    "isDefault": true,
                    "defaultReasoningEffort": "medium",
                    "supportedReasoningEfforts": [
                        { "reasoningEffort": "low", "description": "Fast" },
                        { "reasoningEffort": "medium", "description": "Balanced" },
                        { "reasoningEffort": "high", "description": "Deep" },
                        { "reasoningEffort": "xhigh", "description": "Maximum" }
                    ]
                },
                {
                    "id": "gpt-5.3-codex-mini",
                    "displayName": "GPT-5.3 Codex Mini",
                    "isDefault": false,
                    "defaultReasoningEffort": "low",
                    "supportedReasoningEfforts": [
                        { "reasoningEffort": "low" },
                        { "reasoningEffort": "high" }
                    ]
                }
            ]
        });
        let modes_json = json!({
            "data": [
                { "name": "Default", "mode": "default", "model": "gpt-5.3-codex", "reasoning_effort": "medium" },
                { "name": "Plan", "mode": "plan", "model": null, "reasoning_effort": "high" }
            ]
        });
        let skills_json = json!({
            "data": [
                {
                    "cwd": "/repo",
                    "skills": [
                        {
                            "name": "commit",
                            "description": "Create a conventional commit",
                            "enabled": true
                        },
                        {
                            "name": "disabled-skill",
                            "description": "Should be skipped",
                            "enabled": false
                        }
                    ]
                }
            ]
        });

        let models = parse_model_list(&models_json);
        let modes = parse_collaboration_mode_list(&modes_json);
        let skills = parse_skills_list(&skills_json);

        let mut cfg = CodexSessionConfig::new(models, modes, None, None, None, None);
        assert_eq!(cfg.selected_model(), Some("gpt-5.3-codex"));
        assert_eq!(cfg.selected_effort(), Some("medium"));
        assert_eq!(cfg.selected_approval_policy(), Some("on-request"));

        let opts = cfg.build_config_options();
        assert_eq!(opts.len(), 4);
        assert_eq!(opts[0].category, AgentConfigCategory::Model);
        assert_eq!(opts[1].category, AgentConfigCategory::Effort);
        assert_eq!(opts[1].options.len(), 4);
        assert_eq!(opts[2].category, AgentConfigCategory::Mode);
        assert_eq!(opts[3].id, "approval_policy");

        let updated = cfg.set_config("effort", "xhigh".into()).unwrap();
        assert_eq!(updated[1].current_value, "xhigh");

        let updated = cfg.set_config("mode", "plan".into()).unwrap();
        assert_eq!(updated[2].current_value, "plan");
        assert_eq!(cfg.collaboration_mode_selection().unwrap().mode, "plan");

        let updated = cfg.set_config("approval_policy", "never".into()).unwrap();
        assert_eq!(updated[3].current_value, "never");

        // Switching to a model that does not support xhigh resets effort to model default.
        let updated = cfg
            .set_config("model", "gpt-5.3-codex-mini".into())
            .unwrap();
        assert_eq!(updated[0].current_value, "gpt-5.3-codex-mini");
        assert_eq!(updated[1].current_value, "low");

        let cmds = build_slash_commands(&skills);
        let names: Vec<&str> = cmds.iter().map(|c| c.name.as_str()).collect();
        assert_eq!(names, vec!["compact", "review", "commit"]);
    }

    #[test]
    fn maps_rate_limits_primary_secondary_and_credits() {
        let payload = json!({
            "rateLimits": {
                "limitId": "codex",
                "limitName": "Codex",
                "primary": {
                    "usedPercent": 42,
                    "windowDurationMins": 300,
                    "resetsAt": 1735689600
                },
                "secondary": {
                    "usedPercent": 15,
                    "windowDurationMins": 10080,
                    "resetsAt": 1736208000
                },
                "credits": {
                    "hasCredits": true,
                    "unlimited": false,
                    "balance": "$18.50"
                },
                "planType": "pro"
            }
        });

        let quota = map_rate_limits(&payload);
        assert_eq!(quota.buckets.len(), 2);
        assert_eq!(quota.buckets[0].id, "codex:primary");
        assert_eq!(quota.buckets[0].group, "Codex");
        assert_eq!(quota.buckets[0].window, "5h");
        assert!((quota.buckets[0].used_fraction - 0.42).abs() < 1e-6);
        assert_eq!(
            quota.buckets[0].reset_time.as_deref(),
            Some("2025-01-01T00:00:00Z")
        );
        assert_eq!(quota.buckets[0].detail.as_deref(), Some("Plan: Pro"));
        assert_eq!(quota.buckets[1].window, "7d");
        assert!((quota.buckets[1].used_fraction - 0.15).abs() < 1e-6);
        assert_eq!(quota.credits_summary.as_deref(), Some("Credits: $18.50"));
    }

    #[test]
    fn maps_streaming_items_diffs_plans_and_token_usage() {
        let mut mapper = CodexMapper::new("thr_root".into());

        // turn/started
        let res = mapper.map_notification(
            protocol::NOTIF_TURN_STARTED,
            &json!({
                "threadId": "thr_root",
                "turn": { "id": "turn_1", "status": "inProgress", "items": [] }
            }),
        );
        assert_eq!(mapper.active_turn_id("thr_root"), Some("turn_1"));
        assert!(matches!(
            res.events.as_slice(),
            [DriverEvent::StatusChanged {
                status: AgentStatus::Working,
                ..
            }]
        ));

        // reasoning summary delta + completion
        let res = mapper.map_notification(
            protocol::NOTIF_REASONING_SUMMARY_DELTA,
            &json!({
                "threadId": "thr_root",
                "itemId": "rs_1",
                "delta": "Inspecting module"
            }),
        );
        assert!(matches!(
            res.events.as_slice(),
            [DriverEvent::MessageAppend {
                kind: AgentBlockKind::Thinking,
                delta,
                finished: false,
                ..
            }] if delta == "Inspecting module"
        ));

        // agentMessage delta
        let res = mapper.map_notification(
            protocol::NOTIF_AGENT_MESSAGE_DELTA,
            &json!({
                "threadId": "thr_root",
                "itemId": "msg_1",
                "delta": "Done!"
            }),
        );
        assert!(matches!(
            res.events.as_slice(),
            [DriverEvent::MessageAppend {
                kind: AgentBlockKind::Text,
                delta,
                ..
            }] if delta == "Done!"
        ));

        // commandExecution start -> outputDelta -> complete
        let res = mapper.map_notification(
            protocol::NOTIF_ITEM_STARTED,
            &json!({
                "threadId": "thr_root",
                "item": {
                    "type": "commandExecution",
                    "id": "cmd_1",
                    "command": "cargo test",
                    "cwd": "/repo",
                    "status": "inProgress"
                }
            }),
        );
        assert!(matches!(
            res.events.as_slice(),
            [DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                category: ToolCategory::Shell,
                status: ToolCallStatus::Running,
                ..
            })]
        ));

        let res = mapper.map_notification(
            protocol::NOTIF_COMMAND_OUTPUT_DELTA,
            &json!({
                "threadId": "thr_root",
                "itemId": "cmd_1",
                "delta": "test result: ok\n"
            }),
        );
        assert!(matches!(
            res.events.as_slice(),
            [DriverEvent::ToolOutputAppend { call_id, delta, .. }]
                if call_id == "cmd_1" && delta == "test result: ok\n"
        ));

        // fileChange + turn/diff/updated attaching to latest fileChange
        let res = mapper.map_notification(
            protocol::NOTIF_ITEM_STARTED,
            &json!({
                "threadId": "thr_root",
                "item": {
                    "type": "fileChange",
                    "id": "fc_1",
                    "changes": [
                        {
                            "path": "src/lib.rs",
                            "kind": { "type": "update" },
                            "diff": "@@ -1 +1 @@\n-a\n+b"
                        }
                    ],
                    "status": "inProgress"
                }
            }),
        );
        assert!(matches!(
            res.events.as_slice(),
            [DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                call_id,
                category: ToolCategory::FileEdit,
                diff: Some(ToolDiff { path, .. }),
                ..
            })] if call_id == "fc_1" && path == "src/lib.rs"
        ));

        let res = mapper.map_notification(
            protocol::NOTIF_TURN_DIFF_UPDATED,
            &json!({
                "threadId": "thr_root",
                "turnId": "turn_1",
                "diff": "diff --git a/src/lib.rs b/src/lib.rs\n--- a/src/lib.rs\n+++ b/src/lib.rs\n@@ -1 +1 @@\n-a\n+b\n"
            }),
        );
        assert!(matches!(
            res.events.as_slice(),
            [DriverEvent::ToolDiffUpdated { call_id, diff }]
                if call_id == "fc_1" && diff.path == "src/lib.rs"
        ));

        // turn/plan/updated
        let res = mapper.map_notification(
            protocol::NOTIF_TURN_PLAN_UPDATED,
            &json!({
                "threadId": "thr_root",
                "turnId": "turn_1",
                "plan": [
                    { "step": "Read files", "status": "completed" },
                    { "step": "Write tests", "status": "inProgress" }
                ]
            }),
        );
        assert!(matches!(
            res.events.as_slice(),
            [DriverEvent::ItemUpsert(AgentTimelineItem::Plan { entries, .. })]
                if entries.len() == 2 && entries[1].status == "in_progress"
        ));

        // thread/tokenUsage/updated
        let res = mapper.map_notification(
            protocol::NOTIF_THREAD_TOKEN_USAGE_UPDATED,
            &json!({
                "threadId": "thr_root",
                "tokenUsage": {
                    "total": {
                        "totalTokens": 12000,
                        "inputTokens": 10000,
                        "cachedInputTokens": 3000,
                        "outputTokens": 2000,
                        "reasoningOutputTokens": 400
                    },
                    "last": {
                        "totalTokens": 5000,
                        "inputTokens": 4200,
                        "cachedInputTokens": 1000,
                        "outputTokens": 800,
                        "reasoningOutputTokens": 150
                    },
                    "modelContextWindow": 258400
                }
            }),
        );
        assert!(matches!(
            res.events.as_slice(),
            [DriverEvent::UsageUpdated(u)]
                if u.context_used == 5000
                    && u.context_window == 258400
                    && u.cumulative.cached_read_tokens == 3000
                    && u.cumulative.reasoning_tokens == 400
        ));

        // turn/completed failed -> Error
        let res = mapper.map_notification(
            protocol::NOTIF_TURN_COMPLETED,
            &json!({
                "threadId": "thr_root",
                "turn": {
                    "id": "turn_1",
                    "status": "failed",
                    "error": { "message": "Rate limit exceeded" }
                }
            }),
        );
        assert_eq!(mapper.active_turn_id("thr_root"), None);
        assert!(matches!(
            res.events.first(),
            Some(DriverEvent::StatusChanged {
                status: AgentStatus::Error,
                summary: Some(s),
                ..
            }) if s == "Rate limit exceeded"
        ));
    }

    #[test]
    fn maps_collab_subagents_child_thread_read_and_child_usage() {
        let mut mapper = CodexMapper::new("thr_root".into());

        let mapped = mapper.map_notification(
            protocol::NOTIF_ITEM_COMPLETED,
            &json!({
                "threadId": "thr_root",
                "item": {
                    "type": "collabAgentToolCall",
                    "id": "collab_1",
                    "tool": "spawnAgent",
                    "status": "completed",
                    "senderThreadId": "thr_root",
                    "receiverThreadIds": ["thr_child_1"],
                    "prompt": "Audit authentication middleware",
                    "agentsStates": {
                        "thr_child_1": {
                            "status": "running",
                            "nickname": "Security Auditor",
                            "role": "reviewer",
                            "message": "Scanning auth.rs"
                        }
                    }
                }
            }),
        );

        assert_eq!(mapped.child_threads_to_read, vec!["thr_child_1"]);
        assert!(mapped.events.iter().any(|ev| matches!(
            ev,
            DriverEvent::SubagentUpsert(sub)
                if sub.node_id == "thr_child_1"
                    && sub.parent_node_id == ROOT_AGENT_NODE_ID
                    && sub.role == "Security Auditor"
                    && sub.agent_type.as_deref() == Some("reviewer")
                    && sub.status == SubagentStatus::Running
                    && sub.summary.as_deref() == Some("Scanning auth.rs")
        )));
        assert!(mapped.events.iter().any(|ev| matches!(
            ev,
            DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                call_id,
                category: ToolCategory::Subagent,
                child_node_id: Some(child),
                ..
            }) if call_id == "collab_1" && child == "thr_child_1"
        )));

        // Child thread token usage updates SubagentInfo.usage without overwriting root usage.
        let usage_mapped = mapper.map_notification(
            protocol::NOTIF_THREAD_TOKEN_USAGE_UPDATED,
            &json!({
                "threadId": "thr_child_1",
                "tokenUsage": {
                    "total": {
                        "totalTokens": 3200,
                        "inputTokens": 2700,
                        "cachedInputTokens": 500,
                        "outputTokens": 500,
                        "reasoningOutputTokens": 100
                    },
                    "last": {
                        "totalTokens": 3200,
                        "inputTokens": 2700,
                        "cachedInputTokens": 500,
                        "outputTokens": 500,
                        "reasoningOutputTokens": 100
                    }
                }
            }),
        );
        assert!(matches!(
            usage_mapped.events.as_slice(),
            [DriverEvent::SubagentUpsert(sub)]
                if sub.node_id == "thr_child_1"
                    && sub.usage.is_some_and(|u| u.total_tokens == 3200 && u.reasoning_tokens == 100)
        ));

        // thread/read populates child timeline items under node_id = thr_child_1
        let child_events = mapper.map_thread_snapshot(
            &json!({
                "thread": {
                    "id": "thr_child_1",
                    "agentNickname": "Security Auditor",
                    "agentRole": "reviewer",
                    "status": { "type": "idle" },
                    "turns": [
                        {
                            "id": "cturn_1",
                            "status": "completed",
                            "items": [
                                {
                                    "type": "commandExecution",
                                    "id": "ccmd_1",
                                    "command": "rg auth src/",
                                    "status": "completed",
                                    "aggregatedOutput": "src/auth.rs:10"
                                },
                                {
                                    "type": "agentMessage",
                                    "id": "cmsg_1",
                                    "text": "Found 1 missing check in auth.rs"
                                }
                            ]
                        }
                    ]
                }
            }),
            true,
        );
        assert!(child_events.iter().any(|ev| matches!(
            ev,
            DriverEvent::SubagentUpsert(sub)
                if sub.node_id == "thr_child_1"
                    && sub.tool_uses == 1
                    && sub.status == SubagentStatus::Completed
        )));
        assert!(child_events.iter().any(|ev| matches!(
            ev,
            DriverEvent::ItemUpsert(AgentTimelineItem::Message {
                item_id,
                node_id,
                text,
                ..
            }) if item_id == "cmsg_1" && node_id == "thr_child_1" && text.contains("auth.rs")
        )));
    }

    #[test]
    fn maps_server_requests_and_formats_exact_rpc_replies() {
        let mut mapper = CodexMapper::new("thr_root".into());

        // Cache a fileChange diff so fileChange/requestApproval gets diff preview even if omitted on request.
        mapper.map_notification(
            protocol::NOTIF_ITEM_STARTED,
            &json!({
                "threadId": "thr_root",
                "item": {
                    "type": "fileChange",
                    "id": "fc_9",
                    "changes": [
                        { "path": "Cargo.toml", "kind": { "type": "update" }, "diff": "@@ -1 +1 @@\n-old\n+new" }
                    ],
                    "status": "inProgress"
                }
            }),
        );

        let (cmd_int, cmd_pending) = mapper
            .map_server_request(
                json!(42),
                protocol::REQ_COMMAND_APPROVAL,
                &json!({
                    "threadId": "thr_root",
                    "itemId": "cmd_2",
                    "command": "rm -rf build",
                    "cwd": "/repo",
                    "reason": "Clean build artifacts"
                }),
            )
            .unwrap();
        assert_eq!(cmd_int.request_id, "42");
        assert_eq!(cmd_int.kind, InteractionKind::Permission);
        assert_eq!(cmd_int.options.len(), 4);
        assert_eq!(cmd_int.options[1].id, "acceptForSession");

        let rpc_res = build_interaction_rpc_response(
            &cmd_pending,
            &InteractionReply {
                request_id: "42".into(),
                selected_option_id: Some("acceptForSession".into()),
                answers: BTreeMap::new(),
                free_text: None,
                allow: true,
            },
        );
        assert_eq!(rpc_res, json!({ "decision": "acceptForSession" }));

        let (fc_int, fc_pending) = mapper
            .map_server_request(
                json!("req-fc"),
                protocol::REQ_FILE_CHANGE_APPROVAL,
                &json!({
                    "threadId": "thr_root",
                    "itemId": "fc_9",
                    "reason": "Modify manifest"
                }),
            )
            .unwrap();
        assert_eq!(fc_int.diff.as_ref().unwrap().path, "Cargo.toml");
        let fc_res = build_interaction_rpc_response(
            &fc_pending,
            &InteractionReply {
                request_id: "req-fc".into(),
                selected_option_id: Some("decline".into()),
                answers: BTreeMap::new(),
                free_text: None,
                allow: false,
            },
        );
        assert_eq!(fc_res, json!({ "decision": "decline" }));

        let (q_int, q_pending) = mapper
            .map_server_request(
                json!(77),
                protocol::REQ_USER_INPUT,
                &json!({
                    "threadId": "thr_root",
                    "questions": [
                        {
                            "id": "db",
                            "header": "Database",
                            "question": "Which storage engine?",
                            "options": [
                                { "label": "SQLite", "description": "Embedded" },
                                { "label": "Postgres", "description": "Server" }
                            ]
                        }
                    ]
                }),
            )
            .unwrap();
        assert_eq!(q_int.kind, InteractionKind::Question);
        assert_eq!(q_int.questions.len(), 1);
        assert_eq!(q_int.questions[0].id, "db");

        let mut answers = BTreeMap::new();
        answers.insert("db".to_string(), vec!["SQLite".to_string()]);
        let q_res = build_interaction_rpc_response(
            &q_pending,
            &InteractionReply {
                request_id: "77".into(),
                selected_option_id: None,
                answers,
                free_text: None,
                allow: true,
            },
        );
        assert_eq!(
            q_res,
            json!({
                "answers": {
                    "db": { "answers": ["SQLite"] }
                }
            })
        );

        // Permissions approval with granular permissions payload
        let (perm_int, perm_pending) = mapper
            .map_server_request(
                json!(88),
                protocol::REQ_PERMISSIONS_APPROVAL,
                &json!({
                    "threadId": "thr_root",
                    "reason": "Need network access",
                    "permissions": { "network": { "enabled": true } }
                }),
            )
            .unwrap();
        assert_eq!(perm_int.kind, InteractionKind::Permission);
        let perm_res = build_interaction_rpc_response(
            &perm_pending,
            &InteractionReply {
                request_id: "88".into(),
                selected_option_id: Some("acceptForSession".into()),
                answers: BTreeMap::new(),
                free_text: None,
                allow: true,
            },
        );
        assert_eq!(
            perm_res,
            json!({
                "permissions": { "network": { "enabled": true } },
                "scope": "session"
            })
        );

        // MCP elicitation request + form response
        let (el_int, el_pending) = mapper
            .map_server_request(
                json!("el-1"),
                protocol::REQ_MCP_ELICITATION,
                &json!({
                    "threadId": "thr_root",
                    "serverName": "github",
                    "mode": "form",
                    "message": "Enter organization slug",
                    "requestedSchema": {
                        "type": "object",
                        "properties": {
                            "org": { "type": "string", "title": "Org", "description": "GitHub org" }
                        }
                    }
                }),
            )
            .unwrap();
        assert_eq!(el_int.kind, InteractionKind::Elicitation);
        assert_eq!(el_int.questions.len(), 1);
        assert_eq!(el_int.questions[0].id, "org");
        let mut el_answers = BTreeMap::new();
        el_answers.insert("org".into(), vec!["metolab".into()]);
        let el_res = build_interaction_rpc_response(
            &el_pending,
            &InteractionReply {
                request_id: "el-1".into(),
                selected_option_id: Some("accept".into()),
                answers: el_answers,
                free_text: None,
                allow: true,
            },
        );
        assert_eq!(
            el_res,
            json!({
                "action": "accept",
                "content": { "org": "metolab" }
            })
        );
    }

    #[test]
    fn maps_remaining_items_status_changes_and_summary_diff_fallback() {
        let mut mapper = CodexMapper::new("thr_root".into());

        // thread/status/changed with waitingOnApproval & waitingOnUserInput
        let st1 = mapper.map_notification(
            protocol::NOTIF_THREAD_STATUS_CHANGED,
            &json!({
                "threadId": "thr_root",
                "status": { "type": "active", "activeFlags": ["waitingOnApproval"] }
            }),
        );
        assert!(matches!(
            st1.events.as_slice(),
            [DriverEvent::StatusChanged {
                status: AgentStatus::Waiting,
                blocked_kind: Some(BlockedKind::Permission),
                ..
            }]
        ));

        let st2 = mapper.map_notification(
            protocol::NOTIF_THREAD_STATUS_CHANGED,
            &json!({
                "threadId": "thr_root",
                "status": { "type": "active", "activeFlags": ["waitingOnUserInput"] }
            }),
        );
        assert!(matches!(
            st2.events.as_slice(),
            [DriverEvent::StatusChanged {
                status: AgentStatus::Waiting,
                blocked_kind: Some(BlockedKind::Question),
                ..
            }]
        ));

        // turn/diff/updated WITHOUT prior fileChange upserts a summary ToolCall
        let diff_ev = mapper.map_notification(
            protocol::NOTIF_TURN_DIFF_UPDATED,
            &json!({
                "threadId": "thr_root",
                "turnId": "turn_summary",
                "diff": "diff --git a/README.md b/README.md\n--- a/README.md\n+++ b/README.md\n@@ -1 +1 @@\n-x\n+y\n"
            }),
        );
        assert!(matches!(
            diff_ev.events.as_slice(),
            [DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                call_id,
                category: ToolCategory::FileEdit,
                diff: Some(ToolDiff { path, .. }),
                ..
            })] if call_id == "diff-root-turn_summary" && path == "README.md"
        ));

        // mcpToolCall + progress + dynamicToolCall + webSearch + imageView + contextCompaction + plan/delta + reasoning/textDelta
        let mcp = mapper.map_notification(
            protocol::NOTIF_ITEM_COMPLETED,
            &json!({
                "threadId": "thr_root",
                "item": {
                    "type": "mcpToolCall",
                    "id": "mcp_1",
                    "server": "github",
                    "tool": "get_pr",
                    "status": "completed",
                    "arguments": { "pr": 42 },
                    "result": { "content": [{ "type": "text", "text": "PR #42 merged" }] }
                }
            }),
        );
        assert!(matches!(
            mcp.events.as_slice(),
            [DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                category: ToolCategory::Mcp,
                output: Some(out),
                ..
            })] if out == "PR #42 merged"
        ));

        let prog = mapper.map_notification(
            protocol::NOTIF_MCP_TOOL_PROGRESS,
            &json!({
                "threadId": "thr_root",
                "itemId": "mcp_1",
                "message": "Fetching commits"
            }),
        );
        assert!(matches!(
            prog.events.as_slice(),
            [DriverEvent::ToolOutputAppend { call_id, delta, .. }]
                if call_id == "mcp_1" && delta == "Fetching commits\n"
        ));

        let dyn_tool = mapper.map_notification(
            protocol::NOTIF_ITEM_COMPLETED,
            &json!({
                "threadId": "thr_root",
                "item": {
                    "type": "dynamicToolCall",
                    "id": "dyn_1",
                    "tool": "lint_check",
                    "status": "completed",
                    "success": true,
                    "contentItems": [{ "type": "inputText", "text": "0 issues" }]
                }
            }),
        );
        assert!(matches!(
            dyn_tool.events.as_slice(),
            [DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                category: ToolCategory::Mcp,
                output: Some(out),
                ..
            })] if out == "0 issues"
        ));

        let ws = mapper.map_notification(
            protocol::NOTIF_ITEM_COMPLETED,
            &json!({
                "threadId": "thr_root",
                "item": { "type": "webSearch", "id": "ws_1", "query": "codex app-server" }
            }),
        );
        assert!(matches!(
            ws.events.as_slice(),
            [DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                category: ToolCategory::Web,
                ..
            })]
        ));

        let img = mapper.map_notification(
            protocol::NOTIF_ITEM_COMPLETED,
            &json!({
                "threadId": "thr_root",
                "item": { "type": "imageView", "id": "img_1", "path": "/tmp/ui.png" }
            }),
        );
        assert!(matches!(
            img.events.as_slice(),
            [DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                category: ToolCategory::FileRead,
                ..
            })]
        ));

        let cc = mapper.map_notification(
            protocol::NOTIF_ITEM_COMPLETED,
            &json!({
                "threadId": "thr_root",
                "item": { "type": "contextCompaction", "id": "cc_1" }
            }),
        );
        assert!(matches!(
            cc.events.as_slice(),
            [DriverEvent::ItemUpsert(AgentTimelineItem::Notice {
                level: NoticeLevel::Info,
                text,
                ..
            })] if text == "Context compacted"
        ));

        let plan_delta = mapper.map_notification(
            protocol::NOTIF_PLAN_DELTA,
            &json!({ "threadId": "thr_root", "itemId": "p_1", "delta": "Step 1\n" }),
        );
        assert!(matches!(
            plan_delta.events.as_slice(),
            [DriverEvent::MessageAppend {
                kind: AgentBlockKind::Text,
                delta,
                ..
            }] if delta == "Step 1\n"
        ));

        let r_delta = mapper.map_notification(
            protocol::NOTIF_REASONING_TEXT_DELTA,
            &json!({ "threadId": "thr_root", "itemId": "rs_2", "delta": "Deep thought" }),
        );
        assert!(matches!(
            r_delta.events.as_slice(),
            [DriverEvent::MessageAppend {
                kind: AgentBlockKind::Thinking,
                delta,
                ..
            }] if delta == "Deep thought"
        ));

        let rl_ev = mapper.map_notification(
            protocol::NOTIF_RATE_LIMITS_UPDATED,
            &json!({
                "rateLimits": {
                    "limitId": "codex",
                    "primary": { "usedPercent": 80, "windowDurationMins": 300 }
                }
            }),
        );
        assert!(matches!(
            rl_ev.events.as_slice(),
            [DriverEvent::QuotaUpdated(q)] if q.buckets.len() == 1
        ));

        let inputs = protocol::build_user_inputs(
            "Check screenshot",
            &[
                nyaterminal_proto::AgentAttachment {
                    kind: nyaterminal_proto::AgentAttachmentKind::Image,
                    path: "/tmp/shot.png".into(),
                    mime_type: Some("image/png".into()),
                },
                nyaterminal_proto::AgentAttachment {
                    kind: nyaterminal_proto::AgentAttachmentKind::File,
                    path: "/repo/src/lib.rs".into(),
                    mime_type: None,
                },
            ],
        );
        assert_eq!(inputs.len(), 3);
        assert_eq!(inputs[1]["type"], "localImage");
        assert_eq!(inputs[2]["type"], "mention");
        assert_eq!(inputs[2]["name"], "lib.rs");
    }
}

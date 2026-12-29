//! Pure stateful mapper translating Claude Code native `stream-json` and
//! `control_request` messages into canonical [`DriverEvent`]s and building
//! outbound `control_response` payloads for interactive requests.

use super::protocol::{
    ClaudeAskQuestion, ClaudeModelInfo, ClaudeRateLimitInfo, ClaudeRawUsage, ClaudeResultMessage,
    InitializeResponsePayload, build_control_response_success,
};
use crate::agent_runtime::driver::{DriverEvent, DriverLaunchConfig};
use chrono::{DateTime, Utc};
use nyaterminal_proto::{
    AgentBlockKind, AgentCapabilities, AgentConfigCategory, AgentConfigChoice, AgentConfigOption,
    AgentMessageRole, AgentQuotaState, AgentSlashCommand, AgentStatus, AgentTimelineItem,
    AgentUsageState, ContextBreakdownItem, InteractionKind, InteractionOption, InteractionQuestion,
    InteractionReply, NoticeLevel, PendingInteraction, PlanEntry, QuotaBucket, ROOT_AGENT_NODE_ID,
    SubagentInfo, SubagentStatus, TokenUsage, ToolCallStatus, ToolCategory, ToolDiff,
};
use serde_json::{Map, Value, json};
use std::collections::{BTreeMap, HashMap};

/// Default Claude Code permission modes exposed in the Mode selector.
const CLAUDE_PERMISSION_MODES: &[(&str, &str, &str)] = &[
    (
        "manual",
        "Manual",
        "Ask permission before running tools or editing files",
    ),
    (
        "acceptEdits",
        "Accept Edits",
        "Automatically approve file edits; prompt for shell commands",
    ),
    (
        "auto",
        "Auto",
        "Automatically approve safe tool actions with classifier review",
    ),
    (
        "plan",
        "Plan",
        "Read-only exploration and planning before making edits",
    ),
    (
        "dontAsk",
        "Don't Ask",
        "Deny tools that are not pre-approved without prompting",
    ),
    (
        "bypassPermissions",
        "Bypass Permissions",
        "Skip all permission prompts",
    ),
];

const DEFAULT_EFFORT_LEVELS: &[&str] = &["low", "medium", "high", "max"];

/// Stored metadata for a pending CLI-initiated `can_use_tool` control request,
/// needed to construct the matching `control_response` when the user replies.
#[derive(Debug, Clone)]
pub struct PendingControlMeta {
    pub request_id: String,
    pub kind: InteractionKind,
    pub tool_name: String,
    pub tool_use_id: Option<String>,
    pub original_input: Value,
    pub permission_suggestions: Option<Value>,
    pub question_mappings: Vec<QuestionMapping>,
}

#[derive(Debug, Clone)]
pub struct QuestionMapping {
    pub id: String,
    pub question_text: String,
    pub option_id_to_label: HashMap<String, String>,
}

/// Output produced by [`ClaudeMapper::handle_stream_message`].
#[derive(Debug, Default)]
pub struct MappedStreamOutput {
    pub events: Vec<DriverEvent>,
    /// Signals the driver loop to opportunistically query `get_context_usage`
    /// in the background after a turn finishes.
    pub request_context_usage: bool,
}

#[derive(Debug, Clone)]
struct TrackedToolCall {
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
}

impl TrackedToolCall {
    fn to_timeline_item(&self) -> AgentTimelineItem {
        AgentTimelineItem::ToolCall {
            call_id: self.call_id.clone(),
            node_id: self.node_id.clone(),
            name: self.name.clone(),
            title: self.title.clone(),
            category: self.category,
            status: self.status,
            input_json: self.input_json.clone(),
            output: self.output.clone(),
            diff: self.diff.clone(),
            child_node_id: self.child_node_id.clone(),
            started_at: self.started_at,
            updated_at: self.updated_at,
        }
    }
}

#[derive(Debug, Clone)]
enum ActiveBlock {
    Text {
        item_id: String,
        emitted: bool,
    },
    Thinking {
        item_id: String,
        emitted: bool,
    },
    ToolUse {
        call_id: String,
        name: String,
        input_buf: String,
    },
}

#[derive(Debug, Default)]
struct NodeStreamState {
    message_id: String,
    blocks: HashMap<usize, ActiveBlock>,
}

/// Stateful mapper for one Claude Code native session.
pub struct ClaudeMapper {
    launch_model: Option<String>,
    launch_mode: Option<String>,
    launch_effort: Option<String>,
    external_session_id: Option<String>,
    models: Vec<ClaudeModelInfo>,
    config_options: Vec<AgentConfigOption>,
    stream_states: HashMap<String, NodeStreamState>,
    tool_calls: HashMap<String, TrackedToolCall>,
    subagents: HashMap<String, SubagentInfo>,
    task_id_to_node_id: HashMap<String, String>,
    node_id_to_task_id: HashMap<String, String>,
    usage: AgentUsageState,
    base_cumulative_usage: TokenUsage,
    turn_message_usage: HashMap<String, TokenUsage>,
    quota: Option<AgentQuotaState>,
    quota_buckets: BTreeMap<String, QuotaBucket>,
    quota_credits_summary: Option<String>,
    synthetic_counter: u64,
}

impl ClaudeMapper {
    pub fn new(cfg: &DriverLaunchConfig) -> Self {
        Self {
            launch_model: cfg.model.clone(),
            launch_mode: cfg.mode.clone(),
            launch_effort: cfg.effort.clone(),
            external_session_id: cfg.resume_external_id.clone(),
            models: Vec::new(),
            config_options: Vec::new(),
            stream_states: HashMap::new(),
            tool_calls: HashMap::new(),
            subagents: HashMap::new(),
            task_id_to_node_id: HashMap::new(),
            node_id_to_task_id: HashMap::new(),
            usage: AgentUsageState::default(),
            base_cumulative_usage: TokenUsage::default(),
            turn_message_usage: HashMap::new(),
            quota: None,
            quota_buckets: BTreeMap::new(),
            quota_credits_summary: None,
            synthetic_counter: 0,
        }
    }

    pub fn capabilities() -> AgentCapabilities {
        AgentCapabilities {
            supports_thinking: true,
            supports_subagents: true,
            supports_steer: false,
            supports_rewind: true,
            supports_context_breakdown: true,
            supports_quota: true,
            supports_images: true,
            supports_slash_commands: true,
            supports_session_resume: true,
        }
    }

    /// Marks the start of a new user turn so per-turn token accumulation resets cleanly.
    pub fn begin_turn(&mut self) {
        self.base_cumulative_usage = self.usage.cumulative;
        self.turn_message_usage.clear();
    }

    /// Resolves a subagent `node_id` (usually `tool_use_id`) back to its Claude `task_id`
    /// for `stop_task` control requests.
    pub fn resolve_task_id(&self, node_id: &str) -> String {
        self.node_id_to_task_id
            .get(node_id)
            .cloned()
            .unwrap_or_else(|| node_id.to_string())
    }

    /// Returns the latest cached quota state (or an explanatory default if no
    /// `rate_limit_event` has been pushed yet).
    pub fn latest_quota(&self) -> AgentQuotaState {
        if let Some(q) = &self.quota {
            return q.clone();
        }
        AgentQuotaState {
            buckets: Vec::new(),
            credits_summary: Some(
                "Claude Code quota is pushed live via rate_limit_event during active turns."
                    .to_string(),
            ),
            updated_at: Utc::now().timestamp(),
        }
    }

    /// Builds a `DriverEvent::SessionReady` from an `initialize` `control_response` payload.
    pub fn apply_initialize_response(&mut self, payload: &Value) -> DriverEvent {
        let parsed: InitializeResponsePayload =
            serde_json::from_value(payload.clone()).unwrap_or_default();

        if let Some(sid) = parsed
            .session_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            self.external_session_id = Some(sid.to_string());
        }

        self.models = parsed.models;
        let selected_model = self
            .launch_model
            .clone()
            .or(parsed.current_model)
            .or_else(|| self.models.first().map(|m| m.value.clone()))
            .unwrap_or_else(|| "default".to_string());

        let selected_mode = normalize_permission_mode(
            self.launch_mode
                .as_deref()
                .or(parsed.current_permission_mode.as_deref())
                .unwrap_or("manual"),
        );

        let selected_effort = self.launch_effort.clone().or(parsed.current_effort);

        self.config_options =
            self.build_config_options(&selected_model, selected_effort.as_deref(), &selected_mode);

        let commands = parsed
            .commands
            .into_iter()
            .filter(|c| !c.name.trim().is_empty())
            .map(|c| AgentSlashCommand {
                name: c.name.trim().trim_start_matches('/').to_string(),
                description: c.description.unwrap_or_default(),
                argument_hint: c
                    .argument_hint
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty()),
            })
            .collect();

        DriverEvent::SessionReady {
            external_session_id: self.external_session_id.clone(),
            title: None,
            capabilities: Self::capabilities(),
            config_options: self.config_options.clone(),
            commands,
        }
    }

    /// Fallback `SessionReady` when `initialize` fails or times out on older CLIs.
    pub fn fallback_session_ready(&mut self) -> DriverEvent {
        let model = self
            .launch_model
            .clone()
            .unwrap_or_else(|| "default".to_string());
        let mode = normalize_permission_mode(self.launch_mode.as_deref().unwrap_or("manual"));
        self.config_options =
            self.build_config_options(&model, self.launch_effort.as_deref(), &mode);
        DriverEvent::SessionReady {
            external_session_id: self.external_session_id.clone(),
            title: None,
            capabilities: Self::capabilities(),
            config_options: self.config_options.clone(),
            commands: Vec::new(),
        }
    }

    /// Updates local config options after a successful `SetConfig` command and
    /// returns the updated full option list.
    pub fn apply_config_change(&mut self, option_id: &str, value: &str) -> Vec<AgentConfigOption> {
        let mut current_model = self
            .config_options
            .iter()
            .find(|o| o.id == "model")
            .map(|o| o.current_value.clone())
            .or_else(|| self.launch_model.clone())
            .unwrap_or_else(|| "default".to_string());
        let mut current_effort = self
            .config_options
            .iter()
            .find(|o| o.id == "effort")
            .map(|o| o.current_value.clone())
            .or_else(|| self.launch_effort.clone());
        let mut current_mode = self
            .config_options
            .iter()
            .find(|o| o.id == "mode")
            .map(|o| o.current_value.clone())
            .or_else(|| self.launch_mode.clone())
            .unwrap_or_else(|| "manual".to_string());

        match option_id {
            "model" => current_model = value.to_string(),
            "effort" => current_effort = Some(value.to_string()),
            "mode" => current_mode = normalize_permission_mode(value),
            _ => {}
        }

        self.config_options =
            self.build_config_options(&current_model, current_effort.as_deref(), &current_mode);
        self.config_options.clone()
    }

    fn build_config_options(
        &self,
        selected_model: &str,
        selected_effort: Option<&str>,
        selected_mode: &str,
    ) -> Vec<AgentConfigOption> {
        let mut opts = Vec::with_capacity(3);

        // 1. Model selector
        let mut model_choices: Vec<AgentConfigChoice> = self
            .models
            .iter()
            .map(|m| AgentConfigChoice {
                value: m.value.clone(),
                name: m
                    .display_name
                    .clone()
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or_else(|| m.value.clone()),
                description: m.description.clone().filter(|s| !s.trim().is_empty()),
            })
            .collect();
        if !selected_model.is_empty() && !model_choices.iter().any(|c| c.value == selected_model) {
            model_choices.insert(
                0,
                AgentConfigChoice {
                    value: selected_model.to_string(),
                    name: selected_model.to_string(),
                    description: None,
                },
            );
        }
        opts.push(AgentConfigOption {
            id: "model".to_string(),
            name: "Model".to_string(),
            category: AgentConfigCategory::Model,
            current_value: selected_model.to_string(),
            options: model_choices,
        });

        // 2. Effort selector derived from the selected model's supportedEffortLevels
        let matched_model = self.models.iter().find(|m| {
            m.value == selected_model || m.resolved_model.as_deref() == Some(selected_model)
        });
        let supports_effort = matched_model
            .and_then(|m| m.supports_effort)
            .unwrap_or(true);
        let levels: Vec<String> = if let Some(m) = matched_model
            && !m.supported_effort_levels.is_empty()
        {
            m.supported_effort_levels.clone()
        } else if let Some(any_levels) = self
            .models
            .iter()
            .find(|m| !m.supported_effort_levels.is_empty())
            .map(|m| m.supported_effort_levels.clone())
        {
            any_levels
        } else {
            DEFAULT_EFFORT_LEVELS
                .iter()
                .map(|s| (*s).to_string())
                .collect()
        };

        if supports_effort && !levels.is_empty() {
            let effort_val = selected_effort
                .filter(|e| levels.iter().any(|l| l == e))
                .map(str::to_string)
                .or_else(|| {
                    if levels.iter().any(|l| l == "high") {
                        Some("high".to_string())
                    } else if levels.iter().any(|l| l == "medium") {
                        Some("medium".to_string())
                    } else {
                        levels.first().cloned()
                    }
                })
                .unwrap_or_else(|| "high".to_string());

            let effort_choices = levels
                .into_iter()
                .map(|lvl| AgentConfigChoice {
                    name: humanize_effort(&lvl),
                    description: effort_description(&lvl).map(str::to_string),
                    value: lvl,
                })
                .collect();

            opts.push(AgentConfigOption {
                id: "effort".to_string(),
                name: "Effort".to_string(),
                category: AgentConfigCategory::Effort,
                current_value: effort_val,
                options: effort_choices,
            });
        }

        // 3. Permission mode selector
        let mut mode_choices: Vec<AgentConfigChoice> = CLAUDE_PERMISSION_MODES
            .iter()
            .map(|(val, name, desc)| AgentConfigChoice {
                value: (*val).to_string(),
                name: (*name).to_string(),
                description: Some((*desc).to_string()),
            })
            .collect();
        if !selected_mode.is_empty() && !mode_choices.iter().any(|c| c.value == selected_mode) {
            mode_choices.push(AgentConfigChoice {
                value: selected_mode.to_string(),
                name: selected_mode.to_string(),
                description: None,
            });
        }
        opts.push(AgentConfigOption {
            id: "mode".to_string(),
            name: "Mode".to_string(),
            category: AgentConfigCategory::Mode,
            current_value: selected_mode.to_string(),
            options: mode_choices,
        });

        opts
    }

    /// Maps an inbound CLI `control_request` with `subtype == "can_use_tool"`
    /// into a canonical [`PendingInteraction`], stored [`PendingControlMeta`],
    /// and an optional updated `ToolCall` timeline item marking `WaitingApproval`.
    pub fn handle_can_use_tool(
        &mut self,
        request_id: &str,
        envelope: &Value,
        request: &Value,
    ) -> (PendingInteraction, PendingControlMeta, Option<DriverEvent>) {
        let now = Utc::now().timestamp();
        let node_id = extract_node_id(envelope)
            .or_else(|| extract_node_id(request))
            .unwrap_or_else(|| ROOT_AGENT_NODE_ID.to_string());
        let tool_name = request
            .get("tool_name")
            .or_else(|| request.get("toolName"))
            .and_then(Value::as_str)
            .unwrap_or("Tool")
            .to_string();
        let tool_use_id = request
            .get("tool_use_id")
            .or_else(|| request.get("toolUseID"))
            .or_else(|| request.get("toolUseId"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let input = request
            .get("input")
            .cloned()
            .unwrap_or_else(|| Value::Object(Map::new()));
        let permission_suggestions = request
            .get("permission_suggestions")
            .or_else(|| request.get("suggestions"))
            .cloned()
            .filter(|v| v.as_array().is_some_and(|a| !a.is_empty()));
        let decision_reason = request
            .get("decision_reason")
            .or_else(|| request.get("decisionReason"))
            .and_then(Value::as_str)
            .map(str::to_string);

        // If we already tracked this tool call, mark it WaitingApproval.
        let tool_update_event = tool_use_id.as_deref().and_then(|cid| {
            let tracked = self.tool_calls.get_mut(cid)?;
            tracked.status = ToolCallStatus::WaitingApproval;
            tracked.updated_at = now;
            Some(DriverEvent::ItemUpsert(tracked.to_timeline_item()))
        });

        let tool_input_json = serde_json::to_string_pretty(&input).ok();

        if tool_name == "AskUserQuestion" {
            let raw_questions: Vec<ClaudeAskQuestion> = input
                .get("questions")
                .cloned()
                .and_then(|v| serde_json::from_value(v).ok())
                .unwrap_or_default();

            let mut questions = Vec::with_capacity(raw_questions.len());
            let mut question_mappings = Vec::with_capacity(raw_questions.len());

            for (idx, q) in raw_questions.into_iter().enumerate() {
                let q_id = if q.question.trim().is_empty() {
                    format!("q_{idx}")
                } else {
                    q.question.clone()
                };
                let mut option_id_to_label = HashMap::new();
                let options = q
                    .options
                    .into_iter()
                    .map(|opt| {
                        option_id_to_label.insert(opt.label.clone(), opt.label.clone());
                        InteractionOption {
                            id: opt.label.clone(),
                            label: opt.label,
                            description: opt.description.filter(|s| !s.trim().is_empty()),
                            style: Some("default".to_string()),
                        }
                    })
                    .collect();

                question_mappings.push(QuestionMapping {
                    id: q_id.clone(),
                    question_text: q.question.clone(),
                    option_id_to_label,
                });

                questions.push(InteractionQuestion {
                    id: q_id,
                    header: q.header.filter(|s| !s.trim().is_empty()),
                    question: q.question,
                    multi_select: q.multi_select,
                    options,
                });
            }

            let title = questions
                .first()
                .and_then(|q| q.header.clone().or_else(|| Some(q.question.clone())))
                .unwrap_or_else(|| "Claude needs your input".to_string());

            let interaction = PendingInteraction {
                request_id: request_id.to_string(),
                node_id,
                kind: InteractionKind::Question,
                title,
                detail: decision_reason,
                tool_name: Some(tool_name.clone()),
                tool_input_json,
                diff: None,
                options: Vec::new(),
                questions,
                created_at: now,
            };
            let meta = PendingControlMeta {
                request_id: request_id.to_string(),
                kind: InteractionKind::Question,
                tool_name,
                tool_use_id,
                original_input: input,
                permission_suggestions,
                question_mappings,
            };
            return (interaction, meta, tool_update_event);
        }

        if tool_name == "ExitPlanMode" {
            let plan_detail = input
                .get("plan")
                .and_then(Value::as_str)
                .map(str::to_string)
                .or(decision_reason);

            let interaction = PendingInteraction {
                request_id: request_id.to_string(),
                node_id,
                kind: InteractionKind::PlanApproval,
                title: "Approve execution plan".to_string(),
                detail: plan_detail,
                tool_name: Some(tool_name.clone()),
                tool_input_json,
                diff: None,
                options: vec![
                    InteractionOption {
                        id: "allow".to_string(),
                        label: "Approve".to_string(),
                        description: Some("Approve the plan and begin implementation".to_string()),
                        style: Some("allow".to_string()),
                    },
                    InteractionOption {
                        id: "deny".to_string(),
                        label: "Request revisions".to_string(),
                        description: Some("Reject the plan and provide feedback".to_string()),
                        style: Some("deny".to_string()),
                    },
                ],
                questions: Vec::new(),
                created_at: now,
            };
            let meta = PendingControlMeta {
                request_id: request_id.to_string(),
                kind: InteractionKind::PlanApproval,
                tool_name,
                tool_use_id,
                original_input: input,
                permission_suggestions,
                question_mappings: Vec::new(),
            };
            return (interaction, meta, tool_update_event);
        }

        // Generic tool permission prompt
        let diff = extract_tool_diff(&tool_name, &input);
        let title = format!("Allow {}", format_tool_title(&tool_name, Some(&input)));
        let detail = decision_reason.or_else(|| {
            request
                .get("blocked_path")
                .or_else(|| request.get("blockedPath"))
                .and_then(Value::as_str)
                .map(|p| format!("Path: {p}"))
        });

        let interaction = PendingInteraction {
            request_id: request_id.to_string(),
            node_id,
            kind: InteractionKind::Permission,
            title,
            detail,
            tool_name: Some(tool_name.clone()),
            tool_input_json,
            diff,
            options: vec![
                InteractionOption {
                    id: "allow".to_string(),
                    label: "Allow once".to_string(),
                    description: None,
                    style: Some("allow".to_string()),
                },
                InteractionOption {
                    id: "allow_always".to_string(),
                    label: "Always allow".to_string(),
                    description: Some(format!("Allow `{tool_name}` for this session")),
                    style: Some("allow_always".to_string()),
                },
                InteractionOption {
                    id: "deny".to_string(),
                    label: "Deny".to_string(),
                    description: None,
                    style: Some("deny".to_string()),
                },
            ],
            questions: Vec::new(),
            created_at: now,
        };
        let meta = PendingControlMeta {
            request_id: request_id.to_string(),
            kind: InteractionKind::Permission,
            tool_name,
            tool_use_id,
            original_input: input,
            permission_suggestions,
            question_mappings: Vec::new(),
        };
        (interaction, meta, tool_update_event)
    }

    /// Marks a tool call back to `Running` or `Cancelled` after an interaction is resolved.
    pub fn mark_tool_after_interaction(
        &mut self,
        tool_use_id: Option<&str>,
        allowed: bool,
    ) -> Option<DriverEvent> {
        let cid = tool_use_id?;
        let tracked = self.tool_calls.get_mut(cid)?;
        if tracked.status == ToolCallStatus::WaitingApproval {
            tracked.status = if allowed {
                ToolCallStatus::Running
            } else {
                ToolCallStatus::Cancelled
            };
            tracked.updated_at = Utc::now().timestamp();
            return Some(DriverEvent::ItemUpsert(tracked.to_timeline_item()));
        }
        None
    }

    /// Builds the outbound `control_response` JSON for a user [`InteractionReply`].
    pub fn build_interaction_control_response(
        meta: &PendingControlMeta,
        reply: &InteractionReply,
    ) -> Value {
        let selected = reply.selected_option_id.as_deref();
        let effective_allow = reply.allow && selected != Some("deny");

        let inner = match meta.kind {
            InteractionKind::Question => {
                if !effective_allow {
                    let msg = non_empty_trimmed(reply.free_text.as_deref())
                        .unwrap_or("User declined to answer")
                        .to_string();
                    json!({
                        "behavior": "deny",
                        "message": msg,
                    })
                } else {
                    let mut answers_map = Map::new();
                    for qm in &meta.question_mappings {
                        let raw_vals = reply
                            .answers
                            .get(&qm.id)
                            .or_else(|| reply.answers.get(&qm.question_text));

                        let joined = if let Some(vals) = raw_vals
                            && !vals.is_empty()
                        {
                            vals.iter()
                                .map(|v| {
                                    qm.option_id_to_label
                                        .get(v)
                                        .cloned()
                                        .unwrap_or_else(|| v.clone())
                                })
                                .collect::<Vec<_>>()
                                .join(", ")
                        } else if meta.question_mappings.len() == 1 {
                            if let Some(opt_id) = selected {
                                qm.option_id_to_label
                                    .get(opt_id)
                                    .cloned()
                                    .unwrap_or_else(|| opt_id.to_string())
                            } else if let Some(ft) = non_empty_trimmed(reply.free_text.as_deref()) {
                                ft.to_string()
                            } else {
                                String::new()
                            }
                        } else {
                            String::new()
                        };

                        if !joined.is_empty() {
                            answers_map.insert(qm.question_text.clone(), Value::String(joined));
                        }
                    }

                    // Preserve any extra answer entries supplied directly by caller.
                    for (k, vals) in &reply.answers {
                        if !answers_map.contains_key(k) && !vals.is_empty() {
                            answers_map.insert(k.clone(), Value::String(vals.join(", ")));
                        }
                    }

                    let mut updated_input = match &meta.original_input {
                        Value::Object(map) => map.clone(),
                        _ => Map::new(),
                    };
                    updated_input.insert("answers".to_string(), Value::Object(answers_map));

                    json!({
                        "behavior": "allow",
                        "updatedInput": Value::Object(updated_input),
                    })
                }
            }
            InteractionKind::PlanApproval => {
                if effective_allow {
                    json!({
                        "behavior": "allow",
                        "updatedInput": ensure_object(&meta.original_input),
                    })
                } else {
                    let msg = non_empty_trimmed(reply.free_text.as_deref())
                        .unwrap_or("User requested revisions to the plan.")
                        .to_string();
                    json!({
                        "behavior": "deny",
                        "message": msg,
                    })
                }
            }
            InteractionKind::Permission | InteractionKind::Elicitation => {
                if !effective_allow {
                    let msg = non_empty_trimmed(reply.free_text.as_deref())
                        .unwrap_or("User denied tool execution")
                        .to_string();
                    json!({
                        "behavior": "deny",
                        "message": msg,
                    })
                } else if selected == Some("allow_always") {
                    let perms = meta.permission_suggestions.clone().unwrap_or_else(|| {
                        json!([{
                            "type": "addRules",
                            "rules": [{ "toolName": meta.tool_name }],
                            "behavior": "allow",
                            "destination": "session"
                        }])
                    });
                    json!({
                        "behavior": "allow",
                        "updatedInput": ensure_object(&meta.original_input),
                        "updatedPermissions": perms,
                    })
                } else {
                    json!({
                        "behavior": "allow",
                        "updatedInput": ensure_object(&meta.original_input),
                    })
                }
            }
        };

        build_control_response_success(&meta.request_id, inner)
    }

    /// Processes a non-control inbound Claude `stream-json` message.
    pub fn handle_stream_message(&mut self, val: &Value) -> MappedStreamOutput {
        let mut out = MappedStreamOutput::default();
        let Some(msg_type) = val.get("type").and_then(Value::as_str) else {
            return out;
        };

        match msg_type {
            "stream_event" => self.handle_stream_event(val, &mut out.events),
            "assistant" => self.handle_assistant_message(val, &mut out.events),
            "user" => self.handle_user_message(val, &mut out.events),
            "system" => self.handle_system_message(val, &mut out.events),
            "result" => {
                self.handle_result_message(val, &mut out.events);
                out.request_context_usage = true;
            }
            "rate_limit_event" => self.handle_rate_limit_event(val, &mut out.events),
            "prompt_suggestion" => self.handle_prompt_suggestion(val, &mut out.events),
            _ => {}
        }

        out
    }

    /// Applies a `get_context_usage` control response to populate `usage.breakdown`
    /// (and refine `context_used` / `context_window` when reported).
    pub fn apply_context_usage_response(&mut self, payload: &Value) -> Option<DriverEvent> {
        let arr = payload
            .get("categories")
            .or_else(|| payload.get("breakdown"))
            .or_else(|| payload.get("sections"))
            .and_then(Value::as_array);

        let mut breakdown = Vec::new();
        if let Some(items) = arr {
            for item in items {
                let category = item
                    .get("name")
                    .or_else(|| item.get("category"))
                    .or_else(|| item.get("label"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty());
                let tokens = item
                    .get("tokens")
                    .or_else(|| item.get("token_count"))
                    .and_then(Value::as_u64);
                if let (Some(cat), Some(tok)) = (category, tokens) {
                    breakdown.push(ContextBreakdownItem {
                        category: cat.to_string(),
                        tokens: tok,
                    });
                }
            }
        }

        let total_tokens = payload
            .get("totalTokens")
            .or_else(|| payload.get("total_tokens"))
            .and_then(Value::as_u64);
        let max_tokens = payload
            .get("maxTokens")
            .or_else(|| payload.get("rawMaxTokens"))
            .or_else(|| payload.get("max_tokens"))
            .or_else(|| payload.get("contextWindow"))
            .or_else(|| payload.get("context_window"))
            .and_then(Value::as_u64);

        if breakdown.is_empty() && total_tokens.is_none() && max_tokens.is_none() {
            return None;
        }

        if !breakdown.is_empty() {
            self.usage.breakdown = breakdown;
        }
        if let Some(used) = total_tokens
            && used > 0
        {
            self.usage.context_used = used;
        }
        if let Some(win) = max_tokens
            && win > 0
        {
            self.usage.context_window = win;
        }
        self.usage.updated_at = Utc::now().timestamp();
        Some(DriverEvent::UsageUpdated(self.usage.clone()))
    }

    fn handle_stream_event(&mut self, val: &Value, events: &mut Vec<DriverEvent>) {
        let Some(ev) = val.get("event") else {
            return;
        };
        let Some(ev_type) = ev.get("type").and_then(Value::as_str) else {
            return;
        };
        let node_id = extract_node_id(val).unwrap_or_else(|| ROOT_AGENT_NODE_ID.to_string());
        let now = Utc::now().timestamp();

        match ev_type {
            "message_start" => {
                let msg = ev.get("message");
                let msg_id = msg
                    .and_then(|m| m.get("id"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| self.next_synthetic_id("msg"));

                let state = self.stream_states.entry(node_id.clone()).or_default();
                state.message_id = msg_id.clone();
                state.blocks.clear();

                if let Some(raw_usage) = msg
                    .and_then(|m| m.get("usage"))
                    .and_then(|u| serde_json::from_value::<ClaudeRawUsage>(u.clone()).ok())
                    && node_id == ROOT_AGENT_NODE_ID
                {
                    self.record_message_usage(&msg_id, &raw_usage, now, events);
                }
            }
            "content_block_start" => {
                let index = ev.get("index").and_then(Value::as_u64).unwrap_or(0) as usize;
                let Some(block) = ev.get("content_block") else {
                    return;
                };
                let block_type = block.get("type").and_then(Value::as_str).unwrap_or("");

                let msg_id = self.ensure_stream_msg_id(&node_id);
                match block_type {
                    "text" => {
                        let item_id = format!("{msg_id}:text:{index}");
                        let initial = block.get("text").and_then(Value::as_str).unwrap_or("");
                        let emitted = !initial.is_empty();
                        if emitted {
                            events.push(DriverEvent::MessageAppend {
                                item_id: item_id.clone(),
                                node_id: node_id.clone(),
                                role: AgentMessageRole::Assistant,
                                kind: AgentBlockKind::Text,
                                delta: initial.to_string(),
                                finished: false,
                            });
                        }
                        self.stream_states
                            .entry(node_id)
                            .or_default()
                            .blocks
                            .insert(index, ActiveBlock::Text { item_id, emitted });
                    }
                    "thinking" => {
                        let item_id = format!("{msg_id}:thinking:{index}");
                        let initial = block.get("thinking").and_then(Value::as_str).unwrap_or("");
                        let emitted = !initial.is_empty();
                        if emitted {
                            events.push(DriverEvent::MessageAppend {
                                item_id: item_id.clone(),
                                node_id: node_id.clone(),
                                role: AgentMessageRole::Assistant,
                                kind: AgentBlockKind::Thinking,
                                delta: initial.to_string(),
                                finished: false,
                            });
                        }
                        self.stream_states
                            .entry(node_id)
                            .or_default()
                            .blocks
                            .insert(index, ActiveBlock::Thinking { item_id, emitted });
                    }
                    "tool_use" => {
                        let call_id = block
                            .get("id")
                            .and_then(Value::as_str)
                            .filter(|s| !s.is_empty())
                            .map(str::to_string)
                            .unwrap_or_else(|| self.next_synthetic_id("tool"));
                        let name = block
                            .get("name")
                            .and_then(Value::as_str)
                            .unwrap_or("Tool")
                            .to_string();
                        let initial_input = block
                            .get("input")
                            .filter(|v| v.as_object().is_some_and(|m| !m.is_empty()));

                        self.upsert_tool_call(
                            &call_id,
                            &node_id,
                            &name,
                            initial_input,
                            now,
                            events,
                        );
                        self.stream_states
                            .entry(node_id)
                            .or_default()
                            .blocks
                            .insert(
                                index,
                                ActiveBlock::ToolUse {
                                    call_id,
                                    name,
                                    input_buf: String::new(),
                                },
                            );
                    }
                    _ => {}
                }
            }
            "content_block_delta" => {
                let index = ev.get("index").and_then(Value::as_u64).unwrap_or(0) as usize;
                let Some(delta) = ev.get("delta") else {
                    return;
                };
                let delta_type = delta.get("type").and_then(Value::as_str).unwrap_or("");

                match delta_type {
                    "text_delta" => {
                        let text = delta.get("text").and_then(Value::as_str).unwrap_or("");
                        if text.is_empty() {
                            return;
                        }
                        let msg_id = self.ensure_stream_msg_id(&node_id);
                        let state = self.stream_states.entry(node_id.clone()).or_default();
                        let item_id = match state.blocks.entry(index) {
                            std::collections::hash_map::Entry::Occupied(mut occ) => {
                                if let ActiveBlock::Text { item_id, emitted } = occ.get_mut() {
                                    *emitted = true;
                                    item_id.clone()
                                } else {
                                    format!("{msg_id}:text:{index}")
                                }
                            }
                            std::collections::hash_map::Entry::Vacant(vac) => {
                                let id = format!("{msg_id}:text:{index}");
                                vac.insert(ActiveBlock::Text {
                                    item_id: id.clone(),
                                    emitted: true,
                                });
                                id
                            }
                        };
                        events.push(DriverEvent::MessageAppend {
                            item_id,
                            node_id,
                            role: AgentMessageRole::Assistant,
                            kind: AgentBlockKind::Text,
                            delta: text.to_string(),
                            finished: false,
                        });
                    }
                    "thinking_delta" => {
                        let thinking = delta.get("thinking").and_then(Value::as_str).unwrap_or("");
                        if thinking.is_empty() {
                            return;
                        }
                        let msg_id = self.ensure_stream_msg_id(&node_id);
                        let state = self.stream_states.entry(node_id.clone()).or_default();
                        let item_id = match state.blocks.entry(index) {
                            std::collections::hash_map::Entry::Occupied(mut occ) => {
                                if let ActiveBlock::Thinking { item_id, emitted } = occ.get_mut() {
                                    *emitted = true;
                                    item_id.clone()
                                } else {
                                    format!("{msg_id}:thinking:{index}")
                                }
                            }
                            std::collections::hash_map::Entry::Vacant(vac) => {
                                let id = format!("{msg_id}:thinking:{index}");
                                vac.insert(ActiveBlock::Thinking {
                                    item_id: id.clone(),
                                    emitted: true,
                                });
                                id
                            }
                        };
                        events.push(DriverEvent::MessageAppend {
                            item_id,
                            node_id,
                            role: AgentMessageRole::Assistant,
                            kind: AgentBlockKind::Thinking,
                            delta: thinking.to_string(),
                            finished: false,
                        });
                    }
                    "input_json_delta" => {
                        let partial = delta
                            .get("partial_json")
                            .and_then(Value::as_str)
                            .unwrap_or("");
                        if let Some(state) = self.stream_states.get_mut(&node_id)
                            && let Some(ActiveBlock::ToolUse { input_buf, .. }) =
                                state.blocks.get_mut(&index)
                        {
                            input_buf.push_str(partial);
                        }
                    }
                    _ => {}
                }
            }
            "content_block_stop" => {
                let index = ev.get("index").and_then(Value::as_u64).unwrap_or(0) as usize;
                let removed = self
                    .stream_states
                    .get_mut(&node_id)
                    .and_then(|s| s.blocks.remove(&index));
                if let Some(block) = removed {
                    self.finalize_active_block(block, &node_id, now, events);
                }
            }
            "message_delta" => {
                if let Some(raw_usage) = ev
                    .get("usage")
                    .and_then(|u| serde_json::from_value::<ClaudeRawUsage>(u.clone()).ok())
                    && node_id == ROOT_AGENT_NODE_ID
                {
                    let msg_id = self.ensure_stream_msg_id(&node_id);
                    self.merge_message_delta_usage(&msg_id, &raw_usage, now, events);
                }
            }
            "message_stop" => {
                if let Some(state) = self.stream_states.get_mut(&node_id) {
                    let remaining: Vec<ActiveBlock> =
                        state.blocks.drain().map(|(_, b)| b).collect();
                    for block in remaining {
                        self.finalize_active_block(block, &node_id, now, events);
                    }
                }
            }
            _ => {}
        }
    }

    fn finalize_active_block(
        &mut self,
        block: ActiveBlock,
        node_id: &str,
        now: i64,
        events: &mut Vec<DriverEvent>,
    ) {
        match block {
            ActiveBlock::Text { item_id, emitted } => {
                if emitted {
                    events.push(DriverEvent::MessageAppend {
                        item_id,
                        node_id: node_id.to_string(),
                        role: AgentMessageRole::Assistant,
                        kind: AgentBlockKind::Text,
                        delta: String::new(),
                        finished: true,
                    });
                }
            }
            ActiveBlock::Thinking { item_id, emitted } => {
                if emitted {
                    events.push(DriverEvent::MessageAppend {
                        item_id,
                        node_id: node_id.to_string(),
                        role: AgentMessageRole::Assistant,
                        kind: AgentBlockKind::Thinking,
                        delta: String::new(),
                        finished: true,
                    });
                }
            }
            ActiveBlock::ToolUse {
                call_id,
                name,
                input_buf,
            } => {
                let parsed_input = if input_buf.trim().is_empty() {
                    None
                } else {
                    serde_json::from_str::<Value>(&input_buf).ok()
                };
                self.upsert_tool_call(&call_id, node_id, &name, parsed_input.as_ref(), now, events);
            }
        }
    }

    fn handle_assistant_message(&mut self, val: &Value, events: &mut Vec<DriverEvent>) {
        let Some(msg) = val.get("message") else {
            return;
        };
        let node_id = extract_node_id(val).unwrap_or_else(|| ROOT_AGENT_NODE_ID.to_string());
        let now = Utc::now().timestamp();
        let msg_id = msg
            .get("id")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| self.next_synthetic_id("asst"));

        if let Some(content) = msg.get("content").and_then(Value::as_array) {
            for (idx, block) in content.iter().enumerate() {
                let block_type = block.get("type").and_then(Value::as_str).unwrap_or("");
                match block_type {
                    "text" => {
                        let text = block.get("text").and_then(Value::as_str).unwrap_or("");
                        if !text.is_empty() {
                            events.push(DriverEvent::ItemUpsert(AgentTimelineItem::Message {
                                item_id: format!("{msg_id}:text:{idx}"),
                                node_id: node_id.clone(),
                                role: AgentMessageRole::Assistant,
                                kind: AgentBlockKind::Text,
                                text: text.to_string(),
                                streaming: false,
                                created_at: now,
                            }));
                        }
                    }
                    "thinking" => {
                        let thinking = block.get("thinking").and_then(Value::as_str).unwrap_or("");
                        if !thinking.is_empty() {
                            events.push(DriverEvent::ItemUpsert(AgentTimelineItem::Message {
                                item_id: format!("{msg_id}:thinking:{idx}"),
                                node_id: node_id.clone(),
                                role: AgentMessageRole::Assistant,
                                kind: AgentBlockKind::Thinking,
                                text: thinking.to_string(),
                                streaming: false,
                                created_at: now,
                            }));
                        }
                    }
                    "tool_use" => {
                        let call_id = block
                            .get("id")
                            .and_then(Value::as_str)
                            .filter(|s| !s.is_empty())
                            .map(str::to_string)
                            .unwrap_or_else(|| self.next_synthetic_id("tool"));
                        let name = block
                            .get("name")
                            .and_then(Value::as_str)
                            .unwrap_or("Tool")
                            .to_string();
                        let input = block.get("input");
                        self.upsert_tool_call(&call_id, &node_id, &name, input, now, events);
                    }
                    _ => {}
                }
            }
        }

        if let Some(raw_usage) = msg
            .get("usage")
            .and_then(|u| serde_json::from_value::<ClaudeRawUsage>(u.clone()).ok())
        {
            if node_id == ROOT_AGENT_NODE_ID {
                self.record_message_usage(&msg_id, &raw_usage, now, events);
            } else if let Some(sub) = self.subagents.get_mut(&node_id) {
                let tu = raw_usage_to_token_usage(&raw_usage);
                sub.usage = Some(tu);
                sub.updated_at = now;
                events.push(DriverEvent::SubagentUpsert(sub.clone()));
            }
        }
    }

    fn upsert_tool_call(
        &mut self,
        call_id: &str,
        node_id: &str,
        name: &str,
        input: Option<&Value>,
        now: i64,
        events: &mut Vec<DriverEvent>,
    ) {
        let category = infer_tool_category(name);
        let child_node_id = if is_subagent_spawn_tool(name) {
            Some(call_id.to_string())
        } else {
            None
        };
        let title = format_tool_title(name, input);
        let input_json = input.and_then(|v| serde_json::to_string_pretty(v).ok());
        let diff = input.and_then(|v| extract_tool_diff(name, v));

        let tracked = if let Some(existing) = self.tool_calls.get_mut(call_id) {
            existing.name = name.to_string();
            existing.title = title;
            existing.category = category;
            if input_json.is_some() {
                existing.input_json = input_json;
            }
            if diff.is_some() {
                existing.diff = diff;
            }
            if child_node_id.is_some() {
                existing.child_node_id = child_node_id.clone();
            }
            existing.updated_at = now;
            existing.clone()
        } else {
            let entry = TrackedToolCall {
                call_id: call_id.to_string(),
                node_id: node_id.to_string(),
                name: name.to_string(),
                title,
                category,
                status: ToolCallStatus::Running,
                input_json,
                output: None,
                diff,
                child_node_id: child_node_id.clone(),
                started_at: now,
                updated_at: now,
            };
            self.tool_calls.insert(call_id.to_string(), entry.clone());
            entry
        };

        events.push(DriverEvent::ItemUpsert(tracked.to_timeline_item()));

        // Emit structured Plan item when TodoWrite supplies a todo list.
        if name == "TodoWrite"
            && let Some(todos) = input.and_then(|v| v.get("todos")).and_then(Value::as_array)
        {
            let entries: Vec<PlanEntry> = todos
                .iter()
                .filter_map(|t| {
                    let content = t.get("content").and_then(Value::as_str)?.trim();
                    if content.is_empty() {
                        return None;
                    }
                    let status = t
                        .get("status")
                        .and_then(Value::as_str)
                        .unwrap_or("pending")
                        .to_string();
                    let priority = t
                        .get("priority")
                        .and_then(Value::as_str)
                        .map(str::to_string);
                    Some(PlanEntry {
                        content: content.to_string(),
                        status,
                        priority,
                    })
                })
                .collect();
            if !entries.is_empty() {
                events.push(DriverEvent::ItemUpsert(AgentTimelineItem::Plan {
                    item_id: format!("plan-{node_id}"),
                    node_id: node_id.to_string(),
                    entries,
                    updated_at: now,
                }));
            }
        }

        // Pre-register a subagent node for Agent/Task tool calls so streamed child
        // messages always have a visible parent node even before `task_started`.
        if let Some(child_id) = child_node_id {
            let subagent_type = input
                .and_then(|v| v.get("subagent_type").or_else(|| v.get("agent_type")))
                .and_then(Value::as_str)
                .map(str::to_string);
            let desc = input
                .and_then(|v| v.get("description"))
                .and_then(Value::as_str)
                .map(str::to_string);
            let role = subagent_type
                .clone()
                .or_else(|| desc.clone())
                .unwrap_or_else(|| "Subagent".to_string());

            let sub = if let Some(existing) = self.subagents.get_mut(&child_id) {
                if existing.agent_type.is_none() {
                    existing.agent_type = subagent_type;
                }
                if existing.title.is_none() {
                    existing.title = desc;
                }
                if existing.role == "Subagent" && role != "Subagent" {
                    existing.role = role;
                }
                existing.updated_at = now;
                existing.clone()
            } else {
                let info = SubagentInfo {
                    node_id: child_id.clone(),
                    parent_node_id: node_id.to_string(),
                    role,
                    agent_type: subagent_type,
                    title: desc,
                    status: SubagentStatus::Running,
                    summary: None,
                    tool_uses: 0,
                    usage: None,
                    started_at: now,
                    updated_at: now,
                };
                self.subagents.insert(child_id, info.clone());
                info
            };
            events.push(DriverEvent::SubagentUpsert(sub));
        }
    }

    fn handle_user_message(&mut self, val: &Value, events: &mut Vec<DriverEvent>) {
        let Some(msg) = val.get("message") else {
            return;
        };
        let Some(content) = msg.get("content").and_then(Value::as_array) else {
            return;
        };
        let fallback_node_id =
            extract_node_id(val).unwrap_or_else(|| ROOT_AGENT_NODE_ID.to_string());
        let now = Utc::now().timestamp();

        for block in content {
            if block.get("type").and_then(Value::as_str) != Some("tool_result") {
                continue;
            }
            let Some(tool_use_id) = block
                .get("tool_use_id")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
            else {
                continue;
            };
            let is_error = block
                .get("is_error")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let output_text = extract_tool_result_text(block.get("content"))
                .or_else(|| extract_tool_result_text(val.get("tool_use_result")));
            let status = if is_error {
                ToolCallStatus::Failed
            } else {
                ToolCallStatus::Completed
            };

            let tracked = if let Some(existing) = self.tool_calls.get_mut(tool_use_id) {
                existing.status = status;
                if let Some(text) = output_text.clone() {
                    existing.output = Some(text);
                }
                existing.updated_at = now;
                existing.clone()
            } else {
                let entry = TrackedToolCall {
                    call_id: tool_use_id.to_string(),
                    node_id: fallback_node_id.clone(),
                    name: "Tool".to_string(),
                    title: "Tool".to_string(),
                    category: ToolCategory::Other,
                    status,
                    input_json: None,
                    output: output_text.clone(),
                    diff: None,
                    child_node_id: None,
                    started_at: now,
                    updated_at: now,
                };
                self.tool_calls
                    .insert(tool_use_id.to_string(), entry.clone());
                entry
            };
            events.push(DriverEvent::ItemUpsert(tracked.to_timeline_item()));

            // If this tool_result closed a subagent spawn call and task_notification
            // hasn't transitioned it yet, mark the subagent finished.
            if let Some(child_id) = tracked.child_node_id.as_deref()
                && let Some(sub) = self.subagents.get_mut(child_id)
                && matches!(
                    sub.status,
                    SubagentStatus::Running | SubagentStatus::Waiting
                )
            {
                sub.status = if is_error {
                    SubagentStatus::Failed
                } else {
                    SubagentStatus::Completed
                };
                if sub.summary.is_none()
                    && let Some(out_txt) = output_text.as_deref()
                {
                    let trimmed = out_txt.trim();
                    if !trimmed.is_empty() {
                        sub.summary = Some(truncate_chars(trimmed, 240));
                    }
                }
                sub.updated_at = now;
                events.push(DriverEvent::SubagentUpsert(sub.clone()));
            }
        }
    }

    fn handle_system_message(&mut self, val: &Value, events: &mut Vec<DriverEvent>) {
        let Some(subtype) = val.get("subtype").and_then(Value::as_str) else {
            return;
        };
        let now = Utc::now().timestamp();

        match subtype {
            "init" => {
                if let Some(sid) = val
                    .get("session_id")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    self.external_session_id = Some(sid.to_string());
                    events.push(DriverEvent::StatusChanged {
                        status: AgentStatus::Idle,
                        blocked_kind: None,
                        summary: None,
                        title: None,
                        external_session_id: Some(sid.to_string()),
                    });
                }
            }
            "task_started" => {
                let tool_use_id = val
                    .get("tool_use_id")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty());
                let task_id = val
                    .get("task_id")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty());
                let Some(node_id) = tool_use_id.or(task_id).map(str::to_string) else {
                    return;
                };
                if let Some(tid) = task_id {
                    self.task_id_to_node_id
                        .insert(tid.to_string(), node_id.clone());
                    self.node_id_to_task_id
                        .insert(node_id.clone(), tid.to_string());
                }
                let parent_node_id =
                    extract_node_id(val).unwrap_or_else(|| ROOT_AGENT_NODE_ID.to_string());
                let description = val
                    .get("description")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string);
                let agent_type = val
                    .get("agent_type")
                    .or_else(|| val.get("task_type"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string);
                let role = agent_type
                    .clone()
                    .or_else(|| description.clone())
                    .unwrap_or_else(|| "Subagent".to_string());

                let sub = if let Some(existing) = self.subagents.get_mut(&node_id) {
                    existing.status = SubagentStatus::Running;
                    if existing.agent_type.is_none() {
                        existing.agent_type = agent_type;
                    }
                    if let Some(d) = description {
                        existing.title = Some(d);
                    }
                    if existing.role == "Subagent" && role != "Subagent" {
                        existing.role = role;
                    }
                    existing.updated_at = now;
                    existing.clone()
                } else {
                    let info = SubagentInfo {
                        node_id: node_id.clone(),
                        parent_node_id,
                        role,
                        agent_type,
                        title: description,
                        status: SubagentStatus::Running,
                        summary: None,
                        tool_uses: 0,
                        usage: None,
                        started_at: now,
                        updated_at: now,
                    };
                    self.subagents.insert(node_id, info.clone());
                    info
                };
                events.push(DriverEvent::SubagentUpsert(sub));
            }
            "task_progress" => {
                let Some(node_id) = self.resolve_subagent_node_id(val) else {
                    return;
                };
                let summary = val
                    .get("summary")
                    .or_else(|| val.get("description"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string);
                let description = val
                    .get("description")
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string);
                let raw_usage = val
                    .get("usage")
                    .and_then(|u| serde_json::from_value::<ClaudeRawUsage>(u.clone()).ok());
                let tool_uses = val
                    .get("tool_uses")
                    .and_then(Value::as_u64)
                    .map(|n| n as u32)
                    .or_else(|| raw_usage.as_ref().and_then(|u| u.tool_uses));

                let sub = self
                    .subagents
                    .entry(node_id.clone())
                    .or_insert_with(|| SubagentInfo {
                        node_id,
                        parent_node_id: extract_node_id(val)
                            .unwrap_or_else(|| ROOT_AGENT_NODE_ID.to_string()),
                        role: description
                            .clone()
                            .unwrap_or_else(|| "Subagent".to_string()),
                        agent_type: None,
                        title: description.clone(),
                        status: SubagentStatus::Running,
                        summary: None,
                        tool_uses: 0,
                        usage: None,
                        started_at: now,
                        updated_at: now,
                    });
                if let Some(s) = summary {
                    sub.summary = Some(s);
                }
                if sub.title.is_none()
                    && let Some(d) = description
                {
                    sub.title = Some(d);
                }
                if let Some(uses) = tool_uses {
                    sub.tool_uses = uses;
                }
                if let Some(ru) = raw_usage {
                    sub.usage = Some(raw_usage_to_token_usage(&ru));
                }
                sub.updated_at = now;
                events.push(DriverEvent::SubagentUpsert(sub.clone()));
            }
            "task_notification" => {
                let Some(node_id) = self.resolve_subagent_node_id(val) else {
                    return;
                };
                let status_str = val
                    .get("status")
                    .and_then(Value::as_str)
                    .unwrap_or("completed");
                let status = map_subagent_status(status_str);
                let summary = val
                    .get("summary")
                    .or_else(|| val.get("output"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string);
                let raw_usage = val
                    .get("usage")
                    .and_then(|u| serde_json::from_value::<ClaudeRawUsage>(u.clone()).ok());
                let tool_uses = val
                    .get("tool_uses")
                    .and_then(Value::as_u64)
                    .map(|n| n as u32)
                    .or_else(|| raw_usage.as_ref().and_then(|u| u.tool_uses));

                let sub = self
                    .subagents
                    .entry(node_id.clone())
                    .or_insert_with(|| SubagentInfo {
                        node_id,
                        parent_node_id: extract_node_id(val)
                            .unwrap_or_else(|| ROOT_AGENT_NODE_ID.to_string()),
                        role: "Subagent".to_string(),
                        agent_type: None,
                        title: None,
                        status,
                        summary: None,
                        tool_uses: 0,
                        usage: None,
                        started_at: now,
                        updated_at: now,
                    });
                sub.status = status;
                if let Some(s) = summary {
                    sub.summary = Some(s);
                }
                if let Some(uses) = tool_uses {
                    sub.tool_uses = uses;
                }
                if let Some(ru) = raw_usage {
                    sub.usage = Some(raw_usage_to_token_usage(&ru));
                }
                sub.updated_at = now;
                events.push(DriverEvent::SubagentUpsert(sub.clone()));
            }
            "compact_boundary" => {
                let node_id =
                    extract_node_id(val).unwrap_or_else(|| ROOT_AGENT_NODE_ID.to_string());
                let meta = val.get("compact_metadata");
                let trigger = meta.and_then(|m| m.get("trigger")).and_then(Value::as_str);
                let pre_tokens = meta
                    .and_then(|m| m.get("pre_tokens"))
                    .and_then(Value::as_u64);
                let text = match (trigger, pre_tokens) {
                    (Some(trig), Some(tok)) => {
                        format!("Conversation compacted ({trig}, pre-compact: {tok} tokens)")
                    }
                    (Some(trig), None) => format!("Conversation compacted ({trig})"),
                    (None, Some(tok)) => {
                        format!("Conversation compacted (pre-compact: {tok} tokens)")
                    }
                    (None, None) => "Conversation compacted".to_string(),
                };
                let item_id = self.next_synthetic_id("compact");
                events.push(DriverEvent::ItemUpsert(AgentTimelineItem::Notice {
                    item_id,
                    node_id,
                    level: NoticeLevel::Info,
                    text,
                    created_at: now,
                }));
            }
            _ => {}
        }
    }

    fn handle_result_message(&mut self, val: &Value, events: &mut Vec<DriverEvent>) {
        let parsed: ClaudeResultMessage = serde_json::from_value(val.clone()).unwrap_or_default();
        let now = Utc::now().timestamp();

        if let Some(sid) = parsed
            .session_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            self.external_session_id = Some(sid.to_string());
        }

        if let Some(raw_usage) = &parsed.usage {
            let turn_usage = raw_usage_to_token_usage(raw_usage);
            self.usage.last_turn = turn_usage;
            let mut cumulative = self.base_cumulative_usage;
            cumulative.accumulate(&turn_usage);
            self.usage.cumulative = cumulative;
            self.base_cumulative_usage = cumulative;
            self.turn_message_usage.clear();

            let turn_context = turn_usage
                .input_tokens
                .saturating_add(turn_usage.cached_read_tokens)
                .saturating_add(turn_usage.cached_write_tokens);
            if self.usage.context_used == 0 && turn_context > 0 {
                self.usage.context_used = turn_context;
            }
        } else {
            self.base_cumulative_usage = self.usage.cumulative;
            self.turn_message_usage.clear();
        }

        if let Some(cost) = parsed.total_cost_usd {
            self.usage.cost_usd = Some(cost);
        } else if !parsed.model_usage.is_empty() {
            let summed: f64 = parsed.model_usage.values().filter_map(|m| m.cost_usd).sum();
            if summed > 0.0 {
                self.usage.cost_usd = Some(summed);
            }
        }

        if let Some(max_window) = parsed
            .model_usage
            .values()
            .filter_map(|m| m.context_window)
            .max()
            && max_window > 0
        {
            self.usage.context_window = max_window;
        }

        self.usage.updated_at = now;
        events.push(DriverEvent::UsageUpdated(self.usage.clone()));

        let subtype = parsed.subtype.as_deref().unwrap_or("success");
        let is_error = parsed.is_error.unwrap_or(false) || subtype.starts_with("error");

        let (status, summary) = if is_error {
            let msg = if !parsed.errors.is_empty() {
                parsed.errors.join("; ")
            } else if let Some(res) = non_empty_trimmed(parsed.result.as_deref()) {
                res.to_string()
            } else {
                format!("Turn failed ({subtype})")
            };
            (AgentStatus::Error, Some(truncate_chars(&msg, 160)))
        } else {
            let sum = non_empty_trimmed(parsed.result.as_deref()).map(|s| truncate_chars(s, 120));
            (AgentStatus::Done, sum)
        };

        events.push(DriverEvent::StatusChanged {
            status,
            blocked_kind: None,
            summary,
            title: None,
            external_session_id: self.external_session_id.clone(),
        });
    }

    fn handle_rate_limit_event(&mut self, val: &Value, events: &mut Vec<DriverEvent>) {
        let Some(info_val) = val.get("rate_limit_info") else {
            return;
        };
        let info: ClaudeRateLimitInfo =
            serde_json::from_value(info_val.clone()).unwrap_or_default();
        let now = Utc::now().timestamp();

        if !info.unified_windows.is_empty() {
            for (win_key, win) in &info.unified_windows {
                let (name, window_label) = describe_rate_limit_window(win_key);
                let used = normalize_utilization(win.utilization.unwrap_or(0.0));
                let reset_time = win.resets_at.as_ref().and_then(format_reset_time);
                let detail = win.status.clone().or_else(|| info.status.clone());
                self.quota_buckets.insert(
                    win_key.clone(),
                    QuotaBucket {
                        id: win_key.clone(),
                        group: "Claude".to_string(),
                        name,
                        window: window_label,
                        used_fraction: used,
                        reset_time,
                        detail,
                    },
                );
            }
        } else if let Some(rl_type) = info
            .rate_limit_type
            .as_deref()
            .filter(|s| !s.trim().is_empty())
        {
            let (name, window_label) = describe_rate_limit_window(rl_type);
            let used = normalize_utilization(info.utilization.unwrap_or(0.0));
            let reset_time = info.resets_at.as_ref().and_then(format_reset_time);
            let detail = info.status.clone();
            self.quota_buckets.insert(
                rl_type.to_string(),
                QuotaBucket {
                    id: rl_type.to_string(),
                    group: "Claude".to_string(),
                    name,
                    window: window_label,
                    used_fraction: used,
                    reset_time,
                    detail,
                },
            );
        }

        if let Some(overage) = info
            .overage_status
            .as_deref()
            .filter(|s| !s.trim().is_empty())
        {
            self.quota_credits_summary = Some(match info.overage_disabled_reason.as_deref() {
                Some(reason) if !reason.trim().is_empty() => {
                    format!("Overage: {overage} ({reason})")
                }
                _ => format!("Overage: {overage}"),
            });
        }

        let quota = AgentQuotaState {
            buckets: self.quota_buckets.values().cloned().collect(),
            credits_summary: self.quota_credits_summary.clone(),
            updated_at: now,
        };
        self.quota = Some(quota.clone());
        events.push(DriverEvent::QuotaUpdated(quota));
    }

    fn handle_prompt_suggestion(&mut self, val: &Value, events: &mut Vec<DriverEvent>) {
        let mut suggestions = Vec::new();
        if let Some(arr) = val.get("suggestions").and_then(Value::as_array) {
            for item in arr {
                if let Some(s) = item.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                    suggestions.push(s.to_string());
                }
            }
        }
        if suggestions.is_empty()
            && let Some(single) = val
                .get("suggestion")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
        {
            suggestions.push(single.to_string());
        }
        events.push(DriverEvent::PromptSuggestionsUpdated(suggestions));
    }

    fn record_message_usage(
        &mut self,
        msg_id: &str,
        raw: &ClaudeRawUsage,
        now: i64,
        events: &mut Vec<DriverEvent>,
    ) {
        let tu = raw_usage_to_token_usage(raw);
        let context_used = tu
            .input_tokens
            .saturating_add(tu.cached_read_tokens)
            .saturating_add(tu.cached_write_tokens);
        if context_used > 0 {
            self.usage.context_used = context_used;
        }
        self.usage.last_turn = tu;
        self.turn_message_usage.insert(msg_id.to_string(), tu);
        self.recompute_cumulative_usage(now);
        events.push(DriverEvent::UsageUpdated(self.usage.clone()));
    }

    fn merge_message_delta_usage(
        &mut self,
        msg_id: &str,
        raw: &ClaudeRawUsage,
        now: i64,
        events: &mut Vec<DriverEvent>,
    ) {
        let entry = self
            .turn_message_usage
            .entry(msg_id.to_string())
            .or_default();
        if raw.input_tokens > 0 {
            entry.input_tokens = raw.input_tokens;
        }
        if raw.output_tokens > 0 {
            entry.output_tokens = raw.output_tokens;
        }
        if raw.cache_read_input_tokens > 0 {
            entry.cached_read_tokens = raw.cache_read_input_tokens;
        }
        if raw.cache_creation_input_tokens > 0 {
            entry.cached_write_tokens = raw.cache_creation_input_tokens;
        }
        if raw.reasoning_tokens > 0 {
            entry.reasoning_tokens = raw.reasoning_tokens;
        }
        entry.total_tokens = raw.total_tokens.unwrap_or_else(|| {
            entry
                .input_tokens
                .saturating_add(entry.output_tokens)
                .saturating_add(entry.cached_read_tokens)
                .saturating_add(entry.cached_write_tokens)
        });

        let updated = *entry;
        self.usage.last_turn = updated;
        let ctx = updated
            .input_tokens
            .saturating_add(updated.cached_read_tokens)
            .saturating_add(updated.cached_write_tokens);
        if ctx > 0 {
            self.usage.context_used = ctx;
        }
        self.recompute_cumulative_usage(now);
        events.push(DriverEvent::UsageUpdated(self.usage.clone()));
    }

    fn recompute_cumulative_usage(&mut self, now: i64) {
        let mut total = self.base_cumulative_usage;
        for u in self.turn_message_usage.values() {
            total.accumulate(u);
        }
        self.usage.cumulative = total;
        self.usage.updated_at = now;
    }

    fn resolve_subagent_node_id(&mut self, val: &Value) -> Option<String> {
        let tool_use_id = val
            .get("tool_use_id")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty());
        let task_id = val
            .get("task_id")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty());

        if let Some(tuid) = tool_use_id {
            if let Some(tid) = task_id {
                self.task_id_to_node_id
                    .insert(tid.to_string(), tuid.to_string());
                self.node_id_to_task_id
                    .insert(tuid.to_string(), tid.to_string());
            }
            return Some(tuid.to_string());
        }
        if let Some(tid) = task_id {
            if let Some(mapped) = self.task_id_to_node_id.get(tid) {
                return Some(mapped.clone());
            }
            return Some(tid.to_string());
        }
        None
    }

    fn ensure_stream_msg_id(&mut self, node_id: &str) -> String {
        if let Some(st) = self.stream_states.get(node_id)
            && !st.message_id.is_empty()
        {
            return st.message_id.clone();
        }
        let id = self.next_synthetic_id("msg");
        self.stream_states
            .entry(node_id.to_string())
            .or_default()
            .message_id = id.clone();
        id
    }

    fn next_synthetic_id(&mut self, prefix: &str) -> String {
        self.synthetic_counter = self.synthetic_counter.saturating_add(1);
        format!("claude-{prefix}-{}", self.synthetic_counter)
    }
}

fn extract_node_id(val: &Value) -> Option<String> {
    val.get("parent_tool_use_id")
        .or_else(|| val.get("parentToolUseId"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

fn normalize_permission_mode(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed == "default" {
        "manual".to_string()
    } else {
        trimmed.to_string()
    }
}

fn humanize_effort(level: &str) -> String {
    match level.trim().to_ascii_lowercase().as_str() {
        "low" => "Low".to_string(),
        "medium" => "Medium".to_string(),
        "high" => "High".to_string(),
        "xhigh" => "Extra High".to_string(),
        "max" => "Max".to_string(),
        other => other.to_string(),
    }
}

fn effort_description(level: &str) -> Option<&'static str> {
    match level.trim().to_ascii_lowercase().as_str() {
        "low" => Some("Faster responses with lighter reasoning"),
        "medium" => Some("Balanced speed and reasoning depth"),
        "high" => Some("Deeper reasoning for complex tasks"),
        "xhigh" => Some("Extended reasoning budget"),
        "max" => Some("Maximum reasoning depth"),
        _ => None,
    }
}

fn is_subagent_spawn_tool(name: &str) -> bool {
    matches!(name, "Agent" | "Task")
}

pub fn infer_tool_category(name: &str) -> ToolCategory {
    if name.starts_with("mcp__") {
        return ToolCategory::Mcp;
    }
    match name {
        "Bash" | "Shell" | "KillShell" | "BashOutput" => ToolCategory::Shell,
        "Read" | "NotebookRead" | "LS" => ToolCategory::FileRead,
        "Edit" | "Write" | "MultiEdit" | "NotebookEdit" => ToolCategory::FileEdit,
        "Glob" | "Grep" | "Search" => ToolCategory::Search,
        "WebFetch" | "WebSearch" => ToolCategory::Web,
        "Agent" | "Task" | "TaskOutput" | "TaskStop" => ToolCategory::Subagent,
        "TodoWrite" | "TodoRead" | "EnterPlanMode" | "ExitPlanMode" | "TaskCreate"
        | "TaskUpdate" => ToolCategory::Plan,
        "AskUserQuestion" => ToolCategory::Question,
        _ => ToolCategory::Other,
    }
}

pub fn format_tool_title(name: &str, input: Option<&Value>) -> String {
    let Some(inp) = input else {
        return name.to_string();
    };
    match name {
        "Bash" | "Shell" => {
            if let Some(cmd) = inp.get("command").and_then(Value::as_str) {
                let first_line = cmd.lines().next().unwrap_or("").trim();
                if !first_line.is_empty() {
                    return format!("{name}: {}", truncate_chars(first_line, 64));
                }
            }
            name.to_string()
        }
        "Read" | "Edit" | "Write" | "MultiEdit" | "NotebookEdit" | "NotebookRead" => {
            if let Some(path) = inp
                .get("file_path")
                .or_else(|| inp.get("notebook_path"))
                .or_else(|| inp.get("path"))
                .and_then(Value::as_str)
            {
                return format!("{name} {}", short_path(path));
            }
            name.to_string()
        }
        "Glob" | "Grep" => {
            if let Some(pat) = inp.get("pattern").and_then(Value::as_str) {
                return format!("{name}: {}", truncate_chars(pat, 48));
            }
            name.to_string()
        }
        "Agent" | "Task" => {
            if let Some(desc) = inp
                .get("description")
                .or_else(|| inp.get("subagent_type"))
                .and_then(Value::as_str)
            {
                return format!("Subagent: {}", truncate_chars(desc, 64));
            }
            "Subagent".to_string()
        }
        "WebFetch" => {
            if let Some(url) = inp.get("url").and_then(Value::as_str) {
                return format!("WebFetch {}", truncate_chars(url, 64));
            }
            name.to_string()
        }
        "WebSearch" => {
            if let Some(q) = inp.get("query").and_then(Value::as_str) {
                return format!("WebSearch: {}", truncate_chars(q, 64));
            }
            name.to_string()
        }
        _ => name.to_string(),
    }
}

/// Extracts a structured [`ToolDiff`] for file-editing Claude tools (`Edit`,
/// `Write`, `MultiEdit`, `NotebookEdit`).
pub fn extract_tool_diff(name: &str, input: &Value) -> Option<ToolDiff> {
    match name {
        "Edit" => {
            let path = input
                .get("file_path")
                .or_else(|| input.get("path"))
                .and_then(Value::as_str)?
                .to_string();
            let old_text = input
                .get("old_string")
                .and_then(Value::as_str)
                .map(str::to_string);
            let new_text = input
                .get("new_string")
                .and_then(Value::as_str)
                .map(str::to_string);
            let unified = build_unified_diff(&path, old_text.as_deref(), new_text.as_deref());
            Some(ToolDiff {
                path,
                old_text,
                new_text,
                unified_diff: Some(unified),
            })
        }
        "Write" => {
            let path = input
                .get("file_path")
                .or_else(|| input.get("path"))
                .and_then(Value::as_str)?
                .to_string();
            let new_text = input
                .get("content")
                .and_then(Value::as_str)
                .map(str::to_string);
            let unified = build_unified_diff(&path, None, new_text.as_deref());
            Some(ToolDiff {
                path,
                old_text: None,
                new_text,
                unified_diff: Some(unified),
            })
        }
        "MultiEdit" => {
            let path = input
                .get("file_path")
                .or_else(|| input.get("path"))
                .and_then(Value::as_str)?
                .to_string();
            let edits = input.get("edits").and_then(Value::as_array)?;
            let mut old_parts = Vec::new();
            let mut new_parts = Vec::new();
            let mut unified = format!("--- a/{path}\n+++ b/{path}\n");
            for edit in edits {
                let old_s = edit.get("old_string").and_then(Value::as_str).unwrap_or("");
                let new_s = edit.get("new_string").and_then(Value::as_str).unwrap_or("");
                if !old_s.is_empty() {
                    old_parts.push(old_s);
                }
                if !new_s.is_empty() {
                    new_parts.push(new_s);
                }
                unified.push_str("@@ edit @@\n");
                for line in old_s.lines() {
                    unified.push('-');
                    unified.push_str(line);
                    unified.push('\n');
                }
                for line in new_s.lines() {
                    unified.push('+');
                    unified.push_str(line);
                    unified.push('\n');
                }
            }
            Some(ToolDiff {
                path,
                old_text: (!old_parts.is_empty()).then(|| old_parts.join("\n---\n")),
                new_text: (!new_parts.is_empty()).then(|| new_parts.join("\n---\n")),
                unified_diff: Some(unified),
            })
        }
        "NotebookEdit" => {
            let path = input
                .get("notebook_path")
                .or_else(|| input.get("file_path"))
                .and_then(Value::as_str)?
                .to_string();
            let new_text = input
                .get("new_source")
                .and_then(Value::as_str)
                .map(str::to_string);
            let unified = build_unified_diff(&path, None, new_text.as_deref());
            Some(ToolDiff {
                path,
                old_text: None,
                new_text,
                unified_diff: Some(unified),
            })
        }
        _ => None,
    }
}

fn build_unified_diff(path: &str, old_text: Option<&str>, new_text: Option<&str>) -> String {
    let mut out = format!("--- a/{path}\n+++ b/{path}\n");
    let old_lines: Vec<&str> = old_text.map(|s| s.lines().collect()).unwrap_or_default();
    let new_lines: Vec<&str> = new_text.map(|s| s.lines().collect()).unwrap_or_default();
    out.push_str(&format!(
        "@@ -1,{} +1,{} @@\n",
        old_lines.len(),
        new_lines.len()
    ));
    for line in old_lines {
        out.push('-');
        out.push_str(line);
        out.push('\n');
    }
    for line in new_lines {
        out.push('+');
        out.push_str(line);
        out.push('\n');
    }
    out
}

fn extract_tool_result_text(content: Option<&Value>) -> Option<String> {
    let val = content?;
    match val {
        Value::Null => None,
        Value::String(s) => Some(s.clone()),
        Value::Array(items) => {
            let mut parts = Vec::new();
            for item in items {
                if let Some(s) = item.as_str() {
                    parts.push(s.to_string());
                } else if let Some(t) = item.get("text").and_then(Value::as_str) {
                    parts.push(t.to_string());
                }
            }
            (!parts.is_empty()).then(|| parts.join("\n"))
        }
        other => serde_json::to_string_pretty(other).ok(),
    }
}

fn raw_usage_to_token_usage(raw: &ClaudeRawUsage) -> TokenUsage {
    let total = raw.total_tokens.unwrap_or_else(|| {
        raw.input_tokens
            .saturating_add(raw.output_tokens)
            .saturating_add(raw.cache_read_input_tokens)
            .saturating_add(raw.cache_creation_input_tokens)
    });
    TokenUsage {
        input_tokens: raw.input_tokens,
        output_tokens: raw.output_tokens,
        cached_read_tokens: raw.cache_read_input_tokens,
        cached_write_tokens: raw.cache_creation_input_tokens,
        reasoning_tokens: raw.reasoning_tokens,
        total_tokens: total,
    }
}

fn map_subagent_status(raw: &str) -> SubagentStatus {
    match raw.trim().to_ascii_lowercase().as_str() {
        "running" | "in_progress" | "started" => SubagentStatus::Running,
        "waiting" => SubagentStatus::Waiting,
        "failed" | "error" => SubagentStatus::Failed,
        "stopped" | "cancelled" | "canceled" | "interrupted" => SubagentStatus::Cancelled,
        _ => SubagentStatus::Completed,
    }
}

fn describe_rate_limit_window(key: &str) -> (String, String) {
    match key {
        "five_hour" => ("5-hour window".to_string(), "5h".to_string()),
        "seven_day" => ("7-day window".to_string(), "7d".to_string()),
        "seven_day_opus" => ("7-day Opus".to_string(), "7d".to_string()),
        "seven_day_sonnet" => ("7-day Sonnet".to_string(), "7d".to_string()),
        "overage" => ("Overage".to_string(), "overage".to_string()),
        other => (other.replace('_', " "), other.to_string()),
    }
}

fn normalize_utilization(raw: f64) -> f64 {
    if !raw.is_finite() {
        return 0.0;
    }
    let normalized = if raw > 1.0 { raw / 100.0 } else { raw };
    normalized.clamp(0.0, 1.0)
}

fn format_reset_time(val: &Value) -> Option<String> {
    if let Some(s) = val.as_str() {
        let trimmed = s.trim();
        return (!trimmed.is_empty()).then(|| trimmed.to_string());
    }
    let raw_num = val.as_i64().or_else(|| val.as_f64().map(|f| f as i64))?;
    let secs = if raw_num.abs() >= 1_000_000_000_000 {
        raw_num / 1000
    } else {
        raw_num
    };
    DateTime::<Utc>::from_timestamp(secs, 0).map(|dt| dt.to_rfc3339())
}

fn ensure_object(val: &Value) -> Value {
    if val.is_object() {
        val.clone()
    } else {
        Value::Object(Map::new())
    }
}

fn non_empty_trimmed(s: Option<&str>) -> Option<&str> {
    s.map(str::trim).filter(|t| !t.is_empty())
}

fn short_path(path: &str) -> String {
    let parts: Vec<&str> = path.split('/').filter(|p| !p.is_empty()).collect();
    if parts.len() <= 2 {
        path.to_string()
    } else {
        parts[parts.len() - 2..].join("/")
    }
}

fn truncate_chars(s: &str, max: usize) -> String {
    if s.chars().count() <= max {
        s.to_string()
    } else {
        let mut out: String = s.chars().take(max.saturating_sub(1)).collect();
        out.push('…');
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use nyaterminal_proto::AgentProviderId;

    fn test_cfg() -> DriverLaunchConfig {
        DriverLaunchConfig {
            provider: AgentProviderId::Claude,
            cwd: "/tmp/repo".into(),
            model: None,
            mode: None,
            effort: None,
            resume_external_id: None,
            binary_override: None,
        }
    }

    #[test]
    fn maps_initialize_response_to_session_ready() {
        let mut mapper = ClaudeMapper::new(&test_cfg());
        let init_payload = json!({
            "commands": [
                {"name": "/compact", "description": "Compact context", "argumentHint": "[focus]", "builtin": true},
                {"name": "review", "description": "Review changes"}
            ],
            "models": [
                {
                    "value": "claude-sonnet-4-6",
                    "resolvedModel": "claude-sonnet-4-6",
                    "displayName": "Sonnet 4.6",
                    "description": "Balanced model",
                    "supportsEffort": true,
                    "supportedEffortLevels": ["low", "medium", "high", "max"]
                },
                {
                    "value": "claude-opus-4-6",
                    "resolvedModel": "claude-opus-4-6",
                    "displayName": "Opus 4.6",
                    "description": "Most capable",
                    "supportsEffort": true,
                    "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]
                }
            ],
            "agents": [{"name": "Explore", "description": "Explore codebase"}],
            "current_permission_mode": "acceptEdits"
        });

        let ev = mapper.apply_initialize_response(&init_payload);
        match ev {
            DriverEvent::SessionReady {
                capabilities,
                config_options,
                commands,
                ..
            } => {
                assert!(capabilities.supports_thinking);
                assert!(capabilities.supports_subagents);
                assert!(!capabilities.supports_steer);
                assert!(capabilities.supports_rewind);
                assert!(capabilities.supports_context_breakdown);
                assert!(capabilities.supports_quota);
                assert!(capabilities.supports_images);
                assert!(capabilities.supports_slash_commands);
                assert!(capabilities.supports_session_resume);

                assert_eq!(commands.len(), 2);
                assert_eq!(commands[0].name, "compact");
                assert_eq!(commands[0].argument_hint.as_deref(), Some("[focus]"));

                assert_eq!(config_options.len(), 3);
                assert_eq!(config_options[0].id, "model");
                assert_eq!(config_options[0].current_value, "claude-sonnet-4-6");
                assert_eq!(config_options[0].options.len(), 2);

                assert_eq!(config_options[1].id, "effort");
                assert_eq!(config_options[1].current_value, "high");
                assert_eq!(config_options[1].options.len(), 4);

                assert_eq!(config_options[2].id, "mode");
                assert_eq!(config_options[2].current_value, "acceptEdits");
                assert_eq!(config_options[2].options.len(), 6);
            }
            other => panic!("expected SessionReady, got {other:?}"),
        }

        // Switching to Opus expands supported effort levels to include xhigh.
        let updated = mapper.apply_config_change("model", "claude-opus-4-6");
        let effort = updated.iter().find(|o| o.id == "effort").unwrap();
        assert!(effort.options.iter().any(|c| c.value == "xhigh"));
    }

    #[test]
    fn maps_streaming_thinking_text_and_tool_diff_and_result() {
        let mut mapper = ClaudeMapper::new(&test_cfg());

        // message_start with initial usage
        let out = mapper.handle_stream_message(&json!({
            "type": "stream_event",
            "parent_tool_use_id": null,
            "event": {
                "type": "message_start",
                "message": {
                    "id": "msg_1",
                    "usage": {
                        "input_tokens": 1000,
                        "cache_read_input_tokens": 250,
                        "cache_creation_input_tokens": 50,
                        "output_tokens": 0
                    }
                }
            }
        }));
        assert!(matches!(
            out.events.first(),
            Some(DriverEvent::UsageUpdated(u)) if u.context_used == 1300
        ));

        // Thinking block
        mapper.handle_stream_message(&json!({
            "type": "stream_event",
            "event": {
                "type": "content_block_start",
                "index": 0,
                "content_block": {"type": "thinking", "thinking": ""}
            }
        }));
        let think_out = mapper.handle_stream_message(&json!({
            "type": "stream_event",
            "event": {
                "type": "content_block_delta",
                "index": 0,
                "delta": {"type": "thinking_delta", "thinking": "Inspecting main.rs"}
            }
        }));
        match &think_out.events[0] {
            DriverEvent::MessageAppend {
                item_id,
                node_id,
                kind,
                delta,
                finished,
                ..
            } => {
                assert_eq!(item_id, "msg_1:thinking:0");
                assert_eq!(node_id, ROOT_AGENT_NODE_ID);
                assert_eq!(*kind, AgentBlockKind::Thinking);
                assert_eq!(delta, "Inspecting main.rs");
                assert!(!finished);
            }
            other => panic!("unexpected event: {other:?}"),
        }
        let stop_think = mapper.handle_stream_message(&json!({
            "type": "stream_event",
            "event": {"type": "content_block_stop", "index": 0}
        }));
        assert!(matches!(
            &stop_think.events[0],
            DriverEvent::MessageAppend {
                finished: true,
                kind: AgentBlockKind::Thinking,
                ..
            }
        ));

        // Text block
        mapper.handle_stream_message(&json!({
            "type": "stream_event",
            "event": {
                "type": "content_block_start",
                "index": 1,
                "content_block": {"type": "text", "text": ""}
            }
        }));
        let text_out = mapper.handle_stream_message(&json!({
            "type": "stream_event",
            "event": {
                "type": "content_block_delta",
                "index": 1,
                "delta": {"type": "text_delta", "text": "Editing file now."}
            }
        }));
        assert!(matches!(
            &text_out.events[0],
            DriverEvent::MessageAppend {
                item_id,
                kind: AgentBlockKind::Text,
                delta,
                finished: false,
                ..
            } if item_id == "msg_1:text:1" && delta == "Editing file now."
        ));

        // Edit tool_use streamed via input_json_delta
        mapper.handle_stream_message(&json!({
            "type": "stream_event",
            "event": {
                "type": "content_block_start",
                "index": 2,
                "content_block": {"type": "tool_use", "id": "toolu_edit_1", "name": "Edit", "input": {}}
            }
        }));
        mapper.handle_stream_message(&json!({
            "type": "stream_event",
            "event": {
                "type": "content_block_delta",
                "index": 2,
                "delta": {
                    "type": "input_json_delta",
                    "partial_json": "{\"file_path\":\"/repo/src/main.rs\",\"old_string\":\"old\",\"new_string\":\"new\"}"
                }
            }
        }));
        let tool_stop = mapper.handle_stream_message(&json!({
            "type": "stream_event",
            "event": {"type": "content_block_stop", "index": 2}
        }));
        match &tool_stop.events[0] {
            DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                call_id,
                category,
                diff,
                ..
            }) => {
                assert_eq!(call_id, "toolu_edit_1");
                assert_eq!(*category, ToolCategory::FileEdit);
                let d = diff.as_ref().expect("diff extracted");
                assert_eq!(d.path, "/repo/src/main.rs");
                assert_eq!(d.old_text.as_deref(), Some("old"));
                assert_eq!(d.new_text.as_deref(), Some("new"));
                assert!(d.unified_diff.as_deref().unwrap().contains("-old\n+new"));
            }
            other => panic!("expected tool call upsert, got {other:?}"),
        }

        // user tool_result completes tool call
        let res_out = mapper.handle_stream_message(&json!({
            "type": "user",
            "message": {
                "role": "user",
                "content": [{
                    "type": "tool_result",
                    "tool_use_id": "toolu_edit_1",
                    "content": "Updated /repo/src/main.rs",
                    "is_error": false
                }]
            }
        }));
        match &res_out.events[0] {
            DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                call_id,
                status,
                output,
                diff,
                ..
            }) => {
                assert_eq!(call_id, "toolu_edit_1");
                assert_eq!(*status, ToolCallStatus::Completed);
                assert_eq!(output.as_deref(), Some("Updated /repo/src/main.rs"));
                assert!(diff.is_some());
            }
            other => panic!("expected completed tool call, got {other:?}"),
        }

        // result updates cost, context window, and Done status
        let final_out = mapper.handle_stream_message(&json!({
            "type": "result",
            "subtype": "success",
            "is_error": false,
            "session_id": "sess_abc",
            "result": "All done.",
            "total_cost_usd": 0.015,
            "usage": {
                "input_tokens": 1000,
                "cache_read_input_tokens": 250,
                "cache_creation_input_tokens": 50,
                "output_tokens": 120
            },
            "modelUsage": {
                "claude-sonnet-4-6": {
                    "costUSD": 0.015,
                    "contextWindow": 200000
                }
            }
        }));
        assert!(final_out.request_context_usage);
        match &final_out.events[0] {
            DriverEvent::UsageUpdated(u) => {
                assert_eq!(u.cost_usd, Some(0.015));
                assert_eq!(u.context_window, 200_000);
                assert_eq!(u.cumulative.input_tokens, 1000);
                assert_eq!(u.cumulative.output_tokens, 120);
            }
            other => panic!("expected UsageUpdated, got {other:?}"),
        }
        assert!(matches!(
            &final_out.events[1],
            DriverEvent::StatusChanged {
                status: AgentStatus::Done,
                external_session_id: Some(sid),
                ..
            } if sid == "sess_abc"
        ));
    }

    #[test]
    fn maps_subagent_lifecycle_and_parent_tool_use_id_routing() {
        let mut mapper = ClaudeMapper::new(&test_cfg());

        // Parent assistant invokes Agent tool
        let asst_out = mapper.handle_stream_message(&json!({
            "type": "assistant",
            "parent_tool_use_id": null,
            "message": {
                "id": "msg_parent",
                "content": [{
                    "type": "tool_use",
                    "id": "toolu_sub_1",
                    "name": "Agent",
                    "input": {
                        "description": "Audit protocol crate",
                        "subagent_type": "Explore"
                    }
                }]
            }
        }));
        assert!(matches!(
            &asst_out.events[0],
            DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                category: ToolCategory::Subagent,
                child_node_id: Some(cid),
                ..
            }) if cid == "toolu_sub_1"
        ));

        // task_started binds task_id -> tool_use_id
        let start_out = mapper.handle_stream_message(&json!({
            "type": "system",
            "subtype": "task_started",
            "task_id": "task_99",
            "tool_use_id": "toolu_sub_1",
            "description": "Audit protocol crate",
            "agent_type": "Explore"
        }));
        assert_eq!(mapper.resolve_task_id("toolu_sub_1"), "task_99");
        assert!(matches!(
            &start_out.events[0],
            DriverEvent::SubagentUpsert(s)
                if s.node_id == "toolu_sub_1" && s.status == SubagentStatus::Running
        ));

        // Child stream_event routes to node_id = toolu_sub_1
        let child_delta = mapper.handle_stream_message(&json!({
            "type": "stream_event",
            "parent_tool_use_id": "toolu_sub_1",
            "event": {
                "type": "content_block_delta",
                "index": 0,
                "delta": {"type": "text_delta", "text": "Scanning files..."}
            }
        }));
        assert!(matches!(
            &child_delta.events[0],
            DriverEvent::MessageAppend { node_id, delta, .. }
                if node_id == "toolu_sub_1" && delta == "Scanning files..."
        ));

        // task_progress updates tool_uses & summary by task_id alone
        let prog_out = mapper.handle_stream_message(&json!({
            "type": "system",
            "subtype": "task_progress",
            "task_id": "task_99",
            "summary": "Read 3 files",
            "usage": {
                "input_tokens": 400,
                "output_tokens": 80,
                "tool_uses": 3
            }
        }));
        match &prog_out.events[0] {
            DriverEvent::SubagentUpsert(s) => {
                assert_eq!(s.node_id, "toolu_sub_1");
                assert_eq!(s.tool_uses, 3);
                assert_eq!(s.summary.as_deref(), Some("Read 3 files"));
                assert_eq!(s.usage.unwrap().output_tokens, 80);
            }
            other => panic!("expected SubagentUpsert, got {other:?}"),
        }

        // task_notification marks Completed
        let done_out = mapper.handle_stream_message(&json!({
            "type": "system",
            "subtype": "task_notification",
            "task_id": "task_99",
            "status": "completed",
            "summary": "Audit complete",
            "usage": {"total_tokens": 900, "tool_uses": 4}
        }));
        match &done_out.events[0] {
            DriverEvent::SubagentUpsert(s) => {
                assert_eq!(s.node_id, "toolu_sub_1");
                assert_eq!(s.status, SubagentStatus::Completed);
                assert_eq!(s.summary.as_deref(), Some("Audit complete"));
                assert_eq!(s.tool_uses, 4);
            }
            other => panic!("expected completed subagent, got {other:?}"),
        }
    }

    #[test]
    fn maps_interactions_and_builds_control_responses() {
        let mut mapper = ClaudeMapper::new(&test_cfg());

        // 1. AskUserQuestion
        let q_env = json!({
            "type": "control_request",
            "request_id": "cli_q1",
            "request": {
                "subtype": "can_use_tool",
                "tool_name": "AskUserQuestion",
                "input": {
                    "questions": [{
                        "header": "Database",
                        "question": "Which DB should we use?",
                        "multiSelect": false,
                        "options": [
                            {"label": "SQLite", "description": "Embedded"},
                            {"label": "Postgres", "description": "Client-server"}
                        ]
                    }]
                }
            }
        });
        let (q_inter, q_meta, _) = mapper.handle_can_use_tool("cli_q1", &q_env, &q_env["request"]);
        assert_eq!(q_inter.kind, InteractionKind::Question);
        assert_eq!(q_inter.questions.len(), 1);
        assert_eq!(q_inter.questions[0].options.len(), 2);

        let mut answers = BTreeMap::new();
        answers.insert(q_inter.questions[0].id.clone(), vec!["SQLite".to_string()]);
        let q_resp = ClaudeMapper::build_interaction_control_response(
            &q_meta,
            &InteractionReply {
                request_id: "cli_q1".into(),
                selected_option_id: None,
                answers,
                free_text: None,
                allow: true,
            },
        );
        assert_eq!(q_resp["response"]["response"]["behavior"], "allow");
        assert_eq!(
            q_resp["response"]["response"]["updatedInput"]["answers"]["Which DB should we use?"],
            "SQLite"
        );

        // 2. ExitPlanMode approve & reject
        let p_env = json!({
            "type": "control_request",
            "request_id": "cli_p1",
            "request": {
                "subtype": "can_use_tool",
                "tool_name": "ExitPlanMode",
                "input": {"plan": "1. Refactor\n2. Test"}
            }
        });
        let (p_inter, p_meta, _) = mapper.handle_can_use_tool("cli_p1", &p_env, &p_env["request"]);
        assert_eq!(p_inter.kind, InteractionKind::PlanApproval);
        assert_eq!(p_inter.options.len(), 2);
        let p_deny = ClaudeMapper::build_interaction_control_response(
            &p_meta,
            &InteractionReply {
                request_id: "cli_p1".into(),
                selected_option_id: Some("deny".into()),
                answers: BTreeMap::new(),
                free_text: Some("Also update docs".into()),
                allow: false,
            },
        );
        assert_eq!(p_deny["response"]["response"]["behavior"], "deny");
        assert_eq!(
            p_deny["response"]["response"]["message"],
            "Also update docs"
        );

        // 3. Edit permission with diff + allow_always
        let e_env = json!({
            "type": "control_request",
            "request_id": "cli_e1",
            "request": {
                "subtype": "can_use_tool",
                "tool_name": "Edit",
                "input": {
                    "file_path": "/repo/lib.rs",
                    "old_string": "a",
                    "new_string": "b"
                }
            }
        });
        let (e_inter, e_meta, _) = mapper.handle_can_use_tool("cli_e1", &e_env, &e_env["request"]);
        assert_eq!(e_inter.kind, InteractionKind::Permission);
        assert_eq!(e_inter.options.len(), 3);
        assert_eq!(e_inter.diff.as_ref().unwrap().path, "/repo/lib.rs");

        let e_always = ClaudeMapper::build_interaction_control_response(
            &e_meta,
            &InteractionReply {
                request_id: "cli_e1".into(),
                selected_option_id: Some("allow_always".into()),
                answers: BTreeMap::new(),
                free_text: None,
                allow: true,
            },
        );
        assert_eq!(e_always["response"]["response"]["behavior"], "allow");
        assert!(
            e_always["response"]["response"]["updatedPermissions"]
                .as_array()
                .is_some_and(|a| !a.is_empty())
        );
    }

    #[test]
    fn maps_rate_limit_event_compact_boundary_prompt_suggestion_and_context_usage() {
        let mut mapper = ClaudeMapper::new(&test_cfg());

        // unifiedWindows rate limit
        let rl_out = mapper.handle_stream_message(&json!({
            "type": "rate_limit_event",
            "rate_limit_info": {
                "status": "allowed",
                "overageStatus": "allowed",
                "unifiedWindows": {
                    "five_hour": {"utilization": 0.35, "resetsAt": 1735490000},
                    "seven_day": {"utilization": 0.12, "resetsAt": "2026-12-31T00:00:00Z"}
                }
            }
        }));
        match &rl_out.events[0] {
            DriverEvent::QuotaUpdated(q) => {
                assert_eq!(q.buckets.len(), 2);
                assert_eq!(q.credits_summary.as_deref(), Some("Overage: allowed"));
                let five = q.buckets.iter().find(|b| b.id == "five_hour").unwrap();
                assert!((five.used_fraction - 0.35).abs() < 1e-6);
                assert!(five.reset_time.is_some());
            }
            other => panic!("expected QuotaUpdated, got {other:?}"),
        }

        // compact_boundary -> Notice
        let cmp = mapper.handle_stream_message(&json!({
            "type": "system",
            "subtype": "compact_boundary",
            "compact_metadata": {"trigger": "auto", "pre_tokens": 180000}
        }));
        assert!(matches!(
            &cmp.events[0],
            DriverEvent::ItemUpsert(AgentTimelineItem::Notice {
                level: NoticeLevel::Info,
                text,
                ..
            }) if text.contains("180000")
        ));

        // prompt_suggestion
        let ps = mapper.handle_stream_message(&json!({
            "type": "prompt_suggestion",
            "suggestion": "Run cargo clippy"
        }));
        assert!(matches!(
            &ps.events[0],
            DriverEvent::PromptSuggestionsUpdated(s) if s == &vec!["Run cargo clippy".to_string()]
        ));

        // get_context_usage breakdown
        let cu = mapper
            .apply_context_usage_response(&json!({
                "categories": [
                    {"name": "System prompt", "tokens": 3000},
                    {"name": "Messages", "tokens": 9000}
                ],
                "totalTokens": 12000,
                "maxTokens": 200000
            }))
            .unwrap();
        match cu {
            DriverEvent::UsageUpdated(u) => {
                assert_eq!(u.context_used, 12_000);
                assert_eq!(u.context_window, 200_000);
                assert_eq!(u.breakdown.len(), 2);
            }
            other => panic!("expected UsageUpdated, got {other:?}"),
        }
    }

    #[test]
    fn merges_separate_top_level_rate_limits_and_handles_write_diff_and_error_result() {
        let mut mapper = ClaudeMapper::new(&test_cfg());

        // Separate top-level rate_limit_event frames merge cleanly
        mapper.handle_stream_message(&json!({
            "type": "rate_limit_event",
            "rate_limit_info": {
                "status": "allowed_warning",
                "rateLimitType": "five_hour",
                "utilization": 85.0,
                "resetsAt": 1735490000
            }
        }));
        let second = mapper.handle_stream_message(&json!({
            "type": "rate_limit_event",
            "rate_limit_info": {
                "status": "allowed",
                "rateLimitType": "seven_day",
                "utilization": 0.22,
                "resetsAt": 1736000000,
                "overageStatus": "rejected",
                "overageDisabledReason": "out_of_credits"
            }
        }));
        match &second.events[0] {
            DriverEvent::QuotaUpdated(q) => {
                assert_eq!(q.buckets.len(), 2);
                let five = q.buckets.iter().find(|b| b.id == "five_hour").unwrap();
                assert!((five.used_fraction - 0.85).abs() < 1e-6);
                assert_eq!(
                    q.credits_summary.as_deref(),
                    Some("Overage: rejected (out_of_credits)")
                );
            }
            other => panic!("expected QuotaUpdated, got {other:?}"),
        }

        // Write diff + TodoWrite plan extraction
        let write_out = mapper.handle_stream_message(&json!({
            "type": "assistant",
            "message": {
                "id": "msg_w1",
                "content": [
                    {
                        "type": "tool_use",
                        "id": "toolu_write_1",
                        "name": "Write",
                        "input": {"file_path": "/repo/new.rs", "content": "fn main() {}\n"}
                    },
                    {
                        "type": "tool_use",
                        "id": "toolu_todo_1",
                        "name": "TodoWrite",
                        "input": {
                            "todos": [
                                {"content": "Write tests", "status": "completed", "priority": "high"},
                                {"content": "Run clippy", "status": "in_progress"}
                            ]
                        }
                    }
                ]
            }
        }));
        assert!(write_out.events.iter().any(|ev| matches!(
            ev,
            DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                call_id,
                diff: Some(d),
                ..
            }) if call_id == "toolu_write_1"
                && d.path == "/repo/new.rs"
                && d.new_text.as_deref() == Some("fn main() {}\n")
        )));
        assert!(write_out.events.iter().any(|ev| matches!(
            ev,
            DriverEvent::ItemUpsert(AgentTimelineItem::Plan { entries, .. })
                if entries.len() == 2 && entries[0].content == "Write tests"
        )));

        // Error result transitions status to Error
        let err_res = mapper.handle_stream_message(&json!({
            "type": "result",
            "subtype": "error_max_turns",
            "is_error": true,
            "errors": ["Reached max turns limit"]
        }));
        assert!(err_res.events.iter().any(|ev| matches!(
            ev,
            DriverEvent::StatusChanged {
                status: AgentStatus::Error,
                summary: Some(s),
                ..
            } if s.contains("Reached max turns limit")
        )));
    }
}

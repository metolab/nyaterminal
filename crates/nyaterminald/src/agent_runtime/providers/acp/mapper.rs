//! Pure ACP JSON-RPC <-> canonical [`DriverEvent`] mapping state machine.
//!
//! Keeps all ACP wire parsing deterministic and side-effect-free so it can be
//! thoroughly unit tested against real `agy acp` 1.6.5 payloads.

use crate::agent_runtime::driver::DriverEvent;
use chrono::Utc;
use nyaterminal_proto::{
    AgentBlockKind, AgentCapabilities, AgentConfigCategory, AgentConfigChoice, AgentConfigOption,
    AgentMessageRole, AgentSlashCommand, AgentStatus, AgentTimelineItem, AgentUsageState,
    BlockedKind, InteractionKind, InteractionOption, PendingInteraction, PlanEntry,
    ROOT_AGENT_NODE_ID, SubagentInfo, SubagentStatus, TokenUsage, ToolCallStatus, ToolCategory,
    ToolDiff,
};
use serde_json::Value;
use std::collections::HashMap;

/// Parsed result of `session/new` or `session/load`.
#[derive(Debug, Clone)]
pub struct AcpBootstrap {
    pub session_id: Option<String>,
    pub config_options: Vec<AgentConfigOption>,
    pub commands: Vec<AgentSlashCommand>,
}

/// Wire option returned in `session/request_permission`.
#[derive(Debug, Clone)]
pub struct AcpPermissionOption {
    pub option_id: String,
    pub name: String,
    pub kind: String,
}

/// Parsed server-initiated `session/request_permission` payload.
#[derive(Debug, Clone)]
pub struct ParsedPermissionRequest {
    pub interaction: PendingInteraction,
    pub options: Vec<AcpPermissionOption>,
    pub tool_call_id: Option<String>,
}

#[derive(Debug, Clone)]
struct ActiveStream {
    item_id: String,
    node_id: String,
    role: AgentMessageRole,
    kind: AgentBlockKind,
    raw_message_id: Option<String>,
}

#[derive(Debug, Clone)]
struct ToolCallRecord {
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

impl ToolCallRecord {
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

/// Stateful mapper converting ACP notifications/responses into canonical [`DriverEvent`]s.
pub struct AcpMapper {
    turn_seq: u64,
    block_seq: u64,
    perm_seq: u64,
    active_stream: Option<ActiveStream>,
    tool_calls: HashMap<String, ToolCallRecord>,
    subagents: HashMap<String, SubagentInfo>,
    config_options: Vec<AgentConfigOption>,
    commands: Vec<AgentSlashCommand>,
    usage: AgentUsageState,
    turn_usage_seen_via_update: bool,
    current_status: AgentStatus,
    blocked_kind: Option<BlockedKind>,
    title: Option<String>,
    saw_thinking: bool,
}

impl Default for AcpMapper {
    fn default() -> Self {
        Self::new()
    }
}

impl AcpMapper {
    pub fn new() -> Self {
        Self {
            turn_seq: 0,
            block_seq: 0,
            perm_seq: 0,
            active_stream: None,
            tool_calls: HashMap::new(),
            subagents: HashMap::new(),
            config_options: Vec::new(),
            commands: Vec::new(),
            usage: AgentUsageState::default(),
            turn_usage_seen_via_update: false,
            current_status: AgentStatus::Idle,
            blocked_kind: None,
            title: None,
            saw_thinking: false,
        }
    }

    /// Extracts canonical capabilities from an ACP `initialize` result, merging with `base`.
    pub fn parse_initialize_capabilities(
        result: &Value,
        mut base: AgentCapabilities,
    ) -> AgentCapabilities {
        let Some(agent_caps) = result.get("agentCapabilities") else {
            return base;
        };

        let load_session = agent_caps
            .get("loadSession")
            .or_else(|| agent_caps.get("load_session"))
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let session_caps = agent_caps
            .get("sessionCapabilities")
            .or_else(|| agent_caps.get("session_capabilities"));
        let has_session_resume = session_caps
            .map(|sc| sc.get("resume").is_some() || sc.get("load").is_some())
            .unwrap_or(false);
        if load_session || has_session_resume {
            base.supports_session_resume = true;
        }

        if let Some(prompt_caps) = agent_caps
            .get("promptCapabilities")
            .or_else(|| agent_caps.get("prompt_capabilities"))
            && prompt_caps
                .get("image")
                .and_then(Value::as_bool)
                .unwrap_or(false)
        {
            base.supports_images = true;
        }

        if agent_caps
            .get("_meta")
            .and_then(|m| m.get("antigravity"))
            .is_some()
        {
            base.supports_thinking = true;
            base.supports_slash_commands = true;
        }

        base
    }

    /// Applies `session/new` or `session/load` response metadata.
    pub fn apply_session_bootstrap(
        &mut self,
        result: &Value,
        fallback_session_id: Option<&str>,
    ) -> AcpBootstrap {
        let session_id = result
            .get("sessionId")
            .and_then(Value::as_str)
            .map(str::to_string)
            .or_else(|| fallback_session_id.map(str::to_string));

        let mut opts = Vec::new();
        if let Some(raw_opts) = result.get("configOptions").and_then(Value::as_array) {
            opts = parse_config_options_array(raw_opts);
        }

        // Synthesize Model option from `models` if `configOptions` didn't already carry one.
        if !opts
            .iter()
            .any(|o| o.category == AgentConfigCategory::Model || o.id == "model")
            && let Some(model_opt) = result.get("models").and_then(parse_legacy_models)
        {
            opts.push(model_opt);
        }

        // Synthesize Mode option from `modes` if `configOptions` didn't already carry one.
        if !opts
            .iter()
            .any(|o| o.category == AgentConfigCategory::Mode || o.id == "mode")
            && let Some(mode_opt) = result.get("modes").and_then(parse_legacy_modes)
        {
            opts.push(mode_opt);
        }

        if opts
            .iter()
            .any(|o| o.category == AgentConfigCategory::Effort)
        {
            self.saw_thinking = true;
        }
        if !opts.is_empty() {
            self.config_options = opts.clone();
        }

        AcpBootstrap {
            session_id,
            config_options: self.config_options.clone(),
            commands: self.commands.clone(),
        }
    }

    pub fn begin_turn(&mut self) {
        self.turn_seq = self.turn_seq.saturating_add(1);
        self.turn_usage_seen_via_update = false;
        self.current_status = AgentStatus::Working;
        self.blocked_kind = None;
    }

    pub fn set_waiting_permission(&mut self, waiting: bool, prompt_in_flight: bool) {
        if waiting {
            self.current_status = AgentStatus::Waiting;
            self.blocked_kind = Some(BlockedKind::Permission);
        } else {
            self.blocked_kind = None;
            self.current_status = if prompt_in_flight {
                AgentStatus::Working
            } else {
                AgentStatus::Idle
            };
        }
    }

    pub fn config_options(&self) -> &[AgentConfigOption] {
        &self.config_options
    }

    pub fn commands(&self) -> &[AgentSlashCommand] {
        &self.commands
    }

    pub fn find_config_option_id(&self, category: AgentConfigCategory) -> Option<String> {
        self.config_options
            .iter()
            .find(|o| o.category == category)
            .map(|o| o.id.clone())
    }

    pub fn config_category_for(&self, option_id: &str) -> Option<AgentConfigCategory> {
        self.config_options
            .iter()
            .find(|o| o.id == option_id)
            .map(|o| o.category)
    }

    pub fn current_value_for(&self, option_id: &str) -> Option<&str> {
        self.config_options
            .iter()
            .find(|o| o.id == option_id)
            .map(|o| o.current_value.as_str())
    }

    /// Resolves a desired option value against known choices by matching either the canonical
    /// `value` ID or the human-readable `name` (case-insensitively), preventing restore/override
    /// failures when a display label like `"Gemini Neon"` is passed instead of `"gemini-4-neon"`.
    pub fn resolve_config_option_value(&self, option_id: &str, desired: &str) -> String {
        let trimmed = desired.trim();
        if let Some(opt) = self.config_options.iter().find(|o| o.id == option_id) {
            if let Some(c) = opt.options.iter().find(|c| c.value == trimmed) {
                return c.value.clone();
            }
            if let Some(c) = opt.options.iter().find(|c| {
                c.value.eq_ignore_ascii_case(trimmed) || c.name.eq_ignore_ascii_case(trimmed)
            }) {
                return c.value.clone();
            }
        }
        trimmed.to_string()
    }

    pub fn title(&self) -> Option<String> {
        self.title.clone()
    }

    pub fn saw_thinking(&self) -> bool {
        self.saw_thinking
    }

    /// Marks any currently open streaming message block as finished.
    pub fn finish_active_stream(&mut self) -> Vec<DriverEvent> {
        let Some(stream) = self.active_stream.take() else {
            return Vec::new();
        };
        vec![DriverEvent::MessageAppend {
            item_id: stream.item_id,
            node_id: stream.node_id,
            role: stream.role,
            kind: stream.kind,
            delta: String::new(),
            finished: true,
        }]
    }

    /// Finalizes any still-open tool calls (e.g. `Pending`/`Running`/`WaitingApproval`) when a
    /// turn finishes or is interrupted so UI rows never remain stuck spinning.
    pub fn finalize_open_tool_calls(&mut self, final_status: ToolCallStatus) -> Vec<DriverEvent> {
        let now = Utc::now().timestamp();
        let mut events = Vec::new();
        for rec in self.tool_calls.values_mut() {
            if matches!(
                rec.status,
                ToolCallStatus::Pending | ToolCallStatus::Running | ToolCallStatus::WaitingApproval
            ) {
                rec.status = final_status;
                rec.updated_at = now;
                events.push(DriverEvent::ItemUpsert(rec.to_timeline_item()));
            }
        }
        events
    }

    pub fn current_status(&self) -> AgentStatus {
        self.current_status
    }

    /// Finalizes a completed `session/prompt` response, extracting final usage & status.
    pub fn finish_turn(&mut self, result: &Value) -> Vec<DriverEvent> {
        let stop_reason = result.get("stopReason").and_then(Value::as_str);
        if stop_reason == Some("cancelled") {
            let mut events = Vec::new();
            if let Some(usage_val) = result.get("usage")
                && let Some(turn_usage) = parse_token_usage(usage_val)
            {
                self.usage.last_turn = turn_usage;
                if !self.turn_usage_seen_via_update {
                    self.usage.cumulative.accumulate(&turn_usage);
                    self.turn_usage_seen_via_update = true;
                }
                self.usage.updated_at = Utc::now().timestamp();
                events.push(DriverEvent::UsageUpdated(self.usage.clone()));
            }
            events.extend(self.finish_cancelled_turn());
            return events;
        }

        let mut events = self.finish_active_stream();
        events.extend(self.finalize_open_tool_calls(ToolCallStatus::Completed));

        if let Some(usage_val) = result.get("usage")
            && let Some(turn_usage) = parse_token_usage(usage_val)
        {
            self.usage.last_turn = turn_usage;
            if !self.turn_usage_seen_via_update {
                self.usage.cumulative.accumulate(&turn_usage);
                self.turn_usage_seen_via_update = true;
            }
            self.usage.updated_at = Utc::now().timestamp();
            events.push(DriverEvent::UsageUpdated(self.usage.clone()));
        }

        let summary = match stop_reason {
            Some("max_tokens") => Some("Reached token limit".to_string()),
            Some("max_turn_requests") => Some("Reached turn request limit".to_string()),
            Some("refusal") => Some("Request declined".to_string()),
            _ => None,
        };

        self.current_status = AgentStatus::Done;
        self.blocked_kind = None;
        events.push(DriverEvent::StatusChanged {
            status: AgentStatus::Done,
            blocked_kind: None,
            summary,
            title: None,
            external_session_id: None,
        });
        events
    }

    /// Finalizes a cancelled/interrupted turn cleanly without raising a fatal session error.
    pub fn finish_cancelled_turn(&mut self) -> Vec<DriverEvent> {
        let mut events = self.finish_active_stream();
        events.extend(self.finalize_open_tool_calls(ToolCallStatus::Cancelled));
        let now = Utc::now().timestamp();
        self.current_status = AgentStatus::Done;
        self.blocked_kind = None;
        events.push(DriverEvent::ItemUpsert(AgentTimelineItem::Notice {
            item_id: format!("interrupt-turn-{}", self.turn_seq),
            node_id: ROOT_AGENT_NODE_ID.to_string(),
            level: nyaterminal_proto::NoticeLevel::Info,
            text: "Turn interrupted".to_string(),
            created_at: now,
        }));
        events.push(DriverEvent::StatusChanged {
            status: AgentStatus::Done,
            blocked_kind: None,
            summary: Some("Turn cancelled".to_string()),
            title: None,
            external_session_id: None,
        });
        events
    }

    /// Maps an ACP `session/update` notification `params` object to canonical [`DriverEvent`]s.
    /// When `suppress_user_echo` is true (during live turns), `user_message_chunk` echoes are
    /// ignored because the canonical user prompt was already recorded upon dispatch.
    pub fn map_session_update(&mut self, params: &Value) -> Vec<DriverEvent> {
        self.map_session_update_ex(params, false)
    }

    pub fn map_session_update_ex(
        &mut self,
        params: &Value,
        suppress_user_echo: bool,
    ) -> Vec<DriverEvent> {
        let update = params.get("update").unwrap_or(params);
        let Some(kind) = update.get("sessionUpdate").and_then(Value::as_str) else {
            return Vec::new();
        };

        match kind {
            "agent_message_chunk" => {
                self.map_message_chunk(update, AgentMessageRole::Assistant, AgentBlockKind::Text)
            }
            "agent_thought_chunk" => {
                self.saw_thinking = true;
                self.map_message_chunk(
                    update,
                    AgentMessageRole::Assistant,
                    AgentBlockKind::Thinking,
                )
            }
            "user_message_chunk" => {
                if suppress_user_echo {
                    Vec::new()
                } else {
                    self.map_message_chunk(update, AgentMessageRole::User, AgentBlockKind::Text)
                }
            }
            "tool_call" => self.map_tool_call(update, false),
            "tool_call_update" => self.map_tool_call(update, true),
            "plan" => self.map_plan(update),
            "usage_update" => self.map_usage_update(update),
            "config_option_update" => self.map_config_option_update(update),
            "current_mode_update" => self.map_current_mode_update(update),
            "available_commands_update" => self.map_available_commands_update(update),
            "session_info_update" => self.map_session_info_update(update),
            "subagent_update" => self.map_subagent_update(update),
            _ => Vec::new(),
        }
    }

    /// Parses an ACP `session/request_permission` server request.
    ///
    /// Returns both the parsed interaction and an optional `ItemUpsert` marking
    /// the associated tool call as `WaitingApproval` if already known.
    pub fn parse_permission_request(
        &mut self,
        params: &Value,
    ) -> (ParsedPermissionRequest, Option<DriverEvent>) {
        self.perm_seq = self.perm_seq.saturating_add(1);
        let now = Utc::now().timestamp();

        let tool_call = params.get("toolCall");
        let tool_call_id = tool_call
            .and_then(|tc| tc.get("toolCallId").or_else(|| tc.get("id")))
            .and_then(Value::as_str)
            .map(str::to_string);

        let request_id = match &tool_call_id {
            Some(tcid) => format!("acp-perm-{}-{tcid}", self.perm_seq),
            None => format!("acp-perm-{}", self.perm_seq),
        };

        let cached = tool_call_id
            .as_ref()
            .and_then(|id| self.tool_calls.get(id))
            .cloned();

        let title = tool_call
            .and_then(|tc| tc.get("title"))
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .map(str::to_string)
            .or_else(|| cached.as_ref().map(|c| c.title.clone()))
            .unwrap_or_else(|| "Permission requested".to_string());

        let tool_name = tool_call
            .and_then(|tc| tc.get("name").or_else(|| tc.get("kind")))
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .map(str::to_string)
            .or_else(|| cached.as_ref().map(|c| c.name.clone()));

        let tool_input_json = tool_call
            .and_then(|tc| tc.get("rawInput").or_else(|| tc.get("args")))
            .and_then(stringify_json_input)
            .or_else(|| cached.as_ref().and_then(|c| c.input_json.clone()));

        let (_, diff_from_req) = tool_call
            .and_then(|tc| tc.get("content"))
            .map(extract_tool_content)
            .unwrap_or((None, None));
        let diff = diff_from_req.or_else(|| cached.as_ref().and_then(|c| c.diff.clone()));

        let detail = tool_call
            .and_then(|tc| tc.get("description"))
            .and_then(Value::as_str)
            .map(str::to_string)
            .or_else(|| {
                tool_call
                    .and_then(|tc| tc.get("locations"))
                    .and_then(Value::as_array)
                    .and_then(|locs| {
                        let paths: Vec<&str> = locs
                            .iter()
                            .filter_map(|l| l.get("path").and_then(Value::as_str))
                            .collect();
                        if paths.is_empty() {
                            None
                        } else {
                            Some(paths.join(", "))
                        }
                    })
            });

        let mut raw_options = Vec::new();
        let mut interaction_options = Vec::new();
        if let Some(opts) = params.get("options").and_then(Value::as_array) {
            for opt in opts {
                let Some(opt_id) = opt.get("optionId").and_then(Value::as_str) else {
                    continue;
                };
                let label = opt
                    .get("name")
                    .and_then(Value::as_str)
                    .unwrap_or(opt_id)
                    .to_string();
                let kind = opt
                    .get("kind")
                    .and_then(Value::as_str)
                    .unwrap_or("default")
                    .to_string();
                let description = opt
                    .get("description")
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty())
                    .map(str::to_string);
                let style = match kind.as_str() {
                    "allow_once" => Some("allow".to_string()),
                    "allow_always" => Some("allow_always".to_string()),
                    "reject_once" | "reject_always" => Some("deny".to_string()),
                    _ => Some("default".to_string()),
                };
                raw_options.push(AcpPermissionOption {
                    option_id: opt_id.to_string(),
                    name: label.clone(),
                    kind,
                });
                interaction_options.push(InteractionOption {
                    id: opt_id.to_string(),
                    label,
                    description,
                    style,
                });
            }
        }

        let node_id = cached
            .as_ref()
            .map(|c| c.node_id.clone())
            .unwrap_or_else(|| ROOT_AGENT_NODE_ID.to_string());

        let updated_tool_ev = if let Some(ref tcid) = tool_call_id
            && let Some(rec) = self.tool_calls.get_mut(tcid)
        {
            rec.status = ToolCallStatus::WaitingApproval;
            rec.updated_at = now;
            if rec.diff.is_none() && diff.is_some() {
                rec.diff = diff.clone();
            }
            Some(DriverEvent::ItemUpsert(rec.to_timeline_item()))
        } else {
            None
        };

        let interaction = PendingInteraction {
            request_id,
            node_id,
            kind: InteractionKind::Permission,
            title,
            detail,
            tool_name,
            tool_input_json,
            diff,
            options: interaction_options,
            questions: Vec::new(),
            created_at: now,
        };

        (
            ParsedPermissionRequest {
                interaction,
                options: raw_options,
                tool_call_id,
            },
            updated_tool_ev,
        )
    }

    /// Applies a `session/set_config_option` (or fallback `set_model`/`set_mode`) response.
    pub fn apply_config_response(
        &mut self,
        option_id: &str,
        value: &str,
        response: &Value,
    ) -> DriverEvent {
        if let Some(raw_opts) = response.get("configOptions").and_then(Value::as_array) {
            let parsed = parse_config_options_array(raw_opts);
            if !parsed.is_empty() {
                self.config_options = parsed;
                return DriverEvent::ConfigOptionsUpdated(self.config_options.clone());
            }
        }

        let mut updated = false;
        for opt in &mut self.config_options {
            if opt.id == option_id {
                opt.current_value = value.to_string();
                updated = true;
                break;
            }
        }
        if !updated {
            let category = category_from_str(None, option_id);
            self.config_options.push(AgentConfigOption {
                id: option_id.to_string(),
                name: option_id.to_string(),
                category,
                current_value: value.to_string(),
                options: vec![AgentConfigChoice {
                    value: value.to_string(),
                    name: value.to_string(),
                    description: None,
                }],
            });
        }
        DriverEvent::ConfigOptionsUpdated(self.config_options.clone())
    }

    fn map_message_chunk(
        &mut self,
        update: &Value,
        role: AgentMessageRole,
        kind: AgentBlockKind,
    ) -> Vec<DriverEvent> {
        let delta = extract_chunk_text(update);
        if delta.is_empty() {
            return Vec::new();
        }

        let node_id = extract_node_id(update);
        let raw_msg_id = update
            .get("messageId")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_string);

        let mut events = Vec::new();
        let reuse_active = match &self.active_stream {
            Some(active) => {
                active.node_id == node_id
                    && active.role == role
                    && active.kind == kind
                    && active.raw_message_id == raw_msg_id
            }
            None => false,
        };

        let item_id = if reuse_active {
            self.active_stream
                .as_ref()
                .map(|s| s.item_id.clone())
                .unwrap_or_default()
        } else {
            events.extend(self.finish_active_stream());
            self.block_seq = self.block_seq.saturating_add(1);
            let kind_suffix = match (role, kind) {
                (AgentMessageRole::User, _) => "user",
                (_, AgentBlockKind::Thinking) => "thought",
                (_, AgentBlockKind::Text) => "text",
            };
            let id = match &raw_msg_id {
                Some(mid) => format!("{mid}:{kind_suffix}"),
                None => format!(
                    "turn-{}-{kind_suffix}-{}",
                    self.turn_seq.max(1),
                    self.block_seq
                ),
            };
            self.active_stream = Some(ActiveStream {
                item_id: id.clone(),
                node_id: node_id.clone(),
                role,
                kind,
                raw_message_id: raw_msg_id,
            });
            id
        };

        events.push(DriverEvent::MessageAppend {
            item_id,
            node_id,
            role,
            kind,
            delta,
            finished: false,
        });
        events
    }

    fn map_tool_call(&mut self, update: &Value, is_update: bool) -> Vec<DriverEvent> {
        let mut events = Vec::new();
        if !is_update {
            events.extend(self.finish_active_stream());
        }

        let now = Utc::now().timestamp();
        let call_id = update
            .get("toolCallId")
            .or_else(|| update.get("id"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| {
                self.block_seq = self.block_seq.saturating_add(1);
                format!("tool-{}-{}", self.turn_seq.max(1), self.block_seq)
            });

        let raw_name = update
            .get("name")
            .or_else(|| {
                update
                    .get("_meta")
                    .and_then(|m| m.get("toolName").or_else(|| m.get("name")))
            })
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .map(str::to_string);
        let raw_title = update
            .get("title")
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .map(str::to_string);
        let raw_kind = update.get("kind").and_then(Value::as_str);
        let parsed_status = update
            .get("status")
            .and_then(Value::as_str)
            .map(parse_tool_status);
        let parsed_input = update
            .get("rawInput")
            .or_else(|| update.get("args"))
            .and_then(stringify_json_input);
        let parsed_raw_output = update.get("rawOutput").and_then(extract_raw_output);
        let (content_text, content_diff) = update
            .get("content")
            .map(extract_tool_content)
            .unwrap_or((None, None));
        let child_node_id = update
            .get("childNodeId")
            .or_else(|| update.get("subagentId"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_string);

        let combined_output = match (content_text, parsed_raw_output) {
            (Some(c), _) if !c.is_empty() => Some(c),
            (_, Some(r)) if !r.is_empty() => Some(r),
            _ => None,
        };

        let record = if let Some(existing) = self.tool_calls.get_mut(&call_id) {
            if let Some(n) = raw_name {
                existing.name = n;
            }
            if let Some(t) = raw_title {
                existing.title = t;
            }
            if raw_kind.is_some() {
                existing.category = infer_tool_category(raw_kind, &existing.name);
            } else if existing.category == ToolCategory::Other {
                existing.category = infer_tool_category(None, &existing.name);
            }
            if let Some(st) = parsed_status {
                existing.status = st;
            }
            if let Some(inp) = parsed_input {
                existing.input_json = Some(inp);
            }
            if let Some(out) = combined_output {
                existing.output = Some(out);
            }
            if let Some(d) = content_diff {
                existing.diff = Some(d);
            }
            if let Some(cid) = child_node_id {
                existing.child_node_id = Some(cid);
            }
            existing.updated_at = now;
            existing.clone()
        } else {
            let name = raw_name
                .clone()
                .or_else(|| raw_title.clone())
                .or_else(|| raw_kind.map(str::to_string))
                .unwrap_or_else(|| "tool".to_string());
            let title = raw_title.unwrap_or_else(|| name.clone());
            let category = infer_tool_category(raw_kind, &name);
            let status = parsed_status.unwrap_or(if is_update {
                ToolCallStatus::Running
            } else {
                ToolCallStatus::Pending
            });
            let rec = ToolCallRecord {
                call_id: call_id.clone(),
                node_id: extract_node_id(update),
                name,
                title,
                category,
                status,
                input_json: parsed_input,
                output: combined_output,
                diff: content_diff,
                child_node_id,
                started_at: now,
                updated_at: now,
            };
            self.tool_calls.insert(call_id, rec.clone());
            rec
        };

        events.push(DriverEvent::ItemUpsert(record.to_timeline_item()));
        events
    }

    fn map_plan(&mut self, update: &Value) -> Vec<DriverEvent> {
        let Some(raw_entries) = update.get("entries").and_then(Value::as_array) else {
            return Vec::new();
        };
        let entries: Vec<PlanEntry> = raw_entries
            .iter()
            .filter_map(|e| {
                let content = e.get("content").and_then(Value::as_str)?.to_string();
                let status = e
                    .get("status")
                    .and_then(Value::as_str)
                    .unwrap_or("pending")
                    .to_string();
                let priority = e
                    .get("priority")
                    .and_then(Value::as_str)
                    .map(str::to_string);
                Some(PlanEntry {
                    content,
                    status,
                    priority,
                })
            })
            .collect();

        let item_id = update
            .get("planId")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| format!("plan-turn-{}", self.turn_seq.max(1)));

        vec![DriverEvent::ItemUpsert(AgentTimelineItem::Plan {
            item_id,
            node_id: extract_node_id(update),
            entries,
            updated_at: Utc::now().timestamp(),
        })]
    }

    fn map_usage_update(&mut self, update: &Value) -> Vec<DriverEvent> {
        if let Some(used) = update.get("used").and_then(Value::as_u64) {
            self.usage.context_used = used;
        }
        if let Some(size) = update.get("size").and_then(Value::as_u64)
            && size > 0
        {
            self.usage.context_window = size;
        }
        if let Some(cost_amount) = update
            .get("cost")
            .and_then(|c| c.get("amount"))
            .and_then(Value::as_f64)
        {
            self.usage.cost_usd = Some(cost_amount);
        }

        let turn_usage_val = update
            .get("_meta")
            .and_then(|m| m.get("antigravity"))
            .and_then(|a| a.get("turnUsage"))
            .or_else(|| update.get("turnUsage"))
            .or_else(|| update.get("usage"));

        if let Some(tu_val) = turn_usage_val
            && let Some(turn_usage) = parse_token_usage(tu_val)
        {
            self.usage.last_turn = turn_usage;
            self.usage.cumulative.accumulate(&turn_usage);
            self.turn_usage_seen_via_update = true;
        }

        self.usage.updated_at = Utc::now().timestamp();
        vec![DriverEvent::UsageUpdated(self.usage.clone())]
    }

    fn map_config_option_update(&mut self, update: &Value) -> Vec<DriverEvent> {
        let Some(raw_opts) = update.get("configOptions").and_then(Value::as_array) else {
            return Vec::new();
        };
        let parsed = parse_config_options_array(raw_opts);
        if parsed
            .iter()
            .any(|o| o.category == AgentConfigCategory::Effort)
        {
            self.saw_thinking = true;
        }
        self.config_options = parsed;
        vec![DriverEvent::ConfigOptionsUpdated(
            self.config_options.clone(),
        )]
    }

    fn map_current_mode_update(&mut self, update: &Value) -> Vec<DriverEvent> {
        let Some(mode_id) = update
            .get("currentModeId")
            .or_else(|| update.get("modeId"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        else {
            return Vec::new();
        };

        let mut found = false;
        for opt in &mut self.config_options {
            if opt.category == AgentConfigCategory::Mode || opt.id == "mode" {
                opt.current_value = mode_id.to_string();
                found = true;
                break;
            }
        }
        if !found {
            self.config_options.push(AgentConfigOption {
                id: "mode".to_string(),
                name: "Mode".to_string(),
                category: AgentConfigCategory::Mode,
                current_value: mode_id.to_string(),
                options: vec![AgentConfigChoice {
                    value: mode_id.to_string(),
                    name: mode_id.to_string(),
                    description: None,
                }],
            });
        }
        vec![DriverEvent::ConfigOptionsUpdated(
            self.config_options.clone(),
        )]
    }

    fn map_available_commands_update(&mut self, update: &Value) -> Vec<DriverEvent> {
        let Some(raw_cmds) = update.get("availableCommands").and_then(Value::as_array) else {
            return Vec::new();
        };
        let commands: Vec<AgentSlashCommand> = raw_cmds
            .iter()
            .filter_map(|c| {
                let name = c.get("name").and_then(Value::as_str)?.trim().to_string();
                if name.is_empty() {
                    return None;
                }
                let description = c
                    .get("description")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                let argument_hint = c
                    .get("input")
                    .and_then(|inp| inp.get("hint"))
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty())
                    .map(str::to_string);
                Some(AgentSlashCommand {
                    name,
                    description,
                    argument_hint,
                })
            })
            .collect();

        self.commands = commands.clone();
        vec![DriverEvent::CommandsUpdated(commands)]
    }

    fn map_session_info_update(&mut self, update: &Value) -> Vec<DriverEvent> {
        let Some(title) = update
            .get("title")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
        else {
            return Vec::new();
        };
        self.title = Some(title.clone());
        vec![DriverEvent::StatusChanged {
            status: self.current_status,
            blocked_kind: self.blocked_kind,
            summary: None,
            title: Some(title),
            external_session_id: None,
        }]
    }

    fn map_subagent_update(&mut self, update: &Value) -> Vec<DriverEvent> {
        let Some(node_id) = update
            .get("subagentId")
            .or_else(|| update.get("nodeId"))
            .or_else(|| update.get("id"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
        else {
            return Vec::new();
        };

        let now = Utc::now().timestamp();
        let parent_node_id = update
            .get("parentNodeId")
            .or_else(|| update.get("parentId"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let role = update
            .get("role")
            .or_else(|| update.get("name"))
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .map(str::to_string);
        let agent_type = update
            .get("agentType")
            .or_else(|| update.get("type"))
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .map(str::to_string);
        let title = update
            .get("title")
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .map(str::to_string);
        let summary = update
            .get("summary")
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .map(str::to_string);
        let status = update
            .get("status")
            .and_then(Value::as_str)
            .map(parse_subagent_status);
        let tool_uses = update
            .get("toolUses")
            .or_else(|| update.get("tool_uses"))
            .and_then(Value::as_u64)
            .map(|n| n as u32);
        let usage = update.get("usage").and_then(parse_token_usage);

        let info = if let Some(existing) = self.subagents.get_mut(&node_id) {
            if let Some(p) = parent_node_id {
                existing.parent_node_id = p;
            }
            if let Some(r) = role {
                existing.role = r;
            }
            if let Some(t) = agent_type {
                existing.agent_type = Some(t);
            }
            if let Some(t) = title {
                existing.title = Some(t);
            }
            if let Some(s) = summary {
                existing.summary = Some(s);
            }
            if let Some(st) = status {
                existing.status = st;
            }
            if let Some(tu) = tool_uses {
                existing.tool_uses = tu;
            }
            if let Some(u) = usage {
                existing.usage = Some(u);
            }
            existing.updated_at = now;
            existing.clone()
        } else {
            let sub = SubagentInfo {
                node_id: node_id.clone(),
                parent_node_id: parent_node_id.unwrap_or_else(|| ROOT_AGENT_NODE_ID.to_string()),
                role: role.unwrap_or_else(|| "Subagent".to_string()),
                agent_type,
                title,
                status: status.unwrap_or(SubagentStatus::Running),
                summary,
                tool_uses: tool_uses.unwrap_or(0),
                usage,
                started_at: now,
                updated_at: now,
            };
            self.subagents.insert(node_id, sub.clone());
            sub
        };

        vec![DriverEvent::SubagentUpsert(info)]
    }
}

/// Shared tool categorization heuristic used by both ACP and AGY transcript enrichment.
pub(crate) fn infer_tool_category(kind: Option<&str>, name: &str) -> ToolCategory {
    if let Some(k) = kind {
        match k.trim().to_ascii_lowercase().as_str() {
            "read" => return ToolCategory::FileRead,
            "edit" | "write" | "delete" | "move" => return ToolCategory::FileEdit,
            "execute" | "shell" | "bash" | "command" | "terminal" => return ToolCategory::Shell,
            "search" | "grep" | "glob" | "find" => return ToolCategory::Search,
            "fetch" | "web" | "browser" => return ToolCategory::Web,
            "think" | "plan" | "todo" => return ToolCategory::Plan,
            "subagent" | "task" | "agent" => return ToolCategory::Subagent,
            "mcp" => return ToolCategory::Mcp,
            "ask" | "question" => return ToolCategory::Question,
            _ => {}
        }
    }

    let lower = name.trim().to_ascii_lowercase();
    if lower.starts_with("mcp_") || lower.contains("__") {
        return ToolCategory::Mcp;
    }
    if matches!(
        lower.as_str(),
        "run_command" | "bash" | "shell" | "exec_command" | "command_status" | "send_command_input"
    ) || lower.contains("terminal")
    {
        return ToolCategory::Shell;
    }
    if matches!(
        lower.as_str(),
        "read_file" | "view_file" | "view_file_outline" | "view_code_item" | "list_dir"
    ) || lower.starts_with("read_")
    {
        return ToolCategory::FileRead;
    }
    if matches!(
        lower.as_str(),
        "edit_file"
            | "write_file"
            | "write_to_file"
            | "replace_file_content"
            | "multi_replace_file_content"
            | "apply_patch"
    ) || lower.starts_with("edit_")
        || lower.starts_with("write_")
    {
        return ToolCategory::FileEdit;
    }
    if matches!(
        lower.as_str(),
        "grep_search" | "find_by_name" | "glob" | "grep" | "ripgrep" | "codebase_search"
    ) || lower.contains("search_code")
    {
        return ToolCategory::Search;
    }
    if matches!(
        lower.as_str(),
        "search_web" | "web_search" | "web_fetch" | "read_url_content" | "fetch_url"
    ) || lower.starts_with("web_")
        || lower.contains("browser")
    {
        return ToolCategory::Web;
    }
    if matches!(
        lower.as_str(),
        "invoke_subagent"
            | "define_subagent"
            | "manage_subagents"
            | "send_message"
            | "task"
            | "swarm"
    ) || lower.contains("subagent")
    {
        return ToolCategory::Subagent;
    }
    if lower.contains("plan") || lower.contains("todo") {
        return ToolCategory::Plan;
    }
    if lower.contains("question") || lower.starts_with("ask_") {
        return ToolCategory::Question;
    }
    ToolCategory::Other
}

fn parse_config_options_array(raw_opts: &[Value]) -> Vec<AgentConfigOption> {
    let mut out = Vec::with_capacity(raw_opts.len());
    for opt in raw_opts {
        let Some(id) = opt.get("id").and_then(Value::as_str) else {
            continue;
        };
        let name = opt
            .get("name")
            .and_then(Value::as_str)
            .unwrap_or(id)
            .to_string();
        let category = category_from_str(opt.get("category").and_then(Value::as_str), id);
        let current_value = opt
            .get("currentValue")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();

        let mut choices = Vec::new();
        if let Some(arr) = opt.get("options").and_then(Value::as_array) {
            collect_config_choices(arr, &mut choices);
        }

        out.push(AgentConfigOption {
            id: id.to_string(),
            name,
            category,
            current_value,
            options: choices,
        });
    }
    out
}

fn collect_config_choices(arr: &[Value], out: &mut Vec<AgentConfigChoice>) {
    for item in arr {
        // ACP allows grouped select options (`{group, name, options: [...]}`) as well as flat options.
        if let Some(nested) = item.get("options").and_then(Value::as_array) {
            collect_config_choices(nested, out);
            continue;
        }
        let Some(value) = item.get("value").and_then(Value::as_str) else {
            continue;
        };
        let name = item
            .get("name")
            .and_then(Value::as_str)
            .unwrap_or(value)
            .to_string();
        let description = item
            .get("description")
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .map(str::to_string);
        out.push(AgentConfigChoice {
            value: value.to_string(),
            name,
            description,
        });
    }
}

fn parse_legacy_models(models_val: &Value) -> Option<AgentConfigOption> {
    let current = models_val
        .get("currentModelId")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let arr = models_val
        .get("availableModels")
        .and_then(Value::as_array)?;
    let options: Vec<AgentConfigChoice> = arr
        .iter()
        .filter_map(|m| {
            let value = m.get("modelId").and_then(Value::as_str)?.to_string();
            let name = m
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or(&value)
                .to_string();
            let description = m
                .get("description")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
                .map(str::to_string);
            Some(AgentConfigChoice {
                value,
                name,
                description,
            })
        })
        .collect();
    if options.is_empty() && current.is_empty() {
        return None;
    }
    Some(AgentConfigOption {
        id: "model".to_string(),
        name: "Model".to_string(),
        category: AgentConfigCategory::Model,
        current_value: current,
        options,
    })
}

fn parse_legacy_modes(modes_val: &Value) -> Option<AgentConfigOption> {
    let current = modes_val
        .get("currentModeId")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let arr = modes_val.get("availableModes").and_then(Value::as_array)?;
    let options: Vec<AgentConfigChoice> = arr
        .iter()
        .filter_map(|m| {
            let value = m.get("id").and_then(Value::as_str)?.to_string();
            let name = m
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or(&value)
                .to_string();
            let description = m
                .get("description")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
                .map(str::to_string);
            Some(AgentConfigChoice {
                value,
                name,
                description,
            })
        })
        .collect();
    if options.is_empty() && current.is_empty() {
        return None;
    }
    Some(AgentConfigOption {
        id: "mode".to_string(),
        name: "Mode".to_string(),
        category: AgentConfigCategory::Mode,
        current_value: current,
        options,
    })
}

fn category_from_str(category: Option<&str>, id: &str) -> AgentConfigCategory {
    let key = category
        .filter(|s| !s.trim().is_empty())
        .unwrap_or(id)
        .trim()
        .to_ascii_lowercase();
    match key.as_str() {
        "model" => AgentConfigCategory::Model,
        "mode" => AgentConfigCategory::Mode,
        "thought_level" | "effort" | "reasoning_effort" | "thinking" | "thinking_level" => {
            AgentConfigCategory::Effort
        }
        _ => AgentConfigCategory::Other,
    }
}

fn extract_node_id(update: &Value) -> String {
    update
        .get("nodeId")
        .or_else(|| update.get("subagentId"))
        .or_else(|| update.get("_meta").and_then(|m| m.get("subagentId")))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| ROOT_AGENT_NODE_ID.to_string())
}

fn extract_chunk_text(update: &Value) -> String {
    if let Some(content) = update.get("content") {
        if let Some(text) = content.get("text").and_then(Value::as_str) {
            return text.to_string();
        }
        if let Some(text) = content.as_str() {
            return text.to_string();
        }
        if let Some(arr) = content.as_array() {
            let mut buf = String::new();
            for item in arr {
                if let Some(t) = item.get("text").and_then(Value::as_str) {
                    buf.push_str(t);
                }
            }
            return buf;
        }
    }
    update
        .get("text")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string()
}

fn parse_tool_status(s: &str) -> ToolCallStatus {
    match s.trim().to_ascii_lowercase().as_str() {
        "pending" => ToolCallStatus::Pending,
        "in_progress" | "running" => ToolCallStatus::Running,
        "waiting_approval" | "waiting" => ToolCallStatus::WaitingApproval,
        "completed" | "done" | "succeeded" => ToolCallStatus::Completed,
        "failed" | "error" => ToolCallStatus::Failed,
        "cancelled" | "canceled" => ToolCallStatus::Cancelled,
        _ => ToolCallStatus::Running,
    }
}

fn parse_subagent_status(s: &str) -> SubagentStatus {
    match s.trim().to_ascii_lowercase().as_str() {
        "running" | "in_progress" | "working" => SubagentStatus::Running,
        "waiting" | "idle" => SubagentStatus::Waiting,
        "completed" | "done" | "succeeded" => SubagentStatus::Completed,
        "failed" | "error" => SubagentStatus::Failed,
        "cancelled" | "canceled" => SubagentStatus::Cancelled,
        _ => SubagentStatus::Running,
    }
}

fn stringify_json_input(val: &Value) -> Option<String> {
    if val.is_null() {
        return None;
    }
    if let Some(s) = val.as_str() {
        if s.is_empty() {
            return None;
        }
        return Some(s.to_string());
    }
    serde_json::to_string(val).ok()
}

fn extract_raw_output(val: &Value) -> Option<String> {
    if val.is_null() {
        return None;
    }
    if let Some(s) = val.as_str() {
        return if s.is_empty() {
            None
        } else {
            Some(s.to_string())
        };
    }
    for key in ["text", "output", "stdout", "content", "message"] {
        if let Some(s) = val.get(key).and_then(Value::as_str)
            && !s.is_empty()
        {
            return Some(s.to_string());
        }
    }
    serde_json::to_string(val).ok()
}

fn extract_tool_content(content: &Value) -> (Option<String>, Option<ToolDiff>) {
    let Some(items) = content.as_array() else {
        return (None, None);
    };

    let mut text_parts: Vec<String> = Vec::new();
    let mut diff: Option<ToolDiff> = None;

    for item in items {
        let kind = item.get("type").and_then(Value::as_str).unwrap_or("");
        match kind {
            "diff" => {
                if let Some(path) = item.get("path").and_then(Value::as_str) {
                    diff = Some(ToolDiff {
                        path: path.to_string(),
                        old_text: item
                            .get("oldText")
                            .and_then(Value::as_str)
                            .map(str::to_string),
                        new_text: item
                            .get("newText")
                            .and_then(Value::as_str)
                            .map(str::to_string),
                        unified_diff: item
                            .get("unifiedDiff")
                            .and_then(Value::as_str)
                            .map(str::to_string),
                    });
                }
            }
            "content" => {
                if let Some(inner) = item.get("content")
                    && let Some(t) = inner.get("text").and_then(Value::as_str)
                    && !t.is_empty()
                {
                    text_parts.push(t.to_string());
                }
            }
            "text" => {
                if let Some(t) = item.get("text").and_then(Value::as_str)
                    && !t.is_empty()
                {
                    text_parts.push(t.to_string());
                }
            }
            _ => {}
        }
    }

    let text = if text_parts.is_empty() {
        None
    } else {
        Some(text_parts.join("\n"))
    };
    (text, diff)
}

fn parse_token_usage(val: &Value) -> Option<TokenUsage> {
    let input_tokens = val
        .get("inputTokens")
        .or_else(|| val.get("input_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let output_tokens = val
        .get("outputTokens")
        .or_else(|| val.get("output_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let cached_read_tokens = val
        .get("cachedReadTokens")
        .or_else(|| val.get("cached_read_tokens"))
        .or_else(|| val.get("cache_read_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let cached_write_tokens = val
        .get("cachedWriteTokens")
        .or_else(|| val.get("cached_write_tokens"))
        .or_else(|| val.get("cache_write_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let reasoning_tokens = val
        .get("thoughtTokens")
        .or_else(|| val.get("reasoningTokens"))
        .or_else(|| val.get("thinking_tokens"))
        .or_else(|| val.get("reasoning_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let explicit_total = val
        .get("totalTokens")
        .or_else(|| val.get("total_tokens"))
        .and_then(Value::as_u64);
    let total_tokens = explicit_total.unwrap_or_else(|| {
        input_tokens
            .saturating_add(output_tokens)
            .saturating_add(cached_read_tokens)
            .saturating_add(cached_write_tokens)
    });

    if input_tokens == 0
        && output_tokens == 0
        && cached_read_tokens == 0
        && cached_write_tokens == 0
        && reasoning_tokens == 0
        && total_tokens == 0
    {
        return None;
    }

    Some(TokenUsage {
        input_tokens,
        output_tokens,
        cached_read_tokens,
        cached_write_tokens,
        reasoning_tokens,
        total_tokens,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn parses_initialize_and_session_new_bootstrap() {
        let init_res = json!({
            "protocolVersion": 1,
            "agentCapabilities": {
                "loadSession": true,
                "promptCapabilities": { "image": true, "audio": true, "embeddedContext": true },
                "sessionCapabilities": { "resume": {}, "close": {}, "load": {}, "list": {} },
                "_meta": { "antigravity": { "turnUsage": true, "autoReview": true, "tier": true } }
            }
        });

        let caps = AcpMapper::parse_initialize_capabilities(
            &init_res,
            AgentCapabilities {
                supports_quota: true,
                supports_subagents: true,
                ..Default::default()
            },
        );
        assert!(caps.supports_session_resume);
        assert!(caps.supports_images);
        assert!(caps.supports_thinking);
        assert!(caps.supports_slash_commands);
        assert!(caps.supports_quota);
        assert!(caps.supports_subagents);

        let mut mapper = AcpMapper::new();
        let new_res = json!({
            "sessionId": "5165d4ef-d717-4716-8fec-f5bd10c3c8f7",
            "models": {
                "currentModelId": "gemini-4-neon",
                "availableModels": [
                    {"modelId": "gemini-4-neon", "name": "Gemini Neon"},
                    {"modelId": "gemini-4-carbon", "name": "Gemini Carbon"}
                ]
            },
            "modes": {
                "currentModeId": "default",
                "availableModes": [
                    {"id": "default", "name": "Default", "description": "Standard approvals"},
                    {"id": "yolo", "name": "Auto", "description": "Auto approve"}
                ]
            },
            "configOptions": [
                {
                    "id": "model",
                    "name": "Model",
                    "category": "model",
                    "type": "select",
                    "currentValue": "gemini-4-neon",
                    "options": [
                        {"value": "gemini-4-neon", "name": "Gemini Neon", "description": "Flagship"}
                    ]
                },
                {
                    "id": "thought_level",
                    "name": "Thinking",
                    "category": "thought_level",
                    "type": "select",
                    "currentValue": "high",
                    "options": [
                        {"value": "low", "name": "Low"},
                        {"value": "high", "name": "High"}
                    ]
                }
            ]
        });

        let boot = mapper.apply_session_bootstrap(&new_res, None);
        assert_eq!(
            boot.session_id.as_deref(),
            Some("5165d4ef-d717-4716-8fec-f5bd10c3c8f7")
        );
        // Should keep model & thought_level from configOptions + synthesize mode from modes (no duplicate model!)
        assert_eq!(boot.config_options.len(), 3);
        assert_eq!(boot.config_options[0].category, AgentConfigCategory::Model);
        assert_eq!(boot.config_options[1].category, AgentConfigCategory::Effort);
        assert_eq!(boot.config_options[2].category, AgentConfigCategory::Mode);
        assert_eq!(boot.config_options[2].current_value, "default");
    }

    #[test]
    fn separates_thought_and_text_chunks_sharing_message_id() {
        let mut mapper = AcpMapper::new();
        mapper.begin_turn();

        let evs1 = mapper.map_session_update(&json!({
            "sessionId": "s1",
            "update": {
                "sessionUpdate": "agent_thought_chunk",
                "messageId": "m-42",
                "content": { "type": "text", "text": "Reasoning..." }
            }
        }));
        assert_eq!(evs1.len(), 1);
        match &evs1[0] {
            DriverEvent::MessageAppend {
                item_id,
                kind,
                delta,
                finished,
                ..
            } => {
                assert_eq!(item_id, "m-42:thought");
                assert_eq!(*kind, AgentBlockKind::Thinking);
                assert_eq!(delta, "Reasoning...");
                assert!(!finished);
            }
            other => panic!("unexpected: {other:?}"),
        }

        let evs2 = mapper.map_session_update(&json!({
            "sessionId": "s1",
            "update": {
                "sessionUpdate": "agent_message_chunk",
                "messageId": "m-42",
                "content": { "type": "text", "text": "Hello!" }
            }
        }));
        // First event finishes thinking stream; second appends text stream with distinct item_id.
        assert_eq!(evs2.len(), 2);
        assert!(matches!(
            &evs2[0],
            DriverEvent::MessageAppend {
                item_id,
                kind: AgentBlockKind::Thinking,
                finished: true,
                ..
            } if item_id == "m-42:thought"
        ));
        assert!(matches!(
            &evs2[1],
            DriverEvent::MessageAppend {
                item_id,
                kind: AgentBlockKind::Text,
                delta,
                finished: false,
                ..
            } if item_id == "m-42:text" && delta == "Hello!"
        ));
    }

    #[test]
    fn merges_tool_call_updates_preserving_fields_and_extracting_diff() {
        let mut mapper = AcpMapper::new();
        mapper.begin_turn();

        let ev1 = mapper.map_session_update(&json!({
            "update": {
                "sessionUpdate": "tool_call",
                "toolCallId": "tc-1",
                "name": "edit_file",
                "title": "Edit src/main.rs",
                "kind": "edit",
                "status": "in_progress",
                "rawInput": { "path": "src/main.rs" }
            }
        }));
        assert_eq!(ev1.len(), 1);

        let ev2 = mapper.map_session_update(&json!({
            "update": {
                "sessionUpdate": "tool_call_update",
                "toolCallId": "tc-1",
                "status": "completed",
                "content": [
                    {
                        "type": "diff",
                        "path": "src/main.rs",
                        "oldText": "fn main() {}",
                        "newText": "fn main() { println!(\"hi\"); }"
                    },
                    {
                        "type": "content",
                        "content": { "type": "text", "text": "Updated 1 line" }
                    }
                ]
            }
        }));
        assert_eq!(ev2.len(), 1);
        match &ev2[0] {
            DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                call_id,
                name,
                title,
                category,
                status,
                input_json,
                output,
                diff,
                ..
            }) => {
                assert_eq!(call_id, "tc-1");
                assert_eq!(name, "edit_file");
                assert_eq!(title, "Edit src/main.rs");
                assert_eq!(*category, ToolCategory::FileEdit);
                assert_eq!(*status, ToolCallStatus::Completed);
                assert!(input_json.as_deref().unwrap().contains("src/main.rs"));
                assert_eq!(output.as_deref(), Some("Updated 1 line"));
                let d = diff.as_ref().expect("diff extracted");
                assert_eq!(d.path, "src/main.rs");
                assert_eq!(d.old_text.as_deref(), Some("fn main() {}"));
            }
            other => panic!("unexpected: {other:?}"),
        }
    }

    #[test]
    fn maps_plan_usage_commands_mode_info_and_subagent_updates() {
        let mut mapper = AcpMapper::new();
        mapper.begin_turn();

        let plan_evs = mapper.map_session_update(&json!({
            "update": {
                "sessionUpdate": "plan",
                "entries": [
                    {"content": "Write mapper", "status": "completed", "priority": "high"},
                    {"content": "Write tests", "status": "in_progress"}
                ]
            }
        }));
        assert!(matches!(
            &plan_evs[0],
            DriverEvent::ItemUpsert(AgentTimelineItem::Plan { entries, .. }) if entries.len() == 2
        ));

        let usage_evs = mapper.map_session_update(&json!({
            "update": {
                "sessionUpdate": "usage_update",
                "used": 24500,
                "size": 1048576,
                "_meta": {
                    "antigravity": {
                        "turnUsage": {
                            "inputTokens": 4000,
                            "outputTokens": 500,
                            "cachedReadTokens": 20000,
                            "cachedWriteTokens": 0,
                            "thoughtTokens": 300,
                            "totalTokens": 24500
                        }
                    }
                }
            }
        }));
        match &usage_evs[0] {
            DriverEvent::UsageUpdated(u) => {
                assert_eq!(u.context_used, 24500);
                assert_eq!(u.context_window, 1_048_576);
                assert_eq!(u.last_turn.reasoning_tokens, 300);
                assert_eq!(u.cumulative.cached_read_tokens, 20000);
            }
            other => panic!("unexpected: {other:?}"),
        }

        // Finishing turn with prompt response usage does NOT double-count cumulative tokens.
        let done_evs = mapper.finish_turn(&json!({
            "stopReason": "end_turn",
            "usage": { "inputTokens": 4000, "outputTokens": 500, "totalTokens": 4500 }
        }));
        assert!(done_evs.iter().any(|e| matches!(
            e,
            DriverEvent::UsageUpdated(u) if u.cumulative.input_tokens == 4000
        )));
        assert!(done_evs.iter().any(|e| matches!(
            e,
            DriverEvent::StatusChanged {
                status: AgentStatus::Done,
                ..
            }
        )));

        let cmd_evs = mapper.map_session_update(&json!({
            "update": {
                "sessionUpdate": "available_commands_update",
                "availableCommands": [
                    {"name": "compact", "description": "Compact history", "input": {"hint": "[instructions]"}}
                ]
            }
        }));
        assert!(matches!(
            &cmd_evs[0],
            DriverEvent::CommandsUpdated(cmds) if cmds.len() == 1 && cmds[0].argument_hint.as_deref() == Some("[instructions]")
        ));

        let info_evs = mapper.map_session_update(&json!({
            "update": {
                "sessionUpdate": "session_info_update",
                "title": "Implement ACP provider"
            }
        }));
        assert!(matches!(
            &info_evs[0],
            DriverEvent::StatusChanged {
                status: AgentStatus::Done,
                title: Some(t),
                ..
            } if t == "Implement ACP provider"
        ));

        let sub_evs = mapper.map_session_update(&json!({
            "update": {
                "sessionUpdate": "subagent_update",
                "subagentId": "sub-99",
                "role": "Verifier",
                "agentType": "research",
                "status": "running",
                "toolUses": 4
            }
        }));
        assert!(matches!(
            &sub_evs[0],
            DriverEvent::SubagentUpsert(s) if s.node_id == "sub-99" && s.tool_uses == 4
        ));

        let sub_done_evs = mapper.map_session_update(&json!({
            "update": {
                "sessionUpdate": "subagent_update",
                "subagentId": "sub-99",
                "status": "completed",
                "summary": "All checks passed",
                "toolUses": 6,
                "usage": { "inputTokens": 1200, "outputTokens": 300, "totalTokens": 1500 }
            }
        }));
        assert!(matches!(
            &sub_done_evs[0],
            DriverEvent::SubagentUpsert(s)
                if s.node_id == "sub-99"
                && s.role == "Verifier"
                && s.status == SubagentStatus::Completed
                && s.summary.as_deref() == Some("All checks passed")
                && s.tool_uses == 6
                && s.usage.as_ref().map(|u| u.total_tokens) == Some(1500)
        ));

        let cfg_evs = mapper.map_session_update(&json!({
            "update": {
                "sessionUpdate": "config_option_update",
                "configOptions": [
                    {
                        "id": "mode",
                        "name": "Mode",
                        "category": "mode",
                        "type": "select",
                        "currentValue": "default",
                        "options": [
                            {"value": "default", "name": "Default"},
                            {"value": "plan", "name": "Plan"}
                        ]
                    }
                ]
            }
        }));
        assert!(matches!(
            &cfg_evs[0],
            DriverEvent::ConfigOptionsUpdated(opts) if opts.len() == 1 && opts[0].current_value == "default"
        ));

        assert_eq!(mapper.resolve_config_option_value("mode", "Plan"), "plan");
        assert_eq!(
            mapper.resolve_config_option_value("mode", "default"),
            "default"
        );

        let mode_evs = mapper.map_session_update(&json!({
            "update": {
                "sessionUpdate": "current_mode_update",
                "currentModeId": "plan"
            }
        }));
        assert!(matches!(
            &mode_evs[0],
            DriverEvent::ConfigOptionsUpdated(opts) if opts.len() == 1 && opts[0].current_value == "plan"
        ));
    }

    #[test]
    fn parses_permission_request_and_marks_tool_waiting() {
        let mut mapper = AcpMapper::new();
        mapper.map_session_update(&json!({
            "update": {
                "sessionUpdate": "tool_call",
                "toolCallId": "tc-shell",
                "name": "run_command",
                "title": "Run cargo test",
                "kind": "execute",
                "status": "pending",
                "rawInput": {"command": "cargo test"}
            }
        }));

        let (parsed, tool_ev) = mapper.parse_permission_request(&json!({
            "sessionId": "s1",
            "toolCall": {
                "toolCallId": "tc-shell",
                "title": "Run cargo test",
                "kind": "execute",
                "rawInput": {"command": "cargo test"}
            },
            "options": [
                {"optionId": "allow-1", "name": "Allow once", "kind": "allow_once"},
                {"optionId": "allow-all", "name": "Always allow", "kind": "allow_always"},
                {"optionId": "deny-1", "name": "Reject", "kind": "reject_once"}
            ]
        }));

        assert_eq!(parsed.interaction.kind, InteractionKind::Permission);
        assert_eq!(parsed.interaction.title, "Run cargo test");
        assert_eq!(parsed.interaction.options.len(), 3);
        assert_eq!(
            parsed.interaction.options[0].style.as_deref(),
            Some("allow")
        );
        assert_eq!(
            parsed.interaction.options[1].style.as_deref(),
            Some("allow_always")
        );
        assert_eq!(parsed.interaction.options[2].style.as_deref(), Some("deny"));
        assert!(matches!(
            tool_ev,
            Some(DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                status: ToolCallStatus::WaitingApproval,
                ..
            }))
        ));
    }
}

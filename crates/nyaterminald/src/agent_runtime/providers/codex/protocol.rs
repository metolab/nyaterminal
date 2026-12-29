//! Wire-level JSON-RPC 2.0 v2 protocol constants, request builders, and
//! resilient parsers for OpenAI Codex (`codex app-server --listen stdio://`).

use nyaterminal_proto::{AgentAttachment, AgentAttachmentKind};
use serde_json::{Map, Value, json};

// ── Outbound JSON-RPC Methods ────────────────────────────────────────────────

pub const METHOD_INITIALIZE: &str = "initialize";
pub const METHOD_INITIALIZED: &str = "initialized";
pub const METHOD_MODEL_LIST: &str = "model/list";
pub const METHOD_COLLABORATION_MODE_LIST: &str = "collaborationMode/list";
pub const METHOD_SKILLS_LIST: &str = "skills/list";
pub const METHOD_RATE_LIMITS_READ: &str = "account/rateLimits/read";
pub const METHOD_THREAD_START: &str = "thread/start";
pub const METHOD_THREAD_RESUME: &str = "thread/resume";
pub const METHOD_THREAD_READ: &str = "thread/read";
pub const METHOD_THREAD_COMPACT_START: &str = "thread/compact/start";
pub const METHOD_REVIEW_START: &str = "review/start";
pub const METHOD_TURN_START: &str = "turn/start";
pub const METHOD_TURN_STEER: &str = "turn/steer";
pub const METHOD_TURN_INTERRUPT: &str = "turn/interrupt";

// ── Inbound JSON-RPC Notifications ───────────────────────────────────────────

pub const NOTIF_THREAD_STATUS_CHANGED: &str = "thread/status/changed";
pub const NOTIF_THREAD_NAME_UPDATED: &str = "thread/name/updated";
pub const NOTIF_THREAD_TOKEN_USAGE_UPDATED: &str = "thread/tokenUsage/updated";
pub const NOTIF_RATE_LIMITS_UPDATED: &str = "account/rateLimits/updated";
pub const NOTIF_TURN_STARTED: &str = "turn/started";
pub const NOTIF_TURN_COMPLETED: &str = "turn/completed";
pub const NOTIF_TURN_PLAN_UPDATED: &str = "turn/plan/updated";
pub const NOTIF_TURN_DIFF_UPDATED: &str = "turn/diff/updated";
pub const NOTIF_ITEM_STARTED: &str = "item/started";
pub const NOTIF_ITEM_COMPLETED: &str = "item/completed";
pub const NOTIF_AGENT_MESSAGE_DELTA: &str = "item/agentMessage/delta";
pub const NOTIF_REASONING_SUMMARY_DELTA: &str = "item/reasoning/summaryTextDelta";
pub const NOTIF_REASONING_SUMMARY_PART_ADDED: &str = "item/reasoning/summaryPartAdded";
pub const NOTIF_REASONING_TEXT_DELTA: &str = "item/reasoning/textDelta";
pub const NOTIF_PLAN_DELTA: &str = "item/plan/delta";
pub const NOTIF_COMMAND_OUTPUT_DELTA: &str = "item/commandExecution/outputDelta";
pub const NOTIF_FILE_CHANGE_OUTPUT_DELTA: &str = "item/fileChange/outputDelta";
pub const NOTIF_MCP_TOOL_PROGRESS: &str = "item/mcpToolCall/progress";
pub const NOTIF_SERVER_REQUEST_RESOLVED: &str = "serverRequest/resolved";
pub const NOTIF_ERROR: &str = "error";

// ── Inbound Server Requests (Interactive Approvals / Input) ──────────────────

pub const REQ_COMMAND_APPROVAL: &str = "item/commandExecution/requestApproval";
pub const REQ_FILE_CHANGE_APPROVAL: &str = "item/fileChange/requestApproval";
pub const REQ_PERMISSIONS_APPROVAL: &str = "item/permissions/requestApproval";
pub const REQ_USER_INPUT: &str = "item/tool/requestUserInput";
pub const REQ_MCP_ELICITATION: &str = "mcpServer/elicitation/request";

// ── Discovery / Bootstrap Types ──────────────────────────────────────────────

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CodexEffortOption {
    pub value: String,
    pub description: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CodexModelInfo {
    pub id: String,
    pub display_name: String,
    pub description: Option<String>,
    pub is_default: bool,
    pub default_effort: Option<String>,
    pub supported_efforts: Vec<CodexEffortOption>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CodexCollaborationMode {
    pub mode: String,
    pub name: String,
    pub description: Option<String>,
    pub model: Option<String>,
    pub reasoning_effort: Option<String>,
    pub developer_instructions: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CodexCollaborationModeSelection {
    pub mode: String,
    pub model: Option<String>,
    pub reasoning_effort: Option<String>,
    pub developer_instructions: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CodexSkillInfo {
    pub name: String,
    pub description: String,
    pub argument_hint: Option<String>,
}

#[derive(Debug, Clone)]
pub struct CodexThreadBootstrap {
    pub thread_id: String,
    pub title: Option<String>,
    pub model: Option<String>,
    pub effort: Option<String>,
    pub approval_policy: Option<String>,
    pub thread_value: Value,
}

// ── Outbound Request Param Builders ──────────────────────────────────────────

pub fn initialize_params() -> Value {
    json!({
        "clientInfo": {
            "name": "nyaterminal",
            "version": env!("CARGO_PKG_VERSION"),
        },
        "capabilities": {
            "experimentalApi": true,
        },
    })
}

pub fn skills_list_params(cwd: &str) -> Value {
    json!({
        "cwds": [cwd],
    })
}

pub fn thread_start_params(cwd: &str, model: Option<&str>, approval_policy: Option<&str>) -> Value {
    let mut obj = Map::new();
    obj.insert("cwd".into(), Value::String(cwd.to_string()));
    if let Some(m) = model.filter(|s| !s.is_empty()) {
        obj.insert("model".into(), Value::String(m.to_string()));
    }
    if let Some(ap) = approval_policy.filter(|s| !s.is_empty()) {
        obj.insert("approvalPolicy".into(), Value::String(ap.to_string()));
    }
    Value::Object(obj)
}

pub fn thread_resume_params(
    thread_id: &str,
    cwd: &str,
    model: Option<&str>,
    approval_policy: Option<&str>,
) -> Value {
    let mut obj = Map::new();
    obj.insert("threadId".into(), Value::String(thread_id.to_string()));
    obj.insert("cwd".into(), Value::String(cwd.to_string()));
    if let Some(m) = model.filter(|s| !s.is_empty()) {
        obj.insert("model".into(), Value::String(m.to_string()));
    }
    if let Some(ap) = approval_policy.filter(|s| !s.is_empty()) {
        obj.insert("approvalPolicy".into(), Value::String(ap.to_string()));
    }
    Value::Object(obj)
}

pub fn thread_read_params(thread_id: &str, include_turns: bool) -> Value {
    json!({
        "threadId": thread_id,
        "includeTurns": include_turns,
    })
}

pub fn thread_compact_params(thread_id: &str) -> Value {
    json!({
        "threadId": thread_id,
    })
}

pub fn review_start_params(thread_id: &str, instructions: Option<&str>) -> Value {
    let target = match instructions.map(str::trim).filter(|s| !s.is_empty()) {
        Some(inst) => json!({
            "type": "custom",
            "instructions": inst,
        }),
        None => json!({
            "type": "uncommittedChanges",
        }),
    };
    json!({
        "threadId": thread_id,
        "target": target,
    })
}

pub fn build_user_inputs(text: &str, attachments: &[AgentAttachment]) -> Vec<Value> {
    let mut inputs = Vec::with_capacity(attachments.len() + 1);
    if !text.is_empty() {
        inputs.push(json!({
            "type": "text",
            "text": text,
        }));
    }
    for att in attachments {
        if att.path.trim().is_empty() {
            continue;
        }
        match att.kind {
            AgentAttachmentKind::Image => {
                inputs.push(json!({
                    "type": "localImage",
                    "path": att.path,
                }));
            }
            AgentAttachmentKind::File => {
                let name = std::path::Path::new(&att.path)
                    .file_name()
                    .and_then(|n| n.to_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&att.path);
                inputs.push(json!({
                    "type": "mention",
                    "name": name,
                    "path": att.path,
                }));
            }
        }
    }
    inputs
}

pub fn turn_start_params(
    thread_id: &str,
    input: Vec<Value>,
    model: Option<&str>,
    effort: Option<&str>,
    approval_policy: Option<&str>,
    collaboration_mode: Option<&CodexCollaborationModeSelection>,
) -> Value {
    let mut obj = Map::new();
    obj.insert("threadId".into(), Value::String(thread_id.to_string()));
    obj.insert("input".into(), Value::Array(input));

    if let Some(m) = model.filter(|s| !s.is_empty()) {
        obj.insert("model".into(), Value::String(m.to_string()));
    }
    if let Some(e) = effort.filter(|s| !s.is_empty()) {
        obj.insert("effort".into(), Value::String(e.to_string()));
    }
    if let Some(ap) = approval_policy.filter(|s| !s.is_empty()) {
        obj.insert("approvalPolicy".into(), Value::String(ap.to_string()));
    }
    if let Some(cm) = collaboration_mode {
        let mut settings = Map::new();
        if let Some(m) = cm.model.as_deref().or(model).filter(|s| !s.is_empty()) {
            settings.insert("model".into(), Value::String(m.to_string()));
        }
        if let Some(e) = cm
            .reasoning_effort
            .as_deref()
            .or(effort)
            .filter(|s| !s.is_empty())
        {
            settings.insert("reasoning_effort".into(), Value::String(e.to_string()));
        }
        settings.insert(
            "developer_instructions".into(),
            cm.developer_instructions
                .clone()
                .map(Value::String)
                .unwrap_or(Value::Null),
        );
        obj.insert(
            "collaborationMode".into(),
            json!({
                "mode": cm.mode,
                "settings": Value::Object(settings),
            }),
        );
    }
    Value::Object(obj)
}

pub fn turn_steer_params(thread_id: &str, expected_turn_id: &str, input: Vec<Value>) -> Value {
    json!({
        "threadId": thread_id,
        "expectedTurnId": expected_turn_id,
        "input": input,
    })
}

pub fn turn_interrupt_params(thread_id: &str, turn_id: &str) -> Value {
    json!({
        "threadId": thread_id,
        "turnId": turn_id,
    })
}

// ── Discovery & Bootstrap Parsers ────────────────────────────────────────────

pub fn parse_model_list(value: &Value) -> Vec<CodexModelInfo> {
    let items = value
        .as_array()
        .or_else(|| val_field(value, &["data", "models"]).and_then(Value::as_array));
    let Some(items) = items else {
        return Vec::new();
    };

    let mut out = Vec::with_capacity(items.len());
    for entry in items {
        let Some(id) = str_field(entry, &["model", "id", "slug"]) else {
            continue;
        };
        if bool_field(entry, &["hidden"]).unwrap_or(false) {
            continue;
        }
        let display_name = str_field(entry, &["displayName", "display_name", "name"])
            .unwrap_or(id)
            .to_string();
        let description = str_field(entry, &["description"])
            .filter(|s| !s.trim().is_empty())
            .map(str::to_string);
        let is_default = bool_field(entry, &["isDefault", "is_default"]).unwrap_or(false);
        let default_effort = str_field(
            entry,
            &["defaultReasoningEffort", "default_reasoning_effort"],
        )
        .map(str::to_string);

        let mut supported_efforts = Vec::new();
        if let Some(arr) = val_field(
            entry,
            &["supportedReasoningEfforts", "supported_reasoning_efforts"],
        )
        .and_then(Value::as_array)
        {
            for eff in arr {
                if let Some(s) = eff.as_str() {
                    supported_efforts.push(CodexEffortOption {
                        value: s.to_string(),
                        description: None,
                    });
                } else if let Some(val) = str_field(
                    eff,
                    &[
                        "reasoningEffort",
                        "reasoning_effort",
                        "effort",
                        "value",
                        "id",
                    ],
                ) {
                    supported_efforts.push(CodexEffortOption {
                        value: val.to_string(),
                        description: str_field(eff, &["description"])
                            .filter(|s| !s.trim().is_empty())
                            .map(str::to_string),
                    });
                }
            }
        }

        out.push(CodexModelInfo {
            id: id.to_string(),
            display_name,
            description,
            is_default,
            default_effort,
            supported_efforts,
        });
    }
    out
}

pub fn parse_collaboration_mode_list(value: &Value) -> Vec<CodexCollaborationMode> {
    let items = value
        .as_array()
        .or_else(|| val_field(value, &["data", "modes"]).and_then(Value::as_array));
    let Some(items) = items else {
        return Vec::new();
    };

    let mut out = Vec::with_capacity(items.len());
    for entry in items {
        let mode = str_field(entry, &["mode", "id", "slug"])
            .map(str::to_string)
            .or_else(|| {
                str_field(entry, &["name"]).map(|n| n.trim().to_ascii_lowercase().replace(' ', "_"))
            });
        let Some(mode) = mode.filter(|s| !s.is_empty()) else {
            continue;
        };
        let name = str_field(entry, &["name", "displayName", "display_name"])
            .map(str::to_string)
            .unwrap_or_else(|| humanize_token(&mode));
        let description = str_field(entry, &["description"])
            .filter(|s| !s.trim().is_empty())
            .map(str::to_string);
        let model = str_field(entry, &["model"]).map(str::to_string);
        let reasoning_effort =
            str_field(entry, &["reasoning_effort", "reasoningEffort"]).map(str::to_string);
        let developer_instructions =
            str_field(entry, &["developer_instructions", "developerInstructions"])
                .map(str::to_string);

        out.push(CodexCollaborationMode {
            mode,
            name,
            description,
            model,
            reasoning_effort,
            developer_instructions,
        });
    }
    out
}

pub fn parse_skills_list(value: &Value) -> Vec<CodexSkillInfo> {
    let mut out = Vec::new();
    let push_skill = |entry: &Value, dst: &mut Vec<CodexSkillInfo>| {
        if bool_field(entry, &["enabled"]) == Some(false) {
            return;
        }
        let Some(raw_name) = str_field(entry, &["name", "id"]) else {
            return;
        };
        let name = raw_name.trim().trim_start_matches('/').to_string();
        if name.is_empty() {
            return;
        }
        let interface = entry.get("interface");
        let description = interface
            .and_then(|i| str_field(i, &["shortDescription", "short_description", "description"]))
            .or_else(|| {
                str_field(
                    entry,
                    &["shortDescription", "short_description", "description"],
                )
            })
            .unwrap_or("")
            .trim()
            .to_string();
        let argument_hint = str_field(entry, &["argumentHint", "argument_hint"])
            .filter(|s| !s.trim().is_empty())
            .map(str::to_string);
        dst.push(CodexSkillInfo {
            name,
            description,
            argument_hint,
        });
    };

    if let Some(buckets) = val_field(value, &["data"]).and_then(Value::as_array) {
        for bucket in buckets {
            if let Some(skills) = val_field(bucket, &["skills"]).and_then(Value::as_array) {
                for skill in skills {
                    push_skill(skill, &mut out);
                }
            } else {
                push_skill(bucket, &mut out);
            }
        }
    } else if let Some(skills) = val_field(value, &["skills"])
        .and_then(Value::as_array)
        .or_else(|| value.as_array())
    {
        for skill in skills {
            push_skill(skill, &mut out);
        }
    }
    out
}

pub fn parse_thread_bootstrap(
    value: &Value,
    fallback_id: Option<&str>,
) -> Option<CodexThreadBootstrap> {
    let thread_val = value.get("thread").unwrap_or(value);
    let thread_id = str_field(thread_val, &["id", "threadId", "thread_id"])
        .or_else(|| str_field(value, &["threadId", "thread_id", "id"]))
        .or(fallback_id)
        .filter(|s| !s.trim().is_empty())?
        .to_string();

    let title = str_field(thread_val, &["name", "threadName", "title"])
        .or_else(|| str_field(thread_val, &["preview"]))
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let model = str_field(value, &["model"])
        .or_else(|| str_field(thread_val, &["model"]))
        .map(str::to_string);
    let effort =
        str_field(value, &["reasoningEffort", "reasoning_effort", "effort"]).map(str::to_string);
    let approval_policy =
        str_field(value, &["approvalPolicy", "approval_policy"]).map(str::to_string);

    Some(CodexThreadBootstrap {
        thread_id,
        title,
        model,
        effort,
        approval_policy,
        thread_value: thread_val.clone(),
    })
}

pub fn extract_turn_id(value: &Value) -> Option<String> {
    value
        .get("turn")
        .and_then(|t| str_field(t, &["id", "turnId", "turn_id"]))
        .or_else(|| str_field(value, &["turnId", "turn_id", "id"]))
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

// ── Generic Tolerant JSON Helpers ────────────────────────────────────────────

pub fn val_field<'a>(value: &'a Value, keys: &[&str]) -> Option<&'a Value> {
    let obj = value.as_object()?;
    for key in keys {
        if let Some(v) = obj.get(*key)
            && !v.is_null()
        {
            return Some(v);
        }
    }
    None
}

pub fn str_field<'a>(value: &'a Value, keys: &[&str]) -> Option<&'a str> {
    val_field(value, keys).and_then(Value::as_str)
}

pub fn u64_field(value: &Value, keys: &[&str]) -> Option<u64> {
    val_field(value, keys).and_then(|v| {
        v.as_u64()
            .or_else(|| v.as_i64().and_then(|n| u64::try_from(n).ok()))
            .or_else(|| v.as_f64().filter(|f| *f >= 0.0).map(|f| f as u64))
    })
}

pub fn i64_field(value: &Value, keys: &[&str]) -> Option<i64> {
    val_field(value, keys).and_then(|v| {
        v.as_i64()
            .or_else(|| v.as_u64().and_then(|n| i64::try_from(n).ok()))
            .or_else(|| v.as_f64().map(|f| f as i64))
    })
}

pub fn f64_field(value: &Value, keys: &[&str]) -> Option<f64> {
    val_field(value, keys).and_then(|v| {
        v.as_f64()
            .or_else(|| v.as_i64().map(|n| n as f64))
            .or_else(|| v.as_u64().map(|n| n as f64))
    })
}

pub fn bool_field(value: &Value, keys: &[&str]) -> Option<bool> {
    val_field(value, keys).and_then(Value::as_bool)
}

pub fn rpc_id_to_string(id: &Value) -> String {
    match id {
        Value::String(s) => s.clone(),
        Value::Number(n) => n.to_string(),
        other => other.to_string(),
    }
}

pub fn humanize_token(token: &str) -> String {
    let mut words = Vec::new();
    for part in token.split(['_', '-']).filter(|p| !p.is_empty()) {
        let mut chars = part.chars();
        if let Some(first) = chars.next() {
            let mut word = String::new();
            for c in first.to_uppercase() {
                word.push(c);
            }
            word.push_str(chars.as_str());
            words.push(word);
        }
    }
    if words.is_empty() {
        token.to_string()
    } else {
        words.join(" ")
    }
}

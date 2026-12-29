//! Wire protocol definitions and builders for Anthropic Claude Code's native
//! `stream-json` + `control_request` / `control_response` NDJSON protocol.

use crate::agent_runtime::driver::DriverLaunchConfig;
use base64::Engine as _;
use nyaterminal_proto::{AgentAttachment, AgentAttachmentKind};
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::path::Path;

const MAX_INLINE_IMAGE_BYTES: u64 = 20 * 1024 * 1024;

/// Builds the full CLI argument vector for launching Claude Code in native
/// `stream-json` host mode.
pub fn build_launch_args(cfg: &DriverLaunchConfig) -> Vec<String> {
    let mut args = vec![
        "-p".to_string(),
        "--input-format".to_string(),
        "stream-json".to_string(),
        "--output-format".to_string(),
        "stream-json".to_string(),
        "--verbose".to_string(),
        "--include-partial-messages".to_string(),
        "--forward-subagent-text".to_string(),
        "--include-hook-events".to_string(),
        "--permission-prompts".to_string(),
        "host".to_string(),
        "--replay-user-messages".to_string(),
        "--prompt-suggestions".to_string(),
    ];

    if let Some(resume_id) = cfg
        .resume_external_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        args.push("--resume".to_string());
        args.push(resume_id.to_string());
    }
    if let Some(model) = cfg
        .model
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        args.push("--model".to_string());
        args.push(model.to_string());
    }
    if let Some(mode) = cfg.mode.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        args.push("--permission-mode".to_string());
        args.push(mode.to_string());
    }
    if let Some(effort) = cfg
        .effort
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        args.push("--effort".to_string());
        args.push(effort.to_string());
    }

    args
}

/// Builds an outbound `control_request` envelope.
pub fn build_control_request(request_id: &str, request: Value) -> Value {
    json!({
        "type": "control_request",
        "request_id": request_id,
        "request": request,
    })
}

/// Builds an outbound `control_response` success envelope.
pub fn build_control_response_success(request_id: &str, response: Value) -> Value {
    json!({
        "type": "control_response",
        "response": {
            "subtype": "success",
            "request_id": request_id,
            "response": response,
        }
    })
}

/// Builds an outbound `control_response` error envelope.
pub fn build_control_response_error(request_id: &str, error: &str) -> Value {
    json!({
        "type": "control_response",
        "response": {
            "subtype": "error",
            "request_id": request_id,
            "error": error,
        }
    })
}

/// Builds an outbound user message frame (`{"type":"user","message":{...}}`).
///
/// When `attachments` are present, readable images are embedded as Anthropic
/// base64 `image` content blocks while unreadable image paths and file
/// attachments are included as explicit context notes.
pub fn build_user_prompt(text: &str, attachments: &[AgentAttachment]) -> Value {
    if attachments.is_empty() {
        return json!({
            "type": "user",
            "message": {
                "role": "user",
                "content": text,
            }
        });
    }

    let mut blocks: Vec<Value> = Vec::new();
    let mut notes: Vec<String> = Vec::new();

    for att in attachments {
        match att.kind {
            AgentAttachmentKind::Image => {
                if let Some((media_type, encoded)) =
                    read_image_base64(&att.path, att.mime_type.as_deref())
                {
                    blocks.push(json!({
                        "type": "image",
                        "source": {
                            "type": "base64",
                            "media_type": media_type,
                            "data": encoded,
                        }
                    }));
                } else {
                    notes.push(format!("[Attached image: {}]", att.path));
                }
            }
            AgentAttachmentKind::File => {
                notes.push(format!("[Attached file: {}]", att.path));
            }
        }
    }

    let combined_text = if notes.is_empty() {
        text.to_string()
    } else if text.trim().is_empty() {
        notes.join("\n")
    } else {
        format!("{text}\n\n{}", notes.join("\n"))
    };

    if !combined_text.is_empty() || blocks.is_empty() {
        blocks.push(json!({
            "type": "text",
            "text": combined_text,
        }));
    }

    json!({
        "type": "user",
        "message": {
            "role": "user",
            "content": blocks,
        }
    })
}

fn read_image_base64(path: &str, explicit_mime: Option<&str>) -> Option<(String, String)> {
    let p = Path::new(path);
    let meta = std::fs::metadata(p).ok()?;
    if !meta.is_file() || meta.len() > MAX_INLINE_IMAGE_BYTES {
        return None;
    }
    let bytes = std::fs::read(p).ok()?;
    let media_type = explicit_mime
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| infer_image_mime(p).to_string());
    let encoded = base64::engine::general_purpose::STANDARD.encode(bytes);
    Some((media_type, encoded))
}

fn infer_image_mime(path: &Path) -> &'static str {
    match path
        .extension()
        .and_then(|s| s.to_str())
        .map(|s| s.to_ascii_lowercase())
        .as_deref()
    {
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("gif") => "image/gif",
        Some("webp") => "image/webp",
        _ => "image/png",
    }
}

/// Maps a symbolic reasoning effort level to a fallback `max_thinking_tokens`
/// budget for older Claude Code versions that only expose `set_max_thinking_tokens`.
pub fn effort_to_max_thinking_tokens(effort: &str) -> Option<u64> {
    match effort.trim().to_ascii_lowercase().as_str() {
        "none" | "off" | "minimal" => Some(0),
        "low" => Some(4_000),
        "medium" => Some(10_000),
        "high" => Some(32_000),
        "xhigh" => Some(64_000),
        "max" => Some(128_000),
        _ => None,
    }
}

/// Parsed inbound `control_response` payload.
#[derive(Debug, Clone)]
pub struct ParsedControlResponse {
    pub request_id: String,
    pub result: Result<Value, String>,
}

/// Parses an inbound `{"type":"control_response", ...}` JSON message.
pub fn parse_control_response(val: &Value) -> Option<ParsedControlResponse> {
    let resp = val.get("response").unwrap_or(val);
    let request_id = resp
        .get("request_id")
        .or_else(|| val.get("request_id"))
        .and_then(Value::as_str)?
        .to_string();
    let subtype = resp
        .get("subtype")
        .and_then(Value::as_str)
        .unwrap_or("success");

    if subtype == "error" {
        let msg = resp
            .get("error")
            .and_then(|e| {
                e.as_str()
                    .map(str::to_string)
                    .or_else(|| e.get("message").and_then(Value::as_str).map(str::to_string))
                    .or_else(|| Some(e.to_string()))
            })
            .unwrap_or_else(|| "control request failed".to_string());
        Some(ParsedControlResponse {
            request_id,
            result: Err(msg),
        })
    } else {
        let payload = resp.get("response").cloned().unwrap_or(Value::Null);
        Some(ParsedControlResponse {
            request_id,
            result: Ok(payload),
        })
    }
}

/// Parsed `initialize` control response payload.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct InitializeResponsePayload {
    #[serde(default)]
    pub commands: Vec<ClaudeCommandInfo>,
    #[serde(default)]
    pub models: Vec<ClaudeModelInfo>,
    #[serde(
        default,
        alias = "currentPermissionMode",
        alias = "permission_mode",
        alias = "permissionMode"
    )]
    pub current_permission_mode: Option<String>,
    #[serde(
        default,
        alias = "currentModel",
        alias = "defaultModel",
        alias = "default_model"
    )]
    pub current_model: Option<String>,
    #[serde(
        default,
        alias = "currentEffort",
        alias = "defaultEffort",
        alias = "default_effort"
    )]
    pub current_effort: Option<String>,
    #[serde(default, alias = "sessionId")]
    pub session_id: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct ClaudeCommandInfo {
    pub name: String,
    #[serde(default)]
    pub description: Option<String>,
    #[serde(default, alias = "argumentHint")]
    pub argument_hint: Option<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct ClaudeModelInfo {
    pub value: String,
    #[serde(default, alias = "resolvedModel")]
    pub resolved_model: Option<String>,
    #[serde(default, alias = "displayName")]
    pub display_name: Option<String>,
    #[serde(default)]
    pub description: Option<String>,
    #[serde(default, alias = "supportsEffort")]
    pub supports_effort: Option<bool>,
    #[serde(default, alias = "supportedEffortLevels")]
    pub supported_effort_levels: Vec<String>,
}

/// Anthropic API token usage object attached to `stream_event`, `assistant`, and `result`.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct ClaudeRawUsage {
    #[serde(default)]
    pub input_tokens: u64,
    #[serde(default)]
    pub output_tokens: u64,
    #[serde(default)]
    pub cache_read_input_tokens: u64,
    #[serde(default)]
    pub cache_creation_input_tokens: u64,
    #[serde(default)]
    pub reasoning_tokens: u64,
    #[serde(default)]
    pub total_tokens: Option<u64>,
    #[serde(default)]
    pub tool_uses: Option<u32>,
}

/// Per-model usage summary inside `result.modelUsage`.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct ClaudeModelUsageEntry {
    #[serde(default, alias = "costUSD")]
    pub cost_usd: Option<f64>,
    #[serde(default, alias = "contextWindow")]
    pub context_window: Option<u64>,
}

/// Parsed `result` message payload.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct ClaudeResultMessage {
    #[serde(default)]
    pub subtype: Option<String>,
    #[serde(default)]
    pub is_error: Option<bool>,
    #[serde(default)]
    pub result: Option<String>,
    #[serde(default)]
    pub session_id: Option<String>,
    #[serde(default)]
    pub total_cost_usd: Option<f64>,
    #[serde(default)]
    pub usage: Option<ClaudeRawUsage>,
    #[serde(default, alias = "modelUsage")]
    pub model_usage: HashMap<String, ClaudeModelUsageEntry>,
    #[serde(default)]
    pub errors: Vec<String>,
}

/// Question item inside `AskUserQuestion` tool input.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct ClaudeAskQuestion {
    pub question: String,
    #[serde(default)]
    pub header: Option<String>,
    #[serde(default, alias = "multiSelect")]
    pub multi_select: bool,
    #[serde(default)]
    pub options: Vec<ClaudeAskOption>,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct ClaudeAskOption {
    pub label: String,
    #[serde(default)]
    pub description: Option<String>,
}

/// Single quota window inside `rate_limit_info.unifiedWindows`.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct ClaudeRateLimitWindow {
    #[serde(default)]
    pub utilization: Option<f64>,
    #[serde(default, alias = "resetsAt")]
    pub resets_at: Option<Value>,
    #[serde(default)]
    pub status: Option<String>,
}

/// Payload of `rate_limit_event.rate_limit_info`.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct ClaudeRateLimitInfo {
    #[serde(default)]
    pub status: Option<String>,
    #[serde(default, alias = "rateLimitType")]
    pub rate_limit_type: Option<String>,
    #[serde(default)]
    pub utilization: Option<f64>,
    #[serde(default, alias = "resetsAt")]
    pub resets_at: Option<Value>,
    #[serde(default, alias = "overageStatus")]
    pub overage_status: Option<String>,
    #[serde(default, alias = "overageDisabledReason")]
    pub overage_disabled_reason: Option<String>,
    #[serde(default, alias = "unifiedWindows")]
    pub unified_windows: HashMap<String, ClaudeRateLimitWindow>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use nyaterminal_proto::AgentProviderId;

    #[test]
    fn build_launch_args_includes_required_and_optional_flags() {
        let cfg = DriverLaunchConfig {
            provider: AgentProviderId::Claude,
            cwd: "/tmp".into(),
            model: Some("claude-opus-4-6".into()),
            mode: Some("acceptEdits".into()),
            effort: Some("high".into()),
            resume_external_id: Some("sess-42".into()),
            binary_override: None,
        };
        let args = build_launch_args(&cfg);
        assert!(args.contains(&"-p".to_string()));
        assert!(
            args.windows(2)
                .any(|w| w == ["--input-format", "stream-json"])
        );
        assert!(
            args.windows(2)
                .any(|w| w == ["--output-format", "stream-json"])
        );
        assert!(args.contains(&"--verbose".to_string()));
        assert!(args.contains(&"--include-partial-messages".to_string()));
        assert!(args.contains(&"--forward-subagent-text".to_string()));
        assert!(args.contains(&"--include-hook-events".to_string()));
        assert!(
            args.windows(2)
                .any(|w| w == ["--permission-prompts", "host"])
        );
        assert!(args.contains(&"--replay-user-messages".to_string()));
        assert!(args.contains(&"--prompt-suggestions".to_string()));
        assert!(args.windows(2).any(|w| w == ["--resume", "sess-42"]));
        assert!(args.windows(2).any(|w| w == ["--model", "claude-opus-4-6"]));
        assert!(
            args.windows(2)
                .any(|w| w == ["--permission-mode", "acceptEdits"])
        );
        assert!(args.windows(2).any(|w| w == ["--effort", "high"]));
    }

    #[test]
    fn build_user_prompt_supports_plain_and_attachments() {
        let plain = build_user_prompt("Hello", &[]);
        assert_eq!(plain["type"], "user");
        assert_eq!(plain["message"]["role"], "user");
        assert_eq!(plain["message"]["content"], "Hello");

        let with_att = build_user_prompt(
            "Inspect this",
            &[
                AgentAttachment {
                    kind: AgentAttachmentKind::File,
                    path: "/repo/src/lib.rs".into(),
                    mime_type: None,
                },
                AgentAttachment {
                    kind: AgentAttachmentKind::Image,
                    path: "/nonexistent/shot.png".into(),
                    mime_type: Some("image/png".into()),
                },
            ],
        );
        let blocks = with_att["message"]["content"].as_array().unwrap();
        assert_eq!(blocks.len(), 1);
        let txt = blocks[0]["text"].as_str().unwrap();
        assert!(txt.contains("Inspect this"));
        assert!(txt.contains("[Attached file: /repo/src/lib.rs]"));
        assert!(txt.contains("[Attached image: /nonexistent/shot.png]"));
    }

    #[test]
    fn parse_control_response_handles_success_and_error() {
        let ok = parse_control_response(&json!({
            "type": "control_response",
            "response": {
                "subtype": "success",
                "request_id": "req_1",
                "response": { "ok": true }
            }
        }))
        .unwrap();
        assert_eq!(ok.request_id, "req_1");
        assert_eq!(ok.result.unwrap()["ok"], true);

        let err = parse_control_response(&json!({
            "type": "control_response",
            "response": {
                "subtype": "error",
                "request_id": "req_2",
                "error": "unknown model"
            }
        }))
        .unwrap();
        assert_eq!(err.request_id, "req_2");
        assert_eq!(err.result.unwrap_err(), "unknown model");
    }
}

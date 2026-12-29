//! Native Anthropic Claude Code provider driver (`stream-json` + `control_request`).

pub mod mapper;
pub mod protocol;

use crate::agent_runtime::driver::{
    DriverCommand, DriverEvent, DriverHandle, DriverLaunchConfig, resolve_provider_binary,
};
use crate::agent_runtime::jsonrpc::{StdioJsonRpcClient, StdioRpcIncoming};
use anyhow::{Result, anyhow};
use chrono::Utc;
use mapper::{ClaudeMapper, PendingControlMeta};
use nyaterminal_proto::{AgentProviderId, AgentQuotaState, ROOT_AGENT_NODE_ID};
use parking_lot::Mutex;
use protocol::{
    build_control_request, build_control_response_error, build_control_response_success,
    build_launch_args, build_user_prompt, effort_to_max_thinking_tokens, parse_control_response,
};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use tokio::sync::{mpsc, oneshot};

const CMD_QUEUE_CAP: usize = 64;
const EVENT_QUEUE_CAP: usize = 256;
const INIT_TIMEOUT: Duration = Duration::from_secs(15);
const CONTROL_TIMEOUT: Duration = Duration::from_secs(10);
const CONTEXT_USAGE_TIMEOUT: Duration = Duration::from_secs(5);

#[derive(Debug)]
enum ControlError {
    Protocol(String),
    Transport(String),
}

impl ControlError {
    fn into_string(self) -> String {
        match self {
            Self::Protocol(m) | Self::Transport(m) => m,
        }
    }
}

type PendingControlMap = Arc<Mutex<HashMap<String, oneshot::Sender<Result<Value, String>>>>>;

/// Manages outbound `control_request` / inbound `control_response` correlation
/// over a Claude Code `StdioJsonRpcClient`.
#[derive(Clone)]
struct ClaudeControlHub {
    client: StdioJsonRpcClient,
    pending: PendingControlMap,
    next_id: Arc<AtomicU64>,
}

impl ClaudeControlHub {
    fn new(client: StdioJsonRpcClient) -> Self {
        Self {
            client,
            pending: Arc::new(Mutex::new(HashMap::new())),
            next_id: Arc::new(AtomicU64::new(1)),
        }
    }

    fn resolve(&self, request_id: &str, result: Result<Value, String>) {
        if let Some(tx) = self.pending.lock().remove(request_id) {
            let _ = tx.send(result);
        }
    }

    fn fail_all(&self, reason: &str) {
        let drained: Vec<_> = self.pending.lock().drain().collect();
        for (_, tx) in drained {
            let _ = tx.send(Err(reason.to_string()));
        }
    }

    /// Enqueues a `control_request` immediately on stdin (preserving FIFO write
    /// order) and returns a waiter for its correlated `control_response`.
    async fn enqueue(
        &self,
        request: Value,
    ) -> Result<(String, oneshot::Receiver<Result<Value, String>>), ControlError> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let req_id = format!("req_{id}");
        let (tx, rx) = oneshot::channel();
        self.pending.lock().insert(req_id.clone(), tx);

        let envelope = build_control_request(&req_id, request);
        if let Err(e) = self.client.send_raw(&envelope).await {
            self.pending.lock().remove(&req_id);
            return Err(ControlError::Transport(e.to_string()));
        }
        Ok((req_id, rx))
    }

    async fn await_response(
        &self,
        req_id: &str,
        rx: oneshot::Receiver<Result<Value, String>>,
        timeout: Duration,
    ) -> Result<Value, ControlError> {
        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(Ok(val))) => Ok(val),
            Ok(Ok(Err(msg))) => Err(ControlError::Protocol(msg)),
            Ok(Err(_)) => Err(ControlError::Transport(
                "claude process closed before responding".to_string(),
            )),
            Err(_) => {
                self.pending.lock().remove(req_id);
                Err(ControlError::Transport(format!(
                    "claude control_request `{req_id}` timed out after {timeout:?}"
                )))
            }
        }
    }

    async fn request(&self, request: Value, timeout: Duration) -> Result<Value, ControlError> {
        let (req_id, rx) = self.enqueue(request).await?;
        self.await_response(&req_id, rx, timeout).await
    }
}

enum InternalEvent {
    InitializeFinished(Result<Value, ControlError>),
    ContextUsage(Value),
    ConfigApplied {
        option_id: String,
        value: String,
        result: Result<(), String>,
        reply: oneshot::Sender<Result<(), String>>,
    },
}

/// Spawns a native Claude Code session over stdio `stream-json` + `control_request`.
pub async fn spawn(cfg: DriverLaunchConfig) -> Result<DriverHandle> {
    let bin = resolve_provider_binary(AgentProviderId::Claude, cfg.binary_override.as_ref())
        .ok_or_else(|| anyhow!("`claude` binary not found in PATH"))?;
    let args = build_launch_args(&cfg);
    let (client, in_rx) = StdioJsonRpcClient::spawn(&bin, &args, &cfg.cwd, &[], false)?;
    let child_pid = client.child_pid();

    let (cmd_tx, cmd_rx) = mpsc::channel(CMD_QUEUE_CAP);
    let (event_tx, event_rx) = mpsc::channel(EVENT_QUEUE_CAP);

    let hub = ClaudeControlHub::new(client.clone());

    // Enqueue `initialize` BEFORE returning DriverHandle so it is guaranteed to
    // be the very first frame written to Claude's stdin ahead of any prompt.
    let init_enqueued = hub.enqueue(json!({ "subtype": "initialize" })).await;

    tokio::spawn(run_claude_driver(
        cfg,
        client,
        hub,
        in_rx,
        cmd_rx,
        event_tx,
        init_enqueued,
    ));

    Ok(DriverHandle {
        cmd_tx,
        event_rx,
        child_pid,
    })
}

/// Standalone account quota query when no active Claude session exists.
pub async fn fetch_quota_standalone() -> Result<AgentQuotaState> {
    Ok(AgentQuotaState {
        buckets: Vec::new(),
        credits_summary: Some(
            "Claude Code quota is pushed live via rate_limit_event inside an active session."
                .to_string(),
        ),
        updated_at: Utc::now().timestamp(),
    })
}

async fn run_claude_driver(
    cfg: DriverLaunchConfig,
    client: StdioJsonRpcClient,
    hub: ClaudeControlHub,
    mut in_rx: mpsc::Receiver<StdioRpcIncoming>,
    mut cmd_rx: mpsc::Receiver<DriverCommand>,
    event_tx: mpsc::Sender<DriverEvent>,
    init_enqueued: Result<(String, oneshot::Receiver<Result<Value, String>>), ControlError>,
) {
    let mut mapper = ClaudeMapper::new(&cfg);
    let mut pending_interactions: HashMap<String, PendingControlMeta> = HashMap::new();
    let (internal_tx, mut internal_rx) = mpsc::channel::<InternalEvent>(64);

    // Await initialize response concurrently so inbound frames never deadlock.
    {
        let hub_init = hub.clone();
        let tx_init = internal_tx.clone();
        tokio::spawn(async move {
            let res = match init_enqueued {
                Ok((req_id, rx)) => hub_init.await_response(&req_id, rx, INIT_TIMEOUT).await,
                Err(e) => Err(e),
            };
            let _ = tx_init.send(InternalEvent::InitializeFinished(res)).await;
        });
    }

    loop {
        tokio::select! {
            maybe_in = in_rx.recv() => {
                let Some(incoming) = maybe_in else {
                    hub.fail_all("claude stdout closed");
                    let _ = event_tx.send(DriverEvent::Exited {
                        reason: Some("claude process closed stdout".to_string()),
                    }).await;
                    break;
                };

                match incoming {
                    StdioRpcIncoming::RawJson(val) => {
                        let msg_type = val.get("type").and_then(Value::as_str).unwrap_or("");
                        match msg_type {
                            "control_response" => {
                                if let Some(parsed) = parse_control_response(&val) {
                                    hub.resolve(&parsed.request_id, parsed.result);
                                }
                            }
                            "control_request" => {
                                handle_cli_control_request(
                                    &val,
                                    &client,
                                    &mut mapper,
                                    &mut pending_interactions,
                                    &event_tx,
                                ).await;
                            }
                            _ => {
                                let mapped = mapper.handle_stream_message(&val);
                                for ev in mapped.events {
                                    if event_tx.send(ev).await.is_err() {
                                        client.shutdown();
                                        return;
                                    }
                                }
                                if mapped.request_context_usage {
                                    spawn_context_usage_fetch(hub.clone(), internal_tx.clone());
                                }
                            }
                        }
                    }
                    StdioRpcIncoming::Exited { stderr_tail } => {
                        let reason_msg = if stderr_tail.trim().is_empty() {
                            "claude process exited".to_string()
                        } else {
                            format!("claude process exited: {}", stderr_tail.trim())
                        };
                        hub.fail_all(&reason_msg);
                        let _ = event_tx.send(DriverEvent::Exited { reason: Some(reason_msg) }).await;
                        break;
                    }
                    StdioRpcIncoming::Notification { .. }
                    | StdioRpcIncoming::ServerRequest { .. } => {
                        // Claude stream-json does not emit JSON-RPC method frames.
                    }
                }
            }

            maybe_internal = internal_rx.recv() => {
                let Some(ev) = maybe_internal else {
                    continue;
                };
                match ev {
                    InternalEvent::InitializeFinished(res) => {
                        let ready_ev = match res {
                            Ok(payload) => mapper.apply_initialize_response(&payload),
                            Err(err) => {
                                tracing::warn!(
                                    error = %err.into_string(),
                                    "claude initialize handshake failed; emitting fallback capabilities"
                                );
                                mapper.fallback_session_ready()
                            }
                        };
                        if event_tx.send(ready_ev).await.is_err() {
                            client.shutdown();
                            return;
                        }
                    }
                    InternalEvent::ContextUsage(payload) => {
                        if let Some(ev) = mapper.apply_context_usage_response(&payload)
                            && event_tx.send(ev).await.is_err()
                        {
                            client.shutdown();
                            return;
                        }
                    }
                    InternalEvent::ConfigApplied {
                        option_id,
                        value,
                        result,
                        reply,
                    } => {
                        match result {
                            Ok(()) => {
                                let updated = mapper.apply_config_change(&option_id, &value);
                                let _ = event_tx
                                    .send(DriverEvent::ConfigOptionsUpdated(updated))
                                    .await;
                                let _ = reply.send(Ok(()));
                            }
                            Err(msg) => {
                                let _ = reply.send(Err(msg));
                            }
                        }
                    }
                }
            }

            maybe_cmd = cmd_rx.recv() => {
                let Some(cmd) = maybe_cmd else {
                    client.shutdown();
                    break;
                };
                match cmd {
                    DriverCommand::SendPrompt {
                        text,
                        attachments,
                        steer,
                        reply,
                    } => {
                        mapper.begin_turn();
                        let payload = build_user_prompt(&text, &attachments);
                        let res = client
                            .send_raw(&payload)
                            .await
                            .map_err(|e| format!("failed to send prompt to claude: {e}"));
                        if res.is_ok() {
                            let _ = event_tx
                                .send(DriverEvent::UserPromptAccepted { text, steer })
                                .await;
                        }
                        let _ = reply.send(res);
                    }
                    DriverCommand::RespondInteraction {
                        reply_payload,
                        reply,
                    } => {
                        let req_id = reply_payload.request_id.clone();
                        let Some(meta) = pending_interactions.remove(&req_id) else {
                            let _ = reply.send(Err(format!(
                                "unknown or already resolved interaction '{req_id}'"
                            )));
                            continue;
                        };
                        let control_resp =
                            ClaudeMapper::build_interaction_control_response(&meta, &reply_payload);
                        match client.send_raw(&control_resp).await {
                            Ok(()) => {
                                let effective_allow = reply_payload.allow
                                    && reply_payload.selected_option_id.as_deref() != Some("deny");
                                if let Some(tool_ev) = mapper.mark_tool_after_interaction(
                                    meta.tool_use_id.as_deref(),
                                    effective_allow,
                                ) {
                                    let _ = event_tx.send(tool_ev).await;
                                }
                                let _ = event_tx
                                    .send(DriverEvent::InteractionResolved { request_id: req_id })
                                    .await;
                                let _ = reply.send(Ok(()));
                            }
                            Err(e) => {
                                let _ = reply.send(Err(format!(
                                    "failed to send interaction response to claude: {e}"
                                )));
                            }
                        }
                    }
                    DriverCommand::SetConfig {
                        option_id,
                        value,
                        reply,
                    } => {
                        spawn_set_config(
                            hub.clone(),
                            internal_tx.clone(),
                            option_id,
                            value,
                            reply,
                        );
                    }
                    DriverCommand::CancelTurn {
                        subagent_node_id,
                        reply,
                    } => {
                        let hub_cancel = hub.clone();
                        let req = match subagent_node_id
                            .as_deref()
                            .map(str::trim)
                            .filter(|s| !s.is_empty() && *s != ROOT_AGENT_NODE_ID)
                        {
                            Some(node_id) => {
                                let task_id = mapper.resolve_task_id(node_id);
                                json!({ "subtype": "stop_task", "task_id": task_id })
                            }
                            None => json!({ "subtype": "interrupt" }),
                        };
                        tokio::spawn(async move {
                            let res = hub_cancel
                                .request(req, CONTROL_TIMEOUT)
                                .await
                                .map(|_| ())
                                .map_err(ControlError::into_string);
                            let _ = reply.send(res);
                        });
                    }
                    DriverCommand::RefreshQuota { reply } => {
                        spawn_context_usage_fetch(hub.clone(), internal_tx.clone());
                        let _ = reply.send(Ok(mapper.latest_quota()));
                    }
                    DriverCommand::Shutdown => {
                        hub.fail_all("driver shutting down");
                        client.shutdown();
                        let _ = event_tx.send(DriverEvent::Exited { reason: None }).await;
                        break;
                    }
                }
            }
        }
    }
}

async fn handle_cli_control_request(
    val: &Value,
    client: &StdioJsonRpcClient,
    mapper: &mut ClaudeMapper,
    pending_interactions: &mut HashMap<String, PendingControlMeta>,
    event_tx: &mpsc::Sender<DriverEvent>,
) {
    let Some(request_id) = val
        .get("request_id")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    else {
        return;
    };
    let Some(request) = val.get("request") else {
        let resp = build_control_response_error(request_id, "missing control_request.request");
        let _ = client.send_raw(&resp).await;
        return;
    };
    let subtype = request.get("subtype").and_then(Value::as_str).unwrap_or("");

    match subtype {
        "hook_callback" => {
            let resp = build_control_response_success(request_id, json!({ "continue": true }));
            let _ = client.send_raw(&resp).await;
        }
        "can_use_tool" => {
            let (interaction, meta, maybe_tool_ev) =
                mapper.handle_can_use_tool(request_id, val, request);
            pending_interactions.insert(request_id.to_string(), meta);
            if let Some(tool_ev) = maybe_tool_ev {
                let _ = event_tx.send(tool_ev).await;
            }
            let _ = event_tx
                .send(DriverEvent::InteractionRequested(interaction))
                .await;
        }
        other => {
            let resp = build_control_response_error(
                request_id,
                &format!("unsupported control_request subtype '{other}'"),
            );
            let _ = client.send_raw(&resp).await;
        }
    }
}

fn spawn_context_usage_fetch(hub: ClaudeControlHub, internal_tx: mpsc::Sender<InternalEvent>) {
    tokio::spawn(async move {
        if let Ok(payload) = hub
            .request(
                json!({ "subtype": "get_context_usage" }),
                CONTEXT_USAGE_TIMEOUT,
            )
            .await
        {
            let _ = internal_tx.send(InternalEvent::ContextUsage(payload)).await;
        }
    });
}

fn spawn_set_config(
    hub: ClaudeControlHub,
    internal_tx: mpsc::Sender<InternalEvent>,
    option_id: String,
    value: String,
    reply: oneshot::Sender<Result<(), String>>,
) {
    tokio::spawn(async move {
        let result = match option_id.as_str() {
            "model" => hub
                .request(
                    json!({ "subtype": "set_model", "model": value }),
                    CONTROL_TIMEOUT,
                )
                .await
                .map(|_| ())
                .map_err(ControlError::into_string),
            "mode" => hub
                .request(
                    json!({ "subtype": "set_permission_mode", "mode": value }),
                    CONTROL_TIMEOUT,
                )
                .await
                .map(|_| ())
                .map_err(ControlError::into_string),
            "effort" => {
                match hub
                    .request(
                        json!({ "subtype": "set_effort", "effort": value }),
                        CONTROL_TIMEOUT,
                    )
                    .await
                {
                    Ok(_) => Ok(()),
                    Err(ControlError::Transport(e)) => Err(e),
                    Err(ControlError::Protocol(_)) => {
                        // Fall back to `set_max_thinking_tokens` on older Claude CLIs.
                        let budget = effort_to_max_thinking_tokens(&value);
                        match hub
                            .request(
                                json!({
                                    "subtype": "set_max_thinking_tokens",
                                    "max_thinking_tokens": budget,
                                }),
                                CONTROL_TIMEOUT,
                            )
                            .await
                        {
                            Ok(_) => Ok(()),
                            Err(ControlError::Transport(e)) => Err(e),
                            Err(ControlError::Protocol(_)) => Ok(()),
                        }
                    }
                }
            }
            other => Err(format!("unsupported claude config option '{other}'")),
        };

        let _ = internal_tx
            .send(InternalEvent::ConfigApplied {
                option_id,
                value,
                result,
                reply,
            })
            .await;
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use nyaterminal_proto::{
        AgentBlockKind, AgentStatus, AgentTimelineItem, InteractionKind, InteractionReply,
        SubagentStatus, ToolCallStatus, ToolCategory,
    };
    use std::collections::BTreeMap;
    use std::path::PathBuf;

    struct TempExecutable {
        path: PathBuf,
    }

    impl TempExecutable {
        fn new(name: &str, body: &str) -> Self {
            let dir = std::env::temp_dir().join(format!(
                "nyaterminal-claude-test-{}-{}",
                name,
                ulid::Ulid::new()
            ));
            std::fs::create_dir_all(&dir).expect("create temp dir");
            let path = dir.join("mock_claude.py");
            std::fs::write(&path, body).expect("write mock script");
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let mut perms = std::fs::metadata(&path).unwrap().permissions();
                perms.set_mode(0o755);
                std::fs::set_permissions(&path, perms).unwrap();
            }
            Self { path }
        }
    }

    impl Drop for TempExecutable {
        fn drop(&mut self) {
            if let Some(parent) = self.path.parent() {
                let _ = std::fs::remove_dir_all(parent);
            }
        }
    }

    async fn recv_until<F>(rx: &mut mpsc::Receiver<DriverEvent>, mut pred: F) -> Vec<DriverEvent>
    where
        F: FnMut(&DriverEvent) -> bool,
    {
        let mut collected = Vec::new();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(6);
        loop {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            assert!(
                !remaining.is_zero(),
                "timed out waiting for expected event; collected so far: {collected:?}"
            );
            let ev = tokio::time::timeout(remaining, rx.recv())
                .await
                .expect("timeout receiving DriverEvent")
                .expect("event_rx closed unexpectedly");
            let done = pred(&ev);
            collected.push(ev);
            if done {
                return collected;
            }
        }
    }

    #[tokio::test]
    async fn full_mock_claude_protocol_roundtrip() {
        let mock_script = r#"#!/usr/bin/env python3
import sys, json

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def ok_ctrl(req_id, resp):
    emit({
        "type": "control_response",
        "response": {
            "subtype": "success",
            "request_id": req_id,
            "response": resp
        }
    })

# Verify expected CLI flags were passed
argv = sys.argv[1:]
assert "--input-format" in argv and "stream-json" in argv, f"bad argv: {argv}"
assert "--output-format" in argv, f"bad argv: {argv}"
assert "--permission-prompts" in argv and "host" in argv, f"bad argv: {argv}"
assert "--forward-subagent-text" in argv, f"bad argv: {argv}"
assert "--model" in argv and "claude-sonnet-4-6" in argv, f"bad argv: {argv}"

pending_user_replies = {}

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    msg = json.loads(line)
    mtype = msg.get("type")

    if mtype == "control_request":
        req_id = msg["request_id"]
        req = msg["request"]
        sub = req["subtype"]
        if sub == "initialize":
            emit({"type": "system", "subtype": "init", "session_id": "claude_sess_001"})
            ok_ctrl(req_id, {
                "commands": [
                    {"name": "compact", "description": "Compact history", "argumentHint": "[focus]", "builtin": True}
                ],
                "models": [
                    {
                        "value": "claude-sonnet-4-6",
                        "resolvedModel": "claude-sonnet-4-6",
                        "displayName": "Sonnet 4.6",
                        "description": "Fast",
                        "supportsEffort": True,
                        "supportedEffortLevels": ["low", "medium", "high", "max"]
                    },
                    {
                        "value": "claude-opus-4-6",
                        "resolvedModel": "claude-opus-4-6",
                        "displayName": "Opus 4.6",
                        "description": "Deep",
                        "supportsEffort": True,
                        "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]
                    }
                ],
                "agents": [{"name": "Explore", "description": "Explore files"}],
                "current_permission_mode": "manual"
            })
        elif sub == "get_context_usage":
            ok_ctrl(req_id, {
                "categories": [
                    {"name": "System prompt", "tokens": 2400},
                    {"name": "Messages", "tokens": 5600}
                ],
                "totalTokens": 8000,
                "maxTokens": 200000
            })
        elif sub in ("set_model", "set_permission_mode", "set_effort"):
            ok_ctrl(req_id, {"ok": True})
        elif sub == "interrupt":
            ok_ctrl(req_id, {"interrupted": True})
            emit({
                "type": "result",
                "subtype": "success",
                "is_error": False,
                "session_id": "claude_sess_001",
                "result": "Interrupted cleanly",
                "total_cost_usd": 0.02,
                "usage": {"input_tokens": 500, "output_tokens": 50}
            })
        elif sub == "stop_task":
            task_id = req["task_id"]
            ok_ctrl(req_id, {"stopped": task_id})
            emit({
                "type": "system",
                "subtype": "task_notification",
                "task_id": task_id,
                "status": "cancelled",
                "summary": "Stopped by user"
            })

    elif mtype == "user":
        content = msg["message"]["content"]
        if content == "run full flow":
            # 1. Hook callback must be auto-replied without hanging
            emit({
                "type": "control_request",
                "request_id": "cli_hook_1",
                "request": {"subtype": "hook_callback", "callback_id": "pre_prompt"}
            })
            hook_reply = json.loads(sys.stdin.readline())
            assert hook_reply["response"]["response"]["continue"] is True

            # 2. Stream thinking + text
            emit({
                "type": "stream_event",
                "event": {
                    "type": "message_start",
                    "message": {
                        "id": "msg_turn_1",
                        "usage": {"input_tokens": 1200, "cache_read_input_tokens": 300, "output_tokens": 0}
                    }
                }
            })
            emit({
                "type": "stream_event",
                "event": {"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": ""}}
            })
            emit({
                "type": "stream_event",
                "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "Planning edits."}}
            })
            emit({"type": "stream_event", "event": {"type": "content_block_stop", "index": 0}})
            emit({
                "type": "stream_event",
                "event": {"type": "content_block_start", "index": 1, "content_block": {"type": "text", "text": ""}}
            })
            emit({
                "type": "stream_event",
                "event": {"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": "Working on it."}}
            })
            emit({"type": "stream_event", "event": {"type": "content_block_stop", "index": 1}})

            # 3. AskUserQuestion roundtrip
            emit({
                "type": "control_request",
                "request_id": "cli_ask_1",
                "request": {
                    "subtype": "can_use_tool",
                    "tool_name": "AskUserQuestion",
                    "input": {
                        "questions": [{
                            "header": "Target",
                            "question": "Pick target?",
                            "multiSelect": False,
                            "options": [
                                {"label": "Debug", "description": "Fast compile"},
                                {"label": "Release", "description": "Optimized"}
                            ]
                        }]
                    }
                }
            })
            ask_reply = json.loads(sys.stdin.readline())
            assert ask_reply["response"]["response"]["behavior"] == "allow"
            assert ask_reply["response"]["response"]["updatedInput"]["answers"]["Pick target?"] == "Release"

            # 4. Permission roundtrip with Edit diff
            emit({
                "type": "assistant",
                "message": {
                    "id": "msg_turn_1",
                    "content": [
                        {"type": "thinking", "thinking": "Planning edits."},
                        {"type": "text", "text": "Working on it."},
                        {
                            "type": "tool_use",
                            "id": "toolu_edit_9",
                            "name": "Edit",
                            "input": {"file_path": "/tmp/a.rs", "old_string": "foo", "new_string": "bar"}
                        }
                    ]
                }
            })
            emit({
                "type": "control_request",
                "request_id": "cli_perm_1",
                "request": {
                    "subtype": "can_use_tool",
                    "tool_name": "Edit",
                    "tool_use_id": "toolu_edit_9",
                    "input": {"file_path": "/tmp/a.rs", "old_string": "foo", "new_string": "bar"}
                }
            })
            perm_reply = json.loads(sys.stdin.readline())
            assert perm_reply["response"]["response"]["behavior"] == "allow"

            emit({
                "type": "user",
                "message": {
                    "role": "user",
                    "content": [{
                        "type": "tool_result",
                        "tool_use_id": "toolu_edit_9",
                        "content": "Edited ok",
                        "is_error": False
                    }]
                }
            })

            # 5. ExitPlanMode roundtrip
            emit({
                "type": "control_request",
                "request_id": "cli_plan_1",
                "request": {
                    "subtype": "can_use_tool",
                    "tool_name": "ExitPlanMode",
                    "input": {"plan": "Step 1: ship"}
                }
            })
            plan_reply = json.loads(sys.stdin.readline())
            assert plan_reply["response"]["response"]["behavior"] == "allow"

            # 6. Subagent lifecycle + parent_tool_use_id routing
            emit({
                "type": "assistant",
                "message": {
                    "id": "msg_turn_1b",
                    "content": [{
                        "type": "tool_use",
                        "id": "toolu_sub_7",
                        "name": "Agent",
                        "input": {"description": "Check tests", "subagent_type": "Explore"}
                    }]
                }
            })
            emit({
                "type": "system",
                "subtype": "task_started",
                "task_id": "task_xyz",
                "tool_use_id": "toolu_sub_7",
                "description": "Check tests",
                "agent_type": "Explore"
            })
            emit({
                "type": "stream_event",
                "parent_tool_use_id": "toolu_sub_7",
                "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Subagent log"}}
            })
            emit({
                "type": "system",
                "subtype": "task_progress",
                "task_id": "task_xyz",
                "summary": "Scanning crate",
                "usage": {"total_tokens": 300, "tool_uses": 2}
            })

            # 7. Rate limit event + prompt suggestion + result
            emit({
                "type": "rate_limit_event",
                "rate_limit_info": {
                    "status": "allowed",
                    "overageStatus": "allowed",
                    "unifiedWindows": {
                        "five_hour": {"utilization": 0.42, "resetsAt": 1735490000},
                        "seven_day": {"utilization": 0.15, "resetsAt": 1736000000}
                    }
                }
            })
            emit({
                "type": "prompt_suggestion",
                "suggestion": "Run cargo test"
            })
            emit({
                "type": "result",
                "subtype": "success",
                "is_error": False,
                "session_id": "claude_sess_001",
                "result": "Completed turn 1",
                "total_cost_usd": 0.0123,
                "usage": {
                    "input_tokens": 1200,
                    "cache_read_input_tokens": 300,
                    "output_tokens": 200
                },
                "modelUsage": {
                    "claude-sonnet-4-6": {"costUSD": 0.0123, "contextWindow": 200000}
                }
            })
"#;

        let script = TempExecutable::new("full", mock_script);
        let cfg = DriverLaunchConfig {
            provider: AgentProviderId::Claude,
            cwd: "/tmp".into(),
            model: Some("claude-sonnet-4-6".into()),
            mode: Some("manual".into()),
            effort: Some("high".into()),
            resume_external_id: None,
            binary_override: Some(script.path.clone()),
        };

        let mut handle = spawn(cfg).await.expect("spawn mock claude");

        // Wait for SessionReady
        let boot_events = recv_until(&mut handle.event_rx, |ev| {
            matches!(ev, DriverEvent::SessionReady { .. })
        })
        .await;
        let ready = boot_events
            .iter()
            .find_map(|ev| match ev {
                DriverEvent::SessionReady {
                    external_session_id,
                    capabilities,
                    config_options,
                    commands,
                    ..
                } => Some((external_session_id, capabilities, config_options, commands)),
                _ => None,
            })
            .expect("SessionReady emitted");
        assert_eq!(ready.0.as_deref(), Some("claude_sess_001"));
        assert!(ready.1.supports_thinking);
        assert!(ready.1.supports_subagents);
        assert!(ready.1.supports_context_breakdown);
        assert_eq!(ready.2.len(), 3);
        assert_eq!(ready.3.len(), 1);
        assert_eq!(ready.3[0].name, "compact");

        // Send prompt
        let (ptx, prx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::SendPrompt {
                text: "run full flow".into(),
                attachments: Vec::new(),
                steer: false,
                reply: ptx,
            })
            .await
            .unwrap();
        prx.await.unwrap().unwrap();

        // Receive streaming thinking/text until AskUserQuestion arrives
        let ask_evs = recv_until(&mut handle.event_rx, |ev| {
            matches!(
                ev,
                DriverEvent::InteractionRequested(i) if i.kind == InteractionKind::Question
            )
        })
        .await;
        assert!(ask_evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::MessageAppend {
                kind: AgentBlockKind::Thinking,
                delta,
                ..
            } if delta == "Planning edits."
        )));
        assert!(ask_evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::MessageAppend {
                kind: AgentBlockKind::Text,
                delta,
                ..
            } if delta == "Working on it."
        )));

        let ask_inter = ask_evs
            .iter()
            .find_map(|ev| match ev {
                DriverEvent::InteractionRequested(i) => Some(i.clone()),
                _ => None,
            })
            .unwrap();
        let mut ans = BTreeMap::new();
        ans.insert(ask_inter.questions[0].id.clone(), vec!["Release".into()]);
        let (rtx, rrx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::RespondInteraction {
                reply_payload: InteractionReply {
                    request_id: ask_inter.request_id,
                    selected_option_id: None,
                    answers: ans,
                    free_text: None,
                    allow: true,
                },
                reply: rtx,
            })
            .await
            .unwrap();
        rrx.await.unwrap().unwrap();

        // Next: Permission prompt for Edit tool with diff
        let perm_evs = recv_until(&mut handle.event_rx, |ev| {
            matches!(
                ev,
                DriverEvent::InteractionRequested(i) if i.kind == InteractionKind::Permission
            )
        })
        .await;
        let perm_inter = perm_evs
            .iter()
            .find_map(|ev| match ev {
                DriverEvent::InteractionRequested(i) if i.kind == InteractionKind::Permission => {
                    Some(i.clone())
                }
                _ => None,
            })
            .unwrap();
        assert_eq!(perm_inter.tool_name.as_deref(), Some("Edit"));
        assert_eq!(perm_inter.diff.as_ref().unwrap().path, "/tmp/a.rs");

        let (rtx, rrx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::RespondInteraction {
                reply_payload: InteractionReply {
                    request_id: perm_inter.request_id,
                    selected_option_id: Some("allow".into()),
                    answers: BTreeMap::new(),
                    free_text: None,
                    allow: true,
                },
                reply: rtx,
            })
            .await
            .unwrap();
        rrx.await.unwrap().unwrap();

        // Next: ExitPlanMode approval
        let plan_evs = recv_until(&mut handle.event_rx, |ev| {
            matches!(
                ev,
                DriverEvent::InteractionRequested(i) if i.kind == InteractionKind::PlanApproval
            )
        })
        .await;
        let plan_inter = plan_evs
            .iter()
            .find_map(|ev| match ev {
                DriverEvent::InteractionRequested(i) if i.kind == InteractionKind::PlanApproval => {
                    Some(i.clone())
                }
                _ => None,
            })
            .unwrap();
        let (rtx, rrx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::RespondInteraction {
                reply_payload: InteractionReply {
                    request_id: plan_inter.request_id,
                    selected_option_id: Some("allow".into()),
                    answers: BTreeMap::new(),
                    free_text: None,
                    allow: true,
                },
                reply: rtx,
            })
            .await
            .unwrap();
        rrx.await.unwrap().unwrap();

        // Wait through subagent events, rate_limit_event, result, and auto get_context_usage breakdown
        let turn_evs = recv_until(
            &mut handle.event_rx,
            |ev| matches!(ev, DriverEvent::UsageUpdated(u) if !u.breakdown.is_empty()),
        )
        .await;

        // Verify tool completion, subagent routing, quota, prompt suggestions, cost & breakdown
        assert!(turn_evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                call_id,
                category: ToolCategory::Subagent,
                child_node_id: Some(cid),
                ..
            }) if call_id == "toolu_sub_7" && cid == "toolu_sub_7"
        )));
        assert!(turn_evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::MessageAppend { node_id, delta, .. }
                if node_id == "toolu_sub_7" && delta == "Subagent log"
        )));
        assert!(turn_evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::SubagentUpsert(s)
                if s.node_id == "toolu_sub_7" && s.tool_uses == 2
        )));
        assert!(turn_evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::QuotaUpdated(q) if q.buckets.len() == 2
        )));
        assert!(turn_evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::PromptSuggestionsUpdated(s) if s == &vec!["Run cargo test".to_string()]
        )));
        assert!(turn_evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::StatusChanged {
                status: AgentStatus::Done,
                ..
            }
        )));
        assert!(turn_evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::UsageUpdated(u)
                if u.cost_usd == Some(0.0123)
                    && u.context_window == 200_000
                    && u.breakdown.len() == 2
        )));

        // Also check completed Edit tool appeared earlier
        assert!(plan_evs.iter().chain(turn_evs.iter()).any(|ev| matches!(
            ev,
            DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                call_id,
                status: ToolCallStatus::Completed,
                output: Some(out),
                ..
            }) if call_id == "toolu_edit_9" && out == "Edited ok"
        )));

        // RefreshQuota returns cached 2 buckets
        let (qtx, qrx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::RefreshQuota { reply: qtx })
            .await
            .unwrap();
        let quota = qrx.await.unwrap().unwrap();
        assert_eq!(quota.buckets.len(), 2);

        // SetConfig model -> updates ConfigOptionsUpdated
        let (ctx, crx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::SetConfig {
                option_id: "model".into(),
                value: "claude-opus-4-6".into(),
                reply: ctx,
            })
            .await
            .unwrap();
        crx.await.unwrap().unwrap();
        let cfg_evs = recv_until(&mut handle.event_rx, |ev| {
            matches!(ev, DriverEvent::ConfigOptionsUpdated(_))
        })
        .await;
        assert!(cfg_evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::ConfigOptionsUpdated(opts)
                if opts.iter().any(|o| o.id == "model" && o.current_value == "claude-opus-4-6")
        )));

        // SetConfig mode -> set_permission_mode
        let (mtx, mrx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::SetConfig {
                option_id: "mode".into(),
                value: "acceptEdits".into(),
                reply: mtx,
            })
            .await
            .unwrap();
        mrx.await.unwrap().unwrap();
        let mode_evs = recv_until(&mut handle.event_rx, |ev| {
            matches!(ev, DriverEvent::ConfigOptionsUpdated(_))
        })
        .await;
        assert!(mode_evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::ConfigOptionsUpdated(opts)
                if opts.iter().any(|o| o.id == "mode" && o.current_value == "acceptEdits")
        )));

        // SetConfig effort -> set_effort
        let (etx, erx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::SetConfig {
                option_id: "effort".into(),
                value: "xhigh".into(),
                reply: etx,
            })
            .await
            .unwrap();
        erx.await.unwrap().unwrap();
        let eff_evs = recv_until(&mut handle.event_rx, |ev| {
            matches!(ev, DriverEvent::ConfigOptionsUpdated(_))
        })
        .await;
        assert!(eff_evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::ConfigOptionsUpdated(opts)
                if opts.iter().any(|o| o.id == "effort" && o.current_value == "xhigh")
        )));

        // CancelTurn for subagent -> sends stop_task with mapped task_id ("task_xyz")
        let (stx, srx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::CancelTurn {
                subagent_node_id: Some("toolu_sub_7".into()),
                reply: stx,
            })
            .await
            .unwrap();
        srx.await.unwrap().unwrap();
        let stop_evs = recv_until(&mut handle.event_rx, |ev| {
            matches!(
                ev,
                DriverEvent::SubagentUpsert(s)
                    if s.node_id == "toolu_sub_7" && s.status == SubagentStatus::Cancelled
            )
        })
        .await;
        assert!(!stop_evs.is_empty());

        // CancelTurn for root -> sends interrupt
        let (itx, irx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::CancelTurn {
                subagent_node_id: None,
                reply: itx,
            })
            .await
            .unwrap();
        irx.await.unwrap().unwrap();
        let int_evs = recv_until(&mut handle.event_rx, |ev| {
            matches!(
                ev,
                DriverEvent::StatusChanged {
                    status: AgentStatus::Done,
                    summary: Some(s),
                    ..
                } if s == "Interrupted cleanly"
            )
        })
        .await;
        assert!(!int_evs.is_empty());

        // Clean shutdown
        handle.cmd_tx.send(DriverCommand::Shutdown).await.unwrap();
        let exit_evs = recv_until(&mut handle.event_rx, |ev| {
            matches!(ev, DriverEvent::Exited { reason: None })
        })
        .await;
        assert!(!exit_evs.is_empty());
    }

    #[tokio::test]
    async fn effort_falls_back_to_set_max_thinking_tokens() {
        let mock_script = r#"#!/usr/bin/env python3
import sys, json

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    msg = json.loads(line)
    if msg.get("type") != "control_request":
        continue
    req_id = msg["request_id"]
    req = msg["request"]
    sub = req["subtype"]
    if sub == "initialize":
        emit({
            "type": "control_response",
            "response": {
                "subtype": "success",
                "request_id": req_id,
                "response": {
                    "models": [{
                        "value": "claude-sonnet-4-6",
                        "displayName": "Sonnet 4.6",
                        "supportsEffort": True,
                        "supportedEffortLevels": ["low", "medium", "high", "max"]
                    }],
                    "current_permission_mode": "manual"
                }
            }
        })
    elif sub == "set_effort":
        emit({
            "type": "control_response",
            "response": {
                "subtype": "error",
                "request_id": req_id,
                "error": "unknown control_request subtype set_effort"
            }
        })
    elif sub == "set_max_thinking_tokens":
        assert req["max_thinking_tokens"] == 4000, f"unexpected budget: {req}"
        emit({
            "type": "control_response",
            "response": {
                "subtype": "success",
                "request_id": req_id,
                "response": {"ok": True}
            }
        })
"#;
        let script = TempExecutable::new("effort-fallback", mock_script);
        let cfg = DriverLaunchConfig {
            provider: AgentProviderId::Claude,
            cwd: "/tmp".into(),
            model: None,
            mode: None,
            effort: None,
            resume_external_id: None,
            binary_override: Some(script.path.clone()),
        };

        let mut handle = spawn(cfg).await.unwrap();
        let _ = recv_until(&mut handle.event_rx, |ev| {
            matches!(ev, DriverEvent::SessionReady { .. })
        })
        .await;

        let (tx, rx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::SetConfig {
                option_id: "effort".into(),
                value: "low".into(),
                reply: tx,
            })
            .await
            .unwrap();
        rx.await.unwrap().unwrap();

        let evs = recv_until(&mut handle.event_rx, |ev| {
            matches!(
                ev,
                DriverEvent::ConfigOptionsUpdated(opts)
                    if opts.iter().any(|o| o.id == "effort" && o.current_value == "low")
            )
        })
        .await;
        assert!(!evs.is_empty());

        handle.cmd_tx.send(DriverCommand::Shutdown).await.unwrap();
    }

    #[tokio::test]
    async fn standalone_quota_returns_live_push_notice() {
        let q = fetch_quota_standalone().await.unwrap();
        assert!(q.buckets.is_empty());
        assert!(
            q.credits_summary
                .as_deref()
                .unwrap_or("")
                .contains("rate_limit_event")
        );
    }
}

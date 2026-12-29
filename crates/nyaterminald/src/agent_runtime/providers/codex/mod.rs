//! Native OpenAI Codex (`codex app-server --listen stdio://`) agent driver.
//!
//! Speaks Codex JSON-RPC 2.0 v2 natively over stdio with full support for:
//! - Session bootstrap (`initialize`, `initialized`, `thread/start` & `thread/resume`)
//! - Dynamic discovery (`model/list`, `collaborationMode/list`, `skills/list`)
//! - Mid-turn steering (`turn/steer`), cancellation (`turn/interrupt`), and config switching
//! - Multi-agent subagents (`collabAgentToolCall` + non-blocking child `thread/read`)
//! - Interactive server requests (approvals, user input questions, MCP elicitations)
//! - Account quota & rate-limit telemetry (`account/rateLimits/read` & `updated`)

mod mapper;
mod protocol;

use self::mapper::{
    CodexMapper, CodexSessionConfig, PendingServerRequest, build_interaction_rpc_response,
    build_slash_commands, codex_capabilities, is_approval_policy_value, map_rate_limits,
};
use self::protocol::{
    METHOD_COLLABORATION_MODE_LIST, METHOD_INITIALIZE, METHOD_INITIALIZED, METHOD_MODEL_LIST,
    METHOD_RATE_LIMITS_READ, METHOD_REVIEW_START, METHOD_SKILLS_LIST, METHOD_THREAD_COMPACT_START,
    METHOD_THREAD_READ, METHOD_THREAD_RESUME, METHOD_THREAD_START, METHOD_TURN_INTERRUPT,
    METHOD_TURN_START, METHOD_TURN_STEER,
};
use crate::agent_runtime::driver::{
    DriverCommand, DriverEvent, DriverHandle, DriverLaunchConfig, resolve_provider_binary,
};
use crate::agent_runtime::jsonrpc::{StdioJsonRpcClient, StdioRpcIncoming};
use anyhow::{Context, Result, anyhow};
use nyaterminal_proto::{AgentProviderId, AgentQuotaState, ROOT_AGENT_NODE_ID};
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::time::Duration;
use tokio::sync::mpsc;

const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(15);
const DISCOVERY_TIMEOUT: Duration = Duration::from_secs(6);
const THREAD_OP_TIMEOUT: Duration = Duration::from_secs(20);
const TURN_OP_TIMEOUT: Duration = Duration::from_secs(30);
const QUOTA_TIMEOUT: Duration = Duration::from_secs(10);
const THREAD_READ_TIMEOUT: Duration = Duration::from_secs(15);

const DRIVER_CMD_CAP: usize = 64;
const DRIVER_EVENT_CAP: usize = 256;

struct ShutdownGuard {
    client: Option<StdioJsonRpcClient>,
}

impl ShutdownGuard {
    fn new(client: StdioJsonRpcClient) -> Self {
        Self {
            client: Some(client),
        }
    }

    fn disarm(&mut self) {
        self.client = None;
    }
}

impl Drop for ShutdownGuard {
    fn drop(&mut self) {
        if let Some(client) = self.client.take() {
            client.shutdown();
        }
    }
}

fn codex_server_args() -> Vec<String> {
    vec![
        "app-server".to_string(),
        "--listen".to_string(),
        "stdio://".to_string(),
    ]
}

/// Spawns a live OpenAI Codex `codex app-server` session driver.
pub async fn spawn(cfg: DriverLaunchConfig) -> Result<DriverHandle> {
    let bin = resolve_provider_binary(AgentProviderId::Codex, cfg.binary_override.as_ref())
        .ok_or_else(|| anyhow!("`codex` binary not found in PATH"))?;

    let (client, in_rx) =
        StdioJsonRpcClient::spawn(&bin, &codex_server_args(), &cfg.cwd, &[], true)
            .with_context(|| format!("failed to launch `{}` app-server", bin.display()))?;
    let child_pid = client.child_pid();
    let mut guard = ShutdownGuard::new(client.clone());

    // 1. Handshake: initialize -> initialized
    client
        .request(
            METHOD_INITIALIZE,
            protocol::initialize_params(),
            HANDSHAKE_TIMEOUT,
        )
        .await
        .context("Codex `initialize` handshake failed")?;
    client
        .notify(METHOD_INITIALIZED, json!({}))
        .await
        .context("Codex `initialized` notification failed")?;

    // 2. Best-effort capability & catalog discovery (older Codex builds may omit methods).
    let models = match client
        .request(METHOD_MODEL_LIST, json!({}), DISCOVERY_TIMEOUT)
        .await
    {
        Ok(val) => protocol::parse_model_list(&val),
        Err(err) => {
            tracing::debug!(error = %err, "codex `model/list` unavailable; continuing");
            Vec::new()
        }
    };
    let modes = match client
        .request(METHOD_COLLABORATION_MODE_LIST, json!({}), DISCOVERY_TIMEOUT)
        .await
    {
        Ok(val) => protocol::parse_collaboration_mode_list(&val),
        Err(err) => {
            tracing::debug!(error = %err, "codex `collaborationMode/list` unavailable; continuing");
            Vec::new()
        }
    };
    let skills = match client
        .request(
            METHOD_SKILLS_LIST,
            protocol::skills_list_params(&cfg.cwd),
            DISCOVERY_TIMEOUT,
        )
        .await
    {
        Ok(val) => protocol::parse_skills_list(&val),
        Err(err) => {
            tracing::debug!(error = %err, "codex `skills/list` unavailable; continuing");
            Vec::new()
        }
    };
    let initial_quota = match client
        .request(METHOD_RATE_LIMITS_READ, json!({}), DISCOVERY_TIMEOUT)
        .await
    {
        Ok(val) => Some(map_rate_limits(&val)),
        Err(err) => {
            tracing::debug!(error = %err, "codex `account/rateLimits/read` unavailable; continuing");
            None
        }
    };

    let requested_policy = cfg.mode.as_deref().filter(|m| is_approval_policy_value(m));

    // 3. Start a new thread or resume an existing external thread ID.
    let (thread_result, is_resume) = match cfg
        .resume_external_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        Some(ext_id) => {
            let params = protocol::thread_resume_params(
                ext_id,
                &cfg.cwd,
                cfg.model.as_deref(),
                requested_policy,
            );
            let res = client
                .request(METHOD_THREAD_RESUME, params, THREAD_OP_TIMEOUT)
                .await
                .with_context(|| format!("Codex `thread/resume` failed for '{ext_id}'"))?;
            (res, true)
        }
        None => {
            let params =
                protocol::thread_start_params(&cfg.cwd, cfg.model.as_deref(), requested_policy);
            let res = client
                .request(METHOD_THREAD_START, params, THREAD_OP_TIMEOUT)
                .await
                .context("Codex `thread/start` failed")?;
            (res, false)
        }
    };

    let bootstrap =
        protocol::parse_thread_bootstrap(&thread_result, cfg.resume_external_id.as_deref())
            .ok_or_else(|| anyhow!("Codex thread response missing `thread.id`"))?;

    let session_config = CodexSessionConfig::new(
        models,
        modes,
        cfg.model.clone().or(bootstrap.model.clone()),
        cfg.effort.clone().or(bootstrap.effort.clone()),
        cfg.mode.clone(),
        requested_policy
            .map(str::to_string)
            .or(bootstrap.approval_policy.clone()),
    );
    let commands = build_slash_commands(&skills);
    let mut mapper = CodexMapper::new(bootstrap.thread_id.clone());

    let mut initial_events = Vec::new();
    initial_events.push(DriverEvent::SessionReady {
        external_session_id: Some(bootstrap.thread_id.clone()),
        title: bootstrap.title.clone(),
        capabilities: codex_capabilities(),
        config_options: session_config.build_config_options(),
        commands,
    });
    if let Some(quota) = initial_quota {
        initial_events.push(DriverEvent::QuotaUpdated(quota));
    }
    if is_resume {
        let resumed_items = mapper.map_thread_snapshot(&bootstrap.thread_value, false);
        initial_events.extend(resumed_items);
    }

    let (cmd_tx, cmd_rx) = mpsc::channel(DRIVER_CMD_CAP);
    let (event_tx, event_rx) = mpsc::channel(DRIVER_EVENT_CAP);

    guard.disarm();
    tokio::spawn(run_codex_driver_loop(
        client,
        in_rx,
        cmd_rx,
        event_tx,
        mapper,
        session_config,
        initial_events,
    ));

    Ok(DriverHandle {
        cmd_tx,
        event_rx,
        child_pid,
    })
}

/// Standalone account quota query: launches a short-lived `codex app-server`,
/// initializes, reads `account/rateLimits/read`, and terminates cleanly.
pub async fn fetch_quota(binary_override: Option<&PathBuf>) -> Result<AgentQuotaState> {
    let bin = resolve_provider_binary(AgentProviderId::Codex, binary_override)
        .ok_or_else(|| anyhow!("`codex` binary not found in PATH"))?;
    let cwd = std::env::current_dir()
        .unwrap_or_else(|_| std::env::temp_dir())
        .display()
        .to_string();

    let (client, _in_rx) =
        StdioJsonRpcClient::spawn(&bin, &codex_server_args(), &cwd, &[], true)
            .with_context(|| format!("failed to launch `{}` for quota query", bin.display()))?;
    let _guard = ShutdownGuard::new(client.clone());

    client
        .request(
            METHOD_INITIALIZE,
            protocol::initialize_params(),
            HANDSHAKE_TIMEOUT,
        )
        .await
        .context("Codex `initialize` failed during quota query")?;
    client
        .notify(METHOD_INITIALIZED, json!({}))
        .await
        .context("Codex `initialized` notification failed during quota query")?;

    let val = client
        .request(METHOD_RATE_LIMITS_READ, json!({}), QUOTA_TIMEOUT)
        .await
        .context("Codex `account/rateLimits/read` failed")?;

    Ok(map_rate_limits(&val))
}

async fn run_codex_driver_loop(
    client: StdioJsonRpcClient,
    mut in_rx: mpsc::Receiver<StdioRpcIncoming>,
    mut cmd_rx: mpsc::Receiver<DriverCommand>,
    event_tx: mpsc::Sender<DriverEvent>,
    mut mapper: CodexMapper,
    mut session_config: CodexSessionConfig,
    initial_events: Vec<DriverEvent>,
) {
    let _guard = ShutdownGuard::new(client.clone());

    for ev in initial_events {
        if event_tx.send(ev).await.is_err() {
            return;
        }
    }

    let mut pending_requests: HashMap<String, PendingServerRequest> = HashMap::new();
    let (thread_read_tx, mut thread_read_rx) = mpsc::channel::<(String, Result<Value, String>)>(32);
    let mut in_flight_thread_reads: HashSet<String> = HashSet::new();
    let mut pending_thread_rereads: HashSet<String> = HashSet::new();

    loop {
        tokio::select! {
            maybe_cmd = cmd_rx.recv() => {
                let Some(cmd) = maybe_cmd else {
                    break;
                };
                match cmd {
                    DriverCommand::SendPrompt { text, attachments, steer, reply } => {
                        let result = handle_send_prompt(
                            &client,
                            &mut mapper,
                            &session_config,
                            &text,
                            &attachments,
                            steer,
                        ).await;
                        if result.is_ok() {
                            let _ = event_tx
                                .send(DriverEvent::UserPromptAccepted { text, steer })
                                .await;
                        }
                        let _ = reply.send(result);
                    }
                    DriverCommand::RespondInteraction { reply_payload, reply } => {
                        let req_id = reply_payload.request_id.clone();
                        let Some(pending) = pending_requests.remove(&req_id) else {
                            let _ = reply.send(Err(format!(
                                "interaction '{req_id}' is not pending or already resolved"
                            )));
                            continue;
                        };
                        let rpc_result = build_interaction_rpc_response(&pending, &reply_payload);
                        match client.respond(pending.rpc_id, rpc_result).await {
                            Ok(()) => {
                                let _ = event_tx
                                    .send(DriverEvent::InteractionResolved { request_id: req_id })
                                    .await;
                                let _ = reply.send(Ok(()));
                            }
                            Err(err) => {
                                let _ = reply.send(Err(err.to_string()));
                            }
                        }
                    }
                    DriverCommand::SetConfig { option_id, value, reply } => {
                        match session_config.set_config(&option_id, value) {
                            Ok(updated_opts) => {
                                let _ = event_tx
                                    .send(DriverEvent::ConfigOptionsUpdated(updated_opts))
                                    .await;
                                let _ = reply.send(Ok(()));
                            }
                            Err(msg) => {
                                let _ = reply.send(Err(msg));
                            }
                        }
                    }
                    DriverCommand::CancelTurn { subagent_node_id, reply } => {
                        let target_tid = match subagent_node_id
                            .as_deref()
                            .map(str::trim)
                            .filter(|s| !s.is_empty() && *s != ROOT_AGENT_NODE_ID)
                        {
                            Some(child) => child.to_string(),
                            None => mapper.root_thread_id().to_string(),
                        };
                        if let Some(turn_id) = mapper.active_turn_id(&target_tid).map(str::to_string) {
                            let params = protocol::turn_interrupt_params(&target_tid, &turn_id);
                            let res = client
                                .request(METHOD_TURN_INTERRUPT, params, TURN_OP_TIMEOUT)
                                .await
                                .map(|_| ())
                                .map_err(|e| e.to_string());
                            let _ = reply.send(res);
                        } else {
                            let _ = reply.send(Ok(()));
                        }
                    }
                    DriverCommand::RefreshQuota { reply } => {
                        let client_bg = client.clone();
                        let ev_tx = event_tx.clone();
                        tokio::spawn(async move {
                            match client_bg
                                .request(METHOD_RATE_LIMITS_READ, json!({}), QUOTA_TIMEOUT)
                                .await
                            {
                                Ok(val) => {
                                    let quota = map_rate_limits(&val);
                                    let _ = ev_tx.send(DriverEvent::QuotaUpdated(quota.clone())).await;
                                    let _ = reply.send(Ok(quota));
                                }
                                Err(err) => {
                                    let _ = reply.send(Err(err.to_string()));
                                }
                            }
                        });
                    }
                    DriverCommand::Shutdown => {
                        client.shutdown();
                        let _ = event_tx.send(DriverEvent::Exited { reason: None }).await;
                        return;
                    }
                }
            }
            maybe_in = in_rx.recv() => {
                let Some(incoming) = maybe_in else {
                    let _ = event_tx.send(DriverEvent::Exited {
                        reason: Some("Codex app-server closed unexpectedly".into()),
                    }).await;
                    return;
                };
                match incoming {
                    StdioRpcIncoming::Notification { method, params } => {
                        let mapped = mapper.map_notification(&method, &params);
                        if let Some(resolved_id) = mapped.resolved_request_id {
                            pending_requests.remove(&resolved_id);
                        }
                        for ev in mapped.events {
                            if event_tx.send(ev).await.is_err() {
                                return;
                            }
                        }
                        for child_tid in mapped.child_threads_to_read {
                            if in_flight_thread_reads.insert(child_tid.clone()) {
                                spawn_child_thread_read(
                                    client.clone(),
                                    child_tid,
                                    thread_read_tx.clone(),
                                );
                            } else {
                                pending_thread_rereads.insert(child_tid);
                            }
                        }
                    }
                    StdioRpcIncoming::ServerRequest { id, method, params } => {
                        if let Some((interaction, pending)) =
                            mapper.map_server_request(id.clone(), &method, &params)
                        {
                            pending_requests.insert(interaction.request_id.clone(), pending);
                            if event_tx
                                .send(DriverEvent::InteractionRequested(interaction))
                                .await
                                .is_err()
                            {
                                return;
                            }
                        } else {
                            tracing::debug!(method = %method, "unsupported Codex server request");
                            let _ = client
                                .respond_error(
                                    id,
                                    -32601,
                                    &format!("unsupported server request method `{method}`"),
                                )
                                .await;
                        }
                    }
                    StdioRpcIncoming::RawJson(val) => {
                        tracing::debug!(value = %val, "ignoring raw non-JSON-RPC line from codex");
                    }
                    StdioRpcIncoming::Exited { stderr_tail } => {
                        let reason = if stderr_tail.trim().is_empty() {
                            Some("Codex app-server exited".to_string())
                        } else {
                            Some(format!("Codex app-server exited: {}", stderr_tail.trim()))
                        };
                        let _ = event_tx.send(DriverEvent::Exited { reason }).await;
                        return;
                    }
                }
            }
            maybe_read = thread_read_rx.recv() => {
                if let Some((child_tid, res)) = maybe_read {
                    in_flight_thread_reads.remove(&child_tid);
                    match res {
                        Ok(val) => {
                            let events = mapper.map_thread_snapshot(&val, true);
                            for ev in events {
                                if event_tx.send(ev).await.is_err() {
                                    return;
                                }
                            }
                        }
                        Err(err) => {
                            tracing::debug!(
                                child_thread_id = %child_tid,
                                error = %err,
                                "child `thread/read` failed; continuing"
                            );
                        }
                    }
                    if pending_thread_rereads.remove(&child_tid)
                        && in_flight_thread_reads.insert(child_tid.clone())
                    {
                        spawn_child_thread_read(
                            client.clone(),
                            child_tid,
                            thread_read_tx.clone(),
                        );
                    }
                }
            }
        }
    }
}

fn spawn_child_thread_read(
    client: StdioJsonRpcClient,
    child_tid: String,
    tx: mpsc::Sender<(String, Result<Value, String>)>,
) {
    tokio::spawn(async move {
        let params = protocol::thread_read_params(&child_tid, true);
        let res = client
            .request(METHOD_THREAD_READ, params, THREAD_READ_TIMEOUT)
            .await
            .map_err(|e| e.to_string());
        let _ = tx.send((child_tid, res)).await;
    });
}

async fn handle_send_prompt(
    client: &StdioJsonRpcClient,
    mapper: &mut CodexMapper,
    session_config: &CodexSessionConfig,
    text: &str,
    attachments: &[nyaterminal_proto::AgentAttachment],
    steer: bool,
) -> Result<(), String> {
    let input = protocol::build_user_inputs(text, attachments);
    if input.is_empty() {
        return Err("prompt input cannot be empty".to_string());
    }

    let root_tid = mapper.root_thread_id().to_string();

    if steer && let Some(active_turn_id) = mapper.active_turn_id(&root_tid).map(str::to_string) {
        let params = protocol::turn_steer_params(&root_tid, &active_turn_id, input);
        client
            .request(METHOD_TURN_STEER, params, TURN_OP_TIMEOUT)
            .await
            .map(|_| ())
            .map_err(|e| e.to_string())?;
        return Ok(());
    }

    // Native slash-command fast paths for built-in `/compact` and `/review` (with fallback to turn/start).
    if attachments.is_empty() {
        let trimmed = text.trim();
        if trimmed == "/compact" {
            let params = protocol::thread_compact_params(&root_tid);
            if client
                .request(METHOD_THREAD_COMPACT_START, params, DISCOVERY_TIMEOUT)
                .await
                .is_ok()
            {
                return Ok(());
            }
        } else if trimmed == "/review" || trimmed.starts_with("/review ") {
            let rest = trimmed.strip_prefix("/review").map(str::trim);
            let params = protocol::review_start_params(&root_tid, rest);
            if let Ok(res) = client
                .request(METHOD_REVIEW_START, params, DISCOVERY_TIMEOUT)
                .await
            {
                if let Some(turn_id) = protocol::extract_turn_id(&res) {
                    mapper.set_active_turn(&root_tid, turn_id);
                }
                return Ok(());
            }
        }
    }

    let collab_mode = session_config.collaboration_mode_selection();
    let params = protocol::turn_start_params(
        &root_tid,
        input,
        session_config.selected_model(),
        session_config.selected_effort(),
        session_config.selected_approval_policy(),
        collab_mode.as_ref(),
    );
    let res = client
        .request(METHOD_TURN_START, params, TURN_OP_TIMEOUT)
        .await
        .map_err(|e| e.to_string())?;
    if let Some(turn_id) = protocol::extract_turn_id(&res) {
        mapper.set_active_turn(&root_tid, turn_id);
    }
    Ok(())
}

// ── Integration Tests (Mock `python3` Codex App-Server) ──────────────────────

#[cfg(test)]
mod tests {
    use super::*;
    use nyaterminal_proto::{
        AgentBlockKind, AgentConfigCategory, AgentStatus, AgentTimelineItem, InteractionKind,
        InteractionReply, SubagentStatus, ToolCallStatus, ToolCategory,
    };
    use std::collections::BTreeMap;
    #[cfg(unix)]
    use std::os::unix::fs::PermissionsExt;
    use tokio::sync::oneshot;

    struct TempMockScript {
        path: PathBuf,
    }

    impl TempMockScript {
        fn new(name: &str, body: &str) -> Self {
            let path = std::env::temp_dir().join(format!(
                "nyaterminal_codex_mock_{}_{}.py",
                name,
                ulid::Ulid::new()
            ));
            let content = format!("#!/usr/bin/env python3\n{body}\n");
            std::fs::write(&path, content).expect("write mock python script");
            #[cfg(unix)]
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755))
                .expect("chmod mock script");
            Self { path }
        }
    }

    impl Drop for TempMockScript {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.path);
        }
    }

    async fn recv_until<F>(rx: &mut mpsc::Receiver<DriverEvent>, mut pred: F) -> Vec<DriverEvent>
    where
        F: FnMut(&DriverEvent) -> bool,
    {
        let mut seen = Vec::new();
        let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
        loop {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            let ev = tokio::time::timeout(remaining, rx.recv())
                .await
                .expect("timed out waiting for DriverEvent")
                .expect("driver event stream closed prematurely");
            let matched = pred(&ev);
            seen.push(ev);
            if matched {
                return seen;
            }
        }
    }

    #[tokio::test]
    async fn full_codex_app_server_lifecycle_steer_subagents_approvals_and_quota() {
        let script = TempMockScript::new(
            "full",
            r#"
import sys, json

assert sys.argv[1:] == ["app-server", "--listen", "stdio://"], f"bad argv: {sys.argv}"

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

def reply(req_id, result):
    send({"jsonrpc": "2.0", "id": req_id, "result": result})

def notif(method, params):
    send({"jsonrpc": "2.0", "method": method, "params": params})

def server_req(req_id, method, params):
    send({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params})

seen_turn_start = None
seen_steer = None
seen_interrupt = None

for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get("method")
    req_id = msg.get("id")
    params = msg.get("params") or {}

    if method == "initialize":
        assert params["clientInfo"]["name"] == "nyaterminal"
        assert params["capabilities"]["experimentalApi"] is True
        reply(req_id, {"userAgent": "codex-mock/0.1"})
    elif method == "initialized":
        continue
    elif method == "model/list":
        reply(req_id, {
            "data": [{
                "id": "gpt-5.3-codex",
                "model": "gpt-5.3-codex",
                "displayName": "GPT-5.3 Codex",
                "isDefault": True,
                "defaultReasoningEffort": "medium",
                "supportedReasoningEfforts": [
                    {"reasoningEffort": "low"},
                    {"reasoningEffort": "medium"},
                    {"reasoningEffort": "high"},
                    {"reasoningEffort": "xhigh"}
                ]
            }]
        })
    elif method == "collaborationMode/list":
        reply(req_id, {
            "data": [
                {"name": "Default", "mode": "default", "model": "gpt-5.3-codex", "reasoning_effort": "medium"},
                {"name": "Plan", "mode": "plan", "model": "gpt-5.3-codex", "reasoning_effort": "high"}
            ]
        })
    elif method == "skills/list":
        reply(req_id, {
            "data": [{
                "cwd": params["cwds"][0],
                "skills": [{"name": "audit", "description": "Run security audit", "enabled": True}]
            }]
        })
    elif method == "account/rateLimits/read":
        reply(req_id, {
            "rateLimits": {
                "limitId": "codex",
                "limitName": "Codex",
                "primary": {"usedPercent": 20, "windowDurationMins": 300, "resetsAt": 1735689600},
                "secondary": {"usedPercent": 5, "windowDurationMins": 10080, "resetsAt": 1736208000},
                "credits": {"hasCredits": True, "unlimited": False, "balance": "12.00"},
                "planType": "plus"
            }
        })
    elif method == "thread/start":
        reply(req_id, {
            "thread": {"id": "thr_root_1", "cwd": params["cwd"], "turns": []},
            "model": "gpt-5.3-codex",
            "approvalPolicy": "on-request",
            "reasoningEffort": "medium"
        })
    elif method == "turn/start":
        seen_turn_start = params
        assert params["threadId"] == "thr_root_1"
        assert params["effort"] == "high"
        assert params["collaborationMode"]["mode"] == "plan"
        reply(req_id, {"turn": {"id": "turn_1", "status": "inProgress", "items": []}})
        notif("turn/started", {"threadId": "thr_root_1", "turn": {"id": "turn_1", "status": "inProgress"}})
        notif("item/started", {"threadId": "thr_root_1", "item": {"type": "reasoning", "id": "rs_1", "summary": []}})
        notif("item/reasoning/summaryTextDelta", {"threadId": "thr_root_1", "itemId": "rs_1", "delta": "Checking tests"})
        notif("item/completed", {"threadId": "thr_root_1", "item": {"type": "reasoning", "id": "rs_1", "summary": ["Checking tests"]}})
        notif("item/started", {"threadId": "thr_root_1", "item": {"type": "commandExecution", "id": "cmd_1", "command": "cargo check", "cwd": "/tmp", "status": "inProgress"}})
        notif("item/commandExecution/outputDelta", {"threadId": "thr_root_1", "itemId": "cmd_1", "delta": "Compiling...\n"})
        server_req(501, "item/commandExecution/requestApproval", {
            "threadId": "thr_root_1",
            "turnId": "turn_1",
            "itemId": "cmd_1",
            "command": "cargo check",
            "cwd": "/tmp",
            "reason": "Run workspace check"
        })
    elif method == "turn/steer":
        seen_steer = params
        assert params["threadId"] == "thr_root_1"
        assert params["expectedTurnId"] == "turn_1"
        reply(req_id, {"turnId": "turn_1"})
        notif("item/started", {"threadId": "thr_root_1", "item": {
            "type": "fileChange",
            "id": "fc_1",
            "changes": [{"path": "src/app.rs", "kind": {"type": "update"}, "diff": "@@ -1 +1 @@\n-old\n+new"}],
            "status": "completed"
        }})
        notif("turn/diff/updated", {
            "threadId": "thr_root_1",
            "turnId": "turn_1",
            "diff": "diff --git a/src/app.rs b/src/app.rs\n--- a/src/app.rs\n+++ b/src/app.rs\n@@ -1 +1 @@\n-old\n+new\n"
        })
        notif("item/completed", {"threadId": "thr_root_1", "item": {
            "type": "collabAgentToolCall",
            "id": "collab_1",
            "tool": "spawnAgent",
            "status": "completed",
            "senderThreadId": "thr_root_1",
            "receiverThreadIds": ["thr_child_9"],
            "prompt": "Inspect logs",
            "agentsStates": {
                "thr_child_9": {"status": "completed", "nickname": "Log Watcher", "role": "explorer", "message": "All clean"}
            }
        }})
        notif("thread/tokenUsage/updated", {
            "threadId": "thr_child_9",
            "tokenUsage": {
                "total": {"totalTokens": 900, "inputTokens": 700, "cachedInputTokens": 100, "outputTokens": 200, "reasoningOutputTokens": 50},
                "last": {"totalTokens": 900, "inputTokens": 700, "cachedInputTokens": 100, "outputTokens": 200, "reasoningOutputTokens": 50}
            }
        })
        server_req(502, "item/tool/requestUserInput", {
            "threadId": "thr_root_1",
            "turnId": "turn_1",
            "itemId": "q_1",
            "questions": [{
                "id": "confirm",
                "header": "Proceed",
                "question": "Apply patch?",
                "options": [{"label": "Yes"}, {"label": "No"}]
            }]
        })
    elif method == "thread/read":
        assert params["threadId"] == "thr_child_9"
        assert params["includeTurns"] is True
        reply(req_id, {
            "thread": {
                "id": "thr_child_9",
                "agentNickname": "Log Watcher",
                "agentRole": "explorer",
                "status": {"type": "idle"},
                "turns": [{
                    "id": "child_turn_1",
                    "status": "completed",
                    "items": [{
                        "type": "agentMessage",
                        "id": "child_msg_1",
                        "text": "Child log analysis complete"
                    }]
                }]
            }
        })
    elif method == "turn/interrupt":
        seen_interrupt = params
        assert params["threadId"] == "thr_root_1"
        assert params["turnId"] == "turn_1"
        reply(req_id, {})
        notif("turn/completed", {"threadId": "thr_root_1", "turn": {"id": "turn_1", "status": "interrupted"}})
    elif method is None and req_id == 501:
        assert msg["result"] == {"decision": "accept"}, f"bad approval reply: {msg}"
        notif("item/completed", {"threadId": "thr_root_1", "item": {
            "type": "commandExecution",
            "id": "cmd_1",
            "command": "cargo check",
            "cwd": "/tmp",
            "status": "completed",
            "exitCode": 0,
            "aggregatedOutput": "Compiling...\nFinished\n"
        }})
    elif method is None and req_id == 502:
        assert msg["result"] == {"answers": {"confirm": {"answers": ["Yes"]}}}, f"bad user input reply: {msg}"
        notif("thread/tokenUsage/updated", {
            "threadId": "thr_root_1",
            "tokenUsage": {
                "total": {"totalTokens": 4000, "inputTokens": 3000, "cachedInputTokens": 800, "outputTokens": 1000, "reasoningOutputTokens": 200},
                "last": {"totalTokens": 4000, "inputTokens": 3000, "cachedInputTokens": 800, "outputTokens": 1000, "reasoningOutputTokens": 200},
                "modelContextWindow": 200000
            }
        })
        notif("item/agentMessage/delta", {"threadId": "thr_root_1", "itemId": "msg_1", "delta": "Steered & applied!"})
        notif("item/completed", {"threadId": "thr_root_1", "item": {"type": "agentMessage", "id": "msg_1", "text": "Steered & applied!"}})
"#,
        );

        let mut handle = spawn(DriverLaunchConfig {
            provider: AgentProviderId::Codex,
            cwd: std::env::temp_dir().display().to_string(),
            model: None,
            mode: None,
            effort: None,
            resume_external_id: None,
            binary_override: Some(script.path.clone()),
        })
        .await
        .expect("spawn codex driver");

        // 1. Expect SessionReady + initial QuotaUpdated
        let boot_events = recv_until(&mut handle.event_rx, |ev| {
            matches!(ev, DriverEvent::QuotaUpdated(_))
        })
        .await;
        let ready = boot_events.iter().find_map(|ev| match ev {
            DriverEvent::SessionReady {
                external_session_id,
                capabilities,
                config_options,
                commands,
                ..
            } => Some((external_session_id, capabilities, config_options, commands)),
            _ => None,
        });
        let (ext_id, caps, opts, cmds) = ready.expect("SessionReady missing");
        assert_eq!(ext_id.as_deref(), Some("thr_root_1"));
        assert!(caps.supports_thinking);
        assert!(caps.supports_subagents);
        assert!(caps.supports_steer);
        assert!(caps.supports_quota);
        assert!(caps.supports_images);
        assert!(caps.supports_slash_commands);
        assert!(caps.supports_session_resume);
        assert!(!caps.supports_rewind);
        assert!(
            opts.iter()
                .any(|o| o.category == AgentConfigCategory::Model)
        );
        assert!(
            opts.iter()
                .any(|o| o.category == AgentConfigCategory::Effort)
        );
        assert!(opts.iter().any(|o| o.category == AgentConfigCategory::Mode));
        assert!(cmds.iter().any(|c| c.name == "compact"));
        assert!(cmds.iter().any(|c| c.name == "review"));
        assert!(cmds.iter().any(|c| c.name == "audit"));

        // 2. Update config (effort=high, mode=plan) before turn/start
        for (opt_id, val) in [("effort", "high"), ("mode", "plan")] {
            let (tx, rx) = oneshot::channel();
            handle
                .cmd_tx
                .send(DriverCommand::SetConfig {
                    option_id: opt_id.into(),
                    value: val.into(),
                    reply: tx,
                })
                .await
                .unwrap();
            rx.await.unwrap().unwrap();
        }

        // 3. Send initial prompt -> triggers turn/start + reasoning + command approval
        let (tx, rx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::SendPrompt {
                text: "Check workspace".into(),
                attachments: vec![],
                steer: false,
                reply: tx,
            })
            .await
            .unwrap();
        rx.await.unwrap().unwrap();

        let turn_evs = recv_until(&mut handle.event_rx, |ev| {
            matches!(
                ev,
                DriverEvent::InteractionRequested(p) if p.request_id == "501"
            )
        })
        .await;
        assert!(turn_evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::MessageAppend {
                kind: AgentBlockKind::Thinking,
                delta,
                ..
            } if delta == "Checking tests"
        )));
        assert!(turn_evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::ToolOutputAppend { call_id, .. } if call_id == "cmd_1"
        )));

        // 4. Approve command execution (server asserts exact {"decision": "accept"})
        let (tx, rx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::RespondInteraction {
                reply_payload: InteractionReply {
                    request_id: "501".into(),
                    selected_option_id: Some("accept".into()),
                    answers: BTreeMap::new(),
                    free_text: None,
                    allow: true,
                },
                reply: tx,
            })
            .await
            .unwrap();
        rx.await.unwrap().unwrap();

        let approval_evs = recv_until(&mut handle.event_rx, |ev| {
            matches!(
                ev,
                DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                    call_id,
                    status: ToolCallStatus::Completed,
                    ..
                }) if call_id == "cmd_1"
            )
        })
        .await;
        assert!(approval_evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::InteractionResolved { request_id } if request_id == "501"
        )));

        // 5. Mid-turn steer (`turn/steer` with expectedTurnId = turn_1) -> fileChange + diff + collabAgentToolCall + child thread/read + requestUserInput
        let (tx, rx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::SendPrompt {
                text: "Also inspect logs".into(),
                attachments: vec![],
                steer: true,
                reply: tx,
            })
            .await
            .unwrap();
        rx.await.unwrap().unwrap();

        let steer_evs = recv_until(&mut handle.event_rx, |ev| {
            matches!(
                ev,
                DriverEvent::InteractionRequested(p) if p.request_id == "502" && p.kind == InteractionKind::Question
            )
        })
        .await;
        assert!(steer_evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::ToolDiffUpdated { call_id, diff }
                if call_id == "fc_1" && diff.path == "src/app.rs"
        )));
        assert!(steer_evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                call_id,
                category: ToolCategory::Subagent,
                child_node_id: Some(c),
                ..
            }) if call_id == "collab_1" && c == "thr_child_9"
        )));

        // 6. Answer requestUserInput (server asserts exact {"answers": {"confirm": {"answers": ["Yes"]}}})
        let mut answers = BTreeMap::new();
        answers.insert("confirm".into(), vec!["Yes".into()]);
        let (tx, rx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::RespondInteraction {
                reply_payload: InteractionReply {
                    request_id: "502".into(),
                    selected_option_id: None,
                    answers,
                    free_text: None,
                    allow: true,
                },
                reply: tx,
            })
            .await
            .unwrap();
        rx.await.unwrap().unwrap();

        // Collect events until both root assistant message completion AND child thread/read message arrive.
        let mut saw_child_msg = steer_evs.iter().any(|ev| {
            matches!(
                ev,
                DriverEvent::ItemUpsert(AgentTimelineItem::Message {
                    item_id,
                    node_id,
                    ..
                }) if item_id == "child_msg_1" && node_id == "thr_child_9"
            )
        });
        let mut saw_child_usage = steer_evs.iter().any(|ev| {
            matches!(
                ev,
                DriverEvent::SubagentUpsert(s)
                    if s.node_id == "thr_child_9" && s.usage.is_some_and(|u| u.total_tokens == 900)
            )
        });
        let mut saw_root_usage = false;
        let mut saw_root_msg = false;

        let post_evs = recv_until(&mut handle.event_rx, |ev| {
            match ev {
                DriverEvent::ItemUpsert(AgentTimelineItem::Message {
                    item_id,
                    node_id,
                    streaming: false,
                    ..
                }) if item_id == "child_msg_1" && node_id == "thr_child_9" => {
                    saw_child_msg = true;
                }
                DriverEvent::SubagentUpsert(s)
                    if s.node_id == "thr_child_9"
                        && s.status == SubagentStatus::Completed
                        && s.usage.is_some_and(|u| u.total_tokens == 900) =>
                {
                    saw_child_usage = true;
                }
                DriverEvent::UsageUpdated(u) if u.context_window == 200_000 => {
                    saw_root_usage = true;
                }
                DriverEvent::ItemUpsert(AgentTimelineItem::Message {
                    item_id,
                    text,
                    streaming: false,
                    ..
                }) if item_id == "msg_1" && text == "Steered & applied!" => {
                    saw_root_msg = true;
                }
                _ => {}
            }
            saw_child_msg && saw_child_usage && saw_root_usage && saw_root_msg
        })
        .await;
        assert!(!post_evs.is_empty());

        // 7. RefreshQuota on running session
        let (tx, rx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::RefreshQuota { reply: tx })
            .await
            .unwrap();
        let quota = rx.await.unwrap().unwrap();
        assert_eq!(quota.buckets.len(), 2);
        assert_eq!(quota.credits_summary.as_deref(), Some("Credits: 12.00"));

        // 8. CancelTurn -> turn/interrupt -> turn/completed (interrupted -> Done)
        let (tx, rx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::CancelTurn {
                subagent_node_id: None,
                reply: tx,
            })
            .await
            .unwrap();
        rx.await.unwrap().unwrap();

        let cancel_evs = recv_until(&mut handle.event_rx, |ev| {
            matches!(
                ev,
                DriverEvent::StatusChanged {
                    status: AgentStatus::Done,
                    ..
                }
            )
        })
        .await;
        assert!(!cancel_evs.is_empty());

        // 9. Clean shutdown
        handle.cmd_tx.send(DriverCommand::Shutdown).await.unwrap();
        let exit_evs = recv_until(&mut handle.event_rx, |ev| {
            matches!(ev, DriverEvent::Exited { reason: None })
        })
        .await;
        assert!(!exit_evs.is_empty());
    }

    #[tokio::test]
    async fn thread_resume_and_graceful_older_codex_discovery_errors() {
        let script = TempMockScript::new(
            "resume",
            r#"
import sys, json

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get("method")
    req_id = msg.get("id")
    params = msg.get("params") or {}

    if method == "initialize":
        send({"jsonrpc": "2.0", "id": req_id, "result": {}})
    elif method == "initialized":
        continue
    elif method in ("model/list", "collaborationMode/list", "skills/list", "account/rateLimits/read"):
        send({"jsonrpc": "2.0", "id": req_id, "error": {"code": -32601, "message": "Method not found"}})
    elif method == "thread/resume":
        assert params["threadId"] == "thr_existing_77"
        send({"jsonrpc": "2.0", "id": req_id, "result": {
            "thread": {
                "id": "thr_existing_77",
                "name": "Existing Refactor",
                "turns": [{
                    "id": "prev_turn",
                    "status": "completed",
                    "items": [
                        {"type": "userMessage", "id": "u_1", "content": [{"type": "text", "text": "Fix bug"}]},
                        {"type": "agentMessage", "id": "a_1", "text": "Fixed it."}
                    ]
                }]
            }
        }})
"#,
        );

        let mut handle = spawn(DriverLaunchConfig {
            provider: AgentProviderId::Codex,
            cwd: std::env::temp_dir().display().to_string(),
            model: Some("o4-mini".into()),
            mode: None,
            effort: None,
            resume_external_id: Some("thr_existing_77".into()),
            binary_override: Some(script.path.clone()),
        })
        .await
        .expect("resume should succeed even when optional discovery methods fail");

        let evs = recv_until(&mut handle.event_rx, |ev| {
            matches!(
                ev,
                DriverEvent::ItemUpsert(AgentTimelineItem::Message { item_id, .. }) if item_id == "a_1"
            )
        })
        .await;

        assert!(evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::SessionReady {
                external_session_id: Some(ext),
                title: Some(t),
                ..
            } if ext == "thr_existing_77" && t == "Existing Refactor"
        )));
        assert!(evs.iter().any(|ev| matches!(
            ev,
            DriverEvent::ItemUpsert(AgentTimelineItem::Message { item_id, text, .. })
                if item_id == "u_1" && text == "Fix bug"
        )));

        handle.cmd_tx.send(DriverCommand::Shutdown).await.unwrap();
    }

    #[tokio::test]
    async fn standalone_fetch_quota_reads_rate_limits_and_exits_cleanly() {
        let script = TempMockScript::new(
            "quota",
            r#"
import sys, json

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get("method")
    req_id = msg.get("id")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": req_id, "result": {}})
    elif method == "initialized":
        continue
    elif method == "account/rateLimits/read":
        send({"jsonrpc": "2.0", "id": req_id, "result": {
            "rateLimits": {
                "limitId": "codex",
                "limitName": "Codex",
                "primary": {"usedPercent": 65, "windowDurationMins": 300, "resetsAt": 1735689600},
                "credits": {"hasCredits": True, "unlimited": True}
            }
        }})
"#,
        );

        let quota = fetch_quota(Some(&script.path))
            .await
            .expect("standalone fetch_quota");
        assert_eq!(quota.buckets.len(), 1);
        assert_eq!(quota.buckets[0].window, "5h");
        assert!((quota.buckets[0].used_fraction - 0.65).abs() < 1e-6);
        assert_eq!(quota.credits_summary.as_deref(), Some("Unlimited credits"));
    }
}

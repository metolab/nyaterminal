//! Shared Agent Client Protocol (ACP) v1 JSON-RPC 2.0 stdio driver.
//!
//! Vendor-agnostic ACP engine shared by Google Antigravity (`agy acp`) and any
//! future ACP-speaking coding agent. Handles:
//! - `initialize`, `session/new`, `session/load` (draining notifications
//!   concurrently during bootstrap so large `session/load` replays never stall)
//! - Non-blocking `session/prompt` execution in a spawned task so
//!   `session/cancel` and `session/request_permission` replies work concurrently
//! - `session/set_config_option` with fallback to `session/set_model` and
//!   `session/set_mode`
//! - Client capabilities (`fs/read_text_file`, `fs/write_text_file`, and
//!   `terminal/*`) so ACP servers that delegate host I/O never deadlock

pub mod mapper;

use crate::agent_runtime::driver::{DriverCommand, DriverEvent, DriverHandle};
use crate::agent_runtime::jsonrpc::{StdioJsonRpcClient, StdioRpcIncoming};
use crate::agent_runtime::providers::acp::mapper::{AcpMapper, AcpPermissionOption};
use anyhow::{Context, Result};
use base64::Engine as _;
use nyaterminal_proto::{
    AgentAttachment, AgentAttachmentKind, AgentCapabilities, AgentConfigCategory, InteractionReply,
};
use serde_json::{Value, json};
use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::AsyncReadExt;
use tokio::process::Command;
use tokio::sync::{Mutex, mpsc, oneshot};

const INIT_TIMEOUT: Duration = Duration::from_secs(20);
const SESSION_TIMEOUT: Duration = Duration::from_secs(30);
const CONFIG_TIMEOUT: Duration = Duration::from_secs(15);
const PROMPT_TIMEOUT: Duration = Duration::from_secs(3600);
const CANCEL_WATCHDOG_TIMEOUT: Duration = Duration::from_secs(10);
const MAX_INLINE_IMAGE_BYTES: usize = 10 * 1024 * 1024;
const DEFAULT_TERMINAL_OUTPUT_LIMIT: usize = 256 * 1024;

/// Configuration for launching a generic ACP stdio process.
#[derive(Debug, Clone)]
pub struct AcpLaunchConfig {
    pub program: PathBuf,
    pub args: Vec<String>,
    pub cwd: String,
    pub env_overrides: Vec<(String, String)>,
    pub model: Option<String>,
    pub mode: Option<String>,
    pub effort: Option<String>,
    pub resume_external_id: Option<String>,
    pub base_capabilities: AgentCapabilities,
}

struct PendingPermission {
    rpc_id: Value,
    options: Vec<AcpPermissionOption>,
}

enum InternalEvent {
    PromptFinished {
        generation: u64,
        result: Result<Value, String>,
    },
    ConfigApplied {
        option_id: String,
        value: String,
        result: Result<Value, String>,
        reply: oneshot::Sender<Result<(), String>>,
    },
}

/// Spawns an ACP JSON-RPC 2.0 child process and returns a canonical [`DriverHandle`].
pub async fn spawn(cfg: AcpLaunchConfig) -> Result<DriverHandle> {
    let (client, rpc_rx) =
        StdioJsonRpcClient::spawn(&cfg.program, &cfg.args, &cfg.cwd, &cfg.env_overrides, true)
            .with_context(|| format!("failed to launch ACP process {}", cfg.program.display()))?;

    let child_pid = client.child_pid();
    let (cmd_tx, cmd_rx) = mpsc::channel::<DriverCommand>(64);
    let (event_tx, event_rx) = mpsc::channel::<DriverEvent>(512);

    tokio::spawn(run_acp_driver(cfg, client, rpc_rx, cmd_rx, event_tx));

    Ok(DriverHandle {
        cmd_tx,
        event_rx,
        child_pid,
    })
}

async fn run_acp_driver(
    cfg: AcpLaunchConfig,
    client: StdioJsonRpcClient,
    mut rpc_rx: mpsc::Receiver<StdioRpcIncoming>,
    mut cmd_rx: mpsc::Receiver<DriverCommand>,
    event_tx: mpsc::Sender<DriverEvent>,
) {
    let mut mapper = AcpMapper::new();
    let terminals = Arc::new(ClientTerminals::new(cfg.cwd.clone()));
    let mut pending_permissions: HashMap<String, PendingPermission> = HashMap::new();
    let mut queued_cmds: VecDeque<DriverCommand> = VecDeque::new();

    // Phase 1a: `initialize`
    let init_params = json!({
        "protocolVersion": 1,
        "clientInfo": {
            "name": "nyaterminal",
            "version": env!("CARGO_PKG_VERSION"),
        },
        "clientCapabilities": {
            "fs": {
                "readTextFile": true,
                "writeTextFile": true,
            },
            "terminal": true,
        }
    });

    let init_result = match await_rpc_while_draining(
        &client,
        "initialize",
        init_params,
        INIT_TIMEOUT,
        &mut rpc_rx,
        &mut cmd_rx,
        &mut queued_cmds,
        &mut mapper,
        &mut pending_permissions,
        &terminals,
        &event_tx,
        false,
    )
    .await
    {
        BootstrapOutcome::Ready(val) => val,
        BootstrapOutcome::Shutdown => {
            terminals.kill_all().await;
            client.shutdown();
            return;
        }
        BootstrapOutcome::Failed(err) => {
            emit_fatal(
                &event_tx,
                &client,
                &terminals,
                format!("ACP initialize failed: {err}"),
            )
            .await;
            return;
        }
    };

    let mut capabilities =
        AcpMapper::parse_initialize_capabilities(&init_result, cfg.base_capabilities);

    // Phase 1b: `session/load` (when resuming) or `session/new`
    let (sess_method, sess_params) = match &cfg.resume_external_id {
        Some(resume_id) if !resume_id.trim().is_empty() => (
            "session/load",
            json!({
                "sessionId": resume_id,
                "cwd": cfg.cwd,
                "mcpServers": [],
            }),
        ),
        _ => (
            "session/new",
            json!({
                "cwd": cfg.cwd,
                "mcpServers": [],
            }),
        ),
    };

    let sess_result = match await_rpc_while_draining(
        &client,
        sess_method,
        sess_params,
        SESSION_TIMEOUT,
        &mut rpc_rx,
        &mut cmd_rx,
        &mut queued_cmds,
        &mut mapper,
        &mut pending_permissions,
        &terminals,
        &event_tx,
        false,
    )
    .await
    {
        BootstrapOutcome::Ready(val) => val,
        BootstrapOutcome::Shutdown => {
            terminals.kill_all().await;
            client.shutdown();
            return;
        }
        BootstrapOutcome::Failed(err) => {
            emit_fatal(
                &event_tx,
                &client,
                &terminals,
                format!("ACP `{sess_method}` failed: {err}"),
            )
            .await;
            return;
        }
    };

    // Close any replayed stream block left open by `session/load`.
    for ev in mapper.finish_active_stream() {
        let _ = event_tx.send(ev).await;
    }

    let bootstrap = mapper.apply_session_bootstrap(&sess_result, cfg.resume_external_id.as_deref());
    let Some(session_id) = bootstrap.session_id.clone() else {
        emit_fatal(
            &event_tx,
            &client,
            &terminals,
            format!("ACP `{sess_method}` returned no sessionId"),
        )
        .await;
        return;
    };

    if mapper.saw_thinking() {
        capabilities.supports_thinking = true;
    }
    if !bootstrap.commands.is_empty() {
        capabilities.supports_slash_commands = true;
    }

    // Apply initial launch config overrides (model / mode / effort) before announcing ready.
    let initial_overrides: [(AgentConfigCategory, &str, Option<&String>); 3] = [
        (AgentConfigCategory::Model, "model", cfg.model.as_ref()),
        (AgentConfigCategory::Mode, "mode", cfg.mode.as_ref()),
        (
            AgentConfigCategory::Effort,
            "thought_level",
            cfg.effort.as_ref(),
        ),
    ];
    for (category, fallback_id, desired) in initial_overrides {
        let Some(desired_val) = desired.filter(|v| !v.trim().is_empty()) else {
            continue;
        };
        let option_id = mapper
            .find_config_option_id(category)
            .unwrap_or_else(|| fallback_id.to_string());
        let resolved_val = mapper.resolve_config_option_value(&option_id, desired_val);
        if mapper.current_value_for(&option_id) == Some(resolved_val.as_str()) {
            continue;
        }
        match apply_config_option_rpc(
            &client,
            &session_id,
            &option_id,
            Some(category),
            &resolved_val,
        )
        .await
        {
            Ok(resp) => {
                let _ = mapper.apply_config_response(&option_id, &resolved_val, &resp);
            }
            Err(err) => {
                tracing::warn!(
                    option_id = %option_id,
                    value = %resolved_val,
                    error = %err,
                    "failed to apply initial ACP config option"
                );
            }
        }
    }

    let _ = event_tx
        .send(DriverEvent::SessionReady {
            external_session_id: Some(session_id.clone()),
            title: mapper.title(),
            capabilities,
            config_options: mapper.config_options().to_vec(),
            commands: mapper.commands().to_vec(),
        })
        .await;

    // Phase 2: Main concurrent event loop.
    let (internal_tx, mut internal_rx) = mpsc::channel::<InternalEvent>(64);
    let mut prompt_in_flight = false;
    let mut prompt_gen: u64 = 0;
    let mut cancel_requested = false;
    let mut cancel_deadline: Option<tokio::time::Instant> = None;

    // Replay any commands received while `initialize` / `session/new` was in progress.
    while let Some(cmd) = queued_cmds.pop_front() {
        if handle_driver_command(
            cmd,
            &client,
            &session_id,
            capabilities.supports_images,
            &mut mapper,
            &mut pending_permissions,
            &terminals,
            &mut prompt_in_flight,
            &mut prompt_gen,
            &mut cancel_requested,
            &mut cancel_deadline,
            &internal_tx,
            &event_tx,
        )
        .await
        {
            terminals.kill_all().await;
            client.shutdown();
            return;
        }
    }

    loop {
        tokio::select! {
            _ = async {
                match cancel_deadline {
                    Some(deadline) => tokio::time::sleep_until(deadline).await,
                    None => std::future::pending().await,
                }
            } => {
                cancel_deadline = None;
                if prompt_in_flight && cancel_requested {
                    tracing::warn!(session_id = %session_id, "ACP cancel watchdog fired; finalizing interrupted turn locally");
                    prompt_in_flight = false;
                    cancel_requested = false;
                    prompt_gen = prompt_gen.wrapping_add(1);
                    terminals.kill_all().await;
                    resolve_all_pending_locally(&mut pending_permissions, &event_tx).await;
                    for out_ev in mapper.finish_cancelled_turn() {
                        let _ = event_tx.send(out_ev).await;
                    }
                }
            }
            maybe_rpc = rpc_rx.recv() => {
                let Some(incoming) = maybe_rpc else {
                    for ev in mapper.finish_active_stream() {
                        let _ = event_tx.send(ev).await;
                    }
                    for ev in mapper.finalize_open_tool_calls(nyaterminal_proto::ToolCallStatus::Cancelled) {
                        let _ = event_tx.send(ev).await;
                    }
                    let _ = event_tx.send(DriverEvent::Exited { reason: None }).await;
                    break;
                };
                match incoming {
                    StdioRpcIncoming::Notification { method, params } => {
                        if method == "session/update" {
                            for ev in mapper.map_session_update_ex(&params, prompt_in_flight) {
                                if event_tx.send(ev).await.is_err() {
                                    break;
                                }
                            }
                        } else {
                            tracing::debug!(method = %method, "ignoring unhandled ACP notification");
                        }
                    }
                    StdioRpcIncoming::ServerRequest { id, method, params } => {
                        handle_server_request(
                            &client,
                            id,
                            &method,
                            params,
                            &mut mapper,
                            &mut pending_permissions,
                            &terminals,
                            &event_tx,
                            prompt_in_flight,
                        )
                        .await;
                    }
                    StdioRpcIncoming::RawJson(_) => {}
                    StdioRpcIncoming::Exited { stderr_tail } => {
                        for ev in mapper.finish_active_stream() {
                            let _ = event_tx.send(ev).await;
                        }
                        for ev in mapper.finalize_open_tool_calls(nyaterminal_proto::ToolCallStatus::Cancelled) {
                            let _ = event_tx.send(ev).await;
                        }
                        resolve_all_pending_locally(&mut pending_permissions, &event_tx).await;
                        let reason = if stderr_tail.trim().is_empty() {
                            None
                        } else {
                            Some(format!("ACP process exited: {}", stderr_tail.trim()))
                        };
                        let _ = event_tx.send(DriverEvent::Exited { reason }).await;
                        break;
                    }
                }
            }
            maybe_internal = internal_rx.recv() => {
                let Some(ev) = maybe_internal else {
                    break;
                };
                match ev {
                    InternalEvent::PromptFinished { generation, result: res } => {
                        // Ignore stale completions from a turn already finalized by the cancel watchdog.
                        if generation != prompt_gen || !prompt_in_flight {
                            continue;
                        }
                        prompt_in_flight = false;
                        cancel_deadline = None;
                        let was_cancelled = std::mem::take(&mut cancel_requested);
                        resolve_all_pending_locally(&mut pending_permissions, &event_tx).await;
                        match res {
                            Ok(val) => {
                                for out_ev in mapper.finish_turn(&val) {
                                    let _ = event_tx.send(out_ev).await;
                                }
                            }
                            Err(msg) => {
                                let lower = msg.to_lowercase();
                                if was_cancelled
                                    || lower.contains("cancel")
                                    || lower.contains("abort")
                                    || lower.contains("-32800")
                                {
                                    for out_ev in mapper.finish_cancelled_turn() {
                                        let _ = event_tx.send(out_ev).await;
                                    }
                                } else {
                                    for out_ev in mapper.finish_active_stream() {
                                        let _ = event_tx.send(out_ev).await;
                                    }
                                    for out_ev in mapper.finalize_open_tool_calls(nyaterminal_proto::ToolCallStatus::Failed) {
                                        let _ = event_tx.send(out_ev).await;
                                    }
                                    let _ = event_tx.send(DriverEvent::Error { message: msg }).await;
                                }
                            }
                        }
                    }
                    InternalEvent::ConfigApplied { option_id, value, result, reply } => {
                        match result {
                            Ok(val) => {
                                let ev = mapper.apply_config_response(&option_id, &value, &val);
                                let _ = event_tx.send(ev).await;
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
                    break;
                };
                if handle_driver_command(
                    cmd,
                    &client,
                    &session_id,
                    capabilities.supports_images,
                    &mut mapper,
                    &mut pending_permissions,
                    &terminals,
                    &mut prompt_in_flight,
                    &mut prompt_gen,
                    &mut cancel_requested,
                    &mut cancel_deadline,
                    &internal_tx,
                    &event_tx,
                )
                .await
                {
                    break;
                }
            }
        }
    }

    terminals.kill_all().await;
    client.shutdown();
}

enum BootstrapOutcome {
    Ready(Value),
    Shutdown,
    Failed(anyhow::Error),
}

/// Returns `true` when the driver should shut down.
#[allow(clippy::too_many_arguments)]
async fn handle_driver_command(
    cmd: DriverCommand,
    client: &StdioJsonRpcClient,
    session_id: &str,
    supports_images: bool,
    mapper: &mut AcpMapper,
    pending_permissions: &mut HashMap<String, PendingPermission>,
    terminals: &Arc<ClientTerminals>,
    prompt_in_flight: &mut bool,
    prompt_gen: &mut u64,
    cancel_requested: &mut bool,
    cancel_deadline: &mut Option<tokio::time::Instant>,
    internal_tx: &mpsc::Sender<InternalEvent>,
    event_tx: &mpsc::Sender<DriverEvent>,
) -> bool {
    match cmd {
        DriverCommand::SendPrompt {
            text,
            attachments,
            steer: _,
            reply,
        } => {
            if *prompt_in_flight {
                let _ = reply.send(Err(
                    "a turn is already in progress; cancel it before sending another prompt"
                        .to_string(),
                ));
                return false;
            }
            let blocks = build_prompt_blocks(&text, &attachments, supports_images).await;
            let (req_key, req_rx) = match client
                .start_request(
                    "session/prompt",
                    json!({
                        "sessionId": session_id,
                        "prompt": blocks,
                    }),
                )
                .await
            {
                Ok(handle) => handle,
                Err(err) => {
                    let _ = reply.send(Err(format!("failed to send ACP prompt: {err}")));
                    return false;
                }
            };

            *prompt_in_flight = true;
            *prompt_gen = prompt_gen.wrapping_add(1);
            let this_gen = *prompt_gen;
            *cancel_requested = false;
            *cancel_deadline = None;
            mapper.begin_turn();

            // Emit user prompt strictly in-order BEFORE any streaming turn updates.
            let _ = event_tx
                .send(DriverEvent::UserPromptAccepted { text, steer: false })
                .await;
            let _ = event_tx
                .send(DriverEvent::StatusChanged {
                    status: nyaterminal_proto::AgentStatus::Working,
                    blocked_kind: None,
                    summary: Some("Thinking…".to_string()),
                    title: None,
                    external_session_id: None,
                })
                .await;
            let _ = reply.send(Ok(()));

            let client_bg = client.clone();
            let tx = internal_tx.clone();
            tokio::spawn(async move {
                let res = client_bg
                    .await_started_request(req_key, req_rx, "session/prompt", PROMPT_TIMEOUT)
                    .await
                    .map_err(|e| e.to_string());
                let _ = tx
                    .send(InternalEvent::PromptFinished {
                        generation: this_gen,
                        result: res,
                    })
                    .await;
            });
            false
        }
        DriverCommand::RespondInteraction {
            reply_payload,
            reply,
        } => {
            let res = respond_to_permission(
                client,
                pending_permissions,
                mapper,
                event_tx,
                reply_payload,
                *prompt_in_flight,
            )
            .await;
            let _ = reply.send(res);
            false
        }
        DriverCommand::SetConfig {
            option_id,
            value,
            reply,
        } => {
            let client_bg = client.clone();
            let sid = session_id.to_string();
            let category = mapper.config_category_for(&option_id);
            let tx = internal_tx.clone();
            tokio::spawn(async move {
                let result =
                    apply_config_option_rpc(&client_bg, &sid, &option_id, category, &value)
                        .await
                        .map_err(|e| e.to_string());
                let _ = tx
                    .send(InternalEvent::ConfigApplied {
                        option_id,
                        value,
                        result,
                        reply,
                    })
                    .await;
            });
            false
        }
        DriverCommand::CancelTurn {
            subagent_node_id,
            reply,
        } => {
            if let Some(sub) = subagent_node_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty() && *s != nyaterminal_proto::ROOT_AGENT_NODE_ID)
            {
                let _ = reply.send(Err(format!(
                    "ACP provider does not support cancelling individual subagent '{sub}'"
                )));
                return false;
            }

            // Kill any ACP-managed child terminals and cancel pending permission prompts promptly.
            terminals.kill_all().await;
            let drained: Vec<(String, PendingPermission)> = pending_permissions.drain().collect();
            for (req_id, entry) in drained {
                let _ = client
                    .respond(entry.rpc_id, json!({"outcome": {"outcome": "cancelled"}}))
                    .await;
                let _ = event_tx
                    .send(DriverEvent::InteractionResolved { request_id: req_id })
                    .await;
            }
            mapper.set_waiting_permission(false, *prompt_in_flight);

            if !*prompt_in_flight {
                // Ensure UI never stays wedged in Working/Interrupting if turn already ended.
                if matches!(
                    mapper.current_status(),
                    nyaterminal_proto::AgentStatus::Working
                        | nyaterminal_proto::AgentStatus::Waiting
                ) {
                    for ev in mapper.finish_cancelled_turn() {
                        let _ = event_tx.send(ev).await;
                    }
                }
                let _ = reply.send(Ok(()));
                return false;
            }

            *cancel_requested = true;
            *cancel_deadline = Some(tokio::time::Instant::now() + CANCEL_WATCHDOG_TIMEOUT);

            let res = client
                .notify("session/cancel", json!({ "sessionId": session_id }))
                .await
                .map_err(|e| e.to_string());
            let _ = reply.send(res);
            false
        }
        DriverCommand::RefreshQuota { reply } => {
            let _ = reply.send(Err(
                "quota refresh is not supported by generic ACP driver".to_string()
            ));
            false
        }
        DriverCommand::Shutdown => true,
    }
}

#[allow(clippy::too_many_arguments)]
async fn await_rpc_while_draining(
    client: &StdioJsonRpcClient,
    method: &'static str,
    params: Value,
    timeout: Duration,
    rpc_rx: &mut mpsc::Receiver<StdioRpcIncoming>,
    cmd_rx: &mut mpsc::Receiver<DriverCommand>,
    queued_cmds: &mut VecDeque<DriverCommand>,
    mapper: &mut AcpMapper,
    pending_permissions: &mut HashMap<String, PendingPermission>,
    terminals: &Arc<ClientTerminals>,
    event_tx: &mpsc::Sender<DriverEvent>,
    prompt_in_flight: bool,
) -> BootstrapOutcome {
    let client_bg = client.clone();
    let (res_tx, mut res_rx) = oneshot::channel::<Result<Value>>();
    tokio::spawn(async move {
        let res = client_bg.request(method, params, timeout).await;
        let _ = res_tx.send(res);
    });

    loop {
        tokio::select! {
            res = &mut res_rx => {
                return match res {
                    Ok(Ok(val)) => BootstrapOutcome::Ready(val),
                    Ok(Err(e)) => BootstrapOutcome::Failed(e),
                    Err(_) => BootstrapOutcome::Failed(anyhow::anyhow!("ACP `{method}` task aborted")),
                };
            }
            maybe_cmd = cmd_rx.recv() => {
                match maybe_cmd {
                    None | Some(DriverCommand::Shutdown) => return BootstrapOutcome::Shutdown,
                    Some(other) => queued_cmds.push_back(other),
                }
            }
            maybe_rpc = rpc_rx.recv() => {
                let Some(incoming) = maybe_rpc else {
                    return BootstrapOutcome::Failed(anyhow::anyhow!("ACP process exited during `{method}`"));
                };
                match incoming {
                    StdioRpcIncoming::Notification { method: n_method, params: n_params } => {
                        if n_method == "session/update" {
                            for ev in mapper.map_session_update(&n_params) {
                                let _ = event_tx.send(ev).await;
                            }
                        }
                    }
                    StdioRpcIncoming::ServerRequest { id, method: r_method, params: r_params } => {
                        handle_server_request(
                            client,
                            id,
                            &r_method,
                            r_params,
                            mapper,
                            pending_permissions,
                            terminals,
                            event_tx,
                            prompt_in_flight,
                        )
                        .await;
                    }
                    StdioRpcIncoming::RawJson(_) => {}
                    StdioRpcIncoming::Exited { stderr_tail } => {
                        let detail = if stderr_tail.trim().is_empty() {
                            format!("ACP process exited during `{method}`")
                        } else {
                            format!("ACP process exited during `{method}`: {}", stderr_tail.trim())
                        };
                        return BootstrapOutcome::Failed(anyhow::anyhow!(detail));
                    }
                }
            }
        }
    }
}

#[allow(clippy::too_many_arguments)]
async fn handle_server_request(
    client: &StdioJsonRpcClient,
    id: Value,
    method: &str,
    params: Value,
    mapper: &mut AcpMapper,
    pending_permissions: &mut HashMap<String, PendingPermission>,
    terminals: &Arc<ClientTerminals>,
    event_tx: &mpsc::Sender<DriverEvent>,
    prompt_in_flight: bool,
) {
    match method {
        "session/request_permission" => {
            let (parsed, tool_ev) = mapper.parse_permission_request(&params);
            let req_id = parsed.interaction.request_id.clone();
            pending_permissions.insert(
                req_id,
                PendingPermission {
                    rpc_id: id,
                    options: parsed.options,
                },
            );
            mapper.set_waiting_permission(true, prompt_in_flight);
            if let Some(ev) = tool_ev {
                let _ = event_tx.send(ev).await;
            }
            let _ = event_tx
                .send(DriverEvent::InteractionRequested(parsed.interaction))
                .await;
        }
        "fs/read_text_file" => {
            let client_bg = client.clone();
            tokio::spawn(async move {
                match handle_fs_read(&params).await {
                    Ok(val) => {
                        let _ = client_bg.respond(id, val).await;
                    }
                    Err(err) => {
                        let _ = client_bg.respond_error(id, -32000, &err.to_string()).await;
                    }
                }
            });
        }
        "fs/write_text_file" => {
            let client_bg = client.clone();
            tokio::spawn(async move {
                match handle_fs_write(&params).await {
                    Ok(val) => {
                        let _ = client_bg.respond(id, val).await;
                    }
                    Err(err) => {
                        let _ = client_bg.respond_error(id, -32000, &err.to_string()).await;
                    }
                }
            });
        }
        "terminal/create"
        | "terminal/output"
        | "terminal/wait_for_exit"
        | "terminal/kill"
        | "terminal/release" => {
            let client_bg = client.clone();
            let terminals_bg = terminals.clone();
            let method_owned = method.to_string();
            tokio::spawn(async move {
                match terminals_bg.handle(&method_owned, &params).await {
                    Ok(val) => {
                        let _ = client_bg.respond(id, val).await;
                    }
                    Err(err) => {
                        let _ = client_bg.respond_error(id, -32000, &err.to_string()).await;
                    }
                }
            });
        }
        other => {
            let _ = client
                .respond_error(id, -32601, &format!("unsupported client method: {other}"))
                .await;
        }
    }
}

async fn respond_to_permission(
    client: &StdioJsonRpcClient,
    pending_permissions: &mut HashMap<String, PendingPermission>,
    mapper: &mut AcpMapper,
    event_tx: &mpsc::Sender<DriverEvent>,
    reply_payload: InteractionReply,
    prompt_in_flight: bool,
) -> Result<(), String> {
    let Some(entry) = pending_permissions.remove(&reply_payload.request_id) else {
        return Err(format!(
            "unknown or already resolved permission request '{}'",
            reply_payload.request_id
        ));
    };

    let selected = reply_payload
        .selected_option_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .or_else(|| {
            if reply_payload.allow {
                entry
                    .options
                    .iter()
                    .find(|o| o.kind == "allow_once")
                    .or_else(|| entry.options.iter().find(|o| o.kind == "allow_always"))
                    .or_else(|| entry.options.first())
                    .map(|o| o.option_id.clone())
            } else {
                None
            }
        });

    let outcome = match selected {
        Some(option_id) => json!({
            "outcome": {
                "outcome": "selected",
                "optionId": option_id,
            }
        }),
        None => json!({
            "outcome": {
                "outcome": "cancelled",
            }
        }),
    };

    client
        .respond(entry.rpc_id, outcome)
        .await
        .map_err(|e| e.to_string())?;

    mapper.set_waiting_permission(!pending_permissions.is_empty(), prompt_in_flight);
    let _ = event_tx
        .send(DriverEvent::InteractionResolved {
            request_id: reply_payload.request_id,
        })
        .await;
    Ok(())
}

async fn resolve_all_pending_locally(
    pending_permissions: &mut HashMap<String, PendingPermission>,
    event_tx: &mpsc::Sender<DriverEvent>,
) {
    let ids: Vec<String> = pending_permissions.drain().map(|(k, _)| k).collect();
    for request_id in ids {
        let _ = event_tx
            .send(DriverEvent::InteractionResolved { request_id })
            .await;
    }
}

async fn apply_config_option_rpc(
    client: &StdioJsonRpcClient,
    session_id: &str,
    option_id: &str,
    category: Option<AgentConfigCategory>,
    value: &str,
) -> Result<Value> {
    let primary = client
        .request(
            "session/set_config_option",
            json!({
                "sessionId": session_id,
                "configId": option_id,
                "value": value,
            }),
            CONFIG_TIMEOUT,
        )
        .await;

    match primary {
        Ok(val) => Ok(val),
        Err(primary_err) => {
            if option_id == "model" || category == Some(AgentConfigCategory::Model) {
                client
                    .request(
                        "session/set_model",
                        json!({
                            "sessionId": session_id,
                            "modelId": value,
                        }),
                        CONFIG_TIMEOUT,
                    )
                    .await
                    .with_context(|| {
                        format!("fallback session/set_model failed after {primary_err}")
                    })
            } else if option_id == "mode" || category == Some(AgentConfigCategory::Mode) {
                client
                    .request(
                        "session/set_mode",
                        json!({
                            "sessionId": session_id,
                            "modeId": value,
                        }),
                        CONFIG_TIMEOUT,
                    )
                    .await
                    .with_context(|| {
                        format!("fallback session/set_mode failed after {primary_err}")
                    })
            } else {
                Err(primary_err)
            }
        }
    }
}

async fn build_prompt_blocks(
    text: &str,
    attachments: &[AgentAttachment],
    supports_images: bool,
) -> Vec<Value> {
    let mut blocks = Vec::with_capacity(attachments.len() + 1);
    if !text.is_empty() || attachments.is_empty() {
        blocks.push(json!({
            "type": "text",
            "text": text,
        }));
    }

    for att in attachments {
        match att.kind {
            AgentAttachmentKind::Image => {
                if supports_images && let Some((b64, mime)) = read_image_as_base64(att).await {
                    blocks.push(json!({
                        "type": "image",
                        "data": b64,
                        "mimeType": mime,
                    }));
                    continue;
                }
                blocks.push(json!({
                    "type": "text",
                    "text": format!("[Attached image: {}]", att.path),
                }));
            }
            AgentAttachmentKind::File => {
                blocks.push(json!({
                    "type": "text",
                    "text": format!("[Attached file: {}]", att.path),
                }));
            }
        }
    }
    blocks
}

async fn read_image_as_base64(att: &AgentAttachment) -> Option<(String, String)> {
    let meta = tokio::fs::metadata(&att.path).await.ok()?;
    if meta.len() as usize > MAX_INLINE_IMAGE_BYTES {
        return None;
    }
    let bytes = tokio::fs::read(&att.path).await.ok()?;
    let mime = att
        .mime_type
        .clone()
        .unwrap_or_else(|| guess_image_mime(&att.path).to_string());
    let encoded = base64::engine::general_purpose::STANDARD.encode(bytes);
    Some((encoded, mime))
}

fn guess_image_mime(path: &str) -> &'static str {
    let ext = Path::new(path)
        .extension()
        .and_then(|s| s.to_str())
        .map(str::to_ascii_lowercase);
    match ext.as_deref() {
        Some("jpg") | Some("jpeg") => "image/jpeg",
        Some("webp") => "image/webp",
        Some("gif") => "image/gif",
        _ => "image/png",
    }
}

async fn handle_fs_read(params: &Value) -> Result<Value> {
    let path = params
        .get("path")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow::anyhow!("fs/read_text_file missing `path`"))?;
    let content = tokio::fs::read_to_string(path)
        .await
        .with_context(|| format!("failed to read `{path}`"))?;

    let start_line = params.get("line").and_then(Value::as_u64).unwrap_or(1);
    let limit = params.get("limit").and_then(Value::as_u64);
    if start_line <= 1 && limit.is_none() {
        return Ok(json!({ "content": content }));
    }

    let skip = start_line.saturating_sub(1) as usize;
    let sliced: Vec<&str> = match limit {
        Some(lim) => content.lines().skip(skip).take(lim as usize).collect(),
        None => content.lines().skip(skip).collect(),
    };
    Ok(json!({ "content": sliced.join("\n") }))
}

async fn handle_fs_write(params: &Value) -> Result<Value> {
    let path = params
        .get("path")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow::anyhow!("fs/write_text_file missing `path`"))?;
    let content = params
        .get("content")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow::anyhow!("fs/write_text_file missing `content`"))?;

    if let Some(parent) = Path::new(path).parent()
        && !parent.as_os_str().is_empty()
    {
        tokio::fs::create_dir_all(parent).await?;
    }
    tokio::fs::write(path, content)
        .await
        .with_context(|| format!("failed to write `{path}`"))?;
    Ok(json!({}))
}

async fn emit_fatal(
    event_tx: &mpsc::Sender<DriverEvent>,
    client: &StdioJsonRpcClient,
    terminals: &Arc<ClientTerminals>,
    message: String,
) {
    let _ = event_tx
        .send(DriverEvent::Error {
            message: message.clone(),
        })
        .await;
    let _ = event_tx
        .send(DriverEvent::Exited {
            reason: Some(message),
        })
        .await;
    terminals.kill_all().await;
    client.shutdown();
}

struct ManagedTerminal {
    output: Arc<Mutex<Vec<u8>>>,
    truncated: Arc<Mutex<bool>>,
    exit_code: Arc<Mutex<Option<i32>>>,
    done_notify: Arc<tokio::sync::Notify>,
    kill_tx: Mutex<Option<oneshot::Sender<()>>>,
}

struct ClientTerminals {
    default_cwd: String,
    next_id: Mutex<u64>,
    entries: Mutex<HashMap<String, Arc<ManagedTerminal>>>,
}

impl ClientTerminals {
    fn new(default_cwd: String) -> Self {
        Self {
            default_cwd,
            next_id: Mutex::new(1),
            entries: Mutex::new(HashMap::new()),
        }
    }

    async fn handle(&self, method: &str, params: &Value) -> Result<Value> {
        match method {
            "terminal/create" => self.create(params).await,
            "terminal/output" => self.output(params).await,
            "terminal/wait_for_exit" => self.wait_for_exit(params).await,
            "terminal/kill" => self.kill(params).await,
            "terminal/release" => self.release(params).await,
            _ => Err(anyhow::anyhow!("unsupported terminal method: {method}")),
        }
    }

    async fn create(&self, params: &Value) -> Result<Value> {
        let command = params
            .get("command")
            .and_then(Value::as_str)
            .ok_or_else(|| anyhow::anyhow!("terminal/create missing `command`"))?;
        let args: Vec<String> = params
            .get("args")
            .and_then(Value::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(Value::as_str)
                    .map(str::to_string)
                    .collect()
            })
            .unwrap_or_default();
        let cwd = params
            .get("cwd")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .unwrap_or(&self.default_cwd);
        let byte_limit = params
            .get("outputByteLimit")
            .and_then(Value::as_u64)
            .map(|n| n as usize)
            .unwrap_or(DEFAULT_TERMINAL_OUTPUT_LIMIT);

        let mut cmd = Command::new(command);
        cmd.args(&args)
            .current_dir(cwd)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        if let Some(envs) = params.get("env").and_then(Value::as_array) {
            for e in envs {
                if let (Some(k), Some(v)) = (
                    e.get("name").and_then(Value::as_str),
                    e.get("value").and_then(Value::as_str),
                ) {
                    cmd.env(k, v);
                }
            }
        }

        let mut child = cmd
            .spawn()
            .with_context(|| format!("terminal/create failed to spawn `{command}`"))?;
        let stdout = child.stdout.take();
        let stderr = child.stderr.take();

        let output = Arc::new(Mutex::new(Vec::<u8>::new()));
        let truncated = Arc::new(Mutex::new(false));
        let exit_code = Arc::new(Mutex::new(None));
        let done_notify = Arc::new(tokio::sync::Notify::new());
        let (kill_tx, mut kill_rx) = oneshot::channel::<()>();

        if let Some(mut out) = stdout {
            let buf_ref = output.clone();
            let trunc_ref = truncated.clone();
            tokio::spawn(async move {
                let mut tmp = [0u8; 4096];
                while let Ok(n) = out.read(&mut tmp).await {
                    if n == 0 {
                        break;
                    }
                    append_bounded(&buf_ref, &trunc_ref, &tmp[..n], byte_limit).await;
                }
            });
        }
        if let Some(mut err) = stderr {
            let buf_ref = output.clone();
            let trunc_ref = truncated.clone();
            tokio::spawn(async move {
                let mut tmp = [0u8; 4096];
                while let Ok(n) = err.read(&mut tmp).await {
                    if n == 0 {
                        break;
                    }
                    append_bounded(&buf_ref, &trunc_ref, &tmp[..n], byte_limit).await;
                }
            });
        }

        let exit_ref = exit_code.clone();
        let notify_ref = done_notify.clone();
        tokio::spawn(async move {
            let status = tokio::select! {
                res = child.wait() => res.ok(),
                _ = &mut kill_rx => {
                    let _ = child.start_kill();
                    tokio::time::timeout(Duration::from_secs(2), child.wait())
                        .await
                        .ok()
                        .and_then(|r| r.ok())
                }
            };
            *exit_ref.lock().await = Some(status.and_then(|s| s.code()).unwrap_or(-1));
            notify_ref.notify_waiters();
        });

        let term_id = {
            let mut n = self.next_id.lock().await;
            let id = format!("term-{}", *n);
            *n += 1;
            id
        };
        let managed = Arc::new(ManagedTerminal {
            output,
            truncated,
            exit_code,
            done_notify,
            kill_tx: Mutex::new(Some(kill_tx)),
        });
        self.entries.lock().await.insert(term_id.clone(), managed);
        Ok(json!({ "terminalId": term_id }))
    }

    async fn output(&self, params: &Value) -> Result<Value> {
        let term = self.get_terminal(params).await?;
        let text = String::from_utf8_lossy(&term.output.lock().await).to_string();
        let truncated = *term.truncated.lock().await;
        let exit_status = term
            .exit_code
            .lock()
            .await
            .map(|code| json!({ "exitCode": code }));
        Ok(json!({
            "output": text,
            "truncated": truncated,
            "exitStatus": exit_status,
        }))
    }

    async fn wait_for_exit(&self, params: &Value) -> Result<Value> {
        let term = self.get_terminal(params).await?;
        loop {
            let notified = term.done_notify.notified();
            if let Some(code) = *term.exit_code.lock().await {
                return Ok(json!({ "exitCode": code }));
            }
            notified.await;
        }
    }

    async fn kill(&self, params: &Value) -> Result<Value> {
        let term = self.get_terminal(params).await?;
        if let Some(tx) = term.kill_tx.lock().await.take() {
            let _ = tx.send(());
        }
        Ok(json!({}))
    }

    async fn release(&self, params: &Value) -> Result<Value> {
        let id = params
            .get("terminalId")
            .and_then(Value::as_str)
            .ok_or_else(|| anyhow::anyhow!("missing `terminalId`"))?;
        if let Some(term) = self.entries.lock().await.remove(id)
            && let Some(tx) = term.kill_tx.lock().await.take()
        {
            let _ = tx.send(());
        }
        Ok(json!({}))
    }

    async fn kill_all(&self) {
        let entries: Vec<Arc<ManagedTerminal>> =
            self.entries.lock().await.drain().map(|(_, v)| v).collect();
        for term in entries {
            if let Some(tx) = term.kill_tx.lock().await.take() {
                let _ = tx.send(());
            }
        }
    }

    async fn get_terminal(&self, params: &Value) -> Result<Arc<ManagedTerminal>> {
        let id = params
            .get("terminalId")
            .and_then(Value::as_str)
            .ok_or_else(|| anyhow::anyhow!("missing `terminalId`"))?;
        self.entries
            .lock()
            .await
            .get(id)
            .cloned()
            .ok_or_else(|| anyhow::anyhow!("unknown terminalId `{id}`"))
    }
}

async fn append_bounded(
    buf: &Arc<Mutex<Vec<u8>>>,
    truncated: &Arc<Mutex<bool>>,
    chunk: &[u8],
    limit: usize,
) {
    let mut b = buf.lock().await;
    if b.len() >= limit {
        *truncated.lock().await = true;
        return;
    }
    let avail = limit - b.len();
    if chunk.len() > avail {
        b.extend_from_slice(&chunk[..avail]);
        *truncated.lock().await = true;
    } else {
        b.extend_from_slice(chunk);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use nyaterminal_proto::{AgentStatus, AgentTimelineItem, ToolCallStatus};
    use std::collections::BTreeMap;

    #[tokio::test]
    async fn acp_driver_concurrent_permission_cancel_and_config_fallback() {
        let mock_script = r#"
import sys, json

def send(obj):
    print(json.dumps(obj), flush=True)

session_id = "sess-mock-1"
for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get("method")
    req_id = msg.get("id")
    params = msg.get("params", {})

    if method == "initialize":
        send({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "protocolVersion": 1,
                "agentCapabilities": {
                    "loadSession": True,
                    "promptCapabilities": {"image": True},
                    "_meta": {"antigravity": {"turnUsage": True}}
                }
            }
        })
    elif method == "session/new":
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": session_id,
                "update": {
                    "sessionUpdate": "available_commands_update",
                    "availableCommands": [{"name": "compact", "description": "Compact"}]
                }
            }
        })
        send({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {
                "sessionId": session_id,
                "models": {
                    "currentModelId": "m-default",
                    "availableModels": [
                        {"modelId": "m-default", "name": "Default Model"},
                        {"modelId": "m-fast", "name": "Fast Model"}
                    ]
                }
            }
        })
    elif method == "session/set_config_option":
        # Reject set_config_option to test fallback to session/set_model
        send({
            "jsonrpc": "2.0",
            "id": req_id,
            "error": {"code": -32601, "message": "not implemented"}
        })
    elif method == "session/set_model":
        send({"jsonrpc": "2.0", "id": req_id, "result": {}})
    elif method == "session/prompt":
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": session_id,
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "tc-perm",
                    "name": "run_command",
                    "title": "Run echo",
                    "kind": "execute",
                    "status": "pending"
                }
            }
        })
        send({
            "jsonrpc": "2.0",
            "id": 777,
            "method": "session/request_permission",
            "params": {
                "sessionId": session_id,
                "toolCall": {"toolCallId": "tc-perm", "title": "Run echo", "kind": "execute"},
                "options": [
                    {"optionId": "allow-once", "name": "Allow once", "kind": "allow_once"},
                    {"optionId": "deny-once", "name": "Reject", "kind": "reject_once"}
                ]
            }
        })
        # Wait for client's permission response while session/prompt is still open!
        reply_line = sys.stdin.readline()
        reply = json.loads(reply_line)
        outcome = reply["result"]["outcome"]
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": session_id,
                "update": {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": "tc-perm",
                    "status": "completed",
                    "rawOutput": outcome.get("optionId", "cancelled")
                }
            }
        })
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": session_id,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "messageId": "msg-1",
                    "content": {"type": "text", "text": "All done!"}
                }
            }
        })
        send({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {"stopReason": "end_turn"}
        })
"#;

        let mut handle = spawn(AcpLaunchConfig {
            program: PathBuf::from("python3"),
            args: vec!["-u".into(), "-c".into(), mock_script.into()],
            cwd: "/tmp".into(),
            env_overrides: Vec::new(),
            model: None,
            mode: None,
            effort: None,
            resume_external_id: None,
            base_capabilities: AgentCapabilities::default(),
        })
        .await
        .expect("spawn mock ACP");

        // Wait for SessionReady
        let mut ready = false;
        while let Some(ev) = tokio::time::timeout(Duration::from_secs(5), handle.event_rx.recv())
            .await
            .expect("timeout waiting ready")
        {
            if let DriverEvent::SessionReady {
                external_session_id,
                commands,
                config_options,
                ..
            } = ev
            {
                assert_eq!(external_session_id.as_deref(), Some("sess-mock-1"));
                assert_eq!(commands.len(), 1);
                assert_eq!(config_options.len(), 1);
                ready = true;
                break;
            }
        }
        assert!(ready);

        // Verify SetConfig falls back cleanly to session/set_model
        let (cfg_tx, cfg_rx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::SetConfig {
                option_id: "model".into(),
                value: "m-fast".into(),
                reply: cfg_tx,
            })
            .await
            .unwrap();
        cfg_rx.await.unwrap().expect("set_model fallback succeeded");

        // SendPrompt and approve concurrent permission request
        let (p_tx, p_rx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::SendPrompt {
                text: "Run echo".into(),
                attachments: Vec::new(),
                steer: false,
                reply: p_tx,
            })
            .await
            .unwrap();
        p_rx.await.unwrap().expect("prompt dispatched");

        let mut saw_tool_done = false;
        let mut saw_text = false;
        let mut saw_done = false;
        while let Some(ev) = tokio::time::timeout(Duration::from_secs(5), handle.event_rx.recv())
            .await
            .expect("timeout waiting turn events")
        {
            match ev {
                DriverEvent::InteractionRequested(inter) => {
                    let (r_tx, r_rx) = oneshot::channel();
                    handle
                        .cmd_tx
                        .send(DriverCommand::RespondInteraction {
                            reply_payload: InteractionReply {
                                request_id: inter.request_id,
                                selected_option_id: Some("allow-once".into()),
                                answers: BTreeMap::new(),
                                free_text: None,
                                allow: true,
                            },
                            reply: r_tx,
                        })
                        .await
                        .unwrap();
                    r_rx.await.unwrap().expect("permission reply ok");
                }
                DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                    status: ToolCallStatus::Completed,
                    output,
                    ..
                }) => {
                    assert_eq!(output.as_deref(), Some("allow-once"));
                    saw_tool_done = true;
                }
                DriverEvent::MessageAppend { delta, .. } if delta == "All done!" => {
                    saw_text = true;
                }
                DriverEvent::StatusChanged {
                    status: AgentStatus::Done,
                    ..
                } => {
                    saw_done = true;
                    break;
                }
                _ => {}
            }
        }

        assert!(saw_tool_done);
        assert!(saw_text);
        assert!(saw_done);
        let _ = handle.cmd_tx.send(DriverCommand::Shutdown).await;
    }

    #[tokio::test]
    async fn acp_driver_cancel_unblocks_permission_and_supports_session_load() {
        let mock_script = r#"
import sys, json

def send(obj):
    print(json.dumps(obj), flush=True)

session_id = None
for line in sys.stdin:
    msg = json.loads(line)
    method = msg.get("method")
    req_id = msg.get("id")
    params = msg.get("params", {})

    if method == "initialize":
        send({
            "jsonrpc": "2.0",
            "id": req_id,
            "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}
        })
    elif method == "session/load":
        session_id = params["sessionId"]
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": session_id,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "messageId": "hist-1",
                    "content": {"type": "text", "text": "Previous reply"}
                }
            }
        })
        send({"jsonrpc": "2.0", "id": req_id, "result": {}})
    elif method == "session/prompt":
        send({
            "jsonrpc": "2.0",
            "id": 901,
            "method": "session/request_permission",
            "params": {
                "sessionId": session_id,
                "toolCall": {"toolCallId": "tc-block", "title": "Delete file", "kind": "edit"},
                "options": [{"optionId": "allow-1", "name": "Allow", "kind": "allow_once"}]
            }
        })
        # Read cancelled outcome + session/cancel notification
        got_cancel_outcome = False
        got_cancel_notif = False
        while not (got_cancel_outcome and got_cancel_notif):
            nxt = json.loads(sys.stdin.readline())
            if nxt.get("id") == 901 and nxt.get("result", {}).get("outcome", {}).get("outcome") == "cancelled":
                got_cancel_outcome = True
            elif nxt.get("method") == "session/cancel":
                got_cancel_notif = True
        send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "cancelled"}})
"#;

        let mut handle = spawn(AcpLaunchConfig {
            program: PathBuf::from("python3"),
            args: vec!["-u".into(), "-c".into(), mock_script.into()],
            cwd: "/tmp".into(),
            env_overrides: Vec::new(),
            model: None,
            mode: None,
            effort: None,
            resume_external_id: Some("resumed-sess-42".into()),
            base_capabilities: AgentCapabilities::default(),
        })
        .await
        .expect("spawn mock ACP for resume/cancel");

        let mut saw_history = false;
        let mut saw_ready = false;
        while let Some(ev) = tokio::time::timeout(Duration::from_secs(5), handle.event_rx.recv())
            .await
            .expect("timeout waiting resume ready")
        {
            match ev {
                DriverEvent::MessageAppend { delta, .. } if delta == "Previous reply" => {
                    saw_history = true;
                }
                DriverEvent::SessionReady {
                    external_session_id,
                    ..
                } => {
                    assert_eq!(external_session_id.as_deref(), Some("resumed-sess-42"));
                    saw_ready = true;
                    break;
                }
                _ => {}
            }
        }
        assert!(saw_history);
        assert!(saw_ready);

        // Start a prompt, then cancel while waiting for permission
        let (p_tx, p_rx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::SendPrompt {
                text: "Do risky thing".into(),
                attachments: Vec::new(),
                steer: false,
                reply: p_tx,
            })
            .await
            .unwrap();
        p_rx.await.unwrap().unwrap();

        let mut saw_resolved = false;
        let mut saw_cancelled_done = false;
        while let Some(ev) = tokio::time::timeout(Duration::from_secs(5), handle.event_rx.recv())
            .await
            .expect("timeout waiting cancel")
        {
            match ev {
                DriverEvent::InteractionRequested(_) => {
                    let (c_tx, c_rx) = oneshot::channel();
                    handle
                        .cmd_tx
                        .send(DriverCommand::CancelTurn {
                            subagent_node_id: None,
                            reply: c_tx,
                        })
                        .await
                        .unwrap();
                    c_rx.await.unwrap().unwrap();
                }
                DriverEvent::InteractionResolved { .. } => {
                    saw_resolved = true;
                }
                DriverEvent::StatusChanged {
                    status: AgentStatus::Done,
                    summary: Some(s),
                    ..
                } if s == "Turn cancelled" => {
                    saw_cancelled_done = true;
                    break;
                }
                _ => {}
            }
        }
        assert!(saw_resolved);
        assert!(saw_cancelled_done);
        let _ = handle.cmd_tx.send(DriverCommand::Shutdown).await;
    }
}

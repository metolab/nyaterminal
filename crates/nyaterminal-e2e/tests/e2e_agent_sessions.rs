mod common;

use common::{
    TempDirGuard, approve, default_daemon_options, default_relay_config, wait_peer_connected,
    wait_socket_ready, wait_until,
};
use nyaterminal_core::{AgentStreamEvent, FleetEngine};
use nyaterminal_crypto::NodeIdentity;
use nyaterminal_proto::{
    AgentBlockKind, AgentConfigCategory, AgentConfigOption, AgentEventKind, AgentMessageRole,
    AgentProviderId, AgentQuotaState, AgentSessionId, AgentSessionSnapshot, AgentSlashCommand,
    AgentStatus, AgentTimelineItem, AgentUsageState, InteractionKind, InteractionReply, NodeId,
    PendingInteraction, ROOT_AGENT_NODE_ID, SequencedAgentEvent, SubagentInfo, SubagentStatus,
    ToolCallStatus, ToolCategory,
};
use nyaterminal_relay::{RelayDb, start_relay_server};
use nyaterminal_transport::CarrierKind;
use nyaterminald::start_daemon;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

fn write_executable_script(dir: &Path, filename: &str, body: &str) -> PathBuf {
    let path = dir.join(filename);
    std::fs::write(&path, body).expect("write mock executable script");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755))
            .expect("chmod mock executable script");
    }
    path
}

/// Client-side canonical state mirror built from `AgentStreamEvent::Snapshot` and
/// incremental `AgentStreamEvent::Events`, eliminating races between initial
/// bootstrap events and attach timing.
#[derive(Default)]
struct AgentStreamMirror {
    saw_snapshot: bool,
    last_epoch: u64,
    last_seq: u64,
    external_session_id: Option<String>,
    status: AgentStatus,
    items: Vec<AgentTimelineItem>,
    subagents: BTreeMap<String, SubagentInfo>,
    pending_interactions: BTreeMap<String, PendingInteraction>,
    config_options: Vec<AgentConfigOption>,
    commands: Vec<AgentSlashCommand>,
    usage: AgentUsageState,
    quota: Option<AgentQuotaState>,
    prompt_suggestions: Vec<String>,
    raw_events: Vec<SequencedAgentEvent>,
    closed: Option<Option<String>>,
}

impl AgentStreamMirror {
    fn apply_stream_event(&mut self, ev: AgentStreamEvent) {
        match ev {
            AgentStreamEvent::Snapshot { snapshot, .. } => {
                self.saw_snapshot = true;
                self.last_epoch = snapshot.info.epoch;
                self.last_seq = snapshot.seq;
                self.external_session_id = snapshot.info.external_session_id;
                self.status = snapshot.info.agent.status;
                self.items = snapshot.items;
                self.subagents = snapshot
                    .subagents
                    .into_iter()
                    .map(|s| (s.node_id.clone(), s))
                    .collect();
                self.pending_interactions = snapshot
                    .pending_interactions
                    .into_iter()
                    .map(|p| (p.request_id.clone(), p))
                    .collect();
                self.config_options = snapshot.config_options;
                self.commands = snapshot.commands;
                self.usage = snapshot.usage;
                self.quota = snapshot.quota;
                self.prompt_suggestions = snapshot.prompt_suggestions;
            }
            AgentStreamEvent::Events { epoch, events } => {
                self.last_epoch = epoch;
                for seq_ev in events {
                    assert!(
                        seq_ev.seq > self.last_seq,
                        "non-monotonic agent event seq: got {} after {}",
                        seq_ev.seq,
                        self.last_seq
                    );
                    self.last_seq = seq_ev.seq;
                    self.apply_event_kind(seq_ev.event.clone());
                    self.raw_events.push(seq_ev);
                }
            }
            AgentStreamEvent::Closed { reason } => {
                self.closed = Some(reason);
            }
        }
    }

    fn apply_event_kind(&mut self, kind: AgentEventKind) {
        match kind {
            AgentEventKind::ItemUpsert(item) => {
                if let Some(existing) = self.items.iter_mut().find(|i| i.id() == item.id()) {
                    *existing = item;
                } else {
                    self.items.push(item);
                }
            }
            AgentEventKind::MessageAppend {
                item_id,
                node_id,
                role,
                kind,
                delta,
                finished,
            } => {
                if let Some(AgentTimelineItem::Message {
                    text, streaming, ..
                }) = self.items.iter_mut().find(|i| i.id() == item_id)
                {
                    text.push_str(&delta);
                    *streaming = !finished;
                } else {
                    self.items.push(AgentTimelineItem::Message {
                        item_id,
                        node_id,
                        role,
                        kind,
                        text: delta,
                        streaming: !finished,
                        created_at: 0,
                    });
                }
            }
            AgentEventKind::ToolOutputAppend { call_id, delta, .. } => {
                if let Some(AgentTimelineItem::ToolCall { output, .. }) =
                    self.items.iter_mut().find(|i| i.id() == call_id)
                {
                    output.get_or_insert_with(String::new).push_str(&delta);
                }
            }
            AgentEventKind::SubagentUpsert(sub) => {
                self.subagents.insert(sub.node_id.clone(), sub);
            }
            AgentEventKind::InteractionRequested(inter) => {
                self.pending_interactions
                    .insert(inter.request_id.clone(), inter);
            }
            AgentEventKind::InteractionResolved { request_id } => {
                self.pending_interactions.remove(&request_id);
            }
            AgentEventKind::UsageUpdated(u) => {
                self.usage = u;
            }
            AgentEventKind::QuotaUpdated(q) => {
                self.quota = Some(q);
            }
            AgentEventKind::ConfigOptionsUpdated(opts) => {
                self.config_options = opts;
            }
            AgentEventKind::CommandsUpdated(cmds) => {
                self.commands = cmds;
            }
            AgentEventKind::StatusUpdated {
                agent,
                external_session_id,
                ..
            } => {
                self.status = agent.status;
                if let Some(ext) = external_session_id {
                    self.external_session_id = Some(ext);
                }
            }
            AgentEventKind::PromptSuggestionsUpdated(s) => {
                self.prompt_suggestions = s;
            }
            AgentEventKind::SessionError { .. } => {}
        }
    }

    fn config_option(&self, id: &str) -> Option<&AgentConfigOption> {
        self.config_options.iter().find(|o| o.id == id)
    }

    fn has_config_category(&self, cat: AgentConfigCategory) -> bool {
        self.config_options.iter().any(|o| o.category == cat)
    }

    fn assistant_text_concat(&self, node_id: &str) -> String {
        self.items
            .iter()
            .filter_map(|item| match item {
                AgentTimelineItem::Message {
                    node_id: nid,
                    role: AgentMessageRole::Assistant,
                    kind: AgentBlockKind::Text,
                    text,
                    ..
                } if nid == node_id => Some(text.as_str()),
                _ => None,
            })
            .collect::<Vec<_>>()
            .join("\n")
    }
}

async fn pump_until<F>(
    rx: &mut mpsc::Receiver<AgentStreamEvent>,
    mirror: &mut AgentStreamMirror,
    timeout: Duration,
    desc: &str,
    mut pred: F,
) where
    F: FnMut(&AgentStreamMirror) -> bool,
{
    if pred(mirror) {
        return;
    }
    let deadline = Instant::now() + timeout;
    loop {
        let rem = deadline.saturating_duration_since(Instant::now());
        assert!(
            !rem.is_zero(),
            "timed out after {timeout:?} waiting for: {desc}; status={:?}, seq={}, items={}, subagents={}, pending_interactions={}, config_options={:?}, commands={}",
            mirror.status,
            mirror.last_seq,
            mirror.items.len(),
            mirror.subagents.len(),
            mirror.pending_interactions.len(),
            mirror
                .config_options
                .iter()
                .map(|o| (&o.id, &o.current_value))
                .collect::<Vec<_>>(),
            mirror.commands.len(),
        );
        match tokio::time::timeout(rem, rx.recv()).await {
            Ok(Some(ev)) => {
                mirror.apply_stream_event(ev);
                if pred(mirror) {
                    return;
                }
            }
            Ok(None) => {
                panic!(
                    "agent stream channel closed unexpectedly while waiting for: {desc}; closed={:?}",
                    mirror.closed
                );
            }
            Err(_) => {
                panic!(
                    "timed out after {timeout:?} waiting for: {desc}; status={:?}, seq={}, items={}, subagents={}",
                    mirror.status,
                    mirror.last_seq,
                    mirror.items.len(),
                    mirror.subagents.len(),
                );
            }
        }
    }
}

async fn recv_cold_snapshot(
    rx: &mut mpsc::Receiver<AgentStreamEvent>,
    timeout: Duration,
) -> AgentSessionSnapshot {
    let ev = tokio::time::timeout(timeout, rx.recv())
        .await
        .expect("timed out waiting for cold-attach snapshot")
        .expect("stream closed before cold-attach snapshot");
    match ev {
        AgentStreamEvent::Snapshot { snapshot, resync } => {
            assert!(
                !resync,
                "expected initial cold-attach snapshot (resync=false)"
            );
            *snapshot
        }
        other => panic!("expected AgentStreamEvent::Snapshot on cold attach, got {other:?}"),
    }
}

async fn wait_fleet_session_present(
    fleet: &FleetEngine,
    node_id: &NodeId,
    sid: &AgentSessionId,
    expected_present: bool,
    timeout: Duration,
) {
    let ok = wait_until(timeout, Duration::from_millis(40), || async {
        let snap = fleet.snapshot().await;
        let present = snap
            .nodes
            .iter()
            .find(|n| &n.info.node_id == node_id)
            .is_some_and(|n| n.agent_sessions.iter().any(|s| &s.session_id == sid));
        (present == expected_present).then_some(())
    })
    .await;
    assert!(
        ok.is_some(),
        "timed out waiting for session {sid} present={expected_present} in FleetEngine snapshot for node {node_id}"
    );
}

const MOCK_CLAUDE_SCRIPT: &str = r#"#!/usr/bin/env python3
import sys, json

if "--version" in sys.argv[1:]:
    print("mock-claude 2.1.99", flush=True)
    sys.exit(0)

argv = sys.argv[1:]
assert "--input-format" in argv and "stream-json" in argv, f"bad argv: {argv}"
assert "--output-format" in argv, f"bad argv: {argv}"
assert "--permission-prompts" in argv and "host" in argv, f"bad argv: {argv}"
assert "--forward-subagent-text" in argv, f"bad argv: {argv}"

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

def handle_inbound_ctrl(msg):
    req_id = msg["request_id"]
    req = msg["request"]
    sub = req["subtype"]
    if sub == "initialize":
        emit({"type": "system", "subtype": "init", "session_id": "claude_e2e_sess_1"})
        ok_ctrl(req_id, {
            "commands": [
                {"name": "compact", "description": "Compact history", "argumentHint": "[focus]"},
                {"name": "review", "description": "Review workspace changes"}
            ],
            "models": [
                {
                    "value": "claude-sonnet-4-6",
                    "resolvedModel": "claude-sonnet-4-6",
                    "displayName": "Sonnet 4.6",
                    "description": "Balanced",
                    "supportsEffort": True,
                    "supportedEffortLevels": ["low", "medium", "high", "max"]
                },
                {
                    "value": "claude-opus-4-6",
                    "resolvedModel": "claude-opus-4-6",
                    "displayName": "Opus 4.6",
                    "description": "Deep reasoning",
                    "supportsEffort": True,
                    "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]
                }
            ],
            "current_permission_mode": "manual"
        })
    elif sub == "get_context_usage":
        ok_ctrl(req_id, {
            "categories": [
                {"name": "System prompt", "tokens": 2200},
                {"name": "Messages", "tokens": 6800}
            ],
            "totalTokens": 9000,
            "maxTokens": 200000
        })
    elif sub in ("set_model", "set_permission_mode", "set_effort"):
        ok_ctrl(req_id, {"ok": True})
    elif sub == "interrupt":
        ok_ctrl(req_id, {"interrupted": True})
    elif sub == "stop_task":
        ok_ctrl(req_id, {"stopped": req["task_id"]})

def read_ctrl_reply(expected_req_id):
    for raw in sys.stdin:
        line = raw.strip()
        if not line:
            continue
        msg = json.loads(line)
        if msg.get("type") == "control_request":
            handle_inbound_ctrl(msg)
            continue
        if msg.get("type") == "control_response":
            resp = msg.get("response", {})
            if resp.get("request_id") == expected_req_id:
                return resp.get("response", {})
    raise RuntimeError(f"EOF waiting for control_response {expected_req_id}")

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    msg = json.loads(line)
    mtype = msg.get("type")

    if mtype == "control_request":
        handle_inbound_ctrl(msg)
    elif mtype == "user":
        content = msg["message"]["content"]
        if content == "run e2e flow":
            # 1. Hook callback auto-reply
            emit({
                "type": "control_request",
                "request_id": "cli_hook_1",
                "request": {"subtype": "hook_callback", "callback_id": "pre_prompt"}
            })
            hook_resp = read_ctrl_reply("cli_hook_1")
            assert hook_resp.get("continue") is True, f"bad hook reply: {hook_resp}"

            # 2. Streaming thinking & text deltas
            emit({
                "type": "stream_event",
                "event": {
                    "type": "message_start",
                    "message": {
                        "id": "msg_e2e_1",
                        "usage": {"input_tokens": 1500, "cache_read_input_tokens": 400, "output_tokens": 0}
                    }
                }
            })
            emit({
                "type": "stream_event",
                "event": {"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": ""}}
            })
            emit({
                "type": "stream_event",
                "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "Analyzing workspace "}}
            })
            emit({
                "type": "stream_event",
                "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "and planning edits."}}
            })
            emit({"type": "stream_event", "event": {"type": "content_block_stop", "index": 0}})
            emit({
                "type": "stream_event",
                "event": {"type": "content_block_start", "index": 1, "content_block": {"type": "text", "text": ""}}
            })
            emit({
                "type": "stream_event",
                "event": {"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": "Applying requested "}}
            })
            emit({
                "type": "stream_event",
                "event": {"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": "changes now."}}
            })
            emit({"type": "stream_event", "event": {"type": "content_block_stop", "index": 1}})

            # 3. Edit permission request round-trip
            emit({
                "type": "assistant",
                "message": {
                    "id": "msg_e2e_1",
                    "content": [
                        {"type": "thinking", "thinking": "Analyzing workspace and planning edits."},
                        {"type": "text", "text": "Applying requested changes now."},
                        {
                            "type": "tool_use",
                            "id": "toolu_edit_1",
                            "name": "Edit",
                            "input": {"file_path": "/tmp/demo.rs", "old_string": "old_val", "new_string": "new_val"}
                        }
                    ]
                }
            })
            emit({
                "type": "control_request",
                "request_id": "cli_perm_edit_1",
                "request": {
                    "subtype": "can_use_tool",
                    "tool_name": "Edit",
                    "tool_use_id": "toolu_edit_1",
                    "input": {"file_path": "/tmp/demo.rs", "old_string": "old_val", "new_string": "new_val"}
                }
            })
            perm_resp = read_ctrl_reply("cli_perm_edit_1")
            assert perm_resp.get("behavior") == "allow", f"bad edit perm reply: {perm_resp}"

            emit({
                "type": "user",
                "message": {
                    "role": "user",
                    "content": [{
                        "type": "tool_result",
                        "tool_use_id": "toolu_edit_1",
                        "content": "Edited /tmp/demo.rs cleanly",
                        "is_error": False
                    }]
                }
            })

            # 4. AskUserQuestion round-trip
            emit({
                "type": "control_request",
                "request_id": "cli_ask_1",
                "request": {
                    "subtype": "can_use_tool",
                    "tool_name": "AskUserQuestion",
                    "input": {
                        "questions": [{
                            "header": "Profile",
                            "question": "Which build profile?",
                            "multiSelect": False,
                            "options": [
                                {"label": "Debug", "description": "Fast build"},
                                {"label": "Release", "description": "Optimized build"}
                            ]
                        }]
                    }
                }
            })
            ask_resp = read_ctrl_reply("cli_ask_1")
            assert ask_resp.get("behavior") == "allow", f"bad ask reply: {ask_resp}"
            assert ask_resp["updatedInput"]["answers"]["Which build profile?"] == "Release", f"bad ask answers: {ask_resp}"

            # 5. Nested subagent lifecycle (parent_tool_use_id + task_started/task_progress/task_notification)
            emit({
                "type": "assistant",
                "message": {
                    "id": "msg_e2e_1b",
                    "content": [{
                        "type": "tool_use",
                        "id": "toolu_sub_1",
                        "name": "Agent",
                        "input": {"description": "Inspect crate", "subagent_type": "Explore"}
                    }]
                }
            })
            emit({
                "type": "system",
                "subtype": "task_started",
                "task_id": "task_sub_1",
                "tool_use_id": "toolu_sub_1",
                "description": "Inspect crate",
                "agent_type": "Explore"
            })
            emit({
                "type": "stream_event",
                "parent_tool_use_id": "toolu_sub_1",
                "event": {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}
            })
            emit({
                "type": "stream_event",
                "parent_tool_use_id": "toolu_sub_1",
                "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Subagent verified Cargo.toml"}}
            })
            emit({
                "type": "stream_event",
                "parent_tool_use_id": "toolu_sub_1",
                "event": {"type": "content_block_stop", "index": 0}
            })
            emit({
                "type": "system",
                "subtype": "task_progress",
                "task_id": "task_sub_1",
                "summary": "Scanning modules",
                "usage": {"input_tokens": 250, "output_tokens": 80, "total_tokens": 330, "tool_uses": 3}
            })
            emit({
                "type": "system",
                "subtype": "task_notification",
                "task_id": "task_sub_1",
                "status": "completed",
                "summary": "Subagent finished inspection",
                "usage": {"input_tokens": 400, "output_tokens": 120, "total_tokens": 520, "tool_uses": 4}
            })
            emit({
                "type": "user",
                "message": {
                    "role": "user",
                    "content": [{
                        "type": "tool_result",
                        "tool_use_id": "toolu_sub_1",
                        "content": "Subagent finished inspection",
                        "is_error": False
                    }]
                }
            })

            # 6. Rate limit event (five_hour & seven_day) + prompt suggestion + result
            emit({
                "type": "rate_limit_event",
                "rate_limit_info": {
                    "status": "allowed",
                    "overageStatus": "allowed",
                    "unifiedWindows": {
                        "five_hour": {"utilization": 0.35, "resetsAt": 1735490000},
                        "seven_day": {"utilization": 0.12, "resetsAt": 1736000000}
                    }
                }
            })
            emit({
                "type": "prompt_suggestion",
                "suggestion": "Run cargo clippy"
            })
            emit({
                "type": "result",
                "subtype": "success",
                "is_error": False,
                "session_id": "claude_e2e_sess_1",
                "result": "All edits and checks completed.",
                "total_cost_usd": 0.0245,
                "usage": {
                    "input_tokens": 1500,
                    "cache_read_input_tokens": 400,
                    "output_tokens": 260
                },
                "modelUsage": {
                    "claude-sonnet-4-6": {"costUSD": 0.0245, "contextWindow": 200000}
                }
            })
        elif content == "fast resume delta":
            emit({
                "type": "stream_event",
                "event": {"type": "message_start", "message": {"id": "msg_e2e_2"}}
            })
            emit({
                "type": "stream_event",
                "event": {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}}
            })
            emit({
                "type": "stream_event",
                "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "Delta turn after fast resume."}}
            })
            emit({"type": "stream_event", "event": {"type": "content_block_stop", "index": 0}})
            emit({
                "type": "result",
                "subtype": "success",
                "is_error": False,
                "session_id": "claude_e2e_sess_1",
                "result": "Delta turn done.",
                "total_cost_usd": 0.0310,
                "usage": {"input_tokens": 300, "output_tokens": 40},
                "modelUsage": {
                    "claude-opus-4-6": {"costUSD": 0.0310, "contextWindow": 200000}
                }
            })
"#;

const MOCK_CODEX_SCRIPT: &str = r#"#!/usr/bin/env python3
import sys, json

if "--version" in sys.argv[1:]:
    print("mock-codex 0.9.0", flush=True)
    sys.exit(0)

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

quota_reads = 0

for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    method = msg.get("method")
    req_id = msg.get("id")
    params = msg.get("params") or {}

    if method == "initialize":
        assert params["clientInfo"]["name"] == "nyaterminal"
        assert params["capabilities"]["experimentalApi"] is True
        reply(req_id, {"userAgent": "codex-e2e-mock/0.9"})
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
                "skills": [{"name": "audit", "description": "Run protocol audit", "enabled": True}]
            }]
        })
    elif method == "account/rateLimits/read":
        quota_reads += 1
        primary_pct = 18 if quota_reads == 1 else 27
        reply(req_id, {
            "rateLimits": {
                "limitId": "codex",
                "limitName": "Codex",
                "primary": {"usedPercent": primary_pct, "windowDurationMins": 300, "resetsAt": 1735689600},
                "secondary": {"usedPercent": 9, "windowDurationMins": 10080, "resetsAt": 1736208000},
                "credits": {"hasCredits": True, "unlimited": False, "balance": "15.50"},
                "planType": "plus"
            }
        })
    elif method == "thread/start":
        reply(req_id, {
            "thread": {"id": "thr_e2e_root", "cwd": params["cwd"], "turns": []},
            "model": "gpt-5.3-codex",
            "approvalPolicy": "on-request",
            "reasoningEffort": "medium"
        })
    elif method == "turn/start":
        assert params["threadId"] == "thr_e2e_root"
        reply(req_id, {"turn": {"id": "turn_e2e_1", "status": "inProgress", "items": []}})
        notif("turn/started", {"threadId": "thr_e2e_root", "turn": {"id": "turn_e2e_1", "status": "inProgress"}})
        notif("item/started", {"threadId": "thr_e2e_root", "item": {"type": "reasoning", "id": "rs_e2e_1", "summary": []}})
        notif("item/reasoning/summaryTextDelta", {"threadId": "thr_e2e_root", "itemId": "rs_e2e_1", "delta": "Planning command check"})
        notif("item/completed", {"threadId": "thr_e2e_root", "item": {"type": "reasoning", "id": "rs_e2e_1", "summary": ["Planning command check"]}})
        notif("item/started", {"threadId": "thr_e2e_root", "item": {"type": "commandExecution", "id": "cmd_e2e_1", "command": "cargo test --no-run", "cwd": "/tmp", "status": "inProgress"}})
        notif("item/commandExecution/outputDelta", {"threadId": "thr_e2e_root", "itemId": "cmd_e2e_1", "delta": "Building...\n"})
        server_req(601, "item/commandExecution/requestApproval", {
            "threadId": "thr_e2e_root",
            "turnId": "turn_e2e_1",
            "itemId": "cmd_e2e_1",
            "command": "cargo test --no-run",
            "cwd": "/tmp",
            "reason": "Verify test build"
        })
    elif method is None and req_id == 601:
        assert msg["result"] == {"decision": "accept"}, f"bad approval reply: {msg}"
        notif("item/completed", {"threadId": "thr_e2e_root", "item": {
            "type": "commandExecution",
            "id": "cmd_e2e_1",
            "command": "cargo test --no-run",
            "cwd": "/tmp",
            "status": "completed",
            "exitCode": 0,
            "aggregatedOutput": "Building...\nCompiled ok\n"
        }})
    elif method == "turn/steer":
        assert params["threadId"] == "thr_e2e_root"
        assert params["expectedTurnId"] == "turn_e2e_1"
        reply(req_id, {"turnId": "turn_e2e_1"})
        notif("item/completed", {"threadId": "thr_e2e_root", "item": {
            "type": "collabAgentToolCall",
            "id": "collab_e2e_1",
            "tool": "spawnAgent",
            "status": "completed",
            "senderThreadId": "thr_e2e_root",
            "receiverThreadIds": ["thr_e2e_child_1"],
            "prompt": "Audit protocol frames",
            "agentsStates": {
                "thr_e2e_child_1": {
                    "status": "completed",
                    "nickname": "Protocol Auditor",
                    "role": "explorer",
                    "message": "Frames verified"
                }
            }
        }})
        notif("thread/tokenUsage/updated", {
            "threadId": "thr_e2e_child_1",
            "tokenUsage": {
                "total": {"totalTokens": 1100, "inputTokens": 850, "cachedInputTokens": 150, "outputTokens": 250, "reasoningOutputTokens": 60},
                "last": {"totalTokens": 1100, "inputTokens": 850, "cachedInputTokens": 150, "outputTokens": 250, "reasoningOutputTokens": 60}
            }
        })
        notif("thread/tokenUsage/updated", {
            "threadId": "thr_e2e_root",
            "tokenUsage": {
                "total": {"totalTokens": 5200, "inputTokens": 4000, "cachedInputTokens": 1000, "outputTokens": 1200, "reasoningOutputTokens": 300},
                "last": {"totalTokens": 5200, "inputTokens": 4000, "cachedInputTokens": 1000, "outputTokens": 1200, "reasoningOutputTokens": 300},
                "modelContextWindow": 200000
            }
        })
        notif("item/agentMessage/delta", {"threadId": "thr_e2e_root", "itemId": "msg_e2e_1", "delta": "Steered audit complete!"})
        notif("item/completed", {"threadId": "thr_e2e_root", "item": {"type": "agentMessage", "id": "msg_e2e_1", "text": "Steered audit complete!"}})
        notif("turn/completed", {"threadId": "thr_e2e_root", "turn": {"id": "turn_e2e_1", "status": "completed"}})
    elif method == "thread/read":
        assert params["threadId"] == "thr_e2e_child_1"
        assert params["includeTurns"] is True
        reply(req_id, {
            "thread": {
                "id": "thr_e2e_child_1",
                "agentNickname": "Protocol Auditor",
                "agentRole": "explorer",
                "status": {"type": "idle"},
                "turns": [{
                    "id": "child_turn_e2e_1",
                    "status": "completed",
                    "items": [{
                        "type": "agentMessage",
                        "id": "child_msg_e2e_1",
                        "text": "Child thread timeline hydrated cleanly"
                    }]
                }]
            }
        })
"#;

/// Harmless stub binary used in live-AGY test to guarantee `list_agent_providers`
/// never executes any real `claude` or `codex` binary installed on the host.
const DUMMY_VERSION_STUB_SCRIPT: &str = r#"#!/usr/bin/env python3
import sys
print("stub-provider 0.0.0", flush=True)
sys.exit(0)
"#;

/// End-to-end test exercising full Mock Claude and Mock Codex native agent session
/// lifecycles across real `nyaterminal-relay`, `nyaterminald`, and `FleetEngine`
/// over Local Unix, Relayed E2EE (WSS), and Direct TCP E2EE carriers.
#[tokio::test]
async fn mock_claude_and_codex_e2e_over_unix_and_relay() {
    let tmp = TempDirGuard::new("agent-mock");
    let mock_claude_path =
        write_executable_script(tmp.path(), "mock_claude.py", MOCK_CLAUDE_SCRIPT);
    let mock_codex_path = write_executable_script(tmp.path(), "mock_codex.py", MOCK_CODEX_SCRIPT);
    let workspace_dir = tmp.path().join("workspace");
    std::fs::create_dir_all(&workspace_dir).unwrap();

    // 1. Spin up real nyaterminal-relay + nyaterminald
    let db = RelayDb::open(&tmp.path().join("relay.sqlite")).unwrap();
    let relay = start_relay_server(db.clone(), default_relay_config(true, None, vec![]))
        .await
        .unwrap();
    let relay_url = format!("https://127.0.0.1:{}", relay.local_addr.port());

    let host_id = NodeIdentity::generate();
    let unix_client_id = NodeIdentity::generate();
    let relay_client_id = NodeIdentity::generate();
    let direct_client_id = NodeIdentity::generate();
    approve(&db, &host_id, "agent-host", true, false);
    approve(&db, &relay_client_id, "agent-client-relay", false, true);
    approve(&db, &direct_client_id, "agent-client-direct", false, true);

    let sock_path = tmp.path().join("daemon/nyaterminald.sock");
    let daemon = start_daemon(default_daemon_options(
        host_id.clone(),
        tmp.path().join("daemon"),
        sock_path.clone(),
        Some(relay_url.clone()),
        true,
    ))
    .await
    .unwrap();
    wait_socket_ready(&sock_path, Duration::from_secs(5)).await;

    // Register mock python3 scripts (NEVER invoking real `claude` or `codex`!).
    daemon
        .manager
        .set_agent_binary_override(AgentProviderId::Claude, mock_claude_path.clone());
    daemon
        .manager
        .set_agent_binary_override(AgentProviderId::Codex, mock_codex_path.clone());

    // 2. Connect FleetEngine clients over BOTH Local Unix and Relayed E2EE (WSS),
    //    plus a Direct TCP E2EE client via relay `public_endpoints`.
    let unix_fleet = FleetEngine::new(unix_client_id, "0.5.0");
    let local_node_id = unix_fleet
        .connect_local_unix(&sock_path, "local-agent-host")
        .await
        .expect("connect local unix");
    assert_eq!(
        unix_fleet.peer_for(&local_node_id).await.unwrap().carrier(),
        CarrierKind::LocalUnix
    );

    let relay_fleet = FleetEngine::new(relay_client_id, "0.5.0");
    relay_fleet
        .connect_relay_loop(relay_url.clone(), true)
        .await;
    let relay_peer = wait_peer_connected(&relay_fleet, host_id.node_id()).await;
    assert_eq!(relay_peer.carrier(), CarrierKind::RelayWss);

    // Enable DirectTcp E2EE for a third client while keeping `relay_fleet` on RelayWss.
    db.update_node_config(
        host_id.node_id(),
        None,
        Some(vec![daemon.direct_addr.to_string()]),
        None,
    )
    .unwrap();
    relay.hub.broadcast_directory_now().await;

    let direct_fleet = FleetEngine::new(direct_client_id, "0.5.0");
    direct_fleet.connect_relay_loop(relay_url, true).await;
    let direct_peer = wait_peer_connected(&direct_fleet, host_id.node_id()).await;
    assert_eq!(direct_peer.carrier(), CarrierKind::DirectTcp);

    // ── PART A: Mock Claude E2E (Primary over RelayWss, second client over LocalUnix) ──

    let providers = relay_fleet
        .list_agent_providers(host_id.node_id())
        .await
        .expect("list_agent_providers over relay");
    let claude_avail = providers
        .iter()
        .find(|p| p.provider == AgentProviderId::Claude)
        .expect("claude availability entry");
    assert!(
        claude_avail.installed,
        "mock claude must be reported installed"
    );
    assert_eq!(
        claude_avail.binary_path.as_deref(),
        Some(mock_claude_path.to_string_lossy().as_ref())
    );
    assert_eq!(claude_avail.version.as_deref(), Some("mock-claude 2.1.99"));

    let claude_info = relay_fleet
        .create_agent_session(
            host_id.node_id(),
            AgentProviderId::Claude,
            Some(workspace_dir.to_string_lossy().to_string()),
            Some("claude-sonnet-4-6".into()),
            Some("manual".into()),
            Some("high".into()),
            None,
            BTreeMap::new(),
        )
        .await
        .expect("create mock claude session");
    let claude_sid = claude_info.session_id.clone();

    wait_fleet_session_present(
        &unix_fleet,
        &local_node_id,
        &claude_sid,
        true,
        Duration::from_secs(5),
    )
    .await;

    let (claude_tok1, mut claude_rx1) = relay_fleet
        .attach_agent_session(host_id.node_id(), claude_sid.clone(), None, None)
        .await
        .expect("attach mock claude over relay");
    let mut claude_mirror = AgentStreamMirror::default();

    // Wait for SessionReady metadata (commands + model/effort/mode config options).
    pump_until(
        &mut claude_rx1,
        &mut claude_mirror,
        Duration::from_secs(10),
        "Mock Claude SessionReady",
        |m| {
            m.saw_snapshot
                && m.external_session_id.as_deref() == Some("claude_e2e_sess_1")
                && !m.commands.is_empty()
                && m.config_option("model").is_some()
                && m.config_option("effort").is_some()
                && m.config_option("mode").is_some()
        },
    )
    .await;
    assert!(claude_mirror.commands.iter().any(|c| c.name == "compact"));
    assert_eq!(
        claude_mirror.config_option("model").unwrap().current_value,
        "claude-sonnet-4-6"
    );
    assert_eq!(
        claude_mirror.config_option("effort").unwrap().current_value,
        "high"
    );
    assert_eq!(
        claude_mirror.config_option("mode").unwrap().current_value,
        "manual"
    );

    // Send prompt to trigger full Claude turn.
    relay_fleet
        .send_agent_prompt(
            host_id.node_id(),
            claude_sid.clone(),
            "run e2e flow".into(),
            Vec::new(),
            false,
        )
        .await
        .expect("send mock claude prompt");

    // 1. Wait for streaming thinking & text deltas and Edit permission request.
    pump_until(
        &mut claude_rx1,
        &mut claude_mirror,
        Duration::from_secs(10),
        "Mock Claude Edit permission request",
        |m| {
            m.pending_interactions.values().any(|p| {
                p.kind == InteractionKind::Permission && p.tool_name.as_deref() == Some("Edit")
            })
        },
    )
    .await;

    assert!(claude_mirror.raw_events.iter().any(|ev| matches!(
        &ev.event,
        AgentEventKind::MessageAppend {
            kind: AgentBlockKind::Thinking,
            delta,
            ..
        } if delta.contains("Analyzing workspace")
    )));
    assert!(claude_mirror.raw_events.iter().any(|ev| matches!(
        &ev.event,
        AgentEventKind::MessageAppend {
            kind: AgentBlockKind::Text,
            delta,
            ..
        } if delta.contains("Applying requested")
    )));

    let edit_perm = claude_mirror
        .pending_interactions
        .values()
        .find(|p| p.kind == InteractionKind::Permission && p.tool_name.as_deref() == Some("Edit"))
        .cloned()
        .expect("Edit permission interaction");
    assert_eq!(edit_perm.diff.as_ref().unwrap().path, "/tmp/demo.rs");

    relay_fleet
        .respond_agent_interaction(
            host_id.node_id(),
            claude_sid.clone(),
            InteractionReply {
                request_id: edit_perm.request_id,
                selected_option_id: Some("allow".into()),
                answers: BTreeMap::new(),
                free_text: None,
                allow: true,
            },
        )
        .await
        .expect("approve Edit permission");

    // 2. Wait for AskUserQuestion interaction and respond with "Release".
    pump_until(
        &mut claude_rx1,
        &mut claude_mirror,
        Duration::from_secs(10),
        "Mock Claude AskUserQuestion",
        |m| {
            m.pending_interactions
                .values()
                .any(|p| p.kind == InteractionKind::Question)
        },
    )
    .await;

    let ask_inter = claude_mirror
        .pending_interactions
        .values()
        .find(|p| p.kind == InteractionKind::Question)
        .cloned()
        .expect("AskUserQuestion interaction");
    assert_eq!(ask_inter.questions.len(), 1);
    let mut answers = BTreeMap::new();
    answers.insert(ask_inter.questions[0].id.clone(), vec!["Release".into()]);

    relay_fleet
        .respond_agent_interaction(
            host_id.node_id(),
            claude_sid.clone(),
            InteractionReply {
                request_id: ask_inter.request_id,
                selected_option_id: None,
                answers,
                free_text: None,
                allow: true,
            },
        )
        .await
        .expect("answer AskUserQuestion");

    // 3. Wait for subagent completion, rate_limit_event, result usage/cost, and breakdown.
    pump_until(
        &mut claude_rx1,
        &mut claude_mirror,
        Duration::from_secs(10),
        "Mock Claude turn completion + quota + usage breakdown",
        |m| {
            m.status == AgentStatus::Done
                && m.usage.cost_usd.is_some()
                && !m.usage.breakdown.is_empty()
                && m.quota.as_ref().is_some_and(|q| q.buckets.len() == 2)
                && m.subagents
                    .get("toolu_sub_1")
                    .is_some_and(|s| s.status == SubagentStatus::Completed)
        },
    )
    .await;

    // Verify nested subagent messages & SubagentInfo.
    let sub_info = claude_mirror
        .subagents
        .get("toolu_sub_1")
        .expect("subagent toolu_sub_1");
    assert_eq!(sub_info.parent_node_id, ROOT_AGENT_NODE_ID);
    assert_eq!(sub_info.agent_type.as_deref(), Some("Explore"));
    assert_eq!(sub_info.status, SubagentStatus::Completed);
    assert_eq!(sub_info.tool_uses, 4);
    assert_eq!(
        sub_info.summary.as_deref(),
        Some("Subagent finished inspection")
    );
    assert!(
        claude_mirror
            .assistant_text_concat("toolu_sub_1")
            .contains("Subagent verified Cargo.toml"),
        "expected nested subagent message routed to toolu_sub_1"
    );

    // Verify rate_limit_event -> AgentQuotaState (five_hour & seven_day).
    let claude_quota = claude_mirror.quota.as_ref().expect("claude quota");
    let five_hr = claude_quota
        .buckets
        .iter()
        .find(|b| b.id == "five_hour")
        .expect("five_hour bucket");
    let seven_day = claude_quota
        .buckets
        .iter()
        .find(|b| b.id == "seven_day")
        .expect("seven_day bucket");
    assert!((five_hr.used_fraction - 0.35).abs() < 1e-6);
    assert!((seven_day.used_fraction - 0.12).abs() < 1e-6);

    // Verify result -> AgentUsageState + cost_usd.
    assert!((claude_mirror.usage.cost_usd.unwrap() - 0.0245).abs() < 1e-6);
    assert_eq!(claude_mirror.usage.context_window, 200_000);
    assert!(claude_mirror.usage.context_used > 0);
    assert!(claude_mirror.usage.cumulative.total_tokens > 0);
    assert_eq!(claude_mirror.usage.breakdown.len(), 2);

    // 4. Second client (LocalUnix) cold-attach receives complete atomic AgentSessionSnapshot.
    let (claude_tok2, mut claude_rx2) = unix_fleet
        .attach_agent_session(&local_node_id, claude_sid.clone(), None, None)
        .await
        .expect("second client cold-attach over unix");
    let cold_snap = recv_cold_snapshot(&mut claude_rx2, Duration::from_secs(5)).await;
    assert_eq!(cold_snap.info.session_id, claude_sid);
    assert_eq!(cold_snap.info.agent.status, AgentStatus::Done);
    assert!(
        cold_snap
            .subagents
            .iter()
            .any(|s| s.node_id == "toolu_sub_1")
    );
    assert!(
        cold_snap
            .quota
            .as_ref()
            .is_some_and(|q| q.buckets.iter().any(|b| b.id == "five_hour")
                && q.buckets.iter().any(|b| b.id == "seven_day"))
    );
    assert!((cold_snap.usage.cost_usd.unwrap() - 0.0245).abs() < 1e-6);
    assert!(cold_snap.config_options.len() >= 3);
    assert!(!cold_snap.commands.is_empty());
    assert!(cold_snap.items.iter().any(|i| matches!(
        i,
        AgentTimelineItem::ToolCall {
            call_id,
            status: ToolCallStatus::Completed,
            ..
        } if call_id == "toolu_edit_1"
    )));

    let resume_epoch = cold_snap.info.epoch;
    let resume_seq = cold_snap.seq;

    // Detach second client, generate new events on first client, then fast-resume second client!
    unix_fleet.detach_agent_session(claude_tok2).await;

    relay_fleet
        .set_agent_config(
            host_id.node_id(),
            claude_sid.clone(),
            "model".into(),
            "claude-opus-4-6".into(),
        )
        .await
        .expect("switch mock claude model");
    relay_fleet
        .send_agent_prompt(
            host_id.node_id(),
            claude_sid.clone(),
            "fast resume delta".into(),
            Vec::new(),
            false,
        )
        .await
        .expect("send second prompt for fast-resume delta");

    pump_until(
        &mut claude_rx1,
        &mut claude_mirror,
        Duration::from_secs(10),
        "Mock Claude second turn completion",
        |m| {
            m.status == AgentStatus::Done
                && m.assistant_text_concat(ROOT_AGENT_NODE_ID)
                    .contains("Delta turn after fast resume.")
        },
    )
    .await;

    // Fast-resume second client with `(resume_epoch, resume_seq)` -> must receive incremental Events (NOT Snapshot!).
    let (claude_tok2_resume, mut claude_rx2_resume) = unix_fleet
        .attach_agent_session(
            &local_node_id,
            claude_sid.clone(),
            Some(resume_epoch),
            Some(resume_seq),
        )
        .await
        .expect("fast-resume second client");

    let first_resumed = tokio::time::timeout(Duration::from_secs(5), claude_rx2_resume.recv())
        .await
        .expect("timeout waiting for fast-resume delta")
        .expect("fast-resume stream closed");
    let mut delta_events = match first_resumed {
        AgentStreamEvent::Events { epoch, events } => {
            assert_eq!(epoch, resume_epoch);
            assert_eq!(
                events.first().expect("non-empty fast-resume batch").seq,
                resume_seq + 1,
                "fast-resume must start at exact last_seq + 1"
            );
            events
        }
        other => {
            panic!("expected incremental AgentStreamEvent::Events on fast-resume, got {other:?}")
        }
    };

    // Drain any additional batches until we see the delta message & new model option.
    let delta_deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < delta_deadline
        && !delta_events.iter().any(|e| {
            matches!(
                &e.event,
                AgentEventKind::MessageAppend { delta, .. }
                    if delta.contains("Delta turn after fast resume.")
            )
        })
    {
        if let Ok(Some(AgentStreamEvent::Events { events, .. })) =
            tokio::time::timeout(Duration::from_millis(500), claude_rx2_resume.recv()).await
        {
            delta_events.extend(events);
        }
    }
    assert!(delta_events.iter().any(|e| matches!(
        &e.event,
        AgentEventKind::ConfigOptionsUpdated(opts)
            if opts.iter().any(|o| o.id == "model" && o.current_value == "claude-opus-4-6")
    )));
    assert!(delta_events.iter().any(|e| matches!(
        &e.event,
        AgentEventKind::MessageAppend { delta, .. }
            if delta.contains("Delta turn after fast resume.")
    )));

    // 5. Close Claude session cleanly -> verify SessionRemoved propagates to FleetEngine snapshots!
    relay_fleet
        .close_agent_session(host_id.node_id(), claude_sid.clone())
        .await
        .expect("close mock claude session");

    wait_fleet_session_present(
        &relay_fleet,
        host_id.node_id(),
        &claude_sid,
        false,
        Duration::from_secs(5),
    )
    .await;
    wait_fleet_session_present(
        &unix_fleet,
        &local_node_id,
        &claude_sid,
        false,
        Duration::from_secs(5),
    )
    .await;
    wait_fleet_session_present(
        &direct_fleet,
        host_id.node_id(),
        &claude_sid,
        false,
        Duration::from_secs(5),
    )
    .await;

    relay_fleet.detach_agent_session(claude_tok1).await;
    unix_fleet.detach_agent_session(claude_tok2_resume).await;

    // ── PART B: Mock Codex E2E (Primary over DirectTcp E2EE, verified over LocalUnix) ──

    let codex_avail = providers
        .iter()
        .find(|p| p.provider == AgentProviderId::Codex)
        .expect("codex availability entry");
    assert!(
        codex_avail.installed,
        "mock codex must be reported installed"
    );
    assert_eq!(codex_avail.version.as_deref(), Some("mock-codex 0.9.0"));

    let codex_info = direct_fleet
        .create_agent_session(
            host_id.node_id(),
            AgentProviderId::Codex,
            Some(workspace_dir.to_string_lossy().to_string()),
            None,
            None,
            None,
            None,
            BTreeMap::new(),
        )
        .await
        .expect("create mock codex session over direct TCP");
    let codex_sid = codex_info.session_id.clone();

    wait_fleet_session_present(
        &unix_fleet,
        &local_node_id,
        &codex_sid,
        true,
        Duration::from_secs(5),
    )
    .await;

    let (codex_tok, mut codex_rx) = direct_fleet
        .attach_agent_session(host_id.node_id(), codex_sid.clone(), None, None)
        .await
        .expect("attach mock codex over direct TCP");
    let mut codex_mirror = AgentStreamMirror::default();

    pump_until(
        &mut codex_rx,
        &mut codex_mirror,
        Duration::from_secs(10),
        "Mock Codex SessionReady + initial quota",
        |m| {
            m.saw_snapshot
                && m.external_session_id.as_deref() == Some("thr_e2e_root")
                && m.has_config_category(AgentConfigCategory::Model)
                && m.has_config_category(AgentConfigCategory::Effort)
                && m.has_config_category(AgentConfigCategory::Mode)
                && m.commands.iter().any(|c| c.name == "audit")
                && m.quota.as_ref().is_some_and(|q| q.buckets.len() == 2)
        },
    )
    .await;

    // Send initial prompt -> command approval request.
    direct_fleet
        .send_agent_prompt(
            host_id.node_id(),
            codex_sid.clone(),
            "Run build check".into(),
            Vec::new(),
            false,
        )
        .await
        .expect("send mock codex initial prompt");

    pump_until(
        &mut codex_rx,
        &mut codex_mirror,
        Duration::from_secs(10),
        "Mock Codex commandExecution approval",
        |m| m.pending_interactions.contains_key("601"),
    )
    .await;

    let cmd_perm = codex_mirror
        .pending_interactions
        .get("601")
        .cloned()
        .expect("command approval 601");
    assert_eq!(cmd_perm.kind, InteractionKind::Permission);

    direct_fleet
        .respond_agent_interaction(
            host_id.node_id(),
            codex_sid.clone(),
            InteractionReply {
                request_id: "601".into(),
                selected_option_id: Some("accept".into()),
                answers: BTreeMap::new(),
                free_text: None,
                allow: true,
            },
        )
        .await
        .expect("approve codex command execution");

    pump_until(
        &mut codex_rx,
        &mut codex_mirror,
        Duration::from_secs(10),
        "Mock Codex command completed",
        |m| {
            !m.pending_interactions.contains_key("601")
                && m.items.iter().any(|i| {
                    matches!(
                        i,
                        AgentTimelineItem::ToolCall {
                            call_id,
                            status: ToolCallStatus::Completed,
                            ..
                        } if call_id == "cmd_e2e_1"
                    )
                })
        },
    )
    .await;

    // Exercise mid-turn steer (`steer = true`) -> collabAgentToolCall + child `thread/read` hydration + token usage!
    direct_fleet
        .send_agent_prompt(
            host_id.node_id(),
            codex_sid.clone(),
            "Also audit protocol frames".into(),
            Vec::new(),
            true,
        )
        .await
        .expect("steer active codex turn");

    pump_until(
        &mut codex_rx,
        &mut codex_mirror,
        Duration::from_secs(10),
        "Mock Codex steered completion + child thread/read hydration + usage",
        |m| {
            m.status == AgentStatus::Done
                && m.usage.context_window == 200_000
                && m.usage.cumulative.total_tokens == 5200
                && m.assistant_text_concat(ROOT_AGENT_NODE_ID)
                    .contains("Steered audit complete!")
                && m.subagents.get("thr_e2e_child_1").is_some_and(|s| {
                    s.status == SubagentStatus::Completed
                        && s.usage.as_ref().is_some_and(|u| u.total_tokens == 1100)
                })
                && m.assistant_text_concat("thr_e2e_child_1")
                    .contains("Child thread timeline hydrated cleanly")
        },
    )
    .await;

    assert!(codex_mirror.items.iter().any(|i| matches!(
        i,
        AgentTimelineItem::ToolCall {
            call_id,
            category: ToolCategory::Subagent,
            child_node_id: Some(child),
            ..
        } if call_id == "collab_e2e_1" && child == "thr_e2e_child_1"
    )));

    // Refresh Codex quota via `account/rateLimits/read` over active session.
    let refreshed_quota = direct_fleet
        .refresh_agent_quota(
            host_id.node_id(),
            Some(codex_sid.clone()),
            AgentProviderId::Codex,
        )
        .await
        .expect("refresh codex quota");
    assert_eq!(refreshed_quota.buckets.len(), 2);
    assert!(
        (refreshed_quota.buckets[0].used_fraction - 0.27).abs() < 1e-6,
        "expected updated primary quota bucket from second account/rateLimits/read, got {:?}",
        refreshed_quota.buckets
    );
    assert_eq!(
        refreshed_quota.credits_summary.as_deref(),
        Some("Credits: 15.50")
    );

    // Close Codex session cleanly and verify removal propagates across clients.
    direct_fleet
        .close_agent_session(host_id.node_id(), codex_sid.clone())
        .await
        .expect("close mock codex session");

    wait_fleet_session_present(
        &direct_fleet,
        host_id.node_id(),
        &codex_sid,
        false,
        Duration::from_secs(5),
    )
    .await;
    wait_fleet_session_present(
        &unix_fleet,
        &local_node_id,
        &codex_sid,
        false,
        Duration::from_secs(5),
    )
    .await;

    direct_fleet.detach_agent_session(codex_tok).await;

    unix_fleet.shutdown().await;
    relay_fleet.shutdown().await;
    direct_fleet.shutdown().await;
    daemon.shutdown();
    relay.shutdown();
}

/// Live end-to-end verification of a Native Agent Session backed by real `agy`
/// (`agy acp` + `agy usage --json` + recursive subagent transcript watcher) over
/// real `nyaterminald` and `FleetEngine` on Local Unix.
#[tokio::test]
async fn live_agy_native_agent_session_e2e() {
    let tmp = TempDirGuard::new("agent-agy");
    let workspace_dir = tmp.path().join("workspace");
    std::fs::create_dir_all(&workspace_dir).unwrap();
    let probe_token = "NYA_LIVE_AGY_TOKEN_42";
    std::fs::write(
        workspace_dir.join("probe_note.txt"),
        format!("{probe_token}\n"),
    )
    .unwrap();

    // Stub Claude & Codex overrides so `list_agent_providers` NEVER invokes real `claude`.
    let stub_bin =
        write_executable_script(tmp.path(), "stub_provider.py", DUMMY_VERSION_STUB_SCRIPT);

    let host_id = NodeIdentity::generate();
    let client_id = NodeIdentity::generate();
    let fresh_client_id = NodeIdentity::generate();
    let sock_path = tmp.path().join("daemon/nyaterminald.sock");

    let daemon = start_daemon(default_daemon_options(
        host_id,
        tmp.path().join("daemon"),
        sock_path.clone(),
        None,
        false,
    ))
    .await
    .unwrap();
    wait_socket_ready(&sock_path, Duration::from_secs(5)).await;

    daemon
        .manager
        .set_agent_binary_override(AgentProviderId::Claude, stub_bin.clone());
    daemon
        .manager
        .set_agent_binary_override(AgentProviderId::Codex, stub_bin);

    let fleet = FleetEngine::new(client_id, "0.5.0");
    let node_id = fleet
        .connect_local_unix(&sock_path, "local-agy-host")
        .await
        .expect("connect local unix");

    // 1. Probe provider availability; skip cleanly only if `agy` is not installed.
    let providers = fleet
        .list_agent_providers(&node_id)
        .await
        .expect("list_agent_providers");
    let agy_avail = providers
        .iter()
        .find(|p| p.provider == AgentProviderId::Agy)
        .expect("agy availability entry");
    if !agy_avail.installed {
        eprintln!(
            "SKIPPING live_agy_native_agent_session_e2e: `agy` binary is not installed ({:?})",
            agy_avail.detail
        );
        fleet.shutdown().await;
        daemon.shutdown();
        return;
    }
    eprintln!(
        "Live AGY detected: path={:?} version={:?}",
        agy_avail.binary_path, agy_avail.version
    );

    // 2. Refresh standalone AGY quota (`agy usage --json`).
    let quota = fleet
        .refresh_agent_quota(&node_id, None, AgentProviderId::Agy)
        .await
        .expect("refresh live agy quota");
    assert!(
        !quota.buckets.is_empty(),
        "expected non-empty AGY quota buckets"
    );
    for b in &quota.buckets {
        assert!(
            (0.0..=1.0).contains(&b.used_fraction),
            "invalid used_fraction {} in bucket {:?}",
            b.used_fraction,
            b
        );
    }

    // 3. Create live Native Agent Session with AgentProviderId::Agy in temp workspace.
    let session_info = fleet
        .create_agent_session(
            &node_id,
            AgentProviderId::Agy,
            Some(workspace_dir.to_string_lossy().to_string()),
            None,
            None,
            None,
            None,
            BTreeMap::new(),
        )
        .await
        .expect("create live agy session");
    let sid = session_info.session_id.clone();

    let (tok, mut rx) = fleet
        .attach_agent_session(&node_id, sid.clone(), None, None)
        .await
        .expect("attach live agy stream");
    let mut mirror = AgentStreamMirror::default();

    // 4. Await SessionReady with model, thought_level, mode config options and non-empty commands.
    pump_until(
        &mut rx,
        &mut mirror,
        Duration::from_secs(30),
        "Live AGY SessionReady (config_options & commands)",
        |m| {
            m.saw_snapshot
                && m.external_session_id.is_some()
                && m.config_option("model").is_some()
                && m.config_option("thought_level").is_some()
                && m.config_option("mode").is_some()
                && !m.commands.is_empty()
        },
    )
    .await;

    // 5. Switch model -> "gemini-helium" and thought_level -> "low" (fast & economical).
    fleet
        .set_agent_config(
            &node_id,
            sid.clone(),
            "model".into(),
            "gemini-helium".into(),
        )
        .await
        .expect("set agy model=gemini-helium");
    fleet
        .set_agent_config(&node_id, sid.clone(), "thought_level".into(), "low".into())
        .await
        .expect("set agy thought_level=low");

    pump_until(
        &mut rx,
        &mut mirror,
        Duration::from_secs(15),
        "Live AGY config switch to gemini-helium / low",
        |m| {
            m.config_option("model")
                .is_some_and(|o| o.current_value == "gemini-helium")
                && m.config_option("thought_level")
                    .is_some_and(|o| o.current_value == "low")
        },
    )
    .await;

    // 6. Send prompt instructing AGY to use a research subagent to read probe_note.txt.
    fleet
        .send_agent_prompt(
            &node_id,
            sid.clone(),
            "Use a research subagent to read probe_note.txt in the workspace and reply with the exact token string inside it.".into(),
            Vec::new(),
            false,
        )
        .await
        .expect("send live agy prompt");

    // 7. Await turn completion (up to 90s), auto-approving any InteractionRequested prompt.
    let turn_deadline = Instant::now() + Duration::from_secs(90);
    let mut approved_ids = std::collections::HashSet::new();
    while Instant::now() < turn_deadline {
        if mirror.status == AgentStatus::Done {
            break;
        }
        assert!(
            mirror.status != AgentStatus::Error,
            "live AGY session transitioned to Error; items={:?}",
            mirror.items
        );
        let rem = turn_deadline.saturating_duration_since(Instant::now());
        match tokio::time::timeout(rem.min(Duration::from_millis(500)), rx.recv()).await {
            Ok(Some(ev)) => {
                mirror.apply_stream_event(ev);
                // Auto-approve any pending permission interaction.
                let to_approve: Vec<PendingInteraction> = mirror
                    .pending_interactions
                    .values()
                    .filter(|p| !approved_ids.contains(&p.request_id))
                    .cloned()
                    .collect();
                for inter in to_approve {
                    approved_ids.insert(inter.request_id.clone());
                    let chosen_opt = inter
                        .options
                        .iter()
                        .find(|o| o.style.as_deref() == Some("allow"))
                        .or_else(|| {
                            inter
                                .options
                                .iter()
                                .find(|o| o.style.as_deref() == Some("allow_always"))
                        })
                        .or_else(|| inter.options.first())
                        .map(|o| o.id.clone());
                    fleet
                        .respond_agent_interaction(
                            &node_id,
                            sid.clone(),
                            InteractionReply {
                                request_id: inter.request_id,
                                selected_option_id: chosen_opt,
                                answers: BTreeMap::new(),
                                free_text: None,
                                allow: true,
                            },
                        )
                        .await
                        .expect("auto-approve live agy interaction");
                }
            }
            Ok(None) => panic!("live AGY stream closed before turn completed"),
            Err(_) => {}
        }
    }
    assert_eq!(
        mirror.status,
        AgentStatus::Done,
        "live AGY turn did not reach Done within 90s"
    );

    // Give the 250ms subagent transcript watcher a brief moment to flush final lines if needed.
    if mirror.subagents.is_empty() {
        let flush_deadline = Instant::now() + Duration::from_secs(3);
        while Instant::now() < flush_deadline && mirror.subagents.is_empty() {
            if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(250), rx.recv()).await
            {
                mirror.apply_stream_event(ev);
            }
        }
    }

    // 8. Verify assistant response, usage telemetry, and subagent tree.
    let root_text = mirror.assistant_text_concat(ROOT_AGENT_NODE_ID);
    assert!(
        root_text.contains(probe_token),
        "expected assistant text to contain '{probe_token}', got:\n{root_text}"
    );
    assert!(
        mirror.usage.context_used > 0,
        "expected context_used > 0, got {:?}",
        mirror.usage
    );
    assert!(
        mirror.usage.context_window > 0,
        "expected context_window > 0, got {:?}",
        mirror.usage
    );
    assert!(
        mirror.usage.cumulative.total_tokens > 0,
        "expected cumulative.total_tokens > 0, got {:?}",
        mirror.usage
    );

    // 9. Cold-attach from a fresh subscriber -> complete AgentSessionSnapshot.
    let fresh_fleet = FleetEngine::new(fresh_client_id, "0.5.0");
    let fresh_node_id = fresh_fleet
        .connect_local_unix(&sock_path, "fresh-local-agy-host")
        .await
        .expect("connect fresh local unix subscriber");
    let (fresh_tok, mut fresh_rx) = fresh_fleet
        .attach_agent_session(&fresh_node_id, sid.clone(), None, None)
        .await
        .expect("fresh cold-attach to live agy session");

    let snap = recv_cold_snapshot(&mut fresh_rx, Duration::from_secs(10)).await;
    assert_eq!(snap.info.session_id, sid);
    assert_eq!(snap.info.agent.status, AgentStatus::Done);
    assert!(
        !snap.items.is_empty(),
        "snapshot timeline must be non-empty"
    );
    assert!(
        snap.items.iter().any(|i| matches!(
            i,
            AgentTimelineItem::Message {
                node_id,
                role: AgentMessageRole::Assistant,
                kind: AgentBlockKind::Text,
                text,
                ..
            } if node_id == ROOT_AGENT_NODE_ID && text.contains(probe_token)
        )),
        "cold snapshot missing assistant response containing {probe_token}"
    );
    assert!(snap.usage.context_used > 0);
    assert!(snap.usage.context_window > 0);
    assert!(snap.usage.cumulative.total_tokens > 0);
    assert!(snap.config_options.iter().any(|o| o.id == "model"));
    assert!(snap.config_options.iter().any(|o| o.id == "thought_level"));
    assert!(snap.config_options.iter().any(|o| o.id == "mode"));

    let has_subagent_tool = snap.items.iter().any(|i| {
        matches!(
            i,
            AgentTimelineItem::ToolCall {
                category: ToolCategory::Subagent,
                ..
            }
        )
    });
    assert!(
        !snap.subagents.is_empty() || has_subagent_tool,
        "expected subagent tree in cold snapshot (subagents={:?}, items={:?})",
        snap.subagents,
        snap.items
    );
    eprintln!(
        "Live AGY verified: quota_buckets={}, commands={}, model={:?}, thought_level={:?}, context={}/{}, cumulative_tokens={}, subagents={}, subagent_tool={}, cold_items={}",
        quota.buckets.len(),
        snap.commands.len(),
        snap.config_options
            .iter()
            .find(|o| o.id == "model")
            .map(|o| o.current_value.as_str()),
        snap.config_options
            .iter()
            .find(|o| o.id == "thought_level")
            .map(|o| o.current_value.as_str()),
        snap.usage.context_used,
        snap.usage.context_window,
        snap.usage.cumulative.total_tokens,
        snap.subagents.len(),
        has_subagent_tool,
        snap.items.len(),
    );

    // 10. Close session cleanly and verify `agent_sessions` becomes empty.
    fleet
        .close_agent_session(&node_id, sid.clone())
        .await
        .expect("close live agy session");

    let cleared = wait_until(
        Duration::from_secs(5),
        Duration::from_millis(50),
        || async {
            let s1 = fleet.snapshot().await;
            let s2 = fresh_fleet.snapshot().await;
            let empty1 = s1
                .nodes
                .iter()
                .find(|n| n.info.node_id == node_id)
                .is_some_and(|n| n.agent_sessions.is_empty());
            let empty2 = s2
                .nodes
                .iter()
                .find(|n| n.info.node_id == fresh_node_id)
                .is_some_and(|n| n.agent_sessions.is_empty());
            (empty1 && empty2).then_some(())
        },
    )
    .await;
    assert!(
        cleared.is_some(),
        "expected agent_sessions to become empty after close"
    );

    fleet.detach_agent_session(tok).await;
    fresh_fleet.detach_agent_session(fresh_tok).await;
    fresh_fleet.shutdown().await;
    fleet.shutdown().await;
    daemon.shutdown();
}

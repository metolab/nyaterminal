//! Google Antigravity (`agy`) subagent transcript parser and async tailer.
//!
//! `agy acp` 1.6.5 does not yet emit subagent internals over ACP wire updates,
//! so this watcher tails `<brain_root>/<conversation_id>/.system_generated/logs/transcript.jsonl`
//! for the root conversation and recursively for every discovered child and
//! grandchild subagent, emitting canonical [`DriverEvent`]s (`SubagentUpsert`,
//! child `ItemUpsert(ToolCall)`, child `MessageAppend`, and parent spawn links).

use crate::agent_runtime::driver::DriverEvent;
use crate::agent_runtime::providers::acp::mapper::infer_tool_category;
use chrono::{DateTime, Utc};
use nyaterminal_proto::{
    AgentBlockKind, AgentMessageRole, AgentTimelineItem, ROOT_AGENT_NODE_ID, SubagentInfo,
    SubagentStatus, TokenUsage, ToolCallStatus, ToolCategory,
};
use serde_json::Value;
use std::collections::{HashMap, VecDeque};
use std::path::{Path, PathBuf};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncSeekExt};
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

const POLL_INTERVAL: Duration = Duration::from_millis(250);
const MAX_TOOL_OUTPUT_CHARS: usize = 16 * 1024;
const SUBAGENT_CREATED_MARKER: &str = "Created the following subagent:";

/// Returns the default AGY brain directory (`~/.gemini/antigravity-cli/brain`),
/// honoring `NYATERMINAL_AGY_BRAIN_ROOT` when set.
pub fn default_brain_root() -> Option<PathBuf> {
    if let Ok(raw) = std::env::var("NYATERMINAL_AGY_BRAIN_ROOT") {
        let trimmed = raw.trim();
        if !trimmed.is_empty() {
            return Some(PathBuf::from(trimmed));
        }
    }
    dirs::home_dir().map(|h| h.join(".gemini").join("antigravity-cli").join("brain"))
}

/// Computes `<brain_root>/<conversation_id>/.system_generated/logs/transcript.jsonl`.
pub fn transcript_path_for(brain_root: &Path, conversation_id: &str) -> PathBuf {
    brain_root
        .join(conversation_id)
        .join(".system_generated")
        .join("logs")
        .join("transcript.jsonl")
}

/// Result of parsing a single JSONL line from a conversation transcript.
#[derive(Debug, Default)]
pub struct ParsedTranscriptStep {
    pub events: Vec<DriverEvent>,
    /// Newly discovered child conversations `(conversation_id, transcript_path)`.
    pub discovered_children: Vec<(String, PathBuf)>,
}

#[derive(Debug, Clone)]
struct PendingSpawn {
    role: String,
    agent_type: Option<String>,
    prompt_title: Option<String>,
    prompt_input_json: Option<String>,
    started_at: i64,
}

#[derive(Debug, Clone)]
struct PendingChildToolCall {
    call_id: String,
    node_id: String,
    name: String,
    title: String,
    category: ToolCategory,
    input_json: Option<String>,
    started_at: i64,
}

#[derive(Debug)]
struct ConversationTracker {
    /// `"root"` for the top-level conversation, or the subagent's `conversation_id`.
    node_id: String,
    /// FIFO queue of `invoke_subagent` calls waiting for their `GENERIC` creation result.
    pending_spawns: VecDeque<PendingSpawn>,
    /// FIFO queue of in-flight child tool calls waiting for `GENERIC` result lines.
    pending_tool_calls: VecDeque<PendingChildToolCall>,
    /// Whether this child conversation already sent a message back to its parent.
    sent_reply_to_parent: bool,
    /// Last message text sent via `send_message`, used as completion summary fallback.
    last_sent_message: Option<String>,
}

#[derive(Debug, Clone)]
struct SpawnLinkRecord {
    call_id: String,
    parent_node_id: String,
    title: String,
    input_json: Option<String>,
    child_node_id: String,
    started_at: i64,
}

/// Pure, deterministic parser for AGY `transcript.jsonl` streams across a tree
/// of root, child, and grandchild conversations.
pub struct SubagentTranscriptParser {
    brain_root: PathBuf,
    conversations: HashMap<String, ConversationTracker>,
    subagents: HashMap<String, SubagentInfo>,
    spawn_links: HashMap<String, SpawnLinkRecord>,
}

impl SubagentTranscriptParser {
    pub fn new(brain_root: PathBuf, root_conversation_id: impl Into<String>) -> Self {
        let root_id = root_conversation_id.into();
        let mut conversations = HashMap::new();
        conversations.insert(
            root_id,
            ConversationTracker {
                node_id: ROOT_AGENT_NODE_ID.to_string(),
                pending_spawns: VecDeque::new(),
                pending_tool_calls: VecDeque::new(),
                sent_reply_to_parent: false,
                last_sent_message: None,
            },
        );
        Self {
            brain_root,
            conversations,
            subagents: HashMap::new(),
            spawn_links: HashMap::new(),
        }
    }

    /// Parses one JSONL line belonging to `conversation_id`.
    pub fn process_line(&mut self, conversation_id: &str, raw_line: &str) -> ParsedTranscriptStep {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() {
            return ParsedTranscriptStep::default();
        }
        let Ok(val) = serde_json::from_str::<Value>(trimmed) else {
            return ParsedTranscriptStep::default();
        };

        let Some(node_id) = self
            .conversations
            .get(conversation_id)
            .map(|c| c.node_id.clone())
        else {
            return ParsedTranscriptStep::default();
        };

        let is_root = node_id == ROOT_AGENT_NODE_ID;
        let line_type = val.get("type").and_then(Value::as_str).unwrap_or("");
        let step_index = val.get("step_index").and_then(Value::as_u64).unwrap_or(0);
        let timestamp = parse_iso_timestamp(val.get("created_at").and_then(Value::as_str));

        match line_type {
            "PLANNER_RESPONSE" => self.handle_planner_response(
                conversation_id,
                &node_id,
                is_root,
                step_index,
                timestamp,
                &val,
            ),
            "GENERIC" => self.handle_generic(conversation_id, &node_id, is_root, timestamp, &val),
            "SYSTEM_MESSAGE" => self.handle_system_message(timestamp, &val),
            _ => ParsedTranscriptStep::default(),
        }
    }

    fn handle_planner_response(
        &mut self,
        conversation_id: &str,
        node_id: &str,
        is_root: bool,
        step_index: u64,
        timestamp: i64,
        val: &Value,
    ) -> ParsedTranscriptStep {
        let mut step = ParsedTranscriptStep::default();

        // Accumulate usage & content for child/grandchild subagents.
        let mut subagent_dirty = false;
        if !is_root {
            if let Some(turn_usage) = parse_transcript_usage(val)
                && let Some(sub) = self.subagents.get_mut(node_id)
            {
                sub.usage
                    .get_or_insert_with(TokenUsage::default)
                    .accumulate(&turn_usage);
                sub.updated_at = timestamp;
                subagent_dirty = true;
            }

            if let Some(thinking) = val
                .get("thinking")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                step.events.push(DriverEvent::MessageAppend {
                    item_id: format!("agy-sub-{node_id}-step-{step_index}-thinking"),
                    node_id: node_id.to_string(),
                    role: AgentMessageRole::Assistant,
                    kind: AgentBlockKind::Thinking,
                    delta: thinking.to_string(),
                    finished: true,
                });
            }

            if let Some(content) = val
                .get("content")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                step.events.push(DriverEvent::MessageAppend {
                    item_id: format!("agy-sub-{node_id}-step-{step_index}-text"),
                    node_id: node_id.to_string(),
                    role: AgentMessageRole::Assistant,
                    kind: AgentBlockKind::Text,
                    delta: content.to_string(),
                    finished: true,
                });
            }
        }

        let tool_calls = val
            .get("tool_calls")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();

        for (idx, tc) in tool_calls.iter().enumerate() {
            let name = tc
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or("tool")
                .to_string();
            let args = tc.get("args");

            if name == "invoke_subagent" {
                let role = extract_unquoted_arg(args, "Role")
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| "Subagent".to_string());
                let agent_type = extract_unquoted_arg(args, "TypeName").filter(|s| !s.is_empty());
                let prompt = extract_unquoted_arg(args, "Prompt").filter(|s| !s.is_empty());
                let prompt_title = prompt.as_deref().map(summarize_first_line);
                let prompt_input_json = args.and_then(normalize_args_json);
                if let Some(tracker) = self.conversations.get_mut(conversation_id) {
                    tracker.pending_spawns.push_back(PendingSpawn {
                        role,
                        agent_type,
                        prompt_title,
                        prompt_input_json,
                        started_at: timestamp,
                    });
                }
            } else if name == "manage_subagents" {
                self.handle_manage_subagents_call(args, timestamp, &mut step.events);
            }

            if !is_root {
                if name == "send_message"
                    && let Some(msg) = extract_unquoted_arg(args, "Message")
                    && let Some(tracker) = self.conversations.get_mut(conversation_id)
                {
                    tracker.sent_reply_to_parent = true;
                    tracker.last_sent_message = Some(msg);
                }

                let call_id = format!("agy-sub-{node_id}-step-{step_index}-tc-{idx}");
                let title = build_tool_title(&name, args);
                let category = infer_tool_category(None, &name);
                let input_json = args.and_then(normalize_args_json);

                if let Some(tracker) = self.conversations.get_mut(conversation_id) {
                    tracker.pending_tool_calls.push_back(PendingChildToolCall {
                        call_id: call_id.clone(),
                        node_id: node_id.to_string(),
                        name: name.clone(),
                        title: title.clone(),
                        category,
                        input_json: input_json.clone(),
                        started_at: timestamp,
                    });
                }

                if let Some(sub) = self.subagents.get_mut(node_id) {
                    sub.tool_uses = sub.tool_uses.saturating_add(1);
                    sub.updated_at = timestamp;
                    subagent_dirty = true;
                }

                step.events
                    .push(DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                        call_id,
                        node_id: node_id.to_string(),
                        name,
                        title,
                        category,
                        status: ToolCallStatus::Running,
                        input_json,
                        output: None,
                        diff: None,
                        child_node_id: None,
                        started_at: timestamp,
                        updated_at: timestamp,
                    }));
            }
        }

        // If a child subagent already called `send_message` and now emitted a final
        // response with no more tool calls, mark it completed.
        if !is_root && tool_calls.is_empty() {
            let reply_summary = self
                .conversations
                .get(conversation_id)
                .filter(|t| t.sent_reply_to_parent)
                .and_then(|t| {
                    t.last_sent_message
                        .as_deref()
                        .or_else(|| val.get("content").and_then(Value::as_str))
                        .map(summarize_text)
                });
            if let Some(summary) = reply_summary
                && let Some(sub) = self.subagents.get_mut(node_id)
                && matches!(
                    sub.status,
                    SubagentStatus::Running | SubagentStatus::Waiting
                )
            {
                sub.status = SubagentStatus::Completed;
                if sub.summary.is_none() {
                    sub.summary = Some(summary.clone());
                }
                sub.updated_at = timestamp;
                subagent_dirty = true;
                if let Some(link_ev) = self.update_spawn_link_status(
                    node_id,
                    ToolCallStatus::Completed,
                    Some(summary),
                    timestamp,
                ) {
                    step.events.push(link_ev);
                }
            }
        }

        if subagent_dirty && let Some(sub) = self.subagents.get(node_id) {
            step.events.push(DriverEvent::SubagentUpsert(sub.clone()));
        }

        step
    }

    fn handle_generic(
        &mut self,
        conversation_id: &str,
        node_id: &str,
        is_root: bool,
        timestamp: i64,
        val: &Value,
    ) -> ParsedTranscriptStep {
        let mut step = ParsedTranscriptStep::default();
        let content = val.get("content").and_then(Value::as_str).unwrap_or("");
        let status_str = val.get("status").and_then(Value::as_str).unwrap_or("DONE");

        // 1. Check for subagent creation payload.
        if let Some((child_id, child_path)) = parse_created_subagent(content, &self.brain_root) {
            let spawn = self
                .conversations
                .get_mut(conversation_id)
                .and_then(|t| t.pending_spawns.pop_front());

            let (role, agent_type, title, input_json, started_at) = match spawn {
                Some(s) => (
                    s.role,
                    s.agent_type,
                    s.prompt_title,
                    s.prompt_input_json,
                    s.started_at,
                ),
                None => ("Subagent".to_string(), None, None, None, timestamp),
            };

            let is_new = !self.subagents.contains_key(&child_id);
            if is_new {
                let info = SubagentInfo {
                    node_id: child_id.clone(),
                    parent_node_id: node_id.to_string(),
                    role: role.clone(),
                    agent_type,
                    title,
                    status: SubagentStatus::Running,
                    summary: None,
                    tool_uses: 0,
                    usage: None,
                    started_at,
                    updated_at: timestamp,
                };
                self.subagents.insert(child_id.clone(), info.clone());
                self.conversations.insert(
                    child_id.clone(),
                    ConversationTracker {
                        node_id: child_id.clone(),
                        pending_spawns: VecDeque::new(),
                        pending_tool_calls: VecDeque::new(),
                        sent_reply_to_parent: false,
                        last_sent_message: None,
                    },
                );
                step.events.push(DriverEvent::SubagentUpsert(info));
                step.discovered_children
                    .push((child_id.clone(), child_path));
            }

            // Link a ToolCall in the parent timeline (`child_node_id: Some(child_id)`).
            if !is_root
                && let Some(pending_tc) = self
                    .conversations
                    .get_mut(conversation_id)
                    .and_then(|t| t.pending_tool_calls.pop_front())
            {
                let link_call_id = pending_tc.call_id.clone();
                self.spawn_links.insert(
                    child_id.clone(),
                    SpawnLinkRecord {
                        call_id: link_call_id.clone(),
                        parent_node_id: pending_tc.node_id.clone(),
                        title: format!("Subagent: {role}"),
                        input_json: pending_tc.input_json.clone(),
                        child_node_id: child_id.clone(),
                        started_at: pending_tc.started_at,
                    },
                );
                step.events
                    .push(DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                        call_id: link_call_id,
                        node_id: pending_tc.node_id,
                        name: pending_tc.name,
                        title: format!("Subagent: {role}"),
                        category: ToolCategory::Subagent,
                        status: ToolCallStatus::Running,
                        input_json: pending_tc.input_json,
                        output: Some(clean_tool_output(content)),
                        diff: None,
                        child_node_id: Some(child_id),
                        started_at: pending_tc.started_at,
                        updated_at: timestamp,
                    }));
            } else if is_new {
                let link_call_id = format!("agy-subagent-spawn-{child_id}");
                let link_title = format!("Subagent: {role}");
                self.spawn_links.insert(
                    child_id.clone(),
                    SpawnLinkRecord {
                        call_id: link_call_id.clone(),
                        parent_node_id: node_id.to_string(),
                        title: link_title.clone(),
                        input_json: input_json.clone(),
                        child_node_id: child_id.clone(),
                        started_at,
                    },
                );
                step.events
                    .push(DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                        call_id: link_call_id,
                        node_id: node_id.to_string(),
                        name: "invoke_subagent".to_string(),
                        title: link_title,
                        category: ToolCategory::Subagent,
                        status: ToolCallStatus::Running,
                        input_json,
                        output: None,
                        diff: None,
                        child_node_id: Some(child_id),
                        started_at,
                        updated_at: timestamp,
                    }));
            }

            return step;
        }

        // 2. Otherwise, for child/grandchild conversations, correlate with pending tool calls.
        if !is_root
            && let Some(pending_tc) = self
                .conversations
                .get_mut(conversation_id)
                .and_then(|t| t.pending_tool_calls.pop_front())
        {
            let status = if status_str.eq_ignore_ascii_case("ERROR")
                || status_str.eq_ignore_ascii_case("FAILED")
            {
                ToolCallStatus::Failed
            } else {
                ToolCallStatus::Completed
            };
            step.events
                .push(DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                    call_id: pending_tc.call_id,
                    node_id: pending_tc.node_id,
                    name: pending_tc.name,
                    title: pending_tc.title,
                    category: pending_tc.category,
                    status,
                    input_json: pending_tc.input_json,
                    output: Some(clean_tool_output(content)),
                    diff: None,
                    child_node_id: None,
                    started_at: pending_tc.started_at,
                    updated_at: timestamp,
                }));
        }

        step
    }

    fn handle_system_message(&mut self, timestamp: i64, val: &Value) -> ParsedTranscriptStep {
        let mut step = ParsedTranscriptStep::default();
        let Some(content) = val.get("content").and_then(Value::as_str) else {
            return step;
        };

        let Some((sender, body)) = parse_system_message_sender_and_content(content) else {
            return step;
        };

        // Ignore background shell task notifications (`<uuid>/task-<n>`) and unknown senders.
        if sender.contains('/') {
            return step;
        }
        let Some(sub) = self.subagents.get_mut(&sender) else {
            return step;
        };

        let summary = summarize_text(&body);
        sub.status = SubagentStatus::Completed;
        if !summary.is_empty() {
            sub.summary = Some(summary.clone());
        }
        sub.updated_at = timestamp;
        let updated_sub = sub.clone();
        step.events.push(DriverEvent::SubagentUpsert(updated_sub));

        if let Some(link_ev) = self.update_spawn_link_status(
            &sender,
            ToolCallStatus::Completed,
            if summary.is_empty() {
                None
            } else {
                Some(summary)
            },
            timestamp,
        ) {
            step.events.push(link_ev);
        }

        step
    }

    fn handle_manage_subagents_call(
        &mut self,
        args: Option<&Value>,
        timestamp: i64,
        events: &mut Vec<DriverEvent>,
    ) {
        let Some(action) = extract_unquoted_arg(args, "Action") else {
            return;
        };
        if action == "kill_all" {
            let ids: Vec<String> = self
                .subagents
                .iter()
                .filter(|(_, s)| {
                    matches!(s.status, SubagentStatus::Running | SubagentStatus::Waiting)
                })
                .map(|(id, _)| id.clone())
                .collect();
            for id in ids {
                if let Some(sub) = self.subagents.get_mut(&id) {
                    sub.status = SubagentStatus::Cancelled;
                    sub.updated_at = timestamp;
                    events.push(DriverEvent::SubagentUpsert(sub.clone()));
                }
                if let Some(ev) =
                    self.update_spawn_link_status(&id, ToolCallStatus::Cancelled, None, timestamp)
                {
                    events.push(ev);
                }
            }
        } else if action == "kill"
            && let Some(raw_ids) = args
                .and_then(|a| a.get("ConversationIds"))
                .and_then(Value::as_str)
            && let Ok(ids) = serde_json::from_str::<Vec<String>>(raw_ids)
        {
            for id in ids {
                if let Some(sub) = self.subagents.get_mut(&id) {
                    sub.status = SubagentStatus::Cancelled;
                    sub.updated_at = timestamp;
                    events.push(DriverEvent::SubagentUpsert(sub.clone()));
                }
                if let Some(ev) =
                    self.update_spawn_link_status(&id, ToolCallStatus::Cancelled, None, timestamp)
                {
                    events.push(ev);
                }
            }
        }
    }

    fn update_spawn_link_status(
        &self,
        child_id: &str,
        status: ToolCallStatus,
        output: Option<String>,
        updated_at: i64,
    ) -> Option<DriverEvent> {
        let link = self.spawn_links.get(child_id)?;
        Some(DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
            call_id: link.call_id.clone(),
            node_id: link.parent_node_id.clone(),
            name: "invoke_subagent".to_string(),
            title: link.title.clone(),
            category: ToolCategory::Subagent,
            status,
            input_json: link.input_json.clone(),
            output,
            diff: None,
            child_node_id: Some(link.child_node_id.clone()),
            started_at: link.started_at,
            updated_at,
        }))
    }
}

struct TailedFile {
    path: PathBuf,
    offset: u64,
    partial: String,
}

/// Async tailer monitoring an AGY root conversation's `transcript.jsonl` and
/// recursively tailing all child and grandchild subagent transcripts.
pub struct AgySubagentWatcher {
    cancel: CancellationToken,
}

impl AgySubagentWatcher {
    /// Starts tailing `root_conversation_id` under `brain_root`, emitting canonical
    /// subagent [`DriverEvent`]s to `event_tx` until cancelled or `event_tx` closes.
    pub fn spawn(
        brain_root: PathBuf,
        root_conversation_id: String,
        event_tx: mpsc::Sender<DriverEvent>,
        parent_cancel: CancellationToken,
    ) -> Self {
        let cancel = parent_cancel.child_token();
        let loop_cancel = cancel.clone();
        tokio::spawn(async move {
            run_watcher_loop(brain_root, root_conversation_id, event_tx, loop_cancel).await;
        });
        Self { cancel }
    }

    pub fn stop(&self) {
        self.cancel.cancel();
    }
}

impl Drop for AgySubagentWatcher {
    fn drop(&mut self) {
        self.cancel.cancel();
    }
}

async fn run_watcher_loop(
    brain_root: PathBuf,
    root_conversation_id: String,
    event_tx: mpsc::Sender<DriverEvent>,
    cancel: CancellationToken,
) {
    let root_path = transcript_path_for(&brain_root, &root_conversation_id);
    let mut parser = SubagentTranscriptParser::new(brain_root, root_conversation_id.clone());
    let mut files: HashMap<String, TailedFile> = HashMap::new();
    let mut order: Vec<String> = vec![root_conversation_id.clone()];
    files.insert(
        root_conversation_id,
        TailedFile {
            path: root_path,
            offset: 0,
            partial: String::new(),
        },
    );

    let mut tick = tokio::time::interval(POLL_INTERVAL);
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

    loop {
        tokio::select! {
            _ = cancel.cancelled() => break,
            _ = tick.tick() => {
                // Keep polling newly discovered children in the same tick until quiescent.
                let mut idx = 0;
                while idx < order.len() {
                    let conv_id = order[idx].clone();
                    idx += 1;

                    let lines = match files.get_mut(&conv_id) {
                        Some(tf) => read_new_complete_lines(tf).await,
                        None => Vec::new(),
                    };
                    for line in lines {
                        let parsed = parser.process_line(&conv_id, &line);
                        for (child_id, child_path) in parsed.discovered_children {
                            if !files.contains_key(&child_id) {
                                files.insert(
                                    child_id.clone(),
                                    TailedFile {
                                        path: child_path,
                                        offset: 0,
                                        partial: String::new(),
                                    },
                                );
                                order.push(child_id);
                            }
                        }
                        for ev in parsed.events {
                            if event_tx.send(ev).await.is_err() {
                                return;
                            }
                        }
                    }
                }
            }
        }
    }
}

async fn read_new_complete_lines(tf: &mut TailedFile) -> Vec<String> {
    let Ok(mut file) = tokio::fs::File::open(&tf.path).await else {
        return Vec::new();
    };
    let Ok(meta) = file.metadata().await else {
        return Vec::new();
    };
    let len = meta.len();
    if len < tf.offset {
        // File was truncated/rotated.
        tf.offset = 0;
        tf.partial.clear();
    }
    if len == tf.offset {
        return Vec::new();
    }
    if file
        .seek(std::io::SeekFrom::Start(tf.offset))
        .await
        .is_err()
    {
        return Vec::new();
    }

    let mut buf = Vec::new();
    if file.read_to_end(&mut buf).await.is_err() {
        return Vec::new();
    }
    tf.offset = tf.offset.saturating_add(buf.len() as u64);

    let chunk = String::from_utf8_lossy(&buf);
    tf.partial.push_str(&chunk);

    let mut complete = Vec::new();
    while let Some(pos) = tf.partial.find('\n') {
        let line = tf.partial[..pos].trim_end_matches('\r').to_string();
        tf.partial.drain(..=pos);
        if !line.trim().is_empty() {
            complete.push(line);
        }
    }
    complete
}

fn parse_created_subagent(content: &str, brain_root: &Path) -> Option<(String, PathBuf)> {
    let marker_idx = content.find(SUBAGENT_CREATED_MARKER)?;
    let after = &content[marker_idx + SUBAGENT_CREATED_MARKER.len()..];
    let brace_idx = after.find('{')?;
    let json_slice = &after[brace_idx..];

    let mut stream = serde_json::Deserializer::from_str(json_slice).into_iter::<Value>();
    let obj = stream.next()?.ok()?;
    let conv_id = obj
        .get("conversationId")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())?
        .to_string();

    let path = obj
        .get("logAbsoluteUri")
        .and_then(Value::as_str)
        .and_then(file_uri_to_path)
        .unwrap_or_else(|| transcript_path_for(brain_root, &conv_id));

    Some((conv_id, path))
}

fn file_uri_to_path(uri: &str) -> Option<PathBuf> {
    let stripped = uri.trim().strip_prefix("file://")?;
    if stripped.is_empty() {
        return None;
    }
    // Decode minimal percent-encoding (e.g. `%20`) if present.
    let decoded = stripped.replace("%20", " ");
    Some(PathBuf::from(decoded))
}

fn parse_system_message_sender_and_content(content: &str) -> Option<(String, String)> {
    let sender_idx = content.find("sender=")?;
    let after_sender = &content[sender_idx + "sender=".len()..];
    let end_sender = after_sender
        .find(|c: char| c.is_whitespace())
        .unwrap_or(after_sender.len());
    let sender = after_sender[..end_sender].trim().to_string();
    if sender.is_empty() {
        return None;
    }

    let rest = &after_sender[end_sender..];
    let body = if let Some(content_idx) = rest.find("content=") {
        let raw_body = &rest[content_idx + "content=".len()..];
        raw_body
            .strip_suffix("</SYSTEM_MESSAGE>")
            .or_else(|| raw_body.split("</SYSTEM_MESSAGE>").next())
            .unwrap_or(raw_body)
            .trim()
            .to_string()
    } else {
        String::new()
    };

    Some((sender, body))
}

fn parse_transcript_usage(val: &Value) -> Option<TokenUsage> {
    let input_tokens = val.get("input_tokens").and_then(Value::as_u64).unwrap_or(0);
    let output_tokens = val
        .get("output_tokens")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let cached_read_tokens = val
        .get("cache_read_tokens")
        .or_else(|| val.get("cached_read_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let cached_write_tokens = val
        .get("cache_write_tokens")
        .or_else(|| val.get("cached_write_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let reasoning_tokens = val
        .get("thinking_tokens")
        .or_else(|| val.get("reasoning_tokens"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let total_tokens = val
        .get("total_tokens")
        .and_then(Value::as_u64)
        .unwrap_or_else(|| {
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

fn extract_unquoted_arg(args: Option<&Value>, key: &str) -> Option<String> {
    let val = args?.get(key)?;
    if let Some(s) = val.as_str() {
        // AGY `transcript.jsonl` frequently encodes string tool args as JSON string literals
        // (e.g. `"\"Codebase Researcher\""`), so unquote once when cleanly JSON-quoted.
        let unquoted = if s.starts_with('"') && s.ends_with('"') && s.len() >= 2 {
            serde_json::from_str::<String>(s).unwrap_or_else(|_| s.to_string())
        } else {
            s.to_string()
        };
        return Some(unquoted);
    }
    if val.is_null() {
        return None;
    }
    Some(val.to_string())
}

fn normalize_args_json(args: &Value) -> Option<String> {
    let Some(obj) = args.as_object() else {
        return if args.is_null() {
            None
        } else {
            serde_json::to_string(args).ok()
        };
    };
    let mut normalized = serde_json::Map::with_capacity(obj.len());
    for (k, v) in obj {
        if let Some(s) = v.as_str()
            && s.starts_with('"')
            && s.ends_with('"')
            && s.len() >= 2
            && let Ok(unquoted) = serde_json::from_str::<String>(s)
        {
            normalized.insert(k.clone(), Value::String(unquoted));
            continue;
        }
        normalized.insert(k.clone(), v.clone());
    }
    serde_json::to_string(&Value::Object(normalized)).ok()
}

fn build_tool_title(name: &str, args: Option<&Value>) -> String {
    if let Some(summary) =
        extract_unquoted_arg(args, "toolSummary").filter(|s| !s.trim().is_empty())
    {
        return summary;
    }
    if let Some(path) = extract_unquoted_arg(args, "Path").filter(|s| !s.trim().is_empty()) {
        let base = Path::new(&path)
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or(&path);
        return format!("{name}: {base}");
    }
    if let Some(role) = extract_unquoted_arg(args, "Role").filter(|s| !s.trim().is_empty()) {
        return format!("{name}: {role}");
    }
    if let Some(cmd) = extract_unquoted_arg(args, "CommandLine").filter(|s| !s.trim().is_empty()) {
        return format!("{name}: {}", summarize_first_line(&cmd));
    }
    name.to_string()
}

fn clean_tool_output(raw: &str) -> String {
    let mut text = raw.trim();
    // Strip standard AGY metadata prefix lines (`Created At: ...`, `Completed At: ...`).
    for _ in 0..2 {
        if let Some(rest) = text.strip_prefix("Created At:")
            && let Some(nl) = rest.find('\n')
        {
            text = &rest[nl + 1..];
        } else if let Some(rest) = text.strip_prefix("Completed At:")
            && let Some(nl) = rest.find('\n')
        {
            text = &rest[nl + 1..];
        }
    }
    let trimmed = text.trim();
    if trimmed.chars().count() <= MAX_TOOL_OUTPUT_CHARS {
        trimmed.to_string()
    } else {
        let mut out: String = trimmed.chars().take(MAX_TOOL_OUTPUT_CHARS).collect();
        out.push('…');
        out
    }
}

fn summarize_first_line(s: &str) -> String {
    let line = s
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .unwrap_or("");
    truncate_chars(line, 96)
}

fn summarize_text(s: &str) -> String {
    let line = s
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .unwrap_or("");
    truncate_chars(line, 240)
}

fn truncate_chars(s: &str, max_chars: usize) -> String {
    if s.chars().count() <= max_chars {
        s.to_string()
    } else {
        let mut out: String = s.chars().take(max_chars.saturating_sub(1)).collect();
        out.push('…');
        out
    }
}

fn parse_iso_timestamp(raw: Option<&str>) -> i64 {
    raw.and_then(|s| DateTime::parse_from_rfc3339(s).ok())
        .map(|dt| dt.timestamp())
        .unwrap_or_else(|| Utc::now().timestamp())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn parses_real_agy_subagent_lifecycle_and_grandchild_recursion() {
        let root_id = "dc21ffd0-8626-4c43-b796-b06a38275021";
        let child_id = "21bfea58-9885-49a1-83b3-0bfd8c59b2c2";
        let grandchild_id = "9999aaaa-1111-2222-3333-444455556666";
        let brain = PathBuf::from("/tmp/mock-brain");

        let mut parser = SubagentTranscriptParser::new(brain.clone(), root_id);

        // 1. Root PLANNER_RESPONSE invokes subagent with AGY JSON-quoted arg strings.
        let root_planner = json!({
            "step_index": 58,
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": "2026-12-29T04:15:08Z",
            "model": "gemini-4-neon-xhigh",
            "input_tokens": 11384,
            "cache_read_tokens": 123167,
            "output_tokens": 2287,
            "tool_calls": [
                {
                    "name": "invoke_subagent",
                    "args": {
                        "Prompt": "\"Survey the Rust protocol crate\"",
                        "Role": "\"Proto Researcher\"",
                        "TypeName": "\"research\""
                    }
                }
            ]
        })
        .to_string();
        let step1 = parser.process_line(root_id, &root_planner);
        assert!(step1.events.is_empty());
        assert!(step1.discovered_children.is_empty());

        // 2. Root GENERIC line reports child conversationId & logAbsoluteUri.
        let root_generic = json!({
            "step_index": 59,
            "source": "MODEL",
            "type": "GENERIC",
            "status": "DONE",
            "created_at": "2026-12-29T04:15:23Z",
            "content": format!(
                "Created At: 2026-12-29T12:15:23+08:00\nCompleted At: 2026-12-29T12:15:29+08:00\nCreated the following subagent:\n{{\n  \"conversationId\":  \"{child_id}\",\n  \"logAbsoluteUri\":  \"file:///tmp/mock-brain/{child_id}/.system_generated/logs/transcript.jsonl\"\n}}\nThe subagent will send you a message when it has completed its task."
            )
        })
        .to_string();
        let step2 = parser.process_line(root_id, &root_generic);
        assert_eq!(step2.discovered_children.len(), 1);
        assert_eq!(step2.discovered_children[0].0, child_id);
        assert_eq!(
            step2.discovered_children[0].1,
            transcript_path_for(&brain, child_id)
        );
        assert!(step2.events.iter().any(|e| matches!(
            e,
            DriverEvent::SubagentUpsert(s)
                if s.node_id == child_id
                && s.parent_node_id == ROOT_AGENT_NODE_ID
                && s.role == "Proto Researcher"
                && s.agent_type.as_deref() == Some("research")
                && s.status == SubagentStatus::Running
        )));
        assert!(step2.events.iter().any(|e| matches!(
            e,
            DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                node_id,
                child_node_id: Some(cid),
                ..
            }) if node_id == ROOT_AGENT_NODE_ID && cid == child_id
        )));

        // 3. Child executes a tool + spawns a grandchild subagent.
        let child_planner = json!({
            "step_index": 1,
            "source": "MODEL",
            "type": "PLANNER_RESPONSE",
            "status": "DONE",
            "created_at": "2026-12-29T04:15:30Z",
            "input_tokens": 5000,
            "cache_read_tokens": 12000,
            "output_tokens": 400,
            "thinking": "Reading protocol files",
            "tool_calls": [
                {
                    "name": "read_file",
                    "args": { "Path": "\"/repo/src/lib.rs\"" }
                },
                {
                    "name": "invoke_subagent",
                    "args": {
                        "Prompt": "\"Check tests\"",
                        "Role": "\"Test Helper\"",
                        "TypeName": "\"research\""
                    }
                }
            ]
        })
        .to_string();
        let step3 = parser.process_line(child_id, &child_planner);
        assert!(step3.events.iter().any(|e| matches!(
            e,
            DriverEvent::MessageAppend {
                node_id,
                kind: AgentBlockKind::Thinking,
                delta,
                ..
            } if node_id == child_id && delta == "Reading protocol files"
        )));
        assert!(step3.events.iter().any(|e| matches!(
            e,
            DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                node_id,
                name,
                category: ToolCategory::FileRead,
                ..
            }) if node_id == child_id && name == "read_file"
        )));
        assert!(step3.events.iter().any(|e| matches!(
            e,
            DriverEvent::SubagentUpsert(s)
                if s.node_id == child_id
                && s.tool_uses == 2
                && s.usage.as_ref().map(|u| u.input_tokens) == Some(5000)
                && s.usage.as_ref().map(|u| u.cached_read_tokens) == Some(12000)
        )));

        // 4. Child GENERIC #1 completes read_file; GENERIC #2 spawns grandchild!
        let child_generic_1 = json!({
            "step_index": 2,
            "type": "GENERIC",
            "status": "DONE",
            "created_at": "2026-12-29T04:15:31Z",
            "content": "Created At: 2026-12-29T12:15:31+08:00\nCompleted At: 2026-12-29T12:15:32+08:00\npub mod wire;"
        })
        .to_string();
        let step4a = parser.process_line(child_id, &child_generic_1);
        assert!(step4a.events.iter().any(|e| matches!(
            e,
            DriverEvent::ItemUpsert(AgentTimelineItem::ToolCall {
                node_id,
                name,
                status: ToolCallStatus::Completed,
                output: Some(out),
                ..
            }) if node_id == child_id && name == "read_file" && out == "pub mod wire;"
        )));

        let child_generic_2 = json!({
            "step_index": 3,
            "type": "GENERIC",
            "status": "DONE",
            "created_at": "2026-12-29T04:15:33Z",
            "content": format!(
                "Created the following subagent:\n{{\"conversationId\": \"{grandchild_id}\"}}"
            )
        })
        .to_string();
        let step4b = parser.process_line(child_id, &child_generic_2);
        assert_eq!(step4b.discovered_children.len(), 1);
        assert_eq!(step4b.discovered_children[0].0, grandchild_id);
        assert!(step4b.events.iter().any(|e| matches!(
            e,
            DriverEvent::SubagentUpsert(s)
                if s.node_id == grandchild_id && s.parent_node_id == child_id && s.role == "Test Helper"
        )));

        // 5. Background task SYSTEM_MESSAGE on root is ignored; child reply marks child Completed!
        let bg_task_msg = json!({
            "step_index": 68,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "created_at": "2026-12-29T04:16:00Z",
            "content": format!("<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-29T04:15:57Z sender={root_id}/task-66 priority=MESSAGE_PRIORITY_HIGH content=Task finished\n</SYSTEM_MESSAGE>")
        })
        .to_string();
        assert!(parser.process_line(root_id, &bg_task_msg).events.is_empty());

        let child_reply_msg = json!({
            "step_index": 81,
            "type": "SYSTEM_MESSAGE",
            "status": "DONE",
            "created_at": "2026-12-29T04:18:28Z",
            "content": format!("<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-29T04:18:27Z sender={child_id} priority=MESSAGE_PRIORITY_HIGH content=# Rust Protocol Survey\nAll types verified.\n</SYSTEM_MESSAGE>")
        })
        .to_string();
        let step5 = parser.process_line(root_id, &child_reply_msg);
        assert!(step5.events.iter().any(|e| matches!(
            e,
            DriverEvent::SubagentUpsert(s)
                if s.node_id == child_id
                && s.status == SubagentStatus::Completed
                && s.summary.as_deref() == Some("# Rust Protocol Survey")
        )));
    }

    #[tokio::test]
    async fn watcher_tails_root_and_child_files_incrementally() {
        let tmp_dir = std::env::temp_dir().join(format!("nyaterm-agy-sub-{}", ulid::Ulid::new()));
        let root_id = "root-conv-1";
        let child_id = "child-conv-1";
        let root_file = transcript_path_for(&tmp_dir, root_id);
        let child_file = transcript_path_for(&tmp_dir, child_id);
        tokio::fs::create_dir_all(root_file.parent().unwrap())
            .await
            .unwrap();
        tokio::fs::create_dir_all(child_file.parent().unwrap())
            .await
            .unwrap();

        let (tx, mut rx) = mpsc::channel(128);
        let cancel = CancellationToken::new();
        let watcher =
            AgySubagentWatcher::spawn(tmp_dir.clone(), root_id.to_string(), tx, cancel.clone());

        let root_lines = format!(
            "{}\n{}\n",
            json!({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "tool_calls": [{"name": "invoke_subagent", "args": {"Role": "\"Worker\"", "TypeName": "\"self\"", "Prompt": "\"Do work\""}}]
            }),
            json!({
                "step_index": 2,
                "type": "GENERIC",
                "content": format!("Created the following subagent:\n{{\"conversationId\": \"{child_id}\", \"logAbsoluteUri\": \"file://{}\"}}", child_file.display())
            }),
        );
        tokio::fs::write(&root_file, root_lines).await.unwrap();

        let child_lines = format!(
            "{}\n",
            json!({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "input_tokens": 100,
                "output_tokens": 25,
                "content": "Working on task"
            })
        );
        tokio::fs::write(&child_file, child_lines).await.unwrap();

        let mut saw_sub = false;
        let mut saw_child_msg = false;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(4);
        while tokio::time::Instant::now() < deadline && !(saw_sub && saw_child_msg) {
            if let Ok(Some(ev)) = tokio::time::timeout(Duration::from_millis(500), rx.recv()).await
            {
                match ev {
                    DriverEvent::SubagentUpsert(s) if s.node_id == child_id => {
                        saw_sub = true;
                    }
                    DriverEvent::MessageAppend { node_id, delta, .. }
                        if node_id == child_id && delta == "Working on task" =>
                    {
                        saw_child_msg = true;
                    }
                    _ => {}
                }
            }
        }

        watcher.stop();
        let _ = tokio::fs::remove_dir_all(&tmp_dir).await;
        assert!(saw_sub, "expected SubagentUpsert from watcher");
        assert!(saw_child_msg, "expected child MessageAppend from watcher");
    }
}

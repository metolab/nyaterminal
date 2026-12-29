//! Google Antigravity (`agy`) native agent provider.
//!
//! Composes the shared ACP stdio engine (`providers/acp`) running `agy acp`
//! with Antigravity-specific enrichments:
//! - Account quota snapshots (`agy usage --json`) on session startup and on
//!   [`DriverCommand::RefreshQuota`]
//! - Live recursive subagent transcript watching (`AgySubagentWatcher`) once
//!   the ACP `external_session_id` is established

pub mod quota;
pub mod subagent;

use crate::agent_runtime::driver::{
    DriverCommand, DriverEvent, DriverHandle, DriverLaunchConfig, resolve_provider_binary,
};
use crate::agent_runtime::providers::acp::{self, AcpLaunchConfig};
use crate::agent_runtime::providers::agy::quota::fetch_agy_quota;
use crate::agent_runtime::providers::agy::subagent::{AgySubagentWatcher, default_brain_root};
use anyhow::{Result, anyhow};
use nyaterminal_proto::{AgentCapabilities, AgentProviderId, AgentQuotaState};
use std::path::PathBuf;
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

/// Standalone account quota query for Google Antigravity (`agy usage --json`).
pub async fn fetch_quota(binary_override: Option<&PathBuf>) -> Result<AgentQuotaState> {
    let bin = resolve_provider_binary(AgentProviderId::Agy, binary_override)
        .ok_or_else(|| anyhow!("`agy` binary not found in PATH or standard install directories"))?;
    fetch_agy_quota(&bin).await
}

/// Spawns a Google Antigravity (`agy acp`) native agent session driver.
pub async fn spawn(cfg: DriverLaunchConfig) -> Result<DriverHandle> {
    spawn_with_brain_root(cfg, default_brain_root()).await
}

async fn spawn_with_brain_root(
    cfg: DriverLaunchConfig,
    brain_root: Option<PathBuf>,
) -> Result<DriverHandle> {
    let bin = resolve_provider_binary(AgentProviderId::Agy, cfg.binary_override.as_ref())
        .ok_or_else(|| anyhow!("`agy` binary not found in PATH or standard install directories"))?;

    let acp_cfg = AcpLaunchConfig {
        program: bin.clone(),
        args: vec!["acp".to_string()],
        cwd: cfg.cwd,
        env_overrides: Vec::new(),
        model: cfg.model,
        mode: cfg.mode,
        effort: cfg.effort,
        resume_external_id: cfg.resume_external_id,
        base_capabilities: AgentCapabilities {
            supports_thinking: true,
            supports_subagents: true,
            supports_steer: false,
            supports_rewind: false,
            supports_context_breakdown: false,
            supports_quota: true,
            supports_images: true,
            supports_slash_commands: true,
            supports_session_resume: true,
        },
    };

    let inner = acp::spawn(acp_cfg).await?;
    let child_pid = inner.child_pid;
    let DriverHandle {
        cmd_tx: inner_cmd_tx,
        event_rx: mut inner_event_rx,
        ..
    } = inner;

    let (cmd_tx, mut cmd_rx) = mpsc::channel::<DriverCommand>(64);
    let (event_tx, event_rx) = mpsc::channel::<DriverEvent>(512);
    let cancel = CancellationToken::new();

    // Background initial quota fetch (best-effort; never blocks or fails session launch).
    {
        let bin_bg = bin.clone();
        let ev_tx = event_tx.clone();
        let quota_cancel = cancel.clone();
        tokio::spawn(async move {
            tokio::select! {
                _ = quota_cancel.cancelled() => {}
                res = fetch_agy_quota(&bin_bg) => {
                    match res {
                        Ok(quota_state) => {
                            let _ = ev_tx.send(DriverEvent::QuotaUpdated(quota_state)).await;
                        }
                        Err(err) => {
                            tracing::debug!(error = %err, "initial agy quota fetch failed");
                        }
                    }
                }
            }
        });
    }

    // Supervisor task bridging ACP events/commands with AGY quota & subagent watcher.
    tokio::spawn(async move {
        let mut active_watcher: Option<(String, AgySubagentWatcher)> = None;

        loop {
            tokio::select! {
                maybe_ev = inner_event_rx.recv() => {
                    let Some(ev) = maybe_ev else {
                        break;
                    };

                    // Start (or switch) the subagent transcript tailer once external_session_id is known.
                    let discovered_sid = match &ev {
                        DriverEvent::SessionReady { external_session_id, .. }
                        | DriverEvent::StatusChanged { external_session_id, .. } => {
                            external_session_id.as_deref()
                        }
                        _ => None,
                    };
                    if let Some(sid) = discovered_sid
                        && !sid.trim().is_empty()
                        && active_watcher.as_ref().map(|(s, _)| s.as_str()) != Some(sid)
                    {
                        if let Some((_, prev)) = active_watcher.take() {
                            prev.stop();
                        }
                        if let Some(ref root) = brain_root {
                            let watcher = AgySubagentWatcher::spawn(
                                root.clone(),
                                sid.to_string(),
                                event_tx.clone(),
                                cancel.clone(),
                            );
                            active_watcher = Some((sid.to_string(), watcher));
                        }
                    }

                    let is_exit = matches!(&ev, DriverEvent::Exited { .. });
                    if event_tx.send(ev).await.is_err() || is_exit {
                        break;
                    }
                }
                maybe_cmd = cmd_rx.recv() => {
                    let Some(cmd) = maybe_cmd else {
                        let _ = inner_cmd_tx.send(DriverCommand::Shutdown).await;
                        break;
                    };
                    match cmd {
                        DriverCommand::RefreshQuota { reply } => {
                            let bin_bg = bin.clone();
                            let ev_tx = event_tx.clone();
                            tokio::spawn(async move {
                                match fetch_agy_quota(&bin_bg).await {
                                    Ok(q) => {
                                        let _ = ev_tx.send(DriverEvent::QuotaUpdated(q.clone())).await;
                                        let _ = reply.send(Ok(q));
                                    }
                                    Err(err) => {
                                        let _ = reply.send(Err(err.to_string()));
                                    }
                                }
                            });
                        }
                        DriverCommand::Shutdown => {
                            cancel.cancel();
                            let _ = inner_cmd_tx.send(DriverCommand::Shutdown).await;
                            break;
                        }
                        other => {
                            if inner_cmd_tx.send(other).await.is_err() {
                                break;
                            }
                        }
                    }
                }
            }
        }

        cancel.cancel();
        if let Some((_, watcher)) = active_watcher.take() {
            watcher.stop();
        }
    });

    Ok(DriverHandle {
        cmd_tx,
        event_rx,
        child_pid,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::agent_runtime::providers::agy::subagent::transcript_path_for;
    use serde_json::json;
    use std::time::Duration;
    use tokio::sync::oneshot;

    #[cfg(unix)]
    #[tokio::test]
    async fn agy_provider_composes_acp_quota_and_subagent_watcher() {
        use std::os::unix::fs::PermissionsExt;

        let tmp = std::env::temp_dir().join(format!("nyaterm-agy-mod-{}", ulid::Ulid::new()));
        let brain = tmp.join("brain");
        let mock_bin = tmp.join("mock-agy");
        tokio::fs::create_dir_all(&brain).await.unwrap();

        let script = r#"#!/usr/bin/env python3
import sys, json

if len(sys.argv) >= 2 and sys.argv[1] == "usage":
    print(json.dumps({
        "status": "SUCCESS",
        "command": {
            "name": "usage",
            "data": {
                "groups": [{
                    "name": "Gemini Models",
                    "buckets": [{
                        "id": "gemini-5h",
                        "name": "Five Hour Limit Remaining",
                        "window": "5h",
                        "remaining_fraction": 0.75,
                        "reset_time": "2026-12-29T07:20:39Z"
                    }]
                }]
            }
        }
    }), flush=True)
    sys.exit(0)

if len(sys.argv) >= 2 and sys.argv[1] == "acp":
    for line in sys.stdin:
        msg = json.loads(line)
        m = msg.get("method")
        rid = msg.get("id")
        if m == "initialize":
            print(json.dumps({
                "jsonrpc": "2.0",
                "id": rid,
                "result": {
                    "protocolVersion": 1,
                    "agentCapabilities": {"loadSession": True, "_meta": {"antigravity": {"turnUsage": True}}}
                }
            }), flush=True)
        elif m == "session/new":
            print(json.dumps({
                "jsonrpc": "2.0",
                "id": rid,
                "result": {
                    "sessionId": "agy-conv-root-1",
                    "configOptions": [{
                        "id": "model",
                        "name": "Model",
                        "category": "model",
                        "type": "select",
                        "currentValue": "gemini-4-neon",
                        "options": [{"value": "gemini-4-neon", "name": "Gemini Neon"}]
                    }]
                }
            }), flush=True)
"#;
        tokio::fs::write(&mock_bin, script).await.unwrap();
        let mut perms = std::fs::metadata(&mock_bin).unwrap().permissions();
        perms.set_mode(0o755);
        std::fs::set_permissions(&mock_bin, perms).unwrap();

        // Pre-populate a root transcript entry spawning a child subagent.
        let root_tx_file = transcript_path_for(&brain, "agy-conv-root-1");
        tokio::fs::create_dir_all(root_tx_file.parent().unwrap())
            .await
            .unwrap();
        let root_lines = format!(
            "{}\n{}\n",
            json!({
                "step_index": 1,
                "type": "PLANNER_RESPONSE",
                "tool_calls": [{"name": "invoke_subagent", "args": {"Role": "\"Researcher\"", "TypeName": "\"research\"", "Prompt": "\"Inspect\""}}]
            }),
            json!({
                "step_index": 2,
                "type": "GENERIC",
                "content": "Created the following subagent:\n{\"conversationId\": \"agy-child-1\"}"
            })
        );
        tokio::fs::write(&root_tx_file, root_lines).await.unwrap();

        // Standalone fetch_quota works via binary override.
        let standalone_quota = fetch_quota(Some(&mock_bin)).await.unwrap();
        assert_eq!(standalone_quota.buckets.len(), 1);
        assert!((standalone_quota.buckets[0].used_fraction - 0.25).abs() < 1e-9);

        let mut handle = spawn_with_brain_root(
            DriverLaunchConfig {
                provider: AgentProviderId::Agy,
                cwd: "/tmp".into(),
                model: None,
                mode: None,
                effort: None,
                resume_external_id: None,
                binary_override: Some(mock_bin.clone()),
            },
            Some(brain.clone()),
        )
        .await
        .expect("spawn agy driver");

        let mut saw_ready = false;
        let mut saw_quota = false;
        let mut saw_subagent = false;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while tokio::time::Instant::now() < deadline && !(saw_ready && saw_quota && saw_subagent) {
            if let Ok(Some(ev)) =
                tokio::time::timeout(Duration::from_millis(500), handle.event_rx.recv()).await
            {
                match ev {
                    DriverEvent::SessionReady {
                        external_session_id,
                        capabilities,
                        ..
                    } => {
                        assert_eq!(external_session_id.as_deref(), Some("agy-conv-root-1"));
                        assert!(capabilities.supports_quota);
                        assert!(capabilities.supports_subagents);
                        saw_ready = true;
                    }
                    DriverEvent::QuotaUpdated(q) if !q.buckets.is_empty() => {
                        saw_quota = true;
                    }
                    DriverEvent::SubagentUpsert(s) if s.node_id == "agy-child-1" => {
                        assert_eq!(s.role, "Researcher");
                        saw_subagent = true;
                    }
                    _ => {}
                }
            }
        }

        // Verify RefreshQuota command works end-to-end.
        let (q_tx, q_rx) = oneshot::channel();
        handle
            .cmd_tx
            .send(DriverCommand::RefreshQuota { reply: q_tx })
            .await
            .unwrap();
        let refreshed = q_rx.await.unwrap().expect("RefreshQuota succeeded");
        assert_eq!(refreshed.buckets.len(), 1);

        let _ = handle.cmd_tx.send(DriverCommand::Shutdown).await;
        let _ = tokio::fs::remove_dir_all(&tmp).await;

        assert!(saw_ready, "expected SessionReady");
        assert!(saw_quota, "expected initial QuotaUpdated");
        assert!(saw_subagent, "expected SubagentUpsert from watcher");
    }
}

//! `HostManager` operations for first-class Native Agent Sessions.
//!
//! Kept separate from PTY window logic in `manager/mod.rs` so PTY lifecycle
//! and structured Agent Session lifecycle stay cleanly decoupled.

use crate::agent::detect_git_branch;
use crate::agent_runtime::{
    AgentPersistMeta, AgentSessionCommand, AgentSessionHandle, AgentSessionState,
    DriverLaunchConfig, fetch_provider_quota, list_provider_availability, run_agent_session_actor,
    spawn_provider_driver,
};
use crate::manager::HostManager;
use crate::session_store::{
    PersistedAgentSession, next_cold_restore_epoch, sanitize_persisted_labels,
};
use crate::upgrade::HandoffAgentSession;
use anyhow::Result;
use nyaterminal_proto::{
    AgentAttachment, AgentHostEvent, AgentProviderId, AgentQuotaState, AgentSessionId,
    AgentSessionInfo, InteractionReply, LABEL_GIT_BRANCH, LabelPatch, ProtoError,
    ProviderAvailability, is_runtime_label,
};
use parking_lot::RwLock as SyncRwLock;
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::{RwLock, mpsc, oneshot};
use tracing::{info, warn};

pub const MAX_AGENT_SESSIONS: usize = 64;
const FREEZE_AGENT_TIMEOUT: Duration = Duration::from_secs(3);

impl HostManager {
    /// Registers an explicit binary override for a provider (primarily for E2E/mock tests).
    pub fn set_agent_binary_override(&self, provider: AgentProviderId, path: PathBuf) {
        self.agent_binary_overrides.write().insert(provider, path);
    }

    pub async fn list_agent_providers(&self) -> Vec<ProviderAvailability> {
        let overrides = self.agent_binary_overrides.read().clone();
        if overrides.is_empty() {
            return list_provider_availability().await;
        }
        let mut out = Vec::with_capacity(AgentProviderId::ALL.len());
        for p in AgentProviderId::ALL {
            let ov = overrides.get(&p);
            out.push(crate::agent_runtime::driver::probe_provider_availability(p, ov).await);
        }
        out
    }

    pub async fn list_agent_sessions(&self) -> Vec<AgentSessionInfo> {
        let handles: Vec<Arc<RwLock<AgentSessionInfo>>> = {
            let map = self.agent_sessions.read().await;
            map.values().map(|h| h.info.clone()).collect()
        };
        let mut out = Vec::with_capacity(handles.len());
        for h in handles {
            out.push(h.read().await.clone());
        }
        out.sort_by_key(|s| s.created_at);
        out
    }

    pub async fn agent_session_count(&self) -> usize {
        self.agent_sessions.read().await.len()
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn create_agent_session(
        &self,
        provider: AgentProviderId,
        cwd: Option<String>,
        model: Option<String>,
        mode: Option<String>,
        effort: Option<String>,
        resume_external_id: Option<String>,
        labels: BTreeMap<String, String>,
    ) -> Result<AgentSessionInfo, ProtoError> {
        if self.agent_sessions.read().await.len() >= MAX_AGENT_SESSIONS {
            return Err(ProtoError::InvalidArgument(format!(
                "maximum active agent sessions ({MAX_AGENT_SESSIONS}) reached"
            )));
        }

        // Reject user-supplied runtime labels & validate label limits.
        let mut clean_labels = BTreeMap::new();
        for (k, v) in labels {
            if is_runtime_label(&k) {
                continue;
            }
            clean_labels.insert(k, v);
        }
        let patch = LabelPatch {
            set: clean_labels.clone(),
            remove: Vec::new(),
        };
        patch.validate_for(&BTreeMap::new())?;

        let resolved_cwd = resolve_requested_agent_cwd(cwd.as_deref(), true)?;
        if let Some(branch) = {
            let cwd_clone = resolved_cwd.clone();
            tokio::task::spawn_blocking(move || detect_git_branch(&cwd_clone))
                .await
                .ok()
                .flatten()
        } {
            clean_labels.insert(LABEL_GIT_BRANCH.to_string(), branch);
        }

        let session_id = AgentSessionId::new();
        let binary_override = self.agent_binary_overrides.read().get(&provider).cloned();
        let launch_cfg = DriverLaunchConfig {
            provider,
            cwd: resolved_cwd.clone(),
            model,
            mode,
            effort,
            resume_external_id,
            binary_override,
        };

        let driver = spawn_provider_driver(launch_cfg)
            .await
            .map_err(|e| ProtoError::Internal(e.to_string()))?;

        let state = AgentSessionState::new(
            session_id.clone(),
            self.node_id.clone(),
            provider,
            resolved_cwd,
            clean_labels,
            1,
        );
        let initial_info = state.info().clone();
        self.register_and_spawn_agent_actor(session_id, state, driver, true, true)
            .await
            .map_err(|e| ProtoError::Internal(e.to_string()))?;

        if let Some(ref store) = self.session_store {
            store.mark_dirty();
        }
        info!(
            session_id = %initial_info.session_id,
            provider = %provider,
            cwd = %initial_info.cwd,
            "created native agent session"
        );
        Ok(initial_info)
    }

    pub async fn close_agent_session(&self, session_id: &AgentSessionId) -> Result<(), ProtoError> {
        let tx = self.get_agent_session_tx(session_id).await?;
        let _ = tx.send(AgentSessionCommand::Close).await;
        Ok(())
    }

    pub async fn patch_agent_session_labels(
        &self,
        session_id: &AgentSessionId,
        patch: LabelPatch,
    ) -> Result<AgentSessionInfo, ProtoError> {
        let tx = self.get_agent_session_tx(session_id).await?;
        let (reply_tx, reply_rx) = oneshot::channel();
        tx.send(AgentSessionCommand::PatchLabels {
            patch,
            reply: reply_tx,
        })
        .await
        .map_err(|_| ProtoError::NotFound(session_id.0.clone()))?;
        reply_rx
            .await
            .map_err(|_| ProtoError::Internal("agent session actor closed".into()))?
    }

    pub async fn acknowledge_agent_session(
        &self,
        session_id: &AgentSessionId,
    ) -> Result<(), ProtoError> {
        let tx = self.get_agent_session_tx(session_id).await?;
        let (reply_tx, reply_rx) = oneshot::channel();
        tx.send(AgentSessionCommand::Acknowledge { reply: reply_tx })
            .await
            .map_err(|_| ProtoError::NotFound(session_id.0.clone()))?;
        let _ = reply_rx.await;
        Ok(())
    }

    pub async fn send_agent_prompt(
        &self,
        session_id: &AgentSessionId,
        text: String,
        attachments: Vec<AgentAttachment>,
        steer: bool,
    ) -> Result<(), ProtoError> {
        let tx = self.get_agent_session_tx(session_id).await?;
        let (reply_tx, reply_rx) = oneshot::channel();
        tx.send(AgentSessionCommand::SendPrompt {
            text,
            attachments,
            steer,
            reply: reply_tx,
        })
        .await
        .map_err(|_| ProtoError::NotFound(session_id.0.clone()))?;
        reply_rx
            .await
            .map_err(|_| ProtoError::Internal("agent session actor closed".into()))?
    }

    pub async fn respond_agent_interaction(
        &self,
        session_id: &AgentSessionId,
        reply_payload: InteractionReply,
    ) -> Result<(), ProtoError> {
        let tx = self.get_agent_session_tx(session_id).await?;
        let (reply_tx, reply_rx) = oneshot::channel();
        tx.send(AgentSessionCommand::RespondInteraction {
            reply_payload,
            reply: reply_tx,
        })
        .await
        .map_err(|_| ProtoError::NotFound(session_id.0.clone()))?;
        reply_rx
            .await
            .map_err(|_| ProtoError::Internal("agent session actor closed".into()))?
    }

    pub async fn set_agent_config(
        &self,
        session_id: &AgentSessionId,
        option_id: String,
        value: String,
    ) -> Result<(), ProtoError> {
        let tx = self.get_agent_session_tx(session_id).await?;
        let (reply_tx, reply_rx) = oneshot::channel();
        tx.send(AgentSessionCommand::SetConfig {
            option_id,
            value,
            reply: reply_tx,
        })
        .await
        .map_err(|_| ProtoError::NotFound(session_id.0.clone()))?;
        reply_rx
            .await
            .map_err(|_| ProtoError::Internal("agent session actor closed".into()))?
    }

    pub async fn cancel_agent_turn(
        &self,
        session_id: &AgentSessionId,
        subagent_node_id: Option<String>,
    ) -> Result<(), ProtoError> {
        let tx = self.get_agent_session_tx(session_id).await?;
        let (reply_tx, reply_rx) = oneshot::channel();
        tx.send(AgentSessionCommand::CancelTurn {
            subagent_node_id,
            reply: reply_tx,
        })
        .await
        .map_err(|_| ProtoError::NotFound(session_id.0.clone()))?;
        reply_rx
            .await
            .map_err(|_| ProtoError::Internal("agent session actor closed".into()))?
    }

    pub async fn refresh_agent_quota(
        &self,
        session_id: Option<&AgentSessionId>,
        provider: AgentProviderId,
    ) -> Result<AgentQuotaState, ProtoError> {
        if let Some(sid) = session_id
            && let Ok(tx) = self.get_agent_session_tx(sid).await
        {
            let (reply_tx, reply_rx) = oneshot::channel();
            if tx
                .send(AgentSessionCommand::RefreshQuota { reply: reply_tx })
                .await
                .is_ok()
                && let Ok(res) = reply_rx.await
            {
                return res;
            }
        }
        let binary_override = self.agent_binary_overrides.read().get(&provider).cloned();
        fetch_provider_quota(provider, binary_override.as_ref())
            .await
            .map_err(|e| ProtoError::Internal(e.to_string()))
    }

    pub(crate) async fn get_agent_session_tx(
        &self,
        session_id: &AgentSessionId,
    ) -> Result<mpsc::Sender<AgentSessionCommand>, ProtoError> {
        let map = self.agent_sessions.read().await;
        map.get(session_id)
            .map(|h| h.tx.clone())
            .ok_or_else(|| ProtoError::NotFound(format!("agent session {}", session_id)))
    }

    pub async fn snapshot_persisted_agent_sessions(&self) -> Vec<PersistedAgentSession> {
        let handles: Vec<_> = {
            let map = self.agent_sessions.read().await;
            map.values()
                .map(|h| (h.info.clone(), h.persist_meta.clone()))
                .collect()
        };
        let mut out = Vec::with_capacity(handles.len());
        for (info_lock, meta_lock) in handles {
            let info = info_lock.read().await.clone();
            let meta = meta_lock.read().clone();
            out.push(PersistedAgentSession {
                session_id: info.session_id,
                provider: info.provider,
                title: meta.title,
                cwd: meta.cwd,
                external_session_id: meta.external_session_id,
                current_model: info.current_model,
                current_mode: info.current_mode,
                epoch: meta.epoch,
                created_at: info.created_at,
                last_activity_at: meta.last_activity_at,
                labels: sanitize_persisted_labels(info.labels),
            });
        }
        out
    }

    /// Freezes all live agent sessions into checkpoint snapshots for zero-downtime hot upgrade.
    pub async fn freeze_agent_sessions_for_upgrade(&self) -> Vec<HandoffAgentSession> {
        let handles: Vec<(AgentSessionId, mpsc::Sender<AgentSessionCommand>)> = {
            let map = self.agent_sessions.read().await;
            map.iter()
                .map(|(id, h)| (id.clone(), h.tx.clone()))
                .collect()
        };
        let mut out = Vec::with_capacity(handles.len());
        for (sid, tx) in handles {
            let (reply_tx, reply_rx) = oneshot::channel();
            if tx
                .send(AgentSessionCommand::FreezeForUpgrade { reply: reply_tx })
                .await
                .is_ok()
                && let Ok(Ok(snapshot)) = tokio::time::timeout(FREEZE_AGENT_TIMEOUT, reply_rx).await
            {
                out.push(HandoffAgentSession { snapshot });
            } else {
                warn!(session_id = %sid, "timed out freezing agent session for upgrade");
            }
        }
        out
    }

    /// Restores checkpointed agent sessions after a hot upgrade (preserving history + resuming external ID).
    pub async fn restore_handoff_agent_sessions(
        &self,
        handoffs: Vec<HandoffAgentSession>,
    ) -> usize {
        let mut restored = 0;
        for handoff in handoffs {
            let snap = handoff.snapshot;
            let sid = snap.info.session_id.clone();
            let provider = snap.info.provider;
            let cwd = resolve_agent_cwd_fallback(Some(&snap.info.cwd));
            let next_epoch = next_cold_restore_epoch(snap.info.epoch);
            let binary_override = self.agent_binary_overrides.read().get(&provider).cloned();
            let restored_model = snap
                .config_options
                .iter()
                .find(|o| o.category == nyaterminal_proto::AgentConfigCategory::Model)
                .map(|o| o.current_value.clone())
                .filter(|v| !v.trim().is_empty())
                .or_else(|| snap.info.current_model.clone());
            let restored_mode = snap
                .config_options
                .iter()
                .find(|o| o.category == nyaterminal_proto::AgentConfigCategory::Mode)
                .map(|o| o.current_value.clone())
                .filter(|v| !v.trim().is_empty())
                .or_else(|| snap.info.current_mode.clone());
            let launch_cfg = DriverLaunchConfig {
                provider,
                cwd,
                model: restored_model,
                mode: restored_mode,
                effort: None,
                resume_external_id: snap.info.external_session_id.clone(),
                binary_override,
            };
            match spawn_provider_driver(launch_cfg).await {
                Ok(driver) => {
                    let state = AgentSessionState::from_snapshot(snap, next_epoch);
                    if self
                        .register_and_spawn_agent_actor(sid.clone(), state, driver, false, false)
                        .await
                        .is_ok()
                    {
                        restored += 1;
                    }
                }
                Err(e) => {
                    warn!(session_id = %sid, provider = %provider, "failed restoring handoff agent session: {e}");
                }
            }
        }
        restored
    }

    /// Restores persisted agent sessions on cold daemon restart (best-effort resume by external ID).
    pub async fn restore_persisted_agent_sessions(
        &self,
        sessions: Vec<PersistedAgentSession>,
    ) -> usize {
        let mut restored = 0;
        for ps in sessions.into_iter().take(MAX_AGENT_SESSIONS) {
            let cwd = resolve_agent_cwd_fallback(Some(&ps.cwd));
            let binary_override = self
                .agent_binary_overrides
                .read()
                .get(&ps.provider)
                .cloned();
            let launch_cfg = DriverLaunchConfig {
                provider: ps.provider,
                cwd: cwd.clone(),
                model: ps.current_model.clone(),
                mode: ps.current_mode.clone(),
                effort: None,
                resume_external_id: ps.external_session_id.clone(),
                binary_override,
            };
            match spawn_provider_driver(launch_cfg).await {
                Ok(driver) => {
                    let mut state = AgentSessionState::new(
                        ps.session_id.clone(),
                        self.node_id.clone(),
                        ps.provider,
                        cwd,
                        ps.labels,
                        next_cold_restore_epoch(ps.epoch),
                    );
                    if !ps.title.trim().is_empty() {
                        state.info_mut().title = ps.title;
                    }
                    state.info_mut().external_session_id = ps.external_session_id;
                    state.info_mut().created_at = ps.created_at;
                    state.info_mut().last_activity_at = ps.last_activity_at;

                    if self
                        .register_and_spawn_agent_actor(
                            ps.session_id.clone(),
                            state,
                            driver,
                            false,
                            false,
                        )
                        .await
                        .is_ok()
                    {
                        restored += 1;
                    }
                }
                Err(e) => {
                    warn!(
                        session_id = %ps.session_id,
                        provider = %ps.provider,
                        "failed cold-restoring agent session: {e}"
                    );
                }
            }
        }
        restored
    }

    async fn register_and_spawn_agent_actor(
        &self,
        session_id: AgentSessionId,
        state: AgentSessionState,
        driver: crate::agent_runtime::DriverHandle,
        enforce_quota: bool,
        emit_upserted: bool,
    ) -> Result<()> {
        let initial_info = state.info().clone();
        let shared_info = Arc::new(RwLock::new(initial_info.clone()));
        let persist_meta = Arc::new(SyncRwLock::new(AgentPersistMeta {
            external_session_id: initial_info.external_session_id.clone(),
            title: initial_info.title.clone(),
            cwd: initial_info.cwd.clone(),
            epoch: initial_info.epoch,
            last_activity_at: initial_info.last_activity_at,
        }));
        let (cmd_tx, cmd_rx) = mpsc::channel::<AgentSessionCommand>(256);

        {
            let mut map = self.agent_sessions.write().await;
            if enforce_quota && map.len() >= MAX_AGENT_SESSIONS {
                anyhow::bail!("maximum active agent sessions ({MAX_AGENT_SESSIONS}) reached");
            }
            map.insert(
                session_id.clone(),
                AgentSessionHandle {
                    tx: cmd_tx,
                    info: shared_info.clone(),
                    child_pid: driver.child_pid,
                    persist_meta: persist_meta.clone(),
                },
            );
        }

        if emit_upserted {
            let _ = self
                .agent_events_tx
                .send(AgentHostEvent::SessionUpserted(initial_info));
        }

        let sessions_map = self.agent_sessions.clone();
        let agent_events_tx = self.agent_events_tx.clone();
        let shutdown_cancel = self.window_shutdown_cancel.child_token();
        let store_opt = self.session_store.clone();
        let on_dirty: Arc<dyn Fn() + Send + Sync> = Arc::new(move || {
            if let Some(ref store) = store_opt {
                store.mark_dirty();
            }
        });

        tokio::spawn(async move {
            run_agent_session_actor(
                session_id,
                state,
                driver,
                cmd_rx,
                shared_info,
                persist_meta,
                sessions_map,
                agent_events_tx,
                shutdown_cancel,
                on_dirty,
            )
            .await;
        });

        Ok(())
    }
}

fn expand_agent_cwd_input(raw: &str) -> PathBuf {
    let mut trimmed = raw.trim();
    if trimmed.len() >= 2
        && ((trimmed.starts_with('"') && trimmed.ends_with('"'))
            || (trimmed.starts_with('\'') && trimmed.ends_with('\'')))
    {
        trimmed = trimmed[1..trimmed.len() - 1].trim();
    }
    if trimmed == "$HOME" || trimmed == "${HOME}" {
        return crate::files::expand_path("~");
    }
    if let Some(rest) = trimmed
        .strip_prefix("$HOME/")
        .or_else(|| trimmed.strip_prefix("${HOME}/"))
    {
        return crate::files::expand_path(&format!("~/{rest}"));
    }
    crate::files::expand_path(trimmed)
}

fn normalize_dir_string(path: &std::path::Path) -> String {
    let s = path.to_string_lossy().to_string();
    if s.len() > 1 {
        s.trim_end_matches('/').to_string()
    } else {
        s
    }
}

fn default_agent_home_cwd() -> String {
    dirs::home_dir()
        .filter(|p| p.is_dir())
        .or_else(|| std::env::current_dir().ok())
        .unwrap_or_else(|| PathBuf::from("/tmp"))
        .to_string_lossy()
        .to_string()
}

fn resolve_requested_agent_cwd(
    requested: Option<&str>,
    strict: bool,
) -> Result<String, ProtoError> {
    if let Some(raw) = requested {
        let trimmed = raw.trim();
        if !trimmed.is_empty() {
            let expanded = expand_agent_cwd_input(trimmed);
            if expanded.is_dir() {
                return Ok(normalize_dir_string(&expanded));
            }
            if strict {
                return Err(ProtoError::InvalidArgument(format!(
                    "working directory does not exist: {}",
                    expanded.display()
                )));
            }
        }
    }
    Ok(default_agent_home_cwd())
}

fn resolve_agent_cwd_fallback(requested: Option<&str>) -> String {
    resolve_requested_agent_cwd(requested, false).unwrap_or_else(|_| default_agent_home_cwd())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolve_agent_cwd_expands_tilde_home_and_validates_strict() {
        let home = dirs::home_dir().expect("home dir");
        let resolved_tilde = resolve_requested_agent_cwd(Some("~"), true).expect("~");
        assert_eq!(resolved_tilde, normalize_dir_string(&home));

        let resolved_dollar = resolve_requested_agent_cwd(Some("$HOME"), true).expect("$HOME");
        assert_eq!(resolved_dollar, normalize_dir_string(&home));

        // Create a temporary dir under home or verify an existing absolute path.
        let tmp = std::env::temp_dir().join(format!("nyaterm-cwd-test-{}", ulid::Ulid::new()));
        std::fs::create_dir_all(&tmp).unwrap();
        let quoted = format!("'{}/'", tmp.display());
        let resolved_quoted = resolve_requested_agent_cwd(Some(&quoted), true).expect("quoted dir");
        assert_eq!(resolved_quoted, normalize_dir_string(&tmp));
        let _ = std::fs::remove_dir_all(&tmp);

        // Missing path errors in strict mode and falls back to home in non-strict mode.
        let missing = "/nonexistent-nyaterminal-cwd-path-999999";
        assert!(resolve_requested_agent_cwd(Some(missing), true).is_err());
        let fallback = resolve_agent_cwd_fallback(Some(missing));
        assert_eq!(fallback, default_agent_home_cwd());
    }
}

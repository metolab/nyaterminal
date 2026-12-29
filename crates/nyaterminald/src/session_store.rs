//! Atomic, debounced disk persistence of window metadata and verified OSC 7577 resume commands
//! for cold-restart session restoration (`<config_dir>/sessions.json`).

use crate::manager::MAX_WINDOWS;
use crate::manager::agent_sessions::MAX_AGENT_SESSIONS;
use crate::resume::{PersistedResume, validate_cwd};
use anyhow::{Result, anyhow};
use chrono::Utc;
use nyaterminal_proto::{
    AgentProviderId, AgentSessionId, MAX_LABEL_KEY_BYTES, MAX_LABEL_VALUE_BYTES, MAX_NODE_LABELS,
    WindowId, clamp_terminal_size, is_runtime_label,
};
use parking_lot::Mutex as SyncMutex;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashSet};
use std::future::Future;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};
use tokio::sync::{Mutex as AsyncMutex, Notify};
use tokio_util::sync::CancellationToken;
use tracing::warn;

pub const SESSION_SCHEMA_VERSION: u32 = 1;
pub const MAX_SESSION_FILE_BYTES: u64 = 4 * 1024 * 1024;
pub const SESSION_DEBOUNCE_DURATION: Duration = Duration::from_secs(1);
pub const CRASH_LOOP_WINDOW_SECS: i64 = 30;
pub const CRASH_LOOP_THRESHOLD: u32 = 3;
pub const MAX_WINDOW_ID_BYTES: usize = 128;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct PersistedSessionState {
    pub schema_version: u32,
    pub saved_at: i64,
    pub consecutive_rapid_restores: u32,
    pub last_restore_started_at: Option<i64>,
    pub windows: Vec<PersistedWindow>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub agent_sessions: Vec<PersistedAgentSession>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct PersistedAgentSession {
    pub session_id: AgentSessionId,
    pub provider: AgentProviderId,
    pub title: String,
    pub cwd: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub external_session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_mode: Option<String>,
    pub epoch: u64,
    pub created_at: i64,
    pub last_activity_at: i64,
    pub labels: BTreeMap<String, String>,
}

impl Default for PersistedAgentSession {
    fn default() -> Self {
        Self {
            session_id: AgentSessionId::new(),
            provider: AgentProviderId::Agy,
            title: String::new(),
            cwd: "/tmp".into(),
            external_session_id: None,
            current_model: None,
            current_mode: None,
            epoch: 1,
            created_at: 0,
            last_activity_at: 0,
            labels: BTreeMap::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct PersistedWindow {
    pub window_id: WindowId,
    pub title: String,
    pub cwd: Option<String>,
    pub cols: u16,
    pub rows: u16,
    pub epoch: u64,
    pub created_at: i64,
    pub last_activity_at: i64,
    pub labels: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resume: Option<PersistedResume>,
}

impl Default for PersistedWindow {
    fn default() -> Self {
        Self {
            window_id: WindowId::new(),
            title: String::new(),
            cwd: None,
            cols: 80,
            rows: 24,
            epoch: 1,
            created_at: 0,
            last_activity_at: 0,
            labels: BTreeMap::new(),
            resume: None,
        }
    }
}

/// Lightweight per-window persistence metadata owned by `WindowHandle` and updated synchronously
/// by `WindowActor` so `SessionStore` snapshots never block on actor queues.
#[derive(Debug, Clone)]
pub struct WindowPersistMeta {
    pub epoch: u64,
    pub live_resume: Option<PersistedResume>,
    pub grace_resume: Option<(PersistedResume, Instant)>,
}

impl WindowPersistMeta {
    pub fn new(epoch: u64) -> Self {
        Self {
            epoch: epoch.max(1),
            live_resume: None,
            grace_resume: None,
        }
    }

    pub fn effective_resume(&self, now: Instant) -> Option<PersistedResume> {
        if let Some(ref live) = self.live_resume {
            return Some(live.clone());
        }
        self.grace_resume
            .as_ref()
            .and_then(|(r, deadline)| (now < *deadline).then(|| r.clone()))
    }
}

/// Computes the next monotonic `epoch` for a cold-restored window so reconnecting clients always
/// fetch a fresh `TerminalSnapshot` instead of attempting stale ring-buffer fast-resume.
pub fn next_cold_restore_epoch(prev_epoch: u64) -> u64 {
    if prev_epoch == u64::MAX {
        2
    } else {
        prev_epoch.max(1) + 1
    }
}

/// Default path for persisted session state inside `config_dir`.
pub fn default_sessions_path(config_dir: &Path) -> PathBuf {
    config_dir.join("sessions.json")
}

/// Removes `sessions.json` cleanly, ignoring `NotFound`.
pub fn remove_session_file(path: &Path) -> Result<()> {
    match std::fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e.into()),
    }
}

/// Evaluates and advances the crash-loop breaker state before executing cold restore.
/// Returns `(next_rapid_count, allow_osc7577_exec)`.
pub fn evaluate_crash_loop(
    prev_count: u32,
    prev_started_at: Option<i64>,
    now_unix: i64,
    has_windows: bool,
    config_allows_osc7577: bool,
) -> (u32, Option<i64>, bool) {
    if !has_windows {
        return (0, None, config_allows_osc7577);
    }
    let next_count = match prev_started_at {
        Some(last)
            if last <= now_unix && now_unix.saturating_sub(last) <= CRASH_LOOP_WINDOW_SECS =>
        {
            prev_count.saturating_add(1)
        }
        _ => 1,
    };
    let allow_exec = config_allows_osc7577 && next_count < CRASH_LOOP_THRESHOLD;
    (next_count, Some(now_unix), allow_exec)
}

/// Sanitizes user labels loaded from disk, stripping daemon-managed runtime labels and enforcing
/// protocol size/count bounds.
pub fn sanitize_persisted_labels(labels: BTreeMap<String, String>) -> BTreeMap<String, String> {
    let mut out = BTreeMap::new();
    for (k, v) in labels {
        if out.len() >= MAX_NODE_LABELS {
            break;
        }
        if k.is_empty()
            || k.len() > MAX_LABEL_KEY_BYTES
            || v.len() > MAX_LABEL_VALUE_BYTES
            || is_runtime_label(&k)
            || k.bytes().any(|b| b < 0x20 || b == 0x7f)
            || v.bytes().any(|b| b == 0)
        {
            continue;
        }
        out.insert(k, v);
    }
    out
}

fn is_valid_window_id(id: &str) -> bool {
    !id.is_empty() && id.len() <= MAX_WINDOW_ID_BYTES && id.bytes().all(|b| b >= 0x20 && b != 0x7f)
}

/// Coordinates debounced background saves, shutdown freeze/flush, and crash-loop metadata
/// preservation for `<config_dir>/sessions.json`.
pub struct SessionStore {
    path: PathBuf,
    frozen: AtomicBool,
    armed: AtomicBool,
    dirty_notify: Notify,
    write_lock: AsyncMutex<()>,
    crash_loop_state: SyncMutex<(u32, Option<i64>)>,
}

impl SessionStore {
    pub fn new(path: PathBuf) -> Arc<Self> {
        Arc::new(Self {
            path,
            frozen: AtomicBool::new(false),
            armed: AtomicBool::new(false),
            dirty_notify: Notify::new(),
            write_lock: AsyncMutex::new(()),
            crash_loop_state: SyncMutex::new((0, None)),
        })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn is_frozen(&self) -> bool {
        self.frozen.load(Ordering::Acquire)
    }

    /// Marks persisted session state dirty so the debouncer flushes it.
    /// No-op when not yet armed (during initial cold restore) or already frozen (during shutdown).
    pub fn mark_dirty(&self) {
        if self.armed.load(Ordering::Acquire) && !self.frozen.load(Ordering::Acquire) {
            self.dirty_notify.notify_one();
        }
    }

    /// Synchronously freezes future debounced writes (used by legacy sync `RunningDaemon::shutdown`).
    pub fn freeze_sync(&self) {
        self.frozen.store(true, Ordering::Release);
    }

    pub fn set_crash_loop_state(&self, count: u32, last_restore_started_at: Option<i64>) {
        *self.crash_loop_state.lock() = (count, last_restore_started_at);
    }

    /// Resets the rapid-restart counter once the daemon has stayed healthy past the window.
    pub fn reset_crash_loop_counter(&self) {
        let mut guard = self.crash_loop_state.lock();
        if guard.0 > 0 {
            guard.0 = 0;
            drop(guard);
            self.mark_dirty();
        }
    }

    pub fn build_state(&self, windows: Vec<PersistedWindow>) -> PersistedSessionState {
        self.build_state_with_agents(windows, Vec::new())
    }

    pub fn build_state_with_agents(
        &self,
        windows: Vec<PersistedWindow>,
        agent_sessions: Vec<PersistedAgentSession>,
    ) -> PersistedSessionState {
        let (consecutive_rapid_restores, last_restore_started_at) = *self.crash_loop_state.lock();
        PersistedSessionState {
            schema_version: SESSION_SCHEMA_VERSION,
            saved_at: Utc::now().timestamp(),
            consecutive_rapid_restores,
            last_restore_started_at,
            windows,
            agent_sessions,
        }
    }

    /// Loads and validates `sessions.json` defensively (`O_NOFOLLOW`, regular file, `<= 4 MiB`,
    /// known schema version, sanitized labels/window IDs/resume records).
    pub fn load(path: &Path) -> Result<Option<PersistedSessionState>> {
        let mut opts = std::fs::OpenOptions::new();
        opts.read(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.custom_flags(libc::O_NOFOLLOW);
        }
        let file = match opts.open(path) {
            Ok(f) => f,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(e.into()),
        };

        let meta = file.metadata()?;
        if !meta.is_file() {
            return Err(anyhow!(
                "persisted session path '{}' is not a regular file",
                path.display()
            ));
        }
        if meta.len() > MAX_SESSION_FILE_BYTES {
            return Err(anyhow!(
                "persisted session file '{}' exceeds {} bytes",
                path.display(),
                MAX_SESSION_FILE_BYTES
            ));
        }

        let mut buf =
            Vec::with_capacity((meta.len() as usize).min(MAX_SESSION_FILE_BYTES as usize));
        file.take(MAX_SESSION_FILE_BYTES + 1)
            .read_to_end(&mut buf)?;
        if buf.len() as u64 > MAX_SESSION_FILE_BYTES {
            return Err(anyhow!(
                "persisted session file '{}' grew beyond {} bytes",
                path.display(),
                MAX_SESSION_FILE_BYTES
            ));
        }
        if buf.is_empty() {
            return Ok(None);
        }

        let raw: PersistedSessionState = serde_json::from_slice(&buf)?;
        if raw.schema_version > SESSION_SCHEMA_VERSION {
            return Err(anyhow!(
                "unsupported session schema_version {} (supported <= {})",
                raw.schema_version,
                SESSION_SCHEMA_VERSION
            ));
        }

        let mut seen_ids: HashSet<String> = HashSet::new();
        let mut windows = Vec::with_capacity(raw.windows.len().min(MAX_WINDOWS));
        for mut w in raw.windows.into_iter().take(MAX_WINDOWS) {
            if !is_valid_window_id(&w.window_id.0) || !seen_ids.insert(w.window_id.0.clone()) {
                w.window_id = WindowId::new();
                seen_ids.insert(w.window_id.0.clone());
            }
            let raw_cols = if w.cols == 0 { 80 } else { w.cols };
            let raw_rows = if w.rows == 0 { 24 } else { w.rows };
            let (cols, rows) = clamp_terminal_size(raw_cols, raw_rows);
            w.cols = cols;
            w.rows = rows;
            w.epoch = w.epoch.max(1);
            w.labels = sanitize_persisted_labels(w.labels);
            if let Some(ref cwd) = w.cwd
                && !validate_cwd(cwd)
            {
                w.cwd = None;
            }
            if let Some(ref res) = w.resume
                && !res.is_valid()
            {
                warn!(
                    window_id = %w.window_id,
                    "ignoring invalid persisted OSC 7577 resume record"
                );
                w.resume = None;
            }
            windows.push(w);
        }

        let mut seen_agent_ids: HashSet<String> = HashSet::new();
        let mut agent_sessions =
            Vec::with_capacity(raw.agent_sessions.len().min(MAX_AGENT_SESSIONS));
        for mut a in raw.agent_sessions.into_iter().take(MAX_AGENT_SESSIONS) {
            if !is_valid_window_id(&a.session_id.0)
                || !seen_agent_ids.insert(a.session_id.0.clone())
            {
                a.session_id = AgentSessionId::new();
                seen_agent_ids.insert(a.session_id.0.clone());
            }
            a.epoch = a.epoch.max(1);
            a.labels = sanitize_persisted_labels(a.labels);
            if !validate_cwd(&a.cwd) {
                a.cwd = dirs::home_dir()
                    .map(|p| p.to_string_lossy().to_string())
                    .unwrap_or_else(|| "/tmp".into());
            }
            agent_sessions.push(a);
        }

        Ok(Some(PersistedSessionState {
            schema_version: SESSION_SCHEMA_VERSION,
            saved_at: raw.saved_at,
            consecutive_rapid_restores: raw.consecutive_rapid_restores,
            last_restore_started_at: raw.last_restore_started_at,
            windows,
            agent_sessions,
        }))
    }

    /// Writes `state` atomically to `self.path` (`0o700` dir, `0o600` + `O_NOFOLLOW` + `sync_all` + `rename`).
    pub fn write_state_blocking(path: &Path, state: &PersistedSessionState) -> Result<()> {
        if let Some(p) = path.parent()
            && !p.as_os_str().is_empty()
        {
            std::fs::create_dir_all(p)?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o700));
            }
        }

        let payload = serde_json::to_vec_pretty(state)?;
        let tmp_name = format!(
            ".{}.tmp.{}",
            path.file_name()
                .map(|s| s.to_string_lossy().to_string())
                .unwrap_or_else(|| "sessions.json".into()),
            ulid::Ulid::new()
        );
        let tmp_path = path.with_file_name(tmp_name);

        let mut opts = std::fs::OpenOptions::new();
        opts.create_new(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
        }

        let write_res = (|| -> Result<()> {
            let mut f = opts.open(&tmp_path)?;
            f.write_all(&payload)?;
            f.sync_all()?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = f.set_permissions(std::fs::Permissions::from_mode(0o600));
            }
            std::fs::rename(&tmp_path, path)?;
            Ok(())
        })();

        if write_res.is_err() {
            let _ = std::fs::remove_file(&tmp_path);
        }
        write_res
    }

    /// Persists an explicit state snapshot immediately under `write_lock` (used pre-restore to
    /// record the crash-loop counter before spawning windows).
    pub async fn write_state_locked(&self, state: PersistedSessionState) -> Result<()> {
        let _guard = self.write_lock.lock().await;
        if self.frozen.load(Ordering::Acquire) {
            return Ok(());
        }
        let path = self.path.clone();
        tokio::task::spawn_blocking(move || Self::write_state_blocking(&path, &state)).await??;
        Ok(())
    }

    /// Arms the store and spawns the background 1s debouncer task.
    /// MUST be called only AFTER initial cold restore finishes so partial restore state can never
    /// overwrite `sessions.json`.
    pub fn arm_and_spawn_debouncer<F, Fut>(
        self: &Arc<Self>,
        cancel: CancellationToken,
        snapshot_fn: F,
    ) -> tokio::task::JoinHandle<()>
    where
        F: Fn() -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Vec<PersistedWindow>> + Send + 'static,
    {
        self.arm_and_spawn_debouncer_full(cancel, move || {
            let fut = snapshot_fn();
            async move { (fut.await, Vec::new()) }
        })
    }

    pub fn arm_and_spawn_debouncer_full<F, Fut>(
        self: &Arc<Self>,
        cancel: CancellationToken,
        snapshot_fn: F,
    ) -> tokio::task::JoinHandle<()>
    where
        F: Fn() -> Fut + Send + Sync + 'static,
        Fut: Future<Output = (Vec<PersistedWindow>, Vec<PersistedAgentSession>)> + Send + 'static,
    {
        self.armed.store(true, Ordering::Release);
        let store = Arc::clone(self);
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = cancel.cancelled() => break,
                    _ = store.dirty_notify.notified() => {}
                }
                // Coalesce bursts of changes over SESSION_DEBOUNCE_DURATION.
                tokio::select! {
                    _ = cancel.cancelled() => break,
                    _ = tokio::time::sleep(SESSION_DEBOUNCE_DURATION) => {}
                }
                let _guard = store.write_lock.lock().await;
                if store.frozen.load(Ordering::Acquire) || cancel.is_cancelled() {
                    break;
                }
                let (windows, agent_sessions) = snapshot_fn().await;
                let state = store.build_state_with_agents(windows, agent_sessions);
                let path = store.path.clone();
                if let Err(e) =
                    tokio::task::spawn_blocking(move || Self::write_state_blocking(&path, &state))
                        .await
                        .unwrap_or_else(|e| Err(anyhow!("session persist panicked: {e}")))
                {
                    warn!(
                        "failed persisting sessions to '{}': {e}",
                        store.path.display()
                    );
                }
            }
        })
    }

    /// Atomically freezes further background writes, drains any in-flight write, snapshots live
    /// windows, and writes the final `sessions.json` to disk.
    pub async fn flush_and_freeze<Fut>(&self, snapshot_fut: Fut) -> Result<()>
    where
        Fut: Future<Output = Vec<PersistedWindow>>,
    {
        self.flush_and_freeze_full(async move { (snapshot_fut.await, Vec::new()) })
            .await
    }

    pub async fn flush_and_freeze_full<Fut>(&self, snapshot_fut: Fut) -> Result<()>
    where
        Fut: Future<Output = (Vec<PersistedWindow>, Vec<PersistedAgentSession>)>,
    {
        self.frozen.store(true, Ordering::Release);
        let _guard = self.write_lock.lock().await;
        let (windows, agent_sessions) = snapshot_fut.await;
        let state = self.build_state_with_agents(windows, agent_sessions);
        let path = self.path.clone();
        tokio::task::spawn_blocking(move || Self::write_state_blocking(&path, &state)).await??;
        Ok(())
    }

    /// Atomically freezes further background writes, drains any in-flight write, and deletes
    /// `sessions.json` (clearing both windows and crash-loop counters).
    pub async fn clear_and_freeze(&self) -> Result<()> {
        self.frozen.store(true, Ordering::Release);
        let _guard = self.write_lock.lock().await;
        *self.crash_loop_state.lock() = (0, None);
        let path = self.path.clone();
        tokio::task::spawn_blocking(move || remove_session_file(&path)).await??;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn persisted_window_default_has_sane_dimensions_and_epoch() {
        let w = PersistedWindow::default();
        assert_eq!(w.cols, 80);
        assert_eq!(w.rows, 24);
        assert_eq!(w.epoch, 1);
        assert_eq!(next_cold_restore_epoch(1), 2);
        assert_eq!(next_cold_restore_epoch(u64::MAX), 2);
    }

    #[test]
    fn crash_loop_breaker_ignores_empty_and_backward_clock_and_trips_at_threshold() {
        assert_eq!(
            evaluate_crash_loop(2, Some(100), 105, false, true),
            (0, None, true)
        );
        assert_eq!(
            evaluate_crash_loop(2, Some(200), 100, true, true),
            (1, Some(100), true)
        );
        assert_eq!(
            evaluate_crash_loop(1, Some(100), 110, true, true),
            (2, Some(110), true)
        );
        assert_eq!(
            evaluate_crash_loop(2, Some(110), 120, true, true),
            (3, Some(120), false)
        );
        assert_eq!(
            evaluate_crash_loop(2, Some(100), 131, true, true),
            (1, Some(131), true)
        );
    }

    #[test]
    fn atomic_write_and_hardened_load_sanitize_corrupt_fields() {
        let dir = std::env::temp_dir().join(format!("nt-sstore-{}", ulid::Ulid::new()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("sessions.json");

        let mut labels = BTreeMap::new();
        labels.insert("nyaterminal.group".into(), "dev".into());
        labels.insert("nyaterminal.git_branch".into(), "main".into()); // runtime -> stripped

        let state = PersistedSessionState {
            schema_version: SESSION_SCHEMA_VERSION,
            saved_at: 1_750_000_000,
            consecutive_rapid_restores: 1,
            last_restore_started_at: Some(1_749_999_990),
            windows: vec![
                PersistedWindow {
                    window_id: WindowId("W1".into()),
                    title: "proj".into(),
                    cwd: Some("/tmp".into()),
                    cols: 0,
                    rows: 0,
                    epoch: 3,
                    created_at: 100,
                    last_activity_at: 200,
                    labels: labels.clone(),
                    resume: Some(PersistedResume {
                        argv: vec!["claude".into(), "--resume".into(), "abc".into()],
                        cwd: Some("/tmp".into()),
                        reported_at: 200,
                    }),
                },
                PersistedWindow {
                    window_id: WindowId("W1".into()), // duplicate ID -> regenerated
                    title: "bad".into(),
                    cwd: Some("relative/path".into()), // relative -> cleared
                    cols: 120,
                    rows: 40,
                    epoch: 1,
                    created_at: 101,
                    last_activity_at: 201,
                    labels,
                    resume: Some(PersistedResume {
                        argv: vec!["".into()], // empty argv[0] -> cleared
                        cwd: None,
                        reported_at: 201,
                    }),
                },
            ],
            agent_sessions: Vec::new(),
        };

        SessionStore::write_state_blocking(&path, &state).unwrap();
        let loaded = SessionStore::load(&path).unwrap().unwrap();
        assert_eq!(loaded.windows.len(), 2);
        assert_eq!(loaded.windows[0].window_id.0, "W1");
        assert_eq!(loaded.windows[0].cols, 80);
        assert_eq!(loaded.windows[0].rows, 24);
        assert_eq!(
            loaded.windows[0]
                .labels
                .get("nyaterminal.group")
                .map(String::as_str),
            Some("dev")
        );
        assert!(
            !loaded.windows[0]
                .labels
                .contains_key("nyaterminal.git_branch")
        );
        assert!(loaded.windows[0].resume.is_some());

        assert_ne!(loaded.windows[1].window_id.0, "W1");
        assert!(loaded.windows[1].cwd.is_none());
        assert!(loaded.windows[1].resume.is_none());

        // Reject future schema version
        let bad_ver = serde_json::json!({ "schema_version": 99, "windows": [] });
        std::fs::write(&path, serde_json::to_vec(&bad_ver).unwrap()).unwrap();
        assert!(SessionStore::load(&path).is_err());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn load_rejects_symlink() {
        let dir = std::env::temp_dir().join(format!("nt-sstore-sym-{}", ulid::Ulid::new()));
        std::fs::create_dir_all(&dir).unwrap();
        let real = dir.join("real.json");
        let link = dir.join("sessions.json");
        std::fs::write(&real, br#"{"schema_version":1,"windows":[]}"#).unwrap();
        std::os::unix::fs::symlink(&real, &link).unwrap();
        assert!(SessionStore::load(&link).is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }
}

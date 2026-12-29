//! Zero-downtime hot upgrade handoff (`execve` in-place preserving live PTY master FDs & child PIDs),
//! versioned CBOR handoff serialization, pre-flight validation,
//! atomic binary replacement with `.prev` backup, managed-version trampoline, and startup rollback.

use crate::resume::HandoffResumeState;
use anyhow::{Result, anyhow};
use nyaterminal_proto::{AgentInfo, AgentStatus, BlockedKind, NodeId, WindowId};
pub use nyaterminal_proto::{
    SemVer, compare_semver, normalize_version_str, parse_semver, policy_allows_upgrade,
};
use parking_lot::Mutex;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::ffi::{CString, OsString};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::OnceLock;
use std::time::Duration;

pub const HANDOFF_MAGIC: &[u8; 4] = b"NYAH";
pub const HANDOFF_FORMAT_VERSION: u16 = 1;

/// Environment variables passed cleanly across `execve` without mutating multi-threaded process env.
pub const ENV_ROLLBACK_BINARY: &str = "NYATERMINAL_ROLLBACK_BINARY";
pub const ENV_ROLLBACK_RESTORE_DEST: &str = "NYATERMINAL_ROLLBACK_RESTORE_DEST";
pub const ENV_NO_TRAMPOLINE: &str = "NYATERMINAL_NO_TRAMPOLINE";
pub const ENV_ROLLED_BACK_FROM: &str = "NYATERMINAL_ROLLED_BACK_FROM";
pub const ENV_ROLLED_BACK_REASON: &str = "NYATERMINAL_ROLLED_BACK_REASON";

/// Precise 3-state non-blocking `waitpid(pid, WNOHANG)` result.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReapOutcome {
    Running,
    Exited(i32),
    NoChild,
}

fn orphan_pid_set() -> &'static Mutex<HashSet<u32>> {
    static ORPHANS: OnceLock<Mutex<HashSet<u32>>> = OnceLock::new();
    ORPHANS.get_or_init(|| Mutex::new(HashSet::new()))
}

/// Registers a closed-window child PID so targeted `waitpid(pid, WNOHANG)` reaps it without ever
/// calling global `waitpid(-1)` (which would race with `tokio::process::Command` children!).
pub fn register_orphan_pid(pid: u32) {
    if pid > 0 {
        orphan_pid_set().lock().insert(pid);
    }
}

/// Reaps ONLY specifically tracked orphan window PIDs via targeted `waitpid(pid, WNOHANG)`.
pub fn reap_orphan_pids() {
    let mut set = orphan_pid_set().lock();
    set.retain(|&pid| matches!(try_reap_child_status(pid), ReapOutcome::Running));
}

mod serde_cbor_bytes {
    use serde::de::{self, SeqAccess, Visitor};
    use serde::{Deserializer, Serializer};
    use std::fmt;

    pub fn serialize<S: Serializer>(bytes: &[u8], serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_bytes(bytes)
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Vec<u8>, D::Error> {
        struct BytesVisitor;
        impl<'de> Visitor<'de> for BytesVisitor {
            type Value = Vec<u8>;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("byte string or sequence of u8")
            }

            fn visit_bytes<E: de::Error>(self, v: &[u8]) -> Result<Self::Value, E> {
                Ok(v.to_vec())
            }

            fn visit_byte_buf<E: de::Error>(self, v: Vec<u8>) -> Result<Self::Value, E> {
                Ok(v)
            }

            fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Self::Value, A::Error> {
                let mut out = Vec::with_capacity(seq.size_hint().unwrap_or(0));
                while let Some(b) = seq.next_element::<u8>()? {
                    out.push(b);
                }
                Ok(out)
            }
        }
        deserializer.deserialize_any(BytesVisitor)
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
struct HandoffAgentDto {
    status: AgentStatus,
    agent_name: Option<String>,
    summary: Option<String>,
    updated_at: i64,
    unread: bool,
    blocked_kind: Option<BlockedKind>,
    progress: Option<u8>,
}

mod serde_agent_handoff {
    use super::*;

    pub fn serialize<S: Serializer>(agent: &AgentInfo, serializer: S) -> Result<S::Ok, S::Error> {
        let dto = HandoffAgentDto {
            status: agent.status,
            agent_name: agent.agent_name.clone(),
            summary: agent.summary.clone(),
            updated_at: agent.updated_at,
            unread: agent.unread,
            blocked_kind: agent.blocked_kind,
            progress: agent.progress,
        };
        dto.serialize(serializer)
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<AgentInfo, D::Error> {
        let dto = HandoffAgentDto::deserialize(deserializer)?;
        Ok(AgentInfo {
            status: dto.status,
            agent_name: dto.agent_name,
            summary: dto.summary,
            updated_at: dto.updated_at,
            unread: dto.unread,
            blocked_kind: dto.blocked_kind,
            progress: dto.progress,
        })
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct HandoffProgramStatusRecord {
    pub id: String,
    pub state: String,
    pub kind: Option<BlockedKind>,
    pub progress: Option<u8>,
    pub app: Option<String>,
    pub title: Option<String>,
    pub msg: Option<String>,
    pub seq: u64,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct HandoffAgentState {
    pub title: Option<String>,
    pub records: Vec<HandoffProgramStatusRecord>,
    pub saw_non_shell_with_records: bool,
    pub awaiting_user_input_for_l2_resume: bool,
    pub exited_records_pending_cleanup: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
pub struct HandoffWindow {
    pub window_id: WindowId,
    pub pty_fd: RawFd,
    pub child_pid: Option<u32>,
    pub cols: u16,
    pub rows: u16,
    pub epoch: u64,
    pub seq: u64,
    pub resize_gen: u64,
    pub title: String,
    pub cwd: Option<String>,
    pub foreground_process: Option<String>,
    pub active_controller: Option<NodeId>,
    #[serde(with = "serde_agent_handoff")]
    pub agent: AgentInfo,
    pub agent_handoff: Option<HandoffAgentState>,
    pub created_at: i64,
    pub last_activity_at: i64,
    pub labels: BTreeMap<String, String>,
    #[serde(with = "serde_cbor_bytes")]
    pub snapshot_vt: Vec<u8>,
    pub ring_start_seq: u64,
    #[serde(with = "serde_cbor_bytes")]
    pub ring_bytes: Vec<u8>,
    /// Per-window OSC 7577 secret token preserved across hot upgrade (`None` for pre-v0.4.1 windows).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub osc7577_token: Option<String>,
    /// Active OSC 7577 `ResumeTracker` state preserved across hot upgrade.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resume_handoff: Option<HandoffResumeState>,
    /// Whether DEC private mode 2048 (in-band window resize notifications) is active.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub in_band_resize: bool,
}

impl Default for HandoffWindow {
    fn default() -> Self {
        Self {
            window_id: WindowId::new(),
            pty_fd: -1,
            child_pid: None,
            cols: 80,
            rows: 24,
            epoch: 1,
            seq: 0,
            resize_gen: 0,
            title: String::new(),
            cwd: None,
            foreground_process: None,
            active_controller: None,
            agent: AgentInfo::default(),
            agent_handoff: None,
            created_at: 0,
            last_activity_at: 0,
            labels: BTreeMap::new(),
            snapshot_vt: Vec::new(),
            ring_start_seq: 0,
            ring_bytes: Vec::new(),
            osc7577_token: None,
            resume_handoff: None,
            in_band_resize: false,
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct UpgradeHandoffState {
    pub generation: u64,
    pub listen_addr: String,
    pub socket_path: String,
    pub relay_url: Option<String>,
    pub insecure_skip_tls_verify: bool,
    pub windows: Vec<HandoffWindow>,
}

impl UpgradeHandoffState {
    pub fn encode_versioned(&self) -> Result<Vec<u8>> {
        let mut out = Vec::with_capacity(4096);
        out.extend_from_slice(HANDOFF_MAGIC);
        out.extend_from_slice(&HANDOFF_FORMAT_VERSION.to_be_bytes());
        ciborium::into_writer(self, &mut out)
            .map_err(|e| anyhow!("cbor encode handoff state failed: {e}"))?;
        Ok(out)
    }

    pub fn decode(bytes: &[u8]) -> Result<Self> {
        if bytes.len() < 6 || &bytes[..4] != HANDOFF_MAGIC {
            return Err(anyhow!(
                "invalid handoff state header (expected NYAH CBOR format)"
            ));
        }
        let ver = u16::from_be_bytes([bytes[4], bytes[5]]);
        if ver != HANDOFF_FORMAT_VERSION {
            return Err(anyhow!(
                "unsupported handoff state format version {ver} (supported: {HANDOFF_FORMAT_VERSION})"
            ));
        }
        let state: Self = ciborium::from_reader(&bytes[6..])
            .map_err(|e| anyhow!("cbor decode handoff state v{ver} failed: {e}"))?;
        Ok(state)
    }

    /// Atomically writes the handoff state to `path` with mode `0600` (`O_EXCL|O_NOFOLLOW` + sync + rename).
    pub fn write_to_file(&self, path: &Path) -> Result<()> {
        if let Some(p) = path.parent() {
            std::fs::create_dir_all(p)?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ = std::fs::set_permissions(p, std::fs::Permissions::from_mode(0o700));
            }
        }
        let bytes = self.encode_versioned()?;
        let tmp_name = format!(
            ".{}.tmp.{}",
            path.file_name()
                .map(|s| s.to_string_lossy().to_string())
                .unwrap_or_else(|| "upgrade-state".into()),
            ulid::Ulid::new()
        );
        let tmp_path = path.with_file_name(tmp_name);

        #[cfg(unix)]
        {
            use std::io::Write;
            use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
            let mut f = std::fs::OpenOptions::new()
                .create_new(true)
                .write(true)
                .mode(0o600)
                .custom_flags(libc::O_NOFOLLOW)
                .open(&tmp_path)?;
            f.write_all(&bytes)?;
            f.sync_all()?;
            let _ = f.set_permissions(std::fs::Permissions::from_mode(0o600));
        }
        #[cfg(not(unix))]
        {
            std::fs::write(&tmp_path, bytes)?;
        }
        std::fs::rename(&tmp_path, path)?;
        Ok(())
    }

    pub fn load(path: &Path) -> Result<Self> {
        let bytes = std::fs::read(path)?;
        Self::decode(&bytes)
    }

    pub fn load_and_remove(path: &Path) -> Result<Self> {
        let state = Self::load(path)?;
        let _ = std::fs::remove_file(path);
        Ok(state)
    }
}

pub fn resolve_stable_exe_path() -> Result<PathBuf> {
    let cur = std::env::current_exe()?;
    Ok(strip_deleted_suffix(&cur))
}

pub fn strip_deleted_suffix(path: &Path) -> PathBuf {
    let raw = path.as_os_str().as_encoded_bytes();
    const SUFFIX: &[u8] = b" (deleted)";
    if let Some(stripped) = raw.strip_suffix(SUFFIX) {
        // SAFETY: `raw` is valid platform OsStr bytes and `SUFFIX` is pure ASCII.
        let os_str = unsafe { std::ffi::OsStr::from_encoded_bytes_unchecked(stripped) };
        return PathBuf::from(os_str);
    }
    path.to_path_buf()
}

pub fn managed_versions_dir(config_dir: &Path) -> PathBuf {
    config_dir.join("versions")
}

pub fn managed_current_link(config_dir: &Path) -> PathBuf {
    managed_versions_dir(config_dir).join("current")
}

pub fn is_dir_writable(dir: &Path) -> bool {
    if !dir.is_dir() {
        return false;
    }
    let probe = dir.join(format!(
        ".nyaterminal-write-probe-{}-{}",
        std::process::id(),
        ulid::Ulid::new()
    ));
    match std::fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .open(&probe)
    {
        Ok(_) => {
            let _ = std::fs::remove_file(&probe);
            true
        }
        Err(_) => false,
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SelfCheckReport {
    pub name: String,
    pub version: String,
    pub protocol_version: u16,
    pub os: String,
    pub arch: String,
}

#[derive(Debug, Clone)]
pub struct CandidateBinaryInfo {
    pub version: String,
    pub protocol_version: u16,
}

pub async fn verify_candidate_binary(
    binary_path: &Path,
    expected_version: Option<&str>,
) -> Result<CandidateBinaryInfo> {
    validate_exec_binary(binary_path)?;

    let check_out = tokio::time::timeout(
        Duration::from_secs(5),
        tokio::process::Command::new(binary_path)
            .arg("self-check")
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .output(),
    )
    .await
    .map_err(|_| {
        anyhow!(
            "pre-flight self-check timed out for '{}'",
            binary_path.display()
        )
    })??;

    if !check_out.status.success() {
        let stderr = String::from_utf8_lossy(&check_out.stderr);
        return Err(anyhow!(
            "candidate binary '{}' failed self-check ({}): {}",
            binary_path.display(),
            check_out.status,
            stderr.trim()
        ));
    }

    let stdout = String::from_utf8_lossy(&check_out.stdout);
    let report: SelfCheckReport = serde_json::from_str(stdout.trim()).map_err(|e| {
        anyhow!(
            "candidate binary '{}' returned invalid self-check JSON: {e}",
            binary_path.display()
        )
    })?;
    if report.name != "nyaterminald" {
        return Err(anyhow!(
            "unexpected candidate binary name '{}' (expected 'nyaterminald')",
            report.name
        ));
    }
    let info = CandidateBinaryInfo {
        version: normalize_version_str(&report.version),
        protocol_version: report.protocol_version,
    };

    if let Some(exp) = expected_version {
        let exp_norm = normalize_version_str(exp);
        if !exp_norm.is_empty() && exp_norm != "latest" && info.version != exp_norm {
            return Err(anyhow!(
                "candidate binary version mismatch: expected v{exp_norm}, got v{}",
                info.version
            ));
        }
    }

    Ok(info)
}

#[derive(Debug, Clone)]
pub struct InstalledBinaryPlan {
    pub target_bin: PathBuf,
    pub rollback_bin: Option<PathBuf>,
    pub restore_dest_on_rollback: Option<PathBuf>,
    pub used_managed_dir: bool,
}

pub fn install_verified_binary(
    staged_bin: &Path,
    current_exe: &Path,
    config_dir: &Path,
    version_label: &str,
) -> Result<InstalledBinaryPlan> {
    let exe_parent = current_exe.parent().unwrap_or_else(|| Path::new("."));
    if is_dir_writable(exe_parent) {
        let prev_path = exe_parent.join(".nyaterminald.prev");
        let rollback_bin = if current_exe.is_file() {
            let tmp_prev = exe_parent.join(format!(".nyaterminald.prev.tmp.{}", ulid::Ulid::new()));
            if copy_executable_sync(current_exe, &tmp_prev).is_ok()
                && std::fs::rename(&tmp_prev, &prev_path).is_ok()
            {
                Some(prev_path)
            } else {
                let _ = std::fs::remove_file(&tmp_prev);
                None
            }
        } else {
            None
        };

        let tmp_new = exe_parent.join(format!(".nyaterminald.new.{}", ulid::Ulid::new()));
        copy_executable_sync(staged_bin, &tmp_new)?;
        std::fs::rename(&tmp_new, current_exe).map_err(|e| {
            let _ = std::fs::remove_file(&tmp_new);
            anyhow!(
                "failed to atomically replace '{}': {e}",
                current_exe.display()
            )
        })?;

        return Ok(InstalledBinaryPlan {
            target_bin: current_exe.to_path_buf(),
            rollback_bin,
            restore_dest_on_rollback: Some(current_exe.to_path_buf()),
            used_managed_dir: false,
        });
    }

    let versions_dir = managed_versions_dir(config_dir);
    std::fs::create_dir_all(&versions_dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&versions_dir, std::fs::Permissions::from_mode(0o700));
    }

    let safe_ver: String = version_label
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') {
                c
            } else {
                '_'
            }
        })
        .collect();
    let slot_dir = versions_dir.join(format!(
        "v{}-{}",
        safe_ver.trim_start_matches('v'),
        ulid::Ulid::new()
    ));
    std::fs::create_dir_all(&slot_dir)?;
    let target_bin = slot_dir.join("nyaterminald");
    copy_executable_sync(staged_bin, &target_bin)?;

    let current_link = managed_current_link(config_dir);
    let prev_target = std::fs::read_link(&current_link)
        .ok()
        .filter(|p| p.is_file())
        .or_else(|| current_exe.is_file().then(|| current_exe.to_path_buf()));

    atomic_replace_symlink(&target_bin, &current_link)?;
    prune_old_managed_versions(&versions_dir, &target_bin, prev_target.as_deref());

    Ok(InstalledBinaryPlan {
        target_bin,
        rollback_bin: prev_target,
        restore_dest_on_rollback: Some(current_link),
        used_managed_dir: true,
    })
}

fn copy_executable_sync(src: &Path, dst: &Path) -> Result<()> {
    let mut reader = std::fs::File::open(src)?;
    #[cfg(unix)]
    let mut writer = {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let f = std::fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o755)
            .custom_flags(libc::O_NOFOLLOW)
            .open(dst)?;
        let _ = f.set_permissions(std::fs::Permissions::from_mode(0o755));
        f
    };
    #[cfg(not(unix))]
    let mut writer = std::fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .open(dst)?;

    std::io::copy(&mut reader, &mut writer)?;
    writer.sync_all()?;
    Ok(())
}

fn atomic_replace_symlink(target: &Path, link_path: &Path) -> Result<()> {
    #[cfg(unix)]
    {
        if let Some(parent) = link_path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let tmp_link = link_path.with_file_name(format!(".current.tmp.{}", ulid::Ulid::new()));
        let _ = std::fs::remove_file(&tmp_link);
        std::os::unix::fs::symlink(target, &tmp_link)?;
        std::fs::rename(&tmp_link, link_path).map_err(|e| {
            let _ = std::fs::remove_file(&tmp_link);
            anyhow!("failed to update symlink '{}': {e}", link_path.display())
        })?;
        Ok(())
    }
    #[cfg(not(unix))]
    {
        let _ = (target, link_path);
        Err(anyhow!("symlink replacement requires unix"))
    }
}

fn prune_old_managed_versions(versions_dir: &Path, keep_a: &Path, keep_b: Option<&Path>) {
    let Ok(rd) = std::fs::read_dir(versions_dir) else {
        return;
    };
    let keep_a_dir = keep_a.parent().map(Path::to_path_buf);
    let keep_b_dir = keep_b.and_then(|p| p.parent().map(Path::to_path_buf));
    let mut dirs: Vec<(std::time::SystemTime, PathBuf)> = Vec::new();
    for entry in rd.flatten() {
        let p = entry.path();
        if !p.is_dir() {
            continue;
        }
        if keep_a_dir.as_deref() == Some(p.as_path()) || keep_b_dir.as_deref() == Some(p.as_path())
        {
            continue;
        }
        let mtime = entry
            .metadata()
            .and_then(|m| m.modified())
            .unwrap_or(std::time::UNIX_EPOCH);
        dirs.push((mtime, p));
    }
    dirs.sort_by_key(|(t, _)| *t);
    while dirs.len() > 2 {
        let (_, old) = dirs.remove(0);
        let _ = std::fs::remove_dir_all(old);
    }
}

pub async fn resolve_active_managed_binary(
    config_dir: &Path,
    current_exe: &Path,
    current_version: &str,
) -> Option<PathBuf> {
    let link = managed_current_link(config_dir);
    let target = std::fs::canonicalize(&link).ok()?;
    let cur_canon =
        std::fs::canonicalize(current_exe).unwrap_or_else(|_| current_exe.to_path_buf());
    if target == cur_canon {
        return None;
    }

    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let meta = std::fs::metadata(&target).ok()?;
        if !meta.is_file() {
            return None;
        }
        let euid = unsafe { libc::geteuid() };
        if meta.uid() != euid || (meta.mode() & 0o022) != 0 {
            return None;
        }
    }

    let info = verify_candidate_binary(&target, None).await.ok()?;
    if compare_semver(&info.version, current_version) == Some(std::cmp::Ordering::Greater) {
        Some(target)
    } else {
        None
    }
}

pub fn clear_cloexec_for_windows(windows: &[HandoffWindow]) {
    for w in windows {
        if w.pty_fd >= 3 {
            let _ = set_cloexec(w.pty_fd, false);
        }
    }
}

/// Attempts an emergency in-place rollback `execve` back to `rollback_bin` after a failed startup
/// restore, passing `ENV_ROLLED_BACK_FROM` & `ENV_ROLLED_BACK_REASON` so the recovered daemon
/// notifies clients that the upgrade rolled back!
#[allow(clippy::too_many_arguments)]
pub fn try_rollback_exec(
    rollback_bin: &Path,
    restore_dest: Option<&Path>,
    config_dir: &Path,
    state_path: &Path,
    windows: Option<&[HandoffWindow]>,
    failed_version: &str,
    reason: &str,
) -> Result<()> {
    validate_exec_binary(rollback_bin)?;

    let mut exec_target = rollback_bin.to_path_buf();
    if let Some(dest) = restore_dest
        && let Ok(meta) = std::fs::symlink_metadata(dest)
    {
        if meta.file_type().is_symlink() {
            let _ = atomic_replace_symlink(rollback_bin, dest);
        } else if dest != rollback_bin
            && let Some(parent) = dest.parent()
            && is_dir_writable(parent)
        {
            let tmp = parent.join(format!(".nyaterminald.rollback.{}", ulid::Ulid::new()));
            if copy_executable_sync(rollback_bin, &tmp).is_ok()
                && std::fs::rename(&tmp, dest).is_ok()
            {
                exec_target = dest.to_path_buf();
            } else {
                let _ = std::fs::remove_file(&tmp);
            }
        }
    }

    if let Some(ws) = windows {
        clear_cloexec_for_windows(ws);
    }

    let args = vec![
        exec_target.to_string_lossy().to_string(),
        "--config-dir".into(),
        config_dir.to_string_lossy().to_string(),
        "serve".into(),
        "--restore-state".into(),
        state_path.to_string_lossy().to_string(),
    ];
    let reason_trimmed: String = reason.chars().take(512).collect();
    exec_replace_with_env(
        &exec_target,
        &args,
        &[
            (ENV_ROLLBACK_BINARY, None),
            (ENV_ROLLBACK_RESTORE_DEST, None),
            (ENV_NO_TRAMPOLINE, Some("1")),
            (ENV_ROLLED_BACK_FROM, Some(failed_version)),
            (ENV_ROLLED_BACK_REASON, Some(&reason_trimmed)),
        ],
    )
}

/// Atomically duplicates `raw_fd` with `FD_CLOEXEC` (`F_DUPFD_CLOEXEC >= 3`) and `O_NONBLOCK`.
pub fn dup_cloexec_nonblock(raw_fd: RawFd) -> Result<OwnedFd> {
    let duped = unsafe { libc::fcntl(raw_fd, libc::F_DUPFD_CLOEXEC, 3) };
    if duped < 0 {
        return Err(anyhow!(
            "fcntl(F_DUPFD_CLOEXEC, {raw_fd}) failed: {}",
            std::io::Error::last_os_error()
        ));
    }
    let owned = unsafe { OwnedFd::from_raw_fd(duped) };
    set_nonblock(owned.as_raw_fd(), true)?;
    Ok(owned)
}

pub fn validate_exec_binary(binary_path: &Path) -> Result<()> {
    let meta = std::fs::metadata(binary_path).map_err(|e| {
        anyhow!(
            "upgrade target '{}' unavailable: {e}",
            binary_path.display()
        )
    })?;
    if !meta.is_file() {
        return Err(anyhow!(
            "upgrade target '{}' is not a regular file",
            binary_path.display()
        ));
    }
    #[cfg(unix)]
    let c_path = {
        use std::os::unix::ffi::OsStrExt;
        CString::new(binary_path.as_os_str().as_bytes())?
    };
    #[cfg(not(unix))]
    let c_path = CString::new(binary_path.to_string_lossy().as_bytes())?;
    if unsafe { libc::access(c_path.as_ptr(), libc::X_OK) } != 0 {
        return Err(anyhow!(
            "upgrade target '{}' is not executable: {}",
            binary_path.display(),
            std::io::Error::last_os_error()
        ));
    }
    Ok(())
}

/// Acquires an exclusive non-blocking flock next to `socket_path` using `0o700` dir & `O_NOFOLLOW` `0o600` lock file.
pub fn acquire_socket_lock(socket_path: &Path) -> Result<std::fs::File> {
    if let Some(parent) = socket_path.parent() {
        std::fs::create_dir_all(parent)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700));
        }
    }
    let lock_path = socket_path.with_extension("lock");
    let mut opts = std::fs::OpenOptions::new();
    opts.create(true).read(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
    }
    let file = opts.open(&lock_path)?;
    let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    if rc != 0 {
        return Err(anyhow!(
            "another nyaterminald already holds socket lock '{}'",
            lock_path.display()
        ));
    }
    Ok(file)
}

/// Validates and deduplicates inherited PTY FDs BEFORE taking ownership (`OwnedFd`),
/// rejecting stdio FDs (`< 3`), invalid FDs, and duplicate FD numbers (preventing double-close UB).
pub fn adopt_inherited_pty_fds(windows: &[HandoffWindow]) -> Vec<Result<OwnedFd>> {
    let mut seen = HashSet::with_capacity(windows.len());
    let mut out = Vec::with_capacity(windows.len());
    for w in windows {
        let fd = w.pty_fd;
        if fd < 3 {
            out.push(Err(anyhow!("rejected invalid inherited PTY fd {fd} (< 3)")));
            continue;
        }
        if !seen.insert(fd) {
            out.push(Err(anyhow!("rejected duplicate inherited PTY fd {fd}")));
            continue;
        }
        out.push(adopt_inherited_pty_fd(fd));
    }
    out
}

/// Adopts a single validated inherited FD (`>= 3`) across `execve`, restoring `FD_CLOEXEC` and `O_NONBLOCK`.
pub fn adopt_inherited_pty_fd(raw_fd: RawFd) -> Result<OwnedFd> {
    if raw_fd < 3 {
        return Err(anyhow!("inherited PTY fd {raw_fd} must be >= 3"));
    }
    let flags = unsafe { libc::fcntl(raw_fd, libc::F_GETFD) };
    if flags < 0 {
        return Err(anyhow!(
            "inherited PTY fd {raw_fd} is invalid: {}",
            std::io::Error::last_os_error()
        ));
    }
    let owned = unsafe { OwnedFd::from_raw_fd(raw_fd) };
    set_cloexec(owned.as_raw_fd(), true)?;
    set_nonblock(owned.as_raw_fd(), true)?;
    Ok(owned)
}

/// Duplicates `raw_fd` onto an FD `>= 3` (`F_DUPFD`) with `FD_CLOEXEC` CLEARED so it survives `execve`.
pub fn dup_for_exec_handoff(raw_fd: RawFd) -> Result<RawFd> {
    let handoff = unsafe { libc::fcntl(raw_fd, libc::F_DUPFD, 3) };
    if handoff < 0 {
        return Err(anyhow!(
            "fcntl(F_DUPFD, 3) for exec handoff failed: {}",
            std::io::Error::last_os_error()
        ));
    }
    if let Err(e) = set_cloexec(handoff, false) {
        unsafe { libc::close(handoff) };
        return Err(e);
    }
    Ok(handoff)
}

pub fn set_cloexec(fd: RawFd, enable: bool) -> Result<()> {
    let val = if enable { libc::FD_CLOEXEC } else { 0 };
    if unsafe { libc::fcntl(fd, libc::F_SETFD, val) } < 0 {
        return Err(anyhow!(
            "fcntl(F_SETFD) failed: {}",
            std::io::Error::last_os_error()
        ));
    }
    Ok(())
}

pub fn set_nonblock(fd: RawFd, enable: bool) -> Result<()> {
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    if flags < 0 {
        return Err(anyhow!(
            "fcntl(F_GETFL) failed: {}",
            std::io::Error::last_os_error()
        ));
    }
    let new_flags = if enable {
        flags | libc::O_NONBLOCK
    } else {
        flags & !libc::O_NONBLOCK
    };
    if unsafe { libc::fcntl(fd, libc::F_SETFL, new_flags) } < 0 {
        return Err(anyhow!(
            "fcntl(F_SETFL) failed: {}",
            std::io::Error::last_os_error()
        ));
    }
    Ok(())
}

pub fn resize_pty_fd(fd: RawFd, cols: u16, rows: u16) -> std::io::Result<()> {
    let ws = libc::winsize {
        ws_row: rows,
        ws_col: cols,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    loop {
        if unsafe { libc::ioctl(fd, libc::TIOCSWINSZ, &ws) } == 0 {
            return Ok(());
        }
        let err = std::io::Error::last_os_error();
        if err.kind() == std::io::ErrorKind::Interrupted {
            continue;
        }
        return Err(err);
    }
}

pub fn get_pty_winsize(raw_fd: RawFd) -> std::io::Result<(u16, u16)> {
    let mut ws: libc::winsize = unsafe { std::mem::zeroed() };
    loop {
        if unsafe { libc::ioctl(raw_fd, libc::TIOCGWINSZ, &mut ws) } == 0 {
            return Ok((ws.ws_col, ws.ws_row));
        }
        let err = std::io::Error::last_os_error();
        if err.kind() == std::io::ErrorKind::Interrupted {
            continue;
        }
        return Err(err);
    }
}

/// Non-blocking 3-state child exit check (`waitpid(pid, WNOHANG)`).
pub fn try_reap_child_status(pid: u32) -> ReapOutcome {
    if pid == 0 || pid > i32::MAX as u32 {
        return ReapOutcome::NoChild;
    }
    let mut status: libc::c_int = 0;
    let res = unsafe { libc::waitpid(pid as libc::pid_t, &mut status, libc::WNOHANG) };
    if res == pid as libc::pid_t {
        if libc::WIFEXITED(status) {
            return ReapOutcome::Exited(libc::WEXITSTATUS(status));
        }
        if libc::WIFSIGNALED(status) {
            return ReapOutcome::Exited(128 + libc::WTERMSIG(status));
        }
        return ReapOutcome::Exited(0);
    }
    if res < 0 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ECHILD) {
        return ReapOutcome::NoChild;
    }
    ReapOutcome::Running
}

pub fn try_reap_child(pid: u32) -> Option<i32> {
    match try_reap_child_status(pid) {
        ReapOutcome::Exited(code) => Some(code),
        ReapOutcome::Running | ReapOutcome::NoChild => None,
    }
}

pub fn exec_replace(binary_path: &Path, args: &[String]) -> Result<()> {
    exec_replace_with_env(binary_path, args, &[])
}

/// Replaces the current process image via `execve`, using `std::env::vars_os()` so non-UTF-8
/// environment variables on production Linux hosts never cause a panic or loss!
pub fn exec_replace_with_env(
    binary_path: &Path,
    args: &[String],
    env_overrides: &[(&str, Option<&str>)],
) -> Result<()> {
    #[cfg(unix)]
    use std::os::unix::ffi::OsStrExt;

    #[cfg(unix)]
    let c_path = CString::new(binary_path.as_os_str().as_bytes())?;
    #[cfg(not(unix))]
    let c_path = CString::new(binary_path.to_string_lossy().as_bytes())?;

    let c_args: Vec<CString> = args
        .iter()
        .map(|s| CString::new(s.as_bytes()))
        .collect::<std::result::Result<_, _>>()?;
    let mut arg_ptrs: Vec<*const libc::c_char> = c_args.iter().map(|s| s.as_ptr()).collect();
    arg_ptrs.push(std::ptr::null());

    let mut env_map: HashMap<OsString, OsString> = std::env::vars_os().collect();
    for (k, v) in env_overrides {
        let key = OsString::from(*k);
        match v {
            Some(val) => {
                env_map.insert(key, OsString::from(*val));
            }
            None => {
                env_map.remove(&key);
            }
        }
    }

    let c_envs: Vec<CString> = env_map
        .into_iter()
        .filter_map(|(k, v)| {
            #[cfg(unix)]
            let mut kv = {
                let mut b = Vec::with_capacity(k.as_bytes().len() + 1 + v.as_bytes().len());
                b.extend_from_slice(k.as_bytes());
                b.push(b'=');
                b.extend_from_slice(v.as_bytes());
                b
            };
            #[cfg(not(unix))]
            let mut kv = format!("{}={}", k.to_string_lossy(), v.to_string_lossy()).into_bytes();
            if kv.contains(&0) {
                return None;
            }
            // Keep `kv` owned for CString construction without extra copy.
            let _ = &mut kv;
            CString::new(kv).ok()
        })
        .collect();
    let mut env_ptrs: Vec<*const libc::c_char> = c_envs.iter().map(|s| s.as_ptr()).collect();
    env_ptrs.push(std::ptr::null());

    unsafe {
        libc::execve(c_path.as_ptr(), arg_ptrs.as_ptr(), env_ptrs.as_ptr());
    }
    Err(anyhow!(
        "execve({}) failed: {}",
        binary_path.display(),
        std::io::Error::last_os_error()
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use nyaterminal_proto::AutoUpgradePolicy;

    #[test]
    fn versioned_cbor_handoff_roundtrip_and_forward_compat() {
        let mut labels = BTreeMap::new();
        labels.insert("nyaterminal.group".into(), "ops".into());
        let state = UpgradeHandoffState {
            generation: 4,
            listen_addr: "0.0.0.0:7740".into(),
            socket_path: "/tmp/nyaterminald.sock".into(),
            relay_url: Some("https://relay.example.com".into()),
            insecure_skip_tls_verify: false,
            windows: vec![HandoffWindow {
                window_id: WindowId("01TESTWINDOW".into()),
                pty_fd: 17,
                child_pid: Some(4242),
                cols: 120,
                rows: 40,
                epoch: 2,
                seq: 999,
                resize_gen: 3,
                title: "bash".into(),
                cwd: Some("/home/user".into()),
                foreground_process: Some("claude".into()),
                active_controller: Some(NodeId("ntn_abc".into())),
                agent: AgentInfo {
                    status: AgentStatus::Waiting,
                    agent_name: Some("Claude Code".into()),
                    summary: Some("Approve tool".into()),
                    updated_at: 1700000123,
                    unread: true,
                    blocked_kind: Some(BlockedKind::Permission),
                    progress: Some(75),
                },
                agent_handoff: Some(HandoffAgentState {
                    title: None,
                    records: vec![HandoffProgramStatusRecord {
                        id: String::new(),
                        state: "blocked".into(),
                        kind: Some(BlockedKind::Permission),
                        progress: Some(75),
                        app: Some("Claude Code".into()),
                        title: None,
                        msg: Some("Approve tool".into()),
                        seq: 7,
                    }],
                    saw_non_shell_with_records: true,
                    awaiting_user_input_for_l2_resume: false,
                    exited_records_pending_cleanup: false,
                }),
                created_at: 1700000000,
                last_activity_at: 1700000123,
                labels,
                snapshot_vt: b"\x1b[2Jhello world".to_vec(),
                ring_start_seq: 980,
                ring_bytes: vec![0, 1, 2, 3, 255],
                osc7577_token: Some("tok-123".into()),
                resume_handoff: Some(HandoffResumeState {
                    entries: vec![crate::resume::HandoffResumeEntry {
                        pid: 4242,
                        start_token: Some(99999),
                        argv: vec!["claude".into(), "--resume".into(), "s1".into()],
                        cwd: Some("/home/user".into()),
                        reported_at: 1700000123,
                        seq: 2,
                    }],
                    next_seq: 2,
                    last_accepted_time: vec![(4242, 1700000123)],
                    grace_resume: None,
                    grace_remaining_ms: 0,
                }),
                in_band_resize: true,
            }],
        };

        let encoded = state.encode_versioned().unwrap();
        assert_eq!(&encoded[..4], HANDOFF_MAGIC);
        let decoded = UpgradeHandoffState::decode(&encoded).unwrap();
        assert_eq!(decoded.generation, 4);
        assert_eq!(decoded.windows.len(), 1);
        assert_eq!(decoded.windows[0].pty_fd, 17);
        assert_eq!(decoded.windows[0].snapshot_vt, b"\x1b[2Jhello world");
        assert_eq!(decoded.windows[0].ring_bytes, vec![0, 1, 2, 3, 255]);
        assert_eq!(decoded.windows[0].osc7577_token.as_deref(), Some("tok-123"));
        assert_eq!(
            decoded.windows[0].resume_handoff.as_ref().unwrap().entries[0].argv[0],
            "claude"
        );
        assert!(decoded.windows[0].in_band_resize);

        // Verify v0.4.0 backward compatibility: omitted optional fields decode to None and
        // serializing `None` omits the new map keys completely.
        let legacy_state = UpgradeHandoffState {
            generation: 2,
            windows: vec![HandoffWindow {
                pty_fd: 9,
                ..HandoffWindow::default()
            }],
            ..UpgradeHandoffState::default()
        };
        let legacy_encoded = legacy_state.encode_versioned().unwrap();
        assert!(!legacy_encoded.windows(13).any(|w| w == b"osc7577_token"));
        assert!(!legacy_encoded.windows(14).any(|w| w == b"resume_handoff"));
        assert!(!legacy_encoded.windows(14).any(|w| w == b"in_band_resize"));
        let legacy_decoded = UpgradeHandoffState::decode(&legacy_encoded).unwrap();
        assert!(legacy_decoded.windows[0].osc7577_token.is_none());
        assert!(legacy_decoded.windows[0].resume_handoff.is_none());
        assert!(!legacy_decoded.windows[0].in_band_resize);
    }

    #[test]
    fn adopt_inherited_pty_fds_rejects_stdio_and_duplicates() {
        let w1 = HandoffWindow {
            pty_fd: 1,
            ..HandoffWindow::default()
        };
        let w2 = HandoffWindow {
            pty_fd: 99999,
            ..HandoffWindow::default()
        };
        let w3 = HandoffWindow {
            pty_fd: 99999,
            ..HandoffWindow::default()
        };
        let results = adopt_inherited_pty_fds(&[w1, w2, w3]);
        assert!(results[0].is_err());
        assert!(results[1].is_err());
        assert!(results[2].is_err());
        assert!(
            results[2]
                .as_ref()
                .unwrap_err()
                .to_string()
                .contains("duplicate")
        );
    }

    #[test]
    fn semver_compare_and_auto_upgrade_policy() {
        assert_eq!(
            compare_semver("v0.2.3", "0.2.2"),
            Some(std::cmp::Ordering::Greater)
        );
        assert!(!policy_allows_upgrade(
            AutoUpgradePolicy::Off,
            "0.2.2",
            "0.2.3"
        ));
        assert!(policy_allows_upgrade(
            AutoUpgradePolicy::Patch,
            "0.2.2",
            "0.2.3"
        ));
        assert!(!policy_allows_upgrade(
            AutoUpgradePolicy::Patch,
            "0.2.2",
            "0.3.0"
        ));
        assert!(policy_allows_upgrade(
            AutoUpgradePolicy::Minor,
            "0.2.2",
            "0.3.0"
        ));
        assert!(!policy_allows_upgrade(
            AutoUpgradePolicy::Minor,
            "0.2.2",
            "1.0.0"
        ));
        assert!(policy_allows_upgrade(
            AutoUpgradePolicy::All,
            "0.2.2",
            "1.0.0"
        ));
    }

    #[test]
    fn strip_deleted_suffix_handles_linux_replaced_exe() {
        assert_eq!(
            strip_deleted_suffix(Path::new("/usr/local/bin/nyaterminald (deleted)")),
            PathBuf::from("/usr/local/bin/nyaterminald")
        );
    }
}

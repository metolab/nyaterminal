//! Zero-downtime hot upgrade handoff (`execve` in-place preserving live PTY master FDs & child PIDs),
//! versioned CBOR handoff serialization (with legacy v0.2.2 postcard fallback), pre-flight validation,
//! atomic binary replacement with `.prev` backup, managed-version trampoline, and startup rollback.

use anyhow::{anyhow, Result};
use nyaterminal_proto::{AgentInfo, AgentStatus, AutoUpgradePolicy, BlockedKind, NodeId, WindowId};
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use std::collections::{BTreeMap, HashMap};
use std::ffi::CString;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;

pub const HANDOFF_MAGIC: &[u8; 4] = b"NYAH";
pub const HANDOFF_FORMAT_VERSION: u16 = 1;

/// Environment variables passed cleanly across `execve` without mutating multi-threaded process env.
pub const ENV_ROLLBACK_BINARY: &str = "NYATERMINAL_ROLLBACK_BINARY";
pub const ENV_ROLLBACK_RESTORE_DEST: &str = "NYATERMINAL_ROLLBACK_RESTORE_DEST";
pub const ENV_NO_TRAMPOLINE: &str = "NYATERMINAL_NO_TRAMPOLINE";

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

/// Decoupled, forward/backward-compatible DTO for `AgentInfo` inside `UpgradeHandoffState`.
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

mod serde_agent_compat {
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
    #[serde(with = "serde_agent_compat")]
    pub agent: AgentInfo,
    pub created_at: i64,
    pub last_activity_at: i64,
    pub labels: BTreeMap<String, String>,
    /// Authoritative VT snapshot reconstructing full screen + scrollback + DEC/OSC modes.
    #[serde(with = "serde_cbor_bytes")]
    pub snapshot_vt: Vec<u8>,
    /// Raw ring buffer tail so reconnecting clients can still fast-resume.
    pub ring_start_seq: u64,
    #[serde(with = "serde_cbor_bytes")]
    pub ring_bytes: Vec<u8>,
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
            created_at: 0,
            last_activity_at: 0,
            labels: BTreeMap::new(),
            snapshot_vt: Vec::new(),
            ring_start_seq: 0,
            ring_bytes: Vec::new(),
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

/// Exact v0.2.1 AgentInfo postcard layout (5 fields, prior to `blocked_kind` & `progress`).
#[derive(Debug, Clone, Serialize, Deserialize)]
struct LegacyAgentInfoV021 {
    status: AgentStatus,
    agent_name: Option<String>,
    summary: Option<String>,
    updated_at: i64,
    unread: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct LegacyHandoffWindowV021 {
    window_id: WindowId,
    pty_fd: RawFd,
    child_pid: Option<u32>,
    cols: u16,
    rows: u16,
    epoch: u64,
    seq: u64,
    resize_gen: u64,
    title: String,
    cwd: Option<String>,
    foreground_process: Option<String>,
    active_controller: Option<NodeId>,
    agent: LegacyAgentInfoV021,
    created_at: i64,
    last_activity_at: i64,
    labels: BTreeMap<String, String>,
    snapshot_vt: Vec<u8>,
    ring_start_seq: u64,
    ring_bytes: Vec<u8>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct LegacyUpgradeHandoffStateV021 {
    generation: u64,
    listen_addr: String,
    socket_path: String,
    relay_url: Option<String>,
    insecure_skip_tls_verify: bool,
    windows: Vec<LegacyHandoffWindowV021>,
}

impl From<LegacyUpgradeHandoffStateV021> for UpgradeHandoffState {
    fn from(legacy: LegacyUpgradeHandoffStateV021) -> Self {
        Self {
            generation: legacy.generation,
            listen_addr: legacy.listen_addr,
            socket_path: legacy.socket_path,
            relay_url: legacy.relay_url,
            insecure_skip_tls_verify: legacy.insecure_skip_tls_verify,
            windows: legacy
                .windows
                .into_iter()
                .map(|w| HandoffWindow {
                    window_id: w.window_id,
                    pty_fd: w.pty_fd,
                    child_pid: w.child_pid,
                    cols: w.cols,
                    rows: w.rows,
                    epoch: w.epoch,
                    seq: w.seq,
                    resize_gen: w.resize_gen,
                    title: w.title,
                    cwd: w.cwd,
                    foreground_process: w.foreground_process,
                    active_controller: w.active_controller,
                    agent: AgentInfo {
                        status: w.agent.status,
                        agent_name: w.agent.agent_name,
                        summary: w.agent.summary,
                        updated_at: w.agent.updated_at,
                        unread: w.agent.unread,
                        blocked_kind: None,
                        progress: None,
                    },
                    created_at: w.created_at,
                    last_activity_at: w.last_activity_at,
                    labels: w.labels,
                    snapshot_vt: w.snapshot_vt,
                    ring_start_seq: w.ring_start_seq,
                    ring_bytes: w.ring_bytes,
                })
                .collect(),
        }
    }
}

/// Exact v0.2.2 postcard layout for seamless live upgrade from existing v0.2.2 daemons.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct LegacyHandoffWindowV0 {
    window_id: WindowId,
    pty_fd: RawFd,
    child_pid: Option<u32>,
    cols: u16,
    rows: u16,
    epoch: u64,
    seq: u64,
    resize_gen: u64,
    title: String,
    cwd: Option<String>,
    foreground_process: Option<String>,
    active_controller: Option<NodeId>,
    agent: AgentInfo,
    created_at: i64,
    last_activity_at: i64,
    labels: BTreeMap<String, String>,
    snapshot_vt: Vec<u8>,
    ring_start_seq: u64,
    ring_bytes: Vec<u8>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct LegacyUpgradeHandoffStateV0 {
    generation: u64,
    listen_addr: String,
    socket_path: String,
    relay_url: Option<String>,
    insecure_skip_tls_verify: bool,
    windows: Vec<LegacyHandoffWindowV0>,
}

impl From<LegacyUpgradeHandoffStateV0> for UpgradeHandoffState {
    fn from(legacy: LegacyUpgradeHandoffStateV0) -> Self {
        Self {
            generation: legacy.generation,
            listen_addr: legacy.listen_addr,
            socket_path: legacy.socket_path,
            relay_url: legacy.relay_url,
            insecure_skip_tls_verify: legacy.insecure_skip_tls_verify,
            windows: legacy
                .windows
                .into_iter()
                .map(|w| HandoffWindow {
                    window_id: w.window_id,
                    pty_fd: w.pty_fd,
                    child_pid: w.child_pid,
                    cols: w.cols,
                    rows: w.rows,
                    epoch: w.epoch,
                    seq: w.seq,
                    resize_gen: w.resize_gen,
                    title: w.title,
                    cwd: w.cwd,
                    foreground_process: w.foreground_process,
                    active_controller: w.active_controller,
                    agent: w.agent,
                    created_at: w.created_at,
                    last_activity_at: w.last_activity_at,
                    labels: w.labels,
                    snapshot_vt: w.snapshot_vt,
                    ring_start_seq: w.ring_start_seq,
                    ring_bytes: w.ring_bytes,
                })
                .collect(),
        }
    }
}

impl UpgradeHandoffState {
    /// Encodes the handoff state as a self-describing, forward-compatible versioned CBOR blob:
    /// `b"NYAH" || version:u16_be || cbor_payload`.
    pub fn encode_versioned(&self) -> Result<Vec<u8>> {
        let mut out = Vec::with_capacity(4096);
        out.extend_from_slice(HANDOFF_MAGIC);
        out.extend_from_slice(&HANDOFF_FORMAT_VERSION.to_be_bytes());
        ciborium::into_writer(self, &mut out)
            .map_err(|e| anyhow!("cbor encode handoff state failed: {e}"))?;
        Ok(out)
    }

    /// Decodes either the new versioned CBOR handoff format or a legacy v0.2.2 postcard handoff file.
    pub fn decode_compat(bytes: &[u8]) -> Result<Self> {
        if bytes.len() >= 6 && &bytes[..4] == HANDOFF_MAGIC {
            let ver = u16::from_be_bytes([bytes[4], bytes[5]]);
            if ver != HANDOFF_FORMAT_VERSION {
                return Err(anyhow!(
                    "unsupported handoff state format version {ver} (supported: {HANDOFF_FORMAT_VERSION})"
                ));
            }
            let state: Self = ciborium::from_reader(&bytes[6..])
                .map_err(|e| anyhow!("cbor decode handoff state v{ver} failed: {e}"))?;
            return Ok(state);
        }

        // Backward-compatibility fallbacks for live v0.2.2 and v0.2.1 -> newer daemon hot upgrades.
        if let Ok(legacy_v022) = postcard::from_bytes::<LegacyUpgradeHandoffStateV0>(bytes) {
            return Ok(legacy_v022.into());
        }
        let legacy_v021: LegacyUpgradeHandoffStateV021 = postcard::from_bytes(bytes)
            .map_err(|e| anyhow!("legacy postcard decode handoff state (v0.2.2/v0.2.1) failed: {e}"))?;
        Ok(legacy_v021.into())
    }

    /// Atomically writes the handoff state to `path` with mode `0600` (`write temp -> sync -> rename`).
    pub fn write_to_file(&self, path: &Path) -> Result<()> {
        if let Some(p) = path.parent() {
            std::fs::create_dir_all(p)?;
        }
        let bytes = self.encode_versioned()?;
        let tmp_name = format!(
            ".{}.tmp.{}",
            path.file_name()
                .map(|s| s.to_string_lossy().to_string())
                .unwrap_or_else(|| "upgrade-state".into()),
            std::process::id()
        );
        let tmp_path = path.with_file_name(tmp_name);

        #[cfg(unix)]
        {
            use std::io::Write;
            use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
            let mut f = std::fs::OpenOptions::new()
                .create(true)
                .truncate(true)
                .write(true)
                .mode(0o600)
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

    /// Loads handoff state WITHOUT deleting the file, so a startup failure can roll back to the
    /// previous daemon binary with all live PTYs still intact.
    pub fn load(path: &Path) -> Result<Self> {
        let bytes = std::fs::read(path)?;
        Self::decode_compat(&bytes)
    }

    /// Loads and removes the handoff state file (convenience helper for callers without rollback).
    pub fn load_and_remove(path: &Path) -> Result<Self> {
        let state = Self::load(path)?;
        let _ = std::fs::remove_file(path);
        Ok(state)
    }
}

/// Resolves the current executable path, stripping the Linux `" (deleted)"` suffix when the
/// on-disk binary has been atomically replaced while this process is running.
pub fn resolve_stable_exe_path() -> Result<PathBuf> {
    let cur = std::env::current_exe()?;
    Ok(strip_deleted_suffix(&cur))
}

pub fn strip_deleted_suffix(path: &Path) -> PathBuf {
    let s = path.to_string_lossy();
    if let Some(stripped) = s.strip_suffix(" (deleted)") {
        return PathBuf::from(stripped);
    }
    path.to_path_buf()
}

pub fn managed_versions_dir(config_dir: &Path) -> PathBuf {
    config_dir.join("versions")
}

pub fn managed_current_link(config_dir: &Path) -> PathBuf {
    managed_versions_dir(config_dir).join("current")
}

/// Reliably tests whether the current process can create & rename files inside `dir`.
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

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SemVer {
    pub major: u64,
    pub minor: u64,
    pub patch: u64,
    pub pre: Option<String>,
}

pub fn parse_semver(raw: &str) -> Option<SemVer> {
    let trimmed = raw.trim().trim_start_matches('v').trim_start_matches('V');
    if trimmed.is_empty() {
        return None;
    }
    let without_build = trimmed.split('+').next().unwrap_or(trimmed);
    let (core, pre) = match without_build.split_once('-') {
        Some((c, p)) => (c, Some(p.to_string())),
        None => (without_build, None),
    };
    let mut parts = core.split('.');
    let major = parts.next()?.parse::<u64>().ok()?;
    let minor = parts.next()?.parse::<u64>().ok()?;
    let patch = parts.next()?.parse::<u64>().ok()?;
    if parts.next().is_some() {
        return None;
    }
    Some(SemVer {
        major,
        minor,
        patch,
        pre,
    })
}

pub fn compare_semver(a: &str, b: &str) -> Option<std::cmp::Ordering> {
    let va = parse_semver(a)?;
    let vb = parse_semver(b)?;
    let core_ord = (va.major, va.minor, va.patch).cmp(&(vb.major, vb.minor, vb.patch));
    if core_ord != std::cmp::Ordering::Equal {
        return Some(core_ord);
    }
    Some(match (&va.pre, &vb.pre) {
        (None, None) => std::cmp::Ordering::Equal,
        (None, Some(_)) => std::cmp::Ordering::Greater, // release > pre-release
        (Some(_), None) => std::cmp::Ordering::Less,
        (Some(pa), Some(pb)) => pa.cmp(pb),
    })
}

pub fn normalize_version_str(raw: &str) -> String {
    raw.trim().trim_start_matches('v').trim_start_matches('V').to_string()
}

pub fn policy_allows_upgrade(policy: AutoUpgradePolicy, current: &str, target: &str) -> bool {
    if matches!(policy, AutoUpgradePolicy::Off) {
        return false;
    }
    let (Some(cur), Some(tgt)) = (parse_semver(current), parse_semver(target)) else {
        return false;
    };
    if compare_semver(target, current) != Some(std::cmp::Ordering::Greater) {
        return false;
    }
    // Never auto-upgrade into a pre-release unless already on a pre-release of the same version.
    if tgt.pre.is_some() && cur.pre.is_none() {
        return false;
    }
    match policy {
        AutoUpgradePolicy::Off => false,
        AutoUpgradePolicy::Patch => tgt.major == cur.major && tgt.minor == cur.minor,
        AutoUpgradePolicy::Minor => tgt.major == cur.major,
        AutoUpgradePolicy::All => true,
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
    pub protocol_version: Option<u16>,
    pub supports_self_check: bool,
}

/// Pre-flight checks a staged candidate binary BEFORE touching the installed binary or freezing PTYs.
/// Executes `<binary> self-check` (with fallback to `<binary> --version` for legacy binaries) under a
/// tight timeout to verify architecture compatibility, dynamic libs, and version match.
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
            .output(),
    )
    .await
    .map_err(|_| anyhow!("pre-flight self-check timed out for '{}'", binary_path.display()))??;

    let info = if check_out.status.success() {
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
        CandidateBinaryInfo {
            version: normalize_version_str(&report.version),
            protocol_version: Some(report.protocol_version),
            supports_self_check: true,
        }
    } else {
        // Fallback for older nyaterminald releases (e.g. v0.2.2) that predate `self-check`.
        let ver_out = tokio::time::timeout(
            Duration::from_secs(5),
            tokio::process::Command::new(binary_path)
                .arg("--version")
                .stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .output(),
        )
        .await
        .map_err(|_| anyhow!("pre-flight --version timed out for '{}'", binary_path.display()))??;

        if !ver_out.status.success() {
            let stderr = String::from_utf8_lossy(&ver_out.stderr);
            return Err(anyhow!(
                "candidate binary '{}' failed pre-flight execution ({}): {}",
                binary_path.display(),
                ver_out.status,
                stderr.trim()
            ));
        }
        let stdout = String::from_utf8_lossy(&ver_out.stdout);
        let mut parts = stdout.split_whitespace();
        let name = parts.next().unwrap_or_default();
        let ver = parts.next().unwrap_or_default();
        if name != "nyaterminald" || ver.is_empty() {
            return Err(anyhow!(
                "candidate binary '{}' returned unexpected --version output: '{}'",
                binary_path.display(),
                stdout.trim()
            ));
        }
        CandidateBinaryInfo {
            version: normalize_version_str(ver),
            protocol_version: None,
            supports_self_check: false,
        }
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

/// Atomically installs a pre-flight-verified binary either in-place (with `.prev` backup) when
/// `current_exe`'s parent directory is writable, or into `<config_dir>/versions/<ver>/nyaterminald`
/// + `versions/current` symlink (for trampoline cold-start) when `current_exe` is read-only.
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
            let tmp_prev = exe_parent.join(format!(".nyaterminald.prev.tmp.{}", std::process::id()));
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

        let tmp_new = exe_parent.join(format!(".nyaterminald.new.{}", std::process::id()));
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

    // Read-only system binary path (e.g. root-installed /usr/local/bin run by non-root user):
    // install into user-owned `<config_dir>/versions/` and update `versions/current` symlink.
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
            .create(true)
            .truncate(true)
            .write(true)
            .mode(0o755)
            .open(dst)?;
        let _ = f.set_permissions(std::fs::Permissions::from_mode(0o755));
        f
    };
    #[cfg(not(unix))]
    let mut writer = std::fs::OpenOptions::new()
        .create(true)
        .truncate(true)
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
        let tmp_link = link_path.with_file_name(format!(
            ".current.tmp.{}.{}",
            std::process::id(),
            ulid::Ulid::new()
        ));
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
    // Keep up to 2 extra historical versions besides active & rollback.
    while dirs.len() > 2 {
        let (_, old) = dirs.remove(0);
        let _ = std::fs::remove_dir_all(old);
    }
}

/// Checks if `<config_dir>/versions/current` points to a valid, user-owned binary with a strictly
/// higher semver than `current_version` (used for cold-start trampoline and `--supervise` restarts).
pub async fn resolve_active_managed_binary(
    config_dir: &Path,
    current_exe: &Path,
    current_version: &str,
) -> Option<PathBuf> {
    let link = managed_current_link(config_dir);
    let target = std::fs::canonicalize(&link).ok()?;
    let cur_canon = std::fs::canonicalize(current_exe).unwrap_or_else(|_| current_exe.to_path_buf());
    if target == cur_canon {
        return None;
    }

    // Security check: managed binary must be regular, owned by current euid, and not group/world writable.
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

/// Re-clears `FD_CLOEXEC` on any still-open handoff window FDs so they survive a rollback `execve`.
pub fn clear_cloexec_for_windows(windows: &[HandoffWindow]) {
    for w in windows {
        if w.pty_fd >= 0 {
            let _ = set_cloexec(w.pty_fd, false);
        }
    }
}

/// Attempts an emergency in-place rollback `execve` back to `rollback_bin` after a failed startup
/// restore, restoring `restore_dest` (binary file or managed symlink) and keeping all inherited
/// PTY FDs alive. Never returns on success.
pub fn try_rollback_exec(
    rollback_bin: &Path,
    restore_dest: Option<&Path>,
    config_dir: &Path,
    state_path: &Path,
    windows: Option<&[HandoffWindow]>,
) -> Result<()> {
    validate_exec_binary(rollback_bin)?;

    let mut exec_target = rollback_bin.to_path_buf();
    if let Some(dest) = restore_dest {
        if let Ok(meta) = std::fs::symlink_metadata(dest) {
            if meta.file_type().is_symlink() {
                let _ = atomic_replace_symlink(rollback_bin, dest);
            } else if dest != rollback_bin {
                if let Some(parent) = dest.parent() {
                    if is_dir_writable(parent) {
                        let tmp = parent.join(format!(".nyaterminald.rollback.{}", std::process::id()));
                        if copy_executable_sync(rollback_bin, &tmp).is_ok()
                            && std::fs::rename(&tmp, dest).is_ok()
                        {
                            exec_target = dest.to_path_buf();
                        } else {
                            let _ = std::fs::remove_file(&tmp);
                        }
                    }
                }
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
    // Strip rollback env vars to guarantee we never enter a rollback loop.
    exec_replace_with_env(
        &exec_target,
        &args,
        &[
            (ENV_ROLLBACK_BINARY, None),
            (ENV_ROLLBACK_RESTORE_DEST, None),
            (ENV_NO_TRAMPOLINE, Some("1")),
        ],
    )
}

/// Atomically duplicates `raw_fd` with `FD_CLOEXEC` (`F_DUPFD_CLOEXEC`) and `O_NONBLOCK` set
/// so concurrent `fork()`/`exec()` calls can never inherit another window's PTY master FD.
pub fn dup_cloexec_nonblock(raw_fd: RawFd) -> Result<OwnedFd> {
    let duped = unsafe { libc::fcntl(raw_fd, libc::F_DUPFD_CLOEXEC, 0) };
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

/// Validates that `binary_path` exists, is a regular file, and is executable before freezing PTYs.
pub fn validate_exec_binary(binary_path: &Path) -> Result<()> {
    let meta = std::fs::metadata(binary_path)
        .map_err(|e| anyhow!("upgrade target '{}' unavailable: {e}", binary_path.display()))?;
    if !meta.is_file() {
        return Err(anyhow!(
            "upgrade target '{}' is not a regular file",
            binary_path.display()
        ));
    }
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

/// Acquires an exclusive non-blocking flock next to `socket_path` so duplicate daemon invocations
/// never unlink a live daemon's Unix socket. Released automatically when the returned File drops
/// (and across `execve` via `FD_CLOEXEC`).
pub fn acquire_socket_lock(socket_path: &Path) -> Result<std::fs::File> {
    if let Some(parent) = socket_path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let lock_path = socket_path.with_extension("lock");
    let file = std::fs::OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .open(&lock_path)?;
    let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    if rc != 0 {
        return Err(anyhow!(
            "another nyaterminald already holds socket lock '{}'",
            lock_path.display()
        ));
    }
    Ok(file)
}

/// Reaps any terminated child processes without blocking to prevent `<defunct>` zombie leaks.
pub fn reap_any_zombies() {
    loop {
        let mut status: libc::c_int = 0;
        let res = unsafe { libc::waitpid(-1, &mut status, libc::WNOHANG) };
        if res <= 0 {
            break;
        }
    }
}

/// Adopts an inherited FD across `execve`, restoring `FD_CLOEXEC` and `O_NONBLOCK`.
pub fn adopt_inherited_pty_fd(raw_fd: RawFd) -> Result<OwnedFd> {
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

/// Duplicates `raw_fd` with `FD_CLOEXEC` CLEARED so it survives `execve` without SIGHUP.
/// The returned raw FD is intentionally NOT wrapped in `OwnedFd` because it must stay open until `execve`.
pub fn dup_for_exec_handoff(raw_fd: RawFd) -> Result<RawFd> {
    let handoff = unsafe { libc::dup(raw_fd) };
    if handoff < 0 {
        return Err(anyhow!(
            "dup for exec handoff failed: {}",
            std::io::Error::last_os_error()
        ));
    }
    set_cloexec(handoff, false)?;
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
    if unsafe { libc::ioctl(fd, libc::TIOCSWINSZ, &ws) } < 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

/// Non-blocking write loop onto a PTY master FD.
pub fn write_pty_fd(fd: RawFd, data: &[u8]) -> std::io::Result<()> {
    let mut written = 0usize;
    let mut retries = 0u32;
    while written < data.len() {
        let n = unsafe {
            libc::write(
                fd,
                data[written..].as_ptr() as *const libc::c_void,
                data.len() - written,
            )
        };
        if n > 0 {
            written += n as usize;
            retries = 0;
        } else {
            let err = std::io::Error::last_os_error();
            if err.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            if err.kind() == std::io::ErrorKind::WouldBlock && retries < 200 {
                retries += 1;
                std::thread::sleep(std::time::Duration::from_millis(2));
                continue;
            }
            return Err(err);
        }
    }
    Ok(())
}

/// Non-blocking child exit check (`waitpid(pid, WNOHANG)`). Works seamlessly even after `execve`!
pub fn try_reap_child(pid: u32) -> Option<i32> {
    let mut status: libc::c_int = 0;
    let res = unsafe { libc::waitpid(pid as libc::pid_t, &mut status, libc::WNOHANG) };
    if res == pid as libc::pid_t {
        if libc::WIFEXITED(status) {
            return Some(libc::WEXITSTATUS(status));
        }
        if libc::WIFSIGNALED(status) {
            return Some(128 + libc::WTERMSIG(status));
        }
        return Some(0);
    }
    None
}

/// Replaces the current process image with `binary_path` passing `args` (`args[0]` is argv[0]).
/// Never returns on success.
pub fn exec_replace(binary_path: &Path, args: &[String]) -> Result<()> {
    exec_replace_with_env(binary_path, args, &[])
}

/// Replaces the current process image via `execve`, applying `env_overrides` (`Some(v)` sets/updates
/// `K=V`, `None` removes `K`) without ever mutating the running multi-threaded process environment.
pub fn exec_replace_with_env(
    binary_path: &Path,
    args: &[String],
    env_overrides: &[(&str, Option<&str>)],
) -> Result<()> {
    let c_path = CString::new(binary_path.to_string_lossy().as_bytes())?;
    let c_args: Vec<CString> = args
        .iter()
        .map(|s| CString::new(s.as_bytes()))
        .collect::<std::result::Result<_, _>>()?;
    let mut arg_ptrs: Vec<*const libc::c_char> = c_args.iter().map(|s| s.as_ptr()).collect();
    arg_ptrs.push(std::ptr::null());

    let mut env_map: HashMap<String, String> = std::env::vars().collect();
    for (k, v) in env_overrides {
        match v {
            Some(val) => {
                env_map.insert((*k).to_string(), (*val).to_string());
            }
            None => {
                env_map.remove(*k);
            }
        }
    }
    let c_envs: Vec<CString> = env_map
        .into_iter()
        .filter_map(|(k, v)| CString::new(format!("{k}={v}")).ok())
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
                created_at: 1700000000,
                last_activity_at: 1700000123,
                labels,
                snapshot_vt: b"\x1b[2Jhello world".to_vec(),
                ring_start_seq: 980,
                ring_bytes: vec![0, 1, 2, 3, 255],
            }],
        };

        let encoded = state.encode_versioned().unwrap();
        assert_eq!(&encoded[..4], HANDOFF_MAGIC);
        let decoded = UpgradeHandoffState::decode_compat(&encoded).unwrap();
        assert_eq!(decoded.generation, 4);
        assert_eq!(decoded.windows.len(), 1);
        assert_eq!(decoded.windows[0].pty_fd, 17);
        assert_eq!(decoded.windows[0].snapshot_vt, b"\x1b[2Jhello world");
        assert_eq!(decoded.windows[0].ring_bytes, vec![0, 1, 2, 3, 255]);
        assert_eq!(decoded.windows[0].agent.blocked_kind, Some(BlockedKind::Permission));
        assert_eq!(decoded.windows[0].agent.progress, Some(75));

        // Forward compatibility: simulate a future version adding unknown fields to CBOR map.
        let future_val = ciborium::Value::Map(vec![
            (
                ciborium::Value::Text("generation".into()),
                ciborium::Value::Integer(9.into()),
            ),
            (
                ciborium::Value::Text("listen_addr".into()),
                ciborium::Value::Text("127.0.0.1:7740".into()),
            ),
            (
                ciborium::Value::Text("future_extra_field".into()),
                ciborium::Value::Text("ignored_safely".into()),
            ),
        ]);
        let mut future_bytes = Vec::new();
        future_bytes.extend_from_slice(HANDOFF_MAGIC);
        future_bytes.extend_from_slice(&HANDOFF_FORMAT_VERSION.to_be_bytes());
        ciborium::into_writer(&future_val, &mut future_bytes).unwrap();

        let decoded_future = UpgradeHandoffState::decode_compat(&future_bytes).unwrap();
        assert_eq!(decoded_future.generation, 9);
        assert_eq!(decoded_future.listen_addr, "127.0.0.1:7740");
        assert!(decoded_future.windows.is_empty());
    }

    #[test]
    fn legacy_v022_postcard_handoff_is_still_decoded() {
        let legacy = LegacyUpgradeHandoffStateV0 {
            generation: 2,
            listen_addr: "0.0.0.0:7740".into(),
            socket_path: "/tmp/old.sock".into(),
            relay_url: None,
            insecure_skip_tls_verify: true,
            windows: vec![LegacyHandoffWindowV0 {
                window_id: WindowId("01LEGACY".into()),
                pty_fd: 11,
                child_pid: Some(1234),
                cols: 80,
                rows: 24,
                epoch: 1,
                seq: 42,
                resize_gen: 1,
                title: "zsh".into(),
                cwd: Some("/tmp".into()),
                foreground_process: None,
                active_controller: None,
                agent: AgentInfo::default(),
                created_at: 100,
                last_activity_at: 200,
                labels: BTreeMap::new(),
                snapshot_vt: b"legacy screen".to_vec(),
                ring_start_seq: 0,
                ring_bytes: b"ring".to_vec(),
            }],
        };
        let raw = postcard::to_allocvec(&legacy).unwrap();
        let decoded = UpgradeHandoffState::decode_compat(&raw).unwrap();
        assert_eq!(decoded.generation, 2);
        assert!(decoded.insecure_skip_tls_verify);
        assert_eq!(decoded.windows.len(), 1);
        assert_eq!(decoded.windows[0].window_id.0, "01LEGACY");
        assert_eq!(decoded.windows[0].snapshot_vt, b"legacy screen");
    }

    #[test]
    fn legacy_v021_postcard_handoff_is_still_decoded() {
        let legacy = LegacyUpgradeHandoffStateV021 {
            generation: 6,
            listen_addr: "0.0.0.0:7740".into(),
            socket_path: "/Users/lyn/.nyaterminal/nyaterminald.sock".into(),
            relay_url: None,
            insecure_skip_tls_verify: false,
            windows: vec![LegacyHandoffWindowV021 {
                window_id: WindowId("01LEGACY021".into()),
                pty_fd: 14,
                child_pid: Some(55562),
                cols: 120,
                rows: 36,
                epoch: 1,
                seq: 128,
                resize_gen: 2,
                title: "zsh".into(),
                cwd: Some("/Users/lyn".into()),
                foreground_process: Some("zsh".into()),
                active_controller: None,
                agent: LegacyAgentInfoV021 {
                    status: AgentStatus::Idle,
                    agent_name: None,
                    summary: None,
                    updated_at: 1700000000,
                    unread: false,
                },
                created_at: 100,
                last_activity_at: 200,
                labels: BTreeMap::new(),
                snapshot_vt: b"v021 screen".to_vec(),
                ring_start_seq: 0,
                ring_bytes: b"v021 ring".to_vec(),
            }],
        };
        let raw = postcard::to_allocvec(&legacy).unwrap();
        let decoded = UpgradeHandoffState::decode_compat(&raw).unwrap();
        assert_eq!(decoded.generation, 6);
        assert_eq!(decoded.windows.len(), 1);
        assert_eq!(decoded.windows[0].window_id.0, "01LEGACY021");
        assert_eq!(decoded.windows[0].pty_fd, 14);
        assert_eq!(decoded.windows[0].snapshot_vt, b"v021 screen");
        assert_eq!(decoded.windows[0].agent.blocked_kind, None);
        assert_eq!(decoded.windows[0].agent.progress, None);
    }

    #[test]
    fn semver_compare_and_auto_upgrade_policy() {
        assert_eq!(
            compare_semver("v0.2.3", "0.2.2"),
            Some(std::cmp::Ordering::Greater)
        );
        assert_eq!(
            compare_semver("0.2.3-rc.1", "0.2.3"),
            Some(std::cmp::Ordering::Less)
        );
        assert!(!policy_allows_upgrade(AutoUpgradePolicy::Off, "0.2.2", "0.2.3"));
        assert!(policy_allows_upgrade(AutoUpgradePolicy::Patch, "0.2.2", "0.2.3"));
        assert!(!policy_allows_upgrade(AutoUpgradePolicy::Patch, "0.2.2", "0.3.0"));
        assert!(policy_allows_upgrade(AutoUpgradePolicy::Minor, "0.2.2", "0.3.0"));
        assert!(!policy_allows_upgrade(AutoUpgradePolicy::Minor, "0.2.2", "1.0.0"));
        assert!(policy_allows_upgrade(AutoUpgradePolicy::All, "0.2.2", "1.0.0"));
        assert!(!policy_allows_upgrade(AutoUpgradePolicy::All, "0.2.2", "0.2.3-beta.1"));
        assert!(!policy_allows_upgrade(AutoUpgradePolicy::All, "0.2.3", "0.2.2"));
    }

    #[test]
    fn strip_deleted_suffix_handles_linux_replaced_exe() {
        assert_eq!(
            strip_deleted_suffix(Path::new("/usr/local/bin/nyaterminald (deleted)")),
            PathBuf::from("/usr/local/bin/nyaterminald")
        );
        assert_eq!(
            strip_deleted_suffix(Path::new("/usr/local/bin/nyaterminald")),
            PathBuf::from("/usr/local/bin/nyaterminald")
        );
    }
}

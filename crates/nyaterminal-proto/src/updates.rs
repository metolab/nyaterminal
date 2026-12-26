use crate::ProtoError;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum AutoUpgradePolicy {
    #[default]
    Off,
    Patch,
    Minor,
    All,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum UpgradeStage {
    Idle,
    Checking,
    Downloading,
    Verifying,
    Extracting,
    Preflight,
    Staging,
    Handoff,
    Failed,
    Cancelled,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum UpdateChannel {
    #[default]
    Stable,
    Beta,
}

impl UpdateChannel {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Stable => "stable",
            Self::Beta => "beta",
        }
    }

    pub fn parse_str(raw: &str) -> Result<Self, ProtoError> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "" | "stable" => Ok(Self::Stable),
            "beta" => Ok(Self::Beta),
            other => Err(ProtoError::InvalidArgument(format!(
                "unknown update channel '{other}' (expected 'stable' or 'beta')"
            ))),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum UpdateSource {
    #[default]
    Auto,
    GitHub,
    Cnb,
    Custom(String),
}

impl UpdateSource {
    pub fn parse_str(raw: &str) -> Result<Self, ProtoError> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return Ok(Self::Auto);
        }
        match trimmed.to_ascii_lowercase().as_str() {
            "auto" => Ok(Self::Auto),
            "github" | "gh" => Ok(Self::GitHub),
            "cnb" | "cn" | "china" => Ok(Self::Cnb),
            _ => {
                let url = trimmed
                    .strip_prefix("custom:")
                    .unwrap_or(trimmed)
                    .trim()
                    .trim_end_matches('/');
                if url.starts_with("https://") || url.starts_with("http://") {
                    Ok(Self::Custom(url.to_string()))
                } else {
                    Err(ProtoError::InvalidArgument(format!(
                        "invalid update source '{trimmed}' (expected auto|github|cnb|https://...)"
                    )))
                }
            }
        }
    }

    pub fn as_config_str(&self) -> String {
        match self {
            Self::Auto => "auto".into(),
            Self::GitHub => "github".into(),
            Self::Cnb => "cnb".into(),
            Self::Custom(url) => url.clone(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChannelAsset {
    pub filename: String,
    pub sha256: String,
    pub size: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChannelManifest {
    pub schema: u32,
    pub component: String,
    pub channel: String,
    pub version: String,
    pub tag: String,
    pub protocol_version: u16,
    pub min_protocol_version: u16,
    pub published_at: String,
    /// Optional monotonically increasing release sequence number for rollback protection.
    #[serde(default)]
    pub release_seq: Option<u64>,
    pub assets: BTreeMap<String, ChannelAsset>,
}

impl ChannelManifest {
    pub fn asset_for(&self, os: &str, arch: &str) -> Option<&ChannelAsset> {
        let key = format!("{os}-{arch}");
        self.assets.get(&key)
    }

    pub fn is_protocol_compatible_with(&self, local_protocol_version: u16) -> bool {
        local_protocol_version >= self.min_protocol_version
            && local_protocol_version <= self.protocol_version
    }

    /// Returns `true` if the local protocol range `[local_min, local_max]` overlaps with
    /// the manifest's `[min_protocol_version, protocol_version]`.
    pub fn is_protocol_range_compatible(&self, local_min: u16, local_max: u16) -> bool {
        local_min <= local_max
            && self.min_protocol_version <= self.protocol_version
            && local_min <= self.protocol_version
            && self.min_protocol_version <= local_max
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum UpgradeErrorCode {
    NetworkUnreachable,
    SignatureInvalid,
    ChecksumMismatch,
    AlreadyUpToDate,
    ProtocolIncompatible,
    PreflightFailed,
    InstallFailed,
    Cancelled,
    Internal,
}

impl UpgradeErrorCode {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::NetworkUnreachable => "network_unreachable",
            Self::SignatureInvalid => "signature_invalid",
            Self::ChecksumMismatch => "checksum_mismatch",
            Self::AlreadyUpToDate => "already_up_to_date",
            Self::ProtocolIncompatible => "protocol_incompatible",
            Self::PreflightFailed => "preflight_failed",
            Self::InstallFailed => "install_failed",
            Self::Cancelled => "cancelled",
            Self::Internal => "internal",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DaemonUpgradeProgress {
    pub job_id: String,
    pub stage: UpgradeStage,
    pub target_version: Option<String>,
    pub downloaded_bytes: u64,
    pub total_bytes: Option<u64>,
    pub message: Option<String>,
    pub error: Option<String>,
    pub error_code: Option<UpgradeErrorCode>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum UpgradeArchiveFormat {
    TarGz,
    RawBinary,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum UpgradeSource {
    /// Host fetches signed channel manifest & archive directly (Auto/GitHub/CNB/Custom).
    Channel {
        channel: UpdateChannel,
        source: Option<UpdateSource>,
    },
    /// Client pushes artifact over E2EE (`PrepareUpgradeUpload` + `FileChunk` + `FinishUpload`).
    StagedPush {
        staged_path: String,
        format: UpgradeArchiveFormat,
        manifest_json: Option<Vec<u8>>,
        manifest_sig: Option<Vec<u8>>,
        expected_sha256: Option<String>,
        allow_unsigned: bool,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StartUpgradeRequest {
    pub target_version: Option<String>,
    pub source: UpgradeSource,
    pub force: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StartUpgradeResponse {
    pub job_id: String,
    pub accepted: bool,
    pub message: String,
}

/// Notice emitted by a daemon that automatically rolled back after a failed hot upgrade.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RollbackNotice {
    pub failed_version: Option<String>,
    pub reason: String,
    pub rolled_back_at: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HostRuntimeInfo {
    pub version: String,
    pub protocol_version: u16,
    pub os: String,
    pub arch: String,
    pub pid: u32,
    pub generation: u64,
    pub exe_path: String,
    pub can_replace_exe: bool,
    pub managed_versions_dir: String,
    pub relay_url: Option<String>,
    pub auto_upgrade: AutoUpgradePolicy,
    pub update_channel: UpdateChannel,
    pub update_source: UpdateSource,
    pub active_upgrade: Option<DaemonUpgradeProgress>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SemVer {
    pub major: u64,
    pub minor: u64,
    pub patch: u64,
    pub pre: Option<String>,
}

pub fn normalize_version_str(raw: &str) -> String {
    let trimmed = raw.trim();
    // Strip optional component tag prefixes like `host-v`, `relay-v`, `mac-v`, `cli-v`, or `v`/`V`.
    let without_comp = trimmed
        .strip_prefix("host-")
        .or_else(|| trimmed.strip_prefix("relay-"))
        .or_else(|| trimmed.strip_prefix("mac-"))
        .or_else(|| trimmed.strip_prefix("ios-"))
        .or_else(|| trimmed.strip_prefix("cli-"))
        .unwrap_or(trimmed);
    without_comp
        .trim_start_matches('v')
        .trim_start_matches('V')
        .to_string()
}

pub fn parse_semver(raw: &str) -> Option<SemVer> {
    let norm = normalize_version_str(raw);
    if norm.is_empty() {
        return None;
    }
    let without_build = norm.split('+').next().unwrap_or(&norm);
    let (core, pre) = match without_build.split_once('-') {
        Some((c, p)) if !p.is_empty() => (c, Some(p.to_string())),
        Some(_) => return None,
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

/// Compares pre-release strings per SemVer 2.0.0 §11 (dot-separated identifiers;
/// numeric identifiers compared numerically, numeric < alphanumeric, shorter < longer).
fn compare_prerelease(a: &str, b: &str) -> std::cmp::Ordering {
    use std::cmp::Ordering;
    let mut ia = a.split('.');
    let mut ib = b.split('.');
    loop {
        match (ia.next(), ib.next()) {
            (None, None) => return Ordering::Equal,
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(sa), Some(sb)) => {
                if sa == sb {
                    continue;
                }
                let na = (!sa.is_empty() && sa.bytes().all(|c| c.is_ascii_digit()))
                    .then(|| sa.parse::<u64>().ok())
                    .flatten();
                let nb = (!sb.is_empty() && sb.bytes().all(|c| c.is_ascii_digit()))
                    .then(|| sb.parse::<u64>().ok())
                    .flatten();
                let ord = match (na, nb) {
                    (Some(x), Some(y)) => x.cmp(&y),
                    (Some(_), None) => Ordering::Less,
                    (None, Some(_)) => Ordering::Greater,
                    (None, None) => sa.cmp(sb),
                };
                if ord != Ordering::Equal {
                    return ord;
                }
            }
        }
    }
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
        (Some(pa), Some(pb)) => compare_prerelease(pa, pb),
    })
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

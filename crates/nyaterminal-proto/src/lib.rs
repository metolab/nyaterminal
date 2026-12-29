//! Wire protocol types, constants, SemVer utilities, and strict URL validation
//! shared across all NyaTerminal components.

pub mod agent;
pub mod agent_session;
pub mod files;
pub mod rpc;
pub mod terminal;
pub mod updates;
pub mod url;
pub mod wire;

use serde::{Deserialize, Serialize};
use thiserror::Error;

// NOTE: Keep `PROTOCOL_VERSION` and `MIN_SUPPORTED_PROTOCOL_VERSION` defined directly
// in `lib.rs` (release workflows parse these declarations).
pub const PROTOCOL_VERSION: u16 = 4;
pub const MIN_SUPPORTED_PROTOCOL_VERSION: u16 = 3;

pub const DEFAULT_GITHUB_REPO: &str = "metolab/nyaterminal";
pub const DEFAULT_CNB_REPO: &str = "lynmoe/nyaterminal";
pub const CHANNEL_BRANCH: &str = "channels";
pub const MANIFEST_SCHEMA_VERSION: u32 = 1;
pub const DEFAULT_DAEMON_PORT: u16 = 7740;

pub const LABEL_GROUP: &str = "nyaterminal.group";
pub const LABEL_ORDER: &str = "nyaterminal.order";
pub const LABEL_DIR_ORDER: &str = "nyaterminal.dir_order";
pub const LABEL_COLOR: &str = "nyaterminal.color";
pub const LABEL_PINNED: &str = "nyaterminal.pinned";
/// Runtime-managed window label carrying the active Git branch detected for `cwd`.
pub const LABEL_GIT_BRANCH: &str = "nyaterminal.git_branch";
/// Runtime-managed window label carrying the active conversation/program title (e.g. OSC 7501 `title`).
pub const LABEL_AGENT_TITLE: &str = "nyaterminal.agent_title";

/// Returns `true` for daemon-managed runtime labels that user label patches must not mutate.
pub fn is_runtime_label(key: &str) -> bool {
    matches!(key, LABEL_GIT_BRANCH | LABEL_AGENT_TITLE)
}

pub const ENV_WINDOW_ID: &str = "NYATERMINAL_WINDOW_ID";
pub const ENV_LOCAL_SOCK: &str = "NYATERMINAL_LOCAL_SOCK";

#[derive(Debug, Error, Serialize, Deserialize, Clone, PartialEq, Eq)]
pub enum ProtoError {
    #[error("codec error: {0}")]
    Codec(String),
    #[error("not found: {0}")]
    NotFound(String),
    #[error("permission denied: {0}")]
    PermissionDenied(String),
    #[error("already exists: {0}")]
    AlreadyExists(String),
    #[error("invalid argument: {0}")]
    InvalidArgument(String),
    #[error("internal error: {0}")]
    Internal(String),
}

pub use agent::{AgentInfo, AgentStatus, BlockedKind, ProgressState, TerminalProgress};
pub use agent_session::{
    AgentAttachment, AgentAttachmentKind, AgentBlockKind, AgentCapabilities, AgentConfigCategory,
    AgentConfigChoice, AgentConfigOption, AgentEventKind, AgentHostEvent, AgentMessageRole,
    AgentProviderId, AgentQuotaState, AgentSessionId, AgentSessionInfo, AgentSessionSnapshot,
    AgentSlashCommand, AgentTimelineItem, AgentUsageState, ContextBreakdownItem, InteractionKind,
    InteractionOption, InteractionQuestion, InteractionReply, NoticeLevel, PendingInteraction,
    PlanEntry, ProviderAvailability, QuotaBucket, ROOT_AGENT_NODE_ID, SequencedAgentEvent,
    SubagentInfo, SubagentStatus, TokenUsage, ToolCallStatus, ToolCategory, ToolDiff,
};
pub use files::{
    ConflictPolicy, FILE_CHUNK_SIZE, FileEntry, FileKind, ListDirResult, MAX_LIST_DIR_ENTRIES,
    ReadFileResult, UploadResult,
};
pub use rpc::{
    AppMessage, EnrollRequest, EnrollResponse, EnrollStatusKind, EnrollStatusResponse, HostEvent,
    LocalIpcRequest, LocalIpcResponse, RelayVersionInfo, RpcOp, RpcValue, TokenEnrollRequest,
    TokenEnrollResponse,
};
pub use terminal::{
    MAX_TERMINAL_COLS, MAX_TERMINAL_ROWS, MIN_TERMINAL_COLS, MIN_TERMINAL_ROWS, TerminalSize,
    WindowId, WindowInfo, clamp_terminal_size,
};
pub use updates::{
    AutoUpgradePolicy, ChannelAsset, ChannelManifest, DaemonUpgradeProgress, HostRuntimeInfo,
    RollbackNotice, SemVer, StartUpgradeRequest, StartUpgradeResponse, UpdateChannel, UpdateSource,
    UpgradeArchiveFormat, UpgradeErrorCode, UpgradeSource, UpgradeStage, compare_semver,
    normalize_version_str, parse_semver, policy_allows_upgrade,
};
pub use url::{MAX_OPEN_URL_BYTES, validate_external_http_url};
pub use wire::{
    Capabilities, E2eePacket, HandshakeInitPayloadV4, HandshakeRespPayloadV4, LabelPatch, LaneBody,
    LaneFrame, LaneId, MAX_LABEL_KEY_BYTES, MAX_LABEL_VALUE_BYTES, MAX_LAN_ENDPOINT_BYTES,
    MAX_LAN_ENDPOINTS, MAX_NODE_LABELS, NodeId, NodeInfo, NodeInfoV4, Platform, RelayWire,
    current_arch, current_os_name, decode_wire, encode_wire,
};

#[cfg(test)]
mod tests {
    use super::*;
    use std::cmp::Ordering;
    use std::collections::BTreeMap;

    #[test]
    fn roundtrip_relay_wire_and_lane_priority() {
        let win = WindowId::new();
        let lane = LaneId::for_window(&win);
        assert_eq!(lane.priority(), 1);
        assert_eq!(LaneId::for_window_v4(&win).priority(), 1);
        assert_eq!(LaneId::HANDSHAKE.priority(), 0);
        assert_eq!(LaneId::CONTROL.priority(), 0);
        assert_eq!(LaneId::EVENTS.priority(), 2);
        assert_eq!(LaneId::BULK_RPC.priority(), 2);
        assert_eq!(LaneId::for_transfer(42).priority(), 3);
        assert_eq!(LaneId::for_transfer_v4(42).priority(), 3);

        let msg = RelayWire::RelayEnvelope {
            src_node: NodeId("ntn_a".into()),
            dst_node: NodeId("ntn_b".into()),
            lane,
            payload: vec![1, 2, 3, 4],
        };
        let encoded = encode_wire(&msg).unwrap();
        let decoded: RelayWire = decode_wire(&encoded).unwrap();
        match decoded {
            RelayWire::RelayEnvelope {
                src_node,
                dst_node,
                lane: d_lane,
                payload,
            } => {
                assert_eq!(src_node.0, "ntn_a");
                assert_eq!(dst_node.0, "ntn_b");
                assert_eq!(d_lane, lane);
                assert_eq!(payload, vec![1, 2, 3, 4]);
            }
            _ => panic!("unexpected variant"),
        }

        // Trailing bytes must be rejected strictly.
        let mut tampered = encoded;
        tampered.push(0x00);
        assert!(decode_wire::<RelayWire>(&tampered).is_err());
    }

    #[test]
    fn label_patch_semantics_and_limits() {
        let mut labels = BTreeMap::new();
        labels.insert(LABEL_GROUP.into(), "old".into());
        labels.insert("extra".into(), "1".into());
        let mut patch = LabelPatch::default();
        patch.set.insert(LABEL_GROUP.into(), "backend".into());
        patch.remove.push("extra".into());
        patch.validate_for(&labels).unwrap();
        patch.apply(&mut labels);
        assert_eq!(labels.get(LABEL_GROUP).map(String::as_str), Some("backend"));
        assert!(!labels.contains_key("extra"));

        let mut bad = LabelPatch::default();
        bad.set
            .insert("k".into(), "x".repeat(MAX_LABEL_VALUE_BYTES + 1));
        assert!(bad.validate_for(&labels).is_err());
    }

    #[test]
    fn semver_prerelease_numeric_comparison() {
        assert_eq!(
            compare_semver("0.4.0-beta.10", "0.4.0-beta.2"),
            Some(Ordering::Greater)
        );
        assert_eq!(
            compare_semver("0.4.0-beta.1", "0.4.0-beta.alpha"),
            Some(Ordering::Less)
        );
        assert_eq!(
            compare_semver("0.4.0", "0.4.0-rc.1"),
            Some(Ordering::Greater)
        );
        assert_eq!(
            compare_semver("0.4.0-beta.1", "0.4.0-beta.1.0"),
            Some(Ordering::Less)
        );
    }

    #[test]
    fn validates_external_http_urls_strictly() {
        assert_eq!(
            validate_external_http_url("  HTTPS://GitHub.com/openai/codex?tab=1#top  ").unwrap(),
            "https://GitHub.com/openai/codex?tab=1#top"
        );
        assert_eq!(
            validate_external_http_url("http://localhost:8080/callback").unwrap(),
            "http://localhost:8080/callback"
        );
        assert_eq!(
            validate_external_http_url("http://[::1]:3000/auth").unwrap(),
            "http://[::1]:3000/auth"
        );

        // Dangerous schemes, BiDi/zero-width spoofing, malformed IPv6, and non-ASCII hosts rejected.
        for bad in [
            "",
            "   ",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "mailto:user@example.com",
            "ssh://root@1.2.3.4",
            "raycast://extensions/foo",
            "https://github.com@evil.com/login",
            "https://evil.com\\@github.com",
            "https://example.com/a b",
            "https://example.com/\nfoo",
            "https://example.com/\u{202E}exe",
            "https://example.com/\u{200B}path",
            "https://\u{0440}aypal.com/login",
            "https://[:::::::]/bad",
            "https://",
            "https://.example.com",
            "https://example..com",
            "https://example.com:0/path",
            "https://example.com:99999/path",
            "https://[::1/bad",
            "中文测试URL",
            "aaaaa😀",
        ] {
            assert!(
                validate_external_http_url(bad).is_err(),
                "expected URL to be rejected: {bad:?}"
            );
        }
        let too_long = format!("https://example.com/{}", "a".repeat(MAX_OPEN_URL_BYTES));
        assert!(validate_external_http_url(&too_long).is_err());
    }
}

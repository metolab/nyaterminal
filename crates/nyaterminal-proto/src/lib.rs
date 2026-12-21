use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fmt;
use thiserror::Error;

pub const PROTOCOL_VERSION: u16 = 3;
pub const MIN_SUPPORTED_PROTOCOL_VERSION: u16 = 3;
pub const DEFAULT_GITHUB_REPO: &str = "metolab/nyaterminal";
pub const DEFAULT_CNB_REPO: &str = "lynmoe/nyaterminal";
pub const CHANNEL_BRANCH: &str = "channels";
pub const MANIFEST_SCHEMA_VERSION: u32 = 1;
pub const DEFAULT_DAEMON_PORT: u16 = 7740;
pub const FILE_CHUNK_SIZE: usize = 16 * 1024; // 16KB chunks to avoid blocking P0 on TCP fallback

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
pub const MAX_OPEN_URL_BYTES: usize = 4096;

/// Strictly validates a remote-requested external browser URL.
///
/// Enforces:
/// - `http://` or `https://` scheme only (blocks `file://`, `javascript:`, `ssh://`, custom app schemes).
/// - No control characters or internal whitespace; bounded to [`MAX_OPEN_URL_BYTES`].
/// - Valid non-empty host with no embedded `userinfo@` or backslash authority confusion.
pub fn validate_external_http_url(raw: &str) -> Result<String, ProtoError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(ProtoError::InvalidArgument("url must not be empty".into()));
    }
    if trimmed.len() > MAX_OPEN_URL_BYTES {
        return Err(ProtoError::InvalidArgument(format!(
            "url exceeds maximum length of {MAX_OPEN_URL_BYTES} bytes"
        )));
    }
    if trimmed
        .bytes()
        .any(|b| b < 0x20 || b == 0x7f || b.is_ascii_whitespace())
    {
        return Err(ProtoError::InvalidArgument(
            "url must not contain control characters or whitespace".into(),
        ));
    }

    let (scheme, rest) = if trimmed.len() >= 8 && trimmed[..8].eq_ignore_ascii_case("https://") {
        ("https://", &trimmed[8..])
    } else if trimmed.len() >= 7 && trimmed[..7].eq_ignore_ascii_case("http://") {
        ("http://", &trimmed[7..])
    } else {
        return Err(ProtoError::InvalidArgument(
            "only http:// and https:// URLs are allowed".into(),
        ));
    };

    let authority_end = rest
        .find(['/', '?', '#'])
        .unwrap_or(rest.len());
    let authority = &rest[..authority_end];
    if authority.is_empty() {
        return Err(ProtoError::InvalidArgument("url missing host".into()));
    }
    if authority.contains('@') {
        return Err(ProtoError::InvalidArgument(
            "url must not contain embedded userinfo credentials".into(),
        ));
    }
    if authority.contains('\\') {
        return Err(ProtoError::InvalidArgument(
            "url authority contains invalid backslash".into(),
        ));
    }

    if let Some(after_open) = authority.strip_prefix('[') {
        let Some((ipv6, trailing)) = after_open.split_once(']') else {
            return Err(ProtoError::InvalidArgument(
                "url has unterminated IPv6 host".into(),
            ));
        };
        if ipv6.is_empty()
            || !ipv6
                .bytes()
                .all(|b| b.is_ascii_hexdigit() || matches!(b, b':' | b'.'))
        {
            return Err(ProtoError::InvalidArgument("invalid IPv6 host".into()));
        }
        if !trailing.is_empty() {
            let Some(port_str) = trailing.strip_prefix(':') else {
                return Err(ProtoError::InvalidArgument(
                    "invalid port after IPv6 host".into(),
                ));
            };
            validate_url_port(port_str)?;
        }
    } else {
        let (host, port_opt) = match authority.split_once(':') {
            Some((h, p)) => (h, Some(p)),
            None => (authority, None),
        };
        if host.is_empty()
            || host.starts_with('.')
            || host.ends_with('.')
            || host.contains("..")
        {
            return Err(ProtoError::InvalidArgument("invalid url host".into()));
        }
        if host.chars().any(|c| {
            c.is_ascii()
                && !(c.is_ascii_alphanumeric() || matches!(c, '-' | '.' | '_'))
        }) {
            return Err(ProtoError::InvalidArgument(
                "url host contains invalid characters".into(),
            ));
        }
        if let Some(port_str) = port_opt {
            validate_url_port(port_str)?;
        }
    }

    Ok(format!("{scheme}{rest}"))
}

fn validate_url_port(port_str: &str) -> Result<(), ProtoError> {
    if port_str.is_empty() || !port_str.bytes().all(|b| b.is_ascii_digit()) {
        return Err(ProtoError::InvalidArgument("invalid url port".into()));
    }
    let port: u16 = port_str
        .parse()
        .map_err(|_| ProtoError::InvalidArgument("url port out of range".into()))?;
    if port == 0 {
        return Err(ProtoError::InvalidArgument("url port must be > 0".into()));
    }
    Ok(())
}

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

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct NodeId(pub String);

impl NodeId {
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for NodeId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct WindowId(pub String);

impl WindowId {
    pub fn new() -> Self {
        Self(ulid::Ulid::new().to_string())
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl Default for WindowId {
    fn default() -> Self {
        Self::new()
    }
}

impl fmt::Display for WindowId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Platform {
    Linux,
    MacOS,
    IOS,
    Unknown,
}

impl Platform {
    pub fn current() -> Self {
        #[cfg(target_os = "linux")]
        {
            Self::Linux
        }
        #[cfg(target_os = "macos")]
        {
            Self::MacOS
        }
        #[cfg(target_os = "ios")]
        {
            Self::IOS
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "ios")))]
        {
            Self::Unknown
        }
    }
}

/// Release asset OS identifier matching GitHub Release filenames (`linux`, `darwin`).
pub fn current_os_name() -> &'static str {
    #[cfg(target_os = "linux")]
    {
        "linux"
    }
    #[cfg(target_os = "macos")]
    {
        "darwin"
    }
    #[cfg(target_os = "ios")]
    {
        "ios"
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "ios")))]
    {
        std::env::consts::OS
    }
}

/// Release asset CPU architecture identifier matching GitHub Release filenames (`x86_64`, `aarch64`).
pub fn current_arch() -> &'static str {
    match std::env::consts::ARCH {
        "x86_64" | "amd64" => "x86_64",
        "aarch64" | "arm64" => "aarch64",
        other => other,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct Capabilities {
    pub host: bool,
    pub client: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NodeInfo {
    pub node_id: NodeId,
    pub display_name: String,
    pub ed25519_pubkey: [u8; 32],
    pub x25519_pubkey: [u8; 32],
    pub platform: Platform,
    pub capabilities: Capabilities,
    pub online: bool,
    pub last_seen_unix: i64,
    pub lan_endpoints: Vec<String>,
    pub public_endpoints: Vec<String>,
    pub labels: BTreeMap<String, String>,
    pub relay_carrier: Option<String>,
    #[serde(default)]
    pub version: Option<String>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LabelPatch {
    pub set: BTreeMap<String, String>,
    pub remove: Vec<String>,
}

impl LabelPatch {
    pub fn apply(&self, target: &mut BTreeMap<String, String>) {
        for key in &self.remove {
            target.remove(key);
        }
        for (k, v) in &self.set {
            target.insert(k.clone(), v.clone());
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct TerminalSize {
    pub cols: u16,
    pub rows: u16,
}

impl Default for TerminalSize {
    fn default() -> Self {
        Self { cols: 80, rows: 24 }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum AgentStatus {
    Idle,
    Working,
    Waiting,
    Done,
    Error,
}

impl Default for AgentStatus {
    fn default() -> Self {
        Self::Idle
    }
}

/// Optional OSC 7501 sub-kind explaining why an agent is blocked/waiting.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum BlockedKind {
    Permission,
    Question,
    Auth,
}

/// Terminal task progress state (OSC 9;4).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ProgressState {
    Normal,
    Error,
    Indeterminate,
    Paused,
}

/// Structured terminal progress report (OSC 9;4).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct TerminalProgress {
    pub state: ProgressState,
    /// Percentage `0..=100` when determinate; `None` for indeterminate or unspecified.
    pub percent: Option<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct AgentInfo {
    pub status: AgentStatus,
    pub agent_name: Option<String>,
    pub summary: Option<String>,
    pub updated_at: i64,
    pub unread: bool,
    #[serde(default)]
    pub blocked_kind: Option<BlockedKind>,
    #[serde(default)]
    pub progress: Option<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WindowInfo {
    pub window_id: WindowId,
    pub node_id: NodeId,
    pub title: String,
    pub cwd: Option<String>,
    pub foreground_process: Option<String>,
    pub size: TerminalSize,
    pub active_controller: Option<NodeId>,
    pub agent: AgentInfo,
    #[serde(default)]
    pub progress: Option<TerminalProgress>,
    #[serde(default)]
    pub last_command_exit_code: Option<i32>,
    pub exited: bool,
    pub exit_code: Option<i32>,
    pub created_at: i64,
    pub last_activity_at: i64,
    pub labels: BTreeMap<String, String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum FileKind {
    File,
    Directory,
    Symlink,
    Other,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileEntry {
    pub name: String,
    pub path: String,
    pub kind: FileKind,
    pub size: u64,
    pub modified_unix: i64,
    pub mode: u32,
    pub symlink_target: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ListDirResult {
    pub requested_path: String,
    pub resolved_path: String,
    pub exists: bool,
    pub entries: Vec<FileEntry>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReadFileResult {
    pub path: String,
    pub offset: u64,
    pub total_size: u64,
    pub data: Vec<u8>,
    pub eof: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ConflictPolicy {
    Overwrite,
    Rename,
    Skip,
    Fail,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct UploadResult {
    pub final_path: String,
    pub bytes_written: u64,
    pub skipped: bool,
}

/// Logical lane ID separating traffic classes and driving strict 4-level priority
/// queuing (P0 > P1 > P2 > P3) on WSS and direct TCP carriers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct LaneId(pub u16);

impl LaneId {
    pub const HANDSHAKE: Self = Self(0);
    pub const CONTROL: Self = Self(1);
    pub const EVENTS: Self = Self(2);
    pub const TERMINAL_BASE: u16 = 16;
    pub const TERMINAL_SLOTS: u16 = 240; // lanes 16..255
    pub const FILE_BASE: u16 = 256;
    pub const FILE_SLOTS: u16 = 256; // lanes 256..511

    pub fn for_window(window_id: &WindowId) -> Self {
        let mut h: u32 = 2166136261;
        for b in window_id.0.as_bytes() {
            h ^= *b as u32;
            h = h.wrapping_mul(16777619);
        }
        Self(Self::TERMINAL_BASE + (h as u16 % Self::TERMINAL_SLOTS))
    }

    pub fn for_transfer(transfer_id: u64) -> Self {
        Self(Self::FILE_BASE + (transfer_id as u16 % Self::FILE_SLOTS))
    }

    /// Lower number = higher priority on TCP/WSS priority queues.
    pub fn priority(&self) -> u8 {
        match self.0 {
            0 | 1 => 0,     // P0: Handshake, Control RPC, Keyboard Input
            16..=255 => 1,  // P1: Terminal Output Streams
            2..=15 => 2,    // P2: State Event Stream
            _ => 3,         // P3: File Transfers
        }
    }
}

/// L2 Wire messages exchanged between a Node and `nyaterminal-relay`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum RelayWire {
    AuthHello {
        protocol_version: u16,
        node_id: NodeId,
        ed25519_pubkey: [u8; 32],
        x25519_pubkey: [u8; 32],
        timestamp: i64,
        signature: Vec<u8>,
        lan_endpoints: Vec<String>,
        capabilities: Capabilities,
        platform: Platform,
        carrier: String,
        #[serde(default)]
        version: String,
    },
    AuthAck {
        ok: bool,
        error: Option<String>,
        directory: Vec<NodeInfo>,
    },
    DirectoryUpdate {
        nodes: Vec<NodeInfo>,
    },
    NodeRevoked {
        node_id: NodeId,
    },
    UpdateEndpoints {
        lan_endpoints: Vec<String>,
    },
    PatchNodeLabels {
        node_id: NodeId,
        patch: LabelPatch,
    },
    Ping {
        nonce: u64,
        ts_ms: u64,
    },
    Pong {
        nonce: u64,
        ts_ms: u64,
    },
    /// Blind E2EE forwarding envelope. Relay reads only routing header and lane priority.
    RelayEnvelope {
        src_node: NodeId,
        dst_node: NodeId,
        lane: LaneId,
        payload: Vec<u8>,
    },
    RelayDeliveryError {
        dst_node: NodeId,
        reason: String,
    },
}

/// L3 End-to-End Encrypted Session packet (node <-> node, opaque to relay).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum E2eePacket {
    HandshakeInit {
        session_id: u64,
        initiator_node: NodeId,
        noise_msg: Vec<u8>,
    },
    HandshakeResp {
        session_id: u64,
        responder_node: NodeId,
        noise_msg: Vec<u8>,
    },
    /// Ciphertext produced by Noise StatelessTransportState using explicit `nonce`.
    Cipher {
        session_id: u64,
        nonce: u64,
        ciphertext: Vec<u8>,
    },
    /// Keepalive / path probe for seamless Direct <-> Relay migration.
    SessionPing {
        session_id: u64,
        nonce: u64,
    },
    SessionPong {
        session_id: u64,
        nonce: u64,
    },
}

/// Plaintext payload inside `E2eePacket::Cipher`, carrying per-lane reliability metadata.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LaneFrame {
    pub lane: LaneId,
    pub lane_seq: u64,
    pub lane_ack: u64,
    pub body: LaneBody,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum LaneBody {
    AckOnly,
    App(AppMessage),
}

/// L4 Application-layer messages exchanged between a Client and a `nyaterminald` Host.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum AppMessage {
    RpcRequest {
        req_id: u64,
        op: RpcOp,
    },
    RpcResponse {
        req_id: u64,
        result: Result<RpcValue, ProtoError>,
    },
    TerminalAttach {
        window_id: WindowId,
        cols: u16,
        rows: u16,
        last_seq: Option<u64>,
        resume_epoch: Option<u64>,
        take_control: bool,
    },
    TerminalDetach {
        window_id: WindowId,
    },
    TerminalInput {
        window_id: WindowId,
        data: Vec<u8>,
    },
    TerminalResize {
        window_id: WindowId,
        cols: u16,
        rows: u16,
        take_control: bool,
    },
    TerminalCredit {
        window_id: WindowId,
        credits: u32,
    },
    TerminalSnapshot {
        window_id: WindowId,
        epoch: u64,
        seq: u64,
        resize_gen: u64,
        cols: u16,
        rows: u16,
        active_controller: Option<NodeId>,
        init_vt_bytes: Vec<u8>,
        resync: bool,
    },
    TerminalData {
        window_id: WindowId,
        epoch: u64,
        seq_start: u64,
        seq_end: u64,
        bytes: Vec<u8>,
    },
    TerminalResizeMarker {
        window_id: WindowId,
        epoch: u64,
        seq: u64,
        resize_gen: u64,
        cols: u16,
        rows: u16,
        active_controller: Option<NodeId>,
    },
    TerminalClosed {
        window_id: WindowId,
        exit_code: Option<i32>,
    },
    EventPush(HostEvent),
    FileChunk {
        transfer_id: u64,
        offset: u64,
        data: Vec<u8>,
        eof: bool,
    },
    FileAbort {
        transfer_id: u64,
        reason: String,
    },
    /// Directed request from the active host window (e.g. remote `$BROWSER` -> `nyaterminald open`)
    /// asking ONLY the window's active controlling client to prompt the user to open an HTTP(S) URL.
    TerminalOpenUrl {
        window_id: WindowId,
        url: String,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum RpcOp {
    Ping,
    ListWindows,
    CreateWindow {
        cols: u16,
        rows: u16,
        cwd: Option<String>,
        command: Option<Vec<String>>,
        labels: BTreeMap<String, String>,
    },
    CloseWindow {
        window_id: WindowId,
    },
    PatchWindowLabels {
        window_id: WindowId,
        patch: LabelPatch,
    },
    AcknowledgeAgent {
        window_id: WindowId,
    },
    ReadHistory {
        window_id: WindowId,
        before_line: Option<usize>,
        max_lines: usize,
    },
    ListDir {
        path: String,
    },
    ReadFileRange {
        path: String,
        offset: u64,
        length: u32,
    },
    StartUpload {
        transfer_id: u64,
        path: String,
        total_size: u64,
        policy: ConflictPolicy,
    },
    FinishUpload {
        transfer_id: u64,
    },
    StartDownload {
        transfer_id: u64,
        path: String,
        offset: u64,
    },
    CancelTransfer {
        transfer_id: u64,
    },
    SubscribeEvents,
    GetHostInfo,
    PrepareUpgradeUpload {
        transfer_id: u64,
        filename: String,
        total_size: u64,
    },
    StartUpgrade(StartUpgradeRequest),
    CancelUpgrade,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum RpcValue {
    Pong,
    Windows(Vec<WindowInfo>),
    Window(WindowInfo),
    Ok,
    History {
        lines: Vec<String>,
        total_lines: usize,
    },
    Dir(ListDirResult),
    FileData(ReadFileResult),
    Upload(UploadResult),
    DownloadStarted {
        total_size: u64,
    },
    HostInfo(HostRuntimeInfo),
    UpgradeUploadPrepared {
        staged_path: String,
    },
    UpgradeStarted(StartUpgradeResponse),
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum HostEvent {
    WindowSnapshot { windows: Vec<WindowInfo> },
    WindowUpserted(WindowInfo),
    WindowRemoved { window_id: WindowId },
    AgentUpdated { window_id: WindowId, agent: AgentInfo },
    UpgradeProgress(DaemonUpgradeProgress),
    /// Directed open-URL request forwarded internally from `AppMessage::TerminalOpenUrl`
    /// (never broadcast via daemon `events_tx`).
    OpenUrl { window_id: WindowId, url: String },
}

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

/// HTTP Enrollment API payloads (shared between relay, nyaterminald, CLI, and Apple apps).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnrollRequest {
    pub node_id: NodeId,
    pub display_name: String,
    pub ed25519_pubkey_hex: String,
    pub x25519_pubkey_hex: String,
    pub platform: Platform,
    pub capabilities: Capabilities,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnrollResponse {
    pub enrollment_id: String,
    pub verification_code: String,
    pub approve_url: String,
    pub expires_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum EnrollStatusKind {
    Pending,
    Approved,
    Rejected,
    Expired,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnrollStatusResponse {
    pub status: EnrollStatusKind,
    pub node: Option<NodeInfo>,
}

/// Pre-authorized token enrollment payload used by server-generated `nyaterminald` install scripts.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TokenEnrollRequest {
    pub token: String,
    pub node_id: NodeId,
    pub display_name: String,
    pub ed25519_pubkey_hex: String,
    pub x25519_pubkey_hex: String,
    pub platform: Platform,
    pub capabilities: Capabilities,
    #[serde(default)]
    pub version: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TokenEnrollResponse {
    pub approved: bool,
    pub node: NodeInfo,
}

/// Public runtime version & protocol info exposed by `nyaterminal-relay` (`GET /api/version`).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct RelayVersionInfo {
    pub relay_version: String,
    pub protocol_version: u16,
    pub min_protocol_version: u16,
    pub default_update_source: UpdateSource,
}

/// Local IPC request sent by `nyaterminald` CLI subcommands over Unix socket.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum LocalIpcRequest {
    ReportAgent {
        window_id: WindowId,
        status: AgentStatus,
        agent_name: Option<String>,
        summary: Option<String>,
    },
    Status,
    /// Trigger zero-downtime in-place `execv` upgrade preserving all live PTYs and child processes.
    Upgrade {
        binary_path: Option<String>,
    },
    /// Delegate a channel self-update to the running daemon's `UpgradeController`.
    StartSelfUpdate {
        channel: Option<UpdateChannel>,
        source: Option<UpdateSource>,
        target_version: Option<String>,
        force: bool,
    },
    /// Query active/latest upgrade progress from the running daemon.
    UpgradeStatus,
    /// Gracefully shut down the running `nyaterminald` daemon (and its supervisor, if any).
    Shutdown,
    /// Request the window's active controlling client to prompt opening an external HTTP(S) URL.
    OpenUrl {
        window_id: WindowId,
        url: String,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum LocalIpcResponse {
    Ok,
    Status {
        node_id: NodeId,
        pid: u32,
        generation: u64,
        version: String,
        window_count: usize,
        lan_endpoints: Vec<String>,
        relay_connected: bool,
        relay_carrier: Option<String>,
    },
    UpgradeStarted(StartUpgradeResponse),
    UpgradeStatus(Option<DaemonUpgradeProgress>),
    Error(String),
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

pub fn encode_wire<T: Serialize>(value: &T) -> Result<Vec<u8>, ProtoError> {
    postcard::to_allocvec(value).map_err(|e| ProtoError::Codec(e.to_string()))
}

pub fn decode_wire<T: for<'de> Deserialize<'de>>(bytes: &[u8]) -> Result<T, ProtoError> {
    postcard::from_bytes(bytes).map_err(|e| ProtoError::Codec(e.to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_relay_wire_and_lane_priority() {
        let win = WindowId::new();
        let lane = LaneId::for_window(&win);
        assert_eq!(lane.priority(), 1);
        assert_eq!(LaneId::CONTROL.priority(), 0);
        assert_eq!(LaneId::EVENTS.priority(), 2);
        assert_eq!(LaneId::for_transfer(42).priority(), 3);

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
    }

    #[test]
    fn label_patch_semantics() {
        let mut labels = BTreeMap::new();
        labels.insert(LABEL_GROUP.into(), "old".into());
        labels.insert("extra".into(), "1".into());
        let mut patch = LabelPatch::default();
        patch.set.insert(LABEL_GROUP.into(), "backend".into());
        patch.remove.push("extra".into());
        patch.apply(&mut labels);
        assert_eq!(labels.get(LABEL_GROUP).map(String::as_str), Some("backend"));
        assert!(!labels.contains_key("extra"));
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

        // Dangerous schemes & malformed/spoofed authorities must be rejected.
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
            "https://",
            "https://.example.com",
            "https://example..com",
            "https://example.com:0/path",
            "https://example.com:99999/path",
            "https://[::1/bad",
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

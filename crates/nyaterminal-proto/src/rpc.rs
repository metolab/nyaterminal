use crate::{
    AgentAttachment, AgentHostEvent, AgentInfo, AgentProviderId, AgentQuotaState, AgentSessionId,
    AgentSessionInfo, AgentSessionSnapshot, AgentStatus, Capabilities, ConflictPolicy,
    DaemonUpgradeProgress, FileEntry, HostRuntimeInfo, InteractionReply, LabelPatch, LaneId,
    ListDirResult, NodeId, NodeInfo, Platform, ProtoError, ProviderAvailability, ReadFileResult,
    RollbackNotice, SequencedAgentEvent, StartUpgradeRequest, StartUpgradeResponse, UpdateChannel,
    UpdateSource, UpgradeArchiveFormat, UploadResult, WindowId, WindowInfo,
};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

/// L4 Application-layer messages exchanged between a Client and a `nyaterminald` Host.
/// NOTE: New variants MUST be appended at the end to preserve postcard compatibility with v3 peers.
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
    // --- Protocol v4 additions ---
    /// End-to-end encrypted cumulative ACKs for unidirectional lanes (prevents unacked buffer retention).
    LaneAckBatch {
        acks: Vec<(LaneId, u64)>,
    },
    // --- Native Agent Session additions (appended for postcard compatibility) ---
    AgentHostEventPush(AgentHostEvent),
    AgentSessionAttach {
        session_id: AgentSessionId,
        resume_epoch: Option<u64>,
        last_seq: Option<u64>,
    },
    AgentSessionDetach {
        session_id: AgentSessionId,
    },
    AgentSessionCredit {
        session_id: AgentSessionId,
        credits: u32,
    },
    AgentSessionSnapshot {
        session_id: AgentSessionId,
        snapshot: Box<AgentSessionSnapshot>,
        resync: bool,
    },
    AgentSessionEvents {
        session_id: AgentSessionId,
        epoch: u64,
        events: Vec<SequencedAgentEvent>,
    },
    AgentSessionClosed {
        session_id: AgentSessionId,
        reason: Option<String>,
    },
}

/// NOTE: New variants MUST be appended at the end to preserve postcard compatibility with v3 peers.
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
    // --- Protocol v4 additions ---
    ListDirV2 {
        path: String,
        max_entries: u32,
    },
    ReadFileRangeV2 {
        path: String,
        offset: u64,
        length: u32,
        /// Optional root directory that the canonicalized target path must stay within (blocks symlink escapes).
        confined_root: Option<String>,
    },
    StartUploadV2 {
        transfer_id: u64,
        path: String,
        total_size: u64,
        policy: ConflictPolicy,
    },
    CreateDir {
        path: String,
    },
    GetHostInfoV2,
    StartUpgradeStagedV2 {
        transfer_id: u64,
        format: UpgradeArchiveFormat,
        target_version: Option<String>,
        expected_sha256: Option<String>,
        manifest_json: Option<Vec<u8>>,
        manifest_sig: Option<Vec<u8>>,
        channel: Option<UpdateChannel>,
        force: bool,
        allow_unsigned: bool,
    },
    // --- Native Agent Session RPCs (appended for postcard compatibility) ---
    ListAgentProviders,
    ListAgentSessions,
    CreateAgentSession {
        provider: AgentProviderId,
        cwd: Option<String>,
        model: Option<String>,
        mode: Option<String>,
        effort: Option<String>,
        resume_external_id: Option<String>,
        labels: BTreeMap<String, String>,
    },
    CloseAgentSession {
        session_id: AgentSessionId,
    },
    PatchAgentSessionLabels {
        session_id: AgentSessionId,
        patch: LabelPatch,
    },
    AcknowledgeAgentSession {
        session_id: AgentSessionId,
    },
    SendAgentPrompt {
        session_id: AgentSessionId,
        text: String,
        attachments: Vec<AgentAttachment>,
        steer: bool,
    },
    RespondAgentInteraction {
        session_id: AgentSessionId,
        reply: InteractionReply,
    },
    SetAgentConfig {
        session_id: AgentSessionId,
        option_id: String,
        value: String,
    },
    CancelAgentTurn {
        session_id: AgentSessionId,
        subagent_node_id: Option<String>,
    },
    RefreshAgentQuota {
        session_id: Option<AgentSessionId>,
        provider: AgentProviderId,
    },
    SubscribeAgentSessions,
}

/// NOTE: New variants MUST be appended at the end to preserve postcard compatibility with v3 peers.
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
    // --- Protocol v4 additions ---
    DirV2 {
        requested_path: String,
        resolved_path: String,
        exists: bool,
        entries: Vec<FileEntry>,
        truncated: bool,
    },
    UploadStarted {
        skipped: bool,
        final_path: String,
    },
    HostInfoV2 {
        info: HostRuntimeInfo,
        last_rollback: Option<RollbackNotice>,
    },
    // --- Native Agent Session RPC values (appended for postcard compatibility) ---
    AgentProviders(Vec<ProviderAvailability>),
    AgentSessions(Vec<AgentSessionInfo>),
    AgentSession(AgentSessionInfo),
    AgentQuota(AgentQuotaState),
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum HostEvent {
    WindowSnapshot {
        windows: Vec<WindowInfo>,
    },
    WindowUpserted(WindowInfo),
    WindowRemoved {
        window_id: WindowId,
    },
    AgentUpdated {
        window_id: WindowId,
        agent: AgentInfo,
    },
    UpgradeProgress(DaemonUpgradeProgress),
    /// Directed open-URL request forwarded internally from `AppMessage::TerminalOpenUrl`
    /// (never broadcast via daemon `events_tx`).
    OpenUrl {
        window_id: WindowId,
        url: String,
    },
}

/// HTTP Enrollment API payloads (JSON — shared between relay, nyaterminald, CLI, and Apple apps).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EnrollRequest {
    pub node_id: NodeId,
    pub display_name: String,
    pub ed25519_pubkey_hex: String,
    pub x25519_pubkey_hex: String,
    pub platform: Platform,
    pub capabilities: Capabilities,
    /// Optional Ed25519 proof-of-possession signature (v4 clients populate this).
    #[serde(default)]
    pub pop_signature_hex: Option<String>,
    #[serde(default)]
    pub timestamp_unix: Option<i64>,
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
    /// Optional Ed25519 proof-of-possession signature binding `(token, node_id, ed25519, x25519, ts)`.
    #[serde(default)]
    pub pop_signature_hex: Option<String>,
    #[serde(default)]
    pub timestamp_unix: Option<i64>,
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
/// NOTE: New variants MUST be appended at the end for rolling-upgrade IPC compatibility.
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
    // --- v0.4.0 IPC additions ---
    StartSelfUpdateV2 {
        channel: Option<UpdateChannel>,
        source: Option<UpdateSource>,
        target_version: Option<String>,
        force: bool,
        insecure: Option<bool>,
    },
    StatusV2,
    // --- v0.4.1 IPC additions ---
    /// Gracefully shut down the daemon and clear persisted cold-restart session metadata.
    ShutdownAndClear,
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
    // --- v0.4.0 IPC additions ---
    StatusV2 {
        node_id: NodeId,
        pid: u32,
        generation: u64,
        version: String,
        window_count: usize,
        lan_endpoints: Vec<String>,
        relay_connected: bool,
        relay_carrier: Option<String>,
        last_rollback: Option<RollbackNotice>,
    },
}

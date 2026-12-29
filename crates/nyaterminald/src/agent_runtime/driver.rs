//! Vendor-agnostic Agent Driver contract.
//!
//! Each provider (`providers/agy`, `providers/claude`, `providers/codex`) owns
//! its protocol framing, binary invocation, subagent enrichment, and quota
//! queries, and emits strictly canonical [`DriverEvent`] values.

use nyaterminal_proto::{
    AgentAttachment, AgentBlockKind, AgentCapabilities, AgentConfigOption, AgentMessageRole,
    AgentProviderId, AgentQuotaState, AgentSlashCommand, AgentStatus, AgentTimelineItem,
    AgentUsageState, BlockedKind, InteractionReply, PendingInteraction, ProviderAvailability,
    SubagentInfo, ToolDiff,
};
use std::path::PathBuf;
use tokio::sync::{mpsc, oneshot};

/// Configuration passed from `HostManager` to a vendor driver at launch time.
#[derive(Debug, Clone)]
pub struct DriverLaunchConfig {
    pub provider: AgentProviderId,
    pub cwd: String,
    pub model: Option<String>,
    pub mode: Option<String>,
    pub effort: Option<String>,
    pub resume_external_id: Option<String>,
    /// Optional binary override (primarily used by tests & mock providers).
    pub binary_override: Option<PathBuf>,
}

/// Commands routed from `AgentSessionActor` into a running vendor driver task.
#[derive(Debug)]
pub enum DriverCommand {
    SendPrompt {
        text: String,
        attachments: Vec<AgentAttachment>,
        steer: bool,
        reply: oneshot::Sender<Result<(), String>>,
    },
    RespondInteraction {
        reply_payload: InteractionReply,
        reply: oneshot::Sender<Result<(), String>>,
    },
    SetConfig {
        option_id: String,
        value: String,
        reply: oneshot::Sender<Result<(), String>>,
    },
    CancelTurn {
        subagent_node_id: Option<String>,
        reply: oneshot::Sender<Result<(), String>>,
    },
    RefreshQuota {
        reply: oneshot::Sender<Result<AgentQuotaState, String>>,
    },
    Shutdown,
}

/// Canonical events emitted by a vendor driver into `AgentSessionActor`.
#[derive(Debug, Clone)]
pub enum DriverEvent {
    /// Initial handshake / session bootstrap metadata.
    SessionReady {
        external_session_id: Option<String>,
        title: Option<String>,
        capabilities: AgentCapabilities,
        config_options: Vec<AgentConfigOption>,
        commands: Vec<AgentSlashCommand>,
    },
    /// Emitted in-order on `event_tx` immediately when the driver accepts a user prompt
    /// (strictly ordered before any turn output so timeline ordering never races).
    UserPromptAccepted { text: String, steer: bool },
    /// Upsert a full timeline item (message, tool call, plan, notice).
    ItemUpsert(AgentTimelineItem),
    /// Append incremental text/thinking delta to an existing or newly created message item.
    MessageAppend {
        item_id: String,
        node_id: String,
        role: AgentMessageRole,
        kind: AgentBlockKind,
        delta: String,
        finished: bool,
    },
    /// Append incremental stdout/stderr/result delta to an existing tool call item.
    ToolOutputAppend {
        call_id: String,
        node_id: String,
        delta: String,
    },
    /// Attach or update structured diff on an existing tool call item.
    ToolDiffUpdated { call_id: String, diff: ToolDiff },
    /// Upsert a subagent node in the session's subagent tree.
    SubagentUpsert(SubagentInfo),
    /// Provider requests interactive user action (permission, question, plan approval, elicitation).
    InteractionRequested(PendingInteraction),
    /// Previously requested interaction has been resolved or superseded.
    InteractionResolved { request_id: String },
    /// Updated context/token usage telemetry.
    UsageUpdated(AgentUsageState),
    /// Updated account-level quota buckets (5h/7d/credits).
    QuotaUpdated(AgentQuotaState),
    /// Updated dynamic configuration options (model, effort, mode, ...).
    ConfigOptionsUpdated(Vec<AgentConfigOption>),
    /// Updated slash command catalog.
    CommandsUpdated(Vec<AgentSlashCommand>),
    /// Session title / external ID / status transition.
    StatusChanged {
        status: AgentStatus,
        blocked_kind: Option<BlockedKind>,
        summary: Option<String>,
        title: Option<String>,
        external_session_id: Option<String>,
    },
    /// Predicted next-prompt suggestions after turn completion.
    PromptSuggestionsUpdated(Vec<String>),
    /// Non-fatal runtime error message surfaced to the user timeline.
    Error { message: String },
    /// Driver process terminated cleanly or unexpectedly.
    Exited { reason: Option<String> },
}

/// Running handle returned by a provider driver upon spawn.
pub struct DriverHandle {
    pub cmd_tx: mpsc::Sender<DriverCommand>,
    pub event_rx: mpsc::Receiver<DriverEvent>,
    pub child_pid: Option<u32>,
}

/// Resolves a provider executable using (1) explicit override, (2) environment
/// override (`NYATERMINAL_<PROVIDER>_BIN`), or (3) `$PATH` + common install dirs.
pub fn resolve_provider_binary(
    provider: AgentProviderId,
    override_path: Option<&PathBuf>,
) -> Option<PathBuf> {
    if let Some(p) = override_path
        && p.exists()
    {
        return Some(p.clone());
    }
    let env_key = match provider {
        AgentProviderId::Agy => "NYATERMINAL_AGY_BIN",
        AgentProviderId::Claude => "NYATERMINAL_CLAUDE_BIN",
        AgentProviderId::Codex => "NYATERMINAL_CODEX_BIN",
    };
    if let Ok(raw) = std::env::var(env_key) {
        let p = PathBuf::from(raw.trim());
        if p.exists() {
            return Some(p);
        }
    }
    find_in_path_or_standard_dirs(provider.default_binary_name())
}

fn find_in_path_or_standard_dirs(binary: &str) -> Option<PathBuf> {
    if let Some(path_var) = std::env::var_os("PATH") {
        for dir in std::env::split_paths(&path_var) {
            let candidate = dir.join(binary);
            if is_executable(&candidate) {
                return Some(candidate);
            }
        }
    }
    // Common user-local install directories (e.g. ~/.local/bin, /opt/homebrew/bin)
    let mut extras: Vec<PathBuf> = vec![
        PathBuf::from("/opt/homebrew/bin"),
        PathBuf::from("/usr/local/bin"),
    ];
    if let Some(home) = dirs::home_dir() {
        extras.insert(0, home.join(".local/bin"));
        extras.push(home.join(".npm-global/bin"));
        extras.push(home.join(".cargo/bin"));
    }
    for dir in extras {
        let candidate = dir.join(binary);
        if is_executable(&candidate) {
            return Some(candidate);
        }
    }
    None
}

#[cfg(unix)]
fn is_executable(path: &std::path::Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path)
        .map(|m| m.is_file() && (m.permissions().mode() & 0o111 != 0))
        .unwrap_or(false)
}

#[cfg(not(unix))]
fn is_executable(path: &std::path::Path) -> bool {
    path.is_file()
}

/// Probes whether a provider binary exists and optionally reads its `--version`.
pub async fn probe_provider_availability(
    provider: AgentProviderId,
    override_path: Option<&PathBuf>,
) -> ProviderAvailability {
    let Some(bin) = resolve_provider_binary(provider, override_path) else {
        return ProviderAvailability {
            provider,
            installed: false,
            binary_path: None,
            version: None,
            detail: Some(format!(
                "`{}` not found in PATH",
                provider.default_binary_name()
            )),
        };
    };

    let version_bin = bin.clone();
    let version = tokio::time::timeout(
        std::time::Duration::from_secs(3),
        tokio::process::Command::new(&version_bin)
            .arg("--version")
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .kill_on_drop(true)
            .output(),
    )
    .await
    .ok()
    .and_then(|res| res.ok())
    .and_then(|out| {
        let text = String::from_utf8_lossy(&out.stdout);
        let first = text.lines().next().map(str::trim).filter(|s| !s.is_empty());
        if let Some(v) = first {
            Some(v.to_string())
        } else {
            let err = String::from_utf8_lossy(&out.stderr);
            err.lines()
                .next()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
        }
    });

    ProviderAvailability {
        provider,
        installed: true,
        binary_path: Some(bin.display().to_string()),
        version,
        detail: None,
    }
}

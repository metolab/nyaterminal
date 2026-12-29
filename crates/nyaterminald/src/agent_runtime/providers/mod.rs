//! Vendor provider registry and factory.
//!
//! This module is the ONLY place in `nyaterminald` that dispatches on
//! [`AgentProviderId`]. All core runtime, actor, persistence, and UI layers
//! operate strictly on canonical types.

pub mod acp;
pub mod agy;
pub mod claude;
pub mod codex;

use crate::agent_runtime::driver::{DriverHandle, DriverLaunchConfig, probe_provider_availability};
use anyhow::Result;
use nyaterminal_proto::{AgentProviderId, AgentQuotaState, ProviderAvailability};
use std::path::PathBuf;

/// Spawns the vendor driver for `cfg.provider`.
pub async fn spawn_provider_driver(cfg: DriverLaunchConfig) -> Result<DriverHandle> {
    match cfg.provider {
        AgentProviderId::Agy => agy::spawn(cfg).await,
        AgentProviderId::Claude => claude::spawn(cfg).await,
        AgentProviderId::Codex => codex::spawn(cfg).await,
    }
}

/// Probes availability of all supported coding-agent providers on this host.
pub async fn list_provider_availability() -> Vec<ProviderAvailability> {
    let (agy_avail, claude_avail, codex_avail) = tokio::join!(
        probe_provider_availability(AgentProviderId::Agy, None),
        probe_provider_availability(AgentProviderId::Claude, None),
        probe_provider_availability(AgentProviderId::Codex, None),
    );
    vec![agy_avail, claude_avail, codex_avail]
}

/// Standalone account quota query when no specific session is targeted.
pub async fn fetch_provider_quota(
    provider: AgentProviderId,
    binary_override: Option<&PathBuf>,
) -> Result<AgentQuotaState> {
    match provider {
        AgentProviderId::Agy => agy::fetch_quota(binary_override).await,
        AgentProviderId::Claude => claude::fetch_quota_standalone().await,
        AgentProviderId::Codex => codex::fetch_quota(binary_override).await,
    }
}

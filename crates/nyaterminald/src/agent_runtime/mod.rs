//! First-class Native Agent Session runtime inside `nyaterminald`.
//!
//! Layered strictly into:
//! - [`driver`]: vendor-agnostic command/event contract & binary discovery
//! - [`jsonrpc`]: reusable async NDJSON / JSON-RPC 2.0 stdio transport
//! - [`state`]: pure deterministic session state machine + atomic snapshots
//! - [`actor`]: single-actor event loop + credit-gated subscriber streaming
//! - [`providers`]: isolated per-vendor implementations (`acp`, `agy`, `claude`, `codex`)

pub mod actor;
pub mod driver;
pub mod jsonrpc;
pub mod providers;
pub mod state;

pub use actor::{
    AgentPersistMeta, AgentSessionCommand, AgentSessionHandle, run_agent_session_actor,
};
pub use driver::{DriverCommand, DriverEvent, DriverHandle, DriverLaunchConfig};
pub use providers::{fetch_provider_quota, list_provider_availability, spawn_provider_driver};
pub use state::AgentSessionState;

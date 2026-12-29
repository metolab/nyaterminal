pub mod fast_path;
pub mod ffi;
pub mod fleet;
pub mod logging;
pub mod peer;

uniffi::setup_scaffolding!();

pub use fleet::{
    AgentAlert, DownloadedReleaseBundle, FleetEngine, FleetNodeState, FleetSnapshot, FleetUpdate,
    default_client_data_dir, load_or_create_client_identity,
};
pub use logging::{export_core_logs, init_core_logging, set_core_log_forwarder};
pub use peer::{AgentStreamEvent, PeerClient, PeerRuntimeHooks, TerminalStreamEvent};

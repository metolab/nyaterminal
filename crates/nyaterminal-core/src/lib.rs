pub mod fast_path;
pub mod ffi;
pub mod fleet;
pub mod peer;

uniffi::setup_scaffolding!();

pub use fleet::{
    default_client_data_dir, load_or_create_client_identity, AgentAlert, DownloadedReleaseBundle,
    FleetEngine, FleetNodeState, FleetSnapshot, FleetUpdate,
};
pub use peer::{PeerClient, TerminalStreamEvent};

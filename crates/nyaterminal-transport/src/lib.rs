pub mod direct;
pub mod e2ee;
pub mod framing;
pub mod relay_client;
pub mod tls;
pub mod updates;

pub use direct::{dial_direct, CarrierKind, DirectPeerConn, DirectServer, TransportError};
pub use e2ee::{E2eeError, E2eeSession, PendingInitiator};
pub use framing::{read_length_prefixed, write_length_prefixed, PriorityQueue};
pub use relay_client::{connect_relay, parse_relay_url, parse_socket_addrs, RelayConnectConfig, RelayConnection};
pub use tls::{
    build_rustls_client_config, build_rustls_server_config, discover_lan_endpoints,
    ensure_crypto_provider, generate_self_signed_cert,
};
pub use updates::{
    build_update_http_client, cached_fast_mirror, download_verified_asset_bytes,
    download_verified_asset_to_file, fetch_verified_manifest, sha256_file_hex, MirrorKind,
    UpdateFetchError, VerifiedManifestBundle,
};

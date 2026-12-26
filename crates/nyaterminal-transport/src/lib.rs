pub mod direct;
pub mod e2ee;
pub mod framing;
pub mod proxy;
pub mod relay_client;
pub mod tls;
#[cfg(feature = "updates")]
pub mod updates;

pub use direct::{CarrierKind, DirectPeerConn, DirectServer, TransportError, dial_direct};
pub use e2ee::{E2eeError, E2eeSession, PendingInitiator, PendingRekey};
pub use framing::{
    ByteSized, MAX_FRAME_LEN, MAX_HANDSHAKE_FRAME_LEN, PriorityQueue, read_length_prefixed,
    read_length_prefixed_with_limit, write_lane_frame, write_length_prefixed,
};
pub use relay_client::{
    AUTH_NONCE_HEADER, RelayConnectConfig, RelayConnection, connect_relay,
    connect_relay_with_trust, normalize_relay_host, parse_relay_url, parse_socket_addrs,
};
#[cfg(feature = "server-tls")]
pub use tls::generate_self_signed_cert;
pub use tls::{
    TlsTrustMode, build_rustls_client_config, build_rustls_client_config_with_trust,
    build_rustls_server_config, discover_lan_endpoints, ensure_crypto_provider,
};
#[cfg(feature = "updates")]
pub use updates::{
    MirrorKind, UpdateFetchError, VerifiedManifestBundle, build_update_http_client,
    cached_fast_mirror, clear_sticky_mirror, download_verified_asset_bytes,
    download_verified_asset_to_file, fetch_verified_manifest, sha256_file_hex,
    sha256_file_hex_async,
};

/// Computes the raw 32-byte SHA-256 digest of `data`.
pub fn sha256_bytes(data: &[u8]) -> [u8; 32] {
    use sha2::{Digest, Sha256};
    Sha256::digest(data).into()
}

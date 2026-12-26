use ed25519_dalek::{Signature, Signer, SigningKey, VerifyingKey};
use nyaterminal_proto::{
    Capabilities, ChannelManifest, MANIFEST_SCHEMA_VERSION, NodeId, Platform, parse_semver,
};
use parking_lot::Mutex;
use rand::RngCore;
use rand::rngs::OsRng;
use serde::{Deserialize, Serialize};
use snow::StatelessTransportState;
use std::collections::{HashMap, VecDeque};
use std::fs;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};
use thiserror::Error;
use x25519_dalek::{PublicKey as X25519Public, StaticSecret as X25519Secret};
use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

pub const NOISE_PARAMS: &str = "Noise_IK_25519_ChaChaPoly_BLAKE2s";
const MAX_NOISE_MSG: usize = 65535;
const AEAD_TAG_LEN: usize = 16;
const REPLAY_WINDOW_SIZE: u64 = 4096;
const MAX_CHUNKS_PER_FRAME: usize = 256; // ~15 MiB ceiling
const MAX_SIG_LINES: usize = 16;

// Protocol v4 partitioned 64-bit nonce layout:
// bits 62..63 = priority (0..=3), bits 0..61 = local_seq (1..=MAX_LOCAL_SEQ).
// Guarantees globally disjoint nonces per priority under the same Noise key,
// never colliding with u64::MAX (Noise §5.1 reserved value).
pub const PRIORITY_NONCE_SHIFT: u32 = 62;
pub const LOCAL_SEQ_MASK: u64 = (1u64 << PRIORITY_NONCE_SHIFT) - 1;
pub const MAX_LOCAL_SEQ: u64 = LOCAL_SEQ_MASK - 1;

const V4_INNER_HDR_LEN: usize = 17; // [flags: u8, frame_base_nonce: u64, chunk_idx: u32, total_chunks: u32]
const V4_SINGLE_CHUNK_TAG: u8 = 2;
const V4_MULTI_CHUNK_TAG: u8 = 3;
const V4_STACK_SCRATCH_MAX: usize = 4096;

/// Recommended rekey thresholds for v4 sessions (post-compromise security + key wearout bound).
pub const REKEY_BYTES_THRESHOLD: u64 = 1024 * 1024 * 1024; // 1 GiB
pub const REKEY_AGE_SECS: u64 = 3600; // 1 hour
pub const REKEY_FRAMES_THRESHOLD: u64 = 1u64 << 28;

#[derive(Debug, Error)]
pub enum CryptoError {
    #[error("invalid key material: {0}")]
    InvalidKey(String),
    #[error("signature verification failed")]
    SignatureInvalid,
    #[error("noise error: {0}")]
    Noise(String),
    #[error("replay or stale nonce: {0}")]
    ReplayNonce(u64),
    #[error("replayed handshake ephemeral key")]
    HandshakeReplay,
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("serialization error: {0}")]
    Serde(#[from] serde_json::Error),
}

#[derive(Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
struct StoredIdentity {
    ed25519_secret_hex: String,
    x25519_secret_hex: String,
}

struct NodeIdentityInner {
    signing: SigningKey,
    x25519_secret: Zeroizing<[u8; 32]>,
    x25519_public: [u8; 32],
    node_id: NodeId,
}

/// Long-term cryptographic identity of a node (Ed25519 signing + X25519 Noise static key).
/// Backed by `Arc` so cloning shares the zeroize-on-drop key container without duplicating
/// raw secret bytes across the heap.
#[derive(Clone)]
pub struct NodeIdentity {
    inner: Arc<NodeIdentityInner>,
}

impl std::fmt::Debug for NodeIdentity {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("NodeIdentity")
            .field("node_id", &self.inner.node_id)
            .field("ed25519_pubkey", &hex::encode(self.ed25519_pubkey()))
            .field("x25519_pubkey", &hex::encode(self.inner.x25519_public))
            .finish()
    }
}

impl NodeIdentity {
    pub fn generate() -> Self {
        let mut ed_seed = Zeroizing::new([0u8; 32]);
        OsRng.fill_bytes(&mut *ed_seed);
        let signing = SigningKey::from_bytes(&ed_seed);
        let mut x_seed = Zeroizing::new([0u8; 32]);
        OsRng.fill_bytes(&mut *x_seed);
        let x_secret = X25519Secret::from(*x_seed);
        let x_pub = X25519Public::from(&x_secret);
        let node_id = derive_node_id(signing.verifying_key().as_bytes());
        Self {
            inner: Arc::new(NodeIdentityInner {
                signing,
                x25519_secret: x_seed,
                x25519_public: x_pub.to_bytes(),
                node_id,
            }),
        }
    }

    pub fn from_secrets(mut ed25519_secret: [u8; 32], mut x25519_secret: [u8; 32]) -> Self {
        let signing = SigningKey::from_bytes(&ed25519_secret);
        ed25519_secret.zeroize();
        let x_secret = X25519Secret::from(x25519_secret);
        let x_pub = X25519Public::from(&x_secret);
        let x_zeroized = Zeroizing::new(x25519_secret);
        x25519_secret.zeroize();
        let node_id = derive_node_id(signing.verifying_key().as_bytes());
        Self {
            inner: Arc::new(NodeIdentityInner {
                signing,
                x25519_secret: x_zeroized,
                x25519_public: x_pub.to_bytes(),
                node_id,
            }),
        }
    }

    pub fn load_or_create(path: &Path) -> Result<Self, CryptoError> {
        match fs::read_to_string(path) {
            Ok(text) => {
                let text = Zeroizing::new(text);
                check_and_tighten_identity_permissions(path);
                Self::from_secret_json(&text)
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                let id = Self::generate();
                match id.save_exclusive(path) {
                    Ok(()) => Ok(id),
                    Err(CryptoError::Io(io_err))
                        if io_err.kind() == std::io::ErrorKind::AlreadyExists =>
                    {
                        // Another process won the race; load the winning identity.
                        let text = Zeroizing::new(fs::read_to_string(path)?);
                        check_and_tighten_identity_permissions(path);
                        Self::from_secret_json(&text)
                    }
                    Err(err) => Err(err),
                }
            }
            Err(e) => Err(CryptoError::Io(e)),
        }
    }

    /// Atomically persists the identity to `path` with strict `0o600` permissions, `fsync`,
    /// and atomic rename so crashes never truncate or expose private keys.
    pub fn save(&self, path: &Path) -> Result<(), CryptoError> {
        self.write_atomic(path, false)
    }

    fn save_exclusive(&self, path: &Path) -> Result<(), CryptoError> {
        self.write_atomic(path, true)
    }

    fn write_atomic(&self, path: &Path, exclusive: bool) -> Result<(), CryptoError> {
        let parent = path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or_else(|| Path::new("."));
        ensure_private_dir(parent)?;

        let ed_raw = Zeroizing::new(self.inner.signing.to_bytes());
        let stored = StoredIdentity {
            ed25519_secret_hex: hex::encode(*ed_raw),
            x25519_secret_hex: hex::encode(*self.inner.x25519_secret),
        };
        let json = Zeroizing::new(serde_json::to_string_pretty(&stored)?);

        let file_name = path
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("identity.json");
        let tmp_path = parent.join(format!(".{file_name}.tmp.{}", ulid::Ulid::new()));

        let write_res: Result<(), std::io::Error> = (|| {
            use std::io::Write;
            let mut opts = fs::OpenOptions::new();
            opts.create_new(true).write(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
            }
            let mut file = opts.open(&tmp_path)?;
            file.write_all(json.as_bytes())?;
            file.sync_all()?;
            drop(file);

            if exclusive {
                #[cfg(unix)]
                {
                    fs::hard_link(&tmp_path, path)?;
                    let _ = fs::remove_file(&tmp_path);
                }
                #[cfg(not(unix))]
                {
                    if path.exists() {
                        return Err(std::io::Error::new(
                            std::io::ErrorKind::AlreadyExists,
                            "identity file already exists",
                        ));
                    }
                    fs::rename(&tmp_path, path)?;
                }
            } else {
                fs::rename(&tmp_path, path)?;
            }

            #[cfg(unix)]
            if let Ok(dir) = fs::File::open(parent) {
                let _ = dir.sync_all();
            }
            Ok(())
        })();

        if let Err(e) = write_res {
            let _ = fs::remove_file(&tmp_path);
            return Err(CryptoError::Io(e));
        }
        Ok(())
    }

    pub fn to_secret_json(&self) -> Result<String, CryptoError> {
        let ed_raw = Zeroizing::new(self.inner.signing.to_bytes());
        let stored = StoredIdentity {
            ed25519_secret_hex: hex::encode(*ed_raw),
            x25519_secret_hex: hex::encode(*self.inner.x25519_secret),
        };
        Ok(serde_json::to_string(&stored)?)
    }

    pub fn from_secret_json(json: &str) -> Result<Self, CryptoError> {
        let stored: StoredIdentity = serde_json::from_str(json)?;
        let ed = Zeroizing::new(decode_32(&stored.ed25519_secret_hex)?);
        let x = Zeroizing::new(decode_32(&stored.x25519_secret_hex)?);
        Ok(Self::from_secrets(*ed, *x))
    }

    pub fn node_id(&self) -> &NodeId {
        &self.inner.node_id
    }

    pub fn ed25519_pubkey(&self) -> [u8; 32] {
        self.inner.signing.verifying_key().to_bytes()
    }

    pub fn x25519_pubkey(&self) -> [u8; 32] {
        self.inner.x25519_public
    }

    pub fn x25519_secret(&self) -> &[u8; 32] {
        &self.inner.x25519_secret
    }

    pub fn fingerprint(&self) -> String {
        pubkey_fingerprint(&self.ed25519_pubkey())
    }

    pub fn dual_fingerprint(&self) -> String {
        dual_pubkey_fingerprint(&self.ed25519_pubkey(), &self.inner.x25519_public)
    }

    pub fn sign(&self, message: &[u8]) -> Vec<u8> {
        self.inner.signing.sign(message).to_bytes().to_vec()
    }

    /// Produces a self-signed Ed25519 proof binding `(node_id, ed25519_pubkey, x25519_pubkey)`
    /// so peers can verify X25519 keys independently of the relay directory.
    pub fn identity_binding_sig(&self) -> Vec<u8> {
        let payload = identity_binding_payload(
            &self.inner.node_id,
            &self.ed25519_pubkey(),
            &self.inner.x25519_public,
        );
        self.sign(&payload)
    }

    /// Signs a Proof-of-Possession payload for `/api/enroll` or `/api/enroll/token`.
    pub fn sign_enroll_pop(&self, timestamp_unix: i64, token_sha256: Option<&[u8; 32]>) -> String {
        let payload = enroll_pop_payload(
            &self.inner.node_id,
            &self.ed25519_pubkey(),
            &self.inner.x25519_public,
            timestamp_unix,
            token_sha256,
        );
        hex::encode(self.sign(&payload))
    }
}

fn ensure_private_dir(dir: &Path) -> Result<(), std::io::Error> {
    if !dir.exists() {
        fs::create_dir_all(dir)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(dir, fs::Permissions::from_mode(0o700));
        }
    }
    Ok(())
}

fn check_and_tighten_identity_permissions(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Ok(meta) = fs::metadata(path) {
            let mode = meta.permissions().mode() & 0o777;
            if (mode & 0o077) != 0 {
                tracing::warn!(
                    path = %path.display(),
                    mode = format_args!("{mode:04o}"),
                    "identity file permissions are too permissive; tightening to 0600"
                );
                if let Err(e) = fs::set_permissions(path, fs::Permissions::from_mode(0o600)) {
                    tracing::warn!(path = %path.display(), error = %e, "failed to tighten identity permissions");
                }
            }
        }
    }
    #[cfg(not(unix))]
    let _ = path;
}

pub fn derive_node_id(ed25519_pubkey: &[u8; 32]) -> NodeId {
    let hash = blake3::hash(ed25519_pubkey);
    NodeId(format!("ntn_{}", hex::encode(&hash.as_bytes()[..12])))
}

pub fn pubkey_fingerprint(ed25519_pubkey: &[u8; 32]) -> String {
    let hash = blake3::hash(ed25519_pubkey);
    let bytes = &hash.as_bytes()[..8];
    bytes
        .chunks(2)
        .map(hex::encode)
        .collect::<Vec<_>>()
        .join(":")
        .to_uppercase()
}

/// Fingerprint binding both Ed25519 and X25519 public keys (prevents X25519 substitution under
/// identical Ed25519 approval display).
pub fn dual_pubkey_fingerprint(ed25519_pubkey: &[u8; 32], x25519_pubkey: &[u8; 32]) -> String {
    let mut hasher = blake3::Hasher::new();
    hasher.update(b"nyaterminal-dual-fp-v1:");
    hasher.update(ed25519_pubkey);
    hasher.update(x25519_pubkey);
    let hash = hasher.finalize();
    hash.as_bytes()[..8]
        .chunks(2)
        .map(hex::encode)
        .collect::<Vec<_>>()
        .join(":")
        .to_uppercase()
}

fn push_len_prefixed(out: &mut Vec<u8>, bytes: &[u8]) {
    out.extend_from_slice(&(bytes.len() as u32).to_be_bytes());
    out.extend_from_slice(bytes);
}

pub fn identity_binding_payload(
    node_id: &NodeId,
    ed25519_pubkey: &[u8; 32],
    x25519_pubkey: &[u8; 32],
) -> Vec<u8> {
    let mut out = Vec::with_capacity(96);
    out.extend_from_slice(b"nyaterminal-id-bind-v1:");
    push_len_prefixed(&mut out, node_id.as_str().as_bytes());
    out.extend_from_slice(ed25519_pubkey);
    out.extend_from_slice(x25519_pubkey);
    out
}

pub fn verify_identity_binding_sig(
    node_id: &NodeId,
    ed25519_pubkey: &[u8; 32],
    x25519_pubkey: &[u8; 32],
    sig_bytes: &[u8],
) -> Result<(), CryptoError> {
    if derive_node_id(ed25519_pubkey) != *node_id {
        return Err(CryptoError::InvalidKey(
            "node_id does not match ed25519_pubkey".into(),
        ));
    }
    let payload = identity_binding_payload(node_id, ed25519_pubkey, x25519_pubkey);
    verify_ed25519(ed25519_pubkey, &payload, sig_bytes)
}

pub fn enroll_pop_payload(
    node_id: &NodeId,
    ed25519_pubkey: &[u8; 32],
    x25519_pubkey: &[u8; 32],
    timestamp_unix: i64,
    token_sha256: Option<&[u8; 32]>,
) -> Vec<u8> {
    let mut out = Vec::with_capacity(144);
    out.extend_from_slice(b"nyaterminal-enroll-pop-v1:");
    push_len_prefixed(&mut out, node_id.as_str().as_bytes());
    out.extend_from_slice(ed25519_pubkey);
    out.extend_from_slice(x25519_pubkey);
    out.extend_from_slice(&timestamp_unix.to_be_bytes());
    if let Some(th) = token_sha256 {
        out.push(1);
        out.extend_from_slice(th);
    } else {
        out.push(0);
    }
    out
}

pub fn verify_enroll_pop(
    node_id: &NodeId,
    ed25519_pubkey: &[u8; 32],
    x25519_pubkey: &[u8; 32],
    timestamp_unix: i64,
    token_sha256: Option<&[u8; 32]>,
    pop_signature_hex: &str,
) -> Result<(), CryptoError> {
    if derive_node_id(ed25519_pubkey) != *node_id {
        return Err(CryptoError::InvalidKey(
            "node_id does not match ed25519_pubkey".into(),
        ));
    }
    let sig = hex::decode(pop_signature_hex.trim()).map_err(|_| CryptoError::SignatureInvalid)?;
    let payload = enroll_pop_payload(
        node_id,
        ed25519_pubkey,
        x25519_pubkey,
        timestamp_unix,
        token_sha256,
    );
    verify_ed25519(ed25519_pubkey, &payload, &sig)
}

/// Legacy v3 AuthHello sign payload.
pub fn auth_hello_sign_payload(
    node_id: &NodeId,
    ed25519_pubkey: &[u8; 32],
    x25519_pubkey: &[u8; 32],
    timestamp: i64,
) -> Vec<u8> {
    let mut out = Vec::with_capacity(128);
    out.extend_from_slice(b"nyaterminal-relay-auth-v1:");
    out.extend_from_slice(node_id.as_str().as_bytes());
    out.extend_from_slice(ed25519_pubkey);
    out.extend_from_slice(x25519_pubkey);
    out.extend_from_slice(&timestamp.to_be_bytes());
    out
}

/// Protocol v4 length-prefixed AuthHello sign payload binding server challenge nonce,
/// target relay host, negotiated protocol versions, capabilities, platform, version, and endpoints.
#[allow(clippy::too_many_arguments)]
pub fn auth_hello_v4_sign_payload(
    server_nonce: &[u8; 32],
    relay_host: &str,
    protocol_version: u16,
    min_protocol_version: u16,
    node_id: &NodeId,
    ed25519_pubkey: &[u8; 32],
    x25519_pubkey: &[u8; 32],
    capabilities: Capabilities,
    platform: Platform,
    carrier: &str,
    version: &str,
    lan_endpoints: &[String],
    timestamp: i64,
) -> Vec<u8> {
    let mut out = Vec::with_capacity(256);
    out.extend_from_slice(b"nyaterminal-relay-auth-v4:");
    out.extend_from_slice(server_nonce);
    push_len_prefixed(&mut out, relay_host.as_bytes());
    out.extend_from_slice(&protocol_version.to_be_bytes());
    out.extend_from_slice(&min_protocol_version.to_be_bytes());
    push_len_prefixed(&mut out, node_id.as_str().as_bytes());
    out.extend_from_slice(ed25519_pubkey);
    out.extend_from_slice(x25519_pubkey);
    out.push(u8::from(capabilities.host));
    out.push(u8::from(capabilities.client));
    let plat_code: u8 = match platform {
        Platform::Linux => 1,
        Platform::MacOS => 2,
        Platform::IOS => 3,
        Platform::Unknown => 0,
    };
    out.push(plat_code);
    push_len_prefixed(&mut out, carrier.as_bytes());
    push_len_prefixed(&mut out, version.as_bytes());
    out.extend_from_slice(&(lan_endpoints.len() as u32).to_be_bytes());
    for ep in lan_endpoints {
        push_len_prefixed(&mut out, ep.as_bytes());
    }
    out.extend_from_slice(&timestamp.to_be_bytes());
    out
}

pub fn verify_ed25519(
    pubkey: &[u8; 32],
    message: &[u8],
    sig_bytes: &[u8],
) -> Result<(), CryptoError> {
    let vk =
        VerifyingKey::from_bytes(pubkey).map_err(|e| CryptoError::InvalidKey(e.to_string()))?;
    let sig_arr: [u8; 64] = sig_bytes
        .try_into()
        .map_err(|_| CryptoError::SignatureInvalid)?;
    let sig = Signature::from_bytes(&sig_arr);
    // Use `verify_strict` to reject small-order/malleable signatures.
    vk.verify_strict(message, &sig)
        .map_err(|_| CryptoError::SignatureInvalid)
}

pub fn decode_32(hex_str: &str) -> Result<[u8; 32], CryptoError> {
    let raw = hex::decode(hex_str).map_err(|e| CryptoError::InvalidKey(e.to_string()))?;
    raw.try_into()
        .map_err(|_| CryptoError::InvalidKey("expected 32 bytes".into()))
}

pub const RELEASE_SIG_PREFIX: &str = "nyaterminal-ed25519-v1:";

/// Compile-time trusted Ed25519 release signing public keys (64-char hex each).
/// Supports multiple entries for zero-downtime key rotation.
pub const BUILTIN_RELEASE_PUBKEYS: &[&str] =
    &["feeabd33f60064e34ed161fc40c03ff690337bbaa5f60cec3df2e15a71b395fd"];

/// Collects effective trusted release Ed25519 public keys from built-in keys and explicit config.
/// In debug/test builds only, also honors `NYATERMINAL_RELEASE_PUBKEYS` for automated test fixtures.
pub fn effective_trusted_release_pubkeys(extra_keys: &[String]) -> Vec<String> {
    let mut out = Vec::new();
    for k in BUILTIN_RELEASE_PUBKEYS {
        let t = k.trim();
        if !t.is_empty() && !out.iter().any(|x| x == t) {
            out.push(t.to_string());
        }
    }
    for k in extra_keys {
        let t = k.trim();
        if !t.is_empty() && !out.iter().any(|x| x == t) {
            out.push(t.to_string());
        }
    }
    #[cfg(any(test, debug_assertions))]
    if let Ok(env_val) = std::env::var("NYATERMINAL_RELEASE_PUBKEYS") {
        for part in env_val.split(|c: char| c == ',' || c.is_whitespace()) {
            let t = part.trim();
            if !t.is_empty() && !out.iter().any(|x| x == t) {
                out.push(t.to_string());
            }
        }
    }
    out
}

fn is_safe_manifest_tag(tag: &str) -> bool {
    !tag.is_empty()
        && tag.len() <= 128
        && !tag.contains("..")
        && tag
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-' | b'+'))
}

/// Verifies a signed channel manifest (`v1/<component>/<channel>.json` + `.sig`) against trusted
/// Ed25519 public keys, enforcing schema version, component, channel, valid SemVer/tag,
/// and valid SHA-256 digests.
pub fn verify_channel_manifest(
    manifest_bytes: &[u8],
    sig_bytes: &[u8],
    expected_component: &str,
    expected_channel: &str,
    trusted_pubkeys_hex: &[String],
) -> Result<ChannelManifest, CryptoError> {
    verify_release_manifest(manifest_bytes, sig_bytes, trusted_pubkeys_hex)?;
    let manifest: ChannelManifest = serde_json::from_slice(manifest_bytes)?;
    if manifest.schema != MANIFEST_SCHEMA_VERSION {
        return Err(CryptoError::InvalidKey(format!(
            "unsupported manifest schema {} (expected {})",
            manifest.schema, MANIFEST_SCHEMA_VERSION
        )));
    }
    if manifest.component != expected_component {
        return Err(CryptoError::InvalidKey(format!(
            "manifest component mismatch: expected '{expected_component}', got '{}'",
            manifest.component
        )));
    }
    if manifest.channel != expected_channel {
        return Err(CryptoError::InvalidKey(format!(
            "manifest channel mismatch: expected '{expected_channel}', got '{}'",
            manifest.channel
        )));
    }
    if parse_semver(&manifest.version).is_none() {
        return Err(CryptoError::InvalidKey(format!(
            "manifest version '{}' is not valid SemVer",
            manifest.version
        )));
    }
    if !is_safe_manifest_tag(&manifest.tag) {
        return Err(CryptoError::InvalidKey(format!(
            "manifest tag '{}' contains disallowed characters",
            manifest.tag
        )));
    }
    if manifest.min_protocol_version > manifest.protocol_version {
        return Err(CryptoError::InvalidKey(format!(
            "manifest invalid protocol range {}..={}",
            manifest.min_protocol_version, manifest.protocol_version
        )));
    }
    for (platform, asset) in &manifest.assets {
        if asset.filename.is_empty()
            || asset.filename == "."
            || asset.filename.contains('/')
            || asset.filename.contains('\\')
            || asset.filename.contains("..")
            || !asset
                .filename
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-' | b'+'))
        {
            return Err(CryptoError::InvalidKey(format!(
                "invalid asset filename for '{platform}'"
            )));
        }
        if asset.sha256.len() != 64 || !asset.sha256.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(CryptoError::InvalidKey(format!(
                "invalid asset sha256 for '{platform}'"
            )));
        }
    }
    Ok(manifest)
}

/// Generates a fresh Ed25519 release signing keypair returning `(secret_seed_hex, pubkey_hex)`.
pub fn generate_release_keypair() -> (String, String) {
    let mut seed = Zeroizing::new([0u8; 32]);
    OsRng.fill_bytes(&mut *seed);
    let signing = SigningKey::from_bytes(&seed);
    let secret_hex = hex::encode(seed.as_slice());
    let pubkey_hex = hex::encode(signing.verifying_key().to_bytes());
    (secret_hex, pubkey_hex)
}

/// Derives the hex-encoded Ed25519 public key from a 32-byte hex-encoded secret seed.
pub fn release_pubkey_from_secret(secret_hex: &str) -> Result<String, CryptoError> {
    let secret = Zeroizing::new(decode_32(secret_hex.trim())?);
    let signing = SigningKey::from_bytes(&secret);
    Ok(hex::encode(signing.verifying_key().to_bytes()))
}

/// Signs release manifest bytes (e.g. `SHA256SUMS.txt` or `stable.json`) using a 32-byte hex
/// Ed25519 seed, returning `nyaterminal-ed25519-v1:<pubkey_hex>:<sig_hex>\n`.
pub fn sign_release_manifest(
    secret_hex: &str,
    manifest_bytes: &[u8],
) -> Result<String, CryptoError> {
    let secret = Zeroizing::new(decode_32(secret_hex.trim())?);
    let signing = SigningKey::from_bytes(&secret);
    let pubkey_hex = hex::encode(signing.verifying_key().to_bytes());
    let sig_hex = hex::encode(signing.sign(manifest_bytes).to_bytes());
    Ok(format!("{RELEASE_SIG_PREFIX}{pubkey_hex}:{sig_hex}\n"))
}

/// Verifies release manifest bytes against a `.sig` payload and one or more trusted hex Ed25519
/// public keys. Skips malformed extra keys with a warning (never invalidating valid built-in keys)
/// and caps signature verification to [`MAX_SIG_LINES`] lines.
pub fn verify_release_manifest(
    manifest_bytes: &[u8],
    sig_bytes: &[u8],
    trusted_pubkeys_hex: &[String],
) -> Result<String, CryptoError> {
    let mut trusted: Vec<([u8; 32], String)> = Vec::new();
    for raw_pk in trusted_pubkeys_hex {
        let trimmed = raw_pk.trim();
        if trimmed.is_empty() {
            continue;
        }
        match decode_32(trimmed) {
            Ok(pk) => {
                let norm = hex::encode(pk);
                if !trusted.iter().any(|(_, existing)| existing == &norm) {
                    trusted.push((pk, norm));
                }
            }
            Err(e) => {
                tracing::warn!(key = trimmed, error = %e, "ignoring malformed trusted release public key");
            }
        }
    }
    if trusted.is_empty() {
        return Err(CryptoError::InvalidKey(
            "no trusted release public keys configured".into(),
        ));
    }

    // Raw 64-byte binary signature (e.g. direct `openssl pkeyutl -sign -rawin` output).
    if sig_bytes.len() == 64 {
        for (pk, pk_hex) in &trusted {
            if verify_ed25519(pk, manifest_bytes, sig_bytes).is_ok() {
                return Ok(pk_hex.clone());
            }
        }
    }

    if let Ok(text) = std::str::from_utf8(sig_bytes) {
        let mut checked_lines = 0usize;
        for raw_line in text.lines() {
            let line = raw_line.trim();
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            checked_lines += 1;
            if checked_lines > MAX_SIG_LINES {
                break;
            }
            if let Some(rest) = line.strip_prefix(RELEASE_SIG_PREFIX) {
                let Some((pk_hex, sig_hex)) = rest.split_once(':') else {
                    continue;
                };
                let Ok(pk) = decode_32(pk_hex.trim()) else {
                    continue;
                };
                let Ok(sig) = hex::decode(sig_hex.trim()) else {
                    continue;
                };
                if let Some((_, matched_hex)) = trusted.iter().find(|(tpk, _)| tpk == &pk)
                    && verify_ed25519(&pk, manifest_bytes, &sig).is_ok()
                {
                    return Ok(matched_hex.clone());
                }
            } else if line.len() == 128
                && let Ok(sig) = hex::decode(line)
            {
                for (pk, pk_hex) in &trusted {
                    if verify_ed25519(pk, manifest_bytes, &sig).is_ok() {
                        return Ok(pk_hex.clone());
                    }
                }
            }
        }
    }

    Err(CryptoError::SignatureInvalid)
}

/// Bounded TTL cache deduplicating 32-byte Noise_IK initiator ephemeral public keys (`e`)
/// to prevent replay of captured `HandshakeInitV4` packets.
pub struct HandshakeReplayCache {
    inner: Mutex<HandshakeReplayCacheInner>,
    ttl: Duration,
    max_entries: usize,
}

struct HandshakeReplayCacheInner {
    seen: HashMap<[u8; 32], Instant>,
    order: VecDeque<([u8; 32], Instant)>,
}

impl HandshakeReplayCache {
    pub fn new(max_entries: usize, ttl: Duration) -> Self {
        Self {
            inner: Mutex::new(HandshakeReplayCacheInner {
                seen: HashMap::new(),
                order: VecDeque::new(),
            }),
            ttl,
            max_entries: max_entries.max(64),
        }
    }

    /// Records `ephemeral_key` if unseen within TTL; returns `Err(HandshakeReplay)` on replay.
    pub fn check_and_insert(&self, ephemeral_key: [u8; 32]) -> Result<(), CryptoError> {
        let now = Instant::now();
        let mut g = self.inner.lock();
        // 1. Evict ONLY TTL-expired entries first so a full cache never evicts an unexpired
        //    entry before duplicate detection runs!
        while let Some((old_key, ts)) = g.order.front().copied() {
            if now.saturating_duration_since(ts) > self.ttl {
                g.order.pop_front();
                if g.seen.get(&old_key) == Some(&ts) {
                    g.seen.remove(&old_key);
                }
            } else {
                break;
            }
        }
        // 2. Check replay against all unexpired entries.
        if let Some(&ts) = g.seen.get(&ephemeral_key)
            && now.saturating_duration_since(ts) <= self.ttl
        {
            return Err(CryptoError::HandshakeReplay);
        }
        // 3. Confirmed unseen: enforce capacity bound before inserting.
        while g.seen.len() >= self.max_entries {
            let Some((old_key, ts)) = g.order.pop_front() else {
                break;
            };
            if g.seen.get(&old_key) == Some(&ts) {
                g.seen.remove(&old_key);
            }
        }
        g.seen.insert(ephemeral_key, now);
        g.order.push_back((ephemeral_key, now));
        Ok(())
    }
}

impl Default for HandshakeReplayCache {
    fn default() -> Self {
        Self::new(4096, Duration::from_secs(240))
    }
}

/// O(1) RFC 6479 4096-bit sliding anti-replay bitmap for Noise stateless decryption.
struct ReplayWindow {
    highest: u64,
    bitmap: [u64; 64], // 64 * 64 = 4096 bits = REPLAY_WINDOW_SIZE
    initialized: bool,
}

impl ReplayWindow {
    fn new() -> Self {
        Self {
            highest: 0,
            bitmap: [0u64; 64],
            initialized: false,
        }
    }

    fn check(&self, nonce: u64) -> Result<(), CryptoError> {
        if !self.initialized {
            return Ok(());
        }
        if nonce > self.highest {
            return Ok(());
        }
        let diff = self.highest - nonce;
        if diff >= REPLAY_WINDOW_SIZE {
            return Err(CryptoError::ReplayNonce(nonce));
        }
        let word = (diff / 64) as usize;
        let bit = diff % 64;
        if (self.bitmap[word] & (1u64 << bit)) != 0 {
            return Err(CryptoError::ReplayNonce(nonce));
        }
        Ok(())
    }

    fn accept(&mut self, nonce: u64) -> Result<(), CryptoError> {
        self.check(nonce)?;
        if !self.initialized {
            self.initialized = true;
            self.highest = nonce;
            self.bitmap = [0u64; 64];
            self.bitmap[0] = 1;
            return Ok(());
        }
        if nonce > self.highest {
            let shift = nonce - self.highest;
            if shift >= REPLAY_WINDOW_SIZE {
                self.bitmap = [0u64; 64];
            } else {
                let word_shift = (shift / 64) as usize;
                let bit_shift = (shift % 64) as u32;
                let mut next = [0u64; 64];
                for (i, &word) in self.bitmap.iter().enumerate() {
                    let dst = i + word_shift;
                    if dst < 64 {
                        next[dst] |= word << bit_shift;
                    }
                    if bit_shift != 0 && dst + 1 < 64 {
                        next[dst + 1] |= word >> (64 - bit_shift);
                    }
                }
                self.bitmap = next;
            }
            self.highest = nonce;
            self.bitmap[0] |= 1;
        } else {
            let diff = self.highest - nonce;
            let word = (diff / 64) as usize;
            let bit = diff % 64;
            self.bitmap[word] |= 1u64 << bit;
        }
        Ok(())
    }

    /// Atomically verifies and accepts a contiguous range `[start, start + count)`.
    fn accept_range(&mut self, start: u64, count: usize) -> Result<(), CryptoError> {
        for idx in 0..count {
            self.check(start + idx as u64)?;
        }
        for idx in 0..count {
            self.accept(start + idx as u64)?;
        }
        Ok(())
    }
}

/// Wire framing mode for [`NoiseSession`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NoiseFramingMode {
    /// Legacy Protocol v3 framing (tags `0`/`1`, shared global replay window).
    LegacyV3,
    /// Protocol v4 authenticated chunk framing (tags `2`/`3`, inner 17B header per chunk,
    /// 4-priority nonce partitioning via top 2 bits `<< 62`, strict rejection of tags `0`/`1`).
    AuthenticatedV4,
}

/// Thread-safe Noise_IK E2EE cipher session using `StatelessTransportState` with explicit nonces
/// and RFC 6479 anti-replay protection (per-priority partitioned in v4).
pub struct NoiseSession {
    transport: StatelessTransportState,
    remote_x25519: [u8; 32],
    mode: NoiseFramingMode,
    send_nonces: [AtomicU64; 4],
    replays: [Mutex<ReplayWindow>; 4],
    tx_bytes: AtomicU64,
    rx_bytes: AtomicU64,
    created_at: Instant,
}

impl NoiseSession {
    fn new(
        transport: StatelessTransportState,
        remote_x25519: [u8; 32],
        mode: NoiseFramingMode,
    ) -> Self {
        Self {
            transport,
            remote_x25519,
            mode,
            send_nonces: [
                AtomicU64::new(1),
                AtomicU64::new(1),
                AtomicU64::new(1),
                AtomicU64::new(1),
            ],
            replays: [
                Mutex::new(ReplayWindow::new()),
                Mutex::new(ReplayWindow::new()),
                Mutex::new(ReplayWindow::new()),
                Mutex::new(ReplayWindow::new()),
            ],
            tx_bytes: AtomicU64::new(0),
            rx_bytes: AtomicU64::new(0),
            created_at: Instant::now(),
        }
    }

    pub fn remote_x25519(&self) -> [u8; 32] {
        self.remote_x25519
    }

    pub fn mode(&self) -> NoiseFramingMode {
        self.mode
    }

    /// Returns `true` when v4 session wearout / PCS rekey thresholds have been reached.
    pub fn should_rekey(&self) -> bool {
        if self.mode != NoiseFramingMode::AuthenticatedV4 {
            return false;
        }
        if self.tx_bytes.load(Ordering::Relaxed) >= REKEY_BYTES_THRESHOLD
            || self.rx_bytes.load(Ordering::Relaxed) >= REKEY_BYTES_THRESHOLD
            || self.created_at.elapsed().as_secs() >= REKEY_AGE_SECS
        {
            return true;
        }
        self.send_nonces
            .iter()
            .any(|c| c.load(Ordering::Relaxed) >= REKEY_FRAMES_THRESHOLD)
    }

    fn alloc_nonces(&self, priority: u8, count: u64) -> Result<u64, CryptoError> {
        let (slot, max_seq, prefix) = match self.mode {
            NoiseFramingMode::LegacyV3 => (0usize, u64::MAX - 2, 0u64),
            NoiseFramingMode::AuthenticatedV4 => {
                let p = priority.min(3);
                (
                    p as usize,
                    MAX_LOCAL_SEQ,
                    (p as u64) << PRIORITY_NONCE_SHIFT,
                )
            }
        };
        let counter = &self.send_nonces[slot];
        let mut cur = counter.load(Ordering::Relaxed);
        loop {
            let last = cur
                .checked_add(count.saturating_sub(1))
                .filter(|&n| n <= max_seq)
                .ok_or_else(|| CryptoError::Noise("nonce space exhausted".into()))?;
            let next = last
                .checked_add(1)
                .ok_or_else(|| CryptoError::Noise("nonce space exhausted".into()))?;
            match counter.compare_exchange_weak(cur, next, Ordering::Relaxed, Ordering::Relaxed) {
                Ok(_) => return Ok(prefix | cur),
                Err(actual) => cur = actual,
            }
        }
    }

    /// Encrypts plaintext using default priority 0 (compatible with v3 & v4).
    pub fn encrypt(&self, plaintext: &[u8]) -> Result<(u64, Vec<u8>), CryptoError> {
        self.encrypt_for_priority(0, plaintext)
    }

    /// Encrypts plaintext for a specific priority bucket `0..=3`.
    /// In `AuthenticatedV4`, embeds a 17-byte authenticated inner header in every AEAD chunk
    /// and partitions nonces across top 2 bits (`priority << 62`).
    pub fn encrypt_for_priority(
        &self,
        priority: u8,
        plaintext: &[u8],
    ) -> Result<(u64, Vec<u8>), CryptoError> {
        let res = match self.mode {
            NoiseFramingMode::LegacyV3 => self.encrypt_v3(plaintext),
            NoiseFramingMode::AuthenticatedV4 => self.encrypt_v4(priority.min(3), plaintext),
        };
        if res.is_ok() {
            self.tx_bytes
                .fetch_add(plaintext.len() as u64, Ordering::Relaxed);
        }
        res
    }

    fn encrypt_v3(&self, plaintext: &[u8]) -> Result<(u64, Vec<u8>), CryptoError> {
        const CHUNK: usize = 60_000;
        if plaintext.len() <= CHUNK {
            let nonce = self.alloc_nonces(0, 1)?;
            let mut out = vec![0u8; 1 + plaintext.len() + AEAD_TAG_LEN + 16];
            out[0] = 0u8;
            let len = self
                .transport
                .write_message(nonce, plaintext, &mut out[1..])
                .map_err(|e| CryptoError::Noise(e.to_string()))?;
            out.truncate(1 + len);
            return Ok((nonce, out));
        }

        let chunks: Vec<&[u8]> = plaintext.chunks(CHUNK).collect();
        if chunks.is_empty() || chunks.len() > MAX_CHUNKS_PER_FRAME {
            return Err(CryptoError::Noise("invalid chunk count".into()));
        }
        let base_nonce = self.alloc_nonces(0, chunks.len() as u64)?;
        let mut out = Vec::with_capacity(5 + plaintext.len() + chunks.len() * (AEAD_TAG_LEN + 8));
        out.push(1u8);
        out.extend_from_slice(&(chunks.len() as u32).to_be_bytes());
        let mut tmp = vec![0u8; CHUNK + AEAD_TAG_LEN + 16];
        for (idx, chunk) in chunks.iter().enumerate() {
            let n = base_nonce + idx as u64;
            let len = self
                .transport
                .write_message(n, chunk, &mut tmp)
                .map_err(|e| CryptoError::Noise(e.to_string()))?;
            out.extend_from_slice(&(len as u32).to_be_bytes());
            out.extend_from_slice(&tmp[..len]);
        }
        Ok((base_nonce, out))
    }

    fn encrypt_v4(&self, priority: u8, plaintext: &[u8]) -> Result<(u64, Vec<u8>), CryptoError> {
        const CHUNK: usize = 60_000;
        if plaintext.len() <= CHUNK {
            let nonce = self.alloc_nonces(priority, 1)?;
            let inner_len = V4_INNER_HDR_LEN + plaintext.len();
            let mut out = vec![0u8; 1 + inner_len + AEAD_TAG_LEN + 16];
            out[0] = V4_SINGLE_CHUNK_TAG;

            let len = if inner_len <= V4_STACK_SCRATCH_MAX {
                let mut stack_buf = [0u8; V4_STACK_SCRATCH_MAX];
                write_v4_inner_header(&mut stack_buf[..V4_INNER_HDR_LEN], 0, nonce, 0, 1);
                stack_buf[V4_INNER_HDR_LEN..inner_len].copy_from_slice(plaintext);
                self.transport
                    .write_message(nonce, &stack_buf[..inner_len], &mut out[1..])
                    .map_err(|e| CryptoError::Noise(e.to_string()))?
            } else {
                let mut heap_buf = Vec::with_capacity(inner_len);
                let mut hdr = [0u8; V4_INNER_HDR_LEN];
                write_v4_inner_header(&mut hdr, 0, nonce, 0, 1);
                heap_buf.extend_from_slice(&hdr);
                heap_buf.extend_from_slice(plaintext);
                self.transport
                    .write_message(nonce, &heap_buf, &mut out[1..])
                    .map_err(|e| CryptoError::Noise(e.to_string()))?
            };
            out.truncate(1 + len);
            return Ok((nonce, out));
        }

        let chunks: Vec<&[u8]> = plaintext.chunks(CHUNK).collect();
        let count = chunks.len();
        if !(2..=MAX_CHUNKS_PER_FRAME).contains(&count) {
            return Err(CryptoError::Noise("invalid v4 chunk count".into()));
        }
        let base_nonce = self.alloc_nonces(priority, count as u64)?;
        let mut out =
            Vec::with_capacity(5 + plaintext.len() + count * (V4_INNER_HDR_LEN + AEAD_TAG_LEN + 8));
        out.push(V4_MULTI_CHUNK_TAG);
        out.extend_from_slice(&(count as u32).to_be_bytes());
        let mut plain_scratch = vec![0u8; V4_INNER_HDR_LEN + CHUNK];
        let mut cipher_scratch = vec![0u8; V4_INNER_HDR_LEN + CHUNK + AEAD_TAG_LEN + 16];

        for (idx, chunk) in chunks.iter().enumerate() {
            let n = base_nonce + idx as u64;
            write_v4_inner_header(
                &mut plain_scratch[..V4_INNER_HDR_LEN],
                1,
                base_nonce,
                idx as u32,
                count as u32,
            );
            let inner_len = V4_INNER_HDR_LEN + chunk.len();
            plain_scratch[V4_INNER_HDR_LEN..inner_len].copy_from_slice(chunk);
            let len = self
                .transport
                .write_message(n, &plain_scratch[..inner_len], &mut cipher_scratch)
                .map_err(|e| CryptoError::Noise(e.to_string()))?;
            out.extend_from_slice(&(len as u32).to_be_bytes());
            out.extend_from_slice(&cipher_scratch[..len]);
        }
        Ok((base_nonce, out))
    }

    pub fn decrypt(&self, nonce: u64, ciphertext: &[u8]) -> Result<Vec<u8>, CryptoError> {
        self.decrypt_for_priority(None, nonce, ciphertext)
    }

    /// Decrypts `ciphertext`, optionally verifying before AEAD that the nonce's priority
    /// partition matches `expected_priority` (prevents cross-priority relay tampering).
    pub fn decrypt_for_priority(
        &self,
        expected_priority: Option<u8>,
        nonce: u64,
        ciphertext: &[u8],
    ) -> Result<Vec<u8>, CryptoError> {
        if ciphertext.is_empty() {
            return Err(CryptoError::Noise("empty ciphertext".into()));
        }
        let res = match self.mode {
            NoiseFramingMode::LegacyV3 => self.decrypt_v3(nonce, ciphertext),
            NoiseFramingMode::AuthenticatedV4 => {
                self.decrypt_v4(expected_priority, nonce, ciphertext)
            }
        };
        if let Ok(ref plain) = res {
            self.rx_bytes
                .fetch_add(plain.len() as u64, Ordering::Relaxed);
        }
        res
    }

    fn decrypt_v3(&self, nonce: u64, ciphertext: &[u8]) -> Result<Vec<u8>, CryptoError> {
        match ciphertext[0] {
            0 => {
                let body = &ciphertext[1..];
                if body.len() < AEAD_TAG_LEN || body.len() > MAX_NOISE_MSG {
                    return Err(CryptoError::Noise(
                        "invalid single-chunk body length".into(),
                    ));
                }
                {
                    let guard = self.replays[0].lock();
                    guard.check(nonce)?;
                }
                let mut out = vec![0u8; body.len()];
                let len = self
                    .transport
                    .read_message(nonce, body, &mut out)
                    .map_err(|e| CryptoError::Noise(e.to_string()))?;
                out.truncate(len);
                {
                    let mut guard = self.replays[0].lock();
                    guard.accept(nonce)?;
                }
                Ok(out)
            }
            1 => {
                if ciphertext.len() < 5 {
                    return Err(CryptoError::Noise("truncated chunk header".into()));
                }
                let count_bytes: [u8; 4] = ciphertext[1..5]
                    .try_into()
                    .map_err(|_| CryptoError::Noise("truncated chunk header".into()))?;
                let count = u32::from_be_bytes(count_bytes) as usize;
                if count == 0 || count > MAX_CHUNKS_PER_FRAME {
                    return Err(CryptoError::Noise(format!("invalid chunk count {count}")));
                }
                let _last_nonce = nonce
                    .checked_add((count - 1) as u64)
                    .ok_or(CryptoError::ReplayNonce(nonce))?;
                {
                    let guard = self.replays[0].lock();
                    for idx in 0..count {
                        guard.check(nonce + idx as u64)?;
                    }
                }
                let mut cursor = 5;
                let mut plain = Vec::with_capacity(ciphertext.len());
                let mut tmp = vec![0u8; MAX_NOISE_MSG];
                for idx in 0..count {
                    let n = nonce + idx as u64;
                    if cursor + 4 > ciphertext.len() {
                        return Err(CryptoError::Noise("truncated chunk length".into()));
                    }
                    let len_bytes: [u8; 4] = ciphertext[cursor..cursor + 4]
                        .try_into()
                        .map_err(|_| CryptoError::Noise("truncated chunk length".into()))?;
                    let clen = u32::from_be_bytes(len_bytes) as usize;
                    cursor += 4;
                    if !(AEAD_TAG_LEN..=MAX_NOISE_MSG).contains(&clen)
                        || cursor + clen > ciphertext.len()
                    {
                        return Err(CryptoError::Noise("invalid chunk body length".into()));
                    }
                    let plen = self
                        .transport
                        .read_message(n, &ciphertext[cursor..cursor + clen], &mut tmp)
                        .map_err(|e| CryptoError::Noise(e.to_string()))?;
                    plain.extend_from_slice(&tmp[..plen]);
                    cursor += clen;
                }
                if cursor != ciphertext.len() {
                    return Err(CryptoError::Noise(
                        "trailing bytes after chunked frame".into(),
                    ));
                }
                {
                    let mut guard = self.replays[0].lock();
                    guard.accept_range(nonce, count)?;
                }
                Ok(plain)
            }
            tag => Err(CryptoError::Noise(format!("unknown v3 frame tag {tag}"))),
        }
    }

    fn decrypt_v4(
        &self,
        expected_priority: Option<u8>,
        nonce: u64,
        ciphertext: &[u8],
    ) -> Result<Vec<u8>, CryptoError> {
        let prio = (nonce >> PRIORITY_NONCE_SHIFT) as usize; // guaranteed 0..=3
        let local_seq = nonce & LOCAL_SEQ_MASK;
        if let Some(ep) = expected_priority
            && (ep.min(3) as usize) != prio
        {
            return Err(CryptoError::Noise(format!(
                "nonce priority {prio} does not match lane priority {}",
                ep.min(3)
            )));
        }

        match ciphertext[0] {
            V4_SINGLE_CHUNK_TAG => {
                if local_seq == 0 || local_seq > MAX_LOCAL_SEQ {
                    return Err(CryptoError::ReplayNonce(nonce));
                }
                let body = &ciphertext[1..];
                if body.len() < AEAD_TAG_LEN + V4_INNER_HDR_LEN || body.len() > MAX_NOISE_MSG {
                    return Err(CryptoError::Noise("invalid v4 single-chunk length".into()));
                }
                {
                    let guard = self.replays[prio].lock();
                    guard.check(local_seq)?;
                }
                let mut decrypted = vec![0u8; body.len()];
                let plen = self
                    .transport
                    .read_message(nonce, body, &mut decrypted)
                    .map_err(|e| CryptoError::Noise(e.to_string()))?;
                verify_v4_inner_header(&decrypted[..plen], 0, nonce, 0, 1)?;
                {
                    let mut guard = self.replays[prio].lock();
                    guard.accept(local_seq)?;
                }
                decrypted.copy_within(V4_INNER_HDR_LEN..plen, 0);
                decrypted.truncate(plen - V4_INNER_HDR_LEN);
                Ok(decrypted)
            }
            V4_MULTI_CHUNK_TAG => {
                if ciphertext.len() < 5 {
                    return Err(CryptoError::Noise("truncated v4 chunk header".into()));
                }
                let count_bytes: [u8; 4] = ciphertext[1..5]
                    .try_into()
                    .map_err(|_| CryptoError::Noise("truncated v4 chunk header".into()))?;
                let count = u32::from_be_bytes(count_bytes) as usize;
                if !(2..=MAX_CHUNKS_PER_FRAME).contains(&count) {
                    return Err(CryptoError::Noise(format!(
                        "invalid v4 multi-chunk count {count}"
                    )));
                }
                if local_seq == 0
                    || local_seq
                        .checked_add((count - 1) as u64)
                        .is_none_or(|last| last > MAX_LOCAL_SEQ)
                {
                    return Err(CryptoError::ReplayNonce(nonce));
                }
                {
                    let guard = self.replays[prio].lock();
                    for idx in 0..count {
                        guard.check(local_seq + idx as u64)?;
                    }
                }

                let mut cursor = 5;
                let mut plain = Vec::with_capacity(ciphertext.len());
                let mut tmp = vec![0u8; MAX_NOISE_MSG];
                for idx in 0..count {
                    let n = nonce + idx as u64;
                    if cursor + 4 > ciphertext.len() {
                        return Err(CryptoError::Noise("truncated v4 chunk length".into()));
                    }
                    let len_bytes: [u8; 4] = ciphertext[cursor..cursor + 4]
                        .try_into()
                        .map_err(|_| CryptoError::Noise("truncated v4 chunk length".into()))?;
                    let clen = u32::from_be_bytes(len_bytes) as usize;
                    cursor += 4;
                    if !(AEAD_TAG_LEN + V4_INNER_HDR_LEN..=MAX_NOISE_MSG).contains(&clen)
                        || cursor + clen > ciphertext.len()
                    {
                        return Err(CryptoError::Noise("invalid v4 chunk body length".into()));
                    }
                    let plen = self
                        .transport
                        .read_message(n, &ciphertext[cursor..cursor + clen], &mut tmp)
                        .map_err(|e| CryptoError::Noise(e.to_string()))?;
                    verify_v4_inner_header(&tmp[..plen], 1, nonce, idx as u32, count as u32)?;
                    plain.extend_from_slice(&tmp[V4_INNER_HDR_LEN..plen]);
                    cursor += clen;
                }
                if cursor != ciphertext.len() {
                    return Err(CryptoError::Noise(
                        "trailing bytes after v4 chunked frame".into(),
                    ));
                }
                {
                    let mut guard = self.replays[prio].lock();
                    guard.accept_range(local_seq, count)?;
                }
                Ok(plain)
            }
            0 | 1 => Err(CryptoError::Noise(
                "legacy v3 framing tag rejected on v4 authenticated session".into(),
            )),
            tag => Err(CryptoError::Noise(format!("unknown v4 frame tag {tag}"))),
        }
    }
}

fn write_v4_inner_header(
    dst: &mut [u8],
    flags: u8,
    base_nonce: u64,
    chunk_idx: u32,
    total_chunks: u32,
) {
    dst[0] = flags;
    dst[1..9].copy_from_slice(&base_nonce.to_be_bytes());
    dst[9..13].copy_from_slice(&chunk_idx.to_be_bytes());
    dst[13..17].copy_from_slice(&total_chunks.to_be_bytes());
}

fn verify_v4_inner_header(
    plain: &[u8],
    expected_flags: u8,
    expected_base_nonce: u64,
    expected_idx: u32,
    expected_total: u32,
) -> Result<(), CryptoError> {
    if plain.len() < V4_INNER_HDR_LEN {
        return Err(CryptoError::Noise("v4 chunk missing inner header".into()));
    }
    let flags = plain[0];
    let base_nonce = u64::from_be_bytes(
        plain[1..9]
            .try_into()
            .map_err(|_| CryptoError::Noise("v4 header slice".into()))?,
    );
    let chunk_idx = u32::from_be_bytes(
        plain[9..13]
            .try_into()
            .map_err(|_| CryptoError::Noise("v4 header slice".into()))?,
    );
    let total_chunks = u32::from_be_bytes(
        plain[13..17]
            .try_into()
            .map_err(|_| CryptoError::Noise("v4 header slice".into()))?,
    );
    if flags != expected_flags
        || base_nonce != expected_base_nonce
        || chunk_idx != expected_idx
        || total_chunks != expected_total
    {
        return Err(CryptoError::Noise(
            "v4 inner chunk header mismatch (tampered/promoted chunk)".into(),
        ));
    }
    Ok(())
}

/// Builds a domain-separated, length-prefixed Noise_IK v4 prologue binding session IDs and node IDs.
pub fn build_noise_v4_prologue(
    domain: &str,
    session_id: u64,
    old_session_id: Option<u64>,
    initiator_node: &NodeId,
    responder_node: &NodeId,
) -> Vec<u8> {
    let mut out = Vec::with_capacity(128);
    push_len_prefixed(&mut out, domain.as_bytes());
    out.extend_from_slice(&session_id.to_be_bytes());
    if let Some(old_id) = old_session_id {
        out.push(1);
        out.extend_from_slice(&old_id.to_be_bytes());
    } else {
        out.push(0);
    }
    push_len_prefixed(&mut out, initiator_node.as_str().as_bytes());
    push_len_prefixed(&mut out, responder_node.as_str().as_bytes());
    out
}

pub struct NoiseInitiator {
    handshake: snow::HandshakeState,
    remote_x25519: [u8; 32],
    mode: NoiseFramingMode,
}

impl NoiseInitiator {
    /// Legacy v3 Noise_IK initiator (empty prologue, empty payload).
    pub fn start(
        local: &NodeIdentity,
        remote_x25519: [u8; 32],
    ) -> Result<(Self, Vec<u8>), CryptoError> {
        let params: snow::params::NoiseParams = NOISE_PARAMS
            .parse()
            .map_err(|e: snow::Error| CryptoError::Noise(e.to_string()))?;
        let mut hs = snow::Builder::new(params)
            .local_private_key(local.x25519_secret())
            .and_then(|b| b.remote_public_key(&remote_x25519))
            .and_then(|b| b.build_initiator())
            .map_err(|e| CryptoError::Noise(e.to_string()))?;
        let mut msg = vec![0u8; 256];
        let len = hs
            .write_message(&[], &mut msg)
            .map_err(|e| CryptoError::Noise(e.to_string()))?;
        msg.truncate(len);
        Ok((
            Self {
                handshake: hs,
                remote_x25519,
                mode: NoiseFramingMode::LegacyV3,
            },
            msg,
        ))
    }

    /// Protocol v4 Noise_IK initiator with mandatory prologue binding and encrypted init payload.
    pub fn start_v4(
        local: &NodeIdentity,
        remote_x25519: [u8; 32],
        prologue: &[u8],
        payload: &[u8],
    ) -> Result<(Self, Vec<u8>), CryptoError> {
        let params: snow::params::NoiseParams = NOISE_PARAMS
            .parse()
            .map_err(|e: snow::Error| CryptoError::Noise(e.to_string()))?;
        let mut hs = snow::Builder::new(params)
            .prologue(prologue)
            .and_then(|b| b.local_private_key(local.x25519_secret()))
            .and_then(|b| b.remote_public_key(&remote_x25519))
            .and_then(|b| b.build_initiator())
            .map_err(|e| CryptoError::Noise(e.to_string()))?;
        let mut msg = vec![0u8; 256 + payload.len()];
        let len = hs
            .write_message(payload, &mut msg)
            .map_err(|e| CryptoError::Noise(e.to_string()))?;
        msg.truncate(len);
        Ok((
            Self {
                handshake: hs,
                remote_x25519,
                mode: NoiseFramingMode::AuthenticatedV4,
            },
            msg,
        ))
    }

    pub fn finish(self, resp_msg: &[u8]) -> Result<NoiseSession, CryptoError> {
        let (session, _) = self.finish_with_payload(resp_msg)?;
        Ok(session)
    }

    pub fn finish_with_payload(
        mut self,
        resp_msg: &[u8],
    ) -> Result<(NoiseSession, Vec<u8>), CryptoError> {
        if resp_msg.len() > 4096 {
            return Err(CryptoError::Noise("handshake response too large".into()));
        }
        let mut payload = vec![0u8; resp_msg.len() + 64];
        let plen = self
            .handshake
            .read_message(resp_msg, &mut payload)
            .map_err(|e| CryptoError::Noise(e.to_string()))?;
        payload.truncate(plen);
        let transport = self
            .handshake
            .into_stateless_transport_mode()
            .map_err(|e| CryptoError::Noise(e.to_string()))?;
        Ok((
            NoiseSession::new(transport, self.remote_x25519, self.mode),
            payload,
        ))
    }
}

/// Legacy v3 Noise_IK responder.
pub fn respond_noise_ik(
    local: &NodeIdentity,
    init_msg: &[u8],
    expected_remote_x25519: Option<[u8; 32]>,
) -> Result<(NoiseSession, Vec<u8>), CryptoError> {
    if init_msg.len() > 4096 {
        return Err(CryptoError::Noise("handshake init too large".into()));
    }
    let params: snow::params::NoiseParams = NOISE_PARAMS
        .parse()
        .map_err(|e: snow::Error| CryptoError::Noise(e.to_string()))?;
    let mut hs = snow::Builder::new(params)
        .local_private_key(local.x25519_secret())
        .and_then(|b| b.build_responder())
        .map_err(|e| CryptoError::Noise(e.to_string()))?;
    let mut payload = vec![0u8; init_msg.len() + 64];
    hs.read_message(init_msg, &mut payload)
        .map_err(|e| CryptoError::Noise(e.to_string()))?;

    let remote_static: [u8; 32] = hs
        .get_remote_static()
        .ok_or_else(|| CryptoError::Noise("missing remote static key".into()))?
        .try_into()
        .map_err(|_| CryptoError::InvalidKey("invalid remote static len".into()))?;

    if let Some(expected) = expected_remote_x25519
        && remote_static != expected
    {
        return Err(CryptoError::InvalidKey(
            "initiator static key does not match trusted node".into(),
        ));
    }

    let mut resp = vec![0u8; 256];
    let len = hs
        .write_message(&[], &mut resp)
        .map_err(|e| CryptoError::Noise(e.to_string()))?;
    resp.truncate(len);
    let transport = hs
        .into_stateless_transport_mode()
        .map_err(|e| CryptoError::Noise(e.to_string()))?;

    Ok((
        NoiseSession::new(transport, remote_static, NoiseFramingMode::LegacyV3),
        resp,
    ))
}

/// Protocol v4 Noise_IK responder with mandatory prologue binding, required trusted static key,
/// callback-validated encrypted init payload (invoked BEFORE recording ephemeral key in replay
/// cache and BEFORE building encrypted response payload), and authenticated replay protection.
/// Returns `(session, resp_msg, callback_output)`.
pub fn respond_noise_ik_v4_with<F, T>(
    local: &NodeIdentity,
    init_msg: &[u8],
    expected_remote_x25519: [u8; 32],
    prologue: &[u8],
    replay_cache: Option<&HandshakeReplayCache>,
    validate_and_build_resp: F,
) -> Result<(NoiseSession, Vec<u8>, T), CryptoError>
where
    F: FnOnce(&[u8]) -> Result<(Vec<u8>, T), CryptoError>,
{
    if init_msg.len() < 32 || init_msg.len() > 4096 {
        return Err(CryptoError::Noise(
            "invalid v4 handshake init length".into(),
        ));
    }
    let init_ephemeral: [u8; 32] = init_msg[..32]
        .try_into()
        .map_err(|_| CryptoError::Noise("missing initiator ephemeral key".into()))?;

    let params: snow::params::NoiseParams = NOISE_PARAMS
        .parse()
        .map_err(|e: snow::Error| CryptoError::Noise(e.to_string()))?;
    let mut hs = snow::Builder::new(params)
        .prologue(prologue)
        .and_then(|b| b.local_private_key(local.x25519_secret()))
        .and_then(|b| b.build_responder())
        .map_err(|e| CryptoError::Noise(e.to_string()))?;
    let mut init_payload = vec![0u8; init_msg.len() + 64];
    let plen = hs
        .read_message(init_msg, &mut init_payload)
        .map_err(|e| CryptoError::Noise(e.to_string()))?;
    init_payload.truncate(plen);

    let remote_static: [u8; 32] = hs
        .get_remote_static()
        .ok_or_else(|| CryptoError::Noise("missing remote static key".into()))?
        .try_into()
        .map_err(|_| CryptoError::InvalidKey("invalid remote static len".into()))?;

    if remote_static != expected_remote_x25519 {
        return Err(CryptoError::InvalidKey(
            "initiator static key does not match trusted node".into(),
        ));
    }

    // Validate decrypted init payload (version & timestamp window) BEFORE inserting into replay cache.
    let (resp_payload, extra) = validate_and_build_resp(&init_payload)?;

    if let Some(cache) = replay_cache {
        cache.check_and_insert(init_ephemeral)?;
    }

    let mut resp = vec![0u8; 256 + resp_payload.len()];
    let len = hs
        .write_message(&resp_payload, &mut resp)
        .map_err(|e| CryptoError::Noise(e.to_string()))?;
    resp.truncate(len);
    let transport = hs
        .into_stateless_transport_mode()
        .map_err(|e| CryptoError::Noise(e.to_string()))?;

    Ok((
        NoiseSession::new(transport, remote_static, NoiseFramingMode::AuthenticatedV4),
        resp,
        extra,
    ))
}

/// Convenience wrapper for [`respond_noise_ik_v4_with`] when the response payload is fixed.
pub fn respond_noise_ik_v4(
    local: &NodeIdentity,
    init_msg: &[u8],
    expected_remote_x25519: [u8; 32],
    prologue: &[u8],
    resp_payload: &[u8],
    replay_cache: Option<&HandshakeReplayCache>,
) -> Result<(NoiseSession, Vec<u8>, Vec<u8>), CryptoError> {
    respond_noise_ik_v4_with(
        local,
        init_msg,
        expected_remote_x25519,
        prologue,
        replay_cache,
        |init_payload| Ok((resp_payload.to_vec(), init_payload.to_vec())),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn noise_ik_out_of_order_and_large_payload() {
        let alice = NodeIdentity::generate();
        let bob = NodeIdentity::generate();

        let (init, m1) = NoiseInitiator::start(&alice, bob.x25519_pubkey()).unwrap();
        let (bob_sess, m2) = respond_noise_ik(&bob, &m1, Some(alice.x25519_pubkey())).unwrap();
        let alice_sess = init.finish(&m2).unwrap();

        let (n1, c1) = alice_sess.encrypt(b"msg-1").unwrap();
        let (n2, c2) = alice_sess.encrypt(b"msg-2").unwrap();
        assert_eq!(bob_sess.decrypt(n2, &c2).unwrap(), b"msg-2");
        assert_eq!(bob_sess.decrypt(n1, &c1).unwrap(), b"msg-1");
        assert!(bob_sess.decrypt(n1, &c1).is_err());

        let big = vec![0xABu8; 150_000];
        let (nb, cb) = bob_sess.encrypt(&big).unwrap();
        assert_eq!(alice_sess.decrypt(nb, &cb).unwrap(), big);
    }

    #[test]
    fn noise_v4_prevents_chunk_promotion_truncation_and_cross_priority_starvation() {
        let alice = NodeIdentity::generate();
        let bob = NodeIdentity::generate();
        let cache = HandshakeReplayCache::default();
        let prologue = build_noise_v4_prologue(
            "nyaterminal-noise-ik-v4",
            42,
            None,
            alice.node_id(),
            bob.node_id(),
        );

        let (init, m1) =
            NoiseInitiator::start_v4(&alice, bob.x25519_pubkey(), &prologue, b"init-payload")
                .unwrap();
        let (bob_sess, m2, recv_init_payload) = respond_noise_ik_v4(
            &bob,
            &m1,
            alice.x25519_pubkey(),
            &prologue,
            b"resp-payload",
            Some(&cache),
        )
        .unwrap();
        assert_eq!(recv_init_payload, b"init-payload");

        // Replaying the exact HandshakeInitV4 must be rejected.
        assert!(matches!(
            respond_noise_ik_v4(
                &bob,
                &m1,
                alice.x25519_pubkey(),
                &prologue,
                b"resp-payload",
                Some(&cache),
            ),
            Err(CryptoError::HandshakeReplay)
        ));

        let (alice_sess, recv_resp_payload) = init.finish_with_payload(&m2).unwrap();
        assert_eq!(recv_resp_payload, b"resp-payload");

        // Encrypt a 150KB multi-chunk message on P3 and attempt chunk-promotion + truncation attacks.
        let big = vec![0x42u8; 150_000];
        let (base_nonce, multi_ct) = alice_sess.encrypt_for_priority(3, &big).unwrap();
        assert_eq!(multi_ct[0], V4_MULTI_CHUNK_TAG);
        assert_eq!((base_nonce >> PRIORITY_NONCE_SHIFT) as u8, 3);

        // Extract chunk 1 ciphertext and try promoting it to a standalone single-chunk frame!
        let c0_len = u32::from_be_bytes(multi_ct[5..9].try_into().unwrap()) as usize;
        let c1_start = 9 + c0_len;
        let c1_len =
            u32::from_be_bytes(multi_ct[c1_start..c1_start + 4].try_into().unwrap()) as usize;
        let mut promoted = Vec::with_capacity(1 + c1_len);
        promoted.push(V4_SINGLE_CHUNK_TAG);
        promoted.extend_from_slice(&multi_ct[c1_start + 4..c1_start + 4 + c1_len]);
        assert!(
            bob_sess
                .decrypt_for_priority(Some(3), base_nonce + 1, &promoted)
                .is_err(),
            "chunk promotion attack must fail inner header verification"
        );

        // Attempt truncation attack (drop final chunk and rewrite count from 3 to 2).
        let mut truncated = multi_ct[..c1_start + 4 + c1_len].to_vec();
        truncated[1..5].copy_from_slice(&2u32.to_be_bytes());
        assert!(
            bob_sess
                .decrypt_for_priority(Some(3), base_nonce, &truncated)
                .is_err(),
            "chunk truncation attack must fail inner total_chunks check"
        );

        // Cross-priority mismatch must be rejected BEFORE decrypting.
        assert!(
            bob_sess
                .decrypt_for_priority(Some(0), base_nonce, &multi_ct)
                .is_err()
        );

        // Send 5000 P0 frames (> REPLAY_WINDOW_SIZE=4096) and decrypt them BEFORE the earlier P3 frame!
        for i in 0..5000u32 {
            let (np0, cp0) = alice_sess
                .encrypt_for_priority(0, &i.to_be_bytes())
                .unwrap();
            assert_eq!(
                bob_sess.decrypt_for_priority(Some(0), np0, &cp0).unwrap(),
                i.to_be_bytes()
            );
        }
        // The delayed P3 multi-chunk frame MUST still decrypt cleanly because P3 has its own ReplayWindow!
        assert_eq!(
            bob_sess
                .decrypt_for_priority(Some(3), base_nonce, &multi_ct)
                .unwrap(),
            big
        );
    }

    #[test]
    fn ed25519_sign_verify_and_identity_binding() {
        let id = NodeIdentity::generate();
        let payload = auth_hello_sign_payload(
            id.node_id(),
            &id.ed25519_pubkey(),
            &id.x25519_pubkey(),
            1700000000,
        );
        let sig = id.sign(&payload);
        verify_ed25519(&id.ed25519_pubkey(), &payload, &sig).unwrap();

        let bind_sig = id.identity_binding_sig();
        verify_identity_binding_sig(
            id.node_id(),
            &id.ed25519_pubkey(),
            &id.x25519_pubkey(),
            &bind_sig,
        )
        .unwrap();
        // Swapping X25519 key must break binding signature.
        let attacker = NodeIdentity::generate();
        assert!(
            verify_identity_binding_sig(
                id.node_id(),
                &id.ed25519_pubkey(),
                &attacker.x25519_pubkey(),
                &bind_sig
            )
            .is_err()
        );
    }

    #[test]
    fn release_manifest_sign_verify_and_tamper_detection() {
        let (sec1, pub1) = generate_release_keypair();
        let (sec2, pub2) = generate_release_keypair();
        let manifest = b"deadbeef  nyaterminald-v0.2.3-linux-x86_64.tar.gz\n";

        assert_eq!(release_pubkey_from_secret(&sec1).unwrap(), pub1);

        let sig1 = sign_release_manifest(&sec1, manifest).unwrap();
        let sig2 = sign_release_manifest(&sec2, manifest).unwrap();

        let matched =
            verify_release_manifest(manifest, sig1.as_bytes(), std::slice::from_ref(&pub1))
                .unwrap();
        assert_eq!(matched, pub1);

        // Malformed extra key must not invalidate valid keys.
        let matched_with_bad = verify_release_manifest(
            manifest,
            sig1.as_bytes(),
            &["not-hex!".to_string(), pub1.clone()],
        )
        .unwrap();
        assert_eq!(matched_with_bad, pub1);

        // Key rotation: multi-line signature matches second trusted key.
        let combined = format!("# rotated release signatures\n{sig1}{sig2}");
        let matched2 =
            verify_release_manifest(manifest, combined.as_bytes(), std::slice::from_ref(&pub2))
                .unwrap();
        assert_eq!(matched2, pub2);

        // Tampered manifest must fail.
        assert!(
            verify_release_manifest(b"tampered", sig1.as_bytes(), std::slice::from_ref(&pub1))
                .is_err()
        );
    }

    #[test]
    fn handshake_replay_cache_checks_oldest_unexpired_before_eviction() {
        let cache = HandshakeReplayCache::new(64, Duration::from_secs(300));
        let mut keys = Vec::with_capacity(64);
        for i in 0u8..64 {
            let mut k = [0u8; 32];
            k[0] = i;
            k[31] = 0xAA;
            cache.check_and_insert(k).unwrap();
            keys.push(k);
        }
        // Cache is now full (64/64). Replaying the very oldest key (keys[0]) MUST be rejected,
        // NOT evicted before duplicate detection!
        assert!(matches!(
            cache.check_and_insert(keys[0]),
            Err(CryptoError::HandshakeReplay)
        ));
        // Inserting a brand-new 65th key succeeds (evicting oldest) and then replaying it fails.
        let mut fresh = [0u8; 32];
        fresh[0] = 99;
        fresh[31] = 0xBB;
        cache.check_and_insert(fresh).unwrap();
        assert!(matches!(
            cache.check_and_insert(fresh),
            Err(CryptoError::HandshakeReplay)
        ));
    }
}

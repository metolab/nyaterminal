use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use nyaterminal_proto::{ChannelManifest, NodeId, MANIFEST_SCHEMA_VERSION};
use rand::rngs::OsRng;
use serde::{Deserialize, Serialize};
use snow::StatelessTransportState;
use std::fs;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use thiserror::Error;
use x25519_dalek::{PublicKey as X25519Public, StaticSecret as X25519Secret};

pub const NOISE_PARAMS: &str = "Noise_IK_25519_ChaChaPoly_BLAKE2s";
const MAX_NOISE_MSG: usize = 65535;
const REPLAY_WINDOW_SIZE: u64 = 4096;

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
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("serialization error: {0}")]
    Serde(#[from] serde_json::Error),
}

#[derive(Clone, Serialize, Deserialize)]
struct StoredIdentity {
    ed25519_secret_hex: String,
    x25519_secret_hex: String,
}

/// Long-term cryptographic identity of a node (Ed25519 signing + X25519 Noise static key).
#[derive(Clone)]
pub struct NodeIdentity {
    signing: SigningKey,
    x25519_secret: [u8; 32],
    x25519_public: [u8; 32],
    node_id: NodeId,
}

impl std::fmt::Debug for NodeIdentity {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("NodeIdentity")
            .field("node_id", &self.node_id)
            .field("ed25519_pubkey", &hex::encode(self.ed25519_pubkey()))
            .field("x25519_pubkey", &hex::encode(self.x25519_public))
            .finish()
    }
}

impl NodeIdentity {
    pub fn generate() -> Self {
        let signing = SigningKey::generate(&mut OsRng);
        let x_secret = X25519Secret::random_from_rng(OsRng);
        let x_pub = X25519Public::from(&x_secret);
        let node_id = derive_node_id(signing.verifying_key().as_bytes());
        Self {
            signing,
            x25519_secret: x_secret.to_bytes(),
            x25519_public: x_pub.to_bytes(),
            node_id,
        }
    }

    pub fn from_secrets(ed25519_secret: [u8; 32], x25519_secret: [u8; 32]) -> Self {
        let signing = SigningKey::from_bytes(&ed25519_secret);
        let x_secret = X25519Secret::from(x25519_secret);
        let x_pub = X25519Public::from(&x_secret);
        let node_id = derive_node_id(signing.verifying_key().as_bytes());
        Self {
            signing,
            x25519_secret,
            x25519_public: x_pub.to_bytes(),
            node_id,
        }
    }

    pub fn load_or_create(path: &Path) -> Result<Self, CryptoError> {
        if path.exists() {
            let text = fs::read_to_string(path)?;
            let stored: StoredIdentity = serde_json::from_str(&text)?;
            let ed_bytes = decode_32(&stored.ed25519_secret_hex)?;
            let x_bytes = decode_32(&stored.x25519_secret_hex)?;
            Ok(Self::from_secrets(ed_bytes, x_bytes))
        } else {
            let id = Self::generate();
            id.save(path)?;
            Ok(id)
        }
    }

    pub fn save(&self, path: &Path) -> Result<(), CryptoError> {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let stored = StoredIdentity {
            ed25519_secret_hex: hex::encode(self.signing.to_bytes()),
            x25519_secret_hex: hex::encode(self.x25519_secret),
        };
        let json = serde_json::to_string_pretty(&stored)?;
        #[cfg(unix)]
        {
            use std::io::Write;
            use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
            let mut file = fs::OpenOptions::new()
                .create(true)
                .truncate(true)
                .write(true)
                .mode(0o600)
                .open(path)?;
            file.write_all(json.as_bytes())?;
            let _ = file.set_permissions(fs::Permissions::from_mode(0o600));
        }
        #[cfg(not(unix))]
        {
            fs::write(path, json)?;
        }
        Ok(())
    }

    pub fn to_secret_json(&self) -> Result<String, CryptoError> {
        let stored = StoredIdentity {
            ed25519_secret_hex: hex::encode(self.signing.to_bytes()),
            x25519_secret_hex: hex::encode(self.x25519_secret),
        };
        Ok(serde_json::to_string(&stored)?)
    }

    pub fn from_secret_json(json: &str) -> Result<Self, CryptoError> {
        let stored: StoredIdentity = serde_json::from_str(json)?;
        Ok(Self::from_secrets(
            decode_32(&stored.ed25519_secret_hex)?,
            decode_32(&stored.x25519_secret_hex)?,
        ))
    }

    pub fn node_id(&self) -> &NodeId {
        &self.node_id
    }

    pub fn ed25519_pubkey(&self) -> [u8; 32] {
        self.signing.verifying_key().to_bytes()
    }

    pub fn x25519_pubkey(&self) -> [u8; 32] {
        self.x25519_public
    }

    pub fn x25519_secret(&self) -> &[u8; 32] {
        &self.x25519_secret
    }

    pub fn fingerprint(&self) -> String {
        pubkey_fingerprint(&self.ed25519_pubkey())
    }

    pub fn sign(&self, message: &[u8]) -> Vec<u8> {
        self.signing.sign(message).to_bytes().to_vec()
    }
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

pub fn verify_ed25519(
    pubkey: &[u8; 32],
    message: &[u8],
    sig_bytes: &[u8],
) -> Result<(), CryptoError> {
    let vk = VerifyingKey::from_bytes(pubkey)
        .map_err(|e| CryptoError::InvalidKey(e.to_string()))?;
    let sig_arr: [u8; 64] = sig_bytes
        .try_into()
        .map_err(|_| CryptoError::SignatureInvalid)?;
    let sig = Signature::from_bytes(&sig_arr);
    vk.verify(message, &sig)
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
pub const BUILTIN_RELEASE_PUBKEYS: &[&str] = &[
    "feeabd33f60064e34ed161fc40c03ff690337bbaa5f60cec3df2e15a71b395fd",
];

/// Collects effective trusted release Ed25519 public keys from built-in keys, optional config keys,
/// and the `NYATERMINAL_RELEASE_PUBKEYS` environment variable.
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

/// Verifies a signed channel manifest (`v1/<component>/<channel>.json` + `.sig`) against trusted
/// Ed25519 public keys, enforcing schema version, component, channel, and valid SHA-256 digests.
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
    if manifest.version.trim().is_empty() || manifest.tag.trim().is_empty() {
        return Err(CryptoError::InvalidKey(
            "manifest missing version or tag".into(),
        ));
    }
    for (platform, asset) in &manifest.assets {
        if asset.filename.is_empty()
            || asset.filename.contains('/')
            || asset.filename.contains('\\')
            || asset.filename.contains("..")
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
    let signing = SigningKey::generate(&mut OsRng);
    let secret_hex = hex::encode(signing.to_bytes());
    let pubkey_hex = hex::encode(signing.verifying_key().to_bytes());
    (secret_hex, pubkey_hex)
}

/// Derives the hex-encoded Ed25519 public key from a 32-byte hex-encoded secret seed.
pub fn release_pubkey_from_secret(secret_hex: &str) -> Result<String, CryptoError> {
    let secret = decode_32(secret_hex.trim())?;
    let signing = SigningKey::from_bytes(&secret);
    Ok(hex::encode(signing.verifying_key().to_bytes()))
}

/// Signs release manifest bytes (e.g. `SHA256SUMS.txt`) using a 32-byte hex Ed25519 seed,
/// returning a text signature line `nyaterminal-ed25519-v1:<pubkey_hex>:<sig_hex>\n`.
pub fn sign_release_manifest(secret_hex: &str, manifest_bytes: &[u8]) -> Result<String, CryptoError> {
    let secret = decode_32(secret_hex.trim())?;
    let signing = SigningKey::from_bytes(&secret);
    let pubkey_hex = hex::encode(signing.verifying_key().to_bytes());
    let sig_hex = hex::encode(signing.sign(manifest_bytes).to_bytes());
    Ok(format!("{RELEASE_SIG_PREFIX}{pubkey_hex}:{sig_hex}\n"))
}

/// Verifies release manifest bytes against a `.sig` payload and one or more trusted hex Ed25519
/// public keys. Supports multi-line `nyaterminal-ed25519-v1:<pubkey_hex>:<sig_hex>` (for key
/// rotation), plain 128-char hex signature lines, and raw 64-byte binary Ed25519 signatures.
/// Returns the matched trusted public key hex on success.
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
        let pk = decode_32(trimmed)?;
        trusted.push((pk, hex::encode(pk)));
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
        for raw_line in text.lines() {
            let line = raw_line.trim();
            if line.is_empty() || line.starts_with('#') {
                continue;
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
                if let Some((_, matched_hex)) = trusted.iter().find(|(tpk, _)| tpk == &pk) {
                    if verify_ed25519(&pk, manifest_bytes, &sig).is_ok() {
                        return Ok(matched_hex.clone());
                    }
                }
            } else if line.len() == 128 {
                if let Ok(sig) = hex::decode(line) {
                    for (pk, pk_hex) in &trusted {
                        if verify_ed25519(pk, manifest_bytes, &sig).is_ok() {
                            return Ok(pk_hex.clone());
                        }
                    }
                }
            }
        }
    }

    Err(CryptoError::SignatureInvalid)
}

/// O(1) RFC 6479 4096-bit sliding anti-replay bitmap for Noise stateless decryption.
/// Supports read-only `check` before AEAD verification and `accept` strictly after AEAD passes,
/// preventing unauthenticated replay-window poisoning, integer overflow, and FIFO eviction bypass.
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
                for i in 0..64 {
                    let dst = i + word_shift;
                    if dst < 64 {
                        next[dst] |= self.bitmap[i] << bit_shift;
                    }
                    if bit_shift != 0 && dst + 1 < 64 {
                        next[dst + 1] |= self.bitmap[i] >> (64 - bit_shift);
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
}

/// Thread-safe Noise_IK E2EE cipher session using `StatelessTransportState` with explicit nonces
/// and RFC 6479 anti-replay protection.
pub struct NoiseSession {
    transport: StatelessTransportState,
    remote_x25519: [u8; 32],
    send_nonce: AtomicU64,
    replay: Mutex<ReplayWindow>,
}

const MAX_CHUNKS_PER_FRAME: usize = 256; // ~15 MiB ceiling

impl NoiseSession {
    pub fn remote_x25519(&self) -> [u8; 32] {
        self.remote_x25519
    }

    fn alloc_nonces(&self, count: u64) -> Result<u64, CryptoError> {
        let mut cur = self.send_nonce.load(Ordering::Relaxed);
        loop {
            let next = cur
                .checked_add(count)
                .filter(|&n| n < u64::MAX - 1)
                .ok_or_else(|| CryptoError::Noise("nonce space exhausted".into()))?;
            match self.send_nonce.compare_exchange_weak(
                cur,
                next,
                Ordering::Relaxed,
                Ordering::Relaxed,
            ) {
                Ok(_) => return Ok(cur),
                Err(actual) => cur = actual,
            }
        }
    }

    /// Encrypts plaintext using a fresh monotonic nonce. Supports payloads > 64KB via internal framing.
    pub fn encrypt(&self, plaintext: &[u8]) -> Result<(u64, Vec<u8>), CryptoError> {
        const CHUNK: usize = 60_000;
        if plaintext.len() <= CHUNK {
            let nonce = self.alloc_nonces(1)?;
            let mut buf = vec![0u8; plaintext.len() + 32];
            let len = self
                .transport
                .write_message(nonce, plaintext, &mut buf)
                .map_err(|e| CryptoError::Noise(e.to_string()))?;
            buf.truncate(len);
            let mut out = Vec::with_capacity(1 + buf.len());
            out.push(0u8); // single chunk marker
            out.extend_from_slice(&buf);
            return Ok((nonce, out));
        }

        self.encrypt_chunked(plaintext)
    }

    fn encrypt_chunked(&self, plaintext: &[u8]) -> Result<(u64, Vec<u8>), CryptoError> {
        const CHUNK: usize = 60_000;
        let chunks: Vec<&[u8]> = plaintext.chunks(CHUNK).collect();
        if chunks.is_empty() || chunks.len() > MAX_CHUNKS_PER_FRAME {
            return Err(CryptoError::Noise("invalid chunk count".into()));
        }
        let base_nonce = self.alloc_nonces(chunks.len() as u64)?;
        let mut out = Vec::with_capacity(5 + plaintext.len() + chunks.len() * 24);
        out.push(1u8); // multi-chunk marker
        out.extend_from_slice(&(chunks.len() as u32).to_be_bytes());
        let mut tmp = vec![0u8; CHUNK + 32];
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

    pub fn decrypt(&self, nonce: u64, ciphertext: &[u8]) -> Result<Vec<u8>, CryptoError> {
        if ciphertext.is_empty() {
            return Err(CryptoError::Noise("empty ciphertext".into()));
        }
        match ciphertext[0] {
            0 => {
                // Read-only pre-check before AEAD; only mutate replay window AFTER AEAD succeeds.
                {
                    let guard = self.replay.lock().unwrap_or_else(|e| e.into_inner());
                    guard.check(nonce)?;
                }
                let body = &ciphertext[1..];
                let mut out = vec![0u8; body.len()];
                let len = self
                    .transport
                    .read_message(nonce, body, &mut out)
                    .map_err(|e| CryptoError::Noise(e.to_string()))?;
                out.truncate(len);
                {
                    let mut guard = self.replay.lock().unwrap_or_else(|e| e.into_inner());
                    guard.accept(nonce)?;
                }
                Ok(out)
            }
            1 => {
                if ciphertext.len() < 5 {
                    return Err(CryptoError::Noise("truncated chunk header".into()));
                }
                let count = u32::from_be_bytes(ciphertext[1..5].try_into().unwrap()) as usize;
                if count == 0 || count > MAX_CHUNKS_PER_FRAME {
                    return Err(CryptoError::Noise(format!("invalid chunk count {count}")));
                }
                // Check overflow and pre-check all nonces read-only before decrypting.
                let last_nonce = nonce
                    .checked_add((count - 1) as u64)
                    .ok_or(CryptoError::ReplayNonce(nonce))?;
                let _ = last_nonce;
                {
                    let guard = self.replay.lock().unwrap_or_else(|e| e.into_inner());
                    for idx in 0..count {
                        guard.check(nonce + idx as u64)?;
                    }
                }
                let mut cursor = 5;
                let mut plain = Vec::new();
                let mut tmp = vec![0u8; MAX_NOISE_MSG];
                for idx in 0..count {
                    let n = nonce + idx as u64;
                    if cursor + 4 > ciphertext.len() {
                        return Err(CryptoError::Noise("truncated chunk length".into()));
                    }
                    let clen =
                        u32::from_be_bytes(ciphertext[cursor..cursor + 4].try_into().unwrap())
                            as usize;
                    cursor += 4;
                    if clen > MAX_NOISE_MSG || cursor + clen > ciphertext.len() {
                        return Err(CryptoError::Noise("truncated chunk body".into()));
                    }
                    let plen = self
                        .transport
                        .read_message(n, &ciphertext[cursor..cursor + clen], &mut tmp)
                        .map_err(|e| CryptoError::Noise(e.to_string()))?;
                    plain.extend_from_slice(&tmp[..plen]);
                    cursor += clen;
                }
                if cursor != ciphertext.len() {
                    return Err(CryptoError::Noise("trailing bytes after chunked frame".into()));
                }
                // Commit all chunk nonces atomically only after every chunk authenticated cleanly.
                {
                    let mut guard = self.replay.lock().unwrap_or_else(|e| e.into_inner());
                    for idx in 0..count {
                        guard.accept(nonce + idx as u64)?;
                    }
                }
                Ok(plain)
            }
            tag => Err(CryptoError::Noise(format!("unknown frame tag {tag}"))),
        }
    }
}

pub struct NoiseInitiator {
    handshake: snow::HandshakeState,
    remote_x25519: [u8; 32],
}

impl NoiseInitiator {
    pub fn start(
        local: &NodeIdentity,
        remote_x25519: [u8; 32],
    ) -> Result<(Self, Vec<u8>), CryptoError> {
        let params: snow::params::NoiseParams = NOISE_PARAMS
            .parse()
            .map_err(|e: snow::Error| CryptoError::Noise(e.to_string()))?;
        let mut hs = snow::Builder::new(params)
            .local_private_key(local.x25519_secret())
            .remote_public_key(&remote_x25519)
            .build_initiator()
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
            },
            msg,
        ))
    }

    pub fn finish(mut self, resp_msg: &[u8]) -> Result<NoiseSession, CryptoError> {
        let mut payload = vec![0u8; 256];
        self.handshake
            .read_message(resp_msg, &mut payload)
            .map_err(|e| CryptoError::Noise(e.to_string()))?;
        let transport = self
            .handshake
            .into_stateless_transport_mode()
            .map_err(|e| CryptoError::Noise(e.to_string()))?;
        Ok(NoiseSession {
            transport,
            remote_x25519: self.remote_x25519,
            send_nonce: AtomicU64::new(1),
            replay: Mutex::new(ReplayWindow::new()),
        })
    }
}

pub fn respond_noise_ik(
    local: &NodeIdentity,
    init_msg: &[u8],
    expected_remote_x25519: Option<[u8; 32]>,
) -> Result<(NoiseSession, Vec<u8>), CryptoError> {
    let params: snow::params::NoiseParams = NOISE_PARAMS
        .parse()
        .map_err(|e: snow::Error| CryptoError::Noise(e.to_string()))?;
    let mut hs = snow::Builder::new(params)
        .local_private_key(local.x25519_secret())
        .build_responder()
        .map_err(|e| CryptoError::Noise(e.to_string()))?;
    let mut payload = vec![0u8; 256];
    hs.read_message(init_msg, &mut payload)
        .map_err(|e| CryptoError::Noise(e.to_string()))?;

    let remote_static: [u8; 32] = hs
        .get_remote_static()
        .ok_or_else(|| CryptoError::Noise("missing remote static key".into()))?
        .try_into()
        .map_err(|_| CryptoError::InvalidKey("invalid remote static len".into()))?;

    if let Some(expected) = expected_remote_x25519 {
        if remote_static != expected {
            return Err(CryptoError::InvalidKey(
                "initiator static key does not match trusted node".into(),
            ));
        }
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
        NoiseSession {
            transport,
            remote_x25519: remote_static,
            send_nonce: AtomicU64::new(1),
            replay: Mutex::new(ReplayWindow::new()),
        },
        resp,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn noise_ik_out_of_order_and_large_payload() {
        let alice = NodeIdentity::generate();
        let bob = NodeIdentity::generate();

        let (init, m1) = NoiseInitiator::start(&alice, bob.x25519_pubkey()).unwrap();
        let (bob_sess, m2) =
            respond_noise_ik(&bob, &m1, Some(alice.x25519_pubkey())).unwrap();
        let alice_sess = init.finish(&m2).unwrap();

        let (n1, c1) = alice_sess.encrypt(b"msg-1").unwrap();
        let (n2, c2) = alice_sess.encrypt(b"msg-2").unwrap();
        // Out of order decryption works!
        assert_eq!(bob_sess.decrypt(n2, &c2).unwrap(), b"msg-2");
        assert_eq!(bob_sess.decrypt(n1, &c1).unwrap(), b"msg-1");
        // Replay is rejected!
        assert!(bob_sess.decrypt(n1, &c1).is_err());

        // Large payload > 64KB chunked seamlessly
        let big = vec![0xABu8; 150_000];
        let (nb, cb) = bob_sess.encrypt(&big).unwrap();
        assert_eq!(alice_sess.decrypt(nb, &cb).unwrap(), big);
    }

    #[test]
    fn ed25519_sign_and_verify() {
        let id = NodeIdentity::generate();
        let payload = auth_hello_sign_payload(
            id.node_id(),
            &id.ed25519_pubkey(),
            &id.x25519_pubkey(),
            1700000000,
        );
        let sig = id.sign(&payload);
        verify_ed25519(&id.ed25519_pubkey(), &payload, &sig).unwrap();
    }

    #[test]
    fn release_manifest_sign_verify_and_tamper_detection() {
        let (sec1, pub1) = generate_release_keypair();
        let (sec2, pub2) = generate_release_keypair();
        let manifest = b"deadbeef  nyaterminald-v0.2.3-linux-x86_64.tar.gz\n";

        assert_eq!(release_pubkey_from_secret(&sec1).unwrap(), pub1);

        let sig1 = sign_release_manifest(&sec1, manifest).unwrap();
        let sig2 = sign_release_manifest(&sec2, manifest).unwrap();

        // Single trusted key succeeds
        let matched = verify_release_manifest(manifest, sig1.as_bytes(), &[pub1.clone()]).unwrap();
        assert_eq!(matched, pub1);

        // Key rotation: multi-line signature matches second trusted key
        let combined = format!("# rotated release signatures\n{sig1}{sig2}");
        let matched2 =
            verify_release_manifest(manifest, combined.as_bytes(), &[pub2.clone()]).unwrap();
        assert_eq!(matched2, pub2);

        // Tampered manifest is rejected
        let tampered = b"cafebabe  nyaterminald-v0.2.3-linux-x86_64.tar.gz\n";
        assert!(verify_release_manifest(tampered, sig1.as_bytes(), &[pub1.clone()]).is_err());

        // Untrusted key is rejected
        assert!(verify_release_manifest(manifest, sig1.as_bytes(), &[pub2.clone()]).is_err());

        // Raw 64-byte binary signature is also accepted
        let raw_sig = SigningKey::from_bytes(&decode_32(&sec1).unwrap())
            .sign(manifest)
            .to_bytes();
        let matched_raw = verify_release_manifest(manifest, &raw_sig, &[pub1.clone()]).unwrap();
        assert_eq!(matched_raw, pub1);
    }
}

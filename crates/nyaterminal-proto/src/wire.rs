use crate::{AppMessage, ProtoError, WindowId};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fmt;

pub const MAX_NODE_LABELS: usize = 32;
pub const MAX_LABEL_KEY_BYTES: usize = 64;
pub const MAX_LABEL_VALUE_BYTES: usize = 256;
pub const MAX_LAN_ENDPOINTS: usize = 16;
pub const MAX_LAN_ENDPOINT_BYTES: usize = 128;

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct NodeId(pub String);

impl NodeId {
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for NodeId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Platform {
    Linux,
    MacOS,
    IOS,
    Unknown,
}

impl Platform {
    pub fn current() -> Self {
        #[cfg(target_os = "linux")]
        {
            Self::Linux
        }
        #[cfg(target_os = "macos")]
        {
            Self::MacOS
        }
        #[cfg(target_os = "ios")]
        {
            Self::IOS
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "ios")))]
        {
            Self::Unknown
        }
    }
}

/// Release asset OS identifier matching GitHub Release filenames (`linux`, `darwin`).
pub fn current_os_name() -> &'static str {
    #[cfg(target_os = "linux")]
    {
        "linux"
    }
    #[cfg(target_os = "macos")]
    {
        "darwin"
    }
    #[cfg(target_os = "ios")]
    {
        "ios"
    }
    #[cfg(not(any(target_os = "linux", target_os = "macos", target_os = "ios")))]
    {
        std::env::consts::OS
    }
}

/// Release asset CPU architecture identifier matching GitHub Release filenames (`x86_64`, `aarch64`).
pub fn current_arch() -> &'static str {
    match std::env::consts::ARCH {
        "x86_64" | "amd64" => "x86_64",
        "aarch64" | "arm64" => "aarch64",
        other => other,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct Capabilities {
    pub host: bool,
    pub client: bool,
}

/// V3 wire-frozen node metadata. Never append positional postcard fields to this struct!
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NodeInfo {
    pub node_id: NodeId,
    pub display_name: String,
    pub ed25519_pubkey: [u8; 32],
    pub x25519_pubkey: [u8; 32],
    pub platform: Platform,
    pub capabilities: Capabilities,
    pub online: bool,
    pub last_seen_unix: i64,
    pub lan_endpoints: Vec<String>,
    pub public_endpoints: Vec<String>,
    pub labels: BTreeMap<String, String>,
    pub relay_carrier: Option<String>,
    #[serde(default)]
    pub version: Option<String>,
}

/// V4 node metadata carrying protocol version and self-signed Ed25519 key-binding proof.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NodeInfoV4 {
    pub info: NodeInfo,
    pub protocol_version: u16,
    /// Self-signed Ed25519 binding over `(node_id, ed25519_pubkey, x25519_pubkey)`.
    /// Empty for legacy v3 nodes; required for nodes advertising `protocol_version >= 4`.
    pub identity_binding_sig: Vec<u8>,
}

impl NodeInfoV4 {
    pub fn from_legacy(info: NodeInfo) -> Self {
        Self {
            info,
            protocol_version: 3,
            identity_binding_sig: Vec::new(),
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct LabelPatch {
    pub set: BTreeMap<String, String>,
    pub remove: Vec<String>,
}

impl LabelPatch {
    pub fn apply(&self, target: &mut BTreeMap<String, String>) {
        for key in &self.remove {
            target.remove(key);
        }
        for (k, v) in &self.set {
            target.insert(k.clone(), v.clone());
        }
    }

    /// Validates key/value sizes and ensures the resulting map does not exceed [`MAX_NODE_LABELS`].
    pub fn validate_for(&self, current: &BTreeMap<String, String>) -> Result<(), ProtoError> {
        if self.set.len() > MAX_NODE_LABELS || self.remove.len() > MAX_NODE_LABELS * 2 {
            return Err(ProtoError::InvalidArgument(
                "label patch exceeds maximum entry count".into(),
            ));
        }
        for (k, v) in &self.set {
            if k.is_empty() || k.len() > MAX_LABEL_KEY_BYTES {
                return Err(ProtoError::InvalidArgument(format!(
                    "label key length must be 1..={MAX_LABEL_KEY_BYTES}"
                )));
            }
            if v.len() > MAX_LABEL_VALUE_BYTES {
                return Err(ProtoError::InvalidArgument(format!(
                    "label value length exceeds {MAX_LABEL_VALUE_BYTES}"
                )));
            }
        }
        let mut simulated = current.clone();
        self.apply(&mut simulated);
        if simulated.len() > MAX_NODE_LABELS {
            return Err(ProtoError::InvalidArgument(format!(
                "total labels would exceed limit of {MAX_NODE_LABELS}"
            )));
        }
        Ok(())
    }
}

/// Logical lane ID separating traffic classes and driving strict 4-level priority
/// queuing (P0 > P1 > P2 > P3) on WSS and direct TCP carriers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct LaneId(pub u16);

impl LaneId {
    pub const HANDSHAKE: Self = Self(0);
    pub const CONTROL: Self = Self(1);
    pub const EVENTS: Self = Self(2);
    /// Bulk control RPC lane (P2) keeping large ListDir/ReadFileRange/ReadHistory responses
    /// from head-of-line blocking interactive P0 keystrokes on `CONTROL`.
    pub const BULK_RPC: Self = Self(3);
    /// Structured native agent session event streaming lane (P2, inside reserved `2..=15` range).
    pub const AGENT_STREAM: Self = Self(4);

    // Legacy v3 ranges (240 terminal slots, 256 file slots)
    pub const TERMINAL_BASE: u16 = 16;
    pub const TERMINAL_SLOTS: u16 = 240; // lanes 16..=255
    pub const FILE_BASE: u16 = 256;
    pub const FILE_SLOTS: u16 = 256; // lanes 256..=511

    // Expanded v4 ranges (only enabled when negotiated peer & relay proto >= 4)
    pub const TERMINAL_V4_BASE: u16 = 512;
    pub const TERMINAL_V4_SLOTS: u16 = 32_256; // lanes 512..=32767
    pub const FILE_V4_BASE: u16 = 32_768;
    pub const FILE_V4_SLOTS: u16 = 32_768; // lanes 32768..=65535

    pub fn for_window(window_id: &WindowId) -> Self {
        let h = fnv1a_32(window_id.0.as_bytes());
        Self(Self::TERMINAL_BASE + (h as u16 % Self::TERMINAL_SLOTS))
    }

    /// Expanded v4 window lane with 32,256 slots and folded FNV-1a hash.
    /// Must only be used when both peer and relay (if relayed) negotiated protocol >= 4.
    pub fn for_window_v4(window_id: &WindowId) -> Self {
        let h = fnv1a_32(window_id.0.as_bytes());
        let folded = ((h ^ (h >> 16)) & 0xffff) as u16;
        Self(Self::TERMINAL_V4_BASE + (folded % Self::TERMINAL_V4_SLOTS))
    }

    pub fn for_transfer(transfer_id: u64) -> Self {
        Self(Self::FILE_BASE + (transfer_id as u16 % Self::FILE_SLOTS))
    }

    /// Expanded v4 file transfer lane with 32,768 slots (maps to P3 on both v3 and v4 relays).
    pub fn for_transfer_v4(transfer_id: u64) -> Self {
        Self(Self::FILE_V4_BASE + ((transfer_id as u16) % Self::FILE_V4_SLOTS))
    }

    /// Lower number = higher priority on TCP/WSS priority queues.
    pub fn priority(&self) -> u8 {
        match self.0 {
            0 | 1 => 0,                   // P0: Handshake, Control RPC, Keyboard Input
            16..=255 | 512..=32_767 => 1, // P1: Terminal Output Streams (v3 + expanded v4)
            2..=15 => 2,                  // P2: State Event Stream & Bulk Control RPC
            _ => 3,                       // P3: File Transfers (256..=511 + 32768..=65535)
        }
    }
}

fn fnv1a_32(bytes: &[u8]) -> u32 {
    let mut h: u32 = 2166136261;
    for b in bytes {
        h ^= *b as u32;
        h = h.wrapping_mul(16777619);
    }
    h
}

/// L2 Wire messages exchanged between a Node and `nyaterminal-relay`.
/// NOTE: New variants MUST be appended at the end to preserve postcard compatibility with v3 peers.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum RelayWire {
    AuthHello {
        protocol_version: u16,
        node_id: NodeId,
        ed25519_pubkey: [u8; 32],
        x25519_pubkey: [u8; 32],
        timestamp: i64,
        signature: Vec<u8>,
        lan_endpoints: Vec<String>,
        capabilities: Capabilities,
        platform: Platform,
        carrier: String,
        #[serde(default)]
        version: String,
    },
    AuthAck {
        ok: bool,
        error: Option<String>,
        directory: Vec<NodeInfo>,
    },
    DirectoryUpdate {
        nodes: Vec<NodeInfo>,
    },
    NodeRevoked {
        node_id: NodeId,
    },
    UpdateEndpoints {
        lan_endpoints: Vec<String>,
    },
    PatchNodeLabels {
        node_id: NodeId,
        patch: LabelPatch,
    },
    Ping {
        nonce: u64,
        ts_ms: u64,
    },
    Pong {
        nonce: u64,
        ts_ms: u64,
    },
    /// Blind E2EE forwarding envelope. Relay reads only routing header and lane priority.
    RelayEnvelope {
        src_node: NodeId,
        dst_node: NodeId,
        lane: LaneId,
        payload: Vec<u8>,
    },
    RelayDeliveryError {
        dst_node: NodeId,
        reason: String,
    },
    // --- Protocol v4 additions (only sent to v4-capable relays/nodes) ---
    AuthHelloV4 {
        protocol_version: u16,
        min_protocol_version: u16,
        node_id: NodeId,
        ed25519_pubkey: [u8; 32],
        x25519_pubkey: [u8; 32],
        identity_binding_sig: Vec<u8>,
        capabilities: Capabilities,
        platform: Platform,
        carrier: String,
        version: String,
        lan_endpoints: Vec<String>,
        timestamp: i64,
        server_nonce: [u8; 32],
        relay_host: String,
        signature: Vec<u8>,
    },
    AuthAckV4 {
        ok: bool,
        error: Option<String>,
        negotiated_protocol_version: u16,
        directory_seq: u64,
        directory: Vec<NodeInfoV4>,
    },
    DirectoryUpdateV4 {
        seq: u64,
        nodes: Vec<NodeInfoV4>,
    },
}

/// Encrypted payload inside Noise_IK `HandshakeInitV4`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HandshakeInitPayloadV4 {
    pub protocol_version: u16,
    pub min_protocol_version: u16,
    pub timestamp_ms: u64,
}

/// Encrypted payload inside Noise_IK `HandshakeRespV4`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HandshakeRespPayloadV4 {
    pub negotiated_protocol_version: u16,
}

/// L3 End-to-End Encrypted Session packet (node <-> node, opaque to relay).
/// NOTE: New variants MUST be appended at the end to preserve postcard compatibility with v3 peers.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum E2eePacket {
    HandshakeInit {
        session_id: u64,
        initiator_node: NodeId,
        noise_msg: Vec<u8>,
    },
    HandshakeResp {
        session_id: u64,
        responder_node: NodeId,
        noise_msg: Vec<u8>,
    },
    /// Ciphertext produced by Noise StatelessTransportState using explicit `nonce`.
    Cipher {
        session_id: u64,
        nonce: u64,
        ciphertext: Vec<u8>,
    },
    /// Keepalive / path probe for seamless Direct <-> Relay migration.
    SessionPing {
        session_id: u64,
        nonce: u64,
    },
    SessionPong {
        session_id: u64,
        nonce: u64,
    },
    // --- Protocol v4 additions ---
    HandshakeInitV4 {
        session_id: u64,
        initiator_node: NodeId,
        responder_node: NodeId,
        noise_msg: Vec<u8>,
    },
    HandshakeRespV4 {
        session_id: u64,
        responder_node: NodeId,
        noise_msg: Vec<u8>,
    },
    /// In-place session rekey preserving `sub_id` and per-lane sequence state.
    RekeyInitV4 {
        old_session_id: u64,
        new_session_id: u64,
        noise_msg: Vec<u8>,
    },
    RekeyRespV4 {
        old_session_id: u64,
        new_session_id: u64,
        noise_msg: Vec<u8>,
    },
}

/// Plaintext payload inside `E2eePacket::Cipher`, carrying per-lane reliability metadata.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LaneFrame {
    pub lane: LaneId,
    pub lane_seq: u64,
    pub lane_ack: u64,
    pub body: LaneBody,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum LaneBody {
    AckOnly,
    App(Box<AppMessage>),
}

pub fn encode_wire<T: Serialize>(value: &T) -> Result<Vec<u8>, ProtoError> {
    postcard::to_allocvec(value).map_err(|e| ProtoError::Codec(e.to_string()))
}

/// Strictly decodes a postcard wire message, rejecting any unexpected trailing bytes
/// (prevents frame-splicing attacks).
pub fn decode_wire<T: for<'de> Deserialize<'de>>(bytes: &[u8]) -> Result<T, ProtoError> {
    let (val, rest) =
        postcard::take_from_bytes(bytes).map_err(|e| ProtoError::Codec(e.to_string()))?;
    if !rest.is_empty() {
        return Err(ProtoError::Codec(format!(
            "unexpected {} trailing bytes in wire frame",
            rest.len()
        )));
    }
    Ok(val)
}

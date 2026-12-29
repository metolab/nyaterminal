use nyaterminal_crypto::{
    CryptoError, HandshakeReplayCache, NodeIdentity, NoiseInitiator, NoiseSession,
    build_noise_v4_prologue, respond_noise_ik, respond_noise_ik_v4_with,
};
use nyaterminal_proto::{
    AppMessage, E2eePacket, HandshakeInitPayloadV4, HandshakeRespPayloadV4, LaneBody, LaneFrame,
    LaneId, MIN_SUPPORTED_PROTOCOL_VERSION, NodeId, PROTOCOL_VERSION, decode_wire, encode_wire,
};
use parking_lot::{Mutex, RwLock};
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use thiserror::Error;

const MAX_RETRANSMIT_BUFFER_PER_LANE: usize = 32;
const MAX_P3_RETRANSMIT_BUFFER_PER_LANE: usize = 64; // ~1 MiB window for lossless carrier switch
const MAX_REORDER_BUFFER_PER_LANE: usize = 1024;
const MAX_TOTAL_REORDER_BYTES: usize = 8 * 1024 * 1024; // 8 MiB session-wide reorder cap for P2/P3
const MAX_HIGH_PRIO_REORDER_RESERVE: usize = 1024 * 1024; // +1 MiB dedicated headroom for P0/P1
const MAX_LANES: usize = 2048;
const HANDSHAKE_MAX_CLOCK_SKEW_MS: u64 = 120_000;
const REKEY_GRACE_WINDOW: Duration = Duration::from_secs(30);
const NOISE_V4_DOMAIN: &str = "nyaterminal-noise-ik-v4";
const NOISE_V4_REKEY_DOMAIN: &str = "nyaterminal-noise-rekey-v4";

#[derive(Debug, Error)]
pub enum E2eeError {
    #[error("crypto error: {0}")]
    Crypto(#[from] CryptoError),
    #[error("codec error: {0}")]
    Codec(String),
    #[error("unexpected handshake packet")]
    UnexpectedHandshake,
    #[error("protocol version mismatch: {0}")]
    ProtocolMismatch(String),
    #[error("session id mismatch: expected {expected}, got {got}")]
    SessionMismatch { expected: u64, got: u64 },
    #[error("concurrent rekey conflict; peer holds priority")]
    RekeyConflict,
    #[error("lane reorder buffer overflow on lane {}", .0.0)]
    LaneReorderOverflow(LaneId),
    #[error("outer lane {} does not match decrypted frame lane {}", expected.0, got.0)]
    LaneMismatch { expected: LaneId, got: LaneId },
}

struct LaneState {
    next_send_seq: u64,
    next_recv_seq: u64,
    peer_acked_seq: u64,
    last_sent_ack: u64,
    needs_ack: bool,
    last_activity: Instant,
    unacked: VecDeque<(u64, LaneBody)>,
    reorder: BTreeMap<u64, (LaneBody, usize)>,
}

impl LaneState {
    fn new() -> Self {
        Self {
            next_send_seq: 1,
            next_recv_seq: 1,
            peer_acked_seq: 0,
            last_sent_ack: 0,
            needs_ack: false,
            last_activity: Instant::now(),
            unacked: VecDeque::new(),
            reorder: BTreeMap::new(),
        }
    }
}

struct LanesState {
    map: HashMap<LaneId, LaneState>,
    total_reorder_bytes: usize,
}

impl LanesState {
    fn new() -> Self {
        Self {
            map: HashMap::new(),
            total_reorder_bytes: 0,
        }
    }

    /// Reclaims oldest idle P3 transfer lanes (with no pending ACKs, reorder, or unacked data)
    /// down to a safe watermark so active interactive window lanes and in-flight downloads never
    /// lose sequence state.
    fn reclaim_idle_transfer_lanes(&mut self) {
        let target = MAX_LANES / 2;
        let mut candidates: Vec<(LaneId, Instant)> = self
            .map
            .iter()
            .filter(|&(&id, st)| {
                id.priority() >= 3
                    && !st.needs_ack
                    && st.reorder.is_empty()
                    && st.unacked.is_empty()
            })
            .map(|(&id, st)| (id, st.last_activity))
            .collect();
        candidates.sort_by_key(|(_, ts)| *ts);
        for (id, _) in candidates {
            if self.map.len() <= target {
                break;
            }
            self.map.remove(&id);
        }
    }
}

struct NoiseRotationState {
    current_session_id: u64,
    current: Arc<NoiseSession>,
    prev: Option<(u64, Arc<NoiseSession>, Instant)>,
    /// Responder parks newly negotiated key here until initiator proves receipt of `RekeyRespV4`
    /// by sending its first valid ciphertext encrypted with the new key (WireGuard-style).
    pending_next: Option<(u64, Arc<NoiseSession>, Instant)>,
    /// Tracks an outbound `RekeyInitV4` currently awaiting `RekeyRespV4`.
    rekey_in_flight: Option<(u64, Instant)>,
}

pub struct PendingRekey {
    old_session_id: u64,
    new_session_id: u64,
    init: NoiseInitiator,
}

impl PendingRekey {
    pub fn new_session_id(&self) -> u64 {
        self.new_session_id
    }
}

fn now_unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

/// Layer-3 End-to-End Encrypted Session (Node A <-> Node B) independent of underlying carrier.
///
/// Key properties:
/// - Supports both legacy Protocol v3 and hardened Protocol v4 (authenticated chunk headers,
///   per-priority nonce partitioning `<< 62` with 4 independent replay windows, prologue binding,
///   handshake replay protection, and WireGuard-style confirmed in-place Rekey preserving all
///   lanes & `sub_id`).
pub struct E2eeSession {
    negotiated_proto: u16,
    local_node: NodeId,
    remote_node: NodeId,
    remote_x25519: [u8; 32],
    noise_state: RwLock<NoiseRotationState>,
    lanes: Mutex<LanesState>,
}

impl E2eeSession {
    /// Starts a legacy Protocol v3 initiator handshake (for talking to v0.3.x hosts/peers).
    pub fn start_initiator(
        local: &NodeIdentity,
        remote_node: NodeId,
        remote_x25519: [u8; 32],
    ) -> Result<(PendingInitiator, E2eePacket), E2eeError> {
        let session_id: u64 = rand::random();
        let (init, noise_msg) = NoiseInitiator::start(local, remote_x25519)?;
        let packet = E2eePacket::HandshakeInit {
            session_id,
            initiator_node: local.node_id().clone(),
            noise_msg,
        };
        Ok((
            PendingInitiator {
                session_id,
                local_node: local.node_id().clone(),
                remote_node,
                remote_x25519,
                is_v4: false,
                init,
            },
            packet,
        ))
    }

    /// Starts a hardened Protocol v4 initiator handshake with prologue binding and encrypted version/timestamp.
    pub fn start_initiator_v4(
        local: &NodeIdentity,
        remote_node: NodeId,
        remote_x25519: [u8; 32],
    ) -> Result<(PendingInitiator, E2eePacket), E2eeError> {
        let session_id: u64 = rand::random();
        let prologue = build_noise_v4_prologue(
            NOISE_V4_DOMAIN,
            session_id,
            None,
            local.node_id(),
            &remote_node,
        );
        let payload_bytes = encode_wire(&HandshakeInitPayloadV4 {
            protocol_version: PROTOCOL_VERSION,
            min_protocol_version: MIN_SUPPORTED_PROTOCOL_VERSION,
            timestamp_ms: now_unix_ms(),
        })
        .map_err(|e| E2eeError::Codec(e.to_string()))?;
        let (init, noise_msg) =
            NoiseInitiator::start_v4(local, remote_x25519, &prologue, &payload_bytes)?;
        let packet = E2eePacket::HandshakeInitV4 {
            session_id,
            initiator_node: local.node_id().clone(),
            responder_node: remote_node.clone(),
            noise_msg,
        };
        Ok((
            PendingInitiator {
                session_id,
                local_node: local.node_id().clone(),
                remote_node,
                remote_x25519,
                is_v4: true,
                init,
            },
            packet,
        ))
    }

    /// Accepts either a legacy v3 `HandshakeInit` or a hardened v4 `HandshakeInitV4`.
    pub fn accept_responder(
        local: &NodeIdentity,
        init_packet: E2eePacket,
        expected_remote_x25519: Option<[u8; 32]>,
    ) -> Result<(Arc<Self>, E2eePacket), E2eeError> {
        Self::accept_responder_with_replay_cache(local, init_packet, expected_remote_x25519, None)
    }

    pub fn accept_responder_with_replay_cache(
        local: &NodeIdentity,
        init_packet: E2eePacket,
        expected_remote_x25519: Option<[u8; 32]>,
        replay_cache: Option<&HandshakeReplayCache>,
    ) -> Result<(Arc<Self>, E2eePacket), E2eeError> {
        match init_packet {
            E2eePacket::HandshakeInit {
                session_id,
                initiator_node,
                noise_msg,
            } => {
                let (noise, resp_msg) =
                    respond_noise_ik(local, &noise_msg, expected_remote_x25519)?;
                let remote_x = noise.remote_x25519();
                let resp = E2eePacket::HandshakeResp {
                    session_id,
                    responder_node: local.node_id().clone(),
                    noise_msg: resp_msg,
                };
                let session = Arc::new(Self {
                    negotiated_proto: 3,
                    local_node: local.node_id().clone(),
                    remote_node: initiator_node,
                    remote_x25519: remote_x,
                    noise_state: RwLock::new(NoiseRotationState {
                        current_session_id: session_id,
                        current: Arc::new(noise),
                        prev: None,
                        pending_next: None,
                        rekey_in_flight: None,
                    }),
                    lanes: Mutex::new(LanesState::new()),
                });
                Ok((session, resp))
            }
            E2eePacket::HandshakeInitV4 {
                session_id,
                initiator_node,
                responder_node,
                noise_msg,
            } => {
                if responder_node != *local.node_id() {
                    return Err(E2eeError::UnexpectedHandshake);
                }
                let expected_x = expected_remote_x25519.ok_or_else(|| {
                    E2eeError::Crypto(CryptoError::InvalidKey(
                        "v4 responder requires expected_remote_x25519".into(),
                    ))
                })?;
                let prologue = build_noise_v4_prologue(
                    NOISE_V4_DOMAIN,
                    session_id,
                    None,
                    &initiator_node,
                    local.node_id(),
                );

                // Validate init payload and derive the true negotiated version BEFORE inserting
                // the ephemeral key into `replay_cache` and BEFORE encrypting the response payload.
                let mut validation_err: Option<E2eeError> = None;
                let res = respond_noise_ik_v4_with(
                    local,
                    &noise_msg,
                    expected_x,
                    &prologue,
                    replay_cache,
                    |init_payload_bytes| {
                        let init_payload: HandshakeInitPayloadV4 =
                            match decode_wire(init_payload_bytes) {
                                Ok(p) => p,
                                Err(e) => {
                                    validation_err = Some(E2eeError::Codec(e.to_string()));
                                    return Err(CryptoError::Noise(
                                        "invalid v4 init payload".into(),
                                    ));
                                }
                            };
                        if init_payload.protocol_version < 4
                            || init_payload.min_protocol_version > PROTOCOL_VERSION
                            || init_payload.min_protocol_version > init_payload.protocol_version
                        {
                            validation_err = Some(E2eeError::ProtocolMismatch(format!(
                                "remote {}..={} incompatible with local v4 (4..={})",
                                init_payload.min_protocol_version,
                                init_payload.protocol_version,
                                PROTOCOL_VERSION
                            )));
                            return Err(CryptoError::Noise("v4 protocol mismatch".into()));
                        }
                        if now_unix_ms().abs_diff(init_payload.timestamp_ms)
                            > HANDSHAKE_MAX_CLOCK_SKEW_MS
                        {
                            return Err(CryptoError::HandshakeReplay);
                        }
                        let negotiated = init_payload.protocol_version.min(PROTOCOL_VERSION);
                        let resp_payload = encode_wire(&HandshakeRespPayloadV4 {
                            negotiated_protocol_version: negotiated,
                        })
                        .map_err(|e| {
                            validation_err = Some(E2eeError::Codec(e.to_string()));
                            CryptoError::Noise("encode v4 resp payload".into())
                        })?;
                        Ok((resp_payload, negotiated))
                    },
                );
                if let Some(err) = validation_err {
                    return Err(err);
                }
                let (noise, resp_msg, negotiated) = res?;

                let resp = E2eePacket::HandshakeRespV4 {
                    session_id,
                    responder_node: local.node_id().clone(),
                    noise_msg: resp_msg,
                };
                let session = Arc::new(Self {
                    negotiated_proto: negotiated,
                    local_node: local.node_id().clone(),
                    remote_node: initiator_node,
                    remote_x25519: expected_x,
                    noise_state: RwLock::new(NoiseRotationState {
                        current_session_id: session_id,
                        current: Arc::new(noise),
                        prev: None,
                        pending_next: None,
                        rekey_in_flight: None,
                    }),
                    lanes: Mutex::new(LanesState::new()),
                });
                Ok((session, resp))
            }
            _ => Err(E2eeError::UnexpectedHandshake),
        }
    }

    pub fn negotiated_protocol_version(&self) -> u16 {
        self.negotiated_proto
    }

    pub fn session_id(&self) -> u64 {
        self.noise_state.read().current_session_id
    }

    pub fn accepts_session_id(&self, sid: u64) -> bool {
        let g = self.noise_state.read();
        if sid == g.current_session_id {
            return true;
        }
        if let Some((next_id, _, created_at)) = &g.pending_next
            && *next_id == sid
            && created_at.elapsed() <= REKEY_GRACE_WINDOW
        {
            return true;
        }
        if let Some((prev_id, _, rotated_at)) = &g.prev {
            return *prev_id == sid && rotated_at.elapsed() <= REKEY_GRACE_WINDOW;
        }
        false
    }

    pub fn remote_node(&self) -> &NodeId {
        &self.remote_node
    }

    pub fn should_rekey(&self) -> bool {
        if self.negotiated_proto < 4 {
            return false;
        }
        let g = self.noise_state.read();
        let in_flight = g
            .rekey_in_flight
            .is_some_and(|(_, ts)| ts.elapsed() <= REKEY_GRACE_WINDOW);
        let pending = g
            .pending_next
            .as_ref()
            .is_some_and(|(_, _, ts)| ts.elapsed() <= REKEY_GRACE_WINDOW);
        !in_flight && !pending && g.current.should_rekey()
    }

    /// Initiates an in-place v4 session rekey preserving all per-lane sequence state and `sub_id`.
    pub fn start_rekey_v4(
        &self,
        local: &NodeIdentity,
    ) -> Result<(PendingRekey, E2eePacket), E2eeError> {
        if self.negotiated_proto < 4 {
            return Err(E2eeError::UnexpectedHandshake);
        }
        let (old_session_id, new_session_id) = {
            let mut g = self.noise_state.write();
            if g.rekey_in_flight
                .is_some_and(|(_, ts)| ts.elapsed() <= REKEY_GRACE_WINDOW)
            {
                return Err(E2eeError::RekeyConflict);
            }
            if g.pending_next
                .as_ref()
                .is_some_and(|(_, _, ts)| ts.elapsed() <= REKEY_GRACE_WINDOW)
            {
                return Err(E2eeError::RekeyConflict);
            }
            let old_id = g.current_session_id;
            let prev_id = g.prev.as_ref().map(|(id, _, _)| *id);
            let mut new_id: u64 = rand::random();
            while new_id == old_id || Some(new_id) == prev_id {
                new_id = new_id.wrapping_add(1);
            }
            g.rekey_in_flight = Some((new_id, Instant::now()));
            (old_id, new_id)
        };

        let prologue = build_noise_v4_prologue(
            NOISE_V4_REKEY_DOMAIN,
            new_session_id,
            Some(old_session_id),
            &self.local_node,
            &self.remote_node,
        );
        let payload = encode_wire(&HandshakeInitPayloadV4 {
            protocol_version: self.negotiated_proto,
            min_protocol_version: MIN_SUPPORTED_PROTOCOL_VERSION,
            timestamp_ms: now_unix_ms(),
        })
        .map_err(|e| {
            self.cancel_rekey_v4(new_session_id);
            E2eeError::Codec(e.to_string())
        })?;
        let (init, noise_msg) =
            NoiseInitiator::start_v4(local, self.remote_x25519, &prologue, &payload).map_err(
                |e| {
                    self.cancel_rekey_v4(new_session_id);
                    E2eeError::Crypto(e)
                },
            )?;
        Ok((
            PendingRekey {
                old_session_id,
                new_session_id,
                init,
            },
            E2eePacket::RekeyInitV4 {
                old_session_id,
                new_session_id,
                noise_msg,
            },
        ))
    }

    /// Cancels an abandoned outbound rekey attempt (e.g., on timeout) so a future rekey can run.
    pub fn cancel_rekey_v4(&self, new_session_id: u64) {
        let mut g = self.noise_state.write();
        if let Some((in_flight_id, _)) = g.rekey_in_flight
            && in_flight_id == new_session_id
        {
            g.rekey_in_flight = None;
        }
    }

    /// Responder handles `E2eePacket::RekeyInitV4` using WireGuard-style confirmed promotion:
    /// the newly negotiated session is stored in `pending_next` while outbound encryption stays
    /// on `current` (`old_session_id`) until the initiator's first ciphertext using `new_session_id`
    /// decrypts successfully. Simultaneous rekeys are resolved deterministically by `NodeId` order.
    pub fn accept_rekey_v4(
        &self,
        local: &NodeIdentity,
        pkt: E2eePacket,
        replay_cache: Option<&HandshakeReplayCache>,
    ) -> Result<E2eePacket, E2eeError> {
        let E2eePacket::RekeyInitV4 {
            old_session_id,
            new_session_id,
            noise_msg,
        } = pkt
        else {
            return Err(E2eeError::UnexpectedHandshake);
        };
        if self.negotiated_proto < 4 {
            return Err(E2eeError::UnexpectedHandshake);
        }

        // Pre-validate session ID and simultaneous-rekey tie-breaker before DH work.
        {
            let g = self.noise_state.read();
            if old_session_id != g.current_session_id || new_session_id == g.current_session_id {
                return Err(E2eeError::SessionMismatch {
                    expected: g.current_session_id,
                    got: old_session_id,
                });
            }
            if g.rekey_in_flight
                .is_some_and(|(_, ts)| ts.elapsed() <= REKEY_GRACE_WINDOW)
                && self.local_node.as_str() < self.remote_node.as_str()
            {
                return Err(E2eeError::RekeyConflict);
            }
        }

        let prologue = build_noise_v4_prologue(
            NOISE_V4_REKEY_DOMAIN,
            new_session_id,
            Some(old_session_id),
            &self.remote_node,
            &self.local_node,
        );
        let negotiated = self.negotiated_proto;
        let mut validation_err: Option<E2eeError> = None;
        let res = respond_noise_ik_v4_with(
            local,
            &noise_msg,
            self.remote_x25519,
            &prologue,
            replay_cache,
            |init_payload_bytes| {
                let init_payload: HandshakeInitPayloadV4 = match decode_wire(init_payload_bytes) {
                    Ok(p) => p,
                    Err(e) => {
                        validation_err = Some(E2eeError::Codec(e.to_string()));
                        return Err(CryptoError::Noise("invalid rekey init payload".into()));
                    }
                };
                if init_payload.protocol_version < 4
                    || init_payload.min_protocol_version > negotiated
                {
                    validation_err = Some(E2eeError::ProtocolMismatch(format!(
                        "rekey protocol mismatch: peer {}..={}, session {negotiated}",
                        init_payload.min_protocol_version, init_payload.protocol_version
                    )));
                    return Err(CryptoError::Noise("rekey protocol mismatch".into()));
                }
                if now_unix_ms().abs_diff(init_payload.timestamp_ms) > HANDSHAKE_MAX_CLOCK_SKEW_MS {
                    return Err(CryptoError::HandshakeReplay);
                }
                let resp_payload = encode_wire(&HandshakeRespPayloadV4 {
                    negotiated_protocol_version: negotiated,
                })
                .map_err(|e| {
                    validation_err = Some(E2eeError::Codec(e.to_string()));
                    CryptoError::Noise("encode rekey resp payload".into())
                })?;
                Ok((resp_payload, ()))
            },
        );
        if let Some(err) = validation_err {
            return Err(err);
        }
        let (new_noise, resp_msg, ()) = res?;

        let mut g = self.noise_state.write();
        if g.current_session_id != old_session_id {
            return Err(E2eeError::SessionMismatch {
                expected: g.current_session_id,
                got: old_session_id,
            });
        }
        if g.rekey_in_flight
            .is_some_and(|(_, ts)| ts.elapsed() <= REKEY_GRACE_WINDOW)
        {
            if self.local_node.as_str() < self.remote_node.as_str() {
                return Err(E2eeError::RekeyConflict);
            }
            // Peer won deterministic tie-breaker; yield our outbound rekey.
            g.rekey_in_flight = None;
        }
        // Park in `pending_next` without switching outbound `current` yet!
        g.pending_next = Some((new_session_id, Arc::new(new_noise), Instant::now()));

        Ok(E2eePacket::RekeyRespV4 {
            old_session_id,
            new_session_id,
            noise_msg: resp_msg,
        })
    }

    /// Initiator completes `PendingRekey` upon receiving `E2eePacket::RekeyRespV4`.
    pub fn finish_rekey_v4(&self, pending: PendingRekey, pkt: E2eePacket) -> Result<(), E2eeError> {
        let pending_new_id = pending.new_session_id;
        let res = self.finish_rekey_v4_inner(pending, pkt);
        if res.is_err() {
            self.cancel_rekey_v4(pending_new_id);
        }
        res
    }

    fn finish_rekey_v4_inner(
        &self,
        pending: PendingRekey,
        pkt: E2eePacket,
    ) -> Result<(), E2eeError> {
        let E2eePacket::RekeyRespV4 {
            old_session_id,
            new_session_id,
            noise_msg,
        } = pkt
        else {
            return Err(E2eeError::UnexpectedHandshake);
        };
        if old_session_id != pending.old_session_id || new_session_id != pending.new_session_id {
            return Err(E2eeError::SessionMismatch {
                expected: pending.new_session_id,
                got: new_session_id,
            });
        }
        let (new_noise, resp_payload_bytes) = pending.init.finish_with_payload(&noise_msg)?;
        let resp_payload: HandshakeRespPayloadV4 =
            decode_wire(&resp_payload_bytes).map_err(|e| E2eeError::Codec(e.to_string()))?;
        if resp_payload.negotiated_protocol_version != self.negotiated_proto {
            return Err(E2eeError::ProtocolMismatch(format!(
                "rekey resp negotiated version {} != session {}",
                resp_payload.negotiated_protocol_version, self.negotiated_proto
            )));
        }

        let mut g = self.noise_state.write();
        if g.current_session_id != pending.old_session_id {
            return Err(E2eeError::SessionMismatch {
                expected: g.current_session_id,
                got: pending.old_session_id,
            });
        }
        let prev = std::mem::replace(&mut g.current, Arc::new(new_noise));
        g.prev = Some((g.current_session_id, prev, Instant::now()));
        g.current_session_id = new_session_id;
        g.rekey_in_flight = None;
        g.pending_next = None;
        Ok(())
    }

    /// Reclaims state for a closed window or finished file transfer lane.
    pub fn close_lane(&self, lane: LaneId) {
        if matches!(
            lane,
            LaneId::CONTROL | LaneId::EVENTS | LaneId::BULK_RPC | LaneId::AGENT_STREAM
        ) {
            return;
        }
        let mut lanes = self.lanes.lock();
        if let Some(st) = lanes.map.remove(&lane) {
            let freed: usize = st.reorder.values().map(|(_, sz)| *sz).sum();
            lanes.total_reorder_bytes = lanes.total_reorder_bytes.saturating_sub(freed);
        }
    }

    /// Collects cumulative ACKs for all lanes that received application data since the last
    /// advertised ACK. Pure `LaneAckBatch` control frames do not trigger another ACK, preventing
    /// idle ACK ping-pong loops.
    pub fn take_pending_acks(&self) -> Vec<(LaneId, u64)> {
        let mut lanes = self.lanes.lock();
        let mut acks = Vec::new();
        for (&lane, st) in lanes.map.iter_mut() {
            let cur_ack = st.next_recv_seq.saturating_sub(1);
            if st.needs_ack && cur_ack > st.last_sent_ack {
                st.last_sent_ack = cur_ack;
                st.needs_ack = false;
                acks.push((lane, cur_ack));
            }
        }
        acks
    }

    /// Encrypts an application message on `lane`.
    pub fn seal(&self, lane: LaneId, msg: AppMessage) -> Result<E2eePacket, E2eeError> {
        let frame = {
            let mut lanes = self.lanes.lock();
            if lanes.map.len() >= MAX_LANES && !lanes.map.contains_key(&lane) {
                lanes.reclaim_idle_transfer_lanes();
                if lanes.map.len() >= MAX_LANES {
                    return Err(E2eeError::Codec("too many active E2EE lanes".into()));
                }
            }
            let st = lanes.map.entry(lane).or_insert_with(LaneState::new);
            st.last_activity = Instant::now();
            let seq = st.next_send_seq;
            st.next_send_seq = st
                .next_send_seq
                .checked_add(1)
                .ok_or_else(|| E2eeError::Codec("lane send seq overflow".into()))?;
            let ack = st.next_recv_seq.saturating_sub(1);
            if ack > st.last_sent_ack {
                st.last_sent_ack = ack;
            }
            st.needs_ack = false;
            let body = LaneBody::App(Box::new(msg));
            let cap = if lane.priority() >= 3 {
                MAX_P3_RETRANSMIT_BUFFER_PER_LANE
            } else {
                MAX_RETRANSMIT_BUFFER_PER_LANE
            };
            st.unacked.push_back((seq, body.clone()));
            while st.unacked.len() > cap {
                st.unacked.pop_front();
            }
            LaneFrame {
                lane,
                lane_seq: seq,
                lane_ack: ack,
                body,
            }
        };
        self.encrypt_lane_frame(&frame)
    }

    /// Re-encrypts all currently unacked frames across all lanes (called on carrier switch).
    pub fn replay_unacked(&self) -> Result<Vec<(LaneId, E2eePacket)>, E2eeError> {
        let pending: Vec<LaneFrame> = {
            let lanes = self.lanes.lock();
            let mut out = Vec::new();
            for (&lane, st) in lanes.map.iter() {
                let ack = st.next_recv_seq.saturating_sub(1);
                for (seq, body) in &st.unacked {
                    if *seq > st.peer_acked_seq {
                        out.push(LaneFrame {
                            lane,
                            lane_seq: *seq,
                            lane_ack: ack,
                            body: body.clone(),
                        });
                    }
                }
            }
            out
        };
        let mut packets = Vec::with_capacity(pending.len());
        for frame in pending {
            let lane = frame.lane;
            let pkt = self.encrypt_lane_frame(&frame)?;
            packets.push((lane, pkt));
        }
        Ok(packets)
    }

    fn encrypt_lane_frame(&self, frame: &LaneFrame) -> Result<E2eePacket, E2eeError> {
        let plain = encode_wire(frame).map_err(|e| E2eeError::Codec(e.to_string()))?;
        let (session_id, noise) = {
            let g = self.noise_state.read();
            (g.current_session_id, g.current.clone())
        };
        let (nonce, ciphertext) = noise.encrypt_for_priority(frame.lane.priority(), &plain)?;
        Ok(E2eePacket::Cipher {
            session_id,
            nonce,
            ciphertext,
        })
    }

    /// Decrypts an incoming `E2eePacket::Cipher` while enforcing outer-to-inner lane binding
    /// and pre-AEAD priority partition verification.
    pub fn open_on_lane(
        &self,
        outer_lane: LaneId,
        packet: E2eePacket,
    ) -> Result<Vec<(LaneId, AppMessage)>, E2eeError> {
        self.open_inner(Some(outer_lane), packet)
    }

    /// Legacy open without outer lane check; prefer [`Self::open_on_lane`] everywhere.
    pub fn open(&self, packet: E2eePacket) -> Result<Vec<(LaneId, AppMessage)>, E2eeError> {
        self.open_inner(None, packet)
    }

    fn open_inner(
        &self,
        outer_lane: Option<LaneId>,
        packet: E2eePacket,
    ) -> Result<Vec<(LaneId, AppMessage)>, E2eeError> {
        let E2eePacket::Cipher {
            session_id,
            nonce,
            ciphertext,
        } = packet
        else {
            return Ok(Vec::new());
        };

        let (noise, from_pending_next) = {
            let g = self.noise_state.read();
            if session_id == g.current_session_id {
                (g.current.clone(), false)
            } else if let Some((next_id, next_noise, created_at)) = &g.pending_next
                && *next_id == session_id
                && created_at.elapsed() <= REKEY_GRACE_WINDOW
            {
                (next_noise.clone(), true)
            } else if let Some((prev_id, prev_noise, rotated_at)) = &g.prev
                && *prev_id == session_id
                && rotated_at.elapsed() <= REKEY_GRACE_WINDOW
            {
                (prev_noise.clone(), false)
            } else {
                return Err(E2eeError::SessionMismatch {
                    expected: g.current_session_id,
                    got: session_id,
                });
            }
        };

        let expected_prio = outer_lane.map(|l| l.priority());
        let plain = noise.decrypt_for_priority(expected_prio, nonce, &ciphertext)?;

        // WireGuard-style confirmed promotion: ONLY after AEAD decryption under `pending_next`
        // succeeds do we switch outbound traffic to the new key and demote old `current` -> `prev`.
        if from_pending_next {
            let mut g = self.noise_state.write();
            if let Some((next_id, _, _)) = &g.pending_next
                && *next_id == session_id
                && let Some((pid, pnoise, _)) = g.pending_next.take()
            {
                let old_id = g.current_session_id;
                let old_noise = std::mem::replace(&mut g.current, pnoise);
                g.prev = Some((old_id, old_noise, Instant::now()));
                g.current_session_id = pid;
                g.rekey_in_flight = None;
            }
        }

        let plain_len = plain.len();
        let frame: LaneFrame = decode_wire(&plain).map_err(|e| E2eeError::Codec(e.to_string()))?;

        if let Some(expected_lane) = outer_lane
            && frame.lane != expected_lane
        {
            return Err(E2eeError::LaneMismatch {
                expected: expected_lane,
                got: frame.lane,
            });
        }

        let mut ready = Vec::new();
        let mut ack_batches: Vec<Vec<(LaneId, u64)>> = Vec::new();
        {
            let mut lanes = self.lanes.lock();
            if lanes.map.len() >= MAX_LANES && !lanes.map.contains_key(&frame.lane) {
                lanes.reclaim_idle_transfer_lanes();
                if lanes.map.len() >= MAX_LANES {
                    return Err(E2eeError::Codec("too many active E2EE lanes".into()));
                }
            }
            let LanesState {
                map,
                total_reorder_bytes,
            } = &mut *lanes;
            let st = map.entry(frame.lane).or_insert_with(LaneState::new);
            st.last_activity = Instant::now();

            // Trim acknowledged outbound frames (reject impossible future ACKs >= next_send_seq).
            if frame.lane_ack > st.peer_acked_seq && frame.lane_ack < st.next_send_seq {
                st.peer_acked_seq = frame.lane_ack;
                while let Some((seq, _)) = st.unacked.front() {
                    if *seq <= st.peer_acked_seq {
                        st.unacked.pop_front();
                    } else {
                        break;
                    }
                }
            }

            if matches!(frame.body, LaneBody::AckOnly) {
                return Ok(ready);
            }

            // Duplicate or already delivered frame -> drop cleanly.
            if frame.lane_seq < st.next_recv_seq {
                return Ok(ready);
            }

            let mut deliver = |body: LaneBody,
                               next_recv_seq: &mut u64,
                               needs_ack: &mut bool|
             -> Result<(), E2eeError> {
                *next_recv_seq = next_recv_seq
                    .checked_add(1)
                    .ok_or_else(|| E2eeError::Codec("lane recv seq overflow".into()))?;
                if let LaneBody::App(boxed) = body {
                    match *boxed {
                        AppMessage::LaneAckBatch { acks } => ack_batches.push(acks),
                        other => {
                            *needs_ack = true;
                            ready.push((frame.lane, other));
                        }
                    }
                }
                Ok(())
            };

            if frame.lane_seq == st.next_recv_seq {
                // In-order fast-path: deliver immediately WITHOUT touching reorder quotas, so a
                // full P3 reorder buffer can never deadlock the gap-filling packet or P0 CONTROL.
                deliver(frame.body, &mut st.next_recv_seq, &mut st.needs_ack)?;
                while let Some((body, sz)) = st.reorder.remove(&st.next_recv_seq) {
                    *total_reorder_bytes = total_reorder_bytes.saturating_sub(sz);
                    deliver(body, &mut st.next_recv_seq, &mut st.needs_ack)?;
                }
            } else if !st.reorder.contains_key(&frame.lane_seq) {
                let byte_limit = if frame.lane.priority() <= 1 {
                    MAX_TOTAL_REORDER_BYTES + MAX_HIGH_PRIO_REORDER_RESERVE
                } else {
                    MAX_TOTAL_REORDER_BYTES
                };
                if st.reorder.len() >= MAX_REORDER_BUFFER_PER_LANE
                    || total_reorder_bytes.saturating_add(plain_len) > byte_limit
                {
                    return Err(E2eeError::LaneReorderOverflow(frame.lane));
                }
                st.reorder.insert(frame.lane_seq, (frame.body, plain_len));
                *total_reorder_bytes = total_reorder_bytes.saturating_add(plain_len);
            }

            // Apply any received cumulative ACK batches across all lanes.
            for batch in ack_batches {
                for (ack_lane, ack_seq) in batch {
                    if let Some(target_st) = map.get_mut(&ack_lane)
                        && ack_seq > target_st.peer_acked_seq
                        && ack_seq < target_st.next_send_seq
                    {
                        target_st.peer_acked_seq = ack_seq;
                        while let Some((seq, _)) = target_st.unacked.front() {
                            if *seq <= target_st.peer_acked_seq {
                                target_st.unacked.pop_front();
                            } else {
                                break;
                            }
                        }
                    }
                }
            }
        }
        Ok(ready)
    }
}

pub struct PendingInitiator {
    session_id: u64,
    local_node: NodeId,
    remote_node: NodeId,
    remote_x25519: [u8; 32],
    is_v4: bool,
    init: NoiseInitiator,
}

impl PendingInitiator {
    pub fn session_id(&self) -> u64 {
        self.session_id
    }

    pub fn finish(self, resp: E2eePacket) -> Result<Arc<E2eeSession>, E2eeError> {
        match (self.is_v4, resp) {
            (
                false,
                E2eePacket::HandshakeResp {
                    session_id,
                    responder_node,
                    noise_msg,
                },
            ) => {
                if session_id != self.session_id {
                    return Err(E2eeError::SessionMismatch {
                        expected: self.session_id,
                        got: session_id,
                    });
                }
                if responder_node != self.remote_node {
                    return Err(E2eeError::UnexpectedHandshake);
                }
                let noise = self.init.finish(&noise_msg)?;
                Ok(Arc::new(E2eeSession {
                    negotiated_proto: 3,
                    local_node: self.local_node,
                    remote_node: self.remote_node,
                    remote_x25519: self.remote_x25519,
                    noise_state: RwLock::new(NoiseRotationState {
                        current_session_id: session_id,
                        current: Arc::new(noise),
                        prev: None,
                        pending_next: None,
                        rekey_in_flight: None,
                    }),
                    lanes: Mutex::new(LanesState::new()),
                }))
            }
            (
                true,
                E2eePacket::HandshakeRespV4 {
                    session_id,
                    responder_node,
                    noise_msg,
                },
            ) => {
                if session_id != self.session_id {
                    return Err(E2eeError::SessionMismatch {
                        expected: self.session_id,
                        got: session_id,
                    });
                }
                if responder_node != self.remote_node {
                    return Err(E2eeError::UnexpectedHandshake);
                }
                let (noise, payload_bytes) = self.init.finish_with_payload(&noise_msg)?;
                let resp_payload: HandshakeRespPayloadV4 =
                    decode_wire(&payload_bytes).map_err(|e| E2eeError::Codec(e.to_string()))?;
                if !(4..=PROTOCOL_VERSION).contains(&resp_payload.negotiated_protocol_version) {
                    return Err(E2eeError::ProtocolMismatch(format!(
                        "invalid v4 negotiated protocol version {}",
                        resp_payload.negotiated_protocol_version
                    )));
                }
                Ok(Arc::new(E2eeSession {
                    negotiated_proto: resp_payload.negotiated_protocol_version,
                    local_node: self.local_node,
                    remote_node: self.remote_node,
                    remote_x25519: self.remote_x25519,
                    noise_state: RwLock::new(NoiseRotationState {
                        current_session_id: session_id,
                        current: Arc::new(noise),
                        prev: None,
                        pending_next: None,
                        rekey_in_flight: None,
                    }),
                    lanes: Mutex::new(LanesState::new()),
                }))
            }
            _ => Err(E2eeError::UnexpectedHandshake),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use nyaterminal_proto::{RpcOp, WindowId};

    fn make_v4_pair() -> (
        NodeIdentity,
        NodeIdentity,
        Arc<E2eeSession>,
        Arc<E2eeSession>,
    ) {
        let alice = NodeIdentity::generate();
        let bob = NodeIdentity::generate();
        let (pending, init_pkt) =
            E2eeSession::start_initiator_v4(&alice, bob.node_id().clone(), bob.x25519_pubkey())
                .unwrap();
        let (bob_sess, resp_pkt) =
            E2eeSession::accept_responder(&bob, init_pkt, Some(alice.x25519_pubkey())).unwrap();
        let alice_sess = pending.finish(resp_pkt).unwrap();
        (alice, bob, alice_sess, bob_sess)
    }

    #[test]
    fn e2ee_per_lane_ordering_and_replay_dedup() {
        let alice = NodeIdentity::generate();
        let bob = NodeIdentity::generate();

        let (pending, init_pkt) =
            E2eeSession::start_initiator(&alice, bob.node_id().clone(), bob.x25519_pubkey())
                .unwrap();
        let (bob_sess, resp_pkt) =
            E2eeSession::accept_responder(&bob, init_pkt, Some(alice.x25519_pubkey())).unwrap();
        let alice_sess = pending.finish(resp_pkt).unwrap();

        let p1 = alice_sess
            .seal(
                LaneId::CONTROL,
                AppMessage::RpcRequest {
                    req_id: 1,
                    op: RpcOp::Ping,
                },
            )
            .unwrap();
        let p2 = alice_sess
            .seal(
                LaneId::CONTROL,
                AppMessage::RpcRequest {
                    req_id: 2,
                    op: RpcOp::ListWindows,
                },
            )
            .unwrap();

        assert!(
            bob_sess
                .open_on_lane(LaneId::CONTROL, p2)
                .unwrap()
                .is_empty()
        );
        let delivered = bob_sess.open_on_lane(LaneId::CONTROL, p1).unwrap();
        assert_eq!(delivered.len(), 2);

        let replayed = alice_sess.replay_unacked().unwrap();
        assert_eq!(replayed.len(), 2);
        for (lane, rp) in replayed {
            assert!(bob_sess.open_on_lane(lane, rp).unwrap().is_empty());
        }
    }

    #[test]
    fn e2ee_v4_handshake_rekey_confirmed_promotion_and_no_ack_pingpong() {
        let alice = NodeIdentity::generate();
        let bob = NodeIdentity::generate();
        let replay = HandshakeReplayCache::default();

        let (pending, init_pkt) =
            E2eeSession::start_initiator_v4(&alice, bob.node_id().clone(), bob.x25519_pubkey())
                .unwrap();
        let (bob_sess, resp_pkt) = E2eeSession::accept_responder_with_replay_cache(
            &bob,
            init_pkt.clone(),
            Some(alice.x25519_pubkey()),
            Some(&replay),
        )
        .unwrap();
        // Replay must fail!
        assert!(
            E2eeSession::accept_responder_with_replay_cache(
                &bob,
                init_pkt,
                Some(alice.x25519_pubkey()),
                Some(&replay),
            )
            .is_err()
        );

        let alice_sess = pending.finish(resp_pkt).unwrap();
        assert_eq!(alice_sess.negotiated_protocol_version(), PROTOCOL_VERSION);

        // Outer lane tampering (e.g. relay demoting P0 CONTROL frame to P3 FILE lane) must fail.
        let ctrl_pkt = alice_sess
            .seal(
                LaneId::CONTROL,
                AppMessage::RpcRequest {
                    req_id: 1,
                    op: RpcOp::Ping,
                },
            )
            .unwrap();
        assert!(
            bob_sess
                .open_on_lane(LaneId::for_transfer_v4(1), ctrl_pkt.clone())
                .is_err()
        );
        assert_eq!(
            bob_sess
                .open_on_lane(LaneId::CONTROL, ctrl_pkt)
                .unwrap()
                .len(),
            1
        );

        // Unidirectional lane ACK batch trims unacked buffer AND must not trigger an ACK loop!
        let win_lane = LaneId::for_window_v4(&WindowId::new());
        let data_pkt = alice_sess
            .seal(
                win_lane,
                AppMessage::TerminalData {
                    window_id: WindowId::new(),
                    epoch: 1,
                    seq_start: 0,
                    seq_end: 5,
                    bytes: b"hello".to_vec(),
                },
            )
            .unwrap();
        assert_eq!(bob_sess.open_on_lane(win_lane, data_pkt).unwrap().len(), 1);
        let acks = bob_sess.take_pending_acks();
        assert!(acks.iter().any(|(l, s)| *l == win_lane && *s == 1));
        assert!(bob_sess.take_pending_acks().is_empty());

        let ack_pkt = bob_sess
            .seal(LaneId::CONTROL, AppMessage::LaneAckBatch { acks })
            .unwrap();
        assert!(
            alice_sess
                .open_on_lane(LaneId::CONTROL, ack_pkt)
                .unwrap()
                .is_empty()
        );
        assert!(alice_sess.replay_unacked().unwrap().is_empty());
        // Critical: receiving `LaneAckBatch` must NOT schedule another ACK on Alice!
        assert!(
            alice_sess.take_pending_acks().is_empty(),
            "receiving LaneAckBatch must not cause ACK ping-pong"
        );

        // WireGuard-style confirmed Rekey:
        let old_sid = alice_sess.session_id();
        let inflight_old = alice_sess
            .seal(
                LaneId::CONTROL,
                AppMessage::RpcRequest {
                    req_id: 99,
                    op: RpcOp::Ping,
                },
            )
            .unwrap();
        let (pending_rk, rk_init) = alice_sess.start_rekey_v4(&alice).unwrap();
        let new_sid = pending_rk.new_session_id();
        let rk_resp = bob_sess
            .accept_rekey_v4(&bob, rk_init, Some(&replay))
            .unwrap();

        // Responder MUST keep encrypting under `old_sid` BEFORE initiator confirms `new_sid`,
        // so frames sent by Bob while `RekeyRespV4` is still in flight decrypt cleanly on Alice!
        assert_eq!(bob_sess.session_id(), old_sid);
        let bob_before_confirm = bob_sess
            .seal(
                LaneId::CONTROL,
                AppMessage::RpcRequest {
                    req_id: 500,
                    op: RpcOp::Ping,
                },
            )
            .unwrap();
        assert_eq!(
            alice_sess
                .open_on_lane(LaneId::CONTROL, bob_before_confirm)
                .unwrap()
                .len(),
            1
        );

        // Initiator processes `RekeyRespV4` and switches to `new_sid`.
        alice_sess.finish_rekey_v4(pending_rk, rk_resp).unwrap();
        assert_eq!(alice_sess.session_id(), new_sid);

        let post_rekey = alice_sess
            .seal(
                LaneId::CONTROL,
                AppMessage::RpcRequest {
                    req_id: 100,
                    op: RpcOp::ListWindows,
                },
            )
            .unwrap();
        // Deliver post-rekey first (promotes Bob to `new_sid`!), then in-flight old-key frame:
        // both decrypt and deliver in lane order!
        assert!(
            bob_sess
                .open_on_lane(LaneId::CONTROL, post_rekey)
                .unwrap()
                .is_empty()
        );
        assert_eq!(bob_sess.session_id(), new_sid);
        let msgs = bob_sess
            .open_on_lane(LaneId::CONTROL, inflight_old)
            .unwrap();
        assert_eq!(msgs.len(), 2);

        // Bob's subsequent outbound traffic now uses `new_sid` and decrypts on Alice.
        let bob_after_confirm = bob_sess
            .seal(
                LaneId::CONTROL,
                AppMessage::RpcRequest {
                    req_id: 501,
                    op: RpcOp::Ping,
                },
            )
            .unwrap();
        assert!(matches!(
            bob_after_confirm,
            E2eePacket::Cipher { session_id, .. } if session_id == new_sid
        ));
        assert_eq!(
            alice_sess
                .open_on_lane(LaneId::CONTROL, bob_after_confirm)
                .unwrap()
                .len(),
            1
        );
    }

    #[test]
    fn simultaneous_rekey_resolves_deterministically_by_node_id() {
        let (alice, bob, alice_sess, bob_sess) = make_v4_pair();
        let (p_a, init_a) = alice_sess.start_rekey_v4(&alice).unwrap();
        let (p_b, init_b) = bob_sess.start_rekey_v4(&bob).unwrap();

        if alice.node_id().as_str() < bob.node_id().as_str() {
            // Alice wins: Alice rejects Bob's init, Bob yields and accepts Alice's init.
            assert!(matches!(
                alice_sess.accept_rekey_v4(&alice, init_b, None),
                Err(E2eeError::RekeyConflict)
            ));
            let resp_a = bob_sess.accept_rekey_v4(&bob, init_a, None).unwrap();
            alice_sess.finish_rekey_v4(p_a, resp_a).unwrap();
            let confirm = alice_sess
                .seal(
                    LaneId::CONTROL,
                    AppMessage::RpcRequest {
                        req_id: 1,
                        op: RpcOp::Ping,
                    },
                )
                .unwrap();
            assert_eq!(
                bob_sess
                    .open_on_lane(LaneId::CONTROL, confirm)
                    .unwrap()
                    .len(),
                1
            );
            assert_eq!(alice_sess.session_id(), bob_sess.session_id());
        } else {
            // Bob wins: Bob rejects Alice's init, Alice yields and accepts Bob's init.
            assert!(matches!(
                bob_sess.accept_rekey_v4(&bob, init_a, None),
                Err(E2eeError::RekeyConflict)
            ));
            let resp_b = alice_sess.accept_rekey_v4(&alice, init_b, None).unwrap();
            bob_sess.finish_rekey_v4(p_b, resp_b).unwrap();
            let confirm = bob_sess
                .seal(
                    LaneId::CONTROL,
                    AppMessage::RpcRequest {
                        req_id: 1,
                        op: RpcOp::Ping,
                    },
                )
                .unwrap();
            assert_eq!(
                alice_sess
                    .open_on_lane(LaneId::CONTROL, confirm)
                    .unwrap()
                    .len(),
                1
            );
            assert_eq!(alice_sess.session_id(), bob_sess.session_id());
        }
    }

    #[test]
    fn full_p3_reorder_buffer_does_not_deadlock_gap_frame_or_control_lane() {
        let (_alice, _bob, alice_sess, bob_sess) = make_v4_pair();
        let p3_lane = LaneId::for_transfer_v4(7);

        // Seal seq=1 (hold back as gap!)
        let gap_pkt = alice_sess
            .seal(
                p3_lane,
                AppMessage::FileChunk {
                    transfer_id: 7,
                    offset: 0,
                    data: vec![0xAA; 64 * 1024],
                    eof: false,
                },
            )
            .unwrap();

        // Fill the 8 MiB session reorder buffer with out-of-order P3 frames (128 * 64 KiB).
        let mut buffered = 0usize;
        for idx in 1..=140u64 {
            let pkt = alice_sess
                .seal(
                    p3_lane,
                    AppMessage::FileChunk {
                        transfer_id: 7,
                        offset: idx * 65536,
                        data: vec![0xBB; 64 * 1024],
                        eof: false,
                    },
                )
                .unwrap();
            match bob_sess.open_on_lane(p3_lane, pkt) {
                Ok(msgs) => {
                    assert!(msgs.is_empty());
                    buffered += 1;
                }
                Err(E2eeError::LaneReorderOverflow(_)) => break,
                Err(e) => panic!("unexpected error: {e}"),
            }
        }
        assert!(
            (100..140).contains(&buffered),
            "expected reorder buffer to saturate near 8 MiB, buffered={buffered}"
        );

        // Even while P3 reorder buffer is 100% full:
        // 1. In-order P0 CONTROL frame MUST succeed immediately!
        let ctrl_pkt = alice_sess
            .seal(
                LaneId::CONTROL,
                AppMessage::RpcRequest {
                    req_id: 999,
                    op: RpcOp::Ping,
                },
            )
            .unwrap();
        assert_eq!(
            bob_sess
                .open_on_lane(LaneId::CONTROL, ctrl_pkt)
                .unwrap()
                .len(),
            1
        );

        // 2. Out-of-order P0 CONTROL frame MUST also succeed thanks to P0/P1 reserve!
        let ctrl_gap = alice_sess
            .seal(
                LaneId::CONTROL,
                AppMessage::RpcRequest {
                    req_id: 1000,
                    op: RpcOp::Ping,
                },
            )
            .unwrap();
        let ctrl_ooo = alice_sess
            .seal(
                LaneId::CONTROL,
                AppMessage::RpcRequest {
                    req_id: 1001,
                    op: RpcOp::Ping,
                },
            )
            .unwrap();
        assert!(
            bob_sess
                .open_on_lane(LaneId::CONTROL, ctrl_ooo)
                .unwrap()
                .is_empty()
        );
        assert_eq!(
            bob_sess
                .open_on_lane(LaneId::CONTROL, ctrl_gap)
                .unwrap()
                .len(),
            2
        );

        // 3. The missing P3 gap frame (seq=1) MUST succeed via in-order fast-path and drain ALL buffered frames!
        let drained = bob_sess.open_on_lane(p3_lane, gap_pkt).unwrap();
        assert_eq!(drained.len(), 1 + buffered);
    }
}

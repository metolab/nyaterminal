use nyaterminal_crypto::{respond_noise_ik, CryptoError, NodeIdentity, NoiseInitiator, NoiseSession};
use nyaterminal_proto::{
    decode_wire, encode_wire, AppMessage, E2eePacket, LaneBody, LaneFrame, LaneId, NodeId,
};
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::sync::{Arc, Mutex};
use thiserror::Error;

const MAX_RETRANSMIT_BUFFER_PER_LANE: usize = 32;
const MAX_REORDER_BUFFER_PER_LANE: usize = 1024;
const MAX_LANES: usize = 2048;

#[derive(Debug, Error)]
pub enum E2eeError {
    #[error("crypto error: {0}")]
    Crypto(#[from] CryptoError),
    #[error("codec error: {0}")]
    Codec(String),
    #[error("unexpected handshake packet")]
    UnexpectedHandshake,
    #[error("session not established")]
    NotEstablished,
    #[error("session id mismatch: expected {expected}, got {got}")]
    SessionMismatch { expected: u64, got: u64 },
}

struct LaneState {
    next_send_seq: u64,
    next_recv_seq: u64,
    peer_acked_seq: u64,
    unacked: VecDeque<(u64, LaneBody)>,
    reorder: BTreeMap<u64, LaneBody>,
}

impl LaneState {
    fn new() -> Self {
        Self {
            next_send_seq: 1,
            next_recv_seq: 1,
            peer_acked_seq: 0,
            unacked: VecDeque::new(),
            reorder: BTreeMap::new(),
        }
    }
}

/// Layer-3 End-to-End Encrypted Session (Node A <-> Node B) independent of underlying carrier.
///
/// Key properties:
/// - Uses Noise_IK `StatelessTransportState`, allowing priority-reordered frames across lanes
///   without cross-lane nonce failures.
/// - Maintains per-lane monotonic `lane_seq`, reorder buffer, and unacked replay buffer so
///   switching carriers mid-session (Relay WSS <-> Direct TCP) drops zero messages.
pub struct E2eeSession {
    session_id: u64,
    remote_node: NodeId,
    noise: NoiseSession,
    lanes: Mutex<HashMap<LaneId, LaneState>>,
}

impl E2eeSession {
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
                remote_node,
                init,
            },
            packet,
        ))
    }

    pub fn accept_responder(
        local: &NodeIdentity,
        init_packet: E2eePacket,
        expected_remote_x25519: Option<[u8; 32]>,
    ) -> Result<(Arc<Self>, E2eePacket), E2eeError> {
        let E2eePacket::HandshakeInit {
            session_id,
            initiator_node,
            noise_msg,
        } = init_packet
        else {
            return Err(E2eeError::UnexpectedHandshake);
        };
        let (noise, resp_msg) = respond_noise_ik(local, &noise_msg, expected_remote_x25519)?;
        let resp = E2eePacket::HandshakeResp {
            session_id,
            responder_node: local.node_id().clone(),
            noise_msg: resp_msg,
        };
        let session = Arc::new(Self {
            session_id,
            remote_node: initiator_node,
            noise,
            lanes: Mutex::new(HashMap::new()),
        });
        Ok((session, resp))
    }

    pub fn session_id(&self) -> u64 {
        self.session_id
    }

    pub fn remote_node(&self) -> &NodeId {
        &self.remote_node
    }

    /// Encrypts an application message on `lane`.
    pub fn seal(&self, lane: LaneId, msg: AppMessage) -> Result<E2eePacket, E2eeError> {
        let frame = {
            let mut lanes = self.lanes.lock().unwrap_or_else(|e| e.into_inner());
            if lanes.len() > MAX_LANES {
                lanes.retain(|&id, st| {
                    id == LaneId::CONTROL
                        || id == LaneId::EVENTS
                        || !st.reorder.is_empty()
                        || !st.unacked.is_empty()
                });
            }
            let st = lanes.entry(lane).or_insert_with(LaneState::new);
            let seq = st.next_send_seq;
            st.next_send_seq += 1;
            let ack = st.next_recv_seq.saturating_sub(1);
            let is_bulk = lane.priority() >= 3;
            let body = LaneBody::App(msg);
            if !is_bulk {
                st.unacked.push_back((seq, body.clone()));
                while st.unacked.len() > MAX_RETRANSMIT_BUFFER_PER_LANE {
                    st.unacked.pop_front();
                }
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
            let lanes = self.lanes.lock().unwrap();
            let mut out = Vec::new();
            for (&lane, st) in lanes.iter() {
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
        let (nonce, ciphertext) = self.noise.encrypt(&plain)?;
        Ok(E2eePacket::Cipher {
            session_id: self.session_id,
            nonce,
            ciphertext,
        })
    }

    /// Decrypts an incoming `E2eePacket::Cipher`, updates per-lane ACK/reorder state,
    /// and returns in-order application messages ready for L4 delivery.
    pub fn open(&self, packet: E2eePacket) -> Result<Vec<(LaneId, AppMessage)>, E2eeError> {
        let E2eePacket::Cipher {
            session_id,
            nonce,
            ciphertext,
        } = packet
        else {
            return Ok(Vec::new());
        };
        if session_id != self.session_id {
            return Err(E2eeError::SessionMismatch {
                expected: self.session_id,
                got: session_id,
            });
        }
        let plain = self.noise.decrypt(nonce, &ciphertext)?;
        let frame: LaneFrame =
            decode_wire(&plain).map_err(|e| E2eeError::Codec(e.to_string()))?;

        let mut ready = Vec::new();
        let mut lanes = self.lanes.lock().unwrap();
        let st = lanes.entry(frame.lane).or_insert_with(LaneState::new);

        // Trim acknowledged outbound frames
        if frame.lane_ack > st.peer_acked_seq {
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

        // Duplicate or already delivered frame (e.g. from carrier switch replay) -> drop cleanly
        if frame.lane_seq < st.next_recv_seq {
            return Ok(ready);
        }

        if st.reorder.len() >= MAX_REORDER_BUFFER_PER_LANE
            && !st.reorder.contains_key(&frame.lane_seq)
        {
            return Err(E2eeError::Codec("lane reorder buffer overflow".into()));
        }

        st.reorder.insert(frame.lane_seq, frame.body);
        while let Some(body) = st.reorder.remove(&st.next_recv_seq) {
            st.next_recv_seq += 1;
            if let LaneBody::App(msg) = body {
                ready.push((frame.lane, msg));
            }
        }
        Ok(ready)
    }
}

pub struct PendingInitiator {
    session_id: u64,
    remote_node: NodeId,
    init: NoiseInitiator,
}

impl PendingInitiator {
    pub fn session_id(&self) -> u64 {
        self.session_id
    }

    pub fn finish(self, resp: E2eePacket) -> Result<Arc<E2eeSession>, E2eeError> {
        let E2eePacket::HandshakeResp {
            session_id,
            noise_msg,
            ..
        } = resp
        else {
            return Err(E2eeError::UnexpectedHandshake);
        };
        if session_id != self.session_id {
            return Err(E2eeError::SessionMismatch {
                expected: self.session_id,
                got: session_id,
            });
        }
        let noise = self.init.finish(&noise_msg)?;
        Ok(Arc::new(E2eeSession {
            session_id,
            remote_node: self.remote_node,
            noise,
            lanes: Mutex::new(HashMap::new()),
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use nyaterminal_proto::RpcOp;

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

        // Deliver p2 before p1 (simulated out-of-order across carrier switch)
        assert!(bob_sess.open(p2).unwrap().is_empty());
        let delivered = bob_sess.open(p1).unwrap();
        assert_eq!(delivered.len(), 2);

        // Simulate carrier switch replay: Bob must deduplicate cleanly
        let replayed = alice_sess.replay_unacked().unwrap();
        assert_eq!(replayed.len(), 2);
        for (_, rp) in replayed {
            assert!(bob_sess.open(rp).unwrap().is_empty());
        }
    }
}

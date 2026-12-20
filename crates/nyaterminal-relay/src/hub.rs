use crate::db::RelayDb;
use chrono::Utc;
use nyaterminal_crypto::{auth_hello_sign_payload, verify_ed25519};
use nyaterminal_proto::{
    encode_wire, Capabilities, LaneId, NodeId, NodeInfo, Platform, RelayWire,
    MIN_SUPPORTED_PROTOCOL_VERSION, PROTOCOL_VERSION,
};
use nyaterminal_transport::PriorityQueue;
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use tokio::sync::RwLock;
use tracing::{debug, info, warn};

/// Per-node WSS priority queue sink + shutdown trigger inside the relay's live memory switch.
pub struct NodeCarrierSink {
    queue: Arc<PriorityQueue<Vec<u8>>>,
    shutdown: Arc<tokio::sync::Notify>,
}

impl NodeCarrierSink {
    pub fn new(queue: Arc<PriorityQueue<Vec<u8>>>, shutdown: Arc<tokio::sync::Notify>) -> Self {
        Self { queue, shutdown }
    }

    pub fn send_wire(&self, msg: &RelayWire) -> bool {
        let Ok(bytes) = encode_wire(msg) else {
            return false;
        };
        let priority = match msg {
            RelayWire::RelayEnvelope { lane, .. } => lane.priority(),
            _ => 0,
        };
        self.queue.push(priority, bytes)
    }

    pub fn close(&self) {
        self.queue.close();
        self.shutdown.notify_waiters();
    }
}

struct LiveNode {
    conn_seq: u64,
    lan_endpoints: Vec<String>,
    version: Option<String>,
    sink: Arc<NodeCarrierSink>,
}

#[derive(Clone)]
pub struct RelayHub {
    db: RelayDb,
    live: Arc<RwLock<HashMap<NodeId, LiveNode>>>,
    next_conn_seq: Arc<AtomicU64>,
}

impl RelayHub {
    pub fn new(db: RelayDb) -> Self {
        Self {
            db,
            live: Arc::new(RwLock::new(HashMap::new())),
            next_conn_seq: Arc::new(AtomicU64::new(1)),
        }
    }

    pub fn db(&self) -> &RelayDb {
        &self.db
    }

    pub async fn authenticate_and_register(
        &self,
        hello: RelayWire,
        sink: Arc<NodeCarrierSink>,
    ) -> Result<(NodeId, u64, Vec<NodeInfo>), String> {
        let RelayWire::AuthHello {
            protocol_version,
            node_id,
            ed25519_pubkey,
            x25519_pubkey,
            timestamp,
            signature,
            lan_endpoints,
            capabilities,
            platform,
            version,
            ..
        } = hello
        else {
            return Err("expected AuthHello".into());
        };

        if !(MIN_SUPPORTED_PROTOCOL_VERSION..=PROTOCOL_VERSION).contains(&protocol_version) {
            return Err(format!(
                "protocol version mismatch: node uses v{protocol_version}, relay supports v{MIN_SUPPORTED_PROTOCOL_VERSION}..=v{PROTOCOL_VERSION} (please upgrade via nyaterminald self-update or the relay install script)"
            ));
        }

        let now = Utc::now().timestamp();
        if (now - timestamp).abs() > 300 {
            return Err("clock skew exceeds 5 minutes".into());
        }

        let Some(approved) = self
            .db
            .get_approved_node(&node_id)
            .map_err(|e| e.to_string())?
        else {
            return Err("node is not approved on this relay".into());
        };

        if approved.ed25519_pubkey != ed25519_pubkey || approved.x25519_pubkey != x25519_pubkey {
            return Err("public key mismatch with approved record".into());
        }

        let sign_payload =
            auth_hello_sign_payload(&node_id, &ed25519_pubkey, &x25519_pubkey, timestamp);
        verify_ed25519(&ed25519_pubkey, &sign_payload, &signature)
            .map_err(|_| "invalid Ed25519 signature".to_string())?;

        let version_opt = (!version.trim().is_empty()).then(|| version.trim().to_string());
        let _ = self
            .db
            .touch_node_seen(&node_id, platform, capabilities, version_opt.as_deref());

        let conn_seq = self.next_conn_seq.fetch_add(1, Ordering::Relaxed);
        {
            let mut map = self.live.write().await;
            if let Some(prev) = map.insert(
                node_id.clone(),
                LiveNode {
                    conn_seq,
                    lan_endpoints,
                    version: version_opt,
                    sink,
                },
            ) {
                prev.sink.close();
            }
        }

        info!("node {} connected via wss", node_id);
        let dir = self.build_directory().await;
        self.broadcast_directory_except(Some(&node_id)).await;
        Ok((node_id, conn_seq, dir))
    }

    pub async fn unregister(&self, node_id: &NodeId, conn_seq: u64) {
        let removed = {
            let mut map = self.live.write().await;
            if map.get(node_id).map(|n| n.conn_seq) == Some(conn_seq) {
                map.remove(node_id);
                true
            } else {
                false
            }
        };
        if removed {
            info!("node {} disconnected", node_id);
            self.broadcast_directory_except(None).await;
        }
    }

    pub async fn handle_wire(&self, sender: &NodeId, conn_seq: u64, msg: RelayWire) -> bool {
        // Verify this exact connection is still live & approved (never process post-revocation frames).
        {
            let map = self.live.read().await;
            if map.get(sender).map(|n| n.conn_seq) != Some(conn_seq) {
                return false;
            }
        }
        match msg {
            RelayWire::RelayEnvelope {
                dst_node,
                lane,
                payload,
                ..
            } => {
                let target_sink = {
                    let map = self.live.read().await;
                    map.get(&dst_node).map(|n| n.sink.clone())
                };
                if let Some(sink) = target_sink {
                    let fwd = RelayWire::RelayEnvelope {
                        src_node: sender.clone(),
                        dst_node: dst_node.clone(),
                        lane,
                        payload,
                    };
                    if !sink.send_wire(&fwd) {
                        debug!("failed forwarding envelope {} -> {}", sender, dst_node);
                    }
                } else {
                    let err_msg = RelayWire::RelayDeliveryError {
                        dst_node,
                        reason: "target node offline".into(),
                    };
                    self.send_to_node(sender, &err_msg).await;
                }
            }
            RelayWire::UpdateEndpoints { lan_endpoints } => {
                {
                    let mut map = self.live.write().await;
                    if let Some(n) = map.get_mut(sender) {
                        n.lan_endpoints = lan_endpoints;
                    }
                }
                self.broadcast_directory_except(None).await;
            }
            RelayWire::PatchNodeLabels { node_id, patch } => {
                if let Err(e) = self.db.patch_node_labels(&node_id, &patch) {
                    warn!("patch_node_labels error: {e}");
                } else {
                    self.broadcast_directory_except(None).await;
                }
            }
            RelayWire::Ping { nonce, ts_ms } => {
                self.send_to_node(sender, &RelayWire::Pong { nonce, ts_ms })
                    .await;
            }
            _ => {}
        }
        true
    }

    pub async fn send_to_node(&self, dst: &NodeId, msg: &RelayWire) {
        let sink = {
            let map = self.live.read().await;
            map.get(dst).map(|n| n.sink.clone())
        };
        if let Some(s) = sink {
            s.send_wire(msg);
        }
    }

    pub async fn build_directory(&self) -> Vec<NodeInfo> {
        let mut nodes = self.db.list_approved_nodes().unwrap_or_default();
        let live = self.live.read().await;
        for node in &mut nodes {
            if let Some(entry) = live.get(&node.node_id) {
                node.online = true;
                node.lan_endpoints = entry.lan_endpoints.clone();
                node.relay_carrier = Some("wss".into());
                if entry.version.is_some() {
                    node.version = entry.version.clone();
                }
            } else {
                node.online = false;
                node.lan_endpoints.clear();
                node.relay_carrier = None;
            }
        }
        nodes
    }

    pub async fn broadcast_directory_except(&self, skip: Option<&NodeId>) {
        let dir = self.build_directory().await;
        let msg = RelayWire::DirectoryUpdate { nodes: dir };
        let sinks: Vec<Arc<NodeCarrierSink>> = {
            let map = self.live.read().await;
            map.iter()
                .filter(|(id, _)| skip != Some(*id))
                .map(|(_, n)| n.sink.clone())
                .collect()
        };
        for sink in sinks {
            sink.send_wire(&msg);
        }
    }

    pub async fn revoke_and_kick(&self, node_id: &NodeId) -> bool {
        let removed = self.db.revoke_node(node_id).unwrap_or(false);
        let kicked_sink = {
            let mut map = self.live.write().await;
            map.remove(node_id).map(|n| n.sink)
        };
        if let Some(sink) = kicked_sink {
            sink.close();
        }
        if removed {
            let revoke_msg = RelayWire::NodeRevoked {
                node_id: node_id.clone(),
            };
            let sinks: Vec<Arc<NodeCarrierSink>> = {
                let map = self.live.read().await;
                map.values().map(|n| n.sink.clone()).collect()
            };
            for sink in sinks {
                sink.send_wire(&revoke_msg);
            }
            self.broadcast_directory_except(None).await;
        }
        removed
    }

    pub async fn online_count(&self) -> usize {
        self.live.read().await.len()
    }
}

#[allow(dead_code)]
fn _assert_types(_: Capabilities, _: Platform, _: LaneId) {}

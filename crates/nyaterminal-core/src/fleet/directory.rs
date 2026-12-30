use super::{FleetEngine, FleetUpdate, jittered_duration};
use crate::peer::{PeerClient, PeerRuntimeHooks};
use anyhow::{Result, anyhow};
use nyaterminal_crypto::verify_identity_binding_sig;
use nyaterminal_proto::{
    HostEvent, NodeId, NodeInfo, NodeInfoV4, UpgradeStage, validate_external_http_url,
};
use nyaterminal_transport::CarrierKind;
use std::collections::{HashMap, HashSet};
use std::time::Duration;
use tokio::sync::mpsc;
use tracing::{debug, info, warn};

impl FleetEngine {
    pub async fn reconcile_directory_for_test(&self, dir: Vec<NodeInfo>) {
        self.reconcile_directory(dir).await;
    }

    pub(crate) async fn reconcile_directory(&self, dir: Vec<NodeInfo>) {
        let wrapped = dir
            .into_iter()
            .map(|info| NodeInfoV4 {
                info,
                protocol_version: 3,
                identity_binding_sig: Vec::new(),
            })
            .collect();
        self.reconcile_directory_v4(wrapped).await;
    }

    pub(crate) async fn reconcile_directory_v4(&self, dir: Vec<NodeInfoV4>) {
        let mut to_connect = Vec::new();
        let mut to_close = Vec::new();
        let mut removed_nodes = Vec::new();
        let mut force_reconnect_relayed = Vec::new();
        let handoff_nodes: HashSet<NodeId> = {
            let upg = self.upgrade_states.read().await;
            upg.iter()
                .filter(|(_, p)| p.stage == UpgradeStage::Handoff)
                .map(|(id, _)| id.clone())
                .collect()
        };
        {
            let mut nodes = self.nodes.write().await;
            let mut protos = self.node_protos.write().await;
            let prev_versions: HashMap<NodeId, Option<String>> = nodes
                .iter()
                .filter(|(id, _)| id.0 != "local")
                .map(|(id, n)| (id.clone(), n.version.clone()))
                .collect();
            let prev_remote_ids: HashSet<NodeId> = prev_versions.keys().cloned().collect();
            let local_entry = nodes.get(&NodeId("local".into())).cloned();
            nodes.clear();
            protos.retain(|id, _| id.0 == "local");
            if let Some(l) = local_entry {
                nodes.insert(l.node_id.clone(), l);
            }
            let mut new_remote_ids = HashSet::new();
            for entry in dir {
                let n = entry.info;
                if n.node_id == *self.identity.node_id() {
                    continue;
                }
                // Verify Ed25519 identity binding signature for Protocol v4 peers so a
                // compromised relay can NEVER substitute a host's X25519 static key!
                if entry.protocol_version >= 4
                    && (entry.identity_binding_sig.is_empty()
                        || verify_identity_binding_sig(
                            &n.node_id,
                            &n.ed25519_pubkey,
                            &n.x25519_pubkey,
                            &entry.identity_binding_sig,
                        )
                        .is_err())
                {
                    warn!(
                        "ignoring directory node {} with invalid/missing v4 identity_binding_sig",
                        n.node_id
                    );
                    continue;
                }
                new_remote_ids.insert(n.node_id.clone());
                protos.insert(n.node_id.clone(), entry.protocol_version.max(3));

                if n.online && n.capabilities.host {
                    let version_changed = prev_versions
                        .get(&n.node_id)
                        .map(|prev| prev != &n.version)
                        .unwrap_or(false);
                    if version_changed || handoff_nodes.contains(&n.node_id) {
                        force_reconnect_relayed.push(n.node_id.clone());
                    }
                    to_connect.push(n.clone());
                } else if !n.online {
                    to_close.push(n.node_id.clone());
                }
                nodes.insert(n.node_id.clone(), n);
            }
            for old_id in prev_remote_ids {
                if !new_remote_ids.contains(&old_id) {
                    removed_nodes.push(old_id);
                }
            }
        }

        if !force_reconnect_relayed.is_empty() {
            let mut peers = self.peers.write().await;
            let mut envs = self.relay_envelopes.write().await;
            for id in &force_reconnect_relayed {
                let is_relayed = peers
                    .get(id)
                    .map(|p| p.carrier() == CarrierKind::RelayWss)
                    .unwrap_or(false);
                if is_relayed {
                    if let Some(p) = peers.remove(id) {
                        p.close();
                    }
                    envs.remove(id);
                }
            }
        }

        if !to_close.is_empty() {
            let mut peers = self.peers.write().await;
            let mut envs = self.relay_envelopes.write().await;
            for id in &to_close {
                let keep_direct = peers.get(id).is_some_and(|p| {
                    !p.is_closed()
                        && matches!(p.carrier(), CarrierKind::DirectTcp | CarrierKind::LocalUnix)
                });
                if !keep_direct && let Some(p) = peers.remove(id) {
                    p.close();
                }
                envs.remove(id);
            }
        }

        // Permanently removed nodes clear everything including cached windows, agent state,
        // upgrade progress, and active streams!
        if !removed_nodes.is_empty() {
            for id in &removed_nodes {
                self.purge_removed_node(id).await;
            }
        }

        self.notify_snapshot_changed();

        if self.is_suspended() || self.shutdown_token.is_cancelled() {
            return;
        }

        for node in to_connect {
            let already_connected = {
                let peers = self.peers.read().await;
                peers
                    .get(&node.node_id)
                    .map(|p| !p.is_closed())
                    .unwrap_or(false)
            };
            if already_connected {
                continue;
            }
            let eng = self.clone();
            tokio::spawn(async move {
                if let Err(e) = eng.connect_host_peer(node.clone()).await {
                    debug!("connect_host_peer {} failed: {e}", node.node_id);
                    eng.spawn_peer_reconnect_loop(node.node_id);
                }
            });
        }
    }

    pub(crate) async fn purge_removed_node(&self, node_id: &NodeId) {
        self.nodes.write().await.remove(node_id);
        self.node_protos.write().await.remove(node_id);
        if let Some(p) = self.peers.write().await.remove(node_id) {
            p.close();
        }
        self.windows.write().await.remove(node_id);
        self.relay_envelopes.write().await.remove(node_id);
        self.upgrade_states.write().await.remove(node_id);
        self.agent_tracker.lock().await.remove_node(node_id);
        self.detach_streams_for_node(node_id).await;
    }

    /// Connects to a Host node using Direct-first (Happy Eyeballs LAN + public endpoints, 900ms)
    /// and seamless WSS Relay E2EE fallback. Concurrent attempts for the same node are deduplicated.
    pub async fn connect_host_peer(&self, node: NodeInfo) -> Result<PeerClient> {
        {
            let mut connecting = self.connecting.lock().await;
            if !connecting.insert(node.node_id.clone()) {
                return Err(anyhow!("connect already in progress for {}", node.node_id));
            }
        }

        let res = self.connect_host_peer_inner(node.clone()).await;
        self.connecting.lock().await.remove(&node.node_id);
        res
    }

    async fn connect_host_peer_inner(&self, node: NodeInfo) -> Result<PeerClient> {
        if self.is_suspended() || self.shutdown_token.is_cancelled() {
            return Err(anyhow!("fleet engine is suspended or shut down"));
        }
        let target_proto = self
            .node_protos
            .read()
            .await
            .get(&node.node_id)
            .copied()
            .unwrap_or(3);
        let hooks = self.peer_runtime_hooks();

        // Fast-path: if a local `nyaterminald.sock` exists on this machine and its `Status` IPC
        // reports the exact same cryptographic `NodeId`, connect directly over Unix domain socket.
        // This transparently bypasses local TCP, corporate transparent proxies, and Noise E2EE
        // without creating duplicate sidebar nodes.
        let mut used_relay = false;
        let local_unix_peer = {
            let candidate_sock = match self.local_socket_info.read().await.as_ref() {
                Some((p, _)) => Some(p.clone()),
                None => self.local_unix_probe_path.read().await.clone(),
            };
            if let Some(sock) = candidate_sock
                && sock.exists()
                && PeerClient::probe_local_unix_node_id(&sock, Duration::from_millis(150))
                    .await
                    .as_ref()
                    == Some(&node.node_id)
            {
                match PeerClient::connect_local_unix_with_notify(
                    &sock,
                    node.node_id.clone(),
                    self.host_event_tx.clone(),
                    self.peer_closed_tx.clone(),
                )
                .await
                {
                    Ok(p) => {
                        info!(
                            node_id = %node.node_id,
                            socket = %sock.display(),
                            "connected to matching local host via Unix socket fast-path"
                        );
                        Some(p)
                    }
                    Err(e) => {
                        debug!(
                            "local Unix socket fast-path to {} failed, falling back to DirectTcp: {}",
                            node.node_id, e
                        );
                        None
                    }
                }
            } else {
                None
            }
        };

        let peer = if let Some(p) = local_unix_peer {
            p
        } else {
            let direct_res = if !node.lan_endpoints.is_empty() || !node.public_endpoints.is_empty()
            {
                PeerClient::connect_direct_with_hooks(
                    &self.identity,
                    &node,
                    target_proto,
                    Duration::from_millis(900),
                    self.host_event_tx.clone(),
                    hooks.clone(),
                )
                .await
            } else {
                Err(anyhow!("no direct endpoints"))
            };

            match direct_res {
                Ok(p) => p,
                Err(direct_err) => {
                    debug!(
                        "direct dial to {} fell back to relay: {}",
                        node.node_id, direct_err
                    );
                    let relay = self
                        .relay_conn
                        .read()
                        .await
                        .clone()
                        .ok_or_else(|| anyhow!("relay not connected"))?;
                    let (env_tx, env_rx) = mpsc::channel(512);
                    self.relay_envelopes
                        .write()
                        .await
                        .insert(node.node_id.clone(), env_tx);
                    used_relay = true;
                    match PeerClient::connect_relayed_with_hooks(
                        &self.identity,
                        &node,
                        target_proto,
                        relay,
                        env_rx,
                        Duration::from_secs(6),
                        self.host_event_tx.clone(),
                        hooks,
                    )
                    .await
                    {
                        Ok(p) => p,
                        Err(e) => {
                            self.relay_envelopes.write().await.remove(&node.node_id);
                            return Err(e);
                        }
                    }
                }
            }
        };

        let initial_windows = match peer.list_windows().await {
            Ok(w) => w,
            Err(e) => {
                peer.close();
                if used_relay {
                    self.relay_envelopes.write().await.remove(&node.node_id);
                }
                return Err(e);
            }
        };

        // Re-verify node is still online & approved and engine wasn't suspended mid-handshake!
        let still_online = self
            .nodes
            .read()
            .await
            .get(&node.node_id)
            .is_some_and(|n| n.online && n.capabilities.host);
        if self.is_suspended() || self.shutdown_token.is_cancelled() || !still_online {
            peer.close();
            if used_relay {
                self.relay_envelopes.write().await.remove(&node.node_id);
            }
            return Err(anyhow!(
                "fleet engine suspended or node {} went offline during connect",
                node.node_id
            ));
        }

        self.agent_tracker
            .lock()
            .await
            .seed(&node.node_id, &initial_windows);
        if let Some(old) = self
            .peers
            .write()
            .await
            .insert(node.node_id.clone(), peer.clone())
        {
            old.close();
        }
        if !used_relay {
            self.relay_envelopes.write().await.remove(&node.node_id);
        }
        self.windows
            .write()
            .await
            .insert(node.node_id.clone(), initial_windows);
        {
            let mut upg = self.upgrade_states.write().await;
            if upg
                .get(&node.node_id)
                .is_some_and(|p| p.stage == UpgradeStage::Handoff)
            {
                upg.remove(&node.node_id);
            }
        }
        let _ = self
            .update_tx
            .send(FleetUpdate::NodeReconnected(node.node_id.clone()));
        self.notify_snapshot_changed();
        Ok(peer)
    }

    /// Background non-disruptive DirectTcp probe for a node currently connected over `RelayWss`.
    /// When LAN returns after a network switch, seamlessly promotes the peer back to DirectTcp!
    pub(crate) fn spawn_direct_upgrade_probe(&self, node: NodeInfo) {
        if node.lan_endpoints.is_empty() && node.public_endpoints.is_empty() {
            return;
        }
        let eng = self.clone();
        tokio::spawn(async move {
            {
                let mut connecting = eng.connecting.lock().await;
                if !connecting.insert(node.node_id.clone()) {
                    return;
                }
            }
            async {
                let currently_relayed = eng
                    .peers
                    .read()
                    .await
                    .get(&node.node_id)
                    .is_some_and(|p| !p.is_closed() && p.carrier() == CarrierKind::RelayWss);
                if !currently_relayed || eng.is_suspended() || eng.shutdown_token.is_cancelled() {
                    return;
                }
                let target_proto = eng
                    .node_protos
                    .read()
                    .await
                    .get(&node.node_id)
                    .copied()
                    .unwrap_or(3);
                let Ok(direct_peer) = PeerClient::connect_direct_with_hooks(
                    &eng.identity,
                    &node,
                    target_proto,
                    Duration::from_millis(800),
                    eng.host_event_tx.clone(),
                    eng.peer_runtime_hooks(),
                )
                .await
                else {
                    return;
                };
                let Ok(wins) = direct_peer.list_windows().await else {
                    direct_peer.close();
                    return;
                };
                if eng.is_suspended() || eng.shutdown_token.is_cancelled() {
                    direct_peer.close();
                    return;
                }
                let still_online_host = eng
                    .nodes
                    .read()
                    .await
                    .get(&node.node_id)
                    .is_some_and(|n| n.online && n.capabilities.host);
                if !still_online_host {
                    direct_peer.close();
                    return;
                }
                info!(
                    "promoted peer {} from RelayWss back to DirectTcp!",
                    node.node_id
                );
                if let Some(old) = eng
                    .peers
                    .write()
                    .await
                    .insert(node.node_id.clone(), direct_peer)
                {
                    old.close();
                }
                eng.relay_envelopes.write().await.remove(&node.node_id);
                eng.agent_tracker.lock().await.seed(&node.node_id, &wins);
                eng.windows.write().await.insert(node.node_id.clone(), wins);
                let _ = eng
                    .update_tx
                    .send(FleetUpdate::NodeReconnected(node.node_id.clone()));
                eng.notify_snapshot_changed();
            }
            .await;
            eng.connecting.lock().await.remove(&node.node_id);
        });
    }

    /// Continuous jittered exponential backoff reconnect loop (`0.3s..30s`, ±25% jitter) for an
    /// online remote host (or local Unix daemon), deduplicated per `node_id`.
    pub(crate) fn spawn_peer_reconnect_loop(&self, node_id: NodeId) {
        let eng = self.clone();
        tokio::spawn(async move {
            {
                let mut active = eng.reconnecting.lock().await;
                if !active.insert(node_id.clone()) {
                    return;
                }
            }
            let mut backoff = Duration::from_millis(300);
            let mut resume_rx = eng.resume_tx.subscribe();

            loop {
                if eng.shutdown_token.is_cancelled() {
                    break;
                }
                if eng.is_suspended() {
                    eng.wait_while_suspended().await;
                    backoff = Duration::from_millis(300);
                    continue;
                }
                let wait = jittered_duration(backoff);
                tokio::select! {
                    _ = eng.shutdown_token.cancelled() => break,
                    _ = tokio::time::sleep(wait) => {}
                    _ = eng.relay_wake.notified() => {
                        backoff = Duration::from_millis(300);
                    }
                    Ok(()) = resume_rx.changed() => {
                        backoff = Duration::from_millis(300);
                    }
                }
                if eng.is_suspended() || eng.shutdown_token.is_cancelled() {
                    continue;
                }
                let already_up = eng
                    .peers
                    .read()
                    .await
                    .get(&node_id)
                    .is_some_and(|p| !p.is_closed());
                if already_up {
                    break;
                }

                if node_id.0 == "local" {
                    let Some((sock, name)) = eng.local_socket_info.read().await.clone() else {
                        break;
                    };
                    if eng.connect_local_unix(&sock, &name).await.is_ok() {
                        info!("reconnected to local nyaterminald after disconnect/upgrade");
                        break;
                    }
                } else {
                    let maybe_node = eng.nodes.read().await.get(&node_id).cloned();
                    let Some(node) = maybe_node else {
                        break;
                    };
                    if !node.online || !node.capabilities.host {
                        break;
                    }
                    if eng.connect_host_peer(node).await.is_ok() {
                        break;
                    }
                }
                backoff = (backoff * 2).min(Duration::from_secs(30));
            }
            eng.reconnecting.lock().await.remove(&node_id);
        });
    }

    pub(crate) async fn handle_peer_disconnected(&self, node_id: NodeId) {
        let removed_carrier = {
            let mut peers = self.peers.write().await;
            if peers.get(&node_id).is_some_and(|p| p.is_closed()) {
                peers.remove(&node_id).map(|p| p.carrier())
            } else {
                None
            }
        };
        let Some(carrier) = removed_carrier else {
            return;
        };
        if carrier == CarrierKind::RelayWss {
            let connecting = self.connecting.lock().await;
            if !connecting.contains(&node_id) {
                self.relay_envelopes.write().await.remove(&node_id);
            }
        }
        self.notify_snapshot_changed();

        if self.is_suspended() || self.shutdown_token.is_cancelled() {
            return;
        }

        if node_id.0 == "local" {
            if self.local_socket_info.read().await.is_some() {
                self.spawn_peer_reconnect_loop(node_id);
            }
            return;
        }

        let online_host = self
            .nodes
            .read()
            .await
            .get(&node_id)
            .is_some_and(|n| n.online && n.capabilities.host);
        if online_host {
            self.spawn_peer_reconnect_loop(node_id);
        }
    }

    pub(crate) async fn apply_host_event(&self, node_id: NodeId, event: HostEvent) {
        if let HostEvent::UpgradeProgress(progress) = event {
            self.upgrade_states
                .write()
                .await
                .insert(node_id.clone(), progress.clone());
            let _ = self
                .update_tx
                .send(FleetUpdate::UpgradeProgress { node_id, progress });
            self.notify_snapshot_changed();
            return;
        }
        if let HostEvent::OpenUrl { window_id, url } = event {
            if let Ok(valid_url) = validate_external_http_url(&url) {
                let _ = self.update_tx.send(FleetUpdate::OpenUrl {
                    node_id,
                    window_id,
                    url: valid_url,
                });
            }
            return;
        }

        let node_name = self
            .nodes
            .read()
            .await
            .get(&node_id)
            .map(|n| n.display_name.clone())
            .unwrap_or_else(|| node_id.0.clone());

        let mut alerts = Vec::new();
        {
            let mut wins_map = self.windows.write().await;
            let list = wins_map.entry(node_id.clone()).or_default();
            let mut tracker = self.agent_tracker.lock().await;

            match event {
                HostEvent::WindowSnapshot { windows } => {
                    for w in &windows {
                        if let Some(a) = tracker.observe(&node_id, &node_name, w) {
                            alerts.push(a);
                        }
                    }
                    *list = windows;
                }
                HostEvent::WindowUpserted(w) => {
                    if let Some(a) = tracker.observe(&node_id, &node_name, &w) {
                        alerts.push(a);
                    }
                    if let Some(existing) = list.iter_mut().find(|x| x.window_id == w.window_id) {
                        *existing = w;
                    } else {
                        list.push(w);
                    }
                }
                HostEvent::WindowRemoved { window_id } => {
                    tracker.remove_window(&node_id, &window_id);
                    list.retain(|x| x.window_id != window_id);
                }
                HostEvent::AgentUpdated { window_id, agent } => {
                    if let Some(existing) = list.iter_mut().find(|x| x.window_id == window_id) {
                        existing.agent = agent;
                        if let Some(a) = tracker.observe(&node_id, &node_name, existing) {
                            alerts.push(a);
                        }
                    }
                }
                HostEvent::UpgradeProgress(_) | HostEvent::OpenUrl { .. } => unreachable!(),
            }
        }

        for alert in alerts {
            let _ = self.update_tx.send(FleetUpdate::AgentAlert(alert));
        }
        self.notify_snapshot_changed();
    }

    pub(crate) fn peer_runtime_hooks(&self) -> PeerRuntimeHooks {
        PeerRuntimeHooks {
            suspended: self.suspended.clone(),
            resume_rx: self.resume_tx.subscribe(),
            on_disconnect: Some(self.peer_closed_tx.clone()),
        }
    }
}

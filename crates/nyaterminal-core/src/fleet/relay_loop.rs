use super::{FleetEngine, FleetUpdate, jittered_duration};
use anyhow::Result;
use chrono::Utc;
use nyaterminal_proto::{
    Capabilities, EnrollRequest, EnrollResponse, EnrollStatusResponse, NodeId, Platform,
    RelayVersionInfo, RelayWire,
};
use nyaterminal_transport::{
    CarrierKind, RelayConnectConfig, TlsTrustMode, connect_relay_with_trust,
};
use std::time::Duration;
use tracing::{debug, info, warn};

const RELAY_HEALTHY_RESET_SECS: u64 = 15;

impl FleetEngine {
    pub async fn start_enrollment(
        &self,
        relay_url: &str,
        display_name: &str,
        is_host: bool,
        insecure: bool,
    ) -> Result<EnrollResponse> {
        let trust = if insecure {
            TlsTrustMode::InsecureSkipCertOnly
        } else {
            TlsTrustMode::DefaultRoots
        };
        self.start_enrollment_with_trust(relay_url, display_name, is_host, &trust)
            .await
    }

    pub async fn start_enrollment_with_trust(
        &self,
        relay_url: &str,
        display_name: &str,
        is_host: bool,
        trust: &TlsTrustMode,
    ) -> Result<EnrollResponse> {
        let client = self.http_client_for_trust(trust)?;
        let base = relay_url.trim_end_matches('/');
        let ts = Utc::now().timestamp();
        let pop_sig = self.identity.sign_enroll_pop(ts, None);
        let req = EnrollRequest {
            node_id: self.identity.node_id().clone(),
            display_name: display_name.to_string(),
            ed25519_pubkey_hex: hex::encode(self.identity.ed25519_pubkey()),
            x25519_pubkey_hex: hex::encode(self.identity.x25519_pubkey()),
            platform: Platform::current(),
            capabilities: Capabilities {
                host: is_host,
                client: true,
            },
            pop_signature_hex: Some(pop_sig),
            timestamp_unix: Some(ts),
        };
        let resp: EnrollResponse = client
            .post(format!("{base}/api/enroll"))
            .json(&req)
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        Ok(resp)
    }

    pub async fn poll_enrollment(
        &self,
        relay_url: &str,
        enrollment_id: &str,
        insecure: bool,
    ) -> Result<EnrollStatusResponse> {
        let trust = if insecure {
            TlsTrustMode::InsecureSkipCertOnly
        } else {
            TlsTrustMode::DefaultRoots
        };
        self.poll_enrollment_with_trust(relay_url, enrollment_id, &trust)
            .await
    }

    pub async fn poll_enrollment_with_trust(
        &self,
        relay_url: &str,
        enrollment_id: &str,
        trust: &TlsTrustMode,
    ) -> Result<EnrollStatusResponse> {
        let client = self.http_client_for_trust(trust)?;
        let base = relay_url.trim_end_matches('/');
        let resp: EnrollStatusResponse = client
            .get(format!("{base}/api/enroll/{enrollment_id}/status"))
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        Ok(resp)
    }

    pub async fn fetch_relay_version(
        &self,
        relay_url: &str,
        insecure: bool,
    ) -> Result<RelayVersionInfo> {
        let trust = if insecure {
            TlsTrustMode::InsecureSkipCertOnly
        } else {
            TlsTrustMode::DefaultRoots
        };
        self.fetch_relay_version_with_trust(relay_url, &trust).await
    }

    pub async fn fetch_relay_version_with_trust(
        &self,
        relay_url: &str,
        trust: &TlsTrustMode,
    ) -> Result<RelayVersionInfo> {
        let client = self.http_client_for_trust(trust)?;
        let url = format!("{}/api/version", relay_url.trim_end_matches('/'));
        let resp = client.get(&url).send().await?;
        if !resp.status().is_success() {
            anyhow::bail!("GET {url} failed: HTTP {}", resp.status());
        }
        Ok(resp.json::<RelayVersionInfo>().await?)
    }

    /// Starts (or restarts) the WSS Relay connection loop using default or insecure TLS mode.
    pub async fn connect_relay_loop(&self, relay_url: String, insecure_skip_tls_verify: bool) {
        let trust = if insecure_skip_tls_verify {
            TlsTrustMode::InsecureSkipCertOnly
        } else {
            TlsTrustMode::DefaultRoots
        };
        self.connect_relay_loop_with_trust(relay_url, insecure_skip_tls_verify, trust)
            .await;
    }

    async fn clear_relayed_peers(&self) -> bool {
        self.relay_envelopes.write().await.clear();
        let mut peers = self.peers.write().await;
        let relayed_ids: Vec<NodeId> = peers
            .iter()
            .filter(|(_, p)| p.carrier() == CarrierKind::RelayWss)
            .map(|(id, _)| id.clone())
            .collect();
        let had_relayed = !relayed_ids.is_empty();
        for id in relayed_ids {
            if let Some(p) = peers.remove(&id) {
                p.close();
            }
        }
        had_relayed
    }

    /// Starts (or restarts) the WSS Relay connection loop with an explicit `TlsTrustMode`
    /// (`DefaultRoots`, `PinnedSha256`, `CustomCaPem`, or `InsecureSkipCertOnly`).
    pub async fn connect_relay_loop_with_trust(
        &self,
        relay_url: String,
        insecure_skip_tls_verify: bool,
        tls_trust: TlsTrustMode,
    ) {
        let mut guard = self.relay_task.lock().await;
        if let Some(prev) = guard.take() {
            prev.abort();
        }
        if let Some(prev_conn) = self.relay_conn.write().await.take() {
            prev_conn.close();
        }
        if self.clear_relayed_peers().await {
            self.notify_snapshot_changed();
        }
        let eng = self.clone();
        *guard = Some(tokio::spawn(async move {
            eng.run_relay_loop(relay_url, insecure_skip_tls_verify, tls_trust)
                .await;
        }));
    }

    /// Stops any active relay loop and broadcasts a configuration/TLS error without connecting.
    pub async fn fail_relay_config(&self, error: String) {
        let mut guard = self.relay_task.lock().await;
        if let Some(prev) = guard.take() {
            prev.abort();
        }
        if let Some(prev_conn) = self.relay_conn.write().await.take() {
            prev_conn.close();
        }
        let _ = self.clear_relayed_peers().await;
        *self.relay_status.write().await = (false, None);
        let _ = self.update_tx.send(FleetUpdate::RelayStatus {
            connected: false,
            carrier: None,
            error: Some(error),
        });
        self.notify_snapshot_changed();
    }

    async fn run_relay_loop(
        self,
        relay_url: String,
        insecure_skip_tls_verify: bool,
        tls_trust: TlsTrustMode,
    ) {
        let mut backoff = Duration::from_secs(1);
        let mut resume_rx = self.resume_tx.subscribe();

        loop {
            if self.shutdown_token.is_cancelled() {
                break;
            }
            self.wait_while_suspended().await;
            if self.shutdown_token.is_cancelled() {
                break;
            }

            let cfg = RelayConnectConfig {
                relay_url: relay_url.clone(),
                insecure_skip_tls_verify,
                capabilities: Capabilities {
                    host: false,
                    client: true,
                },
                lan_endpoints: vec![],
                node_version: self.client_version.clone(),
            };

            let conn_res = tokio::select! {
                _ = self.shutdown_token.cancelled() => break,
                res = connect_relay_with_trust(&self.identity, &cfg, Some(&tls_trust), Duration::from_secs(8)) => res,
            };

            match conn_res {
                Ok(conn) => {
                    let connected_at = tokio::time::Instant::now();
                    let relay_proto = conn.negotiated_protocol_version();
                    let carrier_str = "wss".to_string();
                    info!(
                        "client connected to relay {} via wss (proto v{})",
                        relay_url, relay_proto
                    );
                    *self.relay_conn.write().await = Some(conn.clone());
                    *self.relay_status.write().await = (true, Some(carrier_str.clone()));
                    let _ = self.update_tx.send(FleetUpdate::RelayStatus {
                        connected: true,
                        carrier: Some(carrier_str),
                        error: None,
                    });

                    let mut last_dir_seq = conn.initial_directory_seq();
                    if relay_proto >= 4 {
                        self.reconcile_directory_v4(conn.initial_directory_v4().to_vec())
                            .await;
                    } else {
                        self.reconcile_directory(conn.initial_directory().to_vec())
                            .await;
                    }

                    let mut ping_interval = tokio::time::interval(Duration::from_secs(5));
                    ping_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
                    ping_interval.tick().await;
                    let mut last_pong = tokio::time::Instant::now();
                    let mut nonce = 1u64;
                    let mut probe_deadline: Option<tokio::time::Instant> = None;

                    loop {
                        let deadline = probe_deadline.unwrap_or_else(|| {
                            tokio::time::Instant::now() + Duration::from_secs(3600)
                        });
                        let has_probe = probe_deadline.is_some();

                        tokio::select! {
                            _ = self.shutdown_token.cancelled() => {
                                conn.close();
                                break;
                            }
                            msg = conn.recv() => {
                                let Some(wire) = msg else { break; };
                                match wire {
                                    RelayWire::Pong { .. } => {
                                        last_pong = tokio::time::Instant::now();
                                        probe_deadline = None;
                                    }
                                    RelayWire::DirectoryUpdate { nodes } => {
                                        if relay_proto >= 4 {
                                            warn!(
                                                "ignoring legacy v3 DirectoryUpdate on negotiated v{relay_proto} relay"
                                            );
                                            continue;
                                        }
                                        self.reconcile_directory(nodes).await;
                                    }
                                    RelayWire::DirectoryUpdateV4 { seq, nodes } => {
                                        if seq > 0 && seq <= last_dir_seq {
                                            debug!("ignoring stale client DirectoryUpdateV4 seq={seq} (last={last_dir_seq})");
                                            continue;
                                        }
                                        if seq > 0 {
                                            last_dir_seq = seq;
                                        }
                                        self.reconcile_directory_v4(nodes).await;
                                    }
                                    RelayWire::NodeRevoked { node_id } => {
                                        self.purge_removed_node(&node_id).await;
                                        self.notify_snapshot_changed();
                                    }
                                    RelayWire::RelayEnvelope { src_node, lane, payload, .. } => {
                                        // Non-blocking `try_send` ensures one stalled peer can NEVER
                                        // block the relay read loop or other peers; evict only that peer!
                                        let tx = self.relay_envelopes.read().await.get(&src_node).cloned();
                                        if let Some(tx) = tx
                                            && let Err(tokio::sync::mpsc::error::TrySendError::Full(_)) =
                                                tx.try_send((lane, payload))
                                        {
                                            warn!(
                                                "relay envelope queue full for peer {}; evicting stalled relayed peer",
                                                src_node
                                            );
                                            self.relay_envelopes.write().await.remove(&src_node);
                                            let evicted = {
                                                let mut peers = self.peers.write().await;
                                                if peers.get(&src_node).is_some_and(|p| {
                                                    p.carrier() == CarrierKind::RelayWss
                                                }) {
                                                    if let Some(p) = peers.remove(&src_node) {
                                                        p.close();
                                                    }
                                                    true
                                                } else {
                                                    false
                                                }
                                            };
                                            if evicted {
                                                self.notify_snapshot_changed();
                                                // Schedule automatic reconnect so the evicted peer does
                                                // not stay stranded offline while the relay remains up.
                                                let should_reconnect = !self.is_suspended()
                                                    && !self.shutdown_token.is_cancelled()
                                                    && self
                                                        .nodes
                                                        .read()
                                                        .await
                                                        .get(&src_node)
                                                        .is_some_and(|n| {
                                                            n.online && n.capabilities.host
                                                        });
                                                if should_reconnect {
                                                    self.spawn_peer_reconnect_loop(src_node);
                                                }
                                            }
                                        }
                                    }
                                    _ => {}
                                }
                            }
                            _ = self.relay_wake.notified() => {
                                if self.is_suspended() {
                                    continue;
                                }
                                nonce = nonce.wrapping_add(1);
                                let ts_ms = Utc::now().timestamp_millis() as u64;
                                if conn.send(&RelayWire::Ping { nonce, ts_ms }).await.is_err() {
                                    break;
                                }
                                if probe_deadline.is_none() {
                                    probe_deadline = Some(tokio::time::Instant::now() + Duration::from_secs(4));
                                }
                            }
                            Ok(()) = resume_rx.changed() => {
                                if self.is_suspended() {
                                    continue;
                                }
                                last_pong = tokio::time::Instant::now();
                                nonce = nonce.wrapping_add(1);
                                let ts_ms = Utc::now().timestamp_millis() as u64;
                                if conn.send(&RelayWire::Ping { nonce, ts_ms }).await.is_err() {
                                    break;
                                }
                                if probe_deadline.is_none() {
                                    probe_deadline = Some(tokio::time::Instant::now() + Duration::from_secs(4));
                                }
                            }
                            _ = tokio::time::sleep_until(deadline), if has_probe => {
                                warn!("relay wake probe timed out; reconnecting");
                                conn.close();
                                break;
                            }
                            _ = ping_interval.tick() => {
                                if self.is_suspended() {
                                    continue;
                                }
                                if probe_deadline.is_none() && last_pong.elapsed() > Duration::from_secs(15) {
                                    conn.close();
                                    break;
                                }
                                nonce = nonce.wrapping_add(1);
                                let ts_ms = Utc::now().timestamp_millis() as u64;
                                if conn.send(&RelayWire::Ping { nonce, ts_ms }).await.is_err() {
                                    break;
                                }
                            }
                        }
                    }

                    conn.close();
                    *self.relay_conn.write().await = None;
                    *self.relay_status.write().await = (false, None);

                    self.clear_relayed_peers().await;

                    let _ = self.update_tx.send(FleetUpdate::RelayStatus {
                        connected: false,
                        carrier: None,
                        error: Some("disconnected".into()),
                    });
                    self.notify_snapshot_changed();

                    if self.shutdown_token.is_cancelled() {
                        break;
                    }
                    if self.is_suspended() {
                        self.wait_while_suspended().await;
                        backoff = Duration::from_secs(1);
                        continue;
                    }

                    if connected_at.elapsed() >= Duration::from_secs(RELAY_HEALTHY_RESET_SECS) {
                        backoff = Duration::from_secs(1);
                    } else {
                        let wait = jittered_duration(backoff);
                        tokio::select! {
                            _ = self.shutdown_token.cancelled() => break,
                            _ = tokio::time::sleep(wait) => {}
                            _ = self.relay_wake.notified() => {
                                backoff = Duration::from_secs(1);
                            }
                            Ok(()) = resume_rx.changed() => {
                                backoff = Duration::from_secs(1);
                            }
                        }
                        backoff = (backoff * 2).min(Duration::from_secs(30));
                    }
                }
                Err(e) => {
                    warn!("client relay connect error: {e}");
                    let _ = self.update_tx.send(FleetUpdate::RelayStatus {
                        connected: false,
                        carrier: None,
                        error: Some(e.to_string()),
                    });
                    if self.shutdown_token.is_cancelled() {
                        break;
                    }
                    if self.is_suspended() {
                        self.wait_while_suspended().await;
                        backoff = Duration::from_secs(1);
                        continue;
                    }
                    let wait = jittered_duration(backoff);
                    tokio::select! {
                        _ = self.shutdown_token.cancelled() => break,
                        _ = tokio::time::sleep(wait) => {
                            backoff = (backoff * 2).min(Duration::from_secs(30));
                        }
                        _ = self.relay_wake.notified() => {
                            backoff = Duration::from_secs(1);
                        }
                        Ok(()) = resume_rx.changed() => {
                            backoff = Duration::from_secs(1);
                        }
                    }
                }
            }
        }
    }
}

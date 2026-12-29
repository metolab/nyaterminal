use super::{
    ACK_FLUSH_INTERVAL, DownloadsMap, KEEPALIVE_INTERVAL, KEEPALIVE_TIMEOUT_MS,
    MAX_CONSECUTIVE_DECRYPT_ERRORS, PROBE_TIMEOUT, PeerClient, PeerLifecycle, PeerRuntimeHooks,
    PendingRpcsMap, REKEY_TIMEOUT, TerminalSubsMap, dispatch_app_message, fail_all_pending,
    mark_closed,
};
use anyhow::{Result, anyhow};
use nyaterminal_crypto::NodeIdentity;
use nyaterminal_proto::{
    AppMessage, E2eePacket, HostEvent, LaneId, NodeId, NodeInfo, RelayWire, RpcOp, decode_wire,
    encode_wire,
};
use nyaterminal_transport::{E2eeSession, PendingRekey, RelayConnection};
use parking_lot::Mutex as SyncMutex;
use std::collections::HashMap;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;
use tokio::sync::{Notify, mpsc};
use tokio_util::sync::CancellationToken;
use tracing::{debug, info, warn};

/// Connects to a `nyaterminald` through `nyaterminal-relay` (blind E2EE over WSS) supporting
/// Protocol v3/v4 dual-stack handshakes, outer-to-inner lane binding, and seamless v4 Rekey.
#[allow(clippy::too_many_arguments)]
pub(crate) async fn connect_relayed_internal(
    identity: &NodeIdentity,
    target: &NodeInfo,
    target_proto: u16,
    relay: RelayConnection,
    mut envelope_rx: mpsc::Receiver<(LaneId, Vec<u8>)>,
    timeout: Duration,
    event_tx: mpsc::Sender<(NodeId, HostEvent)>,
    hooks: PeerRuntimeHooks,
) -> Result<PeerClient> {
    let relay_proto = relay.negotiated_protocol_version();
    let (pending, init_pkt) = if target_proto >= 4 {
        E2eeSession::start_initiator_v4(identity, target.node_id.clone(), target.x25519_pubkey)?
    } else {
        E2eeSession::start_initiator(identity, target.node_id.clone(), target.x25519_pubkey)?
    };
    let expected_sid = pending.session_id();
    relay
        .send(&RelayWire::RelayEnvelope {
            src_node: identity.node_id().clone(),
            dst_node: target.node_id.clone(),
            lane: LaneId::HANDSHAKE,
            payload: encode_wire(&init_pkt)?,
        })
        .await?;

    let resp_pkt: E2eePacket = tokio::time::timeout(timeout, async {
        while let Some((_lane, bytes)) = envelope_rx.recv().await {
            if let Ok(pkt) = decode_wire::<E2eePacket>(&bytes) {
                match pkt {
                    E2eePacket::HandshakeResp { session_id, .. }
                    | E2eePacket::HandshakeRespV4 { session_id, .. }
                        if session_id == expected_sid =>
                    {
                        return Ok(pkt);
                    }
                    _ => {}
                }
            }
        }
        Err(anyhow!("relay channel closed during handshake"))
    })
    .await
    .map_err(|_| anyhow!("relayed Noise handshake timeout for {}", target.node_id))??;

    let e2ee = pending.finish(resp_pkt)?;
    let peer_proto = e2ee.negotiated_protocol_version();
    let carrier = relay.kind();
    info!(
        "established relayed E2EE v{} session to {} via {}",
        peer_proto,
        target.node_id,
        carrier.as_str()
    );

    let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<(LaneId, AppMessage)>(512);
    let (bulk_tx, mut bulk_rx) = mpsc::channel::<(LaneId, AppMessage)>(64);
    let (pkt_tx, mut pkt_rx) = mpsc::channel::<(LaneId, E2eePacket)>(64);

    let closed = Arc::new(AtomicBool::new(false));
    let shutdown = CancellationToken::new();
    let probe_notify = Arc::new(Notify::new());
    let disconnect_notified = Arc::new(AtomicBool::new(false));
    let pending_rpcs: PendingRpcsMap = Arc::new(SyncMutex::new(HashMap::new()));
    let terminal_subs: TerminalSubsMap = Arc::new(SyncMutex::new(HashMap::new()));
    let downloads: DownloadsMap = Arc::new(SyncMutex::new(HashMap::new()));
    let pending_rekey: Arc<SyncMutex<Option<(PendingRekey, tokio::time::Instant)>>> =
        Arc::new(SyncMutex::new(None));

    let started_at = tokio::time::Instant::now();
    let last_rx_ms = Arc::new(AtomicU64::new(0));
    let rx_packets = Arc::new(AtomicU64::new(0));

    let my_id = identity.node_id().clone();
    let dst_id = target.node_id.clone();
    let id_w = identity.clone();
    let relay_w = relay.clone();
    let e2ee_w = e2ee.clone();
    let w_closed = closed.clone();
    let w_shutdown = shutdown.clone();
    let w_probe = probe_notify.clone();
    let w_last_rx = last_rx_ms.clone();
    let w_rx_pkts = rx_packets.clone();
    let w_disc_flag = disconnect_notified.clone();
    let w_on_disc = hooks.on_disconnect.clone();
    let w_nid = target.node_id.clone();
    let w_suspended = hooks.suspended.clone();
    let mut w_resume_rx = hooks.resume_rx;
    let w_pending_rekey = pending_rekey.clone();

    let writer_task = tokio::spawn(async move {
        let mut ping_interval = tokio::time::interval(KEEPALIVE_INTERVAL);
        ping_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        ping_interval.tick().await;
        let mut ack_interval = tokio::time::interval(ACK_FLUSH_INTERVAL);
        ack_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut ping_nonce = 1u64;
        let mut probe_check: Option<(u64, tokio::time::Instant)> = None;
        let mut resume_open = true;

        loop {
            let probe_deadline = probe_check
                .map(|(_, at)| at + PROBE_TIMEOUT)
                .unwrap_or_else(|| tokio::time::Instant::now() + Duration::from_secs(3600));
            let has_probe = probe_check.is_some();

            tokio::select! {
                biased;
                _ = w_shutdown.cancelled() => break,
                pkt_item = pkt_rx.recv() => {
                    let Some((lane, pkt)) = pkt_item else { break };
                    if send_relayed_pkt(&relay_w, &my_id, &dst_id, lane, &pkt).await.is_err() {
                        break;
                    }
                }
                ctrl = ctrl_rx.recv() => {
                    let Some((lane, msg)) = ctrl else { break };
                    let pkt = match e2ee_w.seal(lane, msg) {
                        Ok(pkt) => pkt,
                        Err(e) => {
                            warn!(
                                "relayed peer {} seal failed on lane {}: {e}; disconnecting",
                                w_nid, lane.0
                            );
                            break;
                        }
                    };
                    if send_relayed_pkt(&relay_w, &my_id, &dst_id, lane, &pkt).await.is_err() {
                        break;
                    }
                    maybe_trigger_rekey_relayed(&e2ee_w, &id_w, &relay_w, &my_id, &dst_id, &w_pending_rekey).await;
                }
                bulk = bulk_rx.recv() => {
                    let Some((lane, msg)) = bulk else { break };
                    let pkt = match e2ee_w.seal(lane, msg) {
                        Ok(pkt) => pkt,
                        Err(e) => {
                            warn!(
                                "relayed peer {} bulk seal failed on lane {}: {e}; disconnecting",
                                w_nid, lane.0
                            );
                            break;
                        }
                    };
                    if send_relayed_pkt(&relay_w, &my_id, &dst_id, lane, &pkt).await.is_err() {
                        break;
                    }
                    maybe_trigger_rekey_relayed(&e2ee_w, &id_w, &relay_w, &my_id, &dst_id, &w_pending_rekey).await;
                }
                _ = ack_interval.tick(), if peer_proto >= 4 => {
                    if !w_suspended.load(Ordering::Acquire) {
                        let acks = e2ee_w.take_pending_acks();
                        if !acks.is_empty() {
                            let pkt = match e2ee_w.seal(LaneId::CONTROL, AppMessage::LaneAckBatch { acks }) {
                                Ok(pkt) => pkt,
                                Err(e) => {
                                    warn!("relayed peer {} ack seal failed: {e}; disconnecting", w_nid);
                                    break;
                                }
                            };
                            if send_relayed_pkt(&relay_w, &my_id, &dst_id, LaneId::CONTROL, &pkt).await.is_err() {
                                break;
                            }
                        }
                    }
                }
                res = w_resume_rx.changed(), if resume_open => {
                    if res.is_err() {
                        resume_open = false;
                        continue;
                    }
                    if !w_suspended.load(Ordering::Acquire) {
                        let pkts_before = w_rx_pkts.load(Ordering::Acquire);
                        w_last_rx.store(started_at.elapsed().as_millis() as u64, Ordering::Release);
                        ping_nonce = ping_nonce.wrapping_add(1);
                        let ping = E2eePacket::SessionPing {
                            session_id: e2ee_w.session_id(),
                            nonce: ping_nonce,
                        };
                        if send_relayed_pkt(&relay_w, &my_id, &dst_id, LaneId::CONTROL, &ping).await.is_err() {
                            break;
                        }
                        probe_check = Some((pkts_before, tokio::time::Instant::now()));
                    }
                }
                _ = w_probe.notified() => {
                    if w_suspended.load(Ordering::Acquire) {
                        continue;
                    }
                    let pkts_before = w_rx_pkts.load(Ordering::Acquire);
                    ping_nonce = ping_nonce.wrapping_add(1);
                    let ping = E2eePacket::SessionPing {
                        session_id: e2ee_w.session_id(),
                        nonce: ping_nonce,
                    };
                    if send_relayed_pkt(&relay_w, &my_id, &dst_id, LaneId::CONTROL, &ping).await.is_err() {
                        break;
                    }
                    if probe_check.is_none() {
                        probe_check = Some((pkts_before, tokio::time::Instant::now()));
                    }
                }
                _ = tokio::time::sleep_until(probe_deadline), if has_probe => {
                    if let Some((pkts_before, _)) = probe_check.take()
                        && !w_suspended.load(Ordering::Acquire)
                        && w_rx_pkts.load(Ordering::Acquire) == pkts_before
                    {
                        warn!("relayed peer {} failed wake keepalive probe; disconnecting", w_nid);
                        break;
                    }
                }
                _ = ping_interval.tick() => {
                    if w_suspended.load(Ordering::Acquire) {
                        continue;
                    }
                    {
                        let mut g = w_pending_rekey.lock();
                        if let Some((pending, started)) = g.as_ref()
                            && started.elapsed() > REKEY_TIMEOUT
                        {
                            let sid = pending.new_session_id();
                            *g = None;
                            e2ee_w.cancel_rekey_v4(sid);
                        }
                    }
                    let now_ms = started_at.elapsed().as_millis() as u64;
                    let last = w_last_rx.load(Ordering::Acquire);
                    if now_ms.saturating_sub(last) > KEEPALIVE_TIMEOUT_MS {
                        warn!("relayed peer {} keepalive timed out; disconnecting", w_nid);
                        break;
                    }
                    ping_nonce = ping_nonce.wrapping_add(1);
                    let ping = E2eePacket::SessionPing {
                        session_id: e2ee_w.session_id(),
                        nonce: ping_nonce,
                    };
                    if send_relayed_pkt(&relay_w, &my_id, &dst_id, LaneId::CONTROL, &ping).await.is_err() {
                        break;
                    }
                    maybe_trigger_rekey_relayed(&e2ee_w, &id_w, &relay_w, &my_id, &dst_id, &w_pending_rekey).await;
                }
            }
        }
        mark_closed(&w_closed, &w_shutdown, &w_disc_flag, &w_on_disc, &w_nid);
    });

    let r_closed = closed.clone();
    let r_shutdown = shutdown.clone();
    let r_last_rx = last_rx_ms;
    let r_rx_pkts = rx_packets;
    let r_disc_flag = disconnect_notified;
    let r_on_disc = hooks.on_disconnect;
    let p_rpcs = pending_rpcs.clone();
    let t_subs = terminal_subs.clone();
    let dls = downloads.clone();
    let nid = target.node_id.clone();
    let r_pending_rekey = pending_rekey;

    let reader_task = tokio::spawn(async move {
        let mut consecutive_decrypt_errs = 0u32;
        loop {
            let (lane, bytes) = tokio::select! {
                biased;
                _ = r_shutdown.cancelled() => break,
                res = envelope_rx.recv() => match res {
                    Some(pair) => pair,
                    None => break,
                }
            };
            let Ok(pkt) = decode_wire::<E2eePacket>(&bytes) else {
                continue;
            };
            match pkt {
                E2eePacket::SessionPong { session_id, .. }
                    if e2ee.accepts_session_id(session_id) =>
                {
                    r_last_rx.store(started_at.elapsed().as_millis() as u64, Ordering::Release);
                    r_rx_pkts.fetch_add(1, Ordering::Release);
                }
                E2eePacket::SessionPing { session_id, nonce }
                    if e2ee.accepts_session_id(session_id) =>
                {
                    r_last_rx.store(started_at.elapsed().as_millis() as u64, Ordering::Release);
                    r_rx_pkts.fetch_add(1, Ordering::Release);
                    let _ = pkt_tx.try_send((
                        LaneId::CONTROL,
                        E2eePacket::SessionPong { session_id, nonce },
                    ));
                }
                E2eePacket::RekeyRespV4 { new_session_id, .. } => {
                    let pending_opt = {
                        let mut g = r_pending_rekey.lock();
                        if g.as_ref()
                            .is_some_and(|(p, _)| p.new_session_id() == new_session_id)
                        {
                            g.take().map(|(p, _)| p)
                        } else {
                            None
                        }
                    };
                    if let Some(pending) = pending_opt {
                        match e2ee.finish_rekey_v4(pending, pkt) {
                            Ok(()) => {
                                info!("completed v4 E2EE rekey on relayed peer {}", nid);
                                // Send a zero-effect Cipher frame under the new session key so
                                // the responder promotes `pending_next` even on an idle link.
                                let confirm_pkt = match e2ee.seal(
                                    LaneId::CONTROL,
                                    AppMessage::LaneAckBatch { acks: Vec::new() },
                                ) {
                                    Ok(pkt) => pkt,
                                    Err(e) => {
                                        warn!(
                                            "relayed peer {} failed sealing v4 rekey confirmation: {e}; reconnecting",
                                            nid
                                        );
                                        break;
                                    }
                                };
                                tokio::select! {
                                    biased;
                                    _ = r_shutdown.cancelled() => break,
                                    res = tokio::time::timeout(
                                        Duration::from_secs(5),
                                        pkt_tx.send((LaneId::CONTROL, confirm_pkt)),
                                    ) => {
                                        if res.is_err() || res.unwrap().is_err() {
                                            warn!(
                                                "relayed peer {} failed queueing v4 rekey confirmation; reconnecting",
                                                nid
                                            );
                                            break;
                                        }
                                    }
                                }
                                r_last_rx.store(
                                    started_at.elapsed().as_millis() as u64,
                                    Ordering::Release,
                                );
                                r_rx_pkts.fetch_add(1, Ordering::Release);
                            }
                            Err(e) => warn!("v4 relayed rekey completion failed for {}: {e}", nid),
                        }
                    }
                }
                E2eePacket::Cipher { .. } => match e2ee.open_on_lane(lane, pkt) {
                    Ok(msgs) => {
                        consecutive_decrypt_errs = 0;
                        r_last_rx.store(started_at.elapsed().as_millis() as u64, Ordering::Release);
                        r_rx_pkts.fetch_add(1, Ordering::Release);
                        for (_l, msg) in msgs {
                            dispatch_app_message(&nid, msg, &p_rpcs, &t_subs, &dls, &event_tx)
                                .await;
                        }
                    }
                    Err(nyaterminal_transport::E2eeError::LaneReorderOverflow(ov_lane)) => {
                        if ov_lane.priority() >= 3 {
                            warn!(
                                "relayed peer {} P3 lane {} reorder overflow; dropping lane",
                                nid, ov_lane.0
                            );
                            e2ee.close_lane(ov_lane);
                        } else {
                            warn!(
                                "relayed peer {} critical P{} lane {} reorder overflow; reconnecting",
                                nid,
                                ov_lane.priority(),
                                ov_lane.0
                            );
                            break;
                        }
                    }
                    Err(e) => {
                        consecutive_decrypt_errs += 1;
                        debug!(
                            "relayed peer {} decrypt error ({}/{}): {e}",
                            nid, consecutive_decrypt_errs, MAX_CONSECUTIVE_DECRYPT_ERRORS
                        );
                        if consecutive_decrypt_errs >= MAX_CONSECUTIVE_DECRYPT_ERRORS {
                            warn!(
                                "relayed peer {} exceeded consecutive decrypt errors; reconnecting",
                                nid
                            );
                            break;
                        }
                    }
                },
                _ => {}
            }
        }
        mark_closed(&r_closed, &r_shutdown, &r_disc_flag, &r_on_disc, &nid);
        fail_all_pending(&p_rpcs, &t_subs, &dls);
    });

    let lifecycle = Arc::new(PeerLifecycle {
        closed: closed.clone(),
        shutdown: shutdown.clone(),
        direct_conn: None,
        tasks: SyncMutex::new(vec![writer_task, reader_task]),
    });

    let client = PeerClient {
        remote_node_id: target.node_id.clone(),
        carrier,
        peer_proto,
        relay_proto,
        ctrl_tx,
        bulk_tx,
        closed,
        shutdown,
        probe_notify,
        next_req_id: Arc::new(AtomicU64::new(1)),
        next_attach_id: Arc::new(AtomicU64::new(1)),
        pending_rpcs,
        terminal_subs,
        terminal_op_lock: Arc::new(tokio::sync::Mutex::new(())),
        downloads,
        lifecycle,
    };
    if let Err(e) = client.rpc(RpcOp::SubscribeEvents).await {
        client.close();
        return Err(e);
    }
    Ok(client)
}

async fn send_relayed_pkt(
    relay: &RelayConnection,
    src_node: &NodeId,
    dst_node: &NodeId,
    lane: LaneId,
    pkt: &E2eePacket,
) -> Result<()> {
    let bytes = encode_wire(pkt)?;
    relay
        .send(&RelayWire::RelayEnvelope {
            src_node: src_node.clone(),
            dst_node: dst_node.clone(),
            lane,
            payload: bytes,
        })
        .await
        .map_err(|e| anyhow!(e.to_string()))
}

async fn maybe_trigger_rekey_relayed(
    e2ee: &E2eeSession,
    identity: &NodeIdentity,
    relay: &RelayConnection,
    my_id: &NodeId,
    dst_id: &NodeId,
    pending_rekey: &SyncMutex<Option<(PendingRekey, tokio::time::Instant)>>,
) {
    if !e2ee.should_rekey() {
        return;
    }
    if pending_rekey.lock().is_some() {
        return;
    }
    if let Ok((pending, init_pkt)) = e2ee.start_rekey_v4(identity) {
        let new_sid = pending.new_session_id();
        *pending_rekey.lock() = Some((pending, tokio::time::Instant::now()));
        if send_relayed_pkt(relay, my_id, dst_id, LaneId::HANDSHAKE, &init_pkt)
            .await
            .is_err()
        {
            *pending_rekey.lock() = None;
            e2ee.cancel_rekey_v4(new_sid);
        }
    }
}

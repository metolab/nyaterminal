use super::{
    ACK_FLUSH_INTERVAL, DownloadsMap, KEEPALIVE_INTERVAL, KEEPALIVE_TIMEOUT_MS,
    MAX_CONSECUTIVE_DECRYPT_ERRORS, PROBE_TIMEOUT, PeerClient, PeerLifecycle, PeerRuntimeHooks,
    PendingRpcsMap, REKEY_TIMEOUT, TerminalSubsMap, dispatch_app_message, fail_all_pending,
    mark_closed,
};
use anyhow::{Result, anyhow};
use nyaterminal_crypto::NodeIdentity;
use nyaterminal_proto::{AppMessage, E2eePacket, HostEvent, LaneId, NodeId, NodeInfo, RpcOp};
use nyaterminal_transport::{DirectPeerConn, E2eeSession, PendingRekey, dial_direct};
use parking_lot::Mutex as SyncMutex;
use std::collections::{HashMap, HashSet};
use std::net::SocketAddr;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::Duration;
use tokio::sync::{Notify, mpsc};
use tokio_util::sync::CancellationToken;
use tracing::{debug, info, warn};

const MAX_DIRECT_CANDIDATES: usize = 16;
const HAPPY_EYEBALLS_STAGGER: Duration = Duration::from_millis(250);
const DNS_RESOLVE_TIMEOUT: Duration = Duration::from_secs(2);

/// Resolves both raw `ip:port` literals and `hostname:port` public endpoints (with bounded DNS timeout).
async fn resolve_direct_candidates(target: &NodeInfo) -> Vec<SocketAddr> {
    let mut raw = target.lan_endpoints.clone();
    for pub_ep in &target.public_endpoints {
        if !raw.contains(pub_ep) {
            raw.push(pub_ep.clone());
        }
    }

    let mut out = Vec::new();
    let mut seen = HashSet::new();
    let mut hostnames = Vec::new();

    for ep in raw {
        let trimmed = ep.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Ok(addr) = trimmed.parse::<SocketAddr>() {
            if seen.insert(addr) {
                out.push(addr);
                if out.len() >= MAX_DIRECT_CANDIDATES {
                    return out;
                }
            }
        } else if trimmed.contains(':') {
            hostnames.push(trimmed.to_string());
        }
    }

    if !hostnames.is_empty() && out.len() < MAX_DIRECT_CANDIDATES {
        let mut set = tokio::task::JoinSet::new();
        for host_port in hostnames {
            set.spawn(async move {
                tokio::net::lookup_host(host_port)
                    .await
                    .ok()
                    .map(|it| it.collect::<Vec<_>>())
            });
        }
        let _ = tokio::time::timeout(DNS_RESOLVE_TIMEOUT, async {
            while let Some(res) = set.join_next().await {
                if let Ok(Some(resolved)) = res {
                    for addr in resolved {
                        if seen.insert(addr) {
                            out.push(addr);
                            if out.len() >= MAX_DIRECT_CANDIDATES {
                                return;
                            }
                        }
                    }
                }
            }
        })
        .await;
        set.abort_all();
    }

    out
}

/// Connects directly to a `nyaterminald` over LAN / configured public endpoints (TCP) using
/// Happy Eyeballs 250ms staggered concurrency and Protocol v3/v4 Noise_IK dual-stack.
pub(crate) async fn connect_direct_internal(
    identity: &NodeIdentity,
    target: &NodeInfo,
    target_proto: u16,
    timeout: Duration,
    event_tx: mpsc::Sender<(NodeId, HostEvent)>,
    hooks: PeerRuntimeHooks,
) -> Result<PeerClient> {
    let addrs = resolve_direct_candidates(target).await;
    if addrs.is_empty() {
        return Err(anyhow!(
            "no resolvable direct addresses for {}",
            target.node_id
        ));
    }

    let (win_tx, mut win_rx) =
        mpsc::channel::<(DirectPeerConn, Arc<E2eeSession>)>(addrs.len().max(4));
    let mut racers = Vec::with_capacity(addrs.len());
    for (idx, addr) in addrs.into_iter().enumerate() {
        let id_clone = identity.clone();
        let target_id = target.node_id.clone();
        let target_x = target.x25519_pubkey;
        let tx = win_tx.clone();
        let max_stagger = timeout / 2;
        let stagger = HAPPY_EYEBALLS_STAGGER
            .saturating_mul(idx.min(3) as u32)
            .min(max_stagger);
        racers.push(tokio::spawn(async move {
            if !stagger.is_zero() {
                tokio::time::sleep(stagger).await;
            }
            let Ok(conn) = dial_direct(&[addr], timeout).await else {
                return;
            };
            let init_res = if target_proto >= 4 {
                E2eeSession::start_initiator_v4(&id_clone, target_id, target_x)
            } else {
                E2eeSession::start_initiator(&id_clone, target_id, target_x)
            };
            let Ok((pending, init_pkt)) = init_res else {
                conn.close();
                return;
            };
            if conn.send(LaneId::HANDSHAKE, &init_pkt).await.is_err() {
                conn.close();
                return;
            }
            let Ok(Some((_, resp_pkt))) = tokio::time::timeout(timeout, conn.recv()).await else {
                conn.close();
                return;
            };
            if let Ok(e2ee) = pending.finish(resp_pkt) {
                if let Err(mpsc::error::SendError((extra_conn, _))) = tx.send((conn, e2ee)).await {
                    extra_conn.close();
                }
            } else {
                conn.close();
            }
        }));
    }
    drop(win_tx);

    let winner = tokio::time::timeout(timeout, win_rx.recv()).await;
    for h in racers {
        h.abort();
    }
    win_rx.close();
    while let Ok((loser_conn, _)) = win_rx.try_recv() {
        loser_conn.close();
    }
    let (conn, e2ee) = match winner {
        Ok(Some(pair)) => pair,
        _ => {
            return Err(anyhow!(
                "direct Noise handshake timed out for {}",
                target.node_id
            ));
        }
    };

    let peer_proto = e2ee.negotiated_protocol_version();
    info!(
        "established direct E2EE v{} session to {} via {} ({})",
        peer_proto,
        target.node_id,
        conn.kind().as_str(),
        conn.remote_addr()
    );

    let carrier = conn.kind();
    let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<(LaneId, AppMessage)>(512);
    let (bulk_tx, mut bulk_rx) = mpsc::channel::<(LaneId, AppMessage)>(64);
    // Dedicated non-blocking high-priority channel for SessionPong / Rekey packets so reader_task
    // never blocks on network writes.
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

    let conn_w = conn.clone();
    let e2ee_w = e2ee.clone();
    let id_w = identity.clone();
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
                    if conn_w.send(lane, &pkt).await.is_err() {
                        break;
                    }
                }
                ctrl = ctrl_rx.recv() => {
                    let Some((lane, msg)) = ctrl else { break };
                    let pkt = match e2ee_w.seal(lane, msg) {
                        Ok(pkt) => pkt,
                        Err(e) => {
                            warn!(
                                "direct peer {} seal failed on lane {}: {e}; disconnecting",
                                w_nid, lane.0
                            );
                            break;
                        }
                    };
                    if conn_w.send(lane, &pkt).await.is_err() {
                        break;
                    }
                    maybe_trigger_rekey_direct(&e2ee_w, &id_w, &conn_w, &w_pending_rekey).await;
                }
                bulk = bulk_rx.recv() => {
                    let Some((lane, msg)) = bulk else { break };
                    let pkt = match e2ee_w.seal(lane, msg) {
                        Ok(pkt) => pkt,
                        Err(e) => {
                            warn!(
                                "direct peer {} bulk seal failed on lane {}: {e}; disconnecting",
                                w_nid, lane.0
                            );
                            break;
                        }
                    };
                    if conn_w.send(lane, &pkt).await.is_err() {
                        break;
                    }
                    maybe_trigger_rekey_direct(&e2ee_w, &id_w, &conn_w, &w_pending_rekey).await;
                }
                _ = ack_interval.tick(), if peer_proto >= 4 => {
                    if !w_suspended.load(Ordering::Acquire) {
                        let acks = e2ee_w.take_pending_acks();
                        if !acks.is_empty() {
                            let pkt = match e2ee_w.seal(LaneId::CONTROL, AppMessage::LaneAckBatch { acks }) {
                                Ok(pkt) => pkt,
                                Err(e) => {
                                    warn!("direct peer {} ack seal failed: {e}; disconnecting", w_nid);
                                    break;
                                }
                            };
                            if conn_w.send(LaneId::CONTROL, &pkt).await.is_err() {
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
                        // Sample rx_packets BEFORE sending SessionPing so a fast localhost
                        // SessionPong can never race ahead of `pkts_before`.
                        let pkts_before = w_rx_pkts.load(Ordering::Acquire);
                        w_last_rx.store(started_at.elapsed().as_millis() as u64, Ordering::Release);
                        ping_nonce = ping_nonce.wrapping_add(1);
                        let ping = E2eePacket::SessionPing {
                            session_id: e2ee_w.session_id(),
                            nonce: ping_nonce,
                        };
                        if conn_w.send(LaneId::CONTROL, &ping).await.is_err() {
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
                    if conn_w.send(LaneId::CONTROL, &ping).await.is_err() {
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
                        warn!("direct peer {} failed wake keepalive probe; disconnecting", w_nid);
                        break;
                    }
                }
                _ = ping_interval.tick() => {
                    if w_suspended.load(Ordering::Acquire) {
                        continue;
                    }
                    // Expire any timed-out in-flight rekey so future rekeys can retry.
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
                        warn!("direct peer {} keepalive timed out; disconnecting", w_nid);
                        break;
                    }
                    ping_nonce = ping_nonce.wrapping_add(1);
                    let ping = E2eePacket::SessionPing {
                        session_id: e2ee_w.session_id(),
                        nonce: ping_nonce,
                    };
                    if conn_w.send(LaneId::CONTROL, &ping).await.is_err() {
                        break;
                    }
                    maybe_trigger_rekey_direct(&e2ee_w, &id_w, &conn_w, &w_pending_rekey).await;
                }
            }
        }
        conn_w.close();
        mark_closed(&w_closed, &w_shutdown, &w_disc_flag, &w_on_disc, &w_nid);
    });

    let conn_r = conn.clone();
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
            let (lane, pkt) = tokio::select! {
                biased;
                _ = r_shutdown.cancelled() => break,
                res = conn_r.recv() => match res {
                    Some(pair) => pair,
                    None => break,
                }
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
                                info!("completed v4 E2EE rekey on direct peer {}", nid);
                                // Send a zero-effect Cipher frame under the new session key so
                                // the responder promotes `pending_next` even on an idle link.
                                let confirm_pkt = match e2ee.seal(
                                    LaneId::CONTROL,
                                    AppMessage::LaneAckBatch { acks: Vec::new() },
                                ) {
                                    Ok(pkt) => pkt,
                                    Err(e) => {
                                        warn!(
                                            "direct peer {} failed sealing v4 rekey confirmation: {e}; reconnecting",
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
                                                "direct peer {} failed queueing v4 rekey confirmation; reconnecting",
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
                            Err(e) => warn!("v4 direct rekey completion failed for {}: {e}", nid),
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
                                "direct peer {} P3 lane {} reorder overflow; dropping lane",
                                nid, ov_lane.0
                            );
                            e2ee.close_lane(ov_lane);
                        } else {
                            warn!(
                                "direct peer {} critical P{} lane {} reorder overflow; reconnecting",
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
                            "direct peer {} decrypt error ({}/{}): {e}",
                            nid, consecutive_decrypt_errs, MAX_CONSECUTIVE_DECRYPT_ERRORS
                        );
                        if consecutive_decrypt_errs >= MAX_CONSECUTIVE_DECRYPT_ERRORS {
                            warn!(
                                "direct peer {} exceeded consecutive decrypt errors; reconnecting",
                                nid
                            );
                            break;
                        }
                    }
                },
                _ => {}
            }
        }
        conn_r.close();
        mark_closed(&r_closed, &r_shutdown, &r_disc_flag, &r_on_disc, &nid);
        fail_all_pending(&p_rpcs, &t_subs, &dls);
    });

    let lifecycle = Arc::new(PeerLifecycle {
        closed: closed.clone(),
        shutdown: shutdown.clone(),
        direct_conn: Some(conn),
        tasks: SyncMutex::new(vec![writer_task, reader_task]),
    });

    let client = PeerClient {
        remote_node_id: target.node_id.clone(),
        carrier,
        peer_proto,
        relay_proto: peer_proto,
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

async fn maybe_trigger_rekey_direct(
    e2ee: &E2eeSession,
    identity: &NodeIdentity,
    conn: &DirectPeerConn,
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
        if conn.send(LaneId::HANDSHAKE, &init_pkt).await.is_err() {
            *pending_rekey.lock() = None;
            e2ee.cancel_rekey_v4(new_sid);
        }
    }
}

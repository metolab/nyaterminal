use super::{
    AgentSubsMap, DownloadsMap, PeerClient, PeerLifecycle, PendingRpcsMap, TerminalSubsMap,
    UNIX_MAGIC_CLIENT, dispatch_app_message, fail_all_pending, is_unknown_variant_err, mark_closed,
};
use anyhow::Result;
use nyaterminal_proto::{
    AgentHostEvent, AppMessage, HostEvent, LaneId, NodeId, PROTOCOL_VERSION, RpcOp, decode_wire,
    encode_wire,
};
use nyaterminal_transport::{CarrierKind, read_length_prefixed, write_length_prefixed};
use parking_lot::Mutex as SyncMutex;
use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use tokio::io::AsyncWriteExt;
use tokio::net::UnixStream;
use tokio::sync::{Notify, mpsc};
use tokio_util::sync::CancellationToken;
use tracing::{debug, warn};

pub(crate) async fn connect_local_unix_internal(
    socket_path: &Path,
    local_node_id: NodeId,
    event_tx: mpsc::Sender<(NodeId, HostEvent)>,
    on_disconnect: Option<mpsc::UnboundedSender<NodeId>>,
    agent_event_tx: Option<mpsc::Sender<(NodeId, AgentHostEvent)>>,
) -> Result<PeerClient> {
    let mut stream = UnixStream::connect(socket_path).await?;
    stream.write_all(&[UNIX_MAGIC_CLIENT]).await?;
    let (mut reader, mut writer) = stream.into_split();

    let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<(LaneId, AppMessage)>(512);
    let (bulk_tx, mut bulk_rx) = mpsc::channel::<(LaneId, AppMessage)>(64);
    let closed = Arc::new(AtomicBool::new(false));
    let shutdown = CancellationToken::new();
    let probe_notify = Arc::new(Notify::new());
    let disconnect_notified = Arc::new(AtomicBool::new(false));
    let pending_rpcs: PendingRpcsMap = Arc::new(SyncMutex::new(HashMap::new()));
    let terminal_subs: TerminalSubsMap = Arc::new(SyncMutex::new(HashMap::new()));
    let agent_subs: AgentSubsMap = Arc::new(SyncMutex::new(HashMap::new()));
    let agent_sessions_supported = Arc::new(AtomicBool::new(false));
    let downloads: DownloadsMap = Arc::new(SyncMutex::new(HashMap::new()));
    let has_agent_events = agent_event_tx.is_some();

    let w_closed = closed.clone();
    let w_shutdown = shutdown.clone();
    let w_disc_flag = disconnect_notified.clone();
    let w_on_disc = on_disconnect.clone();
    let w_nid = local_node_id.clone();
    let writer_task = tokio::spawn(async move {
        loop {
            let item = tokio::select! {
                biased;
                _ = w_shutdown.cancelled() => break,
                m = ctrl_rx.recv() => m,
                m = bulk_rx.recv() => m,
            };
            let Some((lane, msg)) = item else { break };
            if let Ok(b) = encode_wire(&(lane, msg))
                && write_length_prefixed(&mut writer, &b).await.is_err()
            {
                break;
            }
        }
        let _ = writer.shutdown().await;
        mark_closed(&w_closed, &w_shutdown, &w_disc_flag, &w_on_disc, &w_nid);
    });

    let r_closed = closed.clone();
    let r_shutdown = shutdown.clone();
    let r_disc_flag = disconnect_notified;
    let r_on_disc = on_disconnect;
    let p_rpcs = pending_rpcs.clone();
    let t_subs = terminal_subs.clone();
    let a_subs = agent_subs.clone();
    let dls = downloads.clone();
    let nid = local_node_id.clone();
    let reader_task = tokio::spawn(async move {
        loop {
            let frame = tokio::select! {
                biased;
                _ = r_shutdown.cancelled() => break,
                res = read_length_prefixed(&mut reader) => match res {
                    Ok(f) => f,
                    Err(_) => break,
                }
            };
            if let Ok((_lane, msg)) = decode_wire::<(LaneId, AppMessage)>(&frame) {
                dispatch_app_message(
                    &nid,
                    msg,
                    &p_rpcs,
                    &t_subs,
                    &a_subs,
                    &dls,
                    &event_tx,
                    agent_event_tx.as_ref(),
                )
                .await;
            } else {
                break;
            }
        }
        mark_closed(&r_closed, &r_shutdown, &r_disc_flag, &r_on_disc, &nid);
        fail_all_pending(&p_rpcs, &t_subs, &a_subs, &dls);
    });

    let lifecycle = Arc::new(PeerLifecycle {
        closed: closed.clone(),
        shutdown: shutdown.clone(),
        direct_conn: None,
        tasks: SyncMutex::new(vec![writer_task, reader_task]),
    });

    let client = PeerClient {
        remote_node_id: local_node_id,
        carrier: CarrierKind::LocalUnix,
        peer_proto: PROTOCOL_VERSION,
        relay_proto: PROTOCOL_VERSION,
        ctrl_tx,
        bulk_tx,
        closed,
        shutdown,
        probe_notify,
        next_req_id: Arc::new(AtomicU64::new(1)),
        next_attach_id: Arc::new(AtomicU64::new(1)),
        pending_rpcs,
        terminal_subs,
        agent_subs,
        agent_sessions_supported: agent_sessions_supported.clone(),
        downloads,
        lifecycle,
    };
    if let Err(e) = client.rpc(RpcOp::SubscribeEvents).await {
        client.close();
        return Err(e);
    }
    if has_agent_events {
        match client.subscribe_agent_sessions().await {
            Ok(()) => {
                agent_sessions_supported.store(true, Ordering::Release);
            }
            Err(e) if is_unknown_variant_err(&e) => {
                debug!(
                    "local unix peer {} does not support SubscribeAgentSessions (legacy daemon): {e}",
                    client.remote_node_id()
                );
            }
            Err(e) => {
                warn!(
                    "best-effort SubscribeAgentSessions failed for {}: {e}",
                    client.remote_node_id()
                );
            }
        }
    }
    Ok(client)
}

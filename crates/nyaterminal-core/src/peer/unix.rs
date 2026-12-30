use super::{
    DownloadsMap, PeerClient, PeerLifecycle, PendingRpcsMap, TerminalSubsMap, UNIX_MAGIC_CLIENT,
    UNIX_MAGIC_IPC, dispatch_app_message, fail_all_pending, mark_closed,
};
use anyhow::Result;
use nyaterminal_proto::{
    AppMessage, HostEvent, LaneId, LocalIpcRequest, LocalIpcResponse, NodeId, PROTOCOL_VERSION,
    RpcOp, decode_wire, encode_wire,
};
use nyaterminal_transport::{CarrierKind, read_length_prefixed, write_length_prefixed};
use parking_lot::Mutex as SyncMutex;
use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64};
use std::time::Duration;
use tokio::io::AsyncWriteExt;
use tokio::net::UnixStream;
use tokio::sync::{Notify, mpsc};
use tokio_util::sync::CancellationToken;

/// Queries a local `nyaterminald` Unix socket (`UNIX_MAGIC_IPC` + `LocalIpcRequest::Status`) to
/// verify whether the local daemon owns the target `NodeId` before upgrading a host connection to
/// `CarrierKind::LocalUnix`.
pub(crate) async fn probe_local_unix_node_id(
    socket_path: &Path,
    timeout: Duration,
) -> Option<NodeId> {
    tokio::time::timeout(timeout, async {
        let mut stream = UnixStream::connect(socket_path).await.ok()?;
        stream.write_all(&[UNIX_MAGIC_IPC]).await.ok()?;
        let req_bytes = encode_wire(&LocalIpcRequest::Status).ok()?;
        write_length_prefixed(&mut stream, &req_bytes).await.ok()?;
        stream.flush().await.ok()?;
        let resp_bytes = read_length_prefixed(&mut stream).await.ok()?;
        match decode_wire::<LocalIpcResponse>(&resp_bytes).ok()? {
            LocalIpcResponse::Status { node_id, .. }
            | LocalIpcResponse::StatusV2 { node_id, .. } => Some(node_id),
            _ => None,
        }
    })
    .await
    .ok()
    .flatten()
}

pub(crate) async fn connect_local_unix_internal(
    socket_path: &Path,
    local_node_id: NodeId,
    event_tx: mpsc::Sender<(NodeId, HostEvent)>,
    on_disconnect: Option<mpsc::UnboundedSender<NodeId>>,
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
    let downloads: DownloadsMap = Arc::new(SyncMutex::new(HashMap::new()));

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
                dispatch_app_message(&nid, msg, &p_rpcs, &t_subs, &dls, &event_tx).await;
            } else {
                break;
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

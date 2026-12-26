use crate::files::{UploadStore, expand_path};
use crate::manager::{ClientSink, transfer_lane};
use nyaterminal_proto::{AppMessage, ConflictPolicy, ProtoError, UploadResult};
use parking_lot::Mutex;
use std::collections::HashMap;
use std::io::{Read, Seek, SeekFrom};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use tokio::sync::{mpsc, oneshot};
use tokio_util::sync::CancellationToken;

pub const MAX_ACTIVE_UPLOADS_PER_SESSION: usize = 16;
pub const MAX_TOTAL_ACTIVE_UPLOADS: usize = 64;
pub const MAX_ACTIVE_DOWNLOADS_PER_SESSION: usize = 16;
const MAX_UPLOAD_BATCH_PER_HOP: usize = 16;

enum UploadOp {
    Chunk {
        offset: u64,
        data: Vec<u8>,
        sink: ClientSink,
        lane: nyaterminal_proto::LaneId,
    },
    Finish {
        reply: oneshot::Sender<Result<UploadResult, ProtoError>>,
    },
}

/// Strictly serialized per-`(sub_id, transfer_id)` upload pipeline driven by a lightweight async
/// task that borrows a Tokio blocking thread ONLY while actively writing chunks/finishing
/// (never pinning OS threads while idle), with immediate `CancellationToken` preemption even if
/// the bounded chunk queue is full.
struct ActiveUploadWorker {
    tx: mpsc::Sender<UploadOp>,
    cancel: CancellationToken,
}

type DownloadMap = Arc<Mutex<HashMap<(u64, u64), Arc<AtomicBool>>>>;

/// Manages bounded per-session uploads & downloads cleanly with zero async lock contention.
#[derive(Clone, Default)]
pub struct TransferRegistry {
    uploads: Arc<Mutex<HashMap<(u64, u64), ActiveUploadWorker>>>,
    downloads: DownloadMap,
}

impl TransferRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    pub async fn start_upload(
        &self,
        sub_id: u64,
        transfer_id: u64,
        path: String,
        total_size: Option<u64>,
        policy: ConflictPolicy,
        private_mode: bool,
    ) -> Result<(bool, String), ProtoError> {
        // Cancel any prior upload reusing the exact same key first.
        self.cancel_upload(sub_id, transfer_id);

        // Enforce both per-session and daemon-wide upload quotas.
        {
            let map = self.uploads.lock();
            if map.len() >= MAX_TOTAL_ACTIVE_UPLOADS {
                return Err(ProtoError::InvalidArgument(format!(
                    "daemon concurrent upload limit ({MAX_TOTAL_ACTIVE_UPLOADS}) reached"
                )));
            }
            let count = map.keys().filter(|&&(sid, _)| sid == sub_id).count();
            if count >= MAX_ACTIVE_UPLOADS_PER_SESSION {
                return Err(ProtoError::InvalidArgument(format!(
                    "too many concurrent uploads (max {MAX_ACTIVE_UPLOADS_PER_SESSION})"
                )));
            }
        }

        // Open `.part` file synchronously on blocking pool before inserting worker.
        let (store, skipped, resolved_path) = tokio::task::spawn_blocking(move || {
            let mut store = UploadStore::default();
            let (skipped, resolved) =
                store.start_sync(sub_id, transfer_id, &path, total_size, policy, private_mode)?;
            Ok::<_, ProtoError>((store, skipped, resolved))
        })
        .await
        .map_err(|e| ProtoError::Internal(format!("upload start task failed: {e}")))??;

        let (tx, mut rx) = mpsc::channel::<UploadOp>(64);
        let cancel = CancellationToken::new();
        self.uploads.lock().insert(
            (sub_id, transfer_id),
            ActiveUploadWorker {
                tx,
                cancel: cancel.clone(),
            },
        );

        let uploads_cleanup = self.uploads.clone();
        let cancel_worker = cancel.clone();
        tokio::spawn(async move {
            let mut store_opt = Some(store);

            loop {
                let first_op = tokio::select! {
                    biased;
                    _ = cancel_worker.cancelled() => break,
                    op = rx.recv() => match op {
                        Some(o) => o,
                        None => break,
                    },
                };

                // Drain any immediately queued consecutive chunks into a small batch so we amortize
                // `spawn_blocking` hops without ever pinning a blocking thread while waiting!
                let mut chunks: Vec<(u64, Vec<u8>, ClientSink, nyaterminal_proto::LaneId)> =
                    Vec::new();
                let mut finish_reply: Option<oneshot::Sender<Result<UploadResult, ProtoError>>> =
                    None;

                match first_op {
                    UploadOp::Chunk {
                        offset,
                        data,
                        sink,
                        lane,
                    } => {
                        chunks.push((offset, data, sink, lane));
                        while chunks.len() < MAX_UPLOAD_BATCH_PER_HOP {
                            if cancel_worker.is_cancelled() {
                                break;
                            }
                            match rx.try_recv() {
                                Ok(UploadOp::Chunk {
                                    offset,
                                    data,
                                    sink,
                                    lane,
                                }) => chunks.push((offset, data, sink, lane)),
                                Ok(UploadOp::Finish { reply }) => {
                                    finish_reply = Some(reply);
                                    break;
                                }
                                Err(_) => break,
                            }
                        }
                    }
                    UploadOp::Finish { reply } => {
                        finish_reply = Some(reply);
                    }
                }

                if cancel_worker.is_cancelled() {
                    if let Some(reply) = finish_reply {
                        let _ = reply.send(Err(ProtoError::Internal("upload cancelled".into())));
                    }
                    break;
                }

                let Some(mut store) = store_opt.take() else {
                    break;
                };
                let cancel_flag = cancel_worker.clone();
                let res = tokio::task::spawn_blocking(move || {
                    for (offset, data, sink, lane) in chunks {
                        if cancel_flag.is_cancelled() {
                            return (store, None);
                        }
                        if let Err(e) = store.write_chunk_sync(transfer_id, offset, &data) {
                            let _ = sink.try_send((
                                lane,
                                AppMessage::FileAbort {
                                    transfer_id,
                                    reason: e.to_string(),
                                },
                            ));
                        }
                    }
                    let fin = if let Some(reply) = finish_reply {
                        let r = store.finish_sync(transfer_id);
                        Some((reply, r))
                    } else {
                        None
                    };
                    (store, fin)
                })
                .await;

                match res {
                    Ok((store, Some((reply, fin_res)))) => {
                        let _ = reply.send(fin_res);
                        store_opt = Some(store);
                        break;
                    }
                    Ok((store, None)) => {
                        store_opt = Some(store);
                    }
                    Err(_) => break,
                }
            }

            if let Some(mut store) = store_opt.take() {
                let _ = tokio::task::spawn_blocking(move || {
                    store.cancel_sync(transfer_id);
                    drop(store);
                })
                .await;
            }

            let mut map = uploads_cleanup.lock();
            if let Some(cur) = map.get(&(sub_id, transfer_id))
                && cur.cancel.is_cancelled()
            {
                map.remove(&(sub_id, transfer_id));
            } else if let Some(cur) = map.get(&(sub_id, transfer_id))
                && cur.tx.is_closed()
            {
                map.remove(&(sub_id, transfer_id));
            }
        });

        Ok((skipped, resolved_path))
    }

    pub async fn push_upload_chunk(
        &self,
        sub_id: u64,
        transfer_id: u64,
        offset: u64,
        data: Vec<u8>,
        sink: ClientSink,
        peer_proto: u16,
    ) {
        let lane = transfer_lane(transfer_id, peer_proto);
        let worker = {
            self.uploads
                .lock()
                .get(&(sub_id, transfer_id))
                .map(|w| (w.tx.clone(), w.cancel.clone()))
        };
        let Some((tx, cancel)) = worker else {
            let _ = sink.try_send((
                lane,
                AppMessage::FileAbort {
                    transfer_id,
                    reason: format!("upload {transfer_id} not found"),
                },
            ));
            return;
        };
        let sent = tokio::select! {
            biased;
            _ = cancel.cancelled() => false,
            r = tx.send(UploadOp::Chunk {
                offset,
                data,
                sink: sink.clone(),
                lane,
            }) => r.is_ok(),
        };
        if !sent {
            let _ = sink.try_send((
                lane,
                AppMessage::FileAbort {
                    transfer_id,
                    reason: "upload worker closed".into(),
                },
            ));
        }
    }

    pub async fn finish_upload(
        &self,
        sub_id: u64,
        transfer_id: u64,
    ) -> Result<UploadResult, ProtoError> {
        let worker = self.uploads.lock().remove(&(sub_id, transfer_id));
        let Some(worker) = worker else {
            return Err(ProtoError::NotFound(format!("upload {transfer_id}")));
        };
        let (reply_tx, reply_rx) = oneshot::channel();
        worker
            .tx
            .send(UploadOp::Finish { reply: reply_tx })
            .await
            .map_err(|_| ProtoError::Internal("upload worker terminated prematurely".into()))?;
        reply_rx
            .await
            .map_err(|_| ProtoError::Internal("upload finish channel closed".into()))?
    }

    pub fn cancel_upload(&self, sub_id: u64, transfer_id: u64) {
        if let Some(worker) = self.uploads.lock().remove(&(sub_id, transfer_id)) {
            worker.cancel.cancel();
        }
    }

    pub async fn start_download(
        &self,
        sub_id: u64,
        transfer_id: u64,
        path: String,
        offset: u64,
        sink: ClientSink,
        peer_proto: u16,
    ) -> Result<u64, ProtoError> {
        {
            let map = self.downloads.lock();
            let count = map.keys().filter(|&&(sid, _)| sid == sub_id).count();
            if count >= MAX_ACTIVE_DOWNLOADS_PER_SESSION {
                return Err(ProtoError::InvalidArgument(format!(
                    "too many concurrent downloads (max {MAX_ACTIVE_DOWNLOADS_PER_SESSION})"
                )));
            }
        }

        // Open with `O_NONBLOCK` + verify `fstat().is_file()` inside blocking pool so FIFOs never hang!
        let (file, total_size) = tokio::task::spawn_blocking(move || {
            let expanded = expand_path(&path);
            let mut opts = std::fs::OpenOptions::new();
            opts.read(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                opts.custom_flags(libc::O_NONBLOCK);
            }
            let mut f = opts
                .open(&expanded)
                .map_err(|e| ProtoError::NotFound(format!("{}: {e}", expanded.display())))?;
            let meta = f
                .metadata()
                .map_err(|e| ProtoError::Internal(e.to_string()))?;
            if !meta.is_file() {
                return Err(ProtoError::InvalidArgument(format!(
                    "'{}' is not a regular file",
                    expanded.display()
                )));
            }
            let total_size = meta.len();
            if offset > 0 {
                f.seek(SeekFrom::Start(offset))
                    .map_err(|e| ProtoError::Internal(format!("seek failed: {e}")))?;
            }
            Ok::<_, ProtoError>((f, total_size))
        })
        .await
        .map_err(|e| ProtoError::Internal(format!("download open task failed: {e}")))??;

        let lane = transfer_lane(transfer_id, peer_proto);
        let cancel_flag = Arc::new(AtomicBool::new(false));
        {
            let mut map = self.downloads.lock();
            if let Some(prev) = map.insert((sub_id, transfer_id), cancel_flag.clone()) {
                prev.store(true, Ordering::Release);
            }
        }

        let downloads_ref = self.downloads.clone();
        tokio::task::spawn_blocking(move || {
            struct SyncCleanupGuard {
                map: DownloadMap,
                key: (u64, u64),
                flag: Arc<AtomicBool>,
            }
            impl Drop for SyncCleanupGuard {
                fn drop(&mut self) {
                    let mut map = self.map.lock();
                    if let Some(cur) = map.get(&self.key)
                        && Arc::ptr_eq(cur, &self.flag)
                    {
                        map.remove(&self.key);
                    }
                }
            }

            let _guard = SyncCleanupGuard {
                map: downloads_ref,
                key: (sub_id, transfer_id),
                flag: cancel_flag.clone(),
            };
            let mut file = file;
            let mut pos = offset;
            let mut buf = vec![0u8; nyaterminal_proto::FILE_CHUNK_SIZE];

            loop {
                if cancel_flag.load(Ordering::Acquire) {
                    let _ = sink.try_send((
                        lane,
                        AppMessage::FileAbort {
                            transfer_id,
                            reason: "cancelled".into(),
                        },
                    ));
                    break;
                }
                match file.read(&mut buf) {
                    Ok(0) => {
                        let _ = sink.blocking_send((
                            lane,
                            AppMessage::FileChunk {
                                transfer_id,
                                offset: pos,
                                data: Vec::new(),
                                eof: true,
                            },
                        ));
                        break;
                    }
                    Ok(n) => {
                        let chunk = buf[..n].to_vec();
                        let cur = pos;
                        pos = pos.saturating_add(n as u64);
                        let eof = pos >= total_size;
                        if sink
                            .blocking_send((
                                lane,
                                AppMessage::FileChunk {
                                    transfer_id,
                                    offset: cur,
                                    data: chunk,
                                    eof,
                                },
                            ))
                            .is_err()
                        {
                            break;
                        }
                        if eof {
                            break;
                        }
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                    Err(e) => {
                        let _ = sink.try_send((
                            lane,
                            AppMessage::FileAbort {
                                transfer_id,
                                reason: e.to_string(),
                            },
                        ));
                        break;
                    }
                }
            }
        });

        Ok(total_size)
    }

    pub fn cancel_transfer(&self, sub_id: u64, transfer_id: u64) {
        self.cancel_upload(sub_id, transfer_id);
        if let Some(flag) = self.downloads.lock().remove(&(sub_id, transfer_id)) {
            flag.store(true, Ordering::Release);
        }
    }

    pub fn detach_session(&self, sub_id: u64) {
        let removed_uploads: Vec<ActiveUploadWorker> = {
            let mut map = self.uploads.lock();
            let keys: Vec<(u64, u64)> = map
                .keys()
                .filter(|&&(sid, _)| sid == sub_id)
                .copied()
                .collect();
            keys.into_iter().filter_map(|k| map.remove(&k)).collect()
        };
        for w in removed_uploads {
            w.cancel.cancel();
        }

        let mut dls = self.downloads.lock();
        dls.retain(|&(sid, _), flag| {
            if sid == sub_id {
                flag.store(true, Ordering::Release);
                false
            } else {
                true
            }
        });
    }
}

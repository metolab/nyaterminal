use super::{FINISH_UPLOAD_TIMEOUT, PeerClient};
use anyhow::{Result, anyhow};
use nyaterminal_proto::{
    AppMessage, ConflictPolicy, FILE_CHUNK_SIZE, HostRuntimeInfo, LabelPatch, LaneId,
    ListDirResult, ReadFileResult, RollbackNotice, RpcOp, RpcValue, StartUpgradeRequest,
    StartUpgradeResponse, UpdateChannel, UpgradeArchiveFormat, UploadResult, WindowId, WindowInfo,
};
use nyaterminal_transport::CarrierKind;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::path::Path;
use std::sync::atomic::Ordering;
use std::time::Duration;
use tokio::sync::mpsc;

const DOWNLOAD_CHUNK_TIMEOUT: Duration = Duration::from_secs(30);
const DEFAULT_LIST_DIR_MAX_ENTRIES: u32 = 10_000;

impl PeerClient {
    pub async fn list_windows(&self) -> Result<Vec<WindowInfo>> {
        match self.rpc(RpcOp::ListWindows).await? {
            RpcValue::Windows(w) => Ok(w),
            other => Err(anyhow!("unexpected rpc value: {other:?}")),
        }
    }

    pub async fn create_window(
        &self,
        cols: u16,
        rows: u16,
        cwd: Option<String>,
        command: Option<Vec<String>>,
        labels: BTreeMap<String, String>,
    ) -> Result<WindowInfo> {
        match self
            .rpc(RpcOp::CreateWindow {
                cols,
                rows,
                cwd,
                command,
                labels,
            })
            .await?
        {
            RpcValue::Window(w) => Ok(w),
            other => Err(anyhow!("unexpected rpc value: {other:?}")),
        }
    }

    pub async fn close_window(&self, window_id: WindowId) -> Result<()> {
        self.rpc(RpcOp::CloseWindow { window_id }).await?;
        Ok(())
    }

    pub async fn patch_window_labels(
        &self,
        window_id: WindowId,
        patch: LabelPatch,
    ) -> Result<WindowInfo> {
        match self
            .rpc(RpcOp::PatchWindowLabels { window_id, patch })
            .await?
        {
            RpcValue::Window(w) => Ok(w),
            other => Err(anyhow!("unexpected rpc value: {other:?}")),
        }
    }

    pub async fn acknowledge_agent(&self, window_id: WindowId) -> Result<()> {
        self.rpc(RpcOp::AcknowledgeAgent { window_id }).await?;
        Ok(())
    }

    pub async fn get_host_info(&self) -> Result<HostRuntimeInfo> {
        let (info, _) = self.get_host_info_v2().await?;
        Ok(info)
    }

    pub async fn get_host_info_v2(&self) -> Result<(HostRuntimeInfo, Option<RollbackNotice>)> {
        if self.peer_proto >= 4 {
            match self.rpc(RpcOp::GetHostInfoV2).await {
                Ok(RpcValue::HostInfoV2 {
                    info,
                    last_rollback,
                }) => return Ok((info, last_rollback)),
                Ok(RpcValue::HostInfo(info)) => return Ok((info, None)),
                Ok(other) => return Err(anyhow!("unexpected host info v2 reply: {other:?}")),
                Err(e) if is_unknown_variant_err(&e) => {
                    // Fall back cleanly if local Unix socket talks to an older v0.3.x daemon.
                }
                Err(e) => return Err(e),
            }
        }
        match self.rpc(RpcOp::GetHostInfo).await? {
            RpcValue::HostInfo(info) => Ok((info, None)),
            other => Err(anyhow!("unexpected host info reply: {other:?}")),
        }
    }

    pub async fn start_upgrade(&self, req: StartUpgradeRequest) -> Result<StartUpgradeResponse> {
        match self.rpc(RpcOp::StartUpgrade(req)).await? {
            RpcValue::UpgradeStarted(resp) => Ok(resp),
            other => Err(anyhow!("unexpected start_upgrade reply: {other:?}")),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn start_upgrade_staged_v2(
        &self,
        transfer_id: u64,
        staged_path_fallback: String,
        format: UpgradeArchiveFormat,
        target_version: Option<String>,
        expected_sha256: Option<String>,
        manifest_json: Option<Vec<u8>>,
        manifest_sig: Option<Vec<u8>>,
        channel: Option<UpdateChannel>,
        force: bool,
        allow_unsigned: bool,
    ) -> Result<StartUpgradeResponse> {
        if self.peer_proto >= 4 {
            match self
                .rpc(RpcOp::StartUpgradeStagedV2 {
                    transfer_id,
                    format,
                    target_version: target_version.clone(),
                    expected_sha256: expected_sha256.clone(),
                    manifest_json: manifest_json.clone(),
                    manifest_sig: manifest_sig.clone(),
                    channel,
                    force,
                    allow_unsigned,
                })
                .await
            {
                Ok(RpcValue::UpgradeStarted(resp)) => return Ok(resp),
                Ok(other) => {
                    return Err(anyhow!(
                        "unexpected start_upgrade_staged_v2 reply: {other:?}"
                    ));
                }
                Err(e) if is_unknown_variant_err(&e) => {}
                Err(e) => return Err(e),
            }
        }
        self.start_upgrade(StartUpgradeRequest {
            target_version,
            source: nyaterminal_proto::UpgradeSource::StagedPush {
                staged_path: staged_path_fallback,
                format,
                manifest_json,
                manifest_sig,
                expected_sha256,
                allow_unsigned,
            },
            force,
        })
        .await
    }

    pub async fn cancel_upgrade(&self) -> Result<()> {
        self.rpc(RpcOp::CancelUpgrade).await?;
        Ok(())
    }

    /// Streams a local binary or `.tar.gz` archive into the daemon's secure upgrade staging dir,
    /// returning `(transfer_id, UploadResult, sha256_hex)`.
    pub async fn push_upgrade_file(
        &self,
        local_path: &Path,
    ) -> Result<(u64, UploadResult, String)> {
        use tokio::io::AsyncReadExt;
        let meta = tokio::fs::metadata(local_path).await?;
        let total_size = meta.len();
        let filename = local_path
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_else(|| "nyaterminald".into());

        let transfer_id = self.next_req_id.fetch_add(1, Ordering::Relaxed);
        match self
            .rpc(RpcOp::PrepareUpgradeUpload {
                transfer_id,
                filename,
                total_size,
            })
            .await?
        {
            RpcValue::UpgradeUploadPrepared { .. } => {}
            other => {
                return Err(anyhow!(
                    "unexpected prepare_upgrade_upload reply: {other:?}"
                ));
            }
        }

        let mut file = tokio::fs::File::open(local_path).await?;
        let mut buf = vec![0u8; FILE_CHUNK_SIZE];
        let mut offset = 0u64;
        let mut chunks_since_fence = 0u32;
        let mut hasher = Sha256::new();
        let lane = self.transfer_lane(transfer_id);

        let stream_res: Result<()> = async {
            while offset < total_size {
                if self.is_closed() {
                    return Err(anyhow!("connection closed during upgrade push"));
                }
                let want = ((total_size - offset) as usize).min(buf.len());
                let n = file.read(&mut buf[..want]).await?;
                if n == 0 {
                    break;
                }
                hasher.update(&buf[..n]);
                let next_offset = offset + n as u64;
                let eof = next_offset >= total_size;
                self.bulk_tx
                    .send((
                        lane,
                        AppMessage::FileChunk {
                            transfer_id,
                            offset,
                            data: buf[..n].to_vec(),
                            eof,
                        },
                    ))
                    .await
                    .map_err(|_| anyhow!("connection closed during upgrade push"))?;
                offset = next_offset;
                chunks_since_fence += 1;
                if self.carrier == CarrierKind::RelayWss && !eof && chunks_since_fence >= 64 {
                    self.rpc_on_lane_with_timeout(lane, RpcOp::Ping, FINISH_UPLOAD_TIMEOUT)
                        .await?;
                    chunks_since_fence = 0;
                }
            }
            Ok(())
        }
        .await;

        if let Err(e) = stream_res {
            self.send_cancel_transfer_best_effort(transfer_id);
            return Err(e);
        }

        let sha_hex = hex::encode(hasher.finalize());
        match self
            .rpc_on_lane_with_timeout(
                lane,
                RpcOp::FinishUpload { transfer_id },
                FINISH_UPLOAD_TIMEOUT,
            )
            .await?
        {
            RpcValue::Upload(res) => Ok((transfer_id, res, sha_hex)),
            other => Err(anyhow!("unexpected upgrade push finish reply: {other:?}")),
        }
    }

    /// Streams in-memory bytes into the daemon's secure upgrade staging dir,
    /// returning `(transfer_id, UploadResult, sha256_hex)`.
    pub async fn push_upgrade_bytes(
        &self,
        filename: &str,
        data: &[u8],
    ) -> Result<(u64, UploadResult, String)> {
        let total_size = data.len() as u64;
        let transfer_id = self.next_req_id.fetch_add(1, Ordering::Relaxed);
        match self
            .rpc(RpcOp::PrepareUpgradeUpload {
                transfer_id,
                filename: filename.to_string(),
                total_size,
            })
            .await?
        {
            RpcValue::UpgradeUploadPrepared { .. } => {}
            other => {
                return Err(anyhow!(
                    "unexpected prepare_upgrade_upload reply: {other:?}"
                ));
            }
        }

        let lane = self.transfer_lane(transfer_id);
        let mut offset = 0u64;
        let mut chunks_since_fence = 0u32;
        let mut hasher = Sha256::new();
        for chunk in data.chunks(FILE_CHUNK_SIZE) {
            if self.is_closed() {
                return Err(anyhow!("connection closed during upgrade push"));
            }
            hasher.update(chunk);
            let eof = offset + chunk.len() as u64 >= total_size;
            if self
                .bulk_tx
                .send((
                    lane,
                    AppMessage::FileChunk {
                        transfer_id,
                        offset,
                        data: chunk.to_vec(),
                        eof,
                    },
                ))
                .await
                .is_err()
            {
                self.send_cancel_transfer_best_effort(transfer_id);
                return Err(anyhow!("connection closed during upgrade push"));
            }
            offset += chunk.len() as u64;
            chunks_since_fence += 1;
            if self.carrier == CarrierKind::RelayWss && !eof && chunks_since_fence >= 64 {
                if let Err(e) = self
                    .rpc_on_lane_with_timeout(lane, RpcOp::Ping, FINISH_UPLOAD_TIMEOUT)
                    .await
                {
                    self.send_cancel_transfer_best_effort(transfer_id);
                    return Err(e);
                }
                chunks_since_fence = 0;
            }
        }

        let sha_hex = hex::encode(hasher.finalize());
        match self
            .rpc_on_lane_with_timeout(
                lane,
                RpcOp::FinishUpload { transfer_id },
                FINISH_UPLOAD_TIMEOUT,
            )
            .await?
        {
            RpcValue::Upload(res) => Ok((transfer_id, res, sha_hex)),
            other => Err(anyhow!("unexpected upgrade push finish reply: {other:?}")),
        }
    }

    pub async fn list_dir(&self, path: String) -> Result<ListDirResult> {
        let (res, _) = self.list_dir_v2(path, DEFAULT_LIST_DIR_MAX_ENTRIES).await?;
        Ok(res)
    }

    pub async fn list_dir_v2(
        &self,
        path: String,
        max_entries: u32,
    ) -> Result<(ListDirResult, bool)> {
        if self.peer_proto >= 4 {
            match self
                .rpc(RpcOp::ListDirV2 {
                    path: path.clone(),
                    max_entries,
                })
                .await
            {
                Ok(RpcValue::DirV2 {
                    requested_path,
                    resolved_path,
                    exists,
                    entries,
                    truncated,
                }) => {
                    return Ok((
                        ListDirResult {
                            requested_path,
                            resolved_path,
                            exists,
                            entries,
                        },
                        truncated,
                    ));
                }
                Ok(RpcValue::Dir(d)) => return Ok((d, false)),
                Ok(other) => return Err(anyhow!("unexpected list_dir_v2 reply: {other:?}")),
                Err(e) if is_unknown_variant_err(&e) => {}
                Err(e) => return Err(e),
            }
        }
        match self.rpc(RpcOp::ListDir { path }).await? {
            RpcValue::Dir(d) => Ok((d, false)),
            other => Err(anyhow!("unexpected rpc value: {other:?}")),
        }
    }

    pub async fn read_file_range(
        &self,
        path: String,
        offset: u64,
        length: u32,
    ) -> Result<ReadFileResult> {
        self.read_file_range_v2(path, offset, length, None).await
    }

    pub async fn read_file_range_v2(
        &self,
        path: String,
        offset: u64,
        length: u32,
        confined_root: Option<String>,
    ) -> Result<ReadFileResult> {
        if self.peer_proto >= 4 {
            match self
                .rpc(RpcOp::ReadFileRangeV2 {
                    path: path.clone(),
                    offset,
                    length,
                    confined_root: confined_root.clone(),
                })
                .await
            {
                Ok(RpcValue::FileData(d)) => return Ok(d),
                Ok(other) => return Err(anyhow!("unexpected read_file_range_v2 reply: {other:?}")),
                Err(e) if is_unknown_variant_err(&e) && confined_root.is_none() => {}
                Err(e) => return Err(e),
            }
        } else if confined_root.is_some() {
            return Err(anyhow!(
                "remote host (protocol v{}) does not support confined_root file reads; upgrade nyaterminald to v0.4.0+",
                self.peer_proto
            ));
        }

        match self
            .rpc(RpcOp::ReadFileRange {
                path,
                offset,
                length,
            })
            .await?
        {
            RpcValue::FileData(d) => Ok(d),
            other => Err(anyhow!("unexpected rpc value: {other:?}")),
        }
    }

    pub async fn create_dir(&self, path: String) -> Result<()> {
        if self.peer_proto < 4 {
            return Err(anyhow!(
                "remote host (protocol v{}) does not support CreateDir; upgrade nyaterminald to v0.4.0+",
                self.peer_proto
            ));
        }
        match self.rpc(RpcOp::CreateDir { path }).await? {
            RpcValue::Ok => Ok(()),
            other => Err(anyhow!("unexpected create_dir reply: {other:?}")),
        }
    }

    pub async fn upload_file(
        &self,
        local_path: &Path,
        remote_path: String,
        policy: ConflictPolicy,
    ) -> Result<UploadResult> {
        use tokio::io::AsyncReadExt;
        let meta = tokio::fs::metadata(local_path).await?;
        let total_size = meta.len();
        let transfer_id = self.next_req_id.fetch_add(1, Ordering::Relaxed);

        if let Some(skipped_res) = self
            .start_upload_negotiated(transfer_id, remote_path, total_size, policy)
            .await?
        {
            return Ok(skipped_res);
        }

        let mut file = tokio::fs::File::open(local_path).await?;
        let mut buf = vec![0u8; FILE_CHUNK_SIZE];
        let mut offset = 0u64;
        let mut chunks_since_fence = 0u32;
        let lane = self.transfer_lane(transfer_id);

        // Cap strictly to `total_size` so a local file growing mid-upload never causes double-EOF
        // or exceeds the daemon's declared `max_bytes`!
        let stream_res: Result<()> = async {
            while offset < total_size {
                if self.is_closed() {
                    return Err(anyhow!("connection closed during upload"));
                }
                let want = ((total_size - offset) as usize).min(buf.len());
                let n = file.read(&mut buf[..want]).await?;
                if n == 0 {
                    break;
                }
                let next_offset = offset + n as u64;
                let eof = next_offset >= total_size;
                self.bulk_tx
                    .send((
                        lane,
                        AppMessage::FileChunk {
                            transfer_id,
                            offset,
                            data: buf[..n].to_vec(),
                            eof,
                        },
                    ))
                    .await
                    .map_err(|_| anyhow!("connection closed during upload"))?;
                offset = next_offset;
                chunks_since_fence += 1;
                if self.carrier == CarrierKind::RelayWss && !eof && chunks_since_fence >= 64 {
                    self.rpc_on_lane_with_timeout(lane, RpcOp::Ping, FINISH_UPLOAD_TIMEOUT)
                        .await?;
                    chunks_since_fence = 0;
                }
            }
            Ok(())
        }
        .await;

        if let Err(e) = stream_res {
            self.send_cancel_transfer_best_effort(transfer_id);
            return Err(e);
        }

        match self
            .rpc_on_lane_with_timeout(
                lane,
                RpcOp::FinishUpload { transfer_id },
                FINISH_UPLOAD_TIMEOUT,
            )
            .await?
        {
            RpcValue::Upload(res) => Ok(res),
            other => Err(anyhow!("unexpected upload reply: {other:?}")),
        }
    }

    /// Uploads in-memory bytes (e.g. pasted clipboard screenshot PNG) directly to a remote path.
    pub async fn upload_bytes(
        &self,
        data: &[u8],
        remote_path: String,
        policy: ConflictPolicy,
    ) -> Result<UploadResult> {
        let total_size = data.len() as u64;
        let transfer_id = self.next_req_id.fetch_add(1, Ordering::Relaxed);

        if let Some(skipped_res) = self
            .start_upload_negotiated(transfer_id, remote_path, total_size, policy)
            .await?
        {
            return Ok(skipped_res);
        }

        let lane = self.transfer_lane(transfer_id);
        let mut offset = 0u64;
        let mut chunks_since_fence = 0u32;
        for chunk in data.chunks(FILE_CHUNK_SIZE) {
            if self.is_closed() {
                self.send_cancel_transfer_best_effort(transfer_id);
                return Err(anyhow!("connection closed during upload"));
            }
            let eof = offset + chunk.len() as u64 >= total_size;
            if self
                .bulk_tx
                .send((
                    lane,
                    AppMessage::FileChunk {
                        transfer_id,
                        offset,
                        data: chunk.to_vec(),
                        eof,
                    },
                ))
                .await
                .is_err()
            {
                self.send_cancel_transfer_best_effort(transfer_id);
                return Err(anyhow!("connection closed during upload"));
            }
            offset += chunk.len() as u64;
            chunks_since_fence += 1;
            if self.carrier == CarrierKind::RelayWss && !eof && chunks_since_fence >= 64 {
                if let Err(e) = self
                    .rpc_on_lane_with_timeout(lane, RpcOp::Ping, FINISH_UPLOAD_TIMEOUT)
                    .await
                {
                    self.send_cancel_transfer_best_effort(transfer_id);
                    return Err(e);
                }
                chunks_since_fence = 0;
            }
        }

        match self
            .rpc_on_lane_with_timeout(
                lane,
                RpcOp::FinishUpload { transfer_id },
                FINISH_UPLOAD_TIMEOUT,
            )
            .await?
        {
            RpcValue::Upload(res) => Ok(res),
            other => Err(anyhow!("unexpected upload reply: {other:?}")),
        }
    }

    async fn start_upload_negotiated(
        &self,
        transfer_id: u64,
        remote_path: String,
        total_size: u64,
        policy: ConflictPolicy,
    ) -> Result<Option<UploadResult>> {
        if self.peer_proto >= 4 {
            match self
                .rpc(RpcOp::StartUploadV2 {
                    transfer_id,
                    path: remote_path.clone(),
                    total_size,
                    policy,
                })
                .await
            {
                Ok(RpcValue::UploadStarted {
                    skipped: true,
                    final_path,
                }) => {
                    // Clean up remote skipped tracking entry without streaming any chunks!
                    self.send_cancel_transfer_best_effort(transfer_id);
                    return Ok(Some(UploadResult {
                        final_path,
                        bytes_written: 0,
                        skipped: true,
                    }));
                }
                Ok(RpcValue::UploadStarted { skipped: false, .. }) | Ok(RpcValue::Ok) => {
                    return Ok(None);
                }
                Ok(other) => return Err(anyhow!("unexpected start_upload_v2 reply: {other:?}")),
                Err(e) if is_unknown_variant_err(&e) => {}
                Err(e) => return Err(e),
            }
        }
        self.rpc(RpcOp::StartUpload {
            transfer_id,
            path: remote_path,
            total_size,
            policy,
        })
        .await?;
        Ok(None)
    }

    pub async fn download_file(&self, remote_path: String, local_path: &Path) -> Result<u64> {
        use tokio::io::AsyncWriteExt;

        if let Some(parent) = local_path.parent()
            && !parent.as_os_str().is_empty()
        {
            tokio::fs::create_dir_all(parent).await?;
        }
        let part_name = format!(
            ".{}.nya-dl-{}.part",
            local_path
                .file_name()
                .map(|s| s.to_string_lossy().to_string())
                .unwrap_or_else(|| "download".into()),
            ulid::Ulid::new()
        );
        let temp_path = local_path.with_file_name(part_name);

        let transfer_id = self.next_req_id.fetch_add(1, Ordering::Relaxed);
        let (tx, mut rx) = mpsc::channel(64);
        self.downloads.lock().insert(transfer_id, tx);

        // RAII guard is armed IMMEDIATELY after `downloads.insert` so `downloads` entry, partial
        // temp file, and remote `CancelTransfer` are always cleaned up on error or cancellation!
        struct DownloadGuard {
            peer: PeerClient,
            transfer_id: u64,
            temp_path: Option<std::path::PathBuf>,
            completed: bool,
        }
        impl Drop for DownloadGuard {
            fn drop(&mut self) {
                self.peer.downloads.lock().remove(&self.transfer_id);
                if !self.completed {
                    self.peer.send_cancel_transfer_best_effort(self.transfer_id);
                    if let Some(tmp) = self.temp_path.take() {
                        let _ = std::fs::remove_file(tmp);
                    }
                }
            }
        }

        let mut guard = DownloadGuard {
            peer: self.clone(),
            transfer_id,
            temp_path: Some(temp_path.clone()),
            completed: false,
        };

        let mut file = tokio::fs::File::create(&temp_path).await?;
        let start_fut = self.rpc(RpcOp::StartDownload {
            transfer_id,
            path: remote_path,
            offset: 0,
        });
        tokio::pin!(start_fut);

        let mut start_done = false;
        let mut written = 0u64;
        let mut got_eof = false;

        // Poll `StartDownload` RPC concurrently with draining `rx` so FIFO transports (`LocalUnix`)
        // never deadlock when >64 `FileChunk`s arrive ahead of `RpcResponse(DownloadStarted)`.
        loop {
            if start_done {
                match tokio::time::timeout(DOWNLOAD_CHUNK_TIMEOUT, rx.recv()).await {
                    Ok(Some(item)) => {
                        let (data, eof) = item?;
                        if !data.is_empty() {
                            file.write_all(&data).await?;
                            written += data.len() as u64;
                        }
                        if eof {
                            got_eof = true;
                            break;
                        }
                    }
                    Ok(None) => break,
                    Err(_) => {
                        return Err(anyhow!(
                            "download stalled (no data chunk received for {}s)",
                            DOWNLOAD_CHUNK_TIMEOUT.as_secs()
                        ));
                    }
                }
            } else {
                tokio::select! {
                    rpc_res = &mut start_fut => {
                        rpc_res?;
                        start_done = true;
                    }
                    chunk = tokio::time::timeout(DOWNLOAD_CHUNK_TIMEOUT, rx.recv()) => {
                        match chunk {
                            Ok(Some(item)) => {
                                let (data, eof) = item?;
                                if !data.is_empty() {
                                    file.write_all(&data).await?;
                                    written += data.len() as u64;
                                }
                                if eof {
                                    got_eof = true;
                                    start_fut.await?;
                                    break;
                                }
                            }
                            Ok(None) => {
                                start_fut.await?;
                                break;
                            }
                            Err(_) => {
                                return Err(anyhow!(
                                    "download stalled (no data chunk received for {}s)",
                                    DOWNLOAD_CHUNK_TIMEOUT.as_secs()
                                ));
                            }
                        }
                    }
                }
            }
        }
        if !got_eof {
            return Err(anyhow!("download interrupted before EOF"));
        }
        file.flush().await?;
        file.sync_all().await?;
        drop(file);

        tokio::fs::rename(&temp_path, local_path).await?;
        guard.completed = true;
        guard.temp_path = None;
        Ok(written)
    }

    fn send_cancel_transfer_best_effort(&self, transfer_id: u64) {
        if self.is_closed() {
            return;
        }
        let req_id = self.next_req_id.fetch_add(1, Ordering::Relaxed);
        let _ = self.ctrl_tx.try_send((
            LaneId::CONTROL,
            AppMessage::RpcRequest {
                req_id,
                op: RpcOp::CancelTransfer { transfer_id },
            },
        ));
    }
}

fn is_unknown_variant_err(err: &anyhow::Error) -> bool {
    let lc = err.to_string().to_ascii_lowercase();
    lc.contains("codec error")
        || lc.contains("deserial")
        || lc.contains("variant")
        || lc.contains("hit the end")
}

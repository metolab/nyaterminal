use super::FleetEngine;
use anyhow::Result;
use nyaterminal_crypto::effective_trusted_release_pubkeys;
use nyaterminal_proto::{
    DaemonUpgradeProgress, HostRuntimeInfo, NodeId, RollbackNotice, StartUpgradeRequest,
    StartUpgradeResponse, UpdateChannel, UpdateSource, UpgradeArchiveFormat,
};
use nyaterminal_transport::{
    VerifiedManifestBundle, download_verified_asset_to_file, fetch_verified_manifest,
};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::AtomicBool;

#[derive(Debug)]
struct TempBundleFile {
    path: PathBuf,
}

impl Drop for TempBundleFile {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

/// Signed host release bundle stored in a RAII-managed temporary file ready for streaming Client
/// E2EE Push (`StartUpgradeStagedV2` / `StagedPush`) to one or more offline/intranet hosts
/// sharing the same `(os, arch)` without buffering multi-megabyte archives in RAM.
#[derive(Debug, Clone)]
pub struct DownloadedReleaseBundle {
    pub version: String,
    pub tag: String,
    pub channel: UpdateChannel,
    pub asset_name: String,
    pub archive_path: PathBuf,
    pub archive_size: u64,
    pub sha256_hex: String,
    pub manifest_json: Vec<u8>,
    pub manifest_sig: Vec<u8>,
    _temp_guard: Arc<TempBundleFile>,
}

impl FleetEngine {
    pub async fn upgrade_state(&self, node_id: &NodeId) -> Option<DaemonUpgradeProgress> {
        self.upgrade_states.read().await.get(node_id).cloned()
    }

    pub async fn get_host_info(&self, node_id: &NodeId) -> Result<HostRuntimeInfo> {
        let peer = self.peer_for(node_id).await?;
        peer.get_host_info().await
    }

    pub async fn get_host_info_v2(
        &self,
        node_id: &NodeId,
    ) -> Result<(HostRuntimeInfo, Option<RollbackNotice>)> {
        let peer = self.peer_for(node_id).await?;
        peer.get_host_info_v2().await
    }

    pub async fn start_node_upgrade(
        &self,
        node_id: &NodeId,
        req: StartUpgradeRequest,
    ) -> Result<StartUpgradeResponse> {
        let peer = self.peer_for(node_id).await?;
        peer.start_upgrade(req).await
    }

    pub async fn cancel_node_upgrade(&self, node_id: &NodeId) -> Result<()> {
        let peer = self.peer_for(node_id).await?;
        peer.cancel_upgrade().await
    }

    /// Streams a local binary or `.tar.gz` archive from disk to the remote daemon's secure
    /// staging dir and starts a zero-downtime hot upgrade (using `StartUpgradeStagedV2` on v4 hosts).
    #[allow(clippy::too_many_arguments)]
    pub async fn push_file_and_upgrade_node(
        &self,
        node_id: &NodeId,
        local_path: &Path,
        format: UpgradeArchiveFormat,
        target_version: Option<String>,
        manifest_json: Option<Vec<u8>>,
        manifest_sig: Option<Vec<u8>>,
        allow_unsigned: bool,
        force: bool,
    ) -> Result<StartUpgradeResponse> {
        let peer = self.peer_for(node_id).await?;
        let (transfer_id, uploaded, sha256_hex) = peer.push_upgrade_file(local_path).await?;
        peer.start_upgrade_staged_v2(
            transfer_id,
            uploaded.final_path,
            format,
            target_version,
            Some(sha256_hex),
            manifest_json,
            manifest_sig,
            None,
            force,
            allow_unsigned,
        )
        .await
    }

    /// Streams an Ed25519-verified release bundle from its RAII temp file over E2EE to the target
    /// daemon (offline/intranet fallback) and triggers a zero-downtime hot upgrade.
    pub async fn push_release_bundle_and_upgrade_node(
        &self,
        node_id: &NodeId,
        bundle: &DownloadedReleaseBundle,
        force: bool,
    ) -> Result<StartUpgradeResponse> {
        let peer = self.peer_for(node_id).await?;
        let (transfer_id, uploaded, sha256_hex) =
            peer.push_upgrade_file(&bundle.archive_path).await?;
        if sha256_hex != bundle.sha256_hex {
            anyhow::bail!(
                "internal push digest mismatch: expected {}, got {sha256_hex}",
                bundle.sha256_hex
            );
        }
        peer.start_upgrade_staged_v2(
            transfer_id,
            uploaded.final_path,
            UpgradeArchiveFormat::TarGz,
            Some(bundle.version.clone()),
            Some(sha256_hex),
            Some(bundle.manifest_json.clone()),
            Some(bundle.manifest_sig.clone()),
            Some(bundle.channel),
            force,
            false,
        )
        .await
    }

    /// Fetches and verifies the signed `host` channel manifest (`v1/host/{channel}.json` + `.sig`)
    /// using the built-in Ed25519 public keys and configured multi-source strategy (Auto/GitHub/CNB/Custom).
    pub async fn fetch_host_channel_manifest(
        &self,
        channel: UpdateChannel,
        source: &UpdateSource,
        extra_pubkeys: &[String],
        insecure: bool,
    ) -> Result<VerifiedManifestBundle> {
        let keys = effective_trusted_release_pubkeys(extra_pubkeys);
        let ua = format!("nyaterminal-client/{}", self.client_version);
        Ok(fetch_verified_manifest("host", channel, source, &keys, &ua, insecure).await?)
    }

    /// Downloads & verifies a host release bundle on the Client machine into a RAII-managed temp
    /// file ready for streaming E2EE Push (zero multi-MB RAM buffering).
    #[allow(clippy::too_many_arguments)]
    pub async fn fetch_host_push_bundle(
        &self,
        channel: UpdateChannel,
        source: &UpdateSource,
        os: &str,
        arch: &str,
        extra_pubkeys: &[String],
        insecure: bool,
    ) -> Result<DownloadedReleaseBundle> {
        let verified = self
            .fetch_host_channel_manifest(channel, source, extra_pubkeys, insecure)
            .await?;
        let ua = format!("nyaterminal-client/{}", self.client_version);
        const MAX_ARCHIVE_BYTES: u64 = 512 * 1024 * 1024;
        let tmp_path = std::env::temp_dir().join(format!(
            "nyaterminal-push-{}-{}-{}.tar.gz",
            os,
            arch,
            ulid::Ulid::new()
        ));
        let temp_guard = Arc::new(TempBundleFile {
            path: tmp_path.clone(),
        });
        let cancel = AtomicBool::new(false);
        let asset = download_verified_asset_to_file(
            &verified,
            source,
            os,
            arch,
            &tmp_path,
            MAX_ARCHIVE_BYTES,
            &ua,
            insecure,
            &cancel,
            |_, _| {},
        )
        .await?;
        let archive_size = tokio::fs::metadata(&tmp_path)
            .await
            .map(|m| m.len())
            .unwrap_or(asset.size);
        Ok(DownloadedReleaseBundle {
            version: verified.manifest.version,
            tag: verified.manifest.tag,
            channel,
            asset_name: asset.filename,
            archive_path: tmp_path,
            archive_size,
            sha256_hex: asset.sha256.to_ascii_lowercase(),
            manifest_json: verified.manifest_bytes,
            manifest_sig: verified.sig_bytes,
            _temp_guard: temp_guard,
        })
    }
}

//! Built-in signed channel self-update for `nyaterminal-relay`.

use anyhow::{anyhow, Result};
use nyaterminal_crypto::effective_trusted_release_pubkeys;
use nyaterminal_proto::{
    compare_semver, current_arch, current_os_name, normalize_version_str, UpdateChannel,
    UpdateSource,
};
use nyaterminal_transport::{download_verified_asset_to_file, fetch_verified_manifest};
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::AtomicBool;

pub const RELAY_VERSION: &str = env!("CARGO_PKG_VERSION");
const MAX_RELAY_ARCHIVE_BYTES: u64 = 256 * 1024 * 1024;

pub async fn run_relay_self_update(
    channel: UpdateChannel,
    source: &UpdateSource,
    insecure_tls: bool,
    force: bool,
    dry_run: bool,
) -> Result<bool> {
    let trusted_keys = effective_trusted_release_pubkeys(&[]);
    let user_agent = format!("nyaterminal-relay/{RELAY_VERSION}");
    let bundle = fetch_verified_manifest(
        "relay",
        channel,
        source,
        &trusted_keys,
        &user_agent,
        insecure_tls,
    )
    .await?;

    let target_norm = normalize_version_str(&bundle.manifest.version);
    if !force && compare_semver(&target_norm, RELAY_VERSION) != Some(std::cmp::Ordering::Greater) {
        println!(
            "nyaterminal-relay is already up to date (current v{RELAY_VERSION}, channel '{}' latest v{target_norm}).",
            channel.as_str()
        );
        return Ok(false);
    }

    let asset = bundle
        .manifest
        .asset_for(current_os_name(), current_arch())
        .ok_or_else(|| {
            anyhow!(
                "no release asset for {}/{} in relay v{target_norm}",
                current_os_name(),
                current_arch()
            )
        })?;

    if dry_run {
        println!(
            "Update available: nyaterminal-relay v{RELAY_VERSION} -> v{target_norm} (channel={}, mirror={}, asset={})",
            channel.as_str(),
            bundle.resolved_mirror.label(),
            asset.filename
        );
        return Ok(false);
    }

    let work_dir = std::env::temp_dir().join(format!("nyaterminal-relay-upd-{}", ulid::Ulid::new()));
    std::fs::create_dir_all(&work_dir)?;
    let _guard = TempGuard(work_dir.clone());

    let archive_path = work_dir.join(&asset.filename);
    let cancel = AtomicBool::new(false);
    println!(
        "Downloading nyaterminal-relay v{target_norm} via {} ({} bytes)...",
        bundle.resolved_mirror.label(),
        asset.size
    );
    download_verified_asset_to_file(
        &bundle,
        source,
        current_os_name(),
        current_arch(),
        &archive_path,
        MAX_RELAY_ARCHIVE_BYTES,
        &user_agent,
        insecure_tls,
        &cancel,
        |_, _| {},
    )
    .await?;
    println!("Verified Ed25519 manifest signature & SHA-256 ({}).", asset.sha256);

    let extracted = work_dir.join("nyaterminal-relay");
    extract_relay_from_tar_gz(&archive_path, &extracted)?;

    let out = tokio::process::Command::new(&extracted)
        .arg("--version")
        .output()
        .await?;
    if !out.status.success() {
        anyhow::bail!("downloaded nyaterminal-relay failed --version pre-flight check");
    }

    let current_exe = resolve_current_exe()?;
    let parent = current_exe
        .parent()
        .ok_or_else(|| anyhow!("unable to resolve executable directory"))?;
    let staged = parent.join(format!(".nyaterminal-relay.new.{}", std::process::id()));
    copy_executable(&extracted, &staged)?;
    std::fs::rename(&staged, &current_exe).map_err(|e| {
        let _ = std::fs::remove_file(&staged);
        anyhow!(
            "failed to replace '{}' (try running with sudo): {e}",
            current_exe.display()
        )
    })?;

    println!(
        "Installed nyaterminal-relay v{target_norm} -> {}\nRestart your relay service (e.g. `systemctl restart nyaterminal-relay`) to activate.",
        current_exe.display()
    );
    Ok(true)
}

struct TempGuard(PathBuf);
impl Drop for TempGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn resolve_current_exe() -> Result<PathBuf> {
    let cur = std::env::current_exe()?;
    let s = cur.to_string_lossy();
    if let Some(stripped) = s.strip_suffix(" (deleted)") {
        Ok(PathBuf::from(stripped))
    } else {
        Ok(cur)
    }
}

fn extract_relay_from_tar_gz(archive_path: &Path, dest_bin: &Path) -> Result<()> {
    let file = std::fs::File::open(archive_path)?;
    let gz = flate2::read::GzDecoder::new(file);
    let mut archive = tar::Archive::new(gz);

    for entry_res in archive.entries()? {
        let mut entry = entry_res?;
        if !entry.header().entry_type().is_file() {
            continue;
        }
        let path = entry.path()?.into_owned();
        if path.components().any(|c| {
            matches!(
                c,
                Component::ParentDir | Component::RootDir | Component::Prefix(_)
            )
        }) {
            anyhow::bail!("rejected unsafe archive path '{}'", path.display());
        }
        if path.file_name().and_then(|s| s.to_str()) != Some("nyaterminal-relay") {
            continue;
        }
        let mut out = open_executable(dest_bin)?;
        let mut limited = (&mut entry).take(MAX_RELAY_ARCHIVE_BYTES + 1);
        let written = std::io::copy(&mut limited, &mut out)?;
        if written == 0 || written > MAX_RELAY_ARCHIVE_BYTES {
            let _ = std::fs::remove_file(dest_bin);
            anyhow::bail!("extracted nyaterminal-relay size {written} bytes out of bounds");
        }
        out.flush()?;
        out.sync_all()?;
        return Ok(());
    }
    anyhow::bail!("archive did not contain 'nyaterminal-relay'")
}

fn open_executable(path: &Path) -> Result<std::fs::File> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let f = std::fs::OpenOptions::new()
            .create(true)
            .truncate(true)
            .write(true)
            .mode(0o755)
            .open(path)?;
        let _ = f.set_permissions(std::fs::Permissions::from_mode(0o755));
        Ok(f)
    }
    #[cfg(not(unix))]
    {
        Ok(std::fs::OpenOptions::new()
            .create(true)
            .truncate(true)
            .write(true)
            .open(path)?)
    }
}

fn copy_executable(src: &Path, dst: &Path) -> Result<()> {
    let mut r = std::fs::File::open(src)?;
    let mut w = open_executable(dst)?;
    std::io::copy(&mut r, &mut w)?;
    w.sync_all()?;
    Ok(())
}

//! Built-in signed channel self-update for `nyaterminal-relay`.

use anyhow::{Result, anyhow};
use nyaterminal_crypto::effective_trusted_release_pubkeys;
use nyaterminal_proto::{
    UpdateChannel, UpdateSource, compare_semver, current_arch, current_os_name,
    normalize_version_str,
};
use nyaterminal_transport::{download_verified_asset_to_file, fetch_verified_manifest};
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::AtomicBool;

pub const RELAY_VERSION: &str = env!("CARGO_PKG_VERSION");
const MAX_RELAY_ARCHIVE_BYTES: u64 = 256 * 1024 * 1024;
const MAX_RELAY_DECOMPRESSED_STREAM_BYTES: u64 = 1024 * 1024 * 1024; // 1 GiB gzip bomb cap

pub async fn run_relay_self_update(
    channel: UpdateChannel,
    source: &UpdateSource,
    insecure_tls: bool,
    force: bool,
    dry_run: bool,
    extra_trusted_pubkeys: &[String],
) -> Result<bool> {
    let trusted_keys = effective_trusted_release_pubkeys(extra_trusted_pubkeys);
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

    let current_exe = resolve_current_exe()?;
    let parent = current_exe
        .parent()
        .ok_or_else(|| anyhow!("unable to resolve executable directory"))?;

    let work_dir =
        std::env::temp_dir().join(format!("nyaterminal-relay-upd-{}", ulid::Ulid::new()));
    std::fs::create_dir_all(&work_dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&work_dir, std::fs::Permissions::from_mode(0o700));
    }
    let _guard = TempGuard(work_dir.clone());

    // Use a fixed archive filename inside the private temp directory (never interpolate
    // untrusted manifest filenames into local filesystem paths).
    let archive_path = work_dir.join("archive.tar.gz");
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
    println!(
        "Verified Ed25519 manifest signature & SHA-256 ({}).",
        asset.sha256
    );

    // Extract directly into the target binary's directory using exclusive `create_new` + ULID so:
    // 1. Pre-flight `--version` executes from the install filesystem (works even when `/tmp` is `noexec`).
    // 2. Final `rename` is guaranteed atomic on the same filesystem.
    // 3. `StagedFileGuard` removes any partial/uninstalled staged file on error.
    let staged = parent.join(format!(".nyaterminal-relay.new.{}", ulid::Ulid::new()));
    let backup = parent.join(format!(".nyaterminal-relay.bak.{}", ulid::Ulid::new()));
    let mut staged_guard = StagedFileGuard(Some(staged.clone()));

    let archive_clone = archive_path.clone();
    let staged_clone = staged.clone();
    tokio::task::spawn_blocking(move || extract_relay_from_tar_gz(&archive_clone, &staged_clone))
        .await
        .map_err(|e| anyhow!("extract task panicked: {e}"))??;

    let out = tokio::process::Command::new(&staged)
        .arg("--version")
        .output()
        .await?;
    if !out.status.success() {
        anyhow::bail!("downloaded nyaterminal-relay failed --version pre-flight check");
    }

    replace_binary_with_backup(&staged, &current_exe, &backup)?;
    staged_guard.disarm();

    println!(
        "Installed nyaterminal-relay v{target_norm} -> {}\nRestart your relay service (e.g. `systemctl restart nyaterminal-relay`) to activate.",
        current_exe.display()
    );
    Ok(true)
}

fn replace_binary_with_backup(staged: &Path, current_exe: &Path, backup: &Path) -> Result<()> {
    // Hard-link existing binary to backup before atomic rename so we can restore if anything fails.
    let has_backup = if current_exe.exists() {
        std::fs::hard_link(current_exe, backup).is_ok()
    } else {
        false
    };

    if let Err(e) = std::fs::rename(staged, current_exe) {
        if has_backup {
            let _ = std::fs::remove_file(backup);
        }
        return Err(anyhow!(
            "failed to replace '{}' (try running with sudo): {e}",
            current_exe.display()
        ));
    }

    // Post-replace verification: ensure replaced executable still runs `--version` cleanly.
    let check_ok = std::process::Command::new(current_exe)
        .arg("--version")
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false);
    if !check_ok {
        if has_backup {
            let _ = std::fs::rename(backup, current_exe);
        }
        anyhow::bail!(
            "replaced binary '{}' failed post-install --version check; rolled back",
            current_exe.display()
        );
    }

    if has_backup {
        let _ = std::fs::remove_file(backup);
    }
    Ok(())
}

struct TempGuard(PathBuf);
impl Drop for TempGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

struct StagedFileGuard(Option<PathBuf>);
impl StagedFileGuard {
    fn disarm(&mut self) {
        self.0 = None;
    }
}
impl Drop for StagedFileGuard {
    fn drop(&mut self) {
        if let Some(path) = self.0.take() {
            let _ = std::fs::remove_file(path);
        }
    }
}

fn resolve_current_exe() -> Result<PathBuf> {
    let cur = std::env::current_exe()?;
    let raw = cur.as_os_str().as_encoded_bytes();
    const SUFFIX: &[u8] = b" (deleted)";
    if let Some(stripped) = raw.strip_suffix(SUFFIX) {
        // SAFETY: `raw` came from `OsStr::as_encoded_bytes()` and `SUFFIX` is pure ASCII,
        // so stripping the exact ASCII suffix preserves valid platform OsStr encoding.
        let os_str = unsafe { std::ffi::OsStr::from_encoded_bytes_unchecked(stripped) };
        Ok(PathBuf::from(os_str))
    } else {
        Ok(cur)
    }
}

fn extract_relay_from_tar_gz(archive_path: &Path, dest_bin: &Path) -> Result<()> {
    let file = std::fs::File::open(archive_path)?;
    // Cap total decompressed stream bytes to 1 GiB to prevent gzip-bomb DoS.
    let gz = flate2::read::GzDecoder::new(file).take(MAX_RELAY_DECOMPRESSED_STREAM_BYTES);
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
        let mut out = open_executable_exclusive(dest_bin)?;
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

fn open_executable_exclusive(path: &Path) -> Result<std::fs::File> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
        let f = std::fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o755)
            .open(path)?;
        let _ = f.set_permissions(std::fs::Permissions::from_mode(0o755));
        Ok(f)
    }
    #[cfg(not(unix))]
    {
        Ok(std::fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(path)?)
    }
}

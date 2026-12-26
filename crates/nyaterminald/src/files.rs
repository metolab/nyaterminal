use nyaterminal_proto::{
    ConflictPolicy, FileEntry, FileKind, ListDirResult, MAX_LIST_DIR_ENTRIES, ProtoError,
    ReadFileResult, UploadResult,
};
use std::collections::HashMap;
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

const MAX_READ_RANGE: u32 = 1024 * 1024; // 1 MiB per RPC call
const MAX_LIST_DIR_EST_BYTES: usize = 6 * 1024 * 1024; // 6 MiB payload budget (< 8 MiB MAX_FRAME_LEN)
const MAX_UPLOAD_BYTES: u64 = 16 * 1024 * 1024 * 1024; // 16 GiB sanity cap

pub fn expand_path(raw: &str) -> PathBuf {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed == "~" {
        return dirs::home_dir().unwrap_or_else(|| PathBuf::from("/"));
    }
    if let Some(rest) = trimmed.strip_prefix("~/")
        && let Some(home) = dirs::home_dir()
    {
        return home.join(rest);
    }
    PathBuf::from(trimmed)
}

pub async fn list_dir(raw_path: &str) -> Result<ListDirResult, ProtoError> {
    let (res, _truncated) = list_dir_v2(raw_path, MAX_LIST_DIR_ENTRIES as u32).await?;
    Ok(res)
}

/// Lists directory contents in a single `spawn_blocking` batch with `sort_by_cached_key`
/// and strict entry-count (`<= 10,000`) + serialized byte-budget (`<= 6 MiB`) bounds.
pub async fn list_dir_v2(
    raw_path: &str,
    max_entries: u32,
) -> Result<(ListDirResult, bool), ProtoError> {
    let raw_owned = raw_path.to_string();
    let cap = (max_entries as usize).clamp(1, MAX_LIST_DIR_ENTRIES);
    tokio::task::spawn_blocking(move || list_dir_sync(&raw_owned, cap))
        .await
        .map_err(|e| ProtoError::Internal(format!("list_dir task failed: {e}")))?
}

fn list_dir_sync(raw_path: &str, max_entries: usize) -> Result<(ListDirResult, bool), ProtoError> {
    let requested = expand_path(raw_path);
    let (resolved, exists) = resolve_nearest_dir_sync(&requested);

    let read_dir = std::fs::read_dir(&resolved)
        .map_err(|e| ProtoError::Internal(format!("read_dir {}: {e}", resolved.display())))?;

    let mut entries = Vec::new();
    let mut est_bytes = 256usize;
    let mut truncated = false;

    for entry_res in read_dir {
        let entry = match entry_res {
            Ok(e) => e,
            Err(_) => continue,
        };
        if entries.len() >= max_entries || est_bytes >= MAX_LIST_DIR_EST_BYTES {
            truncated = true;
            break;
        }
        let path = entry.path();
        let name = entry.file_name().to_string_lossy().to_string();
        let meta = match std::fs::symlink_metadata(&path) {
            Ok(m) => m,
            Err(_) => continue,
        };
        let ft = meta.file_type();
        let (kind, symlink_target) = if ft.is_symlink() {
            let target = std::fs::read_link(&path)
                .ok()
                .map(|p| p.to_string_lossy().to_string());
            let target_is_dir = std::fs::metadata(&path)
                .map(|m| m.is_dir())
                .unwrap_or(false);
            if target_is_dir {
                (FileKind::Directory, target)
            } else {
                (FileKind::Symlink, target)
            }
        } else if ft.is_dir() {
            (FileKind::Directory, None)
        } else if ft.is_file() {
            (FileKind::File, None)
        } else {
            (FileKind::Other, None)
        };

        let modified_unix = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0);

        #[cfg(unix)]
        let mode = {
            use std::os::unix::fs::PermissionsExt;
            meta.permissions().mode()
        };
        #[cfg(not(unix))]
        let mode = 0u32;

        let path_str = path.to_string_lossy().to_string();
        est_bytes = est_bytes.saturating_add(
            64 + name.len() + path_str.len() + symlink_target.as_ref().map_or(0, String::len),
        );
        entries.push(FileEntry {
            name,
            path: path_str,
            kind,
            size: meta.len(),
            modified_unix,
            mode,
            symlink_target,
        });
    }

    entries.sort_by_cached_key(|e| {
        (
            !matches!(e.kind, FileKind::Directory),
            e.name.to_lowercase(),
        )
    });

    Ok((
        ListDirResult {
            requested_path: requested.to_string_lossy().to_string(),
            resolved_path: resolved.to_string_lossy().to_string(),
            exists,
            entries,
        },
        truncated,
    ))
}

fn resolve_nearest_dir_sync(path: &Path) -> (PathBuf, bool) {
    if let Ok(meta) = std::fs::metadata(path) {
        if meta.is_dir() {
            return (path.to_path_buf(), true);
        }
        if let Some(parent) = path.parent() {
            return (parent.to_path_buf(), true);
        }
    }
    let mut cur = path.to_path_buf();
    while let Some(parent) = cur.parent() {
        if let Ok(meta) = std::fs::metadata(parent)
            && meta.is_dir()
        {
            return (parent.to_path_buf(), false);
        }
        cur = parent.to_path_buf();
    }
    (PathBuf::from("/"), false)
}

pub async fn create_dir(raw_path: &str) -> Result<(), ProtoError> {
    let raw_owned = raw_path.trim().to_string();
    if raw_owned.is_empty() {
        return Err(ProtoError::InvalidArgument(
            "directory path is empty".into(),
        ));
    }
    tokio::task::spawn_blocking(move || {
        let target = expand_path(&raw_owned);
        std::fs::create_dir_all(&target).map_err(|e| match e.kind() {
            std::io::ErrorKind::PermissionDenied => {
                ProtoError::PermissionDenied(format!("{}: {e}", target.display()))
            }
            std::io::ErrorKind::AlreadyExists => {
                ProtoError::AlreadyExists(format!("{}: {e}", target.display()))
            }
            _ => ProtoError::Internal(format!("create_dir {}: {e}", target.display())),
        })
    })
    .await
    .map_err(|e| ProtoError::Internal(format!("create_dir task failed: {e}")))?
}

pub async fn read_file_range(
    raw_path: &str,
    offset: u64,
    length: u32,
) -> Result<ReadFileResult, ProtoError> {
    read_file_range_v2(raw_path, offset, length, None).await
}

/// Reads a bounded regular-file byte range safely:
/// - Opens with `O_NONBLOCK` on Unix so FIFOs / named pipes never deadlock workers,
/// - Validates `fstat` (`meta.is_file()`) on the open FD to reject pipes/devices/sockets,
/// - Optionally enforces `confined_root` via canonical path containment (used by HTML/Markdown sandbox).
pub async fn read_file_range_v2(
    raw_path: &str,
    offset: u64,
    length: u32,
    confined_root: Option<&str>,
) -> Result<ReadFileResult, ProtoError> {
    let raw_owned = raw_path.to_string();
    let root_owned = confined_root.map(String::from);
    tokio::task::spawn_blocking(move || {
        read_file_range_sync(&raw_owned, offset, length, root_owned.as_deref())
    })
    .await
    .map_err(|e| ProtoError::Internal(format!("read_file_range task failed: {e}")))?
}

fn read_file_range_sync(
    raw_path: &str,
    offset: u64,
    length: u32,
    confined_root: Option<&str>,
) -> Result<ReadFileResult, ProtoError> {
    let path = expand_path(raw_path);

    if let Some(root_raw) = confined_root {
        if root_raw.trim().is_empty() {
            return Err(ProtoError::PermissionDenied(
                "confined_root cannot be empty".into(),
            ));
        }
        let root_expanded = expand_path(root_raw);
        let canon_root = std::fs::canonicalize(&root_expanded).map_err(|e| {
            ProtoError::PermissionDenied(format!(
                "invalid confined_root '{}': {e}",
                root_expanded.display()
            ))
        })?;
        if !canon_root.is_dir() {
            return Err(ProtoError::PermissionDenied(format!(
                "confined_root '{}' is not a directory",
                canon_root.display()
            )));
        }
        let canon_target = std::fs::canonicalize(&path)
            .map_err(|e| ProtoError::NotFound(format!("{}: {e}", path.display())))?;
        if !canon_target.starts_with(&canon_root) {
            return Err(ProtoError::PermissionDenied(format!(
                "path '{}' escapes confined root '{}'",
                path.display(),
                canon_root.display()
            )));
        }
        return read_file_range_open(&canon_target, &path, offset, length, true);
    }

    read_file_range_open(&path, &path, offset, length, false)
}

fn read_file_range_open(
    open_path: &Path,
    display_path: &Path,
    offset: u64,
    length: u32,
    nofollow: bool,
) -> Result<ReadFileResult, ProtoError> {
    let mut opts = std::fs::OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        let mut flags = libc::O_NONBLOCK;
        if nofollow {
            flags |= libc::O_NOFOLLOW;
        }
        opts.custom_flags(flags);
    }
    let _ = nofollow;
    let mut file = opts.open(open_path).map_err(|e| match e.kind() {
        std::io::ErrorKind::PermissionDenied => {
            ProtoError::PermissionDenied(format!("{}: {e}", display_path.display()))
        }
        _ => ProtoError::NotFound(format!("{}: {e}", display_path.display())),
    })?;

    let meta = file
        .metadata()
        .map_err(|e| ProtoError::Internal(e.to_string()))?;
    if !meta.is_file() {
        return Err(ProtoError::InvalidArgument(format!(
            "'{}' is not a regular file",
            display_path.display()
        )));
    }
    let total_size = meta.len();
    let clamped_len = length.min(MAX_READ_RANGE) as usize;

    if offset >= total_size {
        return Ok(ReadFileResult {
            path: display_path.to_string_lossy().to_string(),
            offset,
            total_size,
            data: Vec::new(),
            eof: true,
        });
    }

    file.seek(SeekFrom::Start(offset))
        .map_err(|e| ProtoError::Internal(e.to_string()))?;

    let mut buf = vec![0u8; clamped_len];
    let mut total_read = 0usize;
    while total_read < clamped_len {
        match file.read(&mut buf[total_read..]) {
            Ok(0) => break,
            Ok(n) => total_read += n,
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(ProtoError::Internal(e.to_string())),
        }
    }
    buf.truncate(total_read);
    let eof = offset.saturating_add(total_read as u64) >= total_size || total_read == 0;

    Ok(ReadFileResult {
        path: display_path.to_string_lossy().to_string(),
        offset,
        total_size,
        data: buf,
        eof,
    })
}

struct ActiveUpload {
    requested_path: PathBuf,
    final_path: PathBuf,
    temp_path: Option<PathBuf>,
    file: Option<std::fs::File>,
    policy: ConflictPolicy,
    max_bytes: u64,
    bytes_written: u64,
    skipped: bool,
    failed: Option<String>,
}

impl Drop for ActiveUpload {
    fn drop(&mut self) {
        drop(self.file.take());
        if let Some(tmp) = self.temp_path.take() {
            let _ = std::fs::remove_file(tmp);
        }
    }
}

#[derive(Default)]
pub struct UploadStore {
    active: HashMap<u64, ActiveUpload>,
}

impl UploadStore {
    pub fn active_count(&self) -> usize {
        self.active.len()
    }

    /// Starts an upload with `O_CREAT|O_EXCL|O_NOFOLLOW` temp staging, optional `total_size` bound,
    /// and returns `(skipped, resolved_path)` for `RpcValue::UploadStarted`.
    pub fn start_sync(
        &mut self,
        sub_id: u64,
        transfer_id: u64,
        raw_path: &str,
        total_size: Option<u64>,
        policy: ConflictPolicy,
        private_mode: bool,
    ) -> Result<(bool, String), ProtoError> {
        self.cancel_sync(transfer_id);

        if let Some(sz) = total_size
            && sz > MAX_UPLOAD_BYTES
        {
            return Err(ProtoError::InvalidArgument(format!(
                "upload size {sz} exceeds limit {MAX_UPLOAD_BYTES}"
            )));
        }

        if raw_path.trim().is_empty() {
            return Err(ProtoError::InvalidArgument(
                "upload target path cannot be empty".into(),
            ));
        }

        let requested = expand_path(raw_path);
        if requested.file_name().is_none() {
            return Err(ProtoError::InvalidArgument(format!(
                "invalid upload file path '{}'",
                requested.display()
            )));
        }
        let mut final_path = requested.clone();

        if let Ok(meta) = std::fs::symlink_metadata(&final_path) {
            if meta.is_dir() && matches!(policy, ConflictPolicy::Overwrite | ConflictPolicy::Fail) {
                return Err(ProtoError::InvalidArgument(format!(
                    "upload target '{}' is a directory",
                    final_path.display()
                )));
            }
            match policy {
                ConflictPolicy::Fail => {
                    return Err(ProtoError::AlreadyExists(
                        final_path.to_string_lossy().to_string(),
                    ));
                }
                ConflictPolicy::Skip => {
                    let resolved_str = final_path.to_string_lossy().to_string();
                    self.active.insert(
                        transfer_id,
                        ActiveUpload {
                            requested_path: requested,
                            final_path,
                            temp_path: None,
                            file: None,
                            policy,
                            max_bytes: 0,
                            bytes_written: 0,
                            skipped: true,
                            failed: None,
                        },
                    );
                    return Ok((true, resolved_str));
                }
                ConflictPolicy::Rename => {
                    final_path = find_unique_name_sync(&requested)?;
                }
                ConflictPolicy::Overwrite => {}
            }
        }

        if let Some(parent) = final_path.parent()
            && !parent.as_os_str().is_empty()
        {
            std::fs::create_dir_all(parent).map_err(|e| ProtoError::Internal(e.to_string()))?;
        }

        let base_name: String = final_path
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_else(|| "upload".into())
            .chars()
            .take(64)
            .collect();
        let temp_name = format!(
            ".{base_name}.nyaterminal.{sub_id}.{}.part",
            ulid::Ulid::new()
        );
        let temp_path = final_path.with_file_name(temp_name);

        let mut open_opts = std::fs::OpenOptions::new();
        open_opts.create_new(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            open_opts.mode(if private_mode { 0o600 } else { 0o644 });
            open_opts.custom_flags(libc::O_NOFOLLOW);
        }
        let file = open_opts
            .open(&temp_path)
            .map_err(|e| ProtoError::PermissionDenied(e.to_string()))?;

        let resolved_str = final_path.to_string_lossy().to_string();
        let max_bytes = total_size.unwrap_or(MAX_UPLOAD_BYTES);

        self.active.insert(
            transfer_id,
            ActiveUpload {
                requested_path: requested,
                final_path,
                temp_path: Some(temp_path),
                file: Some(file),
                policy,
                max_bytes,
                bytes_written: 0,
                skipped: false,
                failed: None,
            },
        );
        Ok((false, resolved_str))
    }

    pub fn write_chunk_sync(
        &mut self,
        transfer_id: u64,
        offset: u64,
        data: &[u8],
    ) -> Result<(), ProtoError> {
        let Some(up) = self.active.get_mut(&transfer_id) else {
            return Err(ProtoError::NotFound(format!("upload {transfer_id}")));
        };
        if up.skipped {
            return Ok(());
        }
        if let Some(reason) = &up.failed {
            return Err(ProtoError::Internal(reason.clone()));
        }
        if offset != up.bytes_written {
            let msg = format!(
                "upload offset mismatch: expected {}, got {offset}",
                up.bytes_written
            );
            up.failed = Some(msg.clone());
            return Err(ProtoError::InvalidArgument(msg));
        }
        let next_total = up.bytes_written.saturating_add(data.len() as u64);
        if next_total > up.max_bytes {
            let msg = format!(
                "upload exceeded declared/maximum size ({next_total} > {})",
                up.max_bytes
            );
            up.failed = Some(msg.clone());
            return Err(ProtoError::InvalidArgument(msg));
        }
        if let Some(file) = up.file.as_mut() {
            if let Err(e) = file.write_all(data) {
                let msg = e.to_string();
                up.failed = Some(msg.clone());
                return Err(ProtoError::Internal(msg));
            }
            up.bytes_written = next_total;
        }
        Ok(())
    }

    pub fn finish_sync(&mut self, transfer_id: u64) -> Result<UploadResult, ProtoError> {
        let Some(mut up) = self.active.remove(&transfer_id) else {
            return Err(ProtoError::NotFound(format!("upload {transfer_id}")));
        };
        if let Some(reason) = up.failed.take() {
            return Err(ProtoError::Internal(reason));
        }
        if up.skipped {
            return Ok(UploadResult {
                final_path: up.final_path.to_string_lossy().to_string(),
                bytes_written: 0,
                skipped: true,
            });
        }
        if let Some(mut file) = up.file.take() {
            file.flush()
                .map_err(|e| ProtoError::Internal(e.to_string()))?;
            file.sync_all()
                .map_err(|e| ProtoError::Internal(e.to_string()))?;
        }
        let mut final_path = up.final_path.clone();
        if let Some(tmp) = up.temp_path.as_ref() {
            match up.policy {
                ConflictPolicy::Overwrite => {
                    std::fs::rename(tmp, &final_path)
                        .map_err(|e| ProtoError::Internal(e.to_string()))?;
                    up.temp_path = None;
                }
                ConflictPolicy::Fail => {
                    rename_noreplace(tmp, &final_path)?;
                    up.temp_path = None;
                }
                ConflictPolicy::Skip => match rename_noreplace(tmp, &final_path) {
                    Ok(()) => {
                        up.temp_path = None;
                    }
                    Err(ProtoError::AlreadyExists(_)) => {
                        // A concurrent creator won the race; leave `up.temp_path` set so `Drop`
                        // cleans up the `.part` file and report `skipped: true`.
                        return Ok(UploadResult {
                            final_path: final_path.to_string_lossy().to_string(),
                            bytes_written: 0,
                            skipped: true,
                        });
                    }
                    Err(e) => return Err(e),
                },
                ConflictPolicy::Rename => {
                    // Atomically claim target or retry next unique slot against original requested path.
                    let mut placed = false;
                    let mut candidate = final_path.clone();
                    for _ in 0..32 {
                        match rename_noreplace(tmp, &candidate) {
                            Ok(()) => {
                                final_path = candidate;
                                placed = true;
                                break;
                            }
                            Err(ProtoError::AlreadyExists(_)) => {
                                candidate = find_unique_name_sync(&up.requested_path)?;
                            }
                            Err(e) => return Err(e),
                        }
                    }
                    if !placed {
                        return Err(ProtoError::AlreadyExists(
                            final_path.to_string_lossy().to_string(),
                        ));
                    }
                    up.temp_path = None;
                }
            }
        }
        Ok(UploadResult {
            final_path: final_path.to_string_lossy().to_string(),
            bytes_written: up.bytes_written,
            skipped: false,
        })
    }

    pub fn cancel_sync(&mut self, transfer_id: u64) {
        if let Some(mut up) = self.active.remove(&transfer_id) {
            drop(up.file.take());
            if let Some(tmp) = up.temp_path.take() {
                let _ = std::fs::remove_file(tmp);
            }
        }
    }
}

/// Atomically moves `src` to `dst` failing with `ProtoError::AlreadyExists` if `dst` already exists
/// (uses `renamex_np(RENAME_EXCL)` on macOS, `renameat2(RENAME_NOREPLACE)` on Linux, falling back
/// to POSIX atomic `hard_link` + `unlink` on filesystems that do not support `renameat2`).
fn rename_noreplace(src: &Path, dst: &Path) -> Result<(), ProtoError> {
    #[cfg(target_os = "macos")]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        let c_src = CString::new(src.as_os_str().as_bytes())
            .map_err(|_| ProtoError::InvalidArgument("invalid source path".into()))?;
        let c_dst = CString::new(dst.as_os_str().as_bytes())
            .map_err(|_| ProtoError::InvalidArgument("invalid destination path".into()))?;
        let rc = unsafe { libc::renamex_np(c_src.as_ptr(), c_dst.as_ptr(), libc::RENAME_EXCL) };
        if rc == 0 {
            return Ok(());
        }
        let err = std::io::Error::last_os_error();
        if err.raw_os_error() == Some(libc::EEXIST) {
            return Err(ProtoError::AlreadyExists(dst.to_string_lossy().to_string()));
        }
        if matches!(err.raw_os_error(), Some(libc::ENOTSUP) | Some(libc::EINVAL)) {
            return hardlink_noreplace(src, dst);
        }
        Err(ProtoError::Internal(format!("renamex_np failed: {err}")))
    }
    #[cfg(target_os = "linux")]
    {
        use std::ffi::CString;
        use std::os::unix::ffi::OsStrExt;
        let c_src = CString::new(src.as_os_str().as_bytes())
            .map_err(|_| ProtoError::InvalidArgument("invalid source path".into()))?;
        let c_dst = CString::new(dst.as_os_str().as_bytes())
            .map_err(|_| ProtoError::InvalidArgument("invalid destination path".into()))?;
        let rc = unsafe {
            libc::syscall(
                libc::SYS_renameat2,
                libc::AT_FDCWD as libc::c_long,
                c_src.as_ptr(),
                libc::AT_FDCWD as libc::c_long,
                c_dst.as_ptr(),
                libc::RENAME_NOREPLACE as libc::c_ulong,
            )
        };
        if rc == 0 {
            return Ok(());
        }
        let err = std::io::Error::last_os_error();
        if err.raw_os_error() == Some(libc::EEXIST) {
            return Err(ProtoError::AlreadyExists(dst.to_string_lossy().to_string()));
        }
        if matches!(
            err.raw_os_error(),
            Some(libc::ENOSYS) | Some(libc::EINVAL) | Some(libc::EOPNOTSUPP)
        ) {
            return hardlink_noreplace(src, dst);
        }
        Err(ProtoError::Internal(format!("renameat2 failed: {err}")))
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        hardlink_noreplace(src, dst)
    }
}

fn hardlink_noreplace(src: &Path, dst: &Path) -> Result<(), ProtoError> {
    match std::fs::hard_link(src, dst) {
        Ok(()) => {
            let _ = std::fs::remove_file(src);
            Ok(())
        }
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {
            Err(ProtoError::AlreadyExists(dst.to_string_lossy().to_string()))
        }
        Err(e) => Err(ProtoError::Internal(format!("atomic link failed: {e}"))),
    }
}

fn find_unique_name_sync(path: &Path) -> Result<PathBuf, ProtoError> {
    let stem = path
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "file".into());
    let ext = path.extension().map(|s| s.to_string_lossy().to_string());
    for i in 1..10_000u32 {
        let candidate_name = match &ext {
            Some(e) => format!("{stem} ({i}).{e}"),
            None => format!("{stem} ({i})"),
        };
        let candidate = path.with_file_name(candidate_name);
        if std::fs::symlink_metadata(&candidate).is_err() {
            return Ok(candidate);
        }
    }
    Err(ProtoError::AlreadyExists(format!(
        "exhausted unique name candidates for {}",
        path.display()
    )))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn read_file_range_v2_enforces_confined_root_and_rejects_fifo() {
        let dir =
            std::env::temp_dir().join(format!("nyaterminal-files-test-{}", ulid::Ulid::new()));
        let root = dir.join("sandbox");
        let outside = dir.join("secret.txt");
        std::fs::create_dir_all(&root).unwrap();
        std::fs::write(root.join("ok.txt"), b"hello sandbox").unwrap();
        std::fs::write(&outside, b"top secret").unwrap();

        // Inside confined root works!
        let ok = read_file_range_v2(
            root.join("ok.txt").to_str().unwrap(),
            0,
            64,
            Some(root.to_str().unwrap()),
        )
        .await
        .unwrap();
        assert_eq!(ok.data, b"hello sandbox");

        // Escaping confined root via `..` MUST be denied!
        let escape = root.join("../secret.txt");
        let err = read_file_range_v2(
            escape.to_str().unwrap(),
            0,
            64,
            Some(root.to_str().unwrap()),
        )
        .await
        .unwrap_err();
        assert!(matches!(err, ProtoError::PermissionDenied(_)));

        // FIFO / named pipe must NOT hang and MUST be rejected as non-regular file!
        #[cfg(unix)]
        {
            use std::ffi::CString;
            use std::os::unix::ffi::OsStrExt;
            let fifo_path = root.join("pipe.fifo");
            let c_fifo = CString::new(fifo_path.as_os_str().as_bytes()).unwrap();
            assert_eq!(unsafe { libc::mkfifo(c_fifo.as_ptr(), 0o600) }, 0);
            let fifo_err = read_file_range_v2(fifo_path.to_str().unwrap(), 0, 64, None)
                .await
                .unwrap_err();
            assert!(matches!(fifo_err, ProtoError::InvalidArgument(_)));
        }

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn upload_store_enforces_max_bytes_and_atomic_noreplace() {
        let dir = std::env::temp_dir().join(format!("nyaterminal-up-test-{}", ulid::Ulid::new()));
        std::fs::create_dir_all(&dir).unwrap();
        let target = dir.join("file.bin");

        let mut store = UploadStore::default();
        let (skipped, _) = store
            .start_sync(
                1,
                10,
                target.to_str().unwrap(),
                Some(5),
                ConflictPolicy::Fail,
                false,
            )
            .unwrap();
        assert!(!skipped);
        // Writing > max_bytes (5) must fail cleanly!
        assert!(store.write_chunk_sync(10, 0, b"123456").is_err());
        store.cancel_sync(10);

        // Valid upload succeeds and creates target.
        store
            .start_sync(
                1,
                11,
                target.to_str().unwrap(),
                Some(5),
                ConflictPolicy::Fail,
                false,
            )
            .unwrap();
        store.write_chunk_sync(11, 0, b"hello").unwrap();
        let res = store.finish_sync(11).unwrap();
        assert_eq!(res.bytes_written, 5);
        assert_eq!(std::fs::read(&target).unwrap(), b"hello");

        // Second upload with ConflictPolicy::Rename produces `file (1).bin`.
        let (_, renamed) = store
            .start_sync(
                1,
                12,
                target.to_str().unwrap(),
                Some(3),
                ConflictPolicy::Rename,
                false,
            )
            .unwrap();
        store.write_chunk_sync(12, 0, b"xyz").unwrap();
        let res2 = store.finish_sync(12).unwrap();
        assert_eq!(res2.final_path, renamed);
        assert_ne!(PathBuf::from(&res2.final_path), target);

        // ConflictPolicy::Skip on a NEW file actually commits the file and cleans up `.part`!
        let skip_new = dir.join("skip-new.bin");
        let (sk_new, _) = store
            .start_sync(
                1,
                13,
                skip_new.to_str().unwrap(),
                Some(4),
                ConflictPolicy::Skip,
                false,
            )
            .unwrap();
        assert!(!sk_new);
        store.write_chunk_sync(13, 0, b"abcd").unwrap();
        let res_skip_new = store.finish_sync(13).unwrap();
        assert!(!res_skip_new.skipped);
        assert_eq!(res_skip_new.bytes_written, 4);
        assert_eq!(std::fs::read(&skip_new).unwrap(), b"abcd");

        // ConflictPolicy::Skip raced by a concurrent creator returns skipped=true & unlinks `.part`!
        let skip_raced = dir.join("skip-raced.bin");
        let (sk_raced, _) = store
            .start_sync(
                1,
                14,
                skip_raced.to_str().unwrap(),
                Some(4),
                ConflictPolicy::Skip,
                false,
            )
            .unwrap();
        assert!(!sk_raced);
        store.write_chunk_sync(14, 0, b"new!").unwrap();
        std::fs::write(&skip_raced, b"winner").unwrap();
        let res_raced = store.finish_sync(14).unwrap();
        assert!(res_raced.skipped);
        assert_eq!(res_raced.bytes_written, 0);
        assert_eq!(std::fs::read(&skip_raced).unwrap(), b"winner");

        // Declared total_size == Some(0) enforces max_bytes == 0 (never widens to 16 GiB).
        let zero_target = dir.join("zero.bin");
        store
            .start_sync(
                1,
                15,
                zero_target.to_str().unwrap(),
                Some(0),
                ConflictPolicy::Fail,
                false,
            )
            .unwrap();
        assert!(store.write_chunk_sync(15, 0, b"x").is_err());
        store.cancel_sync(15);

        // Empty confined_root must be rejected with PermissionDenied.
        let empty_root_err =
            read_file_range_sync(target.to_str().unwrap(), 0, 16, Some("   ")).unwrap_err();
        assert!(matches!(empty_root_err, ProtoError::PermissionDenied(_)));

        // Verify no `.part` files leaked in `dir`.
        let leftover_parts: Vec<_> = std::fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_string_lossy().ends_with(".part"))
            .collect();
        assert!(
            leftover_parts.is_empty(),
            "leaked .part files: {leftover_parts:?}"
        );

        let _ = std::fs::remove_dir_all(&dir);
    }
}

use nyaterminal_proto::{
    ConflictPolicy, FileEntry, FileKind, ListDirResult, ProtoError, ReadFileResult, UploadResult,
};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use tokio::fs::{self, File, OpenOptions};
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt};

const MAX_READ_RANGE: u32 = 1024 * 1024; // 1 MiB per RPC call

pub fn expand_path(raw: &str) -> PathBuf {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed == "~" {
        return dirs::home_dir().unwrap_or_else(|| PathBuf::from("/"));
    }
    if let Some(rest) = trimmed.strip_prefix("~/") {
        if let Some(home) = dirs::home_dir() {
            return home.join(rest);
        }
    }
    PathBuf::from(trimmed)
}

pub async fn list_dir(raw_path: &str) -> Result<ListDirResult, ProtoError> {
    let requested = expand_path(raw_path);
    let (resolved, exists) = resolve_nearest_dir(&requested).await?;

    let mut read_dir = fs::read_dir(&resolved)
        .await
        .map_err(|e| ProtoError::Internal(format!("read_dir {}: {e}", resolved.display())))?;

    let mut entries = Vec::new();
    while let Some(entry) = read_dir
        .next_entry()
        .await
        .map_err(|e| ProtoError::Internal(e.to_string()))?
    {
        let path = entry.path();
        let name = entry.file_name().to_string_lossy().to_string();
        let meta = match fs::symlink_metadata(&path).await {
            Ok(m) => m,
            Err(_) => continue,
        };
        let ft = meta.file_type();
        let (kind, symlink_target) = if ft.is_symlink() {
            let target = fs::read_link(&path)
                .await
                .ok()
                .map(|p| p.to_string_lossy().to_string());
            let target_is_dir = fs::metadata(&path)
                .await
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

        entries.push(FileEntry {
            name,
            path: path.to_string_lossy().to_string(),
            kind,
            size: meta.len(),
            modified_unix,
            mode,
            symlink_target,
        });
    }

    entries.sort_by(|a, b| {
        let a_dir = matches!(a.kind, FileKind::Directory);
        let b_dir = matches!(b.kind, FileKind::Directory);
        b_dir
            .cmp(&a_dir)
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
    });

    Ok(ListDirResult {
        requested_path: requested.to_string_lossy().to_string(),
        resolved_path: resolved.to_string_lossy().to_string(),
        exists,
        entries,
    })
}

async fn resolve_nearest_dir(path: &Path) -> Result<(PathBuf, bool), ProtoError> {
    if let Ok(meta) = fs::metadata(path).await {
        if meta.is_dir() {
            return Ok((path.to_path_buf(), true));
        }
        if let Some(parent) = path.parent() {
            return Ok((parent.to_path_buf(), true));
        }
    }
    let mut cur = path.to_path_buf();
    while let Some(parent) = cur.parent() {
        if let Ok(meta) = fs::metadata(parent).await {
            if meta.is_dir() {
                return Ok((parent.to_path_buf(), false));
            }
        }
        cur = parent.to_path_buf();
    }
    Ok((PathBuf::from("/"), false))
}

pub async fn read_file_range(
    raw_path: &str,
    offset: u64,
    length: u32,
) -> Result<ReadFileResult, ProtoError> {
    let path = expand_path(raw_path);
    let mut file = File::open(&path)
        .await
        .map_err(|e| ProtoError::NotFound(format!("{}: {e}", path.display())))?;
    let meta = file
        .metadata()
        .await
        .map_err(|e| ProtoError::Internal(e.to_string()))?;
    let total_size = meta.len();
    let clamped_len = length.min(MAX_READ_RANGE) as usize;

    if offset >= total_size {
        return Ok(ReadFileResult {
            path: path.to_string_lossy().to_string(),
            offset,
            total_size,
            data: Vec::new(),
            eof: true,
        });
    }

    file.seek(std::io::SeekFrom::Start(offset))
        .await
        .map_err(|e| ProtoError::Internal(e.to_string()))?;

    let mut buf = vec![0u8; clamped_len];
    let n = file
        .read(&mut buf)
        .await
        .map_err(|e| ProtoError::Internal(e.to_string()))?;
    buf.truncate(n);
    let eof = offset + n as u64 >= total_size || n == 0;

    Ok(ReadFileResult {
        path: path.to_string_lossy().to_string(),
        offset,
        total_size,
        data: buf,
        eof,
    })
}

struct ActiveUpload {
    final_path: PathBuf,
    temp_path: Option<PathBuf>,
    file: Option<File>,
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
    pub async fn start(
        &mut self,
        transfer_id: u64,
        raw_path: &str,
        policy: ConflictPolicy,
    ) -> Result<(), ProtoError> {
        // Clean up any stale prior upload reusing the same transfer_id.
        self.cancel(transfer_id).await;

        let requested = expand_path(raw_path);
        let mut final_path = requested.clone();

        // Use symlink_metadata so dangling symlinks are detected properly too!
        if fs::symlink_metadata(&final_path).await.is_ok() {
            match policy {
                ConflictPolicy::Fail => {
                    return Err(ProtoError::AlreadyExists(
                        final_path.to_string_lossy().to_string(),
                    ));
                }
                ConflictPolicy::Skip => {
                    self.active.insert(
                        transfer_id,
                        ActiveUpload {
                            final_path,
                            temp_path: None,
                            file: None,
                            bytes_written: 0,
                            skipped: true,
                            failed: None,
                        },
                    );
                    return Ok(());
                }
                ConflictPolicy::Rename => {
                    final_path = find_unique_name(&final_path).await?;
                }
                ConflictPolicy::Overwrite => {}
            }
        }

        if let Some(parent) = final_path.parent() {
            fs::create_dir_all(parent)
                .await
                .map_err(|e| ProtoError::Internal(e.to_string()))?;
        }

        let temp_name = format!(
            ".{}.nyaterminal.part.{}",
            final_path
                .file_name()
                .map(|s| s.to_string_lossy().to_string())
                .unwrap_or_else(|| "upload".into()),
            transfer_id
        );
        let temp_path = final_path.with_file_name(temp_name);
        let file = OpenOptions::new()
            .create(true)
            .truncate(true)
            .write(true)
            .open(&temp_path)
            .await
            .map_err(|e| ProtoError::PermissionDenied(e.to_string()))?;

        self.active.insert(
            transfer_id,
            ActiveUpload {
                final_path,
                temp_path: Some(temp_path),
                file: Some(file),
                bytes_written: 0,
                skipped: false,
                failed: None,
            },
        );
        Ok(())
    }

    pub async fn write_chunk(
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
        if let Some(file) = up.file.as_mut() {
            if let Err(e) = file.write_all(data).await {
                let msg = e.to_string();
                up.failed = Some(msg.clone());
                return Err(ProtoError::Internal(msg));
            }
            up.bytes_written += data.len() as u64;
        }
        Ok(())
    }

    pub async fn finish(&mut self, transfer_id: u64) -> Result<UploadResult, ProtoError> {
        let Some(mut up) = self.active.remove(&transfer_id) else {
            return Err(ProtoError::NotFound(format!("upload {transfer_id}")));
        };
        if let Some(reason) = up.failed.take() {
            // Dropping `up` automatically deletes `.part`.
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
                .await
                .map_err(|e| ProtoError::Internal(e.to_string()))?;
        }
        if let Some(tmp) = up.temp_path.as_ref() {
            fs::rename(tmp, &up.final_path)
                .await
                .map_err(|e| ProtoError::Internal(e.to_string()))?;
            // Rename succeeded — clear temp_path so Drop won't touch the final file.
            up.temp_path = None;
        }
        Ok(UploadResult {
            final_path: up.final_path.to_string_lossy().to_string(),
            bytes_written: up.bytes_written,
            skipped: false,
        })
    }

    pub async fn cancel(&mut self, transfer_id: u64) {
        if let Some(mut up) = self.active.remove(&transfer_id) {
            drop(up.file.take());
            if let Some(tmp) = up.temp_path.take() {
                let _ = fs::remove_file(tmp).await;
            }
        }
    }
}

async fn find_unique_name(path: &Path) -> Result<PathBuf, ProtoError> {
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
        if fs::symlink_metadata(&candidate).await.is_err() {
            return Ok(candidate);
        }
    }
    Err(ProtoError::AlreadyExists(format!(
        "exhausted unique name candidates for {}",
        path.display()
    )))
}

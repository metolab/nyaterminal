//! Zero-downtime hot upgrade handoff (`execv` in-place preserving live PTY master FDs & child PIDs).

use anyhow::{anyhow, Result};
use nyaterminal_proto::{AgentInfo, NodeId, WindowId};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::ffi::CString;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::path::Path;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HandoffWindow {
    pub window_id: WindowId,
    pub pty_fd: RawFd,
    pub child_pid: Option<u32>,
    pub cols: u16,
    pub rows: u16,
    pub epoch: u64,
    pub seq: u64,
    pub resize_gen: u64,
    pub title: String,
    pub cwd: Option<String>,
    pub foreground_process: Option<String>,
    pub active_controller: Option<NodeId>,
    pub agent: AgentInfo,
    pub created_at: i64,
    pub last_activity_at: i64,
    pub labels: BTreeMap<String, String>,
    /// Authoritative VT snapshot reconstructing full screen + scrollback + DEC/OSC modes.
    pub snapshot_vt: Vec<u8>,
    /// Raw ring buffer tail so reconnecting clients can still fast-resume.
    pub ring_start_seq: u64,
    pub ring_bytes: Vec<u8>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UpgradeHandoffState {
    pub generation: u64,
    pub listen_addr: String,
    pub socket_path: String,
    pub relay_url: Option<String>,
    pub insecure_skip_tls_verify: bool,
    pub windows: Vec<HandoffWindow>,
}

impl UpgradeHandoffState {
    pub fn write_to_file(&self, path: &Path) -> Result<()> {
        if let Some(p) = path.parent() {
            std::fs::create_dir_all(p)?;
        }
        let bytes = postcard::to_allocvec(self)?;
        #[cfg(unix)]
        {
            use std::io::Write;
            use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
            let mut f = std::fs::OpenOptions::new()
                .create(true)
                .truncate(true)
                .write(true)
                .mode(0o600)
                .open(path)?;
            f.write_all(&bytes)?;
            let _ = f.set_permissions(std::fs::Permissions::from_mode(0o600));
        }
        #[cfg(not(unix))]
        {
            std::fs::write(path, bytes)?;
        }
        Ok(())
    }

    pub fn load_and_remove(path: &Path) -> Result<Self> {
        let bytes = std::fs::read(path)?;
        let _ = std::fs::remove_file(path);
        let state: Self = postcard::from_bytes(&bytes)?;
        Ok(state)
    }
}

/// Atomically duplicates `raw_fd` with `FD_CLOEXEC` (`F_DUPFD_CLOEXEC`) and `O_NONBLOCK` set
/// so concurrent `fork()`/`exec()` calls can never inherit another window's PTY master FD.
pub fn dup_cloexec_nonblock(raw_fd: RawFd) -> Result<OwnedFd> {
    let duped = unsafe { libc::fcntl(raw_fd, libc::F_DUPFD_CLOEXEC, 0) };
    if duped < 0 {
        return Err(anyhow!(
            "fcntl(F_DUPFD_CLOEXEC, {raw_fd}) failed: {}",
            std::io::Error::last_os_error()
        ));
    }
    let owned = unsafe { OwnedFd::from_raw_fd(duped) };
    set_nonblock(owned.as_raw_fd(), true)?;
    Ok(owned)
}

/// Validates that `binary_path` exists, is a regular file, and is executable before freezing PTYs.
pub fn validate_exec_binary(binary_path: &Path) -> Result<()> {
    let meta = std::fs::metadata(binary_path)
        .map_err(|e| anyhow!("upgrade target '{}' unavailable: {e}", binary_path.display()))?;
    if !meta.is_file() {
        return Err(anyhow!(
            "upgrade target '{}' is not a regular file",
            binary_path.display()
        ));
    }
    let c_path = CString::new(binary_path.to_string_lossy().as_bytes())?;
    if unsafe { libc::access(c_path.as_ptr(), libc::X_OK) } != 0 {
        return Err(anyhow!(
            "upgrade target '{}' is not executable: {}",
            binary_path.display(),
            std::io::Error::last_os_error()
        ));
    }
    Ok(())
}

/// Acquires an exclusive non-blocking flock next to `socket_path` so duplicate daemon invocations
/// never unlink a live daemon's Unix socket. Released automatically when the returned File drops
/// (and across `execv` via `FD_CLOEXEC`).
pub fn acquire_socket_lock(socket_path: &Path) -> Result<std::fs::File> {
    if let Some(parent) = socket_path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let lock_path = socket_path.with_extension("lock");
    let file = std::fs::OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .open(&lock_path)?;
    let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    if rc != 0 {
        return Err(anyhow!(
            "another nyaterminald already holds socket lock '{}'",
            lock_path.display()
        ));
    }
    Ok(file)
}

/// Reaps any terminated child processes without blocking to prevent `<defunct>` zombie leaks.
pub fn reap_any_zombies() {
    loop {
        let mut status: libc::c_int = 0;
        let res = unsafe { libc::waitpid(-1, &mut status, libc::WNOHANG) };
        if res <= 0 {
            break;
        }
    }
}

/// Adopts an inherited FD across `execv`, restoring `FD_CLOEXEC` and `O_NONBLOCK`.
pub fn adopt_inherited_pty_fd(raw_fd: RawFd) -> Result<OwnedFd> {
    let flags = unsafe { libc::fcntl(raw_fd, libc::F_GETFD) };
    if flags < 0 {
        return Err(anyhow!(
            "inherited PTY fd {raw_fd} is invalid: {}",
            std::io::Error::last_os_error()
        ));
    }
    let owned = unsafe { OwnedFd::from_raw_fd(raw_fd) };
    set_cloexec(owned.as_raw_fd(), true)?;
    set_nonblock(owned.as_raw_fd(), true)?;
    Ok(owned)
}

/// Duplicates `raw_fd` with `FD_CLOEXEC` CLEARED so it survives `execv` without SIGHUP.
/// The returned raw FD is intentionally NOT wrapped in `OwnedFd` because it must stay open until `execv`.
pub fn dup_for_exec_handoff(raw_fd: RawFd) -> Result<RawFd> {
    let handoff = unsafe { libc::dup(raw_fd) };
    if handoff < 0 {
        return Err(anyhow!(
            "dup for exec handoff failed: {}",
            std::io::Error::last_os_error()
        ));
    }
    set_cloexec(handoff, false)?;
    Ok(handoff)
}

pub fn set_cloexec(fd: RawFd, enable: bool) -> Result<()> {
    let val = if enable { libc::FD_CLOEXEC } else { 0 };
    if unsafe { libc::fcntl(fd, libc::F_SETFD, val) } < 0 {
        return Err(anyhow!(
            "fcntl(F_SETFD) failed: {}",
            std::io::Error::last_os_error()
        ));
    }
    Ok(())
}

pub fn set_nonblock(fd: RawFd, enable: bool) -> Result<()> {
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    if flags < 0 {
        return Err(anyhow!(
            "fcntl(F_GETFL) failed: {}",
            std::io::Error::last_os_error()
        ));
    }
    let new_flags = if enable {
        flags | libc::O_NONBLOCK
    } else {
        flags & !libc::O_NONBLOCK
    };
    if unsafe { libc::fcntl(fd, libc::F_SETFL, new_flags) } < 0 {
        return Err(anyhow!(
            "fcntl(F_SETFL) failed: {}",
            std::io::Error::last_os_error()
        ));
    }
    Ok(())
}

pub fn resize_pty_fd(fd: RawFd, cols: u16, rows: u16) -> std::io::Result<()> {
    let ws = libc::winsize {
        ws_row: rows,
        ws_col: cols,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    if unsafe { libc::ioctl(fd, libc::TIOCSWINSZ, &ws) } < 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

/// Non-blocking write loop onto a PTY master FD.
pub fn write_pty_fd(fd: RawFd, data: &[u8]) -> std::io::Result<()> {
    let mut written = 0usize;
    let mut retries = 0u32;
    while written < data.len() {
        let n = unsafe {
            libc::write(
                fd,
                data[written..].as_ptr() as *const libc::c_void,
                data.len() - written,
            )
        };
        if n > 0 {
            written += n as usize;
            retries = 0;
        } else {
            let err = std::io::Error::last_os_error();
            if err.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            if err.kind() == std::io::ErrorKind::WouldBlock && retries < 200 {
                retries += 1;
                std::thread::sleep(std::time::Duration::from_millis(2));
                continue;
            }
            return Err(err);
        }
    }
    Ok(())
}

/// Non-blocking child exit check (`waitpid(pid, WNOHANG)`). Works seamlessly even after `execv`!
pub fn try_reap_child(pid: u32) -> Option<i32> {
    let mut status: libc::c_int = 0;
    let res = unsafe { libc::waitpid(pid as libc::pid_t, &mut status, libc::WNOHANG) };
    if res == pid as libc::pid_t {
        if libc::WIFEXITED(status) {
            return Some(libc::WEXITSTATUS(status));
        }
        if libc::WIFSIGNALED(status) {
            return Some(128 + libc::WTERMSIG(status));
        }
        return Some(0);
    }
    None
}

/// Replaces the current process image with `binary_path` passing `args` (`args[0]` is argv[0]).
/// Never returns on success.
pub fn exec_replace(binary_path: &Path, args: &[String]) -> Result<()> {
    let c_path = CString::new(binary_path.to_string_lossy().as_bytes())?;
    let c_args: Vec<CString> = args
        .iter()
        .map(|s| CString::new(s.as_bytes()))
        .collect::<std::result::Result<_, _>>()?;
    let mut ptrs: Vec<*const libc::c_char> = c_args.iter().map(|s| s.as_ptr()).collect();
    ptrs.push(std::ptr::null());

    unsafe {
        libc::execv(c_path.as_ptr(), ptrs.as_ptr());
    }
    Err(anyhow!(
        "execv({}) failed: {}",
        binary_path.display(),
        std::io::Error::last_os_error()
    ))
}

use crate::agent::detect_git_branch;
use crate::terminal::clamp_terminal_size;
use crate::upgrade::dup_cloexec_nonblock;
use nyaterminal_proto::{
    ENV_LOCAL_SOCK, ENV_WINDOW_ID, LABEL_GIT_BRANCH, ProtoError, is_runtime_label,
};
use portable_pty::{CommandBuilder, PtySize, native_pty_system};
use std::collections::BTreeMap;
use std::os::fd::OwnedFd;
use std::path::{Path, PathBuf};

/// Internal daemon, systemd service, and parent multiplexer variables that must never leak
/// into newly spawned interactive PTY sessions.
const STRIP_PTY_ENV_VARS: &[&str] = &[
    "NYATERMINAL_JOIN_TOKEN",
    "NYATERMINAL_ROLLBACK_BINARY",
    "NYATERMINAL_ROLLBACK_RESTORE_DEST",
    "NYATERMINAL_NO_TRAMPOLINE",
    "NYATERMINAL_ROLLED_BACK_FROM",
    "NYATERMINAL_ROLLED_BACK_REASON",
    "INVOCATION_ID",
    "JOURNAL_STREAM",
    "SYSTEMD_EXEC_PID",
    "NOTIFY_SOCKET",
    "WATCHDOG_PID",
    "WATCHDOG_USEC",
    "LISTEN_PID",
    "LISTEN_FDS",
    "LISTEN_FDNAMES",
    "MEMORY_PRESSURE_WATCH",
    "MEMORY_PRESSURE_WRITE",
    "SHLVL",
    "OLDPWD",
    "TMUX",
    "TMUX_PANE",
    "STY",
];

const DEFAULT_FALLBACK_PATH: &str = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct UserPasswdInfo {
    pub username: Option<String>,
    pub home_dir: Option<String>,
    pub shell: Option<String>,
}

pub(crate) struct SpawnedPtyWindow {
    pub owned_fd: OwnedFd,
    pub child_pid: Option<u32>,
    pub cols: u16,
    pub rows: u16,
    pub cwd_str: Option<String>,
    pub initial_title: String,
    pub labels: BTreeMap<String, String>,
}

/// Runs all synchronous PTY open / `getpwuid_r` / `fs::metadata` / `spawn` / `.git/HEAD` I/O
/// inside a blocking worker thread so `create_window` never stalls Tokio async workers.
#[allow(clippy::too_many_arguments)]
pub(crate) fn spawn_pty_window_sync(
    window_id_str: String,
    cols: u16,
    rows: u16,
    cwd: Option<String>,
    command: Option<Vec<String>>,
    mut labels: BTreeMap<String, String>,
    local_sock_path: PathBuf,
    browser_helper: Option<PathBuf>,
) -> Result<SpawnedPtyWindow, ProtoError> {
    let (cols, rows) = clamp_terminal_size(cols, rows);
    let pty_system = native_pty_system();
    let pair = pty_system
        .openpty(PtySize {
            rows,
            cols,
            pixel_width: 0,
            pixel_height: 0,
        })
        .map_err(|e| ProtoError::Internal(format!("openpty failed: {e}")))?;

    let raw_master_fd = pair
        .master
        .as_raw_fd()
        .ok_or_else(|| ProtoError::Internal("pty master missing raw fd".into()))?;
    enable_pty_utf8(raw_master_fd);

    let passwd = lookup_current_passwd();
    let default_shell = resolve_default_shell(&passwd);

    let mut cmd = if let Some(args) = command.filter(|a| !a.is_empty()) {
        let mut c = CommandBuilder::new(&args[0]);
        for arg in &args[1..] {
            c.arg(arg);
        }
        c
    } else {
        let mut c = CommandBuilder::new(&default_shell);
        apply_login_shell_arg(&mut c, &default_shell);
        c
    };

    let fallback_home = resolve_home_dir(&passwd);
    let resolved_cwd = cwd
        .as_deref()
        .map(crate::files::expand_path)
        .filter(|p| p.is_dir())
        .or_else(|| fallback_home.clone().filter(|p| p.is_dir()))
        .or_else(|| Some(PathBuf::from("/")));
    if let Some(dir) = &resolved_cwd {
        cmd.cwd(dir);
    }

    configure_pty_env(
        &mut cmd,
        &default_shell,
        &passwd,
        resolved_cwd.as_deref(),
        &window_id_str,
        local_sock_path.to_string_lossy().as_ref(),
        browser_helper.as_deref(),
    );

    let child = pair
        .slave
        .spawn_command(cmd)
        .map_err(|e| ProtoError::Internal(format!("spawn shell failed: {e}")))?;
    let child_pid = child.process_id();
    drop(pair.slave);

    let owned_fd = match dup_cloexec_nonblock(raw_master_fd) {
        Ok(fd) => fd,
        Err(e) => {
            if let Some(pid) = child_pid {
                if pid > 1 {
                    unsafe {
                        libc::kill(-(pid as libc::pid_t), libc::SIGHUP);
                    }
                }
                crate::upgrade::register_orphan_pid(pid);
            }
            return Err(ProtoError::Internal(format!("dup pty master failed: {e}")));
        }
    };
    drop(pair.master);
    drop(child);

    labels.retain(|k, _| !is_runtime_label(k));
    let cwd_str = resolved_cwd
        .as_ref()
        .map(|p| p.to_string_lossy().to_string());
    if let Some(ref c) = cwd_str
        && let Some(branch) = detect_git_branch(c)
    {
        labels.insert(LABEL_GIT_BRANCH.to_string(), branch);
    }
    let initial_title = resolved_cwd
        .as_ref()
        .and_then(|p| p.file_name())
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "Terminal".into());

    Ok(SpawnedPtyWindow {
        owned_fd,
        child_pid,
        cols,
        rows,
        cwd_str,
        initial_title,
        labels,
    })
}

/// Thread-safe effective-UID passwd lookup (`getpwuid_r` with `ERANGE` retry).
#[cfg(unix)]
pub(crate) fn lookup_current_passwd() -> UserPasswdInfo {
    use std::ffi::CStr;

    let uid = unsafe { libc::geteuid() };
    let mut buf_len = match unsafe { libc::sysconf(libc::_SC_GETPW_R_SIZE_MAX) } {
        n if n > 0 => (n as usize).clamp(1024, 65_536),
        _ => 4096,
    };

    for _ in 0..5 {
        let mut buf = vec![0u8; buf_len];
        let mut pwd: libc::passwd = unsafe { std::mem::zeroed() };
        let mut result: *mut libc::passwd = std::ptr::null_mut();
        let rc = unsafe {
            libc::getpwuid_r(
                uid,
                &mut pwd,
                buf.as_mut_ptr().cast::<libc::c_char>(),
                buf.len(),
                &mut result,
            )
        };
        if rc == libc::ERANGE {
            buf_len = buf_len.saturating_mul(2).min(1024 * 1024);
            continue;
        }
        if rc != 0 || result.is_null() {
            return UserPasswdInfo::default();
        }
        let cstr_opt = |ptr: *const libc::c_char| -> Option<String> {
            if ptr.is_null() {
                return None;
            }
            unsafe { CStr::from_ptr(ptr) }
                .to_str()
                .ok()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
        };
        return UserPasswdInfo {
            username: cstr_opt(pwd.pw_name),
            home_dir: cstr_opt(pwd.pw_dir),
            shell: cstr_opt(pwd.pw_shell),
        };
    }

    UserPasswdInfo::default()
}

#[cfg(not(unix))]
pub(crate) fn lookup_current_passwd() -> UserPasswdInfo {
    UserPasswdInfo::default()
}

fn nonempty_env_var(key: &str) -> Option<String> {
    std::env::var(key)
        .ok()
        .map(|v| v.trim().to_string())
        .filter(|v| !v.is_empty())
}

fn nonempty_cmd_env(cmd: &CommandBuilder, key: &str) -> Option<String> {
    cmd.get_env(key)
        .and_then(|v| v.to_str())
        .map(str::trim)
        .filter(|v| !v.is_empty())
        .map(str::to_string)
}

fn resolve_home_dir(passwd: &UserPasswdInfo) -> Option<PathBuf> {
    nonempty_env_var("HOME")
        .map(PathBuf::from)
        .or_else(|| passwd.home_dir.as_deref().map(PathBuf::from))
        .or_else(dirs::home_dir)
}

fn is_nologin_shell(path: &str) -> bool {
    let Some(bin) = Path::new(path).file_name().and_then(|s| s.to_str()) else {
        return true;
    };
    matches!(
        bin.to_ascii_lowercase().as_str(),
        "nologin" | "false" | "true"
    )
}

fn is_minimal_posix_sh(path: &str) -> bool {
    Path::new(path)
        .file_name()
        .and_then(|s| s.to_str())
        .map(|s| s == "sh")
        .unwrap_or(false)
}

fn is_executable_file(path: &str) -> bool {
    let p = Path::new(path);
    if !p.is_absolute() {
        return false;
    }
    let Ok(meta) = std::fs::metadata(p) else {
        return false;
    };
    if !meta.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

fn is_usable_shell_with<F>(path: &str, is_exec: &F) -> bool
where
    F: Fn(&str) -> bool,
{
    let trimmed = path.trim();
    !trimmed.is_empty() && !is_nologin_shell(trimmed) && is_exec(trimmed)
}

fn resolve_default_shell_with<F>(
    env_shell: Option<&str>,
    pw_shell: Option<&str>,
    fallbacks: &[&str],
    is_exec: F,
) -> String
where
    F: Fn(&str) -> bool,
{
    let env_clean = env_shell.map(str::trim).filter(|s| !s.is_empty());
    let pw_clean = pw_shell.map(str::trim).filter(|s| !s.is_empty());

    if let Some(sh) = env_clean
        && !is_minimal_posix_sh(sh)
        && is_usable_shell_with(sh, &is_exec)
    {
        return sh.to_string();
    }
    if let Some(sh) = pw_clean
        && is_usable_shell_with(sh, &is_exec)
    {
        return sh.to_string();
    }
    if let Some(sh) = env_clean
        && is_usable_shell_with(sh, &is_exec)
    {
        return sh.to_string();
    }
    for &cand in fallbacks {
        if is_usable_shell_with(cand, &is_exec) {
            return cand.to_string();
        }
    }
    "/bin/sh".to_string()
}

fn resolve_default_shell(passwd: &UserPasswdInfo) -> String {
    let env_shell = nonempty_env_var("SHELL");
    #[cfg(target_os = "macos")]
    let fallbacks = &["/bin/zsh", "/bin/bash", "/bin/sh"];
    #[cfg(not(target_os = "macos"))]
    let fallbacks = &[
        "/bin/bash",
        "/usr/bin/bash",
        "/bin/zsh",
        "/usr/bin/zsh",
        "/bin/sh",
    ];

    resolve_default_shell_with(
        env_shell.as_deref(),
        passwd.shell.as_deref(),
        fallbacks,
        is_executable_file,
    )
}

fn apply_login_shell_arg(cmd: &mut CommandBuilder, shell: &str) {
    let bin = Path::new(shell)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or(shell)
        .to_ascii_lowercase();
    match bin.as_str() {
        "elvish" => {}
        "pwsh" => cmd.arg("-Login"),
        _ => cmd.arg("-l"),
    }
}

/// Creates or refreshes an executable single-path POSIX `$BROWSER` wrapper (`<config_dir>/nya-browser`)
/// using exclusive `create_new` + `O_NOFOLLOW` + random ULID + atomic rename.
pub fn ensure_browser_helper(config_dir: &Path, exe_path: &Path) -> Option<PathBuf> {
    let helper_path = config_dir.join("nya-browser");
    let helper_str = helper_path.to_str()?;
    if helper_str.is_empty()
        || helper_str.contains(':')
        || helper_str.chars().any(char::is_whitespace)
    {
        return None;
    }
    let exe_str = exe_path.to_str()?;
    if exe_str.is_empty() || exe_str.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return None;
    }

    if std::fs::create_dir_all(config_dir).is_err() {
        return None;
    }
    let escaped_exe = exe_str.replace('\'', "'\\''");
    let script = format!("#!/bin/sh\nexec '{escaped_exe}' open \"$@\"\n");

    let tmp_path = config_dir.join(format!(".nya-browser.tmp.{}", ulid::Ulid::new()));
    let write_res: std::io::Result<()> = (|| {
        use std::io::Write;
        let mut opts = std::fs::OpenOptions::new();
        opts.create_new(true).write(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o755).custom_flags(libc::O_NOFOLLOW);
        }
        let mut f = opts.open(&tmp_path)?;
        f.write_all(script.as_bytes())?;
        f.sync_all()?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            f.set_permissions(std::fs::Permissions::from_mode(0o755))?;
        }
        Ok(())
    })();

    if write_res.is_err() || std::fs::rename(&tmp_path, &helper_path).is_err() {
        let _ = std::fs::remove_file(&tmp_path);
        return None;
    }
    Some(helper_path)
}

fn configure_pty_env(
    cmd: &mut CommandBuilder,
    resolved_shell: &str,
    passwd: &UserPasswdInfo,
    resolved_cwd: Option<&Path>,
    window_id: &str,
    local_sock_path: &str,
    browser_helper: Option<&Path>,
) {
    for &var in STRIP_PTY_ENV_VARS {
        cmd.env_remove(var);
    }

    cmd.env("SHELL", resolved_shell);

    if nonempty_cmd_env(cmd, "HOME").is_none()
        && let Some(home) = passwd
            .home_dir
            .as_deref()
            .map(PathBuf::from)
            .or_else(dirs::home_dir)
    {
        cmd.env("HOME", home);
    }

    let eff_user = nonempty_cmd_env(cmd, "USER").or_else(|| passwd.username.clone());
    if nonempty_cmd_env(cmd, "USER").is_none()
        && let Some(ref user) = eff_user
    {
        cmd.env("USER", user);
    }
    if nonempty_cmd_env(cmd, "LOGNAME").is_none()
        && let Some(ref user) = eff_user
    {
        cmd.env("LOGNAME", user);
    }

    if nonempty_cmd_env(cmd, "PATH").is_none() {
        cmd.env("PATH", DEFAULT_FALLBACK_PATH);
    }

    let has_locale = nonempty_cmd_env(cmd, "LANG").is_some()
        || nonempty_cmd_env(cmd, "LC_ALL").is_some()
        || nonempty_cmd_env(cmd, "LC_CTYPE").is_some();
    if !has_locale {
        #[cfg(target_os = "macos")]
        {
            cmd.env("LC_CTYPE", "UTF-8");
        }
        #[cfg(target_os = "linux")]
        {
            if Path::new("/usr/lib/locale/C.utf8").exists()
                || Path::new("/usr/lib/locale/C.UTF-8").exists()
                || Path::new("/etc/alpine-release").exists()
            {
                cmd.env("LANG", "C.UTF-8");
            }
        }
    }

    if let Some(dir) = resolved_cwd {
        cmd.env("PWD", dir);
    } else {
        cmd.env_remove("PWD");
    }

    cmd.env("TERM", "xterm-256color");
    cmd.env("COLORTERM", "truecolor");
    cmd.env(ENV_WINDOW_ID, window_id);
    cmd.env(ENV_LOCAL_SOCK, local_sock_path);
    if let Some(helper) = browser_helper
        && nonempty_cmd_env(cmd, "BROWSER").is_none()
    {
        cmd.env("BROWSER", helper);
    }
}

#[cfg(any(target_os = "linux", target_os = "macos"))]
fn enable_pty_utf8(fd: std::os::fd::RawFd) {
    let mut termios: libc::termios = unsafe { std::mem::zeroed() };
    if unsafe { libc::tcgetattr(fd, &mut termios) } == 0 {
        termios.c_iflag |= libc::IUTF8;
        let _ = unsafe { libc::tcsetattr(fd, libc::TCSANOW, &termios) };
    }
}

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn enable_pty_utf8(_fd: std::os::fd::RawFd) {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_shell_prefers_passwd_when_env_missing_empty_or_minimal_sh() {
        let exec_all = |p: &str| {
            matches!(
                p,
                "/bin/bash" | "/bin/zsh" | "/bin/sh" | "/usr/bin/fish" | "/usr/sbin/nologin"
            )
        };
        let fallbacks = &["/bin/bash", "/bin/sh"];

        assert_eq!(
            resolve_default_shell_with(None, Some("/bin/bash"), fallbacks, exec_all),
            "/bin/bash"
        );
        assert_eq!(
            resolve_default_shell_with(Some("   "), Some("/bin/zsh"), fallbacks, exec_all),
            "/bin/zsh"
        );
        assert_eq!(
            resolve_default_shell_with(Some("/bin/sh"), Some("/bin/bash"), fallbacks, exec_all),
            "/bin/bash"
        );
        assert_eq!(
            resolve_default_shell_with(
                Some("/usr/bin/fish"),
                Some("/bin/bash"),
                fallbacks,
                exec_all
            ),
            "/usr/bin/fish"
        );
        assert_eq!(
            resolve_default_shell_with(None, Some("/usr/sbin/nologin"), fallbacks, exec_all),
            "/bin/bash"
        );
    }

    #[test]
    fn ensure_browser_helper_creates_executable_script_and_rejects_unsafe_paths() {
        let base = std::env::temp_dir().join(format!("nt-browser-helper-{}", ulid::Ulid::new()));
        let _ = std::fs::remove_dir_all(&base);

        assert!(
            ensure_browser_helper(
                &base.join("dir with space"),
                Path::new("/usr/bin/nyaterminald")
            )
            .is_none()
        );
        assert!(
            ensure_browser_helper(&base.join("dir:colon"), Path::new("/usr/bin/nyaterminald"))
                .is_none()
        );

        let cfg = base.join("cfg");
        let helper = ensure_browser_helper(&cfg, Path::new("/opt/it's/nyaterminald"))
            .expect("helper script should be created");
        assert_eq!(helper, cfg.join("nya-browser"));
        let body = std::fs::read_to_string(&helper).unwrap();
        assert_eq!(
            body,
            "#!/bin/sh\nexec '/opt/it'\\''s/nyaterminald' open \"$@\"\n"
        );
        let _ = std::fs::remove_dir_all(&base);
    }
}

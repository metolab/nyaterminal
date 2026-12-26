#![allow(dead_code)]

use nyaterminal_core::{FleetEngine, PeerClient, TerminalStreamEvent};
use nyaterminal_crypto::NodeIdentity;
use nyaterminal_proto::{Capabilities, NodeId, NodeInfo, Platform, UpdateSource};
use nyaterminal_relay::{RelayConfig, RelayDb};
use nyaterminald::DaemonOptions;
use std::collections::BTreeMap;
use std::future::Future;
use std::num::NonZeroU16;
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::sync::OnceLock;
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::task::JoinHandle;

/// RAII temporary directory with short `/tmp/nt-...` path so macOS Unix domain socket
/// `SUN_LEN` (104 bytes) is never exceeded.
pub struct TempDirGuard(PathBuf);

impl TempDirGuard {
    pub fn new(prefix: &str) -> Self {
        let p = PathBuf::from(format!("/tmp/nt-{}-{:08x}", prefix, rand::random::<u32>()));
        std::fs::create_dir_all(&p).unwrap();
        Self(p)
    }

    pub fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// RAII guard that ensures spawned child processes are always killed and reaped on drop.
pub struct KillOnDrop(pub Child);

impl Drop for KillOnDrop {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[cfg(unix)]
struct FlockGuard(std::fs::File);

#[cfg(unix)]
impl FlockGuard {
    fn lock_exclusive(path: &Path) -> Self {
        use std::os::unix::io::AsRawFd;
        let file = std::fs::OpenOptions::new()
            .create(true)
            .read(true)
            .write(true)
            .truncate(false)
            .open(path)
            .unwrap_or_else(|e| panic!("failed opening lock file '{}': {e}", path.display()));
        loop {
            let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) };
            if rc == 0 {
                return Self(file);
            }
            let err = std::io::Error::last_os_error();
            if err.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            panic!("flock(LOCK_EX) failed on '{}': {err}", path.display());
        }
    }
}

#[cfg(unix)]
impl Drop for FlockGuard {
    fn drop(&mut self) {
        use std::os::unix::io::AsRawFd;
        unsafe {
            libc::flock(self.0.as_raw_fd(), libc::LOCK_UN);
        }
    }
}

/// Discovers the active Cargo profile output directory (`target[/<triple>]/<profile>`)
/// from `std::env::current_exe()` and ensures workspace binaries (`nyaterminald`,
/// `nyaterminal-relay`, `nyaterminal-cli`) exist and are up-to-date once per `cargo test` run.
pub fn workspace_bin(name: &str) -> PathBuf {
    static BIN_DIR: OnceLock<PathBuf> = OnceLock::new();
    let dir = BIN_DIR.get_or_init(ensure_workspace_binaries);
    let path = dir.join(name);
    assert!(
        path.is_file(),
        "expected compiled workspace binary at '{}'",
        path.display()
    );
    path
}

fn is_cargo_target_root(dir: &Path) -> bool {
    dir.join(".rustc_info.json").is_file() || dir.join("CACHEDIR.TAG").is_file()
}

/// Resolves `<target-dir>[/<triple>]/<profile>` from a compiled test executable path across both
/// classic Cargo layouts (`.../<profile>/deps/<bin>`) and Cargo >= 1.100 `build-dir` layouts
/// (`.../<profile>/build/<pkg>/<hash>/out/<bin>`).
pub fn resolve_profile_dir(exe_path: &Path) -> Option<PathBuf> {
    let exe_dir = exe_path.parent()?;
    match exe_dir.file_name().and_then(|s| s.to_str()) {
        Some("deps") => exe_dir.parent().map(Path::to_path_buf),
        Some("out") => {
            if let Some(build_dir) = exe_dir
                .parent()
                .and_then(Path::parent)
                .and_then(Path::parent)
                && build_dir.file_name().and_then(|s| s.to_str()) == Some("build")
            {
                return build_dir.parent().map(Path::to_path_buf);
            }
            Some(exe_dir.to_path_buf())
        }
        _ => Some(exe_dir.to_path_buf()),
    }
}

fn ensure_workspace_binaries() -> PathBuf {
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let workspace_root = manifest_dir
        .parent()
        .and_then(Path::parent)
        .expect("workspace root")
        .to_path_buf();

    let current_exe = std::env::current_exe().ok();
    let profile_dir = current_exe
        .as_deref()
        .and_then(resolve_profile_dir)
        .unwrap_or_else(|| workspace_root.join("target/debug"));

    let profile_name = profile_dir
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("debug")
        .to_string();

    // Distinguish `<target-dir>/<profile>` from `<target-dir>/<triple>/<profile>`.
    let parent_dir = profile_dir
        .parent()
        .map(Path::to_path_buf)
        .unwrap_or_else(|| workspace_root.join("target"));
    let (target_dir, target_triple) = if !is_cargo_target_root(&parent_dir)
        && parent_dir.parent().is_some_and(is_cargo_target_root)
    {
        let triple = parent_dir
            .file_name()
            .and_then(|s| s.to_str())
            .map(str::to_string);
        (parent_dir.parent().unwrap().to_path_buf(), triple)
    } else {
        (parent_dir, None)
    };

    let needed = ["nyaterminald", "nyaterminal-relay", "nyaterminal-cli"];
    std::fs::create_dir_all(&profile_dir).expect("create profile dir");

    #[cfg(unix)]
    let _flock = FlockGuard::lock_exclusive(&profile_dir.join(".e2e-bins.lock"));

    let skip_build = std::env::var("NYATERMINAL_E2E_SKIP_BUILD")
        .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
        .unwrap_or(false);

    // Key the stamp by parent Cargo PID + triple + profile so the FIRST integration test binary
    // in every `cargo test` run always triggers Cargo's exact incremental check (catching edits to
    // `nyaterminal-cli` or `*/src/main.rs`), while sibling test binaries in the same run skip.
    let run_key = {
        #[cfg(unix)]
        let ppid = unsafe { libc::getppid() };
        #[cfg(not(unix))]
        let ppid = 0i32;
        format!(
            "ppid={ppid};profile={profile_name};triple={}",
            target_triple.as_deref().unwrap_or("host")
        )
    };
    let stamp_path = profile_dir.join(".e2e-bins.stamp");
    let all_present = needed.iter().all(|b| profile_dir.join(b).is_file());
    let already_built_this_run = all_present
        && std::fs::read_to_string(&stamp_path)
            .ok()
            .is_some_and(|s| s.trim() == run_key);

    if !skip_build && !already_built_this_run {
        let cargo = std::env::var("CARGO").unwrap_or_else(|_| "cargo".to_string());
        let mut cmd = Command::new(cargo);
        cmd.current_dir(&workspace_root)
            .args([
                "build",
                "-p",
                "nyaterminald",
                "-p",
                "nyaterminal-relay",
                "-p",
                "nyaterminal-cli",
                "--bins",
            ])
            .arg("--target-dir")
            .arg(&target_dir);
        if let Some(ref triple) = target_triple {
            cmd.arg("--target").arg(triple);
        }
        match profile_name.as_str() {
            "debug" => {}
            "release" => {
                cmd.arg("--release");
            }
            other => {
                cmd.arg("--profile").arg(other);
            }
        }
        let status = cmd
            .status()
            .expect("failed to execute cargo build for e2e binaries");
        assert!(
            status.success(),
            "cargo build for e2e workspace binaries failed with status {status}"
        );
        let _ = std::fs::write(&stamp_path, format!("{run_key}\n"));
    }

    profile_dir
}

pub fn default_relay_config(
    enable_tls: bool,
    default_update_source: Option<UpdateSource>,
    trusted_release_pubkeys: Vec<String>,
) -> RelayConfig {
    let disable_manifest_prefetch = default_update_source.is_none();
    RelayConfig {
        bind_addr: "127.0.0.1:0".parse().unwrap(),
        public_url: None,
        rp_id: Some("localhost".into()),
        enable_tls,
        tls_cert_pem: None,
        tls_key_pem: None,
        default_update_source,
        trusted_proxies: vec![],
        allow_uv_preferred: false,
        metrics_bind: None,
        trusted_release_pubkeys,
        disable_manifest_prefetch,
    }
}

pub fn default_daemon_options(
    identity: NodeIdentity,
    config_dir: PathBuf,
    socket_path: PathBuf,
    relay_url: Option<String>,
    insecure_skip_tls_verify: bool,
) -> DaemonOptions {
    DaemonOptions {
        identity,
        config_dir,
        listen_addr: "127.0.0.1:0".parse().unwrap(),
        socket_path,
        relay_url,
        insecure_skip_tls_verify,
        generation: 1,
        restore_state: None,
        restore_sessions: true,
        last_rollback: None,
        extra_trusted_peers: vec![],
    }
}

pub fn approve(db: &RelayDb, id: &NodeIdentity, name: &str, host: bool, client: bool) {
    db.approve_node_direct(&NodeInfo {
        node_id: id.node_id().clone(),
        display_name: name.into(),
        ed25519_pubkey: id.ed25519_pubkey(),
        x25519_pubkey: id.x25519_pubkey(),
        platform: Platform::current(),
        capabilities: Capabilities { host, client },
        online: false,
        last_seen_unix: 0,
        lan_endpoints: vec![],
        public_endpoints: vec![],
        labels: BTreeMap::new(),
        relay_carrier: None,
        version: None,
    })
    .unwrap();
}

/// Polls an async predicate until it returns `Some(T)` or the timeout expires.
pub async fn wait_until<T, F, Fut>(
    timeout: Duration,
    poll_interval: Duration,
    mut f: F,
) -> Option<T>
where
    F: FnMut() -> Fut,
    Fut: Future<Output = Option<T>>,
{
    let deadline = Instant::now() + timeout;
    loop {
        if let Some(val) = f().await {
            return Some(val);
        }
        if Instant::now() >= deadline {
            return None;
        }
        let rem = deadline.saturating_duration_since(Instant::now());
        tokio::time::sleep(poll_interval.min(rem)).await;
    }
}

pub async fn wait_socket_ready(sock: &Path, timeout: Duration) {
    let ok = wait_until(timeout, Duration::from_millis(40), || async {
        sock.exists().then_some(())
    })
    .await;
    assert!(
        ok.is_some(),
        "unix socket '{}' did not appear within {:?}",
        sock.display(),
        timeout
    );
}

pub async fn wait_peer_connected(engine: &FleetEngine, target: &NodeId) -> PeerClient {
    wait_until(
        Duration::from_secs(10),
        Duration::from_millis(60),
        || async { engine.peer_for(target).await.ok() },
    )
    .await
    .unwrap_or_else(|| panic!("timed out waiting for peer {target} to connect"))
}

pub async fn wait_for_text(
    rx: &mut tokio::sync::mpsc::Receiver<TerminalStreamEvent>,
    parser: &mut vt100::Parser,
    needle: &str,
    timeout: Duration,
) -> bool {
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        let rem = deadline.saturating_duration_since(Instant::now());
        match tokio::time::timeout(rem.min(Duration::from_millis(250)), rx.recv()).await {
            Ok(Some(TerminalStreamEvent::Snapshot { init_vt_bytes, .. })) => {
                parser.process(&init_vt_bytes);
            }
            Ok(Some(TerminalStreamEvent::Data { bytes, .. })) => {
                parser.process(&bytes);
            }
            Ok(Some(TerminalStreamEvent::Resize { cols, rows, .. })) => {
                parser.set_size(
                    NonZeroU16::new(rows.max(1)).unwrap(),
                    NonZeroU16::new(cols.max(1)).unwrap(),
                );
            }
            Ok(None) => return false,
            _ => {}
        }
        if parser.screen().contents().contains(needle) {
            return true;
        }
    }
    false
}

/// Spawns a lightweight local HTTP/1.1 static route server for mocking release mirrors.
pub async fn start_mock_http_server(routes: BTreeMap<String, Vec<u8>>) -> (String, JoinHandle<()>) {
    let routes = std::sync::Arc::new(routes);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let base_url = format!("http://{addr}");
    let task = tokio::spawn(async move {
        loop {
            let Ok((mut stream, _)) = listener.accept().await else {
                break;
            };
            let routes = routes.clone();
            tokio::spawn(async move {
                let mut req_buf = Vec::with_capacity(1024);
                let mut tmp = [0u8; 1024];
                while req_buf.len() < 16 * 1024 {
                    match tokio::time::timeout(Duration::from_secs(3), stream.read(&mut tmp)).await
                    {
                        Ok(Ok(0)) | Err(_) => break,
                        Ok(Ok(n)) => {
                            req_buf.extend_from_slice(&tmp[..n]);
                            if req_buf.windows(4).any(|w| w == b"\r\n\r\n") {
                                break;
                            }
                        }
                        Ok(Err(_)) => return,
                    }
                }
                if req_buf.is_empty() {
                    return;
                }
                let req = String::from_utf8_lossy(&req_buf);
                let req_path = req
                    .lines()
                    .next()
                    .and_then(|l| l.split_whitespace().nth(1))
                    .unwrap_or("/");
                if let Some(body) = routes.get(req_path) {
                    let hdr = format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = stream.write_all(hdr.as_bytes()).await;
                    let _ = stream.write_all(body).await;
                } else {
                    let _ = stream
                        .write_all(
                            b"HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found",
                        )
                        .await;
                }
                let _ = stream.shutdown().await;
            });
        }
    });
    (base_url, task)
}

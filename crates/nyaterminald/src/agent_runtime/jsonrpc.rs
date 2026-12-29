//! Reusable async NDJSON / JSON-RPC 2.0 stdio transport shared across
//! `providers/acp`, `providers/codex`, and `providers/claude`.

use anyhow::{Context, Result, anyhow};
use parking_lot::Mutex;
use serde_json::{Value, json};
use std::collections::{HashMap, VecDeque};
use std::path::Path;
use std::process::Stdio;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::Command;
use tokio::sync::{mpsc, oneshot};

const MAX_STDERR_LINES: usize = 64;
const OUTBOUND_QUEUE_CAP: usize = 256;
const INBOUND_QUEUE_CAP: usize = 512;

/// Inbound event parsed from a child process's stdout NDJSON stream.
#[derive(Debug, Clone)]
pub enum StdioRpcIncoming {
    /// JSON-RPC notification (`method` without `id`).
    Notification { method: String, params: Value },
    /// Server-initiated JSON-RPC request (`method` + `id`, expects response).
    ServerRequest {
        id: Value,
        method: String,
        params: Value,
    },
    /// Non-JSON-RPC structured JSON line (used by Claude NDJSON stream-json).
    RawJson(Value),
    /// Child stdout closed / process exited.
    Exited { stderr_tail: String },
}

type PendingRpcMap = Arc<Mutex<HashMap<String, oneshot::Sender<Result<Value, String>>>>>;

/// Async NDJSON / JSON-RPC 2.0 client over a spawned child process's `stdin`/`stdout`.
#[derive(Clone)]
pub struct StdioJsonRpcClient {
    out_tx: mpsc::Sender<String>,
    pending: PendingRpcMap,
    next_id: Arc<AtomicU64>,
    stderr_ring: Arc<Mutex<VecDeque<String>>>,
    child_pid: Option<u32>,
    include_jsonrpc_field: bool,
    kill_tx: Arc<Mutex<Option<oneshot::Sender<()>>>>,
}

impl StdioJsonRpcClient {
    /// Spawns `program` with `args` in `cwd`, wiring newline-delimited JSON over stdio.
    ///
    /// - `include_jsonrpc_field`: set `true` for strict JSON-RPC 2.0 (ACP, Codex);
    ///   `false` if caller uses raw NDJSON via [`send_raw`] (Claude).
    pub fn spawn(
        program: &Path,
        args: &[String],
        cwd: &str,
        env_overrides: &[(String, String)],
        include_jsonrpc_field: bool,
    ) -> Result<(Self, mpsc::Receiver<StdioRpcIncoming>)> {
        let mut cmd = Command::new(program);
        cmd.args(args)
            .current_dir(cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        for (k, v) in env_overrides {
            cmd.env(k, v);
        }

        let mut child = cmd
            .spawn()
            .with_context(|| format!("failed to spawn {}", program.display()))?;
        let child_pid = child.id();
        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| anyhow!("child stdin unavailable"))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| anyhow!("child stdout unavailable"))?;
        let stderr = child
            .stderr
            .take()
            .ok_or_else(|| anyhow!("child stderr unavailable"))?;

        let (out_tx, mut out_rx) = mpsc::channel::<String>(OUTBOUND_QUEUE_CAP);
        let (in_tx, in_rx) = mpsc::channel::<StdioRpcIncoming>(INBOUND_QUEUE_CAP);
        let pending: PendingRpcMap = Arc::new(Mutex::new(HashMap::new()));
        let stderr_ring = Arc::new(Mutex::new(VecDeque::with_capacity(MAX_STDERR_LINES)));
        let (kill_tx, mut kill_rx) = oneshot::channel::<()>();

        // Writer task
        tokio::spawn(async move {
            let mut stdin = stdin;
            while let Some(line) = out_rx.recv().await {
                if stdin.write_all(line.as_bytes()).await.is_err() {
                    break;
                }
                if stdin.write_all(b"\n").await.is_err() {
                    break;
                }
                if stdin.flush().await.is_err() {
                    break;
                }
            }
            let _ = stdin.shutdown().await;
        });

        // Stderr drain task (prevents pipe deadlocks & captures diagnostics)
        let stderr_ring_clone = stderr_ring.clone();
        tokio::spawn(async move {
            let mut lines = BufReader::new(stderr).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                let mut ring = stderr_ring_clone.lock();
                if ring.len() >= MAX_STDERR_LINES {
                    ring.pop_front();
                }
                ring.push_back(line);
            }
        });

        // Child supervisor task (reaps on exit or explicit kill)
        tokio::spawn(async move {
            tokio::select! {
                _ = child.wait() => {}
                _ = &mut kill_rx => {
                    let _ = child.start_kill();
                    let _ = tokio::time::timeout(Duration::from_secs(2), child.wait()).await;
                }
            }
        });

        // Reader / demux task
        let pending_reader = pending.clone();
        let stderr_for_exit = stderr_ring.clone();
        tokio::spawn(async move {
            let mut lines = BufReader::new(stdout).lines();
            while let Ok(Some(raw)) = lines.next_line().await {
                let trimmed = raw.trim();
                if trimmed.is_empty() {
                    continue;
                }
                let val: Value = match serde_json::from_str(trimmed) {
                    Ok(v) => v,
                    Err(_) => {
                        tracing::debug!(line = %trimmed, "ignoring non-json stdout line from agent");
                        continue;
                    }
                };

                // Classify JSON-RPC response vs server request vs notification vs raw JSON.
                let has_method = val.get("method").and_then(Value::as_str);
                let has_id = val.get("id").filter(|v| !v.is_null());
                let is_rpc_response = has_method.is_none()
                    && has_id.is_some()
                    && (val.get("result").is_some() || val.get("error").is_some());

                if is_rpc_response {
                    if let Some(id_val) = has_id {
                        let key = id_key(id_val);
                        if let Some(tx) = pending_reader.lock().remove(&key) {
                            if let Some(err) = val.get("error") {
                                let msg = err
                                    .get("message")
                                    .and_then(Value::as_str)
                                    .map(str::to_string)
                                    .unwrap_or_else(|| err.to_string());
                                let _ = tx.send(Err(msg));
                            } else {
                                let result = val.get("result").cloned().unwrap_or(Value::Null);
                                let _ = tx.send(Ok(result));
                            }
                        }
                    }
                    continue;
                }

                let incoming = match (has_method, has_id) {
                    (Some(method), Some(id)) => StdioRpcIncoming::ServerRequest {
                        id: id.clone(),
                        method: method.to_string(),
                        params: val.get("params").cloned().unwrap_or(Value::Null),
                    },
                    (Some(method), None) => StdioRpcIncoming::Notification {
                        method: method.to_string(),
                        params: val.get("params").cloned().unwrap_or(Value::Null),
                    },
                    _ => StdioRpcIncoming::RawJson(val),
                };

                if in_tx.send(incoming).await.is_err() {
                    break;
                }
            }

            // Fail any in-flight RPCs on EOF.
            let stderr_tail = {
                let ring = stderr_for_exit.lock();
                ring.iter().cloned().collect::<Vec<_>>().join("\n")
            };
            let fail_msg = if stderr_tail.is_empty() {
                "agent process closed stdout".to_string()
            } else {
                format!("agent process exited: {stderr_tail}")
            };
            let drained: Vec<_> = pending_reader.lock().drain().collect();
            for (_, tx) in drained {
                let _ = tx.send(Err(fail_msg.clone()));
            }
            let _ = in_tx.send(StdioRpcIncoming::Exited { stderr_tail }).await;
        });

        Ok((
            Self {
                out_tx,
                pending,
                next_id: Arc::new(AtomicU64::new(1)),
                stderr_ring,
                child_pid,
                include_jsonrpc_field,
                kill_tx: Arc::new(Mutex::new(Some(kill_tx))),
            },
            in_rx,
        ))
    }

    pub fn child_pid(&self) -> Option<u32> {
        self.child_pid
    }

    pub fn stderr_tail(&self) -> String {
        self.stderr_ring
            .lock()
            .iter()
            .cloned()
            .collect::<Vec<_>>()
            .join("\n")
    }

    /// Sends a JSON-RPC request and awaits the correlated response up to `timeout`.
    pub async fn request(&self, method: &str, params: Value, timeout: Duration) -> Result<Value> {
        let (key, rx) = self.start_request(method, params).await?;
        self.await_started_request(key, rx, method, timeout).await
    }

    /// Writes a JSON-RPC request onto the ordered stdio queue immediately and returns a handle
    /// for awaiting its correlated response, guaranteeing strict ordering against subsequent `notify`.
    pub async fn start_request(
        &self,
        method: &str,
        params: Value,
    ) -> Result<(String, oneshot::Receiver<Result<Value, String>>)> {
        let id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let key = id.to_string();
        let (tx, rx) = oneshot::channel();
        self.pending.lock().insert(key.clone(), tx);

        let payload = if self.include_jsonrpc_field {
            json!({
                "jsonrpc": "2.0",
                "id": id,
                "method": method,
                "params": params,
            })
        } else {
            json!({
                "id": id,
                "method": method,
                "params": params,
            })
        };

        if let Err(e) = self.send_raw(&payload).await {
            self.pending.lock().remove(&key);
            return Err(e);
        }
        Ok((key, rx))
    }

    /// Awaits a previously started request handle up to `timeout`.
    pub async fn await_started_request(
        &self,
        key: String,
        rx: oneshot::Receiver<Result<Value, String>>,
        method: &str,
        timeout: Duration,
    ) -> Result<Value> {
        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(Ok(val))) => Ok(val),
            Ok(Ok(Err(msg))) => Err(anyhow!("JSON-RPC `{method}` error: {msg}")),
            Ok(Err(_)) => Err(anyhow!("JSON-RPC `{method}` aborted: process closed")),
            Err(_) => {
                self.pending.lock().remove(&key);
                Err(anyhow!("JSON-RPC `{method}` timed out after {:?}", timeout))
            }
        }
    }

    /// Sends a JSON-RPC notification (no `id`).
    pub async fn notify(&self, method: &str, params: Value) -> Result<()> {
        let payload = if self.include_jsonrpc_field {
            json!({
                "jsonrpc": "2.0",
                "method": method,
                "params": params,
            })
        } else {
            json!({
                "method": method,
                "params": params,
            })
        };
        self.send_raw(&payload).await
    }

    /// Sends a JSON-RPC result reply to a server-initiated request.
    pub async fn respond(&self, id: Value, result: Value) -> Result<()> {
        let payload = if self.include_jsonrpc_field {
            json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": result,
            })
        } else {
            json!({
                "id": id,
                "result": result,
            })
        };
        self.send_raw(&payload).await
    }

    /// Sends a JSON-RPC error reply to a server-initiated request.
    pub async fn respond_error(&self, id: Value, code: i64, message: &str) -> Result<()> {
        let payload = if self.include_jsonrpc_field {
            json!({
                "jsonrpc": "2.0",
                "id": id,
                "error": { "code": code, "message": message },
            })
        } else {
            json!({
                "id": id,
                "error": { "code": code, "message": message },
            })
        };
        self.send_raw(&payload).await
    }

    /// Writes any arbitrary JSON object as one line to stdin.
    pub async fn send_raw(&self, value: &Value) -> Result<()> {
        let line = serde_json::to_string(value)?;
        self.out_tx
            .send(line)
            .await
            .map_err(|_| anyhow!("agent stdin closed"))
    }

    /// Terminates the underlying child process cleanly.
    pub fn shutdown(&self) {
        if let Some(tx) = self.kill_tx.lock().take() {
            let _ = tx.send(());
        }
    }
}

fn id_key(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Number(n) => n.to_string(),
        other => other.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    #[tokio::test]
    async fn stdio_jsonrpc_request_notification_and_server_request() {
        let script = r#"
import sys, json
for line in sys.stdin:
    d = json.loads(line)
    if d.get("method") == "ping":
        print(json.dumps({"jsonrpc": "2.0", "method": "progress", "params": {"step": 1}}), flush=True)
        print(json.dumps({"jsonrpc": "2.0", "id": 99, "method": "ask", "params": {"q": "ok?"}}), flush=True)
        reply = json.loads(sys.stdin.readline())
        print(json.dumps({"jsonrpc": "2.0", "id": d["id"], "result": {"echo": d["params"], "asked": reply["result"]}}), flush=True)
        break
"#;
        let args = vec!["-u".to_string(), "-c".to_string(), script.to_string()];
        let (client, mut rx) =
            StdioJsonRpcClient::spawn(&PathBuf::from("python3"), &args, "/tmp", &[], true)
                .expect("spawn python3");

        let client_bg = client.clone();
        let responder = tokio::spawn(async move {
            let mut saw_notif = false;
            while let Some(msg) = rx.recv().await {
                match msg {
                    StdioRpcIncoming::Notification { method, params } => {
                        assert_eq!(method, "progress");
                        assert_eq!(params["step"], 1);
                        saw_notif = true;
                    }
                    StdioRpcIncoming::ServerRequest { id, method, .. } => {
                        assert_eq!(method, "ask");
                        client_bg
                            .respond(id, json!({"approved": true}))
                            .await
                            .unwrap();
                    }
                    StdioRpcIncoming::Exited { .. } => break,
                    StdioRpcIncoming::RawJson(_) => {}
                }
            }
            saw_notif
        });

        let res = client
            .request("ping", json!({"hi": "there"}), Duration::from_secs(5))
            .await
            .unwrap();
        assert_eq!(res["echo"]["hi"], "there");
        assert_eq!(res["asked"]["approved"], true);
        assert!(responder.await.unwrap());
    }
}

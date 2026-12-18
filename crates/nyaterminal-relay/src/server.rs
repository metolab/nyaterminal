use crate::db::{JoinTokenError, PasskeyRow, RelayDb};
use crate::hub::{NodeCarrierSink, RelayHub};
use crate::webauthn::{verify_assertion, verify_registration};
use axum::extract::ws::{Message as WsMessage, WebSocket};
use axum::extract::{Path as AxumPath, State, WebSocketUpgrade};
use axum::http::header::{CACHE_CONTROL, CONTENT_TYPE, COOKIE, SET_COOKIE};
use axum::http::{HeaderMap, StatusCode, Uri};
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, patch, post};
use axum::{Json, Router};
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use chrono::Utc;
use futures::{SinkExt, StreamExt};
use nyaterminal_crypto::{decode_32, derive_node_id, pubkey_fingerprint};
use nyaterminal_proto::{
    decode_wire, encode_wire, EnrollRequest, EnrollResponse, EnrollStatusResponse, NodeId,
    RelayVersionInfo, RelayWire, TokenEnrollRequest, TokenEnrollResponse, APP_VERSION,
    PROTOCOL_VERSION,
};
use nyaterminal_transport::{
    build_rustls_server_config, ensure_crypto_provider, generate_self_signed_cert, PriorityQueue,
};
use rand::RngCore;
use rust_embed::RustEmbed;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use tokio::net::TcpListener;
use tracing::{info, warn};

const SESSION_COOKIE: &str = "nyaterminal_relay_session";
pub const DEFAULT_GITHUB_REPO: &str = "metolab/nyaterminal";
const INSTALL_SCRIPT_TEMPLATE: &str = include_str!("install.sh");

#[derive(RustEmbed)]
#[folder = "../../web/dist"]
struct WebAssets;

#[derive(Clone)]
pub struct RelayConfig {
    pub bind_addr: SocketAddr,
    pub public_url: Option<String>,
    pub rp_id: Option<String>,
    pub enable_tls: bool,
    pub tls_cert_pem: Option<String>,
    pub tls_key_pem: Option<String>,
    /// GitHub `owner/repo` hosting release archives (defaults to `NYATERMINAL_GITHUB_REPO` or `metolab/nyaterminal`).
    pub github_repo: Option<String>,
    /// Target `nyaterminald` release tag served by `/install.sh` (defaults to `v<CARGO_PKG_VERSION>`).
    pub daemon_version: Option<String>,
    /// Optional base URL for release downloads (defaults to `https://github.com/<repo>/releases/download`).
    pub download_base_url: Option<String>,
}

#[derive(Clone, PartialEq, Eq)]
enum ChallengeKind {
    RegisterBootstrap,
    RegisterAddPasskey { session_token: String },
    Login,
}

struct PendingChallenge {
    challenge: String,
    expires_at: i64,
    kind: ChallengeKind,
}

#[derive(Clone)]
struct AppState {
    hub: RelayHub,
    public_url: String,
    rp_id: String,
    relay_port: u16,
    secure_cookie: bool,
    self_signed_tls: bool,
    github_repo: String,
    recommended_daemon_version: String,
    download_base_url: String,
    challenges: Arc<Mutex<HashMap<String, PendingChallenge>>>,
    token_failures: Arc<Mutex<Vec<i64>>>,
}

pub struct RunningRelay {
    pub local_addr: SocketAddr,
    pub hub: RelayHub,
    pub bootstrap_token: Option<String>,
    tasks: Vec<tokio::task::JoinHandle<()>>,
}

impl RunningRelay {
    pub fn shutdown(self) {
        for t in self.tasks {
            t.abort();
        }
    }
}

pub async fn start_relay_server(db: RelayDb, cfg: RelayConfig) -> anyhow::Result<RunningRelay> {
    ensure_crypto_provider();
    let bootstrap_token = db.ensure_bootstrap_token()?;
    let hub = RelayHub::new(db.clone());

    let tcp_listener = TcpListener::bind(cfg.bind_addr).await?;
    let actual_addr = tcp_listener.local_addr()?;

    let public_url = cfg.public_url.clone().unwrap_or_else(|| {
        let scheme = if cfg.enable_tls { "https" } else { "http" };
        let host = if actual_addr.ip().is_unspecified() {
            "localhost".to_string()
        } else {
            actual_addr.ip().to_string()
        };
        format!("{scheme}://{host}:{}", actual_addr.port())
    });

    let rp_id = cfg
        .rp_id
        .clone()
        .unwrap_or_else(|| extract_host_from_url(&public_url));

    let github_repo = cfg
        .github_repo
        .clone()
        .or_else(|| std::env::var("NYATERMINAL_GITHUB_REPO").ok())
        .map(|s| s.trim().trim_matches('/').to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| DEFAULT_GITHUB_REPO.to_string());

    let raw_daemon_ver = cfg
        .daemon_version
        .clone()
        .or_else(|| std::env::var("NYATERMINAL_DAEMON_VERSION").ok())
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| format!("v{APP_VERSION}"));
    let recommended_daemon_version =
        if raw_daemon_ver == "latest" || raw_daemon_ver.starts_with('v') {
            raw_daemon_ver
        } else {
            format!("v{raw_daemon_ver}")
        };

    let download_base_url = cfg
        .download_base_url
        .clone()
        .or_else(|| std::env::var("NYATERMINAL_DOWNLOAD_BASE_URL").ok())
        .map(|s| s.trim().trim_end_matches('/').to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| format!("https://github.com/{github_repo}/releases/download"));

    let self_signed_tls = cfg.enable_tls && cfg.tls_cert_pem.is_none();

    let state = AppState {
        hub: hub.clone(),
        public_url: public_url.trim_end_matches('/').to_string(),
        rp_id: rp_id.clone(),
        relay_port: actual_addr.port(),
        secure_cookie: cfg.enable_tls || public_url.starts_with("https://"),
        self_signed_tls,
        github_repo,
        recommended_daemon_version,
        download_base_url,
        challenges: Arc::new(Mutex::new(HashMap::new())),
        token_failures: Arc::new(Mutex::new(Vec::new())),
    };

    let router = build_router(state);
    let mut tasks = Vec::new();

    if cfg.enable_tls {
        let (certs, key) = load_or_generate_certs(&cfg, &rp_id, actual_addr)?;
        let tls_server = build_rustls_server_config(certs, key).map_err(|e| anyhow::anyhow!(e))?;
        let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(tls_server));
        info!("HTTPS + WSS relay listening on https://{}", actual_addr);
        tasks.push(tokio::spawn(async move {
            serve_tls_axum(tcp_listener, acceptor, router).await;
        }));
    } else {
        info!("HTTP + WS relay listening on http://{}", actual_addr);
        tasks.push(tokio::spawn(async move {
            if let Err(e) = axum::serve(tcp_listener, router).await {
                warn!("axum serve exited: {e}");
            }
        }));
    }

    Ok(RunningRelay {
        local_addr: actual_addr,
        hub,
        bootstrap_token,
        tasks,
    })
}

async fn serve_tls_axum(
    listener: TcpListener,
    acceptor: tokio_rustls::TlsAcceptor,
    app: Router,
) {
    use hyper::body::Incoming;
    use hyper_util::rt::{TokioExecutor, TokioIo};
    use hyper_util::server::conn::auto::Builder;
    use tower::Service;

    loop {
        let (stream, _peer) = match listener.accept().await {
            Ok(v) => v,
            Err(e) => {
                warn!("tls listener accept error: {e}");
                tokio::time::sleep(std::time::Duration::from_millis(50)).await;
                continue;
            }
        };
        let acceptor = acceptor.clone();
        let app = app.clone();
        tokio::spawn(async move {
            let Ok(Ok(tls_stream)) = tokio::time::timeout(
                std::time::Duration::from_secs(10),
                acceptor.accept(stream),
            )
            .await
            else {
                return;
            };
            let io = TokioIo::new(tls_stream);
            let service = hyper::service::service_fn(move |req: hyper::Request<Incoming>| {
                let mut svc = app.clone();
                async move { svc.call(req).await }
            });
            let _ = Builder::new(TokioExecutor::new())
                .serve_connection_with_upgrades(io, service)
                .await;
        });
    }
}

async fn ws_relay_handler(
    ws: WebSocketUpgrade,
    State(state): State<AppState>,
) -> impl IntoResponse {
    ws.on_upgrade(move |socket| handle_ws_node(state.hub, socket))
}

async fn handle_ws_node(hub: RelayHub, socket: WebSocket) {
    let (mut ws_sink, mut ws_read) = socket.split();

    let Ok(Some(Ok(WsMessage::Binary(first_bytes)))) =
        tokio::time::timeout(std::time::Duration::from_secs(10), ws_read.next()).await
    else {
        return;
    };
    let Ok(hello) = decode_wire::<RelayWire>(&first_bytes) else {
        return;
    };

    let queue = Arc::new(PriorityQueue::<Vec<u8>>::new());
    let shutdown = Arc::new(tokio::sync::Notify::new());
    let sink = Arc::new(NodeCarrierSink::new(queue.clone(), shutdown.clone()));

    let (node_id, conn_seq, directory) = match hub.authenticate_and_register(hello, sink).await {
        Ok(res) => res,
        Err(reason) => {
            let ack = RelayWire::AuthAck {
                ok: false,
                error: Some(reason),
                directory: Vec::new(),
            };
            if let Ok(b) = encode_wire(&ack) {
                let _ = ws_sink.send(WsMessage::Binary(b.into())).await;
            }
            let _ = ws_sink.send(WsMessage::Close(None)).await;
            return;
        }
    };

    let ack = RelayWire::AuthAck {
        ok: true,
        error: None,
        directory,
    };
    if let Ok(b) = encode_wire(&ack) {
        if ws_sink.send(WsMessage::Binary(b.into())).await.is_err() {
            hub.unregister(&node_id, conn_seq).await;
            return;
        }
    }

    let queue_writer = queue.clone();
    let shutdown_writer = shutdown.clone();
    let writer_task = tokio::spawn(async move {
        loop {
            let item = tokio::select! {
                _ = shutdown_writer.notified() => None,
                res = queue_writer.pop() => res,
            };
            let Some(bytes) = item else {
                break;
            };
            if ws_sink.send(WsMessage::Binary(bytes.into())).await.is_err() {
                break;
            }
        }
        let _ = ws_sink.send(WsMessage::Close(None)).await;
        let _ = ws_sink.close().await;
        queue_writer.close();
        shutdown_writer.notify_waiters();
    });

    loop {
        let next = tokio::select! {
            _ = shutdown.notified() => break,
            item = ws_read.next() => item,
        };
        let Some(item) = next else {
            break;
        };
        match item {
            Ok(WsMessage::Binary(b)) => {
                if let Ok(msg) = decode_wire::<RelayWire>(&b) {
                    if !hub.handle_wire(&node_id, conn_seq, msg).await {
                        break;
                    }
                } else {
                    break;
                }
            }
            Ok(WsMessage::Close(_)) | Err(_) => break,
            _ => {}
        }
    }

    queue.close();
    shutdown.notify_waiters();
    let _ = tokio::time::timeout(std::time::Duration::from_secs(1), writer_task).await;
    hub.unregister(&node_id, conn_seq).await;
}

fn build_router(state: AppState) -> Router {
    Router::new()
        .route("/ws/relay", get(ws_relay_handler))
        .route("/install.sh", get(serve_install_script))
        .route("/api/version", get(api_version))
        .route("/api/enroll", post(api_enroll))
        .route("/api/enroll/token", post(api_enroll_token))
        .route("/api/enroll/{id}/status", get(api_enroll_status))
        .route("/api/admin/state", get(api_admin_state))
        .route("/api/admin/logout", post(api_admin_logout))
        .route("/api/webauthn/register/start", post(api_webauthn_reg_start))
        .route("/api/webauthn/register/finish", post(api_webauthn_reg_finish))
        .route("/api/webauthn/login/start", post(api_webauthn_login_start))
        .route("/api/webauthn/login/finish", post(api_webauthn_login_finish))
        .route("/api/admin/nodes", get(api_admin_nodes))
        .route("/api/admin/nodes/{id}", patch(api_admin_update_node))
        .route("/api/admin/nodes/{id}", delete(api_admin_revoke_node))
        .route("/api/admin/join-tokens", get(api_admin_list_join_tokens))
        .route("/api/admin/join-tokens", post(api_admin_create_join_token))
        .route(
            "/api/admin/join-tokens/{id}",
            delete(api_admin_revoke_join_token),
        )
        .route("/api/admin/enrollments/{id}", get(api_admin_get_enrollment))
        .route(
            "/api/admin/enrollments/{id}/decide",
            post(api_admin_decide_enrollment),
        )
        .route("/api/admin/passkeys", get(api_admin_list_passkeys))
        .route("/api/admin/passkeys/{id}", delete(api_admin_delete_passkey))
        .fallback(serve_spa)
        .with_state(state)
}

async fn api_version(State(state): State<AppState>) -> Response {
    Json(RelayVersionInfo {
        relay_version: format!("v{APP_VERSION}"),
        recommended_daemon_version: state.recommended_daemon_version.clone(),
        protocol_version: PROTOCOL_VERSION,
        github_repo: state.github_repo.clone(),
        download_base_url: state.download_base_url.clone(),
    })
    .into_response()
}

async fn serve_install_script(State(state): State<AppState>) -> Response {
    let body = render_install_script(&state);
    (
        [
            (CONTENT_TYPE, "text/x-shellscript; charset=utf-8"),
            (CACHE_CONTROL, "no-store"),
        ],
        body,
    )
        .into_response()
}

fn render_install_script(state: &AppState) -> String {
    INSTALL_SCRIPT_TEMPLATE
        .replace(
            "__NYATERMINAL_RELAY_URL__",
            &shell_single_quote(&state.public_url),
        )
        .replace(
            "__NYATERMINAL_DEFAULT_VERSION__",
            &shell_single_quote(&state.recommended_daemon_version),
        )
        .replace(
            "__NYATERMINAL_GITHUB_REPO__",
            &shell_single_quote(&state.github_repo),
        )
        .replace(
            "__NYATERMINAL_DOWNLOAD_BASE__",
            &shell_single_quote(&state.download_base_url),
        )
        .replace(
            "__NYATERMINAL_INSECURE__",
            &shell_single_quote(if state.self_signed_tls { "1" } else { "0" }),
        )
}

fn shell_single_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', "'\"'\"'"))
}

pub fn format_install_command(public_url: &str, token: &str, self_signed_tls: bool) -> String {
    let flags = if self_signed_tls { "-fsSLk" } else { "-fsSL" };
    let base = public_url.trim_end_matches('/');
    format!("curl {flags} {base}/install.sh | NYATERMINAL_JOIN_TOKEN={token} sh")
}

pub fn format_upgrade_command(public_url: &str, self_signed_tls: bool) -> String {
    let flags = if self_signed_tls { "-fsSLk" } else { "-fsSL" };
    let base = public_url.trim_end_matches('/');
    format!("curl {flags} {base}/install.sh | sh -s -- --upgrade")
}

async fn api_enroll(State(state): State<AppState>, Json(req): Json<EnrollRequest>) -> Response {
    if req.capabilities.host {
        return json_err(
            StatusCode::FORBIDDEN,
            "host nodes must be installed and authorized using a relay-generated install script and join token",
        );
    }
    let Ok(ed) = decode_32(&req.ed25519_pubkey_hex) else {
        return json_err(StatusCode::BAD_REQUEST, "invalid ed25519_pubkey_hex");
    };
    let Ok(x) = decode_32(&req.x25519_pubkey_hex) else {
        return json_err(StatusCode::BAD_REQUEST, "invalid x25519_pubkey_hex");
    };
    let expected_id = derive_node_id(&ed);
    if expected_id != req.node_id {
        return json_err(StatusCode::BAD_REQUEST, "node_id does not match ed25519 key");
    }

    match state.hub.db().create_enrollment(
        &req.node_id,
        &req.display_name,
        ed,
        x,
        req.platform,
        req.capabilities,
    ) {
        Ok(row) => {
            let approve_url = format!("{}/approve?id={}", state.public_url, row.enrollment_id);
            Json(EnrollResponse {
                enrollment_id: row.enrollment_id,
                verification_code: row.verification_code,
                approve_url,
                expires_at: row.expires_at,
            })
            .into_response()
        }
        Err(e) => json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
    }
}

async fn api_enroll_token(
    State(state): State<AppState>,
    Json(req): Json<TokenEnrollRequest>,
) -> Response {
    let now = Utc::now().timestamp();
    {
        let mut fails = state
            .token_failures
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        fails.retain(|&ts| now - ts < 60);
        if fails.len() >= 20 {
            return json_err(
                StatusCode::TOO_MANY_REQUESTS,
                "too many failed join token attempts; retry later",
            );
        }
    }

    let Ok(ed) = decode_32(&req.ed25519_pubkey_hex) else {
        return json_err(StatusCode::BAD_REQUEST, "invalid ed25519_pubkey_hex");
    };
    let Ok(x) = decode_32(&req.x25519_pubkey_hex) else {
        return json_err(StatusCode::BAD_REQUEST, "invalid x25519_pubkey_hex");
    };
    let expected_id = derive_node_id(&ed);
    if expected_id != req.node_id {
        return json_err(StatusCode::BAD_REQUEST, "node_id does not match ed25519 key");
    }

    match state.hub.db().consume_join_token_and_approve(
        &req.token,
        &req.node_id,
        &req.display_name,
        ed,
        x,
        req.platform,
        req.capabilities,
        req.version.as_deref(),
    ) {
        Ok(Ok(node)) => {
            state.hub.broadcast_directory_except(None).await;
            Json(TokenEnrollResponse {
                approved: true,
                node,
            })
            .into_response()
        }
        Ok(Err(reason)) => {
            let mut fails = state
                .token_failures
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            fails.push(now);
            let msg = match reason {
                JoinTokenError::Invalid
                | JoinTokenError::Revoked
                | JoinTokenError::Expired
                | JoinTokenError::Exhausted => {
                    "invalid, expired, revoked, or exhausted join token"
                }
            };
            json_err(StatusCode::UNAUTHORIZED, msg)
        }
        Err(e) => json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
    }
}

async fn api_enroll_status(
    State(state): State<AppState>,
    AxumPath(id): AxumPath<String>,
) -> Response {
    match state.hub.db().get_enrollment(&id) {
        Ok(Some(row)) => {
            let node = if matches!(row.status, nyaterminal_proto::EnrollStatusKind::Approved) {
                state
                    .hub
                    .db()
                    .get_approved_node(&NodeId(row.node_id))
                    .ok()
                    .flatten()
            } else {
                None
            };
            Json(EnrollStatusResponse {
                status: row.status,
                node,
            })
            .into_response()
        }
        Ok(None) => json_err(StatusCode::NOT_FOUND, "enrollment not found"),
        Err(e) => json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
    }
}

fn extract_session_token(headers: &HeaderMap) -> Option<String> {
    let raw = headers.get(COOKIE)?.to_str().ok()?;
    for part in raw.split(';') {
        let trimmed = part.trim();
        if let Some(val) = trimmed.strip_prefix(&format!("{SESSION_COOKIE}=")) {
            return Some(val.to_string());
        }
    }
    None
}

fn is_authenticated(state: &AppState, headers: &HeaderMap) -> bool {
    let Some(tok) = extract_session_token(headers) else {
        return false;
    };
    state.hub.db().verify_admin_session(&tok).unwrap_or(false)
}

fn make_session_cookie(token: &str, secure: bool) -> String {
    let sec = if secure { "; Secure" } else { "" };
    format!("{SESSION_COOKIE}={token}; Path=/; HttpOnly; SameSite=Lax; Max-Age=604800{sec}")
}

async fn api_admin_state(State(state): State<AppState>, headers: HeaderMap) -> Response {
    let initialized = state.hub.db().is_initialized().unwrap_or(false);
    let authenticated = is_authenticated(&state, &headers);
    let online_nodes = state.hub.online_count().await;
    let total_nodes = state
        .hub
        .db()
        .list_approved_nodes()
        .map(|v| v.len())
        .unwrap_or(0);
    Json(serde_json::json!({
        "initialized": initialized,
        "authenticated": authenticated,
        "rp_id": state.rp_id,
        "public_url": state.public_url,
        "relay_port": state.relay_port,
        "self_signed_tls": state.self_signed_tls,
        "relay_version": format!("v{APP_VERSION}"),
        "recommended_daemon_version": state.recommended_daemon_version,
        "protocol_version": PROTOCOL_VERSION,
        "github_repo": state.github_repo,
        "download_base_url": state.download_base_url,
        "upgrade_command": format_upgrade_command(&state.public_url, state.self_signed_tls),
        "online_nodes": online_nodes,
        "total_nodes": total_nodes,
    }))
    .into_response()
}

async fn api_admin_logout(State(state): State<AppState>, headers: HeaderMap) -> Response {
    if let Some(tok) = extract_session_token(&headers) {
        let _ = state.hub.db().delete_admin_session(&tok);
    }
    let clear = format!("{SESSION_COOKIE}=; Path=/; HttpOnly; Max-Age=0");
    let mut resp = Json(serde_json::json!({ "ok": true })).into_response();
    if let Ok(val) = clear.parse() {
        resp.headers_mut().insert(SET_COOKIE, val);
    }
    resp
}

#[derive(Deserialize)]
struct RegStartReq {
    bootstrap_token: Option<String>,
}

async fn api_webauthn_reg_start(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<RegStartReq>,
) -> Response {
    let initialized = state.hub.db().is_initialized().unwrap_or(false);
    let kind = if !initialized {
        let Some(tok) = req.bootstrap_token.as_deref() else {
            return json_err(StatusCode::UNAUTHORIZED, "bootstrap token required");
        };
        if !state.hub.db().verify_bootstrap_token(tok).unwrap_or(false) {
            return json_err(StatusCode::UNAUTHORIZED, "invalid bootstrap token");
        }
        ChallengeKind::RegisterBootstrap
    } else {
        let Some(session_token) = extract_session_token(&headers) else {
            return json_err(StatusCode::UNAUTHORIZED, "sign in required to add backup passkey");
        };
        if !state
            .hub
            .db()
            .verify_admin_session(&session_token)
            .unwrap_or(false)
        {
            return json_err(StatusCode::UNAUTHORIZED, "sign in required to add backup passkey");
        }
        ChallengeKind::RegisterAddPasskey { session_token }
    };

    let Ok(user_id) = state.hub.db().get_or_create_user_handle() else {
        return json_err(StatusCode::INTERNAL_SERVER_ERROR, "user handle error");
    };
    let exclude_ids: Vec<String> = state
        .hub
        .db()
        .list_passkeys()
        .unwrap_or_default()
        .into_iter()
        .map(|p| p.credential_id)
        .collect();

    let (challenge_id, challenge) = create_challenge(&state, kind);
    Json(serde_json::json!({
        "challenge_id": challenge_id,
        "challenge": challenge,
        "rp_id": state.rp_id,
        "rp_name": "NyaTerminal Relay",
        "user_id": user_id,
        "exclude_ids": exclude_ids,
    }))
    .into_response()
}

#[derive(Deserialize)]
struct RegFinishReq {
    challenge_id: String,
    label: String,
    credential_id: String,
    client_data_json: String,
    attestation_object: String,
}

async fn api_webauthn_reg_finish(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<RegFinishReq>,
) -> Response {
    let Some(pending) = take_challenge(&state, &req.challenge_id) else {
        return json_err(StatusCode::BAD_REQUEST, "challenge expired or invalid");
    };

    // Enforce strict challenge kind separation + admin session verification!
    let is_bootstrap = match &pending.kind {
        ChallengeKind::RegisterBootstrap => {
            if state.hub.db().is_initialized().unwrap_or(true) {
                return json_err(StatusCode::UNAUTHORIZED, "relay already initialized");
            }
            true
        }
        ChallengeKind::RegisterAddPasskey { session_token } => {
            let current = extract_session_token(&headers);
            if current.as_deref() != Some(session_token.as_str())
                || !state
                    .hub
                    .db()
                    .verify_admin_session(session_token)
                    .unwrap_or(false)
            {
                return json_err(StatusCode::UNAUTHORIZED, "invalid admin session");
            }
            false
        }
        ChallengeKind::Login => {
            return json_err(StatusCode::BAD_REQUEST, "challenge type mismatch");
        }
    };

    let verified = match verify_registration(
        &req.credential_id,
        &req.client_data_json,
        &req.attestation_object,
        &pending.challenge,
        &state.rp_id,
    ) {
        Ok(v) => v,
        Err(e) => return json_err(StatusCode::BAD_REQUEST, &e),
    };

    let now = Utc::now().timestamp();
    let row = PasskeyRow {
        credential_id: verified.credential_id,
        label: if req.label.trim().is_empty() {
            "Owner Passkey".into()
        } else {
            req.label.trim().into()
        },
        alg: verified.alg,
        public_key: verified.public_key_bytes,
        sign_count: verified.sign_count,
        created_at: now,
        last_used_at: now,
    };
    if let Err(e) = state.hub.db().insert_passkey(&row) {
        return json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string());
    }
    if is_bootstrap {
        let _ = state.hub.db().clear_bootstrap_token();
    }
    let Ok(session_tok) = state.hub.db().create_admin_session() else {
        return json_err(StatusCode::INTERNAL_SERVER_ERROR, "session error");
    };

    let mut resp = Json(serde_json::json!({ "ok": true })).into_response();
    if let Ok(cookie) = make_session_cookie(&session_tok, state.secure_cookie).parse() {
        resp.headers_mut().insert(SET_COOKIE, cookie);
    }
    resp
}

async fn api_webauthn_login_start(State(state): State<AppState>) -> Response {
    let allow_ids: Vec<String> = state
        .hub
        .db()
        .list_passkeys()
        .unwrap_or_default()
        .into_iter()
        .map(|p| p.credential_id)
        .collect();
    if allow_ids.is_empty() {
        return json_err(StatusCode::BAD_REQUEST, "relay not initialized");
    }
    let (challenge_id, challenge) = create_challenge(&state, ChallengeKind::Login);
    Json(serde_json::json!({
        "challenge_id": challenge_id,
        "challenge": challenge,
        "rp_id": state.rp_id,
        "allow_ids": allow_ids,
    }))
    .into_response()
}

#[derive(Deserialize)]
struct LoginFinishReq {
    challenge_id: String,
    credential_id: String,
    client_data_json: String,
    authenticator_data: String,
    signature: String,
}

async fn api_webauthn_login_finish(
    State(state): State<AppState>,
    Json(req): Json<LoginFinishReq>,
) -> Response {
    let Some(pending) = take_challenge(&state, &req.challenge_id) else {
        return json_err(StatusCode::BAD_REQUEST, "challenge expired or invalid");
    };
    if pending.kind != ChallengeKind::Login {
        return json_err(StatusCode::BAD_REQUEST, "challenge type mismatch");
    }
    let Ok(Some(pk)) = state.hub.db().get_passkey(&req.credential_id) else {
        return json_err(StatusCode::UNAUTHORIZED, "unknown passkey");
    };
    let new_count = match verify_assertion(
        &req.client_data_json,
        &req.authenticator_data,
        &req.signature,
        &pending.challenge,
        &state.rp_id,
        pk.alg,
        &pk.public_key,
        pk.sign_count,
    ) {
        Ok(c) => c,
        Err(e) => return json_err(StatusCode::UNAUTHORIZED, &e),
    };
    let _ = state.hub.db().touch_passkey(&pk.credential_id, new_count);
    let Ok(session_tok) = state.hub.db().create_admin_session() else {
        return json_err(StatusCode::INTERNAL_SERVER_ERROR, "session error");
    };
    let mut resp = Json(serde_json::json!({ "ok": true })).into_response();
    if let Ok(cookie) = make_session_cookie(&session_tok, state.secure_cookie).parse() {
        resp.headers_mut().insert(SET_COOKIE, cookie);
    }
    resp
}

#[derive(Serialize)]
struct AdminNodeDto {
    node_id: String,
    display_name: String,
    fingerprint: String,
    platform: nyaterminal_proto::Platform,
    capabilities: nyaterminal_proto::Capabilities,
    online: bool,
    last_seen_unix: i64,
    lan_endpoints: Vec<String>,
    public_endpoints: Vec<String>,
    labels: BTreeMap<String, String>,
    relay_carrier: Option<String>,
    version: Option<String>,
}

impl From<nyaterminal_proto::NodeInfo> for AdminNodeDto {
    fn from(n: nyaterminal_proto::NodeInfo) -> Self {
        Self {
            node_id: n.node_id.0,
            display_name: n.display_name,
            fingerprint: pubkey_fingerprint(&n.ed25519_pubkey),
            platform: n.platform,
            capabilities: n.capabilities,
            online: n.online,
            last_seen_unix: n.last_seen_unix,
            lan_endpoints: n.lan_endpoints,
            public_endpoints: n.public_endpoints,
            labels: n.labels,
            relay_carrier: n.relay_carrier,
            version: n.version,
        }
    }
}

async fn api_admin_nodes(State(state): State<AppState>, headers: HeaderMap) -> Response {
    if !is_authenticated(&state, &headers) {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    let nodes: Vec<AdminNodeDto> = state
        .hub
        .build_directory()
        .await
        .into_iter()
        .map(AdminNodeDto::from)
        .collect();
    let pending = state.hub.db().list_pending_enrollments().unwrap_or_default();
    Json(serde_json::json!({ "nodes": nodes, "pending": pending })).into_response()
}

#[derive(Deserialize)]
struct UpdateNodeReq {
    display_name: Option<String>,
    public_endpoints: Option<Vec<String>>,
    labels: Option<BTreeMap<String, String>>,
}

async fn api_admin_update_node(
    State(state): State<AppState>,
    headers: HeaderMap,
    AxumPath(id): AxumPath<String>,
    Json(req): Json<UpdateNodeReq>,
) -> Response {
    if !is_authenticated(&state, &headers) {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    match state.hub.db().update_node_config(
        &NodeId(id),
        req.display_name,
        req.public_endpoints,
        req.labels,
    ) {
        Ok(Some(node)) => {
            state.hub.broadcast_directory_except(None).await;
            Json(serde_json::json!({ "node": AdminNodeDto::from(node) })).into_response()
        }
        Ok(None) => json_err(StatusCode::NOT_FOUND, "node not found"),
        Err(e) => json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
    }
}

async fn api_admin_revoke_node(
    State(state): State<AppState>,
    headers: HeaderMap,
    AxumPath(id): AxumPath<String>,
) -> Response {
    if !is_authenticated(&state, &headers) {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    let ok = state.hub.revoke_and_kick(&NodeId(id)).await;
    Json(serde_json::json!({ "ok": ok })).into_response()
}

async fn api_admin_list_join_tokens(State(state): State<AppState>, headers: HeaderMap) -> Response {
    if !is_authenticated(&state, &headers) {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    let tokens = state.hub.db().list_join_tokens().unwrap_or_default();
    Json(serde_json::json!({
        "tokens": tokens,
        "upgrade_command": format_upgrade_command(&state.public_url, state.self_signed_tls),
    }))
    .into_response()
}

#[derive(Deserialize)]
struct CreateJoinTokenReq {
    label: Option<String>,
    display_name: Option<String>,
    labels: Option<BTreeMap<String, String>>,
    public_endpoints: Option<Vec<String>>,
    max_uses: Option<u32>,
    ttl_minutes: Option<i64>,
}

async fn api_admin_create_join_token(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<CreateJoinTokenReq>,
) -> Response {
    if !is_authenticated(&state, &headers) {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    let ttl_secs = req.ttl_minutes.unwrap_or(30).saturating_mul(60);
    let max_uses = req.max_uses.unwrap_or(1);
    match state.hub.db().create_join_token(
        req.label.unwrap_or_default(),
        req.display_name,
        req.labels.unwrap_or_default(),
        req.public_endpoints.unwrap_or_default(),
        max_uses,
        ttl_secs,
    ) {
        Ok((plain, record)) => {
            let install_command =
                format_install_command(&state.public_url, &plain, state.self_signed_tls);
            let upgrade_command =
                format_upgrade_command(&state.public_url, state.self_signed_tls);
            Json(serde_json::json!({
                "token": plain,
                "record": record,
                "install_command": install_command,
                "upgrade_command": upgrade_command,
            }))
            .into_response()
        }
        Err(e) => json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
    }
}

async fn api_admin_revoke_join_token(
    State(state): State<AppState>,
    headers: HeaderMap,
    AxumPath(id): AxumPath<String>,
) -> Response {
    if !is_authenticated(&state, &headers) {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    match state.hub.db().revoke_join_token(&id) {
        Ok(ok) => Json(serde_json::json!({ "ok": ok })).into_response(),
        Err(e) => json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
    }
}

async fn api_admin_get_enrollment(
    State(state): State<AppState>,
    headers: HeaderMap,
    AxumPath(id): AxumPath<String>,
) -> Response {
    if !is_authenticated(&state, &headers) {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    match state.hub.db().get_enrollment(&id) {
        Ok(Some(row)) => Json(row).into_response(),
        Ok(None) => json_err(StatusCode::NOT_FOUND, "enrollment not found"),
        Err(e) => json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
    }
}

#[derive(Deserialize)]
struct DecideReq {
    approve: bool,
    display_name: Option<String>,
    labels: Option<BTreeMap<String, String>>,
    public_endpoints: Option<Vec<String>>,
}

async fn api_admin_decide_enrollment(
    State(state): State<AppState>,
    headers: HeaderMap,
    AxumPath(id): AxumPath<String>,
    Json(req): Json<DecideReq>,
) -> Response {
    if !is_authenticated(&state, &headers) {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    match state.hub.db().decide_enrollment(
        &id,
        req.approve,
        req.display_name,
        req.labels,
        req.public_endpoints,
    ) {
        Ok(maybe_node) => {
            if maybe_node.is_some() {
                state.hub.broadcast_directory_except(None).await;
            }
            Json(serde_json::json!({
                "ok": true,
                "node": maybe_node.map(AdminNodeDto::from)
            }))
            .into_response()
        }
        Err(e) => json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
    }
}

async fn api_admin_list_passkeys(State(state): State<AppState>, headers: HeaderMap) -> Response {
    if !is_authenticated(&state, &headers) {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    let passkeys = state.hub.db().list_passkeys().unwrap_or_default();
    Json(serde_json::json!({ "passkeys": passkeys })).into_response()
}

async fn api_admin_delete_passkey(
    State(state): State<AppState>,
    headers: HeaderMap,
    AxumPath(id): AxumPath<String>,
) -> Response {
    if !is_authenticated(&state, &headers) {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    match state.hub.db().delete_passkey(&id) {
        Ok(true) => Json(serde_json::json!({ "ok": true })).into_response(),
        Ok(false) => json_err(StatusCode::BAD_REQUEST, "cannot delete the last passkey"),
        Err(e) => json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
    }
}

async fn serve_spa(uri: Uri) -> Response {
    let path = uri.path().trim_start_matches('/');
    if !path.is_empty() {
        if let Some(file) = WebAssets::get(path) {
            let mime = mime_guess::from_path(path).first_or_octet_stream();
            return ([(axum::http::header::CONTENT_TYPE, mime.as_ref())], file.data)
                .into_response();
        }
    }
    match WebAssets::get("index.html") {
        Some(index) => (
            [(axum::http::header::CONTENT_TYPE, "text/html; charset=utf-8")],
            index.data,
        )
            .into_response(),
        None => (StatusCode::NOT_FOUND, "React UI not built (run npm run build in web/)")
            .into_response(),
    }
}

fn create_challenge(state: &AppState, kind: ChallengeKind) -> (String, String) {
    let mut id_raw = [0u8; 16];
    let mut ch_raw = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut id_raw);
    rand::thread_rng().fill_bytes(&mut ch_raw);
    let id = hex::encode(id_raw);
    let challenge = URL_SAFE_NO_PAD.encode(ch_raw);
    let now = Utc::now().timestamp();
    let mut map = state.challenges.lock().unwrap_or_else(|e| e.into_inner());
    map.retain(|_, v| v.expires_at > now);
    if map.len() >= 256 {
        // Evict oldest challenge to prevent unbounded DoS memory growth.
        if let Some(oldest) = map
            .iter()
            .min_by_key(|(_, v)| v.expires_at)
            .map(|(k, _)| k.clone())
        {
            map.remove(&oldest);
        }
    }
    map.insert(
        id.clone(),
        PendingChallenge {
            challenge: challenge.clone(),
            expires_at: now + 180,
            kind,
        },
    );
    (id, challenge)
}

fn take_challenge(state: &AppState, id: &str) -> Option<PendingChallenge> {
    let mut map = state.challenges.lock().unwrap_or_else(|e| e.into_inner());
    let ch = map.remove(id)?;
    if ch.expires_at > Utc::now().timestamp() {
        Some(ch)
    } else {
        None
    }
}

fn json_err(status: StatusCode, msg: &str) -> Response {
    (status, Json(serde_json::json!({ "error": msg }))).into_response()
}

fn extract_host_from_url(url: &str) -> String {
    let rest = url
        .strip_prefix("https://")
        .or_else(|| url.strip_prefix("http://"))
        .unwrap_or(url);
    let authority = rest.split('/').next().unwrap_or(rest);
    if authority.starts_with('[') {
        if let Some(end) = authority.rfind(']') {
            if end > 1 {
                return authority[1..end].to_string();
            }
        }
    }
    authority
        .split(':')
        .next()
        .unwrap_or("localhost")
        .to_string()
}

fn load_or_generate_certs(
    cfg: &RelayConfig,
    rp_id: &str,
    addr: SocketAddr,
) -> anyhow::Result<(Vec<CertificateDer<'static>>, PrivateKeyDer<'static>)> {
    if let (Some(cert_path), Some(key_path)) = (&cfg.tls_cert_pem, &cfg.tls_key_pem) {
        let cert_pem = std::fs::read(cert_path)?;
        let key_pem = std::fs::read(key_path)?;
        let certs = pem_to_certs(&cert_pem)?;
        let key = pem_to_key(&key_pem)?;
        return Ok((certs, key));
    }
    let sans = vec![
        rp_id.to_string(),
        "localhost".into(),
        "127.0.0.1".into(),
        addr.ip().to_string(),
    ];
    generate_self_signed_cert(sans).map_err(|e| anyhow::anyhow!(e))
}

fn pem_to_certs(pem: &[u8]) -> anyhow::Result<Vec<CertificateDer<'static>>> {
    let mut certs = Vec::new();
    let text = std::str::from_utf8(pem)?;
    let mut in_block = false;
    let mut b64 = String::new();
    for line in text.lines() {
        if line.contains("BEGIN CERTIFICATE") {
            in_block = true;
            b64.clear();
        } else if line.contains("END CERTIFICATE") {
            in_block = false;
            let der = base64::engine::general_purpose::STANDARD.decode(&b64)?;
            certs.push(CertificateDer::from(der));
        } else if in_block {
            b64.push_str(line.trim());
        }
    }
    anyhow::ensure!(!certs.is_empty(), "no certificates found in PEM");
    Ok(certs)
}

fn pem_to_key(pem: &[u8]) -> anyhow::Result<PrivateKeyDer<'static>> {
    let text = std::str::from_utf8(pem)?;
    let mut in_block = false;
    let mut kind = 0u8; // 1 = pkcs8, 2 = sec1, 3 = pkcs1 rsa
    let mut b64 = String::new();
    for line in text.lines() {
        if line.contains("BEGIN PRIVATE KEY") {
            in_block = true;
            kind = 1;
            b64.clear();
        } else if line.contains("BEGIN EC PRIVATE KEY") {
            in_block = true;
            kind = 2;
            b64.clear();
        } else if line.contains("BEGIN RSA PRIVATE KEY") {
            in_block = true;
            kind = 3;
            b64.clear();
        } else if line.contains("END PRIVATE KEY")
            || line.contains("END EC PRIVATE KEY")
            || line.contains("END RSA PRIVATE KEY")
        {
            in_block = false;
            let der = base64::engine::general_purpose::STANDARD.decode(&b64)?;
            match kind {
                1 => return Ok(PrivateKeyDer::Pkcs8(der.into())),
                2 => return Ok(PrivateKeyDer::Sec1(der.into())),
                3 => return Ok(PrivateKeyDer::Pkcs1(der.into())),
                _ => {}
            }
        } else if in_block {
            b64.push_str(line.trim());
        }
    }
    anyhow::bail!("no supported private key found in PEM")
}

#[cfg(test)]
mod tests {
    use super::*;
    use nyaterminal_crypto::NodeIdentity;
    use nyaterminal_proto::{AppMessage, Capabilities, LaneId, NodeInfo, Platform, RpcOp};
    use nyaterminal_transport::{connect_relay, CarrierKind, E2eeSession, RelayConnectConfig};
    use std::time::Duration;

    #[tokio::test]
    async fn wss_e2ee_blind_relay() {
        let tmp = std::env::temp_dir().join(format!(
            "nyaterminal-relay-test-{}",
            rand::random::<u64>()
        ));
        let db = RelayDb::open(&tmp.join("relay.sqlite")).unwrap();

        let alice = NodeIdentity::generate();
        let bob = NodeIdentity::generate();

        for (id, name, cap) in [
            (&alice, "iPhone-WSS", Capabilities { host: false, client: true }),
            (&bob, "Linux-WSS", Capabilities { host: true, client: false }),
        ] {
            db.approve_node_direct(&NodeInfo {
                node_id: id.node_id().clone(),
                display_name: name.into(),
                ed25519_pubkey: id.ed25519_pubkey(),
                x25519_pubkey: id.x25519_pubkey(),
                platform: Platform::Linux,
                capabilities: cap,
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

        let running = start_relay_server(
            db,
            RelayConfig {
                bind_addr: "127.0.0.1:0".parse().unwrap(),
                public_url: None,
                rp_id: Some("localhost".into()),
                enable_tls: true,
                tls_cert_pem: None,
                tls_key_pem: None,
                github_repo: None,
                daemon_version: None,
                download_base_url: None,
            },
        )
        .await
        .unwrap();
        let url = format!("https://127.0.0.1:{}", running.local_addr.port());

        let alice_conn = connect_relay(
            &alice,
            &RelayConnectConfig {
                relay_url: url.clone(),
                insecure_skip_tls_verify: true,
                capabilities: Capabilities { host: false, client: true },
                lan_endpoints: vec![],
            },
            Duration::from_secs(5),
        )
        .await
        .unwrap();
        assert_eq!(alice_conn.kind(), CarrierKind::RelayWss);

        let bob_conn = connect_relay(
            &bob,
            &RelayConnectConfig {
                relay_url: url,
                insecure_skip_tls_verify: true,
                capabilities: Capabilities { host: true, client: false },
                lan_endpoints: vec![],
            },
            Duration::from_secs(5),
        )
        .await
        .unwrap();
        assert_eq!(bob_conn.kind(), CarrierKind::RelayWss);

        let (pending, init_pkt) =
            E2eeSession::start_initiator(&alice, bob.node_id().clone(), bob.x25519_pubkey())
                .unwrap();
        alice_conn
            .send(&RelayWire::RelayEnvelope {
                src_node: alice.node_id().clone(),
                dst_node: bob.node_id().clone(),
                lane: LaneId::HANDSHAKE,
                payload: encode_wire(&init_pkt).unwrap(),
            })
            .await
            .unwrap();

        let bob_init = loop {
            match bob_conn.recv().await.unwrap() {
                RelayWire::RelayEnvelope { payload, .. } => break decode_wire(&payload).unwrap(),
                _ => continue,
            }
        };
        let (bob_e2ee, resp_pkt) =
            E2eeSession::accept_responder(&bob, bob_init, Some(alice.x25519_pubkey())).unwrap();
        bob_conn
            .send(&RelayWire::RelayEnvelope {
                src_node: bob.node_id().clone(),
                dst_node: alice.node_id().clone(),
                lane: LaneId::HANDSHAKE,
                payload: encode_wire(&resp_pkt).unwrap(),
            })
            .await
            .unwrap();

        let alice_resp = loop {
            match alice_conn.recv().await.unwrap() {
                RelayWire::RelayEnvelope { payload, .. } => break decode_wire(&payload).unwrap(),
                _ => continue,
            }
        };
        let alice_e2ee = pending.finish(alice_resp).unwrap();

        let sealed = alice_e2ee
            .seal(
                LaneId::CONTROL,
                AppMessage::RpcRequest {
                    req_id: 42,
                    op: RpcOp::Ping,
                },
            )
            .unwrap();
        alice_conn
            .send(&RelayWire::RelayEnvelope {
                src_node: alice.node_id().clone(),
                dst_node: bob.node_id().clone(),
                lane: LaneId::CONTROL,
                payload: encode_wire(&sealed).unwrap(),
            })
            .await
            .unwrap();

        let bob_cipher = loop {
            match bob_conn.recv().await.unwrap() {
                RelayWire::RelayEnvelope { payload, .. } => break decode_wire(&payload).unwrap(),
                _ => continue,
            }
        };
        let msgs = bob_e2ee.open(bob_cipher).unwrap();
        assert_eq!(msgs.len(), 1);
        assert!(matches!(
            msgs[0].1,
            AppMessage::RpcRequest {
                req_id: 42,
                op: RpcOp::Ping
            }
        ));

        running.shutdown();
        let _ = std::fs::remove_dir_all(tmp);
    }

    #[tokio::test]
    async fn protocol_version_mismatch_is_rejected_and_install_script_pins_version() {
        let tmp = std::env::temp_dir().join(format!(
            "nyaterminal-relay-ver-test-{}",
            rand::random::<u64>()
        ));
        let db = RelayDb::open(&tmp.join("relay.sqlite")).unwrap();
        let hub = RelayHub::new(db.clone());

        let node = NodeIdentity::generate();
        db.approve_node_direct(&NodeInfo {
            node_id: node.node_id().clone(),
            display_name: "ver-host".into(),
            ed25519_pubkey: node.ed25519_pubkey(),
            x25519_pubkey: node.x25519_pubkey(),
            platform: Platform::Linux,
            capabilities: Capabilities {
                host: true,
                client: false,
            },
            online: false,
            last_seen_unix: 0,
            lan_endpoints: vec![],
            public_endpoints: vec![],
            labels: BTreeMap::new(),
            relay_carrier: None,
            version: None,
        })
        .unwrap();

        let ts = Utc::now().timestamp();
        let sig = node.sign(&nyaterminal_crypto::auth_hello_sign_payload(
            node.node_id(),
            &node.ed25519_pubkey(),
            &node.x25519_pubkey(),
            ts,
        ));
        let bad_hello = RelayWire::AuthHello {
            protocol_version: PROTOCOL_VERSION + 42,
            node_id: node.node_id().clone(),
            ed25519_pubkey: node.ed25519_pubkey(),
            x25519_pubkey: node.x25519_pubkey(),
            timestamp: ts,
            signature: sig,
            lan_endpoints: vec![],
            capabilities: Capabilities {
                host: true,
                client: false,
            },
            platform: Platform::Linux,
            carrier: "wss".into(),
            version: "9.9.9".into(),
        };
        let queue = Arc::new(PriorityQueue::<Vec<u8>>::new());
        let shutdown = Arc::new(tokio::sync::Notify::new());
        let sink = Arc::new(NodeCarrierSink::new(queue, shutdown));
        let err = hub
            .authenticate_and_register(bad_hello, sink)
            .await
            .err()
            .expect("mismatched protocol_version must be rejected");
        assert!(
            err.contains("protocol version mismatch"),
            "unexpected error: {err}"
        );

        let running = start_relay_server(
            db,
            RelayConfig {
                bind_addr: "127.0.0.1:0".parse().unwrap(),
                public_url: Some("https://relay.example.test".into()),
                rp_id: Some("relay.example.test".into()),
                enable_tls: false,
                tls_cert_pem: None,
                tls_key_pem: None,
                github_repo: Some("octo/nyaterminal".into()),
                daemon_version: Some("0.9.1".into()),
                download_base_url: None,
            },
        )
        .await
        .unwrap();
        let base = format!("http://127.0.0.1:{}", running.local_addr.port());
        let client = reqwest::Client::new();

        let ver: RelayVersionInfo = client
            .get(format!("{base}/api/version"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(ver.relay_version, format!("v{APP_VERSION}"));
        assert_eq!(ver.recommended_daemon_version, "v0.9.1");
        assert_eq!(ver.protocol_version, PROTOCOL_VERSION);
        assert_eq!(ver.github_repo, "octo/nyaterminal");
        assert_eq!(
            ver.download_base_url,
            "https://github.com/octo/nyaterminal/releases/download"
        );

        let script = client
            .get(format!("{base}/install.sh"))
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap();
        assert!(script.contains("RELAY_URL='https://relay.example.test'"));
        assert!(script.contains("DEFAULT_VERSION='v0.9.1'"));
        assert!(script.contains("GITHUB_REPO='octo/nyaterminal'"));
        assert!(script.contains("DEFAULT_INSECURE='0'"));

        running.shutdown();
        let _ = std::fs::remove_dir_all(tmp);
    }
}

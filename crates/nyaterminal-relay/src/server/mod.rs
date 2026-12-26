pub mod admin_api;
pub mod enroll;
pub mod install_script;
pub mod security;
pub mod tls;
pub mod webauthn_api;
pub mod ws;

pub use install_script::{format_install_command, format_upgrade_command};

use crate::db::RelayDb;
use crate::hub::RelayHub;
use crate::self_update::RELAY_VERSION;
use axum::extract::{DefaultBodyLimit, State};
use axum::http::header::{CACHE_CONTROL, CONTENT_TYPE};
use axum::http::{StatusCode, Uri};
use axum::middleware;
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, patch, post};
use axum::{Json, Router};
use install_script::{
    VerifiedHostManifestCache, serve_install_script, spawn_manifest_prefetch_task,
};
use ipnet::IpNet;
use nyaterminal_proto::{
    DEFAULT_CNB_REPO, DEFAULT_GITHUB_REPO, MIN_SUPPORTED_PROTOCOL_VERSION, PROTOCOL_VERSION,
    RelayVersionInfo, UpdateSource,
};
use nyaterminal_transport::{
    build_rustls_server_config, ensure_crypto_provider, normalize_relay_host,
};
use rust_embed::RustEmbed;
use security::{
    IpRateLimiter, csrf_middleware, parse_public_url_parts, security_headers_middleware,
};
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tls::{load_or_generate_certs, serve_http_axum, serve_tls_axum};
use tokio::net::TcpListener;
use tokio_util::sync::CancellationToken;
use tracing::{info, warn};
use webauthn_api::ChallengePool;

const MAX_HTTP_JSON_BODY_BYTES: usize = 64 * 1024;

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
    /// Default update source injected into `/install.sh` and `/api/version` (`auto`, `github`, `cnb`, or custom URL).
    pub default_update_source: Option<UpdateSource>,
    /// Reverse proxy CIDRs permitted to supply `X-Forwarded-For` / `X-Real-IP`.
    pub trusted_proxies: Vec<IpNet>,
    /// If true, WebAuthn falls back to `userVerification: preferred` instead of requiring UV (0x04).
    pub allow_uv_preferred: bool,
    /// Optional separate localhost/internal bind address exposing Prometheus `/metrics`.
    pub metrics_bind: Option<SocketAddr>,
    /// Additional trusted Ed25519 release public keys (hex) for `/install.sh` manifest verification.
    pub trusted_release_pubkeys: Vec<String>,
    /// Disable background release manifest prefetching (useful in air-gapped environments & tests).
    pub disable_manifest_prefetch: bool,
}

impl Default for RelayConfig {
    fn default() -> Self {
        Self {
            bind_addr: "127.0.0.1:0".parse().expect("valid default bind"),
            public_url: None,
            rp_id: None,
            enable_tls: false,
            tls_cert_pem: None,
            tls_key_pem: None,
            default_update_source: None,
            trusted_proxies: Vec::new(),
            allow_uv_preferred: false,
            metrics_bind: None,
            trusted_release_pubkeys: Vec::new(),
            disable_manifest_prefetch: false,
        }
    }
}

#[derive(Clone)]
pub struct AppState {
    pub hub: RelayHub,
    pub public_url: String,
    pub has_explicit_public_url: bool,
    pub public_origin: String,
    pub rp_id: String,
    pub accepted_hosts: Vec<String>,
    pub relay_port: u16,
    pub secure_cookie: bool,
    pub self_signed_tls: bool,
    pub allow_uv_preferred: bool,
    pub default_update_source: UpdateSource,
    pub github_repo: String,
    pub cnb_repo: String,
    pub trusted_proxies: Arc<Vec<IpNet>>,
    pub bootstrap_challenges: Arc<ChallengePool<()>>,
    pub add_passkey_challenges: Arc<ChallengePool<String>>,
    pub login_challenges: Arc<ChallengePool<()>>,
    pub enroll_limiter: Arc<IpRateLimiter>,
    pub token_failure_limiter: Arc<IpRateLimiter>,
    pub auth_limiter: Arc<IpRateLimiter>,
    pub manifest_cache: Arc<VerifiedHostManifestCache>,
    pub shutdown: CancellationToken,
    pub started_at: Instant,
}

pub struct RunningRelay {
    pub local_addr: SocketAddr,
    pub metrics_addr: Option<SocketAddr>,
    pub hub: RelayHub,
    pub bootstrap_token: Option<String>,
    shutdown: CancellationToken,
    tasks: Vec<tokio::task::JoinHandle<()>>,
}

impl RunningRelay {
    pub fn shutdown(self) {
        self.shutdown.cancel();
        for t in self.tasks {
            t.abort();
        }
    }
}

pub async fn start_relay_server(db: RelayDb, cfg: RelayConfig) -> anyhow::Result<RunningRelay> {
    ensure_crypto_provider();
    if cfg.tls_cert_pem.is_some() != cfg.tls_key_pem.is_some() {
        anyhow::bail!("both --tls-cert and --tls-key must be specified together");
    }

    let bootstrap_token = db.ensure_bootstrap_token()?;
    let hub = RelayHub::new(db.clone());
    let manifest_cache = VerifiedHostManifestCache::load_from_db(&db);

    let tcp_listener = TcpListener::bind(cfg.bind_addr).await?;
    let actual_addr = tcp_listener.local_addr()?;

    let has_explicit_public_url = cfg.public_url.is_some();
    let public_url = cfg.public_url.clone().unwrap_or_else(|| {
        let scheme = if cfg.enable_tls { "https" } else { "http" };
        let host = if actual_addr.ip().is_unspecified() {
            cfg.rp_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(|s| s.to_ascii_lowercase())
                .unwrap_or_else(|| "localhost".to_string())
        } else if actual_addr.ip().is_ipv6() {
            format!("[{}]", actual_addr.ip())
        } else {
            actual_addr.ip().to_string()
        };
        format!("{scheme}://{host}:{}", actual_addr.port())
    });
    let public_url = public_url.trim_end_matches('/').to_string();
    let (public_origin, parsed_rp_host, public_relay_host) = parse_public_url_parts(&public_url);

    let rp_id = cfg
        .rp_id
        .clone()
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
        .unwrap_or(parsed_rp_host);

    let mut accepted_hosts = Vec::new();
    if let Some(h) = public_relay_host {
        accepted_hosts.push(h);
    }
    let local_norm = normalize_relay_host(
        &actual_addr.ip().to_string(),
        actual_addr.port(),
        cfg.enable_tls,
    );
    if !accepted_hosts.iter().any(|h| h == &local_norm) {
        accepted_hosts.push(local_norm);
    }

    let default_update_source = cfg
        .default_update_source
        .clone()
        .or_else(|| {
            std::env::var("NYATERMINAL_UPDATE_SOURCE")
                .ok()
                .and_then(|s| UpdateSource::parse_str(&s).ok())
        })
        .unwrap_or(UpdateSource::Auto);

    let github_repo = std::env::var("NYATERMINAL_GITHUB_REPO")
        .ok()
        .map(|s| s.trim().trim_matches('/').to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| DEFAULT_GITHUB_REPO.to_string());

    let cnb_repo = std::env::var("NYATERMINAL_CNB_REPO")
        .ok()
        .map(|s| s.trim().trim_matches('/').to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| DEFAULT_CNB_REPO.to_string());

    let self_signed_tls = cfg.enable_tls && cfg.tls_cert_pem.is_none();
    let shutdown = CancellationToken::new();

    let state = AppState {
        hub: hub.clone(),
        public_url,
        has_explicit_public_url,
        public_origin,
        rp_id: rp_id.clone(),
        accepted_hosts,
        relay_port: actual_addr.port(),
        secure_cookie: cfg.enable_tls
            || cfg
                .public_url
                .as_deref()
                .is_some_and(|u| u.starts_with("https://")),
        self_signed_tls,
        allow_uv_preferred: cfg.allow_uv_preferred,
        default_update_source: default_update_source.clone(),
        github_repo,
        cnb_repo,
        trusted_proxies: Arc::new(cfg.trusted_proxies.clone()),
        bootstrap_challenges: Arc::new(ChallengePool::new(32)),
        add_passkey_challenges: Arc::new(ChallengePool::new(64)),
        login_challenges: Arc::new(ChallengePool::new(64)),
        enroll_limiter: Arc::new(IpRateLimiter::new(Duration::from_secs(60), 15, 4096)),
        token_failure_limiter: Arc::new(IpRateLimiter::new(Duration::from_secs(60), 10, 4096)),
        auth_limiter: Arc::new(IpRateLimiter::new(Duration::from_secs(60), 30, 4096)),
        manifest_cache: manifest_cache.clone(),
        shutdown: shutdown.clone(),
        started_at: Instant::now(),
    };

    let mut tasks = hub.spawn_background_tasks(shutdown.clone());

    if !cfg.disable_manifest_prefetch {
        tasks.push(spawn_manifest_prefetch_task(
            db.clone(),
            manifest_cache,
            default_update_source,
            cfg.trusted_release_pubkeys.clone(),
            shutdown.clone(),
        ));
    }

    let metrics_addr = if let Some(mbind) = cfg.metrics_bind {
        let m_listener = TcpListener::bind(mbind).await?;
        let m_actual = m_listener.local_addr()?;
        let m_state = state.clone();
        let m_shutdown = shutdown.clone();
        let m_router = Router::new()
            .route("/metrics", get(serve_metrics))
            .route("/healthz", get(api_healthz))
            .with_state(m_state);
        info!(
            "Relay metrics listener bound on http://{}/metrics",
            m_actual
        );
        tasks.push(tokio::spawn(async move {
            if let Err(e) = axum::serve(m_listener, m_router)
                .with_graceful_shutdown(m_shutdown.cancelled_owned())
                .await
            {
                warn!("metrics listener exited: {e}");
            }
        }));
        Some(m_actual)
    } else {
        None
    };

    let router = build_router(state);

    if cfg.enable_tls {
        let (certs, key) = load_or_generate_certs(&cfg, &rp_id, actual_addr)?;
        let tls_server = build_rustls_server_config(certs, key).map_err(|e| anyhow::anyhow!(e))?;
        let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(tls_server));
        let tls_shutdown = shutdown.clone();
        info!("HTTPS + WSS relay listening on https://{}", actual_addr);
        tasks.push(tokio::spawn(async move {
            serve_tls_axum(tcp_listener, acceptor, router, tls_shutdown).await;
        }));
    } else {
        let http_shutdown = shutdown.clone();
        info!("HTTP + WS relay listening on http://{}", actual_addr);
        tasks.push(tokio::spawn(async move {
            serve_http_axum(tcp_listener, router, http_shutdown).await;
        }));
    }

    Ok(RunningRelay {
        local_addr: actual_addr,
        metrics_addr,
        hub,
        bootstrap_token,
        shutdown,
        tasks,
    })
}

fn build_router(state: AppState) -> Router {
    Router::new()
        .route("/healthz", get(api_healthz))
        .route("/ws/relay", get(ws::ws_relay_handler))
        .route("/install.sh", get(serve_install_script))
        .route("/api/version", get(api_version))
        .route("/api/enroll", post(enroll::api_enroll))
        .route("/api/enroll/token", post(enroll::api_enroll_token))
        .route("/api/enroll/{id}/status", get(enroll::api_enroll_status))
        .route("/api/admin/state", get(admin_api::api_admin_state))
        .route("/api/admin/logout", post(admin_api::api_admin_logout))
        .route(
            "/api/webauthn/register/start",
            post(webauthn_api::api_webauthn_reg_start),
        )
        .route(
            "/api/webauthn/register/finish",
            post(webauthn_api::api_webauthn_reg_finish),
        )
        .route(
            "/api/webauthn/login/start",
            post(webauthn_api::api_webauthn_login_start),
        )
        .route(
            "/api/webauthn/login/finish",
            post(webauthn_api::api_webauthn_login_finish),
        )
        .route("/api/admin/nodes", get(admin_api::api_admin_nodes))
        .route(
            "/api/admin/nodes/{id}",
            patch(admin_api::api_admin_update_node),
        )
        .route(
            "/api/admin/nodes/{id}",
            delete(admin_api::api_admin_revoke_node),
        )
        .route(
            "/api/admin/join-tokens",
            get(admin_api::api_admin_list_join_tokens),
        )
        .route(
            "/api/admin/join-tokens",
            post(admin_api::api_admin_create_join_token),
        )
        .route(
            "/api/admin/join-tokens/{id}",
            delete(admin_api::api_admin_revoke_join_token),
        )
        .route(
            "/api/admin/enrollments/{id}",
            get(admin_api::api_admin_get_enrollment),
        )
        .route(
            "/api/admin/enrollments/{id}/decide",
            post(admin_api::api_admin_decide_enrollment),
        )
        .route(
            "/api/admin/passkeys",
            get(admin_api::api_admin_list_passkeys),
        )
        .route(
            "/api/admin/passkeys/{id}",
            delete(admin_api::api_admin_delete_passkey),
        )
        .fallback(serve_spa)
        .layer(DefaultBodyLimit::max(MAX_HTTP_JSON_BODY_BYTES))
        .layer(middleware::from_fn_with_state(
            state.clone(),
            csrf_middleware,
        ))
        .layer(middleware::from_fn_with_state(
            state.clone(),
            security_headers_middleware,
        ))
        .with_state(state)
}

async fn api_healthz() -> Response {
    Json(serde_json::json!({ "ok": true })).into_response()
}

async fn api_version(State(state): State<AppState>) -> Response {
    Json(RelayVersionInfo {
        relay_version: RELAY_VERSION.to_string(),
        protocol_version: PROTOCOL_VERSION,
        min_protocol_version: MIN_SUPPORTED_PROTOCOL_VERSION,
        default_update_source: state.default_update_source.clone(),
    })
    .into_response()
}

async fn serve_metrics(State(state): State<AppState>) -> Response {
    let online = state.hub.online_count().await;
    let approved = state
        .hub
        .db()
        .blocking(|db| db.count_approved_nodes())
        .await
        .unwrap_or(0);
    let uptime = state.started_at.elapsed().as_secs();
    let body = format!(
        "# HELP nyaterminal_relay_online_nodes Number of nodes currently connected via WSS\n\
         # TYPE nyaterminal_relay_online_nodes gauge\n\
         nyaterminal_relay_online_nodes {online}\n\
         # HELP nyaterminal_relay_approved_nodes Total approved nodes in SQLite\n\
         # TYPE nyaterminal_relay_approved_nodes gauge\n\
         nyaterminal_relay_approved_nodes {approved}\n\
         # HELP nyaterminal_relay_uptime_seconds Seconds since relay server start\n\
         # TYPE nyaterminal_relay_uptime_seconds counter\n\
         nyaterminal_relay_uptime_seconds {uptime}\n"
    );
    (
        [(CONTENT_TYPE, "text/plain; version=0.0.4; charset=utf-8")],
        body,
    )
        .into_response()
}

async fn serve_spa(uri: Uri) -> Response {
    let path = uri.path().trim_start_matches('/');
    if !path.is_empty()
        && let Some(file) = WebAssets::get(path)
    {
        let mime = mime_guess::from_path(path).first_or_octet_stream();
        let cache = if path.starts_with("assets/") {
            "public, max-age=31536000, immutable"
        } else {
            "no-cache"
        };
        return (
            [(CONTENT_TYPE, mime.as_ref()), (CACHE_CONTROL, cache)],
            file.data,
        )
            .into_response();
    }
    match WebAssets::get("index.html") {
        Some(index) => (
            [
                (CONTENT_TYPE, "text/html; charset=utf-8"),
                (CACHE_CONTROL, "no-cache"),
            ],
            index.data,
        )
            .into_response(),
        None => (
            StatusCode::NOT_FOUND,
            "React UI not built (run npm run build in web/)",
        )
            .into_response(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::hub::{NodeCarrierSink, RELAY_NODE_QUEUE_BUDGETS};
    use chrono::Utc;
    use nyaterminal_crypto::NodeIdentity;
    use nyaterminal_proto::{
        AppMessage, Capabilities, LaneId, NodeInfo, Platform, RelayWire, RpcOp, decode_wire,
        encode_wire,
    };
    use nyaterminal_transport::{
        CarrierKind, E2eeSession, PriorityQueue, RelayConnectConfig, connect_relay,
    };
    use std::collections::BTreeMap;

    #[tokio::test]
    async fn wss_e2ee_v4_blind_relay_and_security_headers() {
        let tmp =
            std::env::temp_dir().join(format!("nyaterminal-relay-test-{}", ulid::Ulid::new()));
        let db = RelayDb::open(&tmp.join("relay.sqlite")).unwrap();

        let alice = NodeIdentity::generate();
        let bob = NodeIdentity::generate();

        for (id, name, cap) in [
            (
                &alice,
                "iPhone-WSS",
                Capabilities {
                    host: false,
                    client: true,
                },
            ),
            (
                &bob,
                "Linux-WSS",
                Capabilities {
                    host: true,
                    client: false,
                },
            ),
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
                rp_id: Some("localhost".into()),
                enable_tls: true,
                disable_manifest_prefetch: true,
                ..RelayConfig::default()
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
                capabilities: Capabilities {
                    host: false,
                    client: true,
                },
                lan_endpoints: vec![],
                node_version: "0.4.0".into(),
            },
            Duration::from_secs(5),
        )
        .await
        .unwrap();
        assert_eq!(alice_conn.kind(), CarrierKind::RelayWss);
        assert_eq!(alice_conn.negotiated_protocol_version(), PROTOCOL_VERSION);

        let bob_conn = connect_relay(
            &bob,
            &RelayConnectConfig {
                relay_url: url.clone(),
                insecure_skip_tls_verify: true,
                capabilities: Capabilities {
                    host: true,
                    client: false,
                },
                lan_endpoints: vec![],
                node_version: "0.4.0".into(),
            },
            Duration::from_secs(5),
        )
        .await
        .unwrap();
        assert_eq!(bob_conn.kind(), CarrierKind::RelayWss);
        assert_eq!(bob_conn.negotiated_protocol_version(), PROTOCOL_VERSION);

        // Capability escalation check: Alice (client-only) claiming host=true must be rejected!
        let escalation_res = connect_relay(
            &alice,
            &RelayConnectConfig {
                relay_url: url.clone(),
                insecure_skip_tls_verify: true,
                capabilities: Capabilities {
                    host: true,
                    client: true,
                },
                lan_endpoints: vec![],
                node_version: "0.4.0".into(),
            },
            Duration::from_secs(5),
        )
        .await;
        assert!(
            escalation_res.is_err(),
            "capability self-escalation must be rejected"
        );

        // E2EE v4 handshake + encrypted RPC through blind WSS relay
        let (pending, init_pkt) =
            E2eeSession::start_initiator_v4(&alice, bob.node_id().clone(), bob.x25519_pubkey())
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
        let msgs = bob_e2ee.open_on_lane(LaneId::CONTROL, bob_cipher).unwrap();
        assert_eq!(msgs.len(), 1);
        assert!(matches!(
            msgs[0].1,
            AppMessage::RpcRequest {
                req_id: 42,
                op: RpcOp::Ping
            }
        ));

        // Verify unauthenticated /api/admin/state hides sensitive metadata and returns security headers.
        let http = reqwest::Client::builder()
            .danger_accept_invalid_certs(true)
            .build()
            .unwrap();
        let st_resp = http
            .get(format!("{url}/api/admin/state"))
            .send()
            .await
            .unwrap();
        assert_eq!(st_resp.headers().get("x-frame-options").unwrap(), "DENY");
        assert_eq!(
            st_resp.headers().get("x-content-type-options").unwrap(),
            "nosniff"
        );
        assert_eq!(st_resp.headers().get("cache-control").unwrap(), "no-store");
        assert!(st_resp.headers().get("strict-transport-security").is_some());
        let st_json: serde_json::Value = st_resp.json().await.unwrap();
        assert_eq!(st_json["authenticated"], false);
        assert!(st_json.get("public_url").is_none());
        assert!(st_json.get("total_nodes").is_none());

        // Cross-origin POST to /api/webauthn/login/start must be rejected with 403!
        let csrf_resp = http
            .post(format!("{url}/api/webauthn/login/start"))
            .header("Origin", "https://evil.example.com")
            .json(&serde_json::json!({}))
            .send()
            .await
            .unwrap();
        assert_eq!(csrf_resp.status(), StatusCode::FORBIDDEN);

        running.shutdown();
        let _ = std::fs::remove_dir_all(tmp);
    }

    #[tokio::test]
    async fn protocol_version_mismatch_v3_replay_and_install_script() {
        let tmp =
            std::env::temp_dir().join(format!("nyaterminal-relay-ver-test-{}", ulid::Ulid::new()));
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
            signature: sig.clone(),
            lan_endpoints: vec![],
            capabilities: Capabilities {
                host: true,
                client: false,
            },
            platform: Platform::Linux,
            carrier: "wss".into(),
            version: "9.9.9".into(),
        };
        let sink = Arc::new(NodeCarrierSink::new(
            Arc::new(PriorityQueue::with_byte_budgets(RELAY_NODE_QUEUE_BUDGETS)),
            CancellationToken::new(),
        ));
        let err = hub
            .authenticate_and_register(bad_hello, None, &[], sink)
            .await
            .err()
            .expect("mismatched protocol_version must be rejected");
        assert!(
            err.contains("protocol version mismatch"),
            "unexpected error: {err}"
        );

        // Valid v3 AuthHello succeeds once, then replaying the exact same signature fails!
        let v3_hello = RelayWire::AuthHello {
            protocol_version: 3,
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
            version: "0.3.5".into(),
        };
        let sink1 = Arc::new(NodeCarrierSink::new(
            Arc::new(PriorityQueue::with_byte_budgets(RELAY_NODE_QUEUE_BUDGETS)),
            CancellationToken::new(),
        ));
        let ok = hub
            .authenticate_and_register(v3_hello.clone(), None, &[], sink1)
            .await
            .unwrap();
        assert_eq!(ok.negotiated_proto, 3);
        let sink2 = Arc::new(NodeCarrierSink::new(
            Arc::new(PriorityQueue::with_byte_budgets(RELAY_NODE_QUEUE_BUDGETS)),
            CancellationToken::new(),
        ));
        let replay_err = hub
            .authenticate_and_register(v3_hello, None, &[], sink2)
            .await
            .err()
            .expect("replayed v3 AuthHello must be rejected");
        assert!(replay_err.contains("replayed"));

        let running = start_relay_server(
            db,
            RelayConfig {
                bind_addr: "127.0.0.1:0".parse().unwrap(),
                public_url: Some("https://relay.example.test".into()),
                rp_id: Some("relay.example.test".into()),
                enable_tls: false,
                default_update_source: Some(UpdateSource::Cnb),
                metrics_bind: Some("127.0.0.1:0".parse().unwrap()),
                disable_manifest_prefetch: true,
                ..RelayConfig::default()
            },
        )
        .await
        .unwrap();
        let base = format!("http://127.0.0.1:{}", running.local_addr.port());
        let client = reqwest::Client::new();

        let health: serde_json::Value = client
            .get(format!("{base}/healthz"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(health["ok"], true);

        let metrics_base = format!("http://127.0.0.1:{}", running.metrics_addr.unwrap().port());
        let metrics = client
            .get(format!("{metrics_base}/metrics"))
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap();
        assert!(metrics.contains("nyaterminal_relay_approved_nodes 1"));

        let ver: RelayVersionInfo = client
            .get(format!("{base}/api/version"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(ver.relay_version, RELAY_VERSION);
        assert_eq!(ver.protocol_version, PROTOCOL_VERSION);
        assert_eq!(ver.min_protocol_version, MIN_SUPPORTED_PROTOCOL_VERSION);
        assert_eq!(ver.default_update_source, UpdateSource::Cnb);

        let script = client
            .get(format!("{base}/install.sh"))
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap();
        assert!(script.contains("RELAY_URL='https://relay.example.test'"));
        assert!(script.contains("DEFAULT_UPDATE_SOURCE='cnb'"));
        assert!(script.contains("DEFAULT_RELAY_INSECURE='0'"));

        // Verify /api/enroll/token rejects client capability escalation (403 Forbidden)
        let (join_tok, _) = running
            .hub
            .db()
            .create_join_token("test".into(), None, BTreeMap::new(), vec![], 1, 3600)
            .unwrap();
        let attacker = NodeIdentity::generate();
        let esc_resp = client
            .post(format!("{base}/api/enroll/token"))
            .json(&nyaterminal_proto::TokenEnrollRequest {
                token: join_tok.clone(),
                node_id: attacker.node_id().clone(),
                display_name: "attacker".into(),
                ed25519_pubkey_hex: hex::encode(attacker.ed25519_pubkey()),
                x25519_pubkey_hex: hex::encode(attacker.x25519_pubkey()),
                platform: Platform::Linux,
                capabilities: Capabilities {
                    host: true,
                    client: true,
                },
                version: Some("0.4.0".into()),
                timestamp_unix: None,
                pop_signature_hex: None,
            })
            .send()
            .await
            .unwrap();
        assert_eq!(esc_resp.status(), StatusCode::FORBIDDEN);

        // Legitimate host-only enrollment with valid PoP succeeds!
        let ts_now = Utc::now().timestamp();
        let tok_sha: [u8; 32] = {
            use sha2::{Digest, Sha256};
            Sha256::digest(join_tok.as_bytes()).into()
        };
        let pop_sig = attacker.sign_enroll_pop(ts_now, Some(&tok_sha));
        let ok_resp = client
            .post(format!("{base}/api/enroll/token"))
            .json(&nyaterminal_proto::TokenEnrollRequest {
                token: join_tok,
                node_id: attacker.node_id().clone(),
                display_name: "legit-host".into(),
                ed25519_pubkey_hex: hex::encode(attacker.ed25519_pubkey()),
                x25519_pubkey_hex: hex::encode(attacker.x25519_pubkey()),
                platform: Platform::Linux,
                capabilities: Capabilities {
                    host: true,
                    client: false,
                },
                version: Some("0.4.0".into()),
                timestamp_unix: Some(ts_now),
                pop_signature_hex: Some(pop_sig),
            })
            .send()
            .await
            .unwrap();
        assert_eq!(ok_resp.status(), StatusCode::OK);

        running.shutdown();
        let _ = std::fs::remove_dir_all(tmp);
    }
}

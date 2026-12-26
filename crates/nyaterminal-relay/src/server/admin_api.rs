use super::AppState;
use super::install_script::{format_install_command, format_upgrade_command};
use super::security::{
    extract_session_token, is_authenticated, json_err, make_clear_session_cookie,
};
use crate::db::DecideEnrollmentError;
use crate::self_update::RELAY_VERSION;
use axum::Json;
use axum::extract::{Path as AxumPath, State};
use axum::http::header::SET_COOKIE;
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use nyaterminal_crypto::{dual_pubkey_fingerprint, pubkey_fingerprint};
use nyaterminal_proto::{MIN_SUPPORTED_PROTOCOL_VERSION, NodeId, NodeInfo, PROTOCOL_VERSION};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

#[derive(Serialize)]
pub struct AdminNodeDto {
    node_id: String,
    display_name: String,
    fingerprint: String,
    dual_fingerprint: String,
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

impl From<NodeInfo> for AdminNodeDto {
    fn from(n: NodeInfo) -> Self {
        Self {
            node_id: n.node_id.0,
            display_name: n.display_name,
            fingerprint: pubkey_fingerprint(&n.ed25519_pubkey),
            dual_fingerprint: dual_pubkey_fingerprint(&n.ed25519_pubkey, &n.x25519_pubkey),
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

pub async fn api_admin_state(State(state): State<AppState>, headers: HeaderMap) -> Response {
    let initialized = state
        .hub
        .db()
        .blocking(|db| db.is_initialized())
        .await
        .unwrap_or(false);
    let authenticated = is_authenticated(&state, &headers).await;

    // Unauthenticated callers receive ONLY the minimal state required to render login/bootstrap.
    if !authenticated {
        return Json(serde_json::json!({
            "initialized": initialized,
            "authenticated": false,
            "allow_uv_preferred": state.allow_uv_preferred,
        }))
        .into_response();
    }

    let online_nodes = state.hub.online_count().await;
    let total_nodes = state
        .hub
        .db()
        .blocking(|db| db.count_approved_nodes())
        .await
        .unwrap_or(0);
    Json(serde_json::json!({
        "initialized": initialized,
        "authenticated": true,
        "allow_uv_preferred": state.allow_uv_preferred,
        "rp_id": state.rp_id,
        "public_url": state.public_url,
        "relay_port": state.relay_port,
        "self_signed_tls": state.self_signed_tls,
        "relay_version": RELAY_VERSION,
        "protocol_version": PROTOCOL_VERSION,
        "min_protocol_version": MIN_SUPPORTED_PROTOCOL_VERSION,
        "default_update_source": state.default_update_source.as_config_str(),
        "upgrade_command": format_upgrade_command(&state.public_url, state.self_signed_tls),
        "online_nodes": online_nodes,
        "total_nodes": total_nodes,
    }))
    .into_response()
}

pub async fn api_admin_logout(State(state): State<AppState>, headers: HeaderMap) -> Response {
    if let Some(tok) = extract_session_token(&headers) {
        let _ = state
            .hub
            .db()
            .blocking(move |db| db.delete_admin_session(&tok))
            .await;
    }
    let clear = make_clear_session_cookie(state.secure_cookie);
    let mut resp = Json(serde_json::json!({ "ok": true })).into_response();
    if let Ok(val) = clear.parse() {
        resp.headers_mut().insert(SET_COOKIE, val);
    }
    resp
}

pub async fn api_admin_nodes(State(state): State<AppState>, headers: HeaderMap) -> Response {
    if !is_authenticated(&state, &headers).await {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    let nodes: Vec<AdminNodeDto> = state
        .hub
        .build_directory()
        .await
        .into_iter()
        .map(AdminNodeDto::from)
        .collect();
    let pending = state
        .hub
        .db()
        .blocking(|db| db.list_pending_enrollments())
        .await
        .unwrap_or_default();
    Json(serde_json::json!({ "nodes": nodes, "pending": pending })).into_response()
}

#[derive(Deserialize)]
pub struct UpdateNodeReq {
    display_name: Option<String>,
    public_endpoints: Option<Vec<String>>,
    labels: Option<BTreeMap<String, String>>,
}

pub async fn api_admin_update_node(
    State(state): State<AppState>,
    headers: HeaderMap,
    AxumPath(id): AxumPath<String>,
    Json(req): Json<UpdateNodeReq>,
) -> Response {
    if !is_authenticated(&state, &headers).await {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    let node_id = NodeId(id);
    match state
        .hub
        .db()
        .blocking(move |db| {
            db.update_node_config(&node_id, req.display_name, req.public_endpoints, req.labels)
        })
        .await
    {
        Ok(Some(node)) => {
            state.hub.schedule_directory_broadcast().await;
            Json(serde_json::json!({ "node": AdminNodeDto::from(node) })).into_response()
        }
        Ok(None) => json_err(StatusCode::NOT_FOUND, "node not found"),
        Err(e) => json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
    }
}

pub async fn api_admin_revoke_node(
    State(state): State<AppState>,
    headers: HeaderMap,
    AxumPath(id): AxumPath<String>,
) -> Response {
    if !is_authenticated(&state, &headers).await {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    let ok = state.hub.revoke_and_kick(&NodeId(id)).await;
    Json(serde_json::json!({ "ok": ok })).into_response()
}

pub async fn api_admin_list_join_tokens(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Response {
    if !is_authenticated(&state, &headers).await {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    let tokens = state
        .hub
        .db()
        .blocking(|db| db.list_join_tokens())
        .await
        .unwrap_or_default();
    Json(serde_json::json!({
        "tokens": tokens,
        "upgrade_command": format_upgrade_command(&state.public_url, state.self_signed_tls),
    }))
    .into_response()
}

#[derive(Deserialize)]
pub struct CreateJoinTokenReq {
    label: Option<String>,
    display_name: Option<String>,
    labels: Option<BTreeMap<String, String>>,
    public_endpoints: Option<Vec<String>>,
    max_uses: Option<u32>,
    ttl_minutes: Option<i64>,
}

pub async fn api_admin_create_join_token(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<CreateJoinTokenReq>,
) -> Response {
    if !is_authenticated(&state, &headers).await {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    let ttl_secs = req.ttl_minutes.unwrap_or(30).saturating_mul(60);
    let max_uses = req.max_uses.unwrap_or(1);
    let label = req.label.unwrap_or_default();
    let display_name = req.display_name;
    let labels = req.labels.unwrap_or_default();
    let public_endpoints = req.public_endpoints.unwrap_or_default();

    match state
        .hub
        .db()
        .blocking(move |db| {
            db.create_join_token(
                label,
                display_name,
                labels,
                public_endpoints,
                max_uses,
                ttl_secs,
            )
        })
        .await
    {
        Ok((plain, record)) => {
            let install_command =
                format_install_command(&state.public_url, &plain, state.self_signed_tls);
            let upgrade_command = format_upgrade_command(&state.public_url, state.self_signed_tls);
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

pub async fn api_admin_revoke_join_token(
    State(state): State<AppState>,
    headers: HeaderMap,
    AxumPath(id): AxumPath<String>,
) -> Response {
    if !is_authenticated(&state, &headers).await {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    match state
        .hub
        .db()
        .blocking(move |db| db.revoke_join_token(&id))
        .await
    {
        Ok(ok) => Json(serde_json::json!({ "ok": ok })).into_response(),
        Err(e) => json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
    }
}

pub async fn api_admin_get_enrollment(
    State(state): State<AppState>,
    headers: HeaderMap,
    AxumPath(id): AxumPath<String>,
) -> Response {
    if !is_authenticated(&state, &headers).await {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    match state
        .hub
        .db()
        .blocking(move |db| db.get_enrollment(&id))
        .await
    {
        Ok(Some(row)) => Json(row).into_response(),
        Ok(None) => json_err(StatusCode::NOT_FOUND, "enrollment not found"),
        Err(e) => json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
    }
}

#[derive(Deserialize)]
pub struct DecideReq {
    approve: bool,
    display_name: Option<String>,
    labels: Option<BTreeMap<String, String>>,
    public_endpoints: Option<Vec<String>>,
}

pub async fn api_admin_decide_enrollment(
    State(state): State<AppState>,
    headers: HeaderMap,
    AxumPath(id): AxumPath<String>,
    Json(req): Json<DecideReq>,
) -> Response {
    if !is_authenticated(&state, &headers).await {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    match state
        .hub
        .db()
        .blocking(move |db| {
            db.decide_enrollment(
                &id,
                req.approve,
                req.display_name,
                req.labels,
                req.public_endpoints,
            )
        })
        .await
    {
        Ok(Ok(maybe_node)) => {
            if maybe_node.is_some() {
                state.hub.schedule_directory_broadcast().await;
            }
            Json(serde_json::json!({
                "ok": true,
                "node": maybe_node.map(AdminNodeDto::from)
            }))
            .into_response()
        }
        Ok(Err(DecideEnrollmentError::KeyConflict)) => json_err(
            StatusCode::CONFLICT,
            "node_id is already approved with different public keys; revoke the existing node first",
        ),
        Err(e) => json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
    }
}

pub async fn api_admin_list_passkeys(
    State(state): State<AppState>,
    headers: HeaderMap,
) -> Response {
    if !is_authenticated(&state, &headers).await {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    let passkeys = state
        .hub
        .db()
        .blocking(|db| db.list_passkeys())
        .await
        .unwrap_or_default();
    Json(serde_json::json!({ "passkeys": passkeys })).into_response()
}

pub async fn api_admin_delete_passkey(
    State(state): State<AppState>,
    headers: HeaderMap,
    AxumPath(id): AxumPath<String>,
) -> Response {
    if !is_authenticated(&state, &headers).await {
        return json_err(StatusCode::UNAUTHORIZED, "unauthorized");
    }
    match state
        .hub
        .db()
        .blocking(move |db| db.delete_passkey(&id))
        .await
    {
        Ok(true) => Json(serde_json::json!({ "ok": true })).into_response(),
        Ok(false) => json_err(StatusCode::BAD_REQUEST, "cannot delete the last passkey"),
        Err(e) => json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
    }
}

use super::AppState;
use super::security::{OptionalConnectInfo, extract_client_ip, json_err};
use crate::db::{EnrollCreateError, JoinTokenError};
use axum::Json;
use axum::extract::{Path as AxumPath, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use chrono::Utc;
use nyaterminal_crypto::{decode_32, derive_node_id, verify_enroll_pop};
use nyaterminal_proto::{
    EnrollRequest, EnrollResponse, EnrollStatusKind, EnrollStatusResponse, NodeId,
    TokenEnrollRequest, TokenEnrollResponse,
};
use sha2::{Digest, Sha256};

pub async fn api_enroll(
    State(state): State<AppState>,
    connect_info: OptionalConnectInfo,
    headers: HeaderMap,
    Json(req): Json<EnrollRequest>,
) -> Response {
    let client_ip = extract_client_ip(connect_info, &headers, &state.trusted_proxies);
    if !state.enroll_limiter.check_and_record(client_ip) {
        return json_err(
            StatusCode::TOO_MANY_REQUESTS,
            "too many enrollment requests from this IP; retry later",
        );
    }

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
        return json_err(
            StatusCode::BAD_REQUEST,
            "node_id does not match ed25519 key",
        );
    }

    // Verify Proof-of-Possession when supplied (v4 clients always populate this).
    if let Some(ref pop_sig) = req.pop_signature_hex {
        let Some(ts) = req.timestamp_unix else {
            return json_err(
                StatusCode::BAD_REQUEST,
                "timestamp_unix required when pop_signature_hex is present",
            );
        };
        if (Utc::now().timestamp() - ts).abs() > 300 {
            return json_err(
                StatusCode::BAD_REQUEST,
                "enrollment timestamp clock skew too large",
            );
        }
        if verify_enroll_pop(&req.node_id, &ed, &x, ts, None, pop_sig).is_err() {
            return json_err(
                StatusCode::BAD_REQUEST,
                "invalid enrollment proof-of-possession signature",
            );
        }
    }

    let node_id = req.node_id;
    let display_name = req.display_name;
    let platform = req.platform;
    let capabilities = req.capabilities;
    match state
        .hub
        .db()
        .blocking(move |db| {
            db.create_enrollment(&node_id, &display_name, ed, x, platform, capabilities)
        })
        .await
    {
        Ok(Ok(row)) => {
            let approve_url = format!("{}/approve?id={}", state.public_url, row.enrollment_id);
            Json(EnrollResponse {
                enrollment_id: row.enrollment_id,
                verification_code: row.verification_code,
                approve_url,
                expires_at: row.expires_at,
            })
            .into_response()
        }
        Ok(Err(EnrollCreateError::TooManyPending)) => json_err(
            StatusCode::TOO_MANY_REQUESTS,
            "too many pending enrollment requests; approve or wait for expiry",
        ),
        Err(e) => json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
    }
}

pub async fn api_enroll_token(
    State(state): State<AppState>,
    connect_info: OptionalConnectInfo,
    headers: HeaderMap,
    Json(req): Json<TokenEnrollRequest>,
) -> Response {
    let client_ip = extract_client_ip(connect_info, &headers, &state.trusted_proxies);
    if !state.token_failure_limiter.is_allowed(client_ip) {
        return json_err(
            StatusCode::TOO_MANY_REQUESTS,
            "too many failed join token attempts; retry later",
        );
    }

    if req.capabilities.client {
        return json_err(
            StatusCode::FORBIDDEN,
            "join tokens can only enroll host nodes; client nodes must use interactive approval",
        );
    }
    if !req.capabilities.host {
        return json_err(
            StatusCode::BAD_REQUEST,
            "host capability is required for join token enrollment",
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
        return json_err(
            StatusCode::BAD_REQUEST,
            "node_id does not match ed25519 key",
        );
    }

    if let Some(ref pop_sig) = req.pop_signature_hex {
        let Some(ts) = req.timestamp_unix else {
            return json_err(
                StatusCode::BAD_REQUEST,
                "timestamp_unix required when pop_signature_hex is present",
            );
        };
        if (Utc::now().timestamp() - ts).abs() > 300 {
            return json_err(
                StatusCode::BAD_REQUEST,
                "enrollment timestamp clock skew too large",
            );
        }
        let token_sha: [u8; 32] = Sha256::digest(req.token.trim().as_bytes()).into();
        if verify_enroll_pop(&req.node_id, &ed, &x, ts, Some(&token_sha), pop_sig).is_err() {
            return json_err(
                StatusCode::BAD_REQUEST,
                "invalid token enrollment proof-of-possession signature",
            );
        }
    }

    let token = req.token;
    let node_id = req.node_id;
    let display_name = req.display_name;
    let platform = req.platform;
    let capabilities = req.capabilities;
    let version = req.version;

    match state
        .hub
        .db()
        .blocking(move |db| {
            db.consume_join_token_and_approve(
                &token,
                &node_id,
                &display_name,
                ed,
                x,
                platform,
                capabilities,
                version.as_deref(),
            )
        })
        .await
    {
        Ok(Ok(node)) => {
            state.hub.schedule_directory_broadcast().await;
            Json(TokenEnrollResponse {
                approved: true,
                node,
            })
            .into_response()
        }
        Ok(Err(JoinTokenError::KeyConflict)) => json_err(
            StatusCode::CONFLICT,
            "node_id is already approved with different public keys; revoke the existing node first",
        ),
        Ok(Err(
            JoinTokenError::Invalid
            | JoinTokenError::Revoked
            | JoinTokenError::Expired
            | JoinTokenError::Exhausted,
        )) => {
            state.token_failure_limiter.record_event(client_ip);
            json_err(
                StatusCode::UNAUTHORIZED,
                "invalid, expired, revoked, or exhausted join token",
            )
        }
        Err(e) => json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
    }
}

pub async fn api_enroll_status(
    State(state): State<AppState>,
    AxumPath(id): AxumPath<String>,
) -> Response {
    match state
        .hub
        .db()
        .blocking(move |db| {
            let Some(row) = db.get_enrollment(&id)? else {
                return Ok(None);
            };
            let node = if matches!(row.status, EnrollStatusKind::Approved) {
                db.get_approved_node(&NodeId(row.node_id.clone()))?
            } else {
                None
            };
            Ok(Some((row.status, node)))
        })
        .await
    {
        Ok(Some((status, node))) => Json(EnrollStatusResponse { status, node }).into_response(),
        Ok(None) => json_err(StatusCode::NOT_FOUND, "enrollment not found"),
        Err(e) => json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
    }
}

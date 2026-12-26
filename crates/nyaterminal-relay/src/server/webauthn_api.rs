use super::AppState;
use super::security::{
    OptionalConnectInfo, extract_client_ip, extract_session_token, json_err, make_session_cookie,
};
use crate::db::PasskeyRow;
use crate::webauthn::{verify_assertion, verify_registration};
use axum::Json;
use axum::extract::State;
use axum::http::header::SET_COOKIE;
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use chrono::Utc;
use parking_lot::Mutex;
use rand::RngCore;
use serde::Deserialize;
use std::collections::HashMap;

const CHALLENGE_TTL_SECS: i64 = 180;

/// Isolated, capacity-bounded WebAuthn challenge store so unauthenticated requests in one pool
/// can never evict challenges belonging to another flow.
pub struct ChallengePool<T> {
    inner: Mutex<HashMap<String, (String, i64, T)>>,
    max_entries: usize,
}

impl<T> ChallengePool<T> {
    pub fn new(max_entries: usize) -> Self {
        Self {
            inner: Mutex::new(HashMap::new()),
            max_entries: max_entries.max(16),
        }
    }

    pub fn create(&self, meta: T) -> (String, String) {
        let mut id_raw = [0u8; 16];
        let mut ch_raw = [0u8; 32];
        rand::thread_rng().fill_bytes(&mut id_raw);
        rand::thread_rng().fill_bytes(&mut ch_raw);
        let id = hex::encode(id_raw);
        let challenge = URL_SAFE_NO_PAD.encode(ch_raw);
        let now = Utc::now().timestamp();

        let mut map = self.inner.lock();
        map.retain(|_, (_, exp, _)| *exp > now);
        if map.len() >= self.max_entries
            && let Some(oldest) = map
                .iter()
                .min_by_key(|(_, (_, exp, _))| *exp)
                .map(|(k, _)| k.clone())
        {
            map.remove(&oldest);
        }
        map.insert(
            id.clone(),
            (challenge.clone(), now + CHALLENGE_TTL_SECS, meta),
        );
        (id, challenge)
    }

    pub fn take(&self, id: &str) -> Option<(String, T)> {
        let mut map = self.inner.lock();
        let (challenge, exp, meta) = map.remove(id)?;
        if exp > Utc::now().timestamp() {
            Some((challenge, meta))
        } else {
            None
        }
    }
}

#[derive(Deserialize)]
pub struct RegStartReq {
    bootstrap_token: Option<String>,
}

pub async fn api_webauthn_reg_start(
    State(state): State<AppState>,
    connect_info: OptionalConnectInfo,
    headers: HeaderMap,
    Json(req): Json<RegStartReq>,
) -> Response {
    let client_ip = extract_client_ip(connect_info, &headers, &state.trusted_proxies);
    let initialized = state
        .hub
        .db()
        .blocking(|db| db.is_initialized())
        .await
        .unwrap_or(true);

    let (challenge_id, challenge) = if !initialized {
        if !state.auth_limiter.check_and_record(client_ip) {
            return json_err(
                StatusCode::TOO_MANY_REQUESTS,
                "too many registration attempts; retry later",
            );
        }
        let Some(tok) = req.bootstrap_token else {
            return json_err(StatusCode::UNAUTHORIZED, "bootstrap token required");
        };
        let valid = state
            .hub
            .db()
            .blocking(move |db| db.verify_bootstrap_token(&tok))
            .await
            .unwrap_or(false);
        if !valid {
            return json_err(StatusCode::UNAUTHORIZED, "invalid bootstrap token");
        }
        state.bootstrap_challenges.create(())
    } else {
        let Some(session_token) = extract_session_token(&headers) else {
            return json_err(
                StatusCode::UNAUTHORIZED,
                "sign in required to add backup passkey",
            );
        };
        let tok_check = session_token.clone();
        let valid = state
            .hub
            .db()
            .blocking(move |db| db.verify_admin_session(&tok_check))
            .await
            .unwrap_or(false);
        if !valid {
            return json_err(
                StatusCode::UNAUTHORIZED,
                "sign in required to add backup passkey",
            );
        }
        state.add_passkey_challenges.create(session_token)
    };

    let Ok((user_id, exclude_ids)) = state
        .hub
        .db()
        .blocking(|db| {
            let uid = db.get_or_create_user_handle()?;
            let ids = db
                .list_passkeys()?
                .into_iter()
                .map(|p| p.credential_id)
                .collect::<Vec<_>>();
            Ok((uid, ids))
        })
        .await
    else {
        return json_err(StatusCode::INTERNAL_SERVER_ERROR, "user handle error");
    };

    let user_verification = if state.allow_uv_preferred {
        "preferred"
    } else {
        "required"
    };

    Json(serde_json::json!({
        "challenge_id": challenge_id,
        "challenge": challenge,
        "rp_id": state.rp_id,
        "rp_name": "NyaTerminal Relay",
        "user_id": user_id,
        "exclude_ids": exclude_ids,
        "user_verification": user_verification,
    }))
    .into_response()
}

#[derive(Deserialize)]
pub struct RegFinishReq {
    challenge_id: String,
    label: String,
    credential_id: String,
    client_data_json: String,
    attestation_object: String,
}

pub async fn api_webauthn_reg_finish(
    State(state): State<AppState>,
    headers: HeaderMap,
    Json(req): Json<RegFinishReq>,
) -> Response {
    let (challenge, is_bootstrap) = if let Some((ch, ())) =
        state.bootstrap_challenges.take(&req.challenge_id)
    {
        (ch, true)
    } else if let Some((ch, bound_session)) = state.add_passkey_challenges.take(&req.challenge_id) {
        let current = extract_session_token(&headers);
        if current.as_deref() != Some(bound_session.as_str()) {
            return json_err(StatusCode::UNAUTHORIZED, "invalid admin session");
        }
        let valid = state
            .hub
            .db()
            .blocking(move |db| db.verify_admin_session(&bound_session))
            .await
            .unwrap_or(false);
        if !valid {
            return json_err(StatusCode::UNAUTHORIZED, "invalid admin session");
        }
        (ch, false)
    } else {
        return json_err(StatusCode::BAD_REQUEST, "challenge expired or invalid");
    };

    let verified = match verify_registration(
        &req.credential_id,
        &req.client_data_json,
        &req.attestation_object,
        &challenge,
        &state.rp_id,
        &state.public_origin,
        !state.allow_uv_preferred,
    ) {
        Ok(v) => v,
        Err(e) => return json_err(StatusCode::BAD_REQUEST, &e),
    };

    let now = Utc::now().timestamp();
    let cred_id = verified.credential_id.clone();
    let clean_label: String = req
        .label
        .trim()
        .chars()
        .filter(|c| !c.is_control())
        .take(128)
        .collect();
    let row = PasskeyRow {
        credential_id: verified.credential_id,
        label: if clean_label.is_empty() {
            "Owner Passkey".into()
        } else {
            clean_label
        },
        alg: verified.alg,
        public_key: verified.public_key_bytes,
        sign_count: verified.sign_count,
        created_at: now,
        last_used_at: now,
    };

    if is_bootstrap {
        match state
            .hub
            .db()
            .blocking(move |db| db.insert_first_passkey_atomic(&row))
            .await
        {
            Ok(true) => {}
            Ok(false) => {
                return json_err(StatusCode::CONFLICT, "relay already initialized");
            }
            Err(e) => return json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string()),
        }

        let Ok(session_tok) = state
            .hub
            .db()
            .blocking(move |db| db.create_admin_session(&cred_id))
            .await
        else {
            return json_err(StatusCode::INTERNAL_SERVER_ERROR, "session error");
        };

        let mut resp = Json(serde_json::json!({ "ok": true })).into_response();
        if let Ok(cookie) = make_session_cookie(&session_tok, state.secure_cookie).parse() {
            resp.headers_mut().insert(SET_COOKIE, cookie);
        }
        resp
    } else {
        if let Err(e) = state
            .hub
            .db()
            .blocking(move |db| db.insert_passkey(&row))
            .await
        {
            return json_err(StatusCode::INTERNAL_SERVER_ERROR, &e.to_string());
        }
        // Keep the caller's existing primary session cookie intact so deleting this newly
        // added backup passkey later does not unexpectedly terminate the primary device session.
        Json(serde_json::json!({ "ok": true })).into_response()
    }
}

pub async fn api_webauthn_login_start(
    State(state): State<AppState>,
    connect_info: OptionalConnectInfo,
    headers: HeaderMap,
) -> Response {
    let client_ip = extract_client_ip(connect_info, &headers, &state.trusted_proxies);
    if !state.auth_limiter.check_and_record(client_ip) {
        return json_err(
            StatusCode::TOO_MANY_REQUESTS,
            "too many login attempts; retry later",
        );
    }

    let allow_ids: Vec<String> = state
        .hub
        .db()
        .blocking(|db| {
            Ok(db
                .list_passkeys()?
                .into_iter()
                .map(|p| p.credential_id)
                .collect())
        })
        .await
        .unwrap_or_default();
    if allow_ids.is_empty() {
        return json_err(StatusCode::BAD_REQUEST, "relay not initialized");
    }
    let (challenge_id, challenge) = state.login_challenges.create(());
    let user_verification = if state.allow_uv_preferred {
        "preferred"
    } else {
        "required"
    };
    Json(serde_json::json!({
        "challenge_id": challenge_id,
        "challenge": challenge,
        "rp_id": state.rp_id,
        "allow_ids": allow_ids,
        "user_verification": user_verification,
    }))
    .into_response()
}

#[derive(Deserialize)]
pub struct LoginFinishReq {
    challenge_id: String,
    credential_id: String,
    client_data_json: String,
    authenticator_data: String,
    signature: String,
}

pub async fn api_webauthn_login_finish(
    State(state): State<AppState>,
    connect_info: OptionalConnectInfo,
    headers: HeaderMap,
    Json(req): Json<LoginFinishReq>,
) -> Response {
    let client_ip = extract_client_ip(connect_info, &headers, &state.trusted_proxies);
    if !state.auth_limiter.check_and_record(client_ip) {
        return json_err(
            StatusCode::TOO_MANY_REQUESTS,
            "too many login attempts; retry later",
        );
    }

    let Some((challenge, ())) = state.login_challenges.take(&req.challenge_id) else {
        return json_err(StatusCode::BAD_REQUEST, "challenge expired or invalid");
    };

    let cred_lookup = req.credential_id.clone();
    let Ok(Some(pk)) = state
        .hub
        .db()
        .blocking(move |db| db.get_passkey(&cred_lookup))
        .await
    else {
        return json_err(StatusCode::UNAUTHORIZED, "unknown passkey");
    };

    let new_count = match verify_assertion(
        &req.client_data_json,
        &req.authenticator_data,
        &req.signature,
        &challenge,
        &state.rp_id,
        &state.public_origin,
        !state.allow_uv_preferred,
        pk.alg,
        &pk.public_key,
        pk.sign_count,
    ) {
        Ok(c) => c,
        Err(e) => return json_err(StatusCode::UNAUTHORIZED, &e),
    };

    let cred_id = pk.credential_id.clone();
    let cas_ok = state
        .hub
        .db()
        .blocking(move |db| db.touch_passkey(&cred_id, new_count))
        .await
        .unwrap_or(false);
    if !cas_ok {
        return json_err(
            StatusCode::UNAUTHORIZED,
            "passkey signCount rollback or concurrent replay rejected",
        );
    }

    let cred_for_session = pk.credential_id;
    let Ok(session_tok) = state
        .hub
        .db()
        .blocking(move |db| db.create_admin_session(&cred_for_session))
        .await
    else {
        return json_err(StatusCode::INTERNAL_SERVER_ERROR, "session error");
    };

    let mut resp = Json(serde_json::json!({ "ok": true })).into_response();
    if let Ok(cookie) = make_session_cookie(&session_tok, state.secure_cookie).parse() {
        resp.headers_mut().insert(SET_COOKIE, cookie);
    }
    resp
}

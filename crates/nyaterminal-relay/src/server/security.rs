use super::AppState;
use crate::webauthn::normalize_webauthn_origin;
use axum::Json;
use axum::extract::{ConnectInfo, FromRequestParts, Request, State};
use axum::http::header::{
    CACHE_CONTROL, CONTENT_SECURITY_POLICY, COOKIE, ORIGIN, REFERER, REFERRER_POLICY,
    STRICT_TRANSPORT_SECURITY, X_CONTENT_TYPE_OPTIONS, X_FRAME_OPTIONS,
};
use axum::http::request::Parts;
use axum::http::{HeaderMap, HeaderValue, Method, StatusCode};
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use ipnet::IpNet;
use nyaterminal_transport::normalize_relay_host;
use parking_lot::Mutex;
use std::collections::{HashMap, VecDeque};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::time::{Duration, Instant};
use url::Url;

pub const SESSION_COOKIE: &str = "nyaterminal_relay_session";

const CSP_VALUE: &str = "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'";

/// Bounded sliding-window per-IP rate limiter with deterministic capacity eviction.
pub struct IpRateLimiter {
    inner: Mutex<HashMap<IpAddr, VecDeque<Instant>>>,
    window: Duration,
    max_events: usize,
    max_tracked_ips: usize,
}

impl IpRateLimiter {
    pub fn new(window: Duration, max_events: usize, max_tracked_ips: usize) -> Self {
        Self {
            inner: Mutex::new(HashMap::new()),
            window,
            max_events: max_events.max(1),
            max_tracked_ips: max_tracked_ips.max(64),
        }
    }

    /// Checks whether `ip` is currently under its limit (without recording a new event).
    pub fn is_allowed(&self, ip: IpAddr) -> bool {
        let now = Instant::now();
        let mut map = self.inner.lock();
        let Some(bucket) = map.get_mut(&ip) else {
            return true;
        };
        while bucket
            .front()
            .is_some_and(|&ts| now.saturating_duration_since(ts) > self.window)
        {
            bucket.pop_front();
        }
        let allowed = bucket.len() < self.max_events;
        if bucket.is_empty() {
            map.remove(&ip);
        }
        allowed
    }

    /// Atomically checks limit and records one event if allowed. Returns `true` if allowed.
    pub fn check_and_record(&self, ip: IpAddr) -> bool {
        let now = Instant::now();
        let mut map = self.inner.lock();
        self.evict_if_needed(&mut map, ip, now);
        let bucket = map.entry(ip).or_default();
        while bucket
            .front()
            .is_some_and(|&ts| now.saturating_duration_since(ts) > self.window)
        {
            bucket.pop_front();
        }
        if bucket.len() >= self.max_events {
            return false;
        }
        bucket.push_back(now);
        true
    }

    /// Records a failure event for `ip` (e.g., failed join-token attempt).
    pub fn record_event(&self, ip: IpAddr) {
        let now = Instant::now();
        let mut map = self.inner.lock();
        self.evict_if_needed(&mut map, ip, now);
        let bucket = map.entry(ip).or_default();
        while bucket
            .front()
            .is_some_and(|&ts| now.saturating_duration_since(ts) > self.window)
        {
            bucket.pop_front();
        }
        bucket.push_back(now);
    }

    fn evict_if_needed(
        &self,
        map: &mut HashMap<IpAddr, VecDeque<Instant>>,
        ip: IpAddr,
        now: Instant,
    ) {
        if map.contains_key(&ip) || map.len() < self.max_tracked_ips {
            return;
        }
        // First purge all expired buckets.
        map.retain(|_, bucket| {
            while bucket
                .front()
                .is_some_and(|&ts| now.saturating_duration_since(ts) > self.window)
            {
                bucket.pop_front();
            }
            !bucket.is_empty()
        });
        // If still full, evict the bucket with the oldest most-recent timestamp.
        if map.len() >= self.max_tracked_ips
            && let Some(oldest_ip) = map
                .iter()
                .min_by_key(|(_, b)| b.back().copied().unwrap_or(now))
                .map(|(k, _)| *k)
        {
            map.remove(&oldest_ip);
        }
    }
}

/// Non-failing extractor for peer `SocketAddr` injected by `into_make_service_with_connect_info`
/// or `serve_tls_axum` (returns `None` in direct router unit tests without a TCP socket).
#[derive(Debug, Clone, Copy)]
pub struct OptionalConnectInfo(pub Option<SocketAddr>);

impl<S: Send + Sync> FromRequestParts<S> for OptionalConnectInfo {
    type Rejection = std::convert::Infallible;

    async fn from_request_parts(parts: &mut Parts, _state: &S) -> Result<Self, Self::Rejection> {
        let addr = parts
            .extensions
            .get::<ConnectInfo<SocketAddr>>()
            .map(|ci| ci.0);
        Ok(Self(addr))
    }
}

/// Extracts the effective client IP, honoring `X-Forwarded-For` / `X-Real-IP` ONLY when the
/// direct TCP peer is explicitly inside `trusted_proxies` (walking XFF right-to-left).
pub fn extract_client_ip(
    connect_info: OptionalConnectInfo,
    headers: &HeaderMap,
    trusted_proxies: &[IpNet],
) -> IpAddr {
    let peer_ip = connect_info
        .0
        .map(|addr| addr.ip())
        .unwrap_or(IpAddr::V4(Ipv4Addr::UNSPECIFIED));
    if trusted_proxies.is_empty() || !trusted_proxies.iter().any(|net| net.contains(&peer_ip)) {
        return peer_ip;
    }

    if let Some(xff) = headers.get("x-forwarded-for").and_then(|v| v.to_str().ok()) {
        for raw_part in xff.rsplit(',') {
            let trimmed = raw_part.trim();
            if let Ok(ip) = trimmed.parse::<IpAddr>()
                && !trusted_proxies.iter().any(|net| net.contains(&ip))
            {
                return ip;
            }
        }
    }
    if let Some(xri) = headers.get("x-real-ip").and_then(|v| v.to_str().ok())
        && let Ok(ip) = xri.trim().parse::<IpAddr>()
    {
        return ip;
    }
    peer_ip
}

pub fn extract_session_token(headers: &HeaderMap) -> Option<String> {
    let raw = headers.get(COOKIE)?.to_str().ok()?;
    for part in raw.split(';') {
        let trimmed = part.trim();
        if let Some(val) = trimmed.strip_prefix(&format!("{SESSION_COOKIE}=")) {
            let tok = val.trim();
            if !tok.is_empty() {
                return Some(tok.to_string());
            }
        }
    }
    None
}

pub async fn is_authenticated(state: &AppState, headers: &HeaderMap) -> bool {
    let Some(tok) = extract_session_token(headers) else {
        return false;
    };
    state
        .hub
        .db()
        .blocking(move |db| db.verify_admin_session(&tok))
        .await
        .unwrap_or(false)
}

pub fn make_session_cookie(token: &str, secure: bool) -> String {
    let sec = if secure { "; Secure" } else { "" };
    format!("{SESSION_COOKIE}={token}; Path=/; HttpOnly; SameSite=Lax; Max-Age=604800{sec}")
}

pub fn make_clear_session_cookie(secure: bool) -> String {
    let sec = if secure { "; Secure" } else { "" };
    format!("{SESSION_COOKIE}=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0{sec}")
}

pub fn json_err(status: StatusCode, msg: &str) -> Response {
    (status, Json(serde_json::json!({ "error": msg }))).into_response()
}

/// Normalizes a configured `public_url` into `(origin, host_for_rp_id, canonical_relay_host)`.
pub fn parse_public_url_parts(public_url: &str) -> (String, String, Option<String>) {
    if let Ok(u) = Url::parse(public_url)
        && let Some(host_str) = u.host_str()
    {
        let origin = u.origin().ascii_serialization();
        let is_tls = u.scheme() == "https";
        let port = u
            .port_or_known_default()
            .unwrap_or(if is_tls { 443 } else { 80 });
        let rp_host = host_str
            .trim_start_matches('[')
            .trim_end_matches(']')
            .to_ascii_lowercase();
        let relay_host = normalize_relay_host(host_str, port, is_tls);
        return (origin, rp_host, Some(relay_host));
    }
    let fallback_host = extract_host_from_url(public_url);
    (
        public_url.trim_end_matches('/').to_string(),
        fallback_host,
        None,
    )
}

pub fn extract_host_from_url(url: &str) -> String {
    let rest = url
        .strip_prefix("https://")
        .or_else(|| url.strip_prefix("http://"))
        .unwrap_or(url);
    let authority = rest.split('/').next().unwrap_or(rest);
    if authority.starts_with('[')
        && let Some(end) = authority.rfind(']')
        && end > 1
    {
        return authority[1..end].to_ascii_lowercase();
    }
    authority
        .split(':')
        .next()
        .unwrap_or("localhost")
        .to_ascii_lowercase()
}

/// Normalizes an HTTP `Host` header value into canonical `relay_host` form matching
/// `nyaterminal_transport::normalize_relay_host`.
pub fn normalize_host_header(raw: &str, is_tls: bool) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.contains('/') || trimmed.contains('@') {
        return None;
    }
    let scheme = if is_tls { "https" } else { "http" };
    let parsed = Url::parse(&format!("{scheme}://{trimmed}")).ok()?;
    let host = parsed.host_str()?;
    let port = parsed
        .port_or_known_default()
        .unwrap_or(if is_tls { 443 } else { 80 });
    Some(normalize_relay_host(host, port, is_tls))
}

/// CSRF defense-in-depth middleware for browser-facing state-changing API routes.
/// Validates `Sec-Fetch-Site`, `Origin`, and `Referer` against `state.public_origin`.
pub async fn csrf_middleware(State(state): State<AppState>, req: Request, next: Next) -> Response {
    let method = req.method().clone();
    let path = req.uri().path().to_string();

    let is_mutating = !matches!(method, Method::GET | Method::HEAD | Method::OPTIONS);
    let is_browser_api = path.starts_with("/api/admin/") || path.starts_with("/api/webauthn/");

    if is_mutating && is_browser_api {
        let headers = req.headers();
        if let Some(sfs_val) = headers.get("sec-fetch-site") {
            let Ok(sfs) = sfs_val.to_str() else {
                return json_err(StatusCode::FORBIDDEN, "malformed Sec-Fetch-Site header");
            };
            let sfs_lc = sfs.trim().to_ascii_lowercase();
            if sfs_lc != "same-origin" && sfs_lc != "none" {
                return json_err(StatusCode::FORBIDDEN, "cross-site request blocked");
            }
        }
        if let Some(origin_val) = headers.get(ORIGIN) {
            let Ok(origin_raw) = origin_val.to_str() else {
                return json_err(StatusCode::FORBIDDEN, "malformed Origin header");
            };
            match normalize_webauthn_origin(origin_raw) {
                Ok((norm_origin, _)) if norm_origin == state.public_origin => {}
                _ => {
                    return json_err(StatusCode::FORBIDDEN, "origin mismatch (CSRF protection)");
                }
            }
        } else if let Some(referer_val) = headers.get(REFERER) {
            let Ok(referer_raw) = referer_val.to_str() else {
                return json_err(StatusCode::FORBIDDEN, "malformed Referer header");
            };
            let ok = Url::parse(referer_raw)
                .ok()
                .map(|u| u.origin().ascii_serialization() == state.public_origin)
                .unwrap_or(false);
            if !ok {
                return json_err(StatusCode::FORBIDDEN, "referer mismatch (CSRF protection)");
            }
        } else if extract_session_token(headers).is_some()
            && headers.get("sec-fetch-site").is_none()
        {
            // Cookie-authenticated browser mutations MUST include Origin/Referer/Sec-Fetch-Site.
            return json_err(
                StatusCode::FORBIDDEN,
                "missing Origin or Sec-Fetch-Site header for authenticated mutation",
            );
        }
    }

    next.run(req).await
}

/// Attaches security response headers (`CSP`, `X-Frame-Options`, `nosniff`, `Referrer-Policy`,
/// HSTS when HTTPS, and `Cache-Control: no-store` on all `/api/*` endpoints).
pub async fn security_headers_middleware(
    State(state): State<AppState>,
    req: Request,
    next: Next,
) -> Response {
    let is_api = req.uri().path().starts_with("/api/");
    let mut resp = next.run(req).await;
    let headers = resp.headers_mut();
    headers.insert(X_FRAME_OPTIONS, HeaderValue::from_static("DENY"));
    headers.insert(X_CONTENT_TYPE_OPTIONS, HeaderValue::from_static("nosniff"));
    headers.insert(REFERRER_POLICY, HeaderValue::from_static("no-referrer"));
    headers.insert(CONTENT_SECURITY_POLICY, HeaderValue::from_static(CSP_VALUE));
    if state.secure_cookie {
        headers.insert(
            STRICT_TRANSPORT_SECURITY,
            HeaderValue::from_static("max-age=31536000; includeSubDomains"),
        );
    }
    if is_api {
        headers.insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
    }
    resp
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extract_client_ip_honors_xff_only_from_trusted_proxies() {
        let mut headers = HeaderMap::new();
        headers.insert(
            "x-forwarded-for",
            HeaderValue::from_static("198.51.100.7, 10.0.0.5"),
        );

        let untrusted_peer = OptionalConnectInfo(Some("203.0.113.9:12345".parse().unwrap()));
        let proxies: Vec<IpNet> = vec!["10.0.0.0/8".parse().unwrap()];
        // Direct peer is NOT a trusted proxy -> ignore spoofed XFF completely!
        assert_eq!(
            extract_client_ip(untrusted_peer, &headers, &proxies),
            "203.0.113.9".parse::<IpAddr>().unwrap()
        );

        // Direct peer IS a trusted proxy -> walk XFF right-to-left skipping trusted hops!
        let trusted_peer = OptionalConnectInfo(Some("10.0.0.2:443".parse().unwrap()));
        assert_eq!(
            extract_client_ip(trusted_peer, &headers, &proxies),
            "198.51.100.7".parse::<IpAddr>().unwrap()
        );
    }

    #[test]
    fn ip_rate_limiter_enforces_limit_and_evicts_when_full() {
        let limiter = IpRateLimiter::new(Duration::from_secs(60), 2, 64);
        let ip: IpAddr = "198.51.100.1".parse().unwrap();
        assert!(limiter.check_and_record(ip));
        assert!(limiter.check_and_record(ip));
        assert!(!limiter.check_and_record(ip));

        // Fill past 64 distinct IPs to verify bounded eviction never panics or grows unbounded.
        for idx in 2..=120u8 {
            let other: IpAddr = format!("198.51.100.{idx}").parse().unwrap();
            assert!(limiter.check_and_record(other));
        }
        assert!(limiter.inner.lock().len() <= 64);
    }
}

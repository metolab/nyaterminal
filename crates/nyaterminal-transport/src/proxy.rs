//! Lightweight HTTP `CONNECT` proxy helper for WSS relay connections behind corporate proxies.

use crate::direct::TransportError;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;
use url::Url;

const MAX_PROXY_RESP_BYTES: usize = 8192;

/// Checks `HTTPS_PROXY`/`HTTP_PROXY` (and `NO_PROXY`) and returns a `(proxy_host, proxy_port, auth_header)`
/// tuple if the target host should tunnel through an HTTP proxy.
pub fn resolve_http_proxy(
    target_host: &str,
    is_tls: bool,
) -> Option<(String, u16, Option<String>)> {
    if is_no_proxy(target_host) {
        return None;
    }
    let raw = if is_tls {
        std::env::var("HTTPS_PROXY")
            .or_else(|_| std::env::var("https_proxy"))
            .or_else(|_| std::env::var("ALL_PROXY"))
            .or_else(|_| std::env::var("all_proxy"))
            .ok()?
    } else {
        std::env::var("HTTP_PROXY")
            .or_else(|_| std::env::var("http_proxy"))
            .or_else(|_| std::env::var("ALL_PROXY"))
            .or_else(|_| std::env::var("all_proxy"))
            .ok()?
    };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let parsed = Url::parse(trimmed).ok()?;
    if parsed.scheme() != "http" {
        // Only plaintext HTTP CONNECT proxy tunneling is supported here.
        return None;
    }
    // Strip IPv6 brackets because `TcpStream::connect((host, port))` expects unbracketed IPv6.
    let host = parsed.host_str()?.trim_matches(['[', ']']).to_string();
    let port = parsed.port().unwrap_or(8080);
    let auth = if !parsed.username().is_empty() || parsed.password().is_some() {
        let user = percent_decode(parsed.username());
        let pass = percent_decode(parsed.password().unwrap_or(""));
        let mut raw_creds = Vec::with_capacity(user.len() + 1 + pass.len());
        raw_creds.extend_from_slice(&user);
        raw_creds.push(b':');
        raw_creds.extend_from_slice(&pass);
        let encoded = simple_base64(&raw_creds);
        Some(format!("Basic {encoded}"))
    } else {
        None
    };
    Some((host, port, auth))
}

fn is_no_proxy(target_host: &str) -> bool {
    let target = target_host.trim_matches(['[', ']']).to_ascii_lowercase();
    let raw = match std::env::var("NO_PROXY").or_else(|_| std::env::var("no_proxy")) {
        Ok(v) => v,
        Err(_) => return false,
    };
    for item in raw.split(',') {
        let entry = item.trim().to_ascii_lowercase();
        if entry.is_empty() {
            continue;
        }
        if entry == "*" {
            return true;
        }
        // Handle bracketed IPv6 (`[::1]:8443` / `[::1]`), bare IPv6 (`::1`), and `host[:port]`.
        let host_part = if let Some(after_open) = entry.strip_prefix('[') {
            after_open.split(']').next().unwrap_or(after_open)
        } else if entry.matches(':').count() == 1 {
            entry.split(':').next().unwrap_or(&entry)
        } else {
            entry.as_str()
        };
        let suffix = host_part.trim_start_matches('.');
        if target == suffix || target.ends_with(&format!(".{suffix}")) {
            return true;
        }
    }
    false
}

/// Establishes a TCP tunnel through an HTTP proxy using `CONNECT target_host:target_port HTTP/1.1`.
pub async fn connect_via_http_proxy(
    proxy_host: &str,
    proxy_port: u16,
    auth_header: Option<&str>,
    target_host: &str,
    target_port: u16,
) -> Result<TcpStream, TransportError> {
    if target_host.is_empty()
        || target_host
            .bytes()
            .any(|b| b <= 0x20 || b == 0x7f || b == b'\r' || b == b'\n')
    {
        return Err(TransportError::Config(
            "invalid target host for HTTP proxy CONNECT".into(),
        ));
    }
    if let Some(auth) = auth_header
        && auth.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0)
    {
        return Err(TransportError::Config(
            "invalid Proxy-Authorization header".into(),
        ));
    }

    let clean_proxy_host = proxy_host.trim_matches(['[', ']']);
    let mut stream = TcpStream::connect((clean_proxy_host, proxy_port))
        .await
        .map_err(|e| TransportError::Connect(format!("proxy tcp connect failed: {e}")))?;
    let _ = stream.set_nodelay(true);

    let authority = if target_host.contains(':') && !target_host.starts_with('[') {
        format!("[{target_host}]:{target_port}")
    } else {
        format!("{target_host}:{target_port}")
    };
    let mut req = format!(
        "CONNECT {authority} HTTP/1.1\r\nHost: {authority}\r\nProxy-Connection: Keep-Alive\r\n"
    );
    if let Some(auth) = auth_header {
        req.push_str(&format!("Proxy-Authorization: {auth}\r\n"));
    }
    req.push_str("\r\n");
    stream
        .write_all(req.as_bytes())
        .await
        .map_err(|e| TransportError::Connect(format!("proxy CONNECT write failed: {e}")))?;

    let mut resp = Vec::with_capacity(256);
    let mut byte = [0u8; 1];
    while resp.len() < MAX_PROXY_RESP_BYTES {
        let n = stream
            .read(&mut byte)
            .await
            .map_err(|e| TransportError::Connect(format!("proxy CONNECT read failed: {e}")))?;
        if n == 0 {
            return Err(TransportError::Connect(
                "proxy closed connection during CONNECT".into(),
            ));
        }
        resp.push(byte[0]);
        if resp.ends_with(b"\r\n\r\n") {
            break;
        }
    }
    if !resp.ends_with(b"\r\n\r\n") {
        return Err(TransportError::Connect(
            "proxy CONNECT response header too large or unterminated".into(),
        ));
    }
    let header_str = String::from_utf8_lossy(&resp);
    let status_line = header_str.lines().next().unwrap_or("");
    let ok = status_line.starts_with("HTTP/")
        && status_line
            .split_whitespace()
            .nth(1)
            .and_then(|c| c.parse::<u16>().ok())
            .is_some_and(|code| (200..300).contains(&code));
    if !ok {
        return Err(TransportError::Connect(format!(
            "proxy CONNECT rejected: {status_line}"
        )));
    }
    Ok(stream)
}

fn percent_decode(s: &str) -> Vec<u8> {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2]))
        {
            out.push((hi << 4) | lo);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    out
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn simple_base64(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = chunk.get(1).copied().unwrap_or(0) as u32;
        let b2 = chunk.get(2).copied().unwrap_or(0) as u32;
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((triple >> 18) & 0x3f) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3f) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((triple >> 6) & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(triple & 0x3f) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

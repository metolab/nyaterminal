use crate::ProtoError;
use std::net::Ipv6Addr;

pub const MAX_OPEN_URL_BYTES: usize = 4096;

/// Returns `true` for invisible Unicode BiDi override/isolate or zero-width spoofing characters.
fn is_dangerous_unicode_format_char(c: char) -> bool {
    matches!(
        c,
        '\u{061C}'
            | '\u{180E}'
            | '\u{200B}'..='\u{200F}'
            | '\u{202A}'..='\u{202E}'
            | '\u{2060}'..='\u{2069}'
            | '\u{FEFF}'
    )
}

/// Strictly validates a remote-requested external browser URL.
///
/// Enforces:
/// - `http://` or `https://` scheme only (blocks `file://`, `javascript:`, `ssh://`, custom app schemes).
/// - No ASCII/Unicode control characters, whitespace, or BiDi/zero-width spoofing characters;
///   bounded to [`MAX_OPEN_URL_BYTES`].
/// - Valid non-empty ASCII/Punycode or RFC-compliant IPv6 host with no embedded `userinfo@`
///   or backslash authority confusion.
pub fn validate_external_http_url(raw: &str) -> Result<String, ProtoError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(ProtoError::InvalidArgument("url must not be empty".into()));
    }
    if trimmed.len() > MAX_OPEN_URL_BYTES {
        return Err(ProtoError::InvalidArgument(format!(
            "url exceeds maximum length of {MAX_OPEN_URL_BYTES} bytes"
        )));
    }
    if trimmed
        .chars()
        .any(|c| c.is_control() || c.is_whitespace() || is_dangerous_unicode_format_char(c))
    {
        return Err(ProtoError::InvalidArgument(
            "url must not contain control, whitespace, or invisible formatting characters".into(),
        ));
    }

    let (scheme, rest) = if trimmed
        .as_bytes()
        .get(..8)
        .is_some_and(|b| b.eq_ignore_ascii_case(b"https://"))
    {
        ("https://", &trimmed[8..])
    } else if trimmed
        .as_bytes()
        .get(..7)
        .is_some_and(|b| b.eq_ignore_ascii_case(b"http://"))
    {
        ("http://", &trimmed[7..])
    } else {
        return Err(ProtoError::InvalidArgument(
            "only http:// and https:// URLs are allowed".into(),
        ));
    };

    let authority_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..authority_end];
    if authority.is_empty() {
        return Err(ProtoError::InvalidArgument("url missing host".into()));
    }
    if authority.contains('@') {
        return Err(ProtoError::InvalidArgument(
            "url must not contain embedded userinfo credentials".into(),
        ));
    }
    if authority.contains('\\') {
        return Err(ProtoError::InvalidArgument(
            "url authority contains invalid backslash".into(),
        ));
    }

    if let Some(after_open) = authority.strip_prefix('[') {
        let Some((ipv6, trailing)) = after_open.split_once(']') else {
            return Err(ProtoError::InvalidArgument(
                "url has unterminated IPv6 host".into(),
            ));
        };
        if ipv6.is_empty() || ipv6.parse::<Ipv6Addr>().is_err() {
            return Err(ProtoError::InvalidArgument("invalid IPv6 host".into()));
        }
        if !trailing.is_empty() {
            let Some(port_str) = trailing.strip_prefix(':') else {
                return Err(ProtoError::InvalidArgument(
                    "invalid port after IPv6 host".into(),
                ));
            };
            validate_url_port(port_str)?;
        }
    } else {
        let (host, port_opt) = match authority.split_once(':') {
            Some((h, p)) => (h, Some(p)),
            None => (authority, None),
        };
        if host.is_empty() || host.starts_with('.') || host.ends_with('.') || host.contains("..") {
            return Err(ProtoError::InvalidArgument("invalid url host".into()));
        }
        // Require strict ASCII/Punycode hostnames to block IDN homograph & fullwidth spoofing.
        if !host
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'.' | b'_'))
        {
            return Err(ProtoError::InvalidArgument(
                "url host contains invalid or non-ASCII characters".into(),
            ));
        }
        if let Some(port_str) = port_opt {
            validate_url_port(port_str)?;
        }
    }

    Ok(format!("{scheme}{rest}"))
}

fn validate_url_port(port_str: &str) -> Result<(), ProtoError> {
    if port_str.is_empty() || !port_str.bytes().all(|b| b.is_ascii_digit()) {
        return Err(ProtoError::InvalidArgument("invalid url port".into()));
    }
    let port: u16 = port_str
        .parse()
        .map_err(|_| ProtoError::InvalidArgument("url port out of range".into()))?;
    if port == 0 {
        return Err(ProtoError::InvalidArgument("url port must be > 0".into()));
    }
    Ok(())
}

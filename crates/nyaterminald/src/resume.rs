//! OSC 7577 (Program Resume Protocol) cryptographic verification, validation, and per-window
//! lifecycle tracking.
//!
//! Wire format:
//! `ESC ] 7577 ; <kv_pairs> : mac=<64-lower-hex> (BEL | ESC \)`
//!
//! Where `mac = hex(SHA-256(body_before_colon_mac + ":" + OSC7577_TOKEN))`.

use base64::Engine as _;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::time::{Duration, Instant};
use subtle::ConstantTimeEq;

/// Environment variable injected into each managed PTY window carrying its unique secret token.
pub const ENV_OSC7577_TOKEN: &str = "OSC7577_TOKEN";
/// Maximum permitted clock skew between a report's `time` field and daemon wall clock (60s per spec).
pub const MAX_CLOCK_SKEW_SECS: u64 = 60;
/// Maximum number of `argv` elements accepted in an OSC 7577 report or persisted resume record.
pub const MAX_ARGV_ELEMENTS: usize = 128;
/// Maximum total decoded UTF-8 bytes across all `argv` elements.
pub const MAX_ARGV_TOTAL_BYTES: usize = 16 * 1024;
/// Maximum decoded UTF-8 bytes for an optional `cwd` path.
pub const MAX_CWD_BYTES: usize = 4096;
/// Maximum concurrent active PIDs tracked per window (evicting lowest `seq` when exceeded).
pub const MAX_TRACKED_PIDS: usize = 16;
/// Maximum per-PID monotonic timestamps remembered to block replay within the skew window.
const MAX_TRACKED_TIMES: usize = 64;
/// Default grace window keeping a cold-restored resume command available while the restored
/// program boots and re-emits its own fresh OSC 7577 report.
pub const RESTORED_RESUME_GRACE: Duration = Duration::from_secs(15);

const SUPPORTED_KEYS: &[&str] = &["pid", "time", "argv", "cwd", "clear", "need", "mac"];

/// Generates a fresh 256-bit cryptographically random per-window `OSC7577_TOKEN` (43 ASCII chars).
pub fn generate_osc7577_token() -> String {
    let mut bytes = [0u8; 32];
    rand::rngs::OsRng.fill_bytes(&mut bytes);
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(bytes)
}

/// Verified, persisted resume metadata for a window.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PersistedResume {
    pub argv: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cwd: Option<String>,
    #[serde(default)]
    pub reported_at: i64,
}

impl PersistedResume {
    /// Validates `argv` and optional `cwd` against protocol bounds (used both on OSC 7577 ingest
    /// and when reloading `sessions.json` from disk).
    pub fn is_valid(&self) -> bool {
        validate_argv(&self.argv) && self.cwd.as_deref().map(validate_cwd).unwrap_or(true)
    }
}

/// Verified OSC 7577 report emitted by a process inside a managed PTY.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Osc7577Report {
    Set {
        pid: u32,
        time: i64,
        argv: Vec<String>,
        cwd: Option<String>,
    },
    Clear {
        pid: u32,
        time: i64,
    },
}

impl Osc7577Report {
    pub fn pid(&self) -> u32 {
        match self {
            Self::Set { pid, .. } | Self::Clear { pid, .. } => *pid,
        }
    }

    pub fn time(&self) -> i64 {
        match self {
            Self::Set { time, .. } | Self::Clear { time, .. } => *time,
        }
    }
}

/// Computes the raw 32-byte OSC 7577 MAC: `SHA-256(body + ":" + token)`.
pub fn compute_osc7577_mac(body: &str, token: &str) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(body.as_bytes());
    hasher.update(b":");
    hasher.update(token.as_bytes());
    let digest = hasher.finalize();
    let mut out = [0u8; 32];
    out.copy_from_slice(&digest);
    out
}

/// Formats a spec-compliant OSC 7577 `Set` escape sequence (using ST terminator `ESC \`).
pub fn format_osc7577_set(
    pid: u32,
    time: i64,
    argv: &[&str],
    cwd: Option<&str>,
    token: &str,
) -> Option<String> {
    let argv_owned: Vec<String> = argv.iter().map(|s| (*s).to_string()).collect();
    if pid == 0 || time <= 0 || token.is_empty() || !validate_argv(&argv_owned) {
        return None;
    }
    if let Some(c) = cwd
        && !validate_cwd(c)
    {
        return None;
    }
    let encoded_argv: Vec<String> = argv
        .iter()
        .map(|arg| base64::engine::general_purpose::STANDARD.encode(arg.as_bytes()))
        .collect();
    let mut body = format!("pid={pid}:time={time}:argv={}", encoded_argv.join(","));
    if let Some(c) = cwd {
        let encoded_cwd = base64::engine::general_purpose::STANDARD.encode(c.as_bytes());
        body.push_str(":cwd=");
        body.push_str(&encoded_cwd);
    }
    let mac = hex::encode(compute_osc7577_mac(&body, token));
    Some(format!("\x1b]7577;{body}:mac={mac}\x1b\\"))
}

/// Formats a spec-compliant OSC 7577 `Clear` escape sequence (`clear=1`, ST terminator `ESC \`).
pub fn format_osc7577_clear(pid: u32, time: i64, token: &str) -> Option<String> {
    if pid == 0 || time <= 0 || token.is_empty() {
        return None;
    }
    let body = format!("pid={pid}:time={time}:clear=1");
    let mac = hex::encode(compute_osc7577_mac(&body, token));
    Some(format!("\x1b]7577;{body}:mac={mac}\x1b\\"))
}

/// Parses and cryptographically verifies an incoming OSC 7577 payload body (the text after `7577;`).
///
/// Never trims `raw_body` before MAC verification, verifies `SHA-256(body + ":" + token)` in
/// constant time before decoding base64 fields, rejects duplicate keys and unknown `need=` entries,
/// and enforces strict clock skew and bounds checks.
pub fn verify_osc7577_report(raw_body: &str, token: &str, now_unix: i64) -> Option<Osc7577Report> {
    if raw_body.is_empty() || token.is_empty() {
        return None;
    }

    // 1. `mac=` MUST be the final field and MUST NOT appear earlier in `body`.
    let (body, mac_hex) = raw_body.rsplit_once(":mac=")?;
    if body.is_empty() || body.starts_with("mac=") || body.contains(":mac=") {
        return None;
    }
    if mac_hex.len() != 64
        || !mac_hex
            .bytes()
            .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
    {
        return None;
    }
    let mac_bytes = decode_hex_32(mac_hex)?;
    let expected_mac = compute_osc7577_mac(body, token);
    if !bool::from(mac_bytes.ct_eq(&expected_mac)) {
        return None;
    }

    // 2. Parse colon-separated `k=v` pairs, rejecting empty segments, missing `=`, and duplicates.
    let mut seen_keys: HashSet<&str> = HashSet::new();
    let mut pid: Option<u32> = None;
    let mut time: Option<i64> = None;
    let mut raw_argv: Option<&str> = None;
    let mut raw_cwd: Option<&str> = None;
    let mut clear_flag = false;

    for segment in body.split(':') {
        if segment.is_empty() {
            return None;
        }
        let (key, val) = segment.split_once('=')?;
        if key.is_empty() || !seen_keys.insert(key) {
            return None;
        }
        match key {
            "pid" => {
                let parsed = parse_strict_u32(val)?;
                if parsed == 0 {
                    return None;
                }
                pid = Some(parsed);
            }
            "time" => {
                let parsed = parse_strict_i64(val)?;
                if parsed <= 0 {
                    return None;
                }
                time = Some(parsed);
            }
            "argv" => {
                raw_argv = Some(val);
            }
            "cwd" => {
                raw_cwd = Some(val);
            }
            "clear" => {
                if val != "1" {
                    return None;
                }
                clear_flag = true;
            }
            "need" => {
                if val.is_empty() {
                    return None;
                }
                for req in val.split(',') {
                    if req.is_empty() || !SUPPORTED_KEYS.contains(&req) {
                        return None;
                    }
                }
            }
            "mac" => return None,
            _ => {
                // Unknown optional keys not listed in `need=` are ignored for forward compatibility.
            }
        }
    }

    let pid = pid?;
    let time = time?;

    // 3. Overflow-safe clock skew check.
    if now_unix.abs_diff(time) > MAX_CLOCK_SKEW_SECS {
        return None;
    }

    // 4. `clear=1` is mutually exclusive with `argv` and `cwd`.
    if clear_flag {
        if raw_argv.is_some() || raw_cwd.is_some() {
            return None;
        }
        return Some(Osc7577Report::Clear { pid, time });
    }

    // 5. Decode and validate `argv` and optional `cwd`.
    let argv_str = raw_argv?;
    if argv_str.is_empty() {
        return None;
    }
    let mut argv = Vec::new();
    let mut total_bytes = 0usize;
    for elem in argv_str.split(',') {
        if argv.len() >= MAX_ARGV_ELEMENTS {
            return None;
        }
        let decoded = if elem.is_empty() {
            String::new()
        } else {
            decode_strict_standard_b64_utf8(elem)?
        };
        if decoded.as_bytes().contains(&0) {
            return None;
        }
        total_bytes = total_bytes.checked_add(decoded.len())?;
        if total_bytes > MAX_ARGV_TOTAL_BYTES {
            return None;
        }
        argv.push(decoded);
    }
    if !validate_argv(&argv) {
        return None;
    }

    let cwd = match raw_cwd {
        Some(encoded) => {
            if encoded.is_empty() {
                return None;
            }
            let decoded = decode_strict_standard_b64_utf8(encoded)?;
            if !validate_cwd(&decoded) {
                return None;
            }
            Some(decoded)
        }
        None => None,
    };

    Some(Osc7577Report::Set {
        pid,
        time,
        argv,
        cwd,
    })
}

pub fn validate_argv(argv: &[String]) -> bool {
    if argv.is_empty() || argv.len() > MAX_ARGV_ELEMENTS {
        return false;
    }
    if argv[0].is_empty() {
        return false;
    }
    let mut total = 0usize;
    for arg in argv {
        if arg.as_bytes().contains(&0) {
            return false;
        }
        total = total.saturating_add(arg.len());
        if total > MAX_ARGV_TOTAL_BYTES {
            return false;
        }
    }
    true
}

pub fn validate_cwd(cwd: &str) -> bool {
    !cwd.is_empty()
        && cwd.len() <= MAX_CWD_BYTES
        && !cwd.as_bytes().contains(&0)
        && Path::new(cwd).is_absolute()
}

fn parse_strict_u32(s: &str) -> Option<u32> {
    if s.is_empty() || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    s.parse::<u32>().ok()
}

fn parse_strict_i64(s: &str) -> Option<i64> {
    if s.is_empty() || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    s.parse::<i64>().ok()
}

fn decode_strict_standard_b64_utf8(raw: &str) -> Option<String> {
    if raw.is_empty() {
        return Some(String::new());
    }
    if !raw
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/' | b'='))
    {
        return None;
    }
    let decoded = if raw.contains('=') {
        base64::engine::general_purpose::STANDARD.decode(raw).ok()?
    } else {
        base64::engine::general_purpose::STANDARD_NO_PAD
            .decode(raw)
            .ok()?
    };
    String::from_utf8(decoded).ok()
}

fn decode_hex_32(hex_str: &str) -> Option<[u8; 32]> {
    let mut out = [0u8; 32];
    hex::decode_to_slice(hex_str, &mut out).ok()?;
    Some(out)
}

/// Active verified resume entry owned by a live process inside a window.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResumeEntry {
    pub pid: u32,
    pub start_token: Option<u64>,
    pub argv: Vec<String>,
    pub cwd: Option<String>,
    pub reported_at: i64,
    pub seq: u64,
}

impl ResumeEntry {
    pub fn to_persisted(&self) -> PersistedResume {
        PersistedResume {
            argv: self.argv.clone(),
            cwd: self.cwd.clone(),
            reported_at: self.reported_at,
        }
    }
}

/// Serializable snapshot of `ResumeEntry` carried across in-place `execve` hot upgrades.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct HandoffResumeEntry {
    pub pid: u32,
    pub start_token: Option<u64>,
    pub argv: Vec<String>,
    pub cwd: Option<String>,
    pub reported_at: i64,
    pub seq: u64,
}

/// Serializable snapshot of `ResumeTracker` carried across in-place `execve` hot upgrades.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct HandoffResumeState {
    pub entries: Vec<HandoffResumeEntry>,
    pub next_seq: u64,
    pub last_accepted_time: Vec<(u32, i64)>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub grace_resume: Option<PersistedResume>,
    #[serde(default)]
    pub grace_remaining_ms: u64,
}

/// Per-window OSC 7577 lifecycle tracker owned by `WindowActor`.
#[derive(Debug, Clone, Default)]
pub struct ResumeTracker {
    entries: HashMap<u32, ResumeEntry>,
    next_seq: u64,
    last_accepted_time: HashMap<u32, i64>,
    grace: Option<(PersistedResume, Instant)>,
}

impl ResumeTracker {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn with_restored_grace(resume: PersistedResume, grace_duration: Duration) -> Self {
        let mut t = Self::new();
        if !grace_duration.is_zero() && resume.is_valid() {
            t.grace = Some((resume, Instant::now() + grace_duration));
        }
        t
    }

    pub fn has_entries(&self) -> bool {
        !self.entries.is_empty()
    }

    pub fn has_grace(&self) -> bool {
        self.grace.is_some()
    }

    pub fn grace_pair(&self) -> Option<(PersistedResume, Instant)> {
        self.grace.clone()
    }

    pub fn tracked_pids(&self) -> Vec<(u32, Option<u64>)> {
        self.entries
            .values()
            .map(|e| (e.pid, e.start_token))
            .collect()
    }

    /// Returns the currently effective resume record (most recent live OSC 7577 entry, or an
    /// unexpired cold-restored boot grace record).
    pub fn active_resume(&self, now: Instant) -> Option<PersistedResume> {
        if let Some(top) = self.entries.values().max_by_key(|e| e.seq) {
            return Some(top.to_persisted());
        }
        self.grace
            .as_ref()
            .and_then(|(r, deadline)| (now < *deadline).then(|| r.clone()))
    }

    /// Returns only the live verified OSC 7577 entry (excluding cold-restore boot grace).
    pub fn live_resume(&self) -> Option<PersistedResume> {
        self.entries
            .values()
            .max_by_key(|e| e.seq)
            .map(ResumeEntry::to_persisted)
    }

    /// Records a verified `Set` report for a verified live child PID.
    /// Returns `true` if the effective resume metadata or grace state changed.
    pub fn apply_set(
        &mut self,
        pid: u32,
        time: i64,
        start_token: Option<u64>,
        argv: Vec<String>,
        cwd: Option<String>,
    ) -> bool {
        if let Some(&prev) = self.last_accepted_time.get(&pid)
            && time < prev
        {
            return false;
        }
        let now = Instant::now();
        let before = self.active_resume(now);
        let had_grace = self.grace.take().is_some();

        self.record_accepted_time(pid, time);
        if !self.entries.contains_key(&pid)
            && self.entries.len() >= MAX_TRACKED_PIDS
            && let Some(oldest_pid) = self.entries.values().min_by_key(|e| e.seq).map(|e| e.pid)
        {
            self.entries.remove(&oldest_pid);
        }
        self.next_seq = self.next_seq.saturating_add(1);
        self.entries.insert(
            pid,
            ResumeEntry {
                pid,
                start_token,
                argv,
                cwd,
                reported_at: time,
                seq: self.next_seq,
            },
        );
        let after = self.active_resume(now);
        had_grace || before != after
    }

    /// Applies a verified `Clear` report (does NOT require `pid` to still be alive in the OS).
    /// Returns `true` if the effective resume metadata or grace state changed.
    pub fn apply_clear(&mut self, pid: u32, time: i64) -> bool {
        if let Some(&prev) = self.last_accepted_time.get(&pid)
            && time < prev
        {
            return false;
        }
        let now = Instant::now();
        let before = self.active_resume(now);
        let had_grace = self.grace.take().is_some();

        self.record_accepted_time(pid, time);
        self.entries.remove(&pid);

        let after = self.active_resume(now);
        had_grace || before != after
    }

    /// Prunes dead or PID-reused entries returned by the background poll task.
    /// Only removes an entry if its `start_token` matches the polled dead identity so a freshly
    /// replaced record for the same PID is never accidentally clobbered.
    pub fn prune_dead(&mut self, dead: &[(u32, Option<u64>)]) -> bool {
        if dead.is_empty() || self.entries.is_empty() {
            return false;
        }
        let now = Instant::now();
        let before = self.active_resume(now);
        let mut removed_any = false;
        for &(pid, dead_start_token) in dead {
            let matches_entry = self
                .entries
                .get(&pid)
                .is_some_and(|e| e.start_token == dead_start_token);
            if matches_entry {
                self.entries.remove(&pid);
                self.last_accepted_time.remove(&pid);
                removed_any = true;
            }
        }
        if !removed_any {
            return false;
        }
        before != self.active_resume(now)
    }

    /// Clears the cold-restore boot grace if it has expired; returns `true` if cleared.
    pub fn expire_grace_if_needed(&mut self, now: Instant) -> bool {
        if let Some((_, deadline)) = self.grace
            && now >= deadline
        {
            self.grace = None;
            return true;
        }
        false
    }

    /// Explicitly clears the cold-restore boot grace (e.g. after the restored command exits back
    /// to an interactive shell). Returns `true` if a grace record was cleared.
    pub fn clear_grace(&mut self) -> bool {
        self.grace.take().is_some()
    }

    pub fn export_handoff(&self, now: Instant) -> HandoffResumeState {
        let mut entries: Vec<HandoffResumeEntry> = self
            .entries
            .values()
            .map(|e| HandoffResumeEntry {
                pid: e.pid,
                start_token: e.start_token,
                argv: e.argv.clone(),
                cwd: e.cwd.clone(),
                reported_at: e.reported_at,
                seq: e.seq,
            })
            .collect();
        entries.sort_by_key(|e| e.seq);

        let mut last_accepted_time: Vec<(u32, i64)> = self
            .last_accepted_time
            .iter()
            .map(|(&p, &t)| (p, t))
            .collect();
        last_accepted_time.sort_by_key(|(p, _)| *p);

        let (grace_resume, grace_remaining_ms) = match &self.grace {
            Some((r, deadline)) if *deadline > now => (
                Some(r.clone()),
                deadline.saturating_duration_since(now).as_millis() as u64,
            ),
            _ => (None, 0),
        };

        HandoffResumeState {
            entries,
            next_seq: self.next_seq,
            last_accepted_time,
            grace_resume,
            grace_remaining_ms,
        }
    }

    pub fn from_handoff(state: HandoffResumeState, now: Instant) -> Self {
        let mut tracker = Self::new();
        let mut max_seq = state.next_seq;
        for entry in state.entries.into_iter().take(MAX_TRACKED_PIDS) {
            if entry.pid == 0 || !validate_argv(&entry.argv) {
                continue;
            }
            if let Some(ref c) = entry.cwd
                && !validate_cwd(c)
            {
                continue;
            }
            max_seq = max_seq.max(entry.seq);
            tracker.entries.insert(
                entry.pid,
                ResumeEntry {
                    pid: entry.pid,
                    start_token: entry.start_token,
                    argv: entry.argv,
                    cwd: entry.cwd,
                    reported_at: entry.reported_at,
                    seq: entry.seq,
                },
            );
        }
        tracker.next_seq = max_seq;
        for (pid, ts) in state.last_accepted_time.into_iter().take(MAX_TRACKED_TIMES) {
            if pid > 0 && ts > 0 {
                tracker.last_accepted_time.insert(pid, ts);
            }
        }
        if let Some(gr) = state.grace_resume
            && gr.is_valid()
            && state.grace_remaining_ms > 0
        {
            let capped_ms = state
                .grace_remaining_ms
                .min(RESTORED_RESUME_GRACE.as_millis() as u64);
            tracker.grace = Some((gr, now + Duration::from_millis(capped_ms)));
        }
        tracker
    }

    fn record_accepted_time(&mut self, pid: u32, time: i64) {
        if !self.last_accepted_time.contains_key(&pid)
            && self.last_accepted_time.len() >= MAX_TRACKED_TIMES
            && let Some(evict_pid) = self
                .last_accepted_time
                .iter()
                .filter(|(p, _)| !self.entries.contains_key(*p))
                .min_by_key(|(_, ts)| *ts)
                .map(|(&p, _)| p)
                .or_else(|| {
                    self.last_accepted_time
                        .iter()
                        .min_by_key(|(_, ts)| *ts)
                        .map(|(&p, _)| p)
                })
        {
            self.last_accepted_time.remove(&evict_pid);
        }
        self.last_accepted_time.insert(pid, time);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn extract_osc7577_body(seq: &str) -> &str {
        seq.strip_prefix("\x1b]7577;")
            .and_then(|s| s.strip_suffix("\x1b\\"))
            .expect("valid OSC 7577 frame")
    }

    #[test]
    fn generates_high_entropy_ascii_token() {
        let t1 = generate_osc7577_token();
        let t2 = generate_osc7577_token();
        assert_eq!(t1.len(), 43);
        assert_ne!(t1, t2);
        assert!(
            t1.bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
        );
    }

    #[test]
    fn verifies_valid_set_and_clear_reports_including_spaces_and_empty_args() {
        let token = generate_osc7577_token();
        let now = 1_750_000_000i64;
        let seq = format_osc7577_set(
            4242,
            now - 5,
            &["claude", "--resume", "sess id 'quoted'", ""],
            Some("/tmp/my project"),
            &token,
        )
        .unwrap();
        let body = extract_osc7577_body(&seq);
        let parsed = verify_osc7577_report(body, &token, now).expect("valid set");
        assert_eq!(
            parsed,
            Osc7577Report::Set {
                pid: 4242,
                time: now - 5,
                argv: vec![
                    "claude".into(),
                    "--resume".into(),
                    "sess id 'quoted'".into(),
                    String::new(),
                ],
                cwd: Some("/tmp/my project".into()),
            }
        );

        let clear_seq = format_osc7577_clear(4242, now, &token).unwrap();
        let clear_body = extract_osc7577_body(&clear_seq);
        assert_eq!(
            verify_osc7577_report(clear_body, &token, now),
            Some(Osc7577Report::Clear {
                pid: 4242,
                time: now,
            })
        );
    }

    #[test]
    fn rejects_tampered_mac_wrong_token_skew_duplicates_unknown_need_and_bad_values() {
        let token = generate_osc7577_token();
        let now = 1_750_000_000i64;
        let seq = format_osc7577_set(100, now, &["nvim", "-S", "s.vim"], None, &token).unwrap();
        let body = extract_osc7577_body(&seq);

        // Wrong token
        assert!(verify_osc7577_report(body, "wrong-token", now).is_none());
        // Uppercase MAC rejected
        let (prefix, mac) = body.rsplit_once(":mac=").unwrap();
        let upper_body = format!("{prefix}:mac={}", mac.to_ascii_uppercase());
        assert!(verify_osc7577_report(&upper_body, &token, now).is_none());
        // Leading/trailing whitespace rejected (no trimming before MAC)
        assert!(verify_osc7577_report(&format!(" {body}"), &token, now).is_none());
        // Clock skew > 60s (both past and future, plus i64::MIN overflow safety)
        assert!(verify_osc7577_report(body, &token, now + 61).is_none());
        assert!(verify_osc7577_report(body, &token, now - 61).is_none());
        assert!(verify_osc7577_report(body, &token, i64::MIN).is_none());

        // Helper to sign arbitrary bodies with valid MAC
        let sign = |b: &str| {
            let m = hex::encode(compute_osc7577_mac(b, &token));
            format!("{b}:mac={m}")
        };

        // Duplicate key
        let dup = sign(&format!("pid=10:pid=20:time={now}:clear=1"));
        assert!(verify_osc7577_report(&dup, &token, now).is_none());
        // `clear=1` + `argv` or `cwd` mutually exclusive
        let both = sign(&format!("pid=10:time={now}:clear=1:argv=bHM="));
        assert!(verify_osc7577_report(&both, &token, now).is_none());
        let clear_cwd = sign(&format!("pid=10:time={now}:clear=1:cwd=L3RtcA=="));
        assert!(verify_osc7577_report(&clear_cwd, &token, now).is_none());
        // `clear=0` invalid
        let clear0 = sign(&format!("pid=10:time={now}:clear=0"));
        assert!(verify_osc7577_report(&clear0, &token, now).is_none());
        // Unknown `need=` rejected
        let bad_need = sign(&format!("pid=10:time={now}:argv=bHM=:need=pid,future_ext"));
        assert!(verify_osc7577_report(&bad_need, &token, now).is_none());
        // Known `need=` + unknown optional key accepted
        let ok_need = sign(&format!(
            "pid=10:time={now}:argv=bHM=:need=pid,argv:extra=ignored"
        ));
        assert!(verify_osc7577_report(&ok_need, &token, now).is_some());
        // Leading `+` in decimal fields rejected
        let plus_pid = sign(&format!("pid=+10:time={now}:clear=1"));
        assert!(verify_osc7577_report(&plus_pid, &token, now).is_none());
        // Relative cwd rejected
        let rel_cwd = base64::engine::general_purpose::STANDARD.encode("relative/dir");
        let bad_cwd = sign(&format!("pid=10:time={now}:argv=bHM=:cwd={rel_cwd}"));
        assert!(verify_osc7577_report(&bad_cwd, &token, now).is_none());
        // Empty argv[0] rejected
        let empty_arg0 = sign(&format!("pid=10:time={now}:argv=,bHM="));
        assert!(verify_osc7577_report(&empty_arg0, &token, now).is_none());
        // Embedded NUL byte in argv rejected
        let nul_arg = base64::engine::general_purpose::STANDARD.encode(b"ls\0bad");
        let bad_nul = sign(&format!("pid=10:time={now}:argv={nul_arg}"));
        assert!(verify_osc7577_report(&bad_nul, &token, now).is_none());
        // Duplicate mac= rejected
        let fake_mac = "0".repeat(64);
        let dup_mac = sign(&format!("pid=10:time={now}:clear=1:mac={fake_mac}"));
        assert!(verify_osc7577_report(&dup_mac, &token, now).is_none());
        // Unpadded standard base64 accepted, URL-safe `-`/`_` rejected
        let unpadded = base64::engine::general_purpose::STANDARD_NO_PAD.encode("claude");
        let ok_unpadded = sign(&format!("pid=10:time={now}:argv={unpadded}"));
        assert!(verify_osc7577_report(&ok_unpadded, &token, now).is_some());
        let bad_urlsafe = sign(&format!("pid=10:time={now}:argv=YWJj-_8="));
        assert!(verify_osc7577_report(&bad_urlsafe, &token, now).is_none());
    }

    #[test]
    fn tracker_handles_nested_pids_monotonic_time_eviction_pruning_and_handoff() {
        let mut tracker = ResumeTracker::with_restored_grace(
            PersistedResume {
                argv: vec!["old-claude".into()],
                cwd: Some("/tmp".into()),
                reported_at: 100,
            },
            Duration::from_secs(15),
        );
        let now = Instant::now();
        assert_eq!(
            tracker.active_resume(now).unwrap().argv,
            vec!["old-claude".to_string()]
        );

        // Parent agent reports
        assert!(tracker.apply_set(
            100,
            1000,
            Some(111),
            vec!["claude".into(), "--resume".into(), "a".into()],
            Some("/repo".into()),
        ));
        assert!(!tracker.has_grace());
        assert_eq!(tracker.active_resume(now).unwrap().argv[0], "claude");

        // Older timestamp for same PID is rejected (anti-replay inside 60s window)
        assert!(!tracker.apply_set(
            100,
            999,
            Some(111),
            vec!["stale".into()],
            Some("/repo".into()),
        ));
        assert_eq!(tracker.active_resume(now).unwrap().argv[0], "claude");

        // Nested child editor reports -> becomes active
        assert!(tracker.apply_set(
            200,
            1001,
            Some(222),
            vec!["nvim".into(), "main.rs".into()],
            Some("/repo".into()),
        ));
        assert_eq!(tracker.active_resume(now).unwrap().argv[0], "nvim");

        // Mismatched start_token does NOT prune PID 200
        assert!(!tracker.prune_dead(&[(200, Some(999))]));
        assert_eq!(tracker.active_resume(now).unwrap().argv[0], "nvim");

        // Matching dead start_token prunes PID 200 -> falls back to parent agent PID 100!
        assert!(tracker.prune_dead(&[(200, Some(222))]));
        assert_eq!(tracker.active_resume(now).unwrap().argv[0], "claude");

        // Handoff roundtrip preserves state
        let exported = tracker.export_handoff(now);
        let mut restored = ResumeTracker::from_handoff(exported, now);
        assert_eq!(restored.active_resume(now).unwrap().argv[0], "claude");

        // Clear removes PID 100
        assert!(restored.apply_clear(100, 1002));
        assert!(restored.active_resume(now).is_none());

        // Eviction policy: inserting > MAX_TRACKED_PIDS evicts lowest seq
        for i in 1..=(MAX_TRACKED_PIDS as u32 + 2) {
            restored.apply_set(
                1000 + i,
                2000 + i as i64,
                Some(i as u64),
                vec!["p".into()],
                None,
            );
        }
        assert_eq!(restored.tracked_pids().len(), MAX_TRACKED_PIDS);
        assert!(
            restored
                .tracked_pids()
                .iter()
                .all(|(p, _)| *p != 1001 && *p != 1002)
        );
    }
}

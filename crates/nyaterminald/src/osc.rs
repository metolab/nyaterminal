//! Pure, self-contained ECMA-48 / VT500 OSC & terminal mode stream parser for `nyaterminald`.
//!
//! Supported protocols:
//! - OSC 0 / 2: Window title
//! - OSC 7: Current working directory (`file://host/path`, verified against local hostname)
//! - OSC 8: Hyperlinks (`8;params;uri`)
//! - OSC 9: iTerm2/ConEmu notifications & `OSC 9;4` progress bars
//! - OSC 10 / 11 / 12: Foreground / background / cursor color query detection & passive reply cache
//! - OSC 99: Kitty rich desktop notifications (raw-byte chunked `d=0/1`, `p=title/body`, `e=1` base64, `u=` urgency, TTL)
//! - OSC 133: Shell integration (`A`/`B`/`C`/`D;<exit_code>`, exact marker match)
//! - OSC 777: rxvt / Ghostty notifications (`notify;title;body`)
//! - OSC 7501: Program Status Protocol (capability probe `?`, full structured state reports)
//! - OSC 7577: Program Resume Protocol (direct PTY stream only; ignored inside `tmux` DCS passthrough)
//! - `tmux` DCS passthrough (`ESC P tmux; ... ESC \`) unwrapping without locking on non-tmux DCS
//! - Full ECMA-48 control-string states (`APC`, `SOS`, `PM`, `CAN`/`SUB` abort)
//! - CSI compound DECSET/DECRST (`?1004`, `?2026`, `?1049`/`?1047`/`?47`), dual primary/alt Kitty keyboard stacks, CPR query (`6n`)

use base64::Engine as _;
use memchr::memchr3;
use nyaterminal_proto::{BlockedKind, ProgressState, TerminalProgress};
use std::borrow::Cow;
use std::collections::HashMap;
use std::sync::OnceLock;
use std::time::{Duration, Instant};

const MAX_OSC_BYTES: usize = 32 * 1024;
const MAX_DCS_BYTES: usize = 16 * 1024;
const MAX_CSI_BYTES: usize = 128;
const MAX_KITTY_PENDING: usize = 16;
const MAX_KITTY_FIELD_BYTES: usize = 8 * 1024;
const KITTY_PENDING_TTL: Duration = Duration::from_secs(60);
const MAX_HYPERLINK_URI_BYTES: usize = 2048;
const MAX_HYPERLINK_PARAMS_BYTES: usize = 512;

/// String terminator used by an incoming OSC sequence so query replies match the caller.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OscTerminator {
    Bel,
    St,
}

impl OscTerminator {
    pub fn as_bytes(self) -> &'static [u8] {
        match self {
            Self::Bel => b"\x07",
            Self::St => b"\x1b\\",
        }
    }
}

/// Program Status Protocol (OSC 7501) state values.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProgramStatusState {
    Idle,
    Working,
    Blocked,
    Done,
    Error,
    Clear,
}

/// Parsed OSC 7501 Program Status Protocol report.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProgramStatusReport {
    /// Hierarchical path (`""` for root, `"a/b"` for nested subtask).
    pub id: String,
    pub state: ProgramStatusState,
    /// Sub-kind valid when `state == Blocked` (`permission` | `question` | `auth`).
    pub kind: Option<BlockedKind>,
    /// Percentage `0..=100` valid when `state` is `Working` or `Blocked`.
    pub progress: Option<u8>,
    pub app: Option<String>,
    pub title: Option<String>,
    pub msg: Option<String>,
}

/// Unified desktop notification parsed from OSC 9 / 99 / 777.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OscNotification {
    pub title: Option<String>,
    pub body: Option<String>,
    /// `0` = low, `1` = normal (default), `2` = critical.
    pub urgency: u8,
}

impl OscNotification {
    pub fn formatted_summary(&self) -> Option<String> {
        let title = self
            .title
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let body = self
            .body
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());
        match (title, body) {
            (Some(t), Some(b)) if t != b => Some(format!("{t}: {b}")),
            (Some(t), _) => Some(t.to_string()),
            (None, Some(b)) => Some(b.to_string()),
            (None, None) => None,
        }
    }
}

/// Shell integration semantic prompt markers (OSC 133).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ShellMarker {
    PromptStart,
    PromptEnd,
    CommandStart,
    CommandEnd { exit_code: Option<i32> },
}

/// Sanitized OSC 8 hyperlink metadata.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct HyperlinkSpec {
    pub params: String,
    pub uri: String,
}

/// Dynamic color query codes (OSC 10 / 11 / 12).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ColorQueryCode {
    Foreground = 10,
    Background = 11,
    Cursor = 12,
}

/// Semantic events extracted from a raw PTY output stream.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OscEvent {
    Title(String),
    Cwd(String),
    Notification(OscNotification),
    Progress(Option<TerminalProgress>),
    ShellIntegration(ShellMarker),
    ProgramStatus(ProgramStatusReport),
    ProgramStatusQuery(OscTerminator),
    /// Raw OSC 7577 body (cryptographically verified in `resume.rs` against per-window `OSC7577_TOKEN`).
    ProgramResume(String),
    ColorQuery {
        code: ColorQueryCode,
        terminator: OscTerminator,
    },
    /// PTY emitted a Cursor Position Report query (`CSI 6 n` / `CSI ? 6 n`).
    CprQuery,
    /// `Some(spec)` opens a hyperlink; `None` closes the active hyperlink.
    Hyperlink(Option<HyperlinkSpec>),
    /// Indicates screen/scrollback clear or alt-screen transition for hyperlink pruning & alt backup.
    ScreenCleared {
        primary_visible: bool,
        scrollback: bool,
        alt_screen: bool,
    },
}

#[derive(Debug, Clone)]
struct PendingKittyNotification {
    title_bytes: Vec<u8>,
    body_bytes: Vec<u8>,
    urgency: u8,
    updated_at: Instant,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ScanState {
    Normal,
    Esc,
    Osc,
    OscEsc,
    Dcs,
    DcsEsc,
    Csi,
    /// Non-parsed ECMA-48 control strings (`APC` `ESC _`, `SOS` `ESC X`, `PM` `ESC ^`).
    ControlString,
    ControlStringEsc,
}

/// Streaming ECMA-48 OSC/DCS/CSI scanner that tracks restorable terminal state and emits typed [`OscEvent`]s.
pub struct StreamScanner {
    state: ScanState,
    buf: Vec<u8>,
    overflow: bool,
    kitty_pending: HashMap<String, PendingKittyNotification>,
    pub title: String,
    pub cwd: Option<String>,
    pub progress: Option<TerminalProgress>,
    pub focus_reporting: bool,
    pub sync_output_active: bool,
    pub in_band_resize: bool,
    pub in_alt_screen: bool,
    pub kitty_kbd_stack_primary: Vec<u32>,
    pub kitty_kbd_stack_alt: Vec<u32>,
}

impl Default for StreamScanner {
    fn default() -> Self {
        Self::new()
    }
}

impl StreamScanner {
    pub fn new() -> Self {
        Self {
            state: ScanState::Normal,
            buf: Vec::with_capacity(256),
            overflow: false,
            kitty_pending: HashMap::new(),
            title: String::new(),
            cwd: None,
            progress: None,
            focus_reporting: false,
            sync_output_active: false,
            in_band_resize: false,
            in_alt_screen: false,
            kitty_kbd_stack_primary: Vec::new(),
            kitty_kbd_stack_alt: Vec::new(),
        }
    }

    pub fn is_normal(&self) -> bool {
        matches!(self.state, ScanState::Normal)
    }

    pub fn feed(&mut self, bytes: &[u8]) -> Vec<OscEvent> {
        let mut events = Vec::new();
        self.feed_into(bytes, true, &mut events);
        events
    }

    fn dispatch_esc_byte(&mut self, b: u8, events: &mut Vec<OscEvent>) {
        match b {
            b']' => {
                self.buf.clear();
                self.overflow = false;
                self.state = ScanState::Osc;
            }
            b'[' => {
                self.buf.clear();
                self.overflow = false;
                self.state = ScanState::Csi;
            }
            b'P' => {
                self.buf.clear();
                self.overflow = false;
                self.state = ScanState::Dcs;
            }
            b'_' | b'X' | b'^' => {
                // APC (`ESC _`), SOS (`ESC X`), PM (`ESC ^`)
                self.buf.clear();
                self.overflow = false;
                self.state = ScanState::ControlString;
            }
            0x1b => {
                // Consecutive ESC (`\x1b\x1b]0;...`): stay in Esc so the next introducer is not dropped!
                self.state = ScanState::Esc;
            }
            b'c' => {
                // RIS hard reset clears extended modes, progress, pending OSC 99, hyperlinks.
                self.focus_reporting = false;
                self.sync_output_active = false;
                self.in_band_resize = false;
                self.in_alt_screen = false;
                self.kitty_kbd_stack_primary.clear();
                self.kitty_kbd_stack_alt.clear();
                self.progress = None;
                self.kitty_pending.clear();
                events.push(OscEvent::Progress(None));
                events.push(OscEvent::Hyperlink(None));
                events.push(OscEvent::ScreenCleared {
                    primary_visible: true,
                    scrollback: true,
                    alt_screen: true,
                });
                self.state = ScanState::Normal;
            }
            _ => self.state = ScanState::Normal,
        }
    }

    fn abort_sequence(&mut self) {
        self.buf.clear();
        self.overflow = false;
        self.state = ScanState::Normal;
    }

    fn feed_into(&mut self, bytes: &[u8], allow_dcs_unwrap: bool, events: &mut Vec<OscEvent>) {
        let mut i = 0;
        while i < bytes.len() {
            // SIMD bulk skip while in Normal state.
            if self.state == ScanState::Normal {
                match memchr3(0x1b, 0x18, 0x1a, &bytes[i..]) {
                    Some(offset) => {
                        let b = bytes[i + offset];
                        i += offset + 1;
                        if b == 0x1b {
                            self.state = ScanState::Esc;
                        }
                        continue;
                    }
                    None => break,
                }
            }

            let b = bytes[i];
            i += 1;

            // ECMA-48 §8.3.6 / §8.3.148: CAN (0x18) and SUB (0x1A) abort any active sequence.
            if b == 0x18 || b == 0x1a {
                self.abort_sequence();
                continue;
            }

            match self.state {
                ScanState::Normal => unreachable!(),
                ScanState::Esc => self.dispatch_esc_byte(b, events),
                ScanState::Osc => {
                    if b == 0x07 {
                        if !self.overflow {
                            let raw = std::mem::take(&mut self.buf);
                            self.handle_osc(&raw, OscTerminator::Bel, allow_dcs_unwrap, events);
                            self.buf = raw;
                        }
                        self.abort_sequence();
                    } else if b == 0x1b {
                        self.state = ScanState::OscEsc;
                    } else if !self.overflow {
                        if self.buf.len() < MAX_OSC_BYTES {
                            self.buf.push(b);
                        } else {
                            self.overflow = true;
                        }
                    }
                }
                ScanState::OscEsc => {
                    if b == b'\\' {
                        if !self.overflow {
                            let raw = std::mem::take(&mut self.buf);
                            self.handle_osc(&raw, OscTerminator::St, allow_dcs_unwrap, events);
                            self.buf = raw;
                        }
                        self.abort_sequence();
                    } else {
                        // Unterminated OSC interrupted by a new ESC sequence.
                        self.buf.clear();
                        self.overflow = false;
                        self.dispatch_esc_byte(b, events);
                    }
                }
                ScanState::Dcs => {
                    if b == 0x1b {
                        self.state = ScanState::DcsEsc;
                    } else if !self.overflow {
                        if self.buf.len() < MAX_DCS_BYTES {
                            self.buf.push(b);
                        } else {
                            self.overflow = true;
                        }
                    }
                }
                ScanState::DcsEsc => {
                    if b == b'\\' {
                        if allow_dcs_unwrap
                            && !self.overflow
                            && let Some(rest) = self.buf.strip_prefix(b"tmux;")
                        {
                            let unescaped = unescape_tmux_dcs(rest);
                            let saved_buf = std::mem::take(&mut self.buf);
                            self.state = ScanState::Normal;
                            self.overflow = false;
                            self.feed_into(&unescaped, false, events);
                            self.buf = saved_buf;
                        }
                        self.abort_sequence();
                    } else if b == 0x1b && self.buf.starts_with(b"tmux;") {
                        // ONLY `tmux;` passthrough embeds doubled ESC inside DCS — handle even
                        // after overflow so inner ESC bytes don't escape to top-level Esc state!
                        if !self.overflow {
                            if self.buf.len() + 2 <= MAX_DCS_BYTES {
                                self.buf.push(0x1b);
                                self.buf.push(0x1b);
                            } else {
                                self.overflow = true;
                            }
                        }
                        self.state = ScanState::Dcs;
                    } else {
                        // Non-tmux DCS interrupted by another ESC sequence -> exit cleanly and
                        // dispatch so stray `ESC P` from binary `cat` never locks the scanner!
                        self.buf.clear();
                        self.overflow = false;
                        self.dispatch_esc_byte(b, events);
                    }
                }
                ScanState::ControlString => {
                    if b == 0x1b {
                        self.state = ScanState::ControlStringEsc;
                    }
                }
                ScanState::ControlStringEsc => {
                    if b == b'\\' {
                        self.abort_sequence();
                    } else {
                        self.buf.clear();
                        self.overflow = false;
                        self.dispatch_esc_byte(b, events);
                    }
                }
                ScanState::Csi => {
                    if b == 0x1b {
                        self.buf.clear();
                        self.overflow = false;
                        self.state = ScanState::Esc;
                    } else if (0x40..=0x7e).contains(&b) {
                        if !self.overflow && self.buf.len() < MAX_CSI_BYTES {
                            self.buf.push(b);
                            self.handle_csi(events);
                        }
                        self.abort_sequence();
                    } else if !self.overflow {
                        if self.buf.len() < MAX_CSI_BYTES {
                            self.buf.push(b);
                        } else {
                            self.overflow = true;
                        }
                    }
                }
            }
        }
    }

    fn handle_osc(
        &mut self,
        raw: &[u8],
        terminator: OscTerminator,
        allow_dcs_unwrap: bool,
        events: &mut Vec<OscEvent>,
    ) {
        let Ok(text) = std::str::from_utf8(raw) else {
            return;
        };
        let Some((code, body)) = text.split_once(';') else {
            return;
        };

        match code {
            "0" | "2" => {
                self.title = body.to_string();
                events.push(OscEvent::Title(self.title.clone()));
            }
            "7" => {
                if let Some(path) = parse_osc7_cwd(body) {
                    self.cwd = Some(path.clone());
                    events.push(OscEvent::Cwd(path));
                }
            }
            "8" => {
                if let Some(link_ev) = parse_osc8(body) {
                    events.push(OscEvent::Hyperlink(link_ev));
                }
            }
            "9" => {
                if let Some(rest) = body.strip_prefix("4;") {
                    if let Some(progress) = parse_osc9_progress(rest) {
                        self.progress = progress;
                        events.push(OscEvent::Progress(progress));
                    }
                } else if body == "4" {
                    self.progress = None;
                    events.push(OscEvent::Progress(None));
                } else if !body.trim().is_empty() {
                    events.push(OscEvent::Notification(OscNotification {
                        title: None,
                        body: Some(body.trim().to_string()),
                        urgency: 1,
                    }));
                }
            }
            "10" if body == "?" => {
                events.push(OscEvent::ColorQuery {
                    code: ColorQueryCode::Foreground,
                    terminator,
                });
            }
            "11" if body == "?" => {
                events.push(OscEvent::ColorQuery {
                    code: ColorQueryCode::Background,
                    terminator,
                });
            }
            "12" if body == "?" => {
                events.push(OscEvent::ColorQuery {
                    code: ColorQueryCode::Cursor,
                    terminator,
                });
            }
            "99" => {
                if let Some(notif) = self.handle_osc99(body) {
                    events.push(OscEvent::Notification(notif));
                }
            }
            "133" => {
                if let Some(marker) = parse_osc133(body) {
                    if matches!(
                        marker,
                        ShellMarker::PromptStart | ShellMarker::CommandEnd { .. }
                    ) {
                        self.progress = None;
                    }
                    events.push(OscEvent::ShellIntegration(marker));
                }
            }
            "777" => {
                // rxvt / Ghostty notify: 777;notify;title;body
                if let Some(rest) = body.strip_prefix("notify;") {
                    let (title, msg) = match rest.split_once(';') {
                        Some((t, b)) => (non_empty_trim(t), non_empty_trim(b)),
                        None => (None, non_empty_trim(rest)),
                    };
                    if title.is_some() || msg.is_some() {
                        events.push(OscEvent::Notification(OscNotification {
                            title,
                            body: msg,
                            urgency: 1,
                        }));
                    }
                }
            }
            "7501" => {
                let trimmed = body.trim();
                if trimmed == "?" {
                    events.push(OscEvent::ProgramStatusQuery(terminator));
                } else if let Some(report) = parse_osc7501(trimmed) {
                    events.push(OscEvent::ProgramStatus(report));
                }
            }
            "7577" if allow_dcs_unwrap => {
                events.push(OscEvent::ProgramResume(body.to_string()));
            }
            _ => {}
        }
    }

    fn handle_osc99(&mut self, body: &str) -> Option<OscNotification> {
        let (meta_str, raw_payload) = body.split_once(';')?;
        let mut id = String::new();
        let mut done = true;
        let mut payload_type = "title";
        let mut base64_encoded = false;
        let mut urgency: Option<u8> = None;

        for pair in meta_str.split(':').filter(|s| !s.is_empty()) {
            let Some((k, v)) = pair.split_once('=') else {
                continue;
            };
            match k {
                "i" => id = v.to_string(),
                "d" => done = v != "0",
                "p" => payload_type = v,
                "e" => base64_encoded = v == "1",
                "u" => {
                    if let Ok(u) = v.parse::<u8>() {
                        urgency = Some(u.min(2));
                    }
                }
                _ => {}
            }
        }

        if payload_type == "?" {
            return None;
        }
        if payload_type == "close" {
            self.kitty_pending.remove(&id);
            return None;
        }

        let now = Instant::now();
        // Purge expired incomplete notifications.
        self.kitty_pending
            .retain(|_, v| now.saturating_duration_since(v.updated_at) <= KITTY_PENDING_TTL);

        // Decode chunk bytes without forcing UTF-8 boundary validity on intermediate chunks!
        let chunk_bytes = if base64_encoded {
            decode_base64_bytes(raw_payload)?
        } else {
            raw_payload.as_bytes().to_vec()
        };

        if !self.kitty_pending.contains_key(&id)
            && self.kitty_pending.len() >= MAX_KITTY_PENDING
            && let Some(oldest_key) = self
                .kitty_pending
                .iter()
                .min_by_key(|(_, v)| v.updated_at)
                .map(|(k, _)| k.clone())
        {
            self.kitty_pending.remove(&oldest_key);
        }

        let entry =
            self.kitty_pending
                .entry(id.clone())
                .or_insert_with(|| PendingKittyNotification {
                    title_bytes: Vec::new(),
                    body_bytes: Vec::new(),
                    urgency: 1,
                    updated_at: now,
                });
        entry.updated_at = now;
        if let Some(u) = urgency {
            entry.urgency = u;
        }
        match payload_type {
            "body" => {
                append_bounded_bytes(&mut entry.body_bytes, &chunk_bytes, MAX_KITTY_FIELD_BYTES)
            }
            "title" => {
                append_bounded_bytes(&mut entry.title_bytes, &chunk_bytes, MAX_KITTY_FIELD_BYTES)
            }
            _ => {}
        }

        if !done {
            return None;
        }

        let completed = self.kitty_pending.remove(&id)?;
        let title_str = String::from_utf8_lossy(&completed.title_bytes);
        let body_str = String::from_utf8_lossy(&completed.body_bytes);
        let title = non_empty_trim(&title_str);
        let body = non_empty_trim(&body_str);
        if title.is_none() && body.is_none() {
            return None;
        }
        Some(OscNotification {
            title,
            body,
            urgency: completed.urgency,
        })
    }

    fn handle_csi(&mut self, events: &mut Vec<OscEvent>) {
        let Ok(seq) = std::str::from_utf8(&self.buf) else {
            return;
        };
        let Some(final_ch) = seq.chars().last() else {
            return;
        };
        let params = &seq[..seq.len() - final_ch.len_utf8()];

        // Compound DEC Private Modes (`CSI ? p1;p2;... h/l`)
        if let Some(private_params) = params.strip_prefix('?')
            && matches!(final_ch, 'h' | 'l')
        {
            let enable = final_ch == 'h';
            for p in private_params.split(';') {
                match p {
                    "1004" => self.focus_reporting = enable,
                    "2026" => self.sync_output_active = enable,
                    "2048" => self.in_band_resize = enable,
                    "1049" | "1047" | "47" => {
                        self.in_alt_screen = enable;
                        if !enable {
                            self.kitty_kbd_stack_alt.clear();
                        }
                        events.push(OscEvent::ScreenCleared {
                            primary_visible: false,
                            scrollback: false,
                            alt_screen: true,
                        });
                    }
                    _ => {}
                }
            }
            return;
        }

        // DECSTR soft terminal reset (`CSI ! p`): clear sync output only, preserving alt screen.
        if final_ch == 'p' && params == "!" {
            self.sync_output_active = false;
            return;
        }

        // DSR Cursor Position Report query (`CSI 6 n` / `CSI ? 6 n`)
        if final_ch == 'n' && matches!(params, "6" | "?6") {
            events.push(OscEvent::CprQuery);
            return;
        }

        // Kitty keyboard protocol stack (maintained independently for primary & alternate screen)
        if final_ch == 'u' {
            if let Some(rest) = params.strip_prefix('>') {
                let flags: u32 = rest.parse().unwrap_or(0);
                let stack = if self.in_alt_screen {
                    &mut self.kitty_kbd_stack_alt
                } else {
                    &mut self.kitty_kbd_stack_primary
                };
                if stack.len() < 16 {
                    stack.push(flags);
                }
                return;
            }
            if let Some(rest) = params.strip_prefix('<') {
                let count: usize = rest.parse().unwrap_or(1).max(1);
                let stack = if self.in_alt_screen {
                    &mut self.kitty_kbd_stack_alt
                } else {
                    &mut self.kitty_kbd_stack_primary
                };
                let pop_n = count.min(stack.len());
                let new_len = stack.len() - pop_n;
                stack.truncate(new_len);
                return;
            }
            if let Some(rest) = params.strip_prefix('=') {
                let mut parts = rest.split(';');
                let flags_str = parts.next().unwrap_or("");
                let flags: u32 = if flags_str.is_empty() {
                    0
                } else if let Ok(v) = flags_str.parse() {
                    v
                } else {
                    return;
                };
                let mode: u32 = match parts.next() {
                    None | Some("") => 1,
                    Some(s) => match s.parse() {
                        Ok(m) => m,
                        Err(_) => return,
                    },
                };
                let stack = if self.in_alt_screen {
                    &mut self.kitty_kbd_stack_alt
                } else {
                    &mut self.kitty_kbd_stack_primary
                };
                if let Some(top) = stack.last_mut() {
                    match mode {
                        1 => *top = flags,
                        2 => *top |= flags,
                        3 => *top &= !flags,
                        _ => {}
                    }
                } else {
                    let resulting = match mode {
                        1 | 2 => flags,
                        3 => 0,
                        _ => return,
                    };
                    if resulting != 0 && stack.len() < 16 {
                        stack.push(resulting);
                    }
                }
                return;
            }
        }

        if final_ch == 'J' {
            match params {
                "2" => {
                    // Only clear whichever screen is currently active (never wipe primary links
                    // when `vim`/`htop` runs `CSI 2 J` inside the alternate screen!).
                    events.push(OscEvent::ScreenCleared {
                        primary_visible: !self.in_alt_screen,
                        scrollback: false,
                        alt_screen: self.in_alt_screen,
                    });
                }
                "3" => {
                    events.push(OscEvent::ScreenCleared {
                        primary_visible: false,
                        scrollback: true,
                        alt_screen: false,
                    });
                }
                _ => {}
            }
        }
    }

    /// Emits only the primary screen Kitty keyboard protocol stack (called before `\x1b[?1049h`
    /// during Alt-Screen snapshot restoration so exiting Alt-Screen restores the primary stack).
    pub fn emit_primary_kitty_stack(&self, out: &mut Vec<u8>) {
        for &flags in &self.kitty_kbd_stack_primary {
            out.extend_from_slice(format!("\x1b[>{flags}u").as_bytes());
        }
    }

    /// Emits VT sequences restoring tracked OSC/CSI modes onto a newly attached terminal surface.
    pub fn emit_restoration_vt(&self, out: &mut Vec<u8>) {
        if !self.title.is_empty() {
            out.extend_from_slice(b"\x1b]0;");
            out.extend_from_slice(self.title.as_bytes());
            out.push(0x07);
        }
        if let Some(cwd) = &self.cwd {
            out.extend_from_slice(b"\x1b]7;file://localhost");
            out.extend_from_slice(percent_encode_path(cwd).as_bytes());
            out.push(0x07);
        }
        if let Some(progress) = self.progress {
            let code = match progress.state {
                ProgressState::Normal => 1,
                ProgressState::Error => 2,
                ProgressState::Indeterminate => 3,
                ProgressState::Paused => 4,
            };
            match progress.percent {
                Some(pct) => {
                    out.extend_from_slice(format!("\x1b]9;4;{code};{pct}\x1b\\").as_bytes());
                }
                None => {
                    out.extend_from_slice(format!("\x1b]9;4;{code}\x1b\\").as_bytes());
                }
            }
        }
        if self.focus_reporting {
            out.extend_from_slice(b"\x1b[?1004h");
        }
        if self.in_band_resize {
            out.extend_from_slice(b"\x1b[?2048h");
        }
        let active_stack = if self.in_alt_screen {
            &self.kitty_kbd_stack_alt
        } else {
            &self.kitty_kbd_stack_primary
        };
        for &flags in active_stack {
            out.extend_from_slice(format!("\x1b[>{flags}u").as_bytes());
        }
    }
}

/// Passive cache of client terminal foreground/background/cursor colors (`OSC 10/11/12`)
/// used to answer theme queries immediately when no interactive client is attached.
#[derive(Debug, Clone)]
pub struct ColorQueryCache {
    fg: String,
    bg: String,
    cursor: String,
}

impl Default for ColorQueryCache {
    fn default() -> Self {
        Self::new()
    }
}

impl ColorQueryCache {
    /// Initializes with NyaTerminal's default dark palette (`#D8DADD` fg, `#1C1E22` bg).
    pub fn new() -> Self {
        Self {
            fg: "rgb:d8d8/dada/dddd".into(),
            bg: "rgb:1c1c/1e1e/2222".into(),
            cursor: "rgb:d8d8/dada/dddd".into(),
        }
    }

    pub fn observe_client_input(&mut self, input: &[u8]) {
        if input.len() < 12 || memchr::memchr(0x1b, input).is_none() {
            return;
        }
        let mut i = 0;
        while i + 5 < input.len() {
            if input[i] == 0x1b && input[i + 1] == b']' {
                let start = i + 2;
                let mut end = None;
                let mut next_i = input.len();
                let mut j = start;
                while j < input.len() && j - start <= 128 {
                    if input[j] == 0x07 {
                        end = Some(j);
                        next_i = j + 1;
                        break;
                    }
                    if input[j] == 0x1b && j + 1 < input.len() && input[j + 1] == b'\\' {
                        end = Some(j);
                        next_i = j + 2;
                        break;
                    }
                    j += 1;
                }
                if let Some(end_idx) = end {
                    if let Ok(s) = std::str::from_utf8(&input[start..end_idx])
                        && let Some((code, val)) = s.split_once(';')
                        && val.starts_with("rgb:")
                        && val.len() <= 32
                        && val
                            .bytes()
                            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b':' | b'/'))
                    {
                        match code {
                            "10" => self.fg = val.to_string(),
                            "11" => self.bg = val.to_string(),
                            "12" => self.cursor = val.to_string(),
                            _ => {}
                        }
                    }
                    i = next_i;
                    continue;
                }
            }
            i += 1;
        }
    }

    pub fn format_reply(&self, code: ColorQueryCode, term: OscTerminator) -> Vec<u8> {
        let (num, val) = match code {
            ColorQueryCode::Foreground => ("10", self.fg.as_str()),
            ColorQueryCode::Background => ("11", self.bg.as_str()),
            ColorQueryCode::Cursor => ("12", self.cursor.as_str()),
        };
        let mut out = Vec::with_capacity(val.len() + 8);
        out.extend_from_slice(b"\x1b]");
        out.extend_from_slice(num.as_bytes());
        out.push(b';');
        out.extend_from_slice(val.as_bytes());
        out.extend_from_slice(term.as_bytes());
        out
    }
}

/// Formats a spec-compliant OSC 7501 capability probe reply matching the query's terminator.
pub fn format_osc7501_probe_reply(term: OscTerminator) -> Vec<u8> {
    let mut out = Vec::with_capacity(96);
    out.extend_from_slice(
        b"\x1b]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth",
    );
    out.extend_from_slice(term.as_bytes());
    out
}

/// Strips any client-originated `ESC ] 7501 ; ? ... ST` capability replies from client input.
pub fn strip_client_osc7501_replies(input: &[u8]) -> Cow<'_, [u8]> {
    if input.len() < 9 || !input.windows(7).any(|w| w == b"]7501;?") {
        return Cow::Borrowed(input);
    }
    let mut out = Vec::with_capacity(input.len());
    let mut i = 0;
    while i < input.len() {
        if i + 8 < input.len() && &input[i..i + 8] == b"\x1b]7501;?" {
            let mut j = i + 8;
            let mut skipped = None;
            while j < input.len() && j - i <= 512 {
                if input[j] == 0x07 {
                    skipped = Some(j + 1);
                    break;
                }
                if input[j] == 0x1b && j + 1 < input.len() && input[j + 1] == b'\\' {
                    skipped = Some(j + 2);
                    break;
                }
                j += 1;
            }
            if let Some(next) = skipped {
                i = next;
                continue;
            }
        }
        out.push(input[i]);
        i += 1;
    }
    Cow::Owned(out)
}

/// Scans `data` for Mode 2048 in-band resize notifications (`CSI 48;<rows>;<cols>;...t`),
/// returning `(stripped_bytes, parsed_cols_rows)`. Malformed or out-of-range `CSI 48;...t`
/// sequences are still stripped and recorded as `(0, 0)` so callers never treat them as matching
/// valid terminal dimensions.
pub fn strip_in_band_resize_reports(data: &[u8]) -> (Vec<u8>, Vec<(u16, u16)>) {
    if data.len() < 6 || !data.windows(5).any(|w| w == b"\x1b[48;") {
        return (data.to_vec(), Vec::new());
    }
    let mut stripped = Vec::with_capacity(data.len());
    let mut reports = Vec::new();
    let mut i = 0;
    while i < data.len() {
        if i + 5 < data.len() && &data[i..i + 5] == b"\x1b[48;" {
            let mut j = i + 5;
            let mut end_t = None;
            while j < data.len() && j - i <= 64 {
                let b = data[j];
                if b == b't' {
                    end_t = Some(j);
                    break;
                }
                if b.is_ascii_digit() || b == b';' || b == b':' {
                    j += 1;
                } else {
                    break;
                }
            }
            if let Some(t_idx) = end_t {
                let params = std::str::from_utf8(&data[i + 5..t_idx]).unwrap_or("");
                let mut parts = params.split(';');
                let rows = parts
                    .next()
                    .and_then(|s| s.split(':').next())
                    .and_then(|s| s.parse::<u16>().ok())
                    .unwrap_or(0);
                let cols = parts
                    .next()
                    .and_then(|s| s.split(':').next())
                    .and_then(|s| s.parse::<u16>().ok())
                    .unwrap_or(0);
                if cols > 0 && rows > 0 {
                    reports.push((cols, rows));
                } else {
                    reports.push((0, 0));
                }
                i = t_idx + 1;
                continue;
            }
        }
        stripped.push(data[i]);
        i += 1;
    }
    (stripped, reports)
}

/// Returns `true` if `input` contains at least one genuine user input byte/sequence.
/// Use [`is_genuine_user_input_with_context`] when the window actor knows whether a `CSI 6 n`
/// CPR query is currently pending so modified F3 (`CSI 1;2R` / `1;5R` / `1;3R`) is never swallowed!
pub fn is_genuine_user_input(input: &[u8]) -> bool {
    is_genuine_user_input_with_context(input, true)
}

pub fn is_genuine_user_input_with_context(input: &[u8], expect_cpr: bool) -> bool {
    if input.is_empty() {
        return false;
    }
    let mut pos = 0;
    while pos < input.len() {
        let Some(next) = consume_automatic_terminal_reply(input, pos, expect_cpr) else {
            return true;
        };
        if next <= pos {
            return true;
        }
        pos = next;
    }
    false
}

fn consume_automatic_terminal_reply(input: &[u8], start: usize, expect_cpr: bool) -> Option<usize> {
    if start + 1 >= input.len() || input[start] != 0x1b {
        return None;
    }
    match input[start + 1] {
        b'[' => consume_auto_csi(input, start + 2, expect_cpr),
        b']' => consume_auto_osc(input, start + 2),
        b'P' => consume_auto_dcs(input, start + 2),
        b'_' => consume_auto_apc(input, start + 2),
        _ => None,
    }
}

fn consume_auto_csi(input: &[u8], body_start: usize, expect_cpr: bool) -> Option<usize> {
    let mut i = body_start;
    while i < input.len() && !(0x40..=0x7e).contains(&input[i]) {
        if input[i] < 0x20 || input[i] >= 0x7f {
            return None;
        }
        i += 1;
    }
    if i >= input.len() {
        return None;
    }
    let final_byte = input[i];
    let body = &input[body_start..i];
    let next = i + 1;

    let is_auto = match final_byte {
        b'I' | b'O' => body.is_empty(),
        b'c' => {
            matches!(body.first(), Some(b'?' | b'>' | b'='))
                && body[1..].iter().all(|b| b.is_ascii_digit() || *b == b';')
        }
        b'n' => {
            let params = body.strip_prefix(b"?").unwrap_or(body);
            !params.is_empty() && params.iter().all(|b| b.is_ascii_digit() || *b == b';')
        }
        b'R' => {
            if let Some(params) = body.strip_prefix(b"?") {
                // Extended CPR (`CSI ? row;col R`) is NEVER a user function key.
                params.contains(&b';') && params.iter().all(|b| b.is_ascii_digit() || *b == b';')
            } else if body.contains(&b';') && body.iter().all(|b| b.is_ascii_digit() || *b == b';')
            {
                // Standard `CSI 1;<mod>R` (where mod in 2..=16) is Shift/Alt/Ctrl+F3!
                // Treat it as a CPR reply ONLY when a `CSI 6 n` query is pending.
                let is_modified_f3 = if let Ok(s) = std::str::from_utf8(body)
                    && let Some((r, c)) = s.split_once(';')
                    && r == "1"
                    && let Ok(m) = c.parse::<u32>()
                {
                    (2..=16).contains(&m)
                } else {
                    false
                };
                !is_modified_f3 || expect_cpr
            } else {
                false
            }
        }
        b'y' => {
            if let Some(before_dollar) = body.strip_suffix(b"$") {
                let params = before_dollar.strip_prefix(b"?").unwrap_or(before_dollar);
                !params.is_empty() && params.iter().all(|b| b.is_ascii_digit() || *b == b';')
            } else {
                false
            }
        }
        b'u' => {
            if let Some(params) = body.strip_prefix(b"?") {
                !params.is_empty() && params.iter().all(|b| b.is_ascii_digit() || *b == b';')
            } else {
                false
            }
        }
        b't' => {
            matches!(body, b"1" | b"2" | b"7")
                || ((body.starts_with(b"3;")
                    || body.starts_with(b"4;")
                    || body.starts_with(b"5;")
                    || body.starts_with(b"6;")
                    || body.starts_with(b"8;")
                    || body.starts_with(b"9;")
                    || body.starts_with(b"48;"))
                    && body
                        .iter()
                        .all(|b| b.is_ascii_digit() || *b == b';' || *b == b':'))
        }
        b'S' => {
            if let Some(params) = body.strip_prefix(b"?") {
                !params.is_empty() && params.iter().all(|b| b.is_ascii_digit() || *b == b';')
            } else {
                false
            }
        }
        b'M' | b'm' => {
            if final_byte == b'M' && body.is_empty() {
                if next < input.len() {
                    let cb = input[next];
                    if cb >= 0x20 && ((cb - 0x20) & 0x63) == 0x23 {
                        if let Some(p1) = decode_utf8_mouse_coord(input, next + 1)
                            && let Some(p2) = decode_utf8_mouse_coord(input, p1)
                            && (p2 == input.len() || input[p2] == 0x1b)
                        {
                            return Some(p2);
                        }
                        if next + 2 < input.len()
                            && input[next + 1] >= 0x20
                            && input[next + 2] >= 0x20
                        {
                            return Some(next + 3);
                        }
                    }
                }
                return None;
            }
            if final_byte == b'm'
                && let Some(params) = body.strip_prefix(b">")
                && !params.is_empty()
                && params.iter().all(|b| b.is_ascii_digit() || *b == b';')
            {
                return Some(next);
            }
            if let Some(params) = body.strip_prefix(b"<")
                && let Some(first) = params.split(|&b| b == b';').next()
                && let Ok(s) = std::str::from_utf8(first)
                && let Ok(cb) = s.parse::<u32>()
            {
                (cb & 0x23) == 0x23
            } else {
                false
            }
        }
        _ => false,
    };

    if is_auto { Some(next) } else { None }
}

fn decode_utf8_mouse_coord(input: &[u8], pos: usize) -> Option<usize> {
    let b0 = *input.get(pos)?;
    if (0x20..=0x7f).contains(&b0) {
        Some(pos + 1)
    } else if (0xc2..=0xdf).contains(&b0) {
        let b1 = *input.get(pos + 1)?;
        if (0x80..=0xbf).contains(&b1) {
            Some(pos + 2)
        } else {
            None
        }
    } else {
        None
    }
}

fn find_osc_end(input: &[u8], start: usize) -> Option<(usize, usize)> {
    let mut i = start;
    while i < input.len() {
        if input[i] == 0x07 {
            return Some((i, i + 1));
        }
        if input[i] == 0x1b && i + 1 < input.len() && input[i + 1] == b'\\' {
            return Some((i, i + 2));
        }
        i += 1;
    }
    None
}

fn find_st_end(input: &[u8], start: usize) -> Option<(usize, usize)> {
    let mut i = start;
    while i + 1 < input.len() {
        if input[i] == 0x1b && input[i + 1] == b'\\' {
            return Some((i, i + 2));
        }
        i += 1;
    }
    None
}

fn consume_auto_osc(input: &[u8], body_start: usize) -> Option<usize> {
    let (body_end, next) = find_osc_end(input, body_start)?;
    let body = &input[body_start..body_end];
    let is_auto = body.starts_with(b"4;")
        || body.starts_with(b"10;")
        || body.starts_with(b"11;")
        || body.starts_with(b"12;")
        || body.starts_with(b"17;")
        || body.starts_with(b"19;")
        || body.starts_with(b"21;")
        || body.starts_with(b"52;")
        || body.starts_with(b"104;")
        || body.starts_with(b"5522;")
        || body.starts_with(b"7501;");
    if is_auto { Some(next) } else { None }
}

fn consume_auto_dcs(input: &[u8], body_start: usize) -> Option<usize> {
    let (body_end, next) = find_st_end(input, body_start)?;
    let body = &input[body_start..body_end];
    let is_auto = body.starts_with(b">|")
        || body.starts_with(b"1+r")
        || body.starts_with(b"0+r")
        || body.starts_with(b"1$r")
        || body.starts_with(b"0$r")
        || body.starts_with(b"!|");
    if is_auto { Some(next) } else { None }
}

fn consume_auto_apc(input: &[u8], body_start: usize) -> Option<usize> {
    let (body_end, next) = find_st_end(input, body_start)?;
    let body = &input[body_start..body_end];
    if body.starts_with(b"G") {
        Some(next)
    } else {
        None
    }
}

/// Parses an `OSC 7501` status report body (`key=value:key=value...`).
/// Any invalid `id=` rejects the entire report rather than silently overwriting the root record.
pub fn parse_osc7501(body: &str) -> Option<ProgramStatusReport> {
    let mut state: Option<ProgramStatusState> = None;
    let mut kind: Option<BlockedKind> = None;
    let mut progress: Option<u8> = None;
    let mut id = String::new();
    let mut app: Option<String> = None;
    let mut title: Option<String> = None;
    let mut msg: Option<String> = None;

    for pair in body.split(':').filter(|s| !s.is_empty()) {
        let Some((k, v)) = pair.split_once('=') else {
            continue;
        };
        match k {
            "state" => {
                state = match v {
                    "idle" => Some(ProgramStatusState::Idle),
                    "working" => Some(ProgramStatusState::Working),
                    "blocked" => Some(ProgramStatusState::Blocked),
                    "done" => Some(ProgramStatusState::Done),
                    "error" => Some(ProgramStatusState::Error),
                    "clear" => Some(ProgramStatusState::Clear),
                    _ => return None,
                };
            }
            "kind" => {
                kind = match v {
                    "permission" => Some(BlockedKind::Permission),
                    "question" => Some(BlockedKind::Question),
                    "auth" => Some(BlockedKind::Auth),
                    _ => None,
                };
            }
            "progress" => {
                if let Ok(p) = v.parse::<u8>()
                    && p <= 100
                {
                    progress = Some(p);
                }
            }
            "id" => {
                // Reject the entire report on invalid `id=` so malformed subtask reports never
                // clobber the root (`""`) record!
                id = validate_osc7501_id(v)?;
            }
            "app"
                if !v.is_empty()
                    && v.len() <= 32
                    && v.bytes().all(|b| {
                        b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'+' | b'-')
                    }) =>
            {
                app = Some(v.to_string());
            }
            "title" => {
                if let Some(decoded) = decode_base64_utf8(v) {
                    title = non_empty_trim(&decoded);
                }
            }
            "msg" => {
                if let Some(decoded) = decode_base64_utf8(v) {
                    msg = non_empty_trim(&decoded);
                }
            }
            _ => {}
        }
    }

    let state = state?;
    let kind = if state == ProgramStatusState::Blocked {
        kind
    } else {
        None
    };
    let progress = if matches!(
        state,
        ProgramStatusState::Working | ProgramStatusState::Blocked
    ) {
        progress
    } else {
        None
    };

    Some(ProgramStatusReport {
        id,
        state,
        kind,
        progress,
        app,
        title,
        msg,
    })
}

fn validate_osc7501_id(raw: &str) -> Option<String> {
    if raw.is_empty() || raw.len() > 128 {
        return None;
    }
    let segments: Vec<&str> = raw.split('/').collect();
    if segments.is_empty() || segments.len() > 8 {
        return None;
    }
    for seg in &segments {
        if seg.is_empty()
            || *seg == "."
            || *seg == ".."
            || !seg
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
        {
            return None;
        }
    }
    Some(raw.to_string())
}

/// Parses `OSC 9;4;<state>[;<percent>]` (after `"4;"` has been stripped).
pub fn parse_osc9_progress(rest: &str) -> Option<Option<TerminalProgress>> {
    let mut parts = rest.split(';');
    let state_str = parts.next()?.trim();
    let pct_opt = parts
        .next()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .and_then(|s| s.parse::<u16>().ok())
        .map(|v| v.min(100) as u8);

    match state_str {
        "0" => Some(None),
        "1" => Some(Some(TerminalProgress {
            state: ProgressState::Normal,
            percent: Some(pct_opt.unwrap_or(0)),
        })),
        "2" => Some(Some(TerminalProgress {
            state: ProgressState::Error,
            percent: pct_opt,
        })),
        "3" => Some(Some(TerminalProgress {
            state: ProgressState::Indeterminate,
            percent: None,
        })),
        "4" => Some(Some(TerminalProgress {
            state: ProgressState::Paused,
            percent: pct_opt,
        })),
        _ => None,
    }
}

/// Parses `OSC 133;<marker>[;<args...>]` with exact single-letter marker matching.
pub fn parse_osc133(body: &str) -> Option<ShellMarker> {
    let mut parts = body.split(';');
    let head = parts.next()?.trim();
    match head {
        "A" => Some(ShellMarker::PromptStart),
        "B" => Some(ShellMarker::PromptEnd),
        "C" => Some(ShellMarker::CommandStart),
        "D" => {
            let mut exit_code: Option<i32> = None;
            for arg in parts {
                let trimmed = arg.trim();
                if let Ok(code) = trimmed.parse::<i32>() {
                    exit_code = Some(code);
                    break;
                }
                if let Some(val) = trimmed
                    .strip_prefix("exit=")
                    .or_else(|| trimmed.strip_prefix("err="))
                    && let Ok(code) = val.parse::<i32>()
                {
                    exit_code = Some(code);
                    break;
                }
            }
            Some(ShellMarker::CommandEnd { exit_code })
        }
        _ => None,
    }
}

/// Parses `OSC 8;<params>;<uri>`.
pub fn parse_osc8(body: &str) -> Option<Option<HyperlinkSpec>> {
    let (params, uri) = body.split_once(';')?;
    if uri.is_empty() {
        return Some(None);
    }
    if uri.len() > MAX_HYPERLINK_URI_BYTES || params.len() > MAX_HYPERLINK_PARAMS_BYTES {
        return None;
    }
    if uri.bytes().any(|b| b < 0x20 || b == 0x7f) || params.bytes().any(|b| b < 0x20 || b == 0x7f) {
        return None;
    }
    Some(Some(HyperlinkSpec {
        params: params.to_string(),
        uri: uri.to_string(),
    }))
}

fn unescape_tmux_dcs(raw: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(raw.len());
    let mut i = 0;
    while i < raw.len() {
        if raw[i] == 0x1b && i + 1 < raw.len() && raw[i + 1] == 0x1b {
            out.push(0x1b);
            i += 2;
        } else {
            out.push(raw[i]);
            i += 1;
        }
    }
    out
}

fn decode_base64_bytes(raw: &str) -> Option<Vec<u8>> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Some(Vec::new());
    }
    base64::engine::general_purpose::STANDARD
        .decode(trimmed)
        .or_else(|_| base64::engine::general_purpose::STANDARD_NO_PAD.decode(trimmed))
        .or_else(|_| base64::engine::general_purpose::URL_SAFE.decode(trimmed))
        .or_else(|_| base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(trimmed))
        .ok()
}

fn decode_base64_utf8(raw: &str) -> Option<String> {
    let decoded = decode_base64_bytes(raw)?;
    String::from_utf8(decoded).ok()
}

fn append_bounded_bytes(dst: &mut Vec<u8>, src: &[u8], max_bytes: usize) {
    if dst.len() >= max_bytes || src.is_empty() {
        return;
    }
    let avail = max_bytes - dst.len();
    let take = src.len().min(avail);
    dst.extend_from_slice(&src[..take]);
}

fn non_empty_trim(s: &str) -> Option<String> {
    let trimmed = s.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

pub(crate) fn percent_encode_path(path: &str) -> String {
    let mut out = String::with_capacity(path.len());
    for &b in path.as_bytes() {
        let safe =
            b.is_ascii_alphanumeric() || matches!(b, b'/' | b'-' | b'_' | b'.' | b'~' | b':');
        if safe {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{:02X}", b));
        }
    }
    out
}

fn local_hostname_lower() -> &'static str {
    static HOSTNAME: OnceLock<String> = OnceLock::new();
    HOSTNAME
        .get_or_init(|| {
            #[cfg(unix)]
            {
                let mut buf = [0u8; 256];
                if unsafe { libc::gethostname(buf.as_mut_ptr().cast::<libc::c_char>(), buf.len()) }
                    == 0
                {
                    let len = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
                    if let Ok(s) = std::str::from_utf8(&buf[..len]) {
                        return s.trim().to_ascii_lowercase();
                    }
                }
            }
            std::env::var("HOSTNAME")
                .unwrap_or_default()
                .trim()
                .to_ascii_lowercase()
        })
        .as_str()
}

fn is_local_osc7_host(host: &str) -> bool {
    let h = host.trim().to_ascii_lowercase();
    if h.is_empty() || matches!(h.as_str(), "localhost" | "127.0.0.1" | "::1" | "[::1]") {
        return true;
    }
    let local = local_hostname_lower();
    if local.is_empty() {
        return true;
    }
    if h == local {
        return true;
    }
    // Allow exact short hostname or `<short>.local` mDNS variant ONLY — never accept an
    // unrelated remote FQDN that merely shares the first label (e.g. `dev.prod.internal`).
    let local_short = local.split('.').next().unwrap_or(local);
    if local_short.is_empty() {
        return false;
    }
    if h == local_short {
        return true;
    }
    let local_is_short_or_mdns = !local.contains('.') || local.ends_with(".local");
    local_is_short_or_mdns
        && h.strip_suffix(".local")
            .is_some_and(|prefix| prefix == local_short)
}

fn parse_osc7_cwd(body: &str) -> Option<String> {
    let stripped = body.strip_prefix("file://")?;
    let slash = stripped.find('/')?;
    let host = &stripped[..slash];
    if !is_local_osc7_host(host) {
        return None;
    }
    let raw_path = &stripped[slash..];
    Some(percent_decode(raw_path))
}

fn percent_decode(s: &str) -> String {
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
    String::from_utf8_lossy(&out).to_string()
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_osc7501_full_report_probe_and_rejects_bad_id() {
        let mut s = StreamScanner::new();
        let b64_msg = base64::engine::general_purpose::STANDARD.encode("Apply 3 changes?");
        let b64_title = base64::engine::general_purpose::STANDARD.encode("Terraform Plan");
        let seq = format!(
            "\x1b]7501;?\x1b\\\x1b]7501;state=blocked:kind=permission:progress=65:id=infra/us-east:app=terraform:title={b64_title}:msg={b64_msg}\x1b\\"
        );
        let evs = s.feed(seq.as_bytes());
        assert_eq!(evs.len(), 2);
        assert_eq!(evs[0], OscEvent::ProgramStatusQuery(OscTerminator::St));
        assert_eq!(
            evs[1],
            OscEvent::ProgramStatus(ProgramStatusReport {
                id: "infra/us-east".into(),
                state: ProgramStatusState::Blocked,
                kind: Some(BlockedKind::Permission),
                progress: Some(65),
                app: Some("terraform".into()),
                title: Some("Terraform Plan".into()),
                msg: Some("Apply 3 changes?".into()),
            })
        );
        // Invalid `id=` MUST discard the entire report instead of falling back to root `""`!
        assert!(parse_osc7501("state=clear:id=bad/../../id").is_none());
        assert!(parse_osc7501("state=done:id=").is_none());
        assert!(parse_osc7501("state=bogus:app=claude").is_none());
    }

    #[test]
    fn parses_osc99_split_utf8_base64_chunks() {
        let mut s = StreamScanner::new();
        // Split 3-byte UTF-8 character '中' (E4 B8 AD) across two base64 chunks!
        let c1 = base64::engine::general_purpose::STANDARD.encode([0xE4u8, 0xB8u8]);
        let c2 = base64::engine::general_purpose::STANDARD.encode([0xADu8, b'!']);

        assert!(
            s.feed(format!("\x1b]99;i=u1:d=0:p=body:e=1:u=2;{c1}\x1b\\").as_bytes())
                .is_empty()
        );
        let evs = s.feed(format!("\x1b]99;i=u1:d=1:p=body:e=1;{c2}\x1b\\").as_bytes());
        assert_eq!(
            evs,
            vec![OscEvent::Notification(OscNotification {
                title: None,
                body: Some("中!".into()),
                urgency: 2,
            })]
        );
    }

    #[test]
    fn unterminated_dcs_can_sub_and_compound_decset_behave_per_ecma48() {
        let mut s = StreamScanner::new();
        // Stray non-tmux `ESC P` followed by a real OSC 0 title MUST recover instead of locking!
        let evs = s.feed(b"\x1bPgarbage binary\x1b]0;Recovered Title\x07");
        assert_eq!(evs, vec![OscEvent::Title("Recovered Title".into())]);

        // CAN (0x18) aborts an in-flight OSC cleanly
        let evs2 = s.feed(b"\x1b]0;Aborted\x18\x1b]0;Good\x07");
        assert_eq!(evs2, vec![OscEvent::Title("Good".into())]);

        // Compound DECSET `?1004;2026;1049h` sets all three modes!
        let _ = s.feed(b"\x1b[?1004;2026;1049h\x1b[>5u");
        assert!(s.focus_reporting);
        assert!(s.sync_output_active);
        assert!(s.in_alt_screen);
        assert_eq!(s.kitty_kbd_stack_alt, vec![5]);
        assert!(s.kitty_kbd_stack_primary.is_empty());

        // Exiting alt screen clears alt Kitty stack without harming primary stack!
        let _ = s.feed(b"\x1b[?1049l");
        assert!(!s.in_alt_screen);
        assert!(s.kitty_kbd_stack_alt.is_empty());

        // Consecutive ESC (`\x1b\x1b]0;Hi\x07`) does not eat the real OSC introducer.
        let evs3 = s.feed(b"\x1b\x1b]0;DoubleEsc\x07");
        assert_eq!(evs3, vec![OscEvent::Title("DoubleEsc".into())]);
    }

    #[test]
    fn osc7_rejects_foreign_host_and_osc133_matches_exact_marker() {
        assert_eq!(
            parse_osc7_cwd("file://localhost/tmp/dir").as_deref(),
            Some("/tmp/dir")
        );
        assert_eq!(
            parse_osc7_cwd("file:///tmp/dir").as_deref(),
            Some("/tmp/dir")
        );
        assert!(parse_osc7_cwd("file://definitely-remote-ssh-box.invalid/tmp/dir").is_none());

        assert_eq!(parse_osc133("A"), Some(ShellMarker::PromptStart));
        assert_eq!(
            parse_osc133("D;0"),
            Some(ShellMarker::CommandEnd { exit_code: Some(0) })
        );
        assert!(parse_osc133("Apple").is_none());
        assert!(parse_osc133("Debug;1").is_none());
    }

    #[test]
    fn cpr_context_distinguishes_modified_f3_from_cursor_position_report() {
        // Without a pending `CSI 6 n` query, `CSI 1;2R` (Shift+F3) is genuine user input!
        assert!(is_genuine_user_input_with_context(b"\x1b[1;2R", false));
        assert!(is_genuine_user_input_with_context(b"\x1b[1;5R", false));
        // Real non-row-1 CPR (`CSI 12;34R`) or extended CPR (`CSI ? 1;2R`) is still automatic.
        assert!(!is_genuine_user_input_with_context(b"\x1b[12;34R", false));
        assert!(!is_genuine_user_input_with_context(b"\x1b[?1;2R", false));
        // When a CPR query IS pending, `CSI 1;2R` is treated as automatic reply.
        assert!(!is_genuine_user_input_with_context(b"\x1b[1;2R", true));
    }

    #[test]
    fn parses_osc9_4_progress_tmux_passthrough_and_utf8_0x9c() {
        let mut s = StreamScanner::new();
        let evs = s.feed(b"\x1b]9;4;1;42\x07");
        assert_eq!(
            evs,
            vec![OscEvent::Progress(Some(TerminalProgress {
                state: ProgressState::Normal,
                percent: Some(42),
            }))]
        );
        let evs2 = s.feed(b"\x1bPtmux;\x1b\x1b]7501;state=working:app=codex\x1b\x1b\\\x1b\\");
        assert_eq!(
            evs2,
            vec![OscEvent::ProgramStatus(ProgramStatusReport {
                id: String::new(),
                state: ProgramStatusState::Working,
                kind: None,
                progress: None,
                app: Some("codex".into()),
                title: None,
                msg: None,
            })]
        );
        let evs3 = s.feed("\x1b]0;✳ Working on 中文\x07".as_bytes());
        assert_eq!(evs3, vec![OscEvent::Title("✳ Working on 中文".into())]);
    }

    #[test]
    fn osc7577_direct_accepted_and_tmux_passthrough_ignored() {
        let mut s = StreamScanner::new();
        let evs = s.feed(b"\x1b]7577;pid=42:time=100:clear=1:mac=abcd\x1b\\");
        assert_eq!(
            evs,
            vec![OscEvent::ProgramResume(
                "pid=42:time=100:clear=1:mac=abcd".into()
            )]
        );
        // Inner `tmux;` DCS passthrough MUST NOT emit ProgramResume for the outer window.
        let evs_tmux =
            s.feed(b"\x1bPtmux;\x1b\x1b]7577;pid=42:time=100:clear=1:mac=abcd\x1b\x1b\\\x1b\\");
        assert!(evs_tmux.is_empty());
    }

    #[test]
    fn mode_2048_decstr_and_kitty_kbd_equals_modes() {
        let mut s = StreamScanner::new();
        let _ = s.feed(b"\x1b[?2048h\x1b[?2026h\x1b[?1049h");
        assert!(s.in_band_resize);
        assert!(s.sync_output_active);
        assert!(s.in_alt_screen);

        let mut restored = Vec::new();
        s.emit_restoration_vt(&mut restored);
        assert!(
            restored.windows(8).any(|w| w == b"\x1b[?2048h"),
            "emit_restoration_vt must restore Mode 2048"
        );

        // DECSTR clears sync_output_active ONLY without clearing in_alt_screen!
        let _ = s.feed(b"\x1b[!p");
        assert!(!s.sync_output_active);
        assert!(s.in_alt_screen);
        assert!(s.in_band_resize);

        // Kitty keyboard `CSI = flags;mode u`
        let _ = s.feed(b"\x1b[=0;1u\x1b[=3;3u");
        assert!(s.kitty_kbd_stack_alt.is_empty());
        let _ = s.feed(b"\x1b[=5;1u");
        assert_eq!(s.kitty_kbd_stack_alt, vec![5]);
        let _ = s.feed(b"\x1b[=2;2u");
        assert_eq!(s.kitty_kbd_stack_alt, vec![7]);
        let _ = s.feed(b"\x1b[=1;3u");
        assert_eq!(s.kitty_kbd_stack_alt, vec![6]);
        let _ = s.feed(b"\x1b[=0u");
        assert_eq!(s.kitty_kbd_stack_alt, vec![0]);

        // RIS resets in_band_resize
        let _ = s.feed(b"\x1bc");
        assert!(!s.in_band_resize);
        assert!(!s.in_alt_screen);
    }

    #[test]
    fn legacy_x10_and_utf8_mouse_hover_classification() {
        // Passive X10 hover (`cb = 0x20 + 0x23 = 0x43 = 'C'`)
        assert!(!is_genuine_user_input(b"\x1b[MC!!"));
        // Passive UTF-8 hover with 2-byte coordinates + chained hover
        assert!(!is_genuine_user_input(b"\x1b[MC\xc2\x80\xc2\x81"));
        assert!(!is_genuine_user_input(
            b"\x1b[MC\xc2\x80\xc2\x81\x1b[MC\x25\x26"
        ));
        // Passive raw X10 hover with high bytes (>= 0x80)
        assert!(!is_genuine_user_input(b"\x1b[MC\xc2\x80"));
        // Genuine mouse click (`cb = 0x20`), drag (`cb = 0x40`), wheel (`cb = 0x60`)
        assert!(is_genuine_user_input(b"\x1b[M !!"));
        assert!(is_genuine_user_input(b"\x1b[M@!!"));
        assert!(is_genuine_user_input(b"\x1b[M`!!"));
        // Hover followed by genuine keystroke
        assert!(is_genuine_user_input(b"\x1b[MC!!a"));
    }

    #[test]
    fn strip_in_band_resize_reports_extracts_and_strips() {
        let (stripped, reports) =
            strip_in_band_resize_reports(b"a\x1b[48;30;100;0;0tb\x1b[48;40;120t");
        assert_eq!(stripped, b"ab");
        assert_eq!(reports, vec![(100, 30), (120, 40)]);

        let (stripped_bad, reports_bad) = strip_in_band_resize_reports(b"\x1b[48;30t");
        assert!(stripped_bad.is_empty());
        assert_eq!(reports_bad, vec![(0, 0)]);
    }
}

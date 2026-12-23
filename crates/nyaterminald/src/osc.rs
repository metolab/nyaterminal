//! Pure, self-contained OSC & terminal mode stream parser for `nyaterminald`.
//!
//! Supported protocols:
//! - OSC 0 / 2: Window title
//! - OSC 7: Current working directory (`file://host/path`)
//! - OSC 8: Hyperlinks (`8;params;uri`)
//! - OSC 9: iTerm2/ConEmu notifications & `OSC 9;4` progress bars
//! - OSC 10 / 11 / 12: Foreground / background / cursor color query detection & passive reply cache
//! - OSC 99: Kitty rich desktop notifications (chunked `d=0/1`, `p=title/body`, `e=1` base64, `u=` urgency)
//! - OSC 133: Shell integration (`A`/`B`/`C`/`D;<exit_code>`)
//! - OSC 777: rxvt / Ghostty notifications (`notify;title;body`)
//! - OSC 7501: Program Status Protocol (capability probe `?`, full structured state reports)
//! - `tmux` DCS passthrough (`ESC P tmux; ... ESC \`) unwrapping for nested OSC sequences
//! - CSI modes: focus reporting (`?1004`), Kitty keyboard protocol stack (`>Nu` / `<Nu`), screen clears (`2J`/`3J`/`?1049l`)

use base64::Engine as _;
use nyaterminal_proto::{BlockedKind, ProgressState, TerminalProgress};
use std::borrow::Cow;
use std::collections::HashMap;

const MAX_OSC_BYTES: usize = 16 * 1024;
const MAX_DCS_BYTES: usize = 16 * 1024;
const MAX_CSI_BYTES: usize = 128;
const MAX_KITTY_PENDING: usize = 16;
const MAX_KITTY_FIELD_BYTES: usize = 8 * 1024;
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
    ColorQuery {
        code: ColorQueryCode,
        terminator: OscTerminator,
    },
    /// `Some(spec)` opens a hyperlink; `None` closes the active hyperlink.
    Hyperlink(Option<HyperlinkSpec>),
    /// Indicates screen/scrollback clear or alt-screen exit for hyperlink pruning.
    ScreenCleared {
        primary_visible: bool,
        scrollback: bool,
        alt_screen: bool,
    },
}

#[derive(Debug, Clone, Default)]
struct PendingKittyNotification {
    title: String,
    body: String,
    urgency: u8,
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
}

/// Streaming OSC/DCS/CSI scanner that tracks restorable terminal state and emits typed [`OscEvent`]s.
pub struct StreamScanner {
    state: ScanState,
    buf: Vec<u8>,
    overflow: bool,
    kitty_pending: HashMap<String, PendingKittyNotification>,
    pub title: String,
    pub cwd: Option<String>,
    pub progress: Option<TerminalProgress>,
    pub focus_reporting: bool,
    pub kitty_kbd_stack: Vec<u32>,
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
            kitty_kbd_stack: Vec::new(),
        }
    }

    pub fn feed(&mut self, bytes: &[u8]) -> Vec<OscEvent> {
        let mut events = Vec::new();
        self.feed_into(bytes, true, &mut events);
        events
    }

    fn feed_into(&mut self, bytes: &[u8], allow_dcs_unwrap: bool, events: &mut Vec<OscEvent>) {
        for &b in bytes {
            match self.state {
                ScanState::Normal => {
                    if b == 0x1b {
                        self.state = ScanState::Esc;
                    }
                }
                ScanState::Esc => match b {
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
                    b'c' => {
                        // RIS hard reset clears extended modes, progress, pending OSC 99, hyperlinks.
                        self.focus_reporting = false;
                        self.kitty_kbd_stack.clear();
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
                },
                ScanState::Osc => {
                    if b == 0x07 {
                        if !self.overflow {
                            let raw = std::mem::take(&mut self.buf);
                            self.handle_osc(&raw, OscTerminator::Bel, events);
                            self.buf = raw;
                        }
                        self.buf.clear();
                        self.overflow = false;
                        self.state = ScanState::Normal;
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
                            self.handle_osc(&raw, OscTerminator::St, events);
                            self.buf = raw;
                        }
                        self.buf.clear();
                        self.overflow = false;
                        self.state = ScanState::Normal;
                    } else {
                        self.buf.clear();
                        self.overflow = false;
                        self.state = if b == b']' {
                            ScanState::Osc
                        } else if b == b'[' {
                            ScanState::Csi
                        } else if b == b'P' {
                            ScanState::Dcs
                        } else {
                            ScanState::Normal
                        };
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
                        if allow_dcs_unwrap && !self.overflow {
                            if let Some(rest) = self.buf.strip_prefix(b"tmux;") {
                                let unescaped = unescape_tmux_dcs(rest);
                                let saved_buf = std::mem::take(&mut self.buf);
                                self.state = ScanState::Normal;
                                self.overflow = false;
                                self.feed_into(&unescaped, false, events);
                                self.buf = saved_buf;
                            }
                        }
                        self.buf.clear();
                        self.overflow = false;
                        self.state = ScanState::Normal;
                    } else {
                        // Inside DCS, an ESC followed by non-`\` may be a doubled ESC from tmux passthrough.
                        if !self.overflow && self.buf.len() + 2 <= MAX_DCS_BYTES {
                            self.buf.push(0x1b);
                            self.buf.push(b);
                        } else {
                            self.overflow = true;
                        }
                        self.state = ScanState::Dcs;
                    }
                }
                ScanState::Csi => {
                    if (0x40..=0x7e).contains(&b) {
                        if !self.overflow && self.buf.len() < MAX_CSI_BYTES {
                            self.buf.push(b);
                            self.handle_csi(events);
                        }
                        self.buf.clear();
                        self.overflow = false;
                        self.state = ScanState::Normal;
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

    fn handle_osc(&mut self, raw: &[u8], terminator: OscTerminator, events: &mut Vec<OscEvent>) {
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
            "10" => {
                if body == "?" {
                    events.push(OscEvent::ColorQuery {
                        code: ColorQueryCode::Foreground,
                        terminator,
                    });
                }
            }
            "11" => {
                if body == "?" {
                    events.push(OscEvent::ColorQuery {
                        code: ColorQueryCode::Background,
                        terminator,
                    });
                }
            }
            "12" => {
                if body == "?" {
                    events.push(OscEvent::ColorQuery {
                        code: ColorQueryCode::Cursor,
                        terminator,
                    });
                }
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
                        Some((t, b)) => (
                            non_empty_trim(t),
                            non_empty_trim(b),
                        ),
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

        let decoded = if base64_encoded {
            decode_base64_utf8(raw_payload)?
        } else {
            raw_payload.to_string()
        };

        if !self.kitty_pending.contains_key(&id) && self.kitty_pending.len() >= MAX_KITTY_PENDING {
            // Drop oldest arbitrary entry to stay bounded.
            if let Some(first_key) = self.kitty_pending.keys().next().cloned() {
                self.kitty_pending.remove(&first_key);
            }
        }

        let entry = self
            .kitty_pending
            .entry(id.clone())
            .or_insert_with(|| PendingKittyNotification {
                title: String::new(),
                body: String::new(),
                urgency: 1,
            });
        if let Some(u) = urgency {
            entry.urgency = u;
        }
        match payload_type {
            "body" => append_bounded(&mut entry.body, &decoded, MAX_KITTY_FIELD_BYTES),
            "title" => append_bounded(&mut entry.title, &decoded, MAX_KITTY_FIELD_BYTES),
            _ => {}
        }

        if !done {
            return None;
        }

        let completed = self.kitty_pending.remove(&id)?;
        let title = non_empty_trim(&completed.title);
        let body = non_empty_trim(&completed.body);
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
        if seq == "?1004h" {
            self.focus_reporting = true;
        } else if seq == "?1004l" {
            self.focus_reporting = false;
        } else if let Some(rest) = seq.strip_prefix('>').and_then(|s| s.strip_suffix('u')) {
            let flags: u32 = rest.parse().unwrap_or(0);
            if self.kitty_kbd_stack.len() < 16 {
                self.kitty_kbd_stack.push(flags);
            }
        } else if let Some(rest) = seq.strip_prefix('<').and_then(|s| s.strip_suffix('u')) {
            let count: usize = rest.parse().unwrap_or(1).max(1);
            let pop_n = count.min(self.kitty_kbd_stack.len());
            let new_len = self.kitty_kbd_stack.len() - pop_n;
            self.kitty_kbd_stack.truncate(new_len);
        } else if seq == "2J" {
            events.push(OscEvent::ScreenCleared {
                primary_visible: true,
                scrollback: false,
                alt_screen: true,
            });
        } else if seq == "3J" {
            events.push(OscEvent::ScreenCleared {
                primary_visible: false,
                scrollback: true,
                alt_screen: false,
            });
        } else if matches!(seq, "?1049l" | "?1047l" | "?47l" | "?1049h" | "?1047h") {
            events.push(OscEvent::ScreenCleared {
                primary_visible: false,
                scrollback: false,
                alt_screen: true,
            });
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
        for &flags in &self.kitty_kbd_stack {
            out.extend_from_slice(format!("\x1b[>{flags}u").as_bytes());
        }
    }
}

/// Passive cache of client terminal foreground/background/cursor colors (`OSC 10/11/12`)
/// used to answer theme queries immediately when no interactive client is attached.
#[derive(Debug, Clone)]
pub struct ColorQueryCache {
    /// Stored as raw XParseColor value e.g. `"rgb:d8d8/dada/dddd"`.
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

    /// Passively sniffs `ESC ] 10|11|12 ; rgb:... (BEL | ESC \)` replies sent by an attached
    /// client terminal on the input path so detached fallbacks match the user's real theme.
    pub fn observe_client_input(&mut self, input: &[u8]) {
        // Ultra-fast rejection for normal typing.
        if input.len() < 12 || !input.contains(&0x1b) {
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
                    if let Ok(s) = std::str::from_utf8(&input[start..end_idx]) {
                        if let Some((code, val)) = s.split_once(';') {
                            if val.starts_with("rgb:")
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

/// Strips any client-originated `ESC ] 7501 ; ? ... ST` capability replies from client input
/// so that because `nyaterminald` answers `OSC 7501;?` authoritatively, an outer terminal or
/// future `libghostty` version never injects a duplicate reply into the PTY.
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

/// Returns `true` if `input` contains at least one genuine user input byte/sequence, and `false`
/// if `input` is empty or consists exclusively of automatic terminal-emulator responses / passive
/// reports (focus in/out, DA1/DA2/DA3, DSR/CPR, DECRQM, Kitty keyboard query replies, XTWINOPS /
/// Mode-2048 resize reports, OSC color/clipboard/7501 replies, DCS XTVERSION/XTGETTCAP/DECRQSS,
/// Kitty graphics APC replies, or no-button mouse-hover motion).
///
/// This prevents passive attached devices from stealing Last-Input-Wins ownership or polluting PTY
/// stdin with duplicate query responses when multiple clients view the same window.
pub fn is_genuine_user_input(input: &[u8]) -> bool {
    if input.is_empty() {
        return false;
    }
    let mut pos = 0;
    while pos < input.len() {
        let Some(next) = consume_automatic_terminal_reply(input, pos) else {
            return true;
        };
        if next <= pos {
            return true;
        }
        pos = next;
    }
    false
}

fn consume_automatic_terminal_reply(input: &[u8], start: usize) -> Option<usize> {
    if start + 1 >= input.len() || input[start] != 0x1b {
        return None;
    }
    match input[start + 1] {
        b'[' => consume_auto_csi(input, start + 2),
        b']' => consume_auto_osc(input, start + 2),
        b'P' => consume_auto_dcs(input, start + 2),
        b'_' => consume_auto_apc(input, start + 2),
        _ => None,
    }
}

fn consume_auto_csi(input: &[u8], body_start: usize) -> Option<usize> {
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
        // Focus In (CSI I) / Focus Out (CSI O)
        b'I' | b'O' => body.is_empty(),
        // DA1 (CSI ? ... c), DA2 (CSI > ... c), DA3 (CSI = ... c)
        b'c' => matches!(body.first(), Some(b'?' | b'>' | b'='))
            && body[1..].iter().all(|b| b.is_ascii_digit() || *b == b';'),
        // DSR / Color-scheme DSR (CSI ... n / CSI ? ... n)
        b'n' => {
            let params = body.strip_prefix(b"?").unwrap_or(body);
            !params.is_empty() && params.iter().all(|b| b.is_ascii_digit() || *b == b';')
        }
        // CPR / Extended CPR (CSI row;col R / CSI ? row;col R)
        b'R' => {
            let params = body.strip_prefix(b"?").unwrap_or(body);
            params.contains(&b';') && params.iter().all(|b| b.is_ascii_digit() || *b == b';')
        }
        // DECRQM reply (CSI ... $ y / CSI ? ... $ y)
        b'y' => {
            if let Some(before_dollar) = body.strip_suffix(b"$") {
                let params = before_dollar.strip_prefix(b"?").unwrap_or(before_dollar);
                !params.is_empty() && params.iter().all(|b| b.is_ascii_digit() || *b == b';')
            } else {
                false
            }
        }
        // Kitty keyboard protocol query reply (CSI ? flags u — user keys never have '?')
        b'u' => {
            if let Some(params) = body.strip_prefix(b"?") {
                !params.is_empty() && params.iter().all(|b| b.is_ascii_digit() || *b == b';')
            } else {
                false
            }
        }
        // XTWINOPS / Mode 2048 in-band resize notifications & window/screen geometry reports
        b't' => {
            matches!(body, b"1" | b"2" | b"7")
                || ((body.starts_with(b"3;")
                    || body.starts_with(b"4;")
                    || body.starts_with(b"5;")
                    || body.starts_with(b"6;")
                    || body.starts_with(b"8;")
                    || body.starts_with(b"9;")
                    || body.starts_with(b"48;"))
                    && body.iter().all(|b| b.is_ascii_digit() || *b == b';' || *b == b':'))
        }
        // XTSMGRAPHICS query reply (CSI ? Pi ; Ps [; Pv...] S — F4 key never starts with '?')
        b'S' => {
            if let Some(params) = body.strip_prefix(b"?") {
                !params.is_empty() && params.iter().all(|b| b.is_ascii_digit() || *b == b';')
            } else {
                false
            }
        }
        // SGR mouse passive hover motion without any button held (cb has motion bit 32 + button 3),
        // and XTQMODKEYS (`modifyOtherKeys` query reply: CSI > 4 ; n m).
        b'M' | b'm' => {
            if final_byte == b'm' {
                if let Some(params) = body.strip_prefix(b">") {
                    if !params.is_empty()
                        && params.iter().all(|b| b.is_ascii_digit() || *b == b';')
                    {
                        return Some(next);
                    }
                }
            }
            if let Some(params) = body.strip_prefix(b"<") {
                if let Some(first) = params.split(|&b| b == b';').next() {
                    if let Ok(s) = std::str::from_utf8(first) {
                        if let Ok(cb) = s.parse::<u32>() {
                            (cb & 0x23) == 0x23
                        } else {
                            false
                        }
                    } else {
                        false
                    }
                } else {
                    false
                }
            } else {
                false
            }
        }
        _ => false,
    };

    if is_auto {
        Some(next)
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
    if is_auto {
        Some(next)
    } else {
        None
    }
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
    if is_auto {
        Some(next)
    } else {
        None
    }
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
                    // Spec: unknown state discards the entire report.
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
                if let Ok(p) = v.parse::<u8>() {
                    if p <= 100 {
                        progress = Some(p);
                    }
                }
            }
            "id" => {
                if let Some(valid_id) = validate_osc7501_id(v) {
                    id = valid_id;
                }
            }
            "app" => {
                if !v.is_empty()
                    && v.len() <= 32
                    && v.bytes()
                        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'+' | b'-'))
                {
                    app = Some(v.to_string());
                }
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
    // Spec: `kind` only applies to `blocked`; `progress` only applies to `working` / `blocked`.
    let kind = if state == ProgramStatusState::Blocked {
        kind
    } else {
        None
    };
    let progress = if matches!(state, ProgramStatusState::Working | ProgramStatusState::Blocked) {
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
/// Returns `Some(None)` to clear progress, `Some(Some(p))` to set progress, or `None` if malformed.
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

/// Parses `OSC 133;<marker>[;<args...>]`.
pub fn parse_osc133(body: &str) -> Option<ShellMarker> {
    let mut parts = body.split(';');
    let head = parts.next()?;
    match head.chars().next()? {
        'A' => Some(ShellMarker::PromptStart),
        'B' => Some(ShellMarker::PromptEnd),
        'C' => Some(ShellMarker::CommandStart),
        'D' => {
            let mut exit_code: Option<i32> = None;
            for arg in parts {
                let trimmed = arg.trim();
                if let Ok(code) = trimmed.parse::<i32>() {
                    exit_code = Some(code);
                    break;
                }
                if let Some(val) = trimmed.strip_prefix("exit=").or_else(|| trimmed.strip_prefix("err=")) {
                    if let Ok(code) = val.parse::<i32>() {
                        exit_code = Some(code);
                        break;
                    }
                }
            }
            Some(ShellMarker::CommandEnd { exit_code })
        }
        _ => None,
    }
}

/// Parses `OSC 8;<params>;<uri>`.
/// Returns `Some(None)` for closing sequence (`8;;`), `Some(Some(spec))` for open, `None` if malformed.
pub fn parse_osc8(body: &str) -> Option<Option<HyperlinkSpec>> {
    let (params, uri) = body.split_once(';')?;
    if uri.is_empty() {
        return Some(None);
    }
    if uri.len() > MAX_HYPERLINK_URI_BYTES || params.len() > MAX_HYPERLINK_PARAMS_BYTES {
        return None;
    }
    // Reject ASCII control chars in URI/params so snapshot re-emission can never inject escape sequences.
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

fn decode_base64_utf8(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Some(String::new());
    }
    let decoded = base64::engine::general_purpose::STANDARD
        .decode(trimmed)
        .or_else(|_| base64::engine::general_purpose::STANDARD_NO_PAD.decode(trimmed))
        .or_else(|_| base64::engine::general_purpose::URL_SAFE.decode(trimmed))
        .or_else(|_| base64::engine::general_purpose::URL_SAFE_NO_PAD.decode(trimmed))
        .ok()?;
    String::from_utf8(decoded).ok()
}

fn append_bounded(dst: &mut String, src: &str, max_bytes: usize) {
    if dst.len() >= max_bytes || src.is_empty() {
        return;
    }
    let avail = max_bytes - dst.len();
    if src.len() <= avail {
        dst.push_str(src);
    } else {
        let mut end = avail;
        while end > 0 && !src.is_char_boundary(end) {
            end -= 1;
        }
        dst.push_str(&src[..end]);
    }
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

fn parse_osc7_cwd(body: &str) -> Option<String> {
    let stripped = body.strip_prefix("file://")?;
    let slash = stripped.find('/')?;
    let raw_path = &stripped[slash..];
    Some(percent_decode(raw_path))
}

fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                out.push((hi << 4) | lo);
                i += 3;
                continue;
            }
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
    fn parses_osc7501_full_report_and_probe() {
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
    }

    #[test]
    fn osc7501_discards_unknown_state_and_enforces_field_rules() {
        assert!(parse_osc7501("state=bogus:app=claude").is_none());
        let done = parse_osc7501("state=done:kind=permission:progress=50:app=claude").unwrap();
        // Spec: kind only applies to blocked, progress only applies to working/blocked.
        assert_eq!(done.kind, None);
        assert_eq!(done.progress, None);
    }

    #[test]
    fn parses_osc99_chunked_base64_notification() {
        let mut s = StreamScanner::new();
        let t_b64 = base64::engine::general_purpose::STANDARD.encode("Claude Code");
        let b1 = base64::engine::general_purpose::STANDARD.encode("Permission ");
        let b2 = base64::engine::general_purpose::STANDARD.encode("required");

        assert!(s
            .feed(format!("\x1b]99;i=n1:d=0:p=title:e=1:u=2;{t_b64}\x1b\\").as_bytes())
            .is_empty());
        assert!(s
            .feed(format!("\x1b]99;i=n1:d=0:p=body:e=1;{b1}\x1b\\").as_bytes())
            .is_empty());
        let evs = s.feed(format!("\x1b]99;i=n1:d=1:p=body:e=1;{b2}\x1b\\").as_bytes());
        assert_eq!(
            evs,
            vec![OscEvent::Notification(OscNotification {
                title: Some("Claude Code".into()),
                body: Some("Permission required".into()),
                urgency: 2,
            })]
        );
    }

    #[test]
    fn parses_osc9_4_progress_and_restores_in_vt() {
        let mut s = StreamScanner::new();
        let evs = s.feed(b"\x1b]9;4;1;42\x07");
        assert_eq!(
            evs,
            vec![OscEvent::Progress(Some(TerminalProgress {
                state: ProgressState::Normal,
                percent: Some(42),
            }))]
        );
        let mut vt = Vec::new();
        s.emit_restoration_vt(&mut vt);
        assert!(String::from_utf8_lossy(&vt).contains("\x1b]9;4;1;42\x1b\\"));

        let evs2 = s.feed(b"\x1b]9;4;0\x07");
        assert_eq!(evs2, vec![OscEvent::Progress(None)]);
        assert_eq!(s.progress, None);
    }

    #[test]
    fn parses_osc133_exit_code_and_tmux_passthrough() {
        let mut s = StreamScanner::new();
        let evs = s.feed(b"\x1b]133;D;127\x07");
        assert_eq!(
            evs,
            vec![OscEvent::ShellIntegration(ShellMarker::CommandEnd {
                exit_code: Some(127)
            })]
        );

        // Nested tmux DCS passthrough with doubled ESC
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
    }

    #[test]
    fn color_query_cache_sniffs_client_replies_and_answers_detached() {
        let mut cache = ColorQueryCache::new();
        assert_eq!(
            cache.format_reply(ColorQueryCode::Background, OscTerminator::Bel),
            b"\x1b]11;rgb:1c1c/1e1e/2222\x07"
        );
        cache.observe_client_input(b"\x1b]11;rgb:fbfb/fbfb/fafa\x1b\\");
        assert_eq!(
            cache.format_reply(ColorQueryCode::Background, OscTerminator::St),
            b"\x1b]11;rgb:fbfb/fbfb/fafa\x1b\\"
        );
    }

    #[test]
    fn utf8_characters_with_0x9c_byte_never_truncate_osc_title() {
        // '✳' is E2 9C B3 in UTF-8; must remain completely intact inside OSC 0!
        let mut s = StreamScanner::new();
        let evs = s.feed("\x1b]0;✳ Working on 中文\x07".as_bytes());
        assert_eq!(evs, vec![OscEvent::Title("✳ Working on 中文".into())]);
    }

    #[test]
    fn strips_duplicate_client_osc7501_probe_replies() {
        let raw = b"hello\x1b]7501;?:states=idle,working\x1b\\world";
        assert_eq!(strip_client_osc7501_replies(raw).as_ref(), b"helloworld");
        let normal = b"just typing";
        assert!(matches!(strip_client_osc7501_replies(normal), Cow::Borrowed(_)));
    }

    #[test]
    fn classifies_automatic_terminal_replies_vs_genuine_user_input() {
        // Automatic terminal responses & passive reports must NOT count as user input
        assert!(!is_genuine_user_input(b""));
        assert!(!is_genuine_user_input(b"\x1b[I"));
        assert!(!is_genuine_user_input(b"\x1b[O"));
        assert!(!is_genuine_user_input(b"\x1b[?62;22c"));
        assert!(!is_genuine_user_input(b"\x1b[>1;10;0c"));
        assert!(!is_genuine_user_input(b"\x1b[=0c"));
        assert!(!is_genuine_user_input(b"\x1b[0n"));
        assert!(!is_genuine_user_input(b"\x1b[?997;1n"));
        assert!(!is_genuine_user_input(b"\x1b[12;34R"));
        assert!(!is_genuine_user_input(b"\x1b[?12;34R"));
        assert!(!is_genuine_user_input(b"\x1b[?2026;2$y"));
        assert!(!is_genuine_user_input(b"\x1b[?0u"));
        assert!(!is_genuine_user_input(b"\x1b[8;24;80t"));
        assert!(!is_genuine_user_input(b"\x1b[48;24;80;1600;960t"));
        assert!(!is_genuine_user_input(b"\x1b[1t"));
        assert!(!is_genuine_user_input(b"\x1b[2t"));
        assert!(!is_genuine_user_input(b"\x1b[3;100;200t"));
        assert!(!is_genuine_user_input(b"\x1b[5;1080;1920t"));
        assert!(!is_genuine_user_input(b"\x1b[7t"));
        assert!(!is_genuine_user_input(b"\x1b[9;50;160t"));
        assert!(!is_genuine_user_input(b"\x1b[>4;2m"));
        assert!(!is_genuine_user_input(b"\x1b[>4;0m"));
        assert!(!is_genuine_user_input(b"\x1b[?1;0;256S"));
        assert!(!is_genuine_user_input(b"\x1b[?2;0;1000;1000S"));
        assert!(!is_genuine_user_input(b"\x1b]11;rgb:1c1c/1e1e/2222\x1b\\"));
        assert!(!is_genuine_user_input(b"\x1b]10;rgb:d8d8/dada/dddd\x07"));
        assert!(!is_genuine_user_input(b"\x1b]21;background=rgb:1c1c/1e1e/2222\x1b\\"));
        assert!(!is_genuine_user_input(b"\x1b]5522;type=read:status=OK\x1b\\"));
        assert!(!is_genuine_user_input(b"\x1b]7501;?:states=idle\x1b\\"));
        assert!(!is_genuine_user_input(b"\x1bP>|ghostty 1.0\x1b\\"));
        assert!(!is_genuine_user_input(b"\x1bP1+r544e=787465726d\x1b\\"));
        assert!(!is_genuine_user_input(b"\x1b_Gi=1;OK\x1b\\"));
        // Passive SGR mouse hover (cb=35, no button held)
        assert!(!is_genuine_user_input(b"\x1b[<35;10;20M"));
        // Multiple automatic replies concatenated
        assert!(!is_genuine_user_input(
            b"\x1b[?62;22c\x1b[1;1R\x1b[>4;2m\x1b[?1;0;256S\x1b]11;rgb:1c1c/1e1e/2222\x1b\\\x1b[I"
        ));

        // Genuine user input MUST count as user input
        assert!(is_genuine_user_input(b"a"));
        assert!(is_genuine_user_input(b"\r"));
        assert!(is_genuine_user_input(b"\x03"));
        assert!(is_genuine_user_input(b"\x1b")); // bare Escape key
        assert!(is_genuine_user_input(b"\x1b[A")); // Up arrow
        assert!(is_genuine_user_input(b"\x1b[1;5C")); // Ctrl+Right
        assert!(is_genuine_user_input(b"\x1b[S")); // F4 / CSI S (no '?')
        assert!(is_genuine_user_input(b"\x1b[1;2S")); // Shift+F4
        assert!(is_genuine_user_input(b"\x1b[Z")); // Shift+Tab
        assert!(is_genuine_user_input(b"\x1b[97u")); // Kitty key 'a'
        assert!(is_genuine_user_input(b"\x1b[13;2u")); // Kitty Shift+Enter
        assert!(is_genuine_user_input(b"\x1b[200~hello\x1b[201~")); // Bracketed paste
        assert!(is_genuine_user_input(b"\x1b[<0;10;20M")); // SGR mouse left click
        assert!(is_genuine_user_input(b"\x1b[<64;10;20M")); // SGR mouse scroll up
        assert!(is_genuine_user_input("你好".as_bytes()));
        // Mixed automatic reply + real user keystroke -> genuine user input!
        assert!(is_genuine_user_input(b"\x1b[I\r"));
    }
}

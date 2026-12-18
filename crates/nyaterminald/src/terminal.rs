use std::collections::VecDeque;
use std::num::NonZeroU16;

fn nz(v: u16) -> NonZeroU16 {
    NonZeroU16::new(v.max(1)).unwrap()
}

pub const DEFAULT_RING_CAPACITY: usize = 4 * 1024 * 1024; // 4 MiB raw byte ring buffer
pub const SERVER_SCROLLBACK_LINES: usize = 10_000;
pub const SNAPSHOT_SCROLLBACK_MAX_LINES: usize = 1_500;

/// Bounded raw byte ring buffer indexed by strictly monotonic 64-bit stream byte offsets.
pub struct RawRingBuffer {
    cap: usize,
    total_len: usize,
    start_seq: u64,
    end_seq: u64,
    chunks: VecDeque<Vec<u8>>,
}

impl RawRingBuffer {
    pub fn new(cap: usize) -> Self {
        Self {
            cap: cap.max(64 * 1024),
            total_len: 0,
            start_seq: 0,
            end_seq: 0,
            chunks: VecDeque::new(),
        }
    }

    pub fn from_restored(cap: usize, start_seq: u64, bytes: Vec<u8>) -> Self {
        let len = bytes.len();
        let mut chunks = VecDeque::new();
        if !bytes.is_empty() {
            chunks.push_back(bytes);
        }
        Self {
            cap: cap.max(64 * 1024),
            total_len: len,
            start_seq,
            end_seq: start_seq + len as u64,
            chunks,
        }
    }

    pub fn start_seq(&self) -> u64 {
        self.start_seq
    }

    pub fn end_seq(&self) -> u64 {
        self.end_seq
    }

    /// Appends raw bytes, returning `(seq_start, seq_end)`.
    pub fn push(&mut self, bytes: &[u8]) -> (u64, u64) {
        let seq_start = self.end_seq;
        if bytes.is_empty() {
            return (seq_start, seq_start);
        }
        let seq_end = seq_start + bytes.len() as u64;
        self.end_seq = seq_end;
        self.total_len += bytes.len();
        self.chunks.push_back(bytes.to_vec());

        while self.total_len > self.cap && self.chunks.len() > 1 {
            if let Some(dropped) = self.chunks.pop_front() {
                self.total_len -= dropped.len();
                self.start_seq += dropped.len() as u64;
            }
        }
        // If single chunk itself exceeds cap, retain tail to honor bound.
        if self.total_len > self.cap {
            if let Some(front) = self.chunks.front_mut() {
                let drop_n = front.len() - self.cap;
                front.drain(..drop_n);
                self.total_len = front.len();
                self.start_seq += drop_n as u64;
            }
        }
        (seq_start, seq_end)
    }

    /// Returns exact bytes in `[from_seq, end_seq)` if `from_seq` is still inside the ring window.
    /// Returns `None` when the consumer fell behind and requires an Atomic Resync snapshot.
    pub fn read_from(&self, from_seq: u64) -> Option<Vec<u8>> {
        if from_seq < self.start_seq || from_seq > self.end_seq {
            return None;
        }
        if from_seq == self.end_seq {
            return Some(Vec::new());
        }
        let mut out = Vec::with_capacity((self.end_seq - from_seq) as usize);
        let mut cursor = self.start_seq;
        for chunk in &self.chunks {
            let chunk_end = cursor + chunk.len() as u64;
            if chunk_end > from_seq {
                let offset = from_seq.saturating_sub(cursor) as usize;
                out.extend_from_slice(&chunk[offset..]);
            }
            cursor = chunk_end;
        }
        Some(out)
    }
}

/// Signals extracted from raw VT stream that `vt100::Parser` does not expose directly.
#[derive(Debug, Clone)]
pub enum ScannedSignal {
    Title(String),
    Cwd(String),
    OscNotification(String),
    Osc133(char),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ScanState {
    Normal,
    Esc,
    Osc,
    OscEsc,
    Csi,
}

/// Lightweight streaming OSC/CSI scanner tracking modern terminal state (CWD, OSC 9/99/777,
/// OSC 133 shell markers, focus reporting ?1004, Kitty keyboard protocol stack).
pub struct ModeScanner {
    state: ScanState,
    buf: Vec<u8>,
    pub title: String,
    pub cwd: Option<String>,
    pub focus_reporting: bool,
    pub kitty_kbd_stack: Vec<u32>,
}

impl ModeScanner {
    pub fn new() -> Self {
        Self {
            state: ScanState::Normal,
            buf: Vec::with_capacity(256),
            title: String::new(),
            cwd: None,
            focus_reporting: false,
            kitty_kbd_stack: Vec::new(),
        }
    }

    pub fn feed(&mut self, bytes: &[u8]) -> Vec<ScannedSignal> {
        let mut signals = Vec::new();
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
                        self.state = ScanState::Osc;
                    }
                    b'[' => {
                        self.buf.clear();
                        self.state = ScanState::Csi;
                    }
                    b'c' => {
                        // RIS hard reset clears extended modes
                        self.focus_reporting = false;
                        self.kitty_kbd_stack.clear();
                        self.state = ScanState::Normal;
                    }
                    _ => self.state = ScanState::Normal,
                },
                ScanState::Osc => {
                    if b == 0x07 {
                        self.handle_osc(&mut signals);
                        self.state = ScanState::Normal;
                    } else if b == 0x1b {
                        self.state = ScanState::OscEsc;
                    } else if self.buf.len() < 4096 {
                        self.buf.push(b);
                    }
                }
                ScanState::OscEsc => {
                    if b == b'\\' {
                        self.handle_osc(&mut signals);
                        self.state = ScanState::Normal;
                    } else {
                        self.state = ScanState::Normal;
                    }
                }
                ScanState::Csi => {
                    if (0x40..=0x7e).contains(&b) {
                        self.buf.push(b);
                        self.handle_csi();
                        self.state = ScanState::Normal;
                    } else if self.buf.len() < 128 {
                        self.buf.push(b);
                    } else {
                        self.state = ScanState::Normal;
                    }
                }
            }
        }
        signals
    }

    fn handle_osc(&mut self, signals: &mut Vec<ScannedSignal>) {
        let Ok(text) = std::str::from_utf8(&self.buf) else {
            return;
        };
        let Some((code, body)) = text.split_once(';') else {
            return;
        };
        match code {
            "0" | "2" => {
                self.title = body.to_string();
                signals.push(ScannedSignal::Title(self.title.clone()));
            }
            "7" => {
                if let Some(path) = parse_osc7_cwd(body) {
                    self.cwd = Some(path.clone());
                    signals.push(ScannedSignal::Cwd(path));
                }
            }
            "9" => {
                // iTerm2 / ConEmu notification (ignore progress codes starting with "4;")
                if !body.starts_with("4;") && !body.trim().is_empty() {
                    signals.push(ScannedSignal::OscNotification(body.trim().to_string()));
                }
            }
            "99" => {
                // Kitty notification OSC 99;...;payload
                if let Some((_, payload)) = body.split_once(';') {
                    if !payload.trim().is_empty() {
                        signals.push(ScannedSignal::OscNotification(payload.trim().to_string()));
                    }
                }
            }
            "777" => {
                // rxvt / Ghostty notify: 777;notify;title;body
                if let Some(rest) = body.strip_prefix("notify;") {
                    signals.push(ScannedSignal::OscNotification(rest.replace(';', ": ")));
                }
            }
            "133" => {
                if let Some(ch) = body.chars().next() {
                    signals.push(ScannedSignal::Osc133(ch));
                }
            }
            _ => {}
        }
    }

    fn handle_csi(&mut self) {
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
        }
    }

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
        if self.focus_reporting {
            out.extend_from_slice(b"\x1b[?1004h");
        }
        for &flags in &self.kitty_kbd_stack {
            out.extend_from_slice(format!("\x1b[>{flags}u").as_bytes());
        }
    }
}

fn percent_encode_path(path: &str) -> String {
    let mut out = String::with_capacity(path.len());
    for &b in path.as_bytes() {
        let safe = b.is_ascii_alphanumeric()
            || matches!(b, b'/' | b'-' | b'_' | b'.' | b'~' | b':');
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

/// Authoritative dual-track terminal state owned by a single per-window actor.
/// Guarantees zero race between snapshot generation and raw byte streaming.
pub struct DualTrackTerminal {
    parser: vt100::Parser,
    scanner: ModeScanner,
    ring: RawRingBuffer,
    cols: u16,
    rows: u16,
    epoch: u64,
    resize_gen: u64,
}

impl DualTrackTerminal {
    pub fn new(cols: u16, rows: u16, ring_cap: usize) -> Self {
        Self {
            parser: vt100::Parser::new(nz(rows), nz(cols), SERVER_SCROLLBACK_LINES),
            scanner: ModeScanner::new(),
            ring: RawRingBuffer::new(ring_cap),
            cols: cols.max(1),
            rows: rows.max(1),
            epoch: 1,
            resize_gen: 1,
        }
    }

    /// Restores a terminal emulator across a zero-downtime `execv` hot upgrade.
    pub fn from_handoff(
        cols: u16,
        rows: u16,
        epoch: u64,
        seq: u64,
        resize_gen: u64,
        snapshot_vt: &[u8],
        ring_start_seq: u64,
        ring_bytes: Vec<u8>,
        ring_cap: usize,
    ) -> Self {
        let mut parser = vt100::Parser::new(nz(rows), nz(cols), SERVER_SCROLLBACK_LINES);
        parser.process(snapshot_vt);
        let mut scanner = ModeScanner::new();
        scanner.feed(snapshot_vt);
        let mut ring = RawRingBuffer::from_restored(ring_cap, ring_start_seq, ring_bytes);
        if ring.end_seq() < seq {
            // Ensure seq never moves backwards even if ring was empty.
            ring = RawRingBuffer::from_restored(ring_cap, seq, Vec::new());
        }
        Self {
            parser,
            scanner,
            ring,
            cols: cols.max(1),
            rows: rows.max(1),
            epoch,
            resize_gen,
        }
    }

    pub fn cols(&self) -> u16 {
        self.cols
    }

    pub fn rows(&self) -> u16 {
        self.rows
    }

    pub fn epoch(&self) -> u64 {
        self.epoch
    }

    pub fn resize_gen(&self) -> u64 {
        self.resize_gen
    }

    pub fn seq(&self) -> u64 {
        self.ring.end_seq()
    }

    pub fn ring_start_seq(&self) -> u64 {
        self.ring.start_seq()
    }

    pub fn title(&self) -> &str {
        &self.scanner.title
    }

    pub fn cwd(&self) -> Option<&str> {
        self.scanner.cwd.as_deref()
    }

    /// Processes a fresh raw PTY chunk atomically: updates VT parser, OSC/mode scanner, and ring buffer.
    pub fn process_pty_bytes(&mut self, bytes: &[u8]) -> ((u64, u64), Vec<ScannedSignal>) {
        self.parser.process(bytes);
        let signals = self.scanner.feed(bytes);
        let range = self.ring.push(bytes);
        (range, signals)
    }

    /// Resizes the authoritative VT parser and advances `resize_gen`.
    pub fn resize(&mut self, cols: u16, rows: u16) -> u64 {
        self.cols = cols.max(1);
        self.rows = rows.max(1);
        self.resize_gen += 1;
        self.parser.set_size(nz(self.rows), nz(self.cols));
        self.resize_gen
    }

    pub fn read_ring_from(&self, from_seq: u64) -> Option<Vec<u8>> {
        self.ring.read_from(from_seq)
    }

    /// Returns bottom visible lines (plain text) for L3 agent prompt heuristics.
    pub fn bottom_text(&self, lines: usize) -> String {
        let screen = self.parser.screen();
        let total_rows = self.rows as usize;
        let start = total_rows.saturating_sub(lines);
        let mut out = String::new();
        for r in start..total_rows {
            if let Some(row) = screen.rows(0, self.cols).nth(r) {
                out.push_str(row.trim_end());
                out.push('\n');
            }
        }
        out
    }

    /// Reads paginated plain-text scrollback + visible history for deep history search.
    pub fn read_history(&mut self, before_line: Option<usize>, max_lines: usize) -> (Vec<String>, usize) {
        let sb_len = self.parser.screen().scrollback_len();
        let total = sb_len + self.rows as usize;
        let end = before_line.unwrap_or(total).min(total);
        let start = end.saturating_sub(max_lines.min(2000));

        let mut all = Vec::with_capacity(end.saturating_sub(start));
        for idx in start..end {
            if idx < sb_len {
                let offset = sb_len - idx;
                self.parser.screen_mut().set_scrollback(offset);
                if let Some(line) = self.parser.screen().rows(0, self.cols).next() {
                    all.push(line);
                }
            } else {
                self.parser.screen_mut().set_scrollback(0);
                let screen_row = idx - sb_len;
                if let Some(line) = self.parser.screen().rows(0, self.cols).nth(screen_row) {
                    all.push(line);
                }
            }
        }
        self.parser.screen_mut().set_scrollback(0);
        (all, total)
    }

    /// Atomically serializes the complete authoritative terminal state at `self.seq()` into
    /// standard VT escape sequences wrapped in `CSI ? 2026 h ... l` (Synchronized Update).
    ///
    /// Guarantees:
    /// - Reconstructs recent scrollback lines in primary screen for Ghostty's native local scrollback.
    /// - Reconstructs visible grid (primary or alternate screen) cell-for-cell with colors/attrs.
    /// - Restores cursor position/visibility, DEC private modes, title, CWD, focus reporting & Kitty keyboard stack.
    pub fn build_atomic_snapshot_vt(&mut self) -> Vec<u8> {
        const MAX_SNAPSHOT_SCROLLBACK_BYTES: usize = 2 * 1024 * 1024;
        let mut out = Vec::with_capacity(8192);
        // Hard reset (RIS) FIRST, then enable Synchronized Output (Mode 2026) so RIS never
        // clears ?2026h and Ghostty paints the entire snapshot in 1 atomic GPU frame!
        out.extend_from_slice(b"\x1bc");
        out.extend_from_slice(b"\x1b[?2026h");

        let in_alt = self.parser.screen().alternate_screen();

        // 1. Push recent primary scrollback lines into client's local scrollback buffer,
        // bounded to 2 MiB so extreme truecolor grids never exceed MAX_FRAME_LEN (8 MiB).
        if !in_alt {
            let sb_total = self.parser.screen().scrollback_len();
            let sb_take = sb_total.min(SNAPSHOT_SCROLLBACK_MAX_LINES);
            if sb_take > 0 {
                // Collect newest -> oldest within byte budget, then emit oldest -> newest.
                let mut rows_vt: Vec<Vec<u8>> = Vec::with_capacity(sb_take);
                let mut budget_used = 0usize;
                for rev in 1..=sb_take {
                    self.parser.screen_mut().set_scrollback(rev);
                    let mut line_buf = Vec::new();
                    emit_row_sgr(self.parser.screen(), 0, self.cols, &mut line_buf);
                    line_buf.extend_from_slice(b"\x1b[0m\r\n");
                    if budget_used + line_buf.len() > MAX_SNAPSHOT_SCROLLBACK_BYTES {
                        break;
                    }
                    budget_used += line_buf.len();
                    rows_vt.push(line_buf);
                }
                for line_buf in rows_vt.into_iter().rev() {
                    out.extend_from_slice(&line_buf);
                }
                // Advance exactly `rows - 1` lines so every emitted scrollback line (and zero
                // extra blank lines) scrolls cleanly above the visible viewport.
                for _ in 0..self.rows.saturating_sub(1) {
                    out.extend_from_slice(b"\r\n");
                }
                self.parser.screen_mut().set_scrollback(0);
            }
        } else {
            // Explicitly enter alternate screen before painting alt-screen contents & modes.
            out.extend_from_slice(b"\x1b[?1049h");
        }

        // 2. Authoritative visible screen + cursor + DEC modes (bracketed paste, mouse, etc.).
        out.extend_from_slice(self.parser.screen().state_formatted().as_bytes());

        // 3. Extra modern terminal modes tracked alongside vt100.
        self.scanner.emit_restoration_vt(&mut out);

        // End Synchronized Output.
        out.extend_from_slice(b"\x1b[?2026l");
        out
    }

    #[cfg(test)]
    pub fn screen(&self) -> &vt100::Screen {
        self.parser.screen()
    }
}

fn emit_row_sgr(screen: &vt100::Screen, row: u16, cols: u16, out: &mut Vec<u8>) {
    // Find rightmost non-empty/styled cell to keep scrollback payload compact.
    let mut last_used: Option<u16> = None;
    for c in (0..cols).rev() {
        if let Some(cell) = screen.cell(row, c) {
            if cell.has_contents()
                || cell.bgcolor() != vt100::Color::Default
                || cell.inverse()
                || cell.underline()
            {
                last_used = Some(c);
                break;
            }
        }
    }
    let Some(end_col) = last_used else {
        return;
    };

    let mut cur_fg = vt100::Color::Default;
    let mut cur_bg = vt100::Color::Default;
    let mut cur_bold = false;
    let mut cur_italic = false;
    let mut cur_underline = false;
    let mut cur_inverse = false;

    for c in 0..=end_col {
        let Some(cell) = screen.cell(row, c) else {
            continue;
        };
        if cell.is_wide_continuation() {
            continue;
        }
        let fg = cell.fgcolor();
        let bg = cell.bgcolor();
        let bold = cell.bold();
        let italic = cell.italic();
        let underline = cell.underline();
        let inverse = cell.inverse();

        if fg != cur_fg
            || bg != cur_bg
            || bold != cur_bold
            || italic != cur_italic
            || underline != cur_underline
            || inverse != cur_inverse
        {
            out.extend_from_slice(b"\x1b[0");
            if bold {
                out.extend_from_slice(b";1");
            }
            if italic {
                out.extend_from_slice(b";3");
            }
            if underline {
                out.extend_from_slice(b";4");
            }
            if inverse {
                out.extend_from_slice(b";7");
            }
            emit_color(fg, true, out);
            emit_color(bg, false, out);
            out.push(b'm');
            cur_fg = fg;
            cur_bg = bg;
            cur_bold = bold;
            cur_italic = italic;
            cur_underline = underline;
            cur_inverse = inverse;
        }

        let txt = cell.contents();
        if txt.is_empty() {
            out.push(b' ');
        } else {
            out.extend_from_slice(txt.as_bytes());
        }
    }
}

fn emit_color(color: vt100::Color, is_fg: bool, out: &mut Vec<u8>) {
    match color {
        vt100::Color::Default => {}
        vt100::Color::Idx(idx) => {
            let prefix = if is_fg { 38 } else { 48 };
            out.extend_from_slice(format!(";{prefix};5;{idx}").as_bytes());
        }
        vt100::Color::Rgb(r, g, b) => {
            let prefix = if is_fg { 38 } else { 48 };
            out.extend_from_slice(format!(";{prefix};2;{r};{g};{b}").as_bytes());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn assert_screens_identical(a: &vt100::Screen, b: &vt100::Screen) {
        assert_eq!(a.size(), b.size(), "screen sizes differ");
        assert_eq!(a.alternate_screen(), b.alternate_screen(), "alt screen differs");
        assert_eq!(a.cursor_position(), b.cursor_position(), "cursor pos differs");
        assert_eq!(a.hide_cursor(), b.hide_cursor(), "hide_cursor differs");
        assert_eq!(a.bracketed_paste(), b.bracketed_paste(), "bracketed_paste differs");
        assert_eq!(a.application_cursor(), b.application_cursor(), "app cursor differs");
        assert_eq!(a.mouse_protocol_mode(), b.mouse_protocol_mode(), "mouse mode differs");
        assert_eq!(
            a.mouse_protocol_encoding(),
            b.mouse_protocol_encoding(),
            "mouse encoding differs"
        );
        let (rows, cols) = a.size();
        for r in 0..rows.get() {
            for c in 0..cols.get() {
                let ca = a.cell(r, c).unwrap();
                let cb = b.cell(r, c).unwrap();
                assert_eq!(
                    ca.contents(),
                    cb.contents(),
                    "cell ({r},{c}) text mismatch: {:?} vs {:?}",
                    ca.contents(),
                    cb.contents()
                );
                assert_eq!(ca.fgcolor(), cb.fgcolor(), "cell ({r},{c}) fg mismatch");
                assert_eq!(ca.bgcolor(), cb.bgcolor(), "cell ({r},{c}) bg mismatch");
                assert_eq!(ca.bold(), cb.bold(), "cell ({r},{c}) bold mismatch");
                assert_eq!(ca.italic(), cb.italic(), "cell ({r},{c}) italic mismatch");
                assert_eq!(ca.underline(), cb.underline(), "cell ({r},{c}) underline mismatch");
                assert_eq!(ca.inverse(), cb.inverse(), "cell ({r},{c}) inverse mismatch");
            }
        }
    }

    #[test]
    fn primary_screen_scrollback_and_live_delta_exact_equivalence() {
        let mut srv = DualTrackTerminal::new(80, 24, DEFAULT_RING_CAPACITY);
        for i in 0..60 {
            let line = format!(
                "\x1b[38;2;120;200;255mLine {i:03}\x1b[0m \x1b[1;33m你好世界\x1b[0m\r\n"
            );
            srv.process_pty_bytes(line.as_bytes());
        }
        srv.process_pty_bytes(b"\x1b]0;my-project\x07\x1b]7;file://localhost/home/lyn/code\x07prompt$ ");

        let snap_seq = srv.seq();
        let snap_vt = srv.build_atomic_snapshot_vt();

        // Client cold-attaches from snapshot
        let mut client = vt100::Parser::new(nz(24), nz(80), SERVER_SCROLLBACK_LINES);
        client.process(&snap_vt);
        assert_screens_identical(srv.screen(), client.screen());
        assert_eq!(srv.cwd(), Some("/home/lyn/code"));
        assert_eq!(srv.title(), "my-project");

        // Verify client also received primary scrollback lines!
        assert!(client.screen().scrollback_len() >= 30);

        // Now stream live delta strictly > snap_seq + in-band resize!
        let live1 = b"ls -la\r\n\x1b[32mCargo.toml\x1b[0m\r\n";
        srv.process_pty_bytes(live1);
        let delta1 = srv.read_ring_from(snap_seq).unwrap();
        client.process(&delta1);
        assert_screens_identical(srv.screen(), client.screen());

        // In-band resize
        let pre_resize_seq = srv.seq();
        srv.resize(100, 30);
        client.set_size(nz(30), nz(100));
        srv.process_pty_bytes(b"after resize ok!\r\n");
        let delta2 = srv.read_ring_from(pre_resize_seq).unwrap();
        client.process(&delta2);
        assert_screens_identical(srv.screen(), client.screen());
    }

    #[test]
    fn alternate_screen_vim_modes_and_flood_resync_exact_equivalence() {
        let mut srv = DualTrackTerminal::new(80, 24, 64 * 1024);
        // Enter alt screen with mouse tracking, bracketed paste, hidden cursor, inverse status bar
        srv.process_pty_bytes(
            b"shell before\r\n\x1b[?1049h\x1b[?2004h\x1b[?1000h\x1b[?1006h\x1b[?25l\x1b[1;1H\x1b[7m VIM STATUS \x1b[0m\x1b[5;10Hhello",
        );

        let snap = srv.build_atomic_snapshot_vt();
        let mut client = vt100::Parser::new(nz(24), nz(80), SERVER_SCROLLBACK_LINES);
        client.process(&snap);
        assert_screens_identical(srv.screen(), client.screen());

        // Simulate slow client falling behind ring buffer during flood (> 64KB)
        let stale_seq = srv.seq();
        let flood = vec![b'X'; 90_000];
        srv.process_pty_bytes(&flood);
        srv.process_pty_bytes(b"\x1b[12;3H\x1b[31mAFTER FLOOD\x1b[0m\x1b[?25h");

        // Ring read returns None -> triggers Atomic Resync!
        assert!(srv.read_ring_from(stale_seq).is_none());
        let resync_snap = srv.build_atomic_snapshot_vt();
        client.process(&resync_snap);
        assert_screens_identical(srv.screen(), client.screen());
    }
}

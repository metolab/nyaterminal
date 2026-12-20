use crate::osc::{parse_osc8, HyperlinkSpec, OscEvent, StreamScanner};
use nyaterminal_proto::TerminalProgress;
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::num::NonZeroU16;

fn nz(v: u16) -> NonZeroU16 {
    NonZeroU16::new(v.max(1)).unwrap()
}

pub const DEFAULT_RING_CAPACITY: usize = 4 * 1024 * 1024; // 4 MiB raw byte ring buffer
pub const SERVER_SCROLLBACK_LINES: usize = 10_000;
pub const SNAPSHOT_SCROLLBACK_MAX_LINES: usize = 1_500;
const MAX_INTERNED_LINKS: usize = 4096;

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

#[derive(Default)]
struct VtCallbacks {
    primary_evicted: u64,
}

impl vt100::Callbacks for VtCallbacks {
    fn on_scroll(&mut self, _contents: vt100::capture::RowContents<'_>, alternate_screen: bool) {
        if !alternate_screen {
            self.primary_evicted = self.primary_evicted.saturating_add(1);
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LinkScanState {
    Normal,
    Esc,
    Osc,
    OscEsc,
    Csi,
    Dcs,
    DcsEsc,
}

/// Sparse cell-level OSC 8 hyperlink store synchronized with `vt100::Parser`.
///
/// Primary screen rows are indexed by immutable absolute row ID (`evicted + scrollback_len + row`),
/// so links follow their lines automatically into scrollback and survive viewport resizes.
/// Each tagged cell also stores its first `char` so overwritten cells never retain stale links.
struct HyperlinkTracker {
    scan: LinkScanState,
    osc_buf: Vec<u8>,
    osc_overflow: bool,
    utf8_buf: [u8; 4],
    utf8_len: usize,
    active: Option<u32>,
    specs: Vec<HyperlinkSpec>,
    intern: HashMap<HyperlinkSpec, u32>,
    /// Primary screen + scrollback: `abs_row -> col -> (link_id, first_char)`
    primary: BTreeMap<u64, HashMap<u16, (u32, char)>>,
    /// Alternate screen: `visible_row -> col -> (link_id, first_char)`
    alt: HashMap<u16, HashMap<u16, (u32, char)>>,
}

impl HyperlinkTracker {
    fn new() -> Self {
        Self {
            scan: LinkScanState::Normal,
            osc_buf: Vec::new(),
            osc_overflow: false,
            utf8_buf: [0; 4],
            utf8_len: 0,
            active: None,
            specs: Vec::new(),
            intern: HashMap::new(),
            primary: BTreeMap::new(),
            alt: HashMap::new(),
        }
    }

    fn is_idle(&self) -> bool {
        self.active.is_none() && self.scan == LinkScanState::Normal && self.utf8_len == 0
    }

    fn spec(&self, id: u32) -> Option<&HyperlinkSpec> {
        self.specs.get(id as usize)
    }

    fn active_spec(&self) -> Option<&HyperlinkSpec> {
        self.active.and_then(|id| self.spec(id))
    }

    fn intern_spec(&mut self, spec: HyperlinkSpec) -> Option<u32> {
        if let Some(&id) = self.intern.get(&spec) {
            return Some(id);
        }
        if self.specs.len() >= MAX_INTERNED_LINKS {
            // Compact unused specs or fall back gracefully if full.
            return None;
        }
        let id = self.specs.len() as u32;
        self.intern.insert(spec.clone(), id);
        self.specs.push(spec);
        Some(id)
    }

    fn prune_evicted(&mut self, min_abs_row: u64) {
        if self.primary.first_key_value().is_some_and(|(&k, _)| k < min_abs_row) {
            self.primary = self.primary.split_off(&min_abs_row);
        }
    }

    fn apply_screen_clear(
        &mut self,
        primary_visible: bool,
        scrollback: bool,
        alt_screen: bool,
        top_abs: u64,
    ) {
        if alt_screen {
            self.alt.clear();
        }
        if primary_visible && scrollback {
            self.primary.clear();
        } else if primary_visible {
            let _ = self.primary.split_off(&top_abs);
        } else if scrollback {
            self.primary = self.primary.split_off(&top_abs);
        }
    }

    fn record_cell(&mut self, in_alt: bool, top_abs: u64, row: u16, col: u16, link_id: u32, ch: char) {
        if in_alt {
            self.alt.entry(row).or_default().insert(col, (link_id, ch));
        } else {
            let abs_row = top_abs + row as u64;
            self.primary
                .entry(abs_row)
                .or_default()
                .insert(col, (link_id, ch));
        }
    }

    fn handle_osc_bytes(&mut self) {
        if self.osc_overflow {
            return;
        }
        let Ok(text) = std::str::from_utf8(&self.osc_buf) else {
            return;
        };
        if let Some(rest) = text.strip_prefix("8;") {
            if let Some(parsed) = parse_osc8(rest) {
                self.active = match parsed {
                    Some(spec) => self.intern_spec(spec),
                    None => None,
                };
            }
        }
    }

    /// Steps bytes through `parser` while maintaining exact cell-level OSC 8 tags.
    fn process_with_parser(&mut self, parser: &mut vt100::Parser<VtCallbacks>, bytes: &[u8]) {
        let mut i = 0;
        while i < bytes.len() {
            // Bulk fast-path while outside escape sequences and no active hyperlink.
            if self.scan == LinkScanState::Normal && self.active.is_none() && self.utf8_len == 0 {
                let start = i;
                while i < bytes.len() && bytes[i] != 0x1b {
                    i += 1;
                }
                if i > start {
                    parser.process(&bytes[start..i]);
                }
                if i >= bytes.len() {
                    break;
                }
            }

            let b = bytes[i];
            i += 1;

            match self.scan {
                LinkScanState::Normal => {
                    if b == 0x1b {
                        self.utf8_len = 0;
                        self.scan = LinkScanState::Esc;
                        parser.process(&[b]);
                    } else if let Some(link_id) = self.active {
                        if b < 0x20 || b == 0x7f {
                            self.utf8_len = 0;
                            parser.process(&[b]);
                        } else if b < 0x80 {
                            self.utf8_len = 0;
                            self.write_linked_char(parser, &[b], b as char, link_id);
                        } else {
                            // Accumulate multi-byte UTF-8 sequence.
                            if (b & 0xC0) != 0x80 {
                                // Leading byte starts a fresh codepoint.
                                self.utf8_len = 0;
                            }
                            if self.utf8_len < 4 {
                                self.utf8_buf[self.utf8_len] = b;
                                self.utf8_len += 1;
                            }
                            let expected = utf8_char_len(self.utf8_buf[0]);
                            if self.utf8_len >= expected {
                                let len = self.utf8_len;
                                let mut local = [0u8; 4];
                                local[..len].copy_from_slice(&self.utf8_buf[..len]);
                                self.utf8_len = 0;
                                if let Ok(s) = std::str::from_utf8(&local[..len]) {
                                    if let Some(ch) = s.chars().next() {
                                        self.write_linked_char(parser, &local[..len], ch, link_id);
                                    } else {
                                        parser.process(&local[..len]);
                                    }
                                } else {
                                    parser.process(&local[..len]);
                                }
                            }
                        }
                    } else {
                        parser.process(&[b]);
                    }
                }
                LinkScanState::Esc => {
                    parser.process(&[b]);
                    match b {
                        b']' => {
                            self.osc_buf.clear();
                            self.osc_overflow = false;
                            self.scan = LinkScanState::Osc;
                        }
                        b'[' => self.scan = LinkScanState::Csi,
                        b'P' => self.scan = LinkScanState::Dcs,
                        b'c' => {
                            self.active = None;
                            self.scan = LinkScanState::Normal;
                        }
                        _ => self.scan = LinkScanState::Normal,
                    }
                }
                LinkScanState::Osc => {
                    parser.process(&[b]);
                    if b == 0x07 {
                        self.handle_osc_bytes();
                        self.osc_buf.clear();
                        self.osc_overflow = false;
                        self.scan = LinkScanState::Normal;
                    } else if b == 0x1b {
                        self.scan = LinkScanState::OscEsc;
                    } else if !self.osc_overflow {
                        if self.osc_buf.len() < 4096 {
                            self.osc_buf.push(b);
                        } else {
                            self.osc_overflow = true;
                        }
                    }
                }
                LinkScanState::OscEsc => {
                    parser.process(&[b]);
                    if b == b'\\' {
                        self.handle_osc_bytes();
                        self.osc_buf.clear();
                        self.osc_overflow = false;
                        self.scan = LinkScanState::Normal;
                    } else {
                        self.osc_buf.clear();
                        self.osc_overflow = false;
                        self.scan = match b {
                            b']' => LinkScanState::Osc,
                            b'[' => LinkScanState::Csi,
                            b'P' => LinkScanState::Dcs,
                            _ => LinkScanState::Normal,
                        };
                    }
                }
                LinkScanState::Csi => {
                    parser.process(&[b]);
                    if (0x40..=0x7e).contains(&b) {
                        self.scan = LinkScanState::Normal;
                    }
                }
                LinkScanState::Dcs => {
                    parser.process(&[b]);
                    if b == 0x1b {
                        self.scan = LinkScanState::DcsEsc;
                    }
                }
                LinkScanState::DcsEsc => {
                    parser.process(&[b]);
                    if b == b'\\' {
                        self.scan = LinkScanState::Normal;
                    } else {
                        self.scan = LinkScanState::Dcs;
                    }
                }
            }
        }
    }

    fn write_linked_char(
        &mut self,
        parser: &mut vt100::Parser<VtCallbacks>,
        raw: &[u8],
        ch: char,
        link_id: u32,
    ) {
        let in_alt = parser.screen().alternate_screen();
        let (r0, c0) = parser.screen().cursor_position();
        parser.process(raw);
        let screen = parser.screen();
        let top_abs = parser.callbacks().primary_evicted + screen.scrollback_len() as u64;
        let (r1, _c1) = screen.cursor_position();

        // Check where `vt100` actually placed the glyph (handles normal write, pending-wrap onto
        // next line, and bottom-row scroll).
        if screen
            .cell(r0, c0)
            .and_then(|cell| cell.contents().chars().next())
            == Some(ch)
        {
            self.record_cell(in_alt, top_abs, r0, c0, link_id, ch);
        } else if screen
            .cell(r1, 0)
            .and_then(|cell| cell.contents().chars().next())
            == Some(ch)
        {
            self.record_cell(in_alt, top_abs, r1, 0, link_id, ch);
        }
    }
}

fn utf8_char_len(first: u8) -> usize {
    if first < 0x80 {
        1
    } else if (first & 0xE0) == 0xC0 {
        2
    } else if (first & 0xF0) == 0xE0 {
        3
    } else if (first & 0xF8) == 0xF0 {
        4
    } else {
        1
    }
}

/// Authoritative dual-track terminal state owned by a single per-window actor.
/// Guarantees zero race between snapshot generation and raw byte streaming.
pub struct DualTrackTerminal {
    parser: vt100::Parser<VtCallbacks>,
    scanner: StreamScanner,
    links: HyperlinkTracker,
    ring: RawRingBuffer,
    cols: u16,
    rows: u16,
    epoch: u64,
    resize_gen: u64,
}

impl DualTrackTerminal {
    pub fn new(cols: u16, rows: u16, ring_cap: usize) -> Self {
        Self {
            parser: vt100::Parser::new_with_callbacks(
                nz(rows),
                nz(cols),
                SERVER_SCROLLBACK_LINES,
                VtCallbacks::default(),
            ),
            scanner: StreamScanner::new(),
            links: HyperlinkTracker::new(),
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
        let mut term = Self {
            parser: vt100::Parser::new_with_callbacks(
                nz(rows),
                nz(cols),
                SERVER_SCROLLBACK_LINES,
                VtCallbacks::default(),
            ),
            scanner: StreamScanner::new(),
            links: HyperlinkTracker::new(),
            ring: RawRingBuffer::from_restored(ring_cap, ring_start_seq, ring_bytes),
            cols: cols.max(1),
            rows: rows.max(1),
            epoch,
            resize_gen,
        };
        // Feed snapshot through parser + scanner + hyperlink tracker so OSC 8 links survive hot upgrades too!
        let _ = term.scanner.feed(snapshot_vt);
        term.links.process_with_parser(&mut term.parser, snapshot_vt);
        if term.ring.end_seq() < seq {
            // Ensure seq never moves backwards even if ring was empty.
            term.ring = RawRingBuffer::from_restored(ring_cap, seq, Vec::new());
        }
        term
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

    pub fn progress(&self) -> Option<TerminalProgress> {
        self.scanner.progress
    }

    pub fn clear_progress(&mut self) {
        self.scanner.progress = None;
    }

    fn primary_top_abs(&self) -> u64 {
        self.parser.callbacks().primary_evicted + self.parser.screen().scrollback_len() as u64
    }

    /// Processes a fresh raw PTY chunk atomically: updates VT parser, OSC/mode scanner,
    /// OSC 8 hyperlink tracker, and ring buffer.
    pub fn process_pty_bytes(&mut self, bytes: &[u8]) -> ((u64, u64), Vec<OscEvent>) {
        let events = self.scanner.feed(bytes);
        let has_osc8_event = events.iter().any(|e| matches!(e, OscEvent::Hyperlink(_)));
        let maybe_partial_osc8 = bytes.contains(&0x1b);

        if self.links.is_idle() && !has_osc8_event && !maybe_partial_osc8 {
            self.parser.process(bytes);
        } else if self.links.is_idle() && !has_osc8_event && !bytes.windows(2).any(|w| w == b"]8") {
            // Fast path when chunk contains ANSI escapes (colors/cursor) but no OSC 8 opening.
            // Still handle trailing `\x1b` / `\x1b]` split across chunks safely.
            let ends_partial_osc = bytes.ends_with(b"\x1b") || bytes.ends_with(b"\x1b]");
            if ends_partial_osc {
                self.links.process_with_parser(&mut self.parser, bytes);
            } else {
                self.parser.process(bytes);
            }
        } else {
            self.links.process_with_parser(&mut self.parser, bytes);
        }

        let top_abs = self.primary_top_abs();
        self.links
            .prune_evicted(self.parser.callbacks().primary_evicted);
        for ev in &events {
            if let OscEvent::ScreenCleared {
                primary_visible,
                scrollback,
                alt_screen,
            } = *ev
            {
                self.links
                    .apply_screen_clear(primary_visible, scrollback, alt_screen, top_abs);
            }
        }

        let range = self.ring.push(bytes);
        (range, events)
    }

    /// Resizes the authoritative VT parser and advances `resize_gen`.
    pub fn resize(&mut self, cols: u16, rows: u16) -> u64 {
        self.cols = cols.max(1);
        self.rows = rows.max(1);
        self.resize_gen += 1;
        self.parser.set_size(nz(self.rows), nz(self.cols));
        self.links
            .prune_evicted(self.parser.callbacks().primary_evicted);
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
    /// - Reconstructs recent scrollback lines (including OSC 8 hyperlinks) in primary screen.
    /// - Reconstructs visible grid (primary or alternate screen) cell-for-cell with colors/attrs & OSC 8 hyperlinks.
    /// - Restores cursor position/visibility, DEC private modes, title, CWD, progress (OSC 9;4),
    ///   focus reporting, Kitty keyboard stack, and any still-open OSC 8 hyperlink.
    pub fn build_atomic_snapshot_vt(&mut self) -> Vec<u8> {
        const MAX_SNAPSHOT_SCROLLBACK_BYTES: usize = 2 * 1024 * 1024;
        let mut out = Vec::with_capacity(8192);
        // Hard reset (RIS) FIRST, then enable Synchronized Output (Mode 2026) so RIS never
        // clears ?2026h and Ghostty paints the entire snapshot in 1 atomic GPU frame!
        out.extend_from_slice(b"\x1bc");
        out.extend_from_slice(b"\x1b[?2026h");

        let in_alt = self.parser.screen().alternate_screen();
        let top_abs = self.primary_top_abs();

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
                    let abs_row = top_abs.saturating_sub(rev as u64);
                    let row_links = self.links.primary.get(&abs_row);
                    // Preserve soft-wrap into the immediately following scrollback row (`rev - 1`)
                    // so multi-line wrapped URLs in scrollback remain intact after cold attach/resync.
                    let soft_wrapped = rev > 1 && self.parser.screen().row_wrapped(0);
                    let mut line_buf = Vec::new();
                    emit_row_sgr_with_links(
                        self.parser.screen(),
                        0,
                        self.cols,
                        row_links,
                        &self.links,
                        soft_wrapped,
                        &mut line_buf,
                    );
                    if soft_wrapped {
                        line_buf.extend_from_slice(b"\x1b[0m");
                    } else {
                        line_buf.extend_from_slice(b"\x1b[0m\r\n");
                    }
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

        // 3. Overlay OSC 8 hyperlinks onto visible cells (0 extra bytes when none exist).
        self.emit_visible_hyperlinks(in_alt, top_abs, &mut out);

        // 4. Extra modern terminal modes tracked alongside vt100.
        self.scanner.emit_restoration_vt(&mut out);

        // 5. Re-open any hyperlink still active at snapshot time so live deltas continue seamlessly.
        if let Some(spec) = self.links.active_spec() {
            emit_osc8_open(spec, &mut out);
        }

        // End Synchronized Output.
        out.extend_from_slice(b"\x1b[?2026l");
        out
    }

    fn emit_visible_hyperlinks(&self, in_alt: bool, top_abs: u64, out: &mut Vec<u8>) {
        let screen = self.parser.screen();
        let mut emitted_any = false;

        for row in 0..self.rows {
            let row_links = if in_alt {
                self.links.alt.get(&row)
            } else {
                self.links.primary.get(&(top_abs + row as u64))
            };
            let Some(row_links) = row_links else {
                continue;
            };
            if row_links.is_empty() {
                continue;
            }

            let mut c = 0u16;
            while c < self.cols {
                let Some(link_id) = valid_cell_link(screen, row, c, row_links) else {
                    c += 1;
                    continue;
                };
                let Some(spec) = self.links.spec(link_id) else {
                    c += 1;
                    continue;
                };
                // Gather contiguous run sharing the same hyperlink ID on this row.
                let start_col = c;
                let mut end_col = c;
                c += 1;
                while c < self.cols {
                    if let Some(cell) = screen.cell(row, c) {
                        if cell.is_wide_continuation() {
                            end_col = c;
                            c += 1;
                            continue;
                        }
                    }
                    if valid_cell_link(screen, row, c, row_links) == Some(link_id) {
                        end_col = c;
                        c += 1;
                    } else {
                        break;
                    }
                }

                emitted_any = true;
                out.extend_from_slice(format!("\x1b[{};{}H", row + 1, start_col + 1).as_bytes());
                emit_osc8_open(spec, out);
                emit_cell_range_sgr(screen, row, start_col, end_col, out);
                out.extend_from_slice(b"\x1b]8;;\x1b\\");
            }
        }

        if emitted_any {
            // Restore exact cursor state & SGR attributes that `state_formatted()` left active.
            out.extend_from_slice(screen.cursor_state_formatted().as_bytes());
            out.extend_from_slice(screen.attributes_formatted().as_bytes());
        }
    }

    #[cfg(test)]
    pub fn screen(&self) -> &vt100::Screen {
        self.parser.screen()
    }
}

fn valid_cell_link(
    screen: &vt100::Screen,
    row: u16,
    col: u16,
    row_links: &HashMap<u16, (u32, char)>,
) -> Option<u32> {
    let &(link_id, expected_ch) = row_links.get(&col)?;
    let cell = screen.cell(row, col)?;
    if cell.is_wide_continuation() {
        return None;
    }
    if cell.contents().chars().next() == Some(expected_ch) {
        Some(link_id)
    } else {
        None
    }
}

fn emit_osc8_open(spec: &HyperlinkSpec, out: &mut Vec<u8>) {
    out.extend_from_slice(b"\x1b]8;");
    out.extend_from_slice(spec.params.as_bytes());
    out.push(b';');
    out.extend_from_slice(spec.uri.as_bytes());
    out.extend_from_slice(b"\x1b\\");
}

fn emit_cell_range_sgr(
    screen: &vt100::Screen,
    row: u16,
    start_col: u16,
    end_col: u16,
    out: &mut Vec<u8>,
) {
    let mut cur_fg = None;
    let mut cur_bg = None;
    let mut cur_bold = None;
    let mut cur_italic = None;
    let mut cur_underline = None;
    let mut cur_inverse = None;

    for c in start_col..=end_col {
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

        if cur_fg != Some(fg)
            || cur_bg != Some(bg)
            || cur_bold != Some(bold)
            || cur_italic != Some(italic)
            || cur_underline != Some(underline)
            || cur_inverse != Some(inverse)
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
            cur_fg = Some(fg);
            cur_bg = Some(bg);
            cur_bold = Some(bold);
            cur_italic = Some(italic);
            cur_underline = Some(underline);
            cur_inverse = Some(inverse);
        }

        let txt = cell.contents();
        if txt.is_empty() {
            out.push(b' ');
        } else {
            out.extend_from_slice(txt.as_bytes());
        }
    }
}

fn emit_row_sgr_with_links(
    screen: &vt100::Screen,
    row: u16,
    cols: u16,
    row_links: Option<&HashMap<u16, (u32, char)>>,
    tracker: &HyperlinkTracker,
    preserve_wrap: bool,
    out: &mut Vec<u8>,
) {
    // When preserving a soft-wrap into the next row, emit all `cols` columns so the terminal
    // enters pending-wrap at `cols - 1` and naturally sets the wrap flag on the next row's output.
    let end_col = if preserve_wrap && cols > 0 {
        cols - 1
    } else {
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
        let Some(col) = last_used else {
            return;
        };
        col
    };

    let mut cur_fg = vt100::Color::Default;
    let mut cur_bg = vt100::Color::Default;
    let mut cur_bold = false;
    let mut cur_italic = false;
    let mut cur_underline = false;
    let mut cur_inverse = false;
    let mut cur_link: Option<u32> = None;

    for c in 0..=end_col {
        let Some(cell) = screen.cell(row, c) else {
            continue;
        };
        if cell.is_wide_continuation() {
            continue;
        }

        let cell_link = row_links.and_then(|m| valid_cell_link(screen, row, c, m));
        if cell_link != cur_link {
            if let Some(id) = cell_link {
                if let Some(spec) = tracker.spec(id) {
                    emit_osc8_open(spec, out);
                }
            } else if cur_link.is_some() {
                out.extend_from_slice(b"\x1b]8;;\x1b\\");
            }
            cur_link = cell_link;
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

    if cur_link.is_some() {
        out.extend_from_slice(b"\x1b]8;;\x1b\\");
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

    #[test]
    fn osc8_hyperlinks_preserved_across_scrollback_visible_alt_and_handoff() {
        let mut srv = DualTrackTerminal::new(80, 10, DEFAULT_RING_CAPACITY);
        // Push an OSC 8 link into scrollback (split across two chunks to test chunk boundaries!)
        srv.process_pty_bytes(b"Scroll link: \x1b]8;id=s1;https://ex");
        srv.process_pty_bytes(b"ample.com/scroll\x1b\\\x1b[34mDocs\x1b[0m\x1b]8;;\x1b\\\r\n");
        for i in 0..15 {
            srv.process_pty_bytes(format!("filler line {i}\r\n").as_bytes());
        }
        // Visible OSC 8 link with CJK text
        srv.process_pty_bytes(
            "Open \x1b]8;;file:///tmp/main.rs:42\x1b\\打开文件\x1b]8;;\x1b\\ ok".as_bytes(),
        );

        let snap = srv.build_atomic_snapshot_vt();
        let snap_str = String::from_utf8_lossy(&snap);
        assert!(
            snap_str.contains("\x1b]8;id=s1;https://example.com/scroll\x1b\\"),
            "scrollback OSC 8 link must be preserved in snapshot"
        );
        assert!(
            snap_str.contains("\x1b]8;;file:///tmp/main.rs:42\x1b\\"),
            "visible OSC 8 link must be preserved in snapshot"
        );

        // Screen cells & cursor must remain bit-for-bit identical after snapshot replay!
        let mut client = vt100::Parser::new(nz(10), nz(80), SERVER_SCROLLBACK_LINES);
        client.process(&snap);
        assert_screens_identical(srv.screen(), client.screen());

        // Hot upgrade handoff must also retain OSC 8 links on subsequent snapshots!
        let mut restored = DualTrackTerminal::from_handoff(
            80,
            10,
            srv.epoch(),
            srv.seq(),
            srv.resize_gen(),
            &snap,
            srv.ring_start_seq(),
            Vec::new(),
            DEFAULT_RING_CAPACITY,
        );
        let snap2 = restored.build_atomic_snapshot_vt();
        let snap2_str = String::from_utf8_lossy(&snap2);
        assert!(snap2_str.contains("\x1b]8;id=s1;https://example.com/scroll\x1b\\"));
        assert!(snap2_str.contains("\x1b]8;;file:///tmp/main.rs:42\x1b\\"));
    }

    #[test]
    fn scrollback_soft_wrapped_url_preserves_wrap_flag_across_snapshot() {
        // Narrow mobile-sized terminal (40x8) where a long URL wraps across 3 rows and scrolls
        // into scrollback history.
        let mut srv = DualTrackTerminal::new(40, 8, DEFAULT_RING_CAPACITY);
        let long_url = "https://example.com/very/long/path/wrapping/across/three/lines/in/mobile?token=abcdef123456";
        srv.process_pty_bytes(format!("Visit {long_url}\r\n").as_bytes());
        for i in 0..12 {
            srv.process_pty_bytes(format!("log line {i}\r\n").as_bytes());
        }

        let snap = srv.build_atomic_snapshot_vt();
        let mut client = vt100::Parser::new(nz(8), nz(40), SERVER_SCROLLBACK_LINES);
        client.process(&snap);
        assert_screens_identical(srv.screen(), client.screen());

        // Find the first row of the wrapped URL in client's scrollback and verify its soft-wrap
        // flags survived the snapshot reconstruction intact!
        let sb_len = client.screen().scrollback_len();
        let mut found_wrapped_rows = 0usize;
        for rev in (1..=sb_len).rev() {
            client.screen_mut().set_scrollback(rev);
            let row_text = client.screen().rows(0, 40).next().unwrap_or_default();
            if row_text.contains("https://example.com/") || row_text.contains("wrapping/across/") {
                assert!(
                    client.screen().row_wrapped(0),
                    "scrollback row {row_text:?} should retain soft-wrap flag"
                );
                found_wrapped_rows += 1;
            }
        }
        client.screen_mut().set_scrollback(0);
        assert_eq!(found_wrapped_rows, 2, "expected first 2 rows of 3-line URL to be soft-wrapped");
    }
}

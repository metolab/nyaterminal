use crate::osc::{HyperlinkSpec, OscEvent, StreamScanner, parse_osc8};
use memchr::memchr3;
use nyaterminal_proto::{MAX_TERMINAL_COLS, MAX_TERMINAL_ROWS, TerminalProgress};
use std::collections::{BTreeMap, HashMap, VecDeque};
use std::num::NonZeroU16;

fn nz(v: u16) -> NonZeroU16 {
    NonZeroU16::new(v.max(1)).expect("nonzero u16")
}

/// Clamps terminal dimensions safely to `10..=MAX_TERMINAL_COLS` and `4..=MAX_TERMINAL_ROWS`
/// to prevent OOM DoS from giant resize requests (e.g. 65535×65535).
pub fn clamp_terminal_size(cols: u16, rows: u16) -> (u16, u16) {
    (
        cols.clamp(10, MAX_TERMINAL_COLS),
        rows.clamp(4, MAX_TERMINAL_ROWS),
    )
}

pub const DEFAULT_RING_CAPACITY: usize = 4 * 1024 * 1024; // 4 MiB max raw byte ring buffer
const INITIAL_RING_ALLOC: usize = 16 * 1024; // Start small (16 KiB) and double on demand
pub const SERVER_SCROLLBACK_LINES: usize = 10_000;
pub const SNAPSHOT_SCROLLBACK_MAX_LINES: usize = 1_500;
const MAX_TOTAL_SNAPSHOT_BYTES: usize = 6 * 1024 * 1024; // 6 MiB budget (< MAX_FRAME_LEN 8 MiB)
const MAX_ALT_BACKUP_BYTES: usize = 2 * 1024 * 1024;
const MAX_INTERNED_LINKS: usize = 4096;
const MAX_RESIZE_HISTORY: usize = 256;

/// Growing contiguous circular raw byte ring buffer indexed by strictly monotonic 64-bit stream
/// offsets. Starts at 16 KiB and grows by 2× up to `cap` (default 4 MiB), eliminating per-chunk
/// `Vec<u8>` fragmentation and worst-case 40× heap amplification on interactive single-byte echo.
pub struct RawRingBuffer {
    cap: usize,
    buf: Vec<u8>,
    head: usize,
    len: usize,
    start_seq: u64,
    end_seq: u64,
}

impl RawRingBuffer {
    pub fn new(cap: usize) -> Self {
        let cap = cap.max(64 * 1024);
        Self {
            cap,
            buf: Vec::new(),
            head: 0,
            len: 0,
            start_seq: 0,
            end_seq: 0,
        }
    }

    pub fn from_restored(cap: usize, start_seq: u64, bytes: Vec<u8>) -> Self {
        let mut ring = Self::new(cap);
        ring.start_seq = start_seq;
        ring.end_seq = start_seq;
        if !bytes.is_empty() {
            ring.push(&bytes);
        }
        ring
    }

    pub fn start_seq(&self) -> u64 {
        self.start_seq
    }

    pub fn end_seq(&self) -> u64 {
        self.end_seq
    }

    fn ensure_capacity_for(&mut self, needed: usize) {
        let target = needed.min(self.cap);
        if self.buf.len() >= target {
            return;
        }
        let mut new_cap = if self.buf.is_empty() {
            INITIAL_RING_ALLOC
        } else {
            self.buf.len()
        };
        while new_cap < target && new_cap < self.cap {
            new_cap = (new_cap.saturating_mul(2)).min(self.cap);
        }
        let mut next = vec![0u8; new_cap];
        if self.len > 0 {
            let first = (self.buf.len() - self.head).min(self.len);
            next[..first].copy_from_slice(&self.buf[self.head..self.head + first]);
            if self.len > first {
                next[first..self.len].copy_from_slice(&self.buf[..self.len - first]);
            }
        }
        self.buf = next;
        self.head = 0;
    }

    /// Appends raw bytes, returning `(seq_start, seq_end)`.
    pub fn push(&mut self, bytes: &[u8]) -> (u64, u64) {
        let seq_start = self.end_seq;
        if bytes.is_empty() {
            return (seq_start, seq_start);
        }
        let seq_end = seq_start.saturating_add(bytes.len() as u64);
        self.end_seq = seq_end;

        if bytes.len() >= self.cap {
            // Single incoming chunk >= cap: keep only the final `cap` bytes.
            let tail = &bytes[bytes.len() - self.cap..];
            self.ensure_capacity_for(self.cap);
            self.buf[..self.cap].copy_from_slice(tail);
            self.head = 0;
            self.len = self.cap;
            self.start_seq = seq_end - self.cap as u64;
            return (seq_start, seq_end);
        }

        let needed = self.len.saturating_add(bytes.len());
        self.ensure_capacity_for(needed);
        let ring_len = self.buf.len();

        if self.len + bytes.len() > ring_len {
            let overflow = self.len + bytes.len() - ring_len;
            self.head = (self.head + overflow) % ring_len;
            self.len -= overflow;
            self.start_seq = self.start_seq.saturating_add(overflow as u64);
        }

        let write_pos = (self.head + self.len) % ring_len;
        let first = (ring_len - write_pos).min(bytes.len());
        self.buf[write_pos..write_pos + first].copy_from_slice(&bytes[..first]);
        if bytes.len() > first {
            self.buf[..bytes.len() - first].copy_from_slice(&bytes[first..]);
        }
        self.len += bytes.len();
        (seq_start, seq_end)
    }

    /// Returns exact bytes in `[from_seq, end_seq)` if `from_seq` is still inside the ring window.
    pub fn read_from(&self, from_seq: u64) -> Option<Vec<u8>> {
        self.read_from_bounded(from_seq, usize::MAX)
    }

    /// Returns up to `max_bytes` starting at `from_seq`, avoiding multi-MiB allocations when a
    /// subscriber only has a few credits or a resize boundary lies ahead.
    pub fn read_from_bounded(&self, from_seq: u64, max_bytes: usize) -> Option<Vec<u8>> {
        if from_seq < self.start_seq || from_seq > self.end_seq {
            return None;
        }
        let avail = (self.end_seq - from_seq) as usize;
        let take = avail.min(max_bytes);
        if take == 0 {
            return Some(Vec::new());
        }
        let ring_len = self.buf.len();
        let skip = (from_seq - self.start_seq) as usize;
        let start = (self.head + skip) % ring_len;
        let first = (ring_len - start).min(take);
        let mut out = Vec::with_capacity(take);
        out.extend_from_slice(&self.buf[start..start + first]);
        if take > first {
            out.extend_from_slice(&self.buf[..take - first]);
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
    ControlString,
    ControlStringEsc,
}

/// Sparse cell-level OSC 8 hyperlink store synchronized inline with `vt100::Parser`.
///
/// Key properties:
/// - Inline CSI clear handling (`2J`/`3J`/`?1049l`/`RIS`) preserves links written AFTER a clear in
///   the same PTY batch and never clears primary links when `vim` runs `2J` inside Alt-Screen.
/// - Mark-and-sweep compaction at `MAX_INTERNED_LINKS` (4096) ensures long-lived windows never
///   stop tracking hyperlinks or leak unbounded memory.
struct HyperlinkTracker {
    scan: LinkScanState,
    osc_buf: Vec<u8>,
    csi_buf: Vec<u8>,
    dcs_prefix: [u8; 5],
    dcs_prefix_len: usize,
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
            csi_buf: Vec::new(),
            dcs_prefix: [0; 5],
            dcs_prefix_len: 0,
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

    fn compact_specs(&mut self) {
        let mut used = vec![false; self.specs.len()];
        if let Some(id) = self.active
            && (id as usize) < used.len()
        {
            used[id as usize] = true;
        }
        for row_map in self.primary.values() {
            for &(id, _) in row_map.values() {
                if (id as usize) < used.len() {
                    used[id as usize] = true;
                }
            }
        }
        for row_map in self.alt.values() {
            for &(id, _) in row_map.values() {
                if (id as usize) < used.len() {
                    used[id as usize] = true;
                }
            }
        }

        let mut remap = vec![u32::MAX; self.specs.len()];
        let mut new_specs = Vec::new();
        let mut new_intern = HashMap::new();
        for (old_idx, spec) in self.specs.drain(..).enumerate() {
            if used[old_idx] {
                let new_id = new_specs.len() as u32;
                remap[old_idx] = new_id;
                new_intern.insert(spec.clone(), new_id);
                new_specs.push(spec);
            }
        }
        self.specs = new_specs;
        self.intern = new_intern;

        if let Some(id) = self.active {
            self.active = remap.get(id as usize).copied().filter(|&v| v != u32::MAX);
        }
        for row_map in self.primary.values_mut() {
            row_map.retain(|_, (id, _)| {
                if let Some(&nid) = remap.get(*id as usize)
                    && nid != u32::MAX
                {
                    *id = nid;
                    true
                } else {
                    false
                }
            });
        }
        for row_map in self.alt.values_mut() {
            row_map.retain(|_, (id, _)| {
                if let Some(&nid) = remap.get(*id as usize)
                    && nid != u32::MAX
                {
                    *id = nid;
                    true
                } else {
                    false
                }
            });
        }
    }

    fn intern_spec(&mut self, spec: HyperlinkSpec) -> Option<u32> {
        if let Some(&id) = self.intern.get(&spec) {
            return Some(id);
        }
        if self.specs.len() >= MAX_INTERNED_LINKS {
            self.compact_specs();
            if self.specs.len() >= MAX_INTERNED_LINKS {
                return None;
            }
        }
        let id = self.specs.len() as u32;
        self.intern.insert(spec.clone(), id);
        self.specs.push(spec);
        Some(id)
    }

    fn prune_evicted(&mut self, min_abs_row: u64) {
        if self
            .primary
            .first_key_value()
            .is_some_and(|(&k, _)| k < min_abs_row)
        {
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

    fn record_cell(
        &mut self,
        in_alt: bool,
        top_abs: u64,
        row: u16,
        col: u16,
        link_id: u32,
        ch: char,
    ) {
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
        if let Some(rest) = text.strip_prefix("8;")
            && let Some(parsed) = parse_osc8(rest)
        {
            self.active = match parsed {
                Some(spec) => self.intern_spec(spec),
                None => None,
            };
        }
    }

    fn handle_csi_inline(&mut self, parser: &vt100::Parser<VtCallbacks>) {
        let Ok(seq) = std::str::from_utf8(&self.csi_buf) else {
            return;
        };
        let Some(final_ch) = seq.chars().last() else {
            return;
        };
        let params = &seq[..seq.len() - final_ch.len_utf8()];
        let in_alt = parser.screen().alternate_screen();
        let top_abs = parser.callbacks().primary_evicted + parser.screen().scrollback_len() as u64;

        let action = if let Some(priv_params) = params.strip_prefix('?')
            && matches!(final_ch, 'h' | 'l')
        {
            if priv_params
                .split(';')
                .any(|p| matches!(p, "1049" | "1047" | "47"))
            {
                Some((false, false, true))
            } else {
                None
            }
        } else if final_ch == 'J' {
            match params {
                "2" => Some((!in_alt, false, in_alt)),
                "3" => Some((false, true, false)),
                _ => None,
            }
        } else {
            None
        };

        if let Some((clear_primary_vp, clear_scrollback, clear_alt)) = action {
            self.apply_screen_clear(clear_primary_vp, clear_scrollback, clear_alt, top_abs);
        }
    }

    fn dispatch_esc_byte(&mut self, b: u8, parser: &vt100::Parser<VtCallbacks>) {
        match b {
            b']' => {
                self.osc_buf.clear();
                self.osc_overflow = false;
                self.scan = LinkScanState::Osc;
            }
            b'[' => {
                self.csi_buf.clear();
                self.scan = LinkScanState::Csi;
            }
            b'P' => {
                self.dcs_prefix_len = 0;
                self.scan = LinkScanState::Dcs;
            }
            b'_' | b'X' | b'^' => self.scan = LinkScanState::ControlString,
            0x1b => self.scan = LinkScanState::Esc,
            b'c' => {
                // RIS hard reset: clear active link, both screen link maps, and interned table!
                self.active = None;
                self.primary.clear();
                self.alt.clear();
                self.specs.clear();
                self.intern.clear();
                let _ = parser;
                self.scan = LinkScanState::Normal;
            }
            _ => self.scan = LinkScanState::Normal,
        }
    }

    /// Steps bytes through `parser` while maintaining exact cell-level OSC 8 tags and inline
    /// screen clear timing.
    fn process_with_parser(&mut self, parser: &mut vt100::Parser<VtCallbacks>, bytes: &[u8]) {
        let mut i = 0;
        while i < bytes.len() {
            // Bulk SIMD fast-path when outside escape sequences and no active hyperlink.
            if self.scan == LinkScanState::Normal && self.active.is_none() && self.utf8_len == 0 {
                match memchr3(0x1b, 0x18, 0x1a, &bytes[i..]) {
                    Some(offset) => {
                        if offset > 0 {
                            parser.process(&bytes[i..i + offset]);
                        }
                        let b = bytes[i + offset];
                        i += offset + 1;
                        parser.process(&[b]);
                        if b == 0x1b {
                            self.scan = LinkScanState::Esc;
                        }
                        continue;
                    }
                    None => {
                        parser.process(&bytes[i..]);
                        break;
                    }
                }
            }

            let b = bytes[i];
            i += 1;

            if b == 0x18 || b == 0x1a {
                parser.process(&[b]);
                self.osc_buf.clear();
                self.csi_buf.clear();
                self.osc_overflow = false;
                self.utf8_len = 0;
                self.scan = LinkScanState::Normal;
                continue;
            }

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
                            if (b & 0xC0) != 0x80 {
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
                                if let Ok(s) = std::str::from_utf8(&local[..len])
                                    && let Some(ch) = s.chars().next()
                                {
                                    self.write_linked_char(parser, &local[..len], ch, link_id);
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
                    self.dispatch_esc_byte(b, parser);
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
                        self.dispatch_esc_byte(b, parser);
                    }
                }
                LinkScanState::Csi => {
                    parser.process(&[b]);
                    if b == 0x1b {
                        self.csi_buf.clear();
                        self.scan = LinkScanState::Esc;
                    } else if (0x40..=0x7e).contains(&b) {
                        if self.csi_buf.len() < 64 {
                            self.csi_buf.push(b);
                            self.handle_csi_inline(parser);
                        }
                        self.csi_buf.clear();
                        self.scan = LinkScanState::Normal;
                    } else if self.csi_buf.len() < 64 {
                        self.csi_buf.push(b);
                    }
                }
                LinkScanState::Dcs => {
                    parser.process(&[b]);
                    if b == 0x1b {
                        self.scan = LinkScanState::DcsEsc;
                    } else if self.dcs_prefix_len < 5 {
                        self.dcs_prefix[self.dcs_prefix_len] = b;
                        self.dcs_prefix_len += 1;
                    }
                }
                LinkScanState::DcsEsc => {
                    parser.process(&[b]);
                    if b == b'\\' {
                        self.scan = LinkScanState::Normal;
                    } else if b == 0x1b && self.dcs_prefix_len == 5 && &self.dcs_prefix == b"tmux;"
                    {
                        self.scan = LinkScanState::Dcs;
                    } else {
                        self.dispatch_esc_byte(b, parser);
                    }
                }
                LinkScanState::ControlString => {
                    parser.process(&[b]);
                    if b == 0x1b {
                        self.scan = LinkScanState::ControlStringEsc;
                    }
                }
                LinkScanState::ControlStringEsc => {
                    parser.process(&[b]);
                    if b == b'\\' {
                        self.scan = LinkScanState::Normal;
                    } else {
                        self.dispatch_esc_byte(b, parser);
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

/// Recorded terminal resize boundary indexed by exact stream `seq`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ResizeEvent {
    pub seq: u64,
    pub resize_gen: u64,
    pub cols: u16,
    pub rows: u16,
}

/// Authoritative dual-track terminal state owned by a single per-window actor.
/// Guarantees zero race between snapshot generation, in-band resize markers, and raw byte streaming.
pub struct DualTrackTerminal {
    parser: vt100::Parser<VtCallbacks>,
    scanner: StreamScanner,
    links: HyperlinkTracker,
    ring: RawRingBuffer,
    cols: u16,
    rows: u16,
    epoch: u64,
    resize_gen: u64,
    last_resize_seq: Option<u64>,
    evicted_resize_gen: u64,
    resize_history: VecDeque<ResizeEvent>,
    /// Cached primary screen + scrollback VT snapshot captured upon entering Alt-Screen so
    /// cold-attach or hot-upgrade while inside `vim`/`htop` preserves the underlying shell screen!
    primary_backup_vt: Option<Vec<u8>>,
}

impl DualTrackTerminal {
    pub fn new(cols: u16, rows: u16, ring_cap: usize) -> Self {
        Self::new_with_epoch(cols, rows, 1, ring_cap)
    }

    pub fn new_with_epoch(cols: u16, rows: u16, epoch: u64, ring_cap: usize) -> Self {
        let (cols, rows) = clamp_terminal_size(cols, rows);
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
            cols,
            rows,
            epoch: epoch.max(1),
            resize_gen: 1,
            last_resize_seq: None,
            evicted_resize_gen: 0,
            resize_history: VecDeque::new(),
            primary_backup_vt: None,
        }
    }

    /// Restores a terminal emulator across a zero-downtime `execv` hot upgrade.
    #[allow(clippy::too_many_arguments)]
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
        let (cols, rows) = clamp_terminal_size(cols, rows);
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
            cols,
            rows,
            epoch,
            resize_gen,
            last_resize_seq: Some(seq),
            evicted_resize_gen: 0,
            resize_history: VecDeque::new(),
            primary_backup_vt: None,
        };
        // Replay snapshot_vt while capturing primary_backup_vt right before `\x1b[?1049h` if
        // the window was frozen inside Alt-Screen so post-upgrade cold attaches keep primary!
        if let Some(alt_idx) = find_alt_screen_enter_offset(snapshot_vt) {
            let (before, after) = snapshot_vt.split_at(alt_idx);
            let _ = term.scanner.feed(before);
            term.links.process_with_parser(&mut term.parser, before);
            term.capture_primary_backup();
            let _ = term.scanner.feed(after);
            term.links.process_with_parser(&mut term.parser, after);
        } else {
            let _ = term.scanner.feed(snapshot_vt);
            term.links
                .process_with_parser(&mut term.parser, snapshot_vt);
        }
        if term.ring.end_seq() < seq {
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

    pub fn last_resize_seq(&self) -> u64 {
        self.last_resize_seq.unwrap_or(0)
    }

    pub fn has_resize_at_or_after(&self, seq: u64) -> bool {
        self.last_resize_seq.is_some_and(|rs| rs >= seq)
    }

    pub fn in_band_resize_enabled(&self) -> bool {
        self.scanner.in_band_resize
    }

    pub fn set_in_band_resize(&mut self, enabled: bool) {
        self.scanner.in_band_resize = enabled;
    }

    /// Advances `resize_gen` and records a `ResizeEvent` at the current stream `seq` for a
    /// controller-only change (no dimension change), without mutating `last_resize_seq` or
    /// calling `parser.set_size`.
    pub fn bump_controller_gen(&mut self) -> u64 {
        self.resize_gen += 1;
        let seq = self.ring.end_seq();
        if let Some(back) = self.resize_history.back_mut()
            && back.seq == seq
        {
            back.resize_gen = self.resize_gen;
            back.cols = self.cols;
            back.rows = self.rows;
        } else {
            if self.resize_history.len() >= MAX_RESIZE_HISTORY
                && let Some(ev) = self.resize_history.pop_front()
            {
                self.evicted_resize_gen = self.evicted_resize_gen.max(ev.resize_gen);
            }
            self.resize_history.push_back(ResizeEvent {
                seq,
                resize_gen: self.resize_gen,
                cols: self.cols,
                rows: self.rows,
            });
        }
        self.resize_gen
    }

    pub fn evicted_resize_gen(&self) -> u64 {
        self.evicted_resize_gen
    }

    /// Returns the earliest resize event strictly after `after_seq` and `<= up_to_seq` (or at
    /// `after_seq` when `include_at_start` is true and client hasn't received that `resize_gen`).
    pub fn next_resize_after(&self, after_seq: u64, last_sent_gen: u64) -> Option<ResizeEvent> {
        self.resize_history
            .iter()
            .find(|ev| ev.resize_gen > last_sent_gen && ev.seq >= after_seq)
            .copied()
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

    /// Captures the current primary screen + scrollback VT before entering Alt-Screen.
    fn capture_primary_backup(&mut self) {
        if self.parser.screen().alternate_screen() {
            return;
        }
        let mut out = Vec::with_capacity(4096);
        let top_abs = self.primary_top_abs();
        self.emit_primary_scrollback(top_abs, MAX_ALT_BACKUP_BYTES / 2, &mut out);
        out.extend_from_slice(self.parser.screen().state_formatted().as_bytes());
        if out.len() <= MAX_ALT_BACKUP_BYTES {
            self.emit_visible_hyperlinks(false, top_abs, &mut out);
        }
        if out.len() <= MAX_ALT_BACKUP_BYTES {
            self.primary_backup_vt = Some(out);
        } else {
            self.primary_backup_vt = None;
        }
    }

    /// Processes a fresh raw PTY chunk atomically: updates VT parser, OSC/mode scanner,
    /// inline OSC 8 hyperlink tracker, Alt-Screen primary backup, and ring buffer.
    pub fn process_pty_bytes(&mut self, bytes: &[u8]) -> ((u64, u64), Vec<OscEvent>) {
        let was_alt = self.parser.screen().alternate_screen();
        let was_scanner_normal = self.scanner.is_normal();
        let events = self.scanner.feed(bytes);
        let scanner_normal_now = self.scanner.is_normal();

        // If transitioning into (or re-entering) Alt-Screen inside this chunk, feed everything
        // preceding the final Alt-Screen enter CSI first so `primary_backup_vt` captures primary
        // output emitted earlier in the exact same 64 KiB read batch!
        let alt_split = if self.scanner.in_alt_screen {
            find_last_alt_screen_enter_offset(bytes)
        } else {
            None
        };

        if let Some(split_idx) = alt_split {
            let (before, after) = bytes.split_at(split_idx);
            if !before.is_empty() {
                self.links.process_with_parser(&mut self.parser, before);
            }
            if !self.parser.screen().alternate_screen() {
                self.capture_primary_backup();
            }
            self.links.process_with_parser(&mut self.parser, after);
        } else {
            if !was_alt && self.scanner.in_alt_screen {
                self.capture_primary_backup();
            }
            let has_osc8_event = events.iter().any(|e| matches!(e, OscEvent::Hyperlink(_)));
            let has_clear_event = events
                .iter()
                .any(|e| matches!(e, OscEvent::ScreenCleared { .. }));
            let has_esc = memchr::memchr(0x1b, bytes).is_some();

            let fast_path = was_scanner_normal
                && scanner_normal_now
                && self.links.is_idle()
                && !has_osc8_event
                && !has_clear_event
                && (!has_esc
                    || (!bytes.windows(2).any(|w| w == b"]8")
                        && !bytes.ends_with(b"\x1b")
                        && !bytes.ends_with(b"\x1b]")));
            if fast_path {
                self.parser.process(bytes);
            } else {
                // Inline processing preserves exact ordering between clears and newly created OSC 8 links!
                self.links.process_with_parser(&mut self.parser, bytes);
            }
        }

        if !self.parser.screen().alternate_screen() {
            self.primary_backup_vt = None;
        }

        self.links
            .prune_evicted(self.parser.callbacks().primary_evicted);

        let range = self.ring.push(bytes);
        let min_seq = self.ring.start_seq();
        while self
            .resize_history
            .front()
            .is_some_and(|ev| ev.seq < min_seq)
        {
            if let Some(ev) = self.resize_history.pop_front() {
                self.evicted_resize_gen = self.evicted_resize_gen.max(ev.resize_gen);
            }
        }
        (range, events)
    }

    /// Resizes the authoritative VT parser, advances `resize_gen`, and records the exact stream
    /// `seq` boundary so subscribers receive `TerminalResizeMarker` interleaved at the right point.
    pub fn resize(&mut self, cols: u16, rows: u16) -> u64 {
        let (cols, rows) = clamp_terminal_size(cols, rows);
        let dims_changed = cols != self.cols || rows != self.rows;
        self.cols = cols;
        self.rows = rows;
        if dims_changed && self.parser.screen().alternate_screen() {
            self.primary_backup_vt = None;
        }
        self.resize_gen += 1;
        let seq = self.ring.end_seq();
        self.last_resize_seq = Some(seq);
        if let Some(back) = self.resize_history.back_mut()
            && back.seq == seq
        {
            // Coalesce consecutive resizes occurring at the exact same stream seq.
            back.resize_gen = self.resize_gen;
            back.cols = cols;
            back.rows = rows;
        } else {
            if self.resize_history.len() >= MAX_RESIZE_HISTORY
                && let Some(ev) = self.resize_history.pop_front()
            {
                self.evicted_resize_gen = self.evicted_resize_gen.max(ev.resize_gen);
            }
            self.resize_history.push_back(ResizeEvent {
                seq,
                resize_gen: self.resize_gen,
                cols,
                rows,
            });
        }
        self.parser.set_size(nz(self.rows), nz(self.cols));
        self.links
            .prune_evicted(self.parser.callbacks().primary_evicted);
        self.resize_gen
    }

    pub fn read_ring_from(&self, from_seq: u64) -> Option<Vec<u8>> {
        self.ring.read_from(from_seq)
    }

    pub fn read_ring_from_bounded(&self, from_seq: u64, max_bytes: usize) -> Option<Vec<u8>> {
        self.ring.read_from_bounded(from_seq, max_bytes)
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
    pub fn read_history(
        &mut self,
        before_line: Option<usize>,
        max_lines: usize,
    ) -> (Vec<String>, usize) {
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

    fn emit_primary_scrollback(&mut self, top_abs: u64, byte_budget: usize, out: &mut Vec<u8>) {
        let sb_total = self.parser.screen().scrollback_len();
        let sb_take = sb_total.min(SNAPSHOT_SCROLLBACK_MAX_LINES);
        if sb_take == 0 {
            return;
        }
        let mut rows_vt: Vec<Vec<u8>> = Vec::with_capacity(sb_take);
        let mut budget_used = 0usize;
        for rev in 1..=sb_take {
            self.parser.screen_mut().set_scrollback(rev);
            let abs_row = top_abs.saturating_sub(rev as u64);
            let row_links = self.links.primary.get(&abs_row);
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
            if budget_used + line_buf.len() > byte_budget {
                break;
            }
            budget_used += line_buf.len();
            rows_vt.push(line_buf);
        }
        for line_buf in rows_vt.into_iter().rev() {
            out.extend_from_slice(&line_buf);
        }
        for _ in 0..self.rows.saturating_sub(1) {
            out.extend_from_slice(b"\r\n");
        }
        self.parser.screen_mut().set_scrollback(0);
    }

    /// Atomically serializes the complete authoritative terminal state at `self.seq()` into
    /// standard VT escape sequences wrapped in `CSI ? 2026 h ... l` (Synchronized Update),
    /// strictly bounded under 6 MiB (`MAX_TOTAL_SNAPSHOT_BYTES`).
    pub fn build_atomic_snapshot_vt(&mut self) -> Vec<u8> {
        const MAX_SNAPSHOT_SCROLLBACK_BYTES: usize = 2 * 1024 * 1024;
        let mut out = Vec::with_capacity(8192);
        // Hard reset (RIS) FIRST, then enable Synchronized Output (Mode 2026).
        out.extend_from_slice(b"\x1bc");
        out.extend_from_slice(b"\x1b[?2026h");

        let in_alt = self.parser.screen().alternate_screen();
        let top_abs = self.primary_top_abs();

        // 1. Primary scrollback (or cached primary screen backup before entering Alt-Screen).
        if !in_alt {
            self.emit_primary_scrollback(top_abs, MAX_SNAPSHOT_SCROLLBACK_BYTES, &mut out);
        } else {
            if let Some(ref primary_vt) = self.primary_backup_vt
                && out.len() + primary_vt.len() < MAX_TOTAL_SNAPSHOT_BYTES / 2
            {
                out.extend_from_slice(primary_vt);
            }
            // Restore primary Kitty keyboard stack before switching to Alt-Screen so leaving
            // Alt-Screen restores the primary stack accurately!
            self.scanner.emit_primary_kitty_stack(&mut out);
            out.extend_from_slice(b"\x1b[?1049h");
        }

        // 2. Authoritative visible screen + cursor + DEC modes (strictly bounded under 6 MiB!).
        let visible_state = self.parser.screen().state_formatted();
        if out.len() + visible_state.len() + 64 * 1024 > MAX_TOTAL_SNAPSHOT_BYTES {
            out.clear();
            out.extend_from_slice(b"\x1bc\x1b[?2026h");
            if in_alt {
                self.scanner.emit_primary_kitty_stack(&mut out);
                out.extend_from_slice(b"\x1b[?1049h");
            }
        }
        if out.len() + visible_state.len() + 64 * 1024 <= MAX_TOTAL_SNAPSHOT_BYTES {
            out.extend_from_slice(visible_state.as_bytes());
        } else {
            // Extreme fallback (e.g. 1000x500 dense per-cell truecolor grid): emit bounded
            // plain-text rows + cursor & input modes so snapshot NEVER exceeds 6 MiB / MAX_FRAME_LEN!
            let max_plain_end = MAX_TOTAL_SNAPSHOT_BYTES.saturating_sub(64 * 1024);
            let screen = self.parser.screen();
            for (r_idx, row_str) in screen.rows(0, self.cols).enumerate() {
                let trimmed = row_str.trim_end();
                let prefix = format!("\x1b[{};1H", r_idx + 1);
                if out.len() + prefix.len() + trimmed.len() > max_plain_end {
                    break;
                }
                if !trimmed.is_empty() {
                    out.extend_from_slice(prefix.as_bytes());
                    out.extend_from_slice(trimmed.as_bytes());
                }
            }
            out.extend_from_slice(screen.cursor_state_formatted().as_bytes());
            out.extend_from_slice(screen.input_mode_formatted().as_bytes());
        }

        // 3. Overlay OSC 8 hyperlinks onto visible cells if within 6 MiB total budget.
        if out.len() + 256 * 1024 < MAX_TOTAL_SNAPSHOT_BYTES {
            let mut links_buf = Vec::new();
            self.emit_visible_hyperlinks(in_alt, top_abs, &mut links_buf);
            if out.len() + links_buf.len() + 32 * 1024 <= MAX_TOTAL_SNAPSHOT_BYTES {
                out.extend_from_slice(&links_buf);
            }
        }

        // 4. Extra modern terminal modes tracked alongside vt100.
        self.scanner.emit_restoration_vt(&mut out);

        // 5. Re-open any hyperlink still active at snapshot time.
        if let Some(spec) = self.links.active_spec() {
            emit_osc8_open(spec, &mut out);
        }

        // End Synchronized Output (leave open only if the app itself was mid-sync-frame).
        if !self.scanner.sync_output_active {
            out.extend_from_slice(b"\x1b[?2026l");
        }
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
                let start_col = c;
                let mut end_col = c;
                c += 1;
                while c < self.cols {
                    if let Some(cell) = screen.cell(row, c)
                        && cell.is_wide_continuation()
                    {
                        end_col = c;
                        c += 1;
                        continue;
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
            out.extend_from_slice(screen.cursor_state_formatted().as_bytes());
            out.extend_from_slice(screen.attributes_formatted().as_bytes());
        }
    }

    #[cfg(test)]
    pub fn screen(&self) -> &vt100::Screen {
        self.parser.screen()
    }
}

fn is_alt_screen_decset_at(bytes: &[u8], i: usize) -> bool {
    if i + 3 >= bytes.len() || bytes[i] != 0x1b || bytes[i + 1] != b'[' || bytes[i + 2] != b'?' {
        return false;
    }
    let mut j = i + 3;
    while j < bytes.len() && (bytes[j].is_ascii_digit() || bytes[j] == b';') {
        j += 1;
    }
    if j >= bytes.len() || bytes[j] != b'h' {
        return false;
    }
    bytes[i + 3..j]
        .split(|&b| b == b';')
        .any(|tok| matches!(tok, b"1049" | b"1047" | b"47"))
}

fn find_alt_screen_enter_offset(bytes: &[u8]) -> Option<usize> {
    let mut pos = 0;
    while let Some(rel) = memchr::memchr(0x1b, &bytes[pos..]) {
        let idx = pos + rel;
        if is_alt_screen_decset_at(bytes, idx) {
            return Some(idx);
        }
        pos = idx + 1;
    }
    None
}

fn find_last_alt_screen_enter_offset(bytes: &[u8]) -> Option<usize> {
    let mut pos = 0;
    let mut last = None;
    while let Some(rel) = memchr::memchr(0x1b, &bytes[pos..]) {
        let idx = pos + rel;
        if is_alt_screen_decset_at(bytes, idx) {
            last = Some(idx);
        }
        pos = idx + 1;
    }
    last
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
    if cell.contents().starts_with(expected_ch) {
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
    let mut cur_dim = None;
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
        let dim = cell.dim();
        let italic = cell.italic();
        let underline = cell.underline();
        let inverse = cell.inverse();

        if cur_fg != Some(fg)
            || cur_bg != Some(bg)
            || cur_bold != Some(bold)
            || cur_dim != Some(dim)
            || cur_italic != Some(italic)
            || cur_underline != Some(underline)
            || cur_inverse != Some(inverse)
        {
            out.extend_from_slice(b"\x1b[0");
            if bold {
                out.extend_from_slice(b";1");
            }
            if dim {
                out.extend_from_slice(b";2");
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
            cur_dim = Some(dim);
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
    let end_col = if preserve_wrap && cols > 0 {
        cols - 1
    } else {
        let mut last_used: Option<u16> = None;
        for c in (0..cols).rev() {
            if let Some(cell) = screen.cell(row, c)
                && (cell.has_contents()
                    || cell.bgcolor() != vt100::Color::Default
                    || cell.inverse()
                    || cell.underline())
            {
                last_used = Some(c);
                break;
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
    let mut cur_dim = false;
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
        let dim = cell.dim();
        let italic = cell.italic();
        let underline = cell.underline();
        let inverse = cell.inverse();

        if fg != cur_fg
            || bg != cur_bg
            || bold != cur_bold
            || dim != cur_dim
            || italic != cur_italic
            || underline != cur_underline
            || inverse != cur_inverse
        {
            out.extend_from_slice(b"\x1b[0");
            if bold {
                out.extend_from_slice(b";1");
            }
            if dim {
                out.extend_from_slice(b";2");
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
            cur_dim = dim;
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
        assert_eq!(
            a.alternate_screen(),
            b.alternate_screen(),
            "alt screen differs"
        );
        assert_eq!(
            a.cursor_position(),
            b.cursor_position(),
            "cursor pos differs"
        );
        assert_eq!(a.hide_cursor(), b.hide_cursor(), "hide_cursor differs");
        assert_eq!(
            a.bracketed_paste(),
            b.bracketed_paste(),
            "bracketed_paste differs"
        );
        assert_eq!(
            a.application_cursor(),
            b.application_cursor(),
            "app cursor differs"
        );
        assert_eq!(
            a.mouse_protocol_mode(),
            b.mouse_protocol_mode(),
            "mouse mode differs"
        );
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
                assert_eq!(ca.contents(), cb.contents(), "cell ({r},{c}) text mismatch");
                assert_eq!(ca.fgcolor(), cb.fgcolor(), "cell ({r},{c}) fg mismatch");
                assert_eq!(ca.bgcolor(), cb.bgcolor(), "cell ({r},{c}) bg mismatch");
                assert_eq!(ca.bold(), cb.bold(), "cell ({r},{c}) bold mismatch");
                assert_eq!(ca.dim(), cb.dim(), "cell ({r},{c}) dim mismatch");
                assert_eq!(ca.italic(), cb.italic(), "cell ({r},{c}) italic mismatch");
                assert_eq!(
                    ca.underline(),
                    cb.underline(),
                    "cell ({r},{c}) underline mismatch"
                );
                assert_eq!(
                    ca.inverse(),
                    cb.inverse(),
                    "cell ({r},{c}) inverse mismatch"
                );
            }
        }
    }

    #[test]
    fn growing_ring_buffer_wraps_and_reads_bounded_accurately() {
        let mut ring = RawRingBuffer::new(64 * 1024);
        assert_eq!(ring.start_seq(), 0);
        // Push 100 KiB in varied chunks so buffer grows 16 KiB -> 32 KiB -> 64 KiB and wraps!
        let mut expected_all = Vec::new();
        for i in 0..1024u32 {
            let chunk = vec![(i % 251) as u8; 100];
            ring.push(&chunk);
            expected_all.extend_from_slice(&chunk);
        }
        let total = expected_all.len() as u64;
        assert_eq!(ring.end_seq(), total);
        assert_eq!(ring.start_seq(), total - 65_536);
        assert!(ring.read_from(0).is_none());

        let tail = ring.read_from(ring.start_seq()).unwrap();
        assert_eq!(tail, &expected_all[expected_all.len() - 65_536..]);

        let bounded = ring
            .read_from_bounded(ring.start_seq() + 1000, 256)
            .unwrap();
        assert_eq!(bounded.len(), 256);
        assert_eq!(bounded, &tail[1000..1256]);
    }

    #[test]
    fn primary_screen_scrollback_dim_and_live_delta_exact_equivalence() {
        let mut srv = DualTrackTerminal::new(80, 24, DEFAULT_RING_CAPACITY);
        for i in 0..60 {
            let line =
                format!("\x1b[2;38;2;120;200;255mLine {i:03}\x1b[0m \x1b[1;33m你好世界\x1b[0m\r\n");
            srv.process_pty_bytes(line.as_bytes());
        }
        srv.process_pty_bytes(
            b"\x1b]0;my-project\x07\x1b]7;file://localhost/home/lyn/code\x07prompt$ ",
        );

        let snap_seq = srv.seq();
        let snap_vt = srv.build_atomic_snapshot_vt();

        let mut client = vt100::Parser::new(nz(24), nz(80), SERVER_SCROLLBACK_LINES);
        client.process(&snap_vt);
        assert_screens_identical(srv.screen(), client.screen());
        assert_eq!(srv.cwd(), Some("/home/lyn/code"));
        assert_eq!(srv.title(), "my-project");
        assert!(client.screen().scrollback_len() >= 30);

        let live1 = b"ls -la\r\n\x1b[32mCargo.toml\x1b[0m\r\n";
        srv.process_pty_bytes(live1);
        let delta1 = srv.read_ring_from(snap_seq).unwrap();
        client.process(&delta1);
        assert_screens_identical(srv.screen(), client.screen());

        let pre_resize_seq = srv.seq();
        srv.resize(100, 30);
        assert_eq!(srv.last_resize_seq(), pre_resize_seq);
        client.set_size(nz(30), nz(100));
        srv.process_pty_bytes(b"after resize ok!\r\n");
        let delta2 = srv.read_ring_from(pre_resize_seq).unwrap();
        client.process(&delta2);
        assert_screens_identical(srv.screen(), client.screen());
    }

    #[test]
    fn alt_screen_snapshot_preserves_primary_screen_on_exit_and_same_batch_osc8_clear() {
        let mut srv = DualTrackTerminal::new(80, 24, DEFAULT_RING_CAPACITY);
        srv.process_pty_bytes(b"Primary shell output line 1\r\nPrimary line 2\r\n");
        srv.process_pty_bytes(b"\x1b[?1049h\x1b[2J\x1b[1;1HInside VIM");

        // Snapshot taken while inside Alt-Screen must reconstruct primary screen BEFORE `?1049h`!
        let snap = srv.build_atomic_snapshot_vt();
        let mut client = vt100::Parser::new(nz(24), nz(80), SERVER_SCROLLBACK_LINES);
        client.process(&snap);
        assert_screens_identical(srv.screen(), client.screen());
        assert!(client.screen().alternate_screen());

        // When VIM exits (`?1049l`), client restores primary shell output cleanly!
        srv.process_pty_bytes(b"\x1b[?1049l");
        client.process(b"\x1b[?1049l");
        let contents = client.screen().contents();
        assert!(
            contents.contains("Primary shell output line 1"),
            "primary screen must survive cold attach while in alt-screen; got: {contents:?}"
        );

        // Same-batch `CSI 2 J` followed by a fresh OSC 8 link MUST preserve the newly written link!
        srv.process_pty_bytes(
            b"\x1b[2J\x1b[1;1H\x1b]8;;https://nyaterminal.dev/fresh\x1b\\FreshLink\x1b]8;;\x1b\\",
        );
        let snap2 = srv.build_atomic_snapshot_vt();
        assert!(
            String::from_utf8_lossy(&snap2).contains("https://nyaterminal.dev/fresh"),
            "link written after CSI 2J in same batch must not be wiped!"
        );
    }

    #[test]
    fn osc8_compaction_recovers_after_4096_urls() {
        let mut srv = DualTrackTerminal::new(80, 10, DEFAULT_RING_CAPACITY);
        for i in 0..4200usize {
            let chunk = format!(
                "\x1b[2J\x1b[1;1H\x1b]8;;https://example.com/u/{i}\x1b\\L{i}\x1b]8;;\x1b\\"
            );
            srv.process_pty_bytes(chunk.as_bytes());
        }
        let snap = srv.build_atomic_snapshot_vt();
        assert!(
            String::from_utf8_lossy(&snap).contains("https://example.com/u/4199"),
            "mark-and-sweep compaction must keep tracking OSC 8 links past 4096 URLs"
        );
    }

    #[test]
    fn resize_tracking_controller_gen_and_compound_alt_screen_decset() {
        let mut srv = DualTrackTerminal::new(80, 24, DEFAULT_RING_CAPACITY);
        assert_eq!(srv.last_resize_seq(), 0);
        assert!(!srv.has_resize_at_or_after(0));

        // Controller-only gen bump must NOT mutate last_resize_seq
        let gen2 = srv.bump_controller_gen();
        assert_eq!(gen2, 2);
        assert!(!srv.has_resize_at_or_after(0));
        assert!(srv.next_resize_after(0, 1).is_some());

        // Compound DECSET entering alt screen captures primary backup cleanly
        srv.process_pty_bytes(b"Primary before compound\r\n\x1b[?1004;2026;1049;2048hAltText");
        assert!(srv.in_band_resize_enabled());
        assert!(srv.primary_backup_vt.is_some());
        let snap1 = srv.build_atomic_snapshot_vt();
        assert!(String::from_utf8_lossy(&snap1).contains("Primary before compound"));
        assert!(snap1.windows(8).any(|w| w == b"\x1b[?2048h"));

        // Resizing while in alt screen clears stale-width primary_backup_vt and sets last_resize_seq
        let seq_before = srv.seq();
        srv.resize(100, 30);
        assert!(srv.primary_backup_vt.is_none());
        assert!(srv.has_resize_at_or_after(seq_before));
        assert!(!srv.has_resize_at_or_after(seq_before + 1));

        // Non-matching private modes must not be misidentified as alt-screen enter
        assert_eq!(find_alt_screen_enter_offset(b"\x1b[?1049l"), None);
        assert_eq!(find_alt_screen_enter_offset(b"\x1b[?10470h"), None);
        assert_eq!(
            find_alt_screen_enter_offset(b"abc\x1b[?1004;1049hxyz"),
            Some(3)
        );
        assert_eq!(
            find_last_alt_screen_enter_offset(b"\x1b[?47h---\x1b[?2026;1047h"),
            Some(9)
        );
    }
}

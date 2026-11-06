import Foundation

/// VT bytes for a terminal that shows endpoint frames: a port of herdr's `BlitEncoder` (`src/protocol/render_ansi.rs`,
/// v0.9.5) as herdr's own client drives it on unix, so a libghostty surface fed these bytes shows exactly the cells.
///
/// Every frame is one synchronized update (`?2026`): the cursor hidden while cells are painted, only changed cells
/// written, then the cursor placed, shaped and shown, and placed once more after the update for input methods. The
/// encoder remembers what herdr's does between frames: where the cursor last showed and the shape last set. Like herdr's
/// client the surface must have autowrap off before the first frame (`surfaceSetup`); a cell is written beside the
/// last without moving only because nothing wraps.
///
/// Not ported, as only an outer host terminal herdr also controls needs them: the drawn block cursor for hosts without
/// one (`frame_with_drawn_cursor`, `encode_with_suppressed_visible_cursor`), dropping links while the host captures
/// the mouse, and Kitty graphics written after the frame.
struct EndpointVTEncoder: Sendable {
    struct Position: Equatable, Sendable {
        var column: UInt16
        var row: UInt16
    }

    /// What herdr's client sets on its host terminal that these bytes rely on: autowrap off (crossterm's
    /// `DisableLineWrap` in `src/client/terminal_setup.rs`).
    static let surfaceSetup = Data("\u{1B}[?7l".utf8)

    /// `BlitEncoder::last_visible_cursor`: where a hidden cursor is parked when a frame has none.
    private(set) var lastVisibleCursor: Position?
    /// `BlitEncoder::last_cursor_shape`: the DECSCUSR parameter last written, so it is written only when it changes.
    private(set) var lastCursorShape: UInt8 = 0
    /// `BlitEncoder::last_frame.is_some()`: only the very first full frame clears the screen first.
    private(set) var hasPainted = false

    /// Back to a new encoder's state, for a fresh terminal.
    mutating func reset() {
        self = EndpointVTEncoder()
    }

    /// VT bytes that turn a screen showing `previous` into `frame`; everything when `previous` is nil or another size.
    ///
    /// `BlitEncoder::encode`: `previous` nil is herdr's repaint, which redraws every cell without clearing unless this
    /// encoder never painted.
    mutating func encode(_ frame: EndpointFrame, after previous: EndpointFrame?) -> Data {
        let frame = frame.withCompleteCells()
        let prior = previous.flatMap { $0.width == frame.width && $0.height == frame.height ? $0 : nil }
        var out = EndpointVTWriter(capacity: prior == nil ? frame.cells.count * 2 + 64 : 256)
        out.append("\u{1B}[?2026h\u{1B}[?25l\u{1B}]8;;\u{1B}\\")
        let links = EndpointVTWriter.sanitizedLinks(frame)
        if let prior {
            let prior = prior.withCompleteCells()
            let priorLinks = EndpointVTWriter.sanitizedLinks(prior)
            Self.writeChangedCells(frame, links: links, prior: prior, priorLinks: priorLinks, to: &out)
        } else {
            if !hasPainted { out.append("\u{1B}[2J") }
            Self.writeAllCells(frame, links: links, to: &out)
        }
        hasPainted = true
        finish(&out, cursor: frame.cursor, width: frame.width, height: frame.height)
        return Data(out.bytes)
    }

    /// VT bytes for patch rows over `frame`, the frame this encoder last brought the terminal to; nil when herdr's
    /// fast path refuses them and the caller should apply the rows and `encode` the result against `frame` instead.
    ///
    /// `BlitEncoder::encode_patch`: refused for rows outside the frame, rows that overlap, and any linked cell, before
    /// or after. Rows with nothing to change and an unchanged cursor give no bytes at all.
    mutating func encodePatch(
        _ rows: [EndpointPatchRow], cursor: EndpointCursor?, over frame: EndpointFrame
    ) -> Data? {
        guard hasPainted else { return nil }
        let frame = frame.withCompleteCells()
        guard rows.allSatisfy({ Self.patchRowFits($0, frame) }), !Self.patchRowsOverlap(rows) else { return nil }
        if rows.isEmpty && cursor == frame.cursor { return Data() }
        var out = EndpointVTWriter(capacity: 256)
        out.append("\u{1B}[?2026h\u{1B}[?25l\u{1B}]8;;\u{1B}\\")
        Self.writePatchRows(rows, over: frame, to: &out)
        finish(&out, cursor: cursor, width: frame.width, height: frame.height)
        return Data(out.bytes)
    }

    /// The end of herdr's `blit_frame_to_with_cursor_memory_and_clear_policy` and `blit_patch_to`: the cursor placed
    /// while still hidden, then shaped and shown, the update closed, and the place repeated for input methods that do
    /// not watch inside synchronized output (`repeat_ime_anchor_after_sync`, on everywhere but Windows).
    private mutating func finish(
        _ out: inout EndpointVTWriter, cursor: EndpointCursor?, width: UInt16, height: UInt16
    ) {
        let host = Self.hostCursor(cursor, width: width, height: height, lastVisible: lastVisibleCursor)
        if host.visible { lastVisibleCursor = host.position }
        Self.writeHostCursor(host, lastShape: lastCursorShape, to: &out)
        lastCursorShape = host.shape
        out.append("\u{1B}[?2026l")
        Self.writeIMEAnchor(host, to: &out)
    }

    // MARK: Cells

    /// herdr's `write_all_cells`: every cell but those a wide one covers and skipped ones, then a style reset.
    private static func writeAllCells(_ frame: EndpointFrame, links: [[UInt8]?], to out: inout EndpointVTWriter) {
        let width = Int(frame.width)
        for row in 0..<Int(frame.height) {
            var toSkip = 0
            var nextInline: Int?
            for col in 0..<width {
                if toSkip > 0 {
                    toSkip -= 1
                    continue
                }
                let cell = frame.cells[row * width + col]
                if cell.skip {
                    nextInline = nil
                    continue
                }
                out.writeCell(cell, at: nextInline == col ? nil : (col, row), links: links)
                let cellWidth = EndpointCellWidth.of(cell.symbol)
                nextInline = cellWidth == 1 && isASCII(cell.symbol) ? col + 1 : nil
                toSkip = max(cellWidth - 1, 0)
            }
        }
        out.closeLink()
        out.append("\u{1B}[0m")
    }

    /// herdr's `write_changed_cells`: cells that look different, and those right of a cell whose wide symbol grew or
    /// shrank, since the terminal moved or cleared them.
    private static func writeChangedCells(
        _ frame: EndpointFrame, links: [[UInt8]?], prior: EndpointFrame, priorLinks: [[UInt8]?],
        to out: inout EndpointVTWriter
    ) {
        let width = Int(frame.width)
        for row in 0..<Int(frame.height) {
            var walk = RowWalk(row: row, links: links)
            for col in 0..<width {
                let cell = frame.cells[row * width + col]
                let before = prior.cells[row * width + col]
                walk.step(cell, before: before, same: sameLook(cell, links, before, priorLinks), col: col, to: &out)
            }
        }
        out.closeLink()
        if out.wroteStyle { out.append("\u{1B}[0m") }
    }

    /// herdr's `blit_patch_to` body: the diff of `write_changed_cells`, over the patched runs only.
    private static func writePatchRows(_ rows: [EndpointPatchRow], over frame: EndpointFrame,
                                       to out: inout EndpointVTWriter) {
        let width = Int(frame.width)
        for row in rows {
            var walk = RowWalk(row: Int(row.y), links: [])
            for (offset, cell) in row.cells.enumerated() {
                let col = Int(row.x) + offset
                let before = frame.cells[Int(row.y) * width + col]
                let same = cell.symbol == before.symbol && cell.foreground == before.foreground
                    && cell.background == before.background && cell.modifier == before.modifier
                    && cell.hyperlink == before.hyperlink
                walk.step(cell, before: before, same: same, col: col, to: &out)
            }
        }
        out.closeLink()
        if out.wroteStyle { out.append("\u{1B}[0m") }
    }

    /// The per-row state the diff loops share: how many cells the last wide symbol still covers, how far a width
    /// change still forces writes, and where the terminal's cursor is after the last write.
    private struct RowWalk {
        let row: Int
        let links: [[UInt8]?]
        var invalidated = 0
        var toSkip = 0
        var nextInline: Int?

        init(row: Int, links: [[UInt8]?]) {
            self.row = row
            self.links = links
        }

        mutating func step(_ cell: EndpointCell, before: EndpointCell, same: Bool, col: Int,
                           to out: inout EndpointVTWriter) {
            let cellWidth = EndpointCellWidth.of(cell.symbol)
            if !cell.skip && (!same || invalidated > 0) && toSkip == 0 {
                let move = nextInline != col || invalidated > 0
                out.writeCell(cell, at: move ? (col, row) : nil, links: links)
                nextInline = cellWidth == 1 && EndpointVTEncoder.isASCII(cell.symbol) ? col + 1 : nil
            }
            // Set, not counted down, as herdr does.
            toSkip = max(cellWidth - 1, 0)
            let affected = max(cellWidth, EndpointCellWidth.of(before.symbol))
            invalidated = max(max(affected, invalidated) - 1, 0)
        }
    }

    /// herdr's `cells_visually_equal`: links compare by what they open, not by index.
    private static func sameLook(
        _ cell: EndpointCell, _ links: [[UInt8]?], _ before: EndpointCell, _ priorLinks: [[UInt8]?]
    ) -> Bool {
        guard cell.symbol == before.symbol, cell.foreground == before.foreground,
              cell.background == before.background, cell.modifier == before.modifier else { return false }
        if cell.hyperlink == nil && before.hyperlink == nil { return true }
        return EndpointVTWriter.link(of: cell, in: links) == EndpointVTWriter.link(of: before, in: priorLinks)
    }

    static func isASCII(_ symbol: String) -> Bool {
        symbol.utf8.allSatisfy { $0 < 0x80 }
    }

    // MARK: Patch checks

    /// herdr's `patch_row_fits`: inside the frame, and no link in the row or under it.
    private static func patchRowFits(_ row: EndpointPatchRow, _ frame: EndpointFrame) -> Bool {
        guard row.cells.count <= Int(UInt16.max), Int(row.y) < Int(frame.height),
              Int(row.x) + row.cells.count <= Int(frame.width),
              row.cells.allSatisfy({ $0.hyperlink == nil }) else { return false }
        let start = Int(row.y) * Int(frame.width) + Int(row.x)
        return frame.cells[start..<start + row.cells.count].allSatisfy { $0.hyperlink == nil }
    }

    /// herdr's `patch_rows_overlap`.
    private static func patchRowsOverlap(_ rows: [EndpointPatchRow]) -> Bool {
        guard rows.count > 1 else { return false }
        let spans = rows.map { (y: Int($0.y), x: Int($0.x), end: min(Int($0.x) + $0.cells.count, Int(UInt16.max))) }
            .sorted { ($0.y, $0.x, $0.end) < ($1.y, $1.x, $1.end) }
        return zip(spans, spans.dropFirst()).contains { $0.y == $1.y && $1.x < $0.end }
    }
}

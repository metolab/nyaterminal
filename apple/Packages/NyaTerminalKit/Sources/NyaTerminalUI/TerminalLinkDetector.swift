import CoreGraphics
import Foundation

/// Inclusive cell range on a single viewport row (0-based row and column).
public struct TerminalCellSpan: Equatable, Sendable {
    public let row: Int
    public let startColumn: Int
    public let endColumn: Int

    public init(row: Int, startColumn: Int, endColumn: Int) {
        self.row = row
        self.startColumn = startColumn
        self.endColumn = endColumn
    }

    public func contains(column: Int, row: Int) -> Bool {
        self.row == row && column >= startColumn && column <= endColumn
    }
}

/// A link detected at a viewport cell, along with all per-row cell spans it covers
/// (including multi-line soft-wrapped, hard-wrapped, and OSC 8 hyperlinks).
public struct TerminalDetectedLink: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        /// Confirmed by Ghostty's cell-level link engine (OSC 8 or Ghostty URL matcher).
        case ghostty
        /// Matched from viewport text (hard-wrapped TUI URLs or mouse-captured fallback).
        case plainText
    }

    public let url: String
    /// Per-row inclusive spans ordered from top row to bottom row.
    public let spans: [TerminalCellSpan]
    public let source: Source

    public init(url: String, spans: [TerminalCellSpan], source: Source) {
        self.url = url
        self.spans = spans
        self.source = source
    }

    public var isWebURL: Bool {
        let lower = url.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }

    public var isMailtoURL: Bool {
        url.lowercased().hasPrefix("mailto:")
    }

    public var isExternalURL: Bool {
        isWebURL || isMailtoURL
    }

    public var parsedWebURL: URL? {
        guard isWebURL else { return nil }
        return URL(string: url)
            ?? TerminalLinkDetector.percentEncodeIRI(url).flatMap(URL.init(string:))
    }

    /// Clean, human-readable header title for context menus.
    public var menuTitle: String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 140 {
            return trimmed
        }
        let prefix = trimmed.prefix(90)
        let suffix = trimmed.suffix(42)
        return "\(prefix)…\(suffix)"
    }
}

/// Pure, cross-platform viewport grid geometry (in view points) for mapping cells <-> rects.
public struct TerminalViewportGridGeometry: Equatable, Sendable {
    public let columns: Int
    public let rows: Int
    public let origin: CGPoint
    public let cellSize: CGSize

    public init?(columns: Int, rows: Int, origin: CGPoint, cellSize: CGSize) {
        guard columns > 0, rows > 0, cellSize.width > 0, cellSize.height > 0 else {
            return nil
        }
        self.columns = columns
        self.rows = rows
        self.origin = origin
        self.cellSize = cellSize
    }

    public func rect(forColumn column: Int, row: Int) -> CGRect {
        CGRect(
            x: origin.x + CGFloat(column) * cellSize.width,
            y: origin.y + CGFloat(row) * cellSize.height,
            width: cellSize.width,
            height: cellSize.height
        )
    }

    public func center(forColumn column: Int, row: Int) -> CGPoint {
        let r = rect(forColumn: column, row: row)
        return CGPoint(x: r.midX, y: r.midY)
    }

    public func rect(for span: TerminalCellSpan) -> CGRect {
        let start = rect(forColumn: span.startColumn, row: span.row)
        let end = rect(forColumn: span.endColumn, row: span.row)
        return start.union(end)
    }

    /// Per-row highlight rectangles with Safari-like pill padding, clamped to `bounds`.
    public func highlightRects(
        for spans: [TerminalCellSpan],
        in bounds: CGRect,
        horizontalPadding: CGFloat = 4,
        verticalPadding: CGFloat = 2
    ) -> [CGRect] {
        spans.compactMap { span in
            let raw = rect(for: span).insetBy(dx: -horizontalPadding, dy: -verticalPadding)
            let clamped = raw.intersection(bounds)
            return clamped.isNull || clamped.isEmpty ? nil : clamped
        }
    }
}

/// Detects links (OSC 8, soft-wrapped plain URLs, and hard-wrapped TUI URLs) at a terminal
/// viewport cell and computes all per-row spans they occupy.
public enum TerminalLinkDetector {
    private static let maxWrapScanRows = 10
    private static let verticalBorderChars: Set<Character> = ["│", "┃", "║", "┆", "┇", "┊", "┋", "▏", "▕"]
    private static let urlSchemes = ["https://", "http://", "file://"]
    private static let urlSchemeBytes: [[UInt8]] = [
        Array("https://".utf8),
        Array("http://".utf8),
        Array("file://".utf8),
    ]
    private static let nonURLUnicodePunctuation: Set<UInt32> = [
        0x3000, 0x3001, 0x3002, 0x3008, 0x3009, 0x300A, 0x300B, 0x300C, 0x300D,
        0x300E, 0x300F, 0x3010, 0x3011, 0x3014, 0x3015, 0xFF01, 0xFF08, 0xFF09,
        0xFF0C, 0xFF1A, 0xFF1B, 0xFF1F, 0xFF3B, 0xFF3D, 0xFF5B, 0xFF5D,
        0x2018, 0x2019, 0x201C, 0x201D, 0x2026,
    ]

    /// Lazily-sliced window covering only `row ± maxWrapScanRows` so long viewports never
    /// allocate or index rows outside the scan window.
    private struct IndexedRowWindow {
        let baseRow: Int
        let totalRowCount: Int
        let rows: [IndexedRow]

        init(viewportLines: [String], aroundRow row: Int, maxColumns: Int) {
            self.totalRowCount = viewportLines.count
            guard !viewportLines.isEmpty else {
                self.baseRow = 0
                self.rows = []
                return
            }
            let lo = max(0, row - TerminalLinkDetector.maxWrapScanRows)
            let hi = min(viewportLines.count - 1, row + TerminalLinkDetector.maxWrapScanRows)
            self.baseRow = lo
            if lo <= hi {
                var slice: [IndexedRow] = []
                slice.reserveCapacity(hi - lo + 1)
                for r in lo...hi {
                    slice.append(TerminalLinkDetector.indexedRow(viewportLines[r], maxColumns: maxColumns))
                }
                self.rows = slice
            } else {
                self.rows = []
            }
        }

        subscript(_ absoluteRow: Int) -> IndexedRow? {
            let idx = absoluteRow - baseRow
            guard idx >= 0, idx < rows.count else { return nil }
            return rows[idx]
        }

        var startRow: Int { baseRow }
        var endRow: Int { baseRow + rows.count - 1 }
    }

    /// Primary entry point combining Ghostty's authoritative cell-level probe (OSC 8 + soft-wrap)
    /// with plain-text viewport URL detection (hard-wrapped TUI URLs & mouse-captured fallback).
    public static func detect(
        atColumn col: Int,
        row: Int,
        columns: Int,
        rows: Int,
        viewportLines: [String],
        probeGhosttyCell: ((_ col: Int, _ row: Int) -> String?)?
    ) -> TerminalDetectedLink? {
        guard col >= 0, col < columns, row >= 0, row < rows else {
            return nil
        }

        let parsedWindow = IndexedRowWindow(viewportLines: viewportLines, aroundRow: row, maxColumns: columns)

        if let probe = probeGhosttyCell,
           let ghosttyMatch = detectFromGhostty(
               atColumn: col,
               row: row,
               columns: columns,
               rows: rows,
               parsedRows: parsedWindow,
               probe: probe
           )
        {
            // If Ghostty matched a plain-text URL (i.e. visible text matches the URL rather than
            // an OSC 8 anchor with custom label) and a TUI hard-wrapped its tail onto the next row,
            // seamlessly upgrade to the complete hard-wrapped URL and spans.
            if ghosttyMatch.isWebURL,
               let textMatch = detectInParsedRows(
                   atColumn: col,
                   row: row,
                   columns: columns,
                   parsedRows: parsedWindow
               ),
               textMatch.url.count > ghosttyMatch.url.count,
               textMatch.url.hasPrefix(ghosttyMatch.url)
            {
                let visibleJoined = extractJoinedText(spans: ghosttyMatch.spans, parsedRows: parsedWindow)
                if visibleJoined == ghosttyMatch.url {
                    return TerminalDetectedLink(
                        url: textMatch.url,
                        spans: textMatch.spans,
                        source: .ghostty
                    )
                }
            }
            return ghosttyMatch
        }

        return detectInParsedRows(
            atColumn: col,
            row: row,
            columns: columns,
            parsedRows: parsedWindow
        )
    }

    /// Pure viewport-text URL detector supporting single-line, soft-wrapped, and hard-wrapped
    /// (including TUI-indented / box-bordered) URLs.
    public static func detectInViewportText(
        atColumn col: Int,
        row: Int,
        columns: Int,
        viewportLines: [String]
    ) -> TerminalDetectedLink? {
        guard col >= 0, col < columns, row >= 0, row < viewportLines.count else {
            return nil
        }
        let parsedWindow = IndexedRowWindow(viewportLines: viewportLines, aroundRow: row, maxColumns: columns)
        return detectInParsedRows(
            atColumn: col,
            row: row,
            columns: columns,
            parsedRows: parsedWindow
        )
    }

    // MARK: - Ghostty Cell-Level Probing

    private static func detectFromGhostty(
        atColumn col: Int,
        row: Int,
        columns: Int,
        rows: Int,
        parsedRows: IndexedRowWindow,
        probe: (_ col: Int, _ row: Int) -> String?
    ) -> TerminalDetectedLink? {
        guard let rawURL = probe(col, row)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURL.isEmpty
        else {
            return nil
        }

        // Cache cell probes so we never probe the same cell twice.
        var cache: [Int: String?] = [row * columns + col: rawURL]
        func cachedProbe(_ c: Int, _ r: Int) -> String? {
            guard c >= 0, c < columns, r >= 0, r < rows else { return nil }
            let key = r * columns + c
            if let existing = cache[key] {
                return existing
            }
            let val = probe(c, r)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = (val?.isEmpty == false) ? val : nil
            cache[key] = normalized
            return normalized
        }

        // 1. Expand horizontally on the touched row.
        var left = col
        while left > 0, cachedProbe(left - 1, row) == rawURL {
            left -= 1
        }
        var right = col
        while right + 1 < columns, cachedProbe(right + 1, row) == rawURL {
            right += 1
        }
        var spans: [TerminalCellSpan] = [
            TerminalCellSpan(row: row, startColumn: left, endColumn: right),
        ]

        // 2. Expand upward onto preceding wrapped rows.
        var curRow = row - 1
        let minRow = max(0, row - maxWrapScanRows)
        while curRow >= minRow {
            let below = spans[0]
            guard canContinueUpward(
                belowSpan: below,
                belowRow: rowInfo(parsedRows, below.row),
                columns: columns
            ) else {
                break
            }
            guard let upper = findContiguousSpanOnRow(
                curRow,
                targetURL: rawURL,
                preferFromRight: true,
                columns: columns,
                rowInfo: rowInfo(parsedRows, curRow),
                probe: cachedProbe
            ) else {
                break
            }
            guard canBridge(
                upperSpan: upper,
                upperRow: rowInfo(parsedRows, curRow),
                lowerSpan: below,
                lowerRow: rowInfo(parsedRows, below.row),
                columns: columns
            ) else {
                break
            }
            spans.insert(upper, at: 0)
            curRow -= 1
        }

        // 3. Expand downward onto following wrapped rows.
        curRow = row + 1
        let maxRow = min(rows - 1, row + maxWrapScanRows)
        while curRow <= maxRow {
            let above = spans[spans.count - 1]
            guard canContinueDownward(
                aboveSpan: above,
                aboveRow: rowInfo(parsedRows, above.row),
                columns: columns
            ) else {
                break
            }
            guard let lower = findContiguousSpanOnRow(
                curRow,
                targetURL: rawURL,
                preferFromRight: false,
                columns: columns,
                rowInfo: rowInfo(parsedRows, curRow),
                probe: cachedProbe
            ) else {
                break
            }
            guard canBridge(
                upperSpan: above,
                upperRow: rowInfo(parsedRows, above.row),
                lowerSpan: lower,
                lowerRow: rowInfo(parsedRows, curRow),
                columns: columns
            ) else {
                break
            }
            spans.append(lower)
            curRow += 1
        }

        return TerminalDetectedLink(url: rawURL, spans: spans, source: .ghostty)
    }

    private static func findContiguousSpanOnRow(
        _ row: Int,
        targetURL: String,
        preferFromRight: Bool,
        columns: Int,
        rowInfo: IndexedRow?,
        probe: (_ col: Int, _ row: Int) -> String?
    ) -> TerminalCellSpan? {
        if preferFromRight {
            // Start from rightmost content column (or columns - 1) so soft-wrap hits on probe #1.
            let rightBound = rowInfo?.rightmostContentColumn ?? (columns - 1)
            let candidates = rightBound < columns - 1
                ? [columns - 1, rightBound, max(0, rightBound - 1)]
                : [columns - 1, max(0, columns - 2)]
            var anchor: Int?
            for c in candidates where c >= 0 && c < columns {
                if probe(c, row) == targetURL {
                    anchor = c
                    break
                }
            }
            guard let hit = anchor else { return nil }
            var start = hit
            while start > 0, probe(start - 1, row) == targetURL {
                start -= 1
            }
            var end = hit
            while end + 1 < columns, probe(end + 1, row) == targetURL {
                end += 1
            }
            return TerminalCellSpan(row: row, startColumn: start, endColumn: end)
        } else {
            let leftBound = rowInfo?.leftmostContentColumn ?? 0
            let candidates = leftBound > 0 ? [0, leftBound] : [0]
            var anchor: Int?
            for c in candidates where c >= 0 && c < columns {
                if probe(c, row) == targetURL {
                    anchor = c
                    break
                }
            }
            guard let hit = anchor else { return nil }
            var start = hit
            while start > 0, probe(start - 1, row) == targetURL {
                start -= 1
            }
            var end = hit
            while end + 1 < columns, probe(end + 1, row) == targetURL {
                end += 1
            }
            return TerminalCellSpan(row: row, startColumn: start, endColumn: end)
        }
    }

    private static func canContinueUpward(
        belowSpan: TerminalCellSpan,
        belowRow: IndexedRow?,
        columns: Int
    ) -> Bool {
        if belowSpan.startColumn == 0 {
            return true
        }
        guard let belowRow else { return false }
        // Only spaces or vertical box borders may precede the span on the lower row.
        guard belowRow.isOnlyPaddingOrBorder(in: 0..<belowSpan.startColumn) else {
            return false
        }
        // Do not bridge upward if the lower row itself starts a brand-new URL scheme.
        let lowerText = belowRow.text(in: belowSpan.startColumn...belowSpan.endColumn).lowercased()
        return !urlSchemes.contains(where: { lowerText.hasPrefix($0) })
    }

    private static func canContinueDownward(
        aboveSpan: TerminalCellSpan,
        aboveRow: IndexedRow?,
        columns: Int
    ) -> Bool {
        if aboveSpan.endColumn >= columns - 2 {
            return true
        }
        guard let aboveRow else { return false }
        return aboveRow.isOnlyPaddingOrBorder(in: (aboveSpan.endColumn + 1)..<columns)
    }

    private static func canBridge(
        upperSpan: TerminalCellSpan,
        upperRow: IndexedRow?,
        lowerSpan: TerminalCellSpan,
        lowerRow: IndexedRow?,
        columns: Int
    ) -> Bool {
        // Standard soft-wrap across the terminal edge.
        if upperSpan.endColumn >= columns - 2 && lowerSpan.startColumn == 0 {
            return true
        }
        // TUI-indented or boxed multi-line wrap (e.g. `│  link text  │`).
        guard let upperRow, let lowerRow else { return false }
        guard upperRow.isOnlyPaddingOrBorder(in: (upperSpan.endColumn + 1)..<columns),
              lowerRow.isOnlyPaddingOrBorder(in: 0..<lowerSpan.startColumn)
        else {
            return false
        }
        let lowerText = lowerRow.text(in: lowerSpan.startColumn...lowerSpan.endColumn).lowercased()
        if urlSchemes.contains(where: { lowerText.hasPrefix($0) }) {
            return false
        }
        // Prevent merging two short identical links stacked in a list (e.g., two 4-col "Docs" lines).
        let rightEdge = upperRow.rightBorderColumn.map { $0 - 1 } ?? (columns - 1)
        let reachedRightMargin = upperSpan.endColumn >= max(0, rightEdge - 5)
            || upperSpan.endColumn >= lowerSpan.endColumn
        return reachedRightMargin && (upperSpan.endColumn - upperSpan.startColumn + 1) >= 4
    }

    // MARK: - Viewport Plain-Text URL Detection (Single, Soft-Wrap & Hard-Wrap)

    private static func detectInParsedRows(
        atColumn col: Int,
        row: Int,
        columns: Int,
        parsedRows: IndexedRowWindow
    ) -> TerminalDetectedLink? {
        guard parsedRows[row] != nil else { return nil }
        let startRow = max(parsedRows.startRow, row - maxWrapScanRows)
        let endRow = min(parsedRows.endRow, row + maxWrapScanRows)

        var r = startRow
        while r <= endRow {
            guard let line = parsedRows[r] else {
                r += 1
                continue
            }
            let candidates = findURLStarts(in: line)
            for startIdx in candidates {
                guard let match = extractWrappedURL(
                    startingAtRow: r,
                    cellIndex: startIdx,
                    columns: columns,
                    parsedRows: parsedRows
                ) else {
                    continue
                }
                if match.spans.contains(where: { $0.contains(column: col, row: row) }) {
                    return match
                }
            }
            r += 1
        }
        return nil
    }

    private static func findURLStarts(in row: IndexedRow) -> [Int] {
        var starts: [Int] = []
        let cells = row.cells
        let count = cells.count
        var i = 0
        while i < count {
            if matchesScheme(in: cells, at: i) {
                starts.append(i)
                i += 7
            } else {
                i += 1
            }
        }
        return starts
    }

    /// Zero-allocation ASCII case-insensitive scheme matcher.
    private static func matchesScheme(in cells: [IndexedCell], at index: Int) -> Bool {
        for schemeBytes in urlSchemeBytes {
            guard index + schemeBytes.count <= cells.count else { continue }
            var ok = true
            for offset in 0..<schemeBytes.count {
                let ch = cells[index + offset].char
                guard let scalar = ch.unicodeScalars.first,
                      ch.unicodeScalars.count == 1,
                      scalar.isASCII
                else {
                    ok = false
                    break
                }
                let raw = UInt8(scalar.value)
                let lowered = (raw >= 0x41 && raw <= 0x5A) ? (raw &+ 32) : raw
                if lowered != schemeBytes[offset] {
                    ok = false
                    break
                }
            }
            if ok {
                return true
            }
        }
        return false
    }

    private static func extractWrappedURL(
        startingAtRow startRow: Int,
        cellIndex startCellIndex: Int,
        columns: Int,
        parsedRows: IndexedRowWindow
    ) -> TerminalDetectedLink? {
        struct Piece {
            let row: Int
            let char: Character
            let colStart: Int
            let colEnd: Int
        }

        guard let firstRow = parsedRows[startRow] else { return nil }
        let urlStartCol = firstRow.cells[startCellIndex].colStart
        let leftBorderCol = firstRow.leftBorderColumn(before: urlStartCol)
        let rightBorderCol = firstRow.rightBorderColumn(after: urlStartCol)
        let contentRightLimit = rightBorderCol ?? columns

        var pieces: [Piece] = []
        var curRow = startRow
        var curCellIdx = startCellIndex
        var consumedRows = 0

        while let rowObj = parsedRows[curRow], consumedRows < maxWrapScanRows {
            let cells = rowObj.cells
            var i = curCellIdx
            var rowEndCol = -1
            var stoppedAtBoundary = false

            while i < cells.count {
                let cell = cells[i]
                if cell.colStart >= contentRightLimit {
                    stoppedAtBoundary = true
                    break
                }
                if !isURLCharacter(cell.char) {
                    break
                }
                pieces.append(Piece(row: curRow, char: cell.char, colStart: cell.colStart, colEnd: cell.colEnd))
                rowEndCol = cell.colEnd
                i += 1
            }

            if i == cells.count {
                stoppedAtBoundary = true
            }

            // Check whether this row's URL fragment reached the wrap edge and continues on curRow + 1.
            guard rowEndCol >= 0, let nextRow = parsedRows[curRow + 1] else { break }

            let trailingClear: Bool
            if stoppedAtBoundary {
                trailingClear = true
            } else {
                trailingClear = rowObj.isOnlyPaddingOrBorder(in: (rowEndCol + 1)..<contentRightLimit)
            }

            let reachedWrapEdge: Bool
            let touchedExactEdge: Bool
            if let rightBorder = rightBorderCol {
                reachedWrapEdge = rowEndCol >= max(0, rightBorder - 3)
                touchedExactEdge = rowEndCol >= max(0, rightBorder - 2)
            } else {
                let wrapThreshold = columns >= 30 ? (columns - 4) : (columns - 2)
                reachedWrapEdge = rowEndCol >= max(0, wrapThreshold)
                touchedExactEdge = rowEndCol >= max(0, columns - 1)
            }

            guard trailingClear && reachedWrapEdge else { break }

            // Inspect the next row to see if it cleanly continues the URL.
            guard let nextStartIdx = continuationStartCellIndex(
                in: nextRow,
                leftBorderCol: leftBorderCol,
                contentRightLimit: contentRightLimit,
                previousEndedWithEquals: pieces.last?.char == "=",
                touchedExactEdge: touchedExactEdge
            ) else {
                break
            }

            curRow += 1
            curCellIdx = nextStartIdx
            consumedRows += 1
        }

        // Trim trailing sentence punctuation and unbalanced closing brackets.
        trimTrailingNonURLPieces(&pieces, charOf: \.char)
        guard !pieces.isEmpty else { return nil }

        let rawURL = String(pieces.map(\.char))
        guard isValidExtractedURL(rawURL) else { return nil }

        // Group pieces into ordered per-row TerminalCellSpan entries.
        var spans: [TerminalCellSpan] = []
        for piece in pieces {
            if let last = spans.last, last.row == piece.row {
                spans[spans.count - 1] = TerminalCellSpan(
                    row: last.row,
                    startColumn: min(last.startColumn, piece.colStart),
                    endColumn: max(last.endColumn, piece.colEnd)
                )
            } else {
                spans.append(
                    TerminalCellSpan(row: piece.row, startColumn: piece.colStart, endColumn: piece.colEnd)
                )
            }
        }

        return TerminalDetectedLink(url: rawURL, spans: spans, source: .plainText)
    }

    private static func continuationStartCellIndex(
        in nextRow: IndexedRow,
        leftBorderCol: Int?,
        contentRightLimit: Int,
        previousEndedWithEquals: Bool,
        touchedExactEdge: Bool
    ) -> Int? {
        let cells = nextRow.cells
        var idx = 0

        if let leftBorder = leftBorderCol {
            // Require a matching vertical border at the same column on the continuation row.
            while idx < cells.count && cells[idx].colStart < leftBorder {
                idx += 1
            }
            guard idx < cells.count,
                  cells[idx].colStart == leftBorder,
                  verticalBorderChars.contains(cells[idx].char)
            else {
                return nil
            }
            idx += 1
            // Allow modest inner gutter spaces after the left border (e.g. `│  continuation`).
            var skippedSpaces = 0
            while idx < cells.count && cells[idx].char == " " && skippedSpaces < 6 {
                idx += 1
                skippedSpaces += 1
            }
        } else {
            // Allow leading spaces for TUI-indented paragraphs (e.g. 2-6 spaces in Ink/Claude Code).
            var skippedSpaces = 0
            while idx < cells.count && cells[idx].char == " " && skippedSpaces < 8 {
                idx += 1
                skippedSpaces += 1
            }
        }

        guard idx < cells.count else { return nil }
        let first = cells[idx]
        guard first.colStart < contentRightLimit else { return nil }
        guard isURLCharacter(first.char) else { return nil }

        // Do not join if the next line begins a new URL scheme (unless immediately after `=` in a query param).
        if !previousEndedWithEquals && matchesScheme(in: cells, at: idx) {
            return nil
        }
        // Do not join obvious list markers / shell prompts (`- foo`, `* foo`, `$ foo`, `# foo`, `> foo`).
        if ["-", "*", "$", "#", ">", "+"].contains(first.char),
           idx + 1 < cells.count,
           cells[idx + 1].char == " "
        {
            return nil
        }

        // Tighten hard-wrap prose rejection: when a line did NOT soft-wrap at the exact right edge,
        // reject joining a fresh capitalized English prose sentence (e.g., "Press Enter to continue").
        if !touchedExactEdge,
           let scalar = first.char.unicodeScalars.first,
           scalar.isASCII,
           scalar.value >= 0x41 && scalar.value <= 0x5A
        {
            var tokenEnd = idx
            var hasURLDelimiter = false
            while tokenEnd < cells.count, cells[tokenEnd].colStart < contentRightLimit, cells[tokenEnd].char != " " {
                let c = cells[tokenEnd].char
                if "/?&#=%-_.:~".contains(c) {
                    hasURLDelimiter = true
                    break
                }
                tokenEnd += 1
            }
            let followedBySpace = tokenEnd < cells.count && cells[tokenEnd].char == " "
            if !hasURLDelimiter && followedBySpace {
                return nil
            }
        }

        return idx
    }

    private static func isURLCharacter(_ ch: Character) -> Bool {
        guard !verticalBorderChars.contains(ch) else { return false }
        for scalar in ch.unicodeScalars {
            let v = scalar.value
            // Reject controls, whitespace, BiDi overrides/isolates, zero-width formatters, and fullwidth punctuation.
            if v <= 0x20 || (v >= 0x7F && v <= 0x9F)
                || v == 0x00AD || v == 0x061C
                || (v >= 0x200B && v <= 0x200F)
                || (v >= 0x202A && v <= 0x202E)
                || v == 0x2060
                || (v >= 0x2066 && v <= 0x2069)
                || v == 0xFEFF
                || nonURLUnicodePunctuation.contains(v)
            {
                return false
            }
            if scalar.isASCII {
                switch v {
                case 0x22, 0x27, 0x3C, 0x3E, 0x60, 0x7B, 0x7C, 0x7D, 0x5C, 0x5E:
                    return false
                default:
                    break
                }
            }
        }
        return !ch.unicodeScalars.isEmpty
    }

    private static func trimTrailingNonURLPieces<T>(_ pieces: inout [T], charOf: (T) -> Character) {
        let simpleTrailing: Set<Character> = [".", ",", ";", ":", "!", "?", "'", "\""]
        let matchingPairs: [Character: Character] = [")": "(", "]": "["]

        while let last = pieces.last {
            let ch = charOf(last)
            if simpleTrailing.contains(ch) {
                pieces.removeLast()
                continue
            }
            if let opener = matchingPairs[ch] {
                var openCount = 0
                var closeCount = 0
                for p in pieces {
                    let c = charOf(p)
                    if c == opener { openCount += 1 }
                    else if c == ch { closeCount += 1 }
                }
                if closeCount > openCount {
                    pieces.removeLast()
                    continue
                }
            }
            break
        }
    }

    /// Percent-encodes only non-ASCII UTF-8 bytes so valid URL delimiters (`#`, `?`, `&`, existing `%XX`)
    /// are preserved verbatim without double-encoding.
    public static func percentEncodeIRI(_ raw: String) -> String? {
        var out = ""
        out.reserveCapacity(raw.utf8.count)
        for byte in raw.utf8 {
            if byte < 0x80 {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append(String(format: "%%%02X", byte))
            }
        }
        return out
    }

    private static func isValidExtractedURL(_ raw: String) -> Bool {
        let lower = raw.lowercased()
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") {
            guard let schemeEnd = raw.range(of: "://")?.upperBound else { return false }
            let rest = raw[schemeEnd...]
            let authorityEnd = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
            let hostPart = rest[..<authorityEnd]
            guard !hostPart.isEmpty, !hostPart.hasPrefix(".") else {
                return false
            }
            // Host must be strictly ASCII (Punycode allowed; raw non-ASCII hostnames rejected).
            let hostWithoutPort: Substring
            if hostPart.hasPrefix("[") {
                hostWithoutPort = hostPart
            } else {
                hostWithoutPort = hostPart.split(separator: ":", maxSplits: 1).first ?? hostPart
            }
            guard hostWithoutPort.unicodeScalars.allSatisfy(\.isASCII) else {
                return false
            }
            if hostWithoutPort == "localhost" || hostWithoutPort.contains(".") || hostWithoutPort.hasPrefix("[") {
                return URL(string: raw) != nil
                    || percentEncodeIRI(raw).flatMap(URL.init(string:)) != nil
            }
            return false
        }
        if lower.hasPrefix("file://") {
            return raw.count > "file://".count
        }
        return false
    }

    // MARK: - Indexed Terminal Row & Display Width

    private struct IndexedCell {
        let char: Character
        let colStart: Int
        let colEnd: Int // inclusive
    }

    private struct IndexedRow {
        let cells: [IndexedCell]
        let columns: Int

        var leftmostContentColumn: Int? {
            for cell in cells {
                if cell.char != " " && !verticalBorderChars.contains(cell.char) {
                    return cell.colStart
                }
            }
            return nil
        }

        var rightmostContentColumn: Int? {
            for cell in cells.reversed() {
                if cell.char != " " && !verticalBorderChars.contains(cell.char) {
                    return cell.colEnd
                }
            }
            return nil
        }

        var rightBorderColumn: Int? {
            for cell in cells.reversed() {
                if cell.char == " " { continue }
                return verticalBorderChars.contains(cell.char) ? cell.colStart : nil
            }
            return nil
        }

        func leftBorderColumn(before col: Int) -> Int? {
            var found: Int?
            for cell in cells where cell.colStart < col {
                if verticalBorderChars.contains(cell.char) {
                    found = cell.colStart
                }
            }
            return found
        }

        func rightBorderColumn(after col: Int) -> Int? {
            for cell in cells where cell.colStart > col {
                if verticalBorderChars.contains(cell.char) {
                    return cell.colStart
                }
            }
            return nil
        }

        func isOnlyPaddingOrBorder(in colRange: Range<Int>) -> Bool {
            guard !colRange.isEmpty else { return true }
            for cell in cells {
                if cell.colEnd < colRange.lowerBound { continue }
                if cell.colStart >= colRange.upperBound { break }
                if cell.char != " " && !verticalBorderChars.contains(cell.char) {
                    return false
                }
            }
            return true
        }

        func text(in colRange: ClosedRange<Int>) -> String {
            var out = ""
            for cell in cells {
                if cell.colEnd < colRange.lowerBound { continue }
                if cell.colStart > colRange.upperBound { break }
                out.append(cell.char)
            }
            return out
        }
    }

    private static func rowInfo(_ rows: IndexedRowWindow, _ idx: Int) -> IndexedRow? {
        rows[idx]
    }

    private static func extractJoinedText(spans: [TerminalCellSpan], parsedRows: IndexedRowWindow) -> String {
        var out = ""
        for span in spans {
            if let r = rowInfo(parsedRows, span.row) {
                out.append(r.text(in: span.startColumn...span.endColumn))
            }
        }
        return out
    }

    private static func indexedRow(_ line: String, maxColumns: Int) -> IndexedRow {
        var cells: [IndexedCell] = []
        cells.reserveCapacity(min(line.count, maxColumns))
        var col = 0
        for ch in line {
            let w = displayWidth(of: ch)
            if w == 0 {
                continue
            }
            if col >= maxColumns {
                break
            }
            let endCol = min(maxColumns - 1, col + w - 1)
            cells.append(IndexedCell(char: ch, colStart: col, colEnd: endCol))
            col += w
        }
        return IndexedRow(cells: cells, columns: maxColumns)
    }

    /// Computes terminal cell display width (0, 1, or 2) matching wcwidth/Ghostty conventions.
    public static func displayWidth(of character: Character) -> Int {
        guard let first = character.unicodeScalars.first else { return 0 }
        if first.isASCII {
            let v = first.value
            return (v < 0x20 || v == 0x7F) ? 0 : 1
        }
        // Emoji presentation or multi-scalar ZWJ / variation-selector-16 sequences occupy 2 cells.
        if character.unicodeScalars.contains(where: { $0.value == 0xFE0F }) {
            return 2
        }
        if first.properties.isEmojiPresentation {
            return 2
        }
        let v = first.value
        // Combining marks & zero-width formatters.
        if (0x0300...0x036F).contains(v)
            || (0x1AB0...0x1AFF).contains(v)
            || (0x1DC0...0x1DFF).contains(v)
            || (0x20D0...0x20FF).contains(v)
            || (0xFE20...0xFE2F).contains(v)
            || v == 0x200B || v == 0x200C || v == 0x200D || v == 0xFEFF
        {
            return 0
        }
        // East Asian Wide / Fullwidth ranges (CJK, Hangul, Kana, fullwidth punctuation).
        if (0x1100...0x115F).contains(v)
            || (0x2329...0x232A).contains(v)
            || (0x2E80...0x303E).contains(v)
            || (0x3040...0xA4CF).contains(v)
            || (0xAC00...0xD7A3).contains(v)
            || (0xF900...0xFAFF).contains(v)
            || (0xFE10...0xFE19).contains(v)
            || (0xFE30...0xFE6F).contains(v)
            || (0xFF00...0xFF60).contains(v)
            || (0xFFE0...0xFFE6).contains(v)
            || (0x20000...0x3FFFD).contains(v)
        {
            return 2
        }
        return 1
    }
}

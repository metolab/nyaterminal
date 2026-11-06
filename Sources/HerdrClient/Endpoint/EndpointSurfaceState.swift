import Foundation

/// The surface as this client last had it whole: a full surface, with the patches since written over it. Says which panes each
/// change touched, so that only their terminals are drawn again.
struct EndpointSurfaceState: Sendable {
    private(set) var frame: EndpointFrame?
    private(set) var panes: [String: EndpointPane] = [:]
    /// The panes in the order herdr lists them.
    private(set) var paneOrder: [String] = []
    private(set) var revision: UInt64?

    /// Takes a full surface. Every pane on it changed.
    mutating func take(_ surface: EndpointSurfaceFrame) -> Set<String> {
        frame = surface.frame
        revision = surface.surfaceRevision
        panes = Dictionary(surface.panes.map { ($0.paneID, $0) }, uniquingKeysWith: { _, last in last })
        paneOrder = surface.panes.map(\.paneID)
        return Set(paneOrder)
    }

    /// Writes a patch over the surface it was made against. `nil` when it was made against another one, or cannot apply: the
    /// picture can no longer be trusted, and a full surface is needed.
    mutating func take(_ patch: EndpointSurfacePatch) -> Set<String>? {
        guard var frame, revision == patch.baseSurfaceRevision else { return nil }
        let cursorBefore = frame.cursor
        // Out of the state while it is written, so that its cells are not copied to change a few.
        self.frame = nil
        let applied = frame.apply(patch.rows, cursor: patch.cursor)
        self.frame = frame
        guard applied else { return nil }
        revision = patch.surfaceRevision
        var touched = Set(patch.panes.map(\.paneID))
        for pane in patch.panes where panes[pane.paneID] != nil { panes[pane.paneID] = pane }
        for row in patch.rows {
            for (id, pane) in panes where Self.row(row, touches: pane.innerRect) { touched.insert(id) }
        }
        if cursorBefore != patch.cursor {
            // The cursor leaving one pane is a change there too.
            for (id, pane) in panes where Self.cursor(cursorBefore, isIn: pane.innerRect)
                || Self.cursor(patch.cursor, isIn: pane.innerRect) {
                touched.insert(id)
            }
        }
        return touched
    }

    /// What one pane's terminal shows now, as a frame of its own size. `nil` if the surface does not show it.
    func content(of pane: String) -> EndpointFrame? {
        guard let frame, let rect = panes[pane]?.innerRect, rect.width > 0, rect.height > 0 else { return nil }
        return frame.cropped(to: rect)
    }

    private static func row(_ row: EndpointPatchRow, touches rect: EndpointRect) -> Bool {
        let end = Int(row.x) + row.cells.count
        return row.y >= rect.y && Int(row.y) < Int(rect.y) + Int(rect.height)
            && end > Int(rect.x) && Int(row.x) < Int(rect.x) + Int(rect.width)
    }

    private static func cursor(_ cursor: EndpointCursor?, isIn rect: EndpointRect) -> Bool {
        guard let cursor else { return false }
        return cursor.x >= rect.x && Int(cursor.x) < Int(rect.x) + Int(rect.width)
            && cursor.y >= rect.y && Int(cursor.y) < Int(rect.y) + Int(rect.height)
    }
}

/// A grid size in cells.
struct EndpointGrid: Sendable, Hashable {
    var cols: UInt16
    var rows: UInt16
}

/// Which surface size to ask for, so that each pane shown gets no more cells than its view has, and as close to that as herdr's
/// layout allows. herdr lays the tab out in the surface and draws a border round each pane; a pane's terminal is its inner rect.
/// A pure function of what the panes want and what the last surface gave them, for the tests.
enum EndpointSizing {
    /// A pane's border and scroll bar, as herdr 0.9.5 draws them: a column each side and one more, a row above and below.
    static let defaultChrome = EndpointGrid(cols: 3, rows: 2)

    /// - Parameters:
    ///   - wants: each pane shown, and the grid its view has.
    ///   - current: the size the last surface was laid out at, and its panes.
    static func surface(
        for wants: [String: EndpointGrid], current: (size: EndpointGrid, panes: [String: EndpointPane])?
    ) -> EndpointGrid? {
        guard !wants.isEmpty else { return nil }
        if wants.count == 1, let (id, grid) = wants.first {
            let chrome = current.flatMap { chromeOf($0.panes[id]) } ?? defaultChrome
            return EndpointGrid(cols: grid.cols &+ chrome.cols, rows: grid.rows &+ chrome.rows)
        }
        guard let current, wants.keys.allSatisfy({ current.panes[$0] != nil }) else {
            // Not laid out yet: the largest pane alone, which the next surface corrects from.
            let cols = wants.values.map(\.cols).max() ?? 80
            let rows = wants.values.map(\.rows).max() ?? 24
            return EndpointGrid(cols: cols &+ defaultChrome.cols, rows: rows &+ defaultChrome.rows)
        }
        var cols = Int.max
        var rows = Int.max
        for (id, grid) in wants {
            guard let pane = current.panes[id], pane.rect.width > 0, pane.rect.height > 0 else { continue }
            let chrome = chromeOf(pane) ?? defaultChrome
            // The share of the surface this pane has stays as the surface grows or shrinks: herdr splits by ratio.
            cols = min(cols, Int(current.size.cols) * (Int(grid.cols) + Int(chrome.cols)) / Int(pane.rect.width))
            rows = min(rows, Int(current.size.rows) * (Int(grid.rows) + Int(chrome.rows)) / Int(pane.rect.height))
        }
        guard cols != .max, rows != .max else { return current.size }
        return EndpointGrid(cols: UInt16(clamping: max(cols, 2)), rows: UInt16(clamping: max(rows, 2)))
    }

    /// Whether a pane got more cells than its view has: then its program draws past what can be seen.
    static func overflows(_ wants: [String: EndpointGrid], panes: [String: EndpointPane]) -> (cols: Bool, rows: Bool) {
        var result = (cols: false, rows: false)
        for (id, grid) in wants {
            guard let inner = panes[id]?.innerRect else { continue }
            if inner.width > grid.cols { result.cols = true }
            if inner.height > grid.rows { result.rows = true }
        }
        return result
    }

    private static func chromeOf(_ pane: EndpointPane?) -> EndpointGrid? {
        guard let pane, pane.rect.width >= pane.innerRect.width, pane.rect.height >= pane.innerRect.height else {
            return nil
        }
        return EndpointGrid(
            cols: pane.rect.width - pane.innerRect.width, rows: pane.rect.height - pane.innerRect.height
        )
    }
}

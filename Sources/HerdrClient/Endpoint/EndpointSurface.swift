import Foundation

// What herdr's endpoint protocol (generation 1) draws: one surface per client, the tab it shows laid out at the client's size, with
// each pane's cells inside a border. The names are herdr's types in `src/protocol/wire.rs` at v0.9.5, in the order they are on the
// wire. See docs/BACKENDS.md.

/// One cell, herdr's `CellData`.
struct EndpointCell: Sendable, Hashable {
    /// The grapheme drawn here. Empty for the second half of a wide one.
    var symbol: String
    /// Packed as herdr packs ratatui's `Color`: `0x00_00_00_NN` named (0 reset, 1 to 16 black to white), `0x01_00_00_II` indexed,
    /// `0x02_RR_GG_BB` true colour.
    var foreground: UInt32
    var background: UInt32
    /// ratatui's `Modifier` bits, with the underline style in the top four (`0xF000`).
    var modifier: UInt16
    /// Skipped by a diff: drawn by something else, such as an image.
    var skip: Bool
    /// Index into `EndpointFrame.hyperlinks`.
    var hyperlink: UInt32?

    static let blank = EndpointCell(symbol: " ", foreground: 0, background: 0, modifier: 0, skip: false, hyperlink: nil)
}

/// herdr's `CursorState`. `shape` is a DECSCUSR parameter, 0 for the terminal's default.
struct EndpointCursor: Sendable, Hashable {
    var x: UInt16
    var y: UInt16
    var visible: Bool
    var shape: UInt8
}

/// herdr's `FrameData`: cells in rows, top to bottom.
struct EndpointFrame: Sendable, Hashable {
    var cells: [EndpointCell]
    var width: UInt16
    var height: UInt16
    var cursor: EndpointCursor?
    var hyperlinks: [String]
    /// Kitty graphics bytes to apply after the text. Not drawn by this client.
    var graphics: Data
}

/// herdr's `SurfaceRect`, in the surface's cells.
struct EndpointRect: Sendable, Hashable {
    var x: UInt16
    var y: UInt16
    var width: UInt16
    var height: UInt16
}

/// herdr's `PaneSurfaceScrollMetrics`: where the pane's viewport is in its history.
struct EndpointScrollMetrics: Sendable, Hashable {
    var offsetFromBottom: UInt64
    var maxOffsetFromBottom: UInt64
    var viewportRows: UInt64
}

/// herdr's `PaneSurfacePane`: where one pane is on the surface. `rect` holds its border; `innerRect` is its terminal.
struct EndpointPane: Sendable, Hashable {
    var paneID: String
    var contentRevision: UInt64
    var rect: EndpointRect
    var innerRect: EndpointRect
    var scrollbarRect: EndpointRect?
    var scroll: EndpointScrollMetrics?
    var focused: Bool
    var mouseReporting: Bool
    var sgrPixelMouse: Bool
    var alternateScreenActive: Bool
    var pixelWidth: UInt32
    var pixelHeight: UInt32
}

/// herdr's `PaneSurfaceFrame`: the whole surface. What follows `panes` on the wire (splits, a popup, graphics) is read and kept
/// whole, so a misread shows, but nothing here draws it.
struct EndpointSurfaceFrame: Sendable, Hashable {
    var bootID: String
    var projectionRevision: UInt64
    var surfaceRevision: UInt64
    var frame: EndpointFrame
    var panes: [EndpointPane]
    var splits: [EndpointSplit]
    var popup: EndpointPopup?
    var graphics: EndpointGraphicsScene
}

/// herdr's `PaneSurfacePatchRow`: a run of changed cells on one row, from `x`.
struct EndpointPatchRow: Sendable, Hashable {
    var x: UInt16
    var y: UInt16
    var cells: [EndpointCell]
}

/// herdr's `PaneSurfacePatch`: changes to the surface with revision `baseSurfaceRevision`.
struct EndpointSurfacePatch: Sendable, Hashable {
    var bootID: String
    var projectionRevision: UInt64
    var baseSurfaceRevision: UInt64
    var surfaceRevision: UInt64
    var rows: [EndpointPatchRow]
    /// The panes whose content changed, as they are now.
    var panes: [EndpointPane]
    var cursor: EndpointCursor?
}

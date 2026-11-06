import Foundation

// The parts of a surface this client reads past without drawing: split handles, herdr's popup, and Kitty graphics. Kept whole, in
// herdr's wire order, so that a field read wrong cannot pass for the next one.

/// herdr's `PaneSurfaceSplit`: one draggable split handle.
struct EndpointSplit: Sendable, Hashable {
    enum Direction: UInt32, Sendable, Hashable {
        case horizontal = 0
        case vertical = 1
    }

    var direction: Direction
    var position: UInt16
    var area: EndpointRect
    var hitRect: EndpointRect
    var path: [Bool]
}

/// herdr's `ClientShellPopupSize`.
enum EndpointPopupSize: Sendable, Hashable {
    case cells(UInt16)
    case percent(UInt8)
}

/// herdr's `ClientShellPopupSurface`: a popup terminal over the tab.
struct EndpointPopup: Sendable, Hashable {
    var terminalID: String
    var title: String
    var width: EndpointPopupSize?
    var height: EndpointPopupSize?
    var frame: EndpointFrame
    var mouseReporting: Bool
    var sgrPixelMouse: Bool
    var pixelWidth: UInt32
    var pixelHeight: UInt32
}

/// herdr's `SurfaceGraphicsTarget`.
enum EndpointGraphicsTarget: Sendable, Hashable {
    case pane(paneID: String)
    case popup(terminalID: String)
}

/// herdr's `SurfaceGraphicsSource`.
enum EndpointGraphicsSource: Sendable, Hashable {
    case terminal(target: EndpointGraphicsTarget, imageID: UInt32)
    case paneLayer(paneID: String, layerID: String)
}

/// herdr's `SurfaceGraphicsFormat`.
enum EndpointGraphicsFormat: UInt32, Sendable, Hashable {
    case rgb = 0
    case rgba = 1
    case png = 2
}

/// herdr's `SurfaceGraphicsAssetKey`.
struct EndpointGraphicsAssetKey: Sendable, Hashable {
    var source: EndpointGraphicsSource
    var imageWidth: UInt32
    var imageHeight: UInt32
    var format: EndpointGraphicsFormat
    var dataLength: UInt64
    var dataFingerprint: UInt64
}

/// herdr's `SurfaceGraphicsAsset`.
struct EndpointGraphicsAsset: Sendable, Hashable {
    var key: EndpointGraphicsAssetKey
    var data: Data
}

/// herdr's `SurfaceGraphicsPlacement`.
struct EndpointGraphicsPlacement: Sendable, Hashable {
    var asset: EndpointGraphicsAssetKey
    var logicalPlacementID: UInt32
    var x: UInt16
    var y: UInt16
    var cols: UInt32
    var rows: UInt32
    var sourceX: UInt32
    var sourceY: UInt32
    var sourceWidth: UInt32
    var sourceHeight: UInt32
    var xOffset: UInt32
    var yOffset: UInt32
    var z: Int32
    var scrollbackOffset: UInt32
}

/// herdr's `SurfaceGraphicsScene`.
struct EndpointGraphicsScene: Sendable, Hashable {
    var assets: [EndpointGraphicsAsset] = []
    var placements: [EndpointGraphicsPlacement] = []
    var retainedAssets: [EndpointGraphicsAssetKey] = []
}

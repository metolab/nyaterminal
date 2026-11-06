import Foundation

// Reading the surface types from bincode, field by field in herdr's wire order. Everything is read whole, splits, popup
// and graphics included: bincode does not say where a value ends, so the only way past a field is through it.

extension EndpointCell {
    init(from reader: inout BincodeReader) throws {
        symbol = try reader.string()
        foreground = try reader.u32()
        background = try reader.u32()
        modifier = try reader.u16()
        skip = try reader.bool()
        hyperlink = try reader.option { try $0.u32() }
    }
}

extension EndpointCursor {
    init(from reader: inout BincodeReader) throws {
        x = try reader.u16()
        y = try reader.u16()
        visible = try reader.bool()
        shape = try reader.u8()
    }
}

extension EndpointFrame {
    init(from reader: inout BincodeReader) throws {
        cells = try reader.sequence { try EndpointCell(from: &$0) }
        width = try reader.u16()
        height = try reader.u16()
        cursor = try reader.option { try EndpointCursor(from: &$0) }
        hyperlinks = try reader.sequence { try $0.string() }
        graphics = try reader.bytes()
    }
}

extension EndpointRect {
    init(from reader: inout BincodeReader) throws {
        x = try reader.u16()
        y = try reader.u16()
        width = try reader.u16()
        height = try reader.u16()
    }
}

extension EndpointScrollMetrics {
    init(from reader: inout BincodeReader) throws {
        offsetFromBottom = try reader.u64()
        maxOffsetFromBottom = try reader.u64()
        viewportRows = try reader.u64()
    }
}

extension EndpointPane {
    init(from reader: inout BincodeReader) throws {
        paneID = try reader.string()
        contentRevision = try reader.u64()
        rect = try EndpointRect(from: &reader)
        innerRect = try EndpointRect(from: &reader)
        scrollbarRect = try reader.option { try EndpointRect(from: &$0) }
        scroll = try reader.option { try EndpointScrollMetrics(from: &$0) }
        focused = try reader.bool()
        mouseReporting = try reader.bool()
        sgrPixelMouse = try reader.bool()
        alternateScreenActive = try reader.bool()
        pixelWidth = try reader.u32()
        pixelHeight = try reader.u32()
    }
}

extension EndpointSurfaceFrame {
    init(from reader: inout BincodeReader) throws {
        bootID = try reader.string()
        projectionRevision = try reader.u64()
        surfaceRevision = try reader.u64()
        frame = try EndpointFrame(from: &reader)
        panes = try reader.sequence { try EndpointPane(from: &$0) }
        splits = try reader.sequence { try EndpointSplit(from: &$0) }
        popup = try reader.option { try EndpointPopup(from: &$0) }
        graphics = try EndpointGraphicsScene(from: &reader)
    }
}

extension EndpointPatchRow {
    init(from reader: inout BincodeReader) throws {
        x = try reader.u16()
        y = try reader.u16()
        cells = try reader.sequence { try EndpointCell(from: &$0) }
    }
}

extension EndpointSurfacePatch {
    init(from reader: inout BincodeReader) throws {
        bootID = try reader.string()
        projectionRevision = try reader.u64()
        baseSurfaceRevision = try reader.u64()
        surfaceRevision = try reader.u64()
        rows = try reader.sequence { try EndpointPatchRow(from: &$0) }
        panes = try reader.sequence { try EndpointPane(from: &$0) }
        cursor = try reader.option { try EndpointCursor(from: &$0) }
    }
}

extension EndpointSplit {
    init(from reader: inout BincodeReader) throws {
        let tag = try reader.variant()
        guard let direction = Direction(rawValue: tag) else { throw BincodeError.invalid("split direction \(tag)") }
        self.direction = direction
        position = try reader.u16()
        area = try EndpointRect(from: &reader)
        hitRect = try EndpointRect(from: &reader)
        path = try reader.sequence { try $0.bool() }
    }
}

extension EndpointPopupSize {
    init(from reader: inout BincodeReader) throws {
        switch try reader.variant() {
        case 0: self = .cells(try reader.u16())
        case 1: self = .percent(try reader.u8())
        case let tag: throw BincodeError.invalid("popup size \(tag)")
        }
    }
}

extension EndpointPopup {
    init(from reader: inout BincodeReader) throws {
        terminalID = try reader.string()
        title = try reader.string()
        width = try reader.option { try EndpointPopupSize(from: &$0) }
        height = try reader.option { try EndpointPopupSize(from: &$0) }
        frame = try EndpointFrame(from: &reader)
        mouseReporting = try reader.bool()
        sgrPixelMouse = try reader.bool()
        pixelWidth = try reader.u32()
        pixelHeight = try reader.u32()
    }
}

extension EndpointGraphicsTarget {
    init(from reader: inout BincodeReader) throws {
        switch try reader.variant() {
        case 0: self = .pane(paneID: try reader.string())
        case 1: self = .popup(terminalID: try reader.string())
        case let tag: throw BincodeError.invalid("graphics target \(tag)")
        }
    }
}

extension EndpointGraphicsSource {
    init(from reader: inout BincodeReader) throws {
        switch try reader.variant() {
        case 0: self = .terminal(target: try EndpointGraphicsTarget(from: &reader), imageID: try reader.u32())
        case 1: self = .paneLayer(paneID: try reader.string(), layerID: try reader.string())
        case let tag: throw BincodeError.invalid("graphics source \(tag)")
        }
    }
}

extension EndpointGraphicsAssetKey {
    init(from reader: inout BincodeReader) throws {
        source = try EndpointGraphicsSource(from: &reader)
        imageWidth = try reader.u32()
        imageHeight = try reader.u32()
        let tag = try reader.variant()
        guard let format = EndpointGraphicsFormat(rawValue: tag) else {
            throw BincodeError.invalid("graphics format \(tag)")
        }
        self.format = format
        dataLength = try reader.u64()
        dataFingerprint = try reader.u64()
    }
}

extension EndpointGraphicsAsset {
    init(from reader: inout BincodeReader) throws {
        key = try EndpointGraphicsAssetKey(from: &reader)
        data = try reader.bytes()
    }
}

extension EndpointGraphicsPlacement {
    init(from reader: inout BincodeReader) throws {
        asset = try EndpointGraphicsAssetKey(from: &reader)
        logicalPlacementID = try reader.u32()
        x = try reader.u16()
        y = try reader.u16()
        cols = try reader.u32()
        rows = try reader.u32()
        sourceX = try reader.u32()
        sourceY = try reader.u32()
        sourceWidth = try reader.u32()
        sourceHeight = try reader.u32()
        xOffset = try reader.u32()
        yOffset = try reader.u32()
        z = try reader.i32()
        scrollbackOffset = try reader.u32()
    }
}

extension EndpointGraphicsScene {
    init(from reader: inout BincodeReader) throws {
        assets = try reader.sequence { try EndpointGraphicsAsset(from: &$0) }
        placements = try reader.sequence { try EndpointGraphicsPlacement(from: &$0) }
        retainedAssets = try reader.sequence { try EndpointGraphicsAssetKey(from: &$0) }
    }
}

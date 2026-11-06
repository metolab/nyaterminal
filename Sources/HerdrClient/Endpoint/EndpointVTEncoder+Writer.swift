import Foundation

/// The bytes of one encoded frame and the pen state herdr's blit functions thread through `write_cell`: the last SGR
/// written and the OSC 8 link open. Everything goes into one buffer; no cell allocates.
struct EndpointVTWriter {
    /// A cell's style as `write_cell` compares it: foreground, background, modifier.
    struct Style: Equatable {
        var foreground: UInt32
        var background: UInt32
        var modifier: UInt16
    }

    private(set) var bytes: [UInt8] = []
    private var lastSGR: [UInt8] = []
    private var lastStyle: Style?
    private var activeLink: [UInt8]?
    private var scratch: [UInt8] = []

    init(capacity: Int) {
        bytes.reserveCapacity(capacity)
        scratch.reserveCapacity(64)
    }

    /// Whether any cell was written: herdr's diff and patch paths only reset the style when one was.
    var wroteStyle: Bool { !lastSGR.isEmpty }

    mutating func append(_ text: StaticString) {
        text.withUTF8Buffer { bytes.append(contentsOf: $0) }
    }

    mutating func appendNumber(_ value: Int) {
        Self.appendNumber(value, to: &bytes)
    }

    /// herdr's `write_cursor_position`: CUP, one-based.
    mutating func moveCursor(column: Int, row: Int) {
        append("\u{1B}[")
        appendNumber(row + 1)
        bytes.append(UInt8(ascii: ";"))
        appendNumber(column + 1)
        bytes.append(UInt8(ascii: "H"))
    }

    /// herdr's `write_cell`: position when asked, style when it changed, link when it changed, then the symbol.
    mutating func writeCell(_ cell: EndpointCell, at position: (column: Int, row: Int)?, links: [[UInt8]?]) {
        if cell.skip { return }
        if let position { moveCursor(column: position.column, row: position.row) }
        let style = Style(foreground: cell.foreground, background: cell.background, modifier: cell.modifier)
        if lastStyle != style {
            scratch.removeAll(keepingCapacity: true)
            Self.appendSGR(style, to: &scratch)
            if scratch != lastSGR {
                bytes.append(contentsOf: scratch)
                swap(&scratch, &lastSGR)
            }
            lastStyle = style
        }
        setLink(Self.link(of: cell, in: links))
        bytes.append(contentsOf: cell.symbol.utf8)
    }

    /// herdr's `write_hyperlink_if_changed`.
    private mutating func setLink(_ requested: [UInt8]?) {
        if activeLink == requested { return }
        if activeLink != nil { append("\u{1B}]8;;\u{1B}\\") }
        activeLink = requested
        if let requested {
            append("\u{1B}]8;;")
            bytes.append(contentsOf: requested)
            append("\u{1B}\\")
        }
    }

    /// herdr's `close_hyperlink`.
    mutating func closeLink() {
        if activeLink != nil {
            activeLink = nil
            append("\u{1B}]8;;\u{1B}\\")
        }
    }

    /// The sanitised link of a cell: herdr's `sanitized_cell_hyperlink_uri`.
    static func link(of cell: EndpointCell, in links: [[UInt8]?]) -> [UInt8]? {
        guard let index = cell.hyperlink, index < links.count else { return nil }
        return links[Int(index)]
    }

    /// herdr's `sanitized_frame_hyperlinks`: each URI without control characters, nil when nothing is left. A URI
    /// that could end the OSC 8 sequence early would let a pane write escapes of its own.
    static func sanitizedLinks(_ frame: EndpointFrame) -> [[UInt8]?] {
        frame.hyperlinks.map { uri in
            var kept = String.UnicodeScalarView()
            // Rust's `char::is_control` is general category Cc: C0, DEL and C1.
            kept.append(contentsOf: uri.unicodeScalars.filter { $0.value >= 0x20 && !(0x7F...0x9F).contains($0.value) })
            return kept.isEmpty ? nil : Array(String(kept).utf8)
        }
    }

    // MARK: SGR

    /// herdr's `build_sgr`: a full reset, then the modifiers, foreground and background.
    static func appendSGR(_ style: Style, to out: inout [UInt8]) {
        out.append(contentsOf: [0x1B, UInt8(ascii: "["), UInt8(ascii: "0")])
        appendModifiers(style.modifier, to: &out)
        out.append(UInt8(ascii: ";"))
        appendColor(style.foreground, base: 30, bright: 90, extended: 38, to: &out)
        out.append(UInt8(ascii: ";"))
        appendColor(style.background, base: 40, bright: 100, extended: 48, to: &out)
        out.append(UInt8(ascii: "m"))
    }

    /// herdr's `modifier_to_sgr_parts`: ratatui's modifier bits, the underline style from the top four bits.
    private static func appendModifiers(_ modifier: UInt16, to out: inout [UInt8]) {
        let parts: [(bit: UInt16, sgr: StaticString)] = [
            (1 << 0, ";1"), (1 << 1, ";2"), (1 << 2, ";3"), (1 << 3, ""), (1 << 4, ";5"), (1 << 5, ";6"),
            (1 << 6, ";7"), (1 << 7, ";8"), (1 << 8, ";9")
        ]
        for part in parts where modifier & part.bit != 0 {
            if part.bit == 1 << 3 {
                let underline: StaticString = switch modifier >> 12 {
                case 2: ";4:2"
                case 3: ";4:3"
                case 4: ";4:4"
                case 5: ";4:5"
                default: ";4"
                }
                underline.withUTF8Buffer { out.append(contentsOf: $0) }
            } else {
                part.sgr.withUTF8Buffer { out.append(contentsOf: $0) }
            }
        }
    }

    /// herdr's `color_to_sgr_fg` and `color_to_sgr_bg`: named colours as the 16 base codes, indexed and true colour
    /// as extended codes, anything unknown as the default.
    private static func appendColor(_ value: UInt32, base: Int, bright: Int, extended: Int, to out: inout [UInt8]) {
        let low = Int(value & 0xFF)
        switch value >> 24 {
        case 0x00 where (1...8).contains(low):
            appendNumber(base + low - 1, to: &out)
        case 0x00 where (9...16).contains(low):
            appendNumber(bright + low - 9, to: &out)
        case 0x01:
            appendNumber(extended, to: &out)
            out.append(contentsOf: [UInt8(ascii: ";"), UInt8(ascii: "5"), UInt8(ascii: ";")])
            appendNumber(low, to: &out)
        case 0x02:
            appendNumber(extended, to: &out)
            out.append(contentsOf: [UInt8(ascii: ";"), UInt8(ascii: "2")])
            for shift in [16, 8, 0] as [UInt32] {
                out.append(UInt8(ascii: ";"))
                appendNumber(Int((value >> shift) & 0xFF), to: &out)
            }
        default:
            appendNumber(base + 9, to: &out)
        }
    }

    static func appendNumber(_ value: Int, to out: inout [UInt8]) {
        if value >= 10 { appendNumber(value / 10, to: &out) }
        out.append(UInt8(ascii: "0") + UInt8(value % 10))
    }
}

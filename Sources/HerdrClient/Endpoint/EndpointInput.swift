import Foundation

// Input and theme updates as the endpoint takes them: herdr's `ClientPaneInputEvent`, `ClientKeyCode`,
// `ClientMouseKind` and `ClientHostThemeUpdate` in `src/protocol/wire.rs`. Keys are semantic, not VT bytes, so the
// pane can encode them for whatever keyboard protocol its program asked for.

/// herdr's `ClientPaneInputEvent`.
enum EndpointInputEvent: Sendable, Equatable {
    case key(EndpointKey)
    /// `TextCommit`: text typed, as from an input method.
    case text(String)
    case mouse(EndpointMouse)
    case paste(String)

    func write(to writer: inout BincodeWriter) {
        switch self {
        case let .key(key):
            writer.variant(0)
            key.write(to: &writer)
        case let .text(text):
            writer.variant(1)
            writer.string(text)
        case let .mouse(mouse):
            writer.variant(2)
            mouse.write(to: &writer)
        case let .paste(text):
            writer.variant(3)
            writer.string(text)
        }
    }
}

/// herdr's `ClientPaneInputEvent::Key`. Its Windows console record is always absent from here.
struct EndpointKey: Sendable, Equatable {
    /// herdr's `ClientKeyCode`, in its variant order.
    enum Code: Sendable, Hashable {
        case backspace, enter, left, right, up, down, home, end, pageUp, pageDown, tab, backTab, delete, insert, escape
        /// A Rust `char` is one Unicode scalar. A character of several goes as its precomposed form when there is one,
        /// otherwise as its first scalar; text that cannot be one scalar belongs in `EndpointInputEvent.text`.
        case character(Character)
        case function(UInt8)
        case null
    }

    /// herdr's `ClientKeyKind`.
    enum Kind: Sendable, Equatable {
        case press, repeated, release
    }

    var code: Code
    /// crossterm's `KeyModifiers` bits: shift 1, control 2, alt 4, super 8, hyper 16, meta 32.
    var modifiers: UInt8
    var kind: Kind = .press
    var repeatCount: UInt16 = 1
    var shiftedCodepoint: UInt32?
    var generatedText: String?
    var tracksRelease: Bool = false
    var physicalKeyID: UInt32?

    func write(to writer: inout BincodeWriter) {
        code.write(to: &writer)
        writer.u8(modifiers)
        switch kind {
        case .press: writer.variant(0)
        case .repeated: writer.variant(1)
        case .release: writer.variant(2)
        }
        writer.u16(repeatCount)
        writer.option(shiftedCodepoint) { $0.u32($1) }
        writer.option(generatedText) { $0.string($1) }
        writer.bool(tracksRelease)
        writer.option(physicalKeyID) { $0.u32($1) }
        writer.u8(0)  // windows_record: None
    }
}

extension EndpointKey.Code {
    /// Variant indexes of the codes without fields.
    private static let plainTags: [Self: UInt32] = [
        .backspace: 0, .enter: 1, .left: 2, .right: 3, .up: 4, .down: 5, .home: 6, .end: 7, .pageUp: 8, .pageDown: 9,
        .tab: 10, .backTab: 11, .delete: 12, .insert: 13, .escape: 14, .null: 17
    ]

    func write(to writer: inout BincodeWriter) {
        switch self {
        case let .character(character):
            writer.variant(15)
            writer.char(Self.scalar(of: character))
        case let .function(number):
            writer.variant(16)
            writer.u8(number)
        default:
            writer.variant(Self.plainTags[self] ?? 17)
        }
    }

    static func scalar(of character: Character) -> Unicode.Scalar {
        let precomposed = String(character).precomposedStringWithCanonicalMapping.unicodeScalars
        if precomposed.count == 1, let only = precomposed.first { return only }
        return character.unicodeScalars.first ?? "\0"
    }
}

/// herdr's `ClientPaneInputEvent::Mouse`, positioned by cell, without pixel geometry.
struct EndpointMouse: Sendable, Equatable {
    /// herdr's `ClientMouseButton`.
    enum Button: UInt32, Sendable, Equatable {
        case left = 0
        case right = 1
        case middle = 2
    }

    /// herdr's `ClientMouseKind`.
    enum Kind: Sendable, Equatable {
        case down(Button), up(Button), drag(Button), moved, scrollUp, scrollDown, scrollLeft, scrollRight
    }

    var kind: Kind
    /// In the pane's cells, from its top left.
    var column: UInt16
    var row: UInt16
    var modifiers: UInt8 = 0
    /// How many lines a scroll moves.
    var lines: UInt16 = 1

    func write(to writer: inout BincodeWriter) {
        let (tag, button): (UInt32, Button?) = switch kind {
        case let .down(button): (0, button)
        case let .up(button): (1, button)
        case let .drag(button): (2, button)
        case .moved: (3, nil)
        case .scrollUp: (4, nil)
        case .scrollDown: (5, nil)
        case .scrollLeft: (6, nil)
        case .scrollRight: (7, nil)
        }
        writer.variant(tag)
        if let button { writer.variant(button.rawValue) }
        writer.variant(0)  // position: ClientMousePosition::Cell
        writer.u16(column)
        writer.u16(row)
        writer.u8(0)  // geometry: None
        writer.u8(modifiers)
        writer.u16(lines)
    }
}

/// One palette entry for `EndpointThemeUpdate.palette`: herdr's `(u8, ClientHostColor)`.
struct EndpointPaletteColor: Sendable, Equatable {
    var index: UInt8
    var red: UInt8
    var green: UInt8
    var blue: UInt8
}

/// herdr's `ClientHostThemeUpdate`: the colours of the terminal around the panes, so programs in them can match it.
enum EndpointThemeUpdate: Sendable, Equatable {
    case defaultForeground(red: UInt8, green: UInt8, blue: UInt8)
    case defaultBackground(red: UInt8, green: UInt8, blue: UInt8)
    case palette([EndpointPaletteColor])
    case appearance(dark: Bool)

    func write(to writer: inout BincodeWriter) {
        switch self {
        case let .defaultForeground(red, green, blue):
            writer.variant(0)
            writer.variant(0)  // ClientHostDefaultColorKind::Foreground
            Self.writeColor(red, green, blue, to: &writer)
        case let .defaultBackground(red, green, blue):
            writer.variant(0)
            writer.variant(1)  // ClientHostDefaultColorKind::Background
            Self.writeColor(red, green, blue, to: &writer)
        case let .palette(colors):
            writer.variant(1)
            writer.sequence(colors) { writer, color in
                writer.u8(color.index)
                Self.writeColor(color.red, color.green, color.blue, to: &writer)
            }
        case let .appearance(dark):
            writer.variant(2)
            writer.variant(dark ? 0 : 1)  // ClientHostAppearance: Dark, Light
        }
    }

    private static func writeColor(_ red: UInt8, _ green: UInt8, _ blue: UInt8, to writer: inout BincodeWriter) {
        writer.u8(red)
        writer.u8(green)
        writer.u8(blue)
    }
}

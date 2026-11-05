import Foundation
import Observation

/// Which Option keys act as Meta, sending `ESC` before the key, instead of typing special characters.
public enum OptionKeyPolicy: String, Codable, CaseIterable, Sendable {
    /// Left Option is Meta, and right Option still types `é` and `ñ`. What most terminal users want from both worlds.
    case left
    case both
    case none

    /// As libghostty's `macos-option-as-alt` reads it.
    var optionAsAlt: String {
        switch self {
        case .left: "left"
        case .both: "true"
        case .none: "false"
        }
    }
}

/// What a person sets about terminals, kept in a small file in the app's data directory.
@MainActor
@Observable
public final class TerminalPreferences {
    private struct Stored: Codable {
        var fontSize: Float?
        var optionKey: OptionKeyPolicy?
        var warnsOnMultilinePaste: Bool?
        var copiesOnSelect: Bool?
        /// Raw values, so that a font a later version added does not make the whole file unreadable here.
        var font: String?
        var cjkFont: String?
    }

    public static let fontSizeRange: ClosedRange<Float> = 7...36

    /// `nil` until a person changes it, which leaves each platform's own default.
    public var fontSize: Float? {
        didSet {
            if let size = fontSize, !Self.fontSizeRange.contains(size) {
                fontSize = min(max(size, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
            }
            save()
        }
    }

    public var optionKey: OptionKeyPolicy {
        didSet { save() }
    }

    /// Ask before pasting text of several lines. A program without bracketed paste would run each one.
    public var warnsOnMultilinePaste: Bool {
        didSet { save() }
    }

    /// Text selected in a terminal goes to the clipboard at once, as in iTerm2 and Ghostty, with no ⌘C. Off unless chosen: every
    /// selection, a double-click's word included, then takes the place of what was copied before.
    public var copiesOnSelect: Bool {
        didSet { save() }
    }

    /// As libghostty's `copy-on-select` reads it. `clipboard` writes the system's pasteboard as well as a selection clipboard, which
    /// the package sends nowhere: its default, `true`, is that one alone, so a selection copied nothing.
    var copyOnSelect: String { copiesOnSelect ? "clipboard" : "false" }

    /// Latin text, code and symbols.
    public var font: TerminalFont {
        didSet { save() }
    }

    /// Chinese, Japanese and Korean, which `font` does not have.
    public var cjkFont: TerminalCJKFont {
        didSet { save() }
    }

    @ObservationIgnored private let file: URL?

    /// - Parameter directory: `nil` keeps it in memory, for tests.
    public init(directory: URL?) {
        file = directory?.appendingPathComponent("terminal-preferences.json")
        let stored = file.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
        fontSize = stored?.fontSize
        optionKey = stored?.optionKey ?? .left
        warnsOnMultilinePaste = stored?.warnsOnMultilinePaste ?? true
        copiesOnSelect = stored?.copiesOnSelect ?? false
        font = stored?.font.flatMap(TerminalFont.init(rawValue:)) ?? .default
        cjkFont = stored?.cjkFont.flatMap(TerminalCJKFont.init(rawValue:)) ?? .default
    }

    private func save() {
        guard let file else { return }
        let stored = Stored(
            fontSize: fontSize, optionKey: optionKey, warnsOnMultilinePaste: warnsOnMultilinePaste,
            copiesOnSelect: copiesOnSelect, font: font.rawValue, cjkFont: cjkFont.rawValue
        )
        guard let data = try? JSONEncoder().encode(stored) else { return }
        // A preference that fails to save is not worth bothering anyone about.
        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? data.write(to: file, options: .atomic)
    }
}

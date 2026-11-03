import Foundation
import Observation

/// Which Option keys act as Meta, sending `ESC` before the key, instead of typing special characters.
public enum OptionKeyPolicy: String, Codable, CaseIterable, Sendable {
    /// Left Option is Meta, and right Option still types `é` and `ñ`. What most terminal users want from both worlds.
    case left
    case both
    case none
}

/// What a person sets about terminals, kept in a small file in the app's data directory.
@MainActor
@Observable
public final class TerminalPreferences {
    private struct Stored: Codable {
        var fontSize: Float?
        var optionKey: OptionKeyPolicy?
        var warnsOnMultilinePaste: Bool?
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

    @ObservationIgnored private let file: URL?

    /// - Parameter directory: `nil` keeps it in memory, for tests.
    public init(directory: URL?) {
        file = directory?.appendingPathComponent("terminal-preferences.json")
        let stored = file.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
        fontSize = stored?.fontSize
        optionKey = stored?.optionKey ?? .left
        warnsOnMultilinePaste = stored?.warnsOnMultilinePaste ?? true
    }

    private func save() {
        guard let file else { return }
        let stored = Stored(fontSize: fontSize, optionKey: optionKey, warnsOnMultilinePaste: warnsOnMultilinePaste)
        guard let data = try? JSONEncoder().encode(stored) else { return }
        // A preference that fails to save is not worth bothering anyone about.
        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? data.write(to: file, options: .atomic)
    }
}

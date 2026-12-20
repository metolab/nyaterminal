import Foundation
import GhosttyTerminal

/// Pure formatting, sanitization, and send-routing rules for the iOS compose box,
/// matching legacy NyaTerminal's `TerminalCompose`.
public enum TerminalCompose {
    /// Maximum single-line character count sent as typed keys before switching to bracketed paste.
    public static let typedLimit = 800

    /// Return byte sent after the text payload when pressing Return is requested.
    public static let returnKey = Data([0x0D])

    /// Delay between sending composed text and sending its trailing Return so TUI agents
    /// (such as Claude Code and Codex) never treat the Return as a newline inside a paste burst.
    public static let returnDelay: Duration = .milliseconds(200)

    /// How a sanitized draft should be delivered to the terminal before any optional trailing Return.
    public enum SendAction: Equatable, Sendable {
        /// Short single-line text without tabs: sent as typed keys so leading `/`, `!`, `@`
        /// commands are recognized as interactive typing.
        case keys(String)
        /// Multi-line, tabbed, or long (> `typedLimit`) text: delivered through Ghostty's paste
        /// path (bracketed paste when DECSET `?2004` is enabled).
        case paste(String)
    }

    /// Strips control characters except tab, line feed, and carriage return (removes C0, DEL, C1).
    /// Prevents stray escape sequences inside composed text from breaking bracketed paste or
    /// triggering shell control bindings.
    public static func sanitized(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where isKept(scalar) {
            scalars.append(scalar)
        }
        return String(scalars)
    }

    private static func isKept(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A, 0x0D:
            return true
        case 0x00...0x1F, 0x7F...0x9F:
            return false
        default:
            return true
        }
    }

    /// Draft without leading/trailing whitespace and blank lines left by dictation or editing.
    public static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether the draft contains sendable content after trimming and sanitization.
    public static func hasText(_ text: String) -> Bool {
        !sanitized(trimmed(text)).isEmpty
    }

    /// One line, no tab (Tab triggers shell completion), and within `typedLimit`.
    public static func isTypedAsKeys(_ clean: String) -> Bool {
        clean.count <= typedLimit
            && !clean.unicodeScalars.contains { $0 == "\n" || $0 == "\r" || $0 == "\t" }
    }

    /// Computes how `text` should be sent before any trailing Return. Returns `nil` if empty.
    public static func action(for text: String) -> SendAction? {
        let clean = sanitized(trimmed(text))
        guard !clean.isEmpty else { return nil }
        if isTypedAsKeys(clean) {
            return .keys(clean)
        }
        return .paste(clean)
    }

    /// Single-line resting preview of a draft: its first non-empty line and how many more non-empty
    /// lines follow. Keeping the resting box strictly one line ensures leaving a draft never resizes
    /// the terminal above it.
    public static func collapsed(_ draft: String) -> (first: String, more: Int) {
        let lines = draft
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return (lines.first ?? "", max(0, lines.count - 1))
    }
}

/// Keys in the compose bar's bottom quick-key row (shown while the compose box is focused),
/// sent straight to the terminal for answering menus or interrupting without leaving the box.
public enum TerminalComposeKey: String, CaseIterable, Sendable {
    case escape
    case backTab
    case interrupt
    case up
    case down
    case left
    case right
    case enter

    /// Raw VT fallback bytes if the Ghostty surface is not yet realized.
    public var bytes: Data {
        switch self {
        case .escape: return Data([0x1B])
        case .backTab: return Data("\u{1b}[Z".utf8)
        case .interrupt: return Data([0x03])
        case .up: return Data("\u{1b}[A".utf8)
        case .down: return Data("\u{1b}[B".utf8)
        case .right: return Data("\u{1b}[C".utf8)
        case .left: return Data("\u{1b}[D".utf8)
        case .enter: return TerminalCompose.returnKey
        }
    }

    /// Ghostty key press representation so DECCKM (application cursor keys) and Kitty keyboard
    /// protocol modes encode accurately when the terminal surface is realized.
    public var keyPress: TerminalKeyPress {
        switch self {
        case .escape: return TerminalKeyPress(.escape)
        case .backTab: return TerminalKeyPress(.tab, modifiers: .shift)
        case .interrupt: return TerminalKeyPress(.c, modifiers: .ctrl)
        case .up: return TerminalKeyPress(.arrowUp)
        case .down: return TerminalKeyPress(.arrowDown)
        case .left: return TerminalKeyPress(.arrowLeft)
        case .right: return TerminalKeyPress(.arrowRight)
        case .enter: return TerminalKeyPress(.enter)
        }
    }
}

import Foundation

// `terminal session control`'s wire format, in one place. See "Terminal streams" in docs/ARCHITECTURE.md.

/// One `terminal.frame` record: one synchronized update of the pane's re-rendered grid.
public struct TerminalFrame: Decodable, Sendable, Hashable {
    public let seq: UInt64
    public let width: UInt16
    public let height: UInt16
    public let full: Bool
    public let encoding: String
    public let bytes: Data

    public init(seq: UInt64, width: UInt16, height: UInt16, full: Bool, encoding: String = "ansi", bytes: Data) {
        self.seq = seq
        self.width = width
        self.height = height
        self.full = full
        self.encoding = encoding
        self.bytes = bytes
    }
}

/// Why the server ended a control stream. The exit status is 0 in every case, so this is all there is.
public enum TerminalCloseReason: Hashable, Sendable {
    /// `terminal.release` was answered.
    case detached
    case serverShuttingDown
    /// Another controller took the terminal.
    case takenOver
    /// Another controller holds it, and this attach did not pass `--takeover`.
    case alreadyControlled
    /// The target does not exist: a bad id, or a pane that closed before the attach.
    case targetNotFound
    /// The pane closed while attached.
    case terminalNotFound
    /// The shell in it exited.
    case terminalExited
    /// Text from a newer server, which this client has no rule for.
    case other(String)

    public init(wireValue text: String) {
        switch text {
        case "detached":
            self = .detached
        case "server is shutting down":
            self = .serverShuttingDown
        case "terminal attach taken over":
            self = .takenOver
        case _ where text.contains("already has an attached client"):
            self = .alreadyControlled
        case _ where text.hasPrefix("terminal session control failed") && text.hasSuffix("not found"):
            self = .targetNotFound
        case _ where text.hasPrefix("terminal attach ended") && text.hasSuffix("not found"):
            self = .terminalNotFound
        case _ where text.hasPrefix("terminal ") && text.hasSuffix(" exited"):
            self = .terminalExited
        default:
            self = .other(text)
        }
    }
}

/// What one line of a control stream's standard output says.
public enum TerminalRecord: Hashable, Sendable {
    case frame(TerminalFrame)
    case closed(TerminalCloseReason)
    /// Part of the picture was lost: a line that could not be read, or a jump in `seq`. Frames are incremental,
    /// so what is on screen may be wrong from here on, and only a new attach brings a full frame.
    case gap(String)
}

/// Reads records. A plain value holding the last `seq`, so that a bad line is an ordinary test.
struct TerminalRecordDecoder {
    private var lastSeq: UInt64?

    private struct Head: Decodable {
        let type: String?
        let reason: String?
    }

    /// `nil` for a record of a type this build does not know: newer servers may send those, and no frame was lost.
    mutating func decode(_ line: Data) -> TerminalRecord? {
        guard let head = try? JSONDecoder().decode(Head.self, from: line) else {
            return .gap("unreadable line: \(String(bytes: line.prefix(120), encoding: .utf8) ?? "not UTF-8")")
        }
        switch head.type {
        case "terminal.frame":
            return decodeFrame(line)
        case "terminal.closed":
            return .closed(TerminalCloseReason(wireValue: head.reason ?? ""))
        default:
            return nil
        }
    }

    private mutating func decodeFrame(_ line: Data) -> TerminalRecord {
        guard let frame = try? JSONDecoder().decode(TerminalFrame.self, from: line) else {
            return .gap("unreadable frame")
        }
        guard frame.encoding == "ansi" else { return .gap("unknown frame encoding \(frame.encoding)") }
        defer { lastSeq = frame.seq }
        // A full frame draws everything, so whatever went missing before it is gone from the picture too: never a gap.
        if let lastSeq, frame.seq != lastSeq &+ 1, !frame.full {
            return .gap("seq jumped from \(lastSeq) to \(frame.seq)")
        }
        return .frame(frame)
    }
}

/// Toward older lines or back toward the live end, `up` and `down` on the wire.
public enum TerminalScrollDirection: String, Sendable, Hashable {
    case older = "up"
    case newer = "down"
}

public enum TerminalScrollSource: String, Sendable, Hashable {
    case wheel
    case pageKey = "page_key"
}

/// `down` and `up` on the wire.
public enum TerminalMouseAction: String, Sendable, Hashable {
    case press = "down"
    case release = "up"
    case drag, move
}

public enum TerminalMouseButton: String, Sendable, Hashable {
    case left, right, middle
}

/// A cell in the pane's grid, from 0.
public struct TerminalCell: Hashable, Sendable {
    public var column: UInt16
    public var row: UInt16

    public init(column: UInt16, row: UInt16) {
        self.column = column
        self.row = row
    }
}

/// `modifiers` on the wire, the bits of crossterm's `KeyModifiers`.
public struct TerminalMouseModifiers: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let shift = TerminalMouseModifiers(rawValue: 1)
    public static let control = TerminalMouseModifiers(rawValue: 2)
    public static let alt = TerminalMouseModifiers(rawValue: 4)
}

/// One line on a control stream's standard input.
public enum TerminalCommand: Hashable, Sendable {
    /// Keystrokes: bytes for the application.
    case input(Data)
    /// One complete bracketed paste, sent alone: see `TerminalPaste`. It is mode-aware on the server only if the whole
    /// message is that one paste, so the outbox never merges it with anything.
    case paste(Data)
    case resize(cols: UInt16, rows: UInt16)
    case scroll(
        TerminalScrollDirection, lines: UInt16, source: TerminalScrollSource = .wheel, cell: TerminalCell? = nil
    )
    /// `terminal.mouse` exists from 0.9.2. Check `HerdrServerInfo.supportsTerminalMouse` before sending it.
    case mouse(
        TerminalMouseAction, button: TerminalMouseButton, cell: TerminalCell, modifiers: TerminalMouseModifiers = []
    )
    case release

    /// Larger messages are rejected by the server (`MAX_INPUT_PAYLOAD`).
    public static let maxInputBytes = 1024 * 1024

    private struct Wire: Encodable {
        var type: String
        var text: String?
        var bytes: Data?
        var cols: UInt16?
        var rows: UInt16?
        var direction: String?
        var lines: UInt16?
        var source: String?
        var column: UInt16?
        var row: UInt16?
        var action: String?
        var button: String?
        var modifiers: UInt8?
    }

    /// The line to write, with its newline. `nil` for input past the server's bound, which it would only reject.
    public func encodedLine() -> Data? {
        guard var line = try? JSONEncoder().encode(wire) else { return nil }
        if case .input(let data) = self, data.count > Self.maxInputBytes { return nil }
        if case .paste(let data) = self, data.count > Self.maxInputBytes { return nil }
        line.append(UInt8(ascii: "\n"))
        return line
    }

    private var wire: Wire {
        switch self {
        case .input(let data), .paste(let data):
            // `text` or `bytes`, not both. `text` is the common case and the easier one to read in a log.
            if let text = String(bytes: data, encoding: .utf8) { return Wire(type: "terminal.input", text: text) }
            return Wire(type: "terminal.input", bytes: data)
        case .resize(let cols, let rows):
            return Wire(type: "terminal.resize", cols: cols, rows: rows)
        case .scroll(let direction, let lines, let source, let cell):
            return Wire(
                type: "terminal.scroll", direction: direction.rawValue, lines: lines, source: source.rawValue,
                column: cell?.column, row: cell?.row
            )
        case .mouse(let action, let button, let cell, let modifiers):
            return Wire(
                type: "terminal.mouse", column: cell.column, row: cell.row, action: action.rawValue,
                button: button.rawValue, modifiers: modifiers.rawValue
            )
        case .release:
            return Wire(type: "terminal.release")
        }
    }
}

/// Text as the one message the server's mode-aware paste needs.
public enum TerminalPaste {
    private static let opening = "\u{1b}[200~"
    private static let closing = "\u{1b}[201~"

    public enum Failure: Error, Hashable, Sendable {
        /// One message is the limit for a paste to stay mode-aware. Splitting would type the rest as keys.
        case tooLarge(limit: Int)
    }

    /// `ESC[200~ text ESC[201~`, with the text `sanitized`. Line ends become carriage returns, what Return sends.
    public static func command(for text: String) throws -> TerminalCommand {
        let clean = sanitized(text)
            .replacingOccurrences(of: "\r\n", with: "\r")
            .replacingOccurrences(of: "\n", with: "\r")
        let payload = Data((opening + clean + closing).utf8)
        guard payload.count <= TerminalCommand.maxInputBytes else {
            throw Failure.tooLarge(limit: TerminalCommand.maxInputBytes)
        }
        return .paste(payload)
    }

    /// The text without any control character but tab, line feed and carriage return: no C0, no DEL, no C1. Pasted text is
    /// text. With no escape left in it, nothing can end the paste early, however the pieces around a removed one join up
    /// (`ESC[20` `ESC[201~` `1~` read `ESC[201~` after removing the inner bracket alone), and nothing that a line editor binds
    /// to a control key, such as `^O` running the line in bash and zsh, can arrive as if typed. Filtering scalars in one pass
    /// cannot make a new escape, since it only ever removes.
    public static func sanitized(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where isKept(scalar) { scalars.append(scalar) }
        return String(scalars)
    }

    private static func isKept(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A, 0x0D: true
        case 0x00...0x1F, 0x7F...0x9F: false
        default: true
        }
    }
}

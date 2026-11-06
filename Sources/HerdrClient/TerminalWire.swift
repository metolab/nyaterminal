import Foundation
import TerminalBackend

// `terminal session control`'s wire format, in one place. See "Terminal streams" in docs/ARCHITECTURE.md.

extension TerminalCloseReason {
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

extension TerminalCommand {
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
        // The control stream has no word for where the pane is: one stream per pane needs none.
        if case .presence = self { return nil }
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
        case .release, .presence:
            return Wire(type: "terminal.release")
        }
    }
}

import Foundation
import HostLink

// One pane's terminal as a stream of frames and commands: what `FeatureTerminal` attaches with. herdr's control stream is one, and its
// wire, in `HerdrClient`, is how it is written. See "Terminal streams" in docs/ARCHITECTURE.md.

/// One frame: one synchronized update of the pane's re-rendered grid.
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
}

/// What a pane's terminal stream says next.
public enum TerminalRecord: Hashable, Sendable {
    case frame(TerminalFrame)
    case closed(TerminalCloseReason)
    /// Part of the picture was lost: a line that could not be read, or a jump in `seq`. Frames are incremental,
    /// so what is on screen may be wrong from here on, and only a new attach brings a full frame.
    case gap(String)
    /// A program in the pane copied this, with OSC 52, for the device in front. Only from a backend that says so.
    case clipboard(Data)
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

/// One command to a pane's terminal.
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
    /// Check `BackendInfo.supportsTerminalMouse` before sending it.
    case mouse(
        TerminalMouseAction, button: TerminalMouseButton, cell: TerminalCell, modifiers: TerminalMouseModifiers = []
    )
    case release
    /// Where the pane is for the person, for a backend that lays a tab out for one device in front. Others ignore it.
    case presence(TerminalPresence)

    /// Larger messages are rejected by the server (`MAX_INPUT_PAYLOAD`).
    public static let maxInputBytes = 1024 * 1024
}

/// Where a pane is for the person using this device. A backend whose server follows one device in front (herdr's endpoint) gives
/// geometry, focus and colours to the device being looked at, and shows a pane alone or with its tab as it asks.
public struct TerminalPresence: Hashable, Sendable {
    /// On screen.
    public var isVisible: Bool
    /// The pane the keyboard goes to in its tab.
    public var isSelected: Bool
    /// On screen in a window in front, with nothing over it: a person reads it.
    public var isLookedAt: Bool
    /// Shown with the rest of its tab, as the server lays it out, rather than alone.
    public var showsWholeTab: Bool
    /// What the pane is drawn in on this device, for a program that asks the terminal's colours (OSC 10, 11 and 4, `?996n`).
    public var colors: TerminalColors?

    public init(
        isVisible: Bool, isSelected: Bool, isLookedAt: Bool, showsWholeTab: Bool, colors: TerminalColors? = nil
    ) {
        self.isVisible = isVisible
        self.isSelected = isSelected
        self.isLookedAt = isLookedAt
        self.showsWholeTab = showsWholeTab
        self.colors = colors
    }

    public static let hidden = TerminalPresence(
        isVisible: false, isSelected: false, isLookedAt: false, showsWholeTab: false
    )
}

/// A terminal's colours, each `0xRRGGBB`.
public struct TerminalColors: Hashable, Sendable {
    public var isDark: Bool
    public var foreground: UInt32
    public var background: UInt32
    /// The 16 ANSI colours, in order.
    public var palette: [UInt32]

    public init(isDark: Bool, foreground: UInt32, background: UInt32, palette: [UInt32]) {
        self.isDark = isDark
        self.foreground = foreground
        self.background = background
        self.palette = palette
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

/// One attach to one pane's terminal: frames from it, commands to it. Pull based: nothing is read until `next` asks, so a reader that
/// stops asking holds the server back, which coalesces. Holds no reconnect policy: whoever opened it decides what an end means.
public protocol PaneTerminalStream: Sendable {
    /// The next record, or `nil` at the end of the stream. Throws `TerminalStreamFailure`.
    func next() async throws -> TerminalRecord?
    /// Returns once the transport took it. Suspends while it is full. Throws `TerminalStreamFailure`.
    func send(_ command: TerminalCommand) async throws
    /// Why it ended, as far as there is anything to say.
    func failureDetail() async -> String
    /// Ends the attach and waits for the transport, a few seconds at most. Safe to repeat.
    func close() async
}

/// Why a pane's terminal stream could not go on.
public enum TerminalStreamFailure: Error, Hashable, Sendable {
    /// The transport below failed.
    case link(HostLinkError)
    /// The stream cannot go on for a reason of its own: a record past its bound, bytes that are not what was promised.
    case protocolError(String)
    /// It ended with no word from the server. `detail` holds what a process said on its way out.
    case endOfStream(detail: String)
    case cancelled
}

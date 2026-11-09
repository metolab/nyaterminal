import Domain
import Foundation
import MachineRuntime
import TerminalBackend

/// A pane's identity across the fleet. Pane ids are scoped to one server.
public struct TerminalPaneKey: Hashable, Sendable {
    public let machine: MachineID
    public let pane: PaneID

    public init(machine: MachineID, pane: PaneID) {
        self.machine = machine
        self.pane = pane
    }
}

/// Columns and rows, as the view's size gives them.
public struct TerminalGrid: Hashable, Sendable {
    public var columns: UInt16
    public var rows: UInt16

    public init(columns: UInt16, rows: UInt16) {
        self.columns = columns
        self.rows = rows
    }

    /// A view that is being laid out or collapsed reports sizes no terminal should get.
    var isUsable: Bool { columns >= 2 && rows >= 1 }
}

/// What a pane's terminal knows of where it sits.
public struct TerminalPaneContext: Hashable, Sendable {
    public let machine: MachineID
    public let pane: Pane
    /// The pane the keyboard belongs to.
    public let isSelected: Bool
    /// False while the machine is not online: show the last frame, and do not send input.
    public let isLive: Bool
    /// In its tab's layout rather than alone: see `TerminalPresence.showsWholeTab`.
    public let showsWholeTab: Bool

    public init(machine: MachineID, pane: Pane, isSelected: Bool, isLive: Bool, showsWholeTab: Bool = true) {
        self.machine = machine
        self.pane = pane
        self.isSelected = isSelected
        self.isLive = isLive
        self.showsWholeTab = showsWholeTab
    }

    var key: TerminalPaneKey { TerminalPaneKey(machine: machine, pane: pane.id) }
}

/// What a pane's terminal shows about itself. Each is honest about what is on screen and what will happen next.
public enum TerminalPaneStatus: Hashable, Sendable {
    /// Waiting for the view to have a size.
    case starting
    case connecting
    case live
    /// The machine is not online: the last frame, until it is.
    case offline
    /// The stream ended and the machine is there. Trying again by itself.
    case reconnecting(attempt: Int)
    /// Off screen long enough to give its session slot back. Comes back on its own when shown.
    case parked
    /// On screen, and over the limit of streams for this machine.
    case waitingForSlot
    /// Another client took it. Never retried by itself, or two devices would fight: a person takes it back.
    case takenOver
    /// The server stopped. Comes back when the machine reconnects, and does not poll until then.
    case serverStopped
    case paneClosed
    case processExited
    /// Gave up after trying. A person can try again.
    case failed(String)

    /// Keystrokes go somewhere in this state.
    public var acceptsInput: Bool {
        if case .live = self { return true }
        return false
    }
}

/// The limits on terminals. See "Decisions from phase M3" in docs/ARCHITECTURE.md for why these numbers.
public struct TerminalLimits: Sendable {
    /// Control streams on one machine. Each is an exec channel counting against sshd's `MaxSessions` on its SSH
    /// connection. The pool budgets 8 per connection, so this means at most two SSH connections for terminals.
    public var maxAttachedPerMachine = 12
    /// How long a pane that left the screen keeps its stream, so that flipping between tabs does not reattach.
    public var hiddenGrace: Duration = .seconds(20)
    /// Surfaces kept for panes that are not on screen, across all machines. They hold memory and a Metal layer.
    public var maxRetainedSurfaces = 24
    /// How long a view's size may settle before the pane is resized.
    public var resizeDebounce: Duration = .milliseconds(120)
    public var backoff = BackoffPolicy(base: .seconds(1), maximum: .seconds(30))
    /// Tries in a row without a frame, before asking a person. About two and a half minutes with the backoff above.
    public var maxReattachAttempts = 8
    /// A stream that loses part of the picture reattaches to get a full frame, at most this often. Something that
    /// keeps printing garbage must not turn into a reattach loop.
    public var gapResyncInterval: Duration = .seconds(30)
    /// How long the server gets to answer `terminal.release` before the channel is simply closed.
    public var releaseTimeout: Duration = .seconds(1)
    /// Unparsed output at which reading stops, and where it starts again.
    public var backlogHighWater = 4 * 1024 * 1024
    public var backlogLowWater = 1024 * 1024
    /// Commands waiting for the transport. Keystrokes past this are lost, and the pane says so.
    public var outboxByteLimit = 2 * 1024 * 1024
    /// How long a pane says that a click could not reach its application.
    public var mouseNoticeDuration: Duration = .seconds(6)
    /// Between the input box's text and the Return after it, so that the program reads them apart. Codex takes a Return within
    /// 120 ms of a burst of typing for a line break, and Blink and Omnara wait 100 and 250 ms. See "The input box" in
    /// docs/ARCHITECTURE.md.
    public var composeReturnDelay: Duration = .milliseconds(200)

    public init() {}

    public static let standard = TerminalLimits()
}

/// Holds something without keeping it alive.
struct WeakBox<Value: AnyObject> {
    weak var value: Value?

    init(_ value: Value) {
        self.value = value
    }
}

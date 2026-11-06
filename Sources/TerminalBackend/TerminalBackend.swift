import Domain
import Foundation
import HostLink

/// One kind of persistent terminal: herdr today. A value the composition hands the fleet, which asks it for each machine. Nothing
/// above the runtime knows which kind it is. See docs/BACKENDS.md.
public protocol TerminalBackend: Sendable {
    var kind: BackendKind { get }
    /// What keeps one machine's state from one connection to the next. Made once for each runtime.
    /// - Parameter shown: the session a runtime this one replaces last showed, for a reload, or `nil`.
    func machine(for host: Domain.Host, timing: SessionTiming, continuing shown: SessionSnapshot?) -> any BackendMachine
}

/// One machine's backend, across its connections.
public protocol BackendMachine: Sendable {
    /// One attempt: finds the backend on the machine, reaches its server, checks it, and starts following it. Tells `sink` what
    /// it found on the way. Throws what stood in the way, for `classify`.
    func connect(over link: any HostLink, sink: any BackendSink) async throws -> any BackendConnection
    /// What went wrong, as the machine's state says it.
    func classify(_ error: any Error) -> MachineFailure
    /// Starts this machine's server, and returns when the command has ended, whether or not it reported success: whether a server
    /// came up is what the next attempt finds out.
    func startServer(over link: any HostLink) async
    /// Hands the running server's terminals to a new server from the binary the machine has now, keeping programs running.
    func handOffServer(over link: any HostLink) async throws
    /// What the binary on the machine says it is, which the running server may not be. `nil` if it cannot be asked.
    func binaryVersion(over link: any HostLink) async -> String?
    /// Replaces the binary on the machine with its latest release. The running server keeps its version until handed off.
    func update(over link: any HostLink) async throws -> BackendUpdateOutcome
}

/// What a backend tells its runtime. Each call is awaited, and a session never goes back: `generation` grows with each, and a call
/// that arrives after a newer one is left out.
public protocol BackendSink: Sendable {
    func located(_ location: BackendLocation) async
    /// The server answered and is one this client works with. The runtime is reading the first session from here on.
    func reached(_ info: BackendInfo) async
    /// The session to show changed. `synced` when it was read whole from the server, rather than moved by an event.
    func sessionChanged(_ session: SessionSnapshot, synced: Bool, generation: UInt64) async
    /// Connected, and re-reading the session fails.
    func refreshFailing(_ isFailing: Bool) async
}

/// One live connection to a machine's server.
public protocol BackendConnection: Sendable {
    /// Reads the whole session and hands it to the sink. Once, before `follow`.
    func start() async throws
    /// Follows the server for as long as it can: returns when the server ended the connection, and throws when anything else did.
    /// Everything it started has ended by then.
    func follow() async throws
    /// One change, then the session brought up to date before it returns, so that the caller can select what it made.
    func perform(_ operation: WorkspaceOperation) async throws -> WorkspaceOperationOutcome
    /// What `FeatureTerminal` opens its terminals with, on this machine.
    func terminalAccess(machine: MachineID) throws -> TerminalAccess
    /// Ends what it keeps open. Safe to repeat.
    func close() async
}

/// How long a backend's work on one machine may take, and how often it looks again. Tests shrink these.
public struct SessionTiming: Sendable {
    /// Bound on finding the backend on the machine.
    public var locateTimeout: Duration = .seconds(60)
    /// How long a burst of events may run before the session is re-read.
    public var refreshDebounce: Duration = .milliseconds(200)
    /// Events cannot report their own loss, so the session is re-read this often anyway.
    public var periodicResync: Duration = .seconds(30)
    /// After this many failed refreshes in a row, the connection counts as gone.
    public var maxRefreshFailures = 3
    /// Waiting after a failed refresh.
    public var refreshRetryDelay: Duration = .seconds(2)
    /// How long a change in the pane list may settle before what follows the panes is replaced.
    public var paneSubscriptionDebounce: Duration = .milliseconds(300)
    /// Bounds on the server commands a person starts: starting it, handing it off, and asking the binary its version.
    public var serverStartTimeout: Duration = .seconds(30)
    public var handoffTimeout: Duration = .seconds(120)
    public var versionTimeout: Duration = .seconds(15)
    /// An update downloads a release, which takes as long as the machine's network does.
    public var updateTimeout: Duration = .seconds(300)

    public init() {}
}

/// Watches where a pane's viewport is in its scrollback.
public protocol PaneScrollWatching: Sendable {
    /// Calls `changed` with the position now and with each change, until cancelled. Returns early if it cannot watch: the position
    /// is then unknown, and the terminal works anyway.
    func watchScroll(of pane: PaneID, _ changed: @escaping @Sendable (PaneScroll) async -> Void) async
}

/// Attaches to a pane's terminal.
public protocol PaneTerminalOpening: Sendable {
    /// - Parameter target: what the server attaches to: the pane's terminal, or the pane.
    func openTerminal(
        _ target: String, pane: PaneID, takeover: Bool, cols: UInt16, rows: UInt16
    ) async throws -> any PaneTerminalStream
}

/// What `FeatureTerminal` opens its streams with. The link belongs to the runtime: never close it.
public struct TerminalAccess: Sendable {
    public let machine: MachineID
    public let link: any HostLink
    public let server: BackendInfo
    private let commandLine: @Sendable ([String]) -> RemoteCommand
    private let scroll: any PaneScrollWatching
    private let opener: any PaneTerminalOpening

    public init(
        machine: MachineID, link: any HostLink, server: BackendInfo, opener: any PaneTerminalOpening,
        scroll: any PaneScrollWatching, command: @escaping @Sendable ([String]) -> RemoteCommand
    ) {
        self.machine = machine
        self.link = link
        self.server = server
        self.opener = opener
        self.scroll = scroll
        self.commandLine = command
    }

    /// Attaches to the terminal of `target`, `pane`'s terminal or the pane, at `cols` by `rows`. `takeover` takes it from whoever
    /// holds it, where holding is a thing. Throws `TerminalStreamFailure`.
    public func openTerminal(
        _ target: String, pane: PaneID, takeover: Bool, cols: UInt16, rows: UInt16
    ) async throws -> any PaneTerminalStream {
        try await opener.openTerminal(target, pane: pane, takeover: takeover, cols: cols, rows: rows)
    }

    /// The backend's program with `arguments`, ready for `link.exec`.
    public func command(_ arguments: [String]) -> RemoteCommand {
        commandLine(arguments)
    }

    public func watchScroll(of pane: PaneID, _ changed: @escaping @Sendable (PaneScroll) async -> Void) async {
        await scroll.watchScroll(of: pane, changed)
    }
}

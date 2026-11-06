import Domain
import Foundation
import HostLink
import TerminalBackend

public struct BackoffInfo: Hashable, Sendable {
    public let failure: MachineFailure
    public let attempt: Int
    public let retryAt: Date

    public init(failure: MachineFailure, attempt: Int, retryAt: Date) {
        self.failure = failure
        self.attempt = attempt
        self.retryAt = retryAt
    }
}

/// The connection state machine. See "Connection" in docs/ARCHITECTURE.md.
///
/// ```
/// offline -> connecting -> syncing -> online
///               ^  |          |          |
///               |  +----------+----------+-- transient --> backoff --> connecting
///               |                        +-- needs a person --> attention --(retry)--> connecting
/// ```
public enum MachineConnectionState: Hashable, Sendable {
    /// Not started, stopped, or the host is turned off.
    case offline
    case connecting(attempt: Int)
    /// Connected, reading the first snapshot.
    case syncing
    case online
    /// Waiting to try again.
    case backoff(BackoffInfo)
    /// Waiting for a person.
    case attention(MachineFailure)

    public var isWorking: Bool {
        switch self {
        case .connecting, .syncing: true
        case .offline, .online, .backoff, .attention: false
        }
    }
}

/// What the rest of the app can see of one machine.
public struct MachineSnapshot: Hashable, Sendable, Identifiable {
    public var id: MachineID { machine }
    public let machine: MachineID
    public var name: String
    /// The session name from the host's settings. `nil` is the backend's default session.
    public var sessionName: String?
    public var connection: MachineConnectionState = .offline
    /// The last session seen. It stays through a disconnect, marked by `isStale`.
    public var session: SessionSnapshot?
    public var server: BackendInfo?
    /// The host's own choice of a workspace's second line in the sidebar, `nil` for the default. Not the runtime's: the fleet sets it
    /// from the host, as it does the name, so that changing it reconnects nothing.
    public var sidebarDetail: WorkspaceDetailLine?
    /// This Mac's own server, from the host, as the name is. A program there runs on this Mac and reaches its clipboard itself.
    public var isLocal = false
    public var location: BackendLocation?
    public var lastSynced: Date?
    /// Connected, and the last refresh did not work.
    public var refreshIsFailing = false
    /// Grows each time the connection comes up, so that a reader can tell that it went away and came back, even if it
    /// never saw the moment between.
    public var onlineEpoch: UInt64 = 0
    /// Grows with each change, so that a reader of more than one source can tell which is newer.
    public var revision: UInt64 = 0
    var lastConnectWasOnline = false

    public init(machine: MachineID, name: String, session: String?) {
        self.machine = machine
        self.name = name
        self.sessionName = session
    }

    /// There is something to show, and it may no longer be true. Show it dimmed, and refuse to act on it.
    public var isStale: Bool {
        session != nil && (connection != .online || refreshIsFailing)
    }

    /// Whether commands can be sent now.
    public var acceptsCommands: Bool { connection == .online }
}

/// How a machine's links come about. `AppComposition` implements it, for SSH with `.requireKnown`.
public protocol MachineLinkFactory: Sendable {
    func makeLink(for host: Domain.Host) async -> MachineLinkHandle
}

/// A link, and the way to end it. The runtime owns it for as long as it runs. The link stays across
/// reconnects: its connections come back on demand, so a failed RPC does not end terminals on it.
public struct MachineLinkHandle: Sendable {
    public let link: any HostLink
    public let close: @Sendable () async -> Void

    public init(link: any HostLink, close: @escaping @Sendable () async -> Void) {
        self.link = link
        self.close = close
    }
}

/// How long things take. Tests shrink these.
public struct RuntimeConfiguration: Sendable {
    public var backoffPolicy = BackoffPolicy.standard
    /// The backend's own: finding it, following its session, and its server commands.
    public var session = SessionTiming()
    /// The sidebar's look at the git branches of a machine's workspaces, which it does by itself, not at a person's request.
    public var gitTimeout: Duration = .seconds(10)

    public init() {}

    public static let standard = RuntimeConfiguration()

    func backoff(_ failure: MachineFailure, _ attempt: Int) -> Duration {
        // No server may mean a long wait, and each attempt costs an exec on the machine.
        if case .serverNotRunning = failure { return max(backoffPolicy.delay(attempt: attempt), .seconds(10)) }
        return backoffPolicy.delay(attempt: attempt)
    }
}

extension RuntimeConfiguration {
    public var locateTimeout: Duration {
        get { session.locateTimeout }
        set { session.locateTimeout = newValue }
    }
    public var refreshDebounce: Duration {
        get { session.refreshDebounce }
        set { session.refreshDebounce = newValue }
    }
    public var periodicResync: Duration {
        get { session.periodicResync }
        set { session.periodicResync = newValue }
    }
    public var maxRefreshFailures: Int {
        get { session.maxRefreshFailures }
        set { session.maxRefreshFailures = newValue }
    }
    public var refreshRetryDelay: Duration {
        get { session.refreshRetryDelay }
        set { session.refreshRetryDelay = newValue }
    }
    public var paneSubscriptionDebounce: Duration {
        get { session.paneSubscriptionDebounce }
        set { session.paneSubscriptionDebounce = newValue }
    }
    public var serverStartTimeout: Duration {
        get { session.serverStartTimeout }
        set { session.serverStartTimeout = newValue }
    }
    public var handoffTimeout: Duration {
        get { session.handoffTimeout }
        set { session.handoffTimeout = newValue }
    }
    public var versionTimeout: Duration {
        get { session.versionTimeout }
        set { session.versionTimeout = newValue }
    }
    public var updateTimeout: Duration {
        get { session.updateTimeout }
        set { session.updateTimeout = newValue }
    }
}

/// Exponential, from 1 to 30 seconds, with jitter so that machines lost together do not return together.
public struct BackoffPolicy: Sendable {
    public var base: Duration
    public var maximum: Duration
    /// Largest share of the delay added at random.
    public var jitter: Double
    private var random: @Sendable () -> Double

    public init(
        base: Duration, maximum: Duration, jitter: Double = 0.2,
        random: @escaping @Sendable () -> Double = { Double.random(in: 0...1) }
    ) {
        self.base = base
        self.maximum = maximum
        self.jitter = jitter
        self.random = random
    }

    public static let standard = BackoffPolicy(base: .seconds(1), maximum: .seconds(30))

    /// `attempt` counts from 1.
    public func delay(attempt: Int) -> Duration {
        let exponent = Double(max(0, min(attempt - 1, 20)))
        let raw = min(base.seconds * pow(2, exponent), maximum.seconds)
        let delayed = min(raw * (1 + jitter * random()), maximum.seconds)
        return .milliseconds(Int64(delayed * 1000))
    }
}

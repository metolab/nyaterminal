import Domain
import Foundation
import HerdrClient
import HostLink

/// Why a machine is not online. Decides what the UI says, and whether it retries by itself.
public enum MachineFailure: Hashable, Sendable {
    case hostKeyUnknown(HostKeyDescription)
    case hostKeyChanged(expected: String, presented: HostKeyDescription)
    case authenticationFailed(String)
    /// A missing key or secret: the host's settings cannot work as they are.
    case configuration(String)
    case herdrMissing
    case herdrTooOld(found: String, minimum: String)
    /// The server does something this client cannot work with.
    case incompatible(String)
    /// herdr is installed, and nothing answers on this session's socket.
    case serverNotRunning
    /// The socket is there, streamlocal is refused, and this herdr has no bridge.
    case socketUnavailable(String)
    case network(String)
    case proxy(String)
    case timedOut(String)
    case disconnected(String)
    case serverError(code: String, message: String)
    case protocolError(String)

    /// SSH itself cannot log in, so nothing else on this machine can either, whatever it is that wants to.
    public var blocksLogin: Bool {
        switch self {
        case .hostKeyUnknown, .hostKeyChanged, .authenticationFailed, .configuration: true
        default: false
        }
    }

    /// True if trying again cannot help until a person does something.
    public var needsPerson: Bool {
        switch self {
        case .hostKeyUnknown, .hostKeyChanged, .authenticationFailed, .configuration,
             .herdrMissing, .herdrTooOld, .incompatible:
            true
        case .serverNotRunning, .socketUnavailable, .network, .proxy, .timedOut, .disconnected,
             .serverError, .protocolError:
            false
        }
    }
}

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
    /// The herdr session name from the host's settings. `nil` is herdr's default session.
    public var sessionName: String?
    public var connection: MachineConnectionState = .offline
    /// The last session seen. It stays through a disconnect, marked by `isStale`.
    public var session: SessionSnapshot?
    public var server: HerdrServerInfo?
    /// The host's own choice of a workspace's second line in the sidebar, `nil` for the default. Not the runtime's: the fleet sets it
    /// from the host, as it does the name, so that changing it reconnects nothing.
    public var sidebarDetail: WorkspaceDetailLine?
    /// This Mac's own herdr, from the host, as the name is. A program there runs on this Mac and reaches its clipboard itself.
    public var isLocal = false
    public var location: HerdrLocation?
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

public enum MachineCommandError: Error, Hashable, Sendable {
    case notConnected
    /// Not something this state allows.
    case notApplicable
    /// The API answers, and no `herdr` binary was found to start terminals with.
    case herdrBinaryMissing
    /// A host key or a login stands in the way, which only a person can do something about.
    case needsPerson
    /// `server live-handoff` did not say it was done. What it said instead.
    case handoffFailed(String)
    /// `herdr update` ended with a failure. What it said.
    case updateFailed(String)
}

/// What `FeatureTerminal` opens its streams with. The link belongs to the runtime: never close it.
public struct TerminalAccess: Sendable {
    public let machine: MachineID
    public let link: any HostLink
    public let herdrPath: String
    public let session: String?
    public let server: HerdrServerInfo
    /// The same machine's API, for what a terminal needs beside its stream, such as its scroll position.
    public let client: HerdrClient

    public init(
        machine: MachineID, link: any HostLink, herdrPath: String, session: String?, server: HerdrServerInfo,
        client: HerdrClient
    ) {
        self.machine = machine
        self.link = link
        self.herdrPath = herdrPath
        self.session = session
        self.server = server
        self.client = client
    }

    /// `herdr [--session NAME] ARGUMENTS...`, ready for `link.exec`.
    public func command(_ arguments: [String]) -> RemoteCommand {
        HerdrEndpoint.command(herdrPath: herdrPath, session: session, arguments)
    }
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
    public var limits = HerdrLimits.standard
    /// Bound on one attempt's setup: SSH, then finding herdr.
    public var locateTimeout: Duration = .seconds(60)
    /// How long a burst of events may run before the session is re-read.
    public var refreshDebounce: Duration = .milliseconds(200)
    /// Events cannot report their own loss, so the session is re-read this often anyway.
    public var periodicResync: Duration = .seconds(30)
    /// After this many failed refreshes in a row, the connection counts as gone.
    public var maxRefreshFailures = 3
    /// Waiting after a failed refresh.
    public var refreshRetryDelay: Duration = .seconds(2)
    /// How long a change in the pane list may settle before its subscription is replaced.
    public var paneSubscriptionDebounce: Duration = .milliseconds(300)
    /// Bounds on the server commands a person starts: Start Server, Restart's `live-handoff`, and asking the binary its version.
    public var serverStartTimeout: Duration = .seconds(30)
    public var handoffTimeout: Duration = .seconds(120)
    public var versionTimeout: Duration = .seconds(15)
    /// `herdr update` downloads a release, which takes as long as the machine's network does.
    public var updateTimeout: Duration = .seconds(300)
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

import Domain
import Foundation
import HostLink
import TerminalBackend

/// One machine: its connection state machine, and its snapshot kept current by events.
///
/// Knows no other machine, so nothing that happens here can affect one. Everything runs under one
/// supervising task, whose children end before `stop` returns, so nothing outlives the runtime.
public actor MachineRuntime {
    public let machine: MachineID
    let host: Domain.Host
    /// The machine's backend, across its connections.
    let backend: any BackendMachine
    private let links: any MachineLinkFactory
    let configuration: RuntimeConfiguration

    private(set) var current: MachineSnapshot
    /// The newest session the backend handed over, so that one that arrives late cannot replace it.
    private var sessionGeneration: UInt64 = 0
    private var observers: [UUID: AsyncStream<MachineSnapshot>.Continuation] = [:]
    private var supervisor: Task<Void, Never>?
    private var wait = RetryWait()
    /// Set while connected, for commands and for the terminals.
    private var live: (any BackendConnection)?
    private(set) var linkHandle: MachineLinkHandle?
    /// One server command at a time: a second Restart or Start Server while one runs would start a second handoff or server.
    var serverCommandRunning = false
    private var isStopped = false

    /// - Parameter previous: what the runtime this one replaces last said, for a reload. Its session stays on screen, stale, until the
    ///   first snapshot, and the online count goes on from it, so that a pane waiting for "back online" cannot miss it.
    public init(
        host: Domain.Host, backend: any TerminalBackend, links: any MachineLinkFactory,
        configuration: RuntimeConfiguration = .standard, continuing previous: MachineSnapshot? = nil
    ) {
        machine = host.id
        self.host = host
        self.links = links
        self.configuration = configuration
        let starting = Self.startingSnapshot(of: host, continuing: previous)
        current = starting
        self.backend = backend.machine(for: host, timing: configuration.session, continuing: starting.session)
    }

    /// What a runtime says before its first update: the previous one's session, stale, and its online count, for a reload. The fleet
    /// shows this until then, rather than a machine with no session, which dropped the workspace on screen for a moment.
    public static func startingSnapshot(
        of host: Domain.Host, continuing previous: MachineSnapshot?
    ) -> MachineSnapshot {
        var snapshot = MachineSnapshot(machine: host.id, name: host.name, session: host.herdrSession)
        if let previous {
            snapshot.session = previous.session
            snapshot.lastSynced = previous.lastSynced
            snapshot.onlineEpoch = previous.onlineEpoch
        }
        return snapshot
    }

    // MARK: Lifecycle

    /// Starts connecting. Does nothing if already started or stopped: a runtime runs once.
    public func start() {
        guard supervisor == nil, !isStopped else { return }
        supervisor = Task { [weak self] in await self?.supervise() }
    }

    /// Ends everything and waits for it: streams, tasks, and the link's connections. The state goes
    /// back to `offline`, and the last session stays readable, marked stale.
    public func stop() async {
        isStopped = true
        let running = supervisor
        supervisor = nil
        running?.cancel()
        wake(wait.interrupt(retryPending: false))
        await running?.value
        await closeLink()
        update { $0.connection = .offline }
        for observer in observers.values { observer.finish() }
        observers = [:]
    }

    /// Tries again now, from any state but `online`. This is how a person answers `attention`.
    public func retry() {
        guard current.connection != .online, supervisor != nil else { return }
        wake(wait.interrupt(retryPending: true))
    }

    /// Network recovery, wake and foreground: hurries `backoff` along. Leaves `attention` alone, since that
    /// needs a person.
    public func retryIfBackingOff() {
        if case .backoff = current.connection { retry() }
    }

    // MARK: Reading

    public var snapshot: MachineSnapshot { current }

    /// The current snapshot, then each change. Ends when the runtime stops.
    public func updates() -> AsyncStream<MachineSnapshot> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: MachineSnapshot.self, bufferingPolicy: .bufferingNewest(1)
        )
        let id = UUID()
        continuation.yield(current)
        if isStopped {
            continuation.finish()
            return stream
        }
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        return stream
    }

    private func removeObserver(_ id: UUID) {
        observers[id] = nil
    }

    private func update(_ change: (inout MachineSnapshot) -> Void) {
        var next = current
        change(&next)
        guard next != current else { return }
        next.revision = current.revision + 1
        current = next
        for observer in observers.values { observer.yield(next) }
    }

    private func setConnection(_ state: MachineConnectionState) {
        update { $0.connection = state }
    }

    // MARK: Commands

    /// Runs one change on the machine, then brings the session up to date before returning, so that the
    /// caller can select what it created. Refused while not online: a stale view must not act.
    @discardableResult
    public func perform(_ operation: WorkspaceOperation) async throws -> WorkspaceOperationOutcome {
        guard let live, current.connection == .online else { throw MachineCommandError.notConnected }
        return try await live.perform(operation)
    }

    /// What `FeatureTerminal` needs to open its terminals on this machine. Valid while it stays online: on a reconnect the link is
    /// the same, but ask again in case the machine's backend changed.
    public func terminalAccess() throws -> TerminalAccess {
        guard let live, current.connection == .online, current.server != nil else {
            throw MachineCommandError.notConnected
        }
        return try live.terminalAccess(machine: machine)
    }

    /// The machine's file system, for as long as the link can log in. This does not need herdr, or a session: a machine with no
    /// server or no binary still has files. Each call on it connects by itself, and reports what stands in the way. Only a
    /// machine waiting for a person is refused, since repeating a bad login can get a client banned. The link is the runtime's,
    /// so it requires known host keys, like everything else on it.
    public func fileSystem() async throws -> any RemoteFileSystem {
        guard let handle = linkHandle, !isStopped else { throw MachineCommandError.notConnected }
        if case .attention(let failure) = current.connection,
            failure.blocksLogin { throw MachineCommandError.needsPerson }
        return try await handle.link.fileSystem()
    }

    // MARK: Supervision

    private func supervise() async {
        let handle = await links.makeLink(for: host)
        linkHandle = handle
        var attempt = 0
        while !Task.isCancelled {
            let failure = await runOneConnection(link: handle.link, attempt: attempt)
            live = nil
            guard !Task.isCancelled else { return }
            if current.connection == .online || current.lastConnectWasOnline { attempt = 0 }
            attempt += 1
            await waitAfter(failure, attempt: attempt)
        }
    }

    /// Connects, stays connected as long as it can, and says why it ended.
    private func runOneConnection(link: any HostLink, attempt: Int) async -> MachineFailure {
        setConnection(.connecting(attempt: attempt))
        update { $0.lastConnectWasOnline = false }
        do {
            let connection = try await backend.connect(over: link, sink: RuntimeSink(self))
            return try await run(connection)
        } catch {
            return backend.classify(error)
        }
    }

    private func run(_ connection: any BackendConnection) async throws -> MachineFailure {
        do {
            try await connection.start()
            live = connection
            update {
                $0.connection = .online
                $0.onlineEpoch += 1
                $0.lastConnectWasOnline = true
            }
            try await connection.follow()
            await connection.close()
            return .disconnected("the server closed the connection")
        } catch {
            await connection.close()
            throw error
        }
    }

    private func waitAfter(_ failure: MachineFailure, attempt: Int) async {
        if failure.needsPerson {
            setConnection(.attention(failure))
            await waitForRetry(after: nil)
        } else {
            let delay = configuration.backoff(failure, attempt)
            let retryAt = Date().addingTimeInterval(delay.seconds)
            setConnection(.backoff(BackoffInfo(failure: failure, attempt: attempt, retryAt: retryAt)))
            await waitForRetry(after: delay)
        }
    }

    // MARK: Waiting

    private func waitForRetry(after delay: Duration?) async {
        let token = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if Task.isCancelled || wait.takePendingRetry() {
                    continuation.resume()
                    return
                }
                wait.begin(token: token, continuation: continuation)
                guard let delay else { return }
                wait.timer = Task { [weak self] in
                    try? await Task.sleep(for: delay)
                    if !Task.isCancelled { await self?.timerFired(token) }
                }
            }
        } onCancel: {
            Task { await self.cancelWait() }
        }
    }

    private func timerFired(_ token: UUID) {
        wake(wait.finish(token: token))
    }

    private func cancelWait() {
        wake(wait.interrupt(retryPending: false))
    }

    /// Resumed here, outside of the wait's state changes.
    private func wake(_ continuation: CheckedContinuation<Void, Never>?) {
        continuation?.resume()
    }

    private func closeLink() async {
        let handle = linkHandle
        linkHandle = nil
        await handle?.close()
    }
}

// MARK: What the backend says

extension MachineRuntime {
    func located(_ location: BackendLocation) {
        update { $0.location = location }
    }

    func reached(_ info: BackendInfo) {
        update {
            $0.server = info
            $0.connection = .syncing
        }
    }

    func sessionChanged(_ session: SessionSnapshot, synced: Bool, generation: UInt64) {
        guard generation > sessionGeneration else { return }
        sessionGeneration = generation
        update {
            $0.session = session
            if synced {
                $0.lastSynced = Date()
                $0.refreshIsFailing = false
            }
        }
    }

    func refreshFailing(_ isFailing: Bool) {
        update { $0.refreshIsFailing = isFailing }
    }
}

/// The runtime as its backend's sink. Weak, so that a backend keeping it does not keep the runtime.
private final class RuntimeSink: BackendSink {
    weak let runtime: MachineRuntime?

    init(_ runtime: MachineRuntime) {
        self.runtime = runtime
    }

    func located(_ location: BackendLocation) async {
        await runtime?.located(location)
    }

    func reached(_ info: BackendInfo) async {
        await runtime?.reached(info)
    }

    func sessionChanged(_ session: SessionSnapshot, synced: Bool, generation: UInt64) async {
        await runtime?.sessionChanged(session, synced: synced, generation: generation)
    }

    func refreshFailing(_ isFailing: Bool) async {
        await runtime?.refreshFailing(isFailing)
    }
}

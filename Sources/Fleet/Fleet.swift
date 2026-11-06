import Domain
import Foundation
import HostLink
import MachineRuntime
import TerminalBackend

/// All machines at one moment, in the catalog's order.
public struct FleetSnapshot: Hashable, Sendable {
    public var machines: [MachineSnapshot]
    /// Grows with each change, so that someone holding a newer one can ignore a late older one.
    public var generation: UInt64

    public init(machines: [MachineSnapshot] = [], generation: UInt64 = 0) {
        self.machines = machines
        self.generation = generation
    }

    public func machine(_ id: MachineID) -> MachineSnapshot? {
        machines.first { $0.machine == id }
    }

    public var onlineCount: Int {
        machines.filter { $0.connection == .online }.count
    }
}

/// What the rest of the app can do with the fleet. Features depend on this, so tests can stand in for it.
public protocol FleetControlling: Sendable {
    func updates() async -> AsyncStream<FleetSnapshot>
    /// Now, which can be ahead of `updates`. After `perform` it includes what the operation did.
    func currentSnapshot() async -> FleetSnapshot
    func retry(_ machine: MachineID) async
    /// Network recovery, wake, foreground. Machines waiting for a person keep waiting.
    func retryBackingOff() async
    @discardableResult
    func perform(_ operation: WorkspaceOperation, on machine: MachineID) async throws -> WorkspaceOperationOutcome
    func startServer(on machine: MachineID) async throws
    /// A new connection from nothing: finding the backend, reaching its server, following its session, and terminals attach again.
    /// For after the backend on the machine changed.
    func reload(_ machine: MachineID) async
    /// The backend hands its server off to the binary the machine has now, then a reload. Programs in panes keep running.
    func restartServer(on machine: MachineID) async throws
    func binaryVersion(of machine: MachineID) async -> String?
    /// Updates the backend on the machine. Its server goes on running the old version until restarted.
    func updateBackend(on machine: MachineID) async throws -> BackendUpdateOutcome
    /// Each directory's git branch on the machine, for the sidebar. Empty when it cannot be asked.
    func gitBranches(on machine: MachineID, in directories: [String]) async -> [String: String]
    func terminalAccess(for machine: MachineID) async throws -> TerminalAccess
    /// Does not need the backend, see `MachineRuntime.fileSystem()`.
    func fileSystem(for machine: MachineID) async throws -> any RemoteFileSystem
}

public extension FleetControlling {
    func fileSystem(for machine: MachineID) async throws -> any RemoteFileSystem {
        throw FleetError.noSuchMachine
    }

    func reload(_ machine: MachineID) async {
        await retry(machine)
    }

    func restartServer(on machine: MachineID) async throws {
        throw FleetError.noSuchMachine
    }

    func binaryVersion(of machine: MachineID) async -> String? { nil }

    func updateBackend(on machine: MachineID) async throws -> BackendUpdateOutcome {
        throw FleetError.noSuchMachine
    }

    func gitBranches(on machine: MachineID, in directories: [String]) async -> [String: String] { [:] }
}

public enum FleetError: Error, Hashable, Sendable {
    case noSuchMachine
}

/// Follows the host list, keeps one `MachineRuntime` per enabled host, and aggregates what they report.
///
/// A runtime starting, failing or stopping never blocks another. There is nothing here about views, and
/// no RPC: operations go through a machine's runtime.
public actor Fleet: FleetControlling {
    private let hostUpdates: AsyncStream<[Domain.Host]>
    private let links: any MachineLinkFactory
    private let backend: any TerminalBackend
    private let configuration: RuntimeConfiguration

    private var hosts: [Domain.Host] = []
    private var running: [MachineID: RunningMachine] = [:]
    /// Runtimes being stopped, which `stop` still has to wait for.
    private var retiring: [UUID: Task<Void, Never>] = [:]
    private var follower: Task<Void, Never>?
    private var current = FleetSnapshot()
    private var observers: [UUID: AsyncStream<FleetSnapshot>.Continuation] = [:]

    private struct RunningMachine {
        let host: Domain.Host
        let runtime: MachineRuntime
        let forwarder: Task<Void, Never>
    }

    /// - Parameter hosts: the host list and its changes, normally `HostCatalog.updates()`.
    /// - Parameter backend: what keeps every machine's terminals: herdr, from the composition.
    public init(
        hosts: AsyncStream<[Domain.Host]>, backend: any TerminalBackend, links: any MachineLinkFactory,
        configuration: RuntimeConfiguration = .standard
    ) {
        hostUpdates = hosts
        self.backend = backend
        self.links = links
        self.configuration = configuration
    }

    /// Starts following the host list. Does nothing if already started.
    public func start() {
        guard follower == nil else { return }
        let updates = hostUpdates
        follower = Task { [weak self] in
            for await hosts in updates {
                await self?.follow(hosts)
            }
        }
    }

    /// Ends every runtime and waits for all of it.
    public func stop() async {
        follower?.cancel()
        await follower?.value
        follower = nil
        for id in Array(running.keys) { retire(id) }
        let tasks = Array(retiring.values)
        for task in tasks { await task.value }
        for observer in observers.values { observer.finish() }
        observers = [:]
    }

    public func updates() -> AsyncStream<FleetSnapshot> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: FleetSnapshot.self, bufferingPolicy: .bufferingNewest(1)
        )
        let id = UUID()
        observers[id] = continuation
        continuation.yield(current)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        return stream
    }

    private func removeObserver(_ id: UUID) {
        observers[id] = nil
    }

    public var snapshot: FleetSnapshot { current }

    public func currentSnapshot() -> FleetSnapshot { current }

    // MARK: Following the catalog

    /// The runtime for a host, as of the last list seen. For tests.
    public func runtime(for machine: MachineID) -> MachineRuntime? {
        running[machine]?.runtime
    }

    private func follow(_ hosts: [Domain.Host]) {
        self.hosts = hosts
        let wanted = Dictionary(hosts.filter(\.enabled).map { ($0.id, $0) }) { first, _ in first }
        for id in Array(running.keys) where wanted[id] == nil {
            retire(id)
        }
        for (id, host) in wanted {
            if let existing = running[id] {
                if existing.host.connectionSettings == host.connectionSettings {
                    running[id] = RunningMachine(host: host, runtime: existing.runtime, forwarder: existing.forwarder)
                } else {
                    // Counting on from the old runtime, or a pane waiting for "back online" after a count it saw would wait for
                    // ever: a new runtime counting from 0 reaches that same count again. Not its session, which may be another.
                    var counting = latest[id]
                    counting?.session = nil
                    counting?.lastSynced = nil
                    retire(id)
                    launch(host, continuing: counting)
                }
            } else {
                launch(host)
            }
        }
        publish()
    }

    private func launch(_ host: Domain.Host, continuing previous: MachineSnapshot? = nil) {
        let runtime = MachineRuntime(
            host: host, backend: backend, links: links, configuration: configuration, continuing: previous
        )
        let id = host.id
        let forwarder = Task { [weak self] in
            await runtime.start()
            for await update in await runtime.updates() {
                await self?.receive(update, from: id, runtime: runtime)
            }
        }
        running[id] = RunningMachine(host: host, runtime: runtime, forwarder: forwarder)
        // Until the new runtime's first update. Its revisions count from this one's, 0.
        if previous != nil { latest[id] = MachineRuntime.startingSnapshot(of: host, continuing: previous) }
    }

    /// In the background, since a machine can take seconds to let go, and others must not wait for it.
    private func retire(_ id: MachineID) {
        guard let machine = running.removeValue(forKey: id) else { return }
        latest[id] = nil
        let token = UUID()
        retiring[token] = Task { [weak self] in
            await machine.runtime.stop()
            await machine.forwarder.value
            await self?.finishRetiring(token)
        }
    }

    private func finishRetiring(_ token: UUID) {
        retiring[token] = nil
    }

    // MARK: Aggregating

    private var latest: [MachineID: MachineSnapshot] = [:]

    private func receive(_ update: MachineSnapshot, from id: MachineID, runtime: MachineRuntime) {
        // A retired runtime's last words must not bring its machine back.
        guard running[id]?.runtime === runtime else { return }
        if let known = latest[id], known.revision > update.revision { return }
        latest[id] = update
        publish()
    }

    private func publish() {
        let machines = hosts.map { host -> MachineSnapshot in
            var machine = latest[host.id]
                ?? MachineSnapshot(machine: host.id, name: host.name, session: host.herdrSession)
            machine.name = host.name
            machine.sidebarDetail = host.sidebarDetail
            machine.isLocal = host.isLocal
            return machine
        }
        guard machines != current.machines else { return }
        current = FleetSnapshot(machines: machines, generation: current.generation + 1)
        for observer in observers.values { observer.yield(current) }
    }

    // MARK: Commands

    public func retry(_ machine: MachineID) async {
        await running[machine]?.runtime.retry()
    }

    public func retryBackingOff() async {
        for machine in running.values { await machine.runtime.retryIfBackingOff() }
    }

    @discardableResult
    public func perform(
        _ operation: WorkspaceOperation, on machine: MachineID
    ) async throws -> WorkspaceOperationOutcome {
        guard let runtime = running[machine]?.runtime else { throw FleetError.noSuchMachine }
        let outcome = try await runtime.perform(operation)
        // Ahead of the stream, so that the caller can select what it just created.
        receive(await runtime.snapshot, from: machine, runtime: runtime)
        return outcome
    }

    public func startServer(on machine: MachineID) async throws {
        guard let runtime = running[machine]?.runtime else { throw FleetError.noSuchMachine }
        try await runtime.startServer()
    }

    public func reload(_ machine: MachineID) async {
        guard let host = running[machine]?.host else { return }
        let previous = latest[machine]
        retire(machine)
        launch(host, continuing: previous)
        publish()
    }

    public func restartServer(on machine: MachineID) async throws {
        guard let runtime = running[machine]?.runtime else { throw FleetError.noSuchMachine }
        try await runtime.handOffServer()
        await reload(machine)
    }

    public func binaryVersion(of machine: MachineID) async -> String? {
        await running[machine]?.runtime.binaryVersion()
    }

    public func gitBranches(on machine: MachineID, in directories: [String]) async -> [String: String] {
        await running[machine]?.runtime.gitBranches(in: directories) ?? [:]
    }

    public func updateBackend(on machine: MachineID) async throws -> BackendUpdateOutcome {
        guard let runtime = running[machine]?.runtime else { throw FleetError.noSuchMachine }
        return try await runtime.updateBackend()
    }

    public func terminalAccess(for machine: MachineID) async throws -> TerminalAccess {
        guard let runtime = running[machine]?.runtime else { throw FleetError.noSuchMachine }
        return try await runtime.terminalAccess()
    }

    public func fileSystem(for machine: MachineID) async throws -> any RemoteFileSystem {
        guard let runtime = running[machine]?.runtime else { throw FleetError.noSuchMachine }
        return try await runtime.fileSystem()
    }
}

extension Domain.Host {
    /// The settings whose change means reconnecting. A new name, or a new choice of sidebar line, does not.
    fileprivate var connectionSettings: [AnyHashable] {
        [address, port, user, auth, herdrSession, herdrPath, socks5, keepalive]
    }
}

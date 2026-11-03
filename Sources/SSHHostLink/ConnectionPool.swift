import Foundation
import HostLink
import SSHKit

public struct SSHHostLinkOptions: Sendable {
    /// Session channels per connection. sshd's default `MaxSessions` is 10, and a channel that was
    /// just closed can hold its slot a little longer, so this stays below the limit.
    public var sessionBudget = 8
    /// Connections for exec channels, including the first.
    public var maxConnections = 8
    /// Attempts on refused channels or dead connections before reporting the failure.
    public var maxOpenAttempts = 4
    /// How long a connection beyond the first, or the SFTP connection, stays open with nothing on it.
    public var idleTimeout: Duration = .seconds(30)
    /// A bound on each SFTP call but those moving file data, whose progress `Transfers` watches instead. A call past it gives
    /// its connection up, as an `sftp-server` that stopped answering would otherwise hold every call queued behind it.
    public var sftpCallTimeout: Duration = .seconds(60)
    /// How long a refused channel lowers a connection's budget to what it held then. A slot held by a closing channel comes back.
    public var refusalMemory: Duration = .seconds(30)
    /// Unknown host keys are refused unless a caller says otherwise. Trusting on first use is for tests.
    public var hostKeyPolicy = HostKeyPolicy.requireKnown

    public init() {}
}

/// The connections to one machine. See "SSHHostLink pool" in docs/ARCHITECTURE.md.
///
/// A connection is one TCP stream with one thread, and sshd allows a limited number of sessions on
/// each. The first connection carries all sockets, since they are not sessions and must not queue
/// behind anything, and takes exec channels up to its budget. Further connections come and go with
/// demand. SFTP gets a connection of its own, so bulk transfers do not add latency to terminals.
actor ConnectionPool {
    private final class Member {
        let connection: SSHConnection
        var opening = 0
        let budget: Int
        /// What sshd last refused at, and until when that is believed.
        var ceiling: (value: Int, until: ContinuousClock.Instant)?
        var lastUsed = ContinuousClock.now

        init(connection: SSHConnection, budget: Int) {
            self.connection = connection
            self.budget = budget
        }

        var load: Int { connection.sessionChannelCount + opening }

        var effectiveBudget: Int {
            guard let ceiling, ContinuousClock.now < ceiling.until else { return budget }
            return min(budget, ceiling.value)
        }

        var hasRoom: Bool { load < effectiveBudget }
    }

    let factory: ConnectionFactory
    let options: SSHHostLinkOptions
    private var members: [Member] = []
    private var dialing: Task<SSHConnection, any Error>?
    private var homeLookup: Task<RemotePath, any Error>?
    private var hasConnectionSet = false
    var sftp: SFTPLink?
    var sftpDialing: Task<SFTPLink, any Error>?
    private var reaper: Task<Void, Never>?
    var closed = false

    init(factory: ConnectionFactory, options: SSHHostLinkOptions) {
        self.factory = factory
        self.options = options
    }

    /// How many exec and socket connections are up, for tests.
    var connectionCount: Int {
        removeDead()
        return members.count
    }

    /// Tells what the dedicated SFTP connection is doing, for tests.
    var hasSFTPConnection: Bool { sftp?.connection.isAlive ?? false }

    /// Each connection's budget as it stands now, for tests.
    var budgetsForTesting: [Int] { members.map(\.effectiveBudget) }

    // MARK: Channels

    func openExec(_ command: String) async throws -> SSHChannel {
        var lastError: SSHError = .closed
        for _ in 0..<max(1, options.maxOpenAttempts) {
            let member = try await acquireSlot()
            do {
                let channel = try await member.connection.exec(command)
                member.opening -= 1
                return channel
            } catch let error as SSHError {
                member.opening -= 1
                lastError = error
                guard noteOpenFailure(error, on: member) else { throw error }
            }
        }
        throw lastError
    }

    /// Sockets always go on the first connection, as they do not count against `MaxSessions`.
    func openSocket(absolutePath path: String) async throws -> SSHChannel {
        var lastError: SSHError = .closed
        for _ in 0..<2 {
            let member = try await primary()
            do {
                return try await member.connection.openUnixSocket(path)
            } catch let error as SSHError {
                lastError = error
                guard case .disconnected = error else { throw error }
                removeDead()
            }
        }
        throw lastError
    }

    /// True if another attempt can help.
    private func noteOpenFailure(_ error: SSHError, on member: Member) -> Bool {
        switch error {
        case .channelRefused:
            // sshd answers `MaxSessions` with "connect failed", so the reason says nothing. This is the server's real limit, which
            // may be lower than the default, or a slot still held by a channel that is closing. So it holds for a while, and the
            // budget comes back after: a ceiling for good would only ever go down.
            member.ceiling = (max(1, member.connection.sessionChannelCount), .now + options.refusalMemory)
            return true
        case .disconnected, .closed:
            removeDead()
            return true
        default:
            return false
        }
    }

    private func acquireSlot() async throws -> Member {
        while true {
            try ensureOpen()
            removeDead()
            if let member = members.first(where: \.hasRoom) {
                member.opening += 1
                member.lastUsed = .now
                return member
            }
            guard members.count < options.maxConnections else {
                throw SSHError.channelRefused(.resourceShortage, "all connections to this host are at their limit")
            }
            _ = try await dial()
        }
    }

    private func primary() async throws -> Member {
        while true {
            try ensureOpen()
            removeDead()
            if let first = members.first { return first }
            _ = try await dial()
        }
    }

    func ensureOpen() throws {
        if closed { throw SSHError.closed }
    }

    /// One dial at a time, however many channels are waiting, so that a burst of opens does not
    /// run into sshd's `MaxStartups`. The waiters take slots when it finishes.
    private func dial() async throws -> SSHConnection {
        let task: Task<SSHConnection, any Error>
        if let dialing {
            task = dialing
        } else {
            let factory = factory
            task = Task {
                do {
                    let connection = try await factory.connect()
                    await self.adopt(connection)
                    return connection
                } catch {
                    self.dialFailed()
                    throw error
                }
            }
            dialing = task
        }
        return try await awaitCancellable(task)
    }

    private func adopt(_ connection: SSHConnection) async {
        dialing = nil
        guard !closed else {
            await connection.close()
            return
        }
        members.append(Member(connection: connection, budget: options.sessionBudget))
        hasConnectionSet = true
        startReaperIfNeeded()
    }

    private func dialFailed() {
        dialing = nil
    }

    private func removeDead() {
        members.removeAll { !$0.connection.isAlive }
        // Only losing a set that existed resets this. Before the first dial finishes the list is
        // empty too, and the lookup that is waiting for that dial has to stay.
        if members.isEmpty && hasConnectionSet {
            hasConnectionSet = false
            homeLookup = nil
        }
    }

    // MARK: Home

    /// `$HOME`, read once per set of connections. Sockets need it, because `direct-streamlocal`
    /// takes only absolute paths.
    func home() async throws -> RemotePath {
        removeDead()
        let task: Task<RemotePath, any Error>
        if let homeLookup {
            task = homeLookup
        } else {
            task = Task { try await self.readHome() }
            homeLookup = task
        }
        do {
            return try await awaitCancellable(task)
        } catch {
            homeLookup = nil
            throw error
        }
    }

    private func readHome() async throws -> RemotePath {
        let channel = try await openExec(#"printf %s "$HOME""#)
        var output = Data()
        while let chunk = try await channel.read() { output.append(chunk) }
        let status = try await channel.exitStatus()
        await channel.close()
        let text = String(bytes: output, encoding: .utf8) ?? ""
        guard status.code == 0, text.hasPrefix("/") else {
            throw SSHError.protocolFailure(code: status.code ?? -1, "cannot read the remote home directory")
        }
        return RemotePath(text)
    }

    // MARK: Idle connections

    /// Runs only while there is something to reap, and holds the pool weakly so it can go away.
    func startReaperIfNeeded() {
        guard reaper == nil, members.count > 1 || sftp != nil else { return }
        let period = options.idleTimeout / 2
        reaper = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: period)
                guard let self, await self.reapIdle() else { return }
            }
        }
    }

    /// Closes what stayed idle too long. False when nothing is left to watch.
    private func reapIdle() async -> Bool {
        removeDead()
        let now = ContinuousClock.now
        for member in members.dropFirst() where member.connection.channelCount > 0 || member.opening > 0 {
            member.lastUsed = now
        }
        let expired = members.dropFirst().filter { now - $0.lastUsed >= options.idleTimeout }
        members.removeAll { candidate in expired.contains { $0 === candidate } }
        for member in expired { await member.connection.close() }
        await reapSFTP()
        guard members.count > 1 || sftp != nil else {
            reaper = nil
            return false
        }
        return true
    }

    // MARK: Closing

    /// Closes everything, and waits for a dial in flight, so that nothing it brings back is left open.
    func close() async {
        closed = true
        reaper?.cancel()
        reaper = nil
        let inFlight = (dialing, sftpDialing)
        inFlight.0?.cancel()
        inFlight.1?.cancel()
        _ = await inFlight.0?.result
        _ = await inFlight.1?.result
        let all = members.map(\.connection) + [sftp?.connection].compactMap { $0 }
        members.removeAll()
        sftp = nil
        homeLookup = nil
        await withTaskGroup(of: Void.self) { group in
            for connection in all {
                group.addTask { await connection.close() }
            }
        }
    }
}

/// Waits for a shared task, leaving it running if only this waiter is cancelled.
func awaitCancellable<Value: Sendable>(_ task: Task<Value, any Error>) async throws -> Value {
    let gate = OneShotGate<Value>()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            gate.install(continuation)
            Task { gate.finish(await task.result) }
        }
    } onCancel: {
        gate.finish(.failure(HostLinkError.cancelled))
    }
}

private final class OneShotGate<Value: Sendable>: Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<Value, any Error>?
        var result: Result<Value, any Error>?
    }

    private let state = LockIsolated(State())

    /// Continuations are resumed outside the lock: a cancellation handler takes this lock while the
    /// task's status record is locked, and `resume` takes those two in the opposite order.
    func install(_ continuation: CheckedContinuation<Value, any Error>) {
        let ready = state.withLock { state -> Result<Value, any Error>? in
            if state.result == nil { state.continuation = continuation }
            return state.result
        }
        if let ready { continuation.resume(with: ready) }
    }

    func finish(_ result: Result<Value, any Error>) {
        let waiting = state.withLock { state -> CheckedContinuation<Value, any Error>? in
            guard state.result == nil else { return nil }
            state.result = result
            defer { state.continuation = nil }
            return state.continuation
        }
        waiting?.resume(with: result)
    }
}

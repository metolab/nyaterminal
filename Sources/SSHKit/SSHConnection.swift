import Foundation

/// One authenticated SSH connection, with its own thread that owns the libssh2 session.
///
/// Dropping the last reference to it and to its channels and SFTP clients closes it. Any number of
/// tasks may use it at once.
public final class SSHConnection: Sendable {
    let engine: ConnectionEngine

    public let hostKey: SSHHostKey
    public let negotiated: SSHNegotiatedAlgorithms

    /// Dials, handshakes, verifies the host key and authenticates. All libssh2 resources are gone
    /// again by the time this throws, including when the task is cancelled.
    public static func connect(_ configuration: SSHConfiguration) async throws -> SSHConnection {
        let socket = try await configuration.dialer.dial(
            host: configuration.host, port: configuration.port, timeout: configuration.connectTimeout
        )
        let engine = try ConnectionEngine(socket: socket, configuration: configuration)
        engine.start()
        do {
            let hostKey = try await engine.performHandshake()
            try await configuration.hostKeyVerifier.verify(hostKey)
            try await engine.authenticate()
            let negotiated = try await engine.run(label: "reading algorithms") { $0.negotiatedAlgorithms() }
            return SSHConnection(engine: engine, hostKey: hostKey, negotiated: negotiated)
        } catch {
            engine.requestStop()
            _ = await engine.waitForTermination()
            throw Self.connectError(error, engine: engine)
        }
    }

    /// If the engine died first, its reason says more than the operation that noticed it.
    private static func connectError(_ error: any Error, engine: ConnectionEngine) -> any Error {
        if case SSHError.disconnected(.local, _)? = error as? SSHError, Task.isCancelled { return SSHError.cancelled }
        if error is CancellationError { return SSHError.cancelled }
        return error
    }

    private init(engine: ConnectionEngine, hostKey: SSHHostKey, negotiated: SSHNegotiatedAlgorithms) {
        self.engine = engine
        self.hostKey = hostKey
        self.negotiated = negotiated
    }

    deinit {
        engine.requestStop()
    }

    /// Opens an exec channel running `command`. There is no PTY.
    public func exec(_ command: String) async throws -> SSHChannel {
        SSHChannel(core: try await engine.openExec(command), owner: self)
    }

    /// Connects to the Unix socket at the absolute `path` through a direct-streamlocal channel.
    public func openUnixSocket(_ path: String) async throws -> SSHChannel {
        SSHChannel(core: try await engine.openStreamLocal(path), owner: self)
    }

    /// - Parameter callTimeout: a bound on each call but those moving file data. `nil` for none.
    public func openSFTP(callTimeout: Duration? = nil) async throws -> SFTPClient {
        SFTPClient(session: try await engine.openSFTP(), owner: self, callTimeout: callTimeout)
    }

    /// Ends everything on the connection and waits until all its resources are released.
    public func close() async {
        engine.requestStop()
        _ = await engine.waitForTermination()
    }

    /// Waits for the connection to end, and returns why.
    public func waitUntilClosed() async -> SSHError {
        await engine.waitForTermination()
    }

    /// False once the connection has ended, or is on its way there.
    public var isAlive: Bool { engine.terminationError == nil }

    /// Open channels that count against the server's `MaxSessions`: exec and SFTP.
    public var sessionChannelCount: Int { engine.stats.snapshot.session }

    /// All open channels, including sockets.
    public var channelCount: Int { engine.stats.snapshot.all }

    /// A snapshot of how many received bytes are held per open channel.
    public func channelMemory() async throws -> [SSHChannelMemory] {
        try await engine.run(label: "reading channel state") { $0.channelMemorySnapshot() }
    }
}

/// How much of a channel's received data is in memory.
public struct SSHChannelMemory: Hashable, Sendable {
    /// Bytes decoded and waiting for the reader.
    public let bufferedForReader: Int
    /// Bytes received and held by libssh2 until the engine has room for them.
    public let queuedInLibrary: Int
    /// The receive window currently granted to the peer.
    public let window: Int
}

/// A duplex byte stream over one SSH channel.
///
/// Dropping the last reference closes the channel. A connection stays up while any of its channels
/// is referenced.
public final class SSHChannel: Sendable {
    private let core: ChannelCore
    private let owner: SSHConnection

    init(core: ChannelCore, owner: SSHConnection) {
        self.core = core
        self.owner = owner
    }

    deinit {
        core.requestClose()
    }

    /// Standard output or the socket's bytes, `nil` at end of stream. Bytes that were already
    /// received are returned before any terminal error. Reads must not overlap.
    public func read() async throws -> Data? {
        try await core.read()
    }

    /// Suspends until libssh2 has accepted all of `data`, which is what paces a fast writer.
    public func write(_ data: Data) async throws {
        try await core.write(data)
    }

    /// Sends end of file after all accepted writes. Reading continues.
    public func closeWrite() async throws {
        try await core.closeWrite()
    }

    /// Closes the channel: end of file, then for exec SIGTERM to the process, then the channel close.
    /// Waits until the server has released the channel, for at most a few seconds. If it takes longer
    /// than that, because the process ignores the signal, the channel keeps counting as open.
    public func close() async {
        await core.close()
    }

    /// Waits for the peer to close the channel. For exec, this carries the process's exit.
    public func exitStatus() async throws -> SSHExitStatus {
        try await core.exitStatus()
    }

    /// The newest bytes written to standard error, 64 KiB at most.
    public var stderrTail: Data { core.stderrTail }
}

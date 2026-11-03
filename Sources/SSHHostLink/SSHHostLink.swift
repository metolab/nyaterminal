import Domain
import Foundation
import HostLink
import SSHKit
import Vault

/// `HostLink` over SSH: a pool of connections to one machine.
public final class SSHHostLink: HostLink {
    let pool: ConnectionPool

    /// Nothing connects until the first call.
    /// - Parameter tuning: last chance to adjust each connection's settings, such as timeouts.
    public init(
        host: Domain.Host,
        keys: KeyVault,
        secrets: any SecretStore,
        knownHosts: KnownHostsStore,
        options: SSHHostLinkOptions = SSHHostLinkOptions(),
        tuning: (@Sendable (inout SSHConfiguration) -> Void)? = nil
    ) {
        let factory = ConnectionFactory(
            host: host, keys: keys, secrets: secrets, knownHosts: knownHosts,
            policy: options.hostKeyPolicy, tuning: tuning
        )
        pool = ConnectionPool(factory: factory, options: options)
    }

    /// The link a `MachineRuntime` runs on. An unknown or changed host key is refused and reported, never
    /// trusted, whatever the options' default is: only a person accepts a key, in the connection test.
    /// `scripts/check-boundaries.pl` makes this the only way to get a link from outside this target.
    public static func forMachineRuntime(
        host: Domain.Host, keys: KeyVault, secrets: any SecretStore, knownHosts: KnownHostsStore
    ) -> SSHHostLink {
        var options = SSHHostLinkOptions()
        options.hostKeyPolicy = .requireKnown
        return SSHHostLink(host: host, keys: keys, secrets: secrets, knownHosts: knownHosts, options: options)
    }

    public func openSocket(_ path: RemotePath) async throws -> any ByteStream {
        try await mappingErrors {
            let absolute = path.isAbsolute ? path : path.resolved(home: try await pool.home())
            return SSHByteStream(channel: try await pool.openSocket(absolutePath: absolute.value))
        }
    }

    public func exec(_ command: RemoteCommand) async throws -> any ByteStream {
        try await mappingErrors {
            SSHByteStream(channel: try await pool.openExec(command.commandLine), hasProcess: true)
        }
    }

    public func fileSystem() async throws -> any RemoteFileSystem {
        SSHRemoteFileSystem(pool: pool)
    }

    /// The remote home directory. It is read once per set of connections.
    public func home() async throws -> RemotePath {
        try await mappingErrors { try await pool.home() }
    }

    /// Connects, if needed, proving the settings work: address, proxy, host key, credentials.
    public func testConnection() async throws {
        _ = try await home()
    }

    /// Appends a public key line to the remote `~/.ssh/authorized_keys`, unless the key is there.
    @discardableResult
    public func installPublicKey(_ line: String) async throws -> AuthorizedKeysResult {
        try await AuthorizedKeys.install(line, on: self)
    }

    /// Ends all connections. Everything open on them ends with `.disconnected`, and later calls
    /// throw `.closed`.
    public func close() async {
        await pool.close()
    }

    /// Exec and socket connections currently up, not counting SFTP.
    public var connectionCount: Int {
        get async { await pool.connectionCount }
    }

    /// Whether the dedicated SFTP connection is up.
    public var hasFileSystemConnection: Bool {
        get async { await pool.hasSFTPConnection }
    }

    deinit {
        let pool = pool
        Task { await pool.close() }
    }
}

/// A channel, as the seam's stream type.
struct SSHByteStream: ByteStream {
    let channel: SSHChannel
    var hasProcess = false

    func read() async throws -> Data? {
        try await mappingErrors { try await channel.read() }
    }

    func write(_ data: Data) async throws {
        try await mappingErrors { try await channel.write(data) }
    }

    func closeWrite() async throws {
        try await mappingErrors { try await channel.closeWrite() }
    }

    func close() async {
        await channel.close()
    }

    func exitStatus() async throws -> RemoteExitStatus? {
        guard hasProcess else { return nil }
        return try await mappingErrors {
            let status = try await channel.exitStatus()
            return RemoteExitStatus(code: status.code, signal: status.signal)
        }
    }

    func stderrTail() async -> Data {
        channel.stderrTail
    }
}

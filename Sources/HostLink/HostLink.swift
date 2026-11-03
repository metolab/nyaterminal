/// The seam that keeps SSH and Local identical above the transport.
public protocol HostLink: Sendable {
    /// Connects to a Unix socket on the host. `~/` and relative paths are made absolute first.
    func openSocket(_ path: RemotePath) async throws -> any ByteStream
    func exec(_ command: RemoteCommand) async throws -> any ByteStream
    func fileSystem() async throws -> any RemoteFileSystem
}

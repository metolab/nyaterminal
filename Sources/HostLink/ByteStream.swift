import Foundation

/// How a remote process ended. A process killed by a signal has `signal` set and no `code`.
public struct RemoteExitStatus: Hashable, Sendable {
    public let code: Int32?
    public let signal: String?

    public init(code: Int32?, signal: String? = nil) {
        self.code = code
        self.signal = signal
    }
}

/// A duplex stream to a socket or process on the host.
///
/// Flow control is end to end. Bytes nobody reads stop being requested from the host, and `write`
/// suspends until the transport accepted them, so a slow side cannot grow memory without bound.
/// Every stream ends with `nil` from `read` or a thrown `HostLinkError`, including on disconnect.
public protocol ByteStream: Sendable {
    /// The next bytes, in order, or `nil` at end of stream. Buffered bytes are returned before a
    /// terminal error is thrown. Cancelling a pending read throws `.cancelled` and loses nothing.
    /// Reads must not overlap.
    func read() async throws -> Data?

    /// Returns once the transport accepted all of `data`. A cancelled write may already have sent
    /// a prefix, so the stream should then be closed if the bytes form records.
    func write(_ data: Data) async throws

    /// Half-close: sends end of file once all accepted writes are out. Reading continues.
    func closeWrite() async throws

    /// Closes both directions, ending a process with end of file and a SIGTERM, and waits for the
    /// transport to release the stream, for a few seconds at most. Safe to call more than once.
    /// Pending reads and writes end with `.closed`.
    func close() async

    /// Waits for the remote process to end. `nil` when the stream has no process, such as a socket.
    func exitStatus() async throws -> RemoteExitStatus?

    /// The newest bytes the process wrote to standard error. Older ones are discarded, so unread
    /// standard error can never stall standard output.
    func stderrTail() async -> Data
}

public extension ByteStream {
    func exitStatus() async throws -> RemoteExitStatus? { nil }
    func stderrTail() async -> Data { Data() }
}

public extension ByteStream {
    /// Reads to end of stream, failing beyond `limit` bytes so a surprise cannot exhaust memory.
    func readToEnd(limit: Int = 16 * 1024 * 1024) async throws -> Data {
        var collected = Data()
        while let chunk = try await read() {
            collected.append(chunk)
            if collected.count > limit { throw HostLinkError.protocolFailure("stream exceeded \(limit) bytes") }
        }
        return collected
    }
}

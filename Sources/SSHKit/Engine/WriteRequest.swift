import Foundation

/// One pending write. `offset` is touched only by the engine; `continuation` only under the lock of
/// the owning `ChannelCore`.
final class WriteRequest: @unchecked Sendable { // See above.
    let id: Int
    let data: Data
    var offset = 0
    /// libssh2 has the packet for this write in progress, so the same call must be repeated.
    var inFlight = false
    private var continuation: CheckedContinuation<Void, any Error>?

    init(id: Int, data: Data, continuation: CheckedContinuation<Void, any Error>) {
        self.id = id
        self.data = data
        self.continuation = continuation
    }

    var isAbandoned: Bool { continuation == nil }

    func abandon(with error: SSHError, into resumes: inout [() -> Void]) {
        guard let continuation else { return }
        self.continuation = nil
        resumes.append { continuation.resume(throwing: error) }
    }

    func succeed(into resumes: inout [() -> Void]) {
        guard let continuation else { return }
        self.continuation = nil
        resumes.append { continuation.resume() }
    }
}

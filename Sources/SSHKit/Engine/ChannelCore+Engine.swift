import Foundation

/// What the engine thread calls. All of it takes the core's lock.
extension ChannelCore {
    var closeRequested: Bool {
        lock.lock()
        defer { unlockAndResume() }
        return closeRequestedFlag
    }

    /// How many bytes the engine may take from the channel now. Reopens only at half full, so a
    /// reader taking small pieces does not cause a window update per piece.
    func inboundRoom() -> Int {
        lock.lock()
        defer { unlockAndResume() }
        if reader != nil { return inboundLimit }
        if engineWaitingForRoom || buffered >= inboundLimit {
            engineWaitingForRoom = true
            return 0
        }
        return inboundLimit - buffered
    }

    func deliver(_ data: Data) {
        lock.lock()
        defer { unlockAndResume() }
        guard !closeRequestedFlag else { return }
        if let waiting = reader {
            reader = nil
            pendingResumes.append { waiting.continuation.resume(returning: data) }
        } else {
            chunks.append(data)
            buffered += data.count
        }
    }

    func deliverStderr(_ data: Data) {
        lock.lock()
        defer { unlockAndResume() }
        stderrBuffer.append(data)
        if stderrBuffer.count > Self.stderrLimit {
            stderrBuffer = Data(stderrBuffer.suffix(Self.stderrLimit))
        }
    }

    func inboundFinished() {
        lock.lock()
        defer { unlockAndResume() }
        endInbound(.success(()))
    }

    func endInbound(_ end: Result<Void, SSHError>) {
        guard inboundEnd == nil else { return }
        inboundEnd = end
        guard let waiting = reader else { return }
        reader = nil
        pendingResumes.append { waiting.continuation.resume(with: end.map { nil }.mapError { $0 as any Error }) }
    }

    /// The write the engine should work on. Requests abandoned by their caller stay here until the
    /// engine drops them, since libssh2 may need the same call repeated to finish a sent packet.
    var currentWrite: WriteRequest? {
        lock.lock()
        defer { unlockAndResume() }
        return writes.first
    }

    func isAbandoned(_ request: WriteRequest) -> Bool {
        lock.lock()
        defer { unlockAndResume() }
        return request.isAbandoned
    }

    func finishCurrentWrite() {
        lock.lock()
        defer { unlockAndResume() }
        guard !writes.isEmpty else { return }
        writes.removeFirst().succeed(into: &pendingResumes)
    }

    var eofIsDue: Bool {
        lock.lock()
        defer { unlockAndResume() }
        return eofRequested && !eofSent && writes.isEmpty
    }

    func eofDidSend() {
        lock.lock()
        defer { unlockAndResume() }
        eofSent = true
        let waiters = eofWaiters
        pendingResumes.append { waiters.forEach { $0.continuation.resume() } }
        eofWaiters.removeAll()
    }

    /// No more writes. The head may still be in libssh2's hands, so requests stay for the engine.
    func endOutbound(_ error: SSHError) {
        guard outboundEnd == nil else { return }
        outboundEnd = error
        for request in writes { request.abandon(with: error, into: &pendingResumes) }
        let waiters = eofWaiters
        pendingResumes.append { waiters.forEach { $0.continuation.resume(throwing: error) } }
        eofWaiters.removeAll()
    }

    /// libssh2 refused a write. The channel can still deliver what the peer sends.
    func writeFailed(_ error: SSHError) {
        lock.lock()
        defer { unlockAndResume() }
        endOutbound(error)
    }

    /// The peer closed the channel, which ended the process if there was one.
    func remoteClosed(_ status: SSHExitStatus) {
        lock.lock()
        defer { unlockAndResume() }
        endInbound(.success(()))
        endOutbound(.closed)
        if exitResult == nil { finishExit(.success(status)) }
    }

    /// The channel is gone from the connection, so anything still pending ends with `error`.
    func released(error: SSHError?) {
        lock.lock()
        defer { unlockAndResume() }
        let failure = error ?? .closed
        endInbound(.failure(failure))
        endOutbound(failure)
        writes.removeAll()
        if exitResult == nil { finishExit(.failure(failure)) }
        released = true
        let waiters = closeWaiters
        pendingResumes.append { waiters.forEach { $0.resume() } }
        closeWaiters.removeAll()
    }

    func finishExit(_ result: Result<SSHExitStatus, SSHError>) {
        exitResult = result
        let waiters = exitWaiters
        pendingResumes.append { waiters.forEach { $0.continuation.resume(with: result.mapError { $0 as any Error }) } }
        exitWaiters.removeAll()
    }

    /// Bytes waiting for the reader, for diagnostics.
    var bufferedBytes: Int {
        lock.lock()
        defer { unlockAndResume() }
        return buffered
    }
}

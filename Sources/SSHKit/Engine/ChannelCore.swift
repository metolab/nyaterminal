import Foundation

/// How a remote process ended.
public struct SSHExitStatus: Hashable, Sendable {
    /// The exit code. `nil` if killed by a signal or if the server sent none.
    public let code: Int32?
    public let signal: String?
}

/// The meeting point between a channel's callers and the engine thread.
///
/// Nothing here touches libssh2. Callers wait on continuations, and the engine moves bytes in and
/// out and answers them. Inbound bytes are limited: when the buffer is full the engine stops
/// reading the channel, so its SSH window closes and the sender stops.
final class ChannelCore: @unchecked Sendable { // All state is guarded by `lock`.
    let lock = NSLock()
    let waker: Waker
    let inboundLimit: Int

    // Inbound
    var chunks: [Data] = []
    var firstChunk = 0
    var buffered = 0
    var engineWaitingForRoom = false
    var inboundEnd: Result<Void, SSHError>?
    var reader: Waiter<Data?>?
    var stderrBuffer = Data()
    static let stderrLimit = 64 * 1024
    private static let closeWaitLimit = Duration.seconds(5)

    // Outbound
    var writes: [WriteRequest] = []
    var outboundEnd: SSHError?
    var eofRequested = false
    var eofSent = false
    var eofWaiters: [Waiter<Void>] = []

    // Lifetime
    var closeRequestedFlag = false
    var released = false
    var closeWaiters: [CheckedContinuation<Void, Never>] = []
    var exitResult: Result<SSHExitStatus, SSHError>?
    var exitWaiters: [Waiter<SSHExitStatus>] = []
    var nextWaiterID = 0

    /// Continuations to resume once the lock is released.
    ///
    /// Never resume one while holding `lock`. A task being cancelled runs its cancellation handler
    /// with the task's status record locked, and that handler takes `lock`, while `resume` takes the
    /// status record lock. Doing both in opposite order deadlocks, and did in testing.
    var pendingResumes: [() -> Void] = []

    func unlockAndResume() {
        let resumes = pendingResumes
        pendingResumes.removeAll()
        lock.unlock()
        resumes.forEach { $0() }
    }

    init(waker: Waker, inboundLimit: Int) {
        self.waker = waker
        self.inboundLimit = inboundLimit
    }

    struct Waiter<Value> {
        let id: Int
        let continuation: CheckedContinuation<Value, any Error>
    }

    func makeWaiterID() -> Int {
        nextWaiterID += 1
        return nextWaiterID
    }

    // MARK: Caller side

    func read() async throws -> Data? {
        let id = allocateWaiterID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                defer { unlockAndResume() }
                if let chunk = popChunk() {
                    pendingResumes.append { continuation.resume(returning: chunk) }
                } else if let inboundEnd {
                    let end = inboundEnd.map { Data?.none }.mapError { $0 as any Error }
                    pendingResumes.append { continuation.resume(with: end) }
                } else if Task.isCancelled {
                    pendingResumes.append { continuation.resume(throwing: SSHError.cancelled) }
                } else if reader != nil {
                    let overlap = SSHError.protocolFailure(code: -1, "overlapping reads")
                    pendingResumes.append { continuation.resume(throwing: overlap) }
                } else {
                    reader = Waiter(id: id, continuation: continuation)
                }
            }
        } onCancel: {
            cancelRead(id)
        }
    }

    func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        let id = allocateWaiterID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                lock.lock()
                defer { unlockAndResume() }
                if let outboundEnd {
                    pendingResumes.append { continuation.resume(throwing: outboundEnd) }
                } else if eofRequested {
                    pendingResumes.append { continuation.resume(throwing: SSHError.closed) }
                } else if Task.isCancelled {
                    pendingResumes.append { continuation.resume(throwing: SSHError.cancelled) }
                } else {
                    writes.append(WriteRequest(id: id, data: data, continuation: continuation))
                    waker.wake()
                }
            }
        } onCancel: {
            cancelWrite(id)
        }
    }

    func closeWrite() async throws {
        let id = allocateWaiterID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                lock.lock()
                defer { unlockAndResume() }
                if let outboundEnd {
                    pendingResumes.append { continuation.resume(throwing: outboundEnd) }
                } else if eofSent {
                    pendingResumes.append { continuation.resume() }
                } else {
                    eofRequested = true
                    eofWaiters.append(Waiter(id: id, continuation: continuation))
                    waker.wake()
                }
            }
        } onCancel: {
            cancelEOFWait(id)
        }
    }

    /// Asks the engine to close the channel, without waiting. Safe from any thread, and from `deinit`.
    func requestClose() {
        lock.lock()
        defer { unlockAndResume() }
        guard !closeRequestedFlag else { return }
        closeRequestedFlag = true
        chunks.removeAll()
        firstChunk = 0
        buffered = 0
        endInbound(.failure(.closed))
        endOutbound(.closed)
        if exitResult == nil { finishExit(.failure(.closed)) }
        waker.wake()
    }

    /// Closes and waits until the channel is released, or until this task is cancelled. A process
    /// ignoring its signal cannot hold up the caller for long: its server slot stays counted, and
    /// the engine finishes the close whenever the server does.
    func close() async {
        requestClose()
        let timer = Task { [weak self] in
            try? await Task.sleep(for: Self.closeWaitLimit)
            if !Task.isCancelled { self?.releaseCloseWaiters() }
        }
        defer { timer.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                defer { unlockAndResume() }
                if released || Task.isCancelled {
                    pendingResumes.append { continuation.resume() }
                } else {
                    closeWaiters.append(continuation)
                }
            }
        } onCancel: {
            releaseCloseWaiters()
        }
    }

    func exitStatus() async throws -> SSHExitStatus {
        let id = allocateWaiterID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                defer { unlockAndResume() }
                if let exitResult {
                    pendingResumes.append { continuation.resume(with: exitResult.mapError { $0 as any Error }) }
                } else if Task.isCancelled {
                    pendingResumes.append { continuation.resume(throwing: SSHError.cancelled) }
                } else {
                    exitWaiters.append(Waiter(id: id, continuation: continuation))
                }
            }
        } onCancel: {
            cancelExitWait(id)
        }
    }

    var stderrTail: Data {
        lock.lock()
        defer { unlockAndResume() }
        return stderrBuffer
    }

    func allocateWaiterID() -> Int {
        lock.lock()
        defer { unlockAndResume() }
        return makeWaiterID()
    }

    func popChunk() -> Data? {
        guard firstChunk < chunks.count else { return nil }
        let chunk = chunks[firstChunk]
        firstChunk += 1
        buffered -= chunk.count
        if firstChunk == chunks.count {
            chunks.removeAll(keepingCapacity: true)
            firstChunk = 0
        }
        if engineWaitingForRoom && buffered <= inboundLimit / 2 {
            engineWaitingForRoom = false
            waker.wake()
        }
        return chunk
    }

    private func cancelRead(_ id: Int) {
        lock.lock()
        defer { unlockAndResume() }
        guard let waiting = reader, waiting.id == id else { return }
        reader = nil
        pendingResumes.append { waiting.continuation.resume(throwing: SSHError.cancelled) }
    }

    /// The engine might be half way through this write, so it is only marked for the engine to drop.
    private func cancelWrite(_ id: Int) {
        lock.lock()
        defer { unlockAndResume() }
        writes.first { $0.id == id }?.abandon(with: .cancelled, into: &pendingResumes)
        waker.wake()
    }

    private func cancelEOFWait(_ id: Int) {
        lock.lock()
        defer { unlockAndResume() }
        guard let index = eofWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = eofWaiters.remove(at: index)
        pendingResumes.append { waiter.continuation.resume(throwing: SSHError.cancelled) }
    }

    private func cancelExitWait(_ id: Int) {
        lock.lock()
        defer { unlockAndResume() }
        guard let index = exitWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = exitWaiters.remove(at: index)
        pendingResumes.append { waiter.continuation.resume(throwing: SSHError.cancelled) }
    }

    private func releaseCloseWaiters() {
        lock.lock()
        defer { unlockAndResume() }
        let waiters = closeWaiters
        pendingResumes.append { waiters.forEach { $0.resume() } }
        closeWaiters.removeAll()
    }
}

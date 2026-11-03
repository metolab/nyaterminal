import Foundation
import os

/// Stops the frame reader while the parser is behind. Reading is pull based, so not reading is all it takes: the
/// transport's window closes and the server coalesces. Nothing buffers while this is shut.
final class BackpressureGate: Sendable {
    private struct State {
        var isShut = false
        var waiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func setShut(_ shut: Bool) {
        let released = state.withLock { state -> [CheckedContinuation<Void, any Error>] in
            state.isShut = shut
            guard !shut else { return [] }
            defer { state.waiters = [:] }
            return Array(state.waiters.values)
        }
        for waiter in released { waiter.resume() }
    }

    var isShut: Bool { state.withLock(\.isShut) }

    /// Returns at once while open. Throws `CancellationError` when cancelled, so a stuck parser cannot hold a stream
    /// open after its owner let go. Resumes outside the lock, which a cancellation handler also takes.
    func waitUntilOpen() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let result = state.withLock { state -> Result<Void, any Error>? in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if !state.isShut { return .success(()) }
                    state.waiters[id] = continuation
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
            waiter?.resume(throwing: CancellationError())
        }
    }
}

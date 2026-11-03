import Foundation
import HostLink
import os

/// A connection can stay up and answer its keepalive while nothing moves: a stopped `sftp-server`, or a call stuck on a dead network
/// mount on a Local machine. No call on the SFTP path has a deadline of its own, as a big write can rightly take long. So what is
/// bounded is progress: an attempt with no bytes moved and nothing answered for `TransferLimits.stallTimeout` gives up on its
/// connection, and is retried like one that dropped. See the M5 decisions in docs/ARCHITECTURE.md.
extension TransferJob {
    func boundedByProgress<Value: Sendable>(
        _ fileSystem: any RemoteFileSystem, _ body: @escaping @Sendable (any RemoteFileSystem) async throws -> Value
    ) async throws -> Value {
        try await ProgressBound.run(on: fileSystem, limit: limits.stallTimeout, activity: { await self.activity }, body)
    }
}

/// `body` on `fileSystem`, given up with `HostLinkError.timedOut` and the connection abandoned once `activity` has not moved for
/// `limit`. For transfers and for pasted files alike.
enum ProgressBound {
    static func run<Value: Sendable>(
        on fileSystem: any RemoteFileSystem, limit: Duration, activity: @escaping @Sendable () async -> UInt64,
        _ body: @escaping @Sendable (any RemoteFileSystem) async throws -> Value
    ) async throws -> Value {
        let answer = FirstAnswer<Value>()
        // Not a child: a stuck call cannot hold up the answer, and a local file call on a dead mount may never end.
        let work = Task {
            do {
                answer.give(.success(try await body(fileSystem)))
            } catch {
                answer.give(.failure(error))
            }
        }
        // It outlives a cancellation of this job on purpose: a cancelled attempt tidies up on the same stuck connection.
        let watch = Task {
            guard await sawNoProgress(for: limit, activity: activity) else { return }
            // In this order: what the work says as it is cancelled is not the answer, and the next try must find a new connection.
            guard answer.stopListeningToWork() else { return }
            work.cancel()
            await fileSystem.abandonConnection()
            answer.giveFromWatch(.failure(HostLinkError.timedOut("no progress for \(limit)")))
        }
        defer { watch.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { answer.install($0) }
        } onCancel: {
            work.cancel()
        }
    }

    private static func sawNoProgress(for limit: Duration, activity: () async -> UInt64) async -> Bool {
        var seen = await activity()
        var since = ContinuousClock.now
        while !Task.isCancelled {
            try? await Task.sleep(for: min(limit / 4, .seconds(1)))
            let now = await activity()
            if now != seen {
                seen = now
                since = .now
            } else if ContinuousClock.now - since >= limit {
                return true
            }
        }
        return false
    }
}

/// Whichever comes first, the work or the watch, and it is said once.
private final class FirstAnswer<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, any Error>?
        var answer: Result<Value, any Error>?
        var isIgnoringWork = false
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    func install(_ continuation: CheckedContinuation<Value, any Error>) {
        let known = state.withLockUnchecked { state -> Result<Value, any Error>? in
            if state.answer == nil { state.continuation = continuation }
            return state.answer
        }
        if let known { continuation.resume(with: known) }
    }

    func give(_ result: Result<Value, any Error>) {
        settle(result, fromWork: true)
    }

    /// False if the work has already answered.
    func stopListeningToWork() -> Bool {
        state.withLockUnchecked { state in
            guard state.answer == nil else { return false }
            state.isIgnoringWork = true
            return true
        }
    }

    func giveFromWatch(_ result: Result<Value, any Error>) {
        settle(result, fromWork: false)
    }

    private func settle(_ result: Result<Value, any Error>, fromWork: Bool) {
        let waiting = state.withLockUnchecked { state -> CheckedContinuation<Value, any Error>? in
            guard state.answer == nil, !(fromWork && state.isIgnoringWork) else { return nil }
            state.answer = result
            defer { state.continuation = nil }
            return state.continuation
        }
        waiting?.resume(with: result)
    }
}

import Foundation

/// Moves a value to the engine thread without it being `Sendable`. Used for values that only that
/// thread touches once they are posted, such as a step closure capturing libssh2 state.
struct EngineOnly<Value>: @unchecked Sendable { // Created on the caller, used only on the engine thread.
    let value: Value

    init(_ value: Value) {
        self.value = value
    }
}

/// The caller's side of an operation: resumes exactly once with a result, a cancellation or a
/// timeout, whichever is first. The engine keeps stepping a started operation regardless, since
/// libssh2 state cannot be abandoned, and cleans up the late result.
final class Completion<Value: Sendable>: @unchecked Sendable { // All state is guarded by `lock`.
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, any Error>?
    private var resolved = false

    /// Continuations are always resumed outside the lock. See `ChannelCore.pendingResumes`.
    func install(_ continuation: CheckedContinuation<Value, any Error>) {
        lock.lock()
        let answerNow = resolved || Task.isCancelled
        if answerNow {
            resolved = true
        } else {
            self.continuation = continuation
        }
        lock.unlock()
        if answerNow { continuation.resume(throwing: SSHError.cancelled) }
    }

    /// False if the caller was already answered, so the value is the engine's to dispose of.
    func succeed(_ value: Value) -> Bool {
        guard let taken = resolve() else { return false }
        taken.continuation?.resume(returning: value)
        return true
    }

    func fail(_ error: SSHError) {
        resolve()?.continuation?.resume(throwing: error)
    }

    /// Marks this resolved, and hands over the continuation. `nil` if it already was.
    private func resolve() -> (continuation: CheckedContinuation<Value, any Error>?, Void)? {
        lock.lock()
        defer { lock.unlock() }
        guard !resolved else { return nil }
        resolved = true
        let taken = continuation
        continuation = nil
        return (taken, ())
    }

    var isResolved: Bool {
        lock.lock()
        defer { lock.unlock() }
        return resolved
    }
}

/// One operation in a queue. `step` is retried until it is finished.
final class EngineOp {
    enum Outcome {
        case blocked
        case finished
    }

    private let step: (ConnectionEngine) -> Outcome
    private let failure: (SSHError) -> Void
    private let isAbandoned: () -> Bool
    let deadline: PollDeadline?
    private let timeoutLabel: String
    private(set) var started = false

    init(
        deadline: PollDeadline?,
        timeoutLabel: String,
        isAbandoned: @escaping () -> Bool,
        failure: @escaping (SSHError) -> Void,
        step: @escaping (ConnectionEngine) -> Outcome
    ) {
        self.deadline = deadline
        self.timeoutLabel = timeoutLabel
        self.isAbandoned = isAbandoned
        self.failure = failure
        self.step = step
    }

    func run(on engine: ConnectionEngine) -> Outcome {
        started = true
        return step(engine)
    }

    func fail(_ error: SSHError) {
        failure(error)
    }

    /// Gives up on the caller's behalf if time ran out. A started operation keeps running.
    func checkDeadline() {
        if deadline?.isExpired == true { failure(.timedOut(timeoutLabel)) }
    }

    /// True if nothing was done yet and nobody is waiting, so it can simply be dropped.
    var canBeDropped: Bool { !started && isAbandoned() }
}

/// Operations that must not overlap, because libssh2 keeps their state in one shared place.
/// Channel opens share session state, and SFTP calls share per-SFTP state.
final class OpQueue: @unchecked Sendable { // Touched only on the engine thread.
    private var ops: [EngineOp] = []
    private var closedWith: SSHError?

    var isEmpty: Bool { ops.isEmpty }

    func append(_ operation: EngineOp) {
        if let closedWith {
            operation.fail(closedWith)
        } else {
            ops.append(operation)
        }
    }

    /// Fails what is queued, and anything queued from now on.
    func close(with error: SSHError) {
        closedWith = error
        failAll(error)
    }

    /// Steps the head. True if it finished, which means the next one can go.
    func runHead(on engine: ConnectionEngine) -> Bool {
        ops.forEach { $0.checkDeadline() }
        while let head = ops.first, head.canBeDropped { ops.removeFirst() }
        guard let head = ops.first else { return false }
        guard head.run(on: engine) == .finished else { return false }
        // A finishing operation may have closed this queue, which empties it.
        if !ops.isEmpty { ops.removeFirst() }
        return true
    }

    func failAll(_ error: SSHError) {
        ops.forEach { $0.fail(error) }
        ops.removeAll()
    }

    /// The earliest deadline still to come of any operation waiting for an answer. One that has passed has already said so to its
    /// caller (`checkDeadline`), and a started operation goes on running past it: counting it made every poll return at once, and the
    /// engine thread spun until the server answered.
    var nextDeadline: PollDeadline? {
        ops.compactMap(\.deadline).filter { !$0.isExpired }.min { $0.remainingMilliseconds < $1.remainingMilliseconds }
    }
}

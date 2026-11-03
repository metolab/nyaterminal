import Foundation

/// The retry wait's state. A plain value, so that each transition is obvious.
struct RetryWait {
    private var waiter: CheckedContinuation<Void, Never>?
    private var token: UUID?
    private var pendingRetry = false
    var timer: Task<Void, Never>?

    mutating func takePendingRetry() -> Bool {
        defer { pendingRetry = false }
        return pendingRetry
    }

    mutating func begin(token: UUID, continuation: CheckedContinuation<Void, Never>) {
        self.token = token
        waiter = continuation
    }

    mutating func finish(token: UUID) -> CheckedContinuation<Void, Never>? {
        guard token == self.token else { return nil }
        return interrupt(retryPending: false)
    }

    /// Ends the current wait, if any. A retry asked for while connecting is remembered for the next wait.
    mutating func interrupt(retryPending: Bool) -> CheckedContinuation<Void, Never>? {
        timer?.cancel()
        timer = nil
        token = nil
        defer { waiter = nil }
        if waiter == nil && retryPending { pendingRetry = true }
        return waiter
    }
}

extension Duration {
    var seconds: TimeInterval {
        let parts = components
        return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
    }
}

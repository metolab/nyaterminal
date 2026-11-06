import Foundation
import TerminalBackend

/// The task of the current attach, and the ways to end it: politely with `terminal.release`, which gets a bounded time to
/// be answered, or at once. There is at most one, and whoever owns this hears exactly once how it ended.
@MainActor
final class AttachRunner {
    private struct Running {
        let id: UUID
        let task: Task<Void, Never>
        let outbox: TerminalOutbox
        var isReleasing = false
    }

    private let releaseTimeout: Duration
    private var running: Running?
    private var releaseTimer: Task<Void, Never>?

    init(releaseTimeout: Duration) {
        self.releaseTimeout = releaseTimeout
    }

    var isRunning: Bool { running != nil }

    func isCurrent(_ id: UUID) -> Bool { running?.id == id }

    func start(
        _ attachment: TerminalAttachment, id: UUID, outbox: TerminalOutbox,
        ended: @escaping @MainActor (TerminalEnd, _ wasReleasing: Bool) -> Void
    ) {
        let task = Task { [weak self] in
            let end = await attachment.run()
            guard let self, let wasReleasing = self.finished(id) else { return }
            ended(end, wasReleasing)
        }
        running = Running(id: id, task: task, outbox: outbox)
    }

    private func finished(_ id: UUID) -> Bool? {
        guard let current = running, current.id == id else { return nil }
        running = nil
        releaseTimer?.cancel()
        releaseTimer = nil
        return current.isReleasing
    }

    /// Asks the server to let go, and closes the channel anyway if it does not answer in time.
    func release() {
        guard var current = running, !current.isReleasing else { return }
        current.isReleasing = true
        running = current
        current.outbox.add(.release)
        let task = current.task
        let timeout = releaseTimeout
        releaseTimer = Task {
            try? await Task.sleep(for: timeout)
            if !Task.isCancelled { task.cancel() }
        }
    }

    /// Ends it now, for a reason that makes a polite goodbye pointless.
    func cancel() {
        guard var current = running else { return }
        current.isReleasing = true
        running = current
        current.task.cancel()
    }

    /// Releases and waits for everything to be gone.
    func finish() async {
        guard let task = running?.task else { return }
        release()
        await task.value
    }
}

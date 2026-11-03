import Domain
import Foundation
import HostLink

/// All transfers in the app: one queue per machine, independent of each other. This only routes calls and gathers what they
/// report, so a machine that is slow or gone cannot hold another's up.
public actor TransferCenter {
    private let provider: any FileSystemProviding
    private let limits: TransferLimits
    private var queues: [MachineID: TransferQueue] = [:]
    private var observers: [UUID: AsyncStream<[TransferRecord]>.Continuation] = [:]
    private var isPublishScheduled = false

    public init(provider: any FileSystemProviding, limits: TransferLimits = .standard) {
        self.provider = provider
        self.limits = limits
    }

    private func queue(for machine: MachineID) -> TransferQueue {
        if let queue = queues[machine] { return queue }
        let queue = TransferQueue(machine: machine, provider: provider, limits: limits) { [weak self] in
            Task { await self?.schedulePublish() }
        }
        queues[machine] = queue
        return queue
    }

    @discardableResult
    public func enqueue(_ request: TransferRequest, on machine: MachineID) async -> TransferID {
        await queue(for: machine).enqueue(request)
    }

    public func cancel(_ id: TransferID, on machine: MachineID) async {
        await queues[machine]?.cancel(id)
    }

    public func retry(_ id: TransferID, on machine: MachineID) async {
        await queues[machine]?.retry(id)
    }

    public func resolve(_ id: TransferID, on machine: MachineID, _ answer: ConflictAnswer) async {
        await queues[machine]?.resolve(id, answer)
    }

    public func clearFinished(on machine: MachineID) async {
        await queues[machine]?.clearFinished()
    }

    /// The machine may be reachable again. Waiting jobs try now instead of sitting out their backoff.
    public func connectivityChanged(on machine: MachineID) async {
        await queues[machine]?.connectivityChanged()
    }

    public func records(on machine: MachineID) async -> [TransferRecord] {
        await queues[machine]?.snapshot ?? []
    }

    public func record(_ id: TransferID, on machine: MachineID) async -> TransferRecord? {
        await records(on: machine).first { $0.id == id }
    }

    /// Everything, now and on each change, at most about ten times a second. The newest replaces what was not read yet.
    public func updates() async -> AsyncStream<[TransferRecord]> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: [TransferRecord].self, bufferingPolicy: .bufferingNewest(1)
        )
        let id = UUID()
        observers[id] = continuation
        continuation.yield(await allRecords())
        continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        return stream
    }

    public func waitForAll(on machine: MachineID) async {
        await queues[machine]?.waitForAll()
    }

    public func stop() async {
        for queue in queues.values { await queue.cancelAll() }
        for queue in queues.values { await queue.waitForAll() }
        for observer in observers.values { observer.finish() }
        observers = [:]
    }

    /// Temporary files waiting to be removed from a machine. For tests.
    public func waitingCleanups(on machine: MachineID) async -> Int {
        await queues[machine]?.waitingCleanups ?? 0
    }

    private func removeObserver(_ id: UUID) {
        observers[id] = nil
    }

    private func schedulePublish() {
        guard !isPublishScheduled else { return }
        isPublishScheduled = true
        let interval = limits.progressInterval
        Task {
            try? await Task.sleep(for: interval / 2)
            await self.publishNow()
        }
    }

    private func publishNow() async {
        isPublishScheduled = false
        let all = await allRecords()
        for observer in observers.values { observer.yield(all) }
    }

    private func allRecords() async -> [TransferRecord] {
        var all: [TransferRecord] = []
        for queue in queues.values { all += await queue.snapshot }
        return all
    }
}

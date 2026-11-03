import Domain
import Foundation
import HostLink

/// One machine's transfers. Nothing here knows of another machine: each has its own queue, its own limit and its own connection.
actor TransferQueue {
    let machine: MachineID
    private let provider: any FileSystemProviding
    private let limits: TransferLimits
    private let publish: @Sendable () -> Void

    private var records: [TransferID: TransferRecord] = [:]
    private var order: [TransferID] = []
    private var tasks: [TransferID: Task<Void, Never>] = [:]
    private var decisions: [TransferID: CheckedContinuation<ConflictAnswer, any Error>] = [:]
    /// Temporary files whose removal failed, because the connection was gone. Tried again when one is next up.
    private var leftovers: Set<RemotePath> = []
    private var wakeGeneration: UInt64 = 0
    private var lastPublish = ContinuousClock.now

    init(
        machine: MachineID, provider: any FileSystemProviding, limits: TransferLimits,
        publish: @escaping @Sendable () -> Void
    ) {
        self.machine = machine
        self.provider = provider
        self.limits = limits
        self.publish = publish
    }

    var snapshot: [TransferRecord] { order.compactMap { records[$0] } }

    func enqueue(_ request: TransferRequest) -> TransferID {
        let id = TransferID()
        records[id] = TransferRecord(id: id, machine: machine, request: request)
        order.append(id)
        trimFinished()
        startWhatCan()
        publishNow()
        return id
    }

    func cancel(_ id: TransferID) {
        guard let record = records[id], !record.state.isFinal else { return }
        if let task = tasks[id] {
            task.cancel()
            decisions.removeValue(forKey: id)?.resume(throwing: CancellationError())
        } else {
            records[id]?.state = .cancelled
            publishNow()
        }
    }

    func cancelAll() {
        for id in order { cancel(id) }
    }

    /// Runs a failed or cancelled transfer again, from the beginning.
    func retry(_ id: TransferID) {
        guard let record = records[id], record.state.isFinal, record.state != .finished,
            tasks[id] == nil else { return }
        records[id] = TransferRecord(id: id, machine: machine, request: record.request)
        startWhatCan()
        publishNow()
    }

    func resolve(_ id: TransferID, _ answer: ConflictAnswer) {
        decisions.removeValue(forKey: id)?.resume(returning: answer)
    }

    func clearFinished() {
        let gone = order.filter { records[$0]?.state.isFinal == true && tasks[$0] == nil }
        for id in gone { records[id] = nil }
        order.removeAll { records[$0] == nil }
        publishNow()
    }

    /// The machine may be back. Whoever is waiting to try again does so now, and old temporary files get another chance.
    func connectivityChanged() {
        wakeGeneration += 1
        guard !leftovers.isEmpty else { return }
        let paths = leftovers
        leftovers = []
        let provider = provider
        let machine = machine
        Task {
            guard let fileSystem = try? await provider.fileSystem(for: machine) else {
                for path in paths { self.remember(temporary: path) }
                return
            }
            for path in paths {
                do {
                    try await fileSystem.removeFile(path)
                } catch where TransferErrors.isTransient(error) {
                    self.remember(temporary: path)
                } catch {
                    // Gone, or not ours to remove any more.
                }
            }
        }
    }

    var waitingCleanups: Int { leftovers.count }

    /// Waits for every job to end. For tests and for shutting down.
    func waitForAll() async {
        while let task = tasks.values.first { await task.value }
    }

    // MARK: Running

    private func startWhatCan() {
        for id in order where tasks.count < limits.maxConcurrentJobs && records[id]?.state == .queued
            && tasks[id] == nil {
            guard let request = records[id]?.request else { continue }
            let job = TransferJob(id: id, request: request, limits: limits, host: self)
            tasks[id] = Task { [weak self] in
                await self?.finish(id, outcome: await Self.outcome(of: job, request: request))
            }
        }
    }

    private static func outcome(of job: TransferJob, request: TransferRequest) async -> TransferState {
        do {
            try await job.run()
            return .finished
        } catch where TransferErrors.isCancellation(error) || Task.isCancelled {
            return .cancelled
        } catch {
            return .failed(TransferErrors.failure(from: error, path: request.name))
        }
    }

    private func finish(_ id: TransferID, outcome: TransferState) {
        tasks[id] = nil
        decisions.removeValue(forKey: id)?.resume(throwing: CancellationError())
        records[id]?.state = outcome
        trimFinished()
        startWhatCan()
        publishNow()
    }

    private func trimFinished() {
        let finished = order.filter { records[$0]?.state.isFinal == true && tasks[$0] == nil }
        for id in finished.dropLast(limits.keptRecords) { records[id] = nil }
        order.removeAll { records[$0] == nil }
    }

    private func publishNow() {
        lastPublish = .now
        publish()
    }
}

extension TransferQueue: TransferJobHost {
    func update(_ id: TransferID, publishNow now: Bool, _ change: @Sendable (inout TransferRecord) -> Void) {
        guard var record = records[id] else { return }
        change(&record)
        records[id] = record
        if now || ContinuousClock.now - lastPublish >= limits.progressInterval { publishNow() }
    }

    func decide(_ id: TransferID, _ conflict: TransferConflict) async throws -> ConflictAnswer {
        try Task.checkCancellation()
        records[id]?.state = .waitingForDecision(conflict)
        publishNow()
        return try await withCheckedThrowingContinuation { decisions[id] = $0 }
    }

    /// Sleeps, in short steps, so that `connectivityChanged` can cut it short and a cancel ends it.
    func pause(_ delay: Duration) async throws {
        let generation = wakeGeneration
        let end = ContinuousClock.now + delay
        while ContinuousClock.now < end, wakeGeneration == generation {
            try await Task.sleep(for: min(.milliseconds(100), delay))
        }
    }

    func remember(temporary path: RemotePath) {
        leftovers.insert(path)
    }

    func fileSystem() async throws -> any RemoteFileSystem {
        try await provider.fileSystem(for: machine)
    }
}

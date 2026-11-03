import Domain
import Foundation
import HostLink

/// How a job reaches the queue that runs it.
protocol TransferJobHost: Sendable {
    func update(_ id: TransferID, publishNow: Bool, _ change: @Sendable (inout TransferRecord) -> Void) async
    func decide(_ id: TransferID, _ conflict: TransferConflict) async throws -> ConflictAnswer
    func pause(_ delay: Duration) async throws
    func remember(temporary path: RemotePath) async
    func fileSystem() async throws -> any RemoteFileSystem
}

/// A person's answer to a conflict, and whether it stands for the rest of the job.
public struct ConflictAnswer: Hashable, Sendable {
    public let decision: ConflictDecision
    public let appliesToRest: Bool

    public init(decision: ConflictDecision, appliesToRest: Bool = false) {
        self.decision = decision
        self.appliesToRest = appliesToRest
    }
}

/// One job, from its plan to its last file. It does one file at a time, and only ever on its own task.
///
/// Every file goes to a temporary name beside its target, and becomes the target by a rename once it is whole. So a cancel or a
/// failure at any moment leaves the target as it was. See "Decisions from phase M4" in docs/ARCHITECTURE.md.
actor TransferJob {
    let id: TransferID
    let request: TransferRequest
    let limits: TransferLimits
    let host: any TransferJobHost
    private var policy: ConflictPolicy
    private var bytesMoved: UInt64 = 0
    /// Goes up whenever something moved or a server answered, for `boundedByProgress`.
    private(set) var activity: UInt64 = 0
    private var bytesSinceReport: UInt64 = 0
    private var lastReport = ContinuousClock.now
    private var isReconnecting = false

    init(id: TransferID, request: TransferRequest, limits: TransferLimits, host: any TransferJobHost) {
        self.id = id
        self.request = request
        self.limits = limits
        self.host = host
        policy = request.policy
    }

    func run() async throws {
        await host.update(id, publishNow: true) { $0.state = .scanning }
        switch request {
        case .download(let remote, let directory, _):
            let plan = try await retrying(path: remote.value) { fileSystem in
                try await RemotePlanner(fileSystem: fileSystem, limits: self.limits) { await self.noteActivity() }
                    .plan(source: remote)
            }
            try await runDownload(plan, destination: LocalDestination(root: directory))
        case .upload(let local, let directory, _):
            let didAccess = local.startAccessingSecurityScopedResource()
            defer { if didAccess { local.stopAccessingSecurityScopedResource() } }
            let plan = try LocalPlanner(limits: limits).plan(source: local)
            try await runUpload(plan, directory: directory)
        }
        await flushProgress()
        await host.update(id, publishNow: true) { $0.state = .finished }
    }

    func begin(_ plan: TransferPlan) async {
        let notes = Array(plan.notes.prefix(limits.maxNotes))
        await host.update(id, publishNow: true) { record in
            record.state = .running
            record.progress.bytesTotal = plan.totalBytes
            record.progress.filesTotal = plan.files.count
            record.notes = notes
            record.noteCount = plan.notes.count
        }
    }

    // MARK: Progress

    func noteActivity() {
        activity &+= 1
    }

    func moved(_ count: Int) async {
        noteActivity()
        bytesMoved += UInt64(count)
        bytesSinceReport += UInt64(count)
        guard ContinuousClock.now - lastReport >= limits.progressInterval else { return }
        await flushProgress()
    }

    /// A restart takes back what it had counted.
    func rewound(_ count: UInt64) async {
        await flushProgress()
        await host.update(id, publishNow: false) { $0.progress.bytesDone -= min(count, $0.progress.bytesDone) }
    }

    func flushProgress() async {
        let bytes = bytesSinceReport
        bytesSinceReport = 0
        lastReport = .now
        guard bytes > 0 else { return }
        await host.update(id, publishNow: false) { $0.progress.bytesDone += bytes }
    }

    func finishFile(result: String?) async {
        await flushProgress()
        await host.update(id, publishNow: false) { record in
            record.progress.filesDone += 1
            if let result { record.lastResult = result }
        }
    }

    /// A left-out file's bytes still count, so that the bar reaches its end.
    func skipCounted(_ file: PlannedFile) async {
        await moved(Int(clamping: file.size ?? 0))
        await finishFile(result: nil)
    }

    func addNote(_ path: String, _ reason: TransferNote.Reason) async {
        let limit = limits.maxNotes
        let note = TransferNote(path: SafeName.display(path), reason: reason)
        await host.update(id, publishNow: false) { record in
            record.noteCount += 1
            if record.notes.count < limit { record.notes.append(note) }
        }
    }

    // MARK: Conflicts

    /// What happens to a target that exists. `nil` means leave this file out.
    func resolve(_ conflict: TransferConflict) async throws -> ConflictDecision? {
        var answer: ConflictDecision?
        switch policy {
        case .skip: answer = .skip
        case .overwrite: answer = .overwrite
        case .keepBoth: answer = .keepBoth
        case .ask:
            let asked = try await host.decide(id, conflict)
            answer = asked.decision
            if asked.appliesToRest {
                policy = switch asked.decision {
                case .skip: .skip
                case .overwrite: .overwrite
                case .keepBoth: .keepBoth
                }
            }
            await host.update(id, publishNow: true) { $0.state = .running }
        }
        // A directory is never replaced by a file, whatever was said in general.
        if conflict.targetIsDirectory, answer == .overwrite { answer = .keepBoth }
        return answer == .skip ? nil : answer
    }

    // MARK: Retrying

    /// Runs `body` until it works, asks for a new file system each try, and comes back from anything that a new connection could
    /// fix. Tries are counted from the last time bytes moved, so a long transfer over a bad link is not given up on.
    func retrying<Value: Sendable>(
        path: String, _ body: @escaping @Sendable (any RemoteFileSystem) async throws -> Value
    ) async throws -> Value {
        var attempt = 0
        var movedAtLastFailure = bytesMoved
        while true {
            try Task.checkCancellation()
            do {
                let fileSystem = try await host.fileSystem()
                let value = try await boundedByProgress(fileSystem, body)
                await leaveReconnecting()
                return value
            } catch where TransferErrors.isTransient(error) && !Task.isCancelled {
                if bytesMoved > movedAtLastFailure { attempt = 0 }
                movedAtLastFailure = bytesMoved
                attempt += 1
                guard attempt <= limits.maxAttempts else { throw TransferErrors.failure(from: error, path: path) }
                isReconnecting = true
                let shown = attempt
                await flushProgress()
                await host.update(id, publishNow: true) { $0.state = .reconnecting(attempt: shown) }
                try await host.pause(limits.delay(attempt: attempt))
            }
        }
    }

    private func leaveReconnecting() async {
        guard isReconnecting else { return }
        isReconnecting = false
        await host.update(id, publishNow: true) { $0.state = .running }
    }

    /// Back to work: the transfer loop has got somewhere.
    func madeProgressAfterReconnect() async {
        await leaveReconnecting()
    }

    // MARK: Cleaning up

    /// Runs apart from this task, since a cancelled task's calls end at once, and must be bounded for a connection that is gone.
    func removeRemote(_ path: RemotePath) async {
        let host = host
        let timeout = limits.cleanupTimeout
        await Task {
            let removed = await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    do {
                        try await host.fileSystem().removeFile(path)
                        return true
                    } catch {
                        return TransferErrors.isNotFound(error)
                    }
                }
                group.addTask {
                    try? await Task.sleep(for: timeout)
                    return false
                }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
            if !removed { await host.remember(temporary: path) }
        }.value
    }
}

/// Keeps a call from ending early because the task it is in was cancelled.
func ignoringCancellation(_ body: @escaping @Sendable () async -> Void) async {
    await Task { await body() }.value
}

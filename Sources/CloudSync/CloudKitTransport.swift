import CloudKit
import Foundation

/// The private database of the app's iCloud container, through `CKSyncEngine`, which subscribes to its pushes, fetches, batches,
/// and retries what failed for a reason that passes.
///
/// Creating one touches CloudKit, and a process without the iCloud entitlement is stopped when it does. `AppComposition` makes
/// one only for a signed build, and never under a test.
public actor CloudKitTransport: CloudTransport, CKSyncEngineDelegate {
    /// How long a change waits for others before it is sent, so a save that writes a secret and then a host goes as one batch.
    static let sendDelay: Duration = .milliseconds(800)

    private let container: CKContainer
    private let stateFile: CloudKitStateFile
    var state: CloudKitState
    var engine: CKSyncEngine?
    weak var delegate: (any CloudTransportDelegate)?
    private var pendingSend: Task<Void, Never>?
    /// Why something in the send under way was refused, for good: what its end reports instead of "up to date". A send that is
    /// retried starts again without it.
    var sendFailure: String?

    public init(containerIdentifier: String, directory: URL) {
        container = CKContainer(identifier: containerIdentifier)
        stateFile = CloudKitStateFile(directory: directory)
        state = stateFile.load()
    }

    public func start(delegate: any CloudTransportDelegate) async {
        self.delegate = delegate
        guard engine == nil else { return }
        var configuration = CKSyncEngine.Configuration(
            database: container.privateCloudDatabase, stateSerialization: state.engine, delegate: self
        )
        configuration.automaticallySync = true
        let engine = CKSyncEngine(configuration)
        self.engine = engine
        if state.engine == nil {
            // The engine's sign-in event, on its first run, sends everything.
            needZone()
        } else {
            await resendUnconfirmed(delegate)
        }
        if (try? await container.accountStatus()) != .available {
            await delegate.statusChanged(.noAccount)
        }
    }

    /// Sends again what the server has never confirmed. A save the server refused for good leaves the engine's queue, and nothing
    /// sent it again until it was changed: before the Production schema was deployed every save was refused, and after it nothing
    /// went up. Something the server does have comes back as a conflict, which the delegate settles as any other.
    private func resendUnconfirmed(_ delegate: any CloudTransportDelegate) async {
        let unconfirmed = await delegate.everything().filter { state.systemFields[$0.recordName] == nil }
        if !unconfirmed.isEmpty { enqueue(saves: unconfirmed, deletions: []) }
    }

    public func enqueue(saves: [SyncItem], deletions: [SyncItem]) {
        guard let engine else { return }
        let saveIDs = saves.map(CloudKitRecords.recordID)
        let deleteIDs = deletions.map(CloudKitRecords.recordID)
        // The latest wish for each record is the one that stands.
        typealias Change = CKSyncEngine.PendingRecordZoneChange
        let replaced = saveIDs.map { Change.deleteRecord($0) } + deleteIDs.map { Change.saveRecord($0) }
        engine.state.remove(pendingRecordZoneChanges: replaced)
        let wanted = saveIDs.map { Change.saveRecord($0) } + deleteIDs.map { Change.deleteRecord($0) }
        engine.state.add(pendingRecordZoneChanges: wanted)
        sendSoon()
    }

    public func syncNow() async {
        guard let engine else { return }
        let failure = await Self.outsideCallbacks {
            try await engine.fetchChanges()
            try await engine.sendChanges()
        }
        if let failure { await delegate?.statusChanged(Self.status(for: failure)) }
    }

    public func progress() -> CloudProgress {
        var pending = Set<String>()
        for change in engine?.state.pendingRecordZoneChanges ?? [] {
            switch change {
            case .saveRecord(let id), .deleteRecord(let id): pending.insert(id.recordName)
            @unknown default: break
            }
        }
        return CloudProgress(confirmed: Set(state.systemFields.keys), pending: pending)
    }

    public func stop() {
        pendingSend?.cancel()
        pendingSend = nil
        engine = nil
        delegate = nil
    }

    /// Through the database rather than the engine, which fetches only what changed since its last fetch: the zone's changes from
    /// its beginning, page by page. A zone not made yet has nothing to check.
    public func fetchEverything() async -> Bool {
        let database = container.privateCloudDatabase
        var token: CKServerChangeToken?
        var records: [CloudRecord] = []
        do {
            while true {
                let page = try await database.recordZoneChanges(inZoneWith: CloudKitRecords.zoneID, since: token)
                records += taken(page.modificationResultsByID.values)
                token = page.changeToken
                if !page.moreComing { break }
            }
        } catch let error as CKError where error.code == .zoneNotFound {
            return true
        } catch {
            return false
        }
        saveState()
        if !records.isEmpty { await delegate?.received(records, deletions: []) }
        return true
    }

    /// A page of the zone's records, decoded, each record's version kept for the next save of it.
    private func taken(
        _ results: some Sequence<Result<CKDatabase.RecordZoneChange.Modification, any Error>>
    ) -> [CloudRecord] {
        var records: [CloudRecord] = []
        for case .success(let modification) in results {
            let record = modification.record
            state.systemFields[record.recordID.recordName] = CloudKitRecords.systemFields(of: record)
            if let decoded = CloudKitRecords.decode(record) { records.append(decoded) }
        }
        return records
    }

    private func sendSoon() {
        pendingSend?.cancel()
        pendingSend = Task { [weak self] in
            try? await Task.sleep(for: Self.sendDelay)
            guard !Task.isCancelled else { return }
            await self?.sendNow()
        }
    }

    private func sendNow() async {
        guard let engine else { return }
        let failure = await Self.outsideCallbacks { try await engine.sendChanges() }
        if let failure { await delegate?.statusChanged(Self.status(for: failure)) }
    }

    /// Runs a call into the engine as a detached task. A task started inside one of the engine's delegate callbacks inherits that
    /// callback's task-local state, and an engine call that would call the delegate back from there stops the process: "BUG IN
    /// CLIENT OF CLOUDKIT: Cannot await a call into CKSyncEngine from within a delegate callback". The first launch of a signed
    /// build did that every time: the engine's sign-in event queues everything, and the send that followed was such a task.
    private static func outsideCallbacks(_ call: @escaping @Sendable () async throws -> Void) async -> (any Error)? {
        await Task.detached {
            do {
                try await call()
                return nil
            } catch {
                return error
            }
        }.value
    }

    /// The zone, made before anything is saved in it, and again after the server lost it.
    func needZone() {
        engine?.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: CloudKitRecords.zoneID))])
    }

    func saveState() {
        stateFile.save(state)
    }

    /// How things stand once the engine has finished fetching or sending. The end of a send came after its refusals, and said
    /// "up to date" over them: a Production container without the schema refused every save, and Settings said synced.
    static func settled(failure: String?, pending: Bool, now: Date = Date()) -> CloudStatus {
        if let failure { return .failed(failure) }
        if pending { return .syncing }
        return .upToDate(now)
    }

    static func status(for error: any Error) -> CloudStatus {
        switch (error as? CKError)?.code {
        case .notAuthenticated, .accountTemporarilyUnavailable: .noAccount
        default: .failed(error.localizedDescription)
        }
    }

    // MARK: CKSyncEngineDelegate

    public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard syncEngine === engine else { return }
        await handle(event)
    }

    public func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard syncEngine === engine else { return nil }
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { recordID in
            await self.outgoingRecord(recordID)
        }
    }

    /// The record to save, with the server's version when known. Nothing for an item that is gone, which drops the change.
    private func outgoingRecord(_ recordID: CKRecord.ID) async -> CKRecord? {
        guard let item = SyncItem(recordName: recordID.recordName), let cloud = await delegate?.record(for: item) else {
            engine?.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
            return nil
        }
        let record = state.systemFields[recordID.recordName].flatMap(CloudKitRecords.record(fromSystemFields:))
            ?? CKRecord(recordType: item.kind.rawValue, recordID: recordID)
        CloudKitRecords.encode(cloud, into: record)
        return record
    }
}

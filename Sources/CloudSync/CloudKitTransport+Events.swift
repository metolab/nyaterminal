import CloudKit
import Foundation

/// What the engine reports, turned into what the delegate understands.
extension CloudKitTransport {
    func handle(_ event: CKSyncEngine.Event) async {
        switch event {
        case .stateUpdate(let update):
            state.engine = update.stateSerialization
            saveState()
        case .accountChange(let change):
            await accountChanged(change.changeType)
        case .fetchedDatabaseChanges(let changes):
            if changes.deletions.contains(where: { $0.zoneID == CloudKitRecords.zoneID }) { await zoneLost() }
        case .fetchedRecordZoneChanges(let changes):
            await fetched(changes)
        case .sentDatabaseChanges(let changes):
            sentZones(changes)
        case .sentRecordZoneChanges(let changes):
            await sent(changes)
        case .willFetchChanges, .willSendChanges, .didFetchChanges, .didSendChanges:
            await progressed(event)
        default:
            break
        }
    }

    /// The start and end of a fetch or a send. A send starts again without the last one's refusal. The end is failed if the send
    /// was refused, still syncing while changes wait to be sent (a retry once the network is back, say), and up to date only once
    /// nothing does.
    private func progressed(_ event: CKSyncEngine.Event) async {
        switch event {
        case .willSendChanges:
            sendFailure = nil
            await delegate?.statusChanged(.syncing)
        case .willFetchChanges:
            await delegate?.statusChanged(.syncing)
        default:
            var pending = false
            if let state = engine?.state {
                pending = !state.pendingRecordZoneChanges.isEmpty || !state.pendingDatabaseChanges.isEmpty
            }
            await delegate?.statusChanged(Self.settled(failure: sendFailure, pending: pending))
        }
    }

    private func sentZones(_ changes: CKSyncEngine.Event.SentDatabaseChanges) {
        for failure in changes.failedZoneSaves where !Self.isTransient(failure.error) {
            sendFailure = failure.error.localizedDescription
        }
    }

    /// Another account, or none. What is on this device stays. Versions known from the old account mean nothing in the new one,
    /// and what is here goes up to it, as on a first sync.
    private func accountChanged(_ change: CKSyncEngine.Event.AccountChange.ChangeType) async {
        switch change {
        case .signIn, .switchAccounts:
            state.systemFields = [:]
            saveState()
            needZone()
            enqueue(saves: await delegate?.everything() ?? [], deletions: [])
        case .signOut:
            state.systemFields = [:]
            saveState()
            await delegate?.statusChanged(.noAccount)
        @unknown default:
            break
        }
    }

    /// The zone was deleted on the server, from another device's settings or by an encryption reset. It is made again, and
    /// everything goes up again: to take machines out of iCloud, turn sync off first.
    private func zoneLost() async {
        state.systemFields = [:]
        saveState()
        needZone()
        enqueue(saves: await delegate?.everything() ?? [], deletions: [])
    }

    private func fetched(_ changes: CKSyncEngine.Event.FetchedRecordZoneChanges) async {
        var records: [CloudRecord] = []
        for modification in changes.modifications {
            let record = modification.record
            state.systemFields[record.recordID.recordName] = CloudKitRecords.systemFields(of: record)
            if let decoded = CloudKitRecords.decode(record) { records.append(decoded) }
        }
        let deletions = changes.deletions.compactMap { deletion -> SyncItem? in
            state.systemFields[deletion.recordID.recordName] = nil
            return SyncItem(recordName: deletion.recordID.recordName)
        }
        saveState()
        guard !records.isEmpty || !deletions.isEmpty else { return }
        await delegate?.received(records, deletions: deletions)
    }

    private func sent(_ sent: CKSyncEngine.Event.SentRecordZoneChanges) async {
        for record in sent.savedRecords {
            state.systemFields[record.recordID.recordName] = CloudKitRecords.systemFields(of: record)
        }
        for recordID in sent.deletedRecordIDs { state.systemFields[recordID.recordName] = nil }
        var conflicts: [CloudRecord] = []
        var gone: [SyncItem] = []
        for failure in sent.failedRecordSaves {
            switch await failed(failure.record.recordID, failure.error) {
            case .conflict(let record): conflicts.append(record)
            case .gone(let item): gone.append(item)
            case nil: break
            }
        }
        saveState()
        guard !conflicts.isEmpty || !gone.isEmpty else { return }
        await delegate?.received(conflicts, deletions: gone)
    }

    private enum SaveFailure {
        case conflict(CloudRecord)
        case gone(SyncItem)
    }

    /// What a failed save means for the delegate, if anything.
    private func failed(_ recordID: CKRecord.ID, _ error: CKError) async -> SaveFailure? {
        switch error.code {
        case .serverRecordChanged:
            // Someone saved first. The delegate decides whose wins, and sends ours again over theirs if it is newer.
            guard let server = error.serverRecord else { return nil }
            state.systemFields[recordID.recordName] = CloudKitRecords.systemFields(of: server)
            return CloudKitRecords.decode(server).map(SaveFailure.conflict)
        case .unknownItem:
            // Deleted on the server since this device last saw it: a deletion wins.
            state.systemFields[recordID.recordName] = nil
            return SyncItem(recordName: recordID.recordName).map(SaveFailure.gone)
        case .zoneNotFound, .userDeletedZone:
            state.systemFields = [:]
            needZone()
            engine?.state.add(pendingRecordZoneChanges: [.saveRecord(recordID)])
            return nil
        default:
            // The engine retries what is passing, such as the network or a rate limit. Anything else is what the send ends with.
            if !Self.isTransient(error) { sendFailure = error.localizedDescription }
            return nil
        }
    }

    private static func isTransient(_ error: CKError) -> Bool {
        switch error.code {
        case .networkFailure, .networkUnavailable, .zoneBusy, .serviceUnavailable, .requestRateLimited,
             .notAuthenticated, .accountTemporarilyUnavailable, .operationCancelled:
            true
        default:
            false
        }
    }
}

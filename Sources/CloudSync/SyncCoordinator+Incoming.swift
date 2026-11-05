import Domain
import Foundation
import HostCatalog
import Vault

/// What comes down: which version wins, and writing the winner where this device keeps it.
extension SyncCoordinator {
    public func received(_ records: [CloudRecord], deletions: [SyncItem]) async {
        var kinds = Set<SyncItem.Kind>()
        var fillIns: [SyncItem] = []
        for record in records where record.format <= CloudRecord.currentFormat && !wasLetGo(record.item) {
            let outcome = await take(record)
            if outcome.applied == .taken { kinds.insert(record.item.kind) }
            // Not written here, as a phone's keychain refuses while it is locked: nothing would bring the record again, as it
            // does not change. Every record is read again on a later connection or sync (`checkEverythingIfNeeded`).
            if outcome.applied == .failed { journal.checkedEverything = false }
            if outcome.fillIn { fillIns.append(record.item) }
        }
        for item in deletions where !wasLetGo(item) {
            await applyDeletion(item)
            journal.stamps[item.recordName] = nil
            kinds.insert(item.kind)
        }
        saveJournal()
        // A record without a private part or password that this device has goes up again with it, newer, for the others.
        await enqueue(saves: fillIns, deletions: [])
        // A key may have arrived that this device has under another id, or a machine that names one let go of.
        if !kinds.isDisjoint(with: [.key, .machine]) { await mergeDuplicateKeys() }
        if kinds.contains(.key) { emit(.keysChanged) }
        if kinds.contains(.knownHost) { emit(.knownHostsChanged) }
    }

    /// What became of a record's content here.
    enum Applied: Equatable {
        case taken
        /// Not for this device, or not to be taken as it is: a newer edit here, a machine only on this device, a key without
        /// its private part.
        case notTaken
        /// Writing it failed, and it may not another time.
        case failed

        init(_ done: Void?) {
            self = done == nil ? .failed : .taken
        }
    }

    /// One record: what became of it, and whether it goes up again with a secret it lacks that this device has.
    private func take(_ record: CloudRecord) async -> (applied: Applied, fillIn: Bool) {
        let stamp = journal.stamps[record.item.recordName]
        if let stamp, stamp >= record.modifiedAt {
            // Older than ours: ours goes again, over it. Ours coming back, or read again in a check of everything: as it is,
            // unless it went without a secret this device has.
            if stamp > record.modifiedAt {
                await sendAgain(record.item)
                return (.notTaken, false)
            }
            return (.notTaken, await lacksWhatIsHere(record))
        }
        if case .machine(let id) = record.item, await catalog.host(id: id) == nil, stamp != nil {
            // Deleted here, and the deletion has not reached the server yet: a deletion wins.
            await send(saves: [], deletions: [record.item])
            return (.notTaken, false)
        }
        let applied = await apply(record)
        guard applied == .taken else { return (applied, false) }
        journal.stamps[record.item.recordName] = record.modifiedAt
        return (.taken, await lacksWhatIsHere(record))
    }

    /// Whether a record just taken came without a secret that this device holds: a key's private part, or a machine's password,
    /// from a device that lacked it or an older version that held it back. Taken as it is, it would stay that way in iCloud, and
    /// a device that has nothing else would never have it.
    private func lacksWhatIsHere(_ record: CloudRecord) async -> Bool {
        switch record.item {
        case .key(let id):
            guard record.secret == nil else { return false }
            return (try? await vault.privateKeyPEM(id: id)) != nil
        case .machine(let id):
            guard let host = await catalog.host(id: id), host.syncsToCloud else { return false }
            let sent = record.secret.flatMap { try? JSONDecoder().decode([String: Data].self, from: $0) } ?? [:]
            let notSent = host.secretAccounts.subtracting(sent.keys)
            guard !notSent.isEmpty else { return false }
            let missing = await missingSecrets(of: host)
            return notSent.isDisjoint(with: missing)
        case .knownHost:
            return false
        }
    }

    private func sendAgain(_ item: SyncItem) async {
        if await hasLocally(item) {
            await send(saves: [item], deletions: [])
        } else {
            await send(saves: [], deletions: [item])
        }
    }

    /// Writes a record's content. Unless it was taken, its stamp stays as it was.
    private func apply(_ record: CloudRecord) async -> Applied {
        let decoder = JSONDecoder()
        switch record.item {
        case .machine:
            guard let host = try? decoder.decode(Domain.Host.self, from: record.body) else { return .notTaken }
            return await applyMachine(host, secret: record.secret)
        case .key:
            guard let metadata = try? decoder.decode(KeyMetadata.self, from: record.body) else { return .notTaken }
            return await applyKey(metadata, pem: record.secret)
        case .knownHost:
            guard let known = try? decoder.decode(KnownHost.self, from: record.body) else { return .notTaken }
            return Applied(try? await knownHosts.trust(known))
        }
    }

    private func applyMachine(_ remote: Domain.Host, secret: Data?) async -> Applied {
        guard !remote.isLocal else { return .notTaken }
        let previous = await catalog.host(id: remote.id)
        if let previous, !previous.syncsToCloud {
            // Only on this device here, which takes it out of iCloud.
            await send(saves: [], deletions: [.machine(remote.id)])
            return .notTaken
        }
        // Secrets first, so a machine never refers to one that is not there yet. One that cannot be written leaves the machine as
        // it was, to be taken whole another time: taken without it, it was stamped, and the password never came again.
        guard await writeSecrets(secret, of: remote) else { return .failed }
        var merged = remote
        merged.scope = .synced
        // A record from a version before positions has none: the machine stays where it is here, or the catalog puts a new one at
        // the end. Either way its record is not what this device holds, which is fine: the next move here sends one.
        merged.position = remote.position ?? previous?.position
        do {
            try await catalog.applyRemote { [merged] list in
                var merged = merged
                if let index = list.firstIndex(where: { $0.id == remote.id }) {
                    // Edited here since it was read above: that edit is newer, has its own stamp, and goes up instead.
                    guard list[index] == previous else { return }
                    merged.enabled = list[index].enabled
                    list[index] = merged
                } else {
                    guard previous == nil else { return }
                    merged.enabled = true
                    list.append(merged)
                }
            }
        } catch {
            return .failed
        }
        guard await wasTaken(merged) else { return .notTaken }
        for account in previous?.secretAccounts.subtracting(remote.secretAccounts) ?? [] {
            try? await secrets.unobserved.delete(account: account)
        }
        return .taken
    }

    /// A machine record's passwords, written underneath the observed store. `false` if one could not be.
    private func writeSecrets(_ secret: Data?, of remote: Domain.Host) async -> Bool {
        guard let secret, let accounts = try? JSONDecoder().decode([String: Data].self, from: secret) else {
            return true
        }
        for (account, value) in accounts where remote.secretAccounts.contains(account) {
            guard (try? await secrets.unobserved.write(value, account: account)) != nil else { return false }
        }
        return true
    }

    /// Whether the catalog holds what was merged: not if an edit here came first. A machine that came without a position has the
    /// one the catalog gave it.
    private func wasTaken(_ merged: Domain.Host) async -> Bool {
        guard var current = await catalog.host(id: merged.id) else { return false }
        if merged.position == nil { current.position = nil }
        return Self.shared(current) == Self.shared(merged)
    }

    /// Without its private part, a key renames one this device already has, or is the same key as one here under another id, whose
    /// private part it takes. Any other is not here to take, until the device it is on fills it in. A keychain that cannot be
    /// read or written, as a phone's while it is locked, is a failure, not a key that is not here.
    private func applyKey(_ metadata: KeyMetadata, pem: Data?) async -> Applied {
        if let pem {
            return Applied(try? await vault.restore(metadata, pem: pem))
        }
        guard let keys = try? await vault.keys() else { return .failed }
        if let local = keys.first(where: { $0.id == metadata.id }) {
            guard local.name != metadata.name else { return .taken }
            return Applied(try? await vault.rename(id: metadata.id, to: metadata.name))
        }
        guard keys.contains(where: { $0.fingerprint == metadata.fingerprint }) else { return .notTaken }
        guard let twin = await privateKeyOfTwin(metadata) else { return .failed }
        return Applied(try? await vault.restore(metadata, pem: twin))
    }

    private func applyDeletion(_ item: SyncItem) async {
        switch item {
        case .machine(let id):
            guard let local = await catalog.host(id: id), local.syncsToCloud else { return }
            try? await catalog.applyRemote { list in list.removeAll { $0.id == id } }
            for account in local.secretAccounts { try? await secrets.unobserved.delete(account: account) }
        case .key(let id):
            try? await vault.delete(id: id)
        case .knownHost(let host, let port):
            // A machine only on this device may still connect there, and it has to keep trusting what it accepted.
            let needed = await catalog.hosts.contains { !$0.syncsToCloud && SyncItem.knownHost(of: $0) == item }
            if !needed { try? await knownHosts.forget(host: host, port: port) }
        }
    }
}

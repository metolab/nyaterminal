import Domain
import Foundation
import HostCatalog
import Vault

/// What comes down: which version wins, and writing the winner where this device keeps it.
extension SyncCoordinator {
    public func received(_ records: [CloudRecord], deletions: [SyncItem]) async {
        var kinds = Set<SyncItem.Kind>()
        for record in records where record.format <= CloudRecord.currentFormat && !wasLetGo(record.item) {
            let stamp = journal.stamps[record.item.recordName]
            if let stamp, stamp >= record.modifiedAt {
                // Ours, coming back, or older than ours: ours goes again, over it.
                if stamp > record.modifiedAt { await sendAgain(record.item) }
                continue
            }
            if case .machine(let id) = record.item, await catalog.host(id: id) == nil, stamp != nil {
                // Deleted here, and the deletion has not reached the server yet: a deletion wins.
                await send(saves: [], deletions: [record.item])
                continue
            }
            if await apply(record) {
                journal.stamps[record.item.recordName] = record.modifiedAt
                kinds.insert(record.item.kind)
            }
        }
        for item in deletions where !wasLetGo(item) {
            await applyDeletion(item)
            journal.stamps[item.recordName] = nil
            kinds.insert(item.kind)
        }
        saveJournal()
        // A key may have arrived that this device has under another id, or a machine that names one let go of.
        if !kinds.isDisjoint(with: [.key, .machine]) { await mergeDuplicateKeys() }
        if kinds.contains(.key) { emit(.keysChanged) }
        if kinds.contains(.knownHost) { emit(.knownHostsChanged) }
    }

    private func sendAgain(_ item: SyncItem) async {
        if await hasLocally(item) {
            await send(saves: [item], deletions: [])
        } else {
            await send(saves: [], deletions: [item])
        }
    }

    /// Writes a record's content. `false` if it was not taken, and its stamp stays as it was.
    private func apply(_ record: CloudRecord) async -> Bool {
        let decoder = JSONDecoder()
        switch record.item {
        case .machine:
            guard let host = try? decoder.decode(Domain.Host.self, from: record.body) else { return false }
            return await applyMachine(host, secret: record.secret)
        case .key:
            guard let metadata = try? decoder.decode(KeyMetadata.self, from: record.body) else { return false }
            return await applyKey(metadata, pem: record.secret)
        case .knownHost:
            guard let known = try? decoder.decode(KnownHost.self, from: record.body) else { return false }
            return (try? await knownHosts.trust(known)) != nil
        }
    }

    private func applyMachine(_ remote: Domain.Host, secret: Data?) async -> Bool {
        guard !remote.isLocal else { return false }
        let previous = await catalog.host(id: remote.id)
        if let previous, !previous.syncsToCloud {
            // Only on this device here, which takes it out of iCloud.
            await send(saves: [], deletions: [.machine(remote.id)])
            return false
        }
        // Secrets first, so a machine never refers to one that is not there yet. Taken whatever this device's switch says: a
        // record has them only while the account syncs them, and this device may not have heard yet.
        if let secret, let accounts = try? JSONDecoder().decode([String: Data].self, from: secret) {
            for (account, value) in accounts where remote.secretAccounts.contains(account) {
                try? await secrets.unobserved.write(value, account: account)
            }
        }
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
            return false
        }
        guard await wasTaken(merged) else { return false }
        for account in previous?.secretAccounts.subtracting(remote.secretAccounts) ?? [] {
            try? await secrets.unobserved.delete(account: account)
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
    /// private part it takes. Any other is not here to take: the device it is on does not send keys.
    private func applyKey(_ metadata: KeyMetadata, pem: Data?) async -> Bool {
        if let pem {
            return (try? await vault.restore(metadata, pem: pem)) != nil
        }
        if let local = try? await vault.metadata(id: metadata.id) {
            guard local.name != metadata.name else { return true }
            return (try? await vault.rename(id: metadata.id, to: metadata.name)) != nil
        }
        guard let twin = await privateKeyOfTwin(metadata) else { return false }
        return (try? await vault.restore(metadata, pem: twin)) != nil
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

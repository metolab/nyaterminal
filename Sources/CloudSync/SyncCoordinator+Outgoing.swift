import Domain
import Foundation
import HostCatalog
import Vault

/// What goes up: which items a local change touched, and what each holds when it is sent.
extension SyncCoordinator {
    func localCatalogChange(_ change: CatalogChange) async {
        guard change.origin == .local else { return }
        let hosts = await catalog.hosts
        var saves: [SyncItem] = []
        var deletions: [SyncItem] = []
        for host in change.hosts {
            let old = host.old.flatMap { $0.syncsToCloud ? $0 : nil }
            let new = host.new.flatMap { $0.syncsToCloud ? $0 : nil }
            if let new {
                if old.map(Self.shared) != Self.shared(new) { saves.append(.machine(new.id)) }
                if old.map(SyncItem.knownHost(of:)) != SyncItem.knownHost(of: new) { saves.append(.knownHost(of: new)) }
            } else if let old {
                deletions.append(.machine(old.id))
            }
            // An accepted host key goes with the last synced machine that connects there.
            if let old, new.map(SyncItem.knownHost(of:)) != SyncItem.knownHost(of: old) {
                let target = SyncItem.knownHost(of: old)
                if !hosts.contains(where: { $0.syncsToCloud && SyncItem.knownHost(of: $0) == target }) {
                    deletions.append(target)
                }
            }
        }
        await enqueue(saves: saves, deletions: deletions)
    }

    /// What other devices see of a machine: everything but whether this one connects.
    static func shared(_ host: Domain.Host) -> Domain.Host {
        var shared = host
        shared.enabled = true
        return shared
    }

    func localSecretChange(_ account: String) async {
        if let id = KeyVault.keyID(ofAccount: account) {
            // A key is written private part first and deleted private part first: the metadata says whether it is there.
            let exists = (try? await vault.metadata(id: id)) != nil
            // Let go of for its twin since the change was made, as when an import lands during a sync: not a deletion for the
            // other devices, which may not have the kept one yet.
            if !exists, keptKey(for: id) != nil { return }
            // A key deleted here goes from iCloud with its copies let go of for it: they are the same key, and one left there would
            // come back on a device new to the account.
            let deletions = exists ? [] : [SyncItem.key(id)] + copies(of: id).map(SyncItem.key)
            await enqueue(saves: exists ? [.key(id)] : [], deletions: deletions)
        } else if let target = KnownHostsStore.target(ofAccount: account) {
            let item = SyncItem.knownHost(target.host, target.port)
            if (try? await knownHosts.record(host: target.host, port: target.port)) == nil {
                await enqueue(saves: [], deletions: [item])
            } else if await isSynced(knownHost: item) {
                await enqueue(saves: [item], deletions: [])
            }
        } else {
            let hosts = await catalog.hosts.filter { $0.syncsToCloud && $0.secretAccounts.contains(account) }
            await enqueue(saves: hosts.map { .machine($0.id) }, deletions: [])
        }
    }

    /// Whether a synced machine connects to this target. Only then is its host key in iCloud.
    func isSynced(knownHost item: SyncItem) async -> Bool {
        await catalog.hosts.contains { $0.syncsToCloud && SyncItem.knownHost(of: $0) == item }
    }

    /// Whether this device has the item to offer, which is what decides between sending it again and deleting it again.
    func hasLocally(_ item: SyncItem) async -> Bool {
        switch item {
        case .machine(let id):
            return await catalog.host(id: id)?.syncsToCloud ?? false
        case .key(let id):
            return (try? await vault.metadata(id: id)) != nil
        case .knownHost(let host, let port):
            guard (try? await knownHosts.record(host: host, port: port)) != nil else { return false }
            return await isSynced(knownHost: item)
        }
    }

    public func everything() async -> [SyncItem] {
        let hosts = await catalog.hosts.filter(\.syncsToCloud)
        let keys = ((try? await vault.keys()) ?? []).map { SyncItem.key($0.id) }
        let targets = Set(hosts.map(SyncItem.knownHost(of:)))
        let trusted = ((try? await knownHosts.all()) ?? []).map { SyncItem.knownHost($0.host, $0.port) }
        return hosts.map { .machine($0.id) } + keys + trusted.filter(targets.contains)
    }

    public func record(for item: SyncItem) async -> CloudRecord? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let content: (body: Data, secret: Data?)?
        switch item {
        case .machine(let id): content = await machineContent(id, encoder: encoder)
        case .key(let id): content = await keyContent(id, encoder: encoder)
        case .knownHost(let host, let port):
            guard await isSynced(knownHost: item),
                  let known = try? await knownHosts.record(host: host, port: port) else { return nil }
            content = (try? encoder.encode(known)).map { ($0, nil) }
        }
        guard let content else { return nil }
        return CloudRecord(item: item, modifiedAt: journal.stamp(item), body: content.body, secret: content.secret)
    }

    private func machineContent(_ id: MachineID, encoder: JSONEncoder) async -> (Data, Data?)? {
        guard let host = await catalog.host(id: id), host.syncsToCloud,
              let body = try? encoder.encode(Self.shared(host)) else { return nil }
        var secrets: [String: Data] = [:]
        for account in host.secretAccounts {
            if let secret = try? await self.secrets.unobserved.read(account: account) { secrets[account] = secret }
        }
        return (body, secrets.isEmpty ? nil : try? encoder.encode(secrets))
    }

    private func keyContent(_ id: UUID, encoder: JSONEncoder) async -> (Data, Data?)? {
        guard let metadata = try? await vault.metadata(id: id),
              let body = try? encoder.encode(metadata) else { return nil }
        return (body, try? await vault.privateKeyPEM(id: id))
    }
}

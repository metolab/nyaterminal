import CloudSync
import Domain
import Foundation
import HostCatalog
import Testing
import Vault

/// One device of the account: its own catalog, secrets and sync, on a server it shares with the others.
@MainActor final class Device {
    let temporary = TemporaryDirectory("nya-sync")
    let catalog: HostCatalog
    let secrets = ObservedSecretStore(InMemorySecretStore())
    let sync: SyncCoordinator
    let transport: InMemoryCloudTransport

    var vault: KeyVault { KeyVault(store: secrets) }
    var knownHosts: KnownHostsStore { KnownHostsStore(store: secrets) }

    init(server: InMemoryCloudServer, syncsSecrets: Bool = false, connected: Bool = true) async {
        catalog = HostCatalog(directory: temporary.url)
        await catalog.load()
        sync = SyncCoordinator(catalog: catalog, secrets: secrets, directory: nil)
        transport = InMemoryCloudTransport(server: server)
        await sync.start()
        await sync.setSyncsSecrets(syncsSecrets)
        if connected { await sync.connect(transport) }
    }

    func host(named name: String) -> Domain.Host? {
        catalog.hosts.first { $0.name == name }
    }

    /// Waits for the sync to have stamped an item, which it does when it has taken in a local change to it.
    func stamped(_ item: SyncItem, after date: Date = .distantPast) async throws {
        try await eventually("\(item) stamped") {
            guard let stamp = await self.sync.stamp(of: item) else { return false }
            return stamp > date
        }
    }

    func syncNow() async {
        await sync.syncNow()
    }
}

/// Polls, within a bound: what the sync takes in from a local change arrives on a task of its own.
@MainActor func eventually(_ what: String, _ condition: () async -> Bool) async throws {
    for _ in 0..<200 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("timed out waiting for \(what)")
    throw CancellationError()
}

func sshHost(_ name: String, address: String? = nil, password: Bool = false) -> Domain.Host {
    let id = MachineID()
    return Domain.Host(
        id: id, name: name, address: address ?? "\(name).example", user: "me",
        auth: password ? .password(secretID: "host.\(id.rawValue.uuidString).password") : .privateKey(keyID: UUID())
    )
}

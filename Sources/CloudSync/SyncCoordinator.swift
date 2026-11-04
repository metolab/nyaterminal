import Domain
import Foundation
import HostCatalog
import Vault

/// What the sync did that other parts of the app may want to look at again.
public enum SyncEvent: Hashable, Sendable {
    case status(CloudStatus)
    /// Keys arrived, changed or went: lists of keys read the vault again.
    case keysChanged
    /// Host keys accepted on another device: a machine that waits on one can try again.
    case knownHostsChanged
}

/// Keeps this device's machines, keys and accepted host keys in step with iCloud.
///
/// It always follows local changes, and stamps each with the time it was made, so that edits made while sync is off still win
/// over older versions on the server once it is on. A transport is there only while sync is on.
///
/// - A conflict goes to the later change. A deletion wins over any change to a machine, which is what makes "only on this device"
///   take a machine off the other devices.
/// - What iCloud brings in is written to the catalog as `.remote` and to the store underneath the observed one, so none of it is
///   sent back.
/// - The Local machine, and any machine only on this device, never leave it. Neither does whether a device connects.
public actor SyncCoordinator: CloudTransportDelegate {
    let catalog: HostCatalog
    let secrets: ObservedSecretStore
    private let journalFile: SyncJournalFile
    var journal: SyncJournal
    private(set) var transport: (any CloudTransport)?
    /// Whether records carry keys and passwords. Shared by the account's devices through their synced settings.
    private(set) var syncsSecrets = false
    private var followers: [Task<Void, Never>] = []
    private let eventContinuation: AsyncStream<SyncEvent>.Continuation
    public nonisolated let events: AsyncStream<SyncEvent>

    /// Writes from iCloud go here, underneath the observed store.
    var vault: KeyVault { KeyVault(store: secrets.unobserved) }
    var knownHosts: KnownHostsStore { KnownHostsStore(store: secrets.unobserved) }

    /// - Parameter directory: where the journal is kept. `nil` keeps it in memory, for tests.
    public init(catalog: HostCatalog, secrets: ObservedSecretStore, directory: URL?) {
        self.catalog = catalog
        self.secrets = secrets
        journalFile = SyncJournalFile(directory: directory)
        journal = journalFile.load()
        syncsSecrets = journal.syncsSecrets ?? false
        (events, eventContinuation) = AsyncStream.makeStream(of: SyncEvent.self)
    }

    /// Starts following local changes. Once, after the catalog has loaded.
    public func start() async {
        guard followers.isEmpty else { return }
        let changes = await catalog.changes()
        let accounts = await secrets.changes()
        followers.append(Task { [weak self] in
            for await change in changes { await self?.localCatalogChange(change) }
        })
        followers.append(Task { [weak self] in
            for await account in accounts { await self?.localSecretChange(account) }
        })
        // Positions the load gave a list from before them, which happened before this was listening.
        let placed = Set(await catalog.takePlacedAtLoad())
        if !placed.isEmpty {
            let synced = await catalog.hosts.filter { placed.contains($0.id) && $0.syncsToCloud }
            await enqueue(saves: synced.map { .machine($0.id) }, deletions: [])
        }
    }

    /// Sync is on: hands the transport what waited, everything on a first sync, and syncs.
    public func connect(_ transport: any CloudTransport) async {
        await disconnect()
        self.transport = transport
        emit(.status(.starting))
        await transport.start(delegate: self)
        // Turned off again while starting: that `disconnect` stopped this transport, and what waits must keep waiting.
        guard self.transport === transport else { return }
        // Two copies of one key from before this was done: one stays, and machines are pointed at it.
        await mergeDuplicateKeys()
        var saves = journal.waitingSaves.compactMap(SyncItem.init(recordName:))
        if journal.needsFullUpload { saves += await everything() }
        let deletions = journal.waitingDeletions.compactMap(SyncItem.init(recordName:))
        await transport.enqueue(saves: saves, deletions: deletions)
        journal.waitingSaves = []
        journal.waitingDeletions = []
        journal.needsFullUpload = false
        saveJournal()
        await transport.syncNow()
    }

    /// Sync is off. Local changes are still stamped, and wait.
    public func disconnect() async {
        guard let transport else { return }
        self.transport = nil
        await transport.stop()
        emit(.status(.off))
    }

    /// Turned off, every record is written again without its secrets, which takes them out of iCloud. Turned on, only those this
    /// device has secrets for are: a device that has no password for a machine yet must not send a newer version without one,
    /// over the one that has it. Either way they are stamped now, so this device's version wins. What the server has is fetched
    /// first, so that what is stamped is the latest version and not an old copy: the switch can arrive from another device before
    /// that device's edits do.
    public func setSyncsSecrets(_ syncs: Bool) async {
        guard syncs != syncsSecrets else { return }
        syncsSecrets = syncs
        journal.syncsSecrets = syncs
        saveJournal()
        await transport?.syncNow()
        var machines: [SyncItem] = []
        for host in await catalog.hosts where host.syncsToCloud {
            let hasSecret = syncs ? await hasSecret(of: host) : false
            if !syncs || hasSecret { machines.append(.machine(host.id)) }
        }
        let keys = ((try? await vault.keys()) ?? []).map { SyncItem.key($0.id) }
        await enqueue(saves: machines + keys, deletions: [])
    }

    private func hasSecret(of host: Domain.Host) async -> Bool {
        for account in host.secretAccounts where (try? await secrets.unobserved.read(account: account)) != nil {
            return true
        }
        return false
    }

    /// When this device's version of an item was made, if it has one.
    public func stamp(of item: SyncItem) -> Date? {
        journal.stamps[item.recordName]
    }

    public func syncNow() async {
        await transport?.syncNow()
    }

    /// Stamps each item now and passes it on, or keeps it until there is a transport.
    func enqueue(saves: [SyncItem], deletions: [SyncItem]) async {
        guard !saves.isEmpty || !deletions.isEmpty else { return }
        let now = Date()
        for item in saves + deletions { journal.stamps[item.recordName] = now }
        await send(saves: saves, deletions: deletions)
    }

    /// Passes items on with the stamps they have.
    func send(saves: [SyncItem], deletions: [SyncItem]) async {
        if let transport {
            await transport.enqueue(saves: saves, deletions: deletions)
        } else {
            for item in saves { journal.wait(saving: item) }
            for item in deletions { journal.wait(deleting: item) }
        }
        saveJournal()
    }

    func saveJournal() {
        journalFile.save(journal)
    }

    func emit(_ event: SyncEvent) {
        eventContinuation.yield(event)
    }

    public func statusChanged(_ status: CloudStatus) async {
        emit(.status(status))
    }
}

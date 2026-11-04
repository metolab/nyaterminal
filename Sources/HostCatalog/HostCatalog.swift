import Domain
import Foundation
import Observation

/// Serializes file access, so that changes made close together cannot overwrite each other.
actor CatalogStorage {
    private let file: CatalogFile
    private var hosts: [Domain.Host] = []
    /// Set when the file cannot be understood. Saving stays refused so that it is never overwritten.
    private var blockingError: CatalogFileError?
    /// Nothing is saved before the file was read: what is in memory then is nothing, and would replace every host in it.
    private var hasLoaded = false

    init(file: CatalogFile) {
        self.file = file
    }

    func load() throws -> CatalogLoadResult {
        do {
            let result = try file.load()
            hosts = result.hosts
            blockingError = nil
            hasLoaded = true
            return result
        } catch let error as CatalogFileError {
            blockingError = error
            throw error
        }
    }

    /// The list after `change`, and what it did to each host.
    func mutate(_ change: @Sendable (inout [Domain.Host]) -> Void) throws -> ([Domain.Host], [HostChange]) {
        if let blockingError { throw blockingError }
        guard hasLoaded else { throw CatalogFileError.unreadable("the host list has not been read yet") }
        var updated = hosts
        change(&updated)
        updated = HostOrder.settled(updated)
        try file.save(updated)
        let difference = CatalogChange.difference(from: hosts, to: updated)
        hosts = updated
        return (updated, difference)
    }

    func preservedFiles() -> [URL] {
        file.preservedFiles()
    }
}

/// The persisted host list, and the app's one source of truth for it.
///
/// Nothing here is secret: a `Host` holds references into the secrets store, never a secret. Removing
/// a host's secrets is its owner's job, see `HostMaintenance` in `FeatureHosts`.
@MainActor
@Observable
public final class HostCatalog {
    public enum LoadState: Hashable, Sendable {
        case notLoaded
        case loaded
        case failed(CatalogFileError)
    }

    public private(set) var hosts: [Domain.Host] = []
    public private(set) var loadState = LoadState.notLoaded
    /// Set when the last load had to recover, until `dismissRecovery`.
    public private(set) var recovery: CatalogRecovery?
    /// The last load found no file at all and no backup: nothing has ever been saved here.
    public private(set) var isFirstRun = false

    @ObservationIgnored private let storage: CatalogStorage
    @ObservationIgnored private var loading: Task<Void, Never>?
    /// Hosts the last load gave a position, which a list from before positions has none of. See `takePlacedAtLoad`.
    @ObservationIgnored private var placedAtLoad: [MachineID] = []
    @ObservationIgnored private var changeReaders: [UUID: AsyncStream<CatalogChange>.Continuation] = [:]

    /// - Parameter directory: where the catalog files live, created when first needed.
    public init(directory: URL, schema: CatalogSchema = .live) {
        storage = CatalogStorage(file: CatalogFile(directory: directory, schema: schema))
    }

    /// Reads the file. Again reads it again, as a relaunch would.
    public func load() async {
        let task = Task { await self.read() }
        loading = task
        await task.value
    }

    /// A change waits for the first read, and starts it if nothing has: a window such as the Mac's Settings can be shown before the
    /// one that starts the app.
    private func ensureLoaded() async throws {
        if case .notLoaded = loadState {
            if let loading { await loading.value } else { await load() }
        }
        if case .failed(let error) = loadState { throw error }
    }

    private func read() async {
        do {
            let result = try await storage.load()
            hosts = result.hosts
            recovery = result.recovery
            isFirstRun = result.isFirstRun
            loadState = .loaded
        } catch let error as CatalogFileError {
            loadState = .failed(error)
            return
        } catch {
            loadState = .failed(.writeFailed(error.localizedDescription))
            return
        }
        // Recovered content is written back so the next launch starts clean; the damaged file has already been preserved. Failing that
        // is not failing to load: the hosts are here, and the next change writes the file anyway. Counted as a failed load, every
        // later change was refused for the rest of the run. So is a list from before positions, whose hosts get theirs in the order
        // they are in, as a local change that iCloud then carries.
        let unplaced = hosts.filter { $0.position == nil }.map(\.id)
        if recovery != nil || HostOrder.settled(hosts) != hosts, (try? await commit(.local) { _ in }) != nil {
            placedAtLoad = unplaced
        }
    }

    /// The hosts the load gave positions, once: the iCloud sync starts after the load, and so does not hear that change, and sends
    /// these when it starts. Otherwise each device would keep the order it had until a machine was moved.
    public func takePlacedAtLoad() -> [MachineID] {
        defer { placedAtLoad = [] }
        return placedAtLoad
    }

    public func dismissRecovery() {
        recovery = nil
    }

    /// Whether files from an earlier recovery exist, whose hosts could still be restored by hand.
    public func hasPreservedFiles() async -> Bool {
        await !storage.preservedFiles().isEmpty
    }

    public func host(id: MachineID) -> Domain.Host? {
        hosts.first { $0.id == id }
    }

    /// Adds `host` at the end, or replaces the one with the same id where it is: an edit keeps the position the catalog has, whatever
    /// the copy says. A form knows nothing of the order, and a copy taken before a move, from here or from iCloud, would undo it.
    /// Only `move` and what iCloud brings change a position.
    public func upsert(_ host: Domain.Host) async throws {
        try await ensureLoaded()
        try await commit(.local) { list in
            if let index = list.firstIndex(where: { $0.id == host.id }) {
                var host = host
                host.position = list[index].position
                list[index] = host
            } else {
                list.append(host)
            }
        }
    }

    public func delete(id: MachineID) async throws {
        try await ensureLoaded()
        try await commit(.local) { list in
            list.removeAll { $0.id == id }
        }
    }

    /// A list's move, by the offsets of `hosts` as a list shows them: see `move(_:before:)`.
    public func move(fromOffsets source: IndexSet, toOffset destination: Int) async throws {
        try await ensureLoaded()
        let resolved = ListMove.resolve(source, toOffset: destination, in: hosts.map(\.id))
        try await move(resolved.moved, before: resolved.before)
    }

    /// Puts these hosts, in the order they are in, before `target`, or at the end. Only the moved hosts change: each gets a position
    /// between its new neighbours'. See `SortKey`.
    public func move(_ ids: [MachineID], before target: MachineID?) async throws {
        try await ensureLoaded()
        try await commit(.local) { list in HostOrder.move(ids, before: target, in: &list) }
    }

    /// What iCloud brought in, which `change` merges into the list as it is at that moment. Readers of `changes()` hear it as
    /// `.remote`, so it is not sent back.
    public func applyRemote(_ change: @escaping @Sendable (inout [Domain.Host]) -> Void) async throws {
        try await ensureLoaded()
        try await commit(.remote, change)
    }

    private func commit(
        _ origin: ChangeOrigin, _ change: @escaping @Sendable (inout [Domain.Host]) -> Void
    ) async throws {
        let (updated, difference) = try await storage.mutate(change)
        hosts = updated
        guard !difference.isEmpty else { return }
        let event = CatalogChange(origin: origin, hosts: difference)
        for continuation in changeReaders.values { continuation.yield(event) }
    }

    /// Each write that changed a host, from now on, in order. For the iCloud sync, which needs to know what changed and who
    /// changed it, where `updates()` only gives the list.
    public func changes() -> AsyncStream<CatalogChange> {
        let (stream, continuation) = AsyncStream.makeStream(of: CatalogChange.self)
        let key = UUID()
        changeReaders[key] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.changeReaders[key] = nil }
        }
        return stream
    }

    /// Hosts that authenticate with this key.
    public func hosts(usingKey keyID: UUID) -> [Domain.Host] {
        hosts.filter { $0.auth == .privateKey(keyID: keyID) }
    }

    /// Delivers the list now and after each change, for runtime layers outside the main actor. Holds no task,
    /// so a cancelled reader leaves nothing behind but one last look at the next change.
    public func updates() -> AsyncStream<[Domain.Host]> {
        AsyncStream { continuation in
            MainActor.assumeIsolated { deliver(to: continuation) }
        }
    }

    private func deliver(to continuation: AsyncStream<[Domain.Host]>.Continuation) {
        if case .terminated = continuation.yield(hosts) { return }
        withObservationTracking {
            _ = hosts
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else {
                    continuation.finish()
                    return
                }
                self.deliver(to: continuation)
            }
        }
    }
}

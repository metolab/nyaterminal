import Foundation

/// A stand-in for the CloudKit zone, which several devices share, for tests. It keeps what CloudKit's own rules depend on: a version
/// per record that a save must name, a log of changes to fetch from, and deletions that a later save of the old version finds.
public actor InMemoryCloudServer {
    public enum SaveResult: Sendable {
        case saved(version: Int)
        /// The server has another version than the one the save named.
        case conflict(CloudRecord, version: Int)
        /// The save named a version of a record that has since been deleted.
        case gone
    }

    private var records: [String: (record: CloudRecord, version: Int)] = [:]
    private var log: [(sequence: Int, name: String)] = []
    private var sequence = 0

    public init() {}

    public func save(_ record: CloudRecord, knownVersion: Int?) -> SaveResult {
        let name = record.item.recordName
        if let existing = records[name] {
            guard knownVersion == existing.version else { return .conflict(existing.record, version: existing.version) }
        } else if knownVersion != nil {
            return .gone
        }
        sequence += 1
        records[name] = (record, sequence)
        log.append((sequence, name))
        return .saved(version: sequence)
    }

    public func delete(_ name: String) {
        guard records.removeValue(forKey: name) != nil else { return }
        sequence += 1
        log.append((sequence, name))
    }

    public struct Changes: Sendable {
        public var records: [(record: CloudRecord, version: Int)]
        public var deletions: [String]
        /// Where the next fetch starts.
        public var token: Int
    }

    /// What changed after `token`, each record once, as it is now.
    public func changes(since token: Int) -> Changes {
        var seen = Set<String>()
        var changed: [(record: CloudRecord, version: Int)] = []
        var deleted: [String] = []
        for entry in log where entry.sequence > token && seen.insert(entry.name).inserted {
            if let current = records[entry.name] {
                changed.append((current.record, current.version))
            } else {
                deleted.append(entry.name)
            }
        }
        return Changes(records: changed, deletions: deleted, token: sequence)
    }

    public func record(_ item: SyncItem) -> CloudRecord? {
        records[item.recordName]?.record
    }

    public func version(of item: SyncItem) -> Int? {
        records[item.recordName]?.version
    }

    /// Every record with its version.
    public var everything: [(record: CloudRecord, version: Int)] {
        records.values.sorted { $0.record.item.recordName < $1.record.item.recordName }
    }

    public var allRecords: [CloudRecord] {
        records.values.map(\.record).sorted { $0.item.recordName < $1.item.recordName }
    }
}

/// One device's connection to an `InMemoryCloudServer`. Nothing happens until `syncNow`, so a test decides when each device syncs,
/// as pushes would.
public actor InMemoryCloudTransport: CloudTransport {
    private let server: InMemoryCloudServer
    private weak var delegate: (any CloudTransportDelegate)?
    private var token = 0
    private var versions: [String: Int] = [:]
    private var pendingSaves: [SyncItem] = []
    private var pendingDeletions: [SyncItem] = []

    public init(server: InMemoryCloudServer) {
        self.server = server
    }

    public func start(delegate: any CloudTransportDelegate) {
        self.delegate = delegate
    }

    public func enqueue(saves: [SyncItem], deletions: [SyncItem]) {
        for item in saves {
            pendingDeletions.removeAll { $0 == item }
            if !pendingSaves.contains(item) { pendingSaves.append(item) }
        }
        for item in deletions {
            pendingSaves.removeAll { $0 == item }
            if !pendingDeletions.contains(item) { pendingDeletions.append(item) }
        }
    }

    public var pending: (saves: [SyncItem], deletions: [SyncItem]) {
        (pendingSaves, pendingDeletions)
    }

    public func syncNow() async {
        guard let delegate else { return }
        await delegate.statusChanged(.syncing)
        await fetch(delegate)
        // A conflict can send an item again: a few rounds settle it, as the real engine's retries would.
        for _ in 0..<4 where !pendingSaves.isEmpty || !pendingDeletions.isEmpty {
            await send(delegate)
        }
        await delegate.statusChanged(.upToDate(Date()))
    }

    public func stop() {
        delegate = nil
    }

    /// How many times everything was fetched, for tests.
    public private(set) var fetchedEverything = 0

    public func fetchEverything() async -> Bool {
        guard let delegate else { return false }
        fetchedEverything += 1
        let everything = await server.everything
        for (record, version) in everything { versions[record.item.recordName] = version }
        if !everything.isEmpty { await delegate.received(everything.map(\.record), deletions: []) }
        return true
    }

    public func progress() -> CloudProgress {
        CloudProgress(confirmed: Set(versions.keys), pending: Set((pendingSaves + pendingDeletions).map(\.recordName)))
    }

    private func fetch(_ delegate: any CloudTransportDelegate) async {
        let changes = await server.changes(since: token)
        token = changes.token
        for (record, version) in changes.records { versions[record.item.recordName] = version }
        for name in changes.deletions { versions[name] = nil }
        let deletions = changes.deletions.compactMap(SyncItem.init(recordName:))
        guard !changes.records.isEmpty || !deletions.isEmpty else { return }
        await delegate.received(changes.records.map(\.record), deletions: deletions)
    }

    private func send(_ delegate: any CloudTransportDelegate) async {
        let deletions = pendingDeletions
        pendingDeletions = []
        for item in deletions {
            await server.delete(item.recordName)
            versions[item.recordName] = nil
        }
        let saves = pendingSaves
        pendingSaves = []
        for item in saves {
            guard let record = await delegate.record(for: item) else { continue }
            switch await server.save(record, knownVersion: versions[item.recordName]) {
            case .saved(let version):
                versions[item.recordName] = version
            case .conflict(let current, let version):
                versions[item.recordName] = version
                await delegate.received([current], deletions: [])
            case .gone:
                versions[item.recordName] = nil
                await delegate.received([], deletions: [item])
            }
        }
    }
}

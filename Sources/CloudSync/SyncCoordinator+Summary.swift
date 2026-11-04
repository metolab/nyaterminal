import Domain
import Foundation

/// What Settings shows of the sync beside its status: how many machines, keys and host keys this device offers, and how many
/// of them iCloud has as they are here.
public struct SyncSummary: Equatable, Sendable {
    public struct Tally: Equatable, Sendable {
        /// The server has them, and nothing about them waits to be sent.
        public var synced = 0
        /// New or changed here, and not on the server yet: sent once the network or the server lets them.
        public var waiting = 0

        public init(synced: Int = 0, waiting: Int = 0) {
            self.synced = synced
            self.waiting = waiting
        }
    }

    public var machines = Tally()
    public var keys = Tally()
    public var hostKeys = Tally()
    /// Machines kept on this device only. The Local machine is not one of them: it never syncs.
    public var machinesOnlyHere = 0
    /// Whether keys' private parts and passwords go too. Without, a key on the other devices is its name only.
    public var includesSecrets = false

    public init() {}
}

extension SyncCoordinator {
    /// `nil` while sync is off.
    public func summary() async -> SyncSummary? {
        guard let transport else { return nil }
        let progress = await transport.progress()
        func tally(_ items: [SyncItem]) -> SyncSummary.Tally {
            var tally = SyncSummary.Tally()
            for item in items {
                let name = item.recordName
                if progress.confirmed.contains(name), !progress.pending.contains(name) {
                    tally.synced += 1
                } else {
                    tally.waiting += 1
                }
            }
            return tally
        }
        let items = await everything()
        var summary = SyncSummary()
        summary.machines = tally(items.filter { $0.kind == .machine })
        summary.keys = tally(items.filter { $0.kind == .key })
        summary.hostKeys = tally(items.filter { $0.kind == .knownHost })
        summary.machinesOnlyHere = await catalog.hosts.filter { !$0.syncsToCloud && !$0.isLocal }.count
        summary.includesSecrets = syncsSecrets
        return summary
    }
}

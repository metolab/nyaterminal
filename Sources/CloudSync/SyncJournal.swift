import Foundation

/// What the sync remembers between runs. Records are named by `SyncItem.recordName`.
struct SyncJournal: Codable, Equatable {
    /// When this device's version of each item was made: by a change here, or by the device a received one came from. An item
    /// with none predates the sync, and any version from the server is newer.
    var stamps: [String: Date] = [:]
    /// Changes made while no transport was there to take them, sent when one is.
    var waitingSaves: Set<String> = []
    var waitingDeletions: Set<String> = []
    /// Everything goes up once: on the first sync, and again after the account or the server's data changed underneath.
    var needsFullUpload = true
    /// Whether this device has checked every record in iCloud since keys' private parts and passwords always go. Until then a
    /// record there may be one sent while a switch kept them back, which another device could not use, and which no fetch would
    /// bring again: it does not change. Optional, so a journal from before reads as not yet.
    var checkedEverything: Bool?
    /// Keys this device let go of for another with the same fingerprint, by id, and the id of the one kept: a machine that still
    /// names one is pointed at the other, and the record of one is not taken again. Optional, so a journal from before reads.
    var keyAliases: [String: String]?

    func stamp(_ item: SyncItem) -> Date {
        stamps[item.recordName] ?? .distantPast
    }

    mutating func wait(saving item: SyncItem) {
        waitingDeletions.remove(item.recordName)
        waitingSaves.insert(item.recordName)
    }

    mutating func wait(deleting item: SyncItem) {
        waitingSaves.remove(item.recordName)
        waitingDeletions.insert(item.recordName)
    }
}

/// The journal's file, `cloud-sync.json` in the data directory. A file that cannot be read starts the journal again, which costs
/// one full upload and loses nothing: the server's versions still win over this device's unstamped ones.
struct SyncJournalFile: Sendable {
    let url: URL?

    init(directory: URL?) {
        url = directory?.appendingPathComponent("cloud-sync.json")
    }

    func load() -> SyncJournal {
        guard let url, let data = try? Data(contentsOf: url),
              let journal = try? JSONDecoder().decode(SyncJournal.self, from: data) else { return SyncJournal() }
        return journal
    }

    func save(_ journal: SyncJournal) {
        guard let url, let data = try? JSONEncoder().encode(journal) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

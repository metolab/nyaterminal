import Domain
import Foundation
import Vault

/// One key per fingerprint. The same private key imported on two devices is two keys with two ids, and each device's machines
/// name their own: after a sync each device had both, under one name. Every device keeps the one with the lower id, so all of them
/// keep the same one without asking each other, points its machines at it, and lets the other go here only. The other's record
/// stays in iCloud: deleting it there could reach a device before the kept one does, and take the only copy it had.
extension SyncCoordinator {
    /// The key that stands for `id` here, if `id` was let go of for it.
    func keptKey(for id: UUID) -> UUID? {
        journal.keyAliases?[id.uuidString].flatMap(UUID.init(uuidString:))
    }

    /// A key let go of here for another with the same fingerprint: its record is not taken again, sent again or deleted.
    func wasLetGo(_ item: SyncItem) -> Bool {
        guard case .key(let id) = item else { return false }
        return keptKey(for: id) != nil
    }

    /// The keys let go of for `kept`: copies of it, whose records stay in iCloud while it is kept.
    func copies(of kept: UUID) -> [UUID] {
        (journal.keyAliases ?? [:]).compactMap { $0.value == kept.uuidString ? UUID(uuidString: $0.key) : nil }
    }

    /// Keeps one key of each fingerprint, and points machines that name another at it. `true` if a key or a machine changed.
    @discardableResult
    func mergeDuplicateKeys() async -> Bool {
        guard let keys = try? await vault.keys() else { return false }
        var changed = false
        for group in Dictionary(grouping: keys, by: \.fingerprint).values where group.count > 1 {
            guard let kept = group.min(by: { $0.id.uuidString < $1.id.uuidString }) else { continue }
            for other in group where other.id != kept.id {
                var aliases = journal.keyAliases ?? [:]
                aliases[other.id.uuidString] = kept.id.uuidString
                // An alias of the one let go of now stands for the kept one too.
                for (from, to) in aliases where to == other.id.uuidString { aliases[from] = kept.id.uuidString }
                journal.keyAliases = aliases
                // Underneath the observed store: a deletion here is not one for the other devices.
                try? await vault.delete(id: other.id)
                changed = true
            }
        }
        if changed { saveJournal() }
        if await pointMachinesAtKeptKeys() { changed = true }
        if changed { emit(.keysChanged) }
        return changed
    }

    /// A machine that names a key let go of names the kept one instead, as an edit here, which goes up like any other: the other
    /// devices settle on the same key, so they agree with it.
    private func pointMachinesAtKeptKeys() async -> Bool {
        var changed = false
        for host in await catalog.hosts {
            guard case .privateKey(let id) = host.auth, let kept = keptKey(for: id) else { continue }
            var pointed = host
            pointed.auth = .privateKey(keyID: kept)
            if (try? await catalog.upsert(pointed)) != nil { changed = true }
        }
        return changed
    }

    /// A key without its private part, when this device has the same key under another id: that one's private part is this
    /// one's too, as the fingerprint says.
    func privateKeyOfTwin(_ metadata: KeyMetadata) async -> Data? {
        let keys = (try? await vault.keys()) ?? []
        let twin = keys.first { $0.fingerprint == metadata.fingerprint && $0.id != metadata.id }
        guard let twin else { return nil }
        return try? await vault.privateKeyPEM(id: twin.id)
    }
}

import CloudSync
import Domain
import Foundation
import HostCatalog
import Testing
import Vault

/// The same private key imported on two devices, each with a machine using it. Before keys were merged by fingerprint, a sync
/// left both devices with two keys of one name.
@Suite(.timeLimit(.minutes(1))) @MainActor struct KeyMergeTests {
    private let server = InMemoryCloudServer()

    private func machine(_ name: String, key: UUID, on device: Device) async throws -> Domain.Host {
        let host = Domain.Host(name: name, address: "\(name).example", user: "me", auth: .privateKey(keyID: key))
        try await device.catalog.upsert(host)
        try await device.stamped(.machine(host.id))
        return host
    }

    private func keyID(of name: String, on device: Device) -> UUID? {
        guard case .privateKey(let id) = device.host(named: name)?.auth else { return nil }
        return id
    }

    /// Two devices with one key between them, each machine pointed at it, and the private part there to use.
    private func expectOneKey(on devices: [Device], fingerprint: String) async throws {
        for device in devices {
            let keys = try await device.vault.keys()
            #expect(keys.count == 1)
            #expect(keys.first?.fingerprint == fingerprint)
            guard let kept = keys.first?.id else { continue }
            #expect(try await device.vault.privateKeyPEM(id: kept).isEmpty == false)
            #expect(keyID(of: "aya1", on: device) == kept)
            #expect(keyID(of: "aya-1_main", on: device) == kept)
        }
    }

    private func sameKeyOnBoth() async throws -> (Device, Device, String) {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        let original = try await mac.vault.generateEd25519(name: "lynkey")
        try await mac.stamped(.key(original.id))
        let imported = try await phone.vault.importKey(name: "lynkey", pem: try await mac.vault.privateKeyPEM(id: original.id))
        try await phone.stamped(.key(imported.id))
        _ = try await machine("aya1", key: original.id, on: mac)
        _ = try await machine("aya-1_main", key: imported.id, on: phone)
        for _ in 0..<3 {
            await mac.syncNow()
            await phone.syncNow()
        }
        return (mac, phone, original.fingerprint)
    }

    @Test func theSameKeyImportedTwiceIsOneKey() async throws {
        let (mac, phone, fingerprint) = try await sameKeyOnBoth()
        try await expectOneKey(on: [mac, phone], fingerprint: fingerprint)
    }

    /// A copy in iCloud stays there, whichever is kept: deleting it there could reach a device before the kept one did. The phone's
    /// goes up before the Mac has seen it, and the Mac's import of the same key lands while it syncs.
    @Test func aCopyInICloudIsNotDeletedThere() async throws {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        let original = try await phone.vault.generateEd25519(name: "lynkey")
        try await phone.stamped(.key(original.id))
        await phone.syncNow()
        let imported = try await mac.vault.importKey(name: "lynkey", pem: try await phone.vault.privateKeyPEM(id: original.id))
        try await mac.stamped(.key(imported.id))
        for _ in 0..<3 {
            await mac.syncNow()
            await phone.syncNow()
        }
        #expect(await server.record(.key(original.id)) != nil)
        for device in [mac, phone] { #expect(try await device.vault.keys().count == 1) }
    }

    /// An import writes the private part and then the metadata, and the sync hears of each on its own task: the second could be
    /// heard after the key was let go of for its twin, which once read as a deletion and took the copy out of iCloud.
    @Test func aChangeHeardAfterTheKeyWasLetGoIsNotADeletion() async throws {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        let first = try await mac.vault.generateEd25519(name: "lynkey")
        let second = try await mac.vault.importKey(name: "lynkey", pem: try await mac.vault.privateKeyPEM(id: first.id))
        try await mac.stamped(.key(first.id))
        try await mac.stamped(.key(second.id))
        try await Task.sleep(for: .milliseconds(50))
        await mac.syncNow()
        let letGo = max(first.id.uuidString, second.id.uuidString)
        let letGoID = try #require(UUID(uuidString: letGo))
        #expect(await server.record(.key(letGoID)) != nil)
        // Something arrives, and the Mac keeps one of the two.
        _ = try await machine("aya-1_main", key: first.id, on: phone)
        await phone.syncNow()
        await mac.syncNow()
        try await eventually("one key on the Mac") { (try? await mac.vault.keys().count) == 1 }
        // The late one: the metadata's account, which is gone now.
        try await mac.secrets.delete(account: "key.metadata.\(letGo)")
        try await Task.sleep(for: .milliseconds(50))
        await mac.syncNow()
        #expect(await server.record(.key(letGoID)) != nil)
    }

    /// A third device, new to the account, sees both records and keeps the same one.
    @Test func aNewDeviceKeepsTheSameOne() async throws {
        let (mac, phone, fingerprint) = try await sameKeyOnBoth()
        let pad = await Device(server: server)
        await pad.syncNow()
        try await expectOneKey(on: [mac, phone, pad], fingerprint: fingerprint)
    }

    /// Two copies on one device from before merging: the next connection keeps one.
    @Test func copiesFromBeforeAreMergedOnConnecting() async throws {
        let mac = await Device(server: server, connected: false)
        let first = try await mac.vault.generateEd25519(name: "lynkey")
        let second = try await mac.vault.importKey(name: "lynkey", pem: try await mac.vault.privateKeyPEM(id: first.id))
        _ = try await machine("aya1", key: first.id, on: mac)
        _ = try await machine("aya-1_main", key: second.id, on: mac)
        await mac.sync.connect(mac.transport)
        try await eventually("one key") { (try? await mac.vault.keys().count) == 1 }
        try await expectOneKey(on: [mac], fingerprint: first.fingerprint)
    }

    /// A key deleted on purpose goes from iCloud with the copy let go of for it: left there, the copy came back on a device new to
    /// the account, as a key nobody had anymore.
    @Test func deletingAKeyTakesItsCopiesOutOfICloud() async throws {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        let original = try await mac.vault.generateEd25519(name: "lynkey")
        try await mac.stamped(.key(original.id))
        await mac.syncNow()
        // The same key under another id, as a version before merging put it in iCloud.
        let copy = KeyMetadata(
            id: UUID(), name: original.name, type: original.type, fingerprint: original.fingerprint,
            publicKeyLine: original.publicKeyLine, createdAt: original.createdAt
        )
        let record = CloudRecord(
            item: .key(copy.id), modifiedAt: Date(), body: try JSONEncoder().encode(copy),
            secret: try await mac.vault.privateKeyPEM(id: original.id)
        )
        _ = await server.save(record, knownVersion: nil)
        for _ in 0..<2 {
            await mac.syncNow()
            await phone.syncNow()
        }
        try await eventually("one key on the Mac") { (try? await mac.vault.keys().count) == 1 }
        #expect(await server.allRecords.filter { $0.item.kind == .key }.count == 2)
        let kept = try #require(try await mac.vault.keys().first?.id)
        try await mac.vault.delete(id: kept)
        try await eventually("both deletions queued") { await mac.transport.pending.deletions.count == 2 }
        await mac.syncNow()
        await phone.syncNow()
        #expect(await server.allRecords.filter { $0.item.kind == .key }.isEmpty)
        #expect(try await phone.vault.keys().isEmpty)
        let pad = await Device(server: server)
        await pad.syncNow()
        #expect(try await pad.vault.keys().isEmpty)
    }
}

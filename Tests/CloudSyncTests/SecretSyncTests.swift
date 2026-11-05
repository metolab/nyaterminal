import CloudSync
import Domain
import Foundation
import HostCatalog
import Testing
import Vault

@Suite(.timeLimit(.minutes(1))) @MainActor struct SecretSyncTests {
    private let server = InMemoryCloudServer()

    private func save(_ host: Domain.Host, password: String? = nil, on device: Device) async throws {
        let before = await device.sync.stamp(of: .machine(host.id)) ?? .distantPast
        if let password, case .password(let account) = host.auth {
            try await device.secrets.write(Data(password.utf8), account: account)
        }
        try await device.catalog.upsert(host)
        try await device.stamped(.machine(host.id), after: before)
    }

    private func password(of host: Domain.Host, on device: Device) async throws -> String? {
        guard case .password(let account) = host.auth else { return nil }
        return try await device.secrets.read(account: account).map { String(decoding: $0, as: UTF8.self) }
    }

    @Test func passwordsTravelWithTheirMachine() async throws {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        let host = sshHost("pw", password: true)
        try await save(host, password: "hunter2", on: mac)
        await mac.syncNow()
        await phone.syncNow()
        #expect(await server.record(.machine(host.id))?.secret != nil)
        #expect(try await password(of: host, on: phone) == "hunter2")
    }

    @Test func aChangedPasswordTravels() async throws {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        let host = sshHost("pw", password: true)
        try await save(host, password: "old", on: mac)
        await mac.syncNow()
        await phone.syncNow()
        guard case .password(let account) = host.auth else { return }
        let before = await mac.sync.stamp(of: .machine(host.id)) ?? .distantPast
        try await mac.secrets.write(Data("new".utf8), account: account)
        try await mac.stamped(.machine(host.id), after: before)
        await mac.syncNow()
        await phone.syncNow()
        #expect(try await password(of: host, on: phone) == "new")
    }

    @Test func keysTravelWithTheirPrivatePartAndGoWhenDeleted() async throws {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        let key = try await mac.vault.generateEd25519(name: "laptop")
        try await mac.stamped(.key(key.id))
        await mac.syncNow()
        await phone.syncNow()
        #expect(try await phone.vault.keys().map(\.name) == ["laptop"])
        #expect(try await phone.vault.privateKeyPEM(id: key.id) == mac.vault.privateKeyPEM(id: key.id))

        let renamedAt = await mac.sync.stamp(of: .key(key.id)) ?? .distantPast
        try await mac.vault.rename(id: key.id, to: "work laptop")
        try await mac.stamped(.key(key.id), after: renamedAt)
        await mac.syncNow()
        await phone.syncNow()
        #expect(try await phone.vault.keys().map(\.name) == ["work laptop"])

        try await phone.vault.delete(id: key.id)
        try await eventually("deletion queued") { await phone.transport.pending.deletions == [.key(key.id)] }
        await phone.syncNow()
        await mac.syncNow()
        #expect(try await mac.vault.keys().isEmpty)
    }

    /// A key's record as a version with the switch left it: newer than the Mac's, and without the private part. The Mac has the
    /// key, so it sends it again with it, and the phone, which had nothing to take, gets the key.
    @Test func aKeyRecordWithoutItsPrivatePartIsFilledIn() async throws {
        let mac = await Device(server: server)
        let key = try await mac.vault.generateEd25519(name: "mb3")
        try await mac.stamped(.key(key.id))
        await mac.syncNow()
        try await strip(.key(key.id), newer: true)
        await mac.syncNow()
        #expect(await server.record(.key(key.id))?.secret != nil)
        let phone = await Device(server: server)
        await phone.syncNow()
        #expect(try await phone.vault.privateKeyPEM(id: key.id) == mac.vault.privateKeyPEM(id: key.id))
    }

    /// The same for a password: an edit from a device that has no password for the machine sends it without one. The device that
    /// has it puts it back, for every device.
    @Test func aMachineRecordWithoutItsPasswordIsFilledIn() async throws {
        let mac = await Device(server: server)
        let host = sshHost("pw", password: true)
        try await save(host, password: "hunter2", on: mac)
        await mac.syncNow()
        try await strip(.machine(host.id), newer: true)
        await mac.syncNow()
        #expect(await server.record(.machine(host.id))?.secret != nil)
        let phone = await Device(server: server)
        await phone.syncNow()
        #expect(try await password(of: host, on: phone) == "hunter2")
    }

    /// What a phone met: the Mac's own record of a key, sent while the switch kept the private part back, which the Mac had seen
    /// and so would never be sent anything newer of. The phone dropped it, and a machine there said its key was missing. The first
    /// connection of this version reads every record again and sends that one with its private part, and only that one: a record
    /// that is whole keeps its stamp. A relaunch does not read everything again.
    @Test func anOldRecordWithoutItsPrivatePartIsFoundAndFilledInOnce() async throws {
        let mac = await Device(server: server, connected: false)
        let stripped = try await mac.vault.generateEd25519(name: "mb3")
        let whole = try await mac.vault.generateEd25519(name: "lynkey")
        let host = Domain.Host(name: "nbdev", address: "nbdev.example", user: "me", auth: .privateKey(keyID: stripped.id))
        try await mac.catalog.upsert(host)
        let sentAt = Date(timeIntervalSinceReferenceDate: 815_475_427)
        for (key, secret) in [(stripped, nil), (whole, try await mac.vault.privateKeyPEM(id: whole.id))] {
            let body = try JSONEncoder().encode(try await mac.vault.metadata(id: key.id))
            let record = CloudRecord(item: .key(key.id), modifiedAt: sentAt, body: body, secret: secret)
            _ = await server.save(record, knownVersion: nil)
        }
        // The Mac's journal as the version with the switch left it: it sent both, and has seen nothing newer of either.
        let directory = TemporaryDirectory("nya-sync-journal")
        try FileManager.default.createDirectory(at: directory.url, withIntermediateDirectories: true)
        let stamps = [stripped, whole].map { ("key-\($0.id.uuidString)", sentAt.timeIntervalSinceReferenceDate) }
        let journal: [String: Any] = [
            "stamps": Dictionary(uniqueKeysWithValues: stamps),
            "waitingSaves": [], "waitingDeletions": [], "needsFullUpload": false, "syncsSecrets": true,
        ]
        try JSONSerialization.data(withJSONObject: journal)
            .write(to: directory.url.appendingPathComponent("cloud-sync.json"))
        let phone = await Device(server: server)
        await phone.syncNow()
        #expect(try await phone.vault.keys().map(\.name) == ["lynkey"])

        let updated = SyncCoordinator(catalog: mac.catalog, secrets: mac.secrets, directory: directory.url)
        let transport = InMemoryCloudTransport(server: server)
        await updated.connect(transport)
        await updated.syncNow()
        #expect(await transport.fetchedEverything == 1)
        #expect(await server.record(.key(stripped.id))?.secret != nil)
        #expect(await updated.stamp(of: .key(whole.id)) == sentAt)
        let filledAt = try #require(await updated.stamp(of: .key(stripped.id)))
        #expect(filledAt > sentAt)

        await phone.syncNow()
        #expect(Set(try await phone.vault.keys().map(\.name)) == ["mb3", "lynkey"])
        #expect(try await phone.vault.privateKeyPEM(id: stripped.id) == mac.vault.privateKeyPEM(id: stripped.id))

        await updated.disconnect()
        let relaunched = SyncCoordinator(catalog: mac.catalog, secrets: mac.secrets, directory: directory.url)
        let again = InMemoryCloudTransport(server: server)
        await relaunched.connect(again)
        #expect(await again.fetchedEverything == 0)
        #expect(await relaunched.stamp(of: .key(stripped.id)) == filledAt)
    }

    /// What most likely kept `mb3` from the owner's phone: the record arrived in a sync in the background, while the phone was
    /// locked and its keychain refused it. It was dropped as if there were nothing to take, and never came again. Now it is read
    /// again on the next sync with the phone unlocked, and so is a password, which the machine waits for.
    @Test func whatALockedPhoneCouldNotWriteArrivesOnceItIsUnlocked() async throws {
        let mac = await Device(server: server)
        let key = try await mac.vault.generateEd25519(name: "mb3")
        try await mac.stamped(.key(key.id))
        let nbdev = Domain.Host(name: "nbdev", address: "nbdev.example", user: "me", auth: .privateKey(keyID: key.id))
        try await mac.catalog.upsert(nbdev)
        try await mac.stamped(.machine(nbdev.id))
        let host = sshHost("pw", password: true)
        try await save(host, password: "hunter2", on: mac)
        await mac.syncNow()

        // A sync in the background: the records come with the phone locked, the check of everything with them.
        let keychain = LockableSecretStore()
        let phone = await Device(server: server, connected: false, store: keychain)
        await keychain.lock(true)
        await phone.sync.connect(phone.transport)
        let fetchesBefore = await phone.transport.fetchedEverything
        await keychain.lock(false)
        #expect(try await phone.vault.keys().isEmpty)
        #expect(try await password(of: host, on: phone) == nil)

        // Opened: the app's foreground sync.
        await phone.syncNow()
        #expect(await phone.transport.fetchedEverything > fetchesBefore)
        #expect(try await phone.vault.privateKeyPEM(id: key.id) == mac.vault.privateKeyPEM(id: key.id))
        #expect(phone.host(named: "nbdev") != nil)
        #expect(try await password(of: host, on: phone) == "hunter2")
        let checks = await phone.transport.fetchedEverything
        await phone.syncNow()
        #expect(await phone.transport.fetchedEverything == checks)
    }

    /// The server's copy of an item, as an older version or a device without its secrets would write it.
    private func strip(_ item: SyncItem, newer: Bool) async throws {
        let current = try #require(await server.record(item))
        let version = try #require(await server.version(of: item))
        var stripped = current
        stripped.secret = nil
        if newer { stripped.modifiedAt = current.modifiedAt.addingTimeInterval(1) }
        _ = await server.save(stripped, knownVersion: version)
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct KnownHostSyncTests {
    private let server = InMemoryCloudServer()

    private func trust(_ address: String, on device: Device) async throws {
        try await device.knownHosts.trust(KnownHost(host: address, port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:x"))
    }

    @Test func anAcceptedHostKeyGoesWithASyncedMachine() async throws {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        let host = sshHost("box")
        try await mac.catalog.upsert(host)
        try await mac.stamped(.machine(host.id))
        try await trust("box.example", on: mac)
        try await mac.stamped(.knownHost("box.example", 22))
        await mac.syncNow()
        await phone.syncNow()
        #expect(try await phone.knownHosts.evaluate(host: "box.example", port: 22, fingerprint: "SHA256:x") == .trusted)
    }

    @Test func aMachineOnlyHereKeepsItsHostKeyOutOfICloud() async throws {
        let mac = await Device(server: server)
        var host = sshHost("box")
        host.scope = .deviceOnly
        try await mac.catalog.upsert(host)
        try await trust("box.example", on: mac)
        // Streams keep order: once a later change is in, the trust before it was looked at too.
        let marker = sshHost("marker")
        try await mac.catalog.upsert(marker)
        try await mac.stamped(.machine(marker.id))
        await mac.syncNow()
        #expect(await server.allRecords.map(\.item) == [.machine(marker.id)])
        #expect(await mac.sync.stamp(of: .knownHost("box.example", 22)) == nil)
    }

    @Test func aHostKeyDeletedElsewhereStaysForAMachineOnlyHere() async throws {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        let shared = sshHost("box")
        try await mac.catalog.upsert(shared)
        try await mac.stamped(.machine(shared.id))
        try await trust("box.example", on: mac)
        try await mac.stamped(.knownHost("box.example", 22))
        await mac.syncNow()
        await phone.syncNow()
        // The phone also reaches it as a machine of its own.
        var own = sshHost("box-here", address: "box.example")
        own.scope = .deviceOnly
        try await phone.catalog.upsert(own)
        try await mac.catalog.delete(id: shared.id)
        try await eventually("deletions queued") { await mac.transport.pending.deletions.count == 2 }
        await mac.syncNow()
        await phone.syncNow()
        #expect(phone.host(named: "box") == nil)
        #expect(try await phone.knownHosts.evaluate(host: "box.example", port: 22, fingerprint: "SHA256:x") == .trusted)
    }
}

@Suite struct SyncItemTests {
    @Test(arguments: [
        SyncItem.machine(MachineID()), .key(UUID()), .knownHost("Box.Example", 22), .knownHost("fe80::1%en0", 2222),
    ])
    func recordNamesRoundTrip(item: SyncItem) {
        #expect(SyncItem(recordName: item.recordName) == item)
        #expect(item.recordName.allSatisfy { $0.isASCII && !$0.isWhitespace })
    }
}

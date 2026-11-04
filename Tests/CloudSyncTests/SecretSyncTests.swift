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

    @Test func passwordsStayHomeUntilTurnedOn() async throws {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        let host = sshHost("pw", password: true)
        try await save(host, password: "hunter2", on: mac)
        await mac.syncNow()
        await phone.syncNow()
        #expect(phone.host(named: "pw") != nil)
        #expect(try await password(of: host, on: phone) == nil)
        #expect(await server.record(.machine(host.id))?.secret == nil)

        await phone.sync.setSyncsSecrets(true)
        await mac.sync.setSyncsSecrets(true)
        await mac.syncNow()
        await phone.syncNow()
        #expect(try await password(of: host, on: phone) == "hunter2")
    }

    @Test func turningItOffTakesThemOutOfICloudButNotOffDevices() async throws {
        let mac = await Device(server: server, syncsSecrets: true)
        let phone = await Device(server: server, syncsSecrets: true)
        let host = sshHost("pw", password: true)
        try await save(host, password: "hunter2", on: mac)
        await mac.syncNow()
        await phone.syncNow()
        #expect(await server.record(.machine(host.id))?.secret != nil)
        await mac.sync.setSyncsSecrets(false)
        await phone.sync.setSyncsSecrets(false)
        await mac.syncNow()
        await phone.syncNow()
        #expect(await server.record(.machine(host.id))?.secret == nil)
        #expect(try await password(of: host, on: phone) == "hunter2")
    }

    @Test func aChangedPasswordTravels() async throws {
        let mac = await Device(server: server, syncsSecrets: true)
        let phone = await Device(server: server, syncsSecrets: true)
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

    /// The phone hears that the account syncs passwords after the Mac sent its own. Sending a newer record without the password
    /// would have taken it out of iCloud, and kept the phone from ever getting it.
    @Test func aDeviceTurnedOnLaterDoesNotStripWhatItLacks() async throws {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        let host = sshHost("pw", password: true)
        try await save(host, password: "hunter2", on: mac)
        await mac.syncNow()
        await phone.syncNow()
        await mac.sync.setSyncsSecrets(true)
        await mac.syncNow()
        await phone.sync.setSyncsSecrets(true)
        await phone.syncNow()
        #expect(await server.record(.machine(host.id))?.secret != nil)
        #expect(try await password(of: host, on: phone) == "hunter2")
    }

    @Test func secretsAreTakenEvenBeforeThisDeviceHeardTheyAreOn() async throws {
        let mac = await Device(server: server, syncsSecrets: true)
        let phone = await Device(server: server)
        let host = sshHost("pw", password: true)
        try await save(host, password: "hunter2", on: mac)
        await mac.syncNow()
        await phone.syncNow()
        #expect(try await password(of: host, on: phone) == "hunter2")
    }

    @Test func keysTravelWithTheirPrivatePartAndGoWhenDeleted() async throws {
        let mac = await Device(server: server, syncsSecrets: true)
        let phone = await Device(server: server, syncsSecrets: true)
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

    /// The switch is kept with the journal. A launch used to take it for a change, stamp every machine with a password now, and send
    /// the relaunched device's old copy over a newer edit from another device.
    @Test func aRelaunchDoesNotSendOldCopiesOverNewerEdits() async throws {
        let directory = TemporaryDirectory("nya-sync-journal")
        let mac = await Device(server: server, syncsSecrets: true)
        let host = sshHost("pw", password: true)
        try await save(host, password: "hunter2", on: mac)
        await mac.syncNow()

        let first = SyncCoordinator(catalog: mac.catalog, secrets: mac.secrets, directory: directory.url)
        await first.setSyncsSecrets(true)
        let stamped = await first.stamp(of: .machine(host.id))
        let relaunched = SyncCoordinator(catalog: mac.catalog, secrets: mac.secrets, directory: directory.url)
        await relaunched.setSyncsSecrets(true)
        #expect(await relaunched.stamp(of: .machine(host.id)) == stamped)
    }

    @Test func aKeyWithoutItsPrivatePartIsNotMadeUp() async throws {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        let key = try await mac.vault.generateEd25519(name: "laptop")
        try await mac.stamped(.key(key.id))
        await mac.syncNow()
        await phone.syncNow()
        #expect(await server.record(.key(key.id))?.secret == nil)
        #expect(try await phone.vault.keys().isEmpty)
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

import CloudSync
import Domain
import Foundation
import HostCatalog
import Testing

@Suite(.timeLimit(.minutes(1))) @MainActor struct MachineSyncTests {
    private let server = InMemoryCloudServer()

    /// Upserts on a device and waits for its sync to take the change in.
    private func save(_ host: Domain.Host, on device: Device) async throws {
        let before = await device.sync.stamp(of: .machine(host.id)) ?? .distantPast
        try await device.catalog.upsert(host)
        try await device.stamped(.machine(host.id), after: before)
    }

    @Test func aMachineAddedOnOneDeviceIsOnTheOther() async throws {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        var host = sshHost("build")
        host.enabled = false
        try await save(host, on: mac)
        await mac.syncNow()
        await phone.syncNow()
        let arrived = try #require(phone.host(named: "build"))
        #expect(arrived.address == "build.example")
        #expect(arrived.enabled, "a machine from iCloud connects, whatever the device it came from does")
        #expect(arrived.scope == .synced)
    }

    @Test func whetherToConnectStaysOnEachDevice() async throws {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        let host = sshHost("build")
        try await save(host, on: mac)
        await mac.syncNow()
        await phone.syncNow()
        var off = try #require(phone.host(named: "build"))
        off.enabled = false
        try await phone.catalog.upsert(off)
        // Streams keep order: once a later change is in, the one before it was looked at too.
        try await save(sshHost("marker"), on: phone)
        let build = try #require(phone.host(named: "build"))
        #expect(await !phone.transport.pending.saves.contains(.machine(build.id)))
        await phone.syncNow()
        await mac.syncNow()
        #expect(mac.host(named: "build")?.enabled == true)
        #expect(phone.host(named: "build")?.enabled == false, "and the record coming back does not turn it on again")
    }

    @Test func onlyOnThisDeviceTakesItOffTheOthers() async throws {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        var host = sshHost("secret-lab")
        try await save(host, on: mac)
        await mac.syncNow()
        await phone.syncNow()
        #expect(phone.host(named: "secret-lab") != nil)
        host.scope = .deviceOnly
        try await save(host, on: mac)
        await mac.syncNow()
        await phone.syncNow()
        #expect(mac.host(named: "secret-lab")?.scope == .deviceOnly)
        #expect(phone.host(named: "secret-lab") == nil)
        #expect(await server.record(.machine(host.id)) == nil)
    }

    @Test func aDeletionWinsOverAnEditMadeMeanwhile() async throws {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        var host = sshHost("shared")
        try await save(host, on: mac)
        await mac.syncNow()
        await phone.syncNow()
        // The phone edits after the Mac kept it to itself, and syncs first.
        host.scope = .deviceOnly
        try await save(host, on: mac)
        var edited = try #require(phone.host(named: "shared"))
        edited.name = "renamed"
        try await save(edited, on: phone)
        await phone.syncNow()
        await mac.syncNow()
        await phone.syncNow()
        #expect(phone.host(named: "renamed") == nil)
        #expect(mac.host(named: "shared")?.scope == .deviceOnly)
        #expect(await server.allRecords.isEmpty)
    }

    @Test func theLaterEditWins() async throws {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        let host = sshHost("box")
        try await save(host, on: mac)
        await mac.syncNow()
        await phone.syncNow()
        var early = host
        early.name = "early"
        try await save(early, on: mac)
        var late = host
        late.name = "late"
        try await save(late, on: phone)
        await phone.syncNow()
        await mac.syncNow()
        await phone.syncNow()
        #expect(mac.catalog.hosts.map(\.name) == ["late"])
        #expect(phone.catalog.hosts.map(\.name) == ["late"])
    }

    @Test func theLocalMachineNeverLeaves() async throws {
        let mac = await Device(server: server)
        try await mac.catalog.upsert(.local(name: "This Mac"))
        try await save(sshHost("remote"), on: mac)
        await mac.syncNow()
        #expect(await server.allRecords.map(\.item.kind) == [.machine])
        #expect(await mac.everythingNames() == ["remote"])
    }

    @Test func whatArrivesIsNotSentBack() async throws {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        try await save(sshHost("one"), on: mac)
        await mac.syncNow()
        await phone.syncNow()
        #expect(await phone.transport.pending.saves.isEmpty)
        #expect(await phone.transport.pending.deletions.isEmpty)
    }

    @Test func changesWhileOffWaitAndGoUpWhenOn() async throws {
        let mac = await Device(server: server, connected: false)
        let host = sshHost("offline")
        try await save(host, on: mac)
        #expect(await server.allRecords.isEmpty)
        await mac.sync.connect(mac.transport)
        #expect(await server.record(.machine(host.id)) != nil)
    }

    @Test func aSecondDeviceTakesWhatTheServerHasOverItsOldCopy() async throws {
        let mac = await Device(server: server)
        let host = sshHost("box")
        try await save(host, on: mac)
        var renamed = host
        renamed.name = "renamed"
        try await save(renamed, on: mac)
        await mac.syncNow()
        // A device that had the machine before it ever synced, as a restore from a backup would leave it.
        let phone = await Device(server: server, connected: false)
        try await phone.catalog.applyRemote { $0.append(host) }
        await phone.sync.connect(phone.transport)
        #expect(phone.catalog.hosts.map(\.name) == ["renamed"])
    }
}

extension Device {
    func everythingNames() async -> [String] {
        await sync.everything().compactMap { item in
            guard case .machine(let id) = item else { return nil }
            return catalog.host(id: id)?.name
        }
    }
}

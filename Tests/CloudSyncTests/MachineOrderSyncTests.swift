import CloudSync
import Domain
import Foundation
import HostCatalog
import Testing
import Vault

/// The order of machines, on devices that do not all have the same ones.
@Suite(.timeLimit(.minutes(1))) @MainActor struct MachineOrderSyncTests {
    private let server = InMemoryCloudServer()

    private func save(_ host: Domain.Host, on device: Device) async throws {
        let before = await device.sync.stamp(of: .machine(host.id)) ?? .distantPast
        try await device.catalog.upsert(host)
        try await device.stamped(.machine(host.id), after: before)
    }

    /// Moves a machine before another, or to the end, and waits for its sync to take the move in.
    private func move(_ name: String, before target: String?, on device: Device) async throws {
        let host = try #require(device.host(named: name))
        let stamp = await device.sync.stamp(of: .machine(host.id)) ?? .distantPast
        try await device.catalog.move([host.id], before: target.flatMap { device.host(named: $0)?.id })
        if host.syncsToCloud { try await device.stamped(.machine(host.id), after: stamp) }
    }

    private func names(_ device: Device) -> [String] { device.catalog.hosts.map(\.name) }

    /// Three machines on both devices, synced.
    private func twoDevices() async throws -> (mac: Device, phone: Device) {
        let mac = await Device(server: server)
        let phone = await Device(server: server)
        for name in ["a", "b", "c"] { try await save(sshHost(name), on: mac) }
        await mac.syncNow()
        await phone.syncNow()
        return (mac, phone)
    }

    @Test func machinesArriveInTheirOrder() async throws {
        let (mac, phone) = try await twoDevices()
        #expect(names(phone) == ["a", "b", "c"])
        #expect(names(mac) == names(phone))
    }

    @Test func aMoveReachesTheOtherDeviceAsAnEditOfTheMovedMachine() async throws {
        let (mac, phone) = try await twoDevices()
        let before = await server.allRecords
        try await move("c", before: "a", on: mac)
        await mac.syncNow()
        let after = await server.allRecords
        let changed = Set(after.filter { !before.contains($0) }.map(\.item))
        #expect(changed == [.machine(try #require(mac.host(named: "c")).id)])
        await phone.syncNow()
        #expect(names(phone) == ["c", "a", "b"])
    }

    @Test func aMachineOnlyOnOneDeviceKeepsItsPlaceAmongTheSyncedOnes() async throws {
        let (mac, phone) = try await twoDevices()
        var lab = sshHost("lab")
        lab.scope = .deviceOnly
        try await mac.catalog.upsert(lab)
        try await move("lab", before: "b", on: mac)
        #expect(names(mac) == ["a", "lab", "b", "c"])
        // The phone, which has no lab, moves c to the top, and then b between a and where lab is on the Mac.
        try await move("c", before: "a", on: phone)
        await phone.syncNow()
        await mac.syncNow()
        #expect(names(mac) == ["c", "a", "lab", "b"])
        try await move("b", before: "a", on: phone)
        await phone.syncNow()
        await mac.syncNow()
        #expect(names(phone) == ["c", "b", "a"])
        #expect(names(mac) == ["c", "b", "a", "lab"], "lab stays after a, where it was put")
    }

    @Test func movesOnBothDevicesAtOnceEndInTheSameOrder() async throws {
        let (mac, phone) = try await twoDevices()
        try await move("a", before: nil, on: mac)
        try await move("c", before: "a", on: phone)
        await mac.syncNow()
        await phone.syncNow()
        await mac.syncNow()
        #expect(names(mac) == names(phone))
        #expect(names(mac) == ["c", "b", "a"])
    }

    @Test func aMachineAddedOnADeviceThatNeverHadTheOthersGoesWhereItsKeySays() async throws {
        let (mac, _) = try await twoDevices()
        try await move("c", before: "a", on: mac)
        await mac.syncNow()
        // A device that joins later, with a machine of its own first.
        let tablet = await Device(server: server, connected: false)
        try await tablet.catalog.upsert(sshHost("own"))
        await tablet.sync.connect(tablet.transport)
        await tablet.syncNow()
        let synced = names(tablet).filter { $0 != "own" }
        #expect(synced == ["c", "a", "b"])
    }

    @Test func positionsGivenAtLoadGoUp() async throws {
        // A list from before positions, which the load gives them before the sync is listening.
        let temporary = TemporaryDirectory("nya-sync-old")
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(["b", "a"].map { sshHost($0) }))
        try FileManager.default.createDirectory(at: temporary.url, withIntermediateDirectories: true)
        let document: [String: Any] = ["schemaVersion": CatalogSchema.currentVersion, "hosts": encoded]
        try JSONSerialization.data(withJSONObject: document).write(to: temporary.url.appendingPathComponent("hosts.json"))
        let catalog = HostCatalog(directory: temporary.url)
        await catalog.load()
        let sync = SyncCoordinator(catalog: catalog, secrets: ObservedSecretStore(InMemorySecretStore()), directory: nil)
        await sync.start()
        await sync.connect(InMemoryCloudTransport(server: server))
        await sync.syncNow()
        let records = await server.allRecords
        #expect(records.count == 2)
        let positions = try records.map { try JSONDecoder().decode(Domain.Host.self, from: $0.body).position }
        #expect(positions.allSatisfy { $0 != nil })
        let phone = await Device(server: server)
        await phone.syncNow()
        #expect(names(phone) == ["b", "a"])
    }

    @Test func aRecordWithoutAPositionLeavesTheMachineWhereItIs() async throws {
        let (mac, phone) = try await twoDevices()
        // A device with a version from before positions renames a and sends its record without one.
        let a = try #require(phone.host(named: "a"))
        let current = await server.changes(since: 0).records.first { $0.record.item == .machine(a.id) }
        let (record, version) = try #require(current)
        var body = try #require(try JSONSerialization.jsonObject(with: record.body) as? [String: Any])
        body["position"] = nil
        body["name"] = "renamed"
        var older = record
        older.body = try JSONSerialization.data(withJSONObject: body)
        older.modifiedAt = Date().addingTimeInterval(60)
        _ = await server.save(older, knownVersion: version)
        try await move("c", before: "a", on: phone)
        await phone.syncNow()
        await mac.syncNow()
        #expect(names(phone) == ["c", "renamed", "b"], "renamed where it was on the phone")
        #expect(names(mac) == ["c", "renamed", "b"], "and on the Mac")
    }
}

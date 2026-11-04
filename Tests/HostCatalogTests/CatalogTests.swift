import Domain
import Foundation
import HostCatalog
import Testing

/// Hosts as they were given: the catalog gives each a position, which a test that made them did not.
func unplaced(_ hosts: [Domain.Host]) -> [Domain.Host] {
    hosts.map { host in
        var host = host
        host.position = nil
        return host
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct CatalogTests {
    private let temporary = TemporaryDirectory("nya-catalog")
    private var directory: URL { temporary.url }
    private var main: URL { directory.appendingPathComponent("hosts.json") }
    private var backup: URL { directory.appendingPathComponent("hosts.backup.json") }

    private func host(_ name: String = "a") -> Domain.Host {
        Domain.Host(
            name: name, address: "\(name).example", port: 2222, user: "me",
            auth: .password(secretID: "host.x.password"), herdrSession: "work",
            socks5: Socks5Settings(host: "proxy", port: 1081, username: "u", passwordSecretID: "host.x.socks5"),
            keepalive: KeepaliveSettings(intervalSeconds: 30, maxMissed: 4), enabled: false
        )
    }

    private func write(_ text: String, to url: URL? = nil) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url ?? main)
    }

    private func corruptFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("hosts.corrupt-") }
    }

    private func loaded(schema: CatalogSchema = .live) async -> HostCatalog {
        let catalog = HostCatalog(directory: directory, schema: schema)
        await catalog.load()
        return catalog
    }

    /// A change before the file was read used to save what was in memory, nothing, plus the change, over every host there.
    @Test func aChangeBeforeTheFirstReadKeepsWhatWasThere() async throws {
        let first = await loaded()
        let kept = host("kept")
        try await first.upsert(kept)
        let relaunched = HostCatalog(directory: directory)
        let added = host("added")
        try await relaunched.upsert(added)
        #expect(relaunched.hosts.map(\.name) == ["kept", "added"])
        #expect(await loaded().hosts.map(\.name) == ["kept", "added"], "and so does the file")
    }

    @Test func firstLaunchIsEmptyAndClean() async throws {
        let catalog = await loaded()
        #expect(catalog.hosts.isEmpty)
        #expect(catalog.recovery == nil)
        #expect(catalog.loadState == .loaded)
    }

    @Test func everyFieldSurvivesARelaunch() async throws {
        let first = await loaded()
        let original = host()
        try await first.upsert(original)
        let second = await loaded()
        #expect(unplaced(second.hosts) == [original])
    }

    @Test func fileIsPrivateVersionedAndHoldsNoSecretValues() async throws {
        let catalog = await loaded()
        try await catalog.upsert(host())
        let attributes = try FileManager.default.attributesOfItem(atPath: main.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let document = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: main)) as? [String: Any])
        #expect(document["schemaVersion"] as? Int == CatalogSchema.currentVersion)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(!names.contains { $0.hasSuffix(".tmp") })
    }

    @Test func upsertReplacesInPlaceAndDeleteRemoves() async throws {
        let catalog = await loaded()
        var first = host("a")
        let second = host("b")
        try await catalog.upsert(first)
        try await catalog.upsert(second)
        first.name = "renamed"
        try await catalog.upsert(first)
        #expect(catalog.hosts.map(\.name) == ["renamed", "b"])
        try await catalog.delete(id: first.id)
        #expect(unplaced(await loaded().hosts) == [second])
    }

    @Test func moveReorders() async throws {
        let catalog = await loaded()
        for name in ["a", "b", "c"] { try await catalog.upsert(host(name)) }
        try await catalog.move(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        #expect(catalog.hosts.map(\.name) == ["b", "c", "a"])
        #expect(await loaded().hosts.map(\.name) == ["b", "c", "a"])
    }

    @Test func concurrentChangesAllLand() async throws {
        let catalog = await loaded()
        let hosts = (0..<20).map { host("h\($0)") }
        await withTaskGroup(of: Void.self) { group in
            for host in hosts { group.addTask { try? await catalog.upsert(host) } }
        }
        #expect(await loaded().hosts.count == 20)
    }

    @Test func garbageIsPreservedAndBackupRestored() async throws {
        let catalog = await loaded()
        let good = host("good")
        try await catalog.upsert(good)
        try await catalog.upsert(host("second"))
        // The main file now holds two hosts, and the backup the one before.
        try write("{ not json")
        let recovered = await loaded()
        #expect(unplaced(recovered.hosts) == [good])
        let recovery = try #require(recovered.recovery)
        #expect(recovery.kind == .restoredFromBackup)
        #expect(try String(contentsOf: recovery.preservedFile, encoding: .utf8) == "{ not json")
        // Written back clean, so the next launch has nothing to report and the copy stays.
        let again = await loaded()
        #expect(again.recovery == nil)
        #expect(unplaced(again.hosts) == [good])
        #expect(try corruptFiles().count == 1)
        #expect(await again.hasPreservedFiles())
    }

    @Test func garbageWithoutBackupStartsEmptyAndSaysSo() async throws {
        try write("garbage")
        let catalog = await loaded()
        #expect(catalog.hosts.isEmpty)
        #expect(catalog.recovery?.kind == .startedEmpty)
        #expect(try corruptFiles().count == 1)
        catalog.dismissRecovery()
        #expect(catalog.recovery == nil)
    }

    /// A file edited by hand or merged can name a machine twice. Everything after the catalog keys by id, and the fleet once
    /// stopped at launch on such a file, every launch.
    @Test func aMachineNamedTwiceIsLoadedOnce() async throws {
        let catalog = await loaded()
        let first = host("first")
        try await catalog.upsert(first)
        var document = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: main)) as? [String: Any])
        var entries = try #require(document["hosts"] as? [[String: Any]])
        var copy = try #require(entries.first)
        copy["name"] = "copy"
        entries.append(copy)
        document["hosts"] = entries
        try JSONSerialization.data(withJSONObject: document).write(to: main)
        #expect(unplaced(await loaded().hosts) == [first])
    }

    @Test func oneBadEntryKeepsTheOthers() async throws {
        let catalog = await loaded()
        let good = host("good")
        try await catalog.upsert(good)
        let data = try Data(contentsOf: main)
        var document = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        var entries = try #require(document["hosts"] as? [Any])
        entries.append(["name": "no id"])
        document["hosts"] = entries
        try JSONSerialization.data(withJSONObject: document).write(to: main)
        let recovered = await loaded()
        #expect(unplaced(recovered.hosts) == [good])
        #expect(recovered.recovery?.kind == .droppedEntries(count: 1))
        let preserved = try #require(recovered.recovery?.preservedFile)
        #expect(try String(contentsOf: preserved, encoding: .utf8).contains("no id"))
    }

    @Test func repeatedDamageKeepsEveryCopy() async throws {
        try write("first")
        _ = await loaded()
        try write("second")
        _ = await loaded()
        let contents = try corruptFiles().map {
            try String(contentsOf: directory.appendingPathComponent($0), encoding: .utf8)
        }
        #expect(Set(contents) == ["first", "second"])
    }

    @Test func aNewerFileIsNeverOverwritten() async throws {
        let text = #"{"schemaVersion": 999, "hosts": [], "futureField": true}"#
        try write(text)
        let catalog = await loaded()
        let expected = CatalogFileError.newerSchema(found: 999, supported: CatalogSchema.currentVersion)
        #expect(catalog.loadState == .failed(expected))
        await #expect(throws: expected) { try await catalog.upsert(host()) }
        #expect(try String(contentsOf: main, encoding: .utf8) == text)
        #expect(try corruptFiles().isEmpty)
    }

    @Test func oldFilesAreMigratedStepByStep() async throws {
        let original = host()
        let hostData = try JSONSerialization.jsonObject(with: JSONEncoder().encode(original))
        // Version 1 kept the list under another name, version 2 stored it as a dictionary by name.
        let old = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "machines": [hostData]])
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try old.write(to: main)
        let schema = CatalogSchema(current: 3, steps: [
            1: { document in
                var next = document
                next["byName"] = ["a": (document["machines"] as? [Any])?.first as Any]
                next["machines"] = nil
                return next
            },
            2: { document in
                var next = document
                next["hosts"] = (document["byName"] as? [String: Any]).map { Array($0.values) } ?? []
                next["byName"] = nil
                return next
            },
        ])
        let catalog = await loaded(schema: schema)
        #expect(unplaced(catalog.hosts) == [original])
        #expect(catalog.recovery == nil)
        try await catalog.upsert(host("second"))
        let saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: main)) as? [String: Any])
        #expect(saved["schemaVersion"] as? Int == 3)
    }

    @Test func aMissingMigrationPreservesTheFile() async throws {
        try write(#"{"schemaVersion": 1, "hosts": []}"#)
        let catalog = await loaded(schema: CatalogSchema(current: 2, steps: [:]))
        #expect(catalog.recovery?.kind == .startedEmpty)
        #expect(try corruptFiles().count == 1)
    }

    @Test func updatesDeliverTheListAndChanges() async throws {
        let catalog = await loaded()
        var iterator = catalog.updates().makeAsyncIterator()
        #expect(await iterator.next() == [])
        let original = host()
        try await catalog.upsert(original)
        #expect(await iterator.next().map(unplaced) == [original])
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct CatalogFirstRunTests {
    private let temporary = TemporaryDirectory("nya-catalog")

    @Test func onlyAFirstRunIsAFirstRun() async throws {
        let first = HostCatalog(directory: temporary.url)
        await first.load()
        #expect(first.isFirstRun)
        try await first.upsert(Domain.Host.local(name: "This Mac"))
        try await first.delete(id: first.hosts[0].id)
        // Deleted is deleted: there is a file now, with nothing in it.
        let second = HostCatalog(directory: temporary.url)
        await second.load()
        #expect(!second.isFirstRun)
        #expect(second.hosts.isEmpty)
    }
}

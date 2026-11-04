import Domain
import Foundation
import HostCatalog
import Testing

@Suite(.timeLimit(.minutes(1))) @MainActor struct HostOrderTests {
    private let temporary = TemporaryDirectory("nya-catalog-order")

    private func host(_ name: String) -> Domain.Host {
        Domain.Host(name: name, address: "\(name).example", user: "me", auth: .privateKey(keyID: UUID()))
    }

    private func loaded() async -> HostCatalog {
        let catalog = HostCatalog(directory: temporary.url)
        await catalog.load()
        return catalog
    }

    private func names(_ catalog: HostCatalog) -> [String] { catalog.hosts.map(\.name) }

    @Test func everyHostHasAPositionInTheOrderOfTheList() async throws {
        let catalog = await loaded()
        for name in ["a", "b", "c"] { try await catalog.upsert(host(name)) }
        let positions = catalog.hosts.compactMap(\.position)
        #expect(positions.count == 3)
        #expect(positions == positions.sorted())
        #expect(await loaded().hosts == catalog.hosts)
    }

    @Test func aListFromBeforePositionsGetsThemInItsOrder() async throws {
        let hosts = ["c", "a", "b"].map(host)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(hosts))
        try FileManager.default.createDirectory(at: temporary.url, withIntermediateDirectories: true)
        let document: [String: Any] = ["schemaVersion": CatalogSchema.currentVersion, "hosts": encoded]
        try JSONSerialization.data(withJSONObject: document).write(to: temporary.url.appendingPathComponent("hosts.json"))
        var changes: AsyncStream<CatalogChange>.AsyncIterator?
        let catalog = HostCatalog(directory: temporary.url)
        changes = catalog.changes().makeAsyncIterator()
        await catalog.load()
        #expect(names(catalog) == ["c", "a", "b"])
        #expect(catalog.hosts.allSatisfy { $0.position != nil })
        let change = try #require(await changes?.next())
        #expect(change.origin == .local, "a local change, so that iCloud carries the positions")
        #expect(Set(change.hosts.compactMap(\.new?.name)) == ["a", "b", "c"])
        #expect(await loaded().hosts == catalog.hosts, "and written down")
    }

    @Test func anEditKeepsTheHostWhereItIs() async throws {
        let catalog = await loaded()
        for name in ["a", "b", "c"] { try await catalog.upsert(host(name)) }
        var first = try #require(catalog.hosts.first)
        let position = first.position
        first.name = "renamed"
        first.position = nil
        try await catalog.upsert(first)
        #expect(names(catalog) == ["renamed", "b", "c"])
        #expect(catalog.hosts.first?.position == position)
    }

    @Test func aMoveChangesTheMovedHostAndNothingElse() async throws {
        let catalog = await loaded()
        for name in ["a", "b", "c", "d"] { try await catalog.upsert(host(name)) }
        let before = catalog.hosts
        var changes = catalog.changes().makeAsyncIterator()
        try await catalog.move(fromOffsets: IndexSet(integer: 3), toOffset: 1)
        #expect(names(catalog) == ["a", "d", "b", "c"])
        let change = try #require(await changes.next())
        #expect(change.hosts.map(\.id) == [before[3].id])
        #expect(catalog.hosts.filter { $0.name != "d" } == before.filter { $0.name != "d" })
        #expect(names(await loaded()) == ["a", "d", "b", "c"])
    }

    @Test func movesByOffsetGoWhereAListPutsThem() async throws {
        let catalog = await loaded()
        for name in ["a", "b", "c", "d"] { try await catalog.upsert(host(name)) }
        try await catalog.move(fromOffsets: IndexSet(integer: 0), toOffset: 4)
        #expect(names(catalog) == ["b", "c", "d", "a"])
        try await catalog.move(fromOffsets: IndexSet([1, 2]), toOffset: 0)
        #expect(names(catalog) == ["c", "d", "b", "a"])
        try await catalog.move(fromOffsets: IndexSet(integer: 3), toOffset: 2)
        #expect(names(catalog) == ["c", "d", "a", "b"])
    }

    @Test func aMoveToWhereItIsChangesNothing() async throws {
        let catalog = await loaded()
        for name in ["a", "b"] { try await catalog.upsert(host(name)) }
        let before = catalog.hosts
        try await catalog.move(fromOffsets: IndexSet(integer: 0), toOffset: 1)
        try await catalog.move([before[1].id], before: nil)
        #expect(catalog.hosts == before)
    }

    @Test func neighboursWithTheSameKeyGetNewOnes() async throws {
        let catalog = await loaded()
        for name in ["a", "b", "c"] { try await catalog.upsert(host(name)) }
        // Two devices made the same key at once.
        let tie = catalog.hosts[0].position
        try await catalog.applyRemote { list in list[1].position = tie }
        let ids = catalog.hosts.map(\.id)
        let c = try #require(catalog.hosts.first { $0.name == "c" })
        try await catalog.move([c.id], before: ids[1])
        #expect(catalog.hosts.map(\.id) == [ids[0], c.id, ids[1]])
        let positions = catalog.hosts.compactMap(\.position)
        #expect(positions.count == 3 && Set(positions).count == 3 && positions == positions.sorted())
    }
}

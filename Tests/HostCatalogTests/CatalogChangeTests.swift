import Domain
import Foundation
import HostCatalog
import Testing

@Suite(.timeLimit(.minutes(1))) @MainActor struct CatalogChangeTests {
    private let temporary = TemporaryDirectory("nya-catalog-changes")

    private func host(_ name: String) -> Domain.Host {
        Domain.Host(name: name, address: "\(name).example", user: "me", auth: .privateKey(keyID: UUID()))
    }

    private func loaded() async -> HostCatalog {
        let catalog = HostCatalog(directory: temporary.url)
        await catalog.load()
        return catalog
    }

    @Test func eachWriteSaysWhatItDidAndWhoDidIt() async throws {
        let catalog = await loaded()
        var changes = catalog.changes().makeAsyncIterator()
        var first = host("a")
        try await catalog.upsert(first)
        let added = try #require(await changes.next())
        #expect(added == CatalogChange(origin: .local, hosts: [HostChange(old: nil, new: first)]))

        let renamed = { var host = first; host.name = "b"; return host }()
        try await catalog.applyRemote { list in list[0] = renamed }
        let remote = try #require(await changes.next())
        #expect(remote == CatalogChange(origin: .remote, hosts: [HostChange(old: first, new: renamed)]))
        first = renamed

        try await catalog.delete(id: first.id)
        let deleted = try #require(await changes.next())
        #expect(deleted.hosts == [HostChange(old: first, new: nil)])
    }

    @Test func aReorderOrAWriteThatChangesNothingIsNotReported() async throws {
        let catalog = await loaded()
        let (one, two) = (host("one"), host("two"))
        try await catalog.upsert(one)
        try await catalog.upsert(two)
        var changes = catalog.changes().makeAsyncIterator()
        try await catalog.move(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        try await catalog.upsert(one)
        var three = host("three")
        three.scope = .deviceOnly
        try await catalog.upsert(three)
        // The first change reported is the third write.
        #expect(try #require(await changes.next()).hosts.map(\.new) == [three])
        #expect(catalog.hosts.map(\.name) == ["two", "one", "three"])
    }

    @Test func scopeIsKeptAndOldFilesAreSynced() async throws {
        let catalog = await loaded()
        var kept = host("kept")
        kept.scope = .deviceOnly
        try await catalog.upsert(kept)
        try await catalog.upsert(.local(name: "Mac"))
        let relaunched = await loaded()
        #expect(relaunched.hosts.map(\.scope) == [.deviceOnly, .deviceOnly])
        #expect(relaunched.hosts.map(\.syncsToCloud) == [false, false])
        let old = #"{"id":{"rawValue":"7D3C2B1A-0000-4000-8000-000000000001"},"name":"old","address":"a","user":"u","#
            + #""auth":{"privateKey":{"keyID":"7D3C2B1A-0000-4000-8000-000000000002"}}}"#
        let decoded = try JSONDecoder().decode(Domain.Host.self, from: Data(old.utf8))
        #expect(decoded.scope == .synced, "a catalog from before scope existed syncs")
    }
}

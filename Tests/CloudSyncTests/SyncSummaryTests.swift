import CloudSync
import Domain
import Foundation
import HostCatalog
import Testing

/// Settings' counts: what this device offers, and how much of it iCloud has as it is here.
@Suite(.timeLimit(.minutes(1))) @MainActor struct SyncSummaryTests {
    private let server = InMemoryCloudServer()

    @Test func whatWaitsAndWhatIsThere() async throws {
        let mac = await Device(server: server)
        let key = try await mac.vault.generateEd25519(name: "lynkey")
        try await mac.stamped(.key(key.id))
        let synced = Domain.Host(name: "aya1", address: "aya1.example", user: "me", auth: .privateKey(keyID: key.id))
        try await mac.catalog.upsert(synced)
        try await mac.stamped(.machine(synced.id))
        var onlyHere = sshHost("only here")
        onlyHere.scope = .deviceOnly
        try await mac.catalog.upsert(onlyHere)

        let before = try #require(await mac.sync.summary())
        #expect(before.machines == .init(synced: 0, waiting: 1))
        #expect(before.keys == .init(synced: 0, waiting: 1))
        #expect(before.hostKeys == .init())
        #expect(before.machinesOnlyHere == 1)
        #expect(!before.includesSecrets)

        await mac.syncNow()
        let after = try #require(await mac.sync.summary())
        #expect(after.machines == .init(synced: 1, waiting: 0))
        #expect(after.keys == .init(synced: 1, waiting: 0))
    }

    /// What came from another device is there as it is here.
    @Test func whatArrivedIsSynced() async throws {
        let mac = await Device(server: server, syncsSecrets: true)
        let phone = await Device(server: server, syncsSecrets: true)
        let key = try await mac.vault.generateEd25519(name: "lynkey")
        try await mac.stamped(.key(key.id))
        await mac.syncNow()
        await phone.syncNow()
        let summary = try #require(await phone.sync.summary())
        #expect(summary.keys == .init(synced: 1, waiting: 0))
        #expect(summary.includesSecrets)
    }

    @Test func nothingWhileOff() async throws {
        let mac = await Device(server: server, connected: false)
        #expect(await mac.sync.summary() == nil)
    }
}

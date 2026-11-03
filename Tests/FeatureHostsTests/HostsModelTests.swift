import Domain
import FeatureHosts
import Foundation
import HostCatalog
import HostLink
import Navigation
import Testing
import Vault

@Suite(.timeLimit(.minutes(1))) @MainActor struct HostsModelTests {
    @Test func addingStoresThePasswordInSecretsAndNotInTheCatalog() async throws {
        let harness = await HostsHarness()
        let host = try await harness.addPasswordHost()
        let account = HostSecrets.passwordAccount(for: host.id)
        #expect(await harness.secrets.read(account: account) == Data("secret".utf8))
        #expect(harness.model.form == nil)
        #expect(harness.selection.selectedMachine == host.id)
        let file = harness.directory.appendingPathComponent("hosts.json")
        #expect(!(try String(contentsOf: file, encoding: .utf8)).contains("secret\""))
    }

    @Test func aFormWithProblemsStaysUpAndStoresNothing() async throws {
        let harness = await HostsHarness()
        harness.model.beginAdd()
        let form = try #require(harness.model.form)
        form.draft.authKind = .password
        form.draft.password = "secret"
        #expect(form.visibleIssue(.name) == nil)
        await form.save()
        #expect(form.visibleIssue(.name) == .required)
        #expect(harness.model.form != nil)
        #expect(harness.catalog.hosts.isEmpty)
        #expect(await harness.secrets.accounts(withPrefix: "").isEmpty)
    }

    @Test func aFailedCatalogWriteLeavesNoSecretBehind() async throws {
        let harness = await HostsHarness()
        // A newer file makes the catalog refuse every save.
        try FileManager.default.createDirectory(at: harness.directory, withIntermediateDirectories: true)
        try Data(#"{"schemaVersion": 999, "hosts": []}"#.utf8)
            .write(to: harness.directory.appendingPathComponent("hosts.json"))
        await harness.catalog.load()
        harness.model.beginAdd()
        let form = try #require(harness.model.form)
        harness.fill(form)
        form.draft.authKind = .password
        form.draft.password = "secret"
        await form.save()
        #expect(form.failure != nil)
        #expect(harness.model.form != nil)
        #expect(await harness.secrets.accounts(withPrefix: "").isEmpty)
    }

    @Test func editingKeepsAnUntouchedPasswordAndDropsReplacedSecrets() async throws {
        let harness = await HostsHarness()
        let host = try await harness.addPasswordHost()
        let account = HostSecrets.passwordAccount(for: host.id)

        harness.model.beginEdit(host)
        var form = try #require(harness.model.form)
        form.draft.name = "renamed"
        await form.save()
        #expect(harness.catalog.host(id: host.id)?.name == "renamed")
        #expect(await harness.secrets.read(account: account) == Data("secret".utf8))

        let key = try await harness.vault.generateEd25519(name: "k")
        await harness.model.refreshKeys()
        harness.model.beginEdit(try #require(harness.catalog.host(id: host.id)))
        form = try #require(harness.model.form)
        form.draft.authKind = .key
        form.draft.keyID = key.id
        await form.save()
        #expect(harness.catalog.host(id: host.id)?.auth == .privateKey(keyID: key.id))
        #expect(await harness.secrets.read(account: account) == nil)
    }

    private func trust(_ harness: HostsHarness, _ address: String, port: UInt16 = 22) async throws {
        try await harness.knownHosts.trust(KnownHost(
            host: address, port: port, algorithm: "ssh-ed25519", fingerprint: "SHA256:x"
        ))
    }

    @Test func deletingRemovesSecretsAndKnownHostAfterConfirmation() async throws {
        let harness = await HostsHarness()
        let host = try await harness.addPasswordHost()
        try await trust(harness, host.address)
        harness.model.requestDelete(host)
        #expect(harness.catalog.hosts.count == 1)
        await harness.model.confirmDelete()
        #expect(harness.catalog.hosts.isEmpty)
        #expect(harness.selection.route == nil)
        #expect(await harness.secrets.accounts(withPrefix: HostSecrets.prefix).isEmpty)
        #expect(try await harness.knownHosts.record(host: host.address, port: host.port) == nil)
    }

    @Test func aKnownHostStaysWhileAnotherHostUsesIt() async throws {
        let harness = await HostsHarness()
        let first = try await harness.addPasswordHost(name: "a", address: "shared.example")
        let second = try await harness.addPasswordHost(name: "b", address: "SHARED.example")
        try await trust(harness, "shared.example")
        harness.model.requestDelete(first)
        await harness.model.confirmDelete()
        #expect(try await harness.knownHosts.record(host: "shared.example", port: 22) != nil)
        harness.model.requestDelete(second)
        await harness.model.confirmDelete()
        #expect(try await harness.knownHosts.record(host: "shared.example", port: 22) == nil)
    }

    @Test func changingTheAddressForgetsTheOldKnownHost() async throws {
        let harness = await HostsHarness()
        let host = try await harness.addPasswordHost()
        try await trust(harness, host.address)
        harness.model.beginEdit(host)
        let form = try #require(harness.model.form)
        form.draft.address = "moved.example"
        await form.save()
        #expect(try await harness.knownHosts.record(host: host.address, port: host.port) == nil)
    }

    @Test func cancellingADeleteChangesNothing() async throws {
        let harness = await HostsHarness()
        let host = try await harness.addPasswordHost()
        harness.model.requestDelete(host)
        harness.model.pendingDeletion = nil
        await harness.model.confirmDelete()
        #expect(harness.catalog.hosts.count == 1)
    }

    @Test func orphanedSecretsAreSweptOnlyAfterACleanLoad() async throws {
        let harness = await HostsHarness()
        let host = try await harness.addPasswordHost()
        await harness.secrets.write(Data([1]), account: "host.ORPHAN.password")
        await harness.secrets.write(Data([2]), account: "key.private.unrelated")
        await harness.model.start()
        let left = await harness.secrets.accounts(withPrefix: "")
        #expect(left.sorted() == ["key.private.unrelated", HostSecrets.passwordAccount(for: host.id)].sorted())
    }

    @Test func damagedCatalogFilesProtectSecretsFromTheSweep() async throws {
        let harness = await HostsHarness()
        try FileManager.default.createDirectory(at: harness.directory, withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: harness.directory.appendingPathComponent("hosts.json"))
        await harness.catalog.load()
        await harness.secrets.write(Data([1]), account: "host.LOST.password")
        await harness.model.start()
        #expect(await harness.secrets.read(account: "host.LOST.password") != nil)
        // Also on the next launch, when the catalog itself is clean but the damaged copy remains.
        harness.catalog.dismissRecovery()
        await harness.catalog.load()
        #expect(harness.catalog.recovery == nil)
        await harness.model.start()
        #expect(await harness.secrets.read(account: "host.LOST.password") != nil)
    }

    @Test func aDeletedKeyIsVisibleOnTheHost() async throws {
        let harness = await HostsHarness()
        let key = try await harness.vault.generateEd25519(name: "k")
        await harness.model.refreshKeys()
        harness.model.beginAdd()
        let form = try #require(harness.model.form)
        harness.fill(form)
        form.draft.keyID = key.id
        await form.save()
        let host = try #require(harness.catalog.hosts.first)
        #expect(!harness.model.isKeyMissing(host))
        #expect(harness.model.keyName(for: host) == "k")
        try await harness.vault.delete(id: key.id)
        await harness.model.refreshKeys()
        #expect(harness.model.isKeyMissing(host))
    }

    @Test func formGeneratesAKeyAndKeepsItsContent() async throws {
        let harness = await HostsHarness()
        harness.model.beginAdd()
        let form = try #require(harness.model.form)
        harness.fill(form, name: "gpu")
        await form.generateKey()
        let keys = try await harness.vault.keys()
        #expect(keys.map(\.name) == ["gpu"])
        #expect(form.draft.keyID == keys.first?.id)
        #expect(form.draft.name == "gpu")
        #expect(form.selectedPublicKey == keys.first?.publicKeyLine)
    }
}

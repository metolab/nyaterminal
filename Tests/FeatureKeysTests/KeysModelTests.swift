import Domain
import FeatureKeys
import Foundation
import HostCatalog
import HostLink
import Navigation
import Testing
import Vault

actor FakeInstaller: PublicKeyInstalling {
    private var results: [Result<KeyInstallOutcome, HostLinkError>]
    private(set) var credentials: [String] = []
    private(set) var passwords: [String] = []

    init(_ results: [Result<KeyInstallOutcome, HostLinkError>]) {
        self.results = results
    }

    func install(
        publicKeyLine: String, on host: Domain.Host, using credential: KeyInstallCredential
    ) async throws -> KeyInstallOutcome {
        credentials.append(credential.description)
        if case .oneTimePassword(let password) = credential { passwords.append(password) }
        return try results.removeFirst().get()
    }
}

@MainActor
struct KeysHarness {
    private let temporary = TemporaryDirectory("nya-keys")
    var directory: URL { temporary.url }
    let store = InMemorySecretStore()
    let catalog: HostCatalog
    let selection = SelectionStore()
    let knownHosts: KnownHostsStore
    let installer: FakeInstaller
    let model: KeysModel

    init(results: [Result<KeyInstallOutcome, HostLinkError>] = []) async {
        catalog = HostCatalog(directory: temporary.url)
        await catalog.load()
        knownHosts = KnownHostsStore(store: store)
        installer = FakeInstaller(results)
        model = KeysModel(dependencies: KeysDependencies(
            vault: KeyVault(store: store), catalog: catalog, selection: selection,
            knownHosts: knownHosts, installer: installer
        ))
    }

    func generate(_ name: String = "laptop") async throws -> KeyMetadata {
        model.beginGenerate()
        let form = try #require(model.generateForm)
        form.name = name
        await form.generate()
        return try #require(model.keys.first { $0.name == name })
    }
}

/// A real OpenSSH key made by this process. It protects nothing.
private func unencryptedKeyText() throws -> String {
    let key = try OpenSSHPrivateKey.generateEd25519(comment: "t")
    return String(decoding: key.unencryptedPEM, as: UTF8.self)
}

@Suite(.timeLimit(.minutes(1))) @MainActor struct KeysModelTests {
    @Test func generatingSelectsTheKeyAndClosesTheSheet() async throws {
        let harness = await KeysHarness()
        let key = try await harness.generate()
        #expect(key.type == .ed25519)
        #expect(key.publicKeyLine.hasPrefix("ssh-ed25519 "))
        #expect(harness.selection.selectedKey == key.id)
        #expect(harness.model.generateForm == nil)
        #expect(harness.model.selectedKey == key)
    }

    @Test func namesMustBePresentAndUnique() async throws {
        let harness = await KeysHarness()
        _ = try await harness.generate("Laptop")
        harness.model.beginGenerate()
        let form = try #require(harness.model.generateForm)
        await form.generate()
        #expect(form.issue == .required)
        form.name = "laptop"
        await form.generate()
        #expect(form.issue == .duplicate)
        form.name = String(repeating: "x", count: 65)
        #expect(form.issue == .tooLong)
        #expect(harness.model.keys.count == 1)
    }

    @Test func renaming() async throws {
        let harness = await KeysHarness()
        let key = try await harness.generate("a")
        _ = try await harness.generate("b")
        harness.model.beginRename(key)
        let form = try #require(harness.model.renameForm)
        form.name = "b"
        await form.save()
        #expect(form.issue == .duplicate)
        form.name = "c"
        await form.save()
        #expect(harness.model.renameForm == nil)
        #expect(harness.model.keys.map(\.name).sorted() == ["b", "c"])
    }

    @Test func keyChangesReachTheRestOfTheApp() async throws {
        let harness = await KeysHarness()
        let counter = Counter()
        harness.model.onKeysChanged = { counter.value += 1 }
        let key = try await harness.generate()
        harness.model.requestDelete(key)
        await harness.model.confirmDelete()
        #expect(counter.value == 2)
    }

    @Test func deleteListsHostsAndLeavesThemInPlace() async throws {
        let harness = await KeysHarness()
        let key = try await harness.generate()
        let user = Domain.Host(name: "uses", address: "a", user: "u", auth: .privateKey(keyID: key.id))
        let other = Domain.Host(name: "other", address: "b", user: "u", auth: .privateKey(keyID: UUID()))
        try await harness.catalog.upsert(user)
        try await harness.catalog.upsert(other)
        #expect(harness.model.hostsUsing(key).map(\.id) == [user.id])

        harness.model.requestDelete(key)
        #expect(harness.model.keys.count == 1)
        await harness.model.confirmDelete()
        #expect(harness.model.keys.isEmpty)
        #expect(harness.selection.route == nil)
        #expect(await harness.store.accounts(withPrefix: "key.").isEmpty)
        #expect(harness.catalog.hosts.count == 2)
    }

    @Test func importingPastedText() async throws {
        let harness = await KeysHarness()
        harness.model.beginImport()
        let form = try #require(harness.model.importForm)
        form.name = "pasted"
        form.keyText = "\n  " + (try unencryptedKeyText()) + "\n\n"
        await form.importKey()
        #expect(form.problem == nil)
        #expect(harness.model.importForm == nil)
        #expect(harness.model.keys.map(\.name) == ["pasted"])
        #expect(form.keyText.isEmpty)
    }

    @Test func importProblemsAreTyped() async throws {
        let harness = await KeysHarness()
        harness.model.beginImport()
        let form = try #require(harness.model.importForm)
        await form.importKey()
        #expect(form.nameIssue == .required)
        form.name = "x"
        await form.importKey()
        #expect(form.problem == .emptyKey)
        form.keyText = "junk"
        await form.importKey()
        guard case .rejected = form.problem else {
            Issue.record("expected a rejection, got \(String(describing: form.problem))")
            return
        }
        #expect(harness.model.keys.isEmpty)
    }

    @Test func importFromAFileFillsTheForm() async throws {
        let harness = await KeysHarness()
        harness.model.beginImport()
        let form = try #require(harness.model.importForm)
        let file = harness.directory.appendingPathComponent("id_work")
        try FileManager.default.createDirectory(at: harness.directory, withIntermediateDirectories: true)
        try Data((try unencryptedKeyText()).utf8).write(to: file)
        form.load(from: file)
        #expect(form.name == "id_work")
        await form.importKey()
        #expect(harness.model.keys.map(\.name) == ["id_work"])

        harness.model.beginImport()
        let second = try #require(harness.model.importForm)
        let big = harness.directory.appendingPathComponent("big")
        try Data(count: KeyImportModel.sizeLimit + 1).write(to: big)
        second.load(from: big)
        #expect(second.problem == .fileTooLarge)
        second.load(from: harness.directory.appendingPathComponent("missing"))
        guard case .fileUnreadable = second.problem else {
            Issue.record("expected an unreadable file")
            return
        }
    }

    private func host(_ harness: KeysHarness) async throws -> Domain.Host {
        let host = Domain.Host(name: "box", address: "box.example", port: 2200, user: "u", auth: .password(secretID: "s"))
        try await harness.catalog.upsert(host)
        return host
    }

    @Test func installWithAOneTimePasswordForgetsIt() async throws {
        let harness = await KeysHarness(results: [.success(.added)])
        let key = try await harness.generate()
        _ = try await host(harness)
        harness.model.beginInstall(key)
        let form = try #require(harness.model.installForm)
        form.credentialKind = .oneTimePassword
        form.oneTimePassword = "once"
        await form.install()
        #expect(form.status == .succeeded(.added))
        #expect(form.oneTimePassword.isEmpty)
        #expect(await harness.installer.passwords == ["once"])
        #expect(await harness.store.accounts(withPrefix: "").allSatisfy { $0.hasPrefix("key.") })
    }

    @Test func aFailedLoginAlsoForgetsThePassword() async throws {
        let harness = await KeysHarness(results: [.failure(.authenticationFailed("no"))])
        let key = try await harness.generate()
        _ = try await host(harness)
        harness.model.beginInstall(key)
        let form = try #require(harness.model.installForm)
        form.credentialKind = .oneTimePassword
        form.oneTimePassword = "once"
        await form.install()
        #expect(form.status == .failed(.authenticationFailed("no")))
        #expect(form.oneTimePassword.isEmpty)
    }

    @Test func missingInputIsReportedInsteadOfTried() async throws {
        let harness = await KeysHarness()
        let key = try await harness.generate()
        _ = try await host(harness)
        harness.model.beginInstall(key)
        let form = try #require(harness.model.installForm)
        form.credentialKind = .otherKey
        await form.install()
        #expect(form.missingInput)
        form.credentialKind = .oneTimePassword
        await form.install()
        #expect(form.missingInput)
        #expect(await harness.installer.credentials.isEmpty)
    }

    @Test func otherKeysExcludeTheOneBeingInstalled() async throws {
        let harness = await KeysHarness()
        let key = try await harness.generate("a")
        let other = try await harness.generate("b")
        harness.model.beginInstall(key)
        let form = try #require(harness.model.installForm)
        #expect(form.otherKeys == [other])
    }

    @Test func anUnknownHostKeyAsksAndKeepsThePasswordForTheRetry() async throws {
        let presented = HostKeyDescription(algorithm: "ssh-ed25519", fingerprint: "SHA256:k")
        let harness = await KeysHarness(results: [.failure(.hostKeyUnknown(presented)), .success(.alreadyPresent)])
        let key = try await harness.generate()
        _ = try await host(harness)
        harness.model.beginInstall(key)
        let form = try #require(harness.model.installForm)
        form.credentialKind = .oneTimePassword
        form.oneTimePassword = "once"
        await form.install()
        let decision = try #require(form.decision)
        #expect(decision.target == "box.example:2200")
        #expect(form.oneTimePassword == "once")
        await form.acceptDecision()
        #expect(form.status == .succeeded(.alreadyPresent))
        #expect(form.oneTimePassword.isEmpty)
        #expect(await harness.installer.passwords == ["once", "once"])
        #expect(try await harness.knownHosts.record(host: "box.example", port: 2200)?.fingerprint == "SHA256:k")
    }

    @Test func rejectingAHostKeyForgetsThePassword() async throws {
        let presented = HostKeyDescription(algorithm: "ssh-ed25519", fingerprint: "SHA256:k")
        let harness = await KeysHarness(results: [.failure(.hostKeyChanged(expected: "SHA256:o", presented: presented))])
        let key = try await harness.generate()
        _ = try await host(harness)
        harness.model.beginInstall(key)
        let form = try #require(harness.model.installForm)
        form.credentialKind = .oneTimePassword
        form.oneTimePassword = "once"
        await form.install()
        #expect(form.decision?.expectedFingerprint == "SHA256:o")
        form.rejectDecision()
        #expect(form.oneTimePassword.isEmpty)
        #expect(try await harness.knownHosts.all().isEmpty)
    }

    @Test func credentialsNeverPrintTheirPassword() {
        #expect(!KeyInstallCredential.oneTimePassword("hunter2").description.contains("hunter2"))
    }
}

@MainActor private final class Counter {
    var value = 0
}

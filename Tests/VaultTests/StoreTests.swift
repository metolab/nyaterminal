import Foundation
import Testing
import Vault

@Suite(.timeLimit(.minutes(3))) struct InMemorySecretStoreTests {
    @Test func readWriteDeleteList() async throws {
        let store = InMemorySecretStore()
        #expect(await store.read(account: "a") == nil)
        await store.write(Data([1]), account: "a.1")
        await store.write(Data([2]), account: "a.2")
        await store.write(Data([3]), account: "b.1")
        await store.write(Data([9]), account: "a.2")
        #expect(await store.read(account: "a.2") == Data([9]))
        #expect(await store.accounts(withPrefix: "a.") == ["a.1", "a.2"])
        await store.delete(account: "a.1")
        await store.delete(account: "missing")
        #expect(await store.accounts(withPrefix: "a.") == ["a.2"])
    }
}

/// The same contract for any store.
private func exerciseStore(_ store: any SecretStore) async throws {
    let prefix = "test.\(UUID().uuidString)."
    let account = prefix + "one"
    #expect(try await store.read(account: account) == nil)
    try await store.write(Data("first".utf8), account: account)
    try await store.write(Data("second".utf8), account: account)
    try await store.write(Data("other".utf8), account: prefix + "two")
    #expect(try await store.read(account: account) == Data("second".utf8))
    #expect(try await store.accounts(withPrefix: prefix) == [account, prefix + "two"])
    try await store.delete(account: account)
    try await store.delete(account: prefix + "two")
    try await store.delete(account: account)
    #expect(try await store.read(account: account) == nil)
    #expect(try await store.accounts(withPrefix: prefix).isEmpty)
}

@Suite(.timeLimit(.minutes(3))) struct KeychainTests {
    @Test func inMemoryMeetsTheContract() async throws {
        try await exerciseStore(InMemorySecretStore())
    }

    /// An unsigned test binary has no keychain access group, and macOS answers with this typed error
    /// instead of pretending. In a signed build, it meets the same contract as any other store.
    @Test func dataProtectionKeychainWorksOrSaysWhyNot() async throws {
        let store = KeychainSecretStore(service: "moe.lyn.nyaterminal.tests.\(UUID().uuidString)")
        do {
            try await exerciseStore(store)
        } catch SecretStoreError.missingEntitlement {
            return
        }
    }
}

@Suite(.enabled(if: Keygen.isAvailable), .timeLimit(.minutes(3)))
struct KeyVaultTests {
    private func vault() -> KeyVault { KeyVault(store: InMemorySecretStore()) }

    @Test func generateListReadDelete() async throws {
        let vault = vault()
        let key = try await vault.generateEd25519(name: "laptop", comment: "me@laptop")
        #expect(key.name == "laptop")
        #expect(key.type == .ed25519)
        #expect(key.publicKeyLine.hasSuffix(" me@laptop"))
        #expect(key.fingerprint.hasPrefix("SHA256:"))
        #expect(try await vault.keys() == [key])
        #expect(try await vault.metadata(id: key.id) == key)

        let pem = try await vault.privateKeyPEM(id: key.id)
        #expect(try OpenSSHPrivateKey.parse(pem).fingerprint == key.fingerprint)

        try await vault.delete(id: key.id)
        #expect(try await vault.keys().isEmpty)
        await #expect(throws: KeyVaultError.keyNotFound(key.id)) { try await vault.privateKeyPEM(id: key.id) }
    }

    @Test func importStoresDecryptedAndNeverAsksAgain() async throws {
        let keygen = try Keygen()
        defer { keygen.cleanUp() }
        let path = try keygen.generate(type: "ed25519", passphrase: "open sesame", extra: ["-a", "2"])
        let vault = vault()
        let key = try await vault.importKey(name: "imported", pem: try Data(contentsOf: path), passphrase: "open sesame")
        #expect(key.fingerprint == (try keygen.fingerprint(of: path)))
        let stored = try await vault.privateKeyPEM(id: key.id)
        #expect(try OpenSSHPrivateKey.parse(stored).fingerprint == key.fingerprint)
    }

    @Test func importFailuresKeepNothing() async throws {
        let keygen = try Keygen()
        defer { keygen.cleanUp() }
        let path = try keygen.generate(type: "ed25519", passphrase: "right", extra: ["-a", "2"])
        let vault = vault()
        await #expect(throws: KeyImportError.wrongPassphrase) {
            try await vault.importKey(name: "x", pem: try Data(contentsOf: path), passphrase: "wrong")
        }
        await #expect(throws: KeyImportError.self) {
            try await vault.importKey(name: "x", pem: Data("junk".utf8))
        }
        #expect(try await vault.keys().isEmpty)
    }

    @Test func rename() async throws {
        let vault = vault()
        let key = try await vault.generateEd25519(name: "a")
        try await vault.rename(id: key.id, to: "b")
        #expect(try await vault.metadata(id: key.id).name == "b")
    }
}

@Suite(.timeLimit(.minutes(3))) struct KnownHostsTests {
    private let store = KnownHostsStore(store: InMemorySecretStore())

    @Test func unknownThenTrustedThenChanged() async throws {
        #expect(try await store.evaluate(host: "h", port: 22, fingerprint: "SHA256:a") == .unknown)
        let record = KnownHost(host: "h", port: 22, algorithm: "ssh-ed25519", fingerprint: "SHA256:a")
        try await store.trust(record)
        #expect(try await store.evaluate(host: "h", port: 22, fingerprint: "SHA256:a") == .trusted)
        #expect(try await store.evaluate(host: "h", port: 22, fingerprint: "SHA256:b") == .changed(expected: record))
    }

    @Test func portsAreSeparateAndHostCaseIsNot() async throws {
        try await store.trust(KnownHost(host: "Host.Example", port: 22, algorithm: "x", fingerprint: "SHA256:a"))
        #expect(try await store.evaluate(host: "host.example", port: 22, fingerprint: "SHA256:a") == .trusted)
        #expect(try await store.evaluate(host: "host.example", port: 2222, fingerprint: "SHA256:a") == .unknown)
    }

    @Test func forgetAndList() async throws {
        try await store.trust(KnownHost(host: "a", port: 1, algorithm: "x", fingerprint: "SHA256:a"))
        try await store.trust(KnownHost(host: "b", port: 2, algorithm: "x", fingerprint: "SHA256:b"))
        #expect(try await store.all().count == 2)
        try await store.forget(host: "a", port: 1)
        #expect(try await store.record(host: "a", port: 1) == nil)
        #expect(try await store.all().map(\.host) == ["b"])
    }

    @Test func replacingAKeyIsWhatTheUserDoesAfterAReinstall() async throws {
        try await store.trust(KnownHost(host: "a", port: 1, algorithm: "x", fingerprint: "SHA256:old"))
        try await store.trust(KnownHost(host: "a", port: 1, algorithm: "x", fingerprint: "SHA256:new"))
        #expect(try await store.evaluate(host: "a", port: 1, fingerprint: "SHA256:new") == .trusted)
    }
}

#if DEBUG
@Suite(.timeLimit(.minutes(1))) struct DevelopmentFileSecretStoreTests {
    private let temporary = TemporaryDirectory("nya-devsecrets")
    private var directory: URL { temporary.url }
    private var file: URL { directory.appendingPathComponent("development-secrets.json") }

    @Test func meetsTheContract() async throws {
        try await exerciseStore(DevelopmentFileSecretStore(directory: directory))
    }

    @Test func survivesARelaunchInAPrivateFile() async throws {
        try await DevelopmentFileSecretStore(directory: directory).write(Data("s".utf8), account: "a")
        #expect(try await DevelopmentFileSecretStore(directory: directory).read(account: "a") == Data("s".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let parent = try FileManager.default.attributesOfItem(atPath: directory.path)
        #expect((parent[.posixPermissions] as? NSNumber)?.intValue == 0o700)
    }

    @Test func aDamagedFileIsAnErrorAndIsNotOverwritten() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: file)
        let store = DevelopmentFileSecretStore(directory: directory)
        await #expect(throws: DevelopmentFileSecretStore.StoreError.unreadableFile(file.path)) {
            try await store.write(Data([1]), account: "a")
        }
        #expect(try String(contentsOf: file, encoding: .utf8) == "garbage")
    }
}
#endif

@Suite(.timeLimit(.minutes(1))) struct OverlaySecretStoreTests {
    @Test func overlayWinsAndNothingReachesTheBase() async throws {
        let base = InMemorySecretStore()
        await base.write(Data([1]), account: "shared")
        await base.write(Data([2]), account: "base")
        let store = OverlaySecretStore(overlay: ["shared": Data([9]), "typed": Data([8])], base: base)
        #expect(try await store.read(account: "shared") == Data([9]))
        #expect(try await store.read(account: "base") == Data([2]))
        #expect(try await store.accounts(withPrefix: "") == ["base", "shared", "typed"])
        await #expect(throws: SecretStoreError.self) { try await store.write(Data([3]), account: "x") }
        await #expect(throws: SecretStoreError.self) { try await store.delete(account: "base") }
        #expect(await base.read(account: "shared") == Data([1]))
        #expect(await base.read(account: "typed") == nil)
    }
}

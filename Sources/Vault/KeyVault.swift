import Foundation

/// What is shown about a key. None of it is secret.
public struct KeyMetadata: Hashable, Sendable, Codable, Identifiable {
    public let id: UUID
    public var name: String
    public let type: SSHKeyType
    /// `SHA256:` followed by unpadded base64.
    public let fingerprint: String
    /// One `authorized_keys` line.
    public let publicKeyLine: String
    public let createdAt: Date

    public init(
        id: UUID, name: String, type: SSHKeyType, fingerprint: String, publicKeyLine: String, createdAt: Date
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.fingerprint = fingerprint
        self.publicKeyLine = publicKeyLine
        self.createdAt = createdAt
    }
}

public enum KeyVaultError: Error, Hashable, Sendable {
    case keyNotFound(UUID)
}

/// Private keys and their metadata, in a secrets store. Keys are stored decrypted: the store is what
/// protects them, and an imported key's passphrase is needed only once.
public struct KeyVault: Sendable {
    private static let privatePrefix = "key.private."
    private static let metadataPrefix = "key.metadata."
    private let store: any SecretStore

    public init(store: any SecretStore) {
        self.store = store
    }

    public func generateEd25519(name: String, comment: String? = nil) async throws -> KeyMetadata {
        let key = try OpenSSHPrivateKey.generateEd25519(comment: comment ?? name)
        return try await save(key, name: name)
    }

    /// Imports an OpenSSH private key.
    /// - Throws: `KeyImportError`, with distinct cases for a wrong passphrase and a bad key.
    public func importKey(name: String, pem: Data, passphrase: String? = nil) async throws -> KeyMetadata {
        let key = try await withCheckedThrowingContinuation { continuation in
            // Decrypting runs bcrypt on purpose, which would hold up a cooperative thread for too long.
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try OpenSSHPrivateKey.parse(pem, passphrase: passphrase) })
            }
        }
        return try await save(key, name: name)
    }

    private func save(_ key: OpenSSHPrivateKey, name: String) async throws -> KeyMetadata {
        let metadata = KeyMetadata(
            id: UUID(), name: name, type: key.type, fingerprint: key.fingerprint,
            publicKeyLine: key.publicKeyLine, createdAt: Date()
        )
        try await store.write(key.unencryptedPEM, account: Self.privatePrefix + metadata.id.uuidString)
        do {
            let encoded = try JSONEncoder().encode(metadata)
            try await store.write(encoded, account: Self.metadataPrefix + metadata.id.uuidString)
        } catch {
            try? await store.delete(account: Self.privatePrefix + metadata.id.uuidString)
            throw error
        }
        return metadata
    }

    public func keys() async throws -> [KeyMetadata] {
        var found: [KeyMetadata] = []
        for account in try await store.accounts(withPrefix: Self.metadataPrefix) {
            if let data = try await store.read(account: account) {
                found.append(try JSONDecoder().decode(KeyMetadata.self, from: data))
            }
        }
        return found.sorted { $0.createdAt < $1.createdAt }
    }

    public func metadata(id: UUID) async throws -> KeyMetadata {
        guard let data = try await store.read(account: Self.metadataPrefix + id.uuidString) else {
            throw KeyVaultError.keyNotFound(id)
        }
        return try JSONDecoder().decode(KeyMetadata.self, from: data)
    }

    public func rename(id: UUID, to name: String) async throws {
        var metadata = try await metadata(id: id)
        metadata.name = name
        try await store.write(try JSONEncoder().encode(metadata), account: Self.metadataPrefix + id.uuidString)
    }

    /// The decrypted key in OpenSSH format, for handing to a transport. Never write this to disk.
    public func privateKeyPEM(id: UUID) async throws -> Data {
        guard let pem = try await store.read(account: Self.privatePrefix + id.uuidString) else {
            throw KeyVaultError.keyNotFound(id)
        }
        return pem
    }

    /// A key exactly as another device has it, same id and all, from iCloud. Replaces a key with that id.
    public func restore(_ metadata: KeyMetadata, pem: Data) async throws {
        try await store.write(pem, account: Self.privatePrefix + metadata.id.uuidString)
        try await store.write(try JSONEncoder().encode(metadata), account: Self.metadataPrefix + metadata.id.uuidString)
    }

    /// Which key an account of this vault belongs to, for following changes to the store underneath.
    public static func keyID(ofAccount account: String) -> UUID? {
        for prefix in [privatePrefix, metadataPrefix] where account.hasPrefix(prefix) {
            return UUID(uuidString: String(account.dropFirst(prefix.count)))
        }
        return nil
    }

    public func delete(id: UUID) async throws {
        try await store.delete(account: Self.privatePrefix + id.uuidString)
        try await store.delete(account: Self.metadataPrefix + id.uuidString)
    }
}

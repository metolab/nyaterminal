import Foundation

public enum SecretStoreError: Error, Hashable, Sendable {
    /// The app's signature carries no keychain access group, so the data protection keychain refuses it.
    case missingEntitlement
    /// The device is locked, or the store would need to ask the user.
    case locked
    case failure(status: Int32)
}

/// Bytes kept safe under an account name. All of them stay on this device.
public protocol SecretStore: Sendable {
    func read(account: String) async throws -> Data?
    /// Replaces whatever the account held.
    func write(_ secret: Data, account: String) async throws
    /// Deleting an account that does not exist is not an error.
    func delete(account: String) async throws
    func accounts(withPrefix prefix: String) async throws -> [String]
}

/// For tests and previews. Nothing is persisted.
public actor InMemorySecretStore: SecretStore {
    private var secrets: [String: Data] = [:]

    public init() {}

    public func read(account: String) -> Data? {
        secrets[account]
    }

    public func write(_ secret: Data, account: String) {
        secrets[account] = secret
    }

    public func delete(account: String) {
        secrets[account] = nil
    }

    public func accounts(withPrefix prefix: String) -> [String] {
        secrets.keys.filter { $0.hasPrefix(prefix) }.sorted()
    }
}

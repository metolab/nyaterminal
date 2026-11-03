import Foundation
import Security

/// Generic password items that stay on this device: never synced, never in a backup that moves to
/// another device, and readable only while the device is unlocked.
public struct KeychainSecretStore: SecretStore {
    public enum Backend: Hashable, Sendable {
        /// The modern keychain. On macOS it needs a signed app with a keychain access group.
        case dataProtection
        #if os(macOS)
        /// The per-user file keychain, for unsigned builds on a Mac. It has no this-device-only
        /// attribute, though items are still never synced.
        case fileBased
        #endif
    }

    private let service: String
    private let backend: Backend

    public init(service: String, backend: Backend = .dataProtection) {
        self.service = service
        self.backend = backend
    }

    public func read(account: String) async throws -> Data? {
        var query = baseQuery()
        query[kSecAttrAccount as String] = account
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try Self.check(status)
        return result as? Data
    }

    public func write(_ secret: Data, account: String) async throws {
        var query = baseQuery()
        query[kSecAttrAccount as String] = account
        let update: [String: Any] = [kSecValueData as String: secret]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw Self.mapped(status) }
        query[kSecValueData as String] = secret
        addProtection(to: &query)
        try Self.check(SecItemAdd(query as CFDictionary, nil))
    }

    public func delete(account: String) async throws {
        var query = baseQuery()
        query[kSecAttrAccount as String] = account
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecItemNotFound { return }
        try Self.check(status)
    }

    public func accounts(withPrefix prefix: String) async throws -> [String] {
        var query = baseQuery()
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        try Self.check(status)
        let items = result as? [[String: Any]] ?? []
        return items.compactMap { $0[kSecAttrAccount as String] as? String }
            .filter { $0.hasPrefix(prefix) }
            .sorted()
    }

    private func baseQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false
        ]
        if backend == .dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
        return query
    }

    private func addProtection(to query: inout [String: Any]) {
        guard backend == .dataProtection else { return }
        query[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    }

    private static func check(_ status: OSStatus) throws {
        if status != errSecSuccess { throw mapped(status) }
    }

    private static func mapped(_ status: OSStatus) -> SecretStoreError {
        switch status {
        case errSecMissingEntitlement: .missingEntitlement
        case errSecInteractionNotAllowed, errSecAuthFailed: .locked
        default: .failure(status: status)
        }
    }
}

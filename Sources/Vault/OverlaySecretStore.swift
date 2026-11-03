import Foundation

/// Reads `overlay` first and `base` second, so a connection can use a secret that is never stored: a
/// one-time password, or a form's content before it is saved. It refuses all changes, so nothing
/// that passes through it can reach the base store.
public struct OverlaySecretStore: SecretStore {
    private let overlay: [String: Data]
    private let base: any SecretStore

    public init(overlay: [String: Data], base: any SecretStore) {
        self.overlay = overlay
        self.base = base
    }

    public func read(account: String) async throws -> Data? {
        if let secret = overlay[account] { return secret }
        return try await base.read(account: account)
    }

    public func write(_ secret: Data, account: String) async throws {
        throw SecretStoreError.failure(status: errSecReadOnlyStatus)
    }

    public func delete(account: String) async throws {
        throw SecretStoreError.failure(status: errSecReadOnlyStatus)
    }

    public func accounts(withPrefix prefix: String) async throws -> [String] {
        let merged = Set(overlay.keys.filter { $0.hasPrefix(prefix) })
            .union(try await base.accounts(withPrefix: prefix))
        return merged.sorted()
    }

    /// `errSecReadOnly`.
    private let errSecReadOnlyStatus: Int32 = -25292
}

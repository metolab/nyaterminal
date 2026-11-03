import Foundation
import Vault

/// Which secrets store a build uses. The choice is made at compile time, so that it cannot change at
/// runtime and a Release build has no way to reach the development store.
///
/// - Debug: `DevelopmentFileSecretStore`, an UNENCRYPTED file with 0600 permissions, which never
///   causes a system prompt. For development only.
/// - Release: `KeychainSecretStore`, the data protection keychain. On a build without a keychain
///   entitlement it fails with a typed error and the app says so. It does not fall back.
///
/// See `docs/DEFERRED.md` for what is still to verify on the Keychain path.
public struct SecretsBackend: Sendable {
    public enum Kind: Hashable, Sendable {
        /// Plaintext file, Debug builds only. The UI shows a visible label while this is in use.
        case developmentFile
        case keychain
    }

    public let kind: Kind
    public let store: any SecretStore

    static let keychainService = "dev.nyaterminal.secrets"

    static func make(directory: URL) -> SecretsBackend {
        #if DEBUG
        SecretsBackend(kind: .developmentFile, store: DevelopmentFileSecretStore(directory: directory))
        #else
        SecretsBackend(kind: .keychain, store: KeychainSecretStore(service: keychainService))
        #endif
    }
}

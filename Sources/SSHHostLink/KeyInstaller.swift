import Domain
import Foundation
import HostLink
import Vault

/// Adds a public key to a host's `authorized_keys`, on a connection used only for that.
public struct KeyInstaller: Sendable {
    /// How to log in for the installation.
    public enum Credential: Sendable, CustomStringConvertible {
        /// What the host is configured with.
        case hostSettings
        /// Another key in the vault.
        case key(UUID)
        /// Held in memory for this attempt only, and never stored.
        case oneTimePassword(String)

        public var description: String {
            switch self {
            case .hostSettings: "hostSettings"
            case .key(let id): "key(\(id))"
            case .oneTimePassword: "oneTimePassword(<redacted>)"
            }
        }
    }

    private let keys: KeyVault
    private let secrets: any SecretStore
    private let knownHosts: KnownHostsStore

    public init(keys: KeyVault, secrets: any SecretStore, knownHosts: KnownHostsStore) {
        self.keys = keys
        self.secrets = secrets
        self.knownHosts = knownHosts
    }

    /// - Throws: `HostLinkError`. An unknown or changed host key is refused, for the user to decide on.
    public func install(
        publicKeyLine: String, on host: Domain.Host, using credential: Credential
    ) async throws -> AuthorizedKeysResult {
        var target = host
        var overlay: [String: Data] = [:]
        switch credential {
        case .hostSettings:
            break
        case .key(let id):
            target.auth = .privateKey(keyID: id)
        case .oneTimePassword(let password):
            let account = "onetime.\(UUID().uuidString)"
            overlay[account] = Data(password.utf8)
            target.auth = .password(secretID: account)
        }
        var options = SSHHostLinkOptions()
        options.hostKeyPolicy = .requireKnown
        let link = SSHHostLink(
            host: target, keys: keys, secrets: OverlaySecretStore(overlay: overlay, base: secrets),
            knownHosts: knownHosts, options: options
        )
        do {
            let result = try await withDeadline(.seconds(60), label: "installing the key") {
                try await link.installPublicKey(publicKeyLine)
            }
            await link.close()
            return result
        } catch {
            await link.close()
            throw HostLinkError.from(error)
        }
    }
}

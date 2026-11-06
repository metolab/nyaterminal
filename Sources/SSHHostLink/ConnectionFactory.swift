import Domain
import Foundation
import HostLink
import SSHKit
import Vault

/// What to do with a host key seen for the first time.
public enum HostKeyPolicy: Sendable {
    /// Remember it; a later change is refused. For tests against throwaway servers.
    case trustOnFirstUse
    /// Refuse it with `.hostKeyUnknown`, so the user can look at the fingerprint first. This is the product's behavior.
    case requireKnown
}

/// Checks presented keys against `KnownHostsStore`.
struct KnownHostVerifier: SSHHostKeyVerifier {
    let store: KnownHostsStore
    let policy: HostKeyPolicy

    func verify(_ key: SSHHostKey) async throws {
        switch try await store.evaluate(host: key.host, port: key.port, fingerprint: key.fingerprint) {
        case .trusted:
            return
        case .changed(let expected):
            throw SSHError.hostKeyChanged(expectedFingerprint: expected.fingerprint, presented: key)
        case .unknown:
            guard case .trustOnFirstUse = policy else { throw SSHError.hostKeyUnknown(key) }
            try await store.trust(KnownHost(
                host: key.host, port: key.port, algorithm: key.algorithm, fingerprint: key.fingerprint
            ))
        }
    }
}

/// Builds connections for one host, reading its secrets fresh each time.
struct ConnectionFactory: Sendable {
    let host: Domain.Host
    let keys: KeyVault
    let secrets: any SecretStore
    let knownHosts: KnownHostsStore
    let policy: HostKeyPolicy
    let tuning: (@Sendable (inout SSHConfiguration) -> Void)?

    /// - Parameter compressed: zlib on the connection, which is where terminals and the API go. herdr's endpoint sends cell
    ///   grids that are 4 to 22 times their compressed size (docs/BACKENDS.md). Files go on a connection without it: most of
    ///   what is moved is compressed already, and the CPU is better spent on the transfer.
    func connect(compressed: Bool = true) async throws -> SSHConnection {
        var configuration = SSHConfiguration(
            host: host.address,
            port: host.port,
            user: host.user,
            authentication: try await authentication(),
            hostKeyVerifier: KnownHostVerifier(store: knownHosts, policy: policy),
            dialer: try await dialer(),
            keepalive: keepalive(),
            compression: compressed
        )
        tuning?(&configuration)
        return try await SSHConnection.connect(configuration)
    }

    private func keepalive() -> SSHKeepalive {
        guard host.keepalive.intervalSeconds > 0 else { return .off }
        return SSHKeepalive(interval: .seconds(host.keepalive.intervalSeconds), maxMissed: host.keepalive.maxMissed)
    }

    private func authentication() async throws -> SSHAuthentication {
        switch host.auth {
        case .privateKey(let keyID):
            do {
                return .privateKey(pem: try await keys.privateKeyPEM(id: keyID), passphrase: nil)
            } catch KeyVaultError.keyNotFound {
                throw HostLinkError.configuration("the key for this host is no longer in the vault")
            }
        case .password(let secretID):
            return .password(try await secretText(secretID))
        case .localAccount:
            // Nothing makes an SSH link for one of these, see `AppMachineLinkFactory`.
            throw HostLinkError.configuration("this machine is reached without SSH")
        }
    }

    private func dialer() async throws -> any SocketDialer {
        guard let proxy = host.socks5 else { return DirectDialer() }
        var credentials: Socks5Dialer.Credentials?
        if let username = proxy.username, let secretID = proxy.passwordSecretID {
            credentials = .init(username: username, password: try await secretText(secretID))
        }
        return Socks5Dialer(proxyHost: proxy.host, proxyPort: proxy.port, credentials: credentials)
    }

    private func secretText(_ id: String) async throws -> String {
        guard let data = try await secrets.read(account: id) else {
            throw HostLinkError.configuration("a secret for this host is missing")
        }
        guard let text = String(bytes: data, encoding: .utf8) else {
            throw HostLinkError.configuration("a secret for this host is not text")
        }
        return text
    }
}

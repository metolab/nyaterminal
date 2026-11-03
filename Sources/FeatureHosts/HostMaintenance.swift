import Domain
import Foundation
import Vault

/// Keeps the secrets store in step with the host list.
public struct HostMaintenance: Sendable {
    private let secrets: any SecretStore
    private let knownHosts: KnownHostsStore

    public init(secrets: any SecretStore, knownHosts: KnownHostsStore) {
        self.secrets = secrets
        self.knownHosts = knownHosts
    }

    /// Removes what a deleted host left behind. A known-host entry stays if another host still
    /// connects to the same address and port. Throws the first failure, after trying everything.
    public func cleanUp(deleted host: Domain.Host, remaining: [Domain.Host]) async throws {
        var firstError: (any Error)?
        for account in HostSecrets.accounts(of: host) {
            do { try await secrets.delete(account: account) } catch { firstError = firstError ?? error }
        }
        do {
            try await forgetKnownHost(of: host, remaining: remaining)
        } catch {
            firstError = firstError ?? error
        }
        if let firstError { throw firstError }
    }

    /// After an edit: drops secrets no longer referred to, and the known host if the target changed.
    public func cleanUp(
        replaced old: Domain.Host, with new: Domain.Host, remaining: [Domain.Host]
    ) async throws {
        for account in HostSecrets.accounts(of: old).subtracting(HostSecrets.accounts(of: new)) {
            try await secrets.delete(account: account)
        }
        if !Self.sameTarget(old, new) {
            try await forgetKnownHost(of: old, remaining: remaining)
        }
    }

    private func forgetKnownHost(of host: Domain.Host, remaining: [Domain.Host]) async throws {
        guard !remaining.contains(where: { Self.sameTarget($0, host) }) else { return }
        try await knownHosts.forget(host: host.address, port: host.port)
    }

    private static func sameTarget(_ left: Domain.Host, _ right: Domain.Host) -> Bool {
        left.port == right.port && left.address.lowercased() == right.address.lowercased()
    }

    /// Removes host secrets that no host refers to, left by a crash or a failed cleanup. Callers must
    /// not run this while hosts may be missing from `hosts`, as after a catalog recovery.
    public func sweepOrphans(hosts: [Domain.Host]) async throws {
        let wanted = hosts.reduce(into: Set<String>()) { $0.formUnion(HostSecrets.accounts(of: $1)) }
        for account in try await secrets.accounts(withPrefix: HostSecrets.prefix) where !wanted.contains(account) {
            try await secrets.delete(account: account)
        }
    }
}

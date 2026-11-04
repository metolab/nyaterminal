import Foundation

/// A host key that was accepted once, by SHA-256 fingerprint.
public struct KnownHost: Hashable, Sendable, Codable {
    public let host: String
    public let port: UInt16
    public let algorithm: String
    /// `SHA256:` followed by unpadded base64.
    public let fingerprint: String
    public let addedAt: Date

    public init(host: String, port: UInt16, algorithm: String, fingerprint: String, addedAt: Date = Date()) {
        self.host = host
        self.port = port
        self.algorithm = algorithm
        self.fingerprint = fingerprint
        self.addedAt = addedAt
    }
}

public enum HostKeyTrust: Hashable, Sendable {
    case trusted
    case unknown
    /// A different key than the one on record. This is either a reinstalled server or an attack, so
    /// only the user can decide.
    case changed(expected: KnownHost)
}

/// Accepted host keys. One record per host and port: the client always prefers the same algorithm,
/// so a server suddenly presenting another algorithm is treated like a changed key, which also
/// stops a downgrade to a weaker key.
public struct KnownHostsStore: Sendable {
    private static let prefix = "knownhost."
    private let store: any SecretStore

    public init(store: any SecretStore) {
        self.store = store
    }

    public func evaluate(host: String, port: UInt16, fingerprint: String) async throws -> HostKeyTrust {
        guard let record = try await record(host: host, port: port) else { return .unknown }
        return record.fingerprint == fingerprint ? .trusted : .changed(expected: record)
    }

    public func record(host: String, port: UInt16) async throws -> KnownHost? {
        guard let data = try await store.read(account: Self.account(host: host, port: port)) else { return nil }
        return try JSONDecoder().decode(KnownHost.self, from: data)
    }

    /// Stores `key`, replacing any earlier record for the same host and port.
    public func trust(_ key: KnownHost) async throws {
        let data = try JSONEncoder().encode(key)
        try await store.write(data, account: Self.account(host: key.host, port: key.port))
    }

    public func forget(host: String, port: UInt16) async throws {
        try await store.delete(account: Self.account(host: host, port: port))
    }

    public func all() async throws -> [KnownHost] {
        var hosts: [KnownHost] = []
        for account in try await store.accounts(withPrefix: Self.prefix) {
            if let data = try await store.read(account: account) {
                hosts.append(try JSONDecoder().decode(KnownHost.self, from: data))
            }
        }
        return hosts
    }

    /// Whether an account of the store underneath holds a known host, for following changes to it.
    public static func isKnownHostAccount(_ account: String) -> Bool {
        account.hasPrefix(prefix)
    }

    /// The host and port an account holds, the inverse of `account(host:port:)`. An IPv6 address has colons of its own, so
    /// the port is after the last one.
    public static func target(ofAccount account: String) -> (host: String, port: UInt16)? {
        guard account.hasPrefix(prefix), let colon = account.lastIndex(of: ":") else { return nil }
        let host = account[account.index(account.startIndex, offsetBy: prefix.count)..<colon]
        guard let port = UInt16(account[account.index(after: colon)...]) else { return nil }
        return (String(host), port)
    }

    private static func account(host: String, port: UInt16) -> String {
        "\(prefix)\(host.lowercased()):\(port)"
    }
}

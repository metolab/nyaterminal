import Foundation

/// How a host authenticates. This holds references only: the secrets live in `Vault`.
public enum HostAuth: Hashable, Sendable, Codable {
    /// A key in the vault, by its `KeyMetadata.id`.
    case privateKey(keyID: UUID)
    /// A password in the secrets store. Falls back to keyboard-interactive if the server
    /// does not offer plain password authentication.
    case password(secretID: String)
    /// No login at all: the Mac this runs on, as the account running it.
    case localAccount
}

/// A SOCKS5 proxy between this device and the host.
public struct Socks5Settings: Hashable, Sendable, Codable {
    public var host: String
    public var port: UInt16
    public var username: String?
    /// Secrets store reference for the proxy password, used together with `username`.
    public var passwordSecretID: String?

    public init(host: String, port: UInt16 = 1080, username: String? = nil, passwordSecretID: String? = nil) {
        self.host = host
        self.port = port
        self.username = username
        self.passwordSecretID = passwordSecretID
    }
}

/// When to probe a quiet connection, and how many unanswered probes mean it is dead.
/// The peer is declared dead after `intervalSeconds * (maxMissed + 1)` of silence.
public struct KeepaliveSettings: Hashable, Sendable, Codable {
    /// Seconds of silence before the first probe. 0 turns keepalive off.
    public var intervalSeconds: Int
    public var maxMissed: Int

    public static let standard = KeepaliveSettings(intervalSeconds: 15, maxMissed: 2)

    public init(intervalSeconds: Int, maxMissed: Int) {
        self.intervalSeconds = intervalSeconds
        self.maxMissed = maxMissed
    }
}

/// Where a machine's settings live. `enabled` is never part of what is shared: each device decides for itself whether to connect.
public enum HostScope: String, Hashable, Sendable, Codable {
    /// In iCloud, and so on every device of the same account.
    case synced
    /// On this device only. Turning this on removes the machine from iCloud, and from the other devices.
    case deviceOnly
}

/// One machine, as the user configured it: over SSH, or the Mac this runs on when `auth` is `.localAccount`.
///
/// `Foundation` also has a `Host` on macOS. Files that import both write `Domain.Host`.
public struct Host: Hashable, Sendable, Codable, Identifiable {
    public var id: MachineID
    public var name: String
    public var address: String
    public var port: UInt16
    public var user: String
    public var auth: HostAuth
    /// The herdr session on this machine. `nil` is herdr's default session.
    public var herdrSession: String?
    public var socks5: Socks5Settings?
    public var keepalive: KeepaliveSettings
    /// Whether this device connects to it. Never shared: each device has its own.
    public var enabled: Bool
    /// Never shared either. A Local machine is device-only whatever this says, see `syncsToCloud`.
    public var scope: HostScope
    /// A herdr binary a person named, on a local machine. A remote machine's is found by looking.
    public var herdrPath: String?
    /// What this machine's workspaces say on their second line in the sidebar. `nil` follows the default in Settings.
    public var sidebarDetail: WorkspaceDetailLine?
    /// Where it stands in the list, the same on every device that has it. The catalog gives one to a host that has none, and only a
    /// move changes it: see `SortKey`. Shared, with the rest of a synced machine.
    public var position: SortKey?

    /// Whether this is the Mac the app runs on. It has no address, user or proxy: those keep neutral values.
    public var isLocal: Bool { auth == .localAccount }

    /// The secrets store accounts this machine refers to: its password and its proxy's.
    public var secretAccounts: Set<String> {
        var accounts = Set<String>()
        if case .password(let secretID) = auth { accounts.insert(secretID) }
        if let secretID = socks5?.passwordSecretID { accounts.insert(secretID) }
        return accounts
    }

    /// The list's order: by position, then by id, so that two hosts with the same key are in the same order everywhere.
    public func sortsBefore(_ other: Host) -> Bool {
        switch (position, other.position) {
        case let (mine?, theirs?) where mine != theirs: mine < theirs
        case (nil, _?): false
        case (_?, nil): true
        default: id.rawValue.uuidString < other.id.rawValue.uuidString
        }
    }

    /// Whether iCloud holds this machine. A Local machine is this Mac's own, so it never leaves it.
    public var syncsToCloud: Bool { scope == .synced && !isLocal }

    /// The Mac this runs on. `herdrSession` `nil` is the person's own default session, which is the point of the feature, and why
    /// nothing automated may ever run one that way. See `docs/TESTING.md`.
    public static func local(
        id: MachineID = MachineID(), name: String, herdrSession: String? = nil, herdrPath: String? = nil,
        enabled: Bool = true
    ) -> Host {
        var host = Host(
            id: id, name: name, address: "localhost", port: 0, user: "", auth: .localAccount,
            herdrSession: herdrSession, keepalive: KeepaliveSettings(intervalSeconds: 0, maxMissed: 0),
            enabled: enabled, scope: .deviceOnly
        )
        host.herdrPath = herdrPath
        return host
    }

    public init(
        id: MachineID = MachineID(),
        name: String,
        address: String,
        port: UInt16 = 22,
        user: String,
        auth: HostAuth,
        herdrSession: String? = nil,
        socks5: Socks5Settings? = nil,
        keepalive: KeepaliveSettings = .standard,
        enabled: Bool = true,
        scope: HostScope = .synced
    ) {
        self.id = id
        self.name = name
        self.address = address
        self.port = port
        self.user = user
        self.auth = auth
        self.herdrSession = herdrSession
        self.socks5 = socks5
        self.keepalive = keepalive
        self.enabled = enabled
        self.scope = scope
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, address, port, user, auth, herdrSession, socks5, keepalive, enabled, scope, herdrPath
        case sidebarDetail, position
    }

    /// Fields added after a host was saved fall back to their defaults, so old catalogs still load.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(MachineID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        address = try container.decode(String.self, forKey: .address)
        port = try container.decodeIfPresent(UInt16.self, forKey: .port) ?? 22
        user = try container.decode(String.self, forKey: .user)
        auth = try container.decode(HostAuth.self, forKey: .auth)
        herdrSession = try container.decodeIfPresent(String.self, forKey: .herdrSession)
        socks5 = try container.decodeIfPresent(Socks5Settings.self, forKey: .socks5)
        keepalive = try container.decodeIfPresent(KeepaliveSettings.self, forKey: .keepalive) ?? .standard
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        scope = (try? container.decodeIfPresent(HostScope.self, forKey: .scope)) ?? .synced
        herdrPath = try container.decodeIfPresent(String.self, forKey: .herdrPath)
        // A choice a later version added is the default here, rather than a catalog that does not load.
        sidebarDetail = (try? container.decodeIfPresent(WorkspaceDetailLine.self, forKey: .sidebarDetail)) ?? nil
        // One that is not a key is none: the catalog gives the host a new one.
        position = (try? container.decodeIfPresent(SortKey.self, forKey: .position)) ?? nil
    }
}

import Domain
import Foundation

public enum HostAuthKind: String, CaseIterable, Hashable, Sendable {
    case key, password
}

/// The add and edit form's content, exactly as typed. Nothing here is checked until `issues`.
public struct HostDraft: Hashable, Sendable {
    public var name = ""
    public var address = ""
    public var portText = "22"
    public var user = ""
    public var authKind = HostAuthKind.key
    public var keyID: UUID?
    public var password = ""
    /// Editing a host whose password is stored: an empty field keeps it.
    public var hasStoredPassword = false
    public var herdrSession = ""
    public var socksEnabled = false
    public var socksHost = ""
    public var socksPortText = "1080"
    public var socksUser = ""
    public var socksPassword = ""
    public var hasStoredSocksPassword = false
    public var keepaliveEnabled = true
    public var keepaliveIntervalText = String(KeepaliveSettings.standard.intervalSeconds)
    public var keepaliveMissedText = String(KeepaliveSettings.standard.maxMissed)
    /// Whether this device connects. Each device has its own.
    public var enabled = true
    /// Kept out of iCloud. A Local machine always is, so the form does not offer it.
    public var deviceOnly = false
    /// The Mac this runs on. Only the name, session, binary and enabled mean anything then.
    public var isLocal = false
    public var herdrPath = ""

    public init() {}

    /// The form's content for an existing host. Secrets are not read back, only whether they exist.
    public init(host: Domain.Host) {
        name = host.name
        address = host.address
        portText = String(host.port)
        user = host.user
        switch host.auth {
        case .privateKey(let id):
            authKind = .key
            keyID = id
        case .password:
            authKind = .password
            hasStoredPassword = true
        case .localAccount:
            isLocal = true
        }
        herdrPath = host.herdrPath ?? ""
        herdrSession = host.herdrSession ?? ""
        if let proxy = host.socks5 {
            socksEnabled = true
            socksHost = proxy.host
            socksPortText = String(proxy.port)
            socksUser = proxy.username ?? ""
            hasStoredSocksPassword = proxy.passwordSecretID != nil
        }
        keepaliveEnabled = host.keepalive.intervalSeconds > 0
        if host.keepalive.intervalSeconds > 0 {
            keepaliveIntervalText = String(host.keepalive.intervalSeconds)
            keepaliveMissedText = String(host.keepalive.maxMissed)
        }
        enabled = host.enabled
        deviceOnly = host.scope == .deviceOnly
    }

    private func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The host these settings describe. `nil` while `issues` finds anything wrong with them.
    public func makeHost(id: MachineID, context: HostValidationContext) -> Domain.Host? {
        guard issues(in: context, editing: id).isEmpty else { return nil }
        if isLocal {
            return .local(
                id: id, name: trimmed(name), herdrSession: trimmed(herdrSession).isEmpty ? nil : trimmed(herdrSession),
                herdrPath: trimmed(herdrPath).isEmpty ? nil : trimmed(herdrPath), enabled: enabled
            )
        }
        guard let port = UInt16(trimmed(portText)) else { return nil }
        return Domain.Host(
            id: id,
            name: trimmed(name),
            address: HostDraft.bareAddress(trimmed(address)),
            port: port,
            user: trimmed(user),
            auth: authKind == .key
                ? .privateKey(keyID: keyID ?? UUID())
                : .password(secretID: HostSecrets.passwordAccount(for: id)),
            herdrSession: trimmed(herdrSession).isEmpty ? nil : trimmed(herdrSession),
            socks5: makeProxy(id: id),
            keepalive: makeKeepalive(),
            enabled: enabled,
            scope: deviceOnly ? .deviceOnly : .synced
        )
    }

    private func makeProxy(id: MachineID) -> Socks5Settings? {
        guard socksEnabled, let port = UInt16(trimmed(socksPortText)) else { return nil }
        let username = trimmed(socksUser)
        return Socks5Settings(
            host: HostDraft.bareAddress(trimmed(socksHost)),
            port: port,
            username: username.isEmpty ? nil : username,
            passwordSecretID: username.isEmpty ? nil : HostSecrets.proxyPasswordAccount(for: id)
        )
    }

    private func makeKeepalive() -> KeepaliveSettings {
        guard keepaliveEnabled,
              let interval = Int(trimmed(keepaliveIntervalText)), let missed = Int(trimmed(keepaliveMissedText)) else {
            return KeepaliveSettings(intervalSeconds: 0, maxMissed: 0)
        }
        return KeepaliveSettings(intervalSeconds: interval, maxMissed: missed)
    }

    /// The secrets typed into this form, by account, to write on save or to try in a test.
    public func typedSecrets(id: MachineID) -> [String: Data] {
        var secrets: [String: Data] = [:]
        guard !isLocal else { return secrets }
        if authKind == .password, !password.isEmpty {
            secrets[HostSecrets.passwordAccount(for: id)] = Data(password.utf8)
        }
        if socksEnabled, !trimmed(socksUser).isEmpty, !socksPassword.isEmpty {
            secrets[HostSecrets.proxyPasswordAccount(for: id)] = Data(socksPassword.utf8)
        }
        return secrets
    }

    /// `[::1]` as typed is `::1` to the resolver.
    static func bareAddress(_ address: String) -> String {
        guard address.hasPrefix("["), address.hasSuffix("]") else { return address }
        return String(address.dropFirst().dropLast())
    }
}

/// Account names for a host's secrets. All start with `HostSecrets.prefix`.
public enum HostSecrets {
    public static let prefix = "host."

    public static func passwordAccount(for id: MachineID) -> String {
        "\(prefix)\(id.rawValue.uuidString).password"
    }

    public static func proxyPasswordAccount(for id: MachineID) -> String {
        "\(prefix)\(id.rawValue.uuidString).socks5"
    }

    /// Secrets a host refers to.
    public static func accounts(of host: Domain.Host) -> Set<String> {
        host.secretAccounts
    }
}

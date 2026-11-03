import Domain
import Foundation

/// A form field that can have something wrong with it.
public enum HostField: Hashable, Sendable {
    case name, address, port, user, key, password, session, herdrPath
    case socksHost, socksPort, socksUser, socksPassword
    case keepaliveInterval, keepaliveMissed
}

/// What is wrong with a field.
public enum HostFieldIssue: Hashable, Sendable {
    case required
    case duplicateName
    case tooLong(limit: Int)
    case invalidAddress
    case invalidPort
    case invalidUser
    case keyMissing
    case invalidSession
    case passwordNeedsUser
    case notAbsolutePath
    case outOfRange(low: Int, high: Int)
}

/// What validation needs from outside the form.
public struct HostValidationContext: Hashable, Sendable {
    public var otherHosts: [Domain.Host]
    public var knownKeyIDs: Set<UUID>

    public init(otherHosts: [Domain.Host], knownKeyIDs: Set<UUID>) {
        self.otherHosts = otherHosts
        self.knownKeyIDs = knownKeyIDs
    }
}

public enum HostLimits {
    public static let nameLength = 64
    public static let userLength = 255
    /// RFC 1929 fields are one length byte each.
    public static let proxyFieldLength = 255
    /// herdr's own limit, `MAX_SESSION_NAME_LEN`.
    public static let sessionLength = 64
    public static let keepaliveInterval = 2...3600
    public static let keepaliveMissed = 1...20
}

extension HostDraft {
    /// Everything wrong with the form, by field. Empty when it can be saved.
    public func issues(in context: HostValidationContext, editing id: MachineID?) -> [HostField: HostFieldIssue] {
        var found: [HostField: HostFieldIssue] = [:]
        found[.name] = nameIssue(context: context, editing: id)
        found[.session] = sessionIssue()
        if isLocal {
            found[.herdrPath] = herdrPathIssue()
            return found
        }
        found[.address] = Self.addressIssue(address)
        found[.port] = Self.portIssue(portText)
        found[.user] = userIssue()
        authIssues(context: context, into: &found)
        proxyIssues(into: &found)
        keepaliveIssues(into: &found)
        return found
    }

    private func nameIssue(context: HostValidationContext, editing id: MachineID?) -> HostFieldIssue? {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return .required }
        if value.count > HostLimits.nameLength { return .tooLong(limit: HostLimits.nameLength) }
        let taken = context.otherHosts.contains {
            $0.id != id && $0.name.compare(value, options: .caseInsensitive) == .orderedSame
        }
        return taken ? .duplicateName : nil
    }

    /// A hostname or an IP address, optionally in brackets. International names must be typed in
    /// their `xn--` form, since the resolver does not convert them.
    static func addressIssue(_ address: String) -> HostFieldIssue? {
        let value = bareAddress(address.trimmingCharacters(in: .whitespacesAndNewlines))
        if value.isEmpty { return .required }
        return isHostname(value) || isIPv6(value) ? nil : .invalidAddress
    }

    private static func isHostname(_ value: String) -> Bool {
        guard value.utf8.count <= 253 else { return false }
        let labels = value.split(separator: ".", omittingEmptySubsequences: false)
        return labels.allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.utf8.allSatisfy { byte in
                    isASCIIAlphanumeric(byte) || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
                }
        }
    }

    private static func isIPv6(_ value: String) -> Bool {
        let parts = value.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        guard let address = parts.first?.utf8.map({ $0 }), address.filter({ $0 == UInt8(ascii: ":") }).count >= 2 else {
            return false
        }
        var storage = in6_addr()
        return inet_pton(AF_INET6, String(parts[0]), &storage) == 1
    }

    private static func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    static func portIssue(_ text: String) -> HostFieldIssue? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return .required }
        guard let port = UInt16(value), port > 0 else { return .invalidPort }
        return nil
    }

    private func userIssue() -> HostFieldIssue? {
        let value = user.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return .required }
        if value.utf8.count > HostLimits.userLength { return .tooLong(limit: HostLimits.userLength) }
        return value.unicodeScalars.contains(where: Self.isSpaceOrControl) ? .invalidUser : nil
    }

    private static func isSpaceOrControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace || scalar.value < 0x20 || scalar.value == 0x7F
    }

    /// The rules of herdr's `validate_name`. The name ends up in a remote command, so this also
    /// keeps anything a shell would interpret out of it.
    private func sessionIssue() -> HostFieldIssue? {
        let value = herdrSession.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return nil }
        if value.utf8.count > HostLimits.sessionLength { return .tooLong(limit: HostLimits.sessionLength) }
        if value == "." || value == ".." { return .invalidSession }
        let allowed = value.utf8.allSatisfy { byte in
            Self.isASCIIAlphanumeric(byte) || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "_")
                || byte == UInt8(ascii: "-")
        }
        return allowed ? nil : .invalidSession
    }

    /// A person's own choice of binary on their own Mac, so all that matters is that it can be a path.
    private func herdrPathIssue() -> HostFieldIssue? {
        let value = herdrPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return nil }
        let hasControl = value.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
        guard value.hasPrefix("/"), !hasControl else {
            return .notAbsolutePath
        }
        return nil
    }

    private func authIssues(context: HostValidationContext, into found: inout [HostField: HostFieldIssue]) {
        switch authKind {
        case .key:
            guard let keyID else { found[.key] = .required; return }
            if !context.knownKeyIDs.contains(keyID) { found[.key] = .keyMissing }
        case .password:
            if password.isEmpty && !hasStoredPassword { found[.password] = .required }
        }
    }

    private func proxyIssues(into found: inout [HostField: HostFieldIssue]) {
        guard socksEnabled else { return }
        found[.socksHost] = Self.addressIssue(socksHost)
        found[.socksPort] = Self.portIssue(socksPortText)
        let username = socksUser.trimmingCharacters(in: .whitespacesAndNewlines)
        if username.utf8.count > HostLimits.proxyFieldLength {
            found[.socksUser] = .tooLong(limit: HostLimits.proxyFieldLength)
        }
        if socksPassword.utf8.count > HostLimits.proxyFieldLength {
            found[.socksPassword] = .tooLong(limit: HostLimits.proxyFieldLength)
        } else if username.isEmpty && !socksPassword.isEmpty {
            found[.socksUser] = .passwordNeedsUser
        } else if !username.isEmpty && socksPassword.isEmpty && !hasStoredSocksPassword {
            found[.socksPassword] = .required
        }
    }

    private func keepaliveIssues(into found: inout [HostField: HostFieldIssue]) {
        guard keepaliveEnabled else { return }
        found[.keepaliveInterval] = Self.rangeIssue(keepaliveIntervalText, HostLimits.keepaliveInterval)
        found[.keepaliveMissed] = Self.rangeIssue(keepaliveMissedText, HostLimits.keepaliveMissed)
    }

    private static func rangeIssue(_ text: String, _ range: ClosedRange<Int>) -> HostFieldIssue? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return .required }
        guard let number = Int(value), range.contains(number) else {
            return .outOfRange(low: range.lowerBound, high: range.upperBound)
        }
        return nil
    }
}

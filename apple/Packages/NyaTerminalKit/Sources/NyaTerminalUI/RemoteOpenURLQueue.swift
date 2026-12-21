import Foundation

/// Action chosen by the user on a remote open-URL confirmation card.
public enum RemoteOpenURLAction: Equatable, Sendable {
    case open
    case copy
    case dismiss
}

/// Validated remote-initiated external HTTP(S) URL request awaiting explicit user confirmation.
public struct RemoteOpenURLRequest: Equatable, Sendable, Identifiable {
    public static let maxURLBytes: Int = 4096

    public let id: UUID
    public let url: URL
    public let rawURL: String
    /// Prominent normalized host (plus non-default port if any) displayed in bold so misleading
    /// path/query strings cannot spoof the real destination domain.
    public let displayHost: String
    public let createdAt: Date
    public let expiresAt: Date

    public init(
        id: UUID = UUID(),
        url: URL,
        rawURL: String,
        displayHost: String,
        createdAt: Date,
        expiresAt: Date
    ) {
        self.id = id
        self.url = url
        self.rawURL = rawURL
        self.displayHost = displayHost
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    public func isExpired(at now: Date) -> Bool {
        now >= expiresAt
    }

    /// Strictly validates an incoming remote open-URL payload on the client side (defense in depth).
    /// Allows ONLY `http://` and `https://` with a clean non-empty host, no embedded `userinfo@`,
    /// no control characters or internal whitespace, and bounded length.
    public static func parse(
        _ raw: String,
        now: Date = Date(),
        ttl: TimeInterval = RemoteOpenURLQueue.defaultTTL
    ) -> RemoteOpenURLRequest? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxURLBytes else {
            return nil
        }
        for byte in trimmed.utf8 {
            if byte < 0x20 || byte == 0x7F || byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                return nil
            }
        }

        let lower = trimmed.lowercased()
        let scheme: String
        let rest: Substring
        if lower.hasPrefix("https://") {
            scheme = "https"
            rest = trimmed.dropFirst(8)
        } else if lower.hasPrefix("http://") {
            scheme = "http"
            rest = trimmed.dropFirst(7)
        } else {
            return nil
        }

        let authorityEnd = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
        let authority = rest[..<authorityEnd]
        guard !authority.isEmpty,
              !authority.contains("@"),
              !authority.contains("\\")
        else {
            return nil
        }

        let normalizedRaw = "\(scheme)://\(rest)"
        guard let components = URLComponents(string: normalizedRaw),
              let parsedScheme = components.scheme?.lowercased(),
              parsedScheme == "http" || parsedScheme == "https",
              components.user == nil,
              components.password == nil,
              let rawHost = components.host,
              !rawHost.isEmpty
        else {
            return nil
        }

        // Validate host structure (IPv6 literals or hostname).
        let isIPv6 = authority.hasPrefix("[")
        if !isIPv6 {
            if rawHost.hasPrefix(".") || rawHost.hasSuffix(".") || rawHost.contains("..") {
                return nil
            }
        }
        if let port = components.port, port <= 0 || port > 65535 {
            return nil
        }

        guard let parsedURL = URL(string: normalizedRaw) else {
            return nil
        }

        let normalizedHost = rawHost.lowercased()
        let formattedHost = isIPv6 && !normalizedHost.hasPrefix("[")
            ? "[\(normalizedHost)]"
            : normalizedHost
        let displayHost: String
        if let port = components.port {
            let isDefaultPort = (parsedScheme == "https" && port == 443)
                || (parsedScheme == "http" && port == 80)
            displayHost = isDefaultPort ? formattedHost : "\(formattedHost):\(port)"
        } else {
            displayHost = formattedHost
        }

        return RemoteOpenURLRequest(
            url: parsedURL,
            rawURL: normalizedRaw,
            displayHost: displayHost,
            createdAt: now,
            expiresAt: now.addingTimeInterval(max(1, ttl))
        )
    }
}

/// Bounded, deduplicated, auto-expiring per-window confirmation queue for remote open-URL requests.
public struct RemoteOpenURLQueue: Sendable {
    public static let maxPendingCount: Int = 3
    public static let defaultTTL: TimeInterval = 60

    public private(set) var current: RemoteOpenURLRequest?
    private var queued: [RemoteOpenURLRequest] = []

    public init() {}

    public var pendingCount: Int {
        (current == nil ? 0 : 1) + queued.count
    }

    @discardableResult
    public mutating func enqueue(
        _ rawURL: String,
        now: Date = Date(),
        ttl: TimeInterval = Self.defaultTTL
    ) -> RemoteOpenURLRequest? {
        _ = pruneExpired(now: now)
        guard let req = RemoteOpenURLRequest.parse(rawURL, now: now, ttl: ttl) else {
            return nil
        }
        if current?.rawURL == req.rawURL || queued.contains(where: { $0.rawURL == req.rawURL }) {
            return nil
        }
        guard pendingCount < Self.maxPendingCount else {
            return nil
        }
        if current == nil {
            current = req
        } else {
            queued.append(req)
        }
        return req
    }

    public mutating func consumeCurrent(now: Date = Date()) -> RemoteOpenURLRequest? {
        _ = pruneExpired(now: now)
        guard let active = current else { return nil }
        advance(now: now)
        return active
    }

    public mutating func dismissCurrent(now: Date = Date()) {
        advance(now: now)
    }

    @discardableResult
    public mutating func pruneExpired(now: Date = Date()) -> Bool {
        queued.removeAll { $0.isExpired(at: now) }
        if let active = current, active.isExpired(at: now) {
            advance(now: now)
            return true
        }
        return false
    }

    public mutating func clearAll() {
        current = nil
        queued.removeAll()
    }

    private mutating func advance(now: Date) {
        queued.removeAll { $0.isExpired(at: now) }
        current = queued.isEmpty ? nil : queued.removeFirst()
    }
}

import Darwin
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
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            // Reject C0/C1 controls, ASCII & Unicode whitespace, DEL, BiDi overrides/isolates, and zero-width chars.
            if v <= 0x20 || (v >= 0x7F && v <= 0x9F)
                || scalar.properties.isWhitespace
                || v == 0x00AD || v == 0x061C
                || (v >= 0x200B && v <= 0x200F)
                || (v >= 0x202A && v <= 0x202E)
                || v == 0x2060
                || (v >= 0x2066 && v <= 0x2069)
                || v == 0xFEFF
            {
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

        // Validate host structure strictly against the raw authority BEFORE Foundation's
        // `URLComponents.host` decodes Punycode into Unicode (preventing homograph spoofing):
        // - IPv6 literals must parse via `inet_pton(AF_INET6, ...)` with balanced brackets.
        // - Hostnames must be strictly ASCII (Punycode `xn--...` allowed; raw non-ASCII IDN rejected).
        let isIPv6 = authority.hasPrefix("[")
        let normalizedHost: String
        if isIPv6 {
            guard let closeIdx = authority.firstIndex(of: "]") else {
                return nil
            }
            let literal = String(authority[authority.index(after: authority.startIndex)..<closeIdx])
            let afterBracket = authority[authority.index(after: closeIdx)...]
            if !afterBracket.isEmpty && !afterBracket.hasPrefix(":") {
                return nil
            }
            var addr6 = in6_addr()
            guard literal.withCString({ inet_pton(AF_INET6, $0, &addr6) == 1 }) else {
                return nil
            }
            normalizedHost = literal.lowercased()
        } else {
            let authorityHost = authority.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
            guard !authorityHost.isEmpty,
                  !authorityHost.hasPrefix("."),
                  !authorityHost.hasSuffix("."),
                  !authorityHost.contains(".."),
                  authorityHost.unicodeScalars.allSatisfy({ scalar in
                      guard scalar.isASCII else { return false }
                      let b = scalar.value
                      return (b >= 0x30 && b <= 0x39) // 0-9
                          || (b >= 0x41 && b <= 0x5A) // A-Z
                          || (b >= 0x61 && b <= 0x7A) // a-z
                          || b == 0x2D // -
                          || b == 0x2E // .
                  })
            else {
                return nil
            }
            normalizedHost = authorityHost.lowercased()
        }
        if let port = components.port, port <= 0 || port > 65535 {
            return nil
        }

        guard let parsedURL = URL(string: normalizedRaw) else {
            return nil
        }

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

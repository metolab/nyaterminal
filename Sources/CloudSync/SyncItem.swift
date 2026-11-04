import Domain
import Foundation

/// One thing iCloud holds: a machine, a key, or an accepted host key. Each is one record, named after what it is.
public enum SyncItem: Hashable, Sendable {
    case machine(MachineID)
    case key(UUID)
    /// By the address as a machine names it, lowercased, and the port.
    case knownHost(host: String, port: UInt16)

    public static func knownHost(_ host: String, _ port: UInt16) -> SyncItem {
        .knownHost(host: host.lowercased(), port: port)
    }

    /// The machine's accepted host key, if it has a target at all.
    static func knownHost(of host: Domain.Host) -> SyncItem {
        .knownHost(host.address, host.port)
    }

    public var kind: Kind {
        switch self {
        case .machine: .machine
        case .key: .key
        case .knownHost: .knownHost
        }
    }

    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case machine = "Machine"
        case key = "Key"
        case knownHost = "KnownHost"
    }

    /// Unique in the zone and plain ASCII, as CloudKit wants. An address can be anything a person typed, so it is encoded.
    public var recordName: String {
        switch self {
        case .machine(let id): "machine-\(id.rawValue.uuidString)"
        case .key(let id): "key-\(id.uuidString)"
        case .knownHost(let host, let port): "knownhost-\(Self.encode("\(host):\(port)"))"
        }
    }

    public init?(recordName: String) {
        if let rest = recordName.dropPrefix("machine-"), let id = UUID(uuidString: rest) {
            self = .machine(MachineID(rawValue: id))
        } else if let rest = recordName.dropPrefix("key-"), let id = UUID(uuidString: rest) {
            self = .key(id)
        } else if let rest = recordName.dropPrefix("knownhost-"), let target = Self.decode(rest),
                  let colon = target.lastIndex(of: ":"), let port = UInt16(target[target.index(after: colon)...]) {
            self = .knownHost(String(target[..<colon]), port)
        } else {
            return nil
        }
    }

    private static func encode(_ text: String) -> String {
        Data(text.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func decode(_ text: String) -> String? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64).flatMap { String(data: $0, encoding: .utf8) }
    }
}

private extension String {
    func dropPrefix(_ prefix: String) -> String? {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil
    }
}

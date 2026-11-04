import Domain
import Foundation

/// Who changed the host list. A change iCloud brought in is not sent back to it.
public enum ChangeOrigin: Hashable, Sendable {
    case local
    case remote
}

/// One host before and after a change. `old` is `nil` for an added host, `new` for a deleted one.
public struct HostChange: Hashable, Sendable {
    public let old: Domain.Host?
    public let new: Domain.Host?

    public init(old: Domain.Host?, new: Domain.Host?) {
        self.old = old
        self.new = new
    }

    public var id: MachineID? { new?.id ?? old?.id }
}

/// What one write did to the list. A move changes the position of the hosts moved, and only theirs.
public struct CatalogChange: Hashable, Sendable {
    public let origin: ChangeOrigin
    public let hosts: [HostChange]

    public init(origin: ChangeOrigin, hosts: [HostChange]) {
        self.origin = origin
        self.hosts = hosts
    }

    /// The hosts that differ between two lists, by id, in the order of `new` and then of the deleted ones in `old`.
    static func difference(from old: [Domain.Host], to new: [Domain.Host]) -> [HostChange] {
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let after = Set(new.map(\.id))
        var changes = new.compactMap { host in
            before[host.id] == host ? nil : HostChange(old: before[host.id], new: host)
        }
        changes += old.filter { !after.contains($0.id) }.map { HostChange(old: $0, new: nil) }
        return changes
    }
}

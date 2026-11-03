import Foundation
import HostLink
import Transfers

public enum FileSortKey: String, Hashable, Sendable, CaseIterable {
    case name, size, modified
}

public struct FileSort: Hashable, Sendable {
    public var key: FileSortKey
    public var ascending: Bool

    public init(key: FileSortKey = .name, ascending: Bool = true) {
        self.key = key
        self.ascending = ascending
    }
}

/// One line of a directory, with everything worked out in advance, so that drawing ten thousand of them asks nothing of anyone.
public struct FileRow: Hashable, Sendable, Identifiable {
    /// The path's bytes, not the name: two names in another encoding can read the same, and must not stand for each other.
    public var id: String { path.identity }
    public let name: String
    /// Safe to show, whatever the name holds.
    public let displayName: String
    public let path: RemotePath
    public let type: RemoteFileType
    public let size: UInt64?
    public let permissions: UInt32?
    public let modified: Date?

    public var isDirectory: Bool { type == .directory }
    public var isHidden: Bool { name.hasPrefix(".") }
}

/// Sorting and filtering, away from the main actor: a big directory takes real time to compare by a person's idea of order.
enum FileListing {
    static func rows(
        from entries: [RemoteDirectoryEntry], in directory: RemotePath, sort: FileSort, showHidden: Bool
    ) -> [FileRow] {
        var rows = entries.compactMap { entry -> FileRow? in
            // Nothing can be done with such a name, and an entry like this is only ever a server misbehaving.
            guard SafeName.isSingleComponent(entry.name) else { return nil }
            if entry.name.hasPrefix(SafeName.prefix) { return nil }
            if !showHidden, entry.name.hasPrefix(".") { return nil }
            return FileRow(
                name: entry.name, displayName: SafeName.display(entry.name), path: directory.appending(entry),
                type: entry.attributes.type, size: entry.attributes.size, permissions: entry.attributes.permissions,
                modified: entry.attributes.modified
            )
        }
        rows = sorted(rows, by: sort)
        return rows
    }

    static func sorted(_ rows: [FileRow], by sort: FileSort) -> [FileRow] {
        // A precomputed key: `localizedStandardCompare` on each comparison takes seconds at this size.
        let keyed = rows.map { (row: $0, name: $0.name.folding(options: [.caseInsensitive, .diacriticInsensitive],
            locale: nil)) }
        return keyed.sorted { first, second in
            if first.row.isDirectory != second.row.isDirectory { return first.row.isDirectory }
            let order = compare(first, second, sort: sort)
            if order == .orderedSame { return first.row.name < second.row.name }
            return sort.ascending ? order == .orderedAscending : order == .orderedDescending
        }
        .map(\.row)
    }

    private static func compare(
        _ first: (row: FileRow, name: String), _ second: (row: FileRow, name: String), sort: FileSort
    ) -> ComparisonResult {
        switch sort.key {
        case .name:
            return first.name.compare(second.name, options: [.numeric, .literal])
        case .size:
            let (one, other) = (first.row.size ?? 0, second.row.size ?? 0)
            return one == other ? .orderedSame : one < other ? .orderedAscending : .orderedDescending
        case .modified:
            let (one, other) = (first.row.modified ?? .distantPast, second.row.modified ?? .distantPast)
            return one == other ? .orderedSame : one < other ? .orderedAscending : .orderedDescending
        }
    }

    /// `rwxr-x---`.
    static func permissionsText(_ mode: UInt32?) -> String {
        guard let mode else { return "---------" }
        let bits: [(UInt32, Character)] = [
            (0o400, "r"), (0o200, "w"), (0o100, "x"), (0o040, "r"), (0o020, "w"), (0o010, "x"), (0o004, "r"), (0o002,
                "w"), (0o001, "x")
        ]
        return String(bits.map { mode & $0.0 != 0 ? $0.1 : "-" })
    }

    /// Every directory from the root down to this one, for the bar at the top.
    static func breadcrumbs(of path: RemotePath) -> [Breadcrumb] {
        var crumbs = [Breadcrumb(title: "/", path: RemotePath("/"))]
        var current = RemotePath("/")
        for component in path.components {
            current = RemotePath(bytes: current.bytes + (current.bytes == [0x2F] ? [] : [0x2F]) + component.bytes)
            crumbs.append(Breadcrumb(title: SafeName.display(component.value), path: current))
        }
        return crumbs
    }

    /// What can be called a file. A person typed this, so it gets a reason if not.
    static func nameIssue(_ name: String) -> NameIssue? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .empty }
        if name.contains("/") || !SafeName.isSingleComponent(name) { return .invalid }
        if SafeName.hasControlCharacters(name) { return .invalid }
        return nil
    }
}

public struct Breadcrumb: Hashable, Sendable, Identifiable {
    public var id: String { path.identity }
    public let title: String
    public let path: RemotePath
}

public enum NameIssue: Hashable, Sendable {
    case empty, invalid
}

/// Why the browser shows no files. Each says what the person can do about it.
public enum FileBrowserFailure: Hashable, Sendable {
    case permissionDenied(String)
    case gone(String)
    case disconnected(String)
    /// A host key, a login: something the machine's own screen explains.
    case machineUnavailable(String)
    case other(String)

    init(_ error: any Error, path: String) {
        switch error {
        case HostLinkError.fileSystem(.permissionDenied, let place):
            self = .permissionDenied(place.isEmpty ? path : place)
        case HostLinkError.fileSystem(.notFound, let place),
             HostLinkError.fileSystem(.notADirectory, let place):
            self = .gone(place.isEmpty ? path : place)
        case HostLinkError.disconnected(let why), HostLinkError.networkUnreachable(let why),
            HostLinkError.timedOut(let why),
             HostLinkError.channelRefused(let why), HostLinkError.proxyFailure(let why):
            self = .disconnected(why)
        case HostLinkError.closed: self = .disconnected("closed")
        case HostLinkError.authenticationFailed(let why), HostLinkError.configuration(let why):
            self = .machineUnavailable(why)
        case HostLinkError.hostKeyUnknown, HostLinkError.hostKeyChanged:
            self = .machineUnavailable(L10n.text("failure.machineUnavailable.detail"))
        case FileSystemUnavailable.notNow(let why): self = .disconnected(why)
        case FileSystemUnavailable.needsPerson(let why): self = .machineUnavailable(why)
        case RemoteTree.Failure.refusedPath(let place): self = .other(L10n.text("failure.refusedPath \(place)"))
        default: self = .other(String(describing: error))
        }
    }
}

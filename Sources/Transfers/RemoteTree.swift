import Foundation
import HostLink

/// Bigger things done to a remote tree.
public enum RemoteTree {
    public enum Failure: Error, Hashable, Sendable {
        /// `/`, the home directory, a path with `..`, or a relative one. No button should be able to ask for these.
        case refusedPath(String)
        case tooManyEntries(limit: Int)
    }

    /// Removes a file, a symlink (never what it points at) or a directory with what is under it, in steps a cancel can end.
    /// - Parameter limit: how many entries it goes through before giving up, so that a mistake is not unbounded either.
    public static func remove(
        _ path: RemotePath, on fileSystem: any RemoteFileSystem, limit: Int = 200_000
    ) async throws {
        // Without knowing home, nothing can be told apart from home or what is above it, so nothing is removed.
        let home = try await fileSystem.home()
        guard isRemovable(path, home: home) else { throw Failure.refusedPath(path.value) }
        var pending: [(path: RemotePath, isListed: Bool)] = [(path, false)]
        var seen = 0
        while let next = pending.popLast() {
            try Task.checkCancellation()
            seen += 1
            guard seen <= limit else { throw Failure.tooManyEntries(limit: limit) }
            if next.isListed {
                try await fileSystem.removeDirectory(next.path)
            } else if try await fileSystem.lstat(next.path).type == .directory {
                pending.append((next.path, true))
                for entry in try await fileSystem.list(next.path) where SafeName.isSingleComponent(entry.name) {
                    pending.append((next.path.appending(entry), false))
                }
            } else {
                try await fileSystem.removeFile(next.path)
            }
        }
    }

    /// Whether a path is one that deleting could mean. Exposed for the browser's buttons and tests.
    public static func isRemovable(_ path: RemotePath, home: RemotePath?) -> Bool {
        let components = path.value.split(separator: "/", omittingEmptySubsequences: true)
        guard path.isAbsolute, !components.isEmpty, !components.contains(".."),
            !components.contains(".") else { return false }
        if let home, normalized(home.value) == normalized(path.value) { return false }
        if let home, normalized(home.value).hasPrefix(normalized(path.value) + "/") { return false }
        return true
    }

    private static func normalized(_ value: String) -> String {
        value.count > 1 && value.hasSuffix("/") ? String(value.dropLast()) : value
    }
}

import Foundation

public enum RemoteFileType: Hashable, Sendable {
    case file, directory, symlink, other
}

public struct RemoteFileAttributes: Hashable, Sendable {
    public var type: RemoteFileType
    public var size: UInt64?
    /// Permission bits only, such as `0o644`.
    public var permissions: UInt32?
    public var modified: Date?
    public var accessed: Date?
    public var uid: UInt32?
    public var gid: UInt32?

    public init(
        type: RemoteFileType, size: UInt64? = nil, permissions: UInt32? = nil,
        modified: Date? = nil, accessed: Date? = nil, uid: UInt32? = nil, gid: UInt32? = nil
    ) {
        self.type = type
        self.size = size
        self.permissions = permissions
        self.modified = modified
        self.accessed = accessed
        self.uid = uid
        self.gid = gid
    }
}

public struct RemoteDirectoryEntry: Hashable, Sendable {
    /// For showing and comparing. U+FFFD stands for bytes that are not UTF-8, so a path is made with `RemotePath.appending(entry)`.
    public let name: String
    public let rawName: [UInt8]
    public let attributes: RemoteFileAttributes

    public init(name: String, attributes: RemoteFileAttributes) {
        self.name = name
        rawName = Array(name.utf8)
        self.attributes = attributes
    }

    public init(rawName: [UInt8], attributes: RemoteFileAttributes) {
        name = RemotePath.text(of: rawName)
        self.rawName = rawName
        self.attributes = attributes
    }
}

/// What to do when the target of a write already exists.
public enum RemoteWriteMode: Hashable, Sendable {
    /// Replace its contents.
    case truncate
    /// Fail with `.fileSystem(.alreadyExists, ...)`, so a caller can handle the conflict.
    case createNew
    case append
    /// Opens a file that exists and goes on writing at `offset`. What is past it stays until overwritten.
    case resume(offset: UInt64)
}

/// A directory's entries, cut off at a limit so that no directory can use up the memory of the app.
public struct RemoteDirectoryListing: Hashable, Sendable {
    public let entries: [RemoteDirectoryEntry]
    /// There were more entries than the limit.
    public let isTruncated: Bool

    public init(entries: [RemoteDirectoryEntry], isTruncated: Bool) {
        self.entries = entries
        self.isTruncated = isTruncated
    }
}

/// A file being read. Bytes are requested only as `read` is called.
public protocol RemoteFileReader: Sendable {
    /// The next bytes, or `nil` at end of file. A cancelled read ends the reader: `close` it, then
    /// open again at the offset you got to.
    func read() async throws -> Data?
    func close() async
}

/// A file being written. `write` returns when the host acknowledged the bytes.
public protocol RemoteFileWriter: Sendable {
    func write(_ data: Data) async throws
    /// Closes the file and reports any failure the host only sees at that point.
    func finish() async throws
    /// Closes the file without reporting failures. What was written stays there.
    func close() async
}

public protocol RemoteFileSystem: Sendable {
    /// The user's absolute home directory on this host.
    func home() async throws -> RemotePath
    /// Entries of a directory, without `.` and `..`, in the server's order.
    func list(_ path: RemotePath) async throws -> [RemoteDirectoryEntry]
    /// At most `limit` entries, in the server's order.
    func list(_ path: RemotePath, limit: Int) async throws -> RemoteDirectoryListing
    /// Follows symlinks.
    func stat(_ path: RemotePath) async throws -> RemoteFileAttributes
    /// Does not follow symlinks.
    func lstat(_ path: RemotePath) async throws -> RemoteFileAttributes
    func openRead(_ path: RemotePath, offset: UInt64) async throws -> any RemoteFileReader
    func openWrite(_ path: RemotePath, mode: RemoteWriteMode, permissions: UInt32) async throws -> any RemoteFileWriter
    func makeDirectory(_ path: RemotePath, permissions: UInt32) async throws
    /// With `overwrite` an existing target is replaced atomically. Without it, an existing target
    /// is a failure.
    func rename(_ source: RemotePath, to target: RemotePath, overwrite: Bool) async throws
    /// Permission bits only. Does what `chmod` does.
    func setPermissions(_ path: RemotePath, permissions: UInt32) async throws
    func removeFile(_ path: RemotePath) async throws
    /// The directory must be empty.
    func removeDirectory(_ path: RemotePath) async throws
    /// Whoever called this saw a call stop answering on a connection that is still up. Ends that connection, and everything on it,
    /// so that the next call starts on a new one. A file system with no connection has nothing to do.
    func abandonConnection() async
}

public extension RemoteFileSystem {
    func abandonConnection() async {}

    /// For a file system with nothing better: it reads everything, and then cuts it off.
    func list(_ path: RemotePath, limit: Int) async throws -> RemoteDirectoryListing {
        let all = try await list(path)
        return RemoteDirectoryListing(entries: Array(all.prefix(limit)), isTruncated: all.count > limit)
    }

    func openRead(_ path: RemotePath) async throws -> any RemoteFileReader {
        try await openRead(path, offset: 0)
    }

    func openWrite(_ path: RemotePath, mode: RemoteWriteMode = .truncate) async throws -> any RemoteFileWriter {
        try await openWrite(path, mode: mode, permissions: 0o644)
    }

    func makeDirectory(_ path: RemotePath) async throws {
        try await makeDirectory(path, permissions: 0o755)
    }
}

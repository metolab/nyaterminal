import Foundation

/// A failure on this side, with what errno said.
struct LocalFileFailure: Error, Hashable, Sendable {
    let code: Int32
    let path: String

    var transferFailure: TransferFailure {
        switch code {
        case EACCES, EPERM, EROFS: .permissionDenied(path)
        case ENOENT: .notFound(path)
        case ENOSPC, EDQUOT: .noSpace(path)
        case EEXIST: .targetExists(path)
        default: .other("\(String(cString: strerror(code))): \(path)")
        }
    }

    static func last(_ path: String) -> LocalFileFailure {
        LocalFileFailure(code: errno, path: path)
    }
}

struct LocalAttributes: Hashable, Sendable {
    enum Kind: Hashable, Sendable { case file, directory, symlink, other }

    let kind: Kind
    let size: UInt64
    let permissions: UInt32
    let modified: TimeInterval
}

/// What this side's disk is asked to do: POSIX, so that "do not follow a symlink" and "do not replace" mean exactly that.
enum LocalFiles {
    static func attributes(of path: String, following: Bool = false) throws -> LocalAttributes? {
        var info = Darwin.stat()
        let code = following ? stat(path, &info) : lstat(path, &info)
        guard code == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return nil }
            throw LocalFileFailure.last(path)
        }
        let kind: LocalAttributes.Kind = switch info.st_mode & S_IFMT {
        case S_IFREG: .file
        case S_IFDIR: .directory
        case S_IFLNK: .symlink
        default: .other
        }
        return LocalAttributes(
            kind: kind, size: UInt64(info.st_size), permissions: UInt32(info.st_mode & 0o7777),
            modified: TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
        )
    }

    static func exists(_ path: String) throws -> Bool {
        try attributes(of: path) != nil
    }

    /// Names in a directory, without following anything.
    static func names(in path: String) throws -> [String] {
        guard let directory = opendir(path) else { throw LocalFileFailure.last(path) }
        defer { closedir(directory) }
        var names: [String] = []
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }

    static func makeDirectory(_ path: String, permissions: UInt32 = 0o755) throws {
        guard mkdir(path, mode_t(permissions)) == 0 else { throw LocalFileFailure.last(path) }
    }

    static func remove(_ path: String) {
        unlink(path)
    }

    /// Fails with `EEXIST` if the target exists. This is what makes "keep both" safe when something else is writing there.
    static func renameKeepingTarget(_ source: String, to target: String) throws {
        guard renamex_np(source, target, UInt32(RENAME_EXCL)) == 0 else { throw LocalFileFailure.last(target) }
    }

    static func renameReplacingTarget(_ source: String, to target: String) throws {
        guard rename(source, target) == 0 else { throw LocalFileFailure.last(target) }
    }

    static func setPermissions(_ path: String, _ permissions: UInt32) throws {
        guard chmod(path, mode_t(permissions)) == 0 else { throw LocalFileFailure.last(path) }
    }
}

/// A temporary file being written. It starts empty and private, and never follows a symlink.
final class LocalWriter: Sendable {
    private let descriptor: Int32
    let path: String

    /// A new file. Fails if anything is at `path`.
    init(creating path: String) throws {
        descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw LocalFileFailure.last(path) }
        self.path = path
    }

    /// Goes on with one this run made, from `offset`. What is past that is cut off, since nothing has vouched for it. The descriptor
    /// is this object's only once it is ready: a class whose init throws after setting every property is deinitialized, and its
    /// `deinit` closing what the failure path had closed already would close whatever took that number in between.
    init(resuming path: String, offset: UInt64) throws {
        let opened = open(path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        guard opened >= 0 else { throw LocalFileFailure.last(path) }
        guard ftruncate(opened, off_t(offset)) == 0, lseek(opened, off_t(offset), SEEK_SET) >= 0 else {
            let failure = LocalFileFailure.last(path)
            close(opened)
            throw failure
        }
        descriptor = opened
        self.path = path
    }

    func write(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count, let base = raw.baseAddress {
                let wrote = Darwin.write(descriptor, base + offset, raw.count - offset)
                if wrote < 0 {
                    if errno == EINTR { continue }
                    throw LocalFileFailure.last(path)
                }
                offset += wrote
            }
        }
    }

    /// On disk, before a rename makes it the target. A crash must not leave a good name on an empty file.
    func sync() throws {
        guard fsync(descriptor) == 0 else { throw LocalFileFailure.last(path) }
    }

    deinit {
        close(descriptor)
    }
}

/// A local file being read, a chunk at a time.
final class LocalReader: Sendable {
    private let descriptor: Int32
    private let path: String
    private let chunkSize: Int

    /// The descriptor is this object's only once it is ready, see `LocalWriter.init(resuming:offset:)`.
    init(path: String, offset: UInt64, chunkSize: Int) throws {
        let opened = open(path, O_RDONLY | O_CLOEXEC)
        guard opened >= 0 else { throw LocalFileFailure.last(path) }
        guard lseek(opened, off_t(offset), SEEK_SET) >= 0 else {
            let failure = LocalFileFailure.last(path)
            close(opened)
            throw failure
        }
        descriptor = opened
        self.path = path
        self.chunkSize = chunkSize
    }

    /// The next chunk, or `nil` at the end.
    func read() throws -> Data? {
        var data = Data(count: chunkSize)
        let got = data.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, chunkSize) }
        if got < 0 { throw LocalFileFailure.last(path) }
        if got == 0 { return nil }
        data.count = got
        return data
    }

    deinit {
        close(descriptor)
    }
}

/// Keeps every write under a directory a person chose. The components are made and checked one at a time with `lstat`, so a
/// symlink planted below it, or one that a remote tree tried to make look like a directory, stops it there.
public struct LocalDestination: Hashable, Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root.standardizedFileURL
    }

    /// The directory for these components, made if missing. Each must be a single component, which callers have checked with
    /// `SafeName` and which this checks again, because this is the last place that could.
    func directory(for components: [String]) throws -> String {
        var path = root.path
        for component in components {
            guard SafeName.isSingleComponent(component) else { throw TransferFailure.refusedName(component) }
            path = (path as NSString).appendingPathComponent(component)
            switch try LocalFiles.attributes(of: path)?.kind {
            case .directory: continue
            case nil: try LocalFiles.makeDirectory(path)
            default: throw TransferFailure.targetExists(path)
            }
        }
        return path
    }
}

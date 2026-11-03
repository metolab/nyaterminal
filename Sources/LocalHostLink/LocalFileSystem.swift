import Darwin
import Foundation
import HostLink
import os

/// Runs a call that may block on the file system on a thread that may wait, and answers at once if the caller gives up. A dead network
/// mount can hold a thread for minutes, and that must not be a thread of the cooperative pool or a caller that was cancelled.
///
/// - Parameters:
///   - beforeWaiting: for a test, to hold open the moment between starting and waiting.
///   - unclaimed: what to do, on `queue`, with a value the caller gave up on. A descriptor that nobody receives must be closed.
func blockingIO<Value: Sendable>(
    on queue: DispatchQueue = .global(qos: .userInitiated), beforeWaiting: () -> Void = {},
    unclaimed: @escaping @Sendable (Value) -> Void = { _ in },
    _ body: @escaping @Sendable () throws -> Value
) async throws -> Value {
    let waiter = BlockingWaiter<Value>()
    return try await withTaskCancellationHandler {
        beforeWaiting()
        return try await withCheckedThrowingContinuation { continuation in
            guard waiter.install(continuation) else {
                return continuation.resume(throwing: HostLinkError.cancelled)
            }
            queue.async {
                let result = Result { try body() }
                if !waiter.finish(result), case .success(let value) = result { unclaimed(value) }
            }
        }
    } onCancel: {
        waiter.cancel()
    }
}

/// Who answers a `blockingIO`: the call finishing or the caller giving up, whichever comes first. One lock over both facts, as a cancellation
/// can arrive at any moment, including between looking for one and starting to wait. Resumes outside the lock, see the M1a decisions.
private final class BlockingWaiter<Value: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Value, any Error>?
        var isCancelled = false
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// False if the caller has already given up.
    func install(_ continuation: CheckedContinuation<Value, any Error>) -> Bool {
        state.withLockUnchecked { state in
            guard !state.isCancelled else { return false }
            state.continuation = continuation
            return true
        }
    }

    /// - Returns: whether the caller was still waiting for it.
    @discardableResult
    func finish(_ result: Result<Value, any Error>) -> Bool {
        guard let continuation = take() else { return false }
        continuation.resume(with: result)
        return true
    }

    func cancel() {
        let waiting = state.withLockUnchecked { state -> CheckedContinuation<Value, any Error>? in
            state.isCancelled = true
            defer { state.continuation = nil }
            return state.continuation
        }
        waiting?.resume(throwing: HostLinkError.cancelled)
    }

    private func take() -> CheckedContinuation<Value, any Error>? {
        state.withLockUnchecked { state in
            defer { state.continuation = nil }
            return state.continuation
        }
    }
}

enum LocalFileError {
    static func from(_ code: Int32, path: RemotePath) -> HostLinkError {
        let failure: FileSystemFailure = switch code {
        case ENOENT: .notFound
        case EACCES, EPERM: .permissionDenied
        case EEXIST: .alreadyExists
        case ENOTEMPTY: .notEmpty
        case ENOTDIR: .notADirectory
        case ENOSPC, EDQUOT: .noSpace
        case ENOTSUP, ENOSYS, EXDEV: .unsupported
        default: .other
        }
        return .fileSystem(failure, path: path.value)
    }
}

extension RemotePath {
    /// Calls `body` with this path as a C string, whatever bytes it holds. A NUL cannot be in a real name.
    func withPOSIX<Result>(_ body: (UnsafePointer<CChar>) throws -> Result) throws -> Result {
        guard !bytes.contains(0) else { throw LocalFileError.from(ENOENT, path: self) }
        let terminated = bytes.map { CChar(bitPattern: $0) } + [0]
        return try terminated.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { throw LocalFileError.from(ENOENT, path: self) }
            return try body(base)
        }
    }
}

extension RemoteFileAttributes {
    init(_ info: Darwin.stat) {
        let kind = info.st_mode & S_IFMT
        let type: RemoteFileType = switch kind {
        case S_IFREG: .file
        case S_IFDIR: .directory
        case S_IFLNK: .symlink
        default: .other
        }
        self.init(
            type: type, size: UInt64(max(info.st_size, 0)), permissions: UInt32(info.st_mode & 0o7777),
            modified: Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)),
            accessed: Date(timeIntervalSince1970: TimeInterval(info.st_atimespec.tv_sec)),
            uid: info.st_uid, gid: info.st_gid
        )
    }
}

/// `RemoteFileSystem` over POSIX calls. Not `FileManager`, which works in text: a Mac can hold names that are not UTF-8 on other file
/// systems, and it has no exclusive rename.
struct LocalFileSystem: RemoteFileSystem {
    let home: RemotePath

    func home() async throws -> RemotePath { home }

    func list(_ path: RemotePath) async throws -> [RemoteDirectoryEntry] {
        try await list(path, limit: Int.max).entries
    }

    func list(_ path: RemotePath, limit: Int) async throws -> RemoteDirectoryListing {
        try await blockingIO {
            guard let directory = try path.withPOSIX({ opendir($0) }) else {
                throw LocalFileError.from(errno, path: path)
            }
            defer { closedir(directory) }
            return Self.read(directory, in: path, limit: limit)
        }
    }

    private static func read(
        _ directory: UnsafeMutablePointer<DIR>, in path: RemotePath, limit: Int
    ) -> RemoteDirectoryListing {
        var entries: [RemoteDirectoryEntry] = []
        var isTruncated = false
        let descriptor = dirfd(directory)
        while let entry = readdir(directory) {
            let rawName = withUnsafeBytes(of: &entry.pointee.d_name) { raw in
                Array(raw.prefix(Int(entry.pointee.d_namlen)))
            }
            if rawName == [0x2E] || rawName == [0x2E, 0x2E] { continue }
            guard entries.count < limit else {
                isTruncated = true
                break
            }
            entries.append(RemoteDirectoryEntry(rawName: rawName, attributes: attributes(of: rawName, at: descriptor)))
        }
        return RemoteDirectoryListing(entries: entries, isTruncated: isTruncated)
    }

    /// What a listing says over SFTP: the entry itself, not what a symlink points at. Empty if it cannot be read, as there.
    private static func attributes(of rawName: [UInt8], at directory: Int32) -> RemoteFileAttributes {
        var info = Darwin.stat()
        let terminated = rawName.map { CChar(bitPattern: $0) } + [0]
        guard fstatat(directory, terminated, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return RemoteFileAttributes(type: .other)
        }
        return RemoteFileAttributes(info)
    }

    func stat(_ path: RemotePath) async throws -> RemoteFileAttributes {
        try await status(path, follow: true)
    }

    func lstat(_ path: RemotePath) async throws -> RemoteFileAttributes {
        try await status(path, follow: false)
    }

    private func status(_ path: RemotePath, follow: Bool) async throws -> RemoteFileAttributes {
        try await blockingIO {
            var info = Darwin.stat()
            let code = try path.withPOSIX { fstatat(AT_FDCWD, $0, &info, follow ? 0 : AT_SYMLINK_NOFOLLOW) }
            guard code == 0 else { throw LocalFileError.from(errno, path: path) }
            return RemoteFileAttributes(info)
        }
    }

    func openRead(_ path: RemotePath, offset: UInt64) async throws -> any RemoteFileReader {
        try await LocalFileReader(path: path, offset: offset)
    }

    func openWrite(
        _ path: RemotePath, mode: RemoteWriteMode, permissions: UInt32
    ) async throws -> any RemoteFileWriter {
        try await LocalFileWriter(path: path, mode: mode, permissions: permissions)
    }

    func makeDirectory(_ path: RemotePath, permissions: UInt32) async throws {
        try await call(path) { mkdir($0, mode_t(permissions & 0o7777)) }
    }

    func rename(_ source: RemotePath, to target: RemotePath, overwrite: Bool) async throws {
        try await blockingIO {
            let code = try source.withPOSIX { from in
                try target.withPOSIX { to in
                    overwrite ? Darwin.rename(from, to) : renamex_np(from, to, UInt32(RENAME_EXCL))
                }
            }
            guard code == 0 else {
                let failure = errno
                throw LocalFileError.from(failure, path: failure == EEXIST ? target : source)
            }
        }
    }

    func setPermissions(_ path: RemotePath, permissions: UInt32) async throws {
        try await call(path) { chmod($0, mode_t(permissions & 0o7777)) }
    }

    func removeFile(_ path: RemotePath) async throws {
        try await call(path) { unlink($0) }
    }

    func removeDirectory(_ path: RemotePath) async throws {
        try await call(path) { rmdir($0) }
    }

    private func call(_ path: RemotePath, _ body: @escaping @Sendable (UnsafePointer<CChar>) -> Int32) async throws {
        try await blockingIO {
            guard try path.withPOSIX(body) == 0 else { throw LocalFileError.from(errno, path: path) }
        }
    }
}

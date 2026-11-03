import Darwin
import Foundation
import HostLink

/// A file descriptor whose calls run in order on a queue of its own, off the cooperative pool.
///
/// `@unchecked Sendable`: `descriptor` and `offset` are touched only on `queue`, including the last close. A call whose caller gave up
/// still finishes there, and whatever comes next waits for it, so a read cannot run on a descriptor that has been closed.
private final class QueuedFile: @unchecked Sendable {
    let queue = DispatchQueue(label: "nyaterminal.local.file", qos: .userInitiated)
    let path: RemotePath
    private var descriptor: Int32
    private var offset: UInt64
    private let isAppending: Bool

    init(path: RemotePath, flags: Int32, permissions: UInt32, offset: UInt64) async throws {
        self.path = path
        self.offset = offset
        isAppending = flags & O_APPEND != 0
        // An open whose caller was cancelled still finishes, and its descriptor would stay open with nobody to close it.
        descriptor = try await blockingIO(on: queue, unclaimed: { _ = Darwin.close($0) }, {
            let opened = try path.withPOSIX { Darwin.open($0, flags | O_CLOEXEC, mode_t(permissions & 0o7777)) }
            guard opened >= 0 else { throw LocalFileError.from(errno, path: path) }
            return opened
        })
    }

    func read(count: Int) async throws -> Data? {
        try await blockingIO(on: queue) { [self] in
            guard descriptor >= 0 else { throw HostLinkError.closed }
            var buffer = [UInt8](repeating: 0, count: count)
            let got = pread(descriptor, &buffer, count, off_t(offset))
            guard got >= 0 else { throw LocalFileError.from(errno, path: path) }
            guard got > 0 else { return nil }
            offset += UInt64(got)
            return Data(buffer[0..<got])
        }
    }

    func write(_ data: Data) async throws {
        try await blockingIO(on: queue) { [self] in
            guard descriptor >= 0 else { throw HostLinkError.closed }
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var done = 0
                while done < raw.count {
                    // Darwin's `pwrite` honours its offset even on a file opened to append.
                    let start = base + done
                    let wrote = isAppending
                        ? Darwin.write(descriptor, start, raw.count - done)
                        : pwrite(descriptor, start, raw.count - done, off_t(offset))
                    if wrote < 0, errno == EINTR { continue }
                    guard wrote >= 0 else { throw LocalFileError.from(errno, path: path) }
                    done += wrote
                    offset += UInt64(wrote)
                }
            }
        }
    }

    /// Reports what the file system only says at the end, as a network mount can.
    func finish() async throws {
        try await blockingIO(on: queue) { [self] in
            guard descriptor >= 0 else { return }
            let code = Darwin.close(descriptor)
            descriptor = -1
            guard code == 0 else { throw LocalFileError.from(errno, path: path) }
        }
    }

    func close() {
        queue.async { [self] in
            guard descriptor >= 0 else { return }
            Darwin.close(descriptor)
            descriptor = -1
        }
    }

    deinit {
        if descriptor >= 0 { Darwin.close(descriptor) }
    }
}

struct LocalFileReader: RemoteFileReader {
    /// The same as a remote read, which is what a transfer's chunks are planned around.
    private static let chunk = 256 * 1024

    private let file: QueuedFile

    init(path: RemotePath, offset: UInt64) async throws {
        file = try await QueuedFile(path: path, flags: O_RDONLY, permissions: 0, offset: offset)
    }

    func read() async throws -> Data? {
        try await file.read(count: Self.chunk)
    }

    func close() async {
        file.close()
    }
}

struct LocalFileWriter: RemoteFileWriter {
    private let file: QueuedFile

    init(path: RemotePath, mode: RemoteWriteMode, permissions: UInt32) async throws {
        let flags: Int32
        var offset: UInt64 = 0
        switch mode {
        case .truncate:
            flags = O_WRONLY | O_CREAT | O_TRUNC
        case .createNew:
            flags = O_WRONLY | O_CREAT | O_EXCL
        case .append:
            flags = O_WRONLY | O_CREAT | O_APPEND
        case .resume(let start):
            flags = O_WRONLY
            offset = start
        }
        file = try await QueuedFile(path: path, flags: flags, permissions: permissions, offset: offset)
    }

    func write(_ data: Data) async throws {
        try await file.write(data)
    }

    func finish() async throws {
        try await file.finish()
    }

    func close() async {
        file.close()
    }
}

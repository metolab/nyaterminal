import Darwin
import Foundation

/// A connected, non-blocking socket. It closes itself unless ownership is taken.
public final class ConnectedSocket: @unchecked Sendable { // `descriptor` is guarded by `lock`.
    private let lock = NSLock()
    private var descriptor: Int32?

    /// Takes ownership of `fd`, which must be connected. It is made non-blocking.
    public init(fd: Int32) {
        descriptor = fd
        SocketOptions.prepare(fd)
    }

    deinit {
        if let descriptor { Darwin.close(descriptor) }
    }

    /// Hands the descriptor to the caller, who must close it. Only the first call gets it.
    public func take() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        let taken = descriptor
        descriptor = nil
        return taken
    }
}

/// Produces a connected socket for a session to run over.
public protocol SocketDialer: Sendable {
    func dial(host: String, port: UInt16, timeout: Duration) async throws -> ConnectedSocket
}

enum SocketOptions {
    static func prepare(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        // macOS has no MSG_NOSIGNAL, so libssh2's send would raise SIGPIPE on a dead peer without this.
        setFlag(fd, SOL_SOCKET, SO_NOSIGPIPE)
        setFlag(fd, IPPROTO_TCP, TCP_NODELAY)
    }

    private static func setFlag(_ fd: Int32, _ level: Int32, _ option: Int32) {
        var enabled: Int32 = 1
        _ = setsockopt(fd, level, option, &enabled, socklen_t(MemoryLayout<Int32>.size))
    }
}

/// A point in monotonic time for code that polls.
struct PollDeadline: Sendable {
    private let end: DispatchTime

    init(after duration: Duration) {
        let nanos = duration.components.seconds &* 1_000_000_000 &+ duration.components.attoseconds / 1_000_000_000
        end = .now() + .nanoseconds(Int(clamping: nanos))
    }

    /// Milliseconds left, rounded up, at least 0.
    var remainingMilliseconds: Int32 {
        let now = DispatchTime.now().uptimeNanoseconds
        guard end.uptimeNanoseconds > now else { return 0 }
        return Int32(clamping: (end.uptimeNanoseconds - now + 999_999) / 1_000_000)
    }

    var isExpired: Bool { DispatchTime.now().uptimeNanoseconds >= end.uptimeNanoseconds }
}

/// Lets blocking dial code, which polls, notice a task's cancellation.
final class CancelSignal: @unchecked Sendable { // The descriptors are immutable, `fired` is guarded by `lock`.
    private let lock = NSLock()
    private var fired = false
    private let readEnd: Int32
    private let writeEnd: Int32

    init() throws {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { throw SSHError.networkUnreachable("pipe: \(posixMessage(errno))") }
        readEnd = ends[0]
        writeEnd = ends[1]
        _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writeEnd, F_SETFD, FD_CLOEXEC)
    }

    deinit {
        Darwin.close(readEnd)
        Darwin.close(writeEnd)
    }

    var pollDescriptor: Int32 { readEnd }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return fired
    }

    func cancel() {
        lock.lock()
        let already = fired
        fired = true
        lock.unlock()
        guard !already else { return }
        var byte: UInt8 = 1
        _ = Darwin.write(writeEnd, &byte, 1)
    }
}

func posixMessage(_ code: Int32) -> String {
    String(cString: strerror(code))
}

/// Runs blocking dial code on a global queue thread, with task cancellation wired to `CancelSignal`.
func runBlockingDial<T: Sendable>(_ body: @escaping @Sendable (CancelSignal) throws -> T) async throws -> T {
    let signal = try CancelSignal()
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try body(signal) })
            }
        }
    } onCancel: {
        signal.cancel()
    }
}

/// Reads and writes on a non-blocking socket, bounded by a deadline and a cancel signal.
struct DialIO {
    let fd: Int32
    let deadline: PollDeadline
    let signal: CancelSignal

    enum Failure: Error {
        case timedOut
        case cancelled
        case closed
        case socket(Int32)
    }

    func writeAll(_ bytes: [UInt8]) throws(Failure) {
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if written > 0 {
                offset += written
            } else if written < 0, errno == EAGAIN {
                try wait(for: Int16(POLLOUT))
            } else if written < 0, errno != EINTR {
                throw .socket(errno)
            }
        }
    }

    func readExactly(_ count: Int) throws(Failure) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let got = bytes[offset...].withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if got > 0 {
                offset += got
            } else if got == 0 {
                throw .closed
            } else if errno == EAGAIN {
                try wait(for: Int16(POLLIN))
            } else if errno != EINTR {
                throw .socket(errno)
            }
        }
        return bytes
    }

    private func wait(for events: Int16) throws(Failure) {
        var fds = [
            pollfd(fd: fd, events: events, revents: 0),
            pollfd(fd: signal.pollDescriptor, events: Int16(POLLIN), revents: 0)
        ]
        let ready = poll(&fds, 2, deadline.remainingMilliseconds)
        if signal.isCancelled { throw .cancelled }
        if ready == 0 { throw .timedOut }
        if ready < 0, errno != EINTR { throw .socket(errno) }
    }
}

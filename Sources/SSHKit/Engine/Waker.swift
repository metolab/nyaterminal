import Darwin
import Foundation

/// Interrupts the engine's `poll` from any thread. At most one byte is ever in the pipe.
final class Waker: @unchecked Sendable { // The descriptors are immutable, `armed` is guarded by `lock`.
    private let lock = NSLock()
    private var armed = false
    private let readEnd: Int32
    private let writeEnd: Int32

    init() throws {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else {
            throw SSHError.protocolFailure(code: errno, "pipe: \(posixMessage(errno))")
        }
        readEnd = ends[0]
        writeEnd = ends[1]
        for end in ends {
            _ = fcntl(end, F_SETFD, FD_CLOEXEC)
            _ = fcntl(end, F_SETFL, O_NONBLOCK)
        }
    }

    deinit {
        Darwin.close(readEnd)
        Darwin.close(writeEnd)
    }

    var pollDescriptor: Int32 { readEnd }

    func wake() {
        lock.lock()
        let wasArmed = armed
        armed = true
        lock.unlock()
        guard !wasArmed else { return }
        var byte: UInt8 = 1
        _ = Darwin.write(writeEnd, &byte, 1)
    }

    /// Call after `poll` reports the pipe readable, and before looking for work.
    func drain() {
        var byte: UInt8 = 0
        _ = Darwin.read(readEnd, &byte, 1)
        lock.lock()
        armed = false
        lock.unlock()
    }
}

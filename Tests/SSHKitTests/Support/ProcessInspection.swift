import Darwin
import Foundation

/// Looks at this process's own threads and descriptors, for leak checks that stay accurate while
/// other tests run in parallel: engine threads are named after their host and port, which is unique
/// per fixture, and socket descriptors can be matched by the peer's port.
enum ThreadCPU {
    private static func threadInfos() -> [proc_threadinfo] {
        let pid = getpid()
        let capacity = 4096
        var handles = [UInt64](repeating: 0, count: capacity)
        let size = Int32(capacity * MemoryLayout<UInt64>.size)
        let bytes = proc_pidinfo(pid, PROC_PIDLISTTHREADS, 0, &handles, size)
        guard bytes > 0 else { return [] }
        let count = Int(bytes) / MemoryLayout<UInt64>.size
        return handles.prefix(count).compactMap { handle in
            var info = proc_threadinfo()
            let got = proc_pidinfo(
                pid, PROC_PIDTHREADINFO, handle, &info, Int32(MemoryLayout<proc_threadinfo>.size)
            )
            return got > 0 ? info : nil
        }
    }

    private static func name(_ info: proc_threadinfo) -> String {
        withUnsafeBytes(of: info.pth_name) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    static func threadCount(namePrefix: String) -> Int {
        threadInfos().filter { name($0).hasPrefix(namePrefix) }.count
    }

    /// CPU seconds of all matching threads so far.
    static func time(threadNamePrefix: String) -> Double {
        threadInfos()
            .filter { name($0).hasPrefix(threadNamePrefix) }
            .reduce(0) { $0 + Double($1.pth_user_time + $1.pth_system_time) / 1e9 }
    }
}

enum Descriptors {
    /// Sockets connected to this TCP port on loopback.
    static func socketCount(peerPort port: UInt16) -> Int {
        (Int32(0)..<4096).filter { fd in
            guard fcntl(fd, F_GETFD) != -1 else { return false }
            var address = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let code = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getpeername(fd, $0, &length) }
            }
            return code == 0 && address.sin_family == sa_family_t(AF_INET)
                && UInt16(bigEndian: address.sin_port) == port
        }.count
    }
}

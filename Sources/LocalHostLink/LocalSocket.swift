import Darwin
import Foundation
import HostLink

/// A connected Unix socket.
struct LocalSocketStream: ByteStream {
    let descriptor: AsyncDescriptor
    let registration: StreamRegistration

    func read() async throws -> Data? { try await descriptor.read() }
    func write(_ data: Data) async throws { try await descriptor.write(data) }

    func closeWrite() async throws {
        descriptor.finishWritingWhenDrained()
    }

    func close() async {
        descriptor.close()
        registration.end()
    }
}

enum LocalSocket {
    /// `sun_path`'s size, with its terminator.
    static let maximumPathBytes = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1

    /// Connecting to a Unix socket does not wait for anything on the far side, so this cannot hang.
    ///
    /// A missing socket and one nobody listens on are `.channelRefused`, what sshd answers for both. `MachineConnector` tells a
    /// stopped server from a missing binary with what it already found.
    static func connect(path: String) throws -> Int32 {
        let bytes = Array(path.utf8)
        guard bytes.count <= maximumPathBytes else {
            throw HostLinkError.channelRefused("the socket path is longer than \(maximumPathBytes) bytes: \(path)")
        }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw HostLinkError.channelRefused(String(cString: strerror(errno))) }
        var enabled: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let code = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard code == 0 else {
            let reason = String(cString: strerror(errno))
            Darwin.close(descriptor)
            throw HostLinkError.channelRefused("\(reason): \(path)")
        }
        return descriptor
    }
}

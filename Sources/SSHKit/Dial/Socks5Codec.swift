import Darwin
import Foundation

/// RFC 1928 and RFC 1929 messages, free of any I/O.
enum Socks5Codec {
    static let version: UInt8 = 5
    static let methodNone: UInt8 = 0
    static let methodPassword: UInt8 = 2
    static let methodNoneAcceptable: UInt8 = 0xFF

    /// The methods a client offers: no-auth always, password only if it has credentials.
    static func greeting(hasCredentials: Bool) -> [UInt8] {
        hasCredentials ? [version, 2, methodNone, methodPassword] : [version, 1, methodNone]
    }

    static func passwordRequest(username: String, password: String) throws(SSHError) -> [UInt8] {
        let name = Array(username.utf8)
        let secret = Array(password.utf8)
        guard (1...255).contains(name.count), (1...255).contains(secret.count) else {
            throw .proxyFailure(.malformedReply("SOCKS5 credentials must be 1 to 255 bytes"))
        }
        return [1, UInt8(name.count)] + name + [UInt8(secret.count)] + secret
    }

    /// A CONNECT for `host`. Names are left for the proxy to resolve, IP literals go as addresses.
    static func connectRequest(host: String, port: UInt16) throws(SSHError) -> [UInt8] {
        let head: [UInt8] = [version, 1, 0]
        let tail: [UInt8] = [UInt8(port >> 8), UInt8(port & 0xFF)]
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            return head + [1] + withUnsafeBytes(of: &ipv4) { Array($0) } + tail
        }
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, host, &ipv6) == 1 {
            return head + [4] + withUnsafeBytes(of: &ipv6) { Array($0) } + tail
        }
        let name = Array(host.utf8)
        guard (1...255).contains(name.count) else {
            throw .proxyFailure(.malformedReply("host name too long for SOCKS5"))
        }
        return head + [3, UInt8(name.count)] + name + tail
    }

    /// Bytes remaining in a CONNECT reply after its 4 byte header. For a name, `nextByte` is the
    /// length prefix, so it reads that one byte. Throws if the header is not a success.
    static func replyRemainder(header: [UInt8], nextByte: () throws -> UInt8) throws -> Int {
        guard header.count == 4, header[0] == version else {
            throw SSHError.proxyFailure(.malformedReply("bad CONNECT reply version"))
        }
        guard header[1] == 0 else { throw SSHError.proxyFailure(.connectRejected(code: header[1])) }
        switch header[3] {
        case 1: return 4 + 2
        case 4: return 16 + 2
        case 3: return try Int(nextByte()) + 2
        default: throw SSHError.proxyFailure(.malformedReply("bad address type \(header[3])"))
        }
    }
}

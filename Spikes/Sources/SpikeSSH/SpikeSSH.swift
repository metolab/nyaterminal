import CLibSSH2
import Darwin
import Foundation

// Minimal single-threaded libssh2 driver for the spikes: one session, non-blocking mode,
// `poll` on the socket, as the architecture requires. Not product code.

public struct SpikeError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

public func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

/// Explicit connection settings. The private key path is only ever read, never printed.
public struct SpikeTarget {
    public var host: String
    public var port: Int
    public var user: String
    public var keyPath: String

    /// NYA_E2E_HOST, NYA_E2E_PORT, NYA_E2E_USER, NYA_E2E_KEY_PATH, see docs/TESTING.md.
    public static func fromEnvironment() throws -> SpikeTarget {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["NYA_E2E_HOST"], let user = env["NYA_E2E_USER"], let key = env["NYA_E2E_KEY_PATH"] else {
            throw SpikeError("set NYA_E2E_HOST, NYA_E2E_USER, NYA_E2E_KEY_PATH (and NYA_E2E_PORT)")
        }
        return SpikeTarget(host: host, port: Int(env["NYA_E2E_PORT"] ?? "22") ?? 22, user: user, keyPath: key)
    }
}

// MARK: - Dialers

public func dialTCP(host: String, port: Int) throws -> Int32 {
    var hints = addrinfo()
    hints.ai_socktype = SOCK_STREAM
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(port), &hints, &res) == 0, let info = res else {
        throw SpikeError("getaddrinfo failed for \(host)")
    }
    defer { freeaddrinfo(res) }
    let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
    guard fd >= 0 else { throw SpikeError("socket failed") }
    guard connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 else {
        let message = String(cString: strerror(errno))
        close(fd)
        throw SpikeError("connect \(host):\(port): \(message)")
    }
    var one: Int32 = 1
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
    return fd
}

func readExact(_ fd: Int32, _ count: Int) throws -> [UInt8] {
    var buf = [UInt8](repeating: 0, count: count)
    var got = 0
    while got < count {
        let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, count - got) }
        guard n > 0 else { throw SpikeError("socks: short read") }
        got += n
    }
    return buf
}

/// RFC 1928 client: no-auth CONNECT, domain address type. Returns a connected fd.
public func dialSocks5(proxyHost: String, proxyPort: Int, host: String, port: Int) throws -> Int32 {
    let fd = try dialTCP(host: proxyHost, port: proxyPort)
    do {
        guard write(fd, [5, 1, 0] as [UInt8], 3) == 3 else { throw SpikeError("socks: greet write") }
        let hello = try readExact(fd, 2)
        guard hello == [5, 0] else { throw SpikeError("socks: server wants method \(hello)") }
        let name = Array(host.utf8)
        let req: [UInt8] = [5, 1, 0, 3, UInt8(name.count)] + name + [UInt8(port >> 8), UInt8(port & 0xff)]
        guard write(fd, req, req.count) == req.count else { throw SpikeError("socks: connect write") }
        let head = try readExact(fd, 4)
        guard head[1] == 0 else { throw SpikeError("socks: reply code \(head[1])") }
        switch head[3] {
        case 1: _ = try readExact(fd, 4 + 2)
        case 4: _ = try readExact(fd, 16 + 2)
        case 3:
            let len = try readExact(fd, 1)[0]
            _ = try readExact(fd, Int(len) + 2)
        default: throw SpikeError("socks: bad atyp \(head[3])")
        }
    } catch {
        close(fd)
        throw error
    }
    return fd
}

/// A tiny threaded SOCKS5 server for the spikes. Counts accepted CONNECTs.
public final class TinySocks5Server {
    public private(set) var port: Int = 0
    public private(set) var connects: [String] = []
    private var listenFD: Int32 = -1
    private let lock = NSLock()

    public init() throws {
        listenFD = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard ok == 0, listen(listenFD, 8) == 0 else { throw SpikeError("socks server bind") }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(listenFD, $0, &len) }
        }
        port = Int(UInt16(bigEndian: bound.sin_port))
        Thread.detachNewThread { [self] in acceptLoop() }
    }

    private func acceptLoop() {
        while true {
            let client = accept(listenFD, nil, nil)
            guard client >= 0 else { return }
            Thread.detachNewThread { [self] in try? serve(client) }
        }
    }

    private func serve(_ client: Int32) throws {
        let greet = try readExact(client, 2)
        _ = try readExact(client, Int(greet[1]))
        _ = write(client, [5, 0] as [UInt8], 2)
        let head = try readExact(client, 4)
        var host = ""
        switch head[3] {
        case 1: host = try readExact(client, 4).map(String.init).joined(separator: ".")
        case 3:
            let len = try readExact(client, 1)[0]
            host = String(decoding: try readExact(client, Int(len)), as: UTF8.self)
        default: throw SpikeError("atyp")
        }
        let portBytes = try readExact(client, 2)
        let port = Int(portBytes[0]) << 8 | Int(portBytes[1])
        lock.lock(); connects.append("\(host):\(port)"); lock.unlock()
        let upstream = try dialTCP(host: host, port: port)
        _ = write(client, [5, 0, 0, 1, 0, 0, 0, 0, 0, 0] as [UInt8], 10)
        Thread.detachNewThread { TinySocks5Server.splice(client, upstream) }
        TinySocks5Server.splice(upstream, client)
    }

    private static func splice(_ from: Int32, _ to: Int32) {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(from, &buf, buf.count)
            if n <= 0 { break }
            var off = 0
            while off < n {
                let w = buf.withUnsafeBytes { write(to, $0.baseAddress! + off, n - off) }
                if w <= 0 { break }
                off += w
            }
        }
        shutdown(to, SHUT_WR)
    }
}

// MARK: - Session

public final class SSHSession {
    let session: OpaquePointer
    public let fd: Int32
    public var timeout: Double = 15

    public var wouldBlockWaits = 0

    public init(fd: Int32, compress: Bool = false, hostKeyPreference: String? = nil) throws {
        libssh2_init(0)
        guard let s = libssh2_session_init_ex(nil, nil, nil, nil) else { throw SpikeError("session init") }
        session = s
        self.fd = fd
        libssh2_session_set_blocking(s, 0)
        if compress {
            libssh2_session_flag(s, LIBSSH2_FLAG_COMPRESS, 1)
        }
        if let hostKeyPreference {
            libssh2_session_method_pref(s, LIBSSH2_METHOD_HOSTKEY, hostKeyPreference)
        }
    }

    deinit {
        libssh2_session_free(session)
        close(fd)
    }

    public func lastError() -> String {
        var msg: UnsafeMutablePointer<CChar>?
        var len: Int32 = 0
        let code = libssh2_session_last_error(session, &msg, &len, 0)
        return "\(code): \(msg.map { String(cString: $0) } ?? "")"
    }

    /// Waits for whichever direction libssh2 says it is blocked on.
    func waitSocket(deadline: Double) throws {
        let dirs = libssh2_session_block_directions(session)
        var events: Int16 = 0
        if dirs & LIBSSH2_SESSION_BLOCK_INBOUND != 0 { events |= Int16(POLLIN) }
        if dirs & LIBSSH2_SESSION_BLOCK_OUTBOUND != 0 { events |= Int16(POLLOUT) }
        if events == 0 { events = Int16(POLLIN) }
        wouldBlockWaits += 1
        var pfd = pollfd(fd: fd, events: events, revents: 0)
        let ms = Int32(max(0, (deadline - now()) * 1000))
        let r = poll(&pfd, 1, min(ms, 1000))
        if r < 0 && errno != EINTR { throw SpikeError("poll: \(String(cString: strerror(errno)))") }
        if now() > deadline { throw SpikeError("timeout") }
    }

    /// Retries a libssh2 call that returns a status until it stops saying EAGAIN.
    func retry(_ what: String, _ call: () -> Int32) throws {
        let deadline = now() + timeout
        while true {
            let rc = call()
            if rc == LIBSSH2_ERROR_EAGAIN { try waitSocket(deadline: deadline); continue }
            if rc != 0 { throw SpikeError("\(what): \(lastError())") }
            return
        }
    }

    public func handshake() throws { try retry("handshake") { libssh2_session_handshake(session, fd) } }

    public struct Negotiated {
        public let kex, hostKey, cipher, compression, hostKeySHA256: String
    }

    public func negotiated() -> Negotiated {
        func method(_ type: Int32) -> String { libssh2_session_methods(session, type).map { String(cString: $0) } ?? "?" }
        var fingerprint = "?"
        if let hash = libssh2_hostkey_hash(session, LIBSSH2_HOSTKEY_HASH_SHA256) {
            let bytes = hash.withMemoryRebound(to: UInt8.self, capacity: 32) { Data(bytes: $0, count: 32) }
            fingerprint = bytes.base64EncodedString().replacingOccurrences(of: "=", with: "")
        }
        return Negotiated(kex: method(LIBSSH2_METHOD_KEX), hostKey: method(LIBSSH2_METHOD_HOSTKEY),
                          cipher: method(LIBSSH2_METHOD_CRYPT_CS), compression: method(LIBSSH2_METHOD_COMP_CS),
                          hostKeySHA256: fingerprint)
    }

    /// Public key auth from memory. The public half is derived by libssh2 from the private key.
    public func authenticate(user: String, privateKey: Data, passphrase: String? = nil) throws {
        try retry("auth") {
            privateKey.withUnsafeBytes { raw in
                libssh2_userauth_publickey_frommemory(
                    session, user, user.utf8.count, nil, 0,
                    raw.bindMemory(to: CChar.self).baseAddress, privateKey.count, passphrase)
            }
        }
    }

    func openLoop(_ what: String, _ call: () -> OpaquePointer?) throws -> OpaquePointer {
        let deadline = now() + timeout
        while true {
            if let channel = call() { return channel }
            guard libssh2_session_last_errno(session) == LIBSSH2_ERROR_EAGAIN else {
                throw SpikeError("\(what): \(lastError())")
            }
            try waitSocket(deadline: deadline)
        }
    }

    public func openStreamLocal(_ path: String) throws -> SSHChannel {
        let raw = try openLoop("direct-streamlocal") {
            libssh2_channel_direct_streamlocal_ex(session, path, "127.0.0.1", 0)
        }
        return SSHChannel(self, raw)
    }

    public func openExec(_ command: String, pty: (cols: Int32, rows: Int32)? = nil) throws -> SSHChannel {
        let raw = try openLoop("channel open") {
            libssh2_channel_open_ex(session, "session", 7, 2 * 1024 * 1024, 32768, nil, 0)
        }
        if let pty {
            try retry("pty") {
                libssh2_channel_request_pty_ex(raw, "xterm-256color", 14, nil, 0, pty.cols, pty.rows, 0, 0)
            }
        }
        try retry("exec") {
            libssh2_channel_process_startup(raw, "exec", 4, command, UInt32(command.utf8.count))
        }
        return SSHChannel(self, raw)
    }

    public func sendKeepalive() throws -> Int32 {
        var next: Int32 = 0
        try retry("keepalive") { libssh2_keepalive_send(session, &next) }
        return next
    }
}

public final class SSHChannel {
    let owner: SSHSession
    let raw: OpaquePointer
    private var buffer = Data()
    private var closed = false
    public private(set) var stderrText = Data()

    init(_ owner: SSHSession, _ raw: OpaquePointer) {
        self.owner = owner
        self.raw = raw
    }

    deinit { close() }

    public func write(_ data: Data) throws {
        var offset = 0
        let deadline = now() + owner.timeout
        while offset < data.count {
            let n = data.withUnsafeBytes { bytes -> Int in
                let base = bytes.bindMemory(to: CChar.self).baseAddress! + offset
                return libssh2_channel_write_ex(raw, 0, base, data.count - offset)
            }
            if n == LIBSSH2_ERROR_EAGAIN { try owner.waitSocket(deadline: deadline); continue }
            if n < 0 { throw SpikeError("channel write: \(owner.lastError())") }
            offset += n
        }
    }

    public func write(_ string: String) throws { try write(Data(string.utf8)) }

    public var isEOF: Bool { libssh2_channel_eof(raw) != 0 }

    /// Drains whatever is available without waiting. Returns the number of bytes appended.
    @discardableResult public func drain() throws -> Int {
        var total = 0
        var chunk = [CChar](repeating: 0, count: 65536)
        for stream: Int32 in [1, 0] {
            while true {
                let n = libssh2_channel_read_ex(raw, stream, &chunk, chunk.count)
                if n == LIBSSH2_ERROR_EAGAIN || n == 0 { break }
                if n < 0 { throw SpikeError("channel read: \(owner.lastError())") }
                chunk.withUnsafeBytes { bytes in
                    if stream == 0 { buffer.append(contentsOf: bytes.prefix(n)); total += n } else { stderrText.append(contentsOf: bytes.prefix(n)) }
                }
            }
        }
        return total
    }

    /// Next `\n`-terminated line without the newline, nil at EOF or timeout.
    public func readLine(timeout: Double) throws -> Data? {
        let deadline = now() + timeout
        while true {
            if let nl = buffer.firstIndex(of: 10) {
                let line = buffer[buffer.startIndex..<nl]
                buffer = Data(buffer[(nl + 1)...])
                return Data(line)
            }
            let got = try drain()
            if got > 0 { continue }
            if isEOF { return nil }
            if now() > deadline { return nil }
            var pfd = pollfd(fd: owner.fd, events: Int16(POLLIN), revents: 0)
            _ = poll(&pfd, 1, Int32(max(1, min(200, (deadline - now()) * 1000))))
        }
    }

    /// Everything until EOF or timeout.
    public func readAll(timeout: Double) throws -> Data {
        let deadline = now() + timeout
        while now() < deadline {
            let got = try drain()
            if got == 0 {
                if isEOF { break }
                var pfd = pollfd(fd: owner.fd, events: Int16(POLLIN), revents: 0)
                _ = poll(&pfd, 1, 100)
            }
        }
        let out = buffer
        buffer = Data()
        return out
    }

    public func takeBuffered() -> Data { let out = buffer; buffer = Data(); return out }

    public func requestPTYSize(cols: Int32, rows: Int32) throws {
        try owner.retry("pty size") { libssh2_channel_request_pty_size_ex(raw, cols, rows, 0, 0) }
    }

    public func sendEOF() throws { try owner.retry("eof") { libssh2_channel_send_eof(raw) } }

    public func exitStatus() -> Int32 { libssh2_channel_get_exit_status(raw) }

    public func close() {
        guard !closed else { return }
        closed = true
        let deadline = now() + 3
        while libssh2_channel_close(raw) == LIBSSH2_ERROR_EAGAIN, now() < deadline {
            try? owner.waitSocket(deadline: deadline)
        }
        while libssh2_channel_free(raw) == LIBSSH2_ERROR_EAGAIN, now() < deadline {
            try? owner.waitSocket(deadline: deadline)
        }
    }
}

public func connectSession(fd: Int32, target: SpikeTarget, compress: Bool = false) throws -> SSHSession {
    let session = try SSHSession(fd: fd, compress: compress)
    try session.handshake()
    let key = try Data(contentsOf: URL(fileURLWithPath: (target.keyPath as NSString).expandingTildeInPath))
    try session.authenticate(user: target.user, privateKey: key)
    return session
}

public func percentiles(_ values: [Double]) -> String {
    guard !values.isEmpty else { return "n=0" }
    let s = values.sorted()
    func p(_ q: Double) -> Double { s[min(s.count - 1, Int(Double(s.count) * q))] * 1000 }
    return String(format: "n=%d min=%.1fms p50=%.1fms p95=%.1fms max=%.1fms", s.count, s[0] * 1000, p(0.5), p(0.95), s[s.count - 1] * 1000)
}

public enum SSHSessionVersion {
    public static var string: String { libssh2_version(0).map { String(cString: $0) } ?? "?" }
}

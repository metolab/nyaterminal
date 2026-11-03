import Darwin
import Foundation

/// A small in-process SOCKS5 server, also usable as a controllable relay in front of sshd.
final class Socks5TestServer: @unchecked Sendable {
    struct Credentials: Sendable {
        let username: String
        let password: String
    }

    private let core: Socks5Core
    var port: UInt16 { core.port }

    init(credentials: Credentials? = nil, port: UInt16 = 0) throws {
        core = try Socks5Core(credentials: credentials, port: port)
    }

    deinit {
        core.stop()
    }

    func stop() { core.stop() }
    func freeze() { core.freeze() }
    func refuseConnects(withCode code: UInt8) { core.refuseConnects(withCode: code) }
    var targets: [String] { core.targets }
    var threadNamePrefix: String { core.threadNamePrefix }
}

private final class Socks5Core: @unchecked Sendable {
    typealias Credentials = Socks5TestServer.Credentials

    let port: UInt16
    private var threads: ServerThreads?
    private let credentials: Credentials?
    private let lock = NSLock()
    private var active: Set<Int32> = []
    private var frozen = false
    private var stopped = false
    private var connectedTargets: [String] = []
    private var failConnectCode: UInt8?

    init(credentials: Credentials? = nil, port: UInt16 = 0) throws {
        let (listener, boundPort) = try TestSockets.listen(port: port)
        self.port = boundPort
        self.credentials = credentials
        threads = ServerThreads(listener: listener, name: "socks-\(boundPort)") { [self] client in serve(client) }
    }

    var threadNamePrefix: String { threads?.namePrefix ?? "" }

    /// Stops accepting and cuts everything, which looks like the proxy dying. Joins all its threads.
    func stop() {
        lock.lock()
        stopped = true
        // Under the lock: one that `untrackAndClose` takes out is closed only after, so none of these can have been reused.
        active.forEach { shutdown($0, SHUT_RDWR) }
        lock.unlock()
        threads?.stop()
    }

    /// Everything keeps its connection, and no byte goes through in either direction any more.
    /// That is a network black hole: TCP stays up, the peer simply never answers.
    func freeze() {
        lock.lock()
        frozen = true
        lock.unlock()
    }

    func refuseConnects(withCode code: UInt8) {
        lock.lock()
        failConnectCode = code
        lock.unlock()
    }

    var targets: [String] {
        lock.lock()
        defer { lock.unlock() }
        return connectedTargets
    }

    private var isFrozen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return frozen
    }

    private func track(_ fd: Int32) {
        lock.lock()
        active.insert(fd)
        lock.unlock()
    }

    private func untrackAndClose(_ fd: Int32) {
        lock.lock()
        active.remove(fd)
        lock.unlock()
        close(fd)
    }

    /// `ServerThreads` owns and closes `client`.
    private func serve(_ client: Int32) {
        guard negotiate(client), let upstream = connectUpstream(client) else { return }
        track(upstream)
        defer { untrackAndClose(upstream) }
        relay(client, upstream)
    }

    private func negotiate(_ client: Int32) -> Bool {
        guard let greeting = readExactly(client, 2), greeting[0] == 5,
              let methods = readExactly(client, Int(greeting[1])) else { return false }
        guard let credentials else {
            _ = writeAll(client, [5, 0])
            return true
        }
        guard methods.contains(2) else {
            _ = writeAll(client, [5, 0xFF])
            return false
        }
        _ = writeAll(client, [5, 2])
        guard let head = readExactly(client, 2), let name = readExactly(client, Int(head[1])),
              let length = readExactly(client, 1), let secret = readExactly(client, Int(length[0])) else { return false }
        let good = String(decoding: name, as: UTF8.self) == credentials.username
            && String(decoding: secret, as: UTF8.self) == credentials.password
        _ = writeAll(client, [1, good ? 0 : 1])
        return good
    }

    private func connectUpstream(_ client: Int32) -> Int32? {
        guard let head = readExactly(client, 4), head[0] == 5, head[1] == 1 else { return nil }
        var host = ""
        switch head[3] {
        case 1:
            guard let bytes = readExactly(client, 4) else { return nil }
            host = bytes.map(String.init).joined(separator: ".")
        case 3:
            guard let length = readExactly(client, 1), let name = readExactly(client, Int(length[0])) else { return nil }
            host = String(decoding: name, as: UTF8.self)
        default:
            return nil
        }
        guard let portBytes = readExactly(client, 2) else { return nil }
        let port = UInt16(portBytes[0]) << 8 | UInt16(portBytes[1])
        lock.lock()
        connectedTargets.append("\(host):\(port)")
        let refusal = failConnectCode
        lock.unlock()
        if let refusal {
            _ = writeAll(client, [5, refusal, 0, 1, 0, 0, 0, 0, 0, 0])
            return nil
        }
        guard (host == "127.0.0.1" || host == "localhost"), let upstream = TestSockets.connectTo(port: port) else {
            _ = writeAll(client, [5, 5, 0, 1, 0, 0, 0, 0, 0, 0])
            return nil
        }
        _ = writeAll(client, [5, 0, 0, 1, 0, 0, 0, 0, 0, 0])
        return upstream
    }

    private func relay(_ first: Int32, _ second: Int32) {
        var buffer = [UInt8](repeating: 0, count: 65536)
        var fds = [pollfd(fd: first, events: Int16(POLLIN), revents: 0), pollfd(fd: second, events: Int16(POLLIN), revents: 0)]
        while true {
            if isFrozen {
                usleep(50_000)
                lock.lock()
                let isStopped = stopped
                lock.unlock()
                if isStopped { return }
                continue
            }
            guard poll(&fds, 2, 100) >= 0 else { return }
            for index in 0..<2 where fds[index].revents != 0 {
                let got = read(fds[index].fd, &buffer, buffer.count)
                if got <= 0 { return }
                if !writeAll(fds[1 - index].fd, Array(buffer[..<got])) { return }
            }
        }
    }

    private func readExactly(_ fd: Int32, _ count: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            let got = bytes.withUnsafeMutableBytes { read(fd, $0.baseAddress! + offset, count - offset) }
            guard got > 0 else { return nil }
            offset += got
        }
        return bytes
    }

    private func writeAll(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let sent = bytes.withUnsafeBytes { write(fd, $0.baseAddress! + offset, bytes.count - offset) }
            guard sent > 0 else { return false }
            offset += sent
        }
        return true
    }
}

/// A Unix socket on this machine that echoes back what it reads.
final class UnixEchoServer: @unchecked Sendable {
    let path: String
    private var threads: ServerThreads?

    init() throws {
        path = "/tmp/nya-echo-\(UUID().uuidString.prefix(8)).sock"
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutableBytes(of: &address.sun_path) { raw in
            path.utf8CString.withUnsafeBytes { raw.copyMemory(from: $0) }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(listener, 64) == 0 else {
            close(listener)
            throw ShellFailure(status: errno, output: "unix listen")
        }
        threads = ServerThreads(listener: listener, name: "echo-\(path.suffix(13))") { Self.echo($0) }
    }

    deinit {
        threads?.stop()
        unlink(path)
    }

    var threadNamePrefix: String { threads?.namePrefix ?? "" }

    private static func echo(_ client: Int32) {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let got = read(client, &buffer, buffer.count)
            if got <= 0 { return }
            var offset = 0
            while offset < got {
                let sent = buffer.withUnsafeBytes { write(client, $0.baseAddress! + offset, got - offset) }
                if sent <= 0 { return }
                offset += sent
            }
        }
    }
}

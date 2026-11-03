import Darwin
import Foundation
@testable import SSHKit
import Testing

@Suite(.timeLimit(.minutes(3))) struct Socks5CodecTests {
    @Test func greetings() {
        #expect(Socks5Codec.greeting(hasCredentials: false) == [5, 1, 0])
        #expect(Socks5Codec.greeting(hasCredentials: true) == [5, 2, 0, 2])
    }

    @Test func passwordRequest() throws {
        #expect(try Socks5Codec.passwordRequest(username: "ab", password: "c") == [1, 2, 97, 98, 1, 99])
    }

    @Test func passwordRequestLimits() {
        let long = String(repeating: "x", count: 256)
        #expect(throws: SSHError.self) { try Socks5Codec.passwordRequest(username: long, password: "x") }
        #expect(throws: SSHError.self) { try Socks5Codec.passwordRequest(username: "x", password: long) }
        #expect(throws: SSHError.self) { try Socks5Codec.passwordRequest(username: "", password: "x") }
    }

    @Test func connectRequests() throws {
        #expect(try Socks5Codec.connectRequest(host: "127.0.0.1", port: 22) == [5, 1, 0, 1, 127, 0, 0, 1, 0, 22])
        #expect(try Socks5Codec.connectRequest(host: "a.b", port: 0x1234) == [5, 1, 0, 3, 3, 97, 46, 98, 0x12, 0x34])
        let v6 = try Socks5Codec.connectRequest(host: "::1", port: 1)
        #expect(v6.count == 4 + 16 + 2)
        #expect(v6[3] == 4)
        #expect(v6[19] == 1)
    }

    @Test func connectRequestRejectsLongNames() {
        #expect(throws: SSHError.self) {
            try Socks5Codec.connectRequest(host: String(repeating: "x", count: 256), port: 1)
        }
    }

    @Test func replyParsing() throws {
        #expect(try Socks5Codec.replyRemainder(header: [5, 0, 0, 1]) { 0 } == 6)
        #expect(try Socks5Codec.replyRemainder(header: [5, 0, 0, 4]) { 0 } == 18)
        #expect(try Socks5Codec.replyRemainder(header: [5, 0, 0, 3]) { 7 } == 9)
        #expect(throws: SSHError.proxyFailure(.connectRejected(code: 5))) {
            try Socks5Codec.replyRemainder(header: [5, 5, 0, 1]) { 0 }
        }
        #expect(throws: SSHError.self) { try Socks5Codec.replyRemainder(header: [4, 0, 0, 1]) { 0 } }
        #expect(throws: SSHError.self) { try Socks5Codec.replyRemainder(header: [5, 0, 0, 9]) { 0 } }
    }
}

@Suite(.timeLimit(.minutes(3))) struct DirectDialerTests {
    @Test func connectsAndReturnsANonBlockingSocket() async throws {
        let (listener, port) = try TestSockets.listen()
        defer { close(listener) }
        let socket = try await DirectDialer().dial(host: "127.0.0.1", port: port, timeout: .seconds(5))
        let fd = try #require(socket.take())
        defer { close(fd) }
        #expect(fcntl(fd, F_GETFL) & O_NONBLOCK != 0)
        #expect(socket.take() == nil)
    }

    @Test func resolvesNames() async throws {
        let (listener, port) = try TestSockets.listen()
        defer { close(listener) }
        let socket = try await DirectDialer().dial(host: "localhost", port: port, timeout: .seconds(5))
        let fd = try #require(socket.take())
        close(fd)
    }

    @Test func refusedConnectionIsNetworkUnreachable() async throws {
        let port = try TestSockets.freePort()
        let error = await sshError {
            _ = try await DirectDialer().dial(host: "127.0.0.1", port: port, timeout: .seconds(5))
        }
        guard case .networkUnreachable = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
    }

    /// A network with a resolving proxy may answer for any name, in which case the dial succeeds.
    @Test func unknownNameIsNetworkUnreachable() async {
        let host = "no-such-host.invalid"
        guard let socket = await dialOutcome(host: host, port: 22, timeout: .seconds(10)) else { return }
        _ = socket.take().map(close)
    }

    /// Returns the socket on success. Any failure has to be one of the typed network failures.
    private func dialOutcome(host: String, port: UInt16, timeout: Duration) async -> ConnectedSocket? {
        do {
            return try await DirectDialer().dial(host: host, port: port, timeout: timeout)
        } catch SSHError.networkUnreachable, SSHError.connectTimedOut {
            return nil
        } catch {
            Issue.record("got \(error)")
            return nil
        }
    }

    @Test func saturatedListenerTimesOutOnTime() async throws {
        let saturated = try SaturatedListener()
        let start = ContinuousClock.now
        let error = await sshError {
            _ = try await DirectDialer().dial(host: "127.0.0.1", port: saturated.port, timeout: .milliseconds(400))
        }
        #expect(ContinuousClock.now - start < .seconds(5))
        guard case .connectTimedOut = error else {
            Issue.record("got \(String(describing: error)) after \(ContinuousClock.now - start)")
            return
        }
    }

    @Test func cancellationStopsADial() async throws {
        let saturated = try SaturatedListener()
        let start = ContinuousClock.now
        let task = Task {
            try await DirectDialer().dial(host: "127.0.0.1", port: saturated.port, timeout: .seconds(30))
        }
        try? await Task.sleep(for: .milliseconds(100))
        task.cancel()
        let result = await task.result
        #expect(ContinuousClock.now - start < .seconds(5))
        guard case .failure(let error) = result, case SSHError.cancelled? = error as? SSHError else {
            Issue.record("got \(result)")
            return
        }
    }

    @Test func interleavingAlternatesFamilies() {
        func address(_ family: Int32, _ tag: UInt8) -> ResolvedAddress {
            ResolvedAddress(family: family, storage: Data([tag]))
        }
        let list = [address(AF_INET6, 1), address(AF_INET6, 2), address(AF_INET, 3), address(AF_INET, 4), address(AF_INET6, 5)]
        let merged = AddressResolver.interleaved(list).map { $0.storage.first ?? 0 }
        #expect(merged == [1, 3, 2, 4, 5])
    }
}

@Suite(.timeLimit(.minutes(3))) struct Socks5DialerTests {
    @Test func noAuthConnect() async throws {
        let proxy = try Socks5TestServer()
        let (listener, port) = try TestSockets.listen()
        defer { close(listener) }
        let dialer = Socks5Dialer(proxyHost: "127.0.0.1", proxyPort: proxy.port)
        let socket = try await dialer.dial(host: "127.0.0.1", port: port, timeout: .seconds(5))
        _ = socket.take().map(close)
        #expect(proxy.targets == ["127.0.0.1:\(port)"])
    }

    @Test func namesAreSentToTheProxy() async throws {
        let proxy = try Socks5TestServer()
        let (listener, port) = try TestSockets.listen()
        defer { close(listener) }
        let dialer = Socks5Dialer(proxyHost: "127.0.0.1", proxyPort: proxy.port)
        let socket = try await dialer.dial(host: "localhost", port: port, timeout: .seconds(5))
        _ = socket.take().map(close)
        #expect(proxy.targets == ["localhost:\(port)"])
    }

    @Test func credentialsAreChecked() async throws {
        let proxy = try Socks5TestServer(credentials: .init(username: "user", password: "pass"))
        let (listener, port) = try TestSockets.listen()
        defer { close(listener) }
        let good = Socks5Dialer(
            proxyHost: "127.0.0.1", proxyPort: proxy.port, credentials: .init(username: "user", password: "pass")
        )
        let socket = try await good.dial(host: "127.0.0.1", port: port, timeout: .seconds(5))
        _ = socket.take().map(close)

        let bad = Socks5Dialer(
            proxyHost: "127.0.0.1", proxyPort: proxy.port, credentials: .init(username: "user", password: "nope")
        )
        #expect(await sshError { _ = try await bad.dial(host: "127.0.0.1", port: port, timeout: .seconds(5)) }
            == .proxyFailure(.authenticationRejected))

        let none = Socks5Dialer(proxyHost: "127.0.0.1", proxyPort: proxy.port)
        #expect(await sshError { _ = try await none.dial(host: "127.0.0.1", port: port, timeout: .seconds(5)) }
            == .proxyFailure(.authenticationRequired))
    }

    @Test func deadProxyIsAProxyFailure() async throws {
        let port = try TestSockets.freePort()
        let dialer = Socks5Dialer(proxyHost: "127.0.0.1", proxyPort: port)
        let error = await sshError { _ = try await dialer.dial(host: "127.0.0.1", port: 22, timeout: .seconds(5)) }
        guard case .proxyFailure(.unreachable) = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
    }

    @Test func proxyThatCannotReachTheHostReportsItsCode() async throws {
        let proxy = try Socks5TestServer()
        proxy.refuseConnects(withCode: 4)
        let dialer = Socks5Dialer(proxyHost: "127.0.0.1", proxyPort: proxy.port)
        #expect(await sshError { _ = try await dialer.dial(host: "127.0.0.1", port: 22, timeout: .seconds(5)) }
            == .proxyFailure(.connectRejected(code: 4)))
    }

    @Test func silentProxyTimesOut() async throws {
        let (listener, port) = try TestSockets.listen()
        defer { close(listener) }
        let dialer = Socks5Dialer(proxyHost: "127.0.0.1", proxyPort: port)
        #expect(await sshError { _ = try await dialer.dial(host: "127.0.0.1", port: 22, timeout: .milliseconds(300)) }
            == .proxyFailure(.timedOut))
    }

    @Test func notASocksServer() async throws {
        let (listener, port) = try TestSockets.listen()
        defer { close(listener) }
        Thread.detachNewThread {
            let client = accept(listener, nil, nil)
            guard client >= 0 else { return }
            // The dialer may have given up already, and a SIGPIPE would end the whole test process.
            var enabled: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
            _ = "HTTP/1.1 400 Bad\r\n\r\n".withCString { write(client, $0, 19) }
            usleep(200_000)
            close(client)
        }
        let dialer = Socks5Dialer(proxyHost: "127.0.0.1", proxyPort: port)
        let error = await sshError { _ = try await dialer.dial(host: "127.0.0.1", port: 22, timeout: .seconds(3)) }
        guard case .proxyFailure(.malformedReply) = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
    }

    @Test func descriptionHidesThePassword() {
        let credentials = Socks5Dialer.Credentials(username: "u", password: "hunter2")
        #expect(!"\(credentials)".contains("hunter2"))
    }
}

/// A listener whose accept queue is full, so further connects stay in progress.
final class SaturatedListener: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    private var fillers: [Int32] = []

    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = TestSockets.loopback(port: 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, length) }
        }
        Darwin.listen(descriptor, 1)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(descriptor, $0, &length) }
        }
        listener = descriptor
        port = UInt16(bigEndian: address.sin_port)
        // Connect until a new socket stays in progress, which proves the queue is full.
        for _ in 0..<512 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            var target = TestSockets.loopback(port: port)
            _ = withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            fillers.append(fd)
            var entry = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            if poll(&entry, 1, 100) == 0 { return }
        }
        throw ShellFailure(status: -1, output: "cannot saturate a listener here")
    }

    deinit {
        fillers.forEach { close($0) }
        close(listener)
    }
}

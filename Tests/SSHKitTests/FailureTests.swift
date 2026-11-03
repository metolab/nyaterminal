import Darwin
import Foundation
@testable import SSHKit
import Testing

@Suite(.enabled(if: SshdFixture.isAvailable), .timeLimit(.minutes(3)))
struct PeerFailureTests {
    /// Every stream on a connection must end when the peer goes away, with bytes already received
    /// still delivered first.
    @Test func killingSshdEndsEveryStream() async throws {
        let fixture = try SshdFixture()
        let echo = try UnixEchoServer()
        let connection = try await fixture.connect()
        let quiet = try await connection.exec("sleep 60")
        let busy = try await connection.exec("yes")
        let socket = try await connection.openUnixSocket(echo.path)
        let sftp = try await connection.openSFTP()
        let exitWait = Task { try await quiet.exitStatus() }
        let quietRead = Task { try await quiet.read() }
        let socketRead = Task { try await socket.read() }
        let busyRead = Task {
            while try await busy.read() != nil {}
        }
        try await Task.sleep(for: .milliseconds(300))

        fixture.kill()

        for task in [quietRead, socketRead] {
            let error = await sshError { _ = try await withTimeout(.seconds(20), "read") { try await task.value } }
            #expect(isDisconnected(error), "got \(String(describing: error))")
        }
        #expect(isDisconnected(await sshError { try await withTimeout(.seconds(20)) { try await busyRead.value } }))
        #expect(isDisconnected(await sshError { _ = try await withTimeout(.seconds(20)) { try await exitWait.value } }))

        let reason = try await withTimeout(.seconds(20)) { await connection.waitUntilClosed() }
        #expect(isDisconnected(reason))
        #expect(!connection.isAlive)

        // Whatever comes later gets an answer too, and not a hang.
        #expect(isDisconnected(await sshError { _ = try await connection.exec("true") }))
        #expect(isDisconnected(await sshError { _ = try await connection.openUnixSocket(echo.path) }))
        #expect(isDisconnected(await sshError { _ = try await sftp.stat("/") }))
        #expect(await sshError { try await quiet.write(Data([1])) } != nil)
    }

    @Test func bytesAlreadyReceivedComeBeforeTheError() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        let channel = try await connection.exec("printf hello; sleep 60")
        var collected = Data()
        while collected.count < 5 {
            collected.append(try await channel.read() ?? Data())
        }
        #expect(String(decoding: collected, as: UTF8.self).hasSuffix("hello"))
        fixture.kill()
        let error = await sshError { _ = try await withTimeout(.seconds(20)) { try await channel.read() } }
        #expect(isDisconnected(error))
    }

    /// The peer vanishes without a FIN, so only keepalive can notice.
    @Test func blackHoledPeerIsDetectedWithinTheBound() async throws {
        let fixture = try SshdFixture()
        let relay = try Socks5TestServer()
        let keepalive = SSHKeepalive(interval: .seconds(2), maxMissed: 1)
        let configuration = try fixture.configuration(
            dialer: Socks5Dialer(proxyHost: "127.0.0.1", proxyPort: relay.port), keepalive: keepalive
        )
        let connection = try await SSHConnection.connect(configuration)
        let channel = try await connection.exec("sleep 60")
        let reading = Task { try await channel.read() }
        relay.freeze()

        let start = ContinuousClock.now
        let reason = try await withTimeout(.seconds(20)) { await connection.waitUntilClosed() }
        let elapsed = ContinuousClock.now - start
        guard case .disconnected(.keepaliveTimeout, _) = reason else {
            Issue.record("got \(reason)")
            return
        }
        #expect(elapsed >= .seconds(2))
        #expect(elapsed <= keepalive.detectionBound + .seconds(2))
        guard case .disconnected(.keepaliveTimeout, _)? = await sshError({ _ = try await reading.value }) else {
            Issue.record("the stream did not get the keepalive error")
            return
        }
    }

    /// A healthy peer that is merely quiet stays connected through several probe intervals.
    @Test func aQuietHealthyPeerSurvivesKeepalive() async throws {
        let fixture = try SshdFixture()
        let configuration = try fixture.configuration(keepalive: SSHKeepalive(interval: .seconds(2), maxMissed: 1))
        let connection = try await SSHConnection.connect(configuration)
        let channel = try await connection.exec("sleep 60")
        try await Task.sleep(for: .seconds(7))
        #expect(connection.isAlive)
        #expect(connection.channelCount == 1)
        await channel.close()
        await connection.close()
    }

    @Test func aQuietPeerWithNoChannelsSurvivesToo() async throws {
        let fixture = try SshdFixture()
        let configuration = try fixture.configuration(keepalive: SSHKeepalive(interval: .seconds(2), maxMissed: 1))
        let connection = try await SSHConnection.connect(configuration)
        try await Task.sleep(for: .seconds(7))
        #expect(connection.isAlive)
        #expect(try await connection.capture("echo still here").code == 0)
        await connection.close()
    }

    /// With no channel open nothing reads the socket, and the peer's close must still be seen.
    @Test func killingSshdIsNoticedWithNoChannels() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        fixture.kill()
        let reason = try await withTimeout(.seconds(10)) { await connection.waitUntilClosed() }
        #expect(isDisconnected(reason))
    }

    /// Server-side keepalive traffic with no channels open must be answered, or sshd disconnects.
    @Test func serverKeepaliveIsAnsweredWhileIdle() async throws {
        let fixture = try SshdFixture(options: .init(extraConfig: ["ClientAliveInterval 1", "ClientAliveCountMax 2"]))
        let connection = try await SSHConnection.connect(try fixture.configuration(keepalive: .off))
        try await Task.sleep(for: .seconds(5))
        #expect(connection.isAlive)
        #expect(try await connection.capture("echo ok").code == 0)
        await connection.close()
    }

    @Test func aPeerDroppingDuringTheHandshakeIsDisconnected() async throws {
        let (listener, port) = try TestSockets.listen()
        defer { close(listener) }
        Thread.detachNewThread {
            let client = accept(listener, nil, nil)
            if client >= 0 { close(client) }
        }
        let configuration = SSHConfiguration(
            host: "127.0.0.1", port: port, user: "x", authentication: .password("y"), hostKeyVerifier: AcceptAnyHostKey()
        )
        let error = await sshError { _ = try await withTimeout(.seconds(10)) { try await SSHConnection.connect(configuration) } }
        #expect(isDisconnected(error), "got \(String(describing: error))")
    }

    @Test func aSilentServerTimesOutInTheHandshake() async throws {
        let (listener, port) = try TestSockets.listen()
        defer { close(listener) }
        var configuration = SSHConfiguration(
            host: "127.0.0.1", port: port, user: "x", authentication: .password("y"), hostKeyVerifier: AcceptAnyHostKey()
        )
        configuration.handshakeTimeout = .milliseconds(500)
        let settings = configuration
        let error = await sshError { _ = try await withTimeout(.seconds(10)) { try await SSHConnection.connect(settings) } }
        guard case .timedOut = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
    }

    @Test func aServerWithOnlyLegacyAlgorithmsIsRefused() async throws {
        let fixture = try SshdFixture(options: .init(extraConfig: ["Ciphers aes128-cbc", "MACs hmac-sha1"]))
        let configuration = try fixture.configuration()
        let error = await sshError { _ = try await SSHConnection.connect(configuration) }
        #expect(error != nil)
        if case .authenticationFailed = error { Issue.record("should fail before authenticating") }
    }
}

func isDisconnected(_ error: SSHError?) -> Bool {
    if case .disconnected = error { return true }
    return false
}

@Suite(.enabled(if: SshdFixture.isAvailable), .timeLimit(.minutes(3)))
struct ProxyConnectionTests {
    @Test func connectsThroughASocksProxy() async throws {
        let fixture = try SshdFixture()
        let proxy = try Socks5TestServer()
        let configuration = try fixture.configuration(dialer: Socks5Dialer(proxyHost: "127.0.0.1", proxyPort: proxy.port))
        let connection = try await SSHConnection.connect(configuration)
        #expect(try await connection.capture("echo via proxy").output.hasSuffix("via proxy\n"))
        #expect(proxy.targets == ["127.0.0.1:\(fixture.port)"])
        await connection.close()
    }

    @Test func connectsThroughAnAuthenticatedProxy() async throws {
        let fixture = try SshdFixture()
        let proxy = try Socks5TestServer(credentials: .init(username: "u", password: "p"))
        let dialer = Socks5Dialer(proxyHost: "127.0.0.1", proxyPort: proxy.port, credentials: .init(username: "u", password: "p"))
        let connection = try await SSHConnection.connect(try fixture.configuration(dialer: dialer))
        #expect(try await connection.capture("echo ok").code == 0)
        await connection.close()
    }

    @Test func wrongProxyPasswordIsAProxyFailureNotAuthFailure() async throws {
        let fixture = try SshdFixture()
        let proxy = try Socks5TestServer(credentials: .init(username: "u", password: "p"))
        let dialer = Socks5Dialer(proxyHost: "127.0.0.1", proxyPort: proxy.port, credentials: .init(username: "u", password: "x"))
        let configuration = try fixture.configuration(dialer: dialer)
        #expect(await sshError { _ = try await SSHConnection.connect(configuration) } == .proxyFailure(.authenticationRejected))
    }

    @Test func deadProxy() async throws {
        let fixture = try SshdFixture()
        let port = try TestSockets.freePort()
        let configuration = try fixture.configuration(dialer: Socks5Dialer(proxyHost: "127.0.0.1", proxyPort: port))
        let error = await sshError { _ = try await SSHConnection.connect(configuration) }
        guard case .proxyFailure(.unreachable) = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
    }

    @Test func proxyDyingMidStreamEndsTheConnection() async throws {
        let fixture = try SshdFixture()
        let proxy = try Socks5TestServer()
        let configuration = try fixture.configuration(dialer: Socks5Dialer(proxyHost: "127.0.0.1", proxyPort: proxy.port))
        let connection = try await SSHConnection.connect(configuration)
        let channel = try await connection.exec("sleep 60")
        let reading = Task { try await channel.read() }
        try await Task.sleep(for: .milliseconds(100))
        proxy.stop()
        #expect(isDisconnected(await sshError { _ = try await withTimeout(.seconds(10)) { try await reading.value } }))
    }
}

/// Cancellation and leaks, each measured for this test's own port so parallel tests do not matter.
@Suite(.enabled(if: SshdFixture.isAvailable), .timeLimit(.minutes(3)))
struct CancellationAndLeakTests {
    private func engineThreads(_ fixture: SshdFixture) -> Int {
        ThreadCPU.threadCount(namePrefix: "nya-ssh 127.0.0.1:\(fixture.port)")
    }

    private func expectClean(_ fixture: SshdFixture, sourceLocation: SourceLocation = #_sourceLocation) async {
        let clean = await eventually(.seconds(10)) {
            engineThreads(fixture) == 0 && Descriptors.socketCount(peerPort: fixture.port) == 0
        }
        #expect(clean, "threads \(engineThreads(fixture)), sockets \(Descriptors.socketCount(peerPort: fixture.port))",
                sourceLocation: sourceLocation)
    }

    /// Each connection's own descriptors: its socket, counted by the fixture's port, and its engine's wake pipe, which `Waker` closes
    /// when it goes, so its going is the check. A count over the whole process once went from 53 to 126 with other suites running
    /// beside this one, which said nothing about this one. Pipes and sockets have no inode on macOS to tell one from a reused number.
    @Test func connectionsLeaveNoThreadsOrSockets() async throws {
        let fixture = try SshdFixture()
        var wakers: [WeakWaker] = []
        for _ in 0..<25 {
            let connection = try await fixture.connect()
            wakers.append(WeakWaker(connection.engine.waker))
            let channel = try await connection.exec("echo x")
            _ = try await channel.readAll()
            await connection.close()
            #expect(!connection.isAlive)
        }
        await expectClean(fixture)
        let owned = wakers
        let released = await eventually(.seconds(10)) { owned.allSatisfy { $0.value == nil } }
        #expect(released, "wake pipes still open: \(owned.filter { $0.value != nil }.count) of \(owned.count)")
    }

    @Test func droppingAConnectionWithoutClosingItCleansUp() async throws {
        let fixture = try SshdFixture()
        do {
            let connection = try await fixture.connect()
            _ = try await connection.exec("sleep 60")
        }
        await expectClean(fixture)
    }

    @Test func cancellingConnectAtEveryStageLeavesNothing() async throws {
        let fixture = try SshdFixture()
        for delay in stride(from: 0, through: 60, by: 4) {
            let configuration = try fixture.configuration()
            let task = Task { try await SSHConnection.connect(configuration) }
            try await Task.sleep(for: .milliseconds(delay))
            task.cancel()
            switch await task.result {
            case .success(let connection):
                await connection.close()
            case .failure(let error):
                #expect(error is SSHError, "got \(error)")
            }
        }
        await expectClean(fixture)
    }

    @Test func cancellingAWaitingOpenCleansUpTheLateChannel() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        for _ in 0..<20 {
            let task = Task { try await connection.exec("sleep 60") }
            task.cancel()
            _ = await task.result
        }
        #expect(await eventually { connection.channelCount == 0 })
        #expect(try await connection.capture("echo ok").code == 0)
        await connection.close()
    }

    @Test func cancellingATransferMidwayLeavesTheConnectionUsable() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        let channel = try await connection.exec("cat")
        let writer = Task {
            var pattern = PatternBytes(seed: 5)
            while true { try await channel.write(pattern.next(1 << 20)) }
        }
        try await Task.sleep(for: .milliseconds(200))
        writer.cancel()
        _ = await writer.result
        await channel.close()
        #expect(connection.channelCount == 0)
        #expect(try await connection.capture("echo ok").code == 0)
        await connection.close()
        await expectClean(fixture)
    }

    @Test func closingUnderLoadTerminatesEveryone() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        let readers = try await withThrowingTaskGroup(of: SSHChannel.self) { group in
            for _ in 0..<6 { group.addTask { try await connection.exec("yes") } }
            var channels: [SSHChannel] = []
            for try await channel in group { channels.append(channel) }
            return channels
        }
        let tasks = readers.map { channel in
            Task { while try await channel.read() != nil {} }
        }
        try await Task.sleep(for: .milliseconds(200))
        await connection.close()
        for task in tasks {
            await #expect(throws: SSHError.self) { try await withTimeout(.seconds(10)) { try await task.value } }
        }
        await expectClean(fixture)
    }

    @Test func aDeadPeerLeavesNothingEither() async throws {
        let fixture = try SshdFixture()
        for _ in 0..<5 {
            _ = try await fixture.connect().exec("sleep 60")
        }
        let port = fixture.port
        fixture.kill()
        let clean = await eventually(.seconds(10)) {
            ThreadCPU.threadCount(namePrefix: "nya-ssh 127.0.0.1:\(port)") == 0
                && Descriptors.socketCount(peerPort: port) == 0
        }
        #expect(clean)
    }
}

/// The test helpers themselves. A hang or thread leak here cost a stalled run once, so it stays checked.
@Suite(.timeLimit(.minutes(3)))
struct TestHelperLifetimeTests {
    private func threadsGone(_ prefix: String) async -> Bool {
        #expect(!prefix.isEmpty)
        return await eventually(.seconds(5)) { ThreadCPU.threadCount(namePrefix: prefix) == 0 }
    }

    @Test func miniServerJoinsItsThreadsWithAClientConnected() async throws {
        var server: MiniSSHServer? = try MiniSSHServer()
        let prefix = server?.threadNamePrefix ?? ""
        let client = TestSockets.connectTo(port: server?.port ?? 0)
        defer { client.map { _ = close($0) } }
        #expect(await eventually { ThreadCPU.threadCount(namePrefix: prefix) >= 1 })
        server = nil
        #expect(await threadsGone(prefix))
    }

    @Test func socksServerJoinsItsThreadsWithAClientConnected() async throws {
        var server: Socks5TestServer? = try Socks5TestServer()
        let prefix = server?.threadNamePrefix ?? ""
        let client = TestSockets.connectTo(port: server?.port ?? 0)
        defer { client.map { _ = close($0) } }
        server?.freeze()
        server = nil
        #expect(await threadsGone(prefix))
    }

    @Test func echoServerJoinsItsThreadsAndRemovesItsSocket() async throws {
        var server: UnixEchoServer? = try UnixEchoServer()
        let prefix = server?.threadNamePrefix ?? ""
        let path = server?.path ?? ""
        server = nil
        #expect(await threadsGone(prefix))
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test(.enabled(if: SshdFixture.isAvailable))
    func fixtureTeardownIsBoundedOnACooperativeThread() async throws {
        for _ in 0..<5 {
            let start = ContinuousClock.now
            var fixture: SshdFixture? = try SshdFixture()
            let pid = fixture?.pid ?? 0
            let directory = fixture?.directory
            fixture = nil
            #expect(ContinuousClock.now - start < .seconds(10))
            #expect(Darwin.kill(pid, 0) != 0, "sshd \(pid) outlived its fixture")
            #expect(directory.map { !FileManager.default.fileExists(atPath: $0.path) } ?? false)
        }
    }

    @Test func boundedRunKillsWhatOverruns() {
        let start = Date()
        #expect(throws: BoundedProcess.Failure.self) {
            try BoundedProcess.run("/bin/sleep", ["30"], timeout: 0.3)
        }
        #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func boundedRunReportsStatusAndOutput() throws {
        #expect(try BoundedProcess.run("/bin/echo", ["hi"]) == "hi\n")
        #expect(throws: BoundedProcess.Failure.self) { try BoundedProcess.run("/usr/bin/false", []) }
        #expect(try BoundedProcess.run("/bin/cat", [], input: Data("in".utf8)) == "in")
    }

    /// A child that ends without reading its input, as `MiniSSHServer`'s commands can, once took the whole test process down with
    /// SIGPIPE. More than a pipe holds, so the write is still going when the child is gone.
    @Test func aChildThatIgnoresItsInputIsAnErrorAndNotASignal() {
        let input = Data(repeating: 0x61, count: 1 << 20)
        #expect(throws: BoundedProcess.Failure.self) { try BoundedProcess.run("/bin/sh", ["-c", "exit 3"], input: input) }
    }

    /// A fixture's sshd does not outlive the test process. A short-lived process stands for the test process, and a `sleep` in a
    /// group of its own for sshd.
    @Test func aFixtureEndsWhenItsTestProcessDoes() throws {
        let parent = try BoundedProcess.spawn("/bin/sleep", ["1"])
        let server = try BoundedProcess.spawn("/bin/sleep", ["60"], ownGroup: true)
        let watchdog = try SshdFixture.startWatchdog(parent: parent, group: server)
        #expect(BoundedProcess.reap(parent, timeout: 5))
        #expect(BoundedProcess.reap(server, timeout: 5), "the group outlived its test process")
        #expect(BoundedProcess.reap(watchdog, timeout: 5))
    }

    /// While the test process lives the group is left alone, and the watchdog goes with the group.
    @Test func aFixtureWatchdogLeavesALiveTestAlone() throws {
        let server = try BoundedProcess.spawn("/bin/sleep", ["60"], ownGroup: true)
        let watchdog = try SshdFixture.startWatchdog(parent: getpid(), group: server)
        #expect(!BoundedProcess.reap(server, timeout: 2.5), "the group was ended with its test process alive")
        Darwin.kill(server, SIGKILL)
        #expect(BoundedProcess.reap(server, timeout: 5))
        #expect(BoundedProcess.reap(watchdog, timeout: 5), "the watchdog outlived its group")
    }
}

/// Regressions found by stress runs, which only showed up now and then before their fixes.
@Suite(.enabled(if: SshdFixture.isAvailable), .timeLimit(.minutes(3)))
struct EngineRaceTests {
    private struct SlowVerifier: SSHHostKeyVerifier {
        func verify(_ key: SSHHostKey) async throws {
            try await Task.sleep(for: .milliseconds(400))
        }
    }

    /// The deadlock: `resume` under our lock against a cancellation handler taking that lock.
    @Test func cancellingOperationsAsTheyCompleteNeverDeadlocks() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        for round in 0..<3000 {
            let task = Task { try await connection.channelMemory() }
            if round % 2 == 0 { await Task.yield() }
            task.cancel()
            _ = await task.result
        }
        await connection.close()
    }

    @Test func cancellingStreamCallsAsTheyCompleteNeverDeadlocks() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        let channel = try await connection.exec("cat")
        for round in 0..<1000 {
            let writing = Task { try await channel.write(Data(count: 512)) }
            let reading = Task { try await channel.read() }
            if round % 2 == 0 { await Task.yield() }
            writing.cancel()
            reading.cancel()
            _ = await writing.result
            _ = await reading.result
        }
        await channel.close()
        await connection.close()
    }

    /// Bytes arriving while the verifier runs must not start a channel before authentication.
    @Test func aSlowVerifierDoesNotDisturbAuthentication() async throws {
        let fixture = try SshdFixture()
        for _ in 0..<3 {
            let connection = try await SSHConnection.connect(try fixture.configuration(verifier: SlowVerifier()))
            #expect(try await connection.capture("echo ok").code == 0)
            await connection.close()
        }
    }

    @Test func aSlowVerifierDoesNotSpin() async throws {
        let fixture = try SshdFixture()
        let task = Task { try await SSHConnection.connect(try fixture.configuration(verifier: SlowVerifier())) }
        try await Task.sleep(for: .milliseconds(150))
        let prefix = "nya-ssh 127.0.0.1:\(fixture.port)"
        let before = ThreadCPU.time(threadNamePrefix: prefix)
        try await Task.sleep(for: .milliseconds(200))
        #expect(ThreadCPU.time(threadNamePrefix: prefix) - before < 0.05)
        try await task.value.close()
    }

    /// A channel open that times out goes on running, as a started step must, and the engine must then sleep until the server
    /// answers rather than poll without waiting: the passed deadline kept every poll's timeout at 0.
    @Test func aTimedOutOperationDoesNotSpin() async throws {
        let fixture = try SshdFixture()
        let proxy = try FaultProxy(target: fixture.port)
        var configuration = try fixture.configuration()
        configuration.port = proxy.port
        configuration.channelOpenTimeout = .milliseconds(300)
        let connection = try await SSHConnection.connect(configuration)
        proxy.stallExisting()
        await #expect(throws: SSHError.self) { _ = try await connection.exec("true") }
        let prefix = "nya-ssh 127.0.0.1:\(proxy.port)"
        let before = ThreadCPU.time(threadNamePrefix: prefix)
        try await Task.sleep(for: .milliseconds(400))
        let used = ThreadCPU.time(threadNamePrefix: prefix) - before
        #expect(used < 0.05, "the engine thread used \(used) s of 0.4 s waiting")
        await connection.close()
    }

    /// Holds the connection in verification until the test says so, whatever the machine's load.
    private final class GateVerifier: SSHHostKeyVerifier, @unchecked Sendable {
        private let lock = NSLock()
        private var reached = false
        private var released = false

        func verify(_ key: SSHHostKey) async throws {
            lock.withLock { reached = true }
            while !lock.withLock({ released }) { try await Task.sleep(for: .milliseconds(5)) }
        }

        var hasReached: Bool { lock.withLock { reached } }
        func release() { lock.withLock { released = true } }
    }

    @Test func aPeerLeavingDuringVerificationIsNoticed() async throws {
        let fixture = try SshdFixture()
        let gate = GateVerifier()
        let configuration = try fixture.configuration(verifier: gate)
        let task = Task { try await SSHConnection.connect(configuration) }
        #expect(await eventually { gate.hasReached })
        fixture.kill()
        try await Task.sleep(for: .milliseconds(100))
        gate.release()
        let result = await task.result
        guard case .failure(let error) = result, isDisconnected(error as? SSHError) else {
            Issue.record("got \(result)")
            return
        }
    }

    /// A signal can reach a process that has only just started, so closing must still end it.
    @Test func closingRightAfterExecReleasesTheSlot() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        for round in 0..<300 {
            let channel = try await connection.exec("sleep 60")
            if round % 3 == 1 { try await Task.sleep(for: .milliseconds(round % 40)) }
            await channel.close()
            #expect(await eventually(.seconds(8)) { connection.sessionChannelCount == 0 }, "round \(round)")
            if connection.sessionChannelCount != 0 { break }
        }
        await connection.close()
    }
}

/// A connection engine's wake pipe, without keeping it.
final class WeakWaker: @unchecked Sendable { // Read after the engines are gone; written once, before.
    weak var value: Waker?

    init(_ value: Waker) {
        self.value = value
    }
}

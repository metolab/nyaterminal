import Foundation
import SSHKit
import Testing

@Suite(.enabled(if: SshdFixture.isAvailable), .timeLimit(.minutes(3)))
struct ExecChannelTests {
    @Test func exitCodesAndSignals() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        #expect(try await connection.capture("exit 7").code == 7)
        #expect(try await connection.capture("true").code == 0)
        let killed = try await connection.exec("kill -TERM $$; sleep 5")
        _ = try await killed.readAll()
        let status = try await killed.exitStatus()
        #expect(status.signal == "TERM")
        #expect(status.code == nil)
        await connection.close()
    }

    @Test func stdinReachesTheProcessAndHalfCloseEndsIt() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        let channel = try await connection.exec("cat")
        try await channel.write(Data("first ".utf8))
        try await channel.write(Data("second".utf8))
        try await channel.closeWrite()
        #expect(String(decoding: try await channel.readAll(), as: UTF8.self) == "first second")
        #expect(try await channel.exitStatus().code == 0)
        await connection.close()
    }

    @Test func writingAfterHalfCloseFails() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        let channel = try await connection.exec("cat")
        try await channel.closeWrite()
        #expect(await sshError { try await channel.write(Data([1])) } == .closed)
        await connection.close()
    }

    @Test func stderrIsBoundedAndNeverBlocksStdout() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        // A megabyte of standard error nobody reads, then standard output.
        let channel = try await connection.exec("head -c 1000000 /dev/zero >&2; echo done")
        let output = try await withTimeout(.seconds(30)) { try await channel.readAll() }
        #expect(String(decoding: output, as: UTF8.self).hasSuffix("done\n"))
        #expect(channel.stderrTail.count == 64 * 1024)
        await connection.close()
    }

    @Test func aCancelledReadLosesNothing() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        let channel = try await connection.exec("cat")
        let reading = Task { try await channel.read() }
        try await Task.sleep(for: .milliseconds(50))
        reading.cancel()
        await #expect(throws: SSHError.cancelled) { _ = try await reading.value }
        try await channel.write(Data("after".utf8))
        try await channel.closeWrite()
        #expect(String(decoding: try await channel.readAll(), as: UTF8.self) == "after")
        await connection.close()
    }

    @Test func closingEndsPendingOperations() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        let channel = try await connection.exec("sleep 60")
        let reading = Task { try await channel.read() }
        let waiting = Task { try await channel.exitStatus() }
        try await Task.sleep(for: .milliseconds(50))
        await channel.close()
        await #expect(throws: SSHError.closed) { _ = try await reading.value }
        await #expect(throws: SSHError.closed) { _ = try await waiting.value }
        await channel.close()
        await #expect(throws: SSHError.closed) { _ = try await channel.read() }
        await #expect(throws: SSHError.closed) { try await channel.write(Data([1])) }
        #expect(connection.sessionChannelCount == 0)
        await connection.close()
    }

    @Test func droppingAChannelReleasesItsSlot() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        var channel: SSHChannel? = try await connection.exec("sleep 60")
        #expect(connection.sessionChannelCount == 1)
        channel = nil
        _ = channel
        #expect(await eventually { connection.sessionChannelCount == 0 })
        await connection.close()
    }

    @Test func manySmallCommandsInARow() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        for index in 0..<30 {
            #expect(try await connection.capture("echo \(index)").output.hasSuffix("\(index)\n"))
        }
        #expect(connection.channelCount == 0)
        await connection.close()
    }

    @Test func emptyOutputAndEmptyWrite() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        let channel = try await connection.exec("true")
        try await channel.write(Data())
        _ = try await channel.readAll()
        #expect(try await channel.exitStatus().code == 0)
        await connection.close()
    }

    @Test func aRefusedSessionIsTyped() async throws {
        let fixture = try SshdFixture(options: .init(maxSessions: 2))
        let connection = try await fixture.connect()
        let first = try await connection.exec("sleep 30")
        let second = try await connection.exec("sleep 30")
        let error = await sshError { _ = try await connection.exec("sleep 30") }
        guard case .channelRefused = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
        // Refusal is about that channel, and the connection is fine.
        #expect(connection.isAlive)
        await first.close()
        await second.close()
        #expect(try await connection.capture("echo ok").code == 0)
        await connection.close()
    }
}

@Suite(.enabled(if: SshdFixture.isAvailable), .timeLimit(.minutes(3)))
struct UnixSocketChannelTests {
    @Test func echoesThroughDirectStreamlocal() async throws {
        let fixture = try SshdFixture()
        let echo = try UnixEchoServer()
        let connection = try await fixture.connect()
        let channel = try await connection.openUnixSocket(echo.path)
        try await channel.write(Data("ping".utf8))
        #expect(String(decoding: try await channel.read() ?? Data(), as: UTF8.self) == "ping")
        #expect(connection.sessionChannelCount == 0)
        #expect(connection.channelCount == 1)
        await channel.close()
        #expect(connection.channelCount == 0)
        await connection.close()
    }

    @Test func aMissingSocketIsRefusedAndTheConnectionStays() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        let error = await sshError { _ = try await connection.openUnixSocket("/tmp/nya-no-such-socket") }
        guard case .channelRefused = error else {
            Issue.record("got \(String(describing: error))")
            return
        }
        #expect(connection.isAlive)
        #expect(try await connection.capture("echo ok").code == 0)
        await connection.close()
    }

    @Test func socketsDoNotCountAgainstMaxSessions() async throws {
        let fixture = try SshdFixture(options: .init(maxSessions: 1))
        let echo = try UnixEchoServer()
        let connection = try await fixture.connect()
        let exec = try await connection.exec("sleep 30")
        var channels: [SSHChannel] = []
        for _ in 0..<20 { channels.append(try await connection.openUnixSocket(echo.path)) }
        for (index, channel) in channels.enumerated() {
            try await channel.write(Data("\(index)".utf8))
            #expect(String(decoding: try await channel.read() ?? Data(), as: UTF8.self) == "\(index)")
        }
        await exec.close()
        await connection.close()
    }

    @Test func peerClosingTheSocketIsEndOfStream() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        let path = "/tmp/nya-oneshot-\(UUID().uuidString.prefix(6)).sock"
        // A server that sends one line and closes, as herdr does after each RPC reply.
        let server = try await connection.exec("exec python3 -c \"import socket,os\ns=socket.socket(socket.AF_UNIX)\ns.bind('\(path)')\ns.listen(1)\nprint('up',flush=True)\nc,_=s.accept()\nc.recv(16)\nc.send(b'reply\\n')\nc.close()\nos.unlink('\(path)')\"")
        guard try await server.read() != nil else {
            await connection.close()
            return
        }
        let channel = try await connection.openUnixSocket(path)
        try await channel.write(Data("q".utf8))
        #expect(String(decoding: try await channel.readAll(), as: UTF8.self) == "reply\n")
        #expect(await eventually { connection.channelCount <= 1 })
        await connection.close()
    }
}

@Suite(.enabled(if: SshdFixture.isAvailable), .timeLimit(.minutes(3)))
struct TransferIntegrityTests {
    /// Remote process writes known bytes, and `shasum` on both sides have to agree.
    @Test func largeDownloadThroughExec() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        let size = 64 * 1024 * 1024
        let file = fixture.directory.appendingPathComponent("big")
        try await writeFile(file, size: size, seed: 1)
        let expected = sha256Hex(try Data(contentsOf: file, options: .mappedIfSafe))
        let channel = try await connection.exec("cat \(file.path)")
        var received = Data()
        received.reserveCapacity(size)
        while let chunk = try await channel.read() { received.append(chunk) }
        #expect(received.count == size)
        #expect(sha256Hex(received) == expected)
        #expect(try await channel.exitStatus().code == 0)
        await connection.close()
    }

    @Test func largeUploadThroughExec() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        let size = 32 * 1024 * 1024
        let channel = try await connection.exec("shasum -a 256 | cut -d' ' -f1")
        var pattern = PatternBytes(seed: 2)
        var hashed = Data()
        hashed.reserveCapacity(size)
        var sent = 0
        while sent < size {
            let piece = pattern.next(min(1 << 20, size - sent))
            hashed.append(piece)
            try await channel.write(piece)
            sent += piece.count
        }
        try await channel.closeWrite()
        let reply = String(decoding: try await channel.readAll(), as: UTF8.self)
        #expect(reply.hasSuffix(sha256Hex(hashed) + "\n"))
        await connection.close()
    }

    @Test func fullDuplexDoesNotDeadlock() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        let size = 16 * 1024 * 1024
        let channel = try await connection.exec("cat")
        async let received: Int = {
            var total = 0
            while let chunk = try await channel.read() { total += chunk.count }
            return total
        }()
        var pattern = PatternBytes(seed: 3)
        var sent = 0
        while sent < size {
            let piece = pattern.next(256 * 1024)
            try await channel.write(piece)
            sent += piece.count
        }
        try await channel.closeWrite()
        #expect(try await received == sent)
        await connection.close()
    }

    /// A low rekey limit makes sshd rekey repeatedly during traffic, on several channels at once.
    @Test func rekeyingDuringTrafficIsTransparent() async throws {
        let fixture = try SshdFixture(options: .init(extraConfig: ["RekeyLimit 1M"]))
        let connection = try await fixture.connect()
        try await withThrowingTaskGroup(of: Int.self) { group in
            for seed in 0..<4 {
                group.addTask {
                    let channel = try await connection.exec("cat")
                    async let total: Int = {
                        var total = 0
                        while let chunk = try await channel.read() { total += chunk.count }
                        return total
                    }()
                    var pattern = PatternBytes(seed: UInt64(seed + 10))
                    for _ in 0..<8 { try await channel.write(pattern.next(1 << 20)) }
                    try await channel.closeWrite()
                    return try await total
                }
            }
            for try await total in group { #expect(total == 8 << 20) }
        }
        #expect(fixture.logText.contains("rekey"))
        await connection.close()
    }

    /// Fills a window with a lot of output, then a slow reader, with parallel channels.
    @Test func manyParallelTransfers() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let channel = try await connection.exec("head -c 8000000 /dev/zero")
                    var total = 0
                    while let chunk = try await channel.read() { total += chunk.count }
                    return total
                }
            }
            for try await total in group { #expect(total == 8_000_000) }
        }
        await connection.close()
    }

    private func writeFile(_ url: URL, size: Int, seed: UInt64) async throws {
        var pattern = PatternBytes(seed: seed)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var written = 0
        while written < size {
            let piece = pattern.next(min(1 << 20, size - written))
            try handle.write(contentsOf: piece)
            written += piece.count
        }
    }
}

@Suite(.enabled(if: SshdFixture.isAvailable), .timeLimit(.minutes(3)))
struct FlowControlTests {
    /// The heart of the engine: one stream nobody reads must not hold up another, nor pile up.
    @Test func aStalledReaderDoesNotBlockAnotherChannelOrGrowMemory() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        let stalled = try await connection.exec("head -c 100000000 /dev/zero")
        try await Task.sleep(for: .milliseconds(500))

        let start = ContinuousClock.now
        for index in 0..<20 {
            #expect(try await connection.capture("echo \(index)").code == 0)
        }
        let echoes = ContinuousClock.now - start
        #expect(echoes < .seconds(20))

        let streaming = try await connection.exec("head -c 20000000 /dev/zero")
        var total = 0
        while let chunk = try await streaming.read() { total += chunk.count }
        #expect(total == 20_000_000)

        // Everything the unread stream has cost: the reader's buffer, then the library's queue.
        let memory = try await connection.channelMemory()
        let held = try #require(memory.first)
        #expect(held.bufferedForReader <= 256 * 1024 + 64 * 1024)
        #expect(held.queuedInLibrary <= 1024 * 1024 + 64 * 1024)
        #expect(held.bufferedForReader > 0)
        await stalled.close()
        await connection.close()
    }

    @Test func aReaderCatchingUpGetsEveryByte() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        let size = 8 * 1024 * 1024
        let file = fixture.directory.appendingPathComponent("slow")
        var pattern = PatternBytes(seed: 4)
        let contents = pattern.next(size)
        try contents.write(to: file)
        let channel = try await connection.exec("cat \(file.path)")
        try await Task.sleep(for: .seconds(1))
        var received = Data()
        while let chunk = try await channel.read() {
            received.append(chunk)
            if received.count < 1024 * 1024 { try await Task.sleep(for: .milliseconds(5)) }
        }
        #expect(received == contents)
        await connection.close()
    }

    @Test func aFastWriterIsPacedByASlowConsumer() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        // The remote process does not read at all, so writes must stall and not buffer here.
        let channel = try await connection.exec("sleep 30")
        let progress = ByteCounter()
        let writer = Task {
            let chunk = Data(count: 256 * 1024)
            while !Task.isCancelled {
                try await channel.write(chunk)
                progress.add(chunk.count)
            }
        }
        try await Task.sleep(for: .seconds(2))
        let reached = progress.value
        try await Task.sleep(for: .seconds(1))
        #expect(progress.value == reached)
        #expect(reached < 64 * 1024 * 1024)

        // A stalled writer does not stall the connection.
        #expect(try await connection.capture("echo ok").code == 0)

        writer.cancel()
        await #expect(throws: SSHError.cancelled) { try await writer.value }
        await channel.close()
        await connection.close()
    }

    @Test func idleAndPausedConnectionsUseNoCPU() async throws {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        let stalled = try await connection.exec("head -c 100000000 /dev/zero")
        let idle = try await connection.exec("sleep 30")
        try await Task.sleep(for: .seconds(1))
        let before = ThreadCPU.time(threadNamePrefix: "nya-ssh 127.0.0.1:\(fixture.port)")
        try await Task.sleep(for: .seconds(2))
        let used = ThreadCPU.time(threadNamePrefix: "nya-ssh 127.0.0.1:\(fixture.port)") - before
        #expect(used < 0.1, "the engine thread used \(used) s in 2 s with nothing to do")
        await stalled.close()
        await idle.close()
        await connection.close()
    }
}

final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0

    func add(_ count: Int) {
        lock.lock()
        total += count
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return total
    }
}

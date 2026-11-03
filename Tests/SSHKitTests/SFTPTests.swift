import Foundation
import SSHKit
import Testing

@Suite(.enabled(if: SshdFixture.isAvailable), .timeLimit(.minutes(3)))
struct SFTPTests {
    private func setUp() async throws -> (SshdFixture, SSHConnection, SFTPClient, String) {
        let fixture = try SshdFixture()
        let connection = try await fixture.connect()
        let client = try await connection.openSFTP()
        let root = fixture.directory.appendingPathComponent("sftp").path
        try await client.makeDirectory(root)
        return (fixture, connection, client, root)
    }

    @Test func realPathResolves() async throws {
        let (fixture, connection, client, _) = try await setUp()
        _ = fixture
        let home = try await client.realPath(".")
        #expect(home.hasPrefix("/"))
        #expect(connection.sessionChannelCount == 1)
        await connection.close()
    }

    @Test func writeReadRoundTrip() async throws {
        let (fixture, connection, client, root) = try await setUp()
        _ = fixture
        let path = "\(root)/file.txt"
        let writer = try await client.openWrite(path)
        try await writer.write(Data("hello ".utf8))
        try await writer.write(Data("world".utf8))
        try await writer.finish()
        let reader = try await client.openRead(path)
        var read = Data()
        while let chunk = try await reader.read() { read.append(chunk) }
        await reader.close()
        #expect(String(decoding: read, as: UTF8.self) == "hello world")
        await connection.close()
    }

    @Test func readFromOffset() async throws {
        let (fixture, connection, client, root) = try await setUp()
        _ = fixture
        let path = "\(root)/offset"
        let writer = try await client.openWrite(path)
        try await writer.write(Data("0123456789".utf8))
        try await writer.finish()
        let reader = try await client.openRead(path, offset: 6)
        #expect(String(decoding: try await reader.read() ?? Data(), as: UTF8.self) == "6789")
        #expect(try await reader.read() == nil)
        await reader.close()
        await connection.close()
    }

    @Test func writeModes() async throws {
        let (fixture, connection, client, root) = try await setUp()
        _ = fixture
        let path = "\(root)/modes"
        for (mode, text) in [(SFTPWriteMode.createNew, "one"), (.truncate, "two"), (.append, "+three")] {
            let writer = try await client.openWrite(path, mode: mode, permissions: 0o640)
            try await writer.write(Data(text.utf8))
            try await writer.finish()
        }
        let reader = try await client.openRead(path)
        #expect(String(decoding: try await reader.read() ?? Data(), as: UTF8.self) == "two+three")
        await reader.close()
        let error = await sshError { _ = try await client.openWrite(path, mode: .createNew) }
        switch error {
        case .sftp(.alreadyExists, _), .sftp(.failure, _): break
        default: Issue.record("got \(String(describing: error))")
        }
        await connection.close()
    }

    @Test func statListAndPermissions() async throws {
        let (fixture, connection, client, root) = try await setUp()
        _ = fixture
        try await client.makeDirectory("\(root)/dir", permissions: 0o750)
        let writer = try await client.openWrite("\(root)/plain", permissions: 0o600)
        try await writer.write(Data(count: 1234))
        try await writer.finish()
        try FileManager.default.createSymbolicLink(atPath: "\(root)/link", withDestinationPath: "\(root)/plain")

        let file = try await client.stat("\(root)/plain")
        #expect(file.kind == .file)
        #expect(file.size == 1234)
        #expect(file.permissions == 0o600)
        #expect(file.modified != nil)
        #expect(try await client.stat("\(root)/dir").kind == .directory)
        #expect(try await client.stat("\(root)/link").kind == .file)
        #expect(try await client.lstat("\(root)/link").kind == .symlink)

        let entries = try await client.list(root)
        #expect(Set(entries.map(\.name)) == ["dir", "plain", "link"])
        #expect(entries.first { $0.name == "plain" }?.attributes.size == 1234)
        #expect(entries.first { $0.name == "dir" }?.attributes.kind == .directory)
        await connection.close()
    }

    @Test func aLargeListing() async throws {
        let (fixture, connection, client, root) = try await setUp()
        _ = fixture
        for index in 0..<1500 {
            FileManager.default.createFile(atPath: "\(root)/\(String(format: "file-with-a-long-enough-name-%05d", index))", contents: nil)
        }
        #expect(try await client.list(root).count == 1500)
        await connection.close()
    }

    @Test func renameAndRemove() async throws {
        let (fixture, connection, client, root) = try await setUp()
        _ = fixture
        for name in ["a", "b"] {
            let writer = try await client.openWrite("\(root)/\(name)")
            try await writer.write(Data(name.utf8))
            try await writer.finish()
        }
        let conflict = await sshError { try await client.rename("\(root)/a", to: "\(root)/b") }
        guard case .sftp = conflict else {
            Issue.record("got \(String(describing: conflict))")
            return
        }
        try await client.rename("\(root)/a", to: "\(root)/b", overwrite: true)
        let reader = try await client.openRead("\(root)/b")
        #expect(try await reader.read() == Data("a".utf8))
        await reader.close()
        try await client.rename("\(root)/b", to: "\(root)/c")
        try await client.removeFile("\(root)/c")
        #expect(try await client.list(root).isEmpty)
        try await client.removeDirectory(root)
        await connection.close()
    }

    @Test func failuresAreTypedAndNameThePath() async throws {
        let (fixture, connection, client, root) = try await setUp()
        _ = fixture
        let missing = "\(root)/missing"
        #expect(await sshError { _ = try await client.stat(missing) } == .sftp(.noSuchFile, path: missing))
        #expect(await sshError { _ = try await client.openRead(missing) } == .sftp(.noSuchFile, path: missing))
        #expect(await sshError { _ = try await client.list(missing) } == .sftp(.noSuchFile, path: missing))
        #expect(await sshError { try await client.removeFile(missing) } == .sftp(.noSuchFile, path: missing))
        try await client.makeDirectory("\(root)/full")
        let inner = try await client.openWrite("\(root)/full/inner")
        try await inner.finish()
        let notEmpty = await sshError { try await client.removeDirectory("\(root)/full") }
        guard case .sftp = notEmpty else {
            Issue.record("got \(String(describing: notEmpty))")
            return
        }
        // The session is fine after all of that.
        #expect(try await client.stat(root).kind == .directory)
        await connection.close()
    }

    @Test func largeTransferIntegrityBothWays() async throws {
        let (fixture, connection, client, root) = try await setUp()
        _ = fixture
        let path = "\(root)/big"
        let size = 48 * 1024 * 1024
        var pattern = PatternBytes(seed: 6)
        var original = Data()
        original.reserveCapacity(size)
        let writer = try await client.openWrite(path)
        while original.count < size {
            let piece = pattern.next(min(700_000, size - original.count))
            original.append(piece)
            try await writer.write(piece)
        }
        try await writer.finish()

        // The server's copy, read by another tool, then ours through SFTP.
        #expect(try Shell.run("/usr/bin/shasum", ["-a", "256", path]).hasPrefix(sha256Hex(original)))
        let reader = try await client.openRead(path)
        var copy = Data()
        copy.reserveCapacity(size)
        while let chunk = try await reader.read() { copy.append(chunk) }
        await reader.close()
        #expect(copy == original)
        await connection.close()
    }

    @Test func concurrentOperationsAreAllAnswered() async throws {
        let (fixture, connection, client, root) = try await setUp()
        _ = fixture
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<20 {
                group.addTask {
                    let path = "\(root)/c\(index)"
                    let writer = try await client.openWrite(path)
                    try await writer.write(Data(count: 200_000 + index))
                    try await writer.finish()
                    #expect(try await client.stat(path).size == UInt64(200_000 + index))
                    let reader = try await client.openRead(path)
                    var total = 0
                    while let chunk = try await reader.read() { total += chunk.count }
                    await reader.close()
                    #expect(total == 200_000 + index)
                }
            }
            try await group.waitForAll()
        }
        await connection.close()
    }

    @Test func aTransferDoesNotBlockExecOnTheSameConnection() async throws {
        let (fixture, connection, client, root) = try await setUp()
        _ = fixture
        let path = "\(root)/busy"
        let writer = try await client.openWrite(path)
        let transfer = Task {
            for _ in 0..<40 { try await writer.write(Data(count: 1 << 20)) }
            try await writer.finish()
        }
        for _ in 0..<5 { #expect(try await connection.capture("echo ok").code == 0) }
        try await transfer.value
        await connection.close()
    }

    @Test func cancellingAReadStopsThatReaderOnly() async throws {
        let (fixture, connection, client, root) = try await setUp()
        _ = fixture
        let path = "\(root)/cancel"
        let writer = try await client.openWrite(path)
        try await writer.write(Data(count: 4 << 20))
        try await writer.finish()
        let reader = try await client.openRead(path)
        let task = Task {
            while try await reader.read() != nil {}
        }
        task.cancel()
        _ = await task.result
        await reader.close()
        #expect(try await client.stat(path).size == 4 << 20)
        await connection.close()
    }

    @Test func closingTheClientFailsLaterCallsAndFreesItsSlot() async throws {
        let (fixture, connection, client, root) = try await setUp()
        _ = fixture
        let open = try await client.openWrite("\(root)/left-open")
        try await open.write(Data("x".utf8))
        await client.close()
        #expect(connection.sessionChannelCount == 0)
        #expect(await sshError { _ = try await client.stat(root) } == .closed)
        #expect(await sshError { try await open.write(Data([1])) } == .closed)
        let second = try await connection.openSFTP()
        #expect(try await second.stat(root).kind == .directory)
        await connection.close()
    }

    @Test func droppingTheClientFreesItsSlot() async throws {
        let (fixture, connection, client, _) = try await setUp()
        _ = (fixture, client)
        #expect(connection.sessionChannelCount == 1)
        await connection.close()
    }

    @Test func aMissingSubsystemIsReportedAndTheConnectionStays() async throws {
        let fixture = try SshdFixture(options: .init(hasSFTP: false))
        let connection = try await fixture.connect()
        await #expect(throws: SSHError.self) { _ = try await connection.openSFTP() }
        #expect(connection.isAlive)
        #expect(try await connection.capture("echo ok").code == 0)
        await connection.close()
    }
}

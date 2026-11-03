import Domain
import Foundation
import HostLink
import Testing
@testable import Transfers

private let machine = MachineID()

private func fastLimits() -> TransferLimits {
    var limits = TransferLimits()
    limits.retryBase = .milliseconds(5)
    limits.retryMaximum = .milliseconds(20)
    limits.progressInterval = .milliseconds(1)
    limits.chunkSize = 64 * 1024
    limits.cleanupTimeout = .seconds(2)
    return limits
}

private func pattern(_ count: Int, seed: UInt8 = 7) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31) &+ seed })
}

/// A directory of its own, for what lands on this machine. Removed when the test ends.
final class TemporaryDirectory: @unchecked Sendable {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("nya-transfers-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func write(_ name: String, _ data: Data) throws -> URL {
        let file = url.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
        return file
    }

    /// Every name under it, relative, with nothing followed.
    var everything: [String] {
        let walker = FileManager.default.enumerator(atPath: url.path)
        return (walker?.allObjects as? [String] ?? []).sorted()
    }
}

private func finished(_ center: TransferCenter, _ id: TransferID) async -> TransferRecord? {
    await center.waitForAll(on: machine)
    return await center.record(id, on: machine)
}

private func waitFor(
    _ what: String, within limit: Duration = .seconds(20), _ condition: () async -> Bool
) async throws {
    let start = ContinuousClock.now
    while ContinuousClock.now - start < limit {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("timed out waiting for \(what)")
    throw CancellationError()
}

private func temporaries(_ remote: FakeRemote) -> [String] {
    remote.paths.filter { $0.contains(SafeName.prefix) }
}

@Suite(.timeLimit(.minutes(1))) struct DownloadTests {
    @Test func aFileLandsWhole() async throws {
        let remote = FakeRemote()
        let content = pattern(300_000)
        remote.addFile("/home/a.bin", content, permissions: 0o640)
        let local = try TemporaryDirectory()
        let center = TransferCenter(provider: remote, limits: fastLimits())
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/a.bin"), toDirectory: local.url, policy: .ask), on: machine
        )
        let record = await finished(center, id)
        #expect(record?.state == .finished)
        #expect(record?.progress.bytesDone == 300_000)
        #expect(record?.progress.filesDone == 1)
        let path = local.url.appendingPathComponent("a.bin")
        #expect(try Data(contentsOf: path) == content)
        #expect(try LocalFiles.attributes(of: path.path)?.permissions == 0o640)
        #expect(local.everything == ["a.bin"])
    }

    @Test func aDirectoryComesRecursivelyWithoutFollowingLinks() async throws {
        let remote = FakeRemote()
        remote.addDirectory("/home/tree")
        remote.addFile("/home/tree/one", Data("1".utf8))
        remote.addDirectory("/home/tree/sub", permissions: 0o700)
        remote.addFile("/home/tree/sub/two", Data("22".utf8), permissions: 0o755)
        remote.addSymlink("/home/tree/loop")
        remote.addSpecial("/home/tree/fifo")
        let local = try TemporaryDirectory()
        let center = TransferCenter(provider: remote, limits: fastLimits())
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/tree"), toDirectory: local.url, policy: .ask), on: machine
        )
        let record = await finished(center, id)
        #expect(record?.state == .finished)
        #expect(record?.progress.filesTotal == 2)
        #expect(Set(record?.notes.map(\.reason) ?? []) == [.symlink, .specialFile])
        #expect(local.everything == ["tree", "tree/one", "tree/sub", "tree/sub/two"])
        let exec = try LocalFiles.attributes(of: local.url.appendingPathComponent("tree/sub/two").path)
        #expect(exec?.permissions == 0o755)
    }

    @Test func hostileNamesNeverLeaveTheDestination() async throws {
        let remote = FakeRemote()
        remote.addDirectory("/home/tree")
        let names = ["../escape", "../../../../../../tmp/nya-evil", "/etc/passwd-nya", "a/b", "..", ".", "ok\u{1b}[2Jname", "new\nline"]
        remote.hostileEntries(names, in: "/home/tree")
        // The fake's listing can only hand back names without a slash, so a listing that says otherwise gets its own stand-in.
        let hostile = HostileListing(remote: remote, directory: "/home/tree", names: names)
        let outer = try TemporaryDirectory()
        let inner = outer.url.appendingPathComponent("chosen")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: true)
        let center = TransferCenter(provider: hostile, limits: fastLimits())
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/tree"), toDirectory: inner, policy: .ask), on: machine
        )
        let record = await finished(center, id)
        #expect(record?.state == .finished)
        #expect(outer.everything.allSatisfy { $0.hasPrefix("chosen") }, "\(outer.everything)")
        #expect(!FileManager.default.fileExists(atPath: "/tmp/nya-evil"))
        // Refused are the six that cannot be one component. The two others are kept, with control characters gone.
        #expect(record?.notes.filter { $0.reason == .refusedName }.count == 6)
        #expect(Set(outer.everything) == ["chosen", "chosen/tree", "chosen/tree/ok_[2Jname", "chosen/tree/new_line"])
    }

    @Test func aSymlinkInTheDestinationIsNotFollowed() async throws {
        let remote = FakeRemote()
        remote.addDirectory("/home/tree")
        remote.addDirectory("/home/tree/sub")
        remote.addFile("/home/tree/sub/file", Data("x".utf8))
        let local = try TemporaryDirectory()
        let elsewhere = try TemporaryDirectory()
        let tree = local.url.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: tree.appendingPathComponent("sub"), withDestinationURL: elsewhere.url)
        let center = TransferCenter(provider: remote, limits: fastLimits())
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/tree"), toDirectory: local.url, policy: .overwrite), on: machine
        )
        let record = await finished(center, id)
        #expect(record?.state == .finished)
        #expect(elsewhere.everything == [], "wrote through a symlink")
        #expect(record?.notes.contains { $0.reason == .targetNotDirectory } == true)
    }

    @Test func overwritingASymlinkReplacesTheLinkAndNotWhatItPointsAt() async throws {
        let remote = FakeRemote()
        remote.addFile("/home/f", Data("new".utf8))
        let local = try TemporaryDirectory()
        let elsewhere = try TemporaryDirectory()
        let victim = try elsewhere.write("victim", Data("keep".utf8))
        try FileManager.default.createSymbolicLink(at: local.url.appendingPathComponent("f"), withDestinationURL: victim)
        let center = TransferCenter(provider: remote, limits: fastLimits())
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/f"), toDirectory: local.url, policy: .overwrite), on: machine
        )
        #expect(await finished(center, id)?.state == .finished)
        #expect(try Data(contentsOf: victim) == Data("keep".utf8))
        #expect(try LocalFiles.attributes(of: local.url.appendingPathComponent("f").path)?.kind == .file)
    }

    @Test func cancelLeavesNoPartAndTheOldFile() async throws {
        let remote = FakeRemote()
        remote.addFile("/home/big", pattern(2_000_000))
        remote.stallAfter(bytes: 200_000)
        let local = try TemporaryDirectory()
        let old = try local.write("big", Data("the good copy".utf8))
        let center = TransferCenter(provider: remote, limits: fastLimits())
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/big"), toDirectory: local.url, policy: .overwrite), on: machine
        )
        try await waitFor("the middle of the transfer") { remote.hasStalled }
        await center.cancel(id, on: machine)
        #expect(await finished(center, id)?.state == .cancelled)
        #expect(local.everything == ["big"])
        #expect(try Data(contentsOf: old) == Data("the good copy".utf8))
    }

    @Test func aLostConnectionResumesWithoutReadingAgain() async throws {
        let remote = FakeRemote()
        let content = pattern(1_000_000)
        remote.addFile("/home/big", content)
        remote.dieAfter(bytes: 400_000)
        let local = try TemporaryDirectory()
        let center = TransferCenter(provider: remote, limits: fastLimits())
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/big"), toDirectory: local.url, policy: .ask), on: machine
        )
        let record = await finished(center, id)
        #expect(record?.state == .finished)
        #expect(try Data(contentsOf: local.url.appendingPathComponent("big")) == content)
        #expect(record?.progress.bytesDone == 1_000_000)
        #expect(remote.operations.filter { $0.hasPrefix("openRead") }.count == 2)
        let reads = remote.operations.filter { $0.hasPrefix("read") }.count
        #expect(reads <= 1_000_000 / (64 * 1024) + 4, "read again what it had: \(reads)")
        #expect(local.everything == ["big"])
    }

    @Test func aSourceThatChangedWhileGoneStartsOver() async throws {
        let remote = FakeRemote()
        remote.addFile("/home/f", pattern(500_000))
        remote.dieAfter(bytes: 200_000)
        let replacement = pattern(600_000, seed: 99)
        remote.failWhen { [weak remote] name, _ in
            if name == "stat", remote?.connectionsMade ?? 0 > 1 { remote?.touch("/home/f", data: replacement) }
            return nil
        }
        let local = try TemporaryDirectory()
        let center = TransferCenter(provider: remote, limits: fastLimits())
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/f"), toDirectory: local.url, policy: .ask), on: machine
        )
        let record = await finished(center, id)
        #expect(record?.state == .finished)
        #expect(try Data(contentsOf: local.url.appendingPathComponent("f")) == replacement)
    }

    @Test func givingUpLeavesNoPartAndNoTarget() async throws {
        let remote = FakeRemote()
        remote.addFile("/home/f", pattern(500_000))
        remote.stallAfter(bytes: 200_000)
        var limits = fastLimits()
        limits.maxAttempts = 2
        let local = try TemporaryDirectory()
        let center = TransferCenter(provider: remote, limits: limits)
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/f"), toDirectory: local.url, policy: .ask), on: machine
        )
        try await waitFor("the middle of the transfer") { remote.hasStalled }
        remote.setDown(true)
        remote.release()
        let record = await finished(center, id)
        guard case .failed(.disconnected) = record?.state else {
            Issue.record("expected disconnected, got \(String(describing: record?.state))")
            return
        }
        #expect(local.everything == [])
    }

    @Test func comingBackAfterAnOutage() async throws {
        let remote = FakeRemote()
        let content = pattern(500_000)
        remote.addFile("/home/f", content)
        remote.stallAfter(bytes: 200_000)
        var limits = fastLimits()
        limits.retryBase = .seconds(30)
        limits.retryMaximum = .seconds(30)
        let local = try TemporaryDirectory()
        let center = TransferCenter(provider: remote, limits: limits)
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/f"), toDirectory: local.url, policy: .ask), on: machine
        )
        try await waitFor("the middle of the transfer") { remote.hasStalled }
        remote.setDown(true)
        remote.release()
        try await waitFor("reconnecting") {
            if case .reconnecting = await center.record(id, on: machine)?.state { return true }
            return false
        }
        remote.setDown(false)
        // With a 30 second backoff, only the news that the machine is back can finish this within the time limit.
        await center.connectivityChanged(on: machine)
        #expect(await finished(center, id)?.state == .finished)
        #expect(try Data(contentsOf: local.url.appendingPathComponent("f")) == content)
    }

    @Test func permissionDeniedIsSaidAsSuch() async throws {
        let remote = FakeRemote()
        remote.addFile("/home/secret", Data("x".utf8))
        remote.deny("/home/secret")
        let local = try TemporaryDirectory()
        let center = TransferCenter(provider: remote, limits: fastLimits())
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/secret"), toDirectory: local.url, policy: .ask), on: machine
        )
        #expect(await finished(center, id)?.state == .failed(.permissionDenied("/home/secret")))
    }

    @Test func oneUnreadableFileDoesNotEndTheRest() async throws {
        let remote = FakeRemote()
        remote.addDirectory("/home/d")
        remote.addFile("/home/d/ok", Data("x".utf8))
        remote.addFile("/home/d/secret", Data("y".utf8))
        remote.failWhen { name, path in
            name == "openRead" && path.hasSuffix("secret") ? .fileSystem(.permissionDenied, path: path) : nil
        }
        let local = try TemporaryDirectory()
        let center = TransferCenter(provider: remote, limits: fastLimits())
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/d"), toDirectory: local.url, policy: .ask), on: machine
        )
        let record = await finished(center, id)
        #expect(record?.state == .finished)
        #expect(local.everything == ["d", "d/ok"])
        #expect(record?.notes.contains { $0.reason == .unreadable } == true)
    }
}

@Suite(.timeLimit(.minutes(1))) struct ConflictTests {
    private func downloadOverExisting(
        policy: ConflictPolicy
    ) async throws -> (TransferCenter, TransferID, TemporaryDirectory) {
        let remote = FakeRemote()
        remote.addFile("/home/f.txt", Data("new".utf8))
        let local = try TemporaryDirectory()
        _ = try local.write("f.txt", Data("old".utf8))
        let center = TransferCenter(provider: remote, limits: fastLimits())
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/f.txt"), toDirectory: local.url, policy: policy), on: machine
        )
        return (center, id, local)
    }

    @Test func skipKeepsWhatIsThere() async throws {
        let (center, id, local) = try await downloadOverExisting(policy: .skip)
        let record = await finished(center, id)
        #expect(record?.state == .finished)
        #expect(record?.notes.first?.reason == .skippedExisting)
        #expect(try Data(contentsOf: local.url.appendingPathComponent("f.txt")) == Data("old".utf8))
        #expect(local.everything == ["f.txt"])
    }

    @Test func aDownloadOverAFileKeepsItsPermissions() async throws {
        let remote = FakeRemote()
        remote.addFile("/home/run.sh", Data("new".utf8), permissions: 0o755)
        let local = try TemporaryDirectory()
        let old = try local.write("run.sh", Data("old".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: old.path)
        let center = TransferCenter(provider: remote, limits: fastLimits())
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/run.sh"), toDirectory: local.url, policy: .overwrite), on: machine
        )
        #expect(await finished(center, id)?.state == .finished)
        #expect(try Data(contentsOf: old) == Data("new".utf8))
        #expect(try LocalFiles.attributes(of: old.path)?.permissions == 0o600)
    }

    @Test func overwriteReplaces() async throws {
        let (center, id, local) = try await downloadOverExisting(policy: .overwrite)
        #expect(await finished(center, id)?.state == .finished)
        #expect(try Data(contentsOf: local.url.appendingPathComponent("f.txt")) == Data("new".utf8))
        #expect(local.everything == ["f.txt"])
    }

    @Test func keepBothPicksAFreeName() async throws {
        let (center, id, local) = try await downloadOverExisting(policy: .keepBoth)
        #expect(await finished(center, id)?.state == .finished)
        #expect(local.everything == ["f (1).txt", "f.txt"])
        #expect(try Data(contentsOf: local.url.appendingPathComponent("f (1).txt")) == Data("new".utf8))
        #expect(try Data(contentsOf: local.url.appendingPathComponent("f.txt")) == Data("old".utf8))
    }

    @Test func askingWaitsForAnAnswer() async throws {
        let (center, id, local) = try await downloadOverExisting(policy: .ask)
        try await waitFor("the question") {
            if case .waitingForDecision = await center.record(id, on: machine)?.state { return true }
            return false
        }
        #expect(try Data(contentsOf: local.url.appendingPathComponent("f.txt")) == Data("old".utf8))
        await center.resolve(id, on: machine, ConflictAnswer(decision: .overwrite))
        #expect(await finished(center, id)?.state == .finished)
        #expect(try Data(contentsOf: local.url.appendingPathComponent("f.txt")) == Data("new".utf8))
    }

    @Test func aCancelEndsTheQuestion() async throws {
        let (center, id, local) = try await downloadOverExisting(policy: .ask)
        defer { withExtendedLifetime(local) {} }
        try await waitFor("the question") {
            if case .waitingForDecision = await center.record(id, on: machine)?.state { return true }
            return false
        }
        await center.cancel(id, on: machine)
        #expect(await finished(center, id)?.state == .cancelled)
    }

    @Test func anAnswerCanStandForTheRest() async throws {
        let remote = FakeRemote()
        remote.addDirectory("/home/d")
        for name in ["a", "b", "c"] { remote.addFile("/home/d/\(name)", Data("new".utf8)) }
        let local = try TemporaryDirectory()
        for name in ["a", "b", "c"] { _ = try local.write("d/\(name)", Data("old".utf8)) }
        let center = TransferCenter(provider: remote, limits: fastLimits())
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/d"), toDirectory: local.url, policy: .ask), on: machine
        )
        try await waitFor("the question") {
            if case .waitingForDecision = await center.record(id, on: machine)?.state { return true }
            return false
        }
        await center.resolve(id, on: machine, ConflictAnswer(decision: .skip, appliesToRest: true))
        let record = await finished(center, id)
        #expect(record?.state == .finished)
        #expect(record?.notes.filter { $0.reason == .skippedExisting }.count == 3)
    }

    @Test func aDirectoryIsNeverReplacedByAFile() async throws {
        let remote = FakeRemote()
        remote.addFile("/home/thing", Data("file".utf8))
        let local = try TemporaryDirectory()
        _ = try local.write("thing/inside", Data("precious".utf8))
        let center = TransferCenter(provider: remote, limits: fastLimits())
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/thing"), toDirectory: local.url, policy: .overwrite), on: machine
        )
        #expect(await finished(center, id)?.state == .finished)
        #expect(try Data(contentsOf: local.url.appendingPathComponent("thing/inside")) == Data("precious".utf8))
        #expect(try Data(contentsOf: local.url.appendingPathComponent("thing (1)")) == Data("file".utf8))
    }
}

@Suite(.timeLimit(.minutes(1))) struct UploadTests {
    private func start(
        _ remote: FakeRemote, _ local: URL, policy: ConflictPolicy = .ask, limits: TransferLimits = fastLimits()
    ) async -> (TransferCenter, TransferID) {
        let center = TransferCenter(provider: remote, limits: limits)
        let id = await center.enqueue(.upload(local: local, toDirectory: RemotePath("/home"), policy: policy), on: machine)
        return (center, id)
    }

    @Test func aFileGoesUpWhole() async throws {
        let remote = FakeRemote()
        let local = try TemporaryDirectory()
        let content = pattern(300_000)
        let file = try local.write("up.bin", content)
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: file.path)
        let (center, id) = await start(remote, file)
        let record = await finished(center, id)
        #expect(record?.state == .finished)
        #expect(record?.lastResult == "/home/up.bin")
        #expect(remote.node("/home/up.bin")?.data == content)
        #expect(remote.node("/home/up.bin")?.permissions == 0o750)
        #expect(temporaries(remote) == [])
    }

    @Test func aDirectoryMergesAndSkipsLinks() async throws {
        let remote = FakeRemote()
        remote.addDirectory("/home/tree")
        let local = try TemporaryDirectory()
        _ = try local.write("tree/one", Data("1".utf8))
        _ = try local.write("tree/sub/two", Data("2".utf8))
        try FileManager.default.createSymbolicLink(
            at: local.url.appendingPathComponent("tree/loop"), withDestinationURL: local.url
        )
        let (center, id) = await start(remote, local.url.appendingPathComponent("tree"))
        let record = await finished(center, id)
        #expect(record?.state == .finished)
        #expect(remote.node("/home/tree/one")?.data == Data("1".utf8))
        #expect(remote.node("/home/tree/sub/two")?.data == Data("2".utf8))
        #expect(remote.node("/home/tree/loop") == nil)
        #expect(record?.notes.map(\.reason) == [.symlink])
    }

    @Test func cancelLeavesNoPartAndTheOldFile() async throws {
        let remote = FakeRemote()
        remote.addFile("/home/big", Data("the good copy".utf8), permissions: 0o600)
        remote.stallAfter(bytes: 200_000)
        let local = try TemporaryDirectory()
        let file = try local.write("big", pattern(4_000_000))
        let (center, id) = await start(remote, file, policy: .overwrite)
        try await waitFor("the middle of the transfer") { remote.hasStalled }
        await center.cancel(id, on: machine)
        #expect(await finished(center, id)?.state == .cancelled)
        #expect(remote.node("/home/big")?.data == Data("the good copy".utf8))
        #expect(temporaries(remote) == [])
    }

    @Test func overwriteKeepsThePermissionsOfWhatItReplaces() async throws {
        let remote = FakeRemote()
        remote.addFile("/home/f", Data("old".utf8), permissions: 0o600)
        let local = try TemporaryDirectory()
        let file = try local.write("f", Data("new".utf8))
        let (center, id) = await start(remote, file, policy: .overwrite)
        #expect(await finished(center, id)?.state == .finished)
        #expect(remote.node("/home/f")?.data == Data("new".utf8))
        #expect(remote.node("/home/f")?.permissions == 0o600)
    }

    /// A symlink's own bits are 0777 on Linux. Taking those made the uploaded file writable by everyone.
    @Test func overwritingASymlinkDoesNotTakeItsPermissions() async throws {
        let remote = FakeRemote()
        remote.addSymlink("/home/f")
        let local = try TemporaryDirectory()
        let file = try local.write("f", Data("new".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        let (center, id) = await start(remote, file, policy: .overwrite)
        #expect(await finished(center, id)?.state == .finished)
        #expect(remote.node("/home/f")?.type == .file)
        #expect(remote.node("/home/f")?.permissions == 0o640, "the source's, not the link's 0777")
    }

    @Test func aLostConnectionResumesFromWhatWasAcknowledged() async throws {
        let remote = FakeRemote()
        remote.dieAfter(bytes: 400_000)
        let local = try TemporaryDirectory()
        let content = pattern(1_000_000)
        let file = try local.write("big", content)
        let (center, id) = await start(remote, file)
        let record = await finished(center, id)
        #expect(record?.state == .finished)
        #expect(remote.node("/home/big")?.data == content)
        #expect(record?.progress.bytesDone == 1_000_000)
        #expect(remote.operations.filter { $0.hasPrefix("openWrite") }.count == 2)
        #expect(temporaries(remote) == [])
    }

    @Test func aFailedCleanupIsRetriedWhenTheMachineComesBack() async throws {
        let remote = FakeRemote()
        remote.stallAfter(bytes: 200_000)
        let local = try TemporaryDirectory()
        let file = try local.write("big", pattern(4_000_000))
        let (center, id) = await start(remote, file)
        try await waitFor("the middle of the transfer") { remote.hasStalled }
        remote.setDown(true)
        await center.cancel(id, on: machine)
        #expect(await finished(center, id)?.state == .cancelled)
        #expect(temporaries(remote).count == 1, "the part is still there, as nothing could remove it")
        #expect(await center.waitingCleanups(on: machine) == 1)
        remote.setDown(false)
        await center.connectivityChanged(on: machine)
        try await waitFor("the part to go") { temporaries(remote).isEmpty }
    }

    @Test func aNameTakenDuringTheUploadIsAskedAboutAgain() async throws {
        let remote = FakeRemote()
        let local = try TemporaryDirectory()
        let file = try local.write("f", pattern(200_000))
        remote.failWhen { [weak remote] name, path in
            if name == "chmod", path.contains(SafeName.prefix) { remote?.addFile("/home/f", Data("theirs".utf8)) }
            return nil
        }
        let (center, id) = await start(remote, file)
        try await waitFor("the question") {
            if case .waitingForDecision = await center.record(id, on: machine)?.state { return true }
            return false
        }
        #expect(remote.node("/home/f")?.data == Data("theirs".utf8))
        await center.resolve(id, on: machine, ConflictAnswer(decision: .keepBoth))
        #expect(await finished(center, id)?.state == .finished)
        #expect(remote.node("/home/f")?.data == Data("theirs".utf8))
        #expect(remote.node("/home/f (1)")?.data.count == 200_000)
    }

    @Test func noSpaceIsSaidAsSuch() async throws {
        let remote = FakeRemote()
        remote.failWhen { name, path in name == "write" ? .fileSystem(.noSpace, path: path) : nil }
        let local = try TemporaryDirectory()
        let file = try local.write("f", pattern(100))
        let (center, id) = await start(remote, file)
        guard case .failed(.noSpace) = await finished(center, id)?.state else {
            Issue.record("expected no space")
            return
        }
        #expect(temporaries(remote) == [])
    }
}

@Suite(.timeLimit(.minutes(1))) struct QueueTests {
    @Test func atMostTwoAtATimeOnAMachine() async throws {
        let remote = FakeRemote()
        remote.delayPerChunk = .milliseconds(1)
        for index in 0..<6 { remote.addFile("/home/f\(index)", pattern(200_000)) }
        let local = try TemporaryDirectory()
        let center = TransferCenter(provider: remote, limits: fastLimits())
        var ids: [TransferID] = []
        for index in 0..<6 {
            ids.append(await center.enqueue(
                .download(remote: RemotePath("/home/f\(index)"), toDirectory: local.url, policy: .ask), on: machine
            ))
        }
        var most = 0
        while true {
            let records = await center.records(on: machine)
            most = max(most, records.filter { !$0.state.isFinal && $0.state != .queued }.count)
            if records.allSatisfy(\.state.isFinal) { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(most <= 2)
        #expect(await center.records(on: machine).allSatisfy { $0.state == .finished })
    }

    @Test func oneMachineDownHoldsNoOtherUp() async throws {
        let down = FakeRemote()
        down.setDown(true)
        let up = FakeRemote()
        up.addFile("/home/f", Data("x".utf8))
        let machineDown = MachineID()
        let machineUp = MachineID()
        let center = TransferCenter(provider: Routing(routes: [machineDown: down, machineUp: up]), limits: fastLimits())
        let local = try TemporaryDirectory()
        let stuck = await center.enqueue(
            .download(remote: RemotePath("/home/f"), toDirectory: local.url, policy: .ask), on: machineDown
        )
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/f"), toDirectory: local.url, policy: .ask), on: machineUp
        )
        await center.waitForAll(on: machineUp)
        #expect(await center.record(id, on: machineUp)?.state == .finished)
        await center.cancel(stuck, on: machineDown)
        await center.waitForAll(on: machineDown)
    }

    @Test func aFailedOneCanRunAgainFromTheStart() async throws {
        let remote = FakeRemote()
        remote.addFile("/home/f", Data("x".utf8))
        remote.deny("/home/f")
        let local = try TemporaryDirectory()
        let center = TransferCenter(provider: remote, limits: fastLimits())
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/f"), toDirectory: local.url, policy: .ask), on: machine
        )
        await center.waitForAll(on: machine)
        #expect(await center.record(id, on: machine)?.state.isFinal == true)
        await center.retry(id, on: machine)
        await center.waitForAll(on: machine)
        #expect(await center.record(id, on: machine)?.state == .failed(.permissionDenied("/home/f")))
    }

    @Test func updatesCarryState() async throws {
        let remote = FakeRemote()
        remote.addFile("/home/f", Data("x".utf8))
        let local = try TemporaryDirectory()
        let center = TransferCenter(provider: remote, limits: fastLimits())
        let stream = await center.updates()
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/f"), toDirectory: local.url, policy: .ask), on: machine
        )
        for await records in stream where records.first(where: { $0.id == id })?.state == .finished { break }
    }

    @Test func tooManyEntriesIsRefused() async throws {
        let remote = FakeRemote()
        remote.addDirectory("/home/d")
        for index in 0..<20 { remote.addFile("/home/d/f\(index)", Data()) }
        var limits = fastLimits()
        limits.maxEntries = 10
        let local = try TemporaryDirectory()
        let center = TransferCenter(provider: remote, limits: limits)
        let id = await center.enqueue(
            .download(remote: RemotePath("/home/d"), toDirectory: local.url, policy: .ask), on: machine
        )
        await center.waitForAll(on: machine)
        #expect(await center.record(id, on: machine)?.state == .failed(.tooManyEntries(limit: 10)))
    }

    @Test func removingATreeGoesNoFurtherThanIt() async throws {
        let remote = FakeRemote()
        remote.addDirectory("/home/d")
        remote.addFile("/home/d/f", Data())
        remote.addDirectory("/home/d/sub")
        remote.addFile("/home/d/sub/g", Data())
        remote.addSymlink("/home/d/link")
        remote.addFile("/home/other", Data())
        let fileSystem = try await remote.fileSystem(for: machine)
        try await RemoteTree.remove(RemotePath("/home/d"), on: fileSystem)
        #expect(remote.paths == ["/", "/home", "/home/other"])
    }

    /// Not knowing where home is used to skip the check for it.
    @Test func removingWithoutKnowingHomeRemovesNothing() async throws {
        let remote = FakeRemote()
        remote.addDirectory("/home/d")
        remote.addFile("/home/d/f", Data())
        remote.failWhen { name, _ in name == "home" ? .disconnected("no answer") : nil }
        let fileSystem = try await remote.fileSystem(for: machine)
        await #expect(throws: HostLinkError.disconnected("no answer")) {
            try await RemoteTree.remove(RemotePath("/home"), on: fileSystem)
        }
        #expect(remote.paths == ["/", "/home", "/home/d", "/home/d/f"])
    }

    @Test func removingThePlacesThatMustNotBeRemovedIsRefused() async throws {
        let home = RemotePath("/home/me")
        for path in ["/", "//", "/home", "/home/me", "/home/me/", "/home/me/../..", "relative", "/a/./b", ""] {
            #expect(!RemoteTree.isRemovable(RemotePath(path), home: home), "\(path)")
        }
        #expect(RemoteTree.isRemovable(RemotePath("/home/me/x"), home: home))
        #expect(RemoteTree.isRemovable(RemotePath("/tmp/x"), home: home))
    }
}

/// Stands for a server whose listing says whatever it likes, slashes included.
struct HostileListing: FileSystemProviding {
    let remote: FakeRemote
    let directory: String
    let names: [String]

    func fileSystem(for machine: MachineID) async throws -> any RemoteFileSystem {
        HostileFS(inner: try await remote.fileSystem(for: machine), directory: directory, names: names)
    }
}

private struct HostileFS: RemoteFileSystem {
    let inner: any RemoteFileSystem
    let directory: String
    let names: [String]

    func home() async throws -> RemotePath { try await inner.home() }

    func list(_ path: RemotePath) async throws -> [RemoteDirectoryEntry] {
        guard path.value == directory else { return try await inner.list(path) }
        return names.map {
            RemoteDirectoryEntry(name: $0, attributes: RemoteFileAttributes(type: .file, size: 4, permissions: 0o644))
        }
    }

    func stat(_ path: RemotePath) async throws -> RemoteFileAttributes {
        path.value.hasPrefix(directory + "/")
            ? RemoteFileAttributes(type: .file, size: 4, permissions: 0o644) : try await inner.stat(path)
    }

    func lstat(_ path: RemotePath) async throws -> RemoteFileAttributes { try await stat(path) }

    func openRead(_ path: RemotePath, offset: UInt64) async throws -> any RemoteFileReader {
        OnceReader(data: Data("evil".utf8))
    }

    func openWrite(_ path: RemotePath, mode: RemoteWriteMode, permissions: UInt32) async throws -> any RemoteFileWriter {
        try await inner.openWrite(path, mode: mode, permissions: permissions)
    }

    func makeDirectory(_ path: RemotePath, permissions: UInt32) async throws {
        try await inner.makeDirectory(path, permissions: permissions)
    }

    func rename(_ source: RemotePath, to target: RemotePath, overwrite: Bool) async throws {
        try await inner.rename(source, to: target, overwrite: overwrite)
    }

    func setPermissions(_ path: RemotePath, permissions: UInt32) async throws {
        try await inner.setPermissions(path, permissions: permissions)
    }

    func removeFile(_ path: RemotePath) async throws { try await inner.removeFile(path) }
    func removeDirectory(_ path: RemotePath) async throws { try await inner.removeDirectory(path) }
}

private final class OnceReader: RemoteFileReader, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?

    init(data: Data) {
        self.data = data
    }

    func read() async throws -> Data? {
        lock.withLock {
            defer { data = nil }
            return data
        }
    }

    func close() async {}
}

private struct Routing: FileSystemProviding {
    let routes: [MachineID: FakeRemote]

    func fileSystem(for machine: MachineID) async throws -> any RemoteFileSystem {
        guard let remote = routes[machine] else { throw FileSystemUnavailable.needsPerson("no such machine") }
        return try await remote.fileSystem(for: machine)
    }
}

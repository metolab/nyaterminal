import Darwin
import Foundation
import HostLink
@testable import LocalHostLink
import os
import Testing

private func withFiles(_ body: (any RemoteFileSystem, RemotePath) async throws -> Void) async throws {
    let directory = "/tmp/nya-lfs-\(UUID().uuidString.prefix(8))"
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: directory) }
    let link = LocalHostLink(options: LocalHostLinkOptions(home: directory, inherited: [:]))
    try await body(try await link.fileSystem(), RemotePath(directory))
}

private func write(_ text: String, to path: RemotePath, on files: any RemoteFileSystem, mode: RemoteWriteMode = .createNew) async throws {
    let writer = try await files.openWrite(path, mode: mode, permissions: 0o640)
    try await writer.write(Data(text.utf8))
    try await writer.finish()
}

private func read(_ path: RemotePath, on files: any RemoteFileSystem, offset: UInt64 = 0) async throws -> String {
    let reader = try await files.openRead(path, offset: offset)
    var collected = Data()
    while let chunk = try await reader.read() { collected.append(chunk) }
    await reader.close()
    return String(decoding: collected, as: UTF8.self)
}

private func expectFailure(_ failure: FileSystemFailure, _ body: () async throws -> Void) async {
    do {
        try await body()
        Issue.record("expected \(failure)")
    } catch HostLinkError.fileSystem(let kind, _) {
        #expect(kind == failure)
    } catch {
        Issue.record("unexpected \(error)")
    }
}

@Suite(.timeLimit(.minutes(2))) struct LocalFileSystemTests {
    @Test func homeIsTheLinksHome() async throws {
        try await withFiles { files, root in
            let home = try await files.home()
            #expect(home == root)
        }
    }

    @Test func writeModes() async throws {
        try await withFiles { files, root in
            let file = root.appending("a")
            try await write("hello", to: file, on: files)
            #expect(try await files.stat(file).permissions == 0o640)
            await expectFailure(.alreadyExists) { try await write("x", to: file, on: files) }
            try await write("!", to: file, on: files, mode: .append)
            #expect(try await read(file, on: files) == "hello!")
            try await write("J", to: file, on: files, mode: .resume(offset: 0))
            #expect(try await read(file, on: files) == "Jello!")
            #expect(try await read(file, on: files, offset: 4) == "o!")
            try await write("new", to: file, on: files, mode: .truncate)
            #expect(try await read(file, on: files) == "new")
            await expectFailure(.notFound) { try await write("x", to: root.appending("none"), on: files, mode: .resume(offset: 0)) }
        }
    }

    @Test func aListingDoesNotFollowSymlinks() async throws {
        try await withFiles { files, root in
            try await files.makeDirectory(root.appending("d"), permissions: 0o755)
            try await write("x", to: root.appending("f"), on: files)
            symlink(root.appending("d").value, root.appending("l").value)
            let entries = try await files.list(root).sorted { $0.name < $1.name }
            #expect(entries.map(\.name) == ["d", "f", "l"])
            #expect(entries.map(\.attributes.type) == [.directory, .file, .symlink])
            #expect(try await files.stat(root.appending("l")).type == .directory)
            #expect(try await files.lstat(root.appending("l")).type == .symlink)
            let cut = try await files.list(root, limit: 2)
            #expect(cut.entries.count == 2 && cut.isTruncated)
        }
    }

    /// A Mac can hold such names on HFS, a network mount or an image, and APFS refuses them with `EILSEQ`. So where the file system
    /// says no, this checks the path comes through as bytes and not as a lookalike.
    @Test func aNameThatIsNotTextIsUsedAsBytes() async throws {
        try await withFiles { files, root in
            let bad = root.appending(RemoteDirectoryEntry(rawName: [0x63, 0xE9, 0x2E, 0x74], attributes: .init(type: .file)))
            #expect(!bad.isValidText)
            #expect(bad.bytes.suffix(4) == [0x63, 0xE9, 0x2E, 0x74])
            do {
                try await write("x", to: bad, on: files)
            } catch HostLinkError.fileSystem {
                return
            }
            let entry = try await files.list(root).first
            #expect(entry?.rawName == [0x63, 0xE9, 0x2E, 0x74])
            #expect(entry?.name.contains("\u{FFFD}") == true)
            #expect(try await read(root.appending(try #require(entry)), on: files) == "x")
            try await files.removeFile(root.appending(try #require(entry)))
        }
    }

    @Test func renameWithoutOverwriteRefusesAnExistingTarget() async throws {
        try await withFiles { files, root in
            let (from, to) = (root.appending("from"), root.appending("to"))
            try await write("1", to: from, on: files)
            try await write("2", to: to, on: files)
            await expectFailure(.alreadyExists) { try await files.rename(from, to: to, overwrite: false) }
            #expect(try await read(to, on: files) == "2")
            try await files.rename(from, to: to, overwrite: true)
            #expect(try await read(to, on: files) == "1")
            await expectFailure(.notFound) { _ = try await files.stat(from) }
        }
    }

    @Test func removingAndPermissions() async throws {
        try await withFiles { files, root in
            let directory = root.appending("d")
            try await files.makeDirectory(directory, permissions: 0o700)
            await expectFailure(.alreadyExists) { try await files.makeDirectory(directory, permissions: 0o700) }
            try await write("x", to: directory.appending("f"), on: files)
            await expectFailure(.notEmpty) { try await files.removeDirectory(directory) }
            try await files.setPermissions(directory.appending("f"), permissions: 0o600)
            #expect(try await files.stat(directory.appending("f")).permissions == 0o600)
            await expectFailure(.notADirectory) { _ = try await files.list(directory.appending("f")) }
            try await files.removeFile(directory.appending("f"))
            try await files.removeDirectory(directory)
            await expectFailure(.notFound) { try await files.removeFile(directory) }
        }
    }

    /// From the cancel itself. What happens before it is this test's own task waiting for a thread, which a busy machine delays.
    @Test func cancellingALongCallAnswersAtOnce() async throws {
        let task = Task {
            try await blockingIO { usleep(2_000_000); return 1 }
        }
        try await Task.sleep(for: .milliseconds(50))
        let cancelled = ContinuousClock.now
        task.cancel()
        await #expect(throws: HostLinkError.cancelled) { _ = try await task.value }
        let took = ContinuousClock.now - cancelled
        print("[local-link] a cancelled call answered in \(took)")
        #expect(took < .seconds(1))
    }

    /// An open whose caller gave up still finishes on its queue. Its descriptor used to be dropped there, open, with nobody to close it.
    @Test func aValueNobodyWaitsForAnyMoreIsHandedBack() async throws {
        let running = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        let handedBack = OSAllocatedUnfairLock<Int?>(initialState: nil)
        let task = Task<Int, any Error> {
            try await blockingIO(on: .global(qos: .utility), unclaimed: { value in handedBack.withLock { $0 = value } }) {
                running.withLock { $0 = true }
                release.wait()
                return 7
            }
        }
        while !running.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(1)) }
        task.cancel()
        #expect((try? await task.value) == nil, "the caller is answered at once")
        release.signal()
        let deadline = ContinuousClock.now + .seconds(3)
        while handedBack.withLock({ $0 }) == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(handedBack.withLock { $0 } == 7)
    }

    /// The third pipe failing used to leave the first two open. Checked by what was closed, not by asking the descriptors: with every
    /// suite in one process, a number closed here is someone else's a moment later, and a child another test starts in the gap before
    /// close-on-exec is set holds a pipe's ends open, so neither the numbers nor the pipes can tell.
    @Test func pipesAreAllOrNothing() throws {
        var made: [(read: Int32, write: Int32)] = []
        var closed: [Int32] = []
        #expect(throws: HostLinkError.self) {
            _ = try LocalSpawn.makePipes(using: {
                guard made.count < 2 else { throw HostLinkError.channelRefused("no more pipes") }
                let pipe = try LocalSpawn.makePipe()
                made.append(pipe)
                return pipe
            }, closing: { descriptor in
                closed.append(descriptor)
                _ = close(descriptor)
            })
        }
        #expect(made.count == 2)
        #expect(Set(closed) == Set(made.flatMap { [$0.read, $0.write] }), "both pipes closed, both ends")
        #expect(closed.count == 4, "each end once")
    }

    /// A cancellation in the gap between looking for one and starting to wait. A call that looked, saw none, and only then began to
    /// wait used to miss it, and answered only when the call itself ended. The seam holds that gap open, so the order is certain.
    @Test func aCancellationBeforeWaitingStartsIsNotMissed() async throws {
        let atTheGap = OSAllocatedUnfairLock(initialState: false)
        let goOn = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let task = Task<Int, any Error> {
            try await blockingIO(on: .global(qos: .utility), beforeWaiting: {
                atTheGap.withLock { $0 = true }
                goOn.wait()
            }) {
                release.wait()
                return 1
            }
        }
        while !atTheGap.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(1)) }
        task.cancel()
        goOn.signal()
        let answered = await withTaskGroup(of: Bool.self) { group in
            group.addTask { (try? await task.value) == nil }
            group.addTask {
                try? await Task.sleep(for: .seconds(3))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            release.signal()
            return first
        }
        #expect(answered, "the cancellation was missed: the call answered only when it ended")
    }
}

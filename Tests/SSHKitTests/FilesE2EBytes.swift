import Foundation
import HostLink
import os
import Testing
import Transfers

// What M5 added to files, on a real server. A Mac's APFS refuses names that are not UTF-8, so `nonTextNames` says when it could not run.

extension FilesScenario {
    /// A name in another encoding can be listed, opened, fetched, renamed and removed, and a directory so named can be walked.
    /// Returns false if the server's file system refuses such a name.
    func nonTextNames() async throws -> Bool {
        let root = rig.root + "/bytes"
        let quotedRoot = RemoteCommand.quoted(root)
        // `caf\351` is `café` in Latin-1, which is not UTF-8.
        let made = try await rig.run(
            #"mkdir -p \#(quotedRoot) && cd \#(quotedRoot) && printf inside > "$(printf 'caf\351.txt')" && "#
                + #"mkdir "$(printf 'd\351r')" && printf deep > "$(printf 'd\351r')/f.txt" && echo made"#
        )
        guard made.contains("made") else {
            print("[files-e2e] this file system refuses names that are not UTF-8: \(made)")
            try await rig.run("rm -rf \(quotedRoot)")
            return false
        }
        let files = try await rig.fileSystem(for: rig.machine)
        let directory = RemotePath(root)
        let entries = try await files.list(directory)
        let file = try #require(entries.first { $0.rawName == Array("caf".utf8) + [0xE9] + Array(".txt".utf8) })
        let folder = try #require(entries.first { $0.rawName == [0x64, 0xE9, 0x72] })
        #expect(file.name.contains("\u{FFFD}"))
        let path = directory.appending(file)
        #expect(!path.isValidText)
        #expect(try await files.stat(path).size == 6)

        let center = TransferCenter(provider: rig)
        let down = local.appendingPathComponent("bytes-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: down, withIntermediateDirectories: true)
        let fetched = await center.enqueue(.download(remote: path, toDirectory: down, policy: .overwrite), on: rig.machine)
        let walked = await center.enqueue(
            .download(remote: directory.appending(folder), toDirectory: down, policy: .overwrite), on: rig.machine
        )
        await center.waitForAll(on: rig.machine)
        #expect(await center.record(fetched, on: rig.machine)?.state == .finished)
        #expect(await center.record(walked, on: rig.machine)?.state == .finished)
        let landed = try #require(try FileManager.default.contentsOfDirectory(atPath: down.path).first { $0.hasPrefix("caf") })
        #expect(try Data(contentsOf: down.appendingPathComponent(landed)) == Data("inside".utf8))
        let walkedName = try #require(try FileManager.default.contentsOfDirectory(atPath: down.path).first { $0.hasPrefix("d") })
        #expect(try Data(contentsOf: down.appendingPathComponent(walkedName).appendingPathComponent("f.txt")) == Data("deep".utf8))

        try await files.rename(path, to: directory.appending("clean.txt"), overwrite: false)
        #expect(try await rig.run("cat \(RemoteCommand.quoted(root + "/clean.txt"))") == "inside")
        try await RemoteTree.remove(directory.appending(folder), on: files)
        #expect(try await files.list(directory).map(\.name) == ["clean.txt"])
        try await rig.run("rm -rf \(quotedRoot)")
        print("[files-e2e] a name that is not UTF-8: listed, fetched, walked, renamed, removed")
        return true
    }

    /// Another call on the same connection during a long listing. Before M5 it waited for all of it.
    func aListingDoesNotHoldUpOthers(_ directory: RemotePath) async throws {
        let files = try await rig.fileSystem(for: rig.machine)
        let root = RemotePath(rig.root)
        let idle = ContinuousClock.now
        _ = try await files.stat(root)
        let alone = ContinuousClock.now - idle
        let started = ContinuousClock.now
        let finished = OSAllocatedUnfairLock(initialState: false)
        let listing = Task {
            defer { finished.withLock { $0 = true } }
            return try await files.list(directory, limit: 100_000)
        }
        var worst = Duration.zero
        var answered = 0
        var whileListing = true
        while whileListing {
            let asked = ContinuousClock.now
            _ = try await files.stat(root)
            worst = max(worst, ContinuousClock.now - asked)
            answered += 1
            try await Task.sleep(for: .milliseconds(20))
            if ContinuousClock.now - started > .seconds(60) { whileListing = false }
            if finished.withLock({ $0 }) { whileListing = false }
        }
        let count = try await listing.value.entries.count
        let took = ContinuousClock.now - started
        print("[files-e2e] during a listing of \(count) taking \(took): \(answered) other calls, worst \(worst), alone \(alone)")
        // Only meaningful when the listing takes real time, as over a network.
        if took > .seconds(1) { #expect(worst < took / 2, "a call waited for most of a listing") }
    }
}

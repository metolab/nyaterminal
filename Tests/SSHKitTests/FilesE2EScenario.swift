import CryptoKit
import Darwin
import Domain
import Foundation
import HostLink
import Testing
import Transfers

// Real SFTP on a real server: the fixture's sshd, or lyn. Print lines tagged `[files-e2e]` are what the phase's report quotes.

/// A real link with guarded files, under one root.
struct FilesRig: FileSystemProviding {
    let machine = MachineID()
    let link: any HostLink
    /// For setting things up and checking, as another client would. Commands are fixed strings, with quoted paths under `root`.
    let shell: any HostLink
    let root: String
    /// Ends the connection SFTP is on, whatever else that takes with it.
    let cut: @Sendable () async throws -> Void
    /// How to take a file's SHA-256 on the far side.
    let sha256Command: String
    /// A disk is so fast that a scenario meant to catch a transfer in the middle would find it over. `nil` over a network.
    var chunkDelay: Duration?

    func fileSystem(for machine: MachineID) async throws -> any RemoteFileSystem {
        let guarded = GuardedFileSystem(inner: try await link.fileSystem(), roots: [root], log: nil)
        guard let chunkDelay else { return guarded }
        return PacedFileSystem(inner: guarded, delay: chunkDelay)
    }

    @discardableResult
    func run(_ command: String) async throws -> String {
        let stream = try await shell.exec(RemoteCommand(loginShellLine: command))
        let output = try await stream.readToEnd()
        let stderr = await stream.stderrTail()
        await stream.close()
        return String(decoding: output, as: UTF8.self) + String(decoding: stderr, as: UTF8.self)
    }

    func remoteSHA(_ path: String) async throws -> String {
        let output = try await run("\(sha256Command) \(RemoteCommand.quoted(path))")
        return String(output.prefix(64))
    }
}

/// The largest this process's footprint has been, sampled.
final class MemoryWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: UInt64 = 0
    private var task: Task<Void, Never>?
    let baseline: UInt64

    init() {
        baseline = Self.resident()
        peak = baseline
        task = Task { [weak self] in
            while !Task.isCancelled {
                self?.sample()
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
    }

    private func sample() {
        let now = Self.resident()
        lock.withLock { peak = max(peak, now) }
    }

    /// What it grew by, in MiB.
    func finish() -> Double {
        task?.cancel()
        sample()
        return lock.withLock { Double(peak - min(peak, baseline)) / 1_048_576 }
    }

    static func resident() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let code = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return code == KERN_SUCCESS ? info.phys_footprint : 0
    }
}

struct FilesScenario {
    let rig: FilesRig
    let local: URL

    private var machine: MachineID { rig.machine }
    private func quoted(_ path: String) -> String { RemoteCommand.quoted(path) }

    private func center(limits: TransferLimits = .standard) -> TransferCenter {
        TransferCenter(provider: rig, limits: limits)
    }

    private func quickRetries() -> TransferLimits {
        var limits = TransferLimits()
        limits.retryBase = .milliseconds(200)
        limits.retryMaximum = .seconds(2)
        limits.maxAttempts = 30
        return limits
    }

    private func wait(
        _ what: String, within limit: Duration = .seconds(120), _ condition: () async throws -> Bool
    ) async throws {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < limit {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw LabTimeout(description: "timed out waiting for \(what)")
    }

    private func bytesDone(_ center: TransferCenter, _ id: TransferID) async -> UInt64 {
        await center.record(id, on: machine)?.progress.bytesDone ?? 0
    }

    /// Writes a big file in pieces and says its SHA-256, holding only one piece at a time.
    private func makeFile(_ name: String, megabytes: Int) throws -> (URL, String) {
        let url = local.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var pattern = PatternBytes(seed: UInt64(megabytes))
        var hash = SHA256()
        for _ in 0..<megabytes {
            let chunk = pattern.next(1_048_576)
            hash.update(data: chunk)
            try handle.write(contentsOf: chunk)
        }
        return (url, hash.finalize().map { String(format: "%02x", $0) }.joined())
    }

    private func sha(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func localDirectory(_ name: String) throws -> URL {
        let url = local.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func noParts(in directory: String) async throws -> Bool {
        let listing = try await rig.run("ls -A \(quoted(directory))")
        return !listing.contains(SafeName.prefix)
    }

    /// With `NYA_SPEED_TEST`: where an upload stands, every 10 seconds, so that a slow link and a stall can be told apart afterwards.
    private func progressLog(_ center: TransferCenter, _ id: TransferID) -> Task<Void, Never>? {
        guard ProcessInfo.processInfo.environment["NYA_SPEED_TEST"] != nil else { return nil }
        let machine = machine
        return Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                let record = await center.record(id, on: machine)
                print("[files-e2e] progress \(record?.progress.bytesDone ?? 0) bytes, \(String(describing: record?.state))")
            }
        }
    }

    // MARK: Big files

    /// - Parameter memoryBound: footprint growth allowed, for the whole process. `nil` only where other suites share the process and a
    ///   dedicated run keeps the bound, see `LocalFilesMemoryTests`.
    func bigRoundTrip(megabytes: Int = 200, memoryBound: Double? = 64) async throws {
        let remoteDirectory = rig.root + "/big"
        try await rig.run("mkdir -p \(quoted(remoteDirectory))")
        let (file, digest) = try makeFile("big.bin", megabytes: megabytes)
        let center = center()
        var watch = MemoryWatch()
        var start = ContinuousClock.now
        let up = await center.enqueue(
            .upload(local: file, toDirectory: RemotePath(remoteDirectory), policy: .ask), on: machine
        )
        let progress = progressLog(center, up)
        await center.waitForAll(on: machine)
        progress?.cancel()
        let upTime = ContinuousClock.now - start
        let upGrowth = watch.finish()
        #expect(await center.record(up, on: machine)?.state == .finished)
        let remoteDigest = try await rig.remoteSHA(remoteDirectory + "/big.bin")
        #expect(remoteDigest == digest, "the file on the server is not what was sent")
        print("[files-e2e] upload \(megabytes) MB in \(upTime), footprint grew \(upGrowth) MiB, sha256 equal: \(remoteDigest == digest)")
        if let memoryBound { #expect(upGrowth < memoryBound, "memory is not bounded: \(upGrowth) MiB") }

        let down = try localDirectory("down")
        watch = MemoryWatch()
        start = ContinuousClock.now
        let id = await center.enqueue(
            .download(remote: RemotePath(remoteDirectory + "/big.bin"), toDirectory: down, policy: .ask), on: machine
        )
        await center.waitForAll(on: machine)
        let downTime = ContinuousClock.now - start
        let downGrowth = watch.finish()
        #expect(await center.record(id, on: machine)?.state == .finished)
        let localDigest = try sha(of: down.appendingPathComponent("big.bin"))
        #expect(localDigest == digest)
        print("[files-e2e] download \(megabytes) MB in \(downTime), footprint grew \(downGrowth) MiB, sha256 equal: \(localDigest == digest)")
        if let memoryBound { #expect(downGrowth < memoryBound, "memory is not bounded: \(downGrowth) MiB") }
        try await rig.run("rm -f \(quoted(remoteDirectory + "/big.bin"))")
    }

    // MARK: Cancelling

    func cancelMidTransfer() async throws {
        let directory = rig.root + "/cancel"
        try await rig.run("mkdir -p \(quoted(directory)) && printf 'the good copy' > \(quoted(directory + "/victim.bin"))")
        let (file, _) = try makeFile("victim.bin", megabytes: 64)
        let center = center()
        let up = await center.enqueue(
            .upload(local: file, toDirectory: RemotePath(directory), policy: .overwrite), on: machine
        )
        try await wait("upload bytes") { await bytesDone(center, up) > 1_000_000 }
        #expect(!(try await noParts(in: directory)), "a temporary file should be there while it runs")
        await center.cancel(up, on: machine)
        await center.waitForAll(on: machine)
        #expect(await center.record(up, on: machine)?.state == .cancelled)
        try await wait("the part to go", within: .seconds(15)) { try await noParts(in: directory) }
        #expect(try await rig.run("cat \(quoted(directory + "/victim.bin"))") == "the good copy", "the target was touched")

        try await rig.run("cp \(quoted(directory + "/victim.bin")) \(quoted(directory + "/small")); dd if=/dev/zero of=\(quoted(directory + "/large")) bs=1048576 count=64 2>/dev/null")
        let down = try localDirectory("cancel-down")
        try Data("mine".utf8).write(to: down.appendingPathComponent("large"))
        let id = await center.enqueue(
            .download(remote: RemotePath(directory + "/large"), toDirectory: down, policy: .overwrite), on: machine
        )
        try await wait("download bytes") { await bytesDone(center, id) > 1_000_000 }
        await center.cancel(id, on: machine)
        await center.waitForAll(on: machine)
        #expect(await center.record(id, on: machine)?.state == .cancelled)
        #expect(try FileManager.default.contentsOfDirectory(atPath: down.path) == ["large"], "a part was left")
        #expect(try Data(contentsOf: down.appendingPathComponent("large")) == Data("mine".utf8))
        print("[files-e2e] cancel: no partial target, old files intact, both ways")
    }

    // MARK: Losing the connection

    func connectionKilled() async throws {
        let directory = rig.root + "/kill"
        try await rig.run("mkdir -p \(quoted(directory))")
        let (file, digest) = try makeFile("killed.bin", megabytes: 96)
        let center = center(limits: quickRetries())
        let up = await center.enqueue(
            .upload(local: file, toDirectory: RemotePath(directory), policy: .ask), on: machine
        )
        try await wait("upload bytes") { await bytesDone(center, up) > 10_000_000 }
        let before = await bytesDone(center, up)
        try await rig.cut()
        try await wait("the job to notice") {
            if case .reconnecting = await center.record(up, on: machine)?.state { return true }
            return await center.record(up, on: machine)?.state.isFinal == true
        }
        await center.waitForAll(on: machine)
        #expect(await center.record(up, on: machine)?.state == .finished)
        let remoteDigest = try await rig.remoteSHA(directory + "/killed.bin")
        #expect(remoteDigest == digest, "resumed upload differs")
        #expect(try await noParts(in: directory))
        print("[files-e2e] upload killed at \(before) bytes, resumed, sha256 equal: \(remoteDigest == digest)")

        let down = try localDirectory("kill-down")
        let id = await center.enqueue(
            .download(remote: RemotePath(directory + "/killed.bin"), toDirectory: down, policy: .ask), on: machine
        )
        try await wait("download bytes") { await bytesDone(center, id) > 10_000_000 }
        let beforeDown = await bytesDone(center, id)
        try await rig.cut()
        await center.waitForAll(on: machine)
        #expect(await center.record(id, on: machine)?.state == .finished)
        let localDigest = try sha(of: down.appendingPathComponent("killed.bin"))
        #expect(localDigest == digest, "resumed download differs")
        #expect(try FileManager.default.contentsOfDirectory(atPath: down.path) == ["killed.bin"])
        print("[files-e2e] download killed at \(beforeDown) bytes, resumed, sha256 equal: \(localDigest == digest)")
    }

    // MARK: A big directory

    /// Made with one remote command, since going through SFTP one file at a time is what is not being measured here.
    func bigDirectory(entries: Int = 12_000) async throws -> (RemotePath, Duration) {
        let directory = rig.root + "/many"
        try await rig.run("mkdir -p \(quoted(directory)) && cd \(quoted(directory)) && seq 1 \(entries) | sed 's/^/entry-/' | xargs touch")
        let fileSystem = try await fileSystem(for: machine)
        let start = ContinuousClock.now
        let listing = try await fileSystem.list(RemotePath(directory), limit: 100_000)
        let took = ContinuousClock.now - start
        #expect(listing.entries.count == entries)
        #expect(!listing.isTruncated)
        print("[files-e2e] listed \(entries) entries in \(took)")
        let cut = try await fileSystem.list(RemotePath(directory), limit: 100)
        #expect(cut.entries.count == 100)
        #expect(cut.isTruncated)
        return (RemotePath(directory), took)
    }

    private func fileSystem(for machine: MachineID) async throws -> any RemoteFileSystem {
        try await rig.fileSystem(for: machine)
    }

    func directoryRoundTrip(files: Int = 150) async throws {
        let directory = rig.root + "/tree"
        try await rig.run(
            "mkdir -p \(quoted(directory + "/a/b")) && cd \(quoted(directory)) && seq 1 \(files) | sed 's/^/f-/' | xargs -I{} sh -c 'echo {} > a/b/{}'; "
            + "echo top > top; ln -s /etc/hostname link; ln -s .. loop; chmod 750 top; mkfifo pipe"
        )
        let center = center()
        let down = try localDirectory("tree-down")
        let start = ContinuousClock.now
        let id = await center.enqueue(.download(remote: RemotePath(directory), toDirectory: down, policy: .ask), on: machine)
        await center.waitForAll(on: machine)
        let record = await center.record(id, on: machine)
        #expect(record?.state == .finished)
        let names = try FileManager.default.subpathsOfDirectory(atPath: down.path)
        #expect(names.filter { $0.hasPrefix("tree/a/b/f-") }.count == files)
        #expect(!names.contains("tree/link"), "a symlink was followed")
        #expect(!names.contains { $0.hasPrefix("tree/loop") }, "a symlink was followed")
        #expect(!names.contains("tree/pipe"), "a fifo was read")
        #expect(Set(record?.notes.map(\.reason) ?? []) == [.symlink, .specialFile])
        let mode = try FileManager.default.attributesOfItem(atPath: down.appendingPathComponent("tree/top").path)
        #expect((mode[.posixPermissions] as? Int) == 0o750)
        print("[files-e2e] tree of \(files + 1) files down in \(ContinuousClock.now - start), notes \(record?.noteCount ?? 0)")
        let back = rig.root + "/tree-back"
        try await rig.run("mkdir -p \(quoted(back))")
        let up = await center.enqueue(
            .upload(local: down.appendingPathComponent("tree"), toDirectory: RemotePath(back), policy: .ask), on: machine
        )
        await center.waitForAll(on: machine)
        #expect(await center.record(up, on: machine)?.state == .finished)
        let count = try await rig.run("find \(quoted(back)) -type f | wc -l").trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(count == String(files + 1))
    }

    // MARK: Hostile names

    /// Real names on a real file system. A name with a slash cannot exist on one, so that part is `hostileNamesNeverLeaveTheDestination`
    /// in the unit tests, with a server that says whatever it likes.
    func hostileNames() async throws {
        let directory = rig.root + "/hostile"
        let names = [
            "a b", "it's", "$(touch nya-pwned)", "`touch nya-pwned`", "semi;colon", "new\nline", "-rf", "--help", "..data", "...",
            "中文 名.txt", "star*", "q?", "back\\slash", "\u{1b}[31mred", "tab\tname", "\"quoted\"",
        ]
        try await rig.run("mkdir -p \(quoted(directory))")
        for name in names {
            try await rig.run("printf x > \(quoted(directory + "/" + name))")
        }
        let center = center()
        let down = try localDirectory("hostile-down")
        let outerBefore = try FileManager.default.contentsOfDirectory(atPath: local.path)
        let id = await center.enqueue(.download(remote: RemotePath(directory), toDirectory: down, policy: .ask), on: machine)
        await center.waitForAll(on: machine)
        let record = await center.record(id, on: machine)
        #expect(record?.state == .finished)
        #expect(record?.progress.filesDone == names.count, "\(String(describing: record))")
        let landed = try FileManager.default.subpathsOfDirectory(atPath: down.appendingPathComponent("hostile").path)
        #expect(landed.count == names.count, "\(landed)")
        #expect(landed.allSatisfy { !$0.contains("\u{1b}") && !$0.contains("\n") && !$0.contains("\t") }, "\(landed)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: local.path).count == outerBefore.count)
        let remoteList = try await rig.run("ls -A \(quoted(directory))")
        #expect(!remoteList.split(separator: "\n").contains("nya-pwned"), "a name ran as a command")
        print("[files-e2e] hostile names: \(names.count) down, control characters mapped, nothing outside")

        let back = rig.root + "/hostile-back"
        try await rig.run("mkdir -p \(quoted(back))")
        let source = try localDirectory("hostile-up")
        for name in names where !name.contains("\u{1b}") && !name.contains("\n") && !name.contains("\t") {
            try Data("y".utf8).write(to: source.appendingPathComponent(name))
        }
        let up = await center.enqueue(.upload(local: source, toDirectory: RemotePath(back), policy: .ask), on: machine)
        await center.waitForAll(on: machine)
        #expect(await center.record(up, on: machine)?.state == .finished)
        let count = try await rig.run("find \(quoted(back)) -type f | wc -l").trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(count == String(try FileManager.default.contentsOfDirectory(atPath: source.path).count))
    }

    // MARK: Permission denied

    /// `true` if it was really tried. On lyn this runs as root, which no permission bits stop, so it takes an immutable file, which /tmp
    /// may not support.
    @discardableResult
    func permissionDenied() async throws -> Bool {
        let directory = rig.root + "/denied"
        try await rig.run("mkdir -p \(quoted(directory)) && printf secret > \(quoted(directory + "/locked")); chmod 000 \(quoted(directory + "/locked"))")
        let isRoot = try await rig.run("id -u").trimmingCharacters(in: .whitespacesAndNewlines) == "0"
        if isRoot {
            let result = try await rig.run("chattr +i \(quoted(directory + "/locked")) 2>&1 && lsattr \(quoted(directory + "/locked"))")
            guard result.contains("i") , !result.contains("Inappropriate"), !result.contains("Operation not supported") else {
                print("[files-e2e] permission denied not tried: running as root, and no immutable flag here: \(result)")
                return false
            }
        }
        defer {
            if isRoot { Task { _ = try? await rig.run("chattr -i \(quoted(directory + "/locked"))") } }
        }
        let center = center()
        let source = try localDirectory("denied-up")
        let file = source.appendingPathComponent("locked")
        try Data("new".utf8).write(to: file)
        let up = await center.enqueue(.upload(local: file, toDirectory: RemotePath(directory), policy: .overwrite), on: machine)
        await center.waitForAll(on: machine)
        let upState = await center.record(up, on: machine)?.state
        print("[files-e2e] overwriting a locked file: \(String(describing: upState))")
        if !isRoot {
            // Not root, so reading it is refused too.
            let down = try localDirectory("denied-down")
            let id = await center.enqueue(
                .download(remote: RemotePath(directory + "/locked"), toDirectory: down, policy: .ask), on: machine
            )
            await center.waitForAll(on: machine)
            guard case .failed(.permissionDenied) = await center.record(id, on: machine)?.state else {
                Issue.record("expected permission denied")
                return true
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: down.path) == [], "a part was left")
            try await rig.run("chmod 500 \(quoted(directory))")
            let refused = await center.enqueue(.upload(local: file, toDirectory: RemotePath(directory), policy: .keepBoth), on: machine)
            await center.waitForAll(on: machine)
            guard case .failed(.permissionDenied) = await center.record(refused, on: machine)?.state else {
                Issue.record("expected permission denied")
                return true
            }
            try await rig.run("chmod 700 \(quoted(directory))")
        }
        guard case .failed(.permissionDenied) = upState else {
            // The rename goes over a locked file as root and a plain one otherwise, so only a failure here is a claim.
            #expect(!isRoot || upState != .finished, "an immutable file was replaced")
            return true
        }
        return true
    }

    func conflictsOnARealServer() async throws {
        let directory = rig.root + "/conflict"
        try await rig.run("mkdir -p \(quoted(directory)) && printf old > \(quoted(directory + "/f.txt"))")
        let source = try localDirectory("conflict-up")
        let file = source.appendingPathComponent("f.txt")
        try Data("new".utf8).write(to: file)
        let center = center()
        var id = await center.enqueue(.upload(local: file, toDirectory: RemotePath(directory), policy: .keepBoth), on: machine)
        await center.waitForAll(on: machine)
        #expect(await center.record(id, on: machine)?.lastResult == directory + "/f (1).txt")
        #expect(try await rig.run("cat \(quoted(directory + "/f.txt"))") == "old")
        #expect(try await rig.run("cat \(quoted(directory + "/f (1).txt"))") == "new")
        id = await center.enqueue(.upload(local: file, toDirectory: RemotePath(directory), policy: .skip), on: machine)
        await center.waitForAll(on: machine)
        #expect(try await rig.run("cat \(quoted(directory + "/f.txt"))") == "old")
        id = await center.enqueue(.upload(local: file, toDirectory: RemotePath(directory), policy: .ask), on: machine)
        try await wait("the question") {
            if case .waitingForDecision = await center.record(id, on: machine)?.state { return true }
            return false
        }
        await center.resolve(id, on: machine, ConflictAnswer(decision: .overwrite))
        await center.waitForAll(on: machine)
        #expect(try await rig.run("cat \(quoted(directory + "/f.txt"))") == "new")
        #expect(try await noParts(in: directory))
        print("[files-e2e] skip, overwrite, keep both on a real server, rename semantics as assumed")
    }
}

import Domain
import Foundation
import HostLink
import Testing
@testable import Transfers

@Suite(.timeLimit(.minutes(1))) struct QuotingTests {
    @Test func plainPathsStayPlain() throws {
        #expect(try ShellWord.quoted("/home/me/.cache/nyaterminal/paste/nya-ab-c.png") == "/home/me/.cache/nyaterminal/paste/nya-ab-c.png")
    }

    /// The quoted word, read back by a real shell, is the path. Each of these would do something if it were not.
    @Test(arguments: [
        "/tmp/a b", "/tmp/it's", "/tmp/$(touch /tmp/nya-pwned)", "/tmp/`id`", "/tmp/a;b", "/tmp/a&b", "/tmp/a|b", "/tmp/*",
        "/tmp/\"q\"", "/tmp/a\\b", "/tmp/中文", "/tmp/''", "-rf", "~/x", "/tmp/#x", "/tmp/a>b",
    ])
    func hostileNamesReadBackExactly(_ path: String) throws {
        let word = try ShellWord.quoted(path)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf %s \(word)"]
        process.environment = ["PATH": "/usr/bin:/bin"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(String(decoding: output, as: UTF8.self) == path)
        #expect(!FileManager.default.fileExists(atPath: "/tmp/nya-pwned"))
    }

    @Test(arguments: ["/tmp/a\nb", "/tmp/a\rb", "/tmp/\u{1b}[201~", "/tmp/\u{7f}", "/tmp/a\u{0}b"])
    func controlCharactersAreRefused(_ path: String) {
        #expect(throws: PasteFailure.self) { try ShellWord.quoted(path) }
    }

    @Test func aPasteIsOneLineWithSpaces() throws {
        let text = try ShellWord.insertion(for: [RemotePath("/a/b"), RemotePath("/c d/e")])
        #expect(text == "/a/b '/c d/e' ")
    }
}

@Suite(.timeLimit(.minutes(1))) struct PasteNamingTests {
    @Test func namesAreCleanAndKeepTheirExtension() {
        #expect(PasteNaming.uniqueName(for: "shot.png", tag: "abcd1234") == "nya-abcd1234-shot.png")
        #expect(PasteNaming.uniqueName(for: "../../etc/pass wd.txt", tag: "t") == "nya-t-pass_wd.txt")
        #expect(PasteNaming.uniqueName(for: "$(rm -rf ~)`x`;'\n.sh", tag: "t") == "nya-t-_(rm_-rf_~)`x`;'_.sh".replacingOccurrences(of: "(", with: "_").replacingOccurrences(of: ")", with: "_").replacingOccurrences(of: "~", with: "_").replacingOccurrences(of: "`", with: "_").replacingOccurrences(of: ";", with: "_").replacingOccurrences(of: "'", with: "_"))
        #expect(PasteNaming.uniqueName(for: "...", tag: "t") == "nya-t-pasted")
        #expect(PasteNaming.uniqueName(for: "截图.png", tag: "t") == "nya-t-截图.png")
        let long = String(repeating: "x", count: 500) + ".png"
        #expect(PasteNaming.uniqueName(for: long, tag: "t").utf8.count < 120)
        #expect(PasteNaming.uniqueName(for: long, tag: "t").hasSuffix(".png"))
    }

    @Test func twoPastesNeverShareAName() {
        #expect(PasteNaming.uniqueName(for: "a") != PasteNaming.uniqueName(for: "a"))
    }

    @Test func onlyOurNamesAreOurs() {
        #expect(PasteNaming.isOurs("nya-abcd1234-x.png"))
        #expect(!PasteNaming.isOurs("nya-abcd1234-x.png.part"))
        #expect(!PasteNaming.isOurs("notes.txt"))
        #expect(!PasteNaming.isOurs("nya-short"))
    }
}

@Suite(.timeLimit(.minutes(1))) struct PasteUploaderTests {
    private let machine = MachineID()

    @Test func goesToAPrivateDirectoryUnderHome() async throws {
        let remote = FakeRemote()
        let uploader = PasteUploader(provider: remote)
        let paths = try await uploader.upload([.data(Data("png".utf8), suggestedName: "shot.png")], to: machine) { _ in }
        let path = try #require(paths.first?.value)
        #expect(path.hasPrefix("/home/.cache/nyaterminal/paste/nya-"))
        #expect(path.hasSuffix("-shot.png"))
        #expect(remote.node(path)?.data == Data("png".utf8))
        #expect(remote.node(path)?.permissions == 0o600)
        #expect(remote.node("/home/.cache/nyaterminal/paste")?.permissions == 0o700)
        #expect(!remote.paths.contains { $0.hasSuffix(".part") })
    }

    @Test func aFileGoesUpFromDisk() async throws {
        let remote = FakeRemote()
        let local = try TemporaryDirectory()
        let file = try local.write("a b's.txt", Data(repeating: 7, count: 300_000))
        var limits = PasteLimits()
        limits.directory = "/tmp/nyatest/paste"
        remote.addDirectory("/tmp")
        let uploader = PasteUploader(provider: remote, limits: limits)
        let paths = try await uploader.upload([.file(file)], to: machine) { _ in }
        let path = try #require(paths.first?.value)
        #expect(path.hasPrefix("/tmp/nyatest/paste/nya-"))
        #expect(remote.node(path)?.data.count == 300_000)
    }

    @Test func limitsAreLimits() async throws {
        let remote = FakeRemote()
        let local = try TemporaryDirectory()
        var limits = PasteLimits()
        limits.maxItems = 1
        limits.maxTotalBytes = 10
        let uploader = PasteUploader(provider: remote, limits: limits)
        let one = PasteAttachment.data(Data("x".utf8), suggestedName: "x")
        await #expect(throws: PasteFailure.tooMany(limit: 1)) { try await uploader.upload([one, one], to: machine) { _ in } }
        let big = PasteAttachment.data(Data(count: 11), suggestedName: "x")
        await #expect(throws: PasteFailure.tooLarge(limit: 10)) { try await uploader.upload([big], to: machine) { _ in } }
        await #expect(throws: PasteFailure.isDirectory(local.url.lastPathComponent)) {
            try await uploader.upload([.file(local.url)], to: machine) { _ in }
        }
    }

    @Test func aFailedUploadLeavesNoPart() async throws {
        let remote = FakeRemote()
        remote.failWhen { name, path in name == "write" ? .fileSystem(.noSpace, path: path) : nil }
        let uploader = PasteUploader(provider: remote)
        await #expect(throws: HostLinkError.self) {
            try await uploader.upload([.data(Data("x".utf8), suggestedName: "x")], to: machine) { _ in }
        }
        #expect(!remote.paths.contains { $0.contains("nya-") })
    }

    @Test func oldOnesGoAndOnlyOurs() async throws {
        let remote = FakeRemote()
        let directory = "/home/.cache/nyaterminal/paste"
        for path in ["/home/.cache", "/home/.cache/nyaterminal", directory] { remote.addDirectory(path, permissions: 0o700) }
        let old = Date(timeIntervalSinceNow: -8 * 24 * 3600)
        let recent = Date(timeIntervalSinceNow: -3600)
        remote.addFile("\(directory)/nya-00000000-old.png", Data())
        remote.addFile("\(directory)/nya-00000001-new.png", Data())
        remote.addFile("\(directory)/somebody-elses.txt", Data())
        remote.addSymlink("\(directory)/nya-00000002-link")
        remote.update { nodes in
            nodes["\(directory)/nya-00000000-old.png"]?.modified = old
            nodes["\(directory)/nya-00000001-new.png"]?.modified = recent
            nodes["\(directory)/somebody-elses.txt"]?.modified = old
            nodes["\(directory)/nya-00000002-link"]?.modified = old
        }
        let uploader = PasteUploader(provider: remote)
        _ = try await uploader.upload([.data(Data("x".utf8), suggestedName: "x")], to: machine) { _ in }
        #expect(remote.node("\(directory)/nya-00000000-old.png") == nil)
        #expect(remote.node("\(directory)/nya-00000001-new.png") != nil)
        #expect(remote.node("\(directory)/somebody-elses.txt") != nil)
        #expect(remote.node("\(directory)/nya-00000002-link") != nil)
    }

    /// A paste cut off by quitting the app leaves its `.part`. Those of ours go once a day old, and a fresh one may be another paste.
    @Test func unfinishedPartsGoOnceOld() async throws {
        let remote = FakeRemote()
        let directory = "/home/.cache/nyaterminal/paste"
        for path in ["/home/.cache", "/home/.cache/nyaterminal", directory] { remote.addDirectory(path, permissions: 0o700) }
        let names = ["nya-00000000-old.png.part", "nya-00000001-fresh.png.part", "other.part"]
        for name in names { remote.addFile("\(directory)/\(name)", Data()) }
        remote.update { nodes in
            nodes["\(directory)/nya-00000000-old.png.part"]?.modified = Date(timeIntervalSinceNow: -2 * 24 * 3600)
            nodes["\(directory)/nya-00000001-fresh.png.part"]?.modified = Date(timeIntervalSinceNow: -3600)
            nodes["\(directory)/other.part"]?.modified = Date(timeIntervalSinceNow: -30 * 24 * 3600)
        }
        _ = try await PasteUploader(provider: remote).upload([.data(Data("x".utf8), suggestedName: "x")], to: machine) { _ in }
        #expect(remote.node("\(directory)/nya-00000000-old.png.part") == nil)
        #expect(remote.node("\(directory)/nya-00000001-fresh.png.part") != nil)
        #expect(remote.node("\(directory)/other.part") != nil)
    }

    /// A connection that answers its keepalive while `sftp-server` does nothing used to leave a paste uploading for ever.
    @Test func aStalledPasteGivesUpAndSaysSo() async throws {
        let remote = FakeRemote()
        remote.stallForever()
        var transfers = TransferLimits()
        transfers.stallTimeout = .milliseconds(300)
        let uploader = PasteUploader(provider: remote, transfers: transfers)
        let started = ContinuousClock.now
        await #expect(throws: HostLinkError.self) {
            try await uploader.upload([.data(Data(count: 100_000), suggestedName: "x")], to: machine) { _ in }
        }
        #expect(ContinuousClock.now - started < .seconds(10))
        #expect(remote.abandons == 1)
    }

    @Test func pastTheCountTheOldestGoFirst() {
        let files = (0..<5).map { index in
            RemoteDirectoryEntry(
                name: "f\(index)", attributes: RemoteFileAttributes(type: .file, modified: Date(timeIntervalSinceNow: -Double(index) * 60))
            )
        }
        #expect(Set(PasteNaming.expired(files, now: Date(), keepFor: 3600, keepCount: 3)) == ["f4", "f3"])
    }
}

@Suite struct StalePartsTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private func entry(_ name: String, type: RemoteFileType = .file, age: TimeInterval) -> RemoteDirectoryEntry {
        RemoteDirectoryEntry(name: name, attributes: RemoteFileAttributes(type: type, modified: now.addingTimeInterval(-age)))
    }

    @Test func onlyOurExactNamesOldEnoughAndRegular() {
        let old = StaleParts.age + 1
        let names = StaleParts.stale(in: [
            entry(".nyapart-0123456789ab", age: old),
            entry(".nyapart-0123456789ab2", age: old),
            entry(".nyapart-nothexnothex", age: old),
            entry(".nyapart-aaaaaaaaaaaa", age: 60),
            entry(".nyapart-bbbbbbbbbbbb", type: .directory, age: old),
            entry(".nyapart-cccccccccccc", type: .symlink, age: old),
            entry("report.txt", age: old),
            RemoteDirectoryEntry(name: ".nyapart-dddddddddddd", attributes: RemoteFileAttributes(type: .file)),
        ], now: now).map(\.name)
        #expect(names == [".nyapart-0123456789ab"])
    }

    @Test func aTemporaryNameIsWhatItMakes() {
        #expect(SafeName.isTemporaryName(SafeName.temporaryName()))
    }
}

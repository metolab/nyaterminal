import Domain
import Foundation
import HostLink
import Testing
import Transfers
@testable import FeatureFiles

/// A small remote, enough for a browser. Everything is under a home.
final class BrowserRemote: FileSystemProviding, RemoteFileSystem, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: [RemoteDirectoryEntry]] = ["/home/me": [], "/": []]
    private var files: [String: Data] = [:]
    var failure: HostLinkError?
    var delay: Duration?
    private(set) var removed: [String] = []
    private(set) var removedPaths: [RemotePath] = []
    /// Runs before `stat` and `openRead`, by operation and path, to hold them up.
    var gate: (@Sendable (String, RemotePath) async throws -> Void)?
    /// What `stat` says behind a symlink.
    var behindLinks: [String: RemoteFileType] = [:]

    func add(_ name: String, in directory: String = "/home/me", type: RemoteFileType = .file, data: Data = Data(), modified: Date? = nil) {
        lock.withLock {
            let attributes = RemoteFileAttributes(type: type, size: UInt64(data.count), permissions: 0o640, modified: modified)
            entries[directory, default: []].append(RemoteDirectoryEntry(name: name, attributes: attributes))
            if type == .directory { entries[directory + "/" + name] = [] }
            files[directory + "/" + name] = data
        }
    }

    func fileSystem(for machine: MachineID) async throws -> any RemoteFileSystem { self }

    func home() async throws -> RemotePath { RemotePath("/home/me") }

    func list(_ path: RemotePath) async throws -> [RemoteDirectoryEntry] {
        if let delay { try await Task.sleep(for: delay) }
        if let failure { throw failure }
        return try lock.withLock {
            guard let found = entries[path.value] else { throw HostLinkError.fileSystem(.notFound, path: path.value) }
            return found
        }
    }

    func stat(_ path: RemotePath) async throws -> RemoteFileAttributes {
        try await gate?("stat", path)
        if let type = lock.withLock({ behindLinks[path.value] }) { return RemoteFileAttributes(type: type) }
        return try await lstat(path)
    }

    func lstat(_ path: RemotePath) async throws -> RemoteFileAttributes {
        if let failure { throw failure }
        let directory = (path.value as NSString).deletingLastPathComponent
        let name = path.lastComponent
        return try lock.withLock {
            guard let entry = entries[directory]?.first(where: { $0.name == name }) else {
                if entries[path.value] != nil { return RemoteFileAttributes(type: .directory) }
                throw HostLinkError.fileSystem(.notFound, path: path.value)
            }
            return entry.attributes
        }
    }

    func openRead(_ path: RemotePath, offset: UInt64) async throws -> any RemoteFileReader {
        try await gate?("read", path)
        return OneShot(data: lock.withLock { files[path.value] ?? Data() })
    }

    func openWrite(_ path: RemotePath, mode: RemoteWriteMode, permissions: UInt32) async throws -> any RemoteFileWriter {
        throw HostLinkError.fileSystem(.unsupported, path: path.value)
    }

    func makeDirectory(_ path: RemotePath, permissions: UInt32) async throws {
        add(path.lastComponent, in: (path.value as NSString).deletingLastPathComponent, type: .directory)
    }

    func rename(_ source: RemotePath, to target: RemotePath, overwrite: Bool) async throws {
        if let failure { throw failure }
        let directory = (source.value as NSString).deletingLastPathComponent
        lock.withLock {
            guard let index = entries[directory]?.firstIndex(where: { $0.name == source.lastComponent }),
                  let entry = entries[directory]?[index] else { return }
            entries[directory]?[index] = RemoteDirectoryEntry(name: target.lastComponent, attributes: entry.attributes)
        }
    }

    func setPermissions(_ path: RemotePath, permissions: UInt32) async throws {}

    /// A name in another encoding, kept as bytes.
    func addRaw(_ name: [UInt8], in directory: String = "/home/me") {
        lock.withLock {
            let attributes = RemoteFileAttributes(type: .file, size: 0, permissions: 0o640)
            entries[directory, default: []].append(RemoteDirectoryEntry(rawName: name, attributes: attributes))
        }
    }

    func removeFile(_ path: RemotePath) async throws {
        if let failure { throw failure }
        lock.withLock {
            removed.append(path.value)
            removedPaths.append(path)
            entries[(path.value as NSString).deletingLastPathComponent]?.removeAll { $0.name == path.lastComponent }
        }
    }

    func removeDirectory(_ path: RemotePath) async throws {
        lock.withLock {
            removed.append(path.value)
            entries[(path.value as NSString).deletingLastPathComponent]?.removeAll { $0.name == path.lastComponent }
            entries[path.value] = nil
        }
    }
}

private final class OneShot: RemoteFileReader, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?

    init(data: Data) {
        self.data = data
    }

    func read() async throws -> Data? {
        lock.withLock {
            defer { data = nil }
            return data?.isEmpty == true ? nil : data
        }
    }

    func close() async {}
}

@MainActor
private func makeBrowser(_ remote: BrowserRemote) -> FileBrowserModel {
    let center = TransferCenter(provider: remote)
    return FileBrowserModel(machine: MachineID(), dependencies: FilesDependencies(
        fileSystems: remote, transfers: center, downloads: FileManager.default.temporaryDirectory
    ))
}

@MainActor
private func settled(_ model: FileBrowserModel, _ condition: () -> Bool = { true }) async {
    for _ in 0..<2000 {
        if !model.isLoading, condition() { return }
        try? await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("did not settle")
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct FileBrowserTests {
    @Test func startsAtHome() async {
        let remote = BrowserRemote()
        remote.add("notes.txt")
        let model = makeBrowser(remote)
        model.start(at: nil)
        await settled(model) { model.path != nil }
        #expect(model.path == RemotePath("/home/me"))
        #expect(model.rows.map(\.name) == ["notes.txt"])
        #expect(model.breadcrumbs.map(\.title) == ["/", "home", "me"])
    }

    @Test func startsAtAPanesDirectoryWhenThereIsOne() async {
        let remote = BrowserRemote()
        remote.add("project", type: .directory)
        remote.add("x", in: "/home/me/project")
        let model = makeBrowser(remote)
        model.start(at: "/home/me/project")
        await settled(model) { model.path != nil }
        #expect(model.path == RemotePath("/home/me/project"))
    }

    @Test func navigatesAndComesBack() async {
        let remote = BrowserRemote()
        remote.add("sub", type: .directory)
        remote.add("inner", in: "/home/me/sub")
        let model = makeBrowser(remote)
        model.start(at: nil)
        await settled(model) { model.path != nil }
        model.open(model.rows[0])
        await settled(model) { model.path?.lastComponent == "sub" }
        #expect(model.rows.map(\.name) == ["inner"])
        model.goUp()
        await settled(model) { model.path?.lastComponent == "me" }
        #expect(model.rows.map(\.name) == ["sub"])
    }

    @Test func sortKeepsDirectoriesFirstAndHiddenOut() async {
        let remote = BrowserRemote()
        remote.add("b.txt", data: Data(count: 10), modified: Date(timeIntervalSince1970: 3))
        remote.add("a10.txt", data: Data(count: 300), modified: Date(timeIntervalSince1970: 1))
        remote.add("a2.txt", data: Data(count: 20), modified: Date(timeIntervalSince1970: 2))
        remote.add("z-dir", type: .directory)
        remote.add(".hidden")
        remote.add(".nyapart-abc")
        let model = makeBrowser(remote)
        model.start(at: nil)
        await settled(model) { model.path != nil }
        #expect(model.rows.map(\.name) == ["z-dir", "a2.txt", "a10.txt", "b.txt"], "natural order, directories first")
        model.sort = FileSort(key: .size, ascending: false)
        await settled(model) { model.rows.dropFirst().first?.name == "a10.txt" }
        #expect(model.rows.map(\.name) == ["z-dir", "a10.txt", "a2.txt", "b.txt"])
        model.sort = FileSort(key: .modified, ascending: true)
        await settled(model) { model.rows.dropFirst().first?.name == "a10.txt" && model.rows.last?.name == "b.txt" }
        model.showHidden = true
        await settled(model) { model.rows.contains { $0.name == ".hidden" } }
        #expect(!model.rows.contains { $0.name == ".nyapart-abc" }, "temporary files are never shown")
    }

    @Test func errorsSayWhatHappened() async {
        for (error, identifier) in [
            (HostLinkError.fileSystem(.permissionDenied, path: "/x"), "permissionDenied"),
            (HostLinkError.fileSystem(.notFound, path: "/x"), "gone"),
            (HostLinkError.disconnected("lost"), "disconnected"),
            (HostLinkError.authenticationFailed("no"), "machineUnavailable"),
        ] {
            let remote = BrowserRemote()
            remote.failure = error
            let model = makeBrowser(remote)
            model.start(at: "/x")
            await settled(model) { model.failure != nil }
            #expect(model.failure?.identifier == identifier)
            remote.failure = nil
        }
    }

    @Test func newFolderRenameDelete() async {
        let remote = BrowserRemote()
        remote.add("old.txt")
        let model = makeBrowser(remote)
        model.start(at: nil)
        await settled(model) { model.path != nil }
        model.beginNewFolder()
        var entry = try! #require(model.nameEntry)
        entry.text = "fresh"
        await model.commit(entry)
        await settled(model) { model.rows.contains { $0.name == "fresh" } }
        model.beginRename(model.rows.first { $0.name == "old.txt" }!)
        entry = model.nameEntry!
        entry.text = "new.txt"
        await model.commit(entry)
        await settled(model) { model.rows.contains { $0.name == "new.txt" } }
        let target = model.rows.first { $0.name == "new.txt" }!
        #expect(model.pendingDelete == nil)
        model.requestDelete([target])
        #expect(remote.removed.isEmpty, "a request only asks")
        await model.confirmDelete(model.pendingDelete!)
        await settled(model) { !model.rows.contains { $0.name == "new.txt" } }
        #expect(remote.removed == ["/home/me/new.txt"])
    }

    @Test(arguments: ["", "  ", "a/b", "..", ".", "x\u{1b}y", "a\nb"]) func badNamesAreRefused(_ name: String) {
        #expect(FileListing.nameIssue(name) != nil)
    }

    @Test func aNameFromAServerCannotBeUsedToClimbOut() {
        let entries = ["../evil", "/etc", "..", ".", "ok"].map {
            RemoteDirectoryEntry(name: $0, attributes: RemoteFileAttributes(type: .file))
        }
        let rows = FileListing.rows(from: entries, in: RemotePath("/d"), sort: FileSort(), showHidden: true)
        #expect(rows.map(\.name) == ["ok"])
    }

    @Test func anEscapeInANameIsNotShown() {
        let entries = [RemoteDirectoryEntry(name: "a\u{1b}[31mb", attributes: RemoteFileAttributes(type: .file))]
        let rows = FileListing.rows(from: entries, in: RemotePath("/d"), sort: FileSort(), showHidden: true)
        #expect(rows.first?.displayName == "a\u{FFFD}[31mb")
    }

    @Test func aLaterLoadWinsOverAnEarlierOne() async {
        let remote = BrowserRemote()
        remote.add("a", type: .directory)
        remote.add("b", type: .directory)
        remote.add("from-a", in: "/home/me/a")
        remote.add("from-b", in: "/home/me/b")
        remote.delay = .milliseconds(30)
        let model = makeBrowser(remote)
        model.load(RemotePath("/home/me/a"))
        model.load(RemotePath("/home/me/b"))
        await settled(model) { model.path != nil }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(model.path?.lastComponent == "b")
        #expect(model.rows.map(\.name) == ["from-b"])
    }

    /// Sorting a big directory finishes while the main actor is held up on purpose, so it cannot be running there. Measuring a gap on the
    /// main actor said nothing when other tests share it: it read 1.5 s in a full parallel run, none of it from here.
    @Test func aBigDirectoryIsArrangedOffTheMainActor() {
        let entries = (0..<20_000).map {
            RemoteDirectoryEntry(name: "file-\($0).txt", attributes: RemoteFileAttributes(type: .file))
        }
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            _ = await FileBrowserModel.arrange(entries, in: RemotePath("/d"), sort: FileSort(), showHidden: false)
            done.signal()
        }
        #expect(done.wait(timeout: .now() + 30) == .success, "it needs the main actor")
    }

    @Test func permissionsAreSpelled() {
        #expect(FileListing.permissionsText(0o750) == "rwxr-x---")
        #expect(FileListing.permissionsText(0o644) == "rw-r--r--")
        #expect(FileListing.permissionsText(nil) == "---------")
    }

    @Test func aTextPreviewIsCut() async {
        let remote = BrowserRemote()
        remote.add("notes.txt", data: Data("hello".utf8))
        let model = makeBrowser(remote)
        model.start(at: nil)
        await settled(model) { model.path != nil }
        model.beginPreview(model.rows[0])
        let preview = model.preview!
        await preview.load()
        guard case .text(let text, let isCut) = preview.content else {
            Issue.record("expected text, got \(preview.content)")
            return
        }
        #expect(text == "hello")
        #expect(!isCut)
    }

    @Test func binaryIsNotText() {
        guard case .notPreviewable = FilePreviewModel.decodeText(Data([0, 1, 2]), isCut: false) else {
            Issue.record("a NUL is not text")
            return
        }
    }

    @Test func anImageThatLiesIsNotAnImage() async {
        let remote = BrowserRemote()
        remote.add("fake.png", data: Data("not a picture".utf8))
        let model = makeBrowser(remote)
        model.start(at: nil)
        await settled(model) { model.path != nil }
        model.beginPreview(model.rows[0])
        await model.preview!.load()
        guard case .notPreviewable = model.preview!.content else {
            Issue.record("got \(model.preview!.content)")
            return
        }
    }
}

/// The keys of a focused file list, and Quick Look's cache.
@Suite(.timeLimit(.minutes(1))) @MainActor struct FileKeysTests {
    private func browser(_ remote: BrowserRemote, cache: URL) -> FileBrowserModel {
        FileBrowserModel(machine: MachineID(), dependencies: FilesDependencies(
            fileSystems: remote, transfers: TransferCenter(provider: remote), downloads: nil, quickLookCache: cache
        ))
    }

    private func cache() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("quicklook-test-\(UUID().uuidString)")
    }

    /// `a\xff` and `a\xfe` both read `a\u{FFFD}`. As the rows' identity, that name made one stand for the other, and a delete of
    /// one could take the other.
    @Test func namesThatReadTheSameAreStillTwoRows() async throws {
        let remote = BrowserRemote()
        remote.addRaw(Array("a".utf8) + [0xff])
        remote.addRaw(Array("a".utf8) + [0xfe])
        let model = browser(remote, cache: cache())
        model.start(at: nil)
        await settled(model) { model.rows.count == 2 }
        #expect(Set(model.rows.map(\.id)).count == 2)
        let chosen = try #require(model.rows.first { $0.path.bytes.last == 0xfe })
        model.selection = [chosen.id]
        #expect(model.selectedRows.map(\.path) == [chosen.path])
        await model.confirmDelete(PendingFileDelete(rows: model.selectedRows))
        #expect(remote.removedPaths.map(\.bytes) == [chosen.path.bytes], "only the chosen one")
    }

    /// A fetch that was replaced answers late, the way a started SFTP call does, and with `.cancelled` rather than a Swift
    /// cancellation. That answer belongs to no preview showing now.
    @Test(arguments: [HostLinkError.cancelled, .disconnected("gone")])
    func aReplacedPreviewSaysNothingAboutTheNewOne(lateAnswer: HostLinkError) async throws {
        let remote = BrowserRemote()
        remote.add("slow.txt", data: Data("s".utf8))
        remote.add("fast.txt", data: Data("f".utf8))
        remote.gate = { operation, path in
            guard operation == "read", path.lastComponent == "slow.txt" else { return }
            await withCheckedContinuation { done in DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { done.resume() } }
            throw lateAnswer
        }
        let root = cache()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = browser(remote, cache: root)
        model.start(at: nil)
        await settled(model) { model.rows.count == 2 }
        model.beginQuickLook(try #require(model.rows.first { $0.name == "slow.txt" }))
        try await Task.sleep(for: .milliseconds(50))
        model.beginQuickLook(try #require(model.rows.first { $0.name == "fast.txt" }))
        try await Task.sleep(for: .milliseconds(600))
        #expect(model.quickLook.url?.lastPathComponent == "fast.txt", "\(String(describing: model.quickLook.state))")
        model.quickLook.end()
    }

    /// Following a link takes a moment. Going somewhere else meanwhile is where the person is.
    @Test func aLinkAnsweredLateDoesNotTakeThePersonBack() async throws {
        let remote = BrowserRemote()
        remote.add("link", type: .symlink)
        remote.add("other", type: .directory)
        remote.add("target", type: .directory)
        remote.behindLinks["/home/me/link"] = .directory
        remote.add("inside", in: "/home/me/link")
        remote.gate = { operation, path in
            guard operation == "stat", path.lastComponent == "link" else { return }
            await withCheckedContinuation { done in DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { done.resume() } }
        }
        let model = browser(remote, cache: cache())
        model.start(at: nil)
        await settled(model) { model.rows.count == 3 }
        model.open(try #require(model.rows.first { $0.name == "link" }))
        model.load(RemotePath("/home/me/other"))
        try await Task.sleep(for: .milliseconds(600))
        await settled(model)
        #expect(model.path == RemotePath("/home/me/other"))
    }

    @Test func returnOpensAFolderAndSpaceLooksAtAFile() async throws {
        let remote = BrowserRemote()
        remote.add("sub", type: .directory)
        remote.add("notes.txt", data: Data("hello\n".utf8))
        let root = cache()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = browser(remote, cache: root)
        model.start(at: nil)
        await settled(model) { model.rows.count == 2 }
        model.toggleQuickLook()
        #expect(model.quickLook.state == nil, "nothing selected, nothing to look at")
        let file = try #require(model.rows.first { $0.name == "notes.txt" })
        model.selection = [file.id]
        model.toggleQuickLook()
        for _ in 0..<500 where model.quickLook.url == nil { try await Task.sleep(for: .milliseconds(2)) }
        let shown = try #require(model.quickLook.url)
        #expect(try Data(contentsOf: shown) == Data("hello\n".utf8))
        #expect(shown.path.hasPrefix(root.path), "the copy is in the app's own cache")
        model.toggleQuickLook()
        #expect(model.quickLook.state == nil, "Space again closes it")
        #expect(!FileManager.default.fileExists(atPath: shown.path), "and the copy is gone")
        let folder = try #require(model.rows.first { $0.name == "sub" })
        model.selection = [folder.id]
        model.toggleQuickLook()
        #expect(model.quickLook.state == nil, "a folder has nothing to look at")
        model.openSelection()
        await settled(model) { model.path?.lastComponent == "sub" }
        #expect(model.path == RemotePath("/home/me/sub"), "Return opens the folder")
    }

    @Test func aFileOverTheBoundIsNotFetched() async throws {
        let remote = BrowserRemote()
        remote.add("big.bin", data: Data(count: Int(FileQuickLook.sizeLimit) + 1))
        let root = cache()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = browser(remote, cache: root)
        model.start(at: nil)
        await settled(model) { model.rows.count == 1 }
        model.beginQuickLook(model.rows[0])
        guard case .failed = model.quickLook.state else {
            Issue.record("a file over the bound was fetched: \(String(describing: model.quickLook.state))")
            return
        }
        #expect(!FileManager.default.fileExists(atPath: root.path), "nothing was written")
    }
}

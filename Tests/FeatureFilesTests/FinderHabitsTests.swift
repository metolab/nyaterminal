import Domain
import Foundation
import HostLink
import Testing
import Transfers
@testable import FeatureFiles
#if canImport(AppKit)
import AppKit
#endif

@MainActor private func settle(_ model: FileBrowserModel, _ condition: () -> Bool = { true }) async {
    for _ in 0..<2000 {
        if !model.isLoading, condition() { return }
        try? await Task.sleep(for: .milliseconds(2))
    }
    Issue.record("did not settle")
}

/// What a Mac's list does as the Finder's does: a look that stays up while the selection moves, a folder looked at by its icon,
/// ⌘↑ back to the folder come out of, and what was renamed or made selected.
@Suite(.timeLimit(.minutes(1))) @MainActor struct FinderHabitsTests {
    private let cache = FileManager.default.temporaryDirectory.appendingPathComponent("finder-test-\(UUID().uuidString)")

    private func browser(_ remote: BrowserRemote) -> FileBrowserModel {
        FileBrowserModel(machine: MachineID(), dependencies: FilesDependencies(
            fileSystems: remote, transfers: TransferCenter(provider: remote), downloads: nil, quickLookCache: cache
        ))
    }

    private func row(_ model: FileBrowserModel, _ name: String) throws -> FileRow {
        try #require(model.rows.first { $0.name == name })
    }

    @Test func aFolderIsLookedAtByItsIconOnAMacOnly() async throws {
        let remote = BrowserRemote()
        remote.add("sub", type: .directory)
        let model = browser(remote)
        defer { try? FileManager.default.removeItem(at: cache) }
        model.start(at: nil)
        await settle(model) { model.rows.count == 1 }
        let folder = try row(model, "sub")
        model.selection = [folder.id]
        model.toggleQuickLook()
        #expect(model.quickLook.state == nil, "on iOS a folder has nothing to look at")
        model.toggleQuickLook(foldersToo: true)
        #expect(model.quickLook.shown == .icon(folder), "a Mac's panel shows it by its icon")
        model.toggleQuickLook(foldersToo: true)
        #expect(model.quickLook.state == nil, "and Space again ends it")
    }

    @Test func theLookStaysUpWhileTheNextFileComesDown() async throws {
        let remote = BrowserRemote()
        remote.add("sub", type: .directory)
        remote.add("a.txt", data: Data("a".utf8))
        remote.add("b.txt", data: Data("b".utf8))
        remote.gate = { operation, path in
            guard operation == "read", path.lastComponent == "b.txt" else { return }
            try await Task.sleep(for: .milliseconds(300))
        }
        let model = browser(remote)
        defer { try? FileManager.default.removeItem(at: cache) }
        model.start(at: nil)
        await settle(model) { model.rows.count == 3 }
        let (first, second, folder) = (try row(model, "a.txt"), try row(model, "b.txt"), try row(model, "sub"))
        model.selection = [first.id]
        model.toggleQuickLook(foldersToo: true)
        for _ in 0..<500 where model.quickLook.url == nil { try await Task.sleep(for: .milliseconds(2)) }
        let shown = try #require(model.quickLook.url)

        model.selection = [second.id]
        model.quickLookFollowsSelection(foldersToo: true)
        guard case .fetching = model.quickLook.state else {
            Issue.record("b is not coming down: \(String(describing: model.quickLook.state))")
            return
        }
        #expect(model.quickLook.shown == .file(shown, first), "a stays up while b comes down")
        #expect(FileManager.default.fileExists(atPath: shown.path), "with its copy")
        for _ in 0..<500 where model.quickLook.url?.lastPathComponent != "b.txt" {
            try await Task.sleep(for: .milliseconds(2))
        }
        let next = try #require(model.quickLook.url)
        #expect(model.quickLook.shown == .file(next, second))
        #expect(!FileManager.default.fileExists(atPath: shown.path), "a's copy goes once b is there")

        model.selection = [folder.id]
        model.quickLookFollowsSelection(foldersToo: true)
        #expect(model.quickLook.shown == .icon(folder), "a folder on the way keeps the panel up")
        #expect(!FileManager.default.fileExists(atPath: next.path))
        model.selection = [first.id, second.id]
        model.quickLookFollowsSelection(foldersToo: true)
        #expect(model.quickLook.state == nil, "two rows are no one thing to look at")
    }

    @Test func aFileTooBigToFetchIsShownByItsIcon() async throws {
        let remote = BrowserRemote()
        remote.add("big.bin", data: Data(count: Int(FileQuickLook.sizeLimit) + 1))
        let model = browser(remote)
        defer { try? FileManager.default.removeItem(at: cache) }
        model.start(at: nil)
        await settle(model) { model.rows.count == 1 }
        let big = try row(model, "big.bin")
        model.selection = [big.id]
        model.toggleQuickLook(foldersToo: true)
        guard case .failed = model.quickLook.state else {
            Issue.record("fetched: \(String(describing: model.quickLook.state))")
            return
        }
        #expect(model.quickLook.shown == .icon(big))
    }

    @Test func goingUpSelectsTheFolderComeOutOf() async throws {
        let remote = BrowserRemote()
        remote.add("other", type: .directory)
        remote.add("sub", type: .directory)
        let model = browser(remote)
        model.start(at: "/home/me/sub")
        await settle(model) { model.path == RemotePath("/home/me/sub") }
        model.goUp()
        await settle(model) { model.path == RemotePath("/home/me") }
        let folder = try row(model, "sub")
        #expect(model.selection == [folder.id])
        #expect(model.scrollTarget?.rowID == folder.id, "and brought into view")
    }

    @Test func whatWasRenamedOrMadeIsSelected() async throws {
        let remote = BrowserRemote()
        remote.add("old.txt")
        let model = browser(remote)
        model.start(at: nil)
        await settle(model) { model.rows.count == 1 }
        await model.commit(FileNameEntry(purpose: .rename(try row(model, "old.txt")), text: "new.txt"))
        await settle(model) { model.rows.contains { $0.name == "new.txt" } }
        #expect(model.selection == [try row(model, "new.txt").id])
    }

    #if canImport(AppKit)
    private static func key(
        _ characters: String, code: UInt16, _ flags: NSEvent.ModifierFlags = [], type: NSEvent.EventType = .keyDown
    ) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
        ))
    }

    private static func function(_ key: Int) -> String {
        UnicodeScalar(UInt16(key)).map { String(Character($0)) } ?? " "
    }

    /// The table's own keys, as AppKit hands them to it: from the window, or back from Quick Look's panel.
    @Test func theTableHasTheFindersKeys() async throws {
        let remote = BrowserRemote()
        remote.add("sub", type: .directory)
        remote.add("notes.txt", data: Data("hello\n".utf8))
        let model = browser(remote)
        defer { try? FileManager.default.removeItem(at: cache) }
        model.start(at: nil)
        await settle(model) { model.rows.count == 2 }
        let controller = FileTableController(model: model)
        let table = controller.table
        let (folder, notes) = (try row(model, "sub"), try row(model, "notes.txt"))
        model.selection = [notes.id]
        controller.apply(FileTableState(model))
        #expect(table.numberOfRows == 2)
        #expect(table.selectedRowIndexes == [1])

        table.keyDown(with: try Self.key(" ", code: 49))
        #expect(model.quickLook.subject == notes, "Space looks")
        table.keyDown(with: try Self.key(" ", code: 49))
        #expect(model.quickLook.state == nil, "and Space again stops")

        let up = Self.function(NSUpArrowFunctionKey)
        _ = controller.look.previewPanel(nil, handle: try Self.key(up, code: 126, [.numericPad, .function]))
        #expect(model.selection == [folder.id], "an arrow the panel hands back moves the selection")
        #expect(!controller.look.previewPanel(nil, handle: try Self.key(up, code: 126, type: .keyUp)), "but not a release")

        let down = Self.function(NSDownArrowFunctionKey)
        table.keyDown(with: try Self.key(down, code: 125, [.command, .numericPad, .function]))
        await settle(model) { model.path == RemotePath("/home/me/sub") }
        table.keyDown(with: try Self.key(up, code: 126, [.command, .numericPad, .function]))
        await settle(model) { model.path == RemotePath("/home/me") }
        #expect(model.selection == [folder.id], "⌘↓ opens, ⌘↑ comes back to it")

        controller.apply(FileTableState(model))
        table.keyDown(with: try Self.key("\u{7F}", code: 51, [.command]))
        #expect(model.pendingDelete?.rows == [folder], "⌘⌫ asks to delete")
        #expect(table.responds(to: FileListActions.deleteSelectedFiles), "the menu bar's Delete reaches it")
    }
    #endif
}

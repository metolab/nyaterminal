#if DEBUG
import FeatureFiles
import Foundation

/// The Files list as the Finder's, driven by a person's events in the real window: a click selects a row and gives the list the
/// keyboard, Space looks, the arrows move the look with the panel up, sent to the panel as a person's keys go to it then, and Space
/// closes it; Return renames in place, ⌘↓ opens, ⌘↑ comes back, ⌘⌫ asks. Build 20's list passed a test that called the model, while
/// for a person the panel took the keyboard and nothing gave it back.
extension AutomationRun {
    /// The browser of the place the window is at, the shown tab's: each tab has its own.
    func shownBrowser() throws -> FileBrowserModel {
        graph.files.browser(for: try unwrap(graph.selection.filesPlace, "where the window is"))
    }

    /// A press on the row's name, through the window's hit testing, as a person's in the app they are working in.
    func click(fileRow name: String) async throws {
        let id = "files.row.\(name)"
        try await wait("the row \(name)") { graph.frameRecorder.frames[id] != nil }
        let frame = try unwrap(graph.frameRecorder.frames[id], "where \(name) is")
        let window = try unwrap(graph.frameRecorder.windowNumber(of: id), "the window \(name) is in")
        surface.pressInActiveApp(atWindowPoint: CGPoint(x: frame.midX, y: frame.midY), inWindow: window)
        try await settle(.milliseconds(200))
    }

    /// Every column, the size at the far end included, inside what can be seen of the table and of the window: the name gives up
    /// room to the others in a narrow panel, as the Finder's does. Measured where drawn, as a column past the edge was not.
    private func columnsCanBeSeen() throws {
        let frames = graph.frameRecorder.frames
        let visible = try unwrap(frames["files.table.visible"], "the table's visible part")
        let size = try unwrap(frames["files.size.notes.txt"], "the size of notes.txt")
        let panel = try unwrap(frames["panel.column"], "the panel, at the window's trailing edge")
        let seen = size.maxX <= visible.maxX + 0.5 && size.maxX <= panel.maxX + 0.5
        try require(seen, "the size column can be seen (ends \(size.maxX), table \(visible.maxX), panel \(panel.maxX))")
    }

    /// Space on a file, as a person would: the file is fetched into the app's cache, the system's panel shows it, the arrows move
    /// through the list with it up, and Space again closes it and removes the copy.
    func quickLook(_ browser: FileBrowserModel) async throws {
        guard surface.activate() else {
            throw AutomationFailure("the app could not become active: another app is in front, and Quick Look needs it")
        }
        try await waitForBrowser(browser) { !$0.rows.contains(where: \.isHidden) }
        let rows = browser.rows
        let index = try unwrap(rows.firstIndex { $0.name == "notes.txt" }, "notes.txt")
        let around = index > 0 && index + 1 < rows.count && rows[index - 1].isDirectory
        try require(around, "a folder, notes.txt and a file")
        try await click(fileRow: "notes.txt")
        try require(browser.selection == [rows[index].id], "a click selects the row")
        try columnsCanBeSeen()
        surface.typeKeys(" ")
        try await wait("the file fetched for Quick Look") { browser.quickLook.url != nil }
        let copy = try unwrap(browser.quickLook.url, "the copy")
        let fetched = try Data(contentsOf: copy)
        try require(fetched == Data("hello from the machine\n".utf8), "Quick Look has the machine's file")
        try await wait("the Quick Look panel") { self.surface.quickLookIsVisible() }
        try require(true, "Space in the list shows the system's Quick Look")
        try await shoot("mac-20-files-quicklook")
        try await arrows(browser, next: rows[index + 1], above: rows[index - 1], copy: copy)
        surface.typeKeys(" ")
        do {
            try await wait("the panel closed") { !self.surface.quickLookIsVisible() && browser.quickLook.state == nil }
        } catch {
            throw AutomationFailure("\(error), with Quick Look \(String(describing: browser.quickLook.state))")
        }
        try require(true, "Space with the panel up closes it")
    }

    /// ↓ and ↑ with the panel up, to the panel, which hands what it does not use to the list: the look goes with the selection,
    /// and the panel stays up, a folder shown by its icon.
    private func arrows(_ browser: FileBrowserModel, next: FileRow, above: FileRow, copy: URL) async throws {
        surface.sendSpecialKey(.arrowDown)
        try await wait("\(next.name) looked at") { browser.quickLook.url?.lastPathComponent == next.name }
        let moved = browser.selection == [next.id] && surface.quickLookIsVisible()
        try require(moved, "↓ looks at the next file, with the panel up")
        try require(!FileManager.default.fileExists(atPath: copy.path), "and the copy before it goes")
        surface.sendSpecialKey(.arrowUp)
        surface.sendSpecialKey(.arrowUp)
        try await wait("the folder above, by its icon") { browser.quickLook.shown == .icon(above) }
        try require(surface.quickLookIsVisible(), "↑ to a folder shows its icon, and the panel stays up")
    }

    /// The question's Delete, pressed as a person presses it (`pressSheetButton`). The run is in English.
    func confirmDeleteSheet() async throws {
        try await wait("the question's Delete pressed") { self.surface.pressSheetButton(title: "Delete") }
    }

    /// Return renames in place with the name before its extension selected, so typing keeps the kind; ⌘↓ opens a folder and ⌘↑
    /// comes back to it selected; ⌘⌫ asks first, and then deletes.
    func finderKeys(_ browser: FileBrowserModel, home: URL) async throws {
        try await click(fileRow: "second.txt")
        surface.typeKeys("\r")
        try await settle(.milliseconds(300))
        surface.typeKeys("renamed\r")
        try await waitForBrowser(browser) { $0.rows.contains { $0.name == "renamed.txt" } }
        let renamedPath = home.appendingPathComponent("renamed.txt").path
        let renamedThere = FileManager.default.fileExists(atPath: renamedPath)
        try require(renamedThere, "Return renames in place, keeping the extension")
        let renamed = try unwrap(browser.rows.first { $0.name == "renamed.txt" }, "renamed.txt")
        try await wait("the renamed file selected") { browser.selection == [renamed.id] }

        try await click(fileRow: "docs")
        surface.sendSpecialKey(.commandArrowDown)
        try await waitForBrowser(browser) { $0.rows.contains { $0.name == "readme.md" } }
        surface.sendSpecialKey(.commandArrowUp)
        try await waitForBrowser(browser) { $0.rows.contains { $0.name == "renamed.txt" } }
        let docs = try unwrap(browser.rows.first { $0.name == "docs" }, "docs")
        try require(browser.selection == [docs.id], "⌘↓ opens a folder, and ⌘↑ comes back to it, selected")

        surface.sendSpecialKey(.commandDelete)
        try await wait("the question") { browser.pendingDelete != nil }
        try require(browser.pendingDelete?.rows == [docs], "⌘⌫ asks to delete what is selected")
        try await confirmDeleteSheet()
        try await waitForBrowser(browser) { !$0.rows.contains { $0.name == "docs" } }
        try require(true, "and then deletes it")
    }
}
#endif

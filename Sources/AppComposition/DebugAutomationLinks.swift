#if DEBUG
import DesignSystem
import Domain
import FeatureFiles
import FeatureTerminal
import Foundation

/// Paths ⌘-clicked in a terminal, through the window, open in Files on the pane's machine and never through the system.
extension AutomationRun {
    /// An OSC 8 `file:` link to a file far down its folder selects it, brings it into view and previews it. A path written out with
    /// a line previews it at that line, which takes libghostty's own pattern for links. One that is not there shows the nearest
    /// folder that is, and says so. Each preview is closed by its own button, and the keyboard is the terminal's again after it.
    func fileLinks(_ ref: TerminalRef) async throws {
        let browser = graph.files.browser(for: ref.key.machine)
        surface.typeKeys(
            "cd ~ && mkdir -p nya-links/src && touch nya-links/src/f{10..70}.txt"
                + " && printf 'one\\ntwo\\nthree\\n' > nya-links/src/target.txt\r"
        )
        let link = "\\033]8;;file://%s/nya-links/src/target.txt\\033\\\\target-link\\033]8;;\\033\\\\\\n"
        surface.typeKeys("clear; printf '\(link)' \"$PWD\"\r")
        try await commandClick(ref, onFirstRow: "target-link")
        try await wait("the file link in Files") { browser.preview?.row.name == "target.txt" }
        let folder = try unwrap(browser.path, "the folder").value
        let opened = folder.hasSuffix("/nya-links/src") && graph.selection.filesPanel.isOpen
        try require(opened, "an OSC 8 file link opens its folder in Files")
        let target = try unwrap(browser.rows.first { $0.name == "target.txt" }, "the file's row")
        try require(browser.selection == [target.id], "with the file selected")
        try await wait("its text") {
            if case .text(let text, _) = browser.preview?.content { text.contains("two") } else { false }
        }
        try await closePreview(of: browser)
        try await wait("the file's row in view") { self.rowIsInView("target.txt") }
        try require(true, "the selected row is brought into view, far down its folder")
        surface.typeKeys("clear; echo keys-back-in-the-terminal\r")
        try await waitForText(ref, "keys-back-in-the-terminal")

        surface.typeKeys("clear; echo nya-links/src/target.txt:2\r")
        try await commandClick(ref, onFirstRow: "nya-links/src/target.txt:2")
        try await wait("the path with its line") { browser.preview?.line == 2 }
        try require(browser.preview?.row.name == "target.txt", "a path written out opens at its line")
        try await shoot("mac-34-terminal-path-preview")
        try await closePreview(of: browser)

        surface.typeKeys("clear; echo nya-links/src/gone/b.txt:3\r")
        try await commandClick(ref, onFirstRow: "nya-links/src/gone/b.txt:3")
        try await wait("the nearest folder and a notice") { browser.revealMiss != nil && !browser.isLoading }
        // The same folder, though not always spelled the same: the shell's `$PWD` is `/tmp/…`, and the directory herdr reports is
        // the real one, `/private/tmp/…`.
        let shown = browser.path?.value ?? "nothing"
        let nearest = shown.hasSuffix("/nya-links/src") && browser.preview == nil
        try require(nearest, "a path that is not there shows the nearest folder, \(shown)")
        let lookedFor = browser.revealMiss?.lookedFor ?? "nothing"
        try require(lookedFor.hasSuffix("/nya-links/src/gone/b.txt"), "and says what was looked for, \(lookedFor)")
        try await shoot("mac-35-terminal-path-missing")

        surface.typeKeys("clear; rm -rf ~/nya-links\r")
        graph.selection.filesPanel.isOpen = false
        try await wait("the panel to close") { self.panelIsOut() }
    }

    private func commandClick(_ ref: TerminalRef, onFirstRow text: String) async throws {
        try await wait("\(text) on the first row") { self.screen(ref.key.pane, on: ref.key.machine).hasPrefix(text) }
        try await settle()
        try surface.commandClickFirstRow(viewIdentifiedBy: ref.key.pane.rawValue)
    }

    /// By the preview's own button, as a person closes it.
    private func closePreview(of browser: FileBrowserModel) async throws {
        try await wait("the preview's Done") { self.graph.frameRecorder.frames["files.preview.done"] != nil }
        try await settle()
        try pressControl("files.preview.done")
        try await wait("the preview to close") { browser.preview == nil }
        try await settle()
    }

    /// Rows are laid out only where they can be seen, so one whose name reports a frame inside the list's is in view: across too, as
    /// a table wider than the panel can be scrolled past its names.
    private func rowIsInView(_ name: String) -> Bool {
        let frames = graph.frameRecorder.frames
        guard let row = frames["files.row.\(name)"], let list = frames["files.list"] else { return false }
        return row.minY >= list.minY && row.maxY <= list.maxY && row.minX >= list.minX
    }
}
#endif

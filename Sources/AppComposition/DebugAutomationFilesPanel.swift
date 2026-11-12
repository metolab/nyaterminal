#if DEBUG
import Domain
import FeatureTerminal
import FeatureWorkspace
import Foundation
import HostLink

/// The Files panel as each tab's own, on a Mac, in the real window.
extension AutomationRun {
    /// The Files panel is each tab's own: open in one, the other has it as it left it, at once on the first frame, with no slide, and
    /// that tab's terminal laid out as it was, so not resized. With one panel for the window, every other tab was resized to it.
    func filesFollowTheTab() async throws {
        let (second, secondPane) = try shownTab()
        try require(!graph.selection.isFilesOpen, "the new tab starts with Files closed")
        try await switchTab(to: "the first tab", panelIn: false)
        let (first, firstPane) = try shownTab()
        try require(first != second, "the other tab is shown")
        try pressControl("files.toggle")
        try await wait("Files open in the first tab") { self.graph.selection.isFilesOpen && self.panelIsIn() }
        // Somewhere of the first tab's own, which is not its pane's directory.
        let firstBrowser = try shownBrowser()
        firstBrowser.load(RemotePath("/"))
        try await waitForBrowser(firstBrowser) { $0.path == RemotePath("/") }
        try await wait("the root's rows") { self.graph.frameRecorder.frames["files.row.usr"] != nil }
        try await settle(.seconds(1))
        let (firstChanges, secondChanges) = (try gridChanges(firstPane), try gridChanges(secondPane))
        try await switchTab(to: "the second tab", panelIn: false)
        try require(try shownTab().0 == second && !graph.selection.isFilesOpen, "the second tab still has Files closed")
        try require(try gridChanges(secondPane) == secondChanges, "and its terminal is as it was: not resized")
        let secondBrowser = try shownBrowser()
        let ownBrowser = secondBrowser !== firstBrowser && secondBrowser.path != RemotePath("/")
        try require(ownBrowser, "with a browser of its own")
        try await switchTab(to: "the first tab again", panelIn: true)
        try require(graph.selection.isFilesOpen, "the first tab still has Files open")
        try require(try gridChanges(firstPane) == firstChanges, "and its terminal is as it was, beside the panel")
        let back = try shownBrowser()
        try require(back === firstBrowser && back.path == RemotePath("/") && !back.isLoading,
            "and its browser where it was left, listed already (\(String(describing: back.path)))")
        try await wait("the root's rows again") { self.graph.frameRecorder.frames["files.row.usr"] != nil }
        try pressControl("files.toggle")
        try await wait("Files closed again") { self.panelIsOut() }
        try await switchTab(to: "the second tab", panelIn: false)
    }

    private func shownTab() throws -> (TabID, TerminalPaneKey) {
        let position = try unwrap(graph.workspace.position, "where the window is")
        let tab = try unwrap(position.tab?.id, "the shown tab")
        let pane = try unwrap(position.pane?.id, "its pane")
        return (tab, TerminalPaneKey(machine: position.machine.machine, pane: pane))
    }

    private func gridChanges(_ pane: TerminalPaneKey) throws -> Int {
        try unwrap(graph.terminals.existingSession(for: pane), "the pane's session").gridChanges
    }

    /// The other tab pressed, and the panel watched frame by frame from then: where it is to be from the first, never on its way.
    private func switchTab(to what: String, panelIn: Bool) async throws {
        let before = graph.workspace.position?.tab?.id
        try pressControl("tab.other")
        var places: [Bool] = []
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(16))
            guard graph.workspace.position?.tab?.id != before else { continue }
            places.append(panelIn ? panelIsIn() : panelIsOut())
        }
        try require(!places.isEmpty && places.allSatisfy { $0 },
            "to \(what), the Files panel is \(panelIn ? "in" : "away") at once, frame by frame (\(places))")
    }
}
#endif

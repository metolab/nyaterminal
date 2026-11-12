#if DEBUG
import FeatureFiles
import Foundation

/// The Files panel's path bar and its menu on a Mac, as a person's pointer meets them.
extension AutomationRun {
    /// The path bar's items light under the pointer, one at a time, and go dark once it leaves: with nothing lighting, nothing said
    /// what could be pressed. Moved as a person's pointer moves, through the window's tracking areas.
    func pathBarLightsUnderThePointer(_ browser: FileBrowserModel) async throws {
        let frames = graph.frameRecorder.frames
        let last = try unwrap(browser.path?.lastComponent, "the folder shown")
        let home = try unwrap(frames["files.home"], "the home button")
        let crumb = try unwrap(frames["files.crumb.\(last)"], "the folder's own crumb")
        let window = try unwrap(graph.frameRecorder.windowNumber(of: "files.home"), "its window")
        // The folder shown is all there, at the bar's end: the path scrolled once showed its start, the folder cut at the edge.
        let bar = try unwrap(frames["files.pathbar"], "the path bar")
        try require(crumb.minX >= bar.minX && crumb.maxX <= bar.maxX + 0.5,
            "the folder shown can be seen whole in the path bar (\(crumb) in \(bar))")
        func lit() -> CGRect? { graph.frameRecorder.frames["files.pathbar.lit"] }
        let (onHome, onCrumb) = (CGPoint(x: home.midX, y: home.midY), CGPoint(x: crumb.midX, y: crumb.midY))
        surface.hover(from: nil, to: onHome, inWindow: window)
        try await wait("home lit") { lit()?.contains(onHome) == true }
        surface.hover(from: onHome, to: onCrumb, inWindow: window)
        do {
            try await wait("the folder lit, and home no longer") {
                guard let lit = lit() else { return false }
                return lit.contains(onCrumb) && !lit.contains(onHome)
            }
        } catch {
            let bar = graph.frameRecorder.frames["files.pathbar"].map { "\($0)" } ?? "none"
            throw AutomationFailure("\(error): lit \(String(describing: lit())), crumb \(crumb), bar \(bar)")
        }
        // Down into the list: window coordinates go up.
        let away = CGPoint(x: onCrumb.x, y: onCrumb.y - 120)
        surface.hover(from: onCrumb, to: away, inWindow: window)
        try await wait("dark once the pointer leaves") { lit() == nil }
        try require(true, "the path bar's items light under the pointer, one at a time, and go dark when it leaves")
    }

    /// A right click on the list's empty part has what the panel's header menu had, as the Finder's has; one on a row, the row's.
    func backgroundMenu(_ browser: FileBrowserModel) async throws {
        let frames = graph.frameRecorder.frames
        let list = try unwrap(frames["files.table.visible"], "the list")
        let window = try unwrap(graph.frameRecorder.windowNumber(of: "files.table.visible"), "its window")
        // Low in the list, under its last row: window coordinates go up.
        let blank = CGPoint(x: list.midX, y: list.minY + 30)
        let items = surface.contextMenuItems(atWindowPoint: blank, inWindow: window)
        let wanted = ["files.newFolder", "files.upload", "files.sortBy", "files.showHidden", "files.conflicts"]
        try require(wanted.allSatisfy(items.contains) && !items.contains("files.menu.open"),
            "a right click on the list's empty part has its menu (\(items))")
        try require(surface.pressContextMenuItem("files.showHidden", atWindowPoint: blank, inWindow: window),
            "Show Hidden Files is there to choose")
        try await waitForBrowser(browser) { $0.showHidden && $0.rows.contains(where: \.isHidden) }
        _ = surface.pressContextMenuItem("files.showHidden", atWindowPoint: blank, inWindow: window)
        try await waitForBrowser(browser) { !$0.showHidden && !$0.rows.contains(where: \.isHidden) }
        try require(true, "and chosen from there, shows hidden files and hides them again")
        let row = try unwrap(graph.frameRecorder.frames["files.row.notes.txt"], "notes.txt")
        let rowItems = surface.contextMenuItems(atWindowPoint: CGPoint(x: row.midX, y: row.midY), inWindow: window)
        try require(rowItems.contains("files.menu.open") && !rowItems.contains("files.newFolder"),
            "a right click on a row has the row's menu (\(rowItems))")
    }
}
#endif

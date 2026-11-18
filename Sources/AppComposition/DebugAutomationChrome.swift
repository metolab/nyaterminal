#if DEBUG
import Domain
import FeatureWorkspace
import Foundation

/// The window's chrome on a Mac, as a person meets it: one header line with the traffic lights, a flat sidebar, the Files panel, and its
/// controls pressed where a person would press them.
extension AutomationRun {
    /// A workspace with one tab has no line of tabs: its terminal goes up to the window's top, under the clear toolbar, whose traffic
    /// lights, and Files and More at its end, float over it and take presses. Hiding the window's toolbar once took the traffic
    /// lights with it, and a header drawn in a hidden title bar's band could not be pressed.
    func oneTabHasNoLine() async throws {
        try await wait("a terminal on screen") { self.shownChrome() != nil }
        try await settle()
        let chrome = try unwrap(shownChrome(), "the terminal")
        try require(chrome.hasToolbar && chrome.gap < 1,
            "with one tab, the terminal goes up to the window's top (gap \(chrome.gap), toolbar \(chrome.hasToolbar))")
        try require(chrome.trafficLights, "the traffic lights can be seen")
        try require(chrome.titlebarIsClear, "the title bar is clear over it")
        let frames = graph.frameRecorder.frames
        try require(frames["tab.current"] == nil && frames["workspace.newTab"] == nil, "and there is no line of tabs")
        let more = try unwrap(frames["workspace.more"], "where More is")
        // On glass, each is a toolbar button with room around its symbol: drawn borderless in one item, the glass hugged the symbols.
        let files = try unwrap(frames["files.toggle"], "where Files is")
        try require([files, more].allSatisfy { $0.width >= 28 && $0.height >= 22 },
            "Files and More are the system's toolbar buttons, with room in their glass (\(files.size), \(more.size))")
        try require(chrome.windowWidth - more.maxX < 30 && more.minY > chrome.windowHeight - 44,
            "Files and More float at the top's end (More at \(more))")
        try await shoot("mac-24-one-tab")
        // The first opening first: it is the one that is built, and its folder loaded, as it comes out.
        try await panelComesOutWhole()
        try await filesInAndOutSmoothly()
    }

    /// Two tabs or more: one line of chrome above the terminals, the compact toolbar with the traffic lights and the tabs in it.
    func twoTabsHaveALine() async throws {
        try await wait("the line of tabs") { self.graph.frameRecorder.frames["tab.current"] != nil }
        try await settle()
        let chrome = try unwrap(shownChrome(), "the terminal")
        try require(chrome.hasToolbar && chrome.gap > 20 && chrome.gap <= 44,
            "with two tabs, one compact line of tabs above the terminal (gap \(chrome.gap))")
        try require(!chrome.titlebarIsClear, "the line is in the terminal's colour")
        try pressControl("workspace.newTab")
        try await wait("the header's plus asks for a tab's name") { self.graph.workspace.nameEntry != nil }
        graph.workspace.nameEntry = nil
        try await settle()
        try require(true, "the header's buttons take a press")
        try await oneHeaderOverAFlatSidebar(chrome)
        try await filesFollowTheTab()
        try await tabsCloseFromThePointerAndTheKeyboard()
    }

    /// A tab's close button shows under the pointer, and asks before closing, as ⌘W does, which closes the tab and not the window.
    func tabsCloseFromThePointerAndTheKeyboard() async throws {
        let current = try unwrap(graph.workspace.position?.tab, "the current tab")
        let machine = try unwrap(graph.workspace.position?.machine, "its machine")
        let asked = PendingClose.tab(current, on: machine)
        let tab = try unwrap(graph.frameRecorder.frames["tab.current"], "where the tab is")
        let window = try unwrap(graph.frameRecorder.windowNumber(of: "tab.current"), "the tab's window")
        let over = CGPoint(x: tab.midX, y: tab.midY)
        let away = CGPoint(x: tab.midX, y: tab.minY - 200)
        func closeShown() -> Bool { graph.frameRecorder.frames["tab.current.close"] != nil }
        try require(!closeShown(), "a tab's close button is hidden with no pointer over it")
        surface.hover(from: nil, to: over, inWindow: window)
        try await wait("the close button under the pointer") { closeShown() }
        surface.hover(from: over, to: away, inWindow: window)
        try await wait("the close button away with the pointer") { !closeShown() }
        try require(true, "the close button shows under the pointer, and goes with it")
        surface.hover(from: away, to: over, inWindow: window)
        try await wait("the close button under the pointer again") { closeShown() }
        try await shoot("mac-24-tab-close")
        let close = try unwrap(graph.frameRecorder.frames["tab.current.close"], "the close button")
        try require(close.minX >= tab.minX && close.maxX < tab.midX, "at the tab's start (\(close) in \(tab))")
        try pressControl("tab.current.close")
        try await wait("the close button asks first") { self.graph.workspace.pendingClose != nil }
        try require(graph.workspace.pendingClose?.id == asked.id, "the close button asks to close that tab")
        try await answerCloseQuestion("Cancel")
        surface.hover(from: over, to: away, inWindow: window)
        try await wait("the close button away with the pointer") { !closeShown() }
        try await settle()
        surface.sendSpecialKey(.commandW)
        try await wait("⌘W asks to close the tab") { self.graph.workspace.pendingClose != nil }
        try require(graph.workspace.pendingClose?.id == asked.id, "⌘W closes the current tab, not the window")
        try await answerCloseQuestion("Cancel")
        try await settle()
        try require(graph.workspace.position?.tab?.id == current.id && surface.chromeAboveTerminals(pane: nil) != nil,
            "and the window and its tab are still there")
    }

    /// The close question's button, pressed as a person presses it (`pressSheetButton`). Cleared by setting `pendingClose`, the
    /// question's sheet ended inside a layout pass and now and then crashed there (`NSSheetMoveHelper closeSheet`), as Files' did.
    func answerCloseQuestion(_ button: String) async throws {
        try await wait("the question's \(button) pressed") { self.surface.pressSheetButton(title: button) }
        try await wait("the question gone") { self.graph.workspace.pendingClose == nil }
    }

    /// Going from one workspace with tabs to another, by its row, on the same machine and on another, the tabs keep their width,
    /// frame by frame: the view made anew for another machine's workspace started from a narrow width of its own, and the tabs were
    /// squeezed for a moment before they spread out again.
    func tabsKeepTheirWidthAcrossWorkspaces(
        on id: MachineID, back first: WorkspaceID, elsewhere: MachineID
    ) async throws {
        let firstLabel = try unwrap(
            graph.workspace.fleet.machine(id)?.session?.workspace(first)?.label, "the first workspace"
        )
        let sameMachine = try await workspaceWithTwoTabs("gamma", on: id)
        let otherMachine = try await workspaceWithTwoTabs("delta", on: elsewhere)
        try await settle(.seconds(1))
        let settled = try unwrap(graph.frameRecorder.frames["tab.current"], "where the tab is").width
        for label in [firstLabel, "gamma", firstLabel, "delta", firstLabel] {
            try await click(row: "sidebar.workspace.\(label)")
            let widths = try await currentTabWidths()
            try require(graph.workspace.position?.workspace?.label == label, "the row goes to \(label)")
            try require(!widths.isEmpty && widths.allSatisfy { abs(CGFloat($0) - settled) <= 1 },
                "going to \(label), the tabs keep their width (\(Int(settled)) points,"
                    + " frame by frame \(Set(widths).sorted()))")
        }
        try await backToOneTabReachesTheTop(sameMachine, on: id)
        for (machineID, workspace) in [(id, sameMachine), (elsewhere, otherMachine)] {
            let snapshot = try unwrap(graph.workspace.fleet.machine(machineID), "the machine")
            await graph.workspace.confirmClose(.workspace(workspace, on: snapshot))
            try await wait("\(workspace.label) closed") {
                self.graph.workspace.fleet.machine(machineID)?.session?.workspace(workspace.id) == nil
            }
        }
        graph.selection.route = .workspace(id, first)
        try await settle()
        try require(graph.workspace.position?.tab?.label == "second tab", "back on the first workspace's second tab")
    }

    /// The owner's window, on 2026-11-05: a workspace down to one tab kept a band the toolbar's height over its terminal, which
    /// stopped under it. Both ways there: its second tab closed while shown, and coming to it from a workspace with two.
    private func backToOneTabReachesTheTop(_ workspace: Workspace, on id: MachineID) async throws {
        try await click(row: "sidebar.workspace.\(workspace.label)")
        let snapshot = try unwrap(graph.workspace.fleet.machine(id), "the machine")
        let second = try unwrap(snapshot.session?.tabs(in: workspace.id).last, "its second tab")
        await graph.workspace.confirmClose(.tab(second, on: snapshot))
        try await wait("down to one tab") {
            self.graph.workspace.fleet.machine(id)?.session?.tabs(in: workspace.id).count == 1
        }
        try await reachesTheTop("with its second tab closed")
        let others = graph.workspace.fleet.machine(id)?.session?.workspaces.filter {
            (self.graph.workspace.fleet.machine(id)?.session?.tabs(in: $0.id).count ?? 0) > 1
        }
        let twoTabs = try unwrap(others?.first, "a workspace with two tabs")
        try await click(row: "sidebar.workspace.\(twoTabs.label)")
        try await wait("its line of tabs") { (self.shownChrome()?.gap ?? 0) > 20 }
        try await click(row: "sidebar.workspace.\(workspace.label)")
        try await reachesTheTop("coming from a workspace with two tabs")
        try await click(row: "machines.row.\(snapshot.name)")
        try await wait("the machine's page") { self.graph.workspace.position?.workspace == nil }
        try await settle()
        try await click(row: "sidebar.workspace.\(workspace.label)")
        try await reachesTheTop("coming from the machine's page")
    }

    private func reachesTheTop(_ how: String) async throws {
        do {
            try await wait("the terminal at the top, \(how)") {
                guard let chrome = self.shownChrome() else { return false }
                return chrome.gap < 1 && chrome.titlebarIsClear
            }
        } catch {
            let chrome = shownChrome().map { "\($0.gap) points under the top, title bar clear \($0.titlebarIsClear)" }
            throw AutomationFailure("\(error): \(chrome ?? "no terminal")")
        }
        try require(true, "one tab, \(how): the terminal goes up to the window's top")
    }

    /// What is above the shown pane's terminal.
    func shownChrome() -> AutomationChrome? {
        surface.chromeAboveTerminals(pane: graph.workspace.position?.pane?.id.rawValue)
    }

    /// The current tab's width on each frame for a while, as the window draws it.
    private func currentTabWidths() async throws -> [Int] {
        var widths: [Int] = []
        for _ in 0..<40 {
            if let tab = graph.frameRecorder.frames["tab.current"] { widths.append(Int(tab.width.rounded())) }
            try await Task.sleep(for: .milliseconds(16))
        }
        return widths
    }

    private func workspaceWithTwoTabs(_ label: String, on id: MachineID) async throws -> Workspace {
        graph.selection.route = .machine(id)
        try await settle()
        try await press("New Workspace…")
        try await wait("the name sheet") { self.graph.workspace.nameEntry != nil }
        graph.workspace.nameEntry?.text = label
        await graph.workspace.nameEntry?.confirm()
        try await wait("the workspace \(label)") { self.graph.workspace.position?.workspace?.label == label }
        try await press("New Tab…")
        try await wait("the tab sheet") { self.graph.workspace.nameEntry != nil }
        graph.workspace.nameEntry?.text = "\(label) two"
        await graph.workspace.nameEntry?.confirm()
        let workspace = try unwrap(graph.workspace.position?.workspace, "the workspace \(label)")
        try await wait("its second tab") {
            self.graph.workspace.fleet.machine(id)?.session?.tabs(in: workspace.id).count == 2
        }
        try await wait("its tabs") { self.graph.frameRecorder.frames["tab.current"] != nil }
        return workspace
    }

    /// The sidebar flat against the window: from its leading edge, from right under the header to the bottom, with the tabs starting
    /// where the terminals do. The system's split view floated it as an inset panel, which did not meet the header. Its button hides it
    /// and brings it back, pressed as a person would: once a sidebar dragged shut could not come back.
    func oneHeaderOverAFlatSidebar(_ chrome: AutomationChrome) async throws {
        let frames = graph.frameRecorder.frames
        let column = try unwrap(frames["sidebar.column"], "where the sidebar is")
        let current = try unwrap(frames["tab.current"], "where the tab is")
        // The first tab, current or not.
        let tab = [current, frames["tab.other"]].compactMap { $0 }.min { $0.minX < $1.minX } ?? current
        let top = chrome.windowHeight - chrome.gap
        try require(column.minX < 1 && column.minY < 1 && abs(column.maxY - top) < 1.5,
            "the sidebar is flat against the window, from the header down (\(column))")
        try require(tab.minX >= column.maxX - 1 && tab.minX < column.maxX + 24,
            "the tabs start where the terminals do (tab at \(tab.minX), sidebar to \(column.maxX))")
        try require(tab.width >= 200, "with room, the tab spreads out (\(tab.width) points)")
        let more = try unwrap(frames["workspace.more"], "where More is")
        try require(chrome.windowWidth - more.maxX < 30,
            "Files and More sit at the end of the line (More ends at \(more.maxX) of \(chrome.windowWidth))")
        try pressControl("sidebar.toggle")
        var buttonPlaces: Set<Int> = []
        for _ in 0..<25 {
            if let place = graph.frameRecorder.frames["sidebar.toggle"] {
                buttonPlaces.insert(Int(place.minX.rounded()))
            }
            try await Task.sleep(for: .milliseconds(16))
        }
        try require(buttonPlaces.count == 1,
            "the sidebar's button stays put while the sidebar goes (\(buttonPlaces.sorted()))")
        try await wait("the sidebar hidden") { !self.graph.sidebarShown }
        try await settle()
        // The toolbar once moved the tabs into its overflow on a toggle, and they came back only after a few more presses.
        try await wait("the tabs, with the sidebar hidden") { self.graph.frameRecorder.frames["tab.current"] != nil }
        _ = try unwrap(graph.frameRecorder.frames["sidebar.toggle"], "the button, with the sidebar hidden")
        try pressControl("sidebar.toggle")
        try await wait("the sidebar back") { self.graph.sidebarShown }
        try await settle()
        try await wait("the tabs, with the sidebar back") { self.graph.frameRecorder.frames["tab.current"] != nil }
        try require(true, "the sidebar's button hides it and brings it back, and the tabs stay")
    }

    /// The header's Files button opens and closes the panel, promptly and without stalling the window: the system's inspector column
    /// stopped it for 250 to 450 ms on every opening. Three times each way, the middle one counted, since a single one varies with what
    /// the window server is doing; every one is printed.
    func filesInAndOutSmoothly() async throws {
        let wasOpen = graph.selection.isFilesOpen
        var openings: [Duration] = []
        var closings: [Duration] = []
        for _ in 0..<3 {
            let opening = MainThreadStalls.watch(for: .milliseconds(700))
            try pressControl("files.toggle")
            try await wait("the header's Files button") { self.graph.selection.isFilesOpen != wasOpen }
            try await wait("the Files panel in") { self.panelIsIn() }
            openings.append(await opening.value)
            let closing = MainThreadStalls.watch(for: .milliseconds(700))
            try pressControl("files.toggle")
            try await wait("the header's Files button again") { self.graph.selection.isFilesOpen == wasOpen }
            try await wait("the Files panel away") { self.panelIsOut() }
            closings.append(await closing.value)
        }
        print("[automation] Files panel stalls: opening \(openings), closing \(closings)")
        let open = openings.sorted()[1]
        let close = closings.sorted()[1]
        // 200 ms: what this guards against was 250 to 450 on every opening, and on a Mac in use the middle of three was seen up to 173.
        try require(open < .milliseconds(200) && close < .milliseconds(200),
            "the Files panel goes in and out without stalling the window (middle of three: \(open), \(close))")
    }

    /// Frame by frame as the Files panel comes out, it moves as one piece, its path bar with it, and never changes size: made anew on
    /// each opening, its parts came in one after another, the path bar first, and animating its width stalled the window.
    func panelComesOutWhole() async throws {
        try pressControl("files.toggle")
        var offsets: Set<Int> = []
        var places: [Int] = []
        var widths: Set<Int> = []
        var withoutList = 0
        let windowWidth = surface.chromeAboveTerminals(pane: nil)?.windowWidth ?? 0
        for _ in 0..<60 {
            let frames = graph.frameRecorder.frames
            if let bar = frames["files.pathbar"], let column = frames["panel.column"], column.minX < windowWidth - 1 {
                withoutList += frames["files.list"] == nil ? 1 : 0
                offsets.insert(Int((bar.minX - column.minX).rounded()))
                places.append(Int(column.minX.rounded()))
                widths.insert(Int(column.width.rounded()))
            }
            try await Task.sleep(for: .milliseconds(16))
        }
        print("[automation] Files panel coming out: at \(places), path bar \(offsets.sorted()) in,"
            + " widths \(widths.sorted())")
        // Only leftwards, but for a point of the spring settling at its end.
        let sliding = Set(places).count > 3 && zip(places, places.dropFirst()).allSatisfy { $1 <= $0 + 1 }
        try require(offsets.count == 1 && widths.count == 1 && sliding,
            "the Files panel comes out whole: one piece sliding in, the same size all the way")
        try require(withoutList == 0,
            "the first time too, with its list: it waits for its folder before coming out (\(withoutList) without)")
        try await wait("the Files panel in") { self.panelIsIn() }
        try pressControl("files.toggle")
        try await wait("the Files panel away") { self.panelIsOut() }
    }

    func panelIsIn() -> Bool {
        guard let column = graph.frameRecorder.frames["panel.column"],
              let width = surface.chromeAboveTerminals(pane: nil)?.windowWidth else { return false }
        return abs(column.maxX - width) < 1
    }

    func panelIsOut() -> Bool {
        guard let column = graph.frameRecorder.frames["panel.column"],
              let width = surface.chromeAboveTerminals(pane: nil)?.windowWidth else { return true }
        return column.minX >= width - 1
    }

    /// The middle of a control that reports where it is (`nyaRecordsFrame`).
    func pressControl(_ identifier: String) throws {
        let frame = try unwrap(graph.frameRecorder.frames[identifier], "where \(identifier) is")
        let window = try unwrap(graph.frameRecorder.windowNumber(of: identifier), "the window \(identifier) is in")
        surface.press(atWindowPoint: CGPoint(x: frame.midX, y: frame.midY), inWindow: window)
    }

}

/// The longest the main thread went without running, over a while: what a person sees as the window stalling.
@MainActor
enum MainThreadStalls {
    static func watch(for span: Duration) -> Task<Duration, Never> {
        Task { @MainActor in
            let clock = ContinuousClock()
            let end = clock.now + span
            var last = clock.now
            var longest = Duration.zero
            while clock.now < end {
                try? await Task.sleep(for: .milliseconds(4))
                let now = clock.now
                longest = max(longest, now - last)
                last = now
            }
            return longest
        }
    }
}

/// What is above a Mac window's terminals: points from the window's top to the highest terminal, whether there is a toolbar, whether
/// the traffic lights can be seen, and the window's size. Debug builds only.
public struct AutomationChrome: Sendable {
    public let gap: Double
    public let hasToolbar: Bool
    public let trafficLights: Bool
    /// Whether the title bar draws nothing behind its controls, for what is under it to show.
    public let titlebarIsClear: Bool
    public let windowWidth: Double
    public let windowHeight: Double

    public init(
        gap: Double, hasToolbar: Bool, trafficLights: Bool, titlebarIsClear: Bool,
        windowWidth: Double, windowHeight: Double
    ) {
        self.gap = gap
        self.hasToolbar = hasToolbar
        self.trafficLights = trafficLights
        self.titlebarIsClear = titlebarIsClear
        self.windowWidth = windowWidth
        self.windowHeight = windowHeight
    }
}
#endif

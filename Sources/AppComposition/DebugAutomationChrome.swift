#if DEBUG
import Foundation

/// The window's chrome on a Mac, as a person meets it: one header line with the traffic lights, a flat sidebar, the Files panel, and its
/// controls pressed where a person would press them.
extension AutomationRun {
    /// One line of chrome above the terminals, the compact toolbar with the traffic lights in it, and nothing between it and a pane
    /// alone in its tab. Hiding the window's toolbar once took the traffic lights with it, and a header drawn in a hidden title bar's
    /// band could not be pressed.
    func oneLowHeaderAboveTheTerminal() async throws {
        try await wait("a terminal on screen") { self.surface.chromeAboveTerminals() != nil }
        try await settle()
        let chrome = try unwrap(surface.chromeAboveTerminals(), "the terminal")
        try require(chrome.hasToolbar && chrome.gap <= 44,
            "one compact line of chrome above the terminal (gap \(chrome.gap), toolbar \(chrome.hasToolbar))")
        try require(chrome.trafficLights, "the traffic lights can be seen")
        try await pressingTheHeader()
        try await oneHeaderOverAFlatSidebar(chrome)
    }

    /// The sidebar flat against the window: from its leading edge, from right under the header to the bottom, with the tabs starting
    /// where the terminals do. The system's split view floated it as an inset panel, which did not meet the header. Its button hides it
    /// and brings it back, pressed as a person would: once a sidebar dragged shut could not come back.
    func oneHeaderOverAFlatSidebar(_ chrome: AutomationChrome) async throws {
        let frames = graph.frameRecorder.frames
        let column = try unwrap(frames["sidebar.column"], "where the sidebar is")
        let tab = try unwrap(frames["tab.current"], "where the tab is")
        let top = chrome.windowHeight - chrome.gap
        try require(column.minX < 1 && column.minY < 1 && abs(column.maxY - top) < 1.5,
            "the sidebar is flat against the window, from the header down (\(column))")
        try require(tab.minX >= column.maxX - 1 && tab.minX < column.maxX + 24,
            "the tabs start where the terminals do (tab at \(tab.minX), sidebar to \(column.maxX))")
        try require(tab.width >= 200, "with room, the tab spreads out (\(tab.width) points)")
        let more = try unwrap(frames["workspace.more"], "where More is")
        try require(chrome.windowWidth - more.maxX < 30,
            "Files and More sit at the end of the line (More ends at \(more.maxX) of \(chrome.windowWidth))")
        let toggle = try unwrap(frames["sidebar.toggle"], "where the sidebar's button is")
        surface.press(atWindowPoint: CGPoint(x: toggle.midX, y: toggle.midY))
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
        let again = try unwrap(graph.frameRecorder.frames["sidebar.toggle"], "the button, with the sidebar hidden")
        surface.press(atWindowPoint: CGPoint(x: again.midX, y: again.midY))
        try await wait("the sidebar back") { self.graph.sidebarShown }
        try await settle()
        try await wait("the tabs, with the sidebar back") { self.graph.frameRecorder.frames["tab.current"] != nil }
        try require(true, "the sidebar's button hides it and brings it back, and the tabs stay")
    }

    /// The header's Files button opens and closes the panel, promptly and without stalling the window: the system's inspector column
    /// stopped it for 250 to 450 ms on every opening. Three times each way, the middle one counted, since a single one varies with what
    /// the window server is doing; every one is printed.
    func filesInAndOutSmoothly() async throws {
        let wasOpen = graph.selection.filesPanel.isOpen
        var openings: [Duration] = []
        var closings: [Duration] = []
        for _ in 0..<3 {
            let opening = MainThreadStalls.watch(for: .milliseconds(700))
            try pressControl("files.toggle")
            try await wait("the header's Files button") { self.graph.selection.filesPanel.isOpen != wasOpen }
            try await wait("the Files panel in") { self.panelIsIn() }
            openings.append(await opening.value)
            let closing = MainThreadStalls.watch(for: .milliseconds(700))
            try pressControl("files.toggle")
            try await wait("the header's Files button again") { self.graph.selection.filesPanel.isOpen == wasOpen }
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
        let windowWidth = surface.chromeAboveTerminals()?.windowWidth ?? 0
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
              let width = surface.chromeAboveTerminals()?.windowWidth else { return false }
        return abs(column.maxX - width) < 1
    }

    func panelIsOut() -> Bool {
        guard let column = graph.frameRecorder.frames["panel.column"],
              let width = surface.chromeAboveTerminals()?.windowWidth else { return true }
        return column.minX >= width - 1
    }

    /// The middle of a control that reports where it is (`nyaRecordsFrame`).
    func pressControl(_ identifier: String) throws {
        let frame = try unwrap(graph.frameRecorder.frames[identifier], "where \(identifier) is")
        surface.press(atWindowPoint: CGPoint(x: frame.midX, y: frame.midY))
    }

    func pressingTheHeader() async throws {
        // The first opening first: it is the one that is built, and its folder loaded, as it comes out.
        try await panelComesOutWhole()
        try await filesInAndOutSmoothly()
        try pressControl("workspace.newTab")
        try await wait("the header's plus asks for a tab's name") { self.graph.workspace.nameEntry != nil }
        graph.workspace.nameEntry = nil
        try await settle()
        try require(true, "the header's buttons take a press")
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
#endif

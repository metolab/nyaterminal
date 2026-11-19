import AppKit
import Darwin
import Domain
@testable import FeatureTerminal
import Fleet
import Foundation
import HerdrClient
import HostLink
import MachineRuntime
import TerminalBackend
import Testing

// Terminals over herdr's endpoint protocol: one client connection per tab shown, herdr laying the tab out at this client's size.
// The scenarios that do not care how a terminal is reached run here as they are; these are the ones that do. See docs/BACKENDS.md.

extension TerminalScenario {
    /// Two panes of one tab share a connection, and each one's program sees the size of the view it is in.
    func endpointSplits() async throws {
        let size = CGSize(width: 700, height: 420)
        let left = try await openPane(label: "ep-split", size: size)
        let opened = await lab.log.endpoints
        let created = try await lab.fleet.perform(.splitPane(left.key.pane, .right), on: lab.machine)
        let id = try #require(created.pane)
        let pane = try #require(await lab.snapshot()?.session?.pane(id))
        let right = lab.show(pane, size: size, offset: 60)
        try await right.waitForPrompt()
        #expect(await lab.log.endpoints == opened, "the second pane of a tab opened a connection of its own")
        for shown in [left, right] { try await shown.waitForProgramSize() }
        print("[terminal-e2e] endpoint splits: \(await lab.log.endpoints - opened + 1) connection for two panes")
        lab.hide(right)
        try await finishWorkspace(of: left)
    }

    /// A device that shows one pane at a time, as a phone does: herdr shows that pane alone, at the size of its view.
    func endpointAlone() async throws {
        let first = try await openPane(label: "ep-alone")
        let created = try await lab.fleet.perform(.splitPane(first.key.pane, .down), on: lab.machine)
        let id = try #require(created.pane)
        let tab = try #require(await lab.snapshot()?.session?.pane(id)?.tabID)
        lab.hide(first)
        let pane = try #require(await lab.snapshot()?.session?.pane(id))
        let alone = lab.show(pane, size: CGSize(width: 500, height: 640), showsWholeTab: false)
        try await alone.waitForPrompt()
        try await lab.waitForMachine("herdr to zoom the pane", within: .seconds(10)) {
            $0.session?.layout(of: tab)?.isZoomed == true
        }
        try await alone.waitForProgramSize()
        // Shown with its tab again: herdr shows the whole tab.
        lab.hide(alone)
        let whole = lab.show(pane, size: CGSize(width: 500, height: 640))
        try await whole.waitForPrompt()
        try await lab.waitForMachine("herdr to show the whole tab", within: .seconds(10)) {
            $0.session?.layout(of: tab)?.isZoomed == false
        }
        lab.hide(whole)
        try await finishWorkspace(of: first)
    }

    /// Switching to another tab while the one left is busy stays switched: the viewer kept for the tab left must not take herdr's
    /// active tab back, which the app would follow.
    func endpointTabSwitchStays() async throws {
        let first = try await openPane(label: "ep-switch")
        let session = try #require(await lab.snapshot()?.session?.pane(first.key.pane))
        let workspace = session.workspaceID
        let firstTab = session.tabID
        // Busy as an agent is: output, and a title that changes, which herdr's snapshots carry.
        first.type("while true; do date; printf '\\033]2;busy %s\\007' $RANDOM; sleep 0.1; done\r")
        try await Task.sleep(for: .milliseconds(500))
        let created = try await lab.fleet.perform(.createTab(workspace, label: "other"), on: lab.machine)
        let otherID = try #require(created.pane)
        let other = try #require(await lab.snapshot()?.session?.pane(otherID))
        // As a person choosing a tab: the old one's view goes, the new one's comes, and herdr is told. Back and forth, within the
        // grace that keeps the viewers of both.
        var shownPane = first
        for (round, pane) in [other, session, other, session, other].enumerated() {
            lab.hide(shownPane)
            shownPane = lab.show(pane)
            _ = try await lab.fleet.perform(.focusTab(pane.tabID), on: lab.machine)
            try await shownPane.waitForStatus("live") { $0 == .live }
            try await lab.waitForMachine("herdr on the chosen tab, round \(round)") {
                $0.session?.workspace(workspace)?.activeTabID == pane.tabID
            }
            let start = ContinuousClock.now
            while ContinuousClock.now - start < .seconds(3) {
                let active = await lab.snapshot()?.session?.workspace(workspace)?.activeTabID
                #expect(active == pane.tabID, "round \(round): herdr went back, from \(pane.tabID) to \(String(describing: active))")
                if active != pane.tabID { break }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        _ = firstTab
        lab.hide(shownPane)
        try await lab.fleet.perform(.closeWorkspace(workspace), on: lab.machine)
    }

    /// Switching between tabs that are laid out differently, in views that do not change, changes no program's size: a program
    /// would redraw for nothing, as Claude Code losing a row and getting it back.
    func endpointTabSwitchKeepsSizes() async throws {
        let small = CGSize(width: 520, height: 320)
        let left = try await openPane(label: "ep-sizes", size: small)
        let start = try #require(await lab.snapshot()?.session?.pane(left.key.pane))
        let split = try await lab.fleet.perform(.splitPane(left.key.pane, .right), on: lab.machine)
        let rightID = try #require(split.pane)
        let rightPane = try #require(await lab.snapshot()?.session?.pane(rightID))
        var shownA = [left, lab.show(rightPane, size: small, offset: 40)]
        try await shownA[1].waitForPrompt()
        let created = try await lab.fleet.perform(.createTab(start.workspaceID, label: "big"), on: lab.machine)
        let bigID = try #require(created.pane)
        let bigPane = try #require(await lab.snapshot()?.session?.pane(bigID))
        var big = lab.show(bigPane, size: CGSize(width: 900, height: 560), offset: 80)
        try await big.waitForPrompt()
        let log = try await logSizes(in: big)
        try await Task.sleep(for: .seconds(1))
        let settled = try await resizes(log)
        for round in 0..<4 {
            // To the split tab, and back to the big one, as a person choosing tabs in one window.
            _ = try await lab.fleet.perform(.focusTab(start.tabID), on: lab.machine)
            try await Task.sleep(for: .milliseconds(150))
            lab.hide(big)
            shownA = [lab.show(start, size: small), lab.show(rightPane, size: small, offset: 40)]
            for pane in shownA { try await pane.waitForStatus("live, round \(round)") { $0 == .live } }
            try await Task.sleep(for: .milliseconds(700))
            // herdr is told first, as a click on a tab does before the views have changed.
            _ = try await lab.fleet.perform(.focusTab(bigPane.tabID), on: lab.machine)
            try await Task.sleep(for: .milliseconds(150))
            for pane in shownA { lab.hide(pane) }
            big = lab.show(bigPane, size: CGSize(width: 900, height: 560), offset: 80)
            try await big.waitForStatus("live, round \(round)") { $0 == .live }
            try await Task.sleep(for: .milliseconds(700))
        }
        let after = try await resizes(log)
        #expect(after == settled, "the big tab's program was resized while only tabs changed: \(after.dropFirst(settled.count))")
        print("[terminal-e2e] endpoint tab switches: \(after.count - settled.count) resizes of a tab whose view never changed")
        big.type("\u{3}")
        lab.hide(big)
        try await lab.fleet.perform(.closeWorkspace(start.workspaceID), on: lab.machine)
    }

    /// A split tab shown again after its viewer went, in views of the same size: its programs keep their size. The first hello
    /// is at the size herdr's layout says, not one pane's.
    func endpointSplitTabComesBackAtItsSize() async throws {
        let small = CGSize(width: 520, height: 320)
        let left = try await openPane(label: "ep-again", size: small)
        let leftPane = try #require(await lab.snapshot()?.session?.pane(left.key.pane))
        let split = try await lab.fleet.perform(.splitPane(left.key.pane, .right), on: lab.machine)
        let rightID = try #require(split.pane)
        let rightPane = try #require(await lab.snapshot()?.session?.pane(rightID))
        var right = lab.show(rightPane, size: small, offset: 40)
        try await right.waitForPrompt()
        let log = try await logSizes(in: left)
        try await Task.sleep(for: .seconds(1.5))
        let settled = try await resizes(log)
        var shown = [left, right]
        for round in 0..<2 {
            for pane in shown { lab.hide(pane) }
            // Past the hidden grace and the viewer's linger: it is gone, and the next is new.
            try await Task.sleep(for: .seconds(5))
            shown = [lab.show(leftPane, size: small), lab.show(rightPane, size: small, offset: 40)]
            right = shown[1]
            for pane in shown { try await pane.waitForStatus("live, round \(round)") { $0 == .live } }
            try await Task.sleep(for: .seconds(1))
        }
        let after = try await resizes(log)
        #expect(after == settled, "a split tab shown again resized its programs: \(after.dropFirst(settled.count))")
        shown[0].type("\u{3}")
        for pane in shown { lab.hide(pane) }
        try await lab.fleet.perform(.closeWorkspace(leftPane.workspaceID), on: lab.machine)
    }

    /// Two tabs in views of one size, a program on the alternate screen in one and on the main screen in the other, as Claude
    /// Code and Cursor are: choosing one and the other, within the hidden grace and past it, and showing each again after every
    /// viewer went, as after another machine's tab, resizes neither program. herdr keeps a scroll bar's column beside a
    /// terminal on the main screen only, and lays every tab out at its one client's size while it has one.
    func endpointScreensKeepSizes() async throws {
        let size = CGSize(width: 700, height: 420)
        let alternate = try await openPane(label: "ep-screens", size: size)
        let alternatePane = try #require(await lab.snapshot()?.session?.pane(alternate.key.pane))
        let created = try await lab.fleet.perform(.createTab(alternatePane.workspaceID, label: "main"), on: lab.machine)
        let mainID = try #require(created.pane)
        let mainPane = try #require(await lab.snapshot()?.session?.pane(mainID))
        let alternateLog = try await logSizes(in: alternate, alternateScreen: true)
        var shown = alternate
        // As a person choosing a tab: herdr is told, the view of the tab left goes and the chosen one's comes.
        func choose(_ pane: Pane) async throws {
            _ = try await lab.fleet.perform(.focusTab(pane.tabID), on: lab.machine)
            lab.hide(shown)
            shown = lab.show(pane, size: size)
            try await shown.waitForStatus("live") { $0 == .live }
        }
        try await choose(mainPane)
        try await shown.waitForPrompt()
        let mainLog = try await logSizes(in: shown)
        try await Task.sleep(for: .seconds(1.5))
        let settled = (alternate: try await resizes(alternateLog), main: try await resizes(mainLog))
        // Within the grace, both viewers are there; past it and the viewer's linger, the one shown is herdr's only client.
        for pause in [Duration.milliseconds(800), .seconds(6)] {
            try await choose(alternatePane)
            try await Task.sleep(for: pause)
            try await choose(mainPane)
            try await Task.sleep(for: pause)
        }
        // No viewer left, as while another machine's tab is shown, then each tab shown again by a viewer that is new.
        for pane in [alternatePane, mainPane] {
            lab.hide(shown)
            try await Task.sleep(for: .seconds(6))
            shown = lab.show(pane, size: size)
            try await shown.waitForStatus("live") { $0 == .live }
            try await Task.sleep(for: .seconds(1.5))
        }
        let after = (alternate: try await resizes(alternateLog), main: try await resizes(mainLog))
        #expect(after.alternate == settled.alternate, "the alternate screen's program went \(after.alternate.dropFirst(settled.alternate.count))")
        #expect(after.main == settled.main, "the main screen's program went \(after.main.dropFirst(settled.main.count))")
        // And at the right size: the view's on the alternate screen, a column less on the main, where herdr keeps its scroll bar.
        let grid = try #require(shown.session.currentGrid)
        let now = (alternate: try await currentSize(alternateLog), main: try await currentSize(mainLog))
        #expect(now.alternate == "\(grid.rows) \(grid.columns)", "in a view of \(grid.rows) \(grid.columns)")
        #expect(now.main == "\(grid.rows) \(grid.columns - 1)", "in a view of \(grid.rows) \(grid.columns)")
        print(
            "[terminal-e2e] endpoint screens: \(after.alternate.count - settled.alternate.count) and "
                + "\(after.main.count - settled.main.count) resizes, at \(now.alternate ?? "?") and \(now.main ?? "?")"
        )
        shown.type("\u{3}")
        lab.hide(shown)
        try await lab.fleet.perform(.closeWorkspace(alternatePane.workspaceID), on: lab.machine)
    }

    /// Starts `size-log.pl` in a pane, which writes its size to a file of its own at the start and each time it changes, and
    /// waits for the first. A program in the foreground, since a shell's trap round `sleep` misses nearly every SIGWINCH.
    private func logSizes(in pane: LabPane, alternateScreen: Bool = false) async throws -> String {
        let program = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../Fixtures/programs/size-log.pl").standardized.path
        let log = "/tmp/nyatest/sizes-\(UUID().uuidString.prefix(6))"
        pane.type("mkdir -p /tmp/nyatest; perl \(program) \(log)\(alternateScreen ? " alternate" : "")\r")
        let start = ContinuousClock.now
        while try await sizeLog(log).first?.hasPrefix("start") != true {
            guard ContinuousClock.now - start < .seconds(10) else { throw LabTimeout(description: "size-log never started") }
            try await Task.sleep(for: .milliseconds(200))
        }
        return log
    }

    /// The sizes a pane's program was given after it started, as `rows cols`.
    private func resizes(_ log: String) async throws -> [String] {
        Array(try await sizeLog(log).dropFirst())
    }

    /// The program's size now: the last it was given, or the one it started at.
    private func currentSize(_ log: String) async throws -> String? {
        try await sizeLog(log).last.map { $0.hasPrefix("start ") ? String($0.dropFirst(6)) : $0 }
    }

    private func sizeLog(_ log: String) async throws -> [String] {
        let stream = try await lab.outside.exec(RemoteCommand(loginShellLine: "cat '\(log)' 2>/dev/null; true"))
        let text = String(decoding: try await stream.readToEnd(), as: UTF8.self)
        await stream.close()
        return text.split(separator: "\n").map(String.init)
    }

    /// OSC 52 from a program reaches this device, which herdr gives only to its own kind of client.
    func endpointClipboard() async throws {
        let copied = CopiedText()
        lab.hub.copyToClipboard = { copied.add($0) }
        defer { lab.hub.copyToClipboard = { _ in } }
        let pane = try await openPane(label: "ep-copy")
        pane.type("printf '\\033]52;c;%s\\a' \"$(printf nya-copied | base64)\"\r")
        let start = ContinuousClock.now
        while !copied.texts.contains("nya-copied"), ContinuousClock.now - start < .seconds(10) {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(copied.texts == ["nya-copied"], "copied \(copied.texts)")
        try await finishWorkspace(of: pane)
    }

    /// A click reaches a program that asked for the mouse, in its own cells.
    func endpointMouse() async throws {
        let pane = try await openPane(label: "ep-mouse")
        pane.type("clear; echo plain-prompt\r")
        try await pane.waitForScreen("the marker") { $0.contains("plain-prompt") }
        let plain = pane.screen
        pane.click()
        try await Task.sleep(for: .milliseconds(500))
        #expect(pane.screen == plain, "a click at a plain prompt printed something")
        pane.type("clear; printf '\\033[?1000h\\033[?1006h'; cat -v\r")
        try await Task.sleep(for: .milliseconds(500))
        pane.click()
        pane.type("\r")
        try await pane.waitForScreen("the click, encoded") { $0.contains("^[[<0;") }
        pane.type("\u{3}")
        try await finishWorkspace(of: pane)
    }

    /// herdr's own `done`: a finish where nobody looks is not seen, and looking makes it seen.
    func endpointSeen() async throws {
        let pane = try await openPane(label: "ep-seen")
        let id = pane.key.pane.rawValue
        let herdr = "'\(herdrPath)'"
        _ = try await lab.herdr("pane run \(id) 'sleep 600'", herdrPath: herdr)
        try await Task.sleep(for: .milliseconds(800))
        func report(_ state: String) async throws {
            _ = try await lab.herdr(
                "pane report-agent \(id) --source nya --agent nya-agent --state \(state)", herdrPath: herdr
            )
            try await Task.sleep(for: .milliseconds(500))
        }
        func status() async throws -> String {
            let text = try await lab.herdr("pane get \(id)", herdrPath: herdr)
            let json = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            let result = json?["result"] as? [String: Any]
            return (result?["pane"] as? [String: Any])?["agent_status"] as? String ?? "?"
        }
        try await report("working")
        try await report("idle")
        #expect(try await status() == "idle", "a finish being looked at is seen")
        lab.hub.setLookedAt(false)
        try await Task.sleep(for: .milliseconds(300))
        try await report("working")
        try await report("idle")
        #expect(try await status() == "done", "a finish nobody looked at is done")
        lab.hub.setLookedAt(true)
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await status() == "idle", "looking again makes it seen")
        pane.type("\u{3}")
        try await finishWorkspace(of: pane)
    }

    /// The connection is lost: the panes come back on a new one, with what they showed.
    func endpointReattach(cut: () async throws -> Void) async throws {
        let pane = try await openPane(label: "ep-lost")
        pane.type("echo before-the-cut\r")
        try await pane.waitForScreen("the marker") { $0.contains("before-the-cut") }
        let opened = await lab.log.endpoints
        try await cut()
        try await pane.waitForStatus("the loss to show", within: .seconds(30)) { $0 != .live }
        try await pane.waitForStatus("the reattach", within: .seconds(60)) { $0 == .live }
        #expect(await lab.log.endpoints > opened)
        try await pane.waitForScreen("the content to be intact") { $0.contains("before-the-cut") }
        pane.type("echo after-the-cut\r")
        try await pane.waitForScreen("input after the reattach") { $0.contains("after-the-cut") }
        try await finishWorkspace(of: pane)
    }

    /// A pane closed elsewhere says so, and nothing connects again for it.
    func endpointPaneCloses() async throws {
        let pane = try await openPane(label: "ep-closing")
        let workspace = await lab.snapshot()?.session?.pane(pane.key.pane)?.workspaceID
        let opened = await lab.log.endpoints
        _ = try await lab.herdr("pane close \(pane.key.pane.rawValue)", herdrPath: "'\(herdrPath)'")
        // Closed, or let go of first because the session said it was gone: either way not live, and not trying.
        try await pane.waitForStatus("the pane to be gone", within: .seconds(10)) { $0 != .live && $0 != .connecting }
        try await Task.sleep(for: .seconds(3))
        #expect(await lab.log.endpoints == opened, "it connected again for a pane that is gone")
        #expect(pane.session.hasStream == false)
        lab.hide(pane)
        if let workspace, await lab.snapshot()?.session?.workspace(workspace) != nil {
            try await lab.fleet.perform(.closeWorkspace(workspace), on: lab.machine)
        }
    }

    /// The server stops: the pane waits for it without trying, and a new server's panes work.
    func endpointServerRestart() async throws {
        let pane = try await openPane(label: "ep-restart")
        _ = try await lab.herdr("server stop", herdrPath: "'\(herdrPath)'")
        try await pane.waitForStatus("the stop to show", within: .seconds(10)) { $0 == .serverStopped }
        let opened = await lab.log.endpoints
        try await Task.sleep(for: .seconds(4))
        #expect(await lab.log.endpoints == opened, "it tried to connect to a stopped server")
        let runtime = try #require(await lab.fleet.runtime(for: lab.machine))
        try await lab.waitForMachine("the machine to see no server") {
            if case .backoff(let info) = $0.connection, case .serverNotRunning = info.failure { return true }
            return false
        }
        try await runtime.startServer()
        try await lab.waitForMachine("the machine online again") { $0.connection == .online }
        let outcome = try await lab.fleet.perform(.createWorkspace(label: "ep-after"), on: lab.machine)
        let freshID = try #require(outcome.pane)
        let fresh = try #require(await lab.snapshot()?.session?.pane(freshID))
        let shown = lab.show(fresh)
        try await shown.waitForPrompt()
        shown.type("echo server-is-back\r")
        try await shown.waitForScreen("a terminal on the new server") { $0.contains("server-is-back") }
        lab.hide(pane)
        lab.hide(shown)
    }
}

extension LabPane {
    /// Until the shell in the pane sees the size of the pane's view, less the column herdr keeps for its scroll bar beside a
    /// terminal on the main screen (`EndpointSizing`): herdr lays the tab out after the views report theirs.
    func waitForProgramSize(within limit: Duration = .seconds(15)) async throws {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < limit {
            let grid = try #require(session.currentGrid)
            let size = "\(grid.rows) \(grid.columns - 1)"
            type("clear; stty size\r")
            try await Task.sleep(for: .milliseconds(700))
            if screen.contains("\n\(size)") || screen.hasPrefix(size) { return }
        }
        throw LabTimeout(description: "the program never saw \(String(describing: session.currentGrid)). Screen:\n\(screen)")
    }
}

extension TerminalScenario {
    /// A drag over Claude Code is Claude Code's alone, and a scroll after it makes no selection of the surface's: Claude Code
    /// draws its own, and one of libghostty's beside it stays where it was while Claude Code's moves with its lines.
    func endpointClaudeDragThenScroll() async throws {
        let program = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../Fixtures/programs/fake-claude.pl").standardized.path
        let pane = try await openPane(label: "ep-claude")
        pane.type("bash -c \"exec -a claude /usr/bin/perl '\(program)'\"\r")
        try await lab.waitForMachine("herdr to see claude", within: .seconds(15)) {
            $0.session?.pane(pane.key.pane)?.agent == "claude"
        }
        try await pane.waitForScreen("the program to draw") { $0.contains("line 000") }
        let view = try #require(pane.window.contentView?.firstSurface as? TerminalSurfaceView)
        try await Task.sleep(for: .milliseconds(300))
        #expect(pane.session.programTakesPlainDrags, "a plain drag over claude is not the program's")
        pane.drag(from: CGPoint(x: 0.2, y: 0.2), to: CGPoint(x: 0.6, y: 0.4))
        try await Task.sleep(for: .milliseconds(500))
        #expect(view.selectionRegion == nil, "the drag made a selection of the surface's")
        for _ in 0..<4 { pane.scroll(lines: 3) }
        try await Task.sleep(for: .milliseconds(800))
        #expect(view.selectionRegion == nil, "the scroll left a selection of the surface's")
        #expect(!pane.screen.contains("line 000"), "the program did not scroll")
        pane.type("\u{3}")
        try await finishWorkspace(of: pane)
    }
}

extension LabPane {
    /// A real left drag through the surface's own handlers, between two points given as fractions of the view.
    func drag(from start: CGPoint, to end: CGPoint, steps: Int = 8) {
        guard let view = window.contentView?.firstSurface else { return }
        func event(_ type: NSEvent.EventType, _ fraction: CGPoint) -> NSEvent? {
            let local = CGPoint(x: view.bounds.width * fraction.x, y: view.bounds.height * (1 - fraction.y))
            return NSEvent.mouseEvent(
                with: type, location: view.convert(local, to: nil), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1
            )
        }
        if let down = event(.leftMouseDown, start) { view.mouseDown(with: down) }
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let point = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            if let drag = event(.leftMouseDragged, point) { view.mouseDragged(with: drag) }
        }
        if let up = event(.leftMouseUp, end) { view.mouseUp(with: up) }
    }

    /// A mouse wheel over the middle of the surface, `lines` notches: negative toward older lines.
    func scroll(lines: Int32) {
        guard let view = window.contentView?.firstSurface,
              let cgEvent = CGEvent(
                  scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -lines, wheel2: 0, wheel3: 0
              ) else { return }
        let middle = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        cgEvent.location = window.convertPoint(toScreen: middle)
        guard let event = NSEvent(cgEvent: cgEvent) else { return }
        view.scrollWheel(with: event)
    }
}

/// What programs copied, on the main actor.
@MainActor
final class CopiedText {
    private(set) var texts: [String] = []
    func add(_ text: String) { texts.append(text) }
}

@Suite(.serialized, .timeLimit(.minutes(6)), .enabled(if: SshdFixture.isAvailable && hasLocalHerdr))
@MainActor
struct LocalEndpointE2ETests {
    @Test func textAndPrograms() async throws {
        try await withLocalLab(terminals: .endpointWhereAvailable) { scenario, _ in
            try await scenario.shellEcho()
            try await scenario.wideCharacters()
            try await scenario.vim()
            try await scenario.htop()
            let report = try await scenario.latency()
            print("[terminal-e2e] endpoint local latency: \(report)")
        }
    }

    @Test func layoutAndScrollback() async throws {
        try await withLocalLab(terminals: .endpointWhereAvailable) { scenario, _ in
            try await scenario.endpointSplits()
            try await scenario.endpointAlone()
            try await scenario.endpointSplitTabComesBackAtItsSize()
            try await scenario.scrollback()
        }
    }

    /// With the app's own grace for a hidden pane, so that the viewer of the tab left is still there.
    @Test func switchingTabs() async throws {
        try await withLocalLab(terminals: .endpointWhereAvailable, grace: .seconds(20)) { scenario, _ in
            try await scenario.endpointTabSwitchStays()
            try await scenario.endpointTabSwitchKeepsSizes()
        }
    }

    /// With a short grace, so that a hidden tab's viewer goes within the test.
    @Test func switchingScreens() async throws {
        try await withLocalLab(terminals: .endpointWhereAvailable) { scenario, _ in
            try await scenario.endpointScreensKeepSizes()
        }
    }

    @Test func volume() async throws {
        try await withLocalLab(terminals: .endpointWhereAvailable) { scenario, _ in
            try await scenario.flood()
        }
    }

    @Test func copyMouseAndSeen() async throws {
        try await withLocalLab(terminals: .endpointWhereAvailable) { scenario, _ in
            try await scenario.endpointClaudeDragThenScroll()
            try await scenario.endpointClipboard()
            try await scenario.endpointMouse()
            try await scenario.endpointSeen()
        }
    }

    @Test func losingThings() async throws {
        try await withLocalLab(terminals: .endpointWhereAvailable) { scenario, fixture in
            try await scenario.endpointReattach {
                let pid = try #require(fixture.pid)
                SshdFixture.descendants(of: pid).forEach { Darwin.kill($0, SIGKILL) }
            }
            try await scenario.endpointPaneCloses()
            try await scenario.endpointServerRestart()
        }
    }
}

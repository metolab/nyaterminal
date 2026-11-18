import AppKit
import CoreImage
import Domain
@testable import FeatureTerminal
import Fleet
import Foundation
import HerdrClient
import HostLink
import IOSurface
import MachineRuntime
import os
import TerminalBackend
import Testing

/// One scenario per behavior, each on a pane of its own, the same on a fixture and on lyn.
@MainActor
struct TerminalScenario {
    let lab: TerminalLab
    let herdrPath: String
    /// A locale that exists on this machine, for programs that look at it.
    var utf8Locale = "en_US.UTF-8"

    func openPane(label: String, size: CGSize = CGSize(width: 900, height: 560)) async throws -> LabPane {
        let outcome = try await lab.fleet.perform(.createWorkspace(label: label), on: lab.machine)
        let id = try #require(outcome.pane)
        let pane = try #require(await lab.snapshot()?.session?.pane(id))
        try await lab.confirmSafeToControl()
        let shown = lab.show(pane, size: size)
        try await shown.waitForPrompt()
        return shown
    }

    func finishWorkspace(of pane: LabPane) async throws {
        let workspace = await lab.snapshot()?.session?.pane(pane.key.pane)?.workspaceID
        lab.hide(pane)
        if let workspace { try await lab.fleet.perform(.closeWorkspace(workspace), on: lab.machine) }
    }

    // MARK: Plain text

    func shellEcho() async throws {
        let pane = try await openPane(label: "echo")
        pane.type("echo nya-$((6*7))\r")
        try await pane.waitForScreen("the echo") { $0.contains("nya-42") }
        try await finishWorkspace(of: pane)
    }

    func wideCharacters() async throws {
        let pane = try await openPane(label: "cjk")
        // As bytes, so that this does not depend on how the remote shell's line editor treats its input.
        let text = Data("日本語 中文 ✓ 한글 end".utf8).map { "\\" + String($0, radix: 8) }.joined()
        pane.type("printf '\(text)\\n'\r")
        try await pane.waitForScreen("wide characters") { $0.contains("\n日本語 中文 ✓ 한글 end") }
        // A wide character takes two cells, so the text after it must land where a grid says, not one cell off.
        let wide = Data("宽宽宽宽宽宽宽宽宽x".utf8).map { "\\" + String($0, radix: 8) }.joined()
        pane.type("clear; printf '\(wide)\\n'\r")
        try await pane.waitForScreen("alignment") { screen in
            let lines = screen.components(separatedBy: "\n")
            return lines.contains { $0.hasPrefix("宽宽宽宽宽宽宽宽宽x") }
        }
        try await finishWorkspace(of: pane)
    }

    // MARK: Full screen programs

    func vim() async throws {
        let file = "/tmp/nyatest/vim-\(UUID().uuidString.prefix(6)).txt"
        let pane = try await openPane(label: "vim")
        pane.type("mkdir -p /tmp/nyatest; LC_ALL=\(utf8Locale) vim -u NONE \(file)\r")
        try await pane.waitForScreen("vim to draw") { $0.contains("~") }
        pane.type("iHello from nyaterminal 日本語\u{1b}")
        try await pane.waitForScreen("the text in vim") { $0.contains("Hello from nyaterminal 日本語") }
        // Arrow keys as libghostty sends them, with no idea of the application's cursor key mode.
        pane.type("0\u{1b}[C\u{1b}[Cx")
        try await pane.waitForScreen("an edit after arrows") { $0.contains("Helo from") }
        pane.type(":wq\r")
        try await pane.waitForScreen("back at the shell") { !$0.contains("~\n~") }
        pane.type("LC_ALL=\(utf8Locale) cat \(file); rm \(file)\r")
        try await pane.waitForScreen("the saved file") { $0.contains("\nHelo from nyaterminal 日本語") }
        try await finishWorkspace(of: pane)
    }

    /// htop draws with colors, cursor moves, and constantly. Skipped where it is not installed.
    func htop() async throws {
        let check = try await lab.outside.exec(RemoteCommand(loginShellLine: "command -v htop || true"))
        let found = String(decoding: try await check.readToEnd(), as: UTF8.self)
        await check.close()
        guard !found.isEmpty else {
            print("[terminal-e2e] htop: not installed here, skipped")
            return
        }
        let pane = try await openPane(label: "htop")
        pane.type("TERM=xterm-256color htop\r")
        try await pane.waitForScreen("htop to draw") { $0.contains("PID") && $0.contains("Tasks:") }
        pane.type("q")
        try await pane.waitForScreen("htop gone") { !$0.contains("Tasks:") }
        try await finishWorkspace(of: pane)
    }

    // MARK: Volume

    /// Output far past what a person could read. The screen must end up right, and the terminal must answer afterwards.
    func flood() async throws {
        let pane = try await openPane(label: "flood")
        let frames = FrameTally()
        pane.session.observeFrames { frames.count($0) }
        pane.type("clear; seq -f %.0f 1 3000000; echo flood-done\r")
        try await pane.waitForScreen("the flood to end", within: .seconds(120)) { $0.contains("flood-done") }
        #expect(pane.screen.contains("3000000"))
        let start = ContinuousClock.now
        pane.type("echo after-flood\r")
        try await pane.waitForScreen("an answer after the flood") { $0.contains("after-flood") }
        print(
            "[terminal-e2e] flood: \(frames.summary), answer after it \(ContinuousClock.now - start), "
                + "reading paused \(pane.session.backlogPauses) times"
        )
        try await finishWorkspace(of: pane)
    }

    /// Keystroke to frame, over the same path a person's key takes: libghostty's encoder, the outbox, the channel, back.
    func latency(samples: Int = 60) async throws -> LatencyReport {
        let pane = try await openPane(label: "latency")
        let frames = FrameTally()
        pane.session.observeFrames { frames.count($0) }
        pane.type("cat >/dev/null\r")
        try await Task.sleep(for: .milliseconds(500))
        var results: [Duration] = []
        let renderer = pane.session.ensureRenderer()
        for index in 0..<samples {
            let before = frames.total
            let start = ContinuousClock.now
            #expect(renderer.typeText(index % 2 == 0 ? "a" : "b"))
            let limit = ContinuousClock.now + .seconds(5)
            while frames.total == before, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(1)) }
            results.append(frames.lastFrameTime(since: start) ?? (ContinuousClock.now - start))
            try await Task.sleep(for: .milliseconds(120))
        }
        pane.type("\u{4}")
        try await finishWorkspace(of: pane)
        return LatencyReport(results)
    }

    // MARK: Size

    func resize() async throws {
        let pane = try await openPane(label: "resize", size: CGSize(width: 900, height: 560))
        pane.type("stty size\r")
        let first = try #require(pane.session.currentGrid)
        try await pane.waitForScreen("the first size") { $0.contains("\(first.rows) \(first.columns)") }
        // Dragging a window: many sizes in a row, one resize when it settles.
        let before = await lab.log.writes(containing: "terminal.resize")
        for step in 0..<20 {
            pane.resize(to: CGSize(width: 900 - step * 12, height: 560 - step * 8))
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(600))
        let second = try #require(pane.session.currentGrid)
        #expect(second != first)
        let sent = await lab.log.writes(containing: "terminal.resize") - before
        #expect(sent >= 1 && sent <= 3, "a drag of 20 sizes sent \(sent) resizes")
        pane.type("clear; stty size\r")
        try await pane.waitForScreen("the new size") { $0.contains("\(second.rows) \(second.columns)") }
        try await Task.sleep(for: .seconds(1))
        let after = await lab.log.writes(containing: "terminal.resize") - before
        #expect(after == sent, "resizes went on by themselves, \(sent) then \(after)")
        print("[terminal-e2e] resize: 20 window sizes in 200 ms sent \(sent) terminal.resize")
        try await finishWorkspace(of: pane)
    }

    /// Two panes side by side have their own sizes.
    func splits() async throws {
        let left = try await openPane(label: "split", size: CGSize(width: 900, height: 400))
        let created = try await lab.fleet.perform(.splitPane(left.key.pane, .right), on: lab.machine)
        let id = try #require(created.pane)
        let pane = try #require(await lab.snapshot()?.session?.pane(id))
        let right = lab.show(pane, size: CGSize(width: 420, height: 300), offset: 60)
        try await right.waitForPrompt()
        right.type("stty size\r")
        let grid = try #require(right.session.currentGrid)
        try await right.waitForScreen("the right pane's size") { $0.contains("\(grid.rows) \(grid.columns)") }
        left.type("stty size\r")
        let leftGrid = try #require(left.session.currentGrid)
        #expect(leftGrid != grid)
        try await left.waitForScreen("the left pane's size") { $0.contains("\(leftGrid.rows) \(leftGrid.columns)") }
        lab.hide(right)
        try await finishWorkspace(of: left)
    }

    // MARK: Scrollback

    func scrollback() async throws {
        let pane = try await openPane(label: "scroll")
        pane.type("clear; seq 1 2000; echo scroll-end\r")
        try await pane.waitForScreen("the output") { $0.contains("scroll-end") }
        try await pane.waitForScrollPosition("the bottom") { ($0?.offsetFromBottom ?? 0) == 0 }
        pane.session.scroll(.older, lines: 500)
        try await pane.waitForScreen("older lines") { !$0.contains("scroll-end") && $0.contains("\n15") }
        try await pane.waitForScrollPosition("500 up") { $0?.offsetFromBottom == 500 }
        // Any input snaps to the bottom, which the server does and reports.
        pane.type("echo back\r")
        try await pane.waitForScreen("the end again") { $0.contains("back") }
        try await pane.waitForScrollPosition("the bottom again") { $0?.offsetFromBottom == 0 }
        pane.session.scroll(.older, lines: 200)
        try await pane.waitForScrollPosition("200 up") { $0?.offsetFromBottom == 200 }
        pane.session.jumpToBottom()
        try await pane.waitForScrollPosition("the bottom by the button") { $0?.offsetFromBottom == 0 }
        // Past herdr's 4096 events in one `pane_input`, over which its endpoint closes the connection: both ways, in parts.
        pane.type("seq 1 6000\r")
        try await pane.waitForScreen("the longer output") { $0.contains("\n6000") }
        pane.session.scroll(.older, lines: 5000)
        try await pane.waitForScrollPosition("5000 up") { $0?.offsetFromBottom == 5000 }
        pane.session.jumpToBottom()
        try await pane.waitForScrollPosition("the bottom from far up") { $0?.offsetFromBottom == 0 }
        try await finishWorkspace(of: pane)
    }

    // MARK: Mouse

    /// `terminal.mouse` is version gated: a server with it gets clicks, and one without never hears of them. Either way a
    /// click at a prompt must print nothing.
    func mouse(serverHasIt: Bool) async throws {
        let version = await lab.snapshot()?.server?.versionText ?? "unknown"
        print("[terminal-e2e] mouse on herdr \(version): \(serverHasIt ? "sent" : "not sent, and said so")")
        let pane = try await openPane(label: "mouse")
        pane.type("clear; echo plain-prompt\r")
        try await pane.waitForScreen("the marker") { $0.contains("plain-prompt") }
        let plain = pane.screen
        pane.click()
        try await Task.sleep(for: .milliseconds(500))
        #expect(pane.screen == plain, "a click at a plain prompt printed something")
        if serverHasIt { #expect(pane.session.mouse.notice == nil, "a server with the mouse says nothing about it") }
        // An application that asks for the mouse, as far as the server can see. `cat -v` makes what arrives readable.
        pane.type("clear; printf '\\033[?1000h\\033[?1006h'; cat -v\r")
        try await Task.sleep(for: .milliseconds(500))
        pane.click()
        pane.type("\r")
        if serverHasIt {
            try await pane.waitForScreen("the click, encoded") { $0.contains("^[[<0;") }
            #expect(await lab.log.writes(containing: "terminal.mouse") >= 2)
        } else {
            try await Task.sleep(for: .seconds(1))
            #expect(await lab.log.writes(containing: "terminal.mouse") == 0, "0.9.0 does not know terminal.mouse")
            // And the person is told, rather than clicking into nothing: what a Local machine on 0.9.1 looked like.
            let notice = pane.session.mouse.notice
            #expect(notice?.minimumVersion == "0.9.2", "a click that cannot arrive said nothing")
            #expect(notice.map { !$0.serverVersion.isEmpty } == true)
        }
        pane.type("\u{3}")
        // A shell throws away what was typed ahead when an interrupt arrives.
        try await Task.sleep(for: .milliseconds(500))
        pane.type("printf '\\033[?1000l\\033[?1006l'; echo mouse-done\r")
        try await pane.waitForScreen("the end") { $0.contains("\nmouse-done") }
        try await finishWorkspace(of: pane)
    }

    // MARK: Terminal management

    /// Rename and reorder against the real server's field names, by their effect.
    func renameAndSwap() async throws {
        let outcome = try await lab.fleet.perform(.createWorkspace(label: "manage"), on: lab.machine)
        let first = try #require(outcome.pane)
        let workspace = try #require(outcome.workspace)
        let split = try await lab.fleet.perform(.splitPane(first, .right), on: lab.machine)
        let second = try #require(split.pane)
        try await lab.fleet.perform(.renamePane(first, label: "named-pane"), on: lab.machine)
        var session = try #require(await lab.snapshot()?.session)
        #expect(session.pane(first)?.label == "named-pane", "\(String(describing: session.pane(first)))")
        #expect(session.pane(second)?.label == nil)
        try await lab.fleet.perform(.renamePane(first, label: nil), on: lab.machine)
        session = try #require(await lab.snapshot()?.session)
        #expect(session.pane(first)?.label == nil)
        // Same panes, same terminals, other places.
        let tab = try #require(session.pane(first)?.tabID)
        let before = try #require(session.layout(of: tab)?.panes)
        let terminals = (session.pane(first)?.terminalID, session.pane(second)?.terminalID)
        try await lab.fleet.perform(.swapPanes(first, with: second), on: lab.machine)
        session = try #require(await lab.snapshot()?.session)
        let after = try #require(session.layout(of: tab)?.panes)
        #expect(before.first { $0.pane == first }?.rect == after.first { $0.pane == second }?.rect, "\(before) \(after)")
        #expect(before.first { $0.pane == second }?.rect == after.first { $0.pane == first }?.rect)
        #expect(session.pane(first)?.terminalID == terminals.0)
        #expect(session.pane(second)?.terminalID == terminals.1)
        try await lab.fleet.perform(.closeWorkspace(workspace), on: lab.machine)
    }

    // MARK: Losing things

    /// `cut` drops the connection the stream is on. The pane comes back by itself, with its content.
    func reattachAfterLostConnection(cut: () async throws -> Void) async throws {
        let pane = try await openPane(label: "lost")
        pane.type("echo before-the-cut\r")
        try await pane.waitForScreen("the marker") { $0.contains("before-the-cut") }
        let attachesBefore = await lab.log.controls.count
        let start = ContinuousClock.now
        try await cut()
        try await pane.waitForStatus("the loss to show", within: .seconds(30)) { $0 != .live }
        try await pane.waitForStatus("the reattach", within: .seconds(60)) { $0 == .live }
        print("[terminal-e2e] lost connection: live again after \(ContinuousClock.now - start)")
        #expect(await lab.log.controls.count > attachesBefore)
        #expect(await lab.log.controls.last?.contains("'--takeover'") == true)
        try await pane.waitForScreen("the content to be intact") { $0.contains("before-the-cut") }
        pane.type("echo after-the-cut\r")
        try await pane.waitForScreen("input after the reattach") { $0.contains("after-the-cut") }
        try await finishWorkspace(of: pane)
    }

    /// Another client takes the terminal. The pane says so, and nothing retries, until a person says.
    func takeover() async throws {
        let pane = try await openPane(label: "takeover")
        pane.type("echo mine\r")
        try await pane.waitForScreen("the marker") { $0.contains("mine") }
        let target = try #require(await lab.snapshot()?.session?.pane(pane.key.pane)?.terminalID?.rawValue)
        let attachesBefore = await lab.log.controls.count
        // Stdin stays open, as a real other client's would, until this ends it.
        let other = try await lab.outside.exec(RemoteCommand(
            loginShellLine: "'\(herdrPath)' '--session' 'nyatest' 'terminal' 'session' 'control' '\(target)' '--takeover'"
        ))
        try await pane.waitForStatus("the takeover to show", within: .seconds(15)) { $0 == .takenOver }
        #expect(pane.session.hasStream == false)
        try await Task.sleep(for: .seconds(4))
        #expect(await lab.log.controls.count == attachesBefore, "it attached again by itself")
        #expect(pane.session.status == .takenOver)
        await other.close()
        try await Task.sleep(for: .seconds(1))
        #expect(pane.session.status == .takenOver, "the other client leaving is no invitation either")
        #expect(await lab.log.controls.count == attachesBefore)
        lab.hub.reattach(pane.key)
        try await pane.waitForStatus("the button to work") { $0 == .live }
        pane.type("echo mine-again\r")
        try await pane.waitForScreen("input after taking it back") { $0.contains("mine-again") }
        try await finishWorkspace(of: pane)
    }

    /// A pane that closes says so, and nothing polls for it.
    func paneCloses() async throws {
        let pane = try await openPane(label: "closing")
        let attachesBefore = await lab.log.controls.count
        let id = pane.key.pane.rawValue
        let closed = await lab.snapshot()?.session?.pane(pane.key.pane)?.workspaceID
        _ = try await lab.herdr("pane close \(id)", herdrPath: "'\(herdrPath)'")
        try await pane.waitForStatus("the pane to be gone", within: .seconds(10)) { $0 != .live && $0 != .connecting }
        try await Task.sleep(for: .seconds(3))
        #expect(await lab.log.controls.count == attachesBefore, "it attached again to a pane that is gone")
        #expect(pane.session.hasStream == false)
        lab.hide(pane)
        if let closed, await lab.snapshot()?.session?.workspace(closed) != nil {
            try await lab.fleet.perform(.closeWorkspace(closed), on: lab.machine)
        }
    }

    // MARK: More panes than the limit

    /// More panes on screen than the limit, on one machine. The limit holds, each pane says what it is doing, a person can
    /// choose, and hiding gives slots back.
    func attachCap(limit: Int) async throws {
        let count = limit + 3
        let outcome = try await lab.fleet.perform(.createWorkspace(label: "many"), on: lab.machine)
        let workspace = try #require(outcome.workspace)
        var ids = [try #require(outcome.pane)]
        for _ in 1..<count {
            let tab = try await lab.fleet.perform(.createTab(workspace, label: nil), on: lab.machine)
            ids.append(try #require(tab.pane))
        }
        let session = try #require(await lab.snapshot()?.session)
        let panes = ids.enumerated().map { index, id in
            // swiftlint:disable:next force_unwrapping
            lab.show(session.pane(id)!, size: CGSize(width: 300, height: 200), offset: CGFloat(index * 8))
        }
        let waitLimit = ContinuousClock.now + .seconds(60)
        while lab.hub.attachedCount < limit || panes.filter({ $0.session.status == .live }).count < limit {
            if ContinuousClock.now > waitLimit {
                throw LabTimeout(description: "attached \(lab.hub.attachedCount), \(panes.map(\.session.status))")
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(lab.hub.attachedCount == limit)
        #expect(await lab.log.openCount == limit)
        let waiting = panes.filter { $0.session.status == .waitingForSlot }
        #expect(waiting.count == count - limit, "\(panes.map(\.session.status))")
        print("[terminal-e2e] attach cap: \(count) panes on screen, \(lab.hub.attachedCount) streams, \(waiting.count) waiting")
        // Every attached pane really works, across however many SSH connections that took.
        let live = panes.filter { $0.session.status == .live }
        for (index, pane) in live.enumerated() { pane.type("echo pane-\(index)-ok\r") }
        for (index, pane) in live.enumerated() {
            try await pane.waitForScreen("pane \(index)") { $0.contains("pane-\(index)-ok") }
        }
        // A person picks one that waits: it attaches, and the limit still holds.
        let chosen = try #require(waiting.first)
        lab.hub.reattach(chosen.key)
        try await chosen.waitForStatus("the chosen pane") { $0 == .live }
        try await Task.sleep(for: .seconds(1))
        #expect(lab.hub.attachedCount == limit)
        #expect(await lab.log.openCount == limit)
        // Hiding panes frees slots for those still waiting.
        for pane in live { lab.hide(pane) }
        for pane in panes where !live.contains(where: { $0 === pane }) {
            try await pane.waitForStatus("a waiting pane to get a slot") { $0 == .live }
        }
        for pane in panes where !live.contains(where: { $0 === pane }) { lab.hide(pane) }
        try await lab.fleet.perform(.closeWorkspace(workspace), on: lab.machine)
    }

    /// Off screen past the grace period: the stream goes, and showing it again brings it back with its content.
    func offScreen(grace: Duration) async throws {
        let pane = try await openPane(label: "hidden")
        pane.type("echo seen-before\r")
        try await pane.waitForScreen("the marker") { $0.contains("seen-before") }
        let snapshot = try #require(await lab.snapshot()?.session?.pane(pane.key.pane))
        lab.hide(pane)
        #expect(lab.hub.existingSession(for: pane.key)?.hasStream == true, "still attached within the grace period")
        try await Task.sleep(for: grace + .seconds(2))
        #expect(lab.hub.existingSession(for: pane.key)?.status == .parked)
        #expect(lab.hub.existingSession(for: pane.key)?.hasStream == false)
        let again = lab.show(snapshot)
        try await again.waitForStatus("the reattach") { $0 == .live }
        try await again.waitForScreen("the content") { $0.contains("seen-before") }
        try await finishWorkspace(of: again)
    }

    // MARK: A real agent

    /// cursor-agent, with a harmless prompt, in a directory under /tmp/nyatest. Its frames go to a file for looking at colors
    /// (see "Theme" in docs/ARCHITECTURE.md). A running agent can take 40 seconds to draw on lyn, so the waits are long.
    func cursorAgent(directory: String) async throws {
        let pane = try await openPane(label: "agent")
        let dump = FrameDump(path: ProcessInfo.processInfo.environment["NYA_TERMINAL_FRAME_DUMP"])
        pane.session.observeFrames { dump.write($0) }
        pane.type("mkdir -p \(directory) && cd \(directory) && /root/.local/bin/cursor-agent\r")
        // A first run in a directory asks whether to trust it. A running agent can be slow to draw at all.
        try await pane.waitForScreen("the agent to draw", within: .seconds(120)) {
            $0.contains("Workspace Trust") || $0.contains("Plan, search")
        }
        if pane.screen.contains("Workspace Trust"), !pane.screen.contains("Plan, search") { pane.type("a") }
        try await pane.waitForScreen("the composer", within: .seconds(120)) { $0.contains("Plan, search") }
        try await pane.capture(named: "lyn-cursor-agent-idle")
        // It handles keys only once it is ready, and then one at a time as a keyboard would send them.
        try await Task.sleep(for: .seconds(5))
        for character in "Reply with the single word pong and do not use any tools." {
            pane.type(String(character))
            try await Task.sleep(for: .milliseconds(15))
        }
        try await pane.waitForScreen("the prompt in the composer", within: .seconds(60)) { $0.contains("single word pong") }
        try await pane.capture(named: "lyn-cursor-agent-composer")
        pane.type("\r")
        // What the model says is not the test. That its screen renders and takes keys is.
        try await Task.sleep(for: .seconds(20))
        print("[terminal-e2e] cursor-agent screen:\n\(pane.screen)")
        try await pane.capture(named: "lyn-cursor-agent-answer")
        pane.type("\u{3}")
        try await Task.sleep(for: .seconds(1))
        pane.type("\u{3}")
        try await Task.sleep(for: .seconds(2))
        pane.session.observeFrames(nil)
        dump.close()
        try await finishWorkspace(of: pane)
    }

    // MARK: The server goes and comes back

    /// A server stop says so and does not poll. When a server is back, panes that exist attach. Comes last, since it ends
    /// everything on the server.
    func serverRestart() async throws {
        let pane = try await openPane(label: "restart")
        let start = await lab.log.controls.count
        _ = try await lab.herdr("server stop", herdrPath: "'\(herdrPath)'")
        try await pane.waitForStatus("the stop to show", within: .seconds(10)) { $0 == .serverStopped }
        try await Task.sleep(for: .seconds(5))
        #expect(await lab.log.controls.count == start, "it tried to attach to a stopped server")
        #expect(pane.session.status == .serverStopped)
        let runtime = try #require(await lab.fleet.runtime(for: lab.machine))
        try await lab.waitForMachine("the machine to see no server") {
            if case .backoff(let info) = $0.connection, case .serverNotRunning = info.failure { return true }
            return false
        }
        try await runtime.startServer()
        try await lab.waitForMachine("the machine online again") { $0.connection == .online }
        let outcome = try await lab.fleet.perform(.createWorkspace(label: "after"), on: lab.machine)
        let freshID = try #require(outcome.pane)
        let fresh = try #require(await lab.snapshot()?.session?.pane(freshID))
        let shown = lab.show(fresh)
        try await shown.waitForPrompt()
        shown.type("echo server-is-back\r")
        try await shown.waitForScreen("a terminal on the new server") { $0.contains("server-is-back") }
        // Whatever became of the old pane, it is not spinning: a new id, an attach, or closed for good.
        try await Task.sleep(for: .seconds(1))
        print("[terminal-e2e] restart: old pane is \(pane.session.status)")
        lab.hide(pane)
        lab.hide(shown)
    }
}

extension LabPane {
    /// A real click through the surface's own handler, in the middle of the view.
    func click() {
        guard let view = window.contentView?.firstSurface else { return }
        let point = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        for (type, send) in [
            (NSEvent.EventType.leftMouseDown, view.mouseDown(with:)), (.leftMouseUp, view.mouseUp(with:))
        ] {
            guard let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ) else { continue }
            send(event)
        }
    }

    /// The surface as it is drawn, in light and dark, if `NYA_TERMINAL_SHOTS` names a directory.
    func capture(named name: String) async throws {
        guard let directory = ProcessInfo.processInfo.environment["NYA_TERMINAL_SHOTS"],
              let view = window.contentView?.firstSurface else { return }
        for (appearance, label) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .seconds(1))
            guard let surface = view.layer?.firstIOSurface else {
                print("[terminal-e2e] no surface to capture for \(name)")
                return
            }
            let image = CIImage(ioSurface: surface)
            guard let cgImage = CIContext().createCGImage(image, from: image.extent),
                  let data = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else { continue }
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name)-\(label).png"))
        }
        window.appearance = NSAppearance(named: .aqua)
    }

    func waitForScrollPosition(
        _ what: String, within limit: Duration = .seconds(10), _ condition: (PaneScroll?) -> Bool
    ) async throws {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < limit {
            if condition(session.scroll) { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw LabTimeout(description: "timed out waiting for \(what). Scroll \(String(describing: session.scroll))")
    }
}

private extension CALayer {
    /// libghostty presents through an `IOSurface` as a layer's contents, which can be read in-process with no permission.
    var firstIOSurface: IOSurfaceRef? {
        if let contents, CFGetTypeID(contents as CFTypeRef) == IOSurfaceGetTypeID() {
            return unsafeBitCast(contents as AnyObject, to: IOSurfaceRef.self)
        }
        for sublayer in sublayers ?? [] {
            if let found = sublayer.firstIOSurface { return found }
        }
        return nil
    }
}

extension NSView {
    /// The surface: the one with a pane's id as its identifier.
    var firstSurface: NSView? {
        if identifier != nil, !(self is NSControl) { return self }
        for child in subviews {
            if let found = child.firstSurface { return found }
        }
        return nil
    }
}

/// Frames as they arrive, from the reader's task.
final class FrameTally: Sendable {
    private struct State {
        var total = 0
        var bytes = 0
        var full = 0
        var times: [ContinuousClock.Instant] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func count(_ frame: TerminalFrame) {
        state.withLock { state in
            state.total += 1
            state.bytes += frame.bytes.count
            if frame.full { state.full += 1 }
            state.times.append(.now)
            if state.times.count > 4096 { state.times.removeFirst(2048) }
        }
    }

    var total: Int { state.withLock(\.total) }

    func lastFrameTime(since start: ContinuousClock.Instant) -> Duration? {
        state.withLock { state in state.times.first { $0 >= start }.map { $0 - start } }
    }

    var summary: String {
        state.withLock { "\($0.total) frames, \($0.bytes) bytes, \($0.full) full" }
    }
}

struct LatencyReport: CustomStringConvertible {
    let p50: Duration
    let p95: Duration
    let max: Duration
    let count: Int

    init(_ samples: [Duration]) {
        let sorted = samples.sorted()
        count = sorted.count
        p50 = sorted[sorted.count / 2]
        p95 = sorted[sorted.count * 95 / 100]
        max = sorted[sorted.count - 1]
    }

    private func ms(_ duration: Duration) -> String {
        let parts = duration.components
        return String(format: "%.1f ms", Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15)
    }

    var description: String { "n=\(count) p50 \(ms(p50)), p95 \(ms(p95)), max \(ms(max))" }
}

/// Raw frames for later study. Only when `NYA_TERMINAL_FRAME_DUMP` names a file.
final class FrameDump: Sendable {
    private let handle: OSAllocatedUnfairLock<FileHandle?>

    init(path: String?) {
        var file: FileHandle?
        if let path {
            FileManager.default.createFile(atPath: path, contents: nil)
            file = FileHandle(forWritingAtPath: path)
        }
        handle = OSAllocatedUnfairLock(uncheckedState: file)
    }

    func write(_ frame: TerminalFrame) {
        handle.withLockUnchecked { $0?.write(frame.bytes + Data("\n<<frame>>\n".utf8)) }
    }

    func close() {
        handle.withLockUnchecked { file in
            try? file?.close()
            file = nil
        }
    }
}

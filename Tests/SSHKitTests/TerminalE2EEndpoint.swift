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
    /// Until the program in the pane sees the size of the pane's view: herdr lays the tab out after the views report theirs.
    func waitForProgramSize(within limit: Duration = .seconds(15)) async throws {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < limit {
            let grid = try #require(session.currentGrid)
            type("clear; stty size\r")
            try await Task.sleep(for: .milliseconds(700))
            if screen.contains("\n\(grid.rows) \(grid.columns)") || screen.hasPrefix("\(grid.rows) \(grid.columns)") { return }
        }
        throw LabTimeout(description: "the program never saw \(String(describing: session.currentGrid)). Screen:\n\(screen)")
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
            try await scenario.scrollback()
        }
    }

    @Test func volume() async throws {
        try await withLocalLab(terminals: .endpointWhereAvailable) { scenario, _ in
            try await scenario.flood()
        }
    }

    @Test func copyMouseAndSeen() async throws {
        try await withLocalLab(terminals: .endpointWhereAvailable) { scenario, _ in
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

#if DEBUG
import Domain
import FeatureFiles
import FeatureTerminal
import FeatureWorkspace
import Foundation
import HostLink
import Navigation

/// The whole product, one machine, one run: the same steps over SSH and on this Mac, as what is above the seam should not be able to tell.
extension AutomationRun {
    /// After `first`, which added the machine and trusted its key.
    func walkthroughScenario() async throws {
        let host = try selectFixture()
        try require(!host.isLocal, "an SSH machine")
        try await walkThrough(host)
    }

    /// The Mac's own herdr. It is in the list by itself on a first run, with the session and home that `LocalRunGuard` insists on.
    func localScenario() async throws {
        try require(LocalMachine.isSupported, "a Mac has a Local machine")
        let host = try unwrap(graph.catalog.hosts.first { $0.isLocal }, "the Local machine, there from the first run")
        try require(host.herdrSession == "nyatest", "an automated run has session nyatest only")
        graph.settings.route = .host(host.id)
        let test = graph.hosts.connectionTest(for: host.id)
        test.start(host: host)
        await test.waitUntilFinished()
        guard case .passed(let report) = test.outcome else {
            throw AutomationFailure("the Local test failed: \(test.outcome)")
        }
        try require(report.herdrPath != nil, "herdr is found with no shell PATH to go on")
        try require(report.home == (try value("NYA_TEST_LOCAL_HOME")), "the link is in its isolated home")
        try await shoot("mac-40-local-host")
        try await walkThrough(host)
        try await shoot("mac-41-local-end")
    }

    private func walkThrough(_ host: Domain.Host) async throws {
        graph.selection.route = .machine(host.id)
        try await connect(host.id)
        try require(true, "online")
        let location = try unwrap(graph.workspace.fleet.machine(host.id)?.location, "the location")
        try require(location.serverAddress?.contains("/herdr/sessions/nyatest/") == true, "only session nyatest")
        let ref = try await openWorkspace(on: host.id, label: "walk")
        try await typingThroughTheWindow(ref)
        try require(true, "a terminal, typed into through the window")
        try await filesBothWays(host.id)
        graph.workspace.open(pane: ref.key.pane, on: host.id)
        try await settle(.seconds(1))
        try await pastingIntoAShell(ref.key.pane, machine: host.id)
        try require(true, "a paste")
        try await draggingOverClaudeCode(ref, on: host)
        try await agentSaysSomething(ref.key.pane, machine: host.id)
        try require(true, "an agent's state on its workspace, and a link to its pane")
        try await reattachAfterServerStop(ref, on: host.id)
        try await connect(host.id)
        try await waitForStatus(ref, "the pane live again") { $0 == .live }
        try await typingThroughTheWindow(ref)
        try require(true, "a reconnect after the server stopped, and the terminal works")
        try await reloadFromTheMenu(ref, on: host.id)
        try await restartFromThePage(ref, on: host.id)
    }

    /// A drag over Claude Code reaches it, through the window as a person's, on this Mac where the surface no longer sees it as well as
    /// over SSH where it does. `cat -v` stands in, under the name herdr knows Claude Code by: herdr reads `argv[0]`, and a copy of a
    /// system binary under another name is killed. Whether the surface selected is not asked: in these runs the app is never active,
    /// and a drag over plain text selects nothing there either. The route itself is `TerminalLeftPressTests`.
    private func draggingOverClaudeCode(_ ref: TerminalRef, on host: Domain.Host) async throws {
        let session = try unwrap(graph.terminals.existingSession(for: ref.key), "the session")
        let grid = try unwrap(session.currentGrid, "a grid")
        let cells = AutomationGrid(columns: Int(grid.columns), rows: Int(grid.rows))
        let pane = ref.key.pane.rawValue
        surface.typeKeys("clear; printf '\\033[?1002h\\033[?1006h'; bash -c 'exec -a claude cat -v'\r")
        try await wait("herdr to name the agent") {
            self.graph.workspace.fleet.machine(host.id)?.session?.pane(ref.key.pane)?.agent == "claude"
        }
        try await settle()
        try surface.mouse(.drag(column: 1, fromRow: 1, toRow: 3), viewIdentifiedBy: pane, grid: cells)
        surface.typeKeys("\r")
        try await waitForText(ref, "^[[<32;")
        try require(true, host.isLocal ? "a drag reaches Claude Code here, past the surface" : "a drag reaches it")
        surface.sendSpecialKey(.controlC)
        try await wait("herdr to let the agent go") {
            self.graph.workspace.fleet.machine(host.id)?.session?.pane(ref.key.pane)?.agent == nil
        }
        surface.typeKeys("printf '\\033[?1002l\\033[?1006l'; clear\r")
        try await settle()
    }

    private func filesBothWays(_ machine: MachineID) async throws {
        graph.selection.show(.files(machine, path: nil))
        let browser = graph.files.browser(for: machine)
        try await waitForBrowser(browser) { $0.path != nil }
        let work = try workDirectory
        let name = "walk-\(UUID().uuidString.prefix(6)).txt"
        let file = work.appendingPathComponent(name)
        try Data("through the seam\n".utf8).write(to: file)
        await browser.upload([file])
        try await waitForTransfer(machine, name) { $0 == .finished }
        browser.reload()
        try await waitForBrowser(browser) { $0.rows.contains { $0.name == name } }
        let downloads = work.appendingPathComponent("walk-down-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        await browser.download(browser.rows.filter { $0.name == name }, to: downloads)
        let landed = downloads.appendingPathComponent(name)
        try await wait("the download") { FileManager.default.fileExists(atPath: landed.path) }
        try require((try? Data(contentsOf: landed)) == Data("through the seam\n".utf8), "up and down, the same bytes")
    }
}
extension AutomationRun {
    /// Reload Machine, as after herdr on it was updated: a new connection from nothing, and the terminal attaches again.
    func reloadFromTheMenu(_ ref: TerminalRef, on machine: MachineID) async throws {
        let epoch = graph.workspace.fleet.machine(machine)?.onlineEpoch ?? 0
        try await press("Reload Machine")
        try await wait("a new connection") {
            let snapshot = self.graph.workspace.fleet.machine(machine)
            return snapshot?.connection == .online && snapshot?.onlineEpoch != epoch
        }
        try await waitForStatus(ref, "the pane live again") { $0 == .live }
        try await typingThroughTheWindow(ref)
        try require(true, "Reload Machine reconnects from nothing, and the terminal works")
    }

    /// Restart, as the machine page's button and its confirmation do: the server hands its panes over, and the shell in the pane is the
    /// same one, so what was typed before is still on its screen.
    func restartFromThePage(_ ref: TerminalRef, on machine: MachineID) async throws {
        surface.typeKeys("clear; echo before-restart\r")
        try await waitForText(ref, "before-restart")
        graph.workspace.requestRestart(machine)
        try require(graph.workspace.pendingRestart == machine, "Restart asks first")
        try await shoot("mac-42-restart-confirm")
        await graph.workspace.confirmRestart(machine)
        try require(graph.workspace.alert == nil, "the handoff was done: \(graph.workspace.alert?.message ?? "")")
        try await connect(machine)
        try await waitForStatus(ref, "the pane live after the restart") { $0 == .live }
        try await waitForText(ref, "before-restart")
        try await typingThroughTheWindow(ref)
        try require(true, "Restart keeps the pane's shell, and the terminal works")
    }
}
#endif

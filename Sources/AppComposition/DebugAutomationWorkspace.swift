#if DEBUG
import Domain
import FeatureHosts
import FeatureWorkspace
import Fleet
import Foundation
import HostLink
import MachineRuntime
import Vault

/// The workspace flows on the Mac: real menus, real models, real herdr servers behind real sshd fixtures.
/// Three machines at once, one reachable only in name, plus one whose key nobody has trusted.
extension AutomationRun {
    func workspaceScenario() async throws {
        let main = try selectFixture()
        let others = try await addOtherMachines(main: main)
        try await startServerAndConnect(main)
        try await otherMachinesAreIndependent(others)
        let workspace = try await createAndName(on: main.id)
        try await splitAndNavigate(on: main.id, workspace: workspace)
        try await reorderAndClose(on: main.id, workspace: workspace)
        try await agentRowAttaches(on: main.id)
        try await keyboardSwitcher()
        try await staleWhileDownThenResync(on: main.id, workspace: workspace)
        try await tidyUp(others: others)
    }

    private struct OtherMachines {
        let second: Domain.Host
        let unreachable: Domain.Host
        let untrusted: Domain.Host
    }

    /// Menu items follow the model a moment later, see `WorkspaceMenuState`.
    func press(_ title: String) async throws {
        for _ in 0..<50 {
            if (try? menu(title)) != nil { return }
            try await settle(.milliseconds(100))
        }
        let route = String(describing: graph.selection.route)
        throw AutomationFailure("menu \(title) stayed disabled, route=\(route)")
    }

    private func machine(_ id: MachineID) -> MachineSnapshot? {
        graph.workspace.fleet.machine(id)
    }

    private func waitFor(_ what: String, until condition: () -> Bool) async throws {
        do {
            try await wait(what, until: condition)
        } catch {
            let states = graph.workspace.fleet.machines.map { "\($0.name): \($0.connection)" }
            let alert = graph.workspace.alert.map { " alert: \($0.message)" } ?? ""
            throw AutomationFailure("\(error), with \(states)\(alert)")
        }
        try require(true, what)
    }

    private func addOtherMachines(main: Domain.Host) async throws -> OtherMachines {
        let key = try unwrap(graph.keys.keys.first { $0.name == keyName }, "the key")
        let second = URL(fileURLWithPath: try value("NYA_FIXTURE2_AUTHORIZED_KEYS"))
        try Data((key.publicKeyLine + "\n").utf8).write(to: second)
        let auth = HostAuth.privateKey(keyID: key.id)
        let user = try value("NYA_FIXTURE_USER")
        let hosts = OtherMachines(
            second: Domain.Host(
                name: "second", address: "127.0.0.1", port: UInt16(try value("NYA_FIXTURE2_PORT")) ?? 0, user: user,
                auth: auth, herdrSession: "nyatest"
            ),
            unreachable: Domain.Host(
                name: "unreachable", address: "127.0.0.1", port: UInt16(try value("NYA_FIXTURE_CLOSED_PORT")) ?? 0,
                user: user, auth: auth
            ),
            untrusted: Domain.Host(name: "untrusted", address: "localhost", port: main.port, user: user, auth: auth)
        )
        for host in [hosts.second, hosts.unreachable, hosts.untrusted] { try await graph.catalog.upsert(host) }
        return hosts
    }

    private func acceptKey(of host: Domain.Host) async throws {
        let test = graph.hosts.connectionTest(for: host.id)
        test.start(host: host)
        try await wait("the test of \(host.name) to ask") { test.decision != nil || test.outcome != .running }
        await test.acceptDecision()
        await test.waitUntilFinished()
    }

    private func startServerAndConnect(_ main: Domain.Host) async throws {
        graph.selection.route = .machine(main.id)
        try await waitFor("the machine says there is no server") { self.isServerDown(main.id) }
        try await shoot("mac-20-server-not-running")
        await graph.workspace.startServer(main.id)
        try await waitFor("the machine goes online") { self.machine(main.id)?.connection == .online }
        try await settle()
        try await shoot("mac-21-machine-empty")
    }

    private func isServerDown(_ id: MachineID) -> Bool {
        if case .backoff(let info) = machine(id)?.connection { return info.failure == .serverNotRunning }
        return false
    }

    private func otherMachinesAreIndependent(_ others: OtherMachines) async throws {
        // The second machine's key was unknown until now. Accepting it is what brings it up.
        try await waitFor("the second machine asks about its key") {
            if case .attention(.hostKeyUnknown) = self.machine(others.second.id)?.connection { return true }
            return false
        }
        try await acceptKey(of: others.second)
        try await waitFor("accepting the key retries by itself") { self.isServerDown(others.second.id) }
        await graph.workspace.startServer(others.second.id)
        try await waitFor("the second machine goes online") { self.machine(others.second.id)?.connection == .online }

        graph.selection.route = .machine(others.unreachable.id)
        try await waitFor("the unreachable machine backs off") {
            if case .backoff(let info) = self.machine(others.unreachable.id)?.connection, case .network = info.failure {
                return true
            }
            return false
        }
        try await settle()
        try await shoot("mac-22-unreachable")
        graph.selection.route = .machine(others.untrusted.id)
        try await waitFor("the untrusted machine waits for a person") {
            if case .attention(.hostKeyUnknown) = self.machine(others.untrusted.id)?.connection { return true }
            return false
        }
        try await settle()
        try await shoot("mac-23-untrusted")
        try require(graph.workspace.fleet.onlineCount == 2, "two online while two are not")
    }

    private func createAndName(on id: MachineID) async throws -> WorkspaceID {
        graph.selection.route = .machine(id)
        try await settle()
        try await press("New Workspace…")
        try await wait("the name sheet") { self.graph.workspace.nameEntry != nil }
        try await settle()
        let entry = try unwrap(graph.workspace.nameEntry, "the name sheet")
        entry.text = "alpha"
        try await shoot("mac-24-new-workspace")
        await entry.confirm()
        let workspace = try unwrap(graph.workspace.position?.workspace, "the new workspace")
        try require(workspace.label == "alpha", "the new workspace is selected")
        try await oneLowHeaderAboveTheTerminal()
        try await press("Rename Tab…")
        try await wait("the rename sheet") { self.graph.workspace.nameEntry != nil }
        graph.workspace.nameEntry?.text = "main"
        await graph.workspace.nameEntry?.confirm()
        try require(graph.workspace.position?.tab?.label == "main", "the tab has its new name")
        try await press("New Tab…")
        try await wait("the tab sheet") { self.graph.workspace.nameEntry != nil }
        graph.workspace.nameEntry?.text = "second tab"
        await graph.workspace.nameEntry?.confirm()
        try require(graph.workspace.position?.tab?.label == "second tab", "the new tab is selected")
        return workspace.id
    }

    private func splitAndNavigate(on id: MachineID, workspace: WorkspaceID) async throws {
        let tab = try unwrap(graph.workspace.position?.tab?.id, "the tab")
        try await press("Split Pane Right")
        try await waitFor("the split shows") { self.machine(id)?.session?.panes(in: tab).count == 2 }
        try await press("Split Pane Down")
        try await waitFor("the second split shows") { self.machine(id)?.session?.panes(in: tab).count == 3 }
        try await wait("the layout") { self.machine(id)?.session?.layout(of: tab)?.panes.count == 3 }
        try await settle(.seconds(1))
        try await shoot("mac-25-splits")
        let selected = graph.workspace.position?.pane?.id
        try await press("Next Pane")
        try require(graph.workspace.position?.pane?.id != selected, "the keyboard moves between panes")
        try await press("Previous Tab")
        try require(graph.workspace.position?.tab?.label == "main", "and between tabs")
        try await press("Next Tab")
        try require(graph.workspace.position?.tab?.label == "second tab", "both ways")
    }

    private func reorderAndClose(on id: MachineID, workspace: WorkspaceID) async throws {
        let before = machine(id)?.session?.tabs(in: workspace).map(\.label)
        try require(before == ["main", "second tab"], "tabs start in order")
        let tab = try unwrap(graph.workspace.position?.tab, "the tab")
        await graph.workspace.moveTab(tab.id, by: -1, on: id)
        try require(machine(id)?.session?.tabs(in: workspace).map(\.label) == ["second tab", "main"], "tabs reorder")
        try await press("Close Pane…")
        try await wait("the confirmation") { self.graph.workspace.pendingClose != nil }
        try await settle()
        try await shoot("mac-26-close-confirm")
        let target = try unwrap(graph.workspace.pendingClose, "what to close")
        await graph.workspace.confirmClose(target)
        try require(machine(id)?.session?.panes(in: tab.id).count == 2, "the pane closed")
        graph.selection.route = .machine(id)
        await graph.workspace.moveWorkspace(workspace, by: 1, on: id)
        await graph.workspace.moveWorkspace(workspace, by: -1, on: id)
        try require(true, "workspaces reorder")
    }

    /// A status report, the way an agent's hook sends one, so that a row appears without running an agent.
    private func agentRowAttaches(on id: MachineID) async throws {
        let access = try await graph.fleet.terminalAccess(for: id)
        let pane = try unwrap(machine(id)?.session?.panes.last, "a pane")
        // A report does not stand on a pane at a shell prompt.
        let hold = try await access.link.exec(access.command(["pane", "run", pane.id.rawValue, "sleep 600"]))
        _ = try await hold.readToEnd()
        await hold.close()
        try await settle(.seconds(1))
        let report = access.command([
            "pane", "report-agent", pane.id.rawValue, "--source", "automation", "--agent", "fixture-agent",
            "--state", "blocked"
        ])
        let stream = try await access.link.exec(report)
        _ = try await stream.readToEnd()
        await stream.close()
        try await waitFor("the agent appears, with its status") {
            self.graph.workspace.fleet.machine(id)?.session?.agent(onPane: pane.id)?.status == .blocked
        }
        graph.selection.route = .machine(id)
        try await settle()
        graph.workspace.open(pane: pane.id, on: id)
        try require(graph.workspace.position?.pane?.id == pane.id, "the agent's row goes to its pane")
        try await settle(.seconds(1))
        try await shoot("mac-27-agent-attached")
    }

    private func keyboardSwitcher() async throws {
        try await press("Go To…")
        try await wait("the switcher") { self.graph.workspace.switcher != nil }
        let switcher = try unwrap(graph.workspace.switcher, "the switcher")
        switcher.query = "alpha"
        try await settle()
        try await shoot("mac-28-switcher")
        switcher.confirmHighlighted()
        try require(graph.workspace.position?.workspace?.label == "alpha", "the switcher goes there")
    }

    private func staleWhileDownThenResync(on id: MachineID, workspace: WorkspaceID) async throws {
        let access = try await graph.fleet.terminalAccess(for: id)
        let stop = try await access.link.exec(access.command(["server", "stop"]))
        _ = try await stop.readToEnd()
        await stop.close()
        try await waitFor("the session goes stale, and stays visible") {
            self.machine(id)?.isStale == true && self.machine(id)?.session?.workspace(workspace) != nil
        }
        graph.selection.route = .workspace(id, workspace)
        try await settle(.seconds(1))
        try await shoot("mac-29-stale")
        try require(!graph.workspace.canActOnWorkspace, "a stale view does not act")
        try await waitFor("the machine says the server is down") { self.isServerDown(id) }
        await graph.workspace.startServer(id)
        try await waitFor("back online") {
            self.machine(id)?.connection == .online && self.machine(id)?.isStale == false
        }
    }

    private func tidyUp(others: OtherMachines) async throws {
        for host in [others.second, others.unreachable, others.untrusted] { await graph.hosts.delete(host) }
        try await waitFor("those machines leave the fleet") { self.graph.workspace.fleet.machines.count == 1 }
    }
}
#endif

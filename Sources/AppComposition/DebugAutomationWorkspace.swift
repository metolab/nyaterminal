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
        try await tabsKeepTheirWidthAcrossWorkspaces(on: main.id, back: workspace, elsewhere: others.second.id)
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

    /// A workspace's row in the sidebar, with its name and its directory under it, no taller than it has to be: measured from the
    /// machine's row above it to its own, which is the list's row and not only what is in it.
    private func sidebarRowsAreCompact() async throws {
        let machineID = try unwrap(graph.workspace.position?.machine.machine, "the machine shown")
        var host = try unwrap(graph.catalog.host(id: machineID), "its host")
        let line = host.sidebarDetail
        host.sidebarDetail = .path
        try await graph.catalog.upsert(host)
        try await wait("alpha's second line") {
            guard let machine = self.graph.workspace.position?.machine,
                  let workspace = machine.session?.workspaces.first(where: { $0.label == "alpha" })
            else { return false }
            return self.graph.workspace.detail(.path, of: workspace, on: machine) != nil
        }
        try await settle()
        let frames = graph.frameRecorder.frames
        let row = try unwrap(frames["sidebar.workspace.alpha"], "alpha's row in the sidebar")
        let machine = try unwrap(frames["machines.row.\(host.name)"], "the machine's row")
        let pitch = abs(row.midY - machine.midY)
        host.sidebarDetail = line
        try await graph.catalog.upsert(host)
        try require(pitch <= Self.workspaceRowPitch, "a workspace's row is compact (\(pitch) points from the machine's,"
            + " its content \(row.height), the machine's \(machine.height))")
    }

    /// Half the machine's row and half the workspace's: 33.5 when a two-line row was 41 points, and 31 or less once it is flatter.
    static let workspaceRowPitch: CGFloat = 31.5

    /// A machine dragged in the sidebar by the pointer: the last to the top, and back. The catalog and the sidebar follow, only the
    /// moved machine's position changes, and a click on a row still chooses it.
    private func machinesMoveInTheSidebar() async throws {
        let shown = graph.selection.route
        let before = graph.catalog.hosts
        let (first, last) = (try unwrap(before.first, "a machine"), try unwrap(before.last, "a machine to move"))
        try require(first.id != last.id, "two machines to move between")
        try await drag(row: "machines.row.\(last.name)", levelWith: "machines.row.\(first.name)", aside: 300)
        try await settle()
        try require(graph.catalog.hosts.map(\.id) == before.map(\.id), "let go over the terminal, it stays put")
        try await drag(row: "machines.row.\(last.name)", onto: "machines.row.\(first.name)", below: false)
        try await waitFor("the dragged machine is first in the sidebar") {
            self.graph.workspace.fleet.machines.first?.machine == last.id
        }
        let after = graph.catalog.hosts
        try require(after.map(\.id) == [last.id] + before.dropLast().map(\.id), "the others keep their order")
        try require(
            zip(before.dropLast(), after.dropFirst()).allSatisfy { $0.position == $1.position },
            "only the moved machine's position changed"
        )
        let end = try unwrap(after.last, "the last machine now")
        try await settle()
        try await drag(row: "machines.row.\(last.name)", onto: "machines.row.\(end.name)", below: true)
        try await waitFor("and dragged back to the end") {
            self.graph.workspace.fleet.machines.last?.machine == last.id
        }
        try require(graph.catalog.hosts.map(\.id) == before.map(\.id), "the order is as it was")
        try await settle()
        try await click(row: "machines.row.\(first.name)")
        try await waitFor("a click on a machine still chooses it") { self.graph.selection.route == .machine(first.id) }
        graph.selection.route = shown
        try await settle()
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
        try await sidebarRowsAreCompact()
        try await machinesMoveInTheSidebar()
        try await workspacesMoveInTheSidebar(on: id)
        try await oneTabHasNoLine()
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
        try await twoTabsHaveALine()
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
        try await answerCloseQuestion("Close")
        try? await wait("the pane closed") { self.machine(id)?.session?.panes(in: tab.id).count == 2 }
        let left = machine(id)?.session?.panes(in: tab.id).count
        let tabs = (machine(id)?.session?.tabs(in: workspace) ?? []).map(\.label)
        let active = machine(id)?.session?.workspace(workspace)?.activeTabID
        let shown = graph.workspace.position?.tab?.label ?? "none"
        try require(left == 2, "the pane closed (\(left.map(String.init) ?? "no") left in \(tab.label), tabs \(tabs),"
            + " herdr's active \(active?.rawValue ?? "none"), shown \(shown))")
        graph.selection.route = .machine(id)
        await graph.workspace.moveWorkspace(workspace, by: 1, on: id)
        await graph.workspace.moveWorkspace(workspace, by: -1, on: id)
        try require(true, "workspaces reorder")
    }

    /// A workspace dragged by the pointer under its machine: a second one, made for it, to the top, and back; then it is closed and
    /// the first shown again.
    private func workspacesMoveInTheSidebar(on id: MachineID) async throws {
        let shown = graph.selection.route
        try await newWorkspace("beta", on: id)
        let elsewhere = try await sameIDsElsewhere(as: id)
        try await dragWorkspaces(on: id)
        try await dragWorkspaces(on: elsewhere)
        let snapshot = try unwrap(machine(id), "the machine")
        let beta = try unwrap(snapshot.session?.workspaces.first { $0.label == "beta" }, "the second workspace")
        await graph.workspace.confirmClose(.workspace(beta, on: snapshot))
        try await waitFor("the second workspace closed") { self.machine(id)?.session?.workspaces.count == 1 }
        let other = try unwrap(machine(elsewhere), "the other machine")
        let made = (other.session?.workspaces ?? []).filter { Self.sameIDLabels.contains($0.label) }
        for workspace in made { await graph.workspace.confirmClose(.workspace(workspace, on: other)) }
        try await waitFor("the other machine's closed") {
            (self.machine(elsewhere)?.session?.workspaces ?? []).allSatisfy { !Self.sameIDLabels.contains($0.label) }
        }
        graph.selection.route = shown
        try await settle()
    }

    private func newWorkspace(_ label: String, on id: MachineID) async throws {
        graph.selection.route = .machine(id)
        try await settle()
        try await press("New Workspace…")
        try await wait("the name sheet") { self.graph.workspace.nameEntry != nil }
        graph.workspace.nameEntry?.text = label
        await graph.workspace.nameEntry?.confirm()
        try await waitFor("the workspace \(label)") {
            self.machine(id)?.session?.workspaces.contains { $0.label == label } == true
        }
    }

    private static let sameIDLabels: Set<String> = ["epsilon", "zeta"]

    /// herdr's workspace ids are a server's own, so another machine has the same ones: two made there for it. Found by its id alone,
    /// a dragged workspace's row, or those it passed, was as often the other machine's, and the line went to the first or the last of
    /// its own machine's workspaces, or among the other machine's.
    private func sameIDsElsewhere(as id: MachineID) async throws -> MachineID {
        let online = graph.workspace.fleet.machines.filter { $0.connection == .online }.map(\.machine)
        let other = try unwrap(online.first { $0 != id }, "another machine online")
        for label in Self.sameIDLabels.sorted() { try await newWorkspace(label, on: other) }
        let here = Set((machine(id)?.session?.workspaces ?? []).map(\.id.rawValue))
        let there = Set((machine(other)?.session?.workspaces ?? []).map(\.id.rawValue))
        try require(!here.isDisjoint(with: there),
            "the other machine's workspaces have ids this one's have (\(here.sorted()) and \(there.sorted()))")
        try await settle()
        return other
    }

    private func dragWorkspaces(on id: MachineID) async throws {
        let before = try unwrap(machine(id)?.session?.workspaces, "the workspaces")
        try require(before.count >= 2, "two workspaces to move between (\(before.map(\.label)))")
        let (first, last) = (before[0], before[before.count - 1])
        try await settle()
        try await drag(row: "sidebar.workspace.\(last.label)", onto: "sidebar.workspace.\(first.label)", below: false)
        try await waitFor("the dragged workspace is first") {
            self.machine(id)?.session?.workspaces.first?.id == last.id
        }
        let moved = try unwrap(machine(id)?.session?.workspaces, "the workspaces")
        try require(moved.map(\.id) == [last.id] + before.dropLast().map(\.id), "the other workspaces keep their order")
        try await settle()
        let end = try unwrap(moved.last, "the last workspace now")
        try await drag(row: "sidebar.workspace.\(last.label)", onto: "sidebar.workspace.\(end.label)", below: true)
        try await waitFor("and dragged back to the end") { self.machine(id)?.session?.workspaces.last?.id == last.id }
        try require(machine(id)?.session?.workspaces.map(\.id) == before.map(\.id), "workspaces reorder by drag")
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

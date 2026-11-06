import Domain
@testable import FeatureWorkspace
import Fleet
import Foundation
import HerdrClient
import MachineRuntime
import Navigation
import TerminalBackend
import Testing

/// Stands in for the fleet: the model only ever sees this protocol.
private actor StubFleet: FleetControlling {
    private var continuation: AsyncStream<FleetSnapshot>.Continuation?
    private(set) var operations: [(WorkspaceOperation, MachineID)] = []
    private(set) var retried: [MachineID] = []
    private(set) var startedServers: [MachineID] = []
    var nextOutcome = WorkspaceOperationOutcome()
    var latest = FleetSnapshot()
    var nextError: (any Error)?

    func updates() -> AsyncStream<FleetSnapshot> {
        let (stream, continuation) = AsyncStream.makeStream(of: FleetSnapshot.self, bufferingPolicy: .bufferingNewest(1))
        self.continuation = continuation
        return stream
    }

    func send(_ snapshot: FleetSnapshot) {
        latest = snapshot
        continuation?.yield(snapshot)
    }

    /// Ahead of the stream, as the real one is after an operation.
    func setLatestOnly(_ snapshot: FleetSnapshot) { latest = snapshot }
    func currentSnapshot() -> FleetSnapshot { latest }
    func set(outcome: WorkspaceOperationOutcome) { nextOutcome = outcome }
    func set(error: (any Error)?) { nextError = error }
    func retry(_ machine: MachineID) { retried.append(machine) }
    func retryBackingOff() {}

    /// How long a `focusTab` takes to answer, for answers that come while others are on their way.
    var focusDelay: Duration?
    func set(focusDelay: Duration?) { self.focusDelay = focusDelay }

    func perform(_ operation: WorkspaceOperation, on machine: MachineID) async throws -> WorkspaceOperationOutcome {
        operations.append((operation, machine))
        if case .focusTab = operation, let focusDelay { try await Task.sleep(for: focusDelay) }
        if let nextError { throw nextError }
        return nextOutcome
    }

    func startServer(on machine: MachineID) throws {
        if let nextError { throw nextError }
        startedServers.append(machine)
    }

    func terminalAccess(for machine: MachineID) throws -> TerminalAccess { throw MachineCommandError.notConnected }

    var updateOutcome = BackendUpdateOutcome(version: nil, output: "")
    private(set) var updated: [MachineID] = []
    func set(updateOutcome: BackendUpdateOutcome) { self.updateOutcome = updateOutcome }

    var branchesByDirectory: [String: String] = [:]
    private(set) var askedDirectories: [[String]] = []
    func set(branches: [String: String]) { branchesByDirectory = branches }

    func gitBranches(on machine: MachineID, in directories: [String]) -> [String: String] {
        askedDirectories.append(directories)
        return branchesByDirectory.filter { directories.contains($0.key) }
    }

    func updateBackend(on machine: MachineID) throws -> BackendUpdateOutcome {
        updated.append(machine)
        if let nextError { throw nextError }
        return updateOutcome
    }
}

private let machineID = MachineID()
private let w1 = WorkspaceID("w1")
private let w2 = WorkspaceID("w2")
private let t1 = TabID("w1:t1")
private let t2 = TabID("w1:t2")
private let p1 = PaneID("w1:p1")
private let p2 = PaneID("w1:p2")
private let p3 = PaneID("w1:p3")

private func session() -> SessionSnapshot {
    SessionSnapshot(
        workspaces: [
            Workspace(id: w1, label: "one", tabCount: 2, activeTabID: t1),
            Workspace(id: w2, label: "two", tabCount: 1, activeTabID: TabID("w2:t1"))
        ],
        tabs: [
            WorkspaceTab(id: t1, workspaceID: w1, label: "a"), WorkspaceTab(id: t2, workspaceID: w1, label: "b"),
            WorkspaceTab(id: TabID("w2:t1"), workspaceID: w2, label: "c")
        ],
        panes: [
            Pane(id: p1, workspaceID: w1, tabID: t1), Pane(id: p2, workspaceID: w1, tabID: t1),
            Pane(id: p3, workspaceID: w1, tabID: t2), Pane(id: PaneID("w2:p1"), workspaceID: w2, tabID: TabID("w2:t1"))
        ],
        layouts: [TabLayout(
            workspaceID: w1, tabID: t1, area: CellRect(column: 0, row: 0, width: 100, height: 40), focusedPane: p2,
            panes: [
                PaneFrame(pane: p1, rect: CellRect(column: 0, row: 0, width: 50, height: 40)),
                PaneFrame(pane: p2, rect: CellRect(column: 50, row: 0, width: 50, height: 40), isFocused: true)
            ]
        )],
        agents: [Agent(paneID: p3, workspaceID: w1, tabID: t2, name: "cursor", status: .blocked)]
    )
}

private func machine(_ connection: MachineConnectionState = .online, session value: SessionSnapshot? = session()) -> MachineSnapshot {
    var snapshot = MachineSnapshot(machine: machineID, name: "box", session: "nyatest")
    snapshot.connection = connection
    snapshot.session = value
    return snapshot
}

/// The usual machine with some panes' statuses set, by their index in `session()`.
private func withStatus(_ statuses: [Int: AgentStatus]) -> MachineSnapshot {
    var value = session()
    for (index, status) in statuses { value.panes[index].agentStatus = status }
    return machine(session: value)
}

@MainActor
private struct Harness {
    let fleet = StubFleet()
    let selection = SelectionStore()
    let model: WorkspaceModel

    init(
        seenRetryDelay: Duration = .milliseconds(20),
        newPaneEnvironment: @escaping @MainActor @Sendable () -> [String: String] = { [:] }
    ) {
        model = WorkspaceModel(dependencies: WorkspaceDependencies(
            fleet: fleet, selection: selection, seenRetryDelay: seenRetryDelay, newPaneEnvironment: newPaneEnvironment
        ))
    }

    func receive(_ snapshot: MachineSnapshot) async throws {
        model.start()
        try await eventually("the model to subscribe") { await fleet.hasSubscriber }
        await fleet.send(FleetSnapshot(machines: [snapshot]))
        try await eventually("the model to follow") { @MainActor in model.fleet.machine(machineID) == snapshot }
    }
}

extension StubFleet {
    fileprivate var hasSubscriber: Bool { continuation != nil }
    fileprivate var focuses: [TabID] {
        operations.map(\.0).compactMap { if case .focusTab(let id) = $0 { id } else { nil } }
    }
    fileprivate var marks: [WorkspaceOperation] {
        operations.map(\.0).filter { if case .markTabSeen = $0 { true } else { false } }
    }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct WorkspaceModelTests {
    @Test func positionResolvesEachRoute() async throws {
        let harness = Harness()
        try await harness.receive(machine())
        harness.selection.route = .machine(machineID)
        #expect(harness.model.position?.machine.name == "box")
        #expect(harness.model.position?.workspace == nil)

        harness.selection.route = .workspace(machineID, w1)
        #expect(harness.model.position?.tab?.id == t1, "the server's active tab")
        #expect(harness.model.position?.pane?.id == p2, "the server's focused pane")

        harness.model.open(pane: p3, on: machineID)
        #expect(harness.selection.route == .pane(machineID, p3))
        #expect(harness.model.position?.workspace?.id == w1)
        #expect(harness.model.position?.tab?.id == t2, "attach goes to the agent's tab")
        #expect(harness.model.position?.pane?.id == p3)

        harness.selection.route = .workspace(machineID, w1)
        #expect(harness.model.position?.tab?.id == t2, "and it stays chosen")
    }

    /// The owner's choice on 2026-11-05: a tab chosen here is herdr's active tab, so that every device opens the workspace on it.
    /// Panes and workspaces stay local.
    @Test func choosingATabTellsHerdrAndNothingElseDoes() async throws {
        let harness = Harness()
        try await harness.receive(machine())
        harness.selection.route = .workspace(machineID, w1)
        harness.model.select(tab: WorkspaceTab(id: t2, workspaceID: w1, label: "b"), on: machineID)
        harness.model.select(tab: WorkspaceTab(id: t2, workspaceID: w1, label: "b"), on: machineID)
        harness.model.selectPane(offset: 1)
        harness.model.selectTab(offset: 1)
        harness.model.selectWorkspace(offset: 1)
        try await eventually("both choices sent") { await harness.fleet.focuses.count == 2 }
        #expect(await harness.fleet.focuses == [t2, t1], "each change of tab once, in order, back to herdr's old one too")
    }

    /// Once herdr has the tab chosen here as its active one, herdr's is followed: a switch on another device shows here.
    @Test func aConfirmedChoiceFollowsHerdrAfter() async throws {
        func active(_ tab: TabID) -> SessionSnapshot {
            var value = session()
            value.workspaces[0].activeTabID = tab
            return value
        }
        let harness = Harness()
        try await harness.receive(machine())
        harness.selection.route = .workspace(machineID, w1)
        harness.model.select(tab: WorkspaceTab(id: t2, workspaceID: w1, label: "b"), on: machineID)
        try await harness.receive(machine(session: active(t1)))
        #expect(harness.model.position?.tab?.id == t2, "a snapshot from before herdr had it does not take the choice away")
        try await harness.receive(machine(session: active(t2)))
        try await harness.receive(machine(session: active(t1)))
        #expect(harness.model.position?.tab?.id == t1, "after herdr had it, a switch elsewhere shows here")
    }

    /// The workspace scenario chose a new tab, the old one and the new one again, quickly: the answer to the first said herdr had
    /// the new one, that was taken as the last choice done, and the answer to the second then showed the old one.
    @Test func answersToEarlierChoicesDoNotUndoTheLast() async throws {
        func active(_ tab: TabID) -> SessionSnapshot {
            var value = session()
            value.workspaces[0].activeTabID = tab
            return value
        }
        let harness = Harness()
        try await harness.receive(machine())
        await harness.fleet.set(focusDelay: .milliseconds(300))
        harness.selection.route = .workspace(machineID, w1)
        for id in [t2, t1, t2] {
            harness.model.select(tab: WorkspaceTab(id: id, workspaceID: w1, label: ""), on: machineID)
        }
        try await harness.receive(machine(session: active(t2)))
        try await harness.receive(machine(session: active(t1)))
        #expect(harness.model.position?.tab?.id == t2, "the last choice stands while herdr has not had it")
        try await eventually("all three answered") { @MainActor in harness.model.tabFocusesOnTheirWay == 0 }
        #expect(await harness.fleet.focuses == [t2, t1, t2])
        try await harness.receive(machine(session: active(t2)))
        try await harness.receive(machine(session: active(t1)))
        #expect(harness.model.position?.tab?.id == t1, "once all are answered, herdr's is followed")
    }

    /// Closing the tab on show went to herdr's active tab, the last one made, rather than the one beside it.
    @Test func aClosedTabGivesWayToItsNeighbour() async throws {
        let t3 = TabID("w1:t3")
        func three(without gone: Set<TabID> = []) -> SessionSnapshot {
            var value = session()
            value.workspaces[0].activeTabID = t3
            value.tabs.insert(WorkspaceTab(id: t3, workspaceID: w1, label: "c"), at: 2)
            value.tabs.removeAll { gone.contains($0.id) }
            return value
        }
        let harness = Harness()
        try await harness.receive(machine(session: three()))
        harness.selection.route = .workspace(machineID, w1)
        harness.model.select(tab: WorkspaceTab(id: t1, workspaceID: w1, label: "a"), on: machineID)

        let down = BackoffInfo(failure: .network("x"), attempt: 1, retryAt: Date())
        try await harness.receive(machine(.backoff(down), session: three(without: [t1])))
        try await harness.receive(machine(session: three()))
        #expect(harness.model.position?.tab?.id == t1, "a snapshot from a machine that is down proves nothing gone")

        try await harness.receive(machine(session: three(without: [t1])))
        #expect(harness.model.position?.tab?.id == t2, "the one after it, not the server's active one")

        harness.model.select(tab: WorkspaceTab(id: t3, workspaceID: w1, label: "c"), on: machineID)
        try await harness.receive(machine(session: three(without: [t1, t3])))
        #expect(harness.model.position?.tab?.id == t2, "the last one gives way to the one before it")
    }

    /// The owner's infra-maintain: `done` in a tab that was not the active one, and looking at it here never cleared it.
    @Test func aShownTabWithADonePaneIsMarkedSeenOncePerFinish() async throws {
        let harness = Harness()
        try await harness.receive(withStatus([2: .done]))
        harness.selection.route = .workspace(machineID, w1)
        harness.model.isLookedAt = true
        // Tab t1 is shown, and its panes are not done. Then t2 is shown, but with no window in front.
        harness.model.isLookedAt = false
        harness.model.select(tab: WorkspaceTab(id: t2, workspaceID: w1, label: "b"), on: machineID)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await harness.fleet.marks.isEmpty, "what is not in front is not seen")

        harness.model.isLookedAt = true
        try await eventually("the shown tab to be marked seen") { await harness.fleet.marks == [.markTabSeen(t2)] }
        await harness.fleet.send(FleetSnapshot(machines: [withStatus([2: .done])]))
        harness.selection.route = .workspace(machineID, w1)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await harness.fleet.marks.count == 1, "once, while the server has not answered")

        // Seen, then finished again: a new finish is told again.
        await harness.fleet.send(FleetSnapshot(machines: [withStatus([2: .idle])]))
        try await eventually("idle to arrive") { @MainActor in harness.model.position?.pane?.agentStatus == .idle }
        await harness.fleet.send(FleetSnapshot(machines: [withStatus([2: .done])]))
        try await eventually("the second finish to be marked") { await harness.fleet.marks.count == 2 }
        #expect(harness.model.alert == nil)
    }

    /// A second agent in the tab finishing before the first one's mark was answered is a finish of its own.
    @Test func eachFinishInATabIsTold() async throws {
        let harness = Harness()
        try await harness.receive(withStatus([0: .done, 1: .working]))
        harness.selection.route = .workspace(machineID, w1)
        harness.model.beginCreateTab(in: w1, on: machineID)
        harness.model.isLookedAt = true
        try await Task.sleep(for: .milliseconds(50))
        #expect(await harness.fleet.marks.isEmpty, "a sheet over the tab hides it")
        harness.model.nameEntry = nil
        try await eventually("the first finish to be marked") { await harness.fleet.marks == [.markTabSeen(t1)] }
        await harness.fleet.send(FleetSnapshot(machines: [withStatus([0: .done, 1: .done])]))
        try await eventually("the second finish to be marked") { await harness.fleet.marks.count == 2 }
        await harness.fleet.send(FleetSnapshot(machines: [withStatus([0: .idle, 1: .done])]))
        try await Task.sleep(for: .milliseconds(50))
        #expect(await harness.fleet.marks.count == 2, "a pane already told is not told again")
    }

    /// A server refusing the mark is not asked again on every snapshot.
    @Test func aFailedMarkWaitsBeforeTryingAgain() async throws {
        let harness = Harness(seenRetryDelay: .milliseconds(400))
        await harness.fleet.set(error: MachineCommandError.notConnected)
        try await harness.receive(withStatus([2: .done]))
        harness.model.open(pane: p3, on: machineID)
        harness.model.isLookedAt = true
        try await eventually("the first try") { await harness.fleet.marks.count == 1 }
        for title in ["a", "b", "c"] {
            var snapshot = withStatus([2: .done])
            snapshot.session?.panes[0].title = title
            await harness.fleet.send(FleetSnapshot(machines: [snapshot]))
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await harness.fleet.marks.count == 1, "snapshots within the delay send nothing")
        await harness.fleet.set(error: nil)
        try await Task.sleep(for: .milliseconds(500))
        harness.model.isLookedAt = false
        harness.model.isLookedAt = true
        try await eventually("a try after the delay") { await harness.fleet.marks.count == 2 }
        #expect(harness.model.alert == nil, "a person did nothing, so nothing is shown")
    }

    @Test func aRouteToSomethingGoneFallsBackOnlyOnFreshData() async throws {
        let harness = Harness()
        try await harness.receive(machine())
        harness.selection.route = .pane(machineID, p1)
        var without = session()
        without.panes.removeAll { $0.id == p1 }

        // Stale data proves nothing.
        try await harness.receive(machine(.backoff(BackoffInfo(failure: .network("x"), attempt: 1, retryAt: Date())), session: without))
        #expect(harness.selection.route == .pane(machineID, p1))

        try await harness.receive(machine(.online, session: without))
        #expect(harness.selection.route == .machine(machineID), "the last thing seen no longer knew the pane")

        // A pane closing with its workspace still there goes back to the workspace.
        try await harness.receive(machine())
        harness.selection.route = .pane(machineID, p1)
        try await harness.receive(machine(.online, session: without))
        #expect(harness.selection.route == .workspace(machineID, w1))

        harness.selection.route = .workspace(machineID, WorkspaceID("gone"))
        try await harness.receive(machine(.online, session: session()))
        #expect(harness.selection.route == .machine(machineID))
    }

    @Test func aMachineLeavingTheFleetClearsItsRoute() async throws {
        let harness = Harness()
        try await harness.receive(machine())
        harness.selection.route = .workspace(machineID, w1)
        await harness.fleet.send(FleetSnapshot(machines: []))
        try await eventually { @MainActor in harness.selection.route == nil }
    }

    /// A link from a notification on a cold start gets here before the host list does. It must still be there when it comes.
    @Test func aRouteWaitsForTheFirstHostList() async throws {
        let harness = Harness()
        let unknown = MachineID()
        harness.selection.route = .pane(unknown, PaneID("w1:p1"))
        harness.model.start()
        try await eventually("the model to subscribe") { await harness.fleet.hasSubscriber }
        await harness.fleet.send(FleetSnapshot(machines: []))
        try await Task.sleep(for: .milliseconds(50))
        #expect(harness.selection.route == .pane(unknown, PaneID("w1:p1")))
        await harness.fleet.send(FleetSnapshot(machines: [machine()], generation: 1))
        try await eventually { @MainActor in harness.selection.route == nil }
    }

    @Test func aHostRouteIsLeftAlone() async throws {
        let harness = Harness()
        try await harness.receive(machine())
        harness.selection.route = .host(MachineID())
        #expect(harness.model.position == nil)
        await harness.fleet.send(FleetSnapshot(machines: []))
        try await Task.sleep(for: .milliseconds(50))
        #expect(harness.selection.route != nil)
    }

    @Test func createSelectsWhatWasCreated() async throws {
        let harness = Harness()
        try await harness.receive(machine())
        await harness.fleet.set(outcome: WorkspaceOperationOutcome(workspace: w2, tab: TabID("w2:t1"), pane: PaneID("w2:p1")))
        harness.model.beginCreateWorkspace(on: machineID)
        let entry = try #require(harness.model.nameEntry)
        #expect(entry.canConfirm, "a new workspace may go without a name")
        entry.text = "  fresh  "
        await entry.confirm()
        #expect(harness.model.nameEntry == nil)
        #expect(harness.selection.route == .workspace(machineID, w2))
        let sent = try #require(await harness.fleet.operations.first)
        #expect(sent.0 == .createWorkspace(label: "fresh"))
    }

    /// What makes a pane tells its shell this device's environment, asked as it is made. Nothing else carries one.
    @Test func panesAreMadeWithThisDevicesEnvironment() async throws {
        let light = ["COLORFGBG": "0;15"]
        let harness = Harness(newPaneEnvironment: { light })
        try await harness.receive(machine())
        await harness.fleet.set(outcome: WorkspaceOperationOutcome(workspace: w2, tab: TabID("w2:t1"), pane: PaneID("w2:p1")))
        harness.model.beginCreateWorkspace(on: machineID)
        await harness.model.nameEntry?.confirm()
        harness.model.beginCreateTab(in: w2, on: machineID)
        await harness.model.nameEntry?.confirm()
        await harness.model.split(PaneID("w2:p1"), .right, on: machineID)
        harness.model.beginRename(WorkspaceTab(id: TabID("w2:t1"), workspaceID: w2, label: "a"), on: machineID)
        harness.model.nameEntry?.text = "b"
        await harness.model.nameEntry?.confirm()
        let sent = await harness.fleet.operations.map(\.0)
        #expect(sent == [
            .createWorkspace(label: nil, environment: light), .createTab(w2, label: nil, environment: light),
            .splitPane(PaneID("w2:p1"), .right, environment: light), .renameTab(TabID("w2:t1"), label: "b")
        ])
    }

    /// The environment goes under what an operation already says: its own wins.
    @Test func anOperationsOwnEnvironmentWins() {
        let own = WorkspaceOperation.splitPane(PaneID("w1:p1"), .down, environment: ["A": "own", "B": "b"])
        #expect(own.launching { ["A": "device", "C": "c"] }
            == .splitPane(PaneID("w1:p1"), .down, environment: ["A": "own", "B": "b", "C": "c"]))
        var asked = false
        #expect(WorkspaceOperation.closePane(PaneID("w1:p1")).launching { asked = true; return ["C": "c"] }
            == .closePane(PaneID("w1:p1")))
        #expect(!asked, "only what makes a pane asks")
        #expect(WorkspaceOperation.createWorkspace(label: "a").launching { [:] } == .createWorkspace(label: "a"))
    }

    /// The stream can be behind what an operation did. What was created must stay selected even so.
    @Test func aLateOlderSnapshotCannotUndoASelection() async throws {
        let harness = Harness()
        var older = machine()
        older.session?.workspaces.removeAll { $0.id == w2 }
        try await harness.receive(older)
        let created = FleetSnapshot(machines: [machine()], generation: 5)
        await harness.fleet.setLatestOnly(created)
        await harness.fleet.set(outcome: WorkspaceOperationOutcome(workspace: w2))
        harness.model.beginCreateWorkspace(on: machineID)
        await harness.model.nameEntry?.confirm()
        #expect(harness.selection.route == .workspace(machineID, w2))
        await harness.fleet.send(FleetSnapshot(machines: [older], generation: 4))
        try await Task.sleep(for: .milliseconds(50))
        #expect(harness.selection.route == .workspace(machineID, w2))
        #expect(harness.model.position?.workspace?.id == w2)
    }

    @Test func renameNeedsANameAndSendsTheRightOperation() async throws {
        let harness = Harness()
        try await harness.receive(machine())
        let tab = WorkspaceTab(id: t1, workspaceID: w1, label: "a")
        harness.model.beginRename(tab, on: machineID)
        let entry = try #require(harness.model.nameEntry)
        #expect(entry.text == "a")
        entry.text = "   "
        #expect(!entry.canConfirm)
        await entry.confirm()
        #expect(await harness.fleet.operations.isEmpty)
        entry.text = "new"
        await entry.confirm()
        #expect(await harness.fleet.operations.first?.0 == .renameTab(t1, label: "new"))
    }

    @Test func failuresBecomeAlertsAndTheSheetCloses() async throws {
        let harness = Harness()
        try await harness.receive(machine())
        await harness.fleet.set(error: HerdrError.server(code: "x", message: "the server said no"))
        harness.model.beginCreateTab(in: w1, on: machineID)
        await harness.model.nameEntry?.confirm()
        #expect(harness.model.alert?.message == "the server said no")
        #expect(harness.model.nameEntry == nil)

        harness.model.alert = nil
        await harness.fleet.set(error: MachineCommandError.notConnected)
        await harness.model.startServer(machineID)
        #expect(harness.model.alert != nil)

        harness.model.alert = nil
        await harness.fleet.set(error: MachineCommandError.notApplicable)
        await harness.model.startServer(machineID)
        #expect(harness.model.alert == nil, "a second press is not a failure")
    }

    @Test func closingAsksFirstAndSaysWhatGoes() async throws {
        let harness = Harness()
        try await harness.receive(machine())
        let snapshot = machine()
        let target = PendingClose.tab(WorkspaceTab(id: t2, workspaceID: w1, label: "b"), on: snapshot)
        #expect(target.agentCount == 1)
        harness.model.requestClose(target)
        #expect(await harness.fleet.operations.isEmpty)
        await harness.model.confirmClose(target)
        #expect(harness.model.pendingClose == nil)
        #expect(await harness.fleet.operations.first?.0 == .closeTab(t2))
    }

    @Test func moveOffsetsMeanInsertIndexAndEndsDoNothing() async throws {
        let harness = Harness()
        try await harness.receive(machine())
        await harness.model.moveWorkspace(w1, by: 1, on: machineID)
        #expect(await harness.fleet.operations.last?.0 == .moveWorkspace(w1, toIndex: 2), "past the next one")
        await harness.model.moveWorkspace(w2, by: -1, on: machineID)
        #expect(await harness.fleet.operations.last?.0 == .moveWorkspace(w2, toIndex: 0))
        let count = await harness.fleet.operations.count
        await harness.model.moveWorkspace(w1, by: -1, on: machineID)
        await harness.model.moveWorkspace(w2, by: 1, on: machineID)
        #expect(await harness.fleet.operations.count == count, "already at the end")
        await harness.model.moveTab(t2, by: -1, on: machineID)
        #expect(await harness.fleet.operations.last?.0 == .moveTab(t2, toIndex: 0))
        await harness.model.moveWorkspaces(on: machineID, fromOffsets: IndexSet(integer: 0), toOffset: 2)
        #expect(await harness.fleet.operations.last?.0 == .moveWorkspace(w1, toIndex: 2))
    }

    @Test func aPaneMovesByExchangingPlacesWithItsNeighbor() async throws {
        let harness = Harness()
        try await harness.receive(machine())
        let session = session()
        let first = try #require(session.pane(p1))
        let second = try #require(session.pane(p2))
        await harness.model.movePane(first, by: 1, on: machineID)
        #expect(await harness.fleet.operations.last?.0 == .swapPanes(p1, with: p2))
        await harness.model.movePane(second, by: -1, on: machineID)
        #expect(await harness.fleet.operations.last?.0 == .swapPanes(p2, with: p1))
        let count = await harness.fleet.operations.count
        await harness.model.movePane(first, by: -1, on: machineID)
        await harness.model.movePane(second, by: 1, on: machineID)
        #expect(await harness.fleet.operations.count == count, "nothing at either end")
    }

    @Test func aPaneCanBeRenamedAndCanLoseItsName() async throws {
        let harness = Harness()
        try await harness.receive(machine())
        let pane = try #require(session().pane(p1))
        harness.model.beginRename(pane, on: machineID)
        let entry = try #require(harness.model.nameEntry)
        #expect(entry.canConfirm)
        entry.text = "  logs "
        await entry.confirm()
        #expect(await harness.fleet.operations.last?.0 == .renamePane(p1, label: "logs"))
        harness.model.beginRename(pane, on: machineID)
        let second = try #require(harness.model.nameEntry)
        second.text = "  "
        #expect(second.canConfirm, "no name is a name for a pane: it goes back to the server's")
        await second.confirm()
        #expect(await harness.fleet.operations.last?.0 == .renamePane(p1, label: nil))
    }

    @Test func keyboardActsOnThePositionAndOnlyWhileOnline() async throws {
        let harness = Harness()
        try await harness.receive(machine())
        harness.selection.route = .workspace(machineID, w1)
        #expect(harness.model.canActOnPane)
        harness.model.splitCurrentPane(.down)
        try await eventually { await harness.fleet.operations.count == 1 }
        #expect(await harness.fleet.operations.first?.0 == .splitPane(p2, .down))

        harness.model.closeCurrentPane()
        #expect(harness.model.pendingClose?.operation == .closePane(p2))
        harness.model.pendingClose = nil

        harness.model.selectPane(offset: 1)
        #expect(harness.model.position?.pane?.id == p1, "wraps around, in the layout's order")
        harness.model.selectTab(offset: 1)
        #expect(harness.model.position?.tab?.id == t2)
        harness.model.selectWorkspace(number: 2)
        #expect(harness.selection.route == .workspace(machineID, w2))
        harness.model.selectWorkspace(number: 9)
        #expect(harness.selection.route == .workspace(machineID, w2), "no ninth workspace, no move")

        harness.selection.route = .workspace(machineID, w1)
        let down = BackoffInfo(failure: .network("x"), attempt: 1, retryAt: Date())
        try await harness.receive(machine(.backoff(down)))
        #expect(!harness.model.canActOnPane)
        #expect(!harness.model.canCreateWorkspace)
        #expect(harness.model.canRetry)
        let before = await harness.fleet.operations.count
        harness.model.splitCurrentPane(.right)
        harness.model.newTab()
        harness.model.closeCurrentWorkspace()
        #expect(harness.model.nameEntry == nil && harness.model.pendingClose == nil)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await harness.fleet.operations.count == before, "stale data must not be acted on")
        harness.model.retryCurrentMachine()
        try await eventually { await harness.fleet.retried == [machineID] }
    }

    @Test func theSwitcherFindsAcrossMachinesAndGoes() async throws {
        let harness = Harness()
        var snapshot = machine()
        snapshot.session?.panes[2].agent = "cursor"
        snapshot.session?.panes[2].title = "fixing the bug"
        snapshot.session?.panes[2].agentStatus = .blocked
        try await harness.receive(snapshot)
        harness.model.openSwitcher()
        let switcher = try #require(harness.model.switcher)
        #expect(switcher.entries.count == 1 + 2 + 4)
        switcher.query = "FIXING box"
        #expect(switcher.entries.map(\.title) == ["fixing the bug"])
        #expect(switcher.entries.first?.status == .blocked)
        switcher.confirmHighlighted()
        #expect(harness.model.switcher == nil)
        #expect(harness.selection.route == .pane(machineID, p3))

        harness.model.openSwitcher()
        let second = try #require(harness.model.switcher)
        second.query = "o"
        second.moveHighlight(by: -1)
        #expect(second.highlighted == second.entries.count - 1, "wraps")
        second.query = "two"
        #expect(second.highlighted == 0, "a new query starts at the top")
        second.query = "nothing like this"
        second.confirmHighlighted()
        #expect(harness.model.switcher != nil, "no match, no move")
        second.cancel()
        #expect(harness.model.switcher == nil)
    }

    @Test func anUpdateAsksFirstThenOffersTheRestartItNeeds() async throws {
        let harness = Harness()
        var snapshot = machine()
        snapshot.server = HerdrServerInfo(versionText: "0.9.3", protocolVersion: 1).backendInfo
        try await harness.receive(snapshot)
        harness.model.requestUpdate(machineID)
        #expect(harness.model.pendingUpdate == machineID)
        #expect(await harness.fleet.updated.isEmpty, "nothing runs before a yes")

        await harness.fleet.set(updateOutcome: BackendUpdateOutcome(version: "0.9.5", output: "done"))
        await harness.model.confirmUpdate(machineID)
        #expect(await harness.fleet.updated == [machineID])
        #expect(harness.model.pendingUpdate == nil)
        #expect(harness.model.updatingBackend.isEmpty)
        #expect(harness.model.pendingRestart == machineID, "a newer binary than the server is offered the restart")

        harness.model.pendingRestart = nil
        await harness.fleet.set(updateOutcome: BackendUpdateOutcome(version: "0.9.3", output: "up to date"))
        await harness.model.confirmUpdate(machineID)
        #expect(harness.model.pendingRestart == nil)
        #expect(harness.model.alert?.title.contains("0.9.3") == true, "no restart to offer, and the version said")

        harness.model.alert = nil
        await harness.fleet.set(error: MachineCommandError.updateFailed("no network"))
        await harness.model.confirmUpdate(machineID)
        #expect(harness.model.alert?.message == "no network")
    }

    @Test func theSecondLineSaysWhatWasChosen() async throws {
        let harness = Harness()
        var snapshot = machine()
        snapshot.session?.panes[1].cwd = "/home/me/code/nyaterminal"
        snapshot.session?.panes[1].foregroundCWD = "/home/me/code/nyaterminal/Sources"
        snapshot.session?.panes[1].agent = "cursor"
        snapshot.session?.panes[1].agentStatus = .working
        try await harness.receive(snapshot)
        let one = try #require(snapshot.session?.workspace(w1))
        #expect(harness.model.directory(of: one, on: snapshot) == "/home/me/code/nyaterminal/Sources",
            "the focused pane's program's directory")
        #expect(harness.model.detail(.directory, of: one, on: snapshot) == "…/nyaterminal/Sources")
        #expect(harness.model.detail(.none, of: one, on: snapshot) == nil)
        #expect(harness.model.detail(.agent, of: one, on: snapshot)?.hasPrefix("cursor · ") == true)
        #expect(harness.model.detail(.branch, of: one, on: snapshot) == nil, "nothing until the machine was asked")
        await harness.fleet.set(branches: ["/home/me/code/nyaterminal/Sources": "feat/robot_live"])
        await harness.model.refreshBranches(of: snapshot)
        #expect(harness.model.detail(.branch, of: one, on: snapshot) == "feat/robot_live")
        #expect(await harness.fleet.askedDirectories.last?.contains("/home/me/code/nyaterminal/Sources") == true)
    }

    @Test func treeExpansionIsPerMachine() async throws {
        let harness = Harness()
        try await harness.receive(machine())
        #expect(harness.model.isExpanded(machineID))
        harness.model.toggleExpanded(machineID)
        #expect(!harness.model.isExpanded(machineID))
        harness.model.toggleExpanded(machineID)
        #expect(harness.model.isExpanded(machineID))
    }

    @Test func aPaneNamesItselfBestItCan() {
        var pane = Pane(id: p1, workspaceID: w1, tabID: t1)
        #expect(pane.displayTitle == p1.rawValue)
        pane.cwd = "/tmp/work"
        #expect(pane.displayTitle == "work")
        pane.title = "vim"
        #expect(pane.displayTitle == "vim")
        pane.label = "editor"
        #expect(pane.displayTitle == "editor")
    }

    @Test func routesRoundTripThroughLinks() throws {
        for route in [AppRoute.machine(machineID), .workspace(machineID, WorkspaceID("w1F")), .pane(machineID, PaneID("w1F:p2"))] {
            let url = try #require(route.url)
            #expect(AppRoute(url: url) == route)
        }
        #expect(AppRoute(url: try #require(URL(string: "nyaterminal://pane/\(machineID.rawValue.uuidString)"))) == nil)
        #expect(AppRoute.pane(machineID, p1).liveMachine == machineID)
        #expect(AppRoute.host(machineID).liveMachine == nil)
    }
}

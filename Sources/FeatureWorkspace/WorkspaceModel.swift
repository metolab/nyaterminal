import Domain
import Fleet
import Foundation
import MachineRuntime
import Navigation
import Observation
import TerminalBackend

/// What the workspace feature needs from the rest of the app.
public struct WorkspaceDependencies: Sendable {
    public let fleet: any FleetControlling
    public let selection: SelectionStore
    /// Puts machines before another, or at the end: the host list's order, which the fleet follows. See `HostCatalog.move`.
    public let moveMachines: @MainActor @Sendable ([MachineID], MachineID?) async -> Void
    /// How long a failed `markTabSeen` waits before the next change may send it again, so that a server refusing it is not asked on
    /// every snapshot.
    public let seenRetryDelay: Duration
    /// What this device tells the shell of a pane it makes, asked when it is made. See `TerminalLaunchEnvironment`.
    public let newPaneEnvironment: @MainActor @Sendable () -> [String: String]

    public init(
        fleet: any FleetControlling, selection: SelectionStore,
        moveMachines: @escaping @MainActor @Sendable ([MachineID], MachineID?) async -> Void = { _, _ in },
        seenRetryDelay: Duration = .seconds(10),
        newPaneEnvironment: @escaping @MainActor @Sendable () -> [String: String] = { [:] }
    ) {
        self.fleet = fleet
        self.selection = selection
        self.moveMachines = moveMachines
        self.seenRetryDelay = seenRetryDelay
        self.newPaneEnvironment = newPaneEnvironment
    }
}

/// What the current route points at, as far as it still exists.
public struct WorkspacePosition: Hashable, Sendable {
    public let machine: MachineSnapshot
    public let workspace: Workspace?
    public let tab: WorkspaceTab?
    public let pane: Pane?
}

/// A failure the UI shows until dismissed.
public struct WorkspaceAlert: Hashable, Identifiable, Sendable {
    public let title: String
    public let message: String
    public var id: String { title + message }
}

/// Machine, workspace, tab, pane: the fleet as seen in one window, and what can be done to it.
///
/// Looking around is local, but for tabs: choosing a tab makes it herdr's active one (`show(tab:in:on:)`), so that every device
/// opens a workspace on the same tab, and a TUI on that server follows, the owner's choice of 2026-11-05. Workspaces and panes
/// chosen here tell the server nothing. A tab shown in a window in front with a `done` pane in it is also told it was seen
/// (`markTabSeen`), or the workspace would stay `done` for as long as no herdr TUI went there.
@MainActor
@Observable
public final class WorkspaceModel {
    public private(set) var fleet = FleetSnapshot()
    public let selection: SelectionStore
    public var nameEntry: NameEntryModel?
    public var pendingClose: PendingClose?
    public var alert: WorkspaceAlert?
    public var switcher: SwitcherModel?
    /// A server restart waiting for a person to say yes.
    public var pendingRestart: MachineID?
    /// An update of herdr waiting for a person to say yes, and the machines updating now.
    public var pendingUpdate: MachineID?
    public internal(set) var updatingBackend: Set<MachineID> = []
    /// Each machine's directories and their git branches, for the sidebar's second line. See `WorkspaceDetails`.
    public internal(set) var branches: [MachineID: [String: String]] = [:]
    /// What each machine's herdr binary says it is, asked when its page shows. Its server can be older.
    public internal(set) var binaryVersions: [MachineID: BackendVersion] = [:]
    public private(set) var collapsedMachines: Set<MachineID> = []

    @ObservationIgnored let dependencies: WorkspaceDependencies
    @ObservationIgnored private var follower: Task<Void, Never>?
    /// A tab chosen here that herdr has not yet said is its active one. Once it has, herdr's is followed, so that a tab chosen on
    /// another device or in a TUI shows here too.
    var selectedTabs: [WorkspaceReference: TabID] = [:]
    /// The last `focusTab` sent, so that the next waits for it: two choices in a row must reach herdr in order. While any is on
    /// its way, a snapshot's active tab may be from before the last, so no choice is taken as confirmed.
    @ObservationIgnored var tabFocus: Task<Void, Never>?
    @ObservationIgnored var tabFocusesOnTheirWay = 0
    private var selectedPanes: [TabID: PaneID] = [:]
    /// Some window is in front with nothing over its detail, set by the app. What is shown counts as seen only then.
    public var isLookedAt = false
    /// `done` panes herdr was told were seen, until they are not `done`, so that each finish is told once. The value says which
    /// request told it, so that a late failure clears only its own.
    @ObservationIgnored var markedSeen: [PaneReference: UInt64] = [:]
    @ObservationIgnored var seenRequests: UInt64 = 0
    @ObservationIgnored var followsShownTab = false

    public init(dependencies: WorkspaceDependencies) {
        self.dependencies = dependencies
        selection = dependencies.selection
        // The Files panel is each tab's own, and which tab is shown is known here.
        selection.placeOfFiles = { [weak self] in self?.filesPlace }
    }

    // MARK: Following the fleet

    /// Starts following the fleet. Does nothing if already started.
    public func start() {
        guard follower == nil else { return }
        followShownTab()
        let fleet = dependencies.fleet
        follower = Task { [weak self] in
            for await snapshot in await fleet.updates() {
                self?.receive(snapshot)
            }
        }
    }

    public func stop() {
        follower?.cancel()
        follower = nil
        followsShownTab = false
    }

    func receive(_ snapshot: FleetSnapshot) {
        guard snapshot.generation >= fleet.generation else { return }
        let previous = fleet
        fleet = snapshot
        keepNeighbourTabs(previous: previous)
        forgetConfirmedTabs()
        settleRoute(previous: previous)
    }

    /// A route can outlive what it points at. While a machine is stale that proves nothing, so it stays.
    private func settleRoute(previous: FleetSnapshot) {
        guard let route = selection.route, let machineID = route.liveMachine else { return }
        guard let machine = fleet.machine(machineID) else {
            // Before the first host list nothing can be said to be gone: a link from outside opens the app and gets here first.
            if fleet.generation > 0 || previous.machine(machineID) != nil { selection.route = nil }
            return
        }
        guard !machine.isStale, machine.connection == .online, let session = machine.session else { return }
        switch route {
        case .workspace(_, let id) where session.workspace(id) == nil:
            selection.route = .machine(machineID)
        case .pane(_, let id) where session.pane(id) == nil:
            // Back to where the pane was, if that is still there.
            let owner = previous.machine(machineID)?.session?.pane(id)?.workspaceID
            let parent = owner.flatMap(session.workspace)
            selection.route = parent.map { .workspace(machineID, $0.id) } ?? .machine(machineID)
        default:
            break
        }
    }

    // MARK: Where we are

    public var position: WorkspacePosition? {
        guard let route = selection.route, let machineID = route.liveMachine,
              let machine = fleet.machine(machineID) else { return nil }
        let session = machine.session
        switch route {
        case .workspace(_, let id):
            guard let workspace = session?.workspace(id) else { break }
            let tab = currentTab(in: workspace, machine: machine)
            let pane = tab.flatMap { currentPane(in: $0, machine: machine) }
            return WorkspacePosition(machine: machine, workspace: workspace, tab: tab, pane: pane)
        case .pane(_, let id):
            guard let pane = session?.pane(id) else { break }
            return WorkspacePosition(
                machine: machine, workspace: session?.workspace(pane.workspaceID), tab: session?.tab(pane.tabID),
                pane: pane
            )
        default:
            break
        }
        return WorkspacePosition(machine: machine, workspace: nil, tab: nil, pane: nil)
    }

    /// The tab a workspace shows: the one chosen here, else the server's active one, else the first.
    public func currentTab(in workspace: Workspace, machine: MachineSnapshot) -> WorkspaceTab? {
        guard let session = machine.session else { return nil }
        let reference = WorkspaceReference(machine: machine.machine, workspace: workspace.id)
        if let chosen = selectedTabs[reference], let tab = session.tab(chosen), tab.workspaceID == workspace.id {
            return tab
        }
        if let active = workspace.activeTabID, let tab = session.tab(active) { return tab }
        return session.tabs(in: workspace.id).first
    }

    /// What a tab is called on screen: its name, or for a tab herdr named with a number, its pane's title, since "1" and "2" say
    /// nothing.
    public func title(of tab: WorkspaceTab, on machine: MachineSnapshot) -> String {
        guard tab.label.allSatisfy(\.isNumber), let pane = currentPane(in: tab, machine: machine) else {
            return tab.label
        }
        return pane.displayTitle
    }

    /// The pane a tab has selected: the one chosen here, else the server's focused one, else the first.
    public func currentPane(in tab: WorkspaceTab, machine: MachineSnapshot) -> Pane? {
        guard let session = machine.session else { return nil }
        if let chosen = selectedPanes[tab.id], let pane = session.pane(chosen), pane.tabID == tab.id { return pane }
        if let focused = session.layout(of: tab.id)?.focusedPane, let pane = session.pane(focused) { return pane }
        return session.panes(in: tab.id).first
    }

    // MARK: Going places

    public func open(machine: MachineID) {
        selection.route = .machine(machine)
    }

    public func open(workspace: WorkspaceID, on machine: MachineID) {
        selection.route = .workspace(machine, workspace)
    }

    /// Attach navigation: goes to the pane, whichever workspace and tab it is in.
    public func open(pane: PaneID, on machine: MachineID) {
        if let session = fleet.machine(machine)?.session, let target = session.pane(pane) {
            show(tab: target.tabID, in: target.workspaceID, on: machine)
            selectedPanes[target.tabID] = pane
        }
        selection.route = .pane(machine, pane)
    }

    public func select(tab: WorkspaceTab, on machine: MachineID) {
        show(tab: tab.id, in: tab.workspaceID, on: machine)
        selection.route = .workspace(machine, tab.workspaceID)
    }

    /// Stays on the workspace, so that the sidebar's row stays lit.
    public func select(pane: Pane, on machine: MachineID) {
        show(tab: pane.tabID, in: pane.workspaceID, on: machine)
        selectedPanes[pane.tabID] = pane.id
        selection.route = .workspace(machine, pane.workspaceID)
    }

    /// `select(pane:on:)` by id, for what only knows that.
    public func selectPane(_ id: PaneID, on machine: MachineID) {
        guard let pane = fleet.machine(machine)?.session?.pane(id) else { return }
        select(pane: pane, on: machine)
    }

    /// A machine's files, in the panel beside it. With a pane, from where the pane is, if the server has said.
    public func openFiles(_ machine: MachineID, from pane: Pane? = nil) {
        selection.show(.files(machine, path: pane?.foregroundCWD ?? pane?.cwd))
    }

    /// The machine's connection settings, which are in Settings.
    public func openHostSettings(_ machine: MachineID) {
        selection.show(.host(machine))
    }

    // MARK: The sidebar's tree

    public func toggleExpanded(_ machine: MachineID) {
        if collapsedMachines.remove(machine) == nil { collapsedMachines.insert(machine) }
    }

    public func setExpanded(_ machine: MachineID, _ expanded: Bool) {
        if expanded { collapsedMachines.remove(machine) } else { collapsedMachines.insert(machine) }
    }

    public func isExpanded(_ machine: MachineID) -> Bool {
        !collapsedMachines.contains(machine)
    }

    // MARK: Connections

    public func retry(_ machine: MachineID) {
        let fleet = dependencies.fleet
        Task { await fleet.retry(machine) }
    }

    /// At a person's request, from the machine's screen.
    public func startServer(_ machine: MachineID) async {
        do {
            try await dependencies.fleet.startServer(on: machine)
        } catch MachineCommandError.notApplicable {
            // A second press, after the first already got things moving.
        } catch {
            alert = WorkspaceAlert(title: L10n.text("alert.startFailed"), message: Self.describe(error))
        }
    }

    // MARK: Operations

    /// Runs an operation on a machine, showing a failure. `nil` if it failed.
    @discardableResult
    func run(_ operation: WorkspaceOperation, on machine: MachineID) async -> WorkspaceOperationOutcome? {
        do {
            let operation = operation.launching(with: dependencies.newPaneEnvironment)
            let outcome = try await dependencies.fleet.perform(operation, on: machine)
            receive(await dependencies.fleet.currentSnapshot())
            return outcome
        } catch {
            alert = WorkspaceAlert(title: L10n.text("alert.operationFailed"), message: Self.describe(error))
            return nil
        }
    }

    public func beginCreateWorkspace(on machine: MachineID) {
        nameEntry = NameEntryModel(purpose: .createWorkspace(machine), model: self)
    }

    public func beginCreateTab(in workspace: WorkspaceID, on machine: MachineID) {
        nameEntry = NameEntryModel(purpose: .createTab(machine, workspace), model: self)
    }

    public func beginRename(_ workspace: Workspace, on machine: MachineID) {
        nameEntry = NameEntryModel(
            purpose: .renameWorkspace(machine, workspace.id), initial: workspace.label, model: self
        )
    }

    public func beginRename(_ tab: WorkspaceTab, on machine: MachineID) {
        nameEntry = NameEntryModel(purpose: .renameTab(machine, tab.id), initial: tab.label, model: self)
    }

    func didCreate(_ outcome: WorkspaceOperationOutcome, on machine: MachineID) {
        guard let workspace = outcome.workspace else { return }
        if let tab = outcome.tab { show(tab: tab, in: workspace, on: machine) }
        if let tab = outcome.tab, let pane = outcome.pane { selectedPanes[tab] = pane }
        selection.route = .workspace(machine, workspace)
    }

    public func split(_ pane: PaneID, _ direction: SplitDirection, on machine: MachineID) async {
        guard let outcome = await run(.splitPane(pane, direction), on: machine) else { return }
        if let tab = outcome.tab, let created = outcome.pane { selectedPanes[tab] = created }
    }

    /// A drag in the sidebar, by the offsets of the fleet's machines.
    public func moveMachines(fromOffsets source: IndexSet, toOffset destination: Int) async {
        let move = ListMove.resolve(source, toOffset: destination, in: fleet.machines.map(\.machine))
        await dependencies.moveMachines(move.moved, move.before)
    }

    /// SwiftUI's offsets mean what herdr's `insert_index` means: a position before the item is taken out.
    public func moveWorkspaces(on machine: MachineID, fromOffsets source: IndexSet, toOffset destination: Int) async {
        guard let from = source.first, let session = fleet.machine(machine)?.session,
              session.workspaces.indices.contains(from) else { return }
        await run(.moveWorkspace(session.workspaces[from].id, toIndex: destination), on: machine)
    }

    /// One step along, and nothing at either end.
    public func moveWorkspace(_ id: WorkspaceID, by step: Int, on machine: MachineID) async {
        guard let list = fleet.machine(machine)?.session?.workspaces.map(\.id),
              let index = Self.insertIndex(of: id, in: list, step: step) else { return }
        await run(.moveWorkspace(id, toIndex: index), on: machine)
    }

    public func moveTab(_ id: TabID, by step: Int, on machine: MachineID) async {
        guard let session = fleet.machine(machine)?.session, let workspace = session.tab(id)?.workspaceID,
              let index = Self.insertIndex(of: id, in: session.tabs(in: workspace).map(\.id), step: step)
        else { return }
        await run(.moveTab(id, toIndex: index), on: machine)
    }

    /// `insert_index` counts positions before the item is taken out, so going down one means past the next.
    static func insertIndex<Item: Equatable>(of item: Item, in list: [Item], step: Int) -> Int? {
        guard let index = list.firstIndex(of: item) else { return nil }
        let target = index + step
        guard list.indices.contains(target) else { return nil }
        return step > 0 ? target + 1 : target
    }

    /// What is known of this machine now. A menu's item may hold an older snapshot, and how many agents a close would end must not be old.
    func latest(_ machine: MachineSnapshot) -> MachineSnapshot {
        fleet.machine(machine.machine) ?? machine
    }

    public func requestClose(_ target: PendingClose) {
        pendingClose = target
    }

    /// The dialog's button passes its value, since dismissing the dialog clears `pendingClose` first.
    public func confirmClose(_ target: PendingClose) async {
        pendingClose = nil
        await run(target.operation, on: target.machine)
    }

    static func describe(_ error: any Error) -> String {
        if let backend = error as? any BackendErrorDescribing {
            if let message = backend.serverMessage { return message }
            if backend.isTimeout { return L10n.text("alert.timedOut") }
        }
        return switch error {
        case MachineCommandError.notConnected, MachineCommandError.needsPerson: L10n.text("alert.notConnected")
        case FleetError.noSuchMachine: L10n.text("alert.noSuchMachine")
        case MachineCommandError.handoffFailed(let said): said.isEmpty ? L10n.text("alert.handoffSilent") : said
        case MachineCommandError.updateFailed(let said): said.isEmpty ? L10n.text("alert.updateSilent") : said
        default: String(describing: error)
        }
    }
}

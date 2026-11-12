import Domain
import Fleet
import MachineRuntime
import Navigation

/// Which tab a workspace shows: herdr's active one, which a tab chosen here becomes, so that every device opens a workspace on the
/// same tab. Until herdr says so, the choice is kept here (`selectedTabs`), so that it shows at once and a slow or failed answer
/// does not take it away.
extension WorkspaceModel {
    /// Where the window is, for the Files panel, which each tab has its own of: the tab shown, or with none, as on a machine's
    /// page, the machine.
    public var filesPlace: FilesPlace? {
        guard let position else { return nil }
        let machine = position.machine.machine
        return position.tab.map { .tab(machine, $0.id) } ?? .machine(machine)
    }

    /// Whether a place the Files panel was at is still there: a tab closed is not, nor a machine removed. A machine that is stale,
    /// or not heard from yet, proves nothing gone.
    public func filesPlaceIsThere(_ place: FilesPlace) -> Bool {
        guard let machine = fleet.machine(place.machine) else { return fleet.generation == 0 }
        guard case .tab(_, let tab) = place, !machine.isStale, machine.connection == .online,
              let session = machine.session else { return true }
        return session.tab(tab) != nil
    }

    /// Shows `tab`, and makes it herdr's active tab if it is not already. herdr's `tab.focus` also makes the workspace its active
    /// one, and a TUI on that server goes there: the owner's choice, on 2026-11-05. Nothing is sent for a workspace not known yet,
    /// as a new one just made, whose only tab is already its active one.
    func show(tab: TabID, in workspace: WorkspaceID, on machine: MachineID) {
        let reference = WorkspaceReference(machine: machine, workspace: workspace)
        let snapshot = fleet.machine(machine)
        let known = snapshot?.session?.workspace(workspace)
        let shown = known.flatMap { known in snapshot.flatMap { currentTab(in: known, machine: $0)?.id } }
        selectedTabs[reference] = tab
        // Not against herdr's active tab as last heard: a choice sent since may have moved it, and going back must be sent too.
        guard let snapshot, known != nil, shown != tab, snapshot.acceptsCommands else { return }
        let (fleet, previous) = (dependencies.fleet, tabFocus)
        tabFocusesOnTheirWay += 1
        tabFocus = Task { [weak self] in
            await previous?.value
            // Nothing to show a person: the tab is shown here all the same, and herdr's own stays as it was.
            _ = try? await fleet.perform(.focusTab(tab), on: machine)
            guard let self else { return }
            tabFocusesOnTheirWay -= 1
            // The snapshot that says so may have come while this was still counted.
            if tabFocusesOnTheirWay == 0 { receive(await fleet.currentSnapshot()) }
        }
    }

    /// A choice herdr now has as its active tab is herdr's from here on. Not while a `focusTab` is on its way: choosing one tab
    /// and then another, an answer to the first said herdr had it, the choice of the second was taken as done, and the next
    /// snapshot, from before the second, showed the first again. The workspace scenario then closed a pane of the wrong tab.
    func forgetConfirmedTabs() {
        guard tabFocusesOnTheirWay == 0 else { return }
        selectedTabs = selectedTabs.filter { reference, tab in
            guard let machine = fleet.machine(reference.machine), !machine.isStale, machine.connection == .online,
                  let workspace = machine.session?.workspace(reference.workspace) else { return true }
            return workspace.activeTabID != tab
        }
    }

    /// A tab shown in a workspace that went, closed here, by a TUI or by its last shell ending, gives way to its neighbour: the one
    /// after it, else the one before, as Safari's tabs do. herdr picks the one before, or keeps its own active tab if another went,
    /// so the neighbour is shown and herdr told. Only on fresh data from a machine that is up: a stale snapshot proves nothing gone.
    func keepNeighbourTabs(previous: FleetSnapshot) {
        var references = Set(selectedTabs.keys)
        if case .workspace(let machine, let workspace) = selection.route {
            references.insert(WorkspaceReference(machine: machine, workspace: workspace))
        }
        for reference in references {
            guard let before = previous.machine(reference.machine), let oldSession = before.session,
                  let workspace = oldSession.workspace(reference.workspace),
                  let shown = currentTab(in: workspace, machine: before),
                  let now = fleet.machine(reference.machine), !now.isStale, now.connection == .online,
                  let session = now.session, session.workspace(reference.workspace) != nil, session.tab(shown.id) == nil
            else { continue }
            let remaining = Set(session.tabs(in: reference.workspace).map(\.id))
            guard let neighbour = Self.neighbour(
                of: shown.id, in: oldSession.tabs(in: reference.workspace).map(\.id), remaining: remaining
            ) else { continue }
            selectedTabs[reference] = nil
            show(tab: neighbour, in: reference.workspace, on: reference.machine)
        }
    }

    /// The first of `remaining` after `gone` in `order`, else the nearest before it.
    static func neighbour<ID: Hashable>(of gone: ID, in order: [ID], remaining: Set<ID>) -> ID? {
        guard let index = order.firstIndex(of: gone) else { return nil }
        return order[(index + 1)...].first(where: remaining.contains)
            ?? order[..<index].reversed().first(where: remaining.contains)
    }
}

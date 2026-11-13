import Domain
import Fleet
import Foundation
import MachineRuntime

/// What the menus and shortcuts do. Each acts on where the window is now.
extension WorkspaceModel {
    /// The machine in view, or the only sensible one.
    var focusMachine: MachineSnapshot? {
        if let machine = position?.machine { return machine }
        return fleet.machines.first { $0.acceptsCommands }
    }

    public var canCreateWorkspace: Bool { focusMachine?.acceptsCommands == true }

    public var canActOnWorkspace: Bool { position?.machine.acceptsCommands == true && position?.workspace != nil }

    public var canActOnPane: Bool { position?.machine.acceptsCommands == true && position?.pane != nil }

    public var canNavigate: Bool { position?.workspace != nil }

    public var canRetry: Bool {
        guard let machine = position?.machine else { return false }
        return machine.connection != .online && !machine.connection.isWorking
    }

    public func newWorkspace() {
        if let machine = focusMachine, machine.acceptsCommands { beginCreateWorkspace(on: machine.machine) }
    }

    public func newTab() {
        guard let position, let workspace = position.workspace, position.machine.acceptsCommands else { return }
        beginCreateTab(in: workspace.id, on: position.machine.machine)
    }

    public func splitCurrentPane(_ direction: SplitDirection) {
        guard let position, let pane = position.pane, position.machine.acceptsCommands else { return }
        Task { await split(pane.id, direction, on: position.machine.machine) }
    }

    public func closeCurrentPane() {
        guard let position, let pane = position.pane, position.machine.acceptsCommands else { return }
        requestClose(.pane(pane, on: position.machine))
    }

    public func closeCurrentTab() {
        guard let position, let tab = position.tab, position.machine.acceptsCommands else { return }
        requestClose(.tab(tab, on: position.machine))
    }

    public func closeCurrentWorkspace() {
        guard let position, let workspace = position.workspace, position.machine.acceptsCommands else { return }
        requestClose(.workspace(workspace, on: position.machine))
    }

    public func renameCurrentTab() {
        guard let position, let tab = position.tab, position.machine.acceptsCommands else { return }
        beginRename(tab, on: position.machine.machine)
    }

    public func renameCurrentWorkspace() {
        guard let position, let workspace = position.workspace, position.machine.acceptsCommands else { return }
        beginRename(workspace, on: position.machine.machine)
    }

    public func renameCurrentPane() {
        guard let position, let pane = position.pane, position.machine.acceptsCommands else { return }
        beginRename(pane, on: position.machine.machine)
    }

    /// Moves the current pane one place along in its tab, by exchanging it with its neighbor.
    public func moveCurrentPane(by offset: Int) {
        guard let position, let pane = position.pane, position.machine.acceptsCommands else { return }
        Task { await movePane(pane, by: offset, on: position.machine.machine) }
    }

    public func beginRename(_ pane: Pane, on machine: MachineID) {
        nameEntry = NameEntryModel(purpose: .renamePane(machine, pane.id), initial: pane.label ?? "", model: self)
    }

    /// In the layout's reading order, and nothing at either end. A swap keeps each pane's terminal and what it runs.
    public func movePane(_ pane: Pane, by offset: Int, on machine: MachineID) async {
        guard let session = fleet.machine(machine)?.session else { return }
        let framed = session.layout(of: pane.tabID)?.panes.map(\.pane) ?? []
        let ids = framed.isEmpty ? session.panes(in: pane.tabID).map(\.id) : framed
        guard let index = ids.firstIndex(of: pane.id), ids.indices.contains(index + offset) else { return }
        await run(.swapPanes(pane.id, with: ids[index + offset]), on: machine)
    }

    /// The panel shows the selected machine's files, so it needs a machine.
    public var canShowFiles: Bool { position != nil }

    public func toggleFiles() {
        guard canShowFiles else { return }
        selection.isFilesOpen.toggle()
    }

    public func retryCurrentMachine() {
        if let machine = position?.machine { retry(machine.machine) }
    }

    /// In reading order of the layout where there is one, wrapping around.
    public func selectPane(offset: Int) {
        guard let position, let tab = position.tab, let session = position.machine.session else { return }
        let framed = session.layout(of: tab.id)?.panes.map(\.pane) ?? []
        let ids = framed.isEmpty ? session.panes(in: tab.id).map(\.id) : framed
        guard let next = Self.neighbor(of: position.pane?.id, in: ids, offset: offset),
              let pane = session.pane(next) else { return }
        select(pane: pane, on: position.machine.machine)
    }

    public func selectTab(offset: Int) {
        guard let position, let workspace = position.workspace, let session = position.machine.session else { return }
        let tabs = session.tabs(in: workspace.id)
        guard let next = Self.neighbor(of: position.tab?.id, in: tabs.map(\.id), offset: offset),
              let tab = session.tab(next) else { return }
        select(tab: tab, on: position.machine.machine)
    }

    public func selectWorkspace(offset: Int) {
        guard let position, let session = position.machine.session else { return }
        let ids = session.workspaces.map(\.id)
        guard let next = Self.neighbor(of: position.workspace?.id, in: ids, offset: offset) else { return }
        open(workspace: next, on: position.machine.machine)
    }

    /// ⌘1 to ⌘9.
    public func selectWorkspace(number: Int) {
        guard let machine = focusMachine, let session = machine.session,
              session.workspaces.indices.contains(number - 1) else { return }
        open(workspace: session.workspaces[number - 1].id, on: machine.machine)
    }

    public func openSwitcher() {
        switcher = SwitcherModel(model: self)
    }

    static func neighbor<Item: Equatable>(of item: Item?, in list: [Item], offset: Int) -> Item? {
        guard !list.isEmpty else { return nil }
        guard let item, let index = list.firstIndex(of: item) else { return list.first }
        return list[(index + offset + list.count * abs(offset)) % list.count]
    }
}

/// Jumps anywhere in the fleet by typing part of a name.
@MainActor
@Observable
public final class SwitcherModel: Identifiable {
    public struct Entry: Hashable, Identifiable, Sendable {
        public enum Destination: Hashable, Sendable {
            case machine, workspace(WorkspaceID), pane(PaneID)

            /// The order the groups are shown in: where people go most, first.
            var rank: Int {
                switch self {
                case .workspace: 0
                case .pane: 1
                case .machine: 2
                }
            }
        }

        public var id: String { "\(machine.rawValue)\(destination)" }

        func startsWith(_ prefix: String) -> Bool {
            !prefix.isEmpty && title.lowercased().hasPrefix(prefix.lowercased())
        }
        public let machine: MachineID
        public let destination: Destination
        public let title: String
        public let subtitle: String
        public let status: AgentStatus?
    }

    public nonisolated let id = UUID()
    public var query = "" { didSet { highlighted = 0 } }
    public var highlighted = 0
    @ObservationIgnored private weak var model: WorkspaceModel?

    init(model: WorkspaceModel) {
        self.model = model
    }

    public var entries: [Entry] {
        let everything = Self.allEntries(in: model?.fleet ?? FleetSnapshot())
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let matching = words.isEmpty ? everything : everything.filter { entry in
            words.allSatisfy { word in
                entry.title.localizedCaseInsensitiveContains(word)
                    || entry.subtitle.localizedCaseInsensitiveContains(word)
            }
        }
        // Grouped by kind, as they are shown, and in each group a title that starts with what was typed first.
        let first = words.first ?? ""
        return matching.enumerated().sorted { lhs, rhs in
            let left = (lhs.element.destination.rank, lhs.element.startsWith(first) ? 0 : 1, lhs.offset)
            let right = (rhs.element.destination.rank, rhs.element.startsWith(first) ? 0 : 1, rhs.offset)
            return left < right
        }.map(\.element)
    }

    static func allEntries(in fleet: FleetSnapshot) -> [Entry] {
        fleet.machines.flatMap { machine -> [Entry] in
            var list = [
                Entry(machine: machine.machine, destination: .machine, title: machine.name, subtitle: "", status: nil)
            ]
            guard let session = machine.session else { return list }
            list += session.workspaces.map {
                Entry(
                    machine: machine.machine, destination: .workspace($0.id), title: $0.label, subtitle: machine.name,
                    status: $0.agentStatus
                )
            }
            list += session.panes.map { pane in
                Entry(
                    machine: machine.machine, destination: .pane(pane.id), title: pane.displayTitle,
                    subtitle: [pane.agentName, session.workspace(pane.workspaceID)?.label, machine.name]
                        .compactMap { $0 }.joined(separator: " · "),
                    status: pane.agentName == nil ? nil : pane.agentStatus
                )
            }
            return list
        }
    }

    public func moveHighlight(by step: Int) {
        let count = entries.count
        guard count > 0 else { return }
        highlighted = (highlighted + step + count) % count
    }

    public func confirmHighlighted() {
        let list = entries
        guard list.indices.contains(highlighted) else { return }
        choose(list[highlighted])
    }

    public func choose(_ entry: Entry) {
        guard let model else { return }
        switch entry.destination {
        case .machine: model.open(machine: entry.machine)
        case .workspace(let id): model.open(workspace: id, on: entry.machine)
        case .pane(let id): model.open(pane: id, on: entry.machine)
        }
        model.switcher = nil
    }

    public func cancel() {
        model?.switcher = nil
    }
}

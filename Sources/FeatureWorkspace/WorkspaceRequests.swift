import Domain
import Foundation
import MachineRuntime
import Observation
import TerminalBackend

/// Something waiting for a confirmation before it closes. All of these end running programs.
public struct PendingClose: Hashable, Identifiable, Sendable {
    public let machine: MachineID
    public let operation: WorkspaceOperation
    public let title: String
    /// How many agents go with it.
    public let agentCount: Int
    public var id: String { "\(machine.rawValue)\(operation)" }

    public static func workspace(_ workspace: Workspace, on machine: MachineSnapshot) -> PendingClose {
        let agents = machine.session?.agents.filter { $0.workspaceID == workspace.id }.count ?? 0
        return PendingClose(
            machine: machine.machine, operation: .closeWorkspace(workspace.id),
            title: L10n.text("close.workspace.title \(workspace.label)"), agentCount: agents
        )
    }

    public static func tab(_ tab: WorkspaceTab, on machine: MachineSnapshot) -> PendingClose {
        let agents = machine.session?.agents.filter { $0.tabID == tab.id }.count ?? 0
        return PendingClose(
            machine: machine.machine, operation: .closeTab(tab.id), title: L10n.text("close.tab.title \(tab.label)"),
            agentCount: agents
        )
    }

    public static func pane(_ pane: Pane, on machine: MachineSnapshot) -> PendingClose {
        let agents = machine.session?.agent(onPane: pane.id) == nil ? 0 : 1
        let name = pane.displayTitle
        return PendingClose(
            machine: machine.machine, operation: .closePane(pane.id), title: L10n.text("close.pane.title \(name)"),
            agentCount: agents
        )
    }
}

extension Pane {
    /// A pane's own label, or what its program calls itself, or where it is.
    public var displayTitle: String {
        if let label, !label.isEmpty { return label }
        if let title, !title.isEmpty { return title }
        if let directory = foregroundCWD ?? cwd, !directory.isEmpty { return directory.lastPathOfDirectory }
        return id.rawValue
    }
}

/// Asks for a name, to create or to rename.
@MainActor
@Observable
public final class NameEntryModel: Identifiable {
    public enum Purpose: Hashable, Sendable {
        case createWorkspace(MachineID)
        case createTab(MachineID, WorkspaceID)
        case renameWorkspace(MachineID, WorkspaceID)
        case renameTab(MachineID, TabID)
        case renamePane(MachineID, PaneID)
    }

    public nonisolated let id = UUID()
    public let purpose: Purpose
    public var text: String
    public private(set) var isWorking = false
    @ObservationIgnored private weak var model: WorkspaceModel?

    init(purpose: Purpose, initial: String = "", model: WorkspaceModel) {
        self.purpose = purpose
        self.text = initial
        self.model = model
    }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    public var title: String {
        switch purpose {
        case .createWorkspace: L10n.text("name.createWorkspace")
        case .createTab: L10n.text("name.createTab")
        case .renameWorkspace: L10n.text("name.renameWorkspace")
        case .renameTab: L10n.text("name.renameTab")
        case .renamePane: L10n.text("name.renamePane")
        }
    }

    public var isCreating: Bool {
        switch purpose {
        case .createWorkspace, .createTab: true
        case .renameWorkspace, .renameTab, .renamePane: false
        }
    }

    /// A pane may go back to having no name of its own, which is a rename to nothing.
    private var nameIsOptional: Bool {
        if case .renamePane = purpose { return true }
        return isCreating
    }

    /// A new item may go without a name, and the server then numbers it. Other renames need one.
    public var canConfirm: Bool { !isWorking && (nameIsOptional || !trimmed.isEmpty) }

    public func confirm() async {
        guard canConfirm, let model else { return }
        isWorking = true
        defer { isWorking = false }
        let label = trimmed.isEmpty ? nil : trimmed
        switch purpose {
        case .createWorkspace(let machine):
            if let outcome = await model.run(.createWorkspace(label: label), on: machine) {
                model.didCreate(outcome, on: machine)
            }
        case .createTab(let machine, let workspace):
            if let outcome = await model.run(.createTab(workspace, label: label), on: machine) {
                model.didCreate(outcome, on: machine)
            }
        case .renameWorkspace(let machine, let id):
            await model.run(.renameWorkspace(id, label: trimmed), on: machine)
        case .renameTab(let machine, let id):
            await model.run(.renameTab(id, label: trimmed), on: machine)
        case .renamePane(let machine, let id):
            await model.run(.renamePane(id, label: label), on: machine)
        }
        model.nameEntry = nil
    }

    public func cancel() {
        model?.nameEntry = nil
    }
}

private extension String {
    /// `home` from `/Users/me/home`. The whole path is noise in a pane's small header.
    var lastPathOfDirectory: String {
        let parts = split(separator: "/")
        return parts.last.map(String.init) ?? self
    }
}

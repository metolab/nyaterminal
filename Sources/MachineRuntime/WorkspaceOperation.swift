import Domain
import Foundation
import HerdrClient

/// A change someone can ask of a machine's herdr. Nothing here starts an agent: that stays out of scope.
///
/// What makes a pane carries `environment`, added to its shell's: see `launching(with:)`.
public enum WorkspaceOperation: Hashable, Sendable {
    case createWorkspace(label: String?, environment: [String: String] = [:])
    case renameWorkspace(WorkspaceID, label: String)
    case moveWorkspace(WorkspaceID, toIndex: Int)
    case closeWorkspace(WorkspaceID)
    case createTab(WorkspaceID, label: String?, environment: [String: String] = [:])
    case renameTab(TabID, label: String)
    case moveTab(TabID, toIndex: Int)
    case closeTab(TabID)
    /// Tells herdr the tab was seen, see `HerdrRequest.focusTab`.
    case markTabSeen(TabID)
    /// Makes it herdr's active tab, and its workspace herdr's active one, as a person choosing it here did: so that every device
    /// opens the workspace on it. A TUI on that server follows.
    case focusTab(TabID)
    case splitPane(PaneID, SplitDirection, environment: [String: String] = [:])
    case closePane(PaneID)
    case renamePane(PaneID, label: String?)
    case swapPanes(PaneID, with: PaneID)
}

/// What an operation created, for selecting it.
public struct WorkspaceOperationOutcome: Hashable, Sendable {
    public var workspace: WorkspaceID?
    public var tab: TabID?
    public var pane: PaneID?

    public init(workspace: WorkspaceID? = nil, tab: TabID? = nil, pane: PaneID? = nil) {
        self.workspace = workspace
        self.tab = tab
        self.pane = pane
    }
}

extension WorkspaceOperation {
    /// The same operation, with `environment()` under what a pane it makes already has for its shell: the operation's own wins.
    /// Asked only of one that makes a pane; anything else is unchanged.
    public func launching(with environment: () -> [String: String]) -> WorkspaceOperation {
        func under(_ own: [String: String]) -> [String: String] { environment().merging(own) { _, own in own } }
        switch self {
        case .createWorkspace(let label, let own): return .createWorkspace(label: label, environment: under(own))
        case .createTab(let workspace, let label, let own):
            return .createTab(workspace, label: label, environment: under(own))
        case .splitPane(let pane, let direction, let own): return .splitPane(pane, direction, environment: under(own))
        default: return self
        }
    }

    func run(on client: HerdrClient) async throws -> WorkspaceOperationOutcome {
        switch self {
        case .createWorkspace(let label, let environment):
            let created = try await client.createWorkspace(label: label, environment: environment)
            return WorkspaceOperationOutcome(
                workspace: created.workspace.id, tab: created.tab.id, pane: created.rootPane.id
            )
        case .createTab(let workspace, let label, let environment):
            let created = try await client.createTab(in: workspace, label: label, environment: environment)
            return WorkspaceOperationOutcome(workspace: workspace, tab: created.tab.id, pane: created.rootPane.id)
        case .splitPane(let pane, let direction, let environment):
            let created = try await client.splitPane(pane, direction: direction, environment: environment)
            return WorkspaceOperationOutcome(workspace: created.workspaceID, tab: created.tabID, pane: created.id)
        case .markTabSeen(let id), .focusTab(let id):
            try await client.focusTab(id)
            return WorkspaceOperationOutcome()
        default:
            try await runWithoutOutcome(on: client)
            return WorkspaceOperationOutcome()
        }
    }

    private func runWithoutOutcome(on client: HerdrClient) async throws {
        switch self {
        case .renameWorkspace(let id, let label): try await client.renameWorkspace(id, label: label)
        case .moveWorkspace(let id, let index): try await client.moveWorkspace(id, toIndex: index)
        case .closeWorkspace(let id): try await client.closeWorkspace(id)
        case .renameTab(let id, let label): try await client.renameTab(id, label: label)
        case .moveTab(let id, let index): try await client.moveTab(id, toIndex: index)
        case .closeTab(let id): try await client.closeTab(id)
        case .closePane(let id): try await client.closePane(id)
        case .renamePane(let id, let label): try await client.renamePane(id, label: label)
        case .swapPanes(let source, let target): try await client.swapPanes(source, with: target)
        case .createWorkspace, .createTab, .splitPane, .markTabSeen, .focusTab: return
        }
    }
}

import Domain
import Foundation

/// A change someone can ask of a machine's backend. Nothing here starts an agent: that stays out of scope.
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
    /// Tells the backend the tab was seen here.
    case markTabSeen(TabID)
    /// Makes it the server's active tab, and its workspace the active one, as a person choosing it here did: so that every device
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
}

import Domain
import Foundation
import TerminalBackend

extension WorkspaceOperation {
    /// Runs it with herdr's API.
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

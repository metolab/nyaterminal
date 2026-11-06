import Domain
import Foundation
import TerminalBackend

/// Finishes herdr took as seen because they were in its active tab, kept `done` here until they are seen here.
///
/// herdr marks an agent that goes idle in its active tab, the active workspace's active tab, as seen when no herdr TUI says it is
/// unfocused. This client is not a TUI, so with none attached that tab's finishes went straight to `idle`, and choosing a workspace
/// here does not move it: the tab last chosen swallowed every finish in it. See "Finishes in herdr's active tab" in
/// `docs/ARCHITECTURE.md`.
struct UnseenFinishes: Sendable {
    private(set) var panes: Set<PaneID> = []

    /// Follows herdr's raw session from `previous` to `next`: a pane that went from working or blocked to idle in herdr's active tab,
    /// before or after, is kept; one that is anything but idle now, or gone, is let go, since herdr has it again.
    mutating func follow(from previous: SessionSnapshot?, to next: SessionSnapshot) {
        let status = Dictionary(next.panes.map { ($0.id, $0.agentStatus) }, uniquingKeysWith: { first, _ in first })
        panes = panes.filter { status[$0] == .idle }
        guard let previous else { return }
        let active = Set([previous.focusedTab, next.focusedTab].compactMap { $0 })
        let before = Dictionary(previous.panes.map { ($0.id, $0.agentStatus) }, uniquingKeysWith: { first, _ in first })
        for pane in next.panes where pane.agentStatus == .idle && active.contains(pane.tabID) {
            if before[pane.id] == .working || before[pane.id] == .blocked { panes.insert(pane.id) }
        }
    }

    /// Lets go of the tab's panes, which were seen here.
    mutating func forget(tab: TabID, in session: SessionSnapshot) {
        let inTab = Set(session.panes(in: tab).map(\.id))
        panes.subtract(inTab)
    }

    /// `session` with these panes `done`, and their tabs and workspaces too unless herdr has them blocked, which outranks a finish
    /// in herdr's order (blocked, done, working, idle).
    func shown(on session: SessionSnapshot) -> SessionSnapshot {
        guard !panes.isEmpty else { return session }
        var shown = session
        var tabs = Set<TabID>()
        var workspaces = Set<WorkspaceID>()
        for index in shown.panes.indices where panes.contains(shown.panes[index].id) {
            shown.panes[index].agentStatus = .done
            tabs.insert(shown.panes[index].tabID)
            workspaces.insert(shown.panes[index].workspaceID)
        }
        for index in shown.agents.indices where panes.contains(shown.agents[index].paneID) {
            shown.agents[index].status = .done
        }
        for index in shown.tabs.indices where tabs.contains(shown.tabs[index].id) {
            shown.tabs[index].agentStatus = Self.lifted(shown.tabs[index].agentStatus)
        }
        for index in shown.workspaces.indices where workspaces.contains(shown.workspaces[index].id) {
            shown.workspaces[index].agentStatus = Self.lifted(shown.workspaces[index].agentStatus)
        }
        return shown
    }

    private static func lifted(_ status: AgentStatus) -> AgentStatus {
        status == .blocked ? .blocked : .done
    }
}

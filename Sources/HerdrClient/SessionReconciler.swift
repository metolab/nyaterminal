import Domain
import Foundation
import TerminalBackend

/// What applying an event did.
public struct SessionEffect: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// The session value changed.
    public static let changed = SessionEffect(rawValue: 1)
    /// The event says more changed than it describes, or it does not fit what is known. Re-read.
    public static let needsResync = SessionEffect(rawValue: 2)
    /// The set of panes changed, so their status subscription needs replacing.
    public static let paneSetChanged = SessionEffect(rawValue: 4)
}

/// Applies events to a session right away, so that the UI follows at once, and says when to re-read.
///
/// Events are hints: the snapshot that follows is the truth. Only `pane.updated`, which is chatty and
/// complete in itself, goes without a re-read when it changes nothing else.
public enum SessionReconciler {
    public static func apply(_ event: HerdrEvent, to session: inout SessionSnapshot) -> SessionEffect {
        switch event {
        case .workspaceCreated, .workspaceUpdated, .workspaceRenamed, .workspacesReordered, .workspaceClosed,
             .workspaceFocused, .worktreeChanged:
            return applyWorkspace(event, to: &session)
        case .tabCreated, .tabClosed, .tabRenamed, .tabsReordered, .tabFocused, .layoutUpdated:
            return applyTab(event, to: &session)
        case .paneCreated, .paneClosed, .paneUpdated, .paneFocused, .paneMoved, .paneExited,
             .paneAgentDetected, .paneAgentStatusChanged, .paneScrollChanged:
            return applyPane(event, to: &session)
        case .unknown:
            return []
        case .undecodable:
            return [.needsResync]
        }
    }

    /// A snapshot takes a moment to arrive, so a `pane.updated` that came meanwhile may be newer than what
    /// it says. A pane's revision tells.
    public static func merge(_ snapshot: SessionSnapshot, over previous: SessionSnapshot?) -> SessionSnapshot {
        guard let previous else { return snapshot }
        var merged = snapshot
        let known = Dictionary(previous.panes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for index in merged.panes.indices {
            if let local = known[merged.panes[index].id], local.revision > merged.panes[index].revision {
                merged.panes[index] = local
            }
        }
        return merged
    }

    // MARK: Workspaces

    private static func applyWorkspace(_ event: HerdrEvent, to session: inout SessionSnapshot) -> SessionEffect {
        switch event {
        case .workspaceCreated(let workspace), .workspaceUpdated(let workspace):
            upsert(workspace, in: &session.workspaces)
        case .workspaceRenamed(let id, let label):
            guard let index = session.workspaces.firstIndex(where: { $0.id == id }) else { return [.needsResync] }
            session.workspaces[index].label = label
        case .workspacesReordered(let workspaces):
            session.workspaces = workspaces
        case .workspaceClosed(let id):
            remove(workspace: id, from: &session)
            return [.changed, .needsResync, .paneSetChanged]
        case .workspaceFocused(let id):
            session.focusedWorkspace = id
            for index in session.workspaces.indices {
                session.workspaces[index].isFocused = session.workspaces[index].id == id
            }
        default:
            return [.needsResync, .paneSetChanged]
        }
        return [.changed, .needsResync]
    }

    private static func remove(workspace id: WorkspaceID, from session: inout SessionSnapshot) {
        session.workspaces.removeAll { $0.id == id }
        session.tabs.removeAll { $0.workspaceID == id }
        session.panes.removeAll { $0.workspaceID == id }
        session.layouts.removeAll { $0.workspaceID == id }
        session.agents.removeAll { $0.workspaceID == id }
    }

    // MARK: Tabs

    private static func applyTab(_ event: HerdrEvent, to session: inout SessionSnapshot) -> SessionEffect {
        switch event {
        case .tabCreated(let tab):
            upsert(tab, in: &session.tabs)
        case .tabClosed(let id):
            session.tabs.removeAll { $0.id == id }
            session.panes.removeAll { $0.tabID == id }
            session.layouts.removeAll { $0.tabID == id }
            session.agents.removeAll { $0.tabID == id }
            return [.changed, .needsResync, .paneSetChanged]
        case .tabRenamed(let id, let label):
            guard let index = session.tabs.firstIndex(where: { $0.id == id }) else { return [.needsResync] }
            session.tabs[index].label = label
        case .tabsReordered(let workspace, let tabs):
            let others = session.tabs.filter { $0.workspaceID != workspace }
            session.tabs = others + tabs
        case .tabFocused(let id):
            session.focusedTab = id
            for index in session.tabs.indices { session.tabs[index].isFocused = session.tabs[index].id == id }
        case .layoutUpdated(let layout):
            guard let index = session.layouts.firstIndex(where: { $0.tabID == layout.tabID }) else {
                session.layouts.append(layout)
                return [.changed, .needsResync]
            }
            session.layouts[index] = layout
        default:
            return []
        }
        return [.changed, .needsResync]
    }

    // MARK: Panes

    private static func applyPane(_ event: HerdrEvent, to session: inout SessionSnapshot) -> SessionEffect {
        switch event {
        case .paneCreated(let pane):
            upsert(pane, in: &session.panes)
            return [.changed, .needsResync, .paneSetChanged]
        case .paneClosed(let id), .paneExited(let id):
            session.panes.removeAll { $0.id == id }
            session.agents.removeAll { $0.paneID == id }
            return [.changed, .needsResync, .paneSetChanged]
        case .paneUpdated(let pane):
            return applyUpdate(pane, to: &session)
        case .paneMoved(let previous, let pane):
            session.panes.removeAll { $0.id == previous }
            session.agents.removeAll { $0.paneID == previous }
            upsert(pane, in: &session.panes)
            return [.changed, .needsResync, .paneSetChanged]
        default:
            return applyPaneDetail(event, to: &session)
        }
    }

    private static func applyPaneDetail(_ event: HerdrEvent, to session: inout SessionSnapshot) -> SessionEffect {
        switch event {
        case .paneFocused(let id):
            session.focusedPane = id
            for index in session.panes.indices { session.panes[index].isFocused = session.panes[index].id == id }
            return [.changed, .needsResync]
        case .paneAgentDetected:
            return [.needsResync]
        case .paneAgentStatusChanged(let id, let status, let agent, let displayAgent, let title):
            return applyStatus(id, status: status, agent: (agent, displayAgent), title: title, to: &session)
        case .paneScrollChanged(let id, let scroll):
            guard let index = session.panes.firstIndex(where: { $0.id == id }) else { return [.needsResync] }
            session.panes[index].scroll = scroll
            return [.changed]
        default:
            return []
        }
    }

    private static func applyUpdate(_ pane: Pane, to session: inout SessionSnapshot) -> SessionEffect {
        guard let index = session.panes.firstIndex(where: { $0.id == pane.id }) else {
            session.panes.append(pane)
            return [.changed, .needsResync, .paneSetChanged]
        }
        let previous = session.panes[index]
        session.panes[index] = pane
        // A status or agent change moves the workspace and tab summaries, which only the server computes.
        let differs = previous.agentStatus != pane.agentStatus || previous.agent != pane.agent
            || previous.agentDisplayName != pane.agentDisplayName
        return differs ? [.changed, .needsResync] : [.changed]
    }

    private static func applyStatus(
        _ id: PaneID, status: AgentStatus, agent: (id: String?, displayName: String?), title: String?,
        to session: inout SessionSnapshot
    ) -> SessionEffect {
        guard let index = session.panes.firstIndex(where: { $0.id == id }) else { return [.needsResync] }
        session.panes[index].agentStatus = status
        if let agentID = agent.id { session.panes[index].agent = agentID }
        if let displayName = agent.displayName { session.panes[index].agentDisplayName = displayName }
        if let title { session.panes[index].title = title }
        if let agentIndex = session.agents.firstIndex(where: { $0.paneID == id }) {
            session.agents[agentIndex].status = status
            if let title { session.agents[agentIndex].title = title }
        }
        return [.changed, .needsResync]
    }

    private static func upsert<Item: Identifiable>(_ item: Item, in list: inout [Item]) {
        if let index = list.firstIndex(where: { $0.id == item.id }) {
            list[index] = item
        } else {
            list.append(item)
        }
    }
}

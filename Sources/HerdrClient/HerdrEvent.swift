import Domain
import Foundation

/// A record from `events.subscribe`. Events invalidate what the client knows. They are not a log to replay.
public enum HerdrEvent: Hashable, Sendable {
    case workspaceCreated(Workspace)
    case workspaceUpdated(Workspace)
    case workspaceRenamed(WorkspaceID, label: String)
    /// The new order, all of it.
    case workspacesReordered([Workspace])
    case workspaceClosed(WorkspaceID)
    case workspaceFocused(WorkspaceID)
    /// A worktree opened or went away. Their records hold more than this client uses, so it re-reads.
    case worktreeChanged
    case tabCreated(WorkspaceTab)
    case tabClosed(TabID)
    case tabRenamed(TabID, label: String)
    /// The workspace's new tab order.
    case tabsReordered(WorkspaceID, [WorkspaceTab])
    case tabFocused(TabID)
    case paneCreated(Pane)
    case paneClosed(PaneID)
    case paneUpdated(Pane)
    case paneFocused(PaneID)
    case paneMoved(from: PaneID, to: Pane)
    case paneExited(PaneID)
    case paneAgentDetected(PaneID, agent: String?)
    /// `agent` is herdr's id and `displayAgent` an integration's name for it, as on `Pane`.
    case paneAgentStatusChanged(PaneID, status: AgentStatus, agent: String?, displayAgent: String?, title: String?)
    case paneScrollChanged(PaneID, PaneScroll)
    case layoutUpdated(TabLayout)
    /// An event this build does not know. Newer servers may send these, and they do no harm.
    case unknown(String)
    /// A line that should be an event and could not be read. What it said is lost, so it counts as a gap.
    case undecodable(String)
}

extension HerdrEvent {
    /// Decodes one line. Never throws: a bad line becomes `.undecodable`.
    public static func decode(line: Data) -> HerdrEvent {
        let decoder = JSONDecoder.herdr
        guard let head = try? decoder.decode(WireEventHead.self, from: line), let name = head.event else {
            return .undecodable(String(bytes: line.prefix(200), encoding: .utf8) ?? "")
        }
        // Global events arrive as `workspace_created`, pane-scoped ones as `pane.agent_status_changed`.
        let key = name.replacingOccurrences(of: ".", with: "_")
        guard let parse = eventParsers[key] else { return .unknown(name) }
        do {
            return try parse(decoder, line)
        } catch {
            return .undecodable(name)
        }
    }
}

extension JSONDecoder {
    static var herdr: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}

private struct WireEventHead: Decodable {
    let event: String?
}

private struct Payload: Decodable {
    let data: WireEventData
}

/// The fields events carry. Each event uses a few.
private struct WireEventData: Decodable {
    let workspaceId: String?
    let tabId: String?
    let paneId: String?
    let previousPaneId: String?
    let label: String?
    let agent: String?
    let displayAgent: String?
    let title: String?
    let agentStatus: String?
    let workspace: WireWorkspace?
    let tab: WireTab?
    let pane: WirePane?
    let layout: WireLayout?
    let scroll: WireScroll?
    let workspaces: [Lossy<WireWorkspace>]?
    let tabs: [Lossy<WireTab>]?

    func required<Value>(_ value: Value?, _ name: String) throws -> Value {
        guard let value else { throw HerdrError.malformed("event lacks \(name)") }
        return value
    }

    func reorderedWorkspaces() throws -> [Workspace] {
        lossy(try required(workspaces, "workspaces")).map(\.domain)
    }

    var workspaceID: WorkspaceID {
        get throws { WorkspaceID(try required(workspaceId, "workspace_id")) }
    }

    var tabID: TabID {
        get throws { TabID(try required(tabId, "tab_id")) }
    }

    var paneID: PaneID {
        get throws { PaneID(try required(paneId, "pane_id")) }
    }
}

private typealias EventParser = @Sendable (JSONDecoder, Data) throws -> HerdrEvent

private func parser(_ make: @escaping @Sendable (WireEventData) throws -> HerdrEvent) -> EventParser {
    { decoder, line in try make(try decoder.decode(Payload.self, from: line).data) }
}

/// A table rather than a switch, so that a new event is one line.
private let eventParsers: [String: EventParser] = workspaceParsers.merging(tabParsers) { first, _ in first }
    .merging(paneParsers) { first, _ in first }

private let workspaceParsers: [String: EventParser] = [
    "workspace_created": parser { .workspaceCreated(try $0.required($0.workspace, "workspace").domain) },
    "workspace_updated": parser { .workspaceUpdated(try $0.required($0.workspace, "workspace").domain) },
    "workspace_metadata_updated": parser { .workspaceUpdated(try $0.required($0.workspace, "workspace").domain) },
    "workspace_renamed": parser { .workspaceRenamed(try $0.workspaceID, label: try $0.required($0.label, "label")) },
    "workspace_moved": parser { .workspacesReordered(try $0.reorderedWorkspaces()) },
    "workspace_reordered": parser { .workspacesReordered(try $0.reorderedWorkspaces()) },
    "workspace_closed": parser { .workspaceClosed(try $0.workspaceID) },
    "workspace_focused": parser { .workspaceFocused(try $0.workspaceID) },
    "worktree_created": parser { _ in .worktreeChanged },
    "worktree_opened": parser { _ in .worktreeChanged },
    "worktree_removed": parser { _ in .worktreeChanged }
]

private let tabParsers: [String: EventParser] = [
    "tab_created": parser { .tabCreated(try $0.required($0.tab, "tab").domain) },
    "tab_closed": parser { .tabClosed(try $0.tabID) },
    "tab_renamed": parser { .tabRenamed(try $0.tabID, label: try $0.required($0.label, "label")) },
    "tab_moved": parser { .tabsReordered(try $0.workspaceID, lossy(try $0.required($0.tabs, "tabs")).map(\.domain)) },
    "tab_focused": parser { .tabFocused(try $0.tabID) },
    "layout_updated": parser { .layoutUpdated(try $0.required($0.layout, "layout").domain) }
]

private let paneParsers: [String: EventParser] = [
    "pane_created": parser { .paneCreated(try $0.required($0.pane, "pane").domain) },
    "pane_closed": parser { .paneClosed(try $0.paneID) },
    "pane_updated": parser { .paneUpdated(try $0.required($0.pane, "pane").domain) },
    "pane_focused": parser { .paneFocused(try $0.paneID) },
    "pane_moved": parser {
        .paneMoved(
            from: PaneID(try $0.required($0.previousPaneId, "previous_pane_id")),
            to: try $0.required($0.pane, "pane").domain
        )
    },
    "pane_exited": parser { .paneExited(try $0.paneID) },
    "pane_agent_detected": parser { .paneAgentDetected(try $0.paneID, agent: $0.agent) },
    "pane_agent_status_changed": parser {
        .paneAgentStatusChanged(
            try $0.paneID, status: AgentStatus(wireValue: $0.agentStatus),
            agent: $0.agent, displayAgent: $0.displayAgent, title: $0.title
        )
    },
    "pane_scroll_changed": parser { .paneScrollChanged(try $0.paneID, try $0.required($0.scroll, "scroll").domain) }
]

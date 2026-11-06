import Foundation

// The parts of herdr's `ClientShellSnapshot` (`src/protocol/wire.rs`) this client reads, from the `shell.snapshot.v1`
// JSON the server sends after the welcome and again whenever workspaces, tabs, panes or agents change. Each snapshot
// replaces the last one with the same boot; `revision` orders them. Keys herdr has and this does not are ignored, and
// lists missing from the JSON read as empty.

/// herdr's `AgentStatus`, with anything newer read as `unknown`, as herdr's own client reads it.
enum EndpointAgentStatus: String, Decodable, Sendable, Equatable {
    case idle, working, blocked, done, unknown

    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        self = EndpointAgentStatus(rawValue: value) ?? .unknown
    }
}

/// A partial `ClientShellSnapshot`.
struct EndpointShellSnapshot: Decodable, Sendable, Equatable {
    /// herdr's `ClientShellWorkspace`, in part.
    struct Workspace: Decodable, Sendable, Equatable {
        var workspaceID: String
        /// The tab this client shows in the workspace.
        var activeTabID: String
        var number: Int
        var label: String
        var focused: Bool
        var agentStatus: EndpointAgentStatus

        enum CodingKeys: String, CodingKey {
            case number, label, focused
            case workspaceID = "workspace_id"
            case activeTabID = "active_tab_id"
            case agentStatus = "agent_status"
        }
    }

    /// herdr's `ClientShellTab`, in part.
    struct Tab: Decodable, Sendable, Equatable {
        var tabID: String
        var workspaceID: String
        var number: Int
        var label: String
        var focused: Bool
        var agentStatus: EndpointAgentStatus

        enum CodingKeys: String, CodingKey {
            case number, label, focused
            case tabID = "tab_id"
            case workspaceID = "workspace_id"
            case agentStatus = "agent_status"
        }
    }

    /// herdr's `ClientShellPane`, in part.
    struct Pane: Decodable, Sendable, Equatable {
        var paneID: String
        var workspaceID: String
        var tabID: String
        var label: String?
        var cwd: String?
        var focused: Bool

        enum CodingKeys: String, CodingKey {
            case label, cwd, focused
            case paneID = "pane_id"
            case workspaceID = "workspace_id"
            case tabID = "tab_id"
        }
    }

    /// herdr's `ClientShellAgent`, in part.
    struct Agent: Decodable, Sendable, Equatable {
        var paneID: String
        var workspaceID: String
        var tabID: String
        var displayAgent: String?
        var agent: String?
        var agentStatus: EndpointAgentStatus
        /// Grows whenever the agent's status changes.
        var stateChangeSequence: UInt64
        var focused: Bool

        enum CodingKeys: String, CodingKey {
            case agent, focused
            case paneID = "pane_id"
            case workspaceID = "workspace_id"
            case tabID = "tab_id"
            case displayAgent = "display_agent"
            case agentStatus = "agent_status"
            case stateChangeSequence = "state_change_seq"
        }
    }

    /// Changes when the server restarts. Requests carry it, and are refused for another boot.
    var bootID: String
    var revision: UInt64
    /// What this client shows. herdr keeps the workspace and each workspace's tab per client, so another client
    /// switching does not move them; the focused pane is the tab's own, shared by every client showing it.
    var focusedWorkspaceID: String?
    var focusedTabID: String?
    var focusedPaneID: String?
    var workspaces: [Workspace]
    var tabs: [Tab]
    var panes: [Pane]
    var agents: [Agent]

    enum CodingKeys: String, CodingKey {
        case revision, workspaces, tabs, panes, agents
        case bootID = "boot_id"
        case focusedWorkspaceID = "focused_workspace_id"
        case focusedTabID = "focused_tab_id"
        case focusedPaneID = "focused_pane_id"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bootID = try container.decode(String.self, forKey: .bootID)
        revision = try container.decode(UInt64.self, forKey: .revision)
        focusedWorkspaceID = try container.decodeIfPresent(String.self, forKey: .focusedWorkspaceID)
        focusedTabID = try container.decodeIfPresent(String.self, forKey: .focusedTabID)
        focusedPaneID = try container.decodeIfPresent(String.self, forKey: .focusedPaneID)
        workspaces = try container.decodeIfPresent([Workspace].self, forKey: .workspaces) ?? []
        tabs = try container.decodeIfPresent([Tab].self, forKey: .tabs) ?? []
        panes = try container.decodeIfPresent([Pane].self, forKey: .panes) ?? []
        agents = try container.decodeIfPresent([Agent].self, forKey: .agents) ?? []
    }
}

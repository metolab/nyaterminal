import Foundation

public struct Workspace: Hashable, Sendable, Identifiable {
    public let id: WorkspaceID
    public var number: Int
    public var label: String
    public var isFocused: Bool
    public var paneCount: Int
    public var tabCount: Int
    public var activeTabID: TabID?
    public var agentStatus: AgentStatus

    public init(
        id: WorkspaceID, number: Int = 0, label: String = "", isFocused: Bool = false, paneCount: Int = 0,
        tabCount: Int = 0, activeTabID: TabID? = nil, agentStatus: AgentStatus = .unknown
    ) {
        self.id = id
        self.number = number
        self.label = label
        self.isFocused = isFocused
        self.paneCount = paneCount
        self.tabCount = tabCount
        self.activeTabID = activeTabID
        self.agentStatus = agentStatus
    }
}

public struct WorkspaceTab: Hashable, Sendable, Identifiable {
    public let id: TabID
    public var workspaceID: WorkspaceID
    public var number: Int
    public var label: String
    public var isFocused: Bool
    public var paneCount: Int
    public var agentStatus: AgentStatus

    public init(
        id: TabID, workspaceID: WorkspaceID, number: Int = 0, label: String = "", isFocused: Bool = false,
        paneCount: Int = 0, agentStatus: AgentStatus = .unknown
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.number = number
        self.label = label
        self.isFocused = isFocused
        self.paneCount = paneCount
        self.agentStatus = agentStatus
    }
}

/// Where a pane's viewport is in its scrollback, counted on the server.
public struct PaneScroll: Hashable, Sendable {
    public var offsetFromBottom: UInt64
    public var maxOffsetFromBottom: UInt64
    public var viewportRows: UInt64

    public init(offsetFromBottom: UInt64, maxOffsetFromBottom: UInt64, viewportRows: UInt64) {
        self.offsetFromBottom = offsetFromBottom
        self.maxOffsetFromBottom = maxOffsetFromBottom
        self.viewportRows = viewportRows
    }
}

public struct Pane: Hashable, Sendable, Identifiable {
    public let id: PaneID
    public var terminalID: TerminalID?
    public var workspaceID: WorkspaceID
    public var tabID: TabID
    public var isFocused: Bool
    public var cwd: String?
    public var foregroundCWD: String?
    public var label: String?
    /// The title to show, stripped of an agent's decorations.
    public var title: String?
    /// herdr's id for the agent it found in the pane, such as `claude` or `cursor`. Code that asks which agent it is
    /// compares this, never the name shown.
    public var agent: String?
    /// The name an integration reported for the agent through `pane.report_metadata`, such as `Claude`. herdr itself sets
    /// none, so most panes have none.
    public var agentDisplayName: String?
    public var agentStatus: AgentStatus
    public var scroll: PaneScroll?
    public var revision: UInt64

    /// The agent's name to show: the reported one, else herdr's id.
    public var agentName: String? { agentDisplayName ?? agent }

    public init(
        id: PaneID, terminalID: TerminalID? = nil, workspaceID: WorkspaceID, tabID: TabID, isFocused: Bool = false,
        cwd: String? = nil, foregroundCWD: String? = nil, label: String? = nil, title: String? = nil,
        agent: String? = nil, agentDisplayName: String? = nil, agentStatus: AgentStatus = .unknown,
        scroll: PaneScroll? = nil, revision: UInt64 = 0
    ) {
        self.id = id
        self.terminalID = terminalID
        self.workspaceID = workspaceID
        self.tabID = tabID
        self.isFocused = isFocused
        self.cwd = cwd
        self.foregroundCWD = foregroundCWD
        self.label = label
        self.title = title
        self.agent = agent
        self.agentDisplayName = agentDisplayName
        self.agentStatus = agentStatus
        self.scroll = scroll
        self.revision = revision
    }
}

public struct Agent: Hashable, Sendable, Identifiable {
    public var id: PaneID { paneID }
    public var paneID: PaneID
    public var terminalID: TerminalID?
    public var workspaceID: WorkspaceID
    public var tabID: TabID
    public var name: String
    public var title: String?
    public var status: AgentStatus
    public var cwd: String?
    public var isFocused: Bool
    /// Grows with each status change on the server, so it orders agents by how recently they changed.
    public var stateChangeSequence: UInt64

    public init(
        paneID: PaneID, terminalID: TerminalID? = nil, workspaceID: WorkspaceID, tabID: TabID, name: String,
        title: String? = nil, status: AgentStatus = .unknown, cwd: String? = nil, isFocused: Bool = false,
        stateChangeSequence: UInt64 = 0
    ) {
        self.paneID = paneID
        self.terminalID = terminalID
        self.workspaceID = workspaceID
        self.tabID = tabID
        self.name = name
        self.title = title
        self.status = status
        self.cwd = cwd
        self.isFocused = isFocused
        self.stateChangeSequence = stateChangeSequence
    }
}

/// A rectangle in terminal cells.
public struct CellRect: Hashable, Sendable {
    public var column: Int
    public var row: Int
    public var width: Int
    public var height: Int

    public init(column: Int, row: Int, width: Int, height: Int) {
        self.column = column
        self.row = row
        self.width = width
        self.height = height
    }
}

/// Where one pane sits in its tab.
public struct PaneFrame: Hashable, Sendable, Identifiable {
    public var id: PaneID { pane }
    public let pane: PaneID
    public var rect: CellRect
    public var isFocused: Bool

    public init(pane: PaneID, rect: CellRect, isFocused: Bool = false) {
        self.pane = pane
        self.rect = rect
        self.isFocused = isFocused
    }
}

/// How one tab's panes are arranged.
public struct TabLayout: Hashable, Sendable {
    public var workspaceID: WorkspaceID
    public var tabID: TabID
    public var isZoomed: Bool
    public var area: CellRect
    public var focusedPane: PaneID?
    public var panes: [PaneFrame]

    public init(
        workspaceID: WorkspaceID, tabID: TabID, isZoomed: Bool = false, area: CellRect,
        focusedPane: PaneID? = nil, panes: [PaneFrame] = []
    ) {
        self.workspaceID = workspaceID
        self.tabID = tabID
        self.isZoomed = isZoomed
        self.area = area
        self.focusedPane = focusedPane
        self.panes = panes
    }
}

/// The split tree of one tab, from `layout.export`.
public indirect enum LayoutTree: Hashable, Sendable {
    case pane(PaneID, cwd: String?)
    case split(direction: String, ratio: Double, first: LayoutTree, second: LayoutTree)

    /// Pane ids in the tree, in reading order.
    public var paneIDs: [PaneID] {
        switch self {
        case .pane(let id, _): [id]
        case .split(_, _, let first, let second): first.paneIDs + second.paneIDs
        }
    }
}

/// Everything a herdr server reports about one session. Order in the arrays is the server's order.
public struct SessionSnapshot: Hashable, Sendable {
    public var serverVersion: String
    public var protocolVersion: Int
    public var focusedWorkspace: WorkspaceID?
    public var focusedTab: TabID?
    public var focusedPane: PaneID?
    public var workspaces: [Workspace]
    public var tabs: [WorkspaceTab]
    public var panes: [Pane]
    public var layouts: [TabLayout]
    public var agents: [Agent]

    public init(
        serverVersion: String = "", protocolVersion: Int = 0, focusedWorkspace: WorkspaceID? = nil,
        focusedTab: TabID? = nil, focusedPane: PaneID? = nil, workspaces: [Workspace] = [],
        tabs: [WorkspaceTab] = [], panes: [Pane] = [], layouts: [TabLayout] = [], agents: [Agent] = []
    ) {
        self.serverVersion = serverVersion
        self.protocolVersion = protocolVersion
        self.focusedWorkspace = focusedWorkspace
        self.focusedTab = focusedTab
        self.focusedPane = focusedPane
        self.workspaces = workspaces
        self.tabs = tabs
        self.panes = panes
        self.layouts = layouts
        self.agents = agents
    }

    public func workspace(_ id: WorkspaceID) -> Workspace? { workspaces.first { $0.id == id } }

    public func tab(_ id: TabID) -> WorkspaceTab? { tabs.first { $0.id == id } }

    public func pane(_ id: PaneID) -> Pane? { panes.first { $0.id == id } }

    public func tabs(in workspace: WorkspaceID) -> [WorkspaceTab] { tabs.filter { $0.workspaceID == workspace } }

    public func panes(in tab: TabID) -> [Pane] { panes.filter { $0.tabID == tab } }

    public func layout(of tab: TabID) -> TabLayout? { layouts.first { $0.tabID == tab } }

    public func agent(onPane pane: PaneID) -> Agent? { agents.first { $0.paneID == pane } }
}

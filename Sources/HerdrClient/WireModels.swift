import Domain
import Foundation

// The server's records, tolerant by construction. Unknown fields are ignored, only ids are required,
// and a record that still cannot be read is dropped from its array rather than failing the whole reply.
// All are decoded with `.convertFromSnakeCase`.

/// One array element that may fail to decode.
struct Lossy<Element: Decodable & Sendable>: Decodable, Sendable {
    let value: Element?

    init(from decoder: any Decoder) throws {
        value = try? Element(from: decoder)
    }
}

/// The elements that could be read.
func lossy<Element>(_ items: [Lossy<Element>]?) -> [Element] {
    (items ?? []).compactMap(\.value)
}

struct WireWorkspace: Decodable, Sendable {
    let workspaceId: String
    let number: Int?
    let label: String?
    let focused: Bool?
    let paneCount: Int?
    let tabCount: Int?
    let activeTabId: String?
    let agentStatus: String?

    var domain: Workspace {
        Workspace(
            id: WorkspaceID(workspaceId), number: number ?? 0, label: label ?? "", isFocused: focused ?? false,
            paneCount: paneCount ?? 0, tabCount: tabCount ?? 0, activeTabID: activeTabId.map(TabID.init(rawValue:)),
            agentStatus: AgentStatus(wireValue: agentStatus)
        )
    }
}

struct WireTab: Decodable, Sendable {
    let tabId: String
    let workspaceId: String
    let number: Int?
    let label: String?
    let focused: Bool?
    let paneCount: Int?
    let agentStatus: String?

    var domain: WorkspaceTab {
        WorkspaceTab(
            id: TabID(tabId), workspaceID: WorkspaceID(workspaceId), number: number ?? 0, label: label ?? "",
            isFocused: focused ?? false, paneCount: paneCount ?? 0, agentStatus: AgentStatus(wireValue: agentStatus)
        )
    }
}

struct WireScroll: Decodable, Sendable {
    let offsetFromBottom: UInt64?
    let maxOffsetFromBottom: UInt64?
    let viewportRows: UInt64?

    var domain: PaneScroll {
        PaneScroll(
            offsetFromBottom: offsetFromBottom ?? 0, maxOffsetFromBottom: maxOffsetFromBottom ?? 0,
            viewportRows: viewportRows ?? 0
        )
    }
}

struct WirePane: Decodable, Sendable {
    let paneId: String
    let terminalId: String?
    let workspaceId: String
    let tabId: String
    let focused: Bool?
    let cwd: String?
    let foregroundCwd: String?
    let label: String?
    let title: String?
    let terminalTitle: String?
    let terminalTitleStripped: String?
    let agent: String?
    let displayAgent: String?
    let agentStatus: String?
    let scroll: WireScroll?
    let revision: UInt64?

    var domain: Pane {
        Pane(
            id: PaneID(paneId), terminalID: terminalId.map(TerminalID.init(rawValue:)),
            workspaceID: WorkspaceID(workspaceId), tabID: TabID(tabId), isFocused: focused ?? false,
            cwd: cwd, foregroundCWD: foregroundCwd, label: label,
            title: title ?? terminalTitleStripped ?? terminalTitle, agent: agent, agentDisplayName: displayAgent,
            agentStatus: AgentStatus(wireValue: agentStatus), scroll: scroll?.domain, revision: revision ?? 0
        )
    }
}

struct WireAgent: Decodable, Sendable {
    let paneId: String
    let terminalId: String?
    let workspaceId: String
    let tabId: String
    let agent: String?
    let displayAgent: String?
    let title: String?
    let terminalTitle: String?
    let terminalTitleStripped: String?
    let agentStatus: String?
    let cwd: String?
    let foregroundCwd: String?
    let focused: Bool?
    let stateChangeSeq: UInt64?

    var domain: Agent {
        Agent(
            paneID: PaneID(paneId), terminalID: terminalId.map(TerminalID.init(rawValue:)),
            workspaceID: WorkspaceID(workspaceId), tabID: TabID(tabId), name: displayAgent ?? agent ?? "",
            title: title ?? terminalTitleStripped ?? terminalTitle, status: AgentStatus(wireValue: agentStatus),
            cwd: foregroundCwd ?? cwd, isFocused: focused ?? false, stateChangeSequence: stateChangeSeq ?? 0
        )
    }
}

struct WireRect: Decodable, Sendable {
    let row: Int
    let column: Int
    let width: Int
    let height: Int

    private enum CodingKeys: String, CodingKey {
        case column = "x", row = "y", width, height
    }

    var domain: CellRect { CellRect(column: column, row: row, width: width, height: height) }
}

struct WireLayoutPane: Decodable, Sendable {
    let paneId: String
    let focused: Bool?
    let rect: WireRect
}

struct WireLayout: Decodable, Sendable {
    let workspaceId: String
    let tabId: String
    let zoomed: Bool?
    let area: WireRect
    let focusedPaneId: String?
    let panes: [Lossy<WireLayoutPane>]?

    var domain: TabLayout {
        TabLayout(
            workspaceID: WorkspaceID(workspaceId), tabID: TabID(tabId), isZoomed: zoomed ?? false, area: area.domain,
            focusedPane: focusedPaneId.map(PaneID.init(rawValue:)),
            panes: lossy(panes).map {
                PaneFrame(pane: PaneID($0.paneId), rect: $0.rect.domain, isFocused: $0.focused ?? false)
            }
        )
    }
}

struct WireSnapshot: Decodable, Sendable {
    let version: String?
    let `protocol`: Int?
    let focusedWorkspaceId: String?
    let focusedTabId: String?
    let focusedPaneId: String?
    let workspaces: [Lossy<WireWorkspace>]?
    let tabs: [Lossy<WireTab>]?
    let panes: [Lossy<WirePane>]?
    let layouts: [Lossy<WireLayout>]?
    let agents: [Lossy<WireAgent>]?

    var domain: SessionSnapshot {
        SessionSnapshot(
            serverVersion: version ?? "", protocolVersion: `protocol` ?? 0,
            focusedWorkspace: focusedWorkspaceId.map(WorkspaceID.init(rawValue:)),
            focusedTab: focusedTabId.map(TabID.init(rawValue:)), focusedPane: focusedPaneId.map(PaneID.init(rawValue:)),
            workspaces: lossy(workspaces).map(\.domain), tabs: lossy(tabs).map(\.domain),
            panes: lossy(panes).map(\.domain), layouts: lossy(layouts).map(\.domain),
            agents: lossy(agents).map(\.domain)
        )
    }
}

/// `result.layout.root` of `layout.export`.
struct WireLayoutNode: Decodable, Sendable {
    let type: String
    let paneId: String?
    let cwd: String?
    let direction: String?
    let ratio: Double?
    let first: Box?
    let second: Box?

    /// Recursion has to go through a reference.
    final class Box: Decodable, Sendable {
        let node: WireLayoutNode

        init(from decoder: any Decoder) throws {
            node = try WireLayoutNode(from: decoder)
        }
    }

    func domain() throws -> LayoutTree {
        if type == "pane", let paneId { return .pane(PaneID(paneId), cwd: cwd) }
        guard type == "split", let first, let second else {
            throw HerdrError.malformed("a layout node of type \(type) lacks its fields")
        }
        return .split(
            direction: direction ?? "", ratio: ratio ?? 0.5, first: try first.node.domain(),
            second: try second.node.domain()
        )
    }
}

// Replies.

struct WireError: Decodable, Sendable {
    let code: String
    let message: String?
}

struct WireEnvelope<Result: Decodable>: Decodable {
    let id: String?
    let result: Result?
    let error: WireError?
}

/// `pane.swap`. It answers `changed: false` with a reason, not an error, when it cannot swap.
struct WirePaneSwapResult: Decodable, Sendable {
    struct Swap: Decodable, Sendable {
        let changed: Bool?
    }

    let swap: Swap?
}

/// For replies whose content does not matter, as long as there is one.
struct WireAnyResult: Decodable, Sendable {
    init(from decoder: any Decoder) throws {}
}

struct WirePong: Decodable, Sendable {
    let version: String?
    let `protocol`: Int?
    let capabilities: [String: WireCapability]?

    /// Capabilities are mostly booleans, but `endpoint_protocol_generation` is a number.
    struct WireCapability: Decodable, Sendable {
        let isEnabled: Bool

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            isEnabled = (try? container.decode(Bool.self)) ?? ((try? container.decode(Int.self)) != nil)
        }
    }

    var domain: HerdrServerInfo {
        let enabled = (capabilities ?? [:]).filter(\.value.isEnabled).keys
        return HerdrServerInfo(versionText: version ?? "", protocolVersion: `protocol` ?? 0, capabilities: Set(enabled))
    }
}

struct WireSnapshotResult: Decodable, Sendable {
    let snapshot: WireSnapshot
}

struct WireLayoutExportResult: Decodable, Sendable {
    struct Layout: Decodable, Sendable {
        let root: WireLayoutNode
    }

    let layout: Layout
}

struct WirePaneResult: Decodable, Sendable {
    let pane: WirePane
}

struct WireWorkspaceCreated: Decodable, Sendable {
    let workspace: WireWorkspace
    let tab: WireTab
    let rootPane: WirePane
}

struct WireTabCreated: Decodable, Sendable {
    let tab: WireTab
    let rootPane: WirePane
}

import Domain
import Foundation

/// A value in a request's params.
public enum HerdrParam: Encodable, Hashable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([HerdrParam])
    case object([String: HerdrParam])

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

/// One RPC, before it has an id.
///
/// **Every field name the client sends is in this file.** herdr ignores fields it does not know, so
/// `pane_id` where `target_pane_id` belongs splits the wrong pane with no error. A test checks each
/// request here against the JSON schema recorded from a real server.
public struct HerdrRequest: Hashable, Sendable {
    public let method: String
    public let params: [String: HerdrParam]

    public init(method: String, params: [String: HerdrParam] = [:]) {
        self.method = method
        self.params = params
    }

    public static let ping = HerdrRequest(method: "ping")
    public static let snapshot = HerdrRequest(method: "session.snapshot")

    public static func exportLayout(tab: TabID) -> HerdrRequest {
        HerdrRequest(method: "layout.export", params: ["tab_id": .string(tab.rawValue)])
    }

    /// `environment` is added to the new shell's, see `optionalFields`.
    public static func createWorkspace(
        label: String?, cwd: String?, environment: [String: String] = [:]
    ) -> HerdrRequest {
        HerdrRequest(
            method: "workspace.create", params: optionalFields(label: label, cwd: cwd, environment: environment)
        )
    }

    public static func renameWorkspace(_ id: WorkspaceID, label: String) -> HerdrRequest {
        HerdrRequest(
            method: "workspace.rename", params: ["workspace_id": .string(id.rawValue), "label": .string(label)]
        )
    }

    public static func moveWorkspace(_ id: WorkspaceID, toIndex index: Int) -> HerdrRequest {
        HerdrRequest(
            method: "workspace.move", params: ["workspace_id": .string(id.rawValue), "insert_index": .int(index)]
        )
    }

    public static func closeWorkspace(_ id: WorkspaceID) -> HerdrRequest {
        HerdrRequest(method: "workspace.close", params: ["workspace_id": .string(id.rawValue)])
    }

    public static func createTab(
        in workspace: WorkspaceID, label: String?, cwd: String?, environment: [String: String] = [:]
    ) -> HerdrRequest {
        var params = optionalFields(label: label, cwd: cwd, environment: environment)
        params["workspace_id"] = .string(workspace.rawValue)
        return HerdrRequest(method: "tab.create", params: params)
    }

    public static func renameTab(_ id: TabID, label: String) -> HerdrRequest {
        HerdrRequest(method: "tab.rename", params: ["tab_id": .string(id.rawValue), "label": .string(label)])
    }

    public static func moveTab(_ id: TabID, toIndex index: Int) -> HerdrRequest {
        HerdrRequest(method: "tab.move", params: ["tab_id": .string(id.rawValue), "insert_index": .int(index)])
    }

    public static func closeTab(_ id: TabID) -> HerdrRequest {
        HerdrRequest(method: "tab.close", params: ["tab_id": .string(id.rawValue)])
    }

    /// Makes the tab the server's active one, which is how herdr learns its `done` panes were seen: they become `idle`. A herdr TUI
    /// on that server follows it there, so this is sent only for a tab someone is looking at with something unseen in it.
    public static func focusTab(_ id: TabID) -> HerdrRequest {
        HerdrRequest(method: "tab.focus", params: ["tab_id": .string(id.rawValue)])
    }

    /// `target_pane_id`, not `pane_id`: see the type's comment. `focus` stays false, because what this
    /// client looks at is its own business, and a person at a herdr TUI should not see focus jump.
    public static func splitPane(
        _ id: PaneID, direction: SplitDirection, cwd: String? = nil, environment: [String: String] = [:]
    ) -> HerdrRequest {
        var params = optionalFields(label: nil, cwd: cwd, environment: environment)
        params["target_pane_id"] = .string(id.rawValue)
        params["direction"] = .string(direction.rawValue)
        return HerdrRequest(method: "pane.split", params: params)
    }

    public static func closePane(_ id: PaneID) -> HerdrRequest {
        HerdrRequest(method: "pane.close", params: ["pane_id": .string(id.rawValue)])
    }

    /// An empty or missing label goes back to the server's own name for the pane.
    public static func renamePane(_ id: PaneID, label: String?) -> HerdrRequest {
        var params: [String: HerdrParam] = ["pane_id": .string(id.rawValue)]
        if let label { params["label"] = .string(label) }
        return HerdrRequest(method: "pane.rename", params: params)
    }

    /// Exchanges two panes' places in their tab. They must be in the same one, or the server reports `cross_tab`.
    public static func swapPanes(_ source: PaneID, with target: PaneID) -> HerdrRequest {
        HerdrRequest(
            method: "pane.swap",
            params: ["source_pane_id": .string(source.rawValue), "target_pane_id": .string(target.rawValue)]
        )
    }

    public static func getPane(_ id: PaneID) -> HerdrRequest {
        HerdrRequest(method: "pane.get", params: ["pane_id": .string(id.rawValue)])
    }

    public static func subscribe(_ subscriptions: [HerdrSubscription]) -> HerdrRequest {
        HerdrRequest(method: "events.subscribe", params: ["subscriptions": .array(subscriptions.map(\.param))])
    }

    /// `env` is on top of the server's own environment, for the new pane's shell only, in every version since 0.9.0. An empty one
    /// is left out.
    private static func optionalFields(
        label: String?, cwd: String?, environment: [String: String] = [:]
    ) -> [String: HerdrParam] {
        var params: [String: HerdrParam] = ["focus": .bool(false)]
        if let label { params["label"] = .string(label) }
        if let cwd { params["cwd"] = .string(cwd) }
        if !environment.isEmpty { params["env"] = .object(environment.mapValues { .string($0) }) }
        return params
    }
}

/// One entry of `events.subscribe`. The list is fixed for a connection, and one bad entry rejects the
/// whole request.
public struct HerdrSubscription: Hashable, Sendable {
    public let type: String
    public let pane: PaneID?

    public init(type: String, pane: PaneID? = nil) {
        self.type = type
        self.pane = pane
    }

    var param: HerdrParam {
        var fields: [String: HerdrParam] = ["type": .string(type)]
        if let pane { fields["pane_id"] = .string(pane.rawValue) }
        return .object(fields)
    }

    /// Everything that changes what the session looks like. All of these exist in 0.9.0.
    public static let lifecycle: [HerdrSubscription] = [
        "workspace.created", "workspace.updated", "workspace.renamed", "workspace.moved", "workspace.reordered",
        "workspace.closed", "workspace.focused", "worktree.created", "worktree.opened", "worktree.removed",
        "tab.created", "tab.closed", "tab.focused", "tab.renamed", "tab.moved",
        "pane.created", "pane.closed", "pane.updated", "pane.focused", "pane.moved", "pane.exited",
        "pane.agent_detected", "layout.updated"
    ].map { HerdrSubscription(type: $0) }

    /// The scrollback position of a pane. Pane-scoped, like status, and it does not end when the pane closes.
    public static func scroll(of pane: PaneID) -> [HerdrSubscription] {
        [HerdrSubscription(type: "pane.scroll_changed", pane: pane)]
    }

    /// Agent status has no global form: each pane is subscribed by id. See docs/ARCHITECTURE.md.
    public static func agentStatus(of panes: [PaneID]) -> [HerdrSubscription] {
        panes.map { HerdrSubscription(type: "pane.agent_status_changed", pane: $0) }
    }
}

import Foundation
import NyaAgentUI
import NyaCore

public extension Notification.Name {
    static let nyaOpenNewAgentSession = Notification.Name("moe.lyn.nyaterminal.v2.openNewAgentSession")
    static let nyaDetachAgentSession = Notification.Name("moe.lyn.nyaterminal.v2.detachAgentSession")
}

/// Manages cached `AgentSessionController` instances keyed by `AgentSessionSelection`,
/// keeping native agent stream attachments independent from the Ghostty PTY `AppSessionRegistry`.
@MainActor
public final class AgentSessionRegistry {
    public private(set) var controllers: [AgentSessionSelection: AgentSessionController] = [:]

    public init() {}

    public func controller(
        for sel: AgentSessionSelection,
        store: FleetStore,
        initialInfo: CoreAgentSessionInfo? = nil,
        autoAttach: Bool = true
    ) -> AgentSessionController {
        if let existing = controllers[sel] {
            return existing
        }
        let created = AgentSessionController(
            nodeId: sel.nodeId,
            sessionId: sel.sessionId,
            initialInfo: initialInfo
        )
        controllers[sel] = created
        if autoAttach {
            created.attach(store: store)
        }
        return created
    }

    public func currentController(for sel: AgentSessionSelection) -> AgentSessionController? {
        controllers[sel]
    }

    public func reattachAll(onNode nodeId: String, store: FleetStore) {
        for (sel, controller) in controllers where sel.nodeId == nodeId {
            controller.reattach(store: store)
        }
    }

    public func pruneDeadSessions(using nodes: [CoreNodeInfo], store: FleetStore) {
        var valid: Set<AgentSessionSelection> = []
        for node in nodes {
            for session in node.agentSessions {
                valid.insert(AgentSessionSelection(nodeId: node.nodeId, sessionId: session.sessionId))
            }
        }
        let stale = controllers.keys.filter { !valid.contains($0) }
        for sel in stale {
            controllers.removeValue(forKey: sel)?.detach(store: store)
        }
    }

    public func detachAndRemove(_ sel: AgentSessionSelection, store: FleetStore) {
        controllers.removeValue(forKey: sel)?.detach(store: store)
    }
}

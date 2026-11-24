import Domain
import Foundation
import MachineRuntime
import Navigation

/// What a notice says, from where its agent is.
enum AgentNoticeText {
    static func notice(
        _ kind: AgentNotice.Kind, id: String, pane: Pane, in session: SessionSnapshot, on machine: MachineSnapshot
    ) -> AgentNotice {
        let agent = pane.agentName ?? L10n.text("notice.agent")
        let title = switch kind {
        case .finished: L10n.text("notice.finished \(agent)")
        case .blocked: L10n.text("notice.blocked \(agent)")
        }
        return AgentNotice(
            id: id, kind: kind, title: title, subtitle: place(of: pane, in: session, on: machine), body: what(pane),
            thread: "\(machine.machine.rawValue.uuidString)/\(pane.workspaceID.rawValue)",
            link: AppRoute.pane(machine.machine, pane.id).url
        )
    }

    /// "machine · workspace", and "› tab" when the workspace has more than one.
    static func place(of pane: Pane, in session: SessionSnapshot, on machine: MachineSnapshot) -> String {
        var parts = [machine.name]
        if let workspace = session.workspace(pane.workspaceID) {
            var name = workspace.label
            if workspace.tabCount > 1, let tab = session.tab(pane.tabID) {
                name += " › " + (tab.label.isEmpty ? String(tab.number) : tab.label)
            }
            parts.append(name)
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// The pane's title, which an agent keeps to its task, else the name a person gave the pane, else its directory.
    static func what(_ pane: Pane) -> String {
        let candidates = [pane.title, pane.label, (pane.foregroundCWD ?? pane.cwd).map(Self.lastComponent)]
        return candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
    }

    private static func lastComponent(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }
}

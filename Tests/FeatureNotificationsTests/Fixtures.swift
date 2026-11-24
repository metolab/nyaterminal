import Domain
import Fleet
import Foundation
import MachineRuntime
@testable import FeatureNotifications

/// One machine, "lab", with workspace `w1` ("api") and its tabs, unless a test says otherwise.
struct Lab {
    var machine = MachineID()
    var connection = MachineConnectionState.online
    var refreshIsFailing = false
    var tabs = [WorkspaceTab(id: TabID("t1"), workspaceID: WorkspaceID("w1"), number: 1, label: "main")]

    func pane(
        _ id: String, _ status: AgentStatus, terminal: String? = nil, tab: String = "t1", title: String? = "Fix the login bug"
    ) -> Pane {
        Pane(
            id: PaneID(id), terminalID: terminal.map(TerminalID.init(rawValue:)), workspaceID: WorkspaceID("w1"),
            tabID: TabID(tab), cwd: "/home/me/api", title: title, agent: "claude", agentStatus: status
        )
    }

    func snapshot(_ panes: [Pane], generation: UInt64 = 0) -> FleetSnapshot {
        var snapshot = MachineSnapshot(machine: machine, name: "lab", session: nil)
        snapshot.connection = connection
        snapshot.refreshIsFailing = refreshIsFailing
        snapshot.session = SessionSnapshot(
            workspaces: [Workspace(id: WorkspaceID("w1"), number: 1, label: "api", tabCount: tabs.count)],
            tabs: tabs, panes: panes
        )
        return FleetSnapshot(machines: [snapshot], generation: generation)
    }
}

/// Stands in for the system's notification center.
@MainActor
final class RecordingPoster: AgentNoticePosting {
    var posted: [AgentNotice] = []
    var withdrawn: [String] = []
    var answer = NoticePermission.undecided
    var asked = 0
    var onOpen: (@MainActor (String, URL?) -> Void)?

    func permission() async -> NoticePermission { answer }

    func requestPermission() async -> NoticePermission {
        asked += 1
        if answer == .undecided { answer = .allowed }
        return answer
    }

    func post(_ notice: AgentNotice) async { posted.append(notice) }

    func withdraw(_ ids: [String]) async { withdrawn += ids }
}

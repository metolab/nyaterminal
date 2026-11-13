import Domain
import Foundation
import MachineRuntime

/// What a workspace's second line in the sidebar says, worked out from the machine: its directory, its branch, its agent.
extension WorkspaceModel {
    /// Where a workspace is: the directory its current pane's program is in, as the server reports it.
    public func directory(of workspace: Workspace, on machine: MachineSnapshot) -> String? {
        currentPane(of: workspace, on: machine).flatMap { $0.foregroundCWD ?? $0.cwd }
    }

    private func currentPane(of workspace: Workspace, on machine: MachineSnapshot) -> Pane? {
        currentTab(in: workspace, machine: machine).flatMap { currentPane(in: $0, machine: machine) }
    }

    /// The second line of a workspace's row, or `nil` for none.
    public func detail(_ line: WorkspaceDetailLine, of workspace: Workspace, on machine: MachineSnapshot) -> String? {
        switch line {
        case .none: return nil
        case .branch: return directory(of: workspace, on: machine).flatMap { branches[machine.machine]?[$0] }
        case .directory: return directory(of: workspace, on: machine).map(Self.shortened)
        case .path: return directory(of: workspace, on: machine)
        case .title:
            let title = currentPane(of: workspace, on: machine)?.displayTitle
            return title?.isEmpty == false ? title : nil
        case .agent:
            let agent = machine.session?.panes.first { $0.workspaceID == workspace.id && $0.agentName != nil }
            return agent.flatMap { pane in pane.agentName.map { "\($0) · \(pane.agentStatus.title.lowercased())" } }
        }
    }

    /// Asks the machine for the branches of its workspaces' directories, and keeps what it says.
    public func refreshBranches(of machine: MachineSnapshot) async {
        let directories = (machine.session?.workspaces ?? []).compactMap { directory(of: $0, on: machine) }
        guard !directories.isEmpty else { return }
        let found = await dependencies.fleet.gitBranches(on: machine.machine, in: directories)
        if branches[machine.machine] != found { branches[machine.machine] = found }
    }

    /// The last two parts of a path, which is what tells workspaces apart in a narrow column.
    nonisolated static func shortened(_ path: String) -> String {
        let parts = path.split(separator: "/")
        guard parts.count > 2 else { return path }
        return "…/" + parts.suffix(2).joined(separator: "/")
    }
}

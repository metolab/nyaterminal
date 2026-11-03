import DesignSystem
import Domain
import SwiftUI

/// How this machine shows in the main window's sidebar: what its workspaces say on their second line. Saved at once, with the
/// host, and changing it reconnects nothing.
struct HostSidebarSection: View {
    let model: HostsModel
    let host: Domain.Host

    private var choice: Binding<WorkspaceDetailLine?> {
        Binding(get: { host.sidebarDetail }, set: { line in Task { await model.setSidebarDetail(line, for: host) } })
    }

    var body: some View {
        Section(L10n.text("detail.section.sidebar")) {
            Picker(L10n.text("detail.sidebar.secondLine"), selection: choice) {
                Text(verbatim: L10n.text("detail.sidebar.default")).tag(WorkspaceDetailLine?.none)
                ForEach(WorkspaceDetailLine.allCases, id: \.self) { line in
                    Text(verbatim: Self.title(line)).tag(WorkspaceDetailLine?.some(line))
                }
            }
            .accessibilityIdentifier("host.sidebarDetail")
        }
    }

    static func title(_ line: WorkspaceDetailLine) -> String {
        switch line {
        case .branch: L10n.text("detail.sidebar.branch")
        case .directory: L10n.text("detail.sidebar.directory")
        case .path: L10n.text("detail.sidebar.path")
        case .agent: L10n.text("detail.sidebar.agent")
        case .title: L10n.text("detail.sidebar.title")
        case .none: L10n.text("detail.sidebar.none")
        }
    }
}

extension HostsModel {
    /// This machine's own second line, or `nil` to follow the default in Settings.
    public func setSidebarDetail(_ line: WorkspaceDetailLine?, for host: Domain.Host) async {
        guard var current = catalog.host(id: host.id), current.sidebarDetail != line else { return }
        current.sidebarDetail = line
        do {
            try await catalog.upsert(current)
        } catch {
            alert = HostsAlert(title: L10n.text("alert.saveFailed"), message: String(describing: error))
        }
    }
}

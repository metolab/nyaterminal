import DesignSystem
import Domain
import Fleet
import MachineRuntime
import Navigation
import SwiftUI

/// The main window's sidebar, laid out as herdr's own: each machine with its workspaces, nothing else. Rows are tagged with their
/// `AppRoute`: on iOS the list selects by the tag, on a Mac a row chooses itself (`nyaSidebarRow`). Hosts and keys are kept in Settings,
/// and files beside the terminal.
public struct WorkspaceSidebarSections: View {
    private let model: WorkspaceModel
    private let onAddMachine: () -> Void
    @AppStorage(SidebarSettingKeys.detail) private var defaultLine = WorkspaceDetailLine.standard
    @AppStorage(SidebarSettingKeys.status) private var statusStyle = SidebarStatusStyle.dots
    @AppStorage(SidebarSettingKeys.font) private var fontStyle = SidebarFontStyle.system
    @AppStorage(SidebarSettingKeys.connectionWords) private var connectionWords = true

    public init(model: WorkspaceModel, onAddMachine: @escaping () -> Void) {
        self.model = model
        self.onAddMachine = onAddMachine
    }

    /// No header, as herdr's tree has none. A Mac reaches Go To and New Machine from its menus and keys; on iOS the search is in the
    /// navigation bar (`SidebarSwitcherButton`) and machines are added in Settings, with a button here only while there are none.
    public var body: some View {
        if model.fleet.machines.isEmpty { MachinesEmptyRow(add: onAddMachine) }
        ForEach(Array(model.fleet.machines.enumerated()), id: \.element.id) { index, machine in
            if PlatformTraits.isMac {
                // The source list's own disclosure, with its triangle and its animation.
                DisclosureGroup(isExpanded: expansion(of: machine.machine)) {
                    workspaceRows(of: machine)
                } label: {
                    MachineRow(machine: machine, model: model, look: look, showsChevron: false)
                        .tag(AppRoute.machine(machine.machine))
                }
            } else {
                MachineRow(machine: machine, model: model, look: look, showsChevron: true)
                    .nyaTreeRow(gapAbove: index > 0)
                    .tag(AppRoute.machine(machine.machine))
                if model.isExpanded(machine.machine) { workspaceRows(of: machine) }
            }
        }
        // A machine is dragged up or down by its row, as a Mac's source list moves a row, and the order goes to the other devices
        // with the machine (`SortKey`). A Mac's only: on iOS a machine's workspaces are rows of the same list, which a move would
        // take apart, and Settings' list has its own.
        .onMove(perform: PlatformTraits.isMac ? { source, destination in
            Task { await model.moveMachines(fromOffsets: source, toOffset: destination) }
        } : nil)
    }

    private func expansion(of machine: MachineID) -> Binding<Bool> {
        Binding(get: { model.isExpanded(machine) }, set: { model.setExpanded(machine, $0) })
    }

    @ViewBuilder private func workspaceRows(of machine: MachineSnapshot) -> some View {
        ForEach(machine.session?.workspaces ?? []) { workspace in
            WorkspaceRow(workspace: workspace, machine: machine, model: model, line: line(of: machine), look: look)
                .nyaTreeRow(gapAbove: false)
                .tag(AppRoute.workspace(machine.machine, workspace.id))
        }
        .onMove { source, destination in
            Task { await model.moveWorkspaces(on: machine.machine, fromOffsets: source, toOffset: destination) }
        }
        .moveDisabled(!machine.acceptsCommands)
        // Branches, while they are what the second line shows: asked again when the directories change, and every 15 seconds.
        .task(id: branchKey(of: machine)) {
            guard line(of: machine) == .branch, machine.connection == .online else { return }
            while !Task.isCancelled {
                await model.refreshBranches(of: machine)
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    private func branchKey(of machine: MachineSnapshot) -> String {
        let directories = (machine.session?.workspaces ?? []).compactMap { model.directory(of: $0, on: machine) }
        return "\(line(of: machine).rawValue)|\(machine.connection == .online)|\(directories.joined(separator: "|"))"
    }

    /// The machine's own choice, else the default.
    private func line(of machine: MachineSnapshot) -> WorkspaceDetailLine {
        machine.sidebarDetail ?? defaultLine
    }

    private var look: SidebarLook {
        SidebarLook(status: statusStyle, font: fontStyle, connectionWords: connectionWords)
    }
}

/// No machines yet: what this app is for, and the one step to start.
struct MachinesEmptyRow: View {
    let add: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            Text(verbatim: L10n.text("sidebar.noMachines.message"))
                .font(Typeface.rowSubtitle)
                .foregroundStyle(.secondary)
            Button(action: add) {
                Label { Text(verbatim: L10n.text("sidebar.addMachine")) } icon: { Image(systemName: "plus") }
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("machines.empty")
        }
        .padding(.vertical, Spacing.xSmall)
    }
}

/// Rows under a machine start where its name does, after the chevron.
enum SidebarIndent {
    /// A Mac's outline indents its children itself, by 12 points, which would leave a blank before a workspace's state: taken back, so
    /// the state lines up under the machine's name. On iOS the chevron's width and the space after it (`MachineRow`).
    static let child: CGFloat = PlatformTraits.isMac ? -12 : MachineRow.chevronWidth + Spacing.small
}

/// The search across machines, for the navigation bar over the sidebar on iOS. A Mac has ⌘K in its menus.
public struct SidebarSwitcherButton: View {
    private let model: WorkspaceModel

    public init(model: WorkspaceModel) {
        self.model = model
    }

    public var body: some View {
        Button {
            model.openSwitcher()
        } label: {
            Label { Text(verbatim: L10n.text("sidebar.switcher")) } icon: { Image(systemName: "magnifyingglass") }
        }
        .help(L10n.text("sidebar.switcher"))
        .accessibilityIdentifier("workspace.openSwitcher")
    }
}

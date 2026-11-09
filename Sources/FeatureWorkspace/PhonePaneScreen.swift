import DesignSystem
import Domain
import MachineRuntime
import SwiftUI

/// A phone's terminal: one pane filling the screen, reached straight from the workspace's row. Which tab and which pane is shown is
/// chosen from the title's menu, as a folder is in the Files app; everything that acts on them is in the bar's one "…" menu, sorted
/// by what it acts on. Nothing is stacked above the terminal but a notice for a machine that is not well.
struct PaneScreen: View {
    let machineID: MachineID
    let paneID: PaneID
    let model: WorkspaceModel
    let surface: PaneSurfaceBuilder

    var body: some View {
        if let machine = model.fleet.machine(machineID), let session = machine.session,
           let pane = session.pane(paneID) {
            let workspace = session.workspace(pane.workspaceID)
            let tab = session.tab(pane.tabID)
            let context = PaneSurfaceContext(
                machine: machineID, pane: pane, isSelected: true, isLive: machine.acceptsCommands, showsWholeTab: false
            )
            VStack(spacing: 0) {
                MachineStateNotice(machine: machine, model: model)
                surface.view(for: context)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                // The input box, under the terminal. See "The input box" in docs/ARCHITECTURE.md.
                surface.composer(for: context)
            }
            .navigationTitle(title(pane: pane, tab: tab, machine: machine))
            .nyaSubtitle(workspace?.label)
            .nyaDetailTitle()
            .toolbarTitleMenu {
                if let workspace {
                    PaneTitleMenu(
                        choices: PaneTitleChoices(
                            machine: machine, workspace: workspace, tab: tab, pane: pane, model: model
                        ),
                        model: model
                    )
                    .equatable()
                }
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    PhonePaneMenu(machine: machine, workspace: workspace, tab: tab, pane: pane, model: model)
                        .equatable()
                }
            }
            // No identifier of its own: with a healthy machine the terminal is its only child, which would take it over, and the
            // terminal is found by `pane.surface.<id>`.
        } else if let machine = model.fleet.machine(machineID), machine.session == nil {
            // A link into a machine still connecting, as from outside on a cold start. The pane appears when it can.
            MachineDetailView(machine: machine, model: model)
        } else if model.fleet.generation == 0 {
            ProgressView().accessibilityIdentifier("machine.loading")
        } else {
            ContentUnavailableView(L10n.text("detail.gone.title"), systemImage: "questionmark.circle")
                .accessibilityIdentifier("pane.gone")
        }
    }

    /// The tab's name, as the tabs are what the title's menu chooses between. A pane beside others in its tab is named itself, since the
    /// screen shows only it.
    private func title(pane: Pane, tab: WorkspaceTab?, machine: MachineSnapshot) -> String {
        guard let tab, (machine.session?.panes(in: tab.id).count ?? 0) <= 1 else { return pane.displayTitle }
        return model.title(of: tab, on: machine)
    }
}

/// What the title's menu shows, and nothing else, so that it is rebuilt only when that changes. Built from every snapshot, it was
/// rebuilt with each of the many a terminal's resizing brings, and the navigation bar took its other menu down with it: a tap on the
/// "…" menu's submenu, opened as the keyboard came back after a sheet, went nowhere.
struct PaneTitleChoices: Equatable {
    struct Choice<ID: Hashable>: Equatable {
        let id: ID
        let title: String
        let detail: String?
        let isShown: Bool
    }

    let machine: MachineID
    let workspace: WorkspaceID
    let tabs: [Choice<TabID>]
    /// Only when the tab has more than one.
    let panes: [Choice<PaneID>]
    let canCreate: Bool

    @MainActor init(
        machine: MachineSnapshot, workspace: Workspace, tab: WorkspaceTab?, pane: Pane, model: WorkspaceModel
    ) {
        self.machine = machine.machine
        self.workspace = workspace.id
        canCreate = machine.acceptsCommands
        tabs = (machine.session?.tabs(in: workspace.id) ?? []).map { item in
            Choice(
                id: item.id, title: model.title(of: item, on: machine),
                detail: item.agentStatus == .unknown ? nil : item.agentStatus.title, isShown: item.id == tab?.id
            )
        }
        let panes = tab.flatMap { machine.session?.panes(in: $0.id) } ?? []
        self.panes = panes.count < 2 ? [] : panes.enumerated().map { index, item in
            Choice(
                id: item.id, title: item.displayTitle, detail: Self.detail(of: item, number: index + 1),
                isShown: item.id == pane.id
            )
        }
    }

    /// Its place in the tab, since panes are often named alike, and what it runs or where.
    private static func detail(of pane: Pane, number: Int) -> String {
        let place = (pane.foregroundCWD ?? pane.cwd).map(short)
        let what = pane.agent.map { "\($0) · \(pane.agentStatus.title)" } ?? place
        return [String(number), what].compactMap { $0 }.joined(separator: " · ")
    }

    /// The last two folders of a path: a whole one wraps over lines in a phone's menu.
    static func short(_ path: String) -> String {
        let parts = path.split(separator: "/")
        return parts.count > 2 ? "…/" + parts.suffix(2).joined(separator: "/") : path
    }
}

/// The title's menu: the workspace's tabs, the tab's panes when it has more than one, and a new tab. Choosing one shows it.
struct PaneTitleMenu: View, Equatable {
    let choices: PaneTitleChoices
    let model: WorkspaceModel

    nonisolated static func == (first: PaneTitleMenu, second: PaneTitleMenu) -> Bool {
        first.choices == second.choices
    }

    var body: some View {
        Section(L10n.text("workspace.tabs")) {
            ForEach(choices.tabs, id: \.id) { item in
                Toggle(isOn: chosen(item.isShown) { showTab(item.id) }) {
                    Text(verbatim: item.title)
                    if let detail = item.detail { Text(verbatim: detail) }
                }
            }
        }
        if !choices.panes.isEmpty {
            Section(L10n.text("workspace.panes")) {
                ForEach(choices.panes, id: \.id) { item in
                    Toggle(isOn: chosen(item.isShown) { model.selectPane(item.id, on: choices.machine) }) {
                        Text(verbatim: item.title)
                        if let detail = item.detail { Text(verbatim: detail) }
                    }
                }
            }
        }
        Section {
            Button {
                model.beginCreateTab(in: choices.workspace, on: choices.machine)
            } label: {
                Label { Text(verbatim: L10n.text("action.newTab")) } icon: { Image(systemName: "plus") }
            }
            .disabled(!choices.canCreate)
        }
    }

    private func showTab(_ id: TabID) {
        guard let tab = model.fleet.machine(choices.machine)?.session?.tab(id) else { return }
        model.select(tab: tab, on: choices.machine)
    }

    /// On for the one shown; turning another on shows it, and the one shown cannot be turned off.
    private func chosen(_ isShown: Bool, show: @escaping () -> Void) -> Binding<Bool> {
        Binding(get: { isShown }, set: { if $0, !isShown { show() } })
    }
}

/// The bar's one menu on a phone: files, then what acts on the pane, the tab and the workspace, each in a group of its own. Equatable
/// for the reason `WorkspaceMoreMenu` is, on what its items do and nothing that only changes how a pane is titled.
struct PhonePaneMenu: View, Equatable {
    let machine: MachineSnapshot
    let workspace: Workspace?
    let tab: WorkspaceTab?
    let pane: Pane
    let model: WorkspaceModel

    nonisolated static func == (first: PhonePaneMenu, second: PhonePaneMenu) -> Bool {
        // Not the pane's title, which the menu does not show: an agent changes it all the time, and each change rebuilt the open
        // menu, so a tap on a submenu went nowhere now and then. Its own name is what Rename starts from.
        first.pane.id == second.pane.id && first.pane.label == second.pane.label
            && first.tab?.id == second.tab?.id && first.tab?.label == second.tab?.label
            && first.workspace?.id == second.workspace?.id && first.workspace?.label == second.workspace?.label
            && first.machine.machine == second.machine.machine
            && first.machine.acceptsCommands == second.machine.acceptsCommands
    }

    var body: some View {
        Menu {
            Section {
                Button {
                    withAnimation(.snappy) { model.selection.filesPanel.isOpen = true }
                } label: {
                    Label { Text(verbatim: L10n.text("action.files")) } icon: { Image(systemName: "folder") }
                }
                .accessibilityIdentifier("files.toggle")
            }
            // What is done most, at the top level.
            Section {
                Group {
                    action(L10n.text("action.splitRight"), symbol: "rectangle.split.2x1", id: "pane.menu.splitRight") {
                        Task { await model.split(pane.id, .right, on: machine.machine) }
                    }
                    action(L10n.text("action.splitDown"), symbol: "rectangle.split.1x2", id: "pane.menu.splitDown") {
                        Task { await model.split(pane.id, .down, on: machine.machine) }
                    }
                    if let workspace {
                        action(L10n.text("action.newTab"), symbol: "plus.square.on.square", id: "pane.menu.newTab") {
                            model.beginCreateTab(in: workspace.id, on: machine.machine)
                        }
                    }
                }
                .disabled(!machine.acceptsCommands)
            }
            // The rest, by what it acts on.
            Section {
                Menu {
                    PaneMenuItems(pane: pane, machine: machine, model: model)
                } label: {
                    Label { Text(verbatim: L10n.text("menu.section.pane")) } icon: { Image(systemName: "rectangle") }
                }
                .accessibilityIdentifier("pane.menu")
                if let tab {
                    Menu {
                        TabMenuItems(tab: tab, machine: machine, model: model)
                    } label: {
                        Label {
                            Text(verbatim: L10n.text("menu.section.tab"))
                        } icon: {
                            Image(systemName: "square.on.square")
                        }
                    }
                    .accessibilityIdentifier("tab.menu")
                }
                if let workspace {
                    Menu {
                        WorkspaceMenuItems(workspace: workspace, machine: machine, model: model)
                    } label: {
                        Label {
                            Text(verbatim: L10n.text("menu.section.workspace"))
                        } icon: {
                            Image(systemName: "macwindow")
                        }
                    }
                    .accessibilityIdentifier("workspace.menu")
                }
            }
            Section {
                Button(role: .destructive) {
                    let latest = model.latest(machine)
                    model.requestClose(.pane(latest.session?.pane(pane.id) ?? pane, on: latest))
                } label: {
                    Label { Text(verbatim: L10n.text("action.closePane")) } icon: { Image(systemName: "xmark") }
                }
                .disabled(!machine.acceptsCommands)
                .accessibilityIdentifier("pane.menu.close")
            }
        } label: {
            Label { Text(verbatim: L10n.text("action.more")) } icon: { Image(systemName: "ellipsis") }
        }
        .accessibilityIdentifier("workspace.more")
    }

    private func action(_ label: String, symbol: String, id: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Label { Text(verbatim: label) } icon: { Image(systemName: symbol) }
        }
        .accessibilityIdentifier(id)
    }
}

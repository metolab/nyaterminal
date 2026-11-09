import DesignSystem
import Domain
import MachineRuntime
import Navigation
import SwiftUI

/// The detail column for anything live, chosen by the route alone, so that the sidebar, the up button and
/// shortcuts cannot disagree. A `NavigationStack` path is no good here: it writes an empty path back through its
/// binding when a route changes during a sheet's dismissal, which drops the selection.
public struct WorkspaceDetailRoot: View {
    private let model: WorkspaceModel
    private let surface: PaneSurfaceBuilder
    private let machine: MachineID
    /// Here, above the views made anew for each workspace and machine, so that the tabs keep their width from one to the next.
    @State private var headerRoom = HeaderTabsRoom()

    public init(model: WorkspaceModel, machine: MachineID, surface: PaneSurfaceBuilder) {
        self.model = model
        self.machine = machine
        self.surface = surface
    }

    public var body: some View {
        CompactWidthReader { isCompact in
            NavigationStack {
                content(isCompact: isCompact)
            }
            .id(machine)
        }
    }

    @ViewBuilder private func content(isCompact: Bool) -> some View {
        switch model.selection.route {
        case .workspace(_, let id):
            if isCompact, let pane = shownPane(in: id) {
                // A phone goes straight to the terminal: the tab's pane, the others a choice in the title's menu.
                PaneScreen(machineID: machine, paneID: pane, model: model, surface: surface)
                    .id(pane)
            } else {
                workspace(id, isCompact: isCompact)
            }
        case .pane(_, let id):
            if isCompact {
                // A pane of its own each: going from one pane to another must not keep the first one's surface and keyboard.
                PaneScreen(machineID: machine, paneID: id, model: model, surface: surface)
                    .id(id)
            } else if let owner = paneOwner(id) {
                workspace(owner, isCompact: false)
            } else if let snapshot = model.fleet.machine(machine), snapshot.session == nil {
                // A link into a machine still connecting, as from outside on a cold start. The pane appears when it can.
                MachineDetailView(machine: snapshot, model: model)
            } else if model.fleet.generation == 0 {
                ProgressView().accessibilityIdentifier("machine.loading")
            } else {
                gone
            }
        default:
            if let snapshot = model.fleet.machine(machine) {
                MachineDetailView(machine: snapshot, model: model)
            } else {
                gone
            }
        }
    }

    private func workspace(_ id: WorkspaceID, isCompact: Bool) -> some View {
        WorkspaceDetailView(
            machineID: machine, workspaceID: id, isCompact: isCompact, model: model, surface: surface,
            headerRoom: headerRoom
        )
    }

    private var gone: some View {
        ContentUnavailableView(L10n.text("detail.gone.title"), systemImage: "questionmark.circle")
            .accessibilityIdentifier("machine.gone")
    }

    private func paneOwner(_ id: PaneID) -> WorkspaceID? {
        model.fleet.machine(machine)?.session?.pane(id)?.workspaceID
    }

    /// The pane a workspace shows: its current tab's current pane.
    private func shownPane(in id: WorkspaceID) -> PaneID? {
        guard let snapshot = model.fleet.machine(machine), let workspace = snapshot.session?.workspace(id),
              let tab = model.currentTab(in: workspace, machine: snapshot) else { return nil }
        return model.currentPane(in: tab, machine: snapshot)?.id
    }
}

/// One workspace: the current tab's panes. On a Mac the tabs, the Files toggle and the More menu are in the compact toolbar beside
/// the traffic lights (`WorkspaceHeaderToolbar`); on iOS they are in the navigation bar. Nothing is stacked above the terminals but a notice for a machine
/// that is not well. A Mac's workspace with one tab, or none, has no line of tabs: the terminal goes up to the window's top, under a
/// clear toolbar whose buttons float over it.
struct WorkspaceDetailView: View {
    let machineID: MachineID
    let workspaceID: WorkspaceID
    let isCompact: Bool
    let model: WorkspaceModel
    let surface: PaneSurfaceBuilder
    /// What the tabs in the toolbar spread over.
    let headerRoom: HeaderTabsRoom
    @Environment(\.nyaSidebarShown) private var sidebarShown
    @Environment(\.nyaSidebarWidth) private var sidebarWidth

    var body: some View {
        if let machine = model.fleet.machine(machineID), let workspace = machine.session?.workspace(workspaceID) {
            content(machine: machine, workspace: workspace)
        } else {
            ContentUnavailableView(L10n.text("detail.gone.title"), systemImage: "questionmark.circle")
                .accessibilityIdentifier("workspace.gone")
        }
    }

    private func content(machine: MachineSnapshot, workspace: Workspace) -> some View {
        let tab = model.currentTab(in: workspace, machine: machine)
        let pane = tab.flatMap { model.currentPane(in: $0, machine: machine) }
        let showsTabs = (machine.session?.tabs(in: workspace.id).count ?? 0) > 1
        let hasNotice = machine.connection != .online || machine.refreshIsFailing
        // Up under the clear toolbar, but not with a notice above them, which stays below the buttons.
        let reachesTop = isMac && !showsTabs && !hasNotice
        let inputBox = pane.flatMap { self.inputBox(machine: machine, tab: tab, pane: $0) }
        let edges: Edge.Set = reachesTop ? [.top, .bottom] : inputBox == nil ? .bottom : []
        return VStack(spacing: 0) {
            if hasNotice {
                MachineStateNotice(machine: machine, model: model).padding(Spacing.medium)
            }
            panes(machine: machine, tab: tab)
                .opacity(machine.isStale ? 0.55 : 1)
                .allowsHitTesting(!machine.isStale)
                // An iPad's terminals go down to the screen's edge, under the home indicator, as the sidebar's bar does: stopping
                // above it left a strip of nothing the height of a line. The keyboard still pushes them up. With the input box under
                // them, the box's bar is what goes down there.
                .ignoresSafeArea(.container, edges: edges)
            inputBox
        }
        .background {
            // A Mac's header only: iOS has no tabs to spread.
            if isMac { tabsRoom }
        }
        .navigationTitle(workspace.label)
        .nyaChromelessTitle()
        .modifier(WorkspaceChrome(
            header: header(machine: machine, workspace: workspace, tab: tab, pane: pane, showsTabs: showsTabs)
        ) {
            toolbar(machine: machine, workspace: workspace, tab: tab)
        })
        .nyaTerminalToolbarBackground(shown: !isMac || showsTabs)
    }

    /// A Mac's header, or iOS's navigation bar.
    private func header(
        machine: MachineSnapshot, workspace: Workspace, tab: WorkspaceTab?, pane: Pane?, showsTabs: Bool
    ) -> WorkspaceChromeMode {
        guard isMac else { return .navigationBar }
        return .header(WorkspaceHeaderToolbar(
            machine: machine, workspace: workspace, tab: tab, pane: pane, model: model,
            tabsWidth: headerRoom.width, leadingRoom: sidebarShown ? max(0, sidebarWidth - Self.beforeTabs) : 0,
            showsTabs: showsTabs
        ))
    }

    /// Measures the terminals' column, for how far the tabs in the header spread.
    private var tabsRoom: some View {
        GeometryReader { proxy in
            let room = proxy.size.width - Self.reserve(sidebarShown: sidebarShown)
            Color.clear.onChange(of: room, initial: true) { _, room in headerRoom.settle(max(80, room)) }
                // The sidebar's room in the header comes at once, the column narrows after: the tabs give it up at once.
                .onChange(of: sidebarShown) { _, shown in
                    guard shown else { return }
                    headerRoom.settle(max(80, proxy.size.width - sidebarWidth - Self.reserve(sidebarShown: true)))
                }
        }
    }

    /// Where the line's tabs would start with no room before them: after the traffic lights and the sidebar's button.
    static let beforeTabs: CGFloat = 133
    /// Files and More at the line's end, the toolbar's margins, and a margin of room so that the toolbar never runs out.
    static let afterTabs: CGFloat = 150

    /// What the line keeps besides the tabs over the terminals' column: with the sidebar hidden, the traffic lights and its button
    /// share that line too.
    static func reserve(sidebarShown: Bool) -> CGFloat {
        afterTabs + (sidebarShown ? 0 : beforeTabs)
    }

    /// A Mac's header is its compact toolbar, iTerm2-like (`WorkspaceHeaderToolbar`). iOS keeps its navigation bar.
    private var isMac: Bool { PlatformTraits.isMac }

    /// One input box for the tab, under its panes, for the selected one: the one with the keyboard's outline. Beside others, it says
    /// which pane it sends to.
    private func inputBox(machine: MachineSnapshot, tab: WorkspaceTab?, pane: Pane) -> AnyView? {
        let isAlone = tab.map { (machine.session?.panes(in: $0.id).count ?? 0) <= 1 } ?? true
        return surface.composer(
            for: PaneSurfaceContext(
                machine: machine.machine, pane: pane, isSelected: true, isLive: machine.acceptsCommands,
                showsWholeTab: true
            ),
            target: isAlone ? nil : pane.displayTitle
        )
    }

    @ViewBuilder private func panes(machine: MachineSnapshot, tab: WorkspaceTab?) -> some View {
        // A phone shows a workspace's pane on a screen of its own (`PaneScreen`), so it is here only with no pane to show.
        if let tab {
            TabLayoutView(machine: machine, tab: tab, model: model, surface: surface)
        } else {
            ContentUnavailableView(L10n.text("workspace.noTabs"), systemImage: "rectangle.dashed")
                .accessibilityIdentifier("workspace.noTabs")
        }
    }

    @ToolbarContentBuilder private func toolbar(
        machine: MachineSnapshot, workspace: Workspace, tab: WorkspaceTab?
    ) -> some ToolbarContent {
        // One item: iOS shows only the first of a principal group, and the plus went missing.
        ToolbarItem(placement: .principal) {
            HStack(spacing: Spacing.small) {
                TabPicker(machine: machine, workspace: workspace, current: tab, model: model)
                NewTabButton(machine: machine, workspace: workspace, model: model)
            }
        }
        ToolbarItem(placement: .primaryAction) {
            FilesToggleButton(selection: model.selection)
        }
        ToolbarItem(placement: .primaryAction) {
            let pane = tab.flatMap { model.currentPane(in: $0, machine: machine) }
            WorkspaceMoreMenu(
                machine: machine, workspace: workspace, tab: tab, pane: isCompact ? nil : pane, model: model
            ).equatable()
        }
    }
}

/// A Mac's header, or iOS's navigation bar items.
enum WorkspaceChromeMode {
    case header(WorkspaceHeaderToolbar)
    case navigationBar
}

struct WorkspaceChrome<Items: ToolbarContent>: ViewModifier {
    let header: WorkspaceChromeMode
    @ToolbarContentBuilder let items: () -> Items

    func body(content: Content) -> some View {
        switch header {
        case .header(let header): content.workspaceHeader(header)
        case .navigationBar: content.toolbar { items() }
        }
    }
}

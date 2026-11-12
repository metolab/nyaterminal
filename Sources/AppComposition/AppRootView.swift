import DesignSystem
import FeatureFiles
import FeatureHosts
import FeatureKeys
import FeatureTerminal
import FeatureWorkspace
import Domain
import HostCatalog
import Navigation
import SwiftUI

/// The main window: a sidebar of machines and their workspaces, what is selected, and the selected machine's files in a panel
/// beside it. Hosts and keys are in Settings. On a Mac the columns are the app's own (`SidebarSplit`, `TrailingPanel`), under one
/// header line. On iOS the system's split view, which becomes a stack on an iPhone, with the files an inspector on an iPad and a
/// sheet from the window's root on an iPhone.
public struct AppRootView: View {
    private let graph: AppGraph
    @Environment(\.scenePhase) private var scenePhase
    @State private var showsSettings = false
    /// Which window this is, among the app's windows.
    @State private var sceneID = UUID()

    public init(graph: AppGraph) {
        self.graph = graph
    }

    public var body: some View {
        CompactWidthReader { isCompact in
            window(isCompact: isCompact)
        }
    }

    private func window(isCompact: Bool) -> some View {
        columns(isCompact: isCompact)
        // On a phone, from the window's root: as an inspector it was presented from the detail column, and on a cold start a link
        // pushed that column and asked for the sheet at once, and the sheet never came.
        .onChange(of: isCompact && isFilesOpen) { _, opens in if opens { SoftwareKeyboard.dismiss() } }
        .sheet(isPresented: filesShown(when: isCompact)) {
            filesPanel
                .presentationDetents([.medium, .large])
                .presentationContentInteraction(.scrolls)
        }
        .modifier(AutomationFrames(graph: graph))
        // Buttons, links and the selected row in a blue that reads at 4.5:1 or better: the system's measured under it in the audit.
        .tint(Palette.linkText)
        .hostsPresentations(model: graph.hosts, on: .window)
        .workspacePresentations(model: graph.workspace)
        .workspaceMenuBridge(model: graph.workspace, state: graph.workspaceMenuState)
        .onChange(of: scenePhase, initial: true) { old, phase in
            if phase == .active, old != .active { graph.connectivityMayHaveChanged() }
            // Not `.inactive`: a Mac window losing focus or a system sheet on iOS should not end anything. This window's phase
            // only: another can still be on screen.
            graph.scene(sceneID, changedTo: phase)
        }
        .onDisappear { graph.scene(sceneID, changedTo: nil) }
        .onChange(of: graph.workspace.fleet.generation) { graph.forgetGoneFilesPlaces() }
        .onChange(of: showsSettings || (isCompact && isFilesOpen), initial: true) { _, covered in
            graph.scene(sceneID, covered: covered)
        }
        // A route that lives elsewhere now, set directly: files go to the panel, hosts and keys to Settings.
        .onChange(of: graph.selection.route) { old, route in
            guard let route, route.livesElsewhere else { return }
            graph.selection.route = old
            graph.selection.show(route)
        }
        // A Mac opens its Settings window itself, see the app. On iOS Settings is a sheet over this window.
        .onChange(of: graph.settingsRequests) { if !PlatformTraits.isMac { showsSettings = true } }
        // Opened again, it starts at its list, as a Mac's Settings window does.
        .sheet(
            isPresented: $showsSettings, onDismiss: { graph.settings.route = nil },
            content: { SettingsRootView(graph: graph) }
        )
        .task { await graph.start() }
        .onOpenURL { graph.selection.openFromOutside($0) }
        .externalLinkConfirmation(selection: graph.selection, catalog: graph.catalog)
    }

    /// On a Mac, two columns of its own under one header line, the sidebar flat against the window's edge (`SidebarSplit`). Elsewhere
    /// the system's split view, which becomes a stack on a phone.
    @ViewBuilder private func columns(isCompact: Bool) -> some View {
        @Bindable var graph = graph
        if PlatformTraits.isMac {
            SidebarSplit(isSidebarShown: $graph.sidebarShown) {
                sidebar
            } detail: {
                TrailingPanel(isShown: isFilesOpen, isReady: filesReady, place: graph.selection.filesPlace) {
                    detail
                } panel: {
                    filesPanel
                }
                .modifier(AutomationFrames(graph: graph))
            }
            .modifier(SidebarToggleItem(graph: graph))
        } else {
            NavigationSplitView {
                sidebar
                    .navigationTitle(L10n.text("app.title"))
                    .nyaDetailTitle()
                    .toolbar { SidebarBarItems(graph: graph) }
                    .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 340)
            } detail: {
                detail
                    .inspector(isPresented: filesShown(when: !isCompact)) { filesPanel }
                    // A column is hosted apart from the window: what is handed to the window does not reach it.
                    .modifier(AutomationFrames(graph: graph))
            }
        }
    }

    /// A Mac's rows choose themselves and draw their own selection (`nyaSidebarRow`): the list's own flashed blue on every press. iOS's
    /// list selects, which is how a phone's stack goes on to what was chosen.
    @ViewBuilder private var sidebarList: some View {
        @Bindable var selection = graph.selection
        if PlatformTraits.isMac {
            List { sidebarRows }
        } else {
            List(selection: $selection.route) { sidebarRows }
        }
    }

    @ViewBuilder private var sidebarRows: some View {
        recoverySection
        WorkspaceSidebarSections(model: graph.workspace) { graph.hosts.beginAdd(on: .window) }
    }

    private var sidebar: some View {
        sidebarList
        .nyaTreeList()
        // Where a machine or a workspace dragged in it would go.
        .nyaReorderContainer()
        // On the list itself. After the inset it landed on the label instead, over the label's own.
        .accessibilityIdentifier("sidebar")
        .safeAreaInset(edge: .bottom) { SidebarFooter(graph: graph) }
        .modifier(AutomationFrames(graph: graph))
    }

    /// The panel shows the selected machine's files, so with no machine selected there is nothing to show. A column beside the
    /// detail where there is room, a sheet on a phone.
    /// The panel is open and there is a machine whose files it shows.
    private var isFilesOpen: Bool {
        graph.selection.isFilesOpen && graph.selection.route?.liveMachine != nil
    }

    private func filesShown(when applies: Bool) -> Binding<Bool> {
        Binding(
            get: { applies && isFilesOpen },
            set: { if applies { graph.selection.isFilesOpen = $0 } }
        )
    }

    /// Whether the selected machine's files have something to show, for the panel's first opening to wait for.
    private var filesReady: Bool {
        graph.selection.filesPlace.map { graph.files.browser(for: $0).hasSomethingToShow } ?? true
    }

    /// The shown tab's own: going to another tab shows that tab's, where it was left.
    @ViewBuilder private var filesPanel: some View {
        if graph.selection.route?.liveMachine != nil, let place = graph.selection.filesPlace {
            FilesPanel(graph: graph, place: place).id(place)
        }
    }

    @ViewBuilder private var detail: some View {
        if let machine = graph.selection.route?.liveMachine {
            WorkspaceDetailRoot(model: graph.workspace, machine: machine, surface: paneSurface)
        } else {
            EmptyDetail(graph: graph)
        }
    }

    /// What fills a pane: `FeatureTerminal`'s view, and on iOS its input box. `FeatureWorkspace` knows nothing about either.
    private var paneSurface: PaneSurfaceBuilder {
        let terminals = graph.terminals
        #if canImport(UIKit)
        return PaneSurfaceBuilder({ context in
            TerminalPaneView(hub: terminals, context: Self.terminalContext(context))
        }, composer: { context, target in
            TerminalComposeBar(hub: terminals, context: Self.terminalContext(context), target: target)
        })
        #else
        return PaneSurfaceBuilder { context in
            TerminalPaneView(hub: terminals, context: Self.terminalContext(context))
        }
        #endif
    }

    private static func terminalContext(_ context: PaneSurfaceContext) -> TerminalPaneContext {
        TerminalPaneContext(
            machine: context.machine, pane: context.pane, isSelected: context.isSelected, isLive: context.isLive,
            showsWholeTab: context.showsWholeTab
        )
    }

    @ViewBuilder private var recoverySection: some View {
        if let recovery = graph.catalog.recovery {
            Section {
                InlineNotice(
                    severity: .warning,
                    title: Self.recoveryTitle(recovery.kind),
                    message: recovery.preservedFile.path
                ) {
                    Button(L10n.text("recovery.dismiss")) { graph.catalog.dismissRecovery() }
                        .accessibilityIdentifier("recovery.dismiss")
                }
                .accessibilityIdentifier("recovery.notice")
            }
        }
    }

    private static func recoveryTitle(_ kind: CatalogRecovery.Kind) -> String {
        switch kind {
        case .restoredFromBackup:
            return L10n.text("recovery.restored")
        case .startedEmpty:
            return L10n.text("recovery.empty")
        case .droppedEntries(let count):
            let countText = String(count)
            return L10n.text("recovery.dropped \(countText)")
        }
    }
}

/// Debug builds hand the controls a recorder of where they are, for scripted runs. Release builds hand them nothing.
struct AutomationFrames: ViewModifier {
    let graph: AppGraph

    func body(content: Content) -> some View {
        #if DEBUG
        content.environment(\.nyaFrameRecorder, graph.frameRecorder)
        #else
        content
        #endif
    }
}

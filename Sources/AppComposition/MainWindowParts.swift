import DesignSystem
import Domain
import FeatureFiles
import FeatureWorkspace
import Navigation
import SwiftUI

/// Under the sidebar: in Debug builds the warning that secrets are in a plain file. Otherwise nothing.
struct SidebarFooter: View {
    let graph: AppGraph

    var body: some View {
        if graph.secrets.kind == .developmentFile {
            HStack(spacing: Spacing.small) {
                Label {
                    Text(verbatim: L10n.text("dev.secrets.label"))
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Palette.warning)
                }
                // Not `.secondary`: a warning, and over the bar's material the audit measured it too faint to read.
                .font(Typeface.caption)
                .dynamicTypeSize(...DynamicTypeSize.xLarge)
                .accessibilityIdentifier("dev.secrets.label")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.small)
            // Rows scroll under this: on a Mac in the sidebar's own colour, so that the column is one colour to its foot. On iOS the
            // bar goes on under the home indicator, as a toolbar's does; it stopped above it, and rows showed through a strip below.
            .background {
                if PlatformTraits.isMac {
                    Palette.terminalBackground
                } else {
                    Rectangle().fill(.bar).ignoresSafeArea(.container, edges: .bottom)
                }
            }
        }
    }
}

/// The sidebar's navigation bar on iOS: Settings at its start, which a Mac has in its app menu, and the search across machines at its end.
/// Machines are added in Settings.
struct SidebarBarItems: ToolbarContent {
    let graph: AppGraph

    var body: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button {
                graph.showSettings()
            } label: {
                Label { Text(verbatim: L10n.text("settings.open")) } icon: { Image(systemName: "gearshape") }
            }
            .help(L10n.text("settings.open"))
            .accessibilityIdentifier("settings.open")
        }
        // The logo in place of the title's text: the words "nya terminal", without the mark. The title stays, for a back button
        // and for VoiceOver. Smaller where the bar is narrow, as an iPad's sidebar column is, and with room kept from the buttons
        // beside it.
        ToolbarItem(placement: .principal) {
            ViewThatFits(in: .horizontal) {
                BrandLockup(height: 34, showsMark: false).padding(.horizontal, Spacing.medium)
                BrandLockup(height: 28, showsMark: false).padding(.horizontal, Spacing.medium)
                BrandLockup(height: 22, showsMark: false, showsProduct: false)
            }
            .accessibilityIdentifier("sidebar.logo")
        }
        ToolbarItem(placement: .primaryAction) {
            SidebarSwitcherButton(model: graph.workspace)
        }
    }
}

/// Nothing selected: the way to start, if there is nothing yet, or else where to look.
struct EmptyDetail: View {
    let graph: AppGraph

    var body: some View {
        if graph.catalog.hosts.isEmpty {
            ContentUnavailableView {
                Label { Text(verbatim: L10n.text("detail.start.title")) } icon: { Image(systemName: "server.rack") }
            } description: {
                Text(verbatim: L10n.text("detail.start.message"))
            } actions: {
                Button(L10n.text("detail.start.add")) { graph.hosts.beginAdd(on: .window) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("detail.addMachine")
            }
            .accessibilityIdentifier("detail.empty")
        } else {
            ContentUnavailableView(
                L10n.text("detail.empty.title"), systemImage: "server.rack",
                description: Text(verbatim: L10n.text("detail.empty.message"))
            )
            .accessibilityIdentifier("detail.empty")
        }
    }
}

/// The selected machine's files, beside what the window shows: the browser of the tab shown, which keeps its own folder. It starts
/// where it was asked to, by a link or a pane's Files Here in that tab, and otherwise follows the directory of the selected pane as
/// the server reports it. Made anew for each place (`.id`), so that going to another tab and back follows nothing on the way.
struct FilesPanel: View {
    let graph: AppGraph
    let place: FilesPlace

    private var browser: FileBrowserModel { graph.files.browser(for: place) }

    private var request: FilesRequest? {
        graph.selection.filesPanel.request.flatMap { $0.machine == place.machine && $0.place == place ? $0 : nil }
    }

    private var paneDirectory: String? {
        guard let position = graph.workspace.position, position.machine.machine == place.machine,
              let pane = position.pane else { return nil }
        return pane.foregroundCWD ?? pane.cwd
    }

    var body: some View {
        FileBrowserView(
            hub: graph.files, place: place,
            machineName: graph.workspace.fleet.machine(place.machine)?.name ?? L10n.text("files.unknownMachine"),
            // A followed path's place is the browser's own, which neither the request nor the pane's directory may move.
            startPath: request?.isFollowed == true ? nil : request?.path ?? paneDirectory
        )
        .onChange(of: request) { _, new in
            if let path = new?.path { browser.start(at: path) }
        }
        .onChange(of: paneDirectory) { _, new in
            if let new { browser.start(at: new) }
        }
        .inspectorColumnWidth(
            min: ColumnWidths.panel.lowerBound, ideal: ColumnWidths.panelDefault, max: ColumnWidths.panel.upperBound
        )
    }
}

/// The sidebar's button, at the start of a Mac's header line after the traffic lights. Only the button: the room up to the sidebar's
/// edge is the tabs' (`WorkspaceHeaderToolbar`), so that when it changes the tabs move and the button stays where it is. With the room
/// in this item, the toolbar placed the item anew as it grew and shrank, and the button rocked from side to side.
struct SidebarToggle: View {
    let graph: AppGraph

    var body: some View {
        Button {
            withAnimation(.snappy) { graph.sidebarShown.toggle() }
        } label: {
            Label { Text(verbatim: L10n.text("sidebar.toggle")) } icon: { Image(systemName: "sidebar.left") }
                .labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .frame(width: 28)
        .help(L10n.text("sidebar.toggle"))
        .nyaRecordsFrame("sidebar.toggle")
        .accessibilityIdentifier("sidebar.toggle")
    }
}

/// The sidebar's button as a toolbar item, without the glass macOS 26 puts behind an item, which filled the item as one block. Chosen in a view builder, since an availability check in a toolbar's builder does
/// not link in Release.
struct SidebarToggleItem: ViewModifier {
    let graph: AppGraph

    func body(content: Content) -> some View {
        if #available(macOS 26.0, iOS 26.0, *) {
            content.toolbar {
                ToolbarItem(placement: .navigation) { SidebarToggle(graph: graph) }
                    .sharedBackgroundVisibility(.hidden)
            }
        } else {
            content.toolbar { ToolbarItem(placement: .navigation) { SidebarToggle(graph: graph) } }
        }
    }
}

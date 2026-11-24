import DesignSystem
import FeatureHosts
import FeatureKeys
import FeatureNotifications
import FeatureTerminal
import FeatureWorkspace
import Navigation
import SwiftUI

/// A page of Settings, as the Settings app has them: a row in the sidebar, each with its icon on a tile of colour.
enum SettingsPage: String, CaseIterable, Hashable {
    case machines, keys, terminal, sidebar, notifications, cloud, about

    var title: String {
        switch self {
        case .machines: L10n.text("settings.machines")
        case .keys: L10n.text("settings.keys")
        case .terminal: L10n.text("settings.page.terminal")
        case .sidebar: L10n.text("settings.page.sidebar")
        case .notifications: L10n.text("settings.page.notifications")
        case .cloud: L10n.text("settings.page.cloud")
        case .about: L10n.text("settings.page.about")
        }
    }

    var symbol: String {
        switch self {
        case .machines: "server.rack"
        case .keys: "key.fill"
        case .terminal: "apple.terminal.fill"
        case .sidebar: "sidebar.left"
        case .notifications: "bell.badge.fill"
        case .cloud: "icloud.fill"
        case .about: "info"
        }
    }

    var tile: Color {
        switch self {
        case .machines: .blue
        case .keys: .gray
        case .terminal: Color(white: 0.2)
        case .sidebar: .indigo
        case .notifications: .red
        case .cloud: .cyan
        case .about: .gray
        }
    }

    /// The page a route from elsewhere shows on: a host's on Machines, a key's on Keys.
    static func page(for route: AppRoute?) -> SettingsPage? {
        switch route {
        case .host: .machines
        case .key: .keys
        case .preferences: .terminal
        default: nil
        }
    }
}

/// Settings, laid out as the Settings app is on each platform: a sidebar of pages that always shows, and the chosen page beside it.
/// Machines and keys are a list each, whose rows push their own page in the same column, with a back button, as System Settings'
/// do. On a phone the columns are a stack. A Mac's Settings window, and a sheet over the window on iOS.
struct SettingsView: View {
    let graph: AppGraph
    @State private var page: SettingsPage?
    @Environment(\.dismiss) private var dismiss

    init(graph: AppGraph) {
        self.graph = graph
        _page = State(initialValue: SettingsPage.page(for: graph.settings.route))
    }

    var body: some View {
        CompactWidthReader { isCompact in
            NavigationSplitView(columnVisibility: .constant(.all)) {
                sidebar.modifier(SettingsSidebarTint())
            } detail: {
                detail.toolbar { backItem }.tint(Palette.linkText)
            }
            // Where there is room for both columns the first page is shown, as in the Settings app. On the width as it settles, not
            // on appearing: an iPad's sheet first lays out compact, and Settings opened with nothing beside its list.
            .onChange(of: isCompact, initial: true) { _, isCompact in
                if page == nil, !isCompact { page = .machines }
            }
        }
        .modifier(SettingsWindowSize())
        .hostsPresentations(model: graph.hosts, on: .settings)
        .keysPresentations(model: graph.keys)
        .onChange(of: graph.settings.route) { _, route in
            if let shown = SettingsPage.page(for: route) { page = shown }
        }
        // Another page leaves what was open on the last one.
        .onChange(of: page) { _, page in
            if SettingsPage.page(for: graph.settings.route) != page { graph.settings.route = nil }
        }
        #if DEBUG
        .onChange(of: graph.automationSettingsPage) { _, asked in
            if let asked { page = asked }
        }
        #endif
    }

    private var sidebar: some View {
        List(selection: $page) {
            Section {
                row(.machines, detail: String(graph.catalog.hosts.count))
                row(.keys, detail: String(graph.keys.keys.count))
            }
            Section {
                row(.terminal)
                row(.sidebar)
                // A Mac's alone: the app that posts them gives the graph its notifier.
                if graph.notices != nil { row(.notifications) }
                row(.cloud, detail: cloudDetail)
            }
            Section {
                row(.about)
            }
        }
        .nyaSettingsSidebar()
        .accessibilityIdentifier("settings.list")
        .nyaRecordsFrame("settings.list")
        .navigationTitle(L10n.text("settings.title"))
        .modifier(SettingsSidebarWidth())
        // The sidebar stays, as the Settings app's does: there is nothing to make room for.
        .toolbar(removing: .sidebarToggle)
        .toolbar {
            // A Mac's Settings is a window, closed as one.
            if !PlatformTraits.isMac {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("settings.done")) { dismiss() }
                        .accessibilityIdentifier("settings.done")
                }
            }
        }
    }

    /// A Mac's back button, from a machine's or a key's page to its list, beside the page's title, as System Settings has it: always
    /// there, and greyed out where there is nothing to go back to. A toolbar with an item is taller than one without, and the
    /// sidebar's first row moved up on the pages that had it.
    @ToolbarContentBuilder private var backItem: some ToolbarContent {
        if PlatformTraits.isMac {
            ToolbarItem(placement: .navigation) {
                Button {
                    graph.settings.route = nil
                } label: {
                    Label { Text(verbatim: L10n.text("settings.back")) } icon: { Image(systemName: "chevron.left") }
                }
                .disabled(!isOnSettingsDetail)
                .help(L10n.text("settings.back"))
                .accessibilityIdentifier("settings.back")
            }
        }
    }

    /// Whether the page beside the sidebar is a machine's or a key's, in its list's place.
    private var isOnSettingsDetail: Bool {
        switch page {
        case .machines: graph.settings.selectedMachine.flatMap { graph.catalog.host(id: $0) } != nil
        case .keys: graph.settings.selectedKey.map { id in graph.keys.keys.contains { $0.id == id } } ?? false
        default: false
        }
    }

    private func row(_ page: SettingsPage, detail: String? = nil) -> some View {
        SettingsPageLabel(page: page, detail: detail)
            .tag(page)
            // One element: the identifier also landed on the icon, which XCUITest found first and could not press.
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("settings.page.\(page.rawValue)")
            .nyaRecordsFrame("settings.row.\(page.rawValue)")
    }

    private var cloudDetail: String? {
        guard graph.cloud.isAvailable else { return nil }
        return graph.cloud.isEnabled ? L10n.text("cloud.detail.on") : L10n.text("cloud.detail.off")
    }

    @ViewBuilder private var detail: some View {
        switch page {
        case .machines:
            NavigationStack(path: path(for: .machines)) {
                if PlatformTraits.isMac, let id = graph.settings.selectedMachine,
                   let host = graph.catalog.host(id: id) {
                    HostDetailView(model: graph.hosts, host: host).id(host.id)
                } else {
                    HostsSettingsPage(model: graph.hosts)
                }
            }
        case .keys:
            NavigationStack(path: path(for: .keys)) {
                if PlatformTraits.isMac, let id = graph.settings.selectedKey,
                   let key = graph.keys.keys.first(where: { $0.id == id }) {
                    KeyDetailView(model: graph.keys, key: key).id(key.id)
                } else {
                    KeysSettingsPage(model: graph.keys)
                }
            }
        case .terminal:
            form(.terminal) { TerminalSettingsSection(hub: graph.terminals) }
        case .sidebar:
            form(.sidebar) { SidebarSettingsSection() }
        case .notifications:
            if let notices = graph.notices {
                form(.notifications) { NotificationSettingsSection(notifier: notices) }
            }
        case .cloud:
            form(.cloud) { CloudSettingsSection(cloud: graph.cloud) }
        case .about:
            form(.about) {
                AboutSettingsSection()
                StorageSettingsSection(graph: graph)
                AcknowledgementsSection()
            }
        case nil:
            EmptyView()
        }
    }

    private func form(_ page: SettingsPage, @ViewBuilder sections: () -> some View) -> some View {
        NavigationStack {
            Form { sections() }
                .nyaForm()
                .navigationTitle(page.title)
                .nyaDetailTitle()
                .accessibilityIdentifier("settings.\(page.rawValue)")
        }
    }

    /// A list page's stack is Settings' selection: the host or key it shows, pushed over the list, and popping clears it. A Mac
    /// shows it in the list's place instead, with the toolbar's back button, as System Settings does: a push there grew the window
    /// and moved the sidebar.
    private func path(for page: SettingsPage) -> Binding<[AppRoute]> {
        Binding(
            get: {
                guard !PlatformTraits.isMac, let route = graph.settings.route, route != .preferences,
                      SettingsPage.page(for: route) == page else { return [] }
                return [route]
            },
            set: { graph.settings.route = $0.last }
        )
    }
}

/// The sidebar's width: System Settings' on a Mac, which does not change, and room for a page's name and count on iOS. On a Mac the
/// column's width alone was not kept to, and it came out at 148 points: the list's own minimum holds it.
private struct SettingsSidebarWidth: ViewModifier {
    func body(content: Content) -> some View {
        if PlatformTraits.isMac {
            content.frame(minWidth: 215).navigationSplitViewColumnWidth(215)
        } else {
            content.navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 320)
        }
    }
}

/// The selection in the sidebar: the system's accent on a Mac, which a person chooses, as System Settings' and every Mac sidebar's
/// is. The app's link colour there came out darker than the glass around it. The pages keep the app's colour for their controls.
private struct SettingsSidebarTint: ViewModifier {
    func body(content: Content) -> some View {
        if PlatformTraits.isMac {
            content
        } else {
            content.tint(Palette.linkText)
        }
    }
}

/// A Mac's Settings window as System Settings' is: one size whatever the page, which a person can make larger, and tall enough for a
/// machine's page, so that opening one does not grow the window. An iOS sheet sizes itself.
private struct SettingsWindowSize: ViewModifier {
    func body(content: Content) -> some View {
        if PlatformTraits.isMac {
            content.frame(minWidth: 760, idealWidth: 760, minHeight: 580, idealHeight: 580)
        } else {
            content
        }
    }
}

/// A page's row in the sidebar: its icon in white on a tile of its colour, its name, and what it holds at the end.
private struct SettingsPageLabel: View {
    let page: SettingsPage
    let detail: String?
    /// System Settings' small tiles on a Mac, the Settings app's on iOS.
    @ScaledMetric(relativeTo: .body) private var tile: CGFloat = PlatformTraits.isMac ? 20 : 29

    var body: some View {
        HStack(spacing: PlatformTraits.isMac ? Spacing.medium : Spacing.medium + 4) {
            Image(systemName: page.symbol)
                .font(.system(size: tile * 0.52, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: tile, height: tile)
                .background(page.tile.gradient, in: RoundedRectangle(cornerRadius: tile * 0.24, style: .continuous))
                .accessibilityHidden(true)
            Text(verbatim: page.title)
            Spacer(minLength: Spacing.small)
            if let detail {
                Text(verbatim: detail).foregroundStyle(.secondary).monospacedDigit()
            }
        }
    }
}

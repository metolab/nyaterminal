import DesignSystem
import FeatureHosts
import FeatureKeys
import FeatureTerminal
import Navigation
import FeatureWorkspace
import SwiftUI

/// Settings: how each machine is reached, the keys for it, and the terminal. The Mac's Settings window and a sheet on iOS. It has
/// a selection of its own, `AppGraph.settings`, so choosing here leaves the main window as it was.
public struct SettingsRootView: View {
    private let graph: AppGraph
    @Environment(\.dismiss) private var dismiss

    public init(graph: AppGraph) {
        self.graph = graph
    }

    public var body: some View {
        Group {
            if PlatformTraits.isMac {
                MacSettingsView(graph: graph)
                    .hostsPresentations(model: graph.hosts, on: .settings)
                    .keysPresentations(model: graph.keys)
                    .tint(Palette.linkText)
            } else {
                sheet
            }
        }
        // The Mac's Settings window can be the first one shown, before the main window has started anything. Starting is once.
        .task { await graph.start() }
    }

    /// iOS: a list of everything in a sheet, pushing each page.
    private var sheet: some View {
        @Bindable var settings = graph.settings
        return NavigationSplitView {
            List(selection: $settings.route) {
                HostsSettingsSection(model: graph.hosts)
                KeysSettingsSection(model: graph.keys)
                Section {
                    Label {
                        Text(verbatim: L10n.text("settings.general"))
                    } icon: {
                        Image(systemName: "gearshape")
                    }
                    .tag(AppRoute.preferences)
                    // One element: the identifier also landed on the icon, which XCUITest found first and could not press.
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityIdentifier("settings.general")
                }
            }
            .nyaSidebarList()
            .accessibilityIdentifier("settings.list")
            .navigationTitle(L10n.text("settings.title"))
            .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 320)
            .toolbar {
                if !PlatformTraits.isMac {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L10n.text("settings.done")) { dismiss() }
                            .accessibilityIdentifier("settings.done")
                    }
                }
            }
        } detail: {
            detail
        }
        .tint(Palette.linkText)
        .hostsPresentations(model: graph.hosts, on: .settings)
        .keysPresentations(model: graph.keys)
    }

    @ViewBuilder private var detail: some View {
        if let host = graph.hosts.selectedHost {
            NavigationStack {
                HostDetailView(model: graph.hosts, host: host).id(host.id)
            }
        } else if let key = graph.keys.selectedKey {
            NavigationStack {
                KeyDetailView(model: graph.keys, key: key).id(key.id)
            }
        } else {
            NavigationStack {
                GeneralSettingsView(graph: graph)
            }
        }
    }
}

/// The sidebar, the terminal, and facts about this build and where it keeps things.
struct GeneralSettingsView: View {
    let graph: AppGraph

    var body: some View {
        Form {
            SidebarSettingsSection()
            TerminalSettingsSection(hub: graph.terminals)
            Section(L10n.text("settings.storage")) {
                LabeledContent {
                    Text(verbatim: graph.secrets.kind == .developmentFile
                        ? L10n.text("info.secrets.development") : L10n.text("info.secrets.keychain"))
                    .accessibilityIdentifier("info.secrets")
                } label: {
                    Text(verbatim: L10n.text("info.secrets"))
                        .accessibilityIdentifier("info.secrets.label")
                }
                LabeledContent {
                    Text(verbatim: graph.dataDirectory.path)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("info.dataDirectory")
                } label: {
                    Text(verbatim: L10n.text("info.dataDirectory"))
                        .accessibilityIdentifier("info.dataDirectory.label")
                }
            }
        }
        .nyaForm()
        .navigationTitle(L10n.text("settings.general"))
        .nyaDetailTitle()
        .accessibilityIdentifier("settings.window")
    }
}

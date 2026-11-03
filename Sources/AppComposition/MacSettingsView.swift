import DesignSystem
import FeatureHosts
import FeatureKeys
import Navigation
import SwiftUI

/// The Mac's Settings window, as a Mac's are: tabs in the toolbar, and in each a grouped form, with a list beside it where there is a
/// list of things, add and remove under the list. iOS has `SettingsRootView`'s sheet instead.
struct MacSettingsView: View {
    let graph: AppGraph
    @State private var tab = SettingsTab.machines

    enum SettingsTab: Hashable {
        case machines, keys, general
    }

    var body: some View {
        TabView(selection: $tab) {
            ListDetailPane(
                list: { HostRows(model: graph.hosts) },
                add: { AddButton(label: L10n.text("settings.addMachine"), id: "hosts.add") { graph.hosts.beginAdd() } },
                remove: graph.hosts.selectedHost.map { host in { graph.hosts.requestDelete(host) } },
                detail: { machineDetail },
                selection: graph.settings
            )
            .tabItem { Label(L10n.text("settings.machines"), systemImage: "server.rack") }
            .tag(SettingsTab.machines)
            ListDetailPane(
                list: { KeyRows(model: graph.keys) },
                add: { KeysAddMenu(model: graph.keys) },
                remove: graph.keys.selectedKey.map { key in { graph.keys.requestDelete(key) } },
                detail: { keyDetail },
                selection: graph.settings
            )
            .tabItem { Label(L10n.text("settings.keys"), systemImage: "key") }
            .tag(SettingsTab.keys)
            GeneralSettingsView(graph: graph)
                .tabItem { Label(L10n.text("settings.general"), systemImage: "gearshape") }
                .tag(SettingsTab.general)
        }
        .frame(width: 760, height: 540)
        .onAppear { follow(graph.settings.route) }
        .onChange(of: graph.settings.route) { _, route in follow(route) }
    }

    /// A host or key asked for from elsewhere shows on its tab.
    private func follow(_ route: AppRoute?) {
        switch route {
        case .host: tab = .machines
        case .key: tab = .keys
        case .preferences: tab = .general
        default: break
        }
    }

    @ViewBuilder private var machineDetail: some View {
        if let host = graph.hosts.selectedHost {
            HostDetailView(model: graph.hosts, host: host).id(host.id)
        } else {
            ContentUnavailableView(L10n.text("settings.noMachine"), systemImage: "server.rack")
        }
    }

    @ViewBuilder private var keyDetail: some View {
        if let key = graph.keys.selectedKey {
            KeyDetailView(model: graph.keys, key: key).id(key.id)
        } else {
            ContentUnavailableView(L10n.text("settings.noKey"), systemImage: "key")
        }
    }
}

/// A list on the left with add and remove under it, as in System Settings, and what is selected on the right.
private struct ListDetailPane<Rows: View, Add: View, Detail: View>: View {
    @ViewBuilder let list: () -> Rows
    @ViewBuilder let add: () -> Add
    /// `nil` when nothing is selected, which disables the button.
    let remove: (() -> Void)?
    @ViewBuilder let detail: () -> Detail
    @Bindable var selection: SelectionStore

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(selection: $selection.route) { list() }
                    .listStyle(.inset)
                    .accessibilityIdentifier("settings.list")
                Divider()
                // Each control in a cell of the same size, so that a plus that is a menu sits where a plus that is a button does.
                HStack(spacing: 0) {
                    add().frame(width: ListEditCell.width, height: ListEditCell.height)
                    Divider().frame(height: 16)
                    Button {
                        remove?()
                    } label: {
                        ListEditCell(symbol: "minus")
                    }
                    .frame(width: ListEditCell.width, height: ListEditCell.height)
                    .disabled(remove == nil)
                    .accessibilityLabel(Text(verbatim: L10n.text("settings.remove")))
                    .accessibilityIdentifier("settings.remove")
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(Spacing.small)
            }
            .frame(width: 240)
            Divider()
            detail().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// One of the add and remove controls under a list.
private struct ListEditCell: View {
    static let width: CGFloat = 26
    static let height: CGFloat = 22
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .medium))
            .frame(width: Self.width, height: Self.height)
            .contentShape(Rectangle())
    }
}

private struct AddButton: View {
    let label: String
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ListEditCell(symbol: "plus")
        }
        .help(label)
        .accessibilityLabel(Text(verbatim: label))
        .accessibilityIdentifier(id)
    }
}

/// A key is generated or imported.
private struct KeysAddMenu: View {
    let model: KeysModel

    var body: some View {
        Menu {
            Button(L10n.text("settings.generateKey")) { model.beginGenerate() }
                .accessibilityIdentifier("keys.generate")
            Button(L10n.text("settings.importKey")) { model.beginImport() }
                .accessibilityIdentifier("keys.import")
        } label: {
            ListEditCell(symbol: "plus")
        }
        // Drawn as the plain button beside it is: a borderless menu pads its label, which moved it off the plus on the other tab.
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .menuIndicator(.hidden)
        .accessibilityLabel(Text(verbatim: L10n.text("settings.addKey")))
        .accessibilityIdentifier("keys.add")
    }
}

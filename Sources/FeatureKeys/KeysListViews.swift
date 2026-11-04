import DesignSystem
import Navigation
import SwiftUI
import Vault

/// Settings › Keys: every key, each a link to its own page, and the menu that generates or imports one. The page it links to is
/// pushed onto Settings' detail column, whose path is Settings' selection.
public struct KeysSettingsPage: View {
    private let model: KeysModel

    public init(model: KeysModel) {
        self.model = model
    }

    public var body: some View {
        // A grouped form on both: System Settings' list of things on a Mac, cards of rows on iOS.
        Form {
            Section {
                if model.keys.isEmpty {
                    Text(verbatim: L10n.text("list.empty"))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("keys.empty")
                }
                ForEach(model.keys) { key in
                    NavigationLink(value: AppRoute.key(key.id)) {
                        KeyRow(key: key, model: model)
                    }
                    .modifier(KeyRowActions(key: key, model: model))
                }
            } footer: {
                // Under the list on a Mac, as `HostsSettingsPage` explains.
                if PlatformTraits.isMac {
                    HStack {
                        Spacer()
                        addMenu { Text(verbatim: L10n.text("list.add")) }
                            .fixedSize()
                            .nyaRecordsFrame("keys.add")
                    }
                }
            }
        }
        .nyaForm()
        .accessibilityIdentifier("keys.list")
        .navigationTitle(L10n.text("list.title"))
        .nyaDetailTitle()
        .toolbar {
            if !PlatformTraits.isMac {
                ToolbarItem(placement: .primaryAction) {
                    addMenu {
                        Label { Text(verbatim: L10n.text("list.add")) } icon: { Image(systemName: "plus") }
                    }
                    .help(L10n.text("list.add"))
                }
            }
        }
        .navigationDestination(for: AppRoute.self) { route in
            if case .key(let id) = route, let key = model.keys.first(where: { $0.id == id }) {
                KeyDetailView(model: model, key: key).id(key.id)
            }
        }
    }

    private func addMenu(@ViewBuilder label: () -> some View) -> some View {
        Menu {
            Button(L10n.text("list.generate")) { model.beginGenerate() }
                .accessibilityIdentifier("keys.generate")
            Button(L10n.text("list.import")) { model.beginImport() }
                .accessibilityIdentifier("keys.import")
        } label: {
            label()
        }
        .accessibilityIdentifier("keys.add")
    }
}

struct KeyRow: View {
    let key: KeyMetadata
    let model: KeysModel

    var body: some View {
        TwoLineRow(title: key.name, subtitle: subtitle) {
            let used = model.hostsUsing(key).count
            if used > 0 { Tag(String(used)) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: key.name))
        .accessibilityValue(Text(verbatim: subtitle))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("keys.row.\(key.name)")
    }

    private var subtitle: String {
        "\(key.typeName) · \(key.fingerprint.prefix(16))…"
    }
}

/// A key's row's menu and swipe, on the row itself: inside a link they would be on its label, where a swipe does nothing.
struct KeyRowActions: ViewModifier {
    let key: KeyMetadata
    let model: KeysModel

    func body(content: Content) -> some View {
        content
            .contextMenu {
                Button(L10n.text("action.rename")) { model.beginRename(key) }
                    .accessibilityIdentifier("keys.menu.rename")
                Button(L10n.text("action.install")) { model.beginInstall(key) }
                    .accessibilityIdentifier("keys.menu.install")
                Divider()
                Button(L10n.text("action.delete"), role: .destructive) { model.requestDelete(key) }
                    .accessibilityIdentifier("keys.menu.delete")
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                DestructiveSwipeButton(L10n.text("action.delete"), identifier: "keys.swipe.delete") {
                    model.requestDelete(key)
                }
            }
    }
}

public extension View {
    /// The sheets and dialogs of the keys feature, for attaching at the root of a window.
    func keysPresentations(model: KeysModel) -> some View {
        modifier(KeysPresentations(model: model))
    }
}

struct KeysPresentations: ViewModifier {
    @Bindable var model: KeysModel

    func body(content: Content) -> some View {
        content
            .sheet(item: $model.generateForm) { KeyGenerateSheet(model: $0) }
            .sheet(item: $model.importForm) { KeyImportSheet(model: $0) }
            .sheet(item: $model.renameForm) { KeyRenameSheet(model: $0) }
            .sheet(item: $model.installForm) { KeyInstallSheet(model: $0) }
            .confirmationDialog(
                deletionTitle,
                isPresented: Binding(
                    get: { model.pendingDeletion != nil },
                    set: { if !$0 { model.pendingDeletion = nil } }
                ),
                titleVisibility: .visible,
                presenting: model.pendingDeletion
            ) { key in
                Button(L10n.text("action.delete"), role: .destructive) {
                    Task { await model.delete(key) }
                }
                .accessibilityIdentifier("keys.delete.confirm")
                Button(L10n.text("common.cancel"), role: .cancel) { model.pendingDeletion = nil }
                    .accessibilityIdentifier("keys.delete.cancel")
            } message: { _ in
                Text(verbatim: deletionMessage)
            }
            .alert(item: $model.alert) { alert in
                Alert(title: Text(verbatim: alert.title), message: Text(verbatim: alert.message))
            }
    }

    private var deletionTitle: String {
        let name = model.pendingDeletion?.name ?? ""
        return L10n.text("delete.title \(name)")
    }

    private var deletionMessage: String {
        guard let key = model.pendingDeletion else { return "" }
        let users = model.hostsUsing(key).map(\.name)
        if users.isEmpty { return L10n.text("delete.message.unused") }
        let names = users.joined(separator: ", ")
        return L10n.text("delete.message.used \(names)")
    }
}

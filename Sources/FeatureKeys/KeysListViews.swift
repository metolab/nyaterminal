import DesignSystem
import Navigation
import SwiftUI
import Vault

/// The keys in iOS's Settings list. Rows are tagged with their `AppRoute`.
public struct KeysSettingsSection: View {
    private let model: KeysModel

    public init(model: KeysModel) {
        self.model = model
    }

    public var body: some View {
        Section {
            if model.keys.isEmpty {
                Text(verbatim: L10n.text("list.empty"))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("keys.empty")
            }
            ForEach(model.keys) { key in
                KeyRow(key: key, model: model)
                    .tag(AppRoute.key(key.id))
            }
        } header: {
            SidebarHeader(title: L10n.text("list.title")) {
                SidebarAddMenu(label: L10n.text("list.add"), identifier: "keys.add") {
                    Button(L10n.text("list.generate")) { model.beginGenerate() }
                        .accessibilityIdentifier("keys.generate")
                    Button(L10n.text("list.import")) { model.beginImport() }
                        .accessibilityIdentifier("keys.import")
                }
            }
        }
    }
}

/// The keys as rows and nothing else, for a list that brings its own add and remove buttons, as a Mac's Settings does.
public struct KeyRows: View {
    private let model: KeysModel

    public init(model: KeysModel) {
        self.model = model
    }

    public var body: some View {
        ForEach(model.keys) { key in
            KeyRow(key: key, model: model).tag(AppRoute.key(key.id))
        }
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

    private var subtitle: String {
        "\(key.typeName) · \(key.fingerprint.prefix(16))…"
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

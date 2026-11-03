import DesignSystem
import Navigation
import SwiftUI
import Vault

/// One key: its public half, what uses it, and what can be done with it.
public struct KeyDetailView: View {
    private let model: KeysModel
    private let key: KeyMetadata

    public init(model: KeysModel, key: KeyMetadata) {
        self.model = model
        self.key = key
    }

    public var body: some View {
        Form {
            Section(L10n.text("detail.section.public")) {
                CodeBlock(
                    key.publicKeyLine, accessibilityName: L10n.text("detail.publicKey"),
                    identifier: "key.publicKey"
                )
                CopyButton(
                    text: key.publicKeyLine, label: L10n.text("detail.copyPublic"), identifier: "key.copyPublic"
                )
                Button(L10n.text("action.install")) { model.beginInstall(key) }
                    .accessibilityIdentifier("key.install")
            }
            Section(L10n.text("detail.section.about")) {
                row(L10n.text("detail.type"), key.typeName, id: "key.type")
                row(L10n.text("detail.fingerprint"), key.fingerprint, id: "key.fingerprint")
                row(
                    L10n.text("detail.created"),
                    key.createdAt.formatted(date: .abbreviated, time: .shortened),
                    id: "key.created"
                )
            }
            usersSection
            if PlatformTraits.isMac { actionsSection }
        }
        .nyaForm()
        .navigationTitle(key.name)
        .nyaDetailTitle()
        // On iOS in the navigation bar. A Mac's Settings window has no place for them in its toolbar, which holds its tabs.
        .toolbar {
            if !PlatformTraits.isMac {
                ToolbarItem { renameButton }
                ToolbarItem { deleteButton }
            }
        }
        .accessibilityIdentifier("key.detail")
    }

    private var renameButton: some View {
        Button(L10n.text("action.rename")) { model.beginRename(key) }
            .accessibilityIdentifier("key.rename")
    }

    private var deleteButton: some View {
        Button(L10n.text("action.delete"), role: .destructive) { model.requestDelete(key) }
            .accessibilityIdentifier("key.delete")
    }

    private var actionsSection: some View {
        Section {
            HStack {
                deleteButton
                Spacer()
                renameButton
            }
        }
    }

    private func row(_ label: String, _ value: String, id: String) -> some View {
        LabeledContent {
            Text(verbatim: value).textSelection(.enabled).accessibilityIdentifier(id)
        } label: {
            Text(verbatim: label)
        }
    }

    private var usersSection: some View {
        Section(L10n.text("detail.section.usedBy")) {
            let hosts = model.hostsUsing(key)
            if hosts.isEmpty {
                Text(verbatim: L10n.text("detail.usedBy.none"))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("key.usedBy.none")
            }
            ForEach(hosts) { host in
                Button(host.name) { model.selection.route = .host(host.id) }
                    .accessibilityIdentifier("key.usedBy.\(host.name)")
            }
        }
    }
}

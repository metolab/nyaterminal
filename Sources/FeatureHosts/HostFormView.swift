import DesignSystem
import Domain
import SwiftUI
import Vault

/// The add and edit form.
public struct HostFormView: View {
    @Bindable private var model: HostFormModel

    public init(model: HostFormModel) {
        self.model = model
    }

    public var body: some View {
        NavigationStack {
            Form {
                generalSection
                if !model.draft.isLocal {
                    connectionSection
                    authenticationSection
                }
                herdrSection
                if !model.draft.isLocal {
                    HostFormProxySection(model: model)
                    HostFormKeepaliveSection(model: model)
                }
                deviceSection
                ConnectionTestSection(test: model.test, onStart: { model.startTest() })
            }
            .nyaForm()
            .hostKeyDecisionSheet(test: model.test)
            .navigationTitle(model.isNew ? L10n.text("form.title.new") : L10n.text("form.title.edit"))
            .nyaDetailTitle()
            .toolbar { toolbarContent }
            .alert(
                L10n.text("form.failure"),
                isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } }),
                actions: { Button(L10n.text("common.ok"), role: .cancel) {} },
                message: { Text(verbatim: model.failure ?? "") }
            )
            .alert(L10n.text("form.deviceOnly.confirm.title"), isPresented: $model.asksToKeepOnDevice) {
                Button(L10n.text("form.deviceOnly.confirm.action")) { Task { await model.confirmKeepOnDevice() } }
                    .accessibilityIdentifier("hostForm.deviceOnly.confirm")
                Button(L10n.text("common.cancel"), role: .cancel) {}
            } message: {
                Text(verbatim: L10n.text("form.deviceOnly.confirm.message"))
            }
        }
        .nyaSheetSize(width: 560, height: 680)
        // A tap beside the sheet must not throw away what was typed.
        .interactiveDismissDisabled()
        .accessibilityIdentifier("hostForm")
    }

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(L10n.text("common.cancel")) { model.cancel() }
                .accessibilityIdentifier("hostForm.cancel")
        }
        ToolbarItem(placement: .confirmationAction) {
            Button(L10n.text("common.save")) { Task { await model.save() } }
                .disabled(model.isSaving)
                .accessibilityIdentifier("hostForm.save")
        }
    }

    private var generalSection: some View {
        Section(L10n.text("form.section.general")) {
            if model.canChooseKind {
                Picker(L10n.text("form.kind"), selection: $model.draft.isLocal) {
                    Text(L10n.text("form.kind.ssh")).tag(false)
                    Text(L10n.text("form.kind.local")).tag(true)
                }
                .accessibilityIdentifier("hostForm.kind")
            }
            ValidatedField(
                L10n.text("form.name"), text: $model.draft.name, prompt: L10n.text("form.name.prompt"),
                issue: model.visibleIssue(.name), identifier: "hostForm.name"
            )
        }
    }

    /// What this device does with the machine, and whether the others have it at all.
    private var deviceSection: some View {
        Section {
            Toggle(L10n.text("form.enabled"), isOn: $model.draft.enabled)
                .accessibilityIdentifier("hostForm.enabled")
            if !model.draft.isLocal {
                Toggle(L10n.text("form.deviceOnly"), isOn: $model.draft.deviceOnly)
                    .accessibilityIdentifier("hostForm.deviceOnly")
            }
        } header: {
            Text(verbatim: L10n.text("form.section.device"))
        } footer: {
            Text(verbatim: model.draft.isLocal
                ? L10n.text("form.device.localFooter") : L10n.text("form.deviceOnly.footer"))
        }
    }

    private var connectionSection: some View {
        Section(L10n.text("form.section.connection")) {
            ValidatedField(
                L10n.text("form.address"), text: $model.draft.address, prompt: L10n.text("form.address.prompt"),
                issue: model.visibleIssue(.address), identifier: "hostForm.address"
            )
            .nyaPlainEntry()
            ValidatedField(
                L10n.text("form.port"), text: $model.draft.portText, prompt: "22",
                issue: model.visibleIssue(.port), identifier: "hostForm.port"
            )
            .nyaNumberEntry()
            ValidatedField(
                L10n.text("form.user"), text: $model.draft.user, prompt: L10n.text("form.user.prompt"),
                issue: model.visibleIssue(.user), identifier: "hostForm.user"
            )
            .nyaPlainEntry()
        }
    }

    private var authenticationSection: some View {
        Section(L10n.text("form.section.auth")) {
            Picker(L10n.text("form.auth.method"), selection: $model.draft.authKind) {
                Text(L10n.text("form.auth.key")).tag(HostAuthKind.key)
                Text(L10n.text("form.auth.password")).tag(HostAuthKind.password)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("hostForm.authKind")
            if model.draft.authKind == .key {
                keyRows
            } else {
                ValidatedSecureField(
                    L10n.text("form.password"), text: $model.draft.password,
                    prompt: model.draft.hasStoredPassword ? L10n.text("form.password.keep") : "",
                    issue: model.visibleIssue(.password), identifier: "hostForm.password"
                )
            }
        }
    }

    @ViewBuilder private var keyRows: some View {
        Picker(L10n.text("form.key"), selection: $model.draft.keyID) {
            Text(L10n.text("form.key.none")).tag(UUID?.none)
            ForEach(model.availableKeys) { key in
                Text(verbatim: key.name).tag(UUID?.some(key.id))
            }
        }
        .accessibilityIdentifier("hostForm.key")
        if let issue = model.visibleIssue(.key) {
            FieldIssueText(issue: issue, identifier: "hostForm.key.issue")
        }
        Button(L10n.text("form.key.generate")) { Task { await model.generateKey() } }
            .disabled(model.isGeneratingKey)
            .accessibilityIdentifier("hostForm.key.generate")
        if let publicKey = model.selectedPublicKey {
            CopyButton(
                text: publicKey, label: L10n.text("form.key.copyPublic"), identifier: "hostForm.key.copyPublic"
            )
        }
    }

    private var herdrSection: some View {
        Section {
            ValidatedField(
                L10n.text("form.session"), text: $model.draft.herdrSession,
                prompt: L10n.text("form.session.prompt"),
                issue: model.visibleIssue(.session), identifier: "hostForm.session"
            )
            .nyaPlainEntry()
            if model.draft.isLocal {
                ValidatedField(
                    L10n.text("form.herdrPath"), text: $model.draft.herdrPath,
                    prompt: L10n.text("form.herdrPath.prompt"),
                    issue: model.visibleIssue(.herdrPath), identifier: "hostForm.herdrPath"
                )
                .nyaPlainEntry()
            }
        } header: {
            Text(verbatim: L10n.text("form.section.herdr"))
        } footer: {
            Text(verbatim: model.draft.isLocal
                ? L10n.text("form.session.footer.local") : L10n.text("form.session.footer"))
        }
    }
}

struct HostFormProxySection: View {
    @Bindable var model: HostFormModel

    var body: some View {
        Section(L10n.text("form.section.proxy")) {
            Toggle(L10n.text("form.proxy.enabled"), isOn: $model.draft.socksEnabled)
                .accessibilityIdentifier("hostForm.proxy.enabled")
            if model.draft.socksEnabled {
                ValidatedField(
                    L10n.text("form.proxy.host"), text: $model.draft.socksHost, prompt: "",
                    issue: model.visibleIssue(.socksHost), identifier: "hostForm.proxy.host"
                )
                .nyaPlainEntry()
                ValidatedField(
                    L10n.text("form.port"), text: $model.draft.socksPortText, prompt: "1080",
                    issue: model.visibleIssue(.socksPort), identifier: "hostForm.proxy.port"
                )
                .nyaNumberEntry()
                ValidatedField(
                    L10n.text("form.proxy.user"), text: $model.draft.socksUser,
                    prompt: L10n.text("form.optional"),
                    issue: model.visibleIssue(.socksUser), identifier: "hostForm.proxy.user"
                )
                .nyaPlainEntry()
                ValidatedSecureField(
                    L10n.text("form.proxy.password"), text: $model.draft.socksPassword,
                    prompt: model.draft.hasStoredSocksPassword
                        ? L10n.text("form.password.keep") : L10n.text("form.optional"),
                    issue: model.visibleIssue(.socksPassword), identifier: "hostForm.proxy.password"
                )
            }
        }
    }
}

struct HostFormKeepaliveSection: View {
    @Bindable var model: HostFormModel

    var body: some View {
        Section {
            Toggle(L10n.text("form.keepalive.enabled"), isOn: $model.draft.keepaliveEnabled)
                .accessibilityIdentifier("hostForm.keepalive.enabled")
            if model.draft.keepaliveEnabled {
                ValidatedField(
                    L10n.text("form.keepalive.interval"), text: $model.draft.keepaliveIntervalText, prompt: "15",
                    issue: model.visibleIssue(.keepaliveInterval), identifier: "hostForm.keepalive.interval"
                )
                .nyaNumberEntry()
                ValidatedField(
                    L10n.text("form.keepalive.missed"), text: $model.draft.keepaliveMissedText, prompt: "2",
                    issue: model.visibleIssue(.keepaliveMissed), identifier: "hostForm.keepalive.missed"
                )
                .nyaNumberEntry()
            }
        } header: {
            Text(verbatim: L10n.text("form.section.keepalive"))
        } footer: {
            Text(verbatim: L10n.text("form.keepalive.footer"))
        }
    }
}

struct FieldIssueText: View {
    let issue: HostFieldIssue
    let identifier: String

    var body: some View {
        Text(verbatim: issue.message)
            .font(Typeface.caption)
            .foregroundStyle(Palette.failure)
            .accessibilityIdentifier(identifier)
    }
}

/// A label, a field, and below them what is wrong with it. The label stays visible once the field
/// is filled, on every platform.
private struct FieldRow<Field: View>: View {
    let label: String
    let issue: HostFieldIssue?
    let identifier: String
    @ViewBuilder let field: Field

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            LabeledContent {
                field
                    .multilineTextAlignment(.trailing)
                    .labelsHidden()
                    .accessibilityLabel(Text(verbatim: label))
                    .accessibilityIdentifier(identifier)
            } label: {
                Text(verbatim: label)
            }
            if let issue {
                FieldIssueText(issue: issue, identifier: "\(identifier).issue")
            }
        }
    }
}

struct ValidatedField: View {
    private let label: String
    @Binding private var text: String
    private let prompt: String
    private let issue: HostFieldIssue?
    private let identifier: String

    init(
        _ label: String, text: Binding<String>, prompt: String, issue: HostFieldIssue?, identifier: String
    ) {
        self.label = label
        _text = text
        self.prompt = prompt
        self.issue = issue
        self.identifier = identifier
    }

    var body: some View {
        FieldRow(label: label, issue: issue, identifier: identifier) {
            TextField(text: $text, prompt: Text(verbatim: prompt)) { Text(verbatim: label) }
        }
    }
}

struct ValidatedSecureField: View {
    private let label: String
    @Binding private var text: String
    private let prompt: String
    private let issue: HostFieldIssue?
    private let identifier: String

    init(
        _ label: String, text: Binding<String>, prompt: String, issue: HostFieldIssue?, identifier: String
    ) {
        self.label = label
        _text = text
        self.prompt = prompt
        self.issue = issue
        self.identifier = identifier
    }

    var body: some View {
        FieldRow(label: label, issue: issue, identifier: identifier) {
            SecureField(text: $text, prompt: Text(verbatim: prompt)) { Text(verbatim: label) }
        }
    }
}

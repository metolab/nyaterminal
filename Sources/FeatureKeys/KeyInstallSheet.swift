import DesignSystem
import Domain
import HostLink
import SwiftUI

struct KeyInstallSheet: View {
    @Bindable var model: KeyInstallModel

    var body: some View {
        NavigationStack {
            Form {
                if model.hosts.isEmpty {
                    InlineNotice(severity: .info, title: L10n.text("install.noHosts"))
                        .accessibilityIdentifier("keyInstall.noHosts")
                } else {
                    hostSection
                    credentialSection
                    statusSection
                }
            }
            .nyaForm()
            .navigationTitle(L10n.text("install.title"))
            .nyaDetailTitle()
            .toolbar { toolbarContent }
        }
        .nyaSheetSize(width: 520, height: 460)
        .interactiveDismissDisabled(model.isWorking || !model.oneTimePassword.isEmpty)
        .sheet(item: $model.decision) { decision in
            KeyInstallDecisionView(
                decision: decision,
                onAccept: { Task { await model.acceptDecision() } },
                onReject: { model.rejectDecision() }
            )
        }
        .accessibilityIdentifier("keyInstall")
    }

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(L10n.text("install.close")) { model.close() }
                .accessibilityIdentifier("keyInstall.close")
        }
        ToolbarItem(placement: .confirmationAction) {
            Button(L10n.text("install.confirm")) { Task { await model.install() } }
                .disabled(model.isWorking || model.hosts.isEmpty)
                .accessibilityIdentifier("keyInstall.confirm")
        }
    }

    private var hostSection: some View {
        Section(L10n.text("install.section.host")) {
            Picker(L10n.text("install.host"), selection: $model.hostID) {
                ForEach(model.hosts) { host in
                    Text(verbatim: host.name).tag(MachineID?.some(host.id))
                }
            }
            .accessibilityIdentifier("keyInstall.host")
        }
    }

    private var credentialSection: some View {
        Section {
            Picker(L10n.text("install.credential"), selection: $model.credentialKind) {
                Text(L10n.text("install.credential.host")).tag(KeyInstallModel.CredentialKind.hostSettings)
                Text(L10n.text("install.credential.key")).tag(KeyInstallModel.CredentialKind.otherKey)
                Text(L10n.text("install.credential.password")).tag(KeyInstallModel.CredentialKind.oneTimePassword)
            }
            .accessibilityIdentifier("keyInstall.credential")
            credentialDetail
            if model.missingInput {
                Text(verbatim: L10n.text("install.missingInput"))
                    .font(Typeface.caption)
                    .foregroundStyle(Palette.failure)
                    .accessibilityIdentifier("keyInstall.missingInput")
            }
        } header: {
            Text(verbatim: L10n.text("install.section.credential"))
        } footer: {
            if model.credentialKind == .oneTimePassword {
                Text(verbatim: L10n.text("install.password.footer"))
            }
        }
    }

    @ViewBuilder private var credentialDetail: some View {
        switch model.credentialKind {
        case .hostSettings:
            EmptyView()
        case .otherKey:
            Picker(L10n.text("install.credential.key"), selection: $model.otherKeyID) {
                Text(L10n.text("install.key.none")).tag(UUID?.none)
                ForEach(model.otherKeys) { key in
                    Text(verbatim: key.name).tag(UUID?.some(key.id))
                }
            }
            .accessibilityIdentifier("keyInstall.otherKey")
        case .oneTimePassword:
            SecureField(text: $model.oneTimePassword) {
                Text(verbatim: L10n.text("install.password"))
            }
            .accessibilityIdentifier("keyInstall.password")
        }
    }

    @ViewBuilder private var statusSection: some View {
        switch model.status {
        case .idle:
            EmptyView()
        case .working:
            ProgressView(L10n.text("install.working"))
                .accessibilityIdentifier("keyInstall.working")
        case .succeeded(.presentWithOptions):
            InlineNotice(severity: .warning, title: L10n.text("install.presentWithOptions"))
                .accessibilityIdentifier("keyInstall.succeeded")
        case .succeeded(let outcome):
            InlineNotice(
                severity: .success,
                title: outcome == .added ? L10n.text("install.added") : L10n.text("install.alreadyPresent")
            )
            .accessibilityIdentifier("keyInstall.succeeded")
        case .failed(let error):
            let text = error.installText
            InlineNotice(severity: .failure, title: text.summary, message: text.detail)
                .accessibilityIdentifier("keyInstall.failed")
        }
    }
}

/// The same decision as the connection test's, reached from an installation.
struct KeyInstallDecisionView: View {
    let decision: KeyInstallModel.Decision
    let onAccept: () -> Void
    let onReject: () -> Void
    @State private var confirmedChange = false

    private var isChange: Bool { decision.expectedFingerprint != nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if isChange {
                        InlineNotice(severity: .failure, title: L10n.text("hostKey.changed.warning"))
                    }
                    let target = decision.target
                    Text(verbatim: L10n.text("hostKey.explanation \(target)"))
                }
                keysSection
                if isChange {
                    Toggle(L10n.text("hostKey.changed.acknowledge"), isOn: $confirmedChange)
                        .accessibilityIdentifier("hostKey.acknowledge")
                }
            }
            .nyaForm()
            .navigationTitle(L10n.text("hostKey.title"))
            .nyaDetailTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("hostKey.reject"), action: onReject)
                        .accessibilityIdentifier("hostKey.reject")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.text("hostKey.accept"), action: onAccept)
                        .disabled(isChange && !confirmedChange)
                        .accessibilityIdentifier("hostKey.accept")
                }
            }
        }
        .nyaSheetSize(width: 520, height: 400)
        .interactiveDismissDisabled()
    }

    private var keysSection: some View {
        Section {
            if let expected = decision.expectedFingerprint {
                FingerprintCard(
                    caption: L10n.text("hostKey.expected"), algorithm: "", fingerprint: expected,
                    identifier: "hostKey.expectedFingerprint"
                )
            }
            FingerprintCard(
                caption: L10n.text("hostKey.presented"), algorithm: decision.presented.algorithm,
                fingerprint: decision.presented.fingerprint, identifier: "hostKey.fingerprint"
            )
        }
    }
}

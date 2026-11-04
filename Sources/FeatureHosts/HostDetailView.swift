import DesignSystem
import Domain
import SwiftUI
import Vault

/// One host: its settings, its connection test, and its trusted key.
public struct HostDetailView: View {
    private let model: HostsModel
    private let host: Domain.Host
    @State private var knownHost: KnownHost?

    public init(model: HostsModel, host: Domain.Host) {
        self.model = model
        self.host = host
    }

    public var body: some View {
        let test = model.connectionTest(for: host.id)
        Form {
            if model.isKeyMissing(host) {
                // A machine from iCloud whose key stays on the device it came from: nothing was deleted here.
                let title = host.syncsToCloud ? L10n.text("detail.keyMissing.synced") : L10n.text("detail.keyMissing")
                InlineNotice(severity: .warning, title: title)
                    .accessibilityIdentifier("host.keyMissing")
            }
            ConnectionTestSection(test: test, onStart: { test.start(host: host) })
            if host.isLocal {
                localSettingsSection
            } else {
                settingsSection
                knownHostSection
            }
            HostSidebarSection(model: model, host: host)
            if PlatformTraits.isMac { actionsSection }
        }
        .nyaForm()
        .hostKeyDecisionSheet(test: test)
        .navigationTitle(host.name)
        .nyaDetailTitle()
        // On iOS in the navigation bar. On a Mac at the foot of the page, as System Settings has a page's buttons.
        .toolbar {
            if !PlatformTraits.isMac {
                ToolbarItem { editButton }
                ToolbarItem { deleteButton }
            }
        }
        .task(id: "\(host.id.rawValue)\(test.outcome == .running)") {
            knownHost = await model.knownHost(for: host)
        }
        .accessibilityIdentifier("host.detail")
    }

    private var editButton: some View {
        Button(L10n.text("action.edit")) { model.beginEdit(host) }
            .accessibilityIdentifier("host.edit")
    }

    private var deleteButton: some View {
        Button(L10n.text("action.delete"), role: .destructive) { model.requestDelete(host) }
            .accessibilityIdentifier("host.delete")
    }

    private var actionsSection: some View {
        Section {
            HStack {
                deleteButton
                Spacer()
                editButton.keyboardShortcut(.defaultAction)
            }
        }
    }

    private var settingsSection: some View {
        Section(L10n.text("detail.section.settings")) {
            row(L10n.text("form.address"), host.address, id: "host.address")
            row(L10n.text("form.port"), String(host.port), id: "host.port")
            row(L10n.text("form.user"), host.user, id: "host.user")
            row(L10n.text("form.section.auth"), authSummary, id: "host.auth")
            row(L10n.text("form.session"), host.herdrSession ?? L10n.text("detail.session.default"), id: "host.session")
            row(L10n.text("form.section.proxy"), proxySummary, id: "host.proxy")
            row(L10n.text("form.section.keepalive"), keepaliveSummary, id: "host.keepalive")
            row(
                L10n.text("form.enabled"),
                host.enabled ? L10n.text("detail.yes") : L10n.text("detail.no"),
                id: "host.enabled"
            )
            row(
                L10n.text("form.deviceOnly"),
                host.syncsToCloud ? L10n.text("detail.no") : L10n.text("detail.yes"),
                id: "host.deviceOnly"
            )
        }
    }

    private var localSettingsSection: some View {
        Section(L10n.text("detail.section.settings")) {
            row(L10n.text("form.session"), host.herdrSession ?? L10n.text("detail.session.default"), id: "host.session")
            row(L10n.text("form.herdrPath"), host.herdrPath ?? L10n.text("form.herdrPath.prompt"), id: "host.herdrPath")
            row(
                L10n.text("form.enabled"),
                host.enabled ? L10n.text("detail.yes") : L10n.text("detail.no"),
                id: "host.enabled"
            )
        }
    }

    private func row(_ label: String, _ value: String, id: String) -> some View {
        LabeledContent {
            Text(verbatim: value).textSelection(.enabled).accessibilityIdentifier(id)
        } label: {
            Text(verbatim: label)
        }
    }

    private var authSummary: String {
        switch host.auth {
        case .privateKey:
            if let name = model.keyName(for: host) { return L10n.text("detail.auth.key \(name)") }
            return L10n.text("row.keyMissing")
        case .password:
            return L10n.text("form.auth.password")
        case .localAccount:
            return L10n.text("row.local.summary")
        }
    }

    private var proxySummary: String {
        guard let proxy = host.socks5 else { return L10n.text("detail.none") }
        let target = proxy.host.contains(":") ? "[\(proxy.host)]" : proxy.host
        let user = proxy.username.map { "\($0)@" } ?? ""
        return "\(user)\(target):\(proxy.port)"
    }

    private var keepaliveSummary: String {
        guard host.keepalive.intervalSeconds > 0 else { return L10n.text("detail.off") }
        let seconds = String(host.keepalive.intervalSeconds)
        let missed = String(host.keepalive.maxMissed)
        return L10n.text("detail.keepalive \(seconds) \(missed)")
    }

    @ViewBuilder private var knownHostSection: some View {
        Section(L10n.text("detail.section.hostKey")) {
            if let knownHost {
                FingerprintCard(
                    caption: L10n.text("detail.hostKey.trusted"), algorithm: knownHost.algorithm,
                    fingerprint: knownHost.fingerprint, identifier: "host.knownFingerprint"
                )
            } else {
                Text(verbatim: L10n.text("detail.hostKey.none"))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("host.noKnownKey")
            }
        }
    }
}

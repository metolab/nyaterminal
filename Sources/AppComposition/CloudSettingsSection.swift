import CloudSync
import SwiftUI

/// iCloud in Settings: its own page on iOS, part of the General tab on a Mac.
struct CloudSettingsSection: View {
    @Bindable var cloud: CloudSyncController

    var body: some View {
        Section {
            if cloud.isAvailable {
                Toggle(isOn: $cloud.isEnabled) { Text(verbatim: L10n.text("cloud.enabled")) }
                    .accessibilityIdentifier("settings.cloud.enabled")
                Toggle(isOn: $cloud.syncsSecrets) { Text(verbatim: L10n.text("cloud.secrets")) }
                    .disabled(!cloud.isEnabled)
                    .accessibilityIdentifier("settings.cloud.secrets")
                LabeledContent {
                    Text(verbatim: statusText).accessibilityIdentifier("settings.cloud.status")
                } label: {
                    Text(verbatim: L10n.text("cloud.status"))
                }
                Button {
                    cloud.syncByHand()
                } label: {
                    HStack {
                        Text(verbatim: L10n.text("cloud.syncNow"))
                        Spacer(minLength: 0)
                        if cloud.isSyncing { ProgressView().controlSize(.small) }
                    }
                    .contentShape(Rectangle())
                }
                .disabled(!cloud.isEnabled || cloud.isSyncing)
                .accessibilityIdentifier("settings.cloud.syncNow")
            } else {
                LabeledContent {
                    Text(verbatim: L10n.text("cloud.unavailable")).accessibilityIdentifier("settings.cloud.status")
                } label: {
                    Text(verbatim: L10n.text("cloud.enabled"))
                }
            }
        } header: {
            Text(verbatim: L10n.text("cloud.section"))
        } footer: {
            Text(verbatim: L10n.text("cloud.footer"))
        }
    }

    private var statusText: String {
        guard cloud.isEnabled else { return L10n.text("cloud.status.off") }
        switch cloud.status {
        case .off, .starting: return L10n.text("cloud.status.starting")
        case .syncing: return L10n.text("cloud.status.syncing")
        case .upToDate(let date):
            let time = date.formatted(date: .omitted, time: .shortened)
            return L10n.text("cloud.status.upToDate \(time)")
        case .noAccount: return L10n.text("cloud.status.noAccount")
        case .failed(let reason): return L10n.text("cloud.status.failed \(reason)")
        }
    }
}

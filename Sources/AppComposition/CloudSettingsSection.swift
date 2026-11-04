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
                if cloud.isEnabled, let summary = cloud.summary {
                    SyncSummaryRows(summary: summary)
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

/// What is in iCloud, under the status: machines, keys and trusted host keys, each as how many are there as they are here and how
/// many wait to go, and the machines kept on this device.
private struct SyncSummaryRows: View {
    let summary: SyncSummary

    var body: some View {
        row(L10n.text("cloud.summary.machines"), summary.machines, id: "machines")
        LabeledContent {
            Text(verbatim: Self.text(summary.keys))
        } label: {
            Text(verbatim: L10n.text("cloud.summary.keys"))
            // Without them a key on the other devices is its name, and a machine there that uses it says its key is missing.
            if !summary.includesSecrets, summary.keys.synced + summary.keys.waiting > 0 {
                Text(verbatim: L10n.text("cloud.summary.keys.namesOnly"))
            }
        }
        .accessibilityIdentifier("settings.cloud.summary.keys")
        row(L10n.text("cloud.summary.hostKeys"), summary.hostKeys, id: "hostKeys")
        if summary.machinesOnlyHere > 0 {
            LabeledContent {
                Text(verbatim: "\(summary.machinesOnlyHere)").monospacedDigit()
            } label: {
                Text(verbatim: L10n.text("cloud.summary.onlyHere"))
            }
            .accessibilityIdentifier("settings.cloud.summary.onlyHere")
        }
    }

    private func row(_ title: String, _ tally: SyncSummary.Tally, id: String) -> some View {
        LabeledContent {
            Text(verbatim: Self.text(tally))
        } label: {
            Text(verbatim: title)
        }
        .accessibilityIdentifier("settings.cloud.summary.\(id)")
    }

    private static func text(_ tally: SyncSummary.Tally) -> String {
        let (synced, waiting) = (String(tally.synced), String(tally.waiting))
        return tally.waiting == 0
            ? L10n.text("cloud.summary.synced \(synced)")
            : L10n.text("cloud.summary.syncedWaiting \(synced) \(waiting)")
    }
}

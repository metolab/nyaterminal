import DesignSystem
import FeatureHosts
import FeatureKeys
import FeatureTerminal
import Navigation
import FeatureWorkspace
import SwiftUI

/// Settings: how each machine is reached, the keys for it, the terminal, the sidebar and iCloud (`SettingsView`). The Mac's Settings
/// window and a sheet on iOS. It has a selection of its own, `AppGraph.settings`, so choosing here leaves the main window as it was.
public struct SettingsRootView: View {
    private let graph: AppGraph

    public init(graph: AppGraph) {
        self.graph = graph
    }

    public var body: some View {
        SettingsView(graph: graph)
            .nyaRecordsFrame("settings.root")
            .modifier(AutomationFrames(graph: graph))
            // The Mac's Settings window can be the first one shown, before the main window has started anything. Starting is once.
            .task { await graph.start() }
    }
}

/// The icon, the full logo under it, and this build's version, for a report: as an app's About window has them.
struct AboutSettingsSection: View {
    private var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "–"
        let build = info?["CFBundleVersion"] as? String
        return build.map { "\(short) (\($0))" } ?? short
    }

    var body: some View {
        Section {
            VStack(spacing: Spacing.medium) {
                BrandIcon(size: 72)
                    .nyaRecordsFrame("about.icon")
                BrandLockup(height: 40)
                    .accessibilityIdentifier("about.logo")
                    .nyaRecordsFrame("about.logo")
                Text(verbatim: L10n.text("info.version.line \(version)"))
                    .font(Typeface.rowSubtitle)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("info.version")
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Spacing.large)
            // On the page itself, not in a card: the logo stands on its own, as in an About window.
            .listRowBackground(Color.clear)
        }
    }
}

/// Where this build keeps secrets and data.
struct StorageSettingsSection: View {
    let graph: AppGraph

    var body: some View {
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
}

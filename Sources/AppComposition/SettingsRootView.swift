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

/// The app's icon and name, and this build's version, for a report: as a Mac's About window and System Settings' About have them.
/// One mark: the icon is the logo, and the name is set as text under it. The icon and name stand on the page itself, as the header
/// of the version's section: a section's own row is a card on a Mac, which no row background takes away.
struct AboutSettingsSection: View {
    private var info: [String: Any] { Bundle.main.infoDictionary ?? [:] }

    private var name: String {
        info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String ?? "nyaterminal"
    }

    private var version: String {
        let short = info["CFBundleShortVersionString"] as? String ?? "–"
        let build = info["CFBundleVersion"] as? String
        return build.map { "\(short) (\($0))" } ?? short
    }

    var body: some View {
        Section {
            LabeledContent {
                Text(verbatim: version)
                    .monospacedDigit()
                    .textSelection(.enabled)
                    .accessibilityIdentifier("info.version")
            } label: {
                Text(verbatim: L10n.text("info.version"))
            }
        } header: {
            VStack(spacing: Spacing.medium + Spacing.small) {
                BrandIcon(size: 80)
                    .nyaRecordsFrame("about.icon")
                Text(verbatim: name)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("about.name")
                    .nyaRecordsFrame("about.name")
            }
            .frame(maxWidth: .infinity)
            .padding(.top, Spacing.medium)
            .padding(.bottom, Spacing.large)
            .textCase(nil)
            .accessibilityElement(children: .combine)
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

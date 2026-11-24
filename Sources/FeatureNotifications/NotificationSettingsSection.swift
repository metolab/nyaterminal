import Foundation
import SwiftUI

/// Notifications in Settings: which changes raise one, and whether the system lets the app show them.
public struct NotificationSettingsSection: View {
    let notifier: AgentNotifier
    @AppStorage(NotificationSettingKeys.finished) private var finished = true
    @AppStorage(NotificationSettingKeys.blocked) private var blocked = true
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    public init(notifier: AgentNotifier) {
        self.notifier = notifier
    }

    public var body: some View {
        Section {
            Toggle(isOn: $finished) { Text(verbatim: L10n.text("settings.finished")) }
                .accessibilityIdentifier("settings.notifications.finished")
            Toggle(isOn: $blocked) { Text(verbatim: L10n.text("settings.blocked")) }
                .accessibilityIdentifier("settings.notifications.blocked")
        } header: {
            Text(verbatim: L10n.text("settings.agents"))
        } footer: {
            Text(verbatim: L10n.text("settings.agents.footer"))
        }
        Section {
            LabeledContent {
                Text(verbatim: permissionText).accessibilityIdentifier("settings.notifications.permission")
            } label: {
                Text(verbatim: L10n.text("settings.permission"))
            }
            permissionAction
        } footer: {
            Text(verbatim: permissionFooter)
        }
        .task { await notifier.refreshPermission() }
        // Back from System Settings, where a person may have turned them on.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await notifier.refreshPermission() } }
        }
    }

    @ViewBuilder private var permissionAction: some View {
        switch notifier.permission {
        case .undecided:
            Button(L10n.text("settings.permission.ask")) { Task { await notifier.askPermission() } }
                .accessibilityIdentifier("settings.notifications.ask")
        case .denied:
            if let url = Self.systemSettingsURL {
                Button(L10n.text("settings.permission.open")) { openURL(url) }
                    .accessibilityIdentifier("settings.notifications.openSystemSettings")
            }
        case .allowed:
            EmptyView()
        }
    }

    private var permissionText: String {
        switch notifier.permission {
        case .undecided: L10n.text("settings.permission.undecided")
        case .allowed: L10n.text("settings.permission.allowed")
        case .denied: L10n.text("settings.permission.denied")
        }
    }

    private var permissionFooter: String {
        switch notifier.permission {
        case .undecided: L10n.text("settings.permission.undecided.footer")
        case .allowed: L10n.text("settings.permission.allowed.footer")
        case .denied: L10n.text("settings.permission.denied.footer")
        }
    }

    /// This app's page of Notifications in System Settings.
    private static var systemSettingsURL: URL? {
        guard let bundle = Bundle.main.bundleIdentifier else { return nil }
        return URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(bundle)")
    }
}

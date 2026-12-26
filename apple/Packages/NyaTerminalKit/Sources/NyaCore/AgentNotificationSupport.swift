import Foundation
import UserNotifications

/// Normalized system notification permission state surfaced in Settings and delivery checks.
public enum SystemNotificationStatus: Equatable, Sendable {
    case unknown
    case notDetermined
    case denied
    case allowedNoBanners
    case allowed

    public static func from(
        authorizationStatus: UNAuthorizationStatus,
        alertSetting: UNNotificationSetting
    ) -> SystemNotificationStatus {
        switch authorizationStatus {
        case .notDetermined:
            return .notDetermined
        case .denied:
            return .denied
        case .authorized, .provisional, .ephemeral:
            if alertSetting == .disabled {
                return .allowedNoBanners
            }
            return .allowed
        @unknown default:
            return .unknown
        }
    }

    /// Deep-link URL to this app's Notifications pane in macOS System Settings.
    public static func macSystemSettingsURL(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> URL? {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else {
            return URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
        }
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+#")
        let encoded = bundleIdentifier.addingPercentEncoding(withAllowedCharacters: allowed) ?? bundleIdentifier
        return URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(encoded)")
    }
}

/// Formatted content for an agent desktop notification.
public struct FormattedAgentNotification: Equatable, Sendable {
    public let title: String
    public let body: String
    public let threadIdentifier: String

    public init(title: String, body: String, threadIdentifier: String) {
        self.title = title
        self.body = body
        self.threadIdentifier = threadIdentifier
    }
}

/// Pure, unit-testable rules for filtering, suppressing, and formatting agent desktop notifications.
public enum AgentNotificationPolicy {
    public static func threadIdentifier(nodeId: String, windowId: String) -> String {
        "nyaterminal.agent.\(nodeId).\(windowId)"
    }

    public static func requestIdentifier(
        nodeId: String,
        windowId: String,
        token: String = UUID().uuidString
    ) -> String {
        "\(threadIdentifier(nodeId: nodeId, windowId: windowId)).\(token)"
    }

    @MainActor
    public static func shouldPost(
        alert: CoreAgentAlert,
        preferences: AppPreferences,
        isTargetWindowActivelyFocused: Bool,
        isScreenLocked: Bool
    ) -> Bool {
        guard preferences.notificationsEnabled else { return false }
        let allowedStatus: Bool
        switch alert.status {
        case "done":
            allowedStatus = preferences.notifyOnDone
        case "waiting":
            allowedStatus = preferences.notifyOnWaiting
        case "error":
            allowedStatus = preferences.notifyOnError
        default:
            // Explicit allowlist: unknown, idle, or working statuses must never post notifications.
            allowedStatus = false
        }
        guard allowedStatus else { return false }
        if isTargetWindowActivelyFocused && !isScreenLocked {
            return false
        }
        return true
    }

    public static func format(_ alert: CoreAgentAlert) -> FormattedAgentNotification {
        let actorRaw = alert.agentName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let actor = (actorRaw?.isEmpty == false) ? actorRaw! : "Agent"
        let title: String
        switch alert.status {
        case "waiting":
            switch alert.blockedKind {
            case "permission":
                title = "\(actor) needs permission · \(alert.nodeName)"
            case "question":
                title = "\(actor) has a question · \(alert.nodeName)"
            case "auth":
                title = "\(actor) needs authentication · \(alert.nodeName)"
            default:
                title = "\(actor) needs input · \(alert.nodeName)"
            }
        case "error":
            title = "\(actor) failed · \(alert.nodeName)"
        default:
            title = "\(actor) finished · \(alert.nodeName)"
        }

        let summaryTrimmed = alert.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
        let windowTitleTrimmed = alert.windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let body: String
        if let summaryTrimmed, !summaryTrimmed.isEmpty {
            body = summaryTrimmed
        } else if !windowTitleTrimmed.isEmpty {
            body = windowTitleTrimmed
        } else {
            body = "Terminal"
        }

        return FormattedAgentNotification(
            title: title,
            body: body,
            threadIdentifier: threadIdentifier(nodeId: alert.nodeId, windowId: alert.windowId)
        )
    }
}

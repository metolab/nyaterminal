import AppKit
import FeatureNotifications
import UserNotifications

/// Where a notice's link is kept in its `userInfo`.
private let linkKey = "link"

/// The system's notification center, for agents that finish or wait for a person. The only code that reaches it, or its prompt:
/// see "Agent notifications (Mac)" in docs/ARCHITECTURE.md. What to post, and when, is `AgentNotifier`'s.
@MainActor
final class MacNotifications: NSObject, AgentNoticePosting, UNUserNotificationCenterDelegate {
    var onOpen: (@MainActor (String, URL?) -> Void)?
    /// Brings the main window to the front, opening it again if it was closed. The window sets it.
    var showMainWindow: (@MainActor () -> Void)?
    private let center = UNUserNotificationCenter.current()

    override init() {
        super.init()
        // Before launching ends: opening a notice from Notification Center can be what launches the app.
        center.delegate = self
    }

    func permission() async -> NoticePermission {
        switch await center.notificationSettings().authorizationStatus {
        case .notDetermined: .undecided
        case .denied: .denied
        default: .allowed
        }
    }

    func requestPermission() async -> NoticePermission {
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
        return await permission()
    }

    func post(_ notice: AgentNotice) async {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.subtitle = notice.subtitle
        content.body = notice.body
        content.threadIdentifier = notice.thread
        content.sound = .default
        if let link = notice.link { content.userInfo = [linkKey: link.absoluteString] }
        // The same id takes the place of the agent's last notice.
        try? await center.add(UNNotificationRequest(identifier: notice.id, content: content, trigger: nil))
    }

    func withdraw(_ ids: [String]) async {
        center.removeDeliveredNotifications(withIdentifiers: ids)
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }

    /// Shown while the app is in front too: a person may be on another tab. The tab they are looking at raised none.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let request = response.notification.request
        let link = (request.content.userInfo[linkKey] as? String).flatMap(URL.init(string:))
        await opened(request.identifier, link)
    }

    private func opened(_ id: String, _ link: URL?) {
        NSApp.activate()
        showMainWindow?()
        onOpen?(id, link)
    }
}

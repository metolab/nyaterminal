import Foundation
import NyaCore
import os
import UserNotifications

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Cross-platform serialized & deduplicated `UNUserNotificationCenter` coordinator shared by
/// both `NyaTerminalMac` and `NyaTerminalIOS`.
///
/// Design invariants:
/// - All `post` and `withdraw` operations execute strictly in FIFO order via an actor-chained
///   async queue so rapid `post` + `withdraw` bursts never race on `getDeliveredNotifications`.
/// - Duplicate alerts with identical `(nodeId, windowId, status, summary)` within a 2-second
///   window are deduplicated to avoid banner storms.
/// - Tapping a delivered notification on either macOS or iOS activates the app and routes to
///   the exact `(nodeId, windowId)` window (buffering cold-launch taps until the handler attaches).
@MainActor
public final class AgentNotificationCoordinator: NSObject, UNUserNotificationCenterDelegate {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "moe.lyn.nyaterminal.v2",
        category: "notifications"
    )

    private struct DedupeKey: Hashable {
        let nodeId: String
        let windowId: String
        let status: String
        let summary: String
    }

    private let stateLock = OSAllocatedUnfairLock<(
        handler: ((String, String) -> Void)?,
        pending: (String, String)?
    )>(initialState: (nil, nil))
    private var recentPosts: [DedupeKey: ContinuousClock.Instant] = [:]
    private var serialTailTask: Task<Void, Never>?
    private static let dedupeWindow: Duration = .seconds(2)

    private static var isSupportedRuntime: Bool {
        #if os(macOS)
        let inAppBundle = Bundle.main.bundleURL.pathExtension == "app"
        let isSmoke = ProcessInfo.processInfo.environment["NYATERMINAL_MAC_SMOKE_TEST"] == "1"
        return inAppBundle && !isSmoke
        #else
        return true
        #endif
    }

    public override init() {
        super.init()
    }

    public func registerDelegate() {
        guard Self.isSupportedRuntime else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    public func setSelectWindowHandler(_ handler: @escaping @MainActor (String, String) -> Void) {
        let pending: (String, String)? = stateLock.withLock { st in
            st.handler = { nid, wid in
                Task { @MainActor in
                    handler(nid, wid)
                }
            }
            let p = st.pending
            st.pending = nil
            return p
        }
        if let pending {
            handler(pending.0, pending.1)
        }
    }

    public func requestAuthorizationIfNeeded() {
        guard Self.isSupportedRuntime else { return }
        enqueueSerial {
            let center = UNUserNotificationCenter.current()
            center.delegate = self
            let settings = await center.notificationSettings()
            guard settings.authorizationStatus == .notDetermined else { return }
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
                Self.logger.info("Notification authorization completed: granted=\(granted)")
            } catch {
                Self.logger.error("Notification authorization error: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    public func post(alert: CoreAgentAlert, withSound: Bool) {
        guard Self.isSupportedRuntime else { return }

        let now = ContinuousClock.Instant.now
        recentPosts = recentPosts.filter { now - $0.value < Self.dedupeWindow }
        let dedupeKey = DedupeKey(
            nodeId: alert.nodeId,
            windowId: alert.windowId,
            status: alert.status,
            summary: alert.summary ?? ""
        )
        if let prev = recentPosts[dedupeKey], now - prev < Self.dedupeWindow {
            return
        }
        recentPosts[dedupeKey] = now

        let formatted = AgentNotificationPolicy.format(alert)
        enqueueSerial {
            let center = UNUserNotificationCenter.current()
            center.delegate = self
            let settings = await center.notificationSettings()
            switch settings.authorizationStatus {
            case .notDetermined:
                do {
                    let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
                    guard granted else {
                        Self.logger.warning("Agent notification skipped: user declined permission")
                        return
                    }
                } catch {
                    Self.logger.error("Notification authorization error before post: \(error.localizedDescription, privacy: .public)")
                    return
                }
            case .denied:
                Self.logger.warning("Agent notification skipped: notifications are disabled in Settings")
                return
            case .authorized, .provisional, .ephemeral:
                break
            @unknown default:
                break
            }

            await Self.deliver(center: center, alert: alert, formatted: formatted, withSound: withSound)
        }
    }

    public func withdraw(nodeId: String, windowId: String) {
        guard Self.isSupportedRuntime else { return }
        // Clear any dedupe entries for this window so a future alert isn't suppressed after ack.
        recentPosts = recentPosts.filter { !($0.key.nodeId == nodeId && $0.key.windowId == windowId) }

        let threadId = AgentNotificationPolicy.threadIdentifier(nodeId: nodeId, windowId: windowId)
        enqueueSerial {
            let center = UNUserNotificationCenter.current()
            let delivered = await center.deliveredNotifications()
            let deliveredIds = delivered
                .map(\.request)
                .filter { Self.matchesWindow($0, nodeId: nodeId, windowId: windowId, threadId: threadId) }
                .map(\.identifier)
            if !deliveredIds.isEmpty {
                center.removeDeliveredNotifications(withIdentifiers: deliveredIds)
            }

            let pending = await center.pendingNotificationRequests()
            let pendingIds = pending
                .filter { Self.matchesWindow($0, nodeId: nodeId, windowId: windowId, threadId: threadId) }
                .map(\.identifier)
            if !pendingIds.isEmpty {
                center.removePendingNotificationRequests(withIdentifiers: pendingIds)
            }
        }
    }

    private func enqueueSerial(_ op: @escaping @MainActor () async -> Void) {
        let previous = serialTailTask
        serialTailTask = Task { @MainActor in
            _ = await previous?.value
            await op()
        }
    }

    private static func deliver(
        center: UNUserNotificationCenter,
        alert: CoreAgentAlert,
        formatted: FormattedAgentNotification,
        withSound: Bool
    ) async {
        let content = UNMutableNotificationContent()
        content.title = formatted.title
        content.body = formatted.body
        content.threadIdentifier = formatted.threadIdentifier
        content.interruptionLevel = .active
        if withSound {
            content.sound = .default
        }
        content.userInfo = [
            "node_id": alert.nodeId,
            "window_id": alert.windowId,
        ]

        let req = UNNotificationRequest(
            identifier: AgentNotificationPolicy.requestIdentifier(
                nodeId: alert.nodeId,
                windowId: alert.windowId
            ),
            content: content,
            trigger: nil
        )

        let delivered = await center.deliveredNotifications()
        let staleIds = delivered
            .map(\.request)
            .filter {
                Self.matchesWindow(
                    $0,
                    nodeId: alert.nodeId,
                    windowId: alert.windowId,
                    threadId: formatted.threadIdentifier
                )
            }
            .map(\.identifier)
        if !staleIds.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: staleIds)
        }
        do {
            try await center.add(req)
        } catch {
            Self.logger.error("Failed to post agent notification: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func matchesWindow(
        _ request: UNNotificationRequest,
        nodeId: String,
        windowId: String,
        threadId: String
    ) -> Bool {
        let info = request.content.userInfo
        if let nid = info["node_id"] as? String, let wid = info["window_id"] as? String {
            return nid == nodeId && wid == windowId
        }
        return request.identifier == threadId
            || request.identifier.hasPrefix("\(threadId).")
            || request.content.threadIdentifier == threadId
    }

    // MARK: - UNUserNotificationCenterDelegate

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let options: UNNotificationPresentationOptions = notification.request.content.sound != nil
            ? [.banner, .list, .sound]
            : [.banner, .list]
        completionHandler(options)
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else {
            completionHandler()
            return
        }
        let info = response.notification.request.content.userInfo
        if let nid = info["node_id"] as? String, let wid = info["window_id"] as? String {
            let handler: ((String, String) -> Void)? = stateLock.withLock { st in
                if let h = st.handler {
                    return h
                }
                st.pending = (nid, wid)
                return nil
            }
            handler?(nid, wid)
        }
        completionHandler()
    }

    // MARK: - Deep Link Routing (`nyaterminal-v2://`)

    /// Routes `nyaterminal-v2://` URLs cleanly on both macOS and iOS:
    /// - `nyaterminal-v2://window/<nodeId>/<windowId>`
    /// - `nyaterminal-v2://select?node=<nodeId>&window=<windowId>`
    /// - `nyaterminal-v2://quick-switcher`
    @discardableResult
    public static func handleDeepLink(_ url: URL, store: FleetStore) -> Bool {
        guard url.scheme?.lowercased() == "nyaterminal-v2" else { return false }
        let host = url.host?.lowercased() ?? ""
        let pathParts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }

        if (host == "window" || host == "agent"), pathParts.count >= 2 {
            store.selectWindowOrDefer(WindowSelection(nodeId: pathParts[0], windowId: pathParts[1]))
            return true
        }
        if host == "select",
           let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let nodeId = comps.queryItems?.first(where: { $0.name == "node" })?.value,
           let windowId = comps.queryItems?.first(where: { $0.name == "window" })?.value,
           !nodeId.isEmpty, !windowId.isEmpty
        {
            store.selectWindowOrDefer(WindowSelection(nodeId: nodeId, windowId: windowId))
            return true
        }
        if host == "quick-switcher" {
            store.showQuickSwitcher = true
            return true
        }
        return false
    }
}

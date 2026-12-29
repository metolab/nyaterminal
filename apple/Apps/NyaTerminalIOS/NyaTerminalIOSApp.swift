import NyaApp
import NyaCore
import SwiftUI
import UIKit

@MainActor
final class IOSAppDelegate: NSObject, UIApplicationDelegate {
    let notifier = AgentNotificationCoordinator()

    func application(
        _ application: UIApplication,
        willFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Register UNUserNotificationCenter delegate BEFORE launch finishes so iOS delivers
        // cold-launch notification taps to `AgentNotificationCoordinator`.
        notifier.registerDelegate()
        return true
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        notifier.registerDelegate()
        return true
    }
}

@main
struct NyaTerminalIOSApp: App {
    @UIApplicationDelegateAdaptor(IOSAppDelegate.self) private var appDelegate
    @State private var store = FleetStore()
    @State private var registry = AppSessionRegistry(maxCachedSessions: AppSessionRegistry.defaultMaxCachedSessions)
    @State private var hasWiredNotifications = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            NyaRootView(store: store, registry: registry)
                .onAppear {
                    guard !hasWiredNotifications else { return }
                    hasWiredNotifications = true
                    wireNotifications()
                }
                .onOpenURL { url in
                    _ = AgentNotificationCoordinator.handleDeepLink(url, store: store)
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        registry.setAppForeground(true)
                        store.setAppSuspended(false)
                        store.pokeConnectivity()
                        store.refreshSnapshot()
                    case .inactive:
                        registry.setAppForeground(false)
                    case .background:
                        registry.setAppForeground(false)
                        store.setAppSuspended(true)
                    @unknown default:
                        registry.setAppForeground(false)
                    }
                }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Window") {
                    guard let target = store.selectedNode() ?? store.orderedHostNodes().first(where: { $0.connected }) else { return }
                    let dims = registry.activeViewportSize(for: store.selection)
                    Task {
                        _ = try? await store.createWindow(
                            on: target.nodeId,
                            cols: dims?.cols ?? 100,
                            rows: dims?.rows ?? 30
                        )
                    }
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("New Native Agent Session…") {
                    NotificationCenter.default.post(name: .nyaOpenNewAgentSession, object: nil)
                }
                .keyboardShortcut("n", modifiers: [.shift, .command])

                Button("New Window in Current Directory") {
                    guard let target = store.currentDirectoryWindowTarget() else { return }
                    let dims = registry.activeViewportSize(for: store.selection)
                    Task {
                        _ = try? await store.createWindow(
                            on: target.nodeId,
                            cwd: target.cwd,
                            cols: dims?.cols ?? 100,
                            rows: dims?.rows ?? 30
                        )
                    }
                }
                .keyboardShortcut("t", modifiers: .command)
            }

            CommandGroup(after: .newItem) {
                Button(store.agentSelection != nil ? "Close Agent Session" : "Close Window") {
                    if let asel = store.agentSelection {
                        NotificationCenter.default.post(name: .nyaDetachAgentSession, object: asel)
                        Task { try? await store.closeAgentSession(nodeId: asel.nodeId, sessionId: asel.sessionId) }
                        return
                    }
                    guard let sel = store.selection else { return }
                    registry.detachAndRemove(sel)
                    Task { try? await store.closeWindow(nodeId: sel.nodeId, windowId: sel.windowId) }
                }
                .keyboardShortcut("w", modifiers: .command)
                .disabled(store.selection == nil && store.agentSelection == nil)
            }

            CommandMenu("Navigate") {
                Button("Go Anywhere…") {
                    store.showQuickSwitcher = true
                }
                .keyboardShortcut("k", modifiers: .command)

                Button("Previous Window") {
                    store.selectAdjacentWindow(delta: -1)
                }
                .keyboardShortcut("[", modifiers: .command)

                Button("Next Window") {
                    store.selectAdjacentWindow(delta: 1)
                }
                .keyboardShortcut("]", modifiers: .command)

                Divider()

                Button(store.filesShown ? "Hide Files" : "Show Files") {
                    store.filesShown.toggle()
                }
                .keyboardShortcut("f", modifiers: [.option, .command])
                .disabled(store.selectedNode() == nil)
            }

            CommandMenu("Terminal") {
                Button("Larger Text") {
                    store.preferences.changeFontSize(by: 1)
                }
                .keyboardShortcut("+", modifiers: .command)

                Button("Smaller Text") {
                    store.preferences.changeFontSize(by: -1)
                }
                .keyboardShortcut("-", modifiers: .command)

                Button("Reset Text Size") {
                    store.preferences.resetFontSize()
                }
                .keyboardShortcut("0", modifiers: .command)
            }
        }
    }

    private func wireNotifications() {
        let notifier = appDelegate.notifier
        notifier.registerDelegate()
        notifier.requestAuthorizationIfNeeded()

        store.onAgentNotification = { alert in
            let prefs = store.preferences
            let target = WindowSelection(nodeId: alert.nodeId, windowId: alert.windowId)
            let agentTarget = AgentSessionSelection(nodeId: alert.nodeId, sessionId: alert.windowId)
            let isTerminalFocused = store.selection == target
                && (registry.currentSession(for: target)?.isActiveInUI == true)
            let isAgentFocused = store.agentSelection == agentTarget
            let isTargetFocused = registry.isAppForeground && (isTerminalFocused || isAgentFocused)
            guard AgentNotificationPolicy.shouldPost(
                alert: alert,
                preferences: prefs,
                isTargetWindowActivelyFocused: isTargetFocused,
                isScreenLocked: false
            ) else {
                return
            }
            notifier.post(alert: alert, withSound: prefs.notificationSound)
        }

        store.onAgentNotificationCleared = { nodeId, windowId in
            notifier.withdraw(nodeId: nodeId, windowId: windowId)
        }

        notifier.setSelectWindowHandler { nodeId, windowId in
            store.selectWindowOrDefer(WindowSelection(nodeId: nodeId, windowId: windowId))
            notifier.withdraw(nodeId: nodeId, windowId: windowId)
        }
    }
}

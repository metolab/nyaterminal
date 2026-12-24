import AppKit
import NyaApp
import NyaCore
import NyaFilesUI
import NyaTerminalUI
import os
import SwiftUI
import UserNotifications

@objc private protocol FileTableRefreshAction {
    func refreshFiles(_ sender: Any?)
}

@MainActor
final class MenuState: ObservableObject {
    @Published var hasConnectedNode: Bool = false
    @Published var hasAnyNode: Bool = false
    @Published var hasSelection: Bool = false
    @Published var sidebarShown: Bool = true
    @Published var filesShown: Bool = false
    @Published var windowCount: Int = 0

    func sync(from store: FleetStore) {
        hasConnectedNode = store.nodes.contains(where: { $0.connected })
        hasAnyNode = !store.nodes.isEmpty
        hasSelection = store.selection != nil
        sidebarShown = store.sidebarShown
        filesShown = store.filesShown
        windowCount = store.flatOrderedWindows().count
    }
}

final class MacAppDelegate: NSObject, NSApplicationDelegate {
    var onReopenMainWindow: (() -> Void)?
    let notifier = MacAgentNotifier()

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Ensure AppKit never hijacks ⌘T for native window tabbing.
        NSWindow.allowsAutomaticWindowTabbing = false
        // Register the UNUserNotificationCenter delegate before launch finishes so clicking
        // a notification from Notification Center can launch and route to the target window.
        notifier.registerDelegate()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Request notification authorization only after launch completes (never in App.init()
        // and never during headless smoke tests) and only when status is still .notDetermined.
        notifier.requestAuthorizationIfNeeded()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            onReopenMainWindow?()
        }
        return true
    }
}

@main
struct NyaTerminalMacApp: App {
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    @State private var store = FleetStore()
    @State private var registry = AppSessionRegistry()
    @StateObject private var menuState = MenuState()
    @StateObject private var updaterBridge: AppUpdateBridge
    private let updater: MacUpdateController
    @Environment(\.openWindow) private var openWindow

    init() {
        let ctrl = MacUpdateController()
        self.updater = ctrl
        self._updaterBridge = StateObject(wrappedValue: ctrl.bridge)
    }

    var body: some Scene {
        Window("NyaTerminal Next", id: "main") {
            NyaRootView(
                store: store,
                registry: registry,
                onOpenSettings: { openWindow(id: "settings") }
            )
            .frame(minWidth: 760, minHeight: 480)
            .onAppear {
                appDelegate.onReopenMainWindow = { [openWindow] in
                    openWindow(id: "main")
                }
                updater.attach(store: store)
                wireNotifications()
                menuState.sync(from: store)
                if ProcessInfo.processInfo.environment["NYATERMINAL_MAC_SMOKE_TEST"] == "1" {
                    Task { @MainActor in
                        await MacSmokeTestRunner.run(store: store, registry: registry)
                    }
                }
            }
            .onChange(of: store.nodes) { _, _ in menuState.sync(from: store) }
            .onChange(of: store.selection) { _, _ in menuState.sync(from: store) }
            .onChange(of: store.sidebarShown) { _, _ in menuState.sync(from: store) }
            .onChange(of: store.filesShown) { _, _ in menuState.sync(from: store) }
        }
        .defaultSize(width: 1040, height: 760)
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .commands {
            // App menu: Check for Updates… (Sparkle 2)
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") {
                    updater.checkForUpdates()
                }
                .disabled(!updaterBridge.canCheckForUpdates)
            }

            // App Settings (⌘,) → dedicated Settings window
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    openWindow(id: "settings")
                }
                .keyboardShortcut(",", modifiers: .command)
            }

            // File menu: New Window (⌘N), New Window in Current Directory (⌘T) & smart Close (⌘W)
            CommandGroup(replacing: .newItem) {
                Button("New Window") {
                    createWindowOnActiveNode()
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(!menuState.hasConnectedNode)

                Button("New Window in Current Directory") {
                    createWindowInCurrentDirectory()
                }
                .keyboardShortcut("t", modifiers: .command)
                .disabled(!menuState.hasConnectedNode)
            }

            CommandGroup(replacing: .saveItem) {
                Button("Close") {
                    smartClose()
                }
                .keyboardShortcut("w", modifiers: .command)
            }

            // View menu: replace dead system Sidebar item cleanly with ⌃⌘S & ⌥⌘F (no toolbar button)
            CommandGroup(replacing: .sidebar) {
                Button(menuState.sidebarShown ? "Hide Sidebar" : "Show Sidebar") {
                    ensureMainWindowVisible()
                    withAnimation(.easeInOut(duration: 0.14)) {
                        store.sidebarShown.toggle()
                    }
                }
                .keyboardShortcut("s", modifiers: [.control, .command])

                Button(menuState.filesShown ? "Hide Files" : "Show Files") {
                    ensureMainWindowVisible()
                    store.filesShown.toggle()
                }
                .keyboardShortcut("f", modifiers: [.option, .command])
                .disabled(!menuState.filesShown && !menuState.hasConnectedNode)
            }

            // Window menu: persistent terminal window controls (no Tabs)
            CommandGroup(before: .windowArrangement) {
                Button("Rename / Edit Labels…") {
                    if NSApp.keyWindow?.firstResponder is NSTableView {
                        NSApp.sendAction(#selector(FileTableRefreshAction.refreshFiles(_:)), to: nil, from: nil)
                        return
                    }
                    guard isMainWindowContext() else { return }
                    ensureMainWindowVisible()
                    store.showRenameSheet = true
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(!menuState.hasSelection && !menuState.filesShown)

                Divider()

                Button("Previous Window") {
                    ensureMainWindowVisible()
                    store.selectAdjacentWindow(delta: -1)
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(menuState.windowCount < 2)

                Button("Next Window") {
                    ensureMainWindowVisible()
                    store.selectAdjacentWindow(delta: 1)
                }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(menuState.windowCount < 2)

                Button("Go Anywhere…") {
                    ensureMainWindowVisible()
                    store.showQuickSwitcher = true
                }
                .keyboardShortcut("k", modifiers: .command)

                Divider()

                Button("Reload Machine") {
                    if let node = store.selectedNode() ?? store.orderedHostNodes().first {
                        store.reloadNode(node.nodeId)
                    }
                }
                .keyboardShortcut("r", modifiers: [.option, .command])
                .disabled(!menuState.hasAnyNode)

                Divider()
            }

            // Terminal menu: font zoom, clipboard file/image paste, multi-screen takeover
            CommandMenu("Terminal") {
                Button("Larger Font") {
                    guard NSApp.keyWindow?.identifier == NyaTheme.mainWindowIdentifier else { return }
                    store.preferences.changeFontSize(by: 1)
                }
                .keyboardShortcut("+", modifiers: .command)

                Button("Smaller Font") {
                    guard NSApp.keyWindow?.identifier == NyaTheme.mainWindowIdentifier else { return }
                    store.preferences.changeFontSize(by: -1)
                }
                .keyboardShortcut("-", modifiers: .command)

                Button("Reset Font Size") {
                    guard NSApp.keyWindow?.identifier == NyaTheme.mainWindowIdentifier else { return }
                    store.preferences.resetFontSize()
                }
                .keyboardShortcut("0", modifiers: .command)

                Divider()

                Button("Paste File or Image") {
                    guard isMainWindowContext() else { return }
                    registry.currentSession(for: store.selection)?.pasteClipboardFileOrImage()
                }
                .keyboardShortcut("v", modifiers: [.shift, .command])
                .disabled(!menuState.hasSelection)
            }
        }

        // Dedicated System Settings-style window (760×580)
        Window("Settings", id: "settings") {
            SettingsWindowView(store: store, appUpdater: updaterBridge)
                .preferredColorScheme(store.preferences.appearance.swiftUIScheme)
        }
        .defaultSize(width: 760, height: 580)
        .defaultPosition(.center)
        .windowToolbarStyle(.unified)
        .windowResizability(.contentMinSize)
    }

    private func ensureMainWindowVisible() {
        let hasVisibleMain = NSApp.windows.contains {
            $0.identifier == NyaTheme.mainWindowIdentifier && $0.isVisible
        }
        if !hasVisibleMain {
            openWindow(id: "main")
        }
    }

    private func isMainWindowContext() -> Bool {
        guard let keyWin = NSApp.keyWindow else { return true }
        if keyWin.identifier != NyaTheme.mainWindowIdentifier {
            return false
        }
        if keyWin.firstResponder is NSTextView || keyWin.firstResponder is NSTableView {
            return false
        }
        return true
    }

    private static func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) == true
    }

    private func wireNotifications() {
        let notifier = appDelegate.notifier
        store.onAgentNotification = { alert in
            let prefs = store.preferences
            // Suppress the macOS banner only when this exact window is actively visible, key,
            // unoccluded, and unlocked in the foreground — NEVER auto-acknowledge here so
            // unattended Macs never clear unread completion badges on companion devices (e.g. iPhone).
            let keyWin = NSApp.keyWindow
            let mainVisibleAndKey = keyWin?.identifier == NyaTheme.mainWindowIdentifier
                && (keyWin?.isVisible ?? false)
                && !(keyWin?.isMiniaturized ?? false)
                && (keyWin?.occlusionState.contains(.visible) ?? false)
            let target = WindowSelection(nodeId: alert.nodeId, windowId: alert.windowId)
            let isTargetFocused = NSApp.isActive && mainVisibleAndKey && store.selection == target
            guard AgentNotificationPolicy.shouldPost(
                alert: alert,
                preferences: prefs,
                isTargetWindowActivelyFocused: isTargetFocused,
                isScreenLocked: Self.isScreenLocked()
            ) else {
                return
            }
            notifier.post(alert: alert, withSound: prefs.notificationSound)
        }

        store.onAgentNotificationCleared = { nodeId, windowId in
            notifier.withdraw(nodeId: nodeId, windowId: windowId)
        }

        notifier.setSelectWindowHandler { nodeId, windowId in
            Task { @MainActor in
                openWindow(id: "main")
                if let mainWin = NSApp.windows.first(where: { $0.identifier == NyaTheme.mainWindowIdentifier }) {
                    if mainWin.isMiniaturized {
                        mainWin.deminiaturize(nil)
                    }
                    mainWin.makeKeyAndOrderFront(nil)
                }
                store.selectWindow(WindowSelection(nodeId: nodeId, windowId: windowId))
                NSApp.activate(ignoringOtherApps: true)
                notifier.withdraw(nodeId: nodeId, windowId: windowId)
            }
        }
    }

    private func createWindowOnActiveNode() {
        ensureMainWindowVisible()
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

    private func createWindowInCurrentDirectory() {
        ensureMainWindowVisible()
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

    private func smartClose() {
        // 1. Dismiss active SwiftUI sheets cleanly instead of beeping or killing a terminal.
        if store.showQuickSwitcher {
            store.showQuickSwitcher = false
            return
        }
        if store.fileJump != nil {
            store.fileJump = nil
            return
        }
        if store.showRenameSheet {
            store.showRenameSheet = false
            return
        }

        // 2. Close active Built-in Floating Preview panel if open.
        if let previewWin = NSApp.windows.first(where: {
            $0.identifier == NyaTheme.previewWindowIdentifier && $0.isVisible
        }) {
            previewWin.performClose(nil)
            return
        }

        // 3. Close secondary windows / AppKit sheets normally (by stable identifier, not title).
        if let keyWin = NSApp.keyWindow {
            if let parent = keyWin.sheetParent {
                parent.endSheet(keyWin)
                return
            }
            if keyWin.identifier != NyaTheme.mainWindowIdentifier {
                keyWin.performClose(nil)
                return
            }
            // If focused inside the Files table or an inline Files panel text field (filter/go-to-path),
            // close the Files panel rather than destroying the running shell.
            if (keyWin.firstResponder is NSTableView || keyWin.firstResponder is NSTextView), store.filesShown {
                store.filesShown = false
                return
            }
            // If there is no selected terminal window, close the empty main window normally.
            guard let sel = store.selection else {
                keyWin.performClose(nil)
                return
            }
            registry.detachAndRemove(sel)
            Task { try? await store.closeWindow(nodeId: sel.nodeId, windowId: sel.windowId) }
        }
    }
}

// MARK: - Native macOS Notification Delegate

final class MacAgentNotifier: NSObject, UNUserNotificationCenterDelegate {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "moe.lyn.nyaterminal.v2",
        category: "notifications"
    )

    private let stateLock = NSLock()
    private var onSelectWindow: ((String, String) -> Void)?
    private var pendingSelection: (String, String)?

    private static var isRunningInAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    private static var isSmokeTest: Bool {
        ProcessInfo.processInfo.environment["NYATERMINAL_MAC_SMOKE_TEST"] == "1"
    }

    func setSelectWindowHandler(_ handler: @escaping (String, String) -> Void) {
        let pending: (String, String)?
        stateLock.lock()
        onSelectWindow = handler
        pending = pendingSelection
        pendingSelection = nil
        stateLock.unlock()
        if let pending {
            handler(pending.0, pending.1)
        }
    }

    func registerDelegate() {
        // Avoid crashing if launched as a raw executable outside an .app bundle during CLI tests
        guard Self.isRunningInAppBundle else { return }
        UNUserNotificationCenter.current().delegate = self
    }

    func requestAuthorizationIfNeeded() {
        guard Self.isRunningInAppBundle, !Self.isSmokeTest else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
                if let error {
                    Self.logger.error("Notification authorization error: \(error.localizedDescription, privacy: .public)")
                } else {
                    Self.logger.info("Notification authorization prompt completed: granted=\(granted)")
                }
            }
        }
    }

    func post(alert: CoreAgentAlert, withSound: Bool) {
        guard Self.isRunningInAppBundle, !Self.isSmokeTest else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let formatted = AgentNotificationPolicy.format(alert)

        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
                    if let error {
                        Self.logger.error("Notification authorization error before post: \(error.localizedDescription, privacy: .public)")
                        return
                    }
                    guard granted else {
                        Self.logger.warning("Agent notification skipped: user declined macOS notification permission")
                        return
                    }
                    Self.deliver(center: center, alert: alert, formatted: formatted, withSound: withSound)
                }
            case .denied:
                Self.logger.warning("Agent notification skipped: macOS notifications are disabled in System Settings")
            case .authorized, .provisional, .ephemeral:
                Self.deliver(center: center, alert: alert, formatted: formatted, withSound: withSound)
            @unknown default:
                Self.deliver(center: center, alert: alert, formatted: formatted, withSound: withSound)
            }
        }
    }

    func withdraw(nodeId: String, windowId: String) {
        guard Self.isRunningInAppBundle else { return }
        let center = UNUserNotificationCenter.current()
        let threadId = AgentNotificationPolicy.threadIdentifier(nodeId: nodeId, windowId: windowId)
        center.getDeliveredNotifications { delivered in
            let ids = delivered
                .map(\.request)
                .filter { Self.matchesWindow($0, nodeId: nodeId, windowId: windowId, threadId: threadId) }
                .map(\.identifier)
            if !ids.isEmpty {
                center.removeDeliveredNotifications(withIdentifiers: ids)
            }
        }
        center.getPendingNotificationRequests { pending in
            let ids = pending
                .filter { Self.matchesWindow($0, nodeId: nodeId, windowId: windowId, threadId: threadId) }
                .map(\.identifier)
            if !ids.isEmpty {
                center.removePendingNotificationRequests(withIdentifiers: ids)
            }
        }
    }

    private static func deliver(
        center: UNUserNotificationCenter,
        alert: CoreAgentAlert,
        formatted: FormattedAgentNotification,
        withSound: Bool
    ) {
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
        // Use a fresh unique identifier for every alert while clearing any prior delivered
        // notification for the same window so macOS always presents a fresh banner + sound
        // instead of silently updating an existing delivered item in place.
        let req = UNNotificationRequest(
            identifier: AgentNotificationPolicy.requestIdentifier(
                nodeId: alert.nodeId,
                windowId: alert.windowId
            ),
            content: content,
            trigger: nil
        )
        center.getDeliveredNotifications { delivered in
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
            center.add(req) { error in
                if let error {
                    Self.logger.error("Failed to post agent notification: \(error.localizedDescription, privacy: .public)")
                }
            }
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

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let options: UNNotificationPresentationOptions = notification.request.content.sound != nil
            ? [.banner, .list, .sound]
            : [.banner, .list]
        completionHandler(options)
    }

    func userNotificationCenter(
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
            let handler: ((String, String) -> Void)?
            stateLock.lock()
            handler = onSelectWindow
            if handler == nil {
                pendingSelection = (nid, wid)
            }
            stateLock.unlock()
            handler?(nid, wid)
        }
        completionHandler()
    }
}

// MARK: - Live End-to-End macOS GUI Smoke Runner (gated on NYATERMINAL_MAC_SMOKE_TEST=1)

@MainActor
enum MacSmokeTestRunner {
    private static var hasStarted = false

    struct CheckResult: Codable {
        let name: String
        let passed: Bool
        let detail: String
    }

    struct Report: Codable {
        let bundleId: String
        let passedAll: Bool
        let checks: [CheckResult]
    }

    static func run(store: FleetStore, registry: AppSessionRegistry) async {
        guard !hasStarted else { return }
        hasStarted = true

        let env = ProcessInfo.processInfo.environment
        let expectRemote = !(env["NYATERMINAL_RELAY_URL"] ?? "").isEmpty
        var checks: [CheckResult] = []
        func record(_ name: String, _ ok: Bool, _ detail: String) {
            checks.append(CheckResult(name: name, passed: ok, detail: detail))
            let icon = ok ? "PASS" : "FAIL"
            print("[MAC-SMOKE] [\(icon)] \(name): \(detail)")
            fflush(stdout)
        }

        // 0. Bundle ID verification
        let bundleId = Bundle.main.bundleIdentifier ?? ""
        record("bundle_id_distinct", bundleId == "moe.lyn.nyaterminal.v2", "bundleId=\(bundleId)")

        // 1. Wait for remote host via WSS relay (if configured)
        var remoteNodeId: String? = nil
        if expectRemote {
            let remoteReady = await waitUntil(timeoutSec: 15) {
                store.refreshSnapshot()
                return store.relayConnected
                    && store.nodes.contains(where: { $0.isHost && $0.connected })
            }
            let rNode = store.nodes.first(where: { $0.isHost && $0.connected })
            remoteNodeId = rNode?.nodeId
            record(
                "remote_host_connect",
                remoteReady && remoteNodeId != nil,
                "relay=\(store.relayConnected) node=\(rNode?.displayName ?? "none") carrier=\(rNode?.activeCarrier ?? "nil")"
            )
        }

        // 2. Live Preferences & SyntaxHighlighter
        do {
            let origSize = store.preferences.fontSize
            store.preferences.changeFontSize(by: 2)
            let bumped = store.preferences.fontSize == origSize + 2
            SharedGhosttyController.shared.apply(store.preferences)
            store.preferences.resetFontSize()
            let resetOk = store.preferences.fontSize == AppPreferences.defaultFontSize

            let highlighted = SyntaxHighlighter.highlight(line: "func hello() -> Int { return 42 }", fileExtension: "swift")
            let hlOk = !highlighted.characters.isEmpty

            record(
                "ui_prefs_and_highlighter",
                bumped && resetOk && hlOk,
                "bumped=\(bumped) reset=\(resetOk) hlLen=\(highlighted.characters.count)"
            )
        }

        // 3. Remote host Ghostty Terminal I/O + Labels + Quick Switcher + File RPC + Agent OSC 9
        var remoteWinId: String? = nil
        var remoteWinId2: String? = nil
        if let rId = remoteNodeId {
            do {
                let rWin = try await store.createWindow(on: rId, group: "remote-smoke")
                remoteWinId = rWin.windowId
                try await store.patchWindowLabels(
                    nodeId: rId,
                    windowId: rWin.windowId,
                    set: [LabelKey.name: "Remote Smoke Shell", LabelKey.pinned: "true"]
                )
                let rSel = WindowSelection(nodeId: rId, windowId: rWin.windowId)
                store.selectWindow(rSel)

                let rAttached = await waitUntil(timeoutSec: 10) {
                    registry.currentSession(for: rSel)?.isAttached == true
                }
                var termOk = false
                if let rSess = registry.currentSession(for: rSel), rAttached {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    rSess.sendRawText("echo \"REMOTE_GUI_RENDER_OK_$(uname -s)\"\r")
                    termOk = await waitUntil(timeoutSec: 8) {
                        (rSess.viewportText() ?? "").contains("REMOTE_GUI_RENDER_OK_")
                    }
                }
                let qsItems = QuickSwitcherView.buildItems(store: store, query: "Remote Smoke")
                let qsOk = qsItems.contains(where: { $0.title == "Remote Smoke Shell" })
                record("remote_ghostty_io_and_labels", termOk && qsOk, "attached=\(rAttached) rendered=\(termOk) qsOk=\(qsOk)")

                // File RPC: uploadBytes + listDir + readFileRange + downloadFile
                let samplePayload = Data("fn main() { println!(\"hello from mac gui\"); }\n".utf8)
                let remoteFile = "/tmp/nt-mac-gui-smoke-\(Int(Date().timeIntervalSince1970)).rs"
                let upRes = try await store.uploadBytes(
                    nodeId: rId,
                    data: samplePayload,
                    fileName: "smoke.rs",
                    remotePath: remoteFile,
                    policy: "overwrite"
                )
                let dirRes = try await store.listDir(nodeId: rId, path: "/tmp")
                let readRes = try await store.readFileRange(nodeId: rId, path: upRes.finalPath)
                let localDl = FileManager.default.temporaryDirectory
                    .appendingPathComponent("nt-dl-\(UUID().uuidString).rs").path
                let dlBytes = try await store.downloadFile(nodeId: rId, remotePath: upRes.finalPath, localPath: localDl)
                let dlData = try? Data(contentsOf: URL(fileURLWithPath: localDl))
                try? FileManager.default.removeItem(atPath: localDl)

                let filesOk = upRes.bytesWritten == UInt64(samplePayload.count)
                    && dirRes.exists
                    && readRes.data == samplePayload
                    && dlBytes == UInt64(samplePayload.count)
                    && dlData == samplePayload
                    && store.transfers.items.count >= 2
                record(
                    "remote_file_rpc_and_transfers",
                    filesOk,
                    "up=\(upRes.bytesWritten) dl=\(dlBytes) transfers=\(store.transfers.items.count)"
                )

                // Agent OSC 9 detection + Acknowledge on remote host
                if let rSess = registry.currentSession(for: rSel) {
                    rSess.sendRawText("printf '\\033]9;Mac GUI Agent Finished\\007'\r")
                    let unreadSeen = await waitUntil(timeoutSec: 8) {
                        store.refreshSnapshot()
                        let w = store.nodes
                            .first(where: { $0.nodeId == rId })?
                            .windows.first(where: { $0.windowId == rWin.windowId })
                        return w?.agent.status == "done" && w?.agent.unread == true
                    }
                    store.acknowledgeAgent(nodeId: rId, windowId: rWin.windowId)
                    let ackCleared = await waitUntil(timeoutSec: 6) {
                        store.refreshSnapshot()
                        let w = store.nodes
                            .first(where: { $0.nodeId == rId })?
                            .windows.first(where: { $0.windowId == rWin.windowId })
                        return w?.agent.unread == false
                    }
                    record("remote_agent_osc9_and_ack", unreadSeen && ackCleared, "unreadSeen=\(unreadSeen) ackCleared=\(ackCleared)")
                }

                // Cleanup remote temp file via shell
                if let rSess = registry.currentSession(for: rSel) {
                    rSess.sendRawText("rm -f \(shellQuotePath(upRes.finalPath))\r")
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }

                // 4. Adjacent Window Cycling (⌘[ / ⌘])
                let rWin2 = try await store.createWindow(on: rId, group: "remote-smoke")
                remoteWinId2 = rWin2.windowId
                store.selectWindow(rSel)
                store.selectAdjacentWindow(delta: 1)
                let cycled = store.selection != rSel
                record("window_cycling_no_tabs", cycled, "afterCycle=\(store.selection?.windowId ?? "nil")")
            } catch {
                record("remote_suite", false, "error=\(error.localizedDescription)")
            }
        }

        // Clean up windows we created
        if let rId = remoteNodeId, let rWid = remoteWinId {
            registry.detachAndRemove(WindowSelection(nodeId: rId, windowId: rWid))
            try? await store.closeWindow(nodeId: rId, windowId: rWid)
        }
        if let rId = remoteNodeId, let rWid2 = remoteWinId2 {
            registry.detachAndRemove(WindowSelection(nodeId: rId, windowId: rWid2))
            try? await store.closeWindow(nodeId: rId, windowId: rWid2)
        }

        let passedAll = !checks.isEmpty && checks.allSatisfy(\.passed)
        let report = Report(bundleId: bundleId, passedAll: passedAll, checks: checks)
        if let reportPath = env["NYATERMINAL_SMOKE_REPORT"],
           let json = try? JSONEncoder().encode(report) {
            try? json.write(to: URL(fileURLWithPath: reportPath))
        }
        print("[MAC-SMOKE] FINAL: \(passedAll ? "ALL PASSED" : "FAILED") (\(checks.filter(\.passed).count)/\(checks.count))")
        fflush(stdout)
        exit(passedAll ? 0 : 1)
    }

    private static func waitUntil(timeoutSec: Double, condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        return condition()
    }
}

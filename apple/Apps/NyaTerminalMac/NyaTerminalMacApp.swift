import AppKit
import NyaApp
import NyaCore
import NyaFilesUI
import NyaTerminalUI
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

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Ensure AppKit never hijacks ⌘T for native window tabbing.
        NSWindow.allowsAutomaticWindowTabbing = false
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
    private let notifier = MacAgentNotifier()
    @Environment(\.openWindow) private var openWindow

    init() {
        notifier.requestAuthorization()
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

                Button("Fit This Screen") {
                    guard isMainWindowContext() else { return }
                    registry.currentSession(for: store.selection)?.takeSizeControl()
                }
                .keyboardShortcut("f", modifiers: [.shift, .command])
                .disabled(!menuState.hasSelection)
            }
        }

        // Dedicated System Settings-style window (760×580)
        Window("Settings", id: "settings") {
            SettingsWindowView(store: store)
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

    private func wireNotifications() {
        store.onAgentNotification = { alert in
            let prefs = store.preferences
            guard prefs.notificationsEnabled else { return }
            if alert.status == "done" && !prefs.notifyOnDone { return }
            if alert.status == "waiting" && !prefs.notifyOnWaiting { return }
            if alert.status == "error" && !prefs.notifyOnError { return }

            // Suppress only when this exact window is actively visible & key in the foreground.
            let mainVisibleAndKey = NSApp.keyWindow?.identifier == NyaTheme.mainWindowIdentifier
                && (NSApp.keyWindow?.isVisible ?? false)
            let target = WindowSelection(nodeId: alert.nodeId, windowId: alert.windowId)
            if NSApp.isActive && mainVisibleAndKey && store.selection == target {
                store.acknowledgeAgent(nodeId: alert.nodeId, windowId: alert.windowId)
                return
            }
            notifier.post(alert: alert, withSound: prefs.notificationSound)
        }

        notifier.onSelectWindow = { nodeId, windowId in
            Task { @MainActor in
                openWindow(id: "main")
                store.selection = WindowSelection(nodeId: nodeId, windowId: windowId)
                NSApp.activate(ignoringOtherApps: true)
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
    var onSelectWindow: ((String, String) -> Void)?

    func requestAuthorization() {
        // Avoid crashing if launched as a raw executable outside an .app bundle during CLI tests
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    func post(alert: CoreAgentAlert, withSound: Bool) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        let actor = alert.agentName ?? "Agent"
        switch alert.status {
        case "waiting":
            switch alert.blockedKind {
            case "permission":
                content.title = "\(actor) needs permission · \(alert.nodeName)"
            case "question":
                content.title = "\(actor) has a question · \(alert.nodeName)"
            case "auth":
                content.title = "\(actor) needs authentication · \(alert.nodeName)"
            default:
                content.title = "\(actor) needs input · \(alert.nodeName)"
            }
        case "error":
            content.title = "\(actor) failed · \(alert.nodeName)"
        default:
            content.title = "\(actor) finished · \(alert.nodeName)"
        }
        content.body = alert.summary ?? alert.windowTitle
        if withSound {
            content.sound = .default
        }
        content.userInfo = [
            "node_id": alert.nodeId,
            "window_id": alert.windowId,
        ]
        let req = UNNotificationRequest(
            identifier: "nyaterminal.agent.\(alert.nodeId).\(alert.windowId)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(req)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let options: UNNotificationPresentationOptions = notification.request.content.sound != nil
            ? [.banner, .sound]
            : [.banner]
        completionHandler(options)
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        if let nid = info["node_id"] as? String, let wid = info["window_id"] as? String {
            onSelectWindow?(nid, wid)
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

        // 1. Wait for local nyaterminald connection
        let localConnected = await waitUntil(timeoutSec: 12) {
            store.refreshSnapshot()
            return store.nodes.contains(where: { $0.nodeId == "local" && $0.connected })
                && store.localDaemonStatus != nil
        }
        let initialStatus = store.localDaemonStatus
        record(
            "local_daemon_connect",
            localConnected,
            "pid=\(initialStatus?.pid ?? 0) gen=\(initialStatus?.generation ?? 0) sock=\(store.localSocketPath ?? "nil")"
        )

        // 2. Wait for remote host via WSS relay (if configured)
        var remoteNodeId: String? = nil
        if expectRemote {
            let remoteReady = await waitUntil(timeoutSec: 15) {
                store.refreshSnapshot()
                return store.relayConnected
                    && store.nodes.contains(where: { $0.nodeId != "local" && $0.isHost && $0.connected })
            }
            let rNode = store.nodes.first(where: { $0.nodeId != "local" && $0.isHost && $0.connected })
            remoteNodeId = rNode?.nodeId
            record(
                "remote_host_connect",
                remoteReady && remoteNodeId != nil,
                "relay=\(store.relayConnected) node=\(rNode?.displayName ?? "none") carrier=\(rNode?.activeCarrier ?? "nil")"
            )
        }

        // 3. Create local window + apply universal labels (group, custom name, pinned) + verify Metal libghostty I/O
        var localWinId: String? = nil
        if localConnected {
            do {
                let win = try await store.createWindow(on: "local", group: "mac-smoke")
                localWinId = win.windowId
                try await store.patchWindowLabels(
                    nodeId: "local",
                    windowId: win.windowId,
                    set: [LabelKey.name: "Local Smoke Shell", LabelKey.pinned: "true"]
                )
                let sel = WindowSelection(nodeId: "local", windowId: win.windowId)
                store.selection = sel

                let attached = await waitUntil(timeoutSec: 8) {
                    registry.currentSession(for: sel)?.isAttached == true
                }
                if let sess = registry.currentSession(for: sel), attached {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    sess.sendRawText("export MAC_GUI_SECRET=alive_after_upgrade_777; echo \"GUI_LOCAL_OK_中文_$MAC_GUI_SECRET\"\r")
                    let rendered = await waitUntil(timeoutSec: 8) {
                        (sess.viewportText() ?? "").contains("GUI_LOCAL_OK_中文_alive_after_upgrade_777")
                    }
                    let labeledWin = store.nodes
                        .first(where: { $0.nodeId == "local" })?
                        .windows.first(where: { $0.windowId == win.windowId })
                    let titleOk = labeledWin.map(displayTitle(for:)) == "Local Smoke Shell"
                    record(
                        "local_ghostty_io_and_labels",
                        rendered && titleOk,
                        "rendered=\(rendered) title=\(labeledWin.map(displayTitle(for:)) ?? "nil")"
                    )
                } else {
                    record("local_ghostty_io_and_labels", false, "GhosttyWindowSession failed to attach")
                }
            } catch {
                record("local_ghostty_io_and_labels", false, "error=\(error.localizedDescription)")
            }
        }

        // 4. Live Preferences, Quick Switcher, SyntaxHighlighter & Sidebar Navigation
        do {
            let origSize = store.preferences.fontSize
            store.preferences.changeFontSize(by: 2)
            let bumped = store.preferences.fontSize == origSize + 2
            SharedGhosttyController.shared.apply(store.preferences)
            store.preferences.resetFontSize()
            let resetOk = store.preferences.fontSize == AppPreferences.defaultFontSize

            let qsItems = QuickSwitcherView.buildItems(store: store, query: "Local Smoke")
            let qsOk = qsItems.contains(where: { $0.title == "Local Smoke Shell" })

            let highlighted = SyntaxHighlighter.highlight(line: "func hello() -> Int { return 42 }", fileExtension: "swift")
            let hlOk = !highlighted.characters.isEmpty

            record(
                "ui_prefs_quickswitcher_highlighter",
                bumped && resetOk && qsOk && hlOk,
                "bumped=\(bumped) reset=\(resetOk) qsMatches=\(qsItems.count) hlLen=\(highlighted.characters.count)"
            )
        }

        // 5. Remote host (lyn) Ghostty Terminal I/O + File RPC + uploadBytes (clipboard PNG sim) + Agent OSC 9
        var remoteWinId: String? = nil
        if let rId = remoteNodeId {
            do {
                let rWin = try await store.createWindow(on: rId, group: "remote-lyn")
                remoteWinId = rWin.windowId
                let rSel = WindowSelection(nodeId: rId, windowId: rWin.windowId)
                store.selection = rSel

                let rAttached = await waitUntil(timeoutSec: 10) {
                    registry.currentSession(for: rSel)?.isAttached == true
                }
                var termOk = false
                if let rSess = registry.currentSession(for: rSel), rAttached {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    rSess.sendRawText("echo \"LYN_GUI_RENDER_OK_$(uname -s)\"\r")
                    termOk = await waitUntil(timeoutSec: 8) {
                        (rSess.viewportText() ?? "").contains("LYN_GUI_RENDER_OK_Linux")
                    }
                }
                record("remote_lyn_ghostty_io", termOk, "attached=\(rAttached) renderedLinux=\(termOk)")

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
                    "remote_lyn_file_rpc_and_transfers",
                    filesOk,
                    "up=\(upRes.bytesWritten) dl=\(dlBytes) transfers=\(store.transfers.items.count)"
                )

                // Agent OSC 9 detection + Acknowledge on remote lyn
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
                    record("remote_lyn_agent_osc9_and_ack", unreadSeen && ackCleared, "unreadSeen=\(unreadSeen) ackCleared=\(ackCleared)")
                }

                // Cleanup remote temp file on lyn via shell
                if let rSess = registry.currentSession(for: rSel) {
                    rSess.sendRawText("rm -f \(shellQuotePath(upRes.finalPath))\r")
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            } catch {
                record("remote_lyn_suite", false, "error=\(error.localizedDescription)")
            }
        }

        // 6. Zero-Downtime Local nyaterminald Hot Upgrade directly through FleetStore + Ghostty auto-reattach!
        if let lWid = localWinId, let before = initialStatus {
            let lSel = WindowSelection(nodeId: "local", windowId: lWid)
            store.selection = lSel
            try? await Task.sleep(nanoseconds: 250_000_000)
            do {
                try await store.upgradeLocalDaemon()
                let after = store.localDaemonStatus
                let genUp = (after?.pid == before.pid) && ((after?.generation ?? 0) == before.generation + 1)
                let reattached = await waitUntil(timeoutSec: 8) {
                    registry.currentSession(for: lSel)?.isAttached == true
                }
                var survivedEnv = false
                if let sess = registry.currentSession(for: lSel), reattached {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    sess.sendRawText("echo \"HOT_UPGRADE_GUI_SURVIVED_$MAC_GUI_SECRET\"\r")
                    survivedEnv = await waitUntil(timeoutSec: 8) {
                        (sess.viewportText() ?? "").contains("HOT_UPGRADE_GUI_SURVIVED_alive_after_upgrade_777")
                    }
                }
                record(
                    "local_daemon_zero_downtime_hot_upgrade_in_gui",
                    genUp && reattached && survivedEnv,
                    "pid \(before.pid)->\(after?.pid ?? 0) gen \(before.generation)->\(after?.generation ?? 0) reattached=\(reattached) survivedEnv=\(survivedEnv)"
                )
            } catch {
                record("local_daemon_zero_downtime_hot_upgrade_in_gui", false, "error=\(error.localizedDescription)")
            }
        }

        // 7. Adjacent Window Cycling (⌘[ / ⌘]) & Window Closing Cleanup
        if let lWid = localWinId, let rId = remoteNodeId, let rWid = remoteWinId {
            let lSel = WindowSelection(nodeId: "local", windowId: lWid)
            let rSel = WindowSelection(nodeId: rId, windowId: rWid)
            store.selection = lSel
            store.selectAdjacentWindow(delta: 1)
            let cycled = store.selection == rSel || store.selection != lSel
            record("window_cycling_no_tabs", cycled, "afterCycle=\(store.selection?.windowId ?? "nil")")
        }

        // Clean up windows we created
        if let lWid = localWinId {
            registry.detachAndRemove(WindowSelection(nodeId: "local", windowId: lWid))
            try? await store.closeWindow(nodeId: "local", windowId: lWid)
        }
        if let rId = remoteNodeId, let rWid = remoteWinId {
            registry.detachAndRemove(WindowSelection(nodeId: rId, windowId: rWid))
            try? await store.closeWindow(nodeId: rId, windowId: rWid)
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

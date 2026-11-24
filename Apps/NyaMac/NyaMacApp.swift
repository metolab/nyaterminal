import AppComposition
import AppKit
import Combine
import FeatureTerminal
import FeatureWorkspace
import SwiftUI

enum L10n {
    static func text(_ key: String.LocalizationValue) -> String {
        String(localized: key)
    }
}

/// `Commands` do not follow `@Observable` state, only `ObservableObject`. The window keeps this in step.
@MainActor
final class MenuState: ObservableObject {
    @Published var hasSelectedHost = false
    @Published var hasSelectedKey = false
    /// Whether the main window is in front, for what ⌘W closes: a tab in it, or else the window in front.
    @Published var mainWindowIsKey = true
    @Published var canCloseTab = false
    /// The main window, as `MainWindowReader` finds it.
    weak var mainWindow: NSWindow?
}

@main
struct NyaMacApp: App {
    @State private var graph: AppGraph
    @StateObject private var menuState = MenuState()
    /// Made with the app, as the system's notification center wants its delegate before launching ends.
    private let notices: MacNotifications

    init() {
        SettingsWindow.forgetFramesOffEveryScreen()
        let notices = MacNotifications()
        self.notices = notices
        _graph = State(initialValue: AppGraph(notices: notices))
    }

    var body: some Scene {
        Window(Text(verbatim: "Nya Terminal"), id: "main") {
            MainWindow(graph: graph, menuState: menuState, notices: notices)
                .task { await runAutomationIfRequested() }
        }
        .defaultSize(width: 1040, height: 760)
        // One line of chrome: the traffic lights and a workspace's header share the system's most compact toolbar. A header drawn in
        // the band of a hidden title bar could not be pressed: AppKit keeps presses there for the title bar. See docs/ARCHITECTURE.md.
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .commands {
            // View › Toggle Sidebar (⌃⌘S), as the system's split view has it. The window draws its own columns, see `SidebarSplit`.
            CommandGroup(replacing: .sidebar) {
                Button(L10n.text("menu.toggleSidebar")) { graph.sidebarShown.toggle() }
                    .keyboardShortcut("s", modifiers: [.control, .command])
            }
            SettingsCommand()
            CloseCommands(model: graph.workspace, state: menuState)
            NyaCommands(actions: graph.commands, state: menuState)
            WorkspaceMenus(model: graph.workspace, state: graph.workspaceMenuState)
            TerminalMenus(hub: graph.terminals)
        }

        // A window of its own, as System Settings is, not the `Settings` scene: that scene's toolbar is a preferences window's, which
        // ignores `windowToolbarStyle`, centres the title and puts any item on a row under it, so a back button came out as a tall
        // capsule there, and the sidebar's glass started under the taller toolbar, away from the traffic lights. The app menu's
        // Settings… opens it, see `SettingsCommand`.
        Window(L10n.text("settings.window"), id: SettingsWindow.id) {
            SettingsRootView(graph: graph)
        }
        // System Settings' toolbar: the traffic lights over the sidebar, and the page's title with any back button on one line beside.
        .windowToolbarStyle(.unified)
        // In the middle of the screen the first time, as a Mac app's Settings opens. Where a person moves it is then kept by the
        // system, under `NSWindow Frame settings`.
        .defaultPosition(.center)
        // A size a person sets, from the content's minimum, rather than the content's ideal: that differs from page to page, and the
        // window grew and shrank under the sidebar as a person went through them.
        .windowResizability(.contentMinSize)
    }

    private func runAutomationIfRequested() async {
        #if DEBUG
        await graph.start()
        await graph.runAutomationIfRequested(surface: MacAutomationSurface())
        #endif
    }
}

/// A view of its own, because only a view's body tracks `@Observable` reads.
struct MainWindow: View {
    let graph: AppGraph
    let menuState: MenuState
    let notices: MacNotifications
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        AppRootView(graph: graph)
            .frame(minWidth: 760, minHeight: 480)
            .onChange(of: graph.commands.hasSelectedHost, initial: true) { menuState.hasSelectedHost = $1 }
            .onChange(of: graph.commands.hasSelectedKey, initial: true) { menuState.hasSelectedKey = $1 }
            .onChange(of: graph.workspace.canActOnWorkspace, initial: true) { menuState.canCloseTab = $1 }
            .background(MainWindowReader(state: menuState))
            // Hosts and keys are kept in Settings, which is a window of its own here.
            .onChange(of: graph.settingsRequests) { openWindow(id: SettingsWindow.id) }
            // CloudKit's pushes tell the sync engine that another device changed something. It handles them itself.
            .onChange(of: graph.cloud.wantsPushes, initial: true) { _, wants in
                if wants { NSApplication.shared.registerForRemoteNotifications() }
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                graph.connectivityMayHaveChanged()
            }
            // A notice opened: this window, in front, or open again if it was closed. The action outlives the window.
            .onAppear { [openWindow] in notices.showMainWindow = { openWindow(id: "main") } }
    }
}

/// File › Close Tab (⌘W), in place of the system's Close: in the main window ⌘W closes the current tab, as a terminal's and a
/// browser's do, rather than the window and with it the app's whole view. In any other window, such as Settings, it closes that
/// window. Close Window (⇧⌘W) closes whichever window is in front.
struct CloseCommands: Commands {
    let model: WorkspaceModel
    @ObservedObject var state: MenuState

    var body: some Commands {
        CommandGroup(replacing: .saveItem) {
            if state.mainWindowIsKey {
                Button(L10n.text("menu.closeTab")) { closeTabOrWindow() }
                    .keyboardShortcut("w")
                    .disabled(!state.canCloseTab)
            } else {
                Button(L10n.text("menu.close")) { closeTabOrWindow() }
                    .keyboardShortcut("w")
            }
            Button(L10n.text("menu.closeWindow")) { NSApp.keyWindow?.performClose(nil) }
                .keyboardShortcut("w", modifiers: [.command, .shift])
        }
    }

    private func closeTabOrWindow() {
        let key = NSApp.keyWindow
        // With nothing key, as in a scripted run in the background, the main window is the one meant.
        if key == nil || key === state.mainWindow {
            model.closeCurrentTab()
        } else if key?.sheetParent == nil {
            key?.performClose(nil)
        }
    }
}

/// Finds the window the main view is in, and follows whether it is key.
private struct MainWindowReader: NSViewRepresentable {
    let state: MenuState

    func makeNSView(context: Context) -> NSView { Reader(state: state) }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Reader: NSView {
        let state: MenuState
        private var observers: [NSObjectProtocol] = []

        init(state: MenuState) {
            self.state = state
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            state.mainWindow = window
            // Any window's turn as key: the main window's sheet takes it from the main window, and leaves ⌘W with the tab.
            let center = NotificationCenter.default
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.follow() }
                })
            }
            follow()
        }

        private func follow() {
            guard let window else { return }
            let key = NSApp.keyWindow
            let isKey = key == nil || key === window || key?.sheetParent === window
            if state.mainWindowIsKey != isKey { state.mainWindowIsKey = isKey }
        }
    }
}

enum SettingsWindow {
    static let id = "settings"

    /// Forgets a window's saved frame that no screen shows, so that `defaultPosition` places it again. AppKit would open it at the
    /// nearest screen's edge instead, which put Settings in a corner: a scripted run before build 9 saved its windows' frames from far
    /// off screen (see `MacAutomationBackground`), and a display that has been unplugged leaves one too.
    static func forgetFramesOffEveryScreen() {
        let defaults = UserDefaults.standard
        // The `Settings` scene's, from before Settings was a window of its own. Nothing reads it now.
        defaults.removeObject(forKey: "NSWindow Frame com_apple_SwiftUI_Settings_window")
        let screens = NSScreen.screens.map(\.visibleFrame)
        guard !screens.isEmpty else { return }
        for name in [id, "main"] {
            let key = "NSWindow Frame \(name)"
            guard let saved = defaults.string(forKey: key) else { continue }
            // "x y width height", then the screen's frame when it was saved.
            let numbers = saved.split(separator: " ").compactMap { Double($0) }
            guard numbers.count >= 4 else { continue }
            let frame = NSRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
            let middle = NSPoint(x: frame.midX, y: frame.midY)
            if !screens.contains(where: { $0.contains(middle) }) { defaults.removeObject(forKey: key) }
        }
    }
}

/// The app menu's Settings… (⌘,), which the `Settings` scene would add itself, for Settings' own window.
struct SettingsCommand: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button(L10n.text("menu.settings")) { openWindow(id: SettingsWindow.id) }
                .accessibilityIdentifier("menu.settings")
                .keyboardShortcut(",")
        }
    }
}

/// The menus and their shortcuts.
struct NyaCommands: Commands {
    let actions: AppCommandActions
    @ObservedObject var state: MenuState

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button(L10n.text("menu.newHost")) { actions.newHost() }
                .accessibilityIdentifier("menu.newHost")
                .keyboardShortcut("n")
            Button(L10n.text("menu.generateKey")) { actions.generateKey() }
                .accessibilityIdentifier("menu.generateKey")
                .keyboardShortcut("n", modifiers: [.command, .option])
            Button(L10n.text("menu.importKey")) { actions.importKey() }
                .accessibilityIdentifier("menu.importKey")
                .keyboardShortcut("i", modifiers: [.command, .shift])
        }
        CommandMenu(L10n.text("menu.host")) {
            Button(L10n.text("menu.testConnection")) { actions.testSelectedHost() }
                .accessibilityIdentifier("menu.testConnection")
                .keyboardShortcut("t", modifiers: [.command, .option])
                .disabled(!state.hasSelectedHost)
            Button(L10n.text("menu.editHost")) { actions.editSelectedHost() }
                .accessibilityIdentifier("menu.editHost")
                .keyboardShortcut("e")
                .disabled(!state.hasSelectedHost)
            Divider()
            Button(L10n.text("menu.delete")) { deleteWhatHasTheKeyboard() }
                .accessibilityIdentifier("menu.delete")
                .keyboardShortcut(.delete)
                .disabled(!state.hasSelectedHost && !state.hasSelectedKey)
        }
    }

    /// A Files list with the keyboard deletes its files, as the Finder's ⌘⌫ does; otherwise the host or key Settings shows goes. From
    /// the main window's first responder when nothing is key, as in a scripted run in the background.
    private func deleteWhatHasTheKeyboard() {
        let window = NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible && $0.canBecomeMain }
        if window?.firstResponder?.tryToPerform(AppCommandActions.deleteSelectedFiles, with: nil) == true { return }
        actions.deleteSelection()
    }
}

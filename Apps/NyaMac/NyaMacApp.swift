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
}

@main
struct NyaMacApp: App {
    @State private var graph = AppGraph()
    @StateObject private var menuState = MenuState()

    var body: some Scene {
        Window("nyaterminal", id: "main") {
            MainWindow(graph: graph, menuState: menuState)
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
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        AppRootView(graph: graph)
            .frame(minWidth: 760, minHeight: 480)
            .onChange(of: graph.commands.hasSelectedHost, initial: true) { menuState.hasSelectedHost = $1 }
            .onChange(of: graph.commands.hasSelectedKey, initial: true) { menuState.hasSelectedKey = $1 }
            // Hosts and keys are kept in Settings, which is a window of its own here.
            .onChange(of: graph.settingsRequests) { openWindow(id: SettingsWindow.id) }
            // CloudKit's pushes tell the sync engine that another device changed something. It handles them itself.
            .onChange(of: graph.cloud.wantsPushes, initial: true) { _, wants in
                if wants { NSApplication.shared.registerForRemoteNotifications() }
            }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
                graph.connectivityMayHaveChanged()
            }
    }
}

enum SettingsWindow {
    static let id = "settings"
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
            Button(L10n.text("menu.delete")) { actions.deleteSelection() }
                .accessibilityIdentifier("menu.delete")
                .keyboardShortcut(.delete)
                .disabled(!state.hasSelectedHost && !state.hasSelectedKey)
        }
    }
}

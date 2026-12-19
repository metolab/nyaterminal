import NyaApp
import NyaCore
import SwiftUI

@main
struct NyaTerminalIOSApp: App {
    @State private var store = FleetStore()
    @State private var registry = AppSessionRegistry()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            NyaRootView(store: store, registry: registry)
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        store.pokeConnectivity()
                        store.refreshSnapshot()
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
                Button("Close Window") {
                    guard let sel = store.selection else { return }
                    registry.detachAndRemove(sel)
                    Task { try? await store.closeWindow(nodeId: sel.nodeId, windowId: sel.windowId) }
                }
                .keyboardShortcut("w", modifiers: .command)
                .disabled(store.selection == nil)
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

                Divider()

                Button("Fit This Screen") {
                    registry.currentSession(for: store.selection)?.takeSizeControl()
                }
                .keyboardShortcut("f", modifiers: [.shift, .command])
                .disabled(store.selection == nil)

                Button(store.preferences.showIOSComposeBar ? "Hide Compose Bar" : "Show Compose Bar") {
                    store.preferences.showIOSComposeBar.toggle()
                }
                .keyboardShortcut("b", modifiers: [.shift, .command])
            }
        }
    }
}

import NyaApp
import NyaCore
import SwiftUI

@main
struct NyaTerminalIOSApp: App {
    @State private var store = FleetStore()
    @State private var registry = AppSessionRegistry()

    var body: some Scene {
        WindowGroup {
            NyaRootView(store: store, registry: registry)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Window") {
                    guard let target = store.selectedNode() ?? store.orderedNodes().first(where: { $0.connected }) else { return }
                    Task { _ = try? await store.createWindow(on: target.nodeId) }
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("New Window in Current Directory") {
                    guard let target = store.currentDirectoryWindowTarget() else { return }
                    Task { _ = try? await store.createWindow(on: target.nodeId, cwd: target.cwd) }
                }
                .keyboardShortcut("t", modifiers: .command)
            }
        }
    }
}

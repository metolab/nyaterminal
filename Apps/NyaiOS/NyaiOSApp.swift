import AppComposition
import FeatureTerminal
import FeatureWorkspace
import SwiftUI
import UIKit

@main
struct NyaiOSApp: App {
    @State private var graph = AppGraph()

    var body: some Scene {
        WindowGroup {
            AppRootView(graph: graph)
                // CloudKit's pushes tell the sync engine that another device changed something. It handles them itself.
                .onChange(of: graph.cloud.wantsPushes, initial: true) { _, wants in
                    if wants { UIApplication.shared.registerForRemoteNotifications() }
                }
        }
        .commands {
            WorkspaceMenus(model: graph.workspace, state: graph.workspaceMenuState)
            TerminalMenus(hub: graph.terminals)
        }
    }
}

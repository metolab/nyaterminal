import AppComposition
import FeatureTerminal
import FeatureWorkspace
import SwiftUI

@main
struct NyaiOSApp: App {
    @State private var graph = AppGraph()

    var body: some Scene {
        WindowGroup {
            AppRootView(graph: graph)
        }
        .commands {
            WorkspaceMenus(model: graph.workspace, state: graph.workspaceMenuState)
            TerminalMenus(hub: graph.terminals)
        }
    }
}

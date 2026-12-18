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
    }
}

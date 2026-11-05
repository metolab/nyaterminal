import SwiftUI
#if os(macOS)
import AppKit
#endif

/// The one sidebar row under the pointer, kept for the whole list rather than by each row. Each row kept its own, and a row whose
/// pointer left without SwiftUI saying so stayed lit beside the selected one until the pointer came back over it: the exit goes
/// missing when a row's view is made anew under the pointer (a press chooses it and it redraws, a drag moves it), while a context menu
/// holds the pointer, or when the pointer leaves the window as the app goes to the back. With one value, going onto any other row
/// takes the light from the last, and leaving the list or the app takes it from all. A Mac's: iOS has the system's highlight.
@MainActor @Observable
public final class SidebarHover {
    public private(set) var row: AnyHashable?

    public init() {}

    func enter(_ id: AnyHashable) {
        if row != id { row = id }
    }

    /// Only the row that has it gives it up: a late exit from the last row must not take it from the next.
    func leave(_ id: AnyHashable) {
        if row == id { row = nil }
    }

    func clear() {
        if row != nil { row = nil }
    }
}

public extension EnvironmentValues {
    @Entry var nyaSidebarHover: SidebarHover?
}

public extension View {
    /// Holds the hover of the `nyaSidebarRow`s in it. On a Mac; nothing on iOS.
    func nyaSidebarHoverScope() -> some View {
        modifier(SidebarHoverScope())
    }
}

private struct SidebarHoverScope: ViewModifier {
    @State private var hover = SidebarHover()

    func body(content: Content) -> some View {
        #if os(macOS)
        content
            .environment(\.nyaSidebarHover, hover)
            // The list is one view that stays, so its own exit comes when a row's did not.
            .onHover { inside in if !inside { hover.clear() } }
            // Not on a window giving up the keyboard: a sheet closing says so in the middle of the window's layout, and a change
            // to what views read then crashed SwiftUI (the workspace scenario, as its close dialog went).
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                hover.clear()
            }
        #else
        content
        #endif
    }
}

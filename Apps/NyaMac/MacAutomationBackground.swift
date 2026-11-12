#if DEBUG
import AppKit
import Quartz

/// A scripted run out of the way of the person at the Mac: the app never becomes active, its window is off every screen, and so is
/// Quick Look's panel. `NYA_UI_FOREGROUND=1` brings back the old way, active and on screen, for watching a run.
///
/// An app that is not active has no key window, and AppKit gives key events to the key window, so the events posted here are handed
/// to the window by a local monitor, the way `NSApplication` would: the menus' key equivalents, then the window's, then the window.
/// A control key goes through the window's key equivalents twice, which is what libghostty's own replay does through `NSApp`.
@MainActor
enum MacAutomationBackground {
    static let isOn = ProcessInfo.processInfo.environment["NYA_UI_FOREGROUND"] != "1"
    /// Far from any screen, where a window still draws and can be read.
    static let offscreen = NSPoint(x: -30000, y: -30000)

    static func prepare(_ window: NSWindow?) {
        NSApp.setActivationPolicy(.accessory)
        window.map(park)
        window?.orderFrontRegardless()
        window?.setFrameOrigin(offscreen)
        _ = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
            guard !NSApp.isActive, let window = event.window ?? NSApp.windows.first(where: \.canBecomeMain) else {
                return event
            }
            deliver(event, to: window)
            return nil
        }
        // Every window the app opens goes there too: Settings, and Quick Look's panel, which floats over everything. Not sheets, which
        // go with their window, nor menus.
        NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                for window in NSApp.windows where window.isVisible && window.sheetParent == nil
                    && (window.styleMask.contains(.titled) || window is QLPreviewPanel)
                    && window.frame.origin != offscreen && window.alphaValue > 0 {
                    if let panel = window as? QLPreviewPanel {
                        // Clear and out of the pointer's way. Moved off screen it did not draw, which a panel on screen does.
                        panel.hidesOnDeactivate = false
                        panel.alphaValue = 0
                        panel.ignoresMouseEvents = true
                    } else {
                        park(window)
                    }
                }
            }
        }
    }

    /// Off screen, without saving that frame: the run shares the app's defaults with the person's own copy, which would then open
    /// its windows from there, at a screen's edge.
    private static func park(_ window: NSWindow) {
        window.setFrameAutosaveName("")
        window.setFrameOrigin(offscreen)
    }

    private static func deliver(_ event: NSEvent, to window: NSWindow) {
        let isCommand = event.type == .keyDown && !event.modifierFlags.isDisjoint(with: [.control, .command])
        if isCommand {
            if NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return }
            if window.performKeyEquivalent(with: event) || window.performKeyEquivalent(with: event) { return }
        }
        window.sendEvent(event)
    }

    /// A mouse event through `NSWindow.sendEvent`, as AppKit delivers a person's: its hit testing, and SwiftUI's gestures, which
    /// a view's `mouseDown` called directly never reaches, so a drag in the sidebar did nothing and the Files button stayed shut.
    /// An app that is not active has no key window, and a window that is not key takes a first click for itself, to come forward,
    /// unless the view under it accepts the click: in the background that is every click, so the view under a press is made to
    /// accept it, which is what a person's click in the key window gets. Nothing is made active: a window that takes the click
    /// does not ask, as a probe that blocked every activation found.
    static func send(_ event: NSEvent, in window: NSWindow) {
        let root = window.contentView?.superview ?? window.contentView
        if [.leftMouseDown, .rightMouseDown].contains(event.type), let hit = root?.hitTest(event.locationInWindow) {
            acceptsFirstMouse(hit)
        }
        window.sendEvent(event)
    }

    /// As in the active app a person works in. AppKit's table takes a press in an app that is not active as the press that makes it
    /// active, and selects nothing, as a first click on another app's window does: a probe sending the same press through the window
    /// selected a row only with `isActive` true. So for the length of `body` it says so, and nothing is made active.
    static func asActive(_ body: () -> Void) {
        let selector = #selector(getter: NSApplication.isActive)
        guard let method = class_getInstanceMethod(NSApplication.self, selector) else { return body() }
        let original = method_getImplementation(method)
        let active: @convention(block) (NSApplication) -> Bool = { _ in true }
        method_setImplementation(method, imp_implementationWithBlock(active))
        defer { method_setImplementation(method, original) }
        body()
    }

    /// Once for each class, for the rest of the run: a view that accepts the click already, as each after the first of its class
    /// does, is left as it is.
    private static func acceptsFirstMouse(_ view: NSView) {
        guard !view.acceptsFirstMouse(for: nil) else { return }
        let type: AnyClass = Swift.type(of: view)
        let selector = #selector(NSView.acceptsFirstMouse(for:))
        guard let method = class_getInstanceMethod(type, selector) else { return }
        let accept: @convention(block) (NSView, NSEvent?) -> Bool = { _, _ in true }
        let encoding = method_getTypeEncoding(method)
        class_replaceMethod(type, selector, imp_implementationWithBlock(accept), encoding)
    }
}
#endif

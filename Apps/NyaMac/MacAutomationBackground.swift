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
        window?.setFrameOrigin(offscreen)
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
                        window.setFrameOrigin(offscreen)
                    }
                }
            }
        }
    }

    private static func deliver(_ event: NSEvent, to window: NSWindow) {
        let isCommand = event.type == .keyDown && !event.modifierFlags.isDisjoint(with: [.control, .command])
        if isCommand {
            if NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return }
            if window.performKeyEquivalent(with: event) || window.performKeyEquivalent(with: event) { return }
        }
        window.sendEvent(event)
    }

    /// A press to the view the window's hit test finds, as `NSWindow.sendEvent` would deliver it to a key window. Not through
    /// `sendEvent` here: a window that is not key takes a first click for itself, and asks to make the app active.
    static func send(_ event: NSEvent, in window: NSWindow) {
        guard let root = window.contentView?.superview ?? window.contentView,
              let hit = root.hitTest(event.locationInWindow) else { return }
        switch event.type {
        case .leftMouseDown: hit.mouseDown(with: event)
        case .leftMouseUp: hit.mouseUp(with: event)
        case .leftMouseDragged: hit.mouseDragged(with: event)
        case .rightMouseDown: hit.rightMouseDown(with: event)
        case .rightMouseUp: hit.rightMouseUp(with: event)
        default: window.sendEvent(event)
        }
    }
}
#endif

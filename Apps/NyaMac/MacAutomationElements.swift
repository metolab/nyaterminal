#if DEBUG
import AppComposition
import AppKit

/// A press where a person's would land, through the window's own hit testing: so a view lying over a control, or a title bar in front
/// of it, takes the press, and the test fails.
extension MacAutomationSurface {
    func press(atWindowPoint location: CGPoint) {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) else { return }
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            )
        }
        guard let press = event(.leftMouseDown), let release = event(.leftMouseUp) else { return }
        // A control tracks a press in a loop of its own until the release comes from the queue, as a person's does: so the release
        // is queued first, and the press sent. In the background, to the view the window's hit test finds, as `sendEvent` would.
        NSApp.postEvent(release, atStart: true)
        if MacAutomationBackground.isOn {
            MacAutomationBackground.send(press, in: window)
        } else {
            window.sendEvent(press)
        }
    }
}
#endif

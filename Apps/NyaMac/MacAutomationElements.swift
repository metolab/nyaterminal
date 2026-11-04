#if DEBUG
import AppComposition
import AppKit

/// A press where a person's would land, through the window's own hit testing: so a view lying over a control, or a title bar in front
/// of it, takes the press, and the test fails.
extension MacAutomationSurface {
    func press(atWindowPoint location: CGPoint, inWindow number: Int) {
        guard let window = NSApp.window(withWindowNumber: number) else { return }
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            )
        }
        guard let press = event(.leftMouseDown), let release = event(.leftMouseUp) else { return }
        // A control tracks a press in a loop of its own until the release comes from the queue, as a person's does: so the release
        // is queued first, and the press sent. In the background too through the window (`MacAutomationBackground.send`).
        NSApp.postEvent(release, atStart: true)
        if MacAutomationBackground.isOn {
            MacAutomationBackground.send(press, in: window)
        } else {
            window.sendEvent(press)
        }
    }

    func drag(from: CGPoint, to: CGPoint, inWindow number: Int, midway: @MainActor () async -> Void) async {
        guard let window = NSApp.window(withWindowNumber: number) else { return }
        func send(_ type: NSEvent.EventType, at location: CGPoint) {
            guard let event = NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: number, context: nil, eventNumber: 1, clickCount: 1,
                pressure: type == .leftMouseUp ? 0 : 1
            ) else { return }
            if MacAutomationBackground.isOn {
                MacAutomationBackground.send(event, in: window)
            } else {
                window.sendEvent(event)
            }
        }
        let steps = max(Int(max(abs(to.x - from.x), abs(to.y - from.y)) / 4), 1)
        send(.leftMouseDown, at: from)
        for step in 1...steps {
            try? await Task.sleep(for: .milliseconds(12))
            let part = CGFloat(step) / CGFloat(steps)
            send(.leftMouseDragged, at: CGPoint(x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part))
        }
        try? await Task.sleep(for: .milliseconds(60))
        await midway()
        send(.leftMouseUp, at: to)
    }
}
#endif

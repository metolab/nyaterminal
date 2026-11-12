#if DEBUG
import AppComposition
import AppKit

/// A press where a person's would land, through the window's own hit testing: so a view lying over a control, or a title bar in front
/// of it, takes the press, and the test fails.
extension MacAutomationSurface {
    func press(atWindowPoint location: CGPoint, inWindow number: Int) {
        press(atWindowPoint: location, inWindow: number, asActive: false)
    }

    func pressInActiveApp(atWindowPoint location: CGPoint, inWindow number: Int) {
        press(atWindowPoint: location, inWindow: number, asActive: true)
    }

    private func press(atWindowPoint location: CGPoint, inWindow number: Int, asActive: Bool) {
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
        if MacAutomationBackground.isOn, asActive {
            MacAutomationBackground.asActive { MacAutomationBackground.send(press, in: window) }
        } else if MacAutomationBackground.isOn {
            MacAutomationBackground.send(press, in: window)
        } else {
            window.sendEvent(press)
        }
    }

    /// A dialog's button, as a person's click ends it: AppKit closes the sheet first and SwiftUI hears of it after. One dismissed by
    /// setting its state instead ended the sheet inside a layout pass, and now and then crashed there (`NSSheetMoveHelper closeSheet`).
    func pressSheetButton(title: String) -> Bool {
        guard let sheet = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain })?.attachedSheet,
              let button = Self.button(titled: title, in: sheet.contentView) else { return false }
        button.performClick(nil)
        return true
    }

    func contextMenuItems(atWindowPoint location: CGPoint, inWindow number: Int) -> [String] {
        guard let menu = Self.contextMenu(at: location, inWindow: number) else { return [] }
        return Self.identifiers(in: menu)
    }

    func pressContextMenuItem(_ identifier: String, atWindowPoint location: CGPoint, inWindow number: Int) -> Bool {
        guard let menu = Self.contextMenu(at: location, inWindow: number),
              let (parent, index) = Self.item(identifier, in: menu) else { return false }
        parent.performActionForItem(at: index)
        return true
    }

    /// As AppKit finds a right click's menu: the view under the point asked first, then each view it is in. Read, not opened: an open
    /// menu runs a loop of its own until a person closes it. Brought up to date as opening it would.
    private static func contextMenu(at location: CGPoint, inWindow number: Int) -> NSMenu? {
        guard let window = NSApp.window(withWindowNumber: number),
              let root = window.contentView?.superview ?? window.contentView,
              let event = NSEvent.mouseEvent(
                  with: .rightMouseDown, location: location, modifierFlags: [],
                  timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: number, context: nil, eventNumber: 1,
                  clickCount: 1, pressure: 1
              ) else { return nil }
        var view = root.hitTest(location)
        while let current = view {
            if let menu = current.menu(for: event) {
                menu.delegate?.menuNeedsUpdate?(menu)
                menu.update()
                return menu
            }
            view = current.superview
        }
        return nil
    }

    private static func identifiers(in menu: NSMenu) -> [String] {
        menu.items.flatMap { item in
            [item.accessibilityIdentifier()].filter { !$0.isEmpty } + (item.submenu.map(identifiers) ?? [])
        }
    }

    private static func item(_ identifier: String, in menu: NSMenu) -> (NSMenu, Int)? {
        for (index, item) in menu.items.enumerated() {
            if item.accessibilityIdentifier() == identifier { return (menu, index) }
            if let submenu = item.submenu, let found = Self.item(identifier, in: submenu) { return found }
        }
        return nil
    }

    private static func button(titled title: String, in view: NSView?) -> NSButton? {
        guard let view else { return nil }
        if let button = view as? NSButton, button.title == title { return button }
        for child in view.subviews {
            if let found = button(titled: title, in: child) { return found }
        }
        return nil
    }

    /// A move from `previous` (nil: from outside the window), and the entering and leaving of the tracking areas it crosses, through
    /// `NSWindow.sendEvent`. The window server makes those for a person's pointer, and SwiftUI's `onHover` follows only them: a move
    /// sent alone showed nothing under the pointer. By view, not by area: SwiftUI puts new tracking areas in place of its old ones as
    /// it lays out, as a dialog coming and going made it do, and a leaving sent to the old ones went nowhere.
    func hover(from previous: CGPoint?, to location: CGPoint, inWindow number: Int) {
        guard let window = NSApp.window(withWindowNumber: number),
              let root = window.contentView?.superview ?? window.contentView else { return }
        func areas(of view: NSView) -> [NSTrackingArea] {
            view.trackingAreas.filter { $0.options.contains(.mouseEnteredAndExited) }
        }
        func contains(_ area: NSTrackingArea, of view: NSView, _ point: CGPoint) -> Bool {
            let rect = area.options.contains(.inVisibleRect) ? view.visibleRect : area.rect
            return rect.contains(view.convert(point, from: nil))
        }
        func views(under point: CGPoint?) -> [NSView] {
            guard let point else { return [] }
            var found: [NSView] = []
            func walk(_ view: NSView) {
                if areas(of: view).contains(where: { contains($0, of: view, point) }) { found.append(view) }
                view.subviews.forEach(walk)
            }
            walk(root)
            return found
        }
        let (before, under) = (views(under: previous), views(under: location))
        func send(_ type: NSEvent.EventType, _ area: NSTrackingArea) {
            guard let event = NSEvent.enterExitEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: number, context: nil, eventNumber: 0,
                trackingNumber: Int(bitPattern: Unmanaged.passUnretained(area).toOpaque()), userData: nil
            ) else { return }
            window.sendEvent(event)
        }
        for view in before where !under.contains(where: { $0 === view }) {
            areas(of: view).forEach { send(.mouseExited, $0) }
        }
        for view in under where !before.contains(where: { $0 === view }) {
            areas(of: view).filter { contains($0, of: view, location) }.forEach { send(.mouseEntered, $0) }
        }
        guard let moved = NSEvent.mouseEvent(
            with: .mouseMoved, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: number, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
        ) else { return }
        window.sendEvent(moved)
        // A move within a tracking area goes to the area's owner, as AppKit hands it there: a toolbar item's view tracks the whole
        // window, so the pointer never leaves it, and its moves are how SwiftUI learns it is no longer over a tab.
        for view in under {
            for area in areas(of: view) where area.options.contains(.mouseMoved) && contains(area, of: view, location) {
                (area.owner as? NSResponder)?.mouseMoved(with: moved)
            }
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

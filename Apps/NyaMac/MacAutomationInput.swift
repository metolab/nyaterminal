#if DEBUG
import AppComposition
import AppKit
import CoreImage
import IOSurface
import Quartz

private struct AutomationClickFailure: Error, CustomStringConvertible {
    let suffix: String
    var description: String { "no view identified by \(suffix)" }
}

private struct AutomationNotKey: Error, CustomStringConvertible {
    var description: String { "the window did not become key: another app may be in front" }
}

private final class MonitorBox {
    var monitor: Any?
}

/// Real events, sent inside this process only. Nothing here needs a system permission.
extension MacAutomationSurface {
    /// Started from a script, the app may not be active, and then nothing is the key window.
    private static var mainWindow: NSWindow? {
        NSApp.keyWindow ?? NSApp.windows.first(where: \.canBecomeMain)
    }

    func typeKeys(_ text: String) {
        for character in text {
            post(characters: String(character), keyCode: Self.keyCode(for: character), flags: [])
        }
    }

    func sendSpecialKey(_ key: AutomationKey) {
        if postListKey(key) { return }
        switch key {
        case .leftOptionB:
            // The raw bit says which Option key it was: `NX_DEVICELALTKEYMASK`.
            let flags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x20)
            post(characters: "∫", ignoringModifiers: "b", keyCode: 11, flags: flags)
        case .functionFive:
            post(characters: Self.functionKey(NSF5FunctionKey), keyCode: 96, flags: [.function])
        case .controlA:
            post(characters: "\u{1}", ignoringModifiers: "a", keyCode: 0, flags: [.control])
        case .controlC:
            post(characters: "\u{3}", ignoringModifiers: "c", keyCode: 8, flags: [.control])
        case .commandD:
            post(characters: "d", keyCode: 2, flags: [.command])
        case .commandW:
            post(characters: "w", keyCode: 13, flags: [.command])
        case .arrowUp, .arrowDown, .commandArrowDown, .commandArrowUp, .commandDelete:
            break
        }
    }

    /// The arrows, plain and with ⌘, and ⌘⌫: a list's keys. False for any other.
    private func postListKey(_ key: AutomationKey) -> Bool {
        let (down, up) = (Self.functionKey(NSDownArrowFunctionKey), Self.functionKey(NSUpArrowFunctionKey))
        let arrow: NSEvent.ModifierFlags = [.numericPad, .function]
        switch key {
        case .arrowUp: post(characters: up, keyCode: 126, flags: arrow)
        case .arrowDown: post(characters: down, keyCode: 125, flags: arrow)
        case .commandArrowDown: post(characters: down, keyCode: 125, flags: arrow.union(.command))
        case .commandArrowUp: post(characters: up, keyCode: 126, flags: arrow.union(.command))
        case .commandDelete: post(characters: "\u{7F}", keyCode: 51, flags: [.command])
        default: return false
        }
        return true
    }

    /// Where a person's keys would go: the key window, and with nothing key, as in the background, Quick Look's panel while it is up,
    /// which is key then, or else the main window.
    private func keyTarget() -> NSWindow? {
        if let key = NSApp.keyWindow { return key }
        if quickLookIsVisible(), let panel = QLPreviewPanel.shared() { return panel }
        return Self.mainWindow
    }

    private static func functionKey(_ code: Int) -> String {
        UnicodeScalar(UInt16(code)).map { String(Character($0)) } ?? " "
    }

    func activate() -> Bool {
        guard let window = Self.mainWindow else { return false }
        return Self.makeKey(window)
    }

    /// Activating is only a request on recent macOS, and with a person using another app it can take a moment or not happen. A key
    /// with Control was seen to go nowhere then, while plain characters still arrived: Control keys are key equivalents first.
    private static func makeKey(_ window: NSWindow) -> Bool {
        // In the background nothing is key, and keys and presses are handed over without it.
        if MacAutomationBackground.isOn { return true }
        if window.isKeyWindow { return true }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        let deadline = Date().addingTimeInterval(3)
        while !window.isKeyWindow, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return window.isKeyWindow
    }

    private func post(
        characters: String, ignoringModifiers: String? = nil, keyCode: UInt16, flags: NSEvent.ModifierFlags
    ) {
        guard let window = keyTarget() else { return }
        if !flags.isEmpty, !Self.makeKey(window) {
            print("[automation] the window is not key for a key with modifiers")
        }
        // Into the event queue, as a keyboard's keys arrive, so that the run loop dispatches them and `NSApp.currentEvent` is the key
        // itself. libghostty compares the two when a control key comes back as a command, and sent from a task, `currentEvent` was
        // whatever real event came last: a person's mouse moving made Control-C go nowhere now and then.
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: ignoringModifiers ?? characters, isARepeat: false, keyCode: keyCode
            ) else { continue }
            NSApp.postEvent(event, atStart: false)
        }
    }

    /// US layout, for the characters the scenarios type.
    private static func keyCode(for character: Character) -> UInt16 {
        let table: [Character: UInt16] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
            "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
            "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "\r": 36,
            "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
            "\t": 48, " ": 49, "`": 50, "\u{1b}": 53
        ]
        return table[Character(character.lowercased())] ?? 0
    }

    /// libghostty ignores an input method's commit unless an event is being handled, so this runs from one, posted to the
    /// queue, as a real input method's call comes from a key event. It stops short of a real input method: see
    /// `docs/DEFERRED.md`.
    func composeThenCommit(marked: String, committed: String) {
        guard let client = Self.mainWindow?.firstResponder as? NSTextInputClient else { return }
        let none = NSRange(location: NSNotFound, length: 0)
        let box = MonitorBox()
        box.monitor = NSEvent.addLocalMonitorForEvents(matching: .applicationDefined) { event in
            let end = NSRange(location: marked.utf16.count, length: 0)
            client.setMarkedText(marked, selectedRange: end, replacementRange: none)
            client.unmarkText()
            client.insertText(committed, replacementRange: none)
            if let monitor = box.monitor { NSEvent.removeMonitor(monitor) }
            return event
        }
        if let event = NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            subtype: 0, data1: 0, data2: 0
        ) {
            NSApp.postEvent(event, atStart: true)
        }
    }

    func scrollWheel(lines: Int) {
        guard let responder = Self.mainWindow?.firstResponder as? NSView,
              let source = CGEvent(
                  scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: Int32(lines), wheel2: 0, wheel3: 0
              ), let event = NSEvent(cgEvent: source) else { return }
        responder.scrollWheel(with: event)
    }

    func click(viewIdentifiedBy suffix: String) throws {
        guard let window = Self.mainWindow, let root = window.contentView,
              let view = Self.surfaceHost(in: root, suffix: suffix) else {
            throw AutomationClickFailure(suffix: suffix)
        }
        let point = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        // To what the window's own hit test finds, so that anything lying over the surface would fail this. Not through
        // `sendEvent`: a window that is not key takes a first click for itself, and a scripted app may not be active.
        guard let hit = root.superview?.hitTest(point) ?? root.hitTest(point), hit === view else {
            throw AutomationClickFailure(suffix: suffix)
        }
        for (type, send) in [
            (NSEvent.EventType.leftMouseDown, hit.mouseDown(with:)), (.leftMouseUp, hit.mouseUp(with:))
        ] {
            guard let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ) else { continue }
            send(event)
        }
    }

    func commandClickFirstRow(viewIdentifiedBy suffix: String) throws {
        guard let window = Self.mainWindow, let root = window.contentView,
              let view = Self.surfaceHost(in: root, suffix: suffix) else {
            throw AutomationClickFailure(suffix: suffix)
        }
        guard Self.makeKey(window) else { throw AutomationNotKey() }
        // The view's coordinates start at the bottom. A row is about 17 points high.
        let point = view.convert(CGPoint(x: 30, y: view.bounds.height - 10), to: nil)
        for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [.command], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
                pressure: type == .leftMouseUp ? 0 : 1
            ) else { continue }
            // A move reaches a view through its tracking area, from the real pointer, which a made event does not go through. The
            // press and release go through the window, as a person's do.
            if type == .mouseMoved {
                view.mouseMoved(with: event)
            } else if MacAutomationBackground.isOn {
                MacAutomationBackground.send(event, in: window)
            } else {
                window.sendEvent(event)
            }
        }
    }

    func mouse(_ gesture: AutomationMouse, viewIdentifiedBy suffix: String, grid: AutomationGrid) throws {
        guard let window = Self.mainWindow, let root = window.contentView,
              let view = Self.surfaceHost(in: root, suffix: suffix) else {
            throw AutomationClickFailure(suffix: suffix)
        }
        // A window that is not key takes a first click for itself, as for a person.
        guard Self.makeKey(window) else { throw AutomationNotKey() }
        let place = AutomationPointer(view: view, grid: grid)
        for step in gesture.steps {
            if step.type == .scrollWheel {
                try place.wheel(at: step.column, step.row, notches: gesture.notches, in: window)
                continue
            }
            let isUp = step.type == .leftMouseUp || step.type == .rightMouseUp
            guard let event = NSEvent.mouseEvent(
                with: step.type, location: place.point(step.column, step.row), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: isUp ? 0 : 1
            ) else { continue }
            // A move reaches a view through its tracking area, from the real pointer, which a made event does not go through.
            if step.type == .mouseMoved {
                view.mouseMoved(with: event)
                continue
            }
            if MacAutomationBackground.isOn {
                MacAutomationBackground.send(event, in: window)
            } else {
                window.sendEvent(event)
            }
        }
    }

    /// The surface of a pane, which carries the pane's id as its identifier.
    private static func surfaceHost(in view: NSView, suffix: String) -> NSView? {
        let surfaces = allSurfaces(in: view)
        return surfaces.first { $0.identifier?.rawValue == suffix }
    }

    private static func allSurfaces(in view: NSView) -> [NSView] {
        var found: [NSView] = view.identifier == nil ? [] : [view]
        for child in view.subviews { found += allSurfaces(in: child) }
        return found
    }

    func setWindowSize(width: Double, height: Double) {
        guard let window = Self.mainWindow else { return }
        window.setContentSize(NSSize(width: width, height: height))
    }

    /// Draws libghostty's surfaces over a window's image. `cacheDisplay` does not capture them, but on macOS the renderer
    /// presents through an `IOSurface` as a layer's contents, which belongs to this process and can be read without asking
    /// anyone for anything. Whatever SwiftUI draws over a surface is lost this way, so a status overlay does not show in
    /// these images. It does in the iOS ones.
    func compositeSurfaces(in view: NSView, onto image: NSBitmapImageRep, root: NSView) {
        for child in view.subviews { compositeSurfaces(in: child, onto: image, root: root) }
        // Only the surface's own view: every view above it also has that layer somewhere in its tree.
        guard view.layer is CAMetalLayer, let surface = Self.ioSurface(in: view.layer) else { return }
        let ciImage = CIImage(ioSurface: surface)
        guard let cgImage = CIContext().createCGImage(ciImage, from: ciImage.extent),
              let graphics = NSGraphicsContext(bitmapImageRep: image) else { return }
        let frame = view.convert(view.bounds, to: root)
        let scaleX = CGFloat(image.pixelsWide) / root.bounds.width
        let scaleY = CGFloat(image.pixelsHigh) / root.bounds.height
        let bottom = root.isFlipped ? root.bounds.height - frame.maxY : frame.minY
        let target = CGRect(
            x: frame.minX * scaleX, y: bottom * scaleY, width: frame.width * scaleX, height: frame.height * scaleY
        )
        graphics.cgContext.draw(cgImage, in: target)
        graphics.flushGraphics()
    }

    private static func ioSurface(in layer: CALayer?) -> IOSurfaceRef? {
        guard let layer else { return nil }
        if let contents = layer.contents, CFGetTypeID(contents as CFTypeRef) == IOSurfaceGetTypeID() {
            return unsafeBitCast(contents as AnyObject, to: IOSurfaceRef.self)
        }
        for sublayer in layer.sublayers ?? [] {
            if let found = ioSurface(in: sublayer) { return found }
        }
        return nil
    }
}
#endif

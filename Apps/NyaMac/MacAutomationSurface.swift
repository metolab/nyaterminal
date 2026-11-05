#if DEBUG
import AppComposition
import AppKit
import Quartz

/// In-process control of the running app for `scripts/ui-test-mac.sh`. Nothing here goes through
/// system automation or screen recording, because those need TCC permissions, which must never be
/// asked for during development. See `docs/DEFERRED.md`.
@MainActor
struct MacAutomationSurface: AutomationSurface {
    /// Started from a script, the app is not frontmost. It stays so unless asked to come forward: see `MacAutomationBackground`.
    func prepare() {
        let window = NSApp.windows.first { $0.canBecomeMain }
        // macOS puts a window back at the size it last had, which an earlier run or a person's own use left. A scenario that
        // resizes would then find the window already at its size and see no change.
        window?.setContentSize(NSSize(width: 1040, height: 760))
        if MacAutomationBackground.isOn {
            MacAutomationBackground.prepare(window)
            return
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func setAppearance(dark: Bool) {
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    }

    /// Renders every visible window, sheets included, into `directory/name[-n].png`.
    ///
    /// `cacheDisplay` cannot draw backdrop materials: anything on glass, such as the toolbar's own button platters, comes out blank
    /// here. Since the window draws its own flat columns the rest of it renders. See `docs/DEFERRED.md`.
    func capture(name: String, directory: URL) throws {
        let windows = NSApp.windows.filter { $0.isVisible && $0.contentView != nil }
        for (index, window) in windows.enumerated() {
            guard let root = window.contentView?.superview ?? window.contentView,
                  let image = root.bitmapImageRepForCachingDisplay(in: root.bounds) else { continue }
            root.cacheDisplay(in: root.bounds, to: image)
            compositeSurfaces(in: root, onto: image, root: root)
            guard let data = image.representation(using: .png, properties: [:]) else { continue }
            let suffix = index == 0 ? "" : "-\(index)"
            try data.write(to: directory.appendingPathComponent("\(name)\(suffix).png"))
        }
    }

    /// Invokes a menu item by title, the way a click or its shortcut would.
    func pressMenu(title: String) -> Bool {
        guard let menu = NSApp.mainMenu, let (parent, index) = find(title: title, in: menu),
              parent.items[index].isEnabled else { return false }
        parent.performActionForItem(at: index)
        return true
    }

    private func find(title: String, in menu: NSMenu) -> (NSMenu, Int)? {
        // SwiftUI brings its items up to date when a menu is about to open, so do what opening does.
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
        for (index, item) in menu.items.enumerated() {
            if item.title == title { return (menu, index) }
            if let submenu = item.submenu, let found = find(title: title, in: submenu) { return found }
        }
        return nil
    }

    /// In the background the panel is clear, and a panel that is not on screen never finishes its closing animation, so it stays
    /// ordered in: there it counts as up while it shows something, and closing it takes away what it shows.
    func quickLookIsVisible() -> Bool {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible else {
            return false
        }
        guard MacAutomationBackground.isOn else { return true }
        return (panel.dataSource?.numberOfPreviewItems(in: panel) ?? 0) > 0
    }

    /// Points between the top of the main window and the highest terminal surface in it, or `pane`'s, as far as it can be seen,
    /// and whether the window has a toolbar. As seen: a surface laid out from the window's top was cut 40 points down by a
    /// container that clips, and the window showed through above it, while its frame said it reached the top.
    func chromeAboveTerminals(pane: String?) -> AutomationChrome? {
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }),
              let root = window.contentView?.superview else { return nil }
        var tops: [CGFloat] = []
        func walk(_ view: NSView) {
            // The surface draws into a sublayer of its own, so it is found by its kind.
            if String(describing: type(of: view)) == "TerminalSurfaceView", view.window != nil,
               pane.map({ view.identifier?.rawValue == $0 }) ?? true {
                tops.append(Self.visibleFrame(of: view, under: root).maxY)
            }
            view.subviews.forEach(walk)
        }
        walk(root)
        guard let highest = tops.max() else { return nil }
        let gap = window.frame.height - highest
        // A clear title bar: AppKit's own background in it hidden, and none of SwiftUI's (`toolbarBackground`) put in its place.
        let titlebar = root.subviews.first { String(describing: type(of: $0)).contains("TitlebarContainer") }
        func paints(_ view: NSView) -> Bool {
            guard !view.isHidden else { return false }
            let kind = String(describing: type(of: view))
            if kind.contains("TitlebarBackground") || kind.contains("BarBackground") { return true }
            return view.subviews.contains(where: paints)
        }
        let clear = titlebar.map { !paints($0) } ?? false
        // The traffic lights are in the title bar's view, which hiding the window's toolbar made transparent, buttons and all.
        let close = window.standardWindowButton(.closeButton)
        var shown = close.map { !$0.isHidden && $0.alphaValue > 0 } ?? false
        var ancestor = close?.superview
        while let view = ancestor {
            if view.isHidden || view.alphaValue == 0 { shown = false }
            ancestor = view.superview
        }
        return AutomationChrome(
            gap: Double(gap), hasToolbar: window.toolbar?.isVisible ?? false, trafficLights: shown,
            titlebarIsClear: clear,
            windowWidth: Double(window.frame.width), windowHeight: Double(window.frame.height)
        )
    }

    /// A view's frame in its window, cut by every view above it that clips what it holds.
    private static func visibleFrame(of view: NSView, under root: NSView) -> CGRect {
        var visible = view.convert(view.bounds, to: nil)
        var ancestor = view.superview
        while let current = ancestor, current !== root {
            if current.clipsToBounds || current.layer?.masksToBounds == true {
                visible = visible.intersection(current.convert(current.bounds, to: nil))
            }
            ancestor = current.superview
        }
        return visible
    }

    func quit(status: Int32) {
        exit(status)
    }
}
#endif

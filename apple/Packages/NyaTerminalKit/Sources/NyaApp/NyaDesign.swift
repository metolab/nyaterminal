import Observation
import SwiftUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Shared adaptive design tokens matching the terminal surface (`#1C1E22` dark / `#FBFBFA` light)
/// so sidebar, toolbar, terminal, and files panel read as one calm, cohesive macOS window.
public enum NyaTheme {
    #if canImport(AppKit)
    public static let mainWindowIdentifier = NSUserInterfaceItemIdentifier("moe.lyn.nyaterminal.v2.main")
    public static let previewWindowIdentifier = NSUserInterfaceItemIdentifier("moe.lyn.nyaterminal.v2.preview")
    public static let mainWindowDidConfigureNotification = Notification.Name("moe.lyn.nyaterminal.v2.mainWindowDidConfigure")
    #endif

    public static let terminalBackground: Color = adaptiveColor(
        light: (0xFB / 255.0, 0xFB / 255.0, 0xFA / 255.0),
        dark: (0x1C / 255.0, 0x1E / 255.0, 0x22 / 255.0)
    )

    public static let sidebarBackground: Color = adaptiveColor(
        light: (0xF5 / 255.0, 0xF5 / 255.0, 0xF4 / 255.0),
        dark: (0x18 / 255.0, 0x1A / 255.0, 0x1E / 255.0)
    )

    public static let hairline: Color = Color.primary.opacity(0.08)
    public static let rowSelected: Color = Color.primary.opacity(0.10)
    public static let rowHover: Color = Color.primary.opacity(0.05)

    /// Legacy NyaTerminal (v0.1.0-25) agent state colors: orange working, red waiting/blocked,
    /// teal done, red error.
    public static let agentWorking: Color = .orange
    /// Agent completed (unread) indicator: system teal (lighter cyan-blue, matching legacy NyaTerminal).
    public static let agentDone: Color = .teal
    /// Agent waiting/blocked indicator: system red (matching legacy NyaTerminal).
    public static let agentWaiting: Color = .red
    /// Agent error indicator: system red.
    public static let agentError: Color = .red

    private static func adaptiveColor(
        light: (Double, Double, Double),
        dark: (Double, Double, Double)
    ) -> Color {
        #if canImport(AppKit)
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
        })
        #else
        Color(uiColor: UIColor { traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        })
        #endif
    }
}

/// Shortens `/Users/<name>/...` or `/home/<name>/...` or `/root/...` paths into calm `~/...` display strings.
public func compactDisplayPath(_ raw: String?) -> String? {
    guard let raw, !raw.isEmpty else { return nil }
    #if os(macOS)
    let localHome = NSHomeDirectory()
    if raw == localHome { return "~" }
    if raw.hasPrefix(localHome + "/") {
        return "~" + raw.dropFirst(localHome.count)
    }
    #endif
    if raw == "/root" { return "~" }
    if raw.hasPrefix("/root/") {
        return "~" + raw.dropFirst("/root".count)
    }
    for prefix in ["/Users/", "/home/"] where raw.hasPrefix(prefix) {
        let rest = raw.dropFirst(prefix.count)
        if let slash = rest.firstIndex(of: "/") {
            return "~" + rest[slash...]
        } else {
            return "~"
        }
    }
    return raw
}

/// Single-owner hover coordinator for the sidebar: hovering Row B clears Row A in O(1) via a
/// non-observed callback (zero sibling `@Observable` invalidations), and leaving the sidebar or
/// resigning active clears the active owner cleanly so context menus never leave ghost hover pills.
@MainActor
@Observable
public final class SidebarHoverState {
    public private(set) var clearGeneration: UInt64 = 0
    @ObservationIgnored private var activeOwnerKey: String?
    @ObservationIgnored private var clearActiveOwner: (() -> Void)?

    public init() {}

    public func claim(_ key: String, clearPrevious: @escaping () -> Void) {
        if activeOwnerKey != key {
            let prev = clearActiveOwner
            activeOwnerKey = key
            clearActiveOwner = clearPrevious
            prev?()
        } else {
            clearActiveOwner = clearPrevious
        }
    }

    public func release(_ key: String) {
        if activeOwnerKey == key {
            activeOwnerKey = nil
            clearActiveOwner = nil
        }
    }

    public func clear() {
        let prev = clearActiveOwner
        activeOwnerKey = nil
        clearActiveOwner = nil
        prev?()
        clearGeneration &+= 1
    }
}

#if canImport(AppKit)
/// AppKit view overriding `resetCursorRects()` so column resize dividers show the resize cursor
/// without ever corrupting the global `NSCursor` push/pop stack.
private final class ResizeCursorNSView: NSView {
    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

private struct ResizeCursorRectOverlay: NSViewRepresentable {
    func makeNSView(context: Context) -> ResizeCursorNSView {
        ResizeCursorNSView(frame: .zero)
    }

    func updateNSView(_ nsView: ResizeCursorNSView, context: Context) {
        nsView.window?.invalidateCursorRects(for: nsView)
    }
}

/// Subtle 1pt column divider with a generous 8pt hit target for silky 120fps column resizing.
/// Uses `.global` coordinate space so moving the divider itself never causes feedback jitter,
/// and uses AppKit `resetCursorRects()` rather than `NSCursor.push()`/`pop()`.
public struct ColumnResizeEdge: View {
    @Binding var width: CGFloat
    let range: ClosedRange<CGFloat>
    let growsRight: Bool
    let onCommit: ((CGFloat) -> Void)?

    @State private var dragStart: CGFloat?
    @GestureState private var isDragging: Bool = false

    public init(
        width: Binding<CGFloat>,
        range: ClosedRange<CGFloat>,
        growsRight: Bool,
        onCommit: ((CGFloat) -> Void)? = nil
    ) {
        self._width = width
        self.range = range
        self.growsRight = growsRight
        self.onCommit = onCommit
    }

    public var body: some View {
        Rectangle()
            .fill(NyaTheme.hairline)
            .frame(width: 1)
            .overlay {
                ZStack {
                    ResizeCursorRectOverlay()
                    Color.clear
                }
                .frame(width: 8)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .global)
                        .updating($isDragging) { _, state, _ in
                            state = true
                        }
                        .onChanged { value in
                            let start = dragStart ?? width
                            if dragStart == nil {
                                dragStart = start
                            }
                            let delta = growsRight ? value.translation.width : -value.translation.width
                            let next = min(max((start + delta).rounded(), range.lowerBound), range.upperBound)
                            if next != width {
                                width = next
                            }
                        }
                        .onEnded { _ in
                            dragStart = nil
                            onCommit?(width)
                        }
                )
                .onChange(of: isDragging) { wasDragging, nowDragging in
                    if wasDragging && !nowDragging {
                        // Safety net when AppKit/SwiftUI cancels the drag without invoking `.onEnded`:
                        // defer one tick so normal `.onEnded` commits first, then clear stale `dragStart`.
                        DispatchQueue.main.async {
                            if dragStart != nil {
                                dragStart = nil
                                onCommit?(width)
                            }
                        }
                    }
                }
                .onDisappear {
                    dragStart = nil
                }
                .accessibilityHidden(true)
            }
    }
}

private final class SeamlessWindowChromeNSView: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configureIfNeeded()
    }

    func configureIfNeeded() {
        guard let window else { return }
        var changed = false
        if window.titlebarSeparatorStyle != .none {
            window.titlebarSeparatorStyle = .none
            changed = true
        }
        if window.identifier != NyaTheme.mainWindowIdentifier {
            window.identifier = NyaTheme.mainWindowIdentifier
            changed = true
        }
        if changed {
            NotificationCenter.default.post(
                name: NyaTheme.mainWindowDidConfigureNotification,
                object: window
            )
        }
    }
}

/// Removes the default macOS toolbar separator hairline and synchronously stamps a stable window
/// identifier upon attaching to its `NSWindow` so `smartClose()`, `syncMainWindowForegroundState()`,
/// and notifications identify the main window immediately on cold launch.
public struct SeamlessWindowChrome: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> NSView {
        SeamlessWindowChromeNSView(frame: .zero)
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? SeamlessWindowChromeNSView)?.configureIfNeeded()
    }
}
#endif

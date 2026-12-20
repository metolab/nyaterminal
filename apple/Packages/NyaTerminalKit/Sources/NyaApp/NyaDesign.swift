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

    /// Agent working indicator: warm orange-yellow (amber) tuned for both Light and Dark surfaces.
    public static let agentWorking: Color = adaptiveColor(
        light: (0xE5 / 255.0, 0x9A / 255.0, 0x0A / 255.0),
        dark: (0xF5 / 255.0, 0xB4 / 255.0, 0x1E / 255.0)
    )
    /// Agent completed (unread) indicator: system blue.
    public static let agentDone: Color = .blue
    /// Agent waiting/blocked indicator: system orange.
    public static let agentWaiting: Color = .orange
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

/// Single-owner hover state for the entire sidebar so hovering quickly across rows,
/// opening a context menu, or deactivating the window never leaves stale hover pills behind.
@MainActor
@Observable
public final class SidebarHoverState {
    public private(set) var hoveredId: String?

    public init() {}

    public func setHovered(_ id: String, inside: Bool) {
        if inside {
            if hoveredId != id { hoveredId = id }
        } else if hoveredId == id {
            hoveredId = nil
        }
    }

    public func clear() {
        if hoveredId != nil { hoveredId = nil }
    }
}

#if canImport(AppKit)
/// Subtle 1pt column divider with a generous 8pt hit target for silky 120fps column resizing.
/// Uses `.global` coordinate space so moving the divider itself never causes feedback jitter.
public struct ColumnResizeEdge: View {
    @Binding var width: CGFloat
    let range: ClosedRange<CGFloat>
    let growsRight: Bool
    let onCommit: ((CGFloat) -> Void)?

    @State private var dragStart: CGFloat?
    @State private var isHovering: Bool = false
    @State private var cursorPushed: Bool = false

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
                Color.clear
                    .frame(width: 8)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        isHovering = inside
                        updateCursor()
                    }
                    .onDisappear {
                        if cursorPushed {
                            NSCursor.pop()
                            cursorPushed = false
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .global)
                            .onChanged { value in
                                let start = dragStart ?? width
                                if dragStart == nil {
                                    dragStart = start
                                    updateCursor()
                                }
                                let delta = growsRight ? value.translation.width : -value.translation.width
                                let next = min(max((start + delta).rounded(), range.lowerBound), range.upperBound)
                                if next != width {
                                    width = next
                                }
                            }
                            .onEnded { _ in
                                dragStart = nil
                                updateCursor()
                                onCommit?(width)
                            }
                    )
                    .accessibilityHidden(true)
            }
    }

    private func updateCursor() {
        let shouldShow = isHovering || dragStart != nil
        if shouldShow && !cursorPushed {
            NSCursor.resizeLeftRight.push()
            cursorPushed = true
        } else if !shouldShow && cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
    }
}

/// Removes the default macOS toolbar separator hairline and stamps a stable window identifier
/// so `smartClose()` and notifications identify the main window reliably.
public struct SeamlessWindowChrome: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            configure(window: view?.window)
        }
        return view
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        guard let window = nsView.window else { return }
        if window.titlebarSeparatorStyle != .none || window.identifier != NyaTheme.mainWindowIdentifier {
            DispatchQueue.main.async { [weak window] in
                configure(window: window)
            }
        }
    }

    private func configure(window: NSWindow?) {
        guard let window else { return }
        if window.titlebarSeparatorStyle != .none {
            window.titlebarSeparatorStyle = .none
        }
        if window.identifier != NyaTheme.mainWindowIdentifier {
            window.identifier = NyaTheme.mainWindowIdentifier
        }
    }
}
#endif

import AppKit
import DesignSystem
@testable import FeatureTerminal
import Observation
import SwiftUI
import Testing

/// What one place on screen shows, switched as a route switches from one pane to another.
@MainActor
@Observable
private final class Shown {
    var view: NSView
    var context: TerminalPaneContext?

    init(view: NSView, context: TerminalPaneContext? = nil) {
        self.view = view
        self.context = context
    }
}

private struct HostOne: View {
    let shown: Shown
    var body: some View { PlatformViewHost(view: shown.view) }
}

private struct PaneOne: View {
    let shown: Shown
    let hub: TerminalHub
    var body: some View {
        if let context = shown.context { TerminalPaneView(hub: hub, context: context) }
    }
}

/// The phone's pane screen goes from pane A to pane B, from a notification or ⌘K, without SwiftUI making a new container. A's
/// surface must not stay under B's name with the keyboard, and A must not keep its claim on a stream.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1))) struct PaneViewIdentityTests {
    private func window(showing root: some View) -> (NSWindow, NSHostingView<AnyView>) {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let hosting = NSHostingView(rootView: AnyView(root.frame(width: 300, height: 200)))
        let window = NSWindow(
            contentRect: CGRect(x: -30_000, y: 40, width: 300, height: 200), styleMask: [.borderless], backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none  // see LabPane: off screen, it would hold a global queue thread for good
        window.contentView = hosting
        window.orderFrontRegardless()
        hosting.layoutSubtreeIfNeeded()
        return (window, hosting)
    }

    private func settle(_ hosting: NSView) async throws {
        for _ in 0..<5 {
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func aContainerAskedToShowAnotherViewShowsIt() async throws {
        let first = NSView()
        let second = NSView()
        let shown = Shown(view: first)
        let (window, hosting) = window(showing: HostOne(shown: shown))
        defer { window.close() }
        try await settle(hosting)
        #expect(first.window === window)
        shown.view = second
        try await settle(hosting)
        #expect(second.window === window, "the new view is on screen")
        #expect(first.superview == nil, "the old one is not left under it")
    }

    @Test func goingFromOnePaneToAnotherSwapsSurfacesAndClaims() async throws {
        let rig = try await TerminalRig(panes: 2)
        let shown = Shown(view: NSView(), context: rig.context(0))
        let (window, hosting) = window(showing: PaneOne(shown: shown, hub: rig.hub))
        defer { window.close() }
        try await settle(hosting)
        let first = rig.session(0).ensureRenderer().platformView
        #expect(first.window === window)
        reportSize(rig.session(0))
        try await rig.waitForStatus(.live, pane: 0)
        shown.context = rig.context(1)
        try await settle(hosting)
        let second = rig.session(1).ensureRenderer().platformView
        reportSize(rig.session(1))
        #expect(second.window === window, "B's surface is on screen")
        #expect(first.window == nil, "A's surface is gone from it")
        try await rig.waitForStatus(.parked, pane: 0)
        try await rig.waitForStatus(.live, pane: 1)
        await rig.hub.stop()
    }

    /// What a real surface does once it has a size.
    private func reportSize(_ session: TerminalPaneSession) {
        (session.ensureRenderer() as? FakeRenderer)?.events.onGrid(TerminalGrid(columns: 80, rows: 24))
    }
}

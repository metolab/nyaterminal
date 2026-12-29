#if os(macOS)
import AppKit
import Foundation
@testable import NyaCore
@testable import NyaTerminalUI
import SwiftUI
import XCTest

@MainActor
final class MacTerminalLayoutAndLifecycleTests: XCTestCase {
    private struct HostedSurfaceWrapper: View {
        let session: GhosttyWindowSession
        let tick: Int

        var body: some View {
            NyaTerminalSurface(session: session, shouldAutoFocusOnAppear: false)
                .id("stable-surface-host")
                .accessibilityValue("\(tick)")
        }
    }

    private func makeConnectedNode(nodeId: String) -> CoreNodeInfo {
        CoreNodeInfo(
            nodeId: nodeId,
            displayName: "Mac Test Host",
            platform: "macos",
            isHost: true,
            isClient: false,
            online: true,
            connected: true,
            activeCarrier: "direct-tcp",
            lastSeenUnix: 100,
            lanEndpoints: [],
            publicEndpoints: [],
            labels: [:],
            version: "0.4.0",
            upgrade: nil,
            windows: []
        )
    }

    private func measureAndUnmount(_ session: GhosttyWindowSession) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        session.surfaceView.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        window.contentView = session.surfaceView
        session.surfaceView.layoutSubtreeIfNeeded()

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline && session.currentViewportSize == nil {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertNotNil(session.currentViewportSize, "Ghostty should measure initial viewport")

        window.contentView = nil
        XCTAssertNil(session.surfaceView.superview)
        session.detach()
    }

    func testMacTerminalHostContainerPreservesZeroBoundsFrameAndEnforcesBoundsAcrossLayoutAndAdopt() throws {
        let store = FleetStore()
        let session1 = GhosttyWindowSession(
            store: store,
            nodeId: "host-mac",
            windowId: "w-layout-1",
            initiallyActiveInUI: true
        )
        let session2 = GhosttyWindowSession(
            store: store,
            nodeId: "host-mac",
            windowId: "w-layout-2",
            initiallyActiveInUI: true
        )
        defer {
            session1.prepareForEviction()
            session2.prepareForEviction()
        }

        // Pre-seed a non-zero frame and non-empty autoresizingMask before mounting inside a .zero host.
        let preservedFrame = NSRect(x: 0, y: 0, width: 640, height: 420)
        session1.surfaceView.frame = preservedFrame
        session1.surfaceView.autoresizingMask = [.width, .height]

        let hostingView = NSHostingView(
            rootView: HostedSurfaceWrapper(session: session1, tick: 0)
        )
        hostingView.frame = .zero

        let window = NSWindow(
            contentRect: .zero,
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))

        // 1. Container sets autoresizingMask == [] and does NOT clobber non-zero view.frame when
        //    container.bounds is .zero.
        let container = try XCTUnwrap(
            session1.surfaceView.superview,
            "NyaTerminalSurface should mount surfaceView inside MacTerminalHostContainerView"
        )
        XCTAssertTrue(
            String(describing: type(of: container)).contains("MacTerminalHostContainerView"),
            "Expected MacTerminalHostContainerView, got \(type(of: container))"
        )
        XCTAssertEqual(session1.surfaceView.autoresizingMask, [])
        XCTAssertTrue(container.bounds.isEmpty)
        XCTAssertEqual(
            session1.surfaceView.frame,
            preservedFrame,
            "Container with .zero bounds must NOT clobber a non-zero view.frame on adopt(_:)"
        )

        // 2. Resizing the window / container to non-empty bounds enforces view.frame == container.bounds.
        window.setContentSize(NSSize(width: 820, height: 540))
        hostingView.frame = NSRect(x: 0, y: 0, width: 820, height: 540)
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertFalse(container.bounds.isEmpty)
        XCTAssertEqual(session1.surfaceView.frame, container.bounds)
        XCTAssertEqual(session1.surfaceView.autoresizingMask, [])

        // 3. Direct `setFrameSize` updates keep view.frame == container.bounds.
        container.setFrameSize(NSSize(width: 720, height: 460))
        XCTAssertEqual(container.bounds.size, NSSize(width: 720, height: 460))
        XCTAssertEqual(session1.surfaceView.frame, container.bounds)

        // 4. Shrinking container back to `.zero` must NOT clobber non-zero view.frame.
        let preZeroFrame = session1.surfaceView.frame
        XCTAssertFalse(preZeroFrame.isEmpty)
        container.setFrameSize(.zero)
        container.layout()
        XCTAssertTrue(container.bounds.isEmpty)
        XCTAssertEqual(
            session1.surfaceView.frame,
            preZeroFrame,
            "Container transitioning to .zero bounds must NOT clobber non-zero view.frame"
        )

        // 5. `layout()` repairs any frame drift when container bounds are non-empty.
        container.setFrameSize(NSSize(width: 900, height: 600))
        XCTAssertEqual(session1.surfaceView.frame, container.bounds)
        session1.surfaceView.frame = NSRect(x: 20, y: 14, width: 300, height: 200)
        container.layout()
        XCTAssertEqual(
            session1.surfaceView.frame,
            container.bounds,
            "container.layout() must enforce view.frame == container.bounds"
        )

        // 6. Repeated `adopt(_:)` (via SwiftUI `updateNSView`) enforces frame & autoresizingMask.
        session1.surfaceView.frame = NSRect(x: 10, y: 10, width: 350, height: 250)
        hostingView.rootView = HostedSurfaceWrapper(session: session1, tick: 1)
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertTrue(session1.surfaceView.superview === container)
        XCTAssertEqual(session1.surfaceView.autoresizingMask, [])
        XCTAssertEqual(
            session1.surfaceView.frame,
            container.bounds,
            "Repeated adopt(_:) via updateNSView must enforce view.frame == container.bounds"
        )

        // 7. Adopting a different view into the same container detaches the old view and fits the
        //    new view cleanly to container.bounds with autoresizingMask == [].
        session2.surfaceView.autoresizingMask = [.width, .height]
        session2.surfaceView.frame = NSRect(x: 0, y: 0, width: 200, height: 150)
        hostingView.rootView = HostedSurfaceWrapper(session: session2, tick: 2)
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertNil(session1.surfaceView.superview)
        XCTAssertTrue(session2.surfaceView.superview === container)
        XCTAssertEqual(session2.surfaceView.autoresizingMask, [])
        XCTAssertEqual(session2.surfaceView.frame, container.bounds)

        // 8. Re-adopting session1 at exact unchanged non-empty bounds fires `onMountedAtUnchangedBounds`.
        var unchangedMountCount = 0
        session1.surfaceView.onMountedAtUnchangedBounds = { unchangedMountCount += 1 }
        session1.surfaceView.frame = container.bounds
        hostingView.rootView = HostedSurfaceWrapper(session: session1, tick: 3)
        hostingView.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        XCTAssertTrue(session1.surfaceView.superview === container)
        XCTAssertEqual(session1.surfaceView.frame, container.bounds)
        XCTAssertEqual(unchangedMountCount, 1)
    }

    func testNeedsReattachWhenActiveSurvivesActiveInactiveActiveTransitions() {
        let store = FleetStore()
        let session = GhosttyWindowSession(
            store: store,
            nodeId: "host-mac",
            windowId: "w-reattach-survive",
            initiallyActiveInUI: true
        )
        defer { session.prepareForEviction() }

        measureAndUnmount(session)

        // Arm `needsReattachWhenActive = true` by deferring a reattach inside the 100ms
        // post-mount settle window and immediately going inactive.
        session.setActiveInUI(false)
        session.setActiveInUI(true)
        session.reattach(claimControl: false)
        session.setActiveInUI(false)

        // 1. Unmounted branch (`surfaceView.superview == nil`): `needsReattachWhenActive` must
        //    survive `setActiveInUI(true)` -> `setActiveInUI(false)` -> `setActiveInUI(true)`.
        session.setActiveInUI(true)
        session.setActiveInUI(false)
        session.setActiveInUI(true)
        XCTAssertTrue(
            session.consumeNeedsReattachWhenActive(),
            "needsReattachWhenActive must survive setActiveInUI(true) -> setActiveInUI(false) -> setActiveInUI(true)"
        )
        XCTAssertFalse(
            session.consumeNeedsReattachWhenActive(),
            "consumeNeedsReattachWhenActive() must clear the flag once consumed"
        )

        // 2. Mounted branch (`surfaceView.superview != nil`): rapid active -> inactive -> active
        //    before the next MainActor tick also preserves `needsReattachWhenActive`.
        session.setActiveInUI(false)
        session.setActiveInUI(true)
        session.reattach(claimControl: false)
        session.setActiveInUI(false)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        host.addSubview(session.surfaceView)
        window.contentView = host

        session.setActiveInUI(true)
        session.setActiveInUI(false)
        session.setActiveInUI(true)
        XCTAssertTrue(
            session.consumeNeedsReattachWhenActive(),
            "needsReattachWhenActive must survive rapid active -> inactive -> active when mounted"
        )
        session.surfaceView.removeFromSuperview()

        // 3. End-to-end verification without manual consumption: surviving flag actually triggers
        //    reattach on the final `setActiveInUI(true)` after the settle window completes.
        store.setNodesForTesting([makeConnectedNode(nodeId: "host-mac")])
        session.setActiveInUI(false)
        session.setActiveInUI(true)
        session.reattach(claimControl: false)
        session.setActiveInUI(false)

        session.setActiveInUI(true)
        session.setActiveInUI(false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.16))
        XCTAssertNil(session.attachErrorMessage, "No reattach should run while inactive")

        session.setActiveInUI(true)
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline && session.attachErrorMessage == nil {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertNotNil(
            session.attachErrorMessage,
            "Preserved needsReattachWhenActive must trigger reattach after final setActiveInUI(true)"
        )
    }

    func testSetActiveInUIFalseCancelsPendingDeferredFocus() {
        let store = FleetStore()

        // Control: requesting focus while unmounted sets `pendingFocus`, which replays when
        // attached to an NSWindow and invokes `canAcquireDeferredFocus`.
        let controlSession = GhosttyWindowSession(
            store: store,
            nodeId: "host-mac",
            windowId: "w-focus-control",
            initiallyActiveInUI: true
        )
        defer { controlSession.prepareForEviction() }
        controlSession.detach()

        var controlGuardCalls = 0
        controlSession.canAcquireDeferredFocus = {
            controlGuardCalls += 1
            return true
        }
        XCTAssertNil(controlSession.surfaceView.window)
        controlSession.focusTerminal()

        let controlWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        controlSession.surfaceView.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        controlWindow.contentView = controlSession.surfaceView
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(
            controlGuardCalls,
            1,
            "Sanity check: uncancelled pendingFocus must replay in viewDidMoveToWindow()"
        )
        XCTAssertTrue(
            controlWindow.firstResponder === controlSession.surfaceView,
            "Sanity check: uncancelled pendingFocus should make surfaceView first responder"
        )

        // Regression test: `setActiveInUI(false)` cancels `pendingFocus` so even if the session
        // later becomes active and is attached to a window, the stale focus request does NOT fire.
        let cancelledSession = GhosttyWindowSession(
            store: store,
            nodeId: "host-mac",
            windowId: "w-focus-cancelled",
            initiallyActiveInUI: true
        )
        defer { cancelledSession.prepareForEviction() }
        cancelledSession.detach()

        var cancelledGuardCalls = 0
        cancelledSession.canAcquireDeferredFocus = {
            cancelledGuardCalls += 1
            return true
        }
        XCTAssertNil(cancelledSession.surfaceView.window)
        cancelledSession.focusTerminal()
        cancelledSession.setActiveInUI(false)
        // Re-enable active state BEFORE mounting to prove `pendingFocus` itself was cancelled,
        // rather than merely being blocked by `isActiveInUI == false`.
        cancelledSession.setActiveInUI(true)

        let cancelledWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let baselineResponder = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        cancelledWindow.contentView = baselineResponder
        XCTAssertTrue(cancelledWindow.makeFirstResponder(baselineResponder))

        cancelledSession.surfaceView.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        baselineResponder.addSubview(cancelledSession.surfaceView)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(
            cancelledGuardCalls,
            0,
            "setActiveInUI(false) must cancel pendingFocus so viewDidMoveToWindow() does not replay it"
        )
        XCTAssertFalse(
            cancelledWindow.firstResponder === cancelledSession.surfaceView,
            "Cancelled pendingFocus must NOT steal first responder on window attachment"
        )
    }
}
#endif

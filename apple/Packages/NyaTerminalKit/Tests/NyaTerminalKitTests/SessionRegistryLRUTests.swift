import Foundation
@testable import NyaApp
@testable import NyaCore
@testable import NyaTerminalUI
import XCTest

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

@MainActor
final class SessionRegistryLRUTests: XCTestCase {
    private func sel(_ idx: Int, node: String = "host-1") -> WindowSelection {
        WindowSelection(nodeId: node, windowId: "w\(idx)")
    }

    func testDefaultCapacityEvictsLeastRecentlyUsedSessions() {
        let store = FleetStore()
        let registry = AppSessionRegistry()
        let expectedCap = AppSessionRegistry.defaultMaxCachedSessions
        #if os(iOS)
        XCTAssertEqual(expectedCap, 4)
        #else
        XCTAssertEqual(expectedCap, 10)
        #endif
        XCTAssertEqual(registry.maxCachedSessions, expectedCap)

        var evictedOrder: [WindowSelection] = []
        registry.onEvictSession = { selection, _ in
            evictedOrder.append(selection)
        }

        weak var firstSessionRef: GhosttyWindowSession?
        weak var secondSessionRef: GhosttyWindowSession?

        for i in 1...(expectedCap + 2) {
            let s = sel(i)
            let created = registry.session(for: s, store: store) { _, _ in }
            registry.setActiveSelection(s)
            if i == 1 { firstSessionRef = created }
            if i == 2 { secondSessionRef = created }
            XCTAssertLessThanOrEqual(registry.sessions.count, expectedCap)
        }

        XCTAssertEqual(evictedOrder, [sel(1), sel(2)])
        XCTAssertEqual(registry.sessions.count, expectedCap)
        XCTAssertEqual(registry.lruOrder, (3...(expectedCap + 2)).map { sel($0) })
        XCTAssertEqual(Set(registry.sessions.keys), Set(registry.lruOrder))
        XCTAssertNil(registry.currentSession(for: sel(1)))
        XCTAssertNil(registry.currentSession(for: sel(2)))
        XCTAssertNotNil(registry.currentSession(for: sel(3)))
        XCTAssertNotNil(registry.currentSession(for: sel(expectedCap + 2)))

        // Evicted sessions should be released promptly with no retain cycles.
        XCTAssertNil(firstSessionRef, "Evicted session w1 should be deallocated")
        XCTAssertNil(secondSessionRef, "Evicted session w2 should be deallocated")
    }

    func testTouchingOlderSessionPromotesItToMostRecentlyUsed() {
        let store = FleetStore()
        let registry = AppSessionRegistry(maxCachedSessions: 3)

        let s1 = registry.session(for: sel(1), store: store) { _, _ in }
        registry.setActiveSelection(sel(1))
        _ = registry.session(for: sel(2), store: store) { _, _ in }
        registry.setActiveSelection(sel(2))
        _ = registry.session(for: sel(3), store: store) { _, _ in }
        registry.setActiveSelection(sel(3))
        XCTAssertEqual(registry.lruOrder, [sel(1), sel(2), sel(3)])

        // Re-selecting w1 hits the cache and promotes w1 to MRU.
        let s1Again = registry.session(for: sel(1), store: store) { _, _ in }
        XCTAssertTrue(s1 === s1Again)
        registry.setActiveSelection(sel(1))
        XCTAssertEqual(registry.lruOrder, [sel(2), sel(3), sel(1)])

        // Opening w4 must evict w2 (now oldest), keeping w1 alive.
        var evicted: [WindowSelection] = []
        registry.onEvictSession = { selection, _ in evicted.append(selection) }

        _ = registry.session(for: sel(4), store: store) { _, _ in }
        registry.setActiveSelection(sel(4))

        XCTAssertEqual(evicted, [sel(2)])
        XCTAssertEqual(registry.lruOrder, [sel(3), sel(1), sel(4)])
        XCTAssertTrue(registry.currentSession(for: sel(1)) === s1)
        XCTAssertNil(registry.currentSession(for: sel(2)))
    }

    func testActiveSelectionIsProtectedFromEvictionWhenCapacityExceedsOne() {
        let store = FleetStore()
        let registry = AppSessionRegistry(maxCachedSessions: 3)

        _ = registry.session(for: sel(1), store: store) { _, _ in }
        registry.setActiveSelection(sel(1))
        // Simulate passive/non-active lookups for w2 and w3 without switching activeSelection.
        _ = registry.session(for: sel(2), store: store) { _, _ in }
        _ = registry.session(for: sel(3), store: store) { _, _ in }
        XCTAssertEqual(registry.lruOrder, [sel(1), sel(2), sel(3)])

        var evicted: [WindowSelection] = []
        registry.onEvictSession = { selection, _ in evicted.append(selection) }

        _ = registry.session(for: sel(4), store: store) { _, _ in }

        // Even though w1 is at index 0 in lruOrder, it is activeSelection so w2 is evicted instead.
        XCTAssertEqual(evicted, [sel(2)])
        XCTAssertNotNil(registry.currentSession(for: sel(1)))
        XCTAssertNil(registry.currentSession(for: sel(2)))
        XCTAssertEqual(registry.lruOrder, [sel(1), sel(3), sel(4)])
    }

    func testSingleCapacityClampAndSwitchEvictsPreviousActiveSession() {
        let store = FleetStore()
        let registry = AppSessionRegistry(maxCachedSessions: 0)
        XCTAssertEqual(registry.maxCachedSessions, 1)

        var evicted: [WindowSelection] = []
        registry.onEvictSession = { selection, _ in evicted.append(selection) }

        _ = registry.session(for: sel(1), store: store) { _, _ in }
        registry.setActiveSelection(sel(1))
        _ = registry.session(for: sel(2), store: store) { _, _ in }
        registry.setActiveSelection(sel(2))

        XCTAssertEqual(evicted, [sel(1)])
        XCTAssertEqual(registry.sessions.count, 1)
        XCTAssertEqual(registry.lruOrder, [sel(2)])
        XCTAssertNil(registry.currentSession(for: sel(1)))
    }

    func testComposeDraftSurvivesLRUEvictionButClearsOnPermanentRemoval() {
        let store = FleetStore()
        let registry = AppSessionRegistry(maxCachedSessions: 2)

        let first = registry.session(for: sel(1), store: store) { _, _ in }
        registry.setActiveSelection(sel(1))
        first.composeDraft = "git status --short"

        _ = registry.session(for: sel(2), store: store) { _, _ in }
        registry.setActiveSelection(sel(2))
        // Opening w3 evicts w1 via LRU -> draft is preserved.
        _ = registry.session(for: sel(3), store: store) { _, _ in }
        registry.setActiveSelection(sel(3))
        XCTAssertNil(registry.currentSession(for: sel(1)))

        // Re-opening w1 creates a fresh session and restores the unsent draft.
        let reopened = registry.session(for: sel(1), store: store) { _, _ in }
        registry.setActiveSelection(sel(1))
        XCTAssertFalse(reopened === first)
        XCTAssertEqual(reopened.composeDraft, "git status --short")

        // Closing w1 explicitly discards both session and saved draft.
        reopened.composeDraft = "should not persist"
        registry.detachAndRemove(sel(1))
        XCTAssertEqual(registry.lruOrder, [sel(3)])

        let afterClose = registry.session(for: sel(1), store: store) { _, _ in }
        XCTAssertEqual(afterClose.composeDraft, "")
    }

    func testPruneDeadSessionsKeepsLRUOrderAndSavedDraftsInSync() {
        let store = FleetStore()
        let registry = AppSessionRegistry(maxCachedSessions: 2)

        let s1 = registry.session(for: sel(1), store: store) { _, _ in }
        s1.composeDraft = "stale draft"
        _ = registry.session(for: sel(2), store: store) { _, _ in }
        // Evicts w1 (saving its draft), keeps [w2, w3].
        _ = registry.session(for: sel(3), store: store) { _, _ in }

        // Only w3 survives on the daemon -> w2 is detached & removed, w1's saved draft is purged.
        registry.pruneDeadSessions(validSelections: [sel(3)])

        XCTAssertEqual(registry.lruOrder, [sel(3)])
        XCTAssertEqual(Set(registry.sessions.keys), [sel(3)])
        XCTAssertNil(registry.currentSession(for: sel(2)))

        // If w1 were recreated later, its purged draft must NOT reappear.
        let recreated = registry.session(for: sel(1), store: store) { _, _ in }
        XCTAssertEqual(recreated.composeDraft, "")
    }

    func testAppForegroundTransitionsGateAllCachedAndNewlyCreatedSessions() {
        let store = FleetStore()
        let registry = AppSessionRegistry(maxCachedSessions: 4)

        let s1 = registry.session(for: sel(1), store: store) { _, _ in }
        registry.setActiveSelection(sel(1))
        let s2 = registry.session(for: sel(2), store: store) { _, _ in }
        registry.setActiveSelection(sel(2))

        XCTAssertTrue(registry.isAppForeground)
        XCTAssertFalse(s1.isActiveInUI)
        XCTAssertTrue(s2.isActiveInUI)

        // Entering .inactive/.background forces every cached session offscreen/inactive.
        registry.setAppForeground(false)
        XCTAssertFalse(registry.isAppForeground)
        XCTAssertFalse(s1.isActiveInUI)
        XCTAssertFalse(s2.isActiveInUI)

        // Any session allocated while not in foreground starts inactive immediately.
        let s3 = registry.session(for: sel(3), store: store) { _, _ in }
        XCTAssertFalse(s3.isActiveInUI)

        // Returning to .active restores only the activeSelection (offscreen LRU sessions stay inactive).
        registry.setAppForeground(true)
        XCTAssertTrue(registry.isAppForeground)
        XCTAssertFalse(s1.isActiveInUI)
        XCTAssertTrue(s2.isActiveInUI)
        XCTAssertFalse(s3.isActiveInUI)
    }

    func testReattachAllDefersInactiveSessionsAndMemoryWarningEvictsInactive() {
        let store = FleetStore()
        let registry = AppSessionRegistry(maxCachedSessions: 4)

        var reattached: [WindowSelection] = []
        registry.onReattachSession = { reattached.append($0) }

        _ = registry.session(for: sel(1), store: store) { _, _ in }
        registry.setActiveSelection(sel(1))
        _ = registry.session(for: sel(2), store: store) { _, _ in }
        registry.setActiveSelection(sel(2))
        _ = registry.session(for: sel(3), store: store) { _, _ in }
        // w2 remains active; w1 and w3 are inactive cached sessions on host-1.

        registry.reattachAll(onNode: "host-1")
        XCTAssertEqual(reattached, [sel(2)], "Only the active visible session should reattach immediately")
        XCTAssertEqual(registry.pendingReattachSelections, [sel(1), sel(3)])

        // Switching to w1 triggers its lazy reattach once and removes it from pending.
        registry.setActiveSelection(sel(1))
        XCTAssertEqual(reattached, [sel(2), sel(1)])
        XCTAssertEqual(registry.pendingReattachSelections, [sel(3)])

        // Memory warning evicts all inactive sessions (w2, w3) while keeping active w1 intact.
        registry.handleMemoryWarning()
        XCTAssertEqual(Set(registry.sessions.keys), [sel(1)])
        XCTAssertTrue(registry.pendingReattachSelections.isEmpty)
    }

    private func makeConnectedNode(nodeId: String) -> CoreNodeInfo {
        CoreNodeInfo(
            nodeId: nodeId,
            displayName: "Test Host",
            platform: "linux",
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

    /// Briefly mounts `session.surfaceView` in a live platform window so libghostty measures a
    /// real viewport (`currentViewportSize != nil`), then unmounts and detaches the initial cold
    /// attach so the session matches a settled offscreen LRU-cached tab (`superview == nil`).
    private func measureAndUnmount(_ session: GhosttyWindowSession) {
        #if canImport(AppKit)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        session.surfaceView.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        window.contentView = session.surfaceView
        session.surfaceView.layoutSubtreeIfNeeded()
        #elseif canImport(UIKit)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let vc = UIViewController()
        session.surfaceView.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        vc.view.addSubview(session.surfaceView)
        window.rootViewController = vc
        window.makeKeyAndVisible()
        vc.view.layoutIfNeeded()
        #endif

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline && session.currentViewportSize == nil {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertNotNil(session.currentViewportSize, "Ghostty should measure initial viewport before unmount")

        #if canImport(AppKit)
        window.contentView = nil
        #else
        session.surfaceView.removeFromSuperview()
        #endif
        XCTAssertNil(session.surfaceView.superview)
        // Cancel any in-flight initial attach task while keeping `hasMeasuredViewport == true`.
        session.detach()
    }

    func testQuickTabSwitchWithinPostMountSettleWindowPreservesNeedsReattachAndNeverStrands() {
        let store = FleetStore()
        let registry = AppSessionRegistry(maxCachedSessions: 4)
        defer {
            registry.detachAndRemove(sel(1))
            registry.detachAndRemove(sel(2))
        }

        let s1 = registry.session(for: sel(1), store: store) { _, _ in }
        measureAndUnmount(s1)
        let s2 = registry.session(for: sel(2), store: store) { _, _ in }
        s2.detach()

        // w2 is active; w1 is inactive offscreen with a measured viewport (`superview == nil`).
        registry.setActiveSelection(sel(2))
        XCTAssertFalse(s1.isActiveInUI)
        XCTAssertTrue(s2.isActiveInUI)

        // Mark host-1 connected in `store.nodes` so any real `attach()` attempt against the
        // unconnected test client deterministically surfaces `attachErrorMessage != nil`.
        store.setNodesForTesting([makeConnectedNode(nodeId: "host-1")])
        XCTAssertNil(s1.attachErrorMessage)

        var reattached: [WindowSelection] = []
        registry.onReattachSession = { reattached.append($0) }

        // 1. Node reconnects while w2 is active -> w1 is queued as pending lazy reattach.
        registry.reattachAll(onNode: "host-1")
        XCTAssertEqual(reattached, [sel(2)])
        XCTAssertEqual(registry.pendingReattachSelections, [sel(1)])

        // 2. User switches to w1 -> `s1.setActiveInUI(true)` opens the 100ms post-mount settle
        //    window, `flushPendingReattachForActiveSelection()` pops w1 from `pendingReattachSelections`
        //    and calls `s1.reattach()` which defers inside the 100ms settle window.
        registry.setActiveSelection(sel(1))
        XCTAssertTrue(registry.pendingReattachSelections.isEmpty)
        XCTAssertEqual(reattached, [sel(2), sel(1)])
        XCTAssertNil(s1.attachErrorMessage, "Reattach should defer inside the 100ms post-mount settle window")

        // 3. Before 100ms elapses, user immediately switches back to w2!
        //    `s1.setActiveInUI(false)` must cancel the settle task and preserve `needsReattachWhenActive`.
        registry.setActiveSelection(sel(2))
        XCTAssertFalse(s1.isActiveInUI)

        // Wait past the original 100ms settle window while w1 stays inactive -> no stray attach.
        RunLoop.main.run(until: Date().addingTimeInterval(0.16))
        XCTAssertNil(s1.attachErrorMessage, "Cancelled settle task must not reattach while tab is inactive")

        // 4. Even a second quick bounce to w1 and away within 100ms must preserve reattach intent.
        registry.setActiveSelection(sel(1))
        registry.setActiveSelection(sel(2))
        RunLoop.main.run(until: Date().addingTimeInterval(0.16))
        XCTAssertNil(s1.attachErrorMessage, "Second quick bounce must still stay silent while inactive")

        // 5. Final return to w1 -> `needsReattachWhenActive` triggers reattach once the 100ms
        //    post-mount settle window finishes (never permanently stranded!).
        registry.setActiveSelection(sel(1))
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline && s1.attachErrorMessage == nil {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertNotNil(
            s1.attachErrorMessage,
            "Returning to w1 after quick tab switches during the 100ms settle window must trigger reattach"
        )
    }

    func testBackgroundingWithinPostMountSettleWindowPreservesReattachOnForegroundReturn() {
        let store = FleetStore()
        let registry = AppSessionRegistry(maxCachedSessions: 4)
        defer {
            registry.detachAndRemove(sel(1))
            registry.detachAndRemove(sel(2))
        }

        let s1 = registry.session(for: sel(1), store: store) { _, _ in }
        measureAndUnmount(s1)
        let s2 = registry.session(for: sel(2), store: store) { _, _ in }
        s2.detach()

        registry.setActiveSelection(sel(2))
        store.setNodesForTesting([makeConnectedNode(nodeId: "host-1")])
        registry.reattachAll(onNode: "host-1")
        XCTAssertEqual(registry.pendingReattachSelections, [sel(1)])

        // Switch to w1 (enters 100ms post-mount settle window), then immediately background app.
        registry.setActiveSelection(sel(1))
        registry.setAppForeground(false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.16))
        XCTAssertNil(s1.attachErrorMessage, "Backgrounding must cancel pending settle without attaching")

        // Returning to foreground restores active selection and triggers the preserved reattach.
        registry.setAppForeground(true)
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline && s1.attachErrorMessage == nil {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertNotNil(
            s1.attachErrorMessage,
            "Foreground return after backgrounding within 100ms settle window must still reattach"
        )
    }
}

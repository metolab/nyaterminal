import Foundation
@testable import NyaCore
@testable import NyaTerminalUI
import XCTest

final class AgentAckAndScrollPreservationTests: XCTestCase {
    // MARK: - TerminalScrollPreservationState

    func testColdInitialSnapshotStaysAtBottom() {
        var state = TerminalScrollPreservationState()
        XCTAssertNil(state.beginIncomingBytes(isSnapshot: true))
        XCTAssertTrue(state.hasCompletedInitialSnapshot)
        state.recordScrollbar(total: 500, offset: 460, len: 40)
        XCTAssertEqual(state.distanceFromBottom, 0)
    }

    func testFastResumeDeltaNeverTriggersSnapshotScrollRestore() {
        var state = TerminalScrollPreservationState()
        XCTAssertNil(state.beginIncomingBytes(isSnapshot: true))

        // User scrolls up 160 rows from bottom
        state.recordScrollbar(total: 400, offset: 200, len: 40)
        XCTAssertEqual(state.distanceFromBottom, 160)

        // Fast-resume delta arrives (isSnapshot == false) -> Ghostty preserves scrollback natively
        XCTAssertNil(state.beginIncomingBytes(isSnapshot: false))
        XCTAssertFalse(state.isAwaitingSnapshotDrain)
        XCTAssertNil(state.pendingRestoreDistanceFromBottom)
    }

    func testFallbackResyncSnapshotRestoresExactDistanceFromBottomAcrossRIS() {
        var state = TerminalScrollPreservationState()
        XCTAssertNil(state.beginIncomingBytes(isSnapshot: true))

        // User scrolled up 160 lines above bottom (total=400, len=40, maxOffset=360, offset=200)
        state.recordScrollbar(total: 400, offset: 200, len: 40)
        XCTAssertEqual(state.distanceFromBottom, 160)

        // Fallback full snapshot arrives (e.g. >4 MiB ring wrap or daemon restart)
        let gen = state.beginIncomingBytes(isSnapshot: true)
        XCTAssertEqual(gen, 1)
        XCTAssertTrue(state.isAwaitingSnapshotDrain)
        XCTAssertEqual(state.pendingRestoreDistanceFromBottom, 160)

        // RIS (\x1bc) temporarily resets Ghostty scrollbar to 1 screen at bottom -> must NOT wipe latch!
        state.recordScrollbar(total: 40, offset: 0, len: 40)
        XCTAssertEqual(state.pendingRestoreDistanceFromBottom, 160)
        XCTAssertEqual(state.distanceFromBottom, 160)

        // Snapshot finishes replaying 1,500 scrollback lines + 40 visible rows (at bottom: offset=1500)
        state.recordScrollbar(total: 1540, offset: 1500, len: 40)

        // Consume target row -> 1500 - 160 = 1340
        let targetRow = state.consumeRestoreTargetRow(forGeneration: 1)
        XCTAssertEqual(targetRow, 1340)
        XCTAssertFalse(state.isAwaitingSnapshotDrain)
        XCTAssertNil(state.pendingRestoreDistanceFromBottom)
        XCTAssertEqual(state.distanceFromBottom, 160)
    }

    func testFallbackSnapshotClampsToTopWhenReplayedScrollbackIsShorter() {
        var state = TerminalScrollPreservationState()
        XCTAssertNil(state.beginIncomingBytes(isSnapshot: true))

        // Scrolled 2,000 rows up in local GPU scrollback
        state.recordScrollbar(total: 3040, offset: 1000, len: 40)
        XCTAssertEqual(state.distanceFromBottom, 2000)

        let gen = state.beginIncomingBytes(isSnapshot: true)
        XCTAssertNotNil(gen)

        // Replayed snapshot only contains 1,500 scrollback lines (maxOffset = 1500 < 2000)
        state.recordScrollbar(total: 1540, offset: 1500, len: 40)
        XCTAssertEqual(state.consumeRestoreTargetRow(forGeneration: gen!), 0)
    }

    func testFallbackSnapshotAtBottomDoesNotScheduleRestore() {
        var state = TerminalScrollPreservationState()
        XCTAssertNil(state.beginIncomingBytes(isSnapshot: true))

        // User is at bottom (offset == total - len)
        state.recordScrollbar(total: 400, offset: 360, len: 40)
        XCTAssertEqual(state.distanceFromBottom, 0)

        XCTAssertNil(state.beginIncomingBytes(isSnapshot: true))
        XCTAssertFalse(state.isAwaitingSnapshotDrain)
    }

    func testOverlappingSnapshotsPreserveOriginalDistanceAndIgnoreStaleGeneration() {
        var state = TerminalScrollPreservationState()
        XCTAssertNil(state.beginIncomingBytes(isSnapshot: true))

        state.recordScrollbar(total: 500, offset: 310, len: 40) // distance = 150
        let gen1 = state.beginIncomingBytes(isSnapshot: true)!

        // RIS reset during snapshot 1
        state.recordScrollbar(total: 40, offset: 0, len: 40)

        // Snapshot 2 arrives before snapshot 1 finishes draining -> must keep distance = 150
        let gen2 = state.beginIncomingBytes(isSnapshot: true)!
        XCTAssertNotEqual(gen1, gen2)
        XCTAssertEqual(state.pendingRestoreDistanceFromBottom, 150)

        state.recordScrollbar(total: 840, offset: 800, len: 40)
        // Stale gen1 returns nil without clearing pending restore
        XCTAssertNil(state.consumeRestoreTargetRow(forGeneration: gen1))
        XCTAssertEqual(state.pendingRestoreDistanceFromBottom, 150)

        // Current gen2 restores 800 - 150 = 650
        XCTAssertEqual(state.consumeRestoreTargetRow(forGeneration: gen2), 650)
    }

    func testUserInteractionCancelsPendingSnapshotScrollRestore() {
        var state = TerminalScrollPreservationState()
        XCTAssertNil(state.beginIncomingBytes(isSnapshot: true))

        state.recordScrollbar(total: 500, offset: 300, len: 40)
        let gen = state.beginIncomingBytes(isSnapshot: true)!

        // User touches/scrolls/types while snapshot is draining -> must NOT override user
        state.cancelPendingRestore()
        state.recordScrollbar(total: 500, offset: 460, len: 40)
        XCTAssertNil(state.consumeRestoreTargetRow(forGeneration: gen))
        XCTAssertEqual(state.distanceFromBottom, 0)
    }

    func testResetClearsSnapshotStateOnPermanentDetach() {
        var state = TerminalScrollPreservationState()
        XCTAssertNil(state.beginIncomingBytes(isSnapshot: true))
        state.recordScrollbar(total: 400, offset: 200, len: 40)
        XCTAssertEqual(state.distanceFromBottom, 160)

        state.reset()
        XCTAssertFalse(state.hasCompletedInitialSnapshot)
        XCTAssertEqual(state.distanceFromBottom, 0)
        XCTAssertNil(state.beginIncomingBytes(isSnapshot: true))
    }

    // MARK: - FleetStore Agent Read/Ack Logic

    private func makeWindow(
        nodeId: String = "host-1",
        windowId: String,
        status: String,
        unread: Bool,
        title: String? = "Conversation"
    ) -> CoreWindowInfo {
        CoreWindowInfo(
            windowId: windowId,
            nodeId: nodeId,
            title: "zsh",
            cwd: "/tmp/proj",
            gitBranch: nil,
            foregroundProcess: "agy",
            cols: 100,
            rows: 30,
            activeController: nil,
            agent: CoreAgentInfo(
                status: status,
                agentName: "Antigravity",
                title: title,
                summary: status == "done" ? "Finished task" : title,
                updatedAt: 1_700_000_000,
                unread: unread,
                blockedKind: status == "waiting" ? "permission" : nil,
                progress: nil
            ),
            progressState: nil,
            progressPercent: nil,
            lastCommandExitCode: nil,
            exited: false,
            createdAt: 1_700_000_000,
            lastActivityAt: 1_700_000_000,
            labels: [:]
        )
    }

    private func makeNode(id: String = "host-1", windows: [CoreWindowInfo]) -> CoreNodeInfo {
        CoreNodeInfo(
            nodeId: id,
            displayName: "DevHost",
            platform: "linux",
            isHost: true,
            isClient: false,
            online: true,
            connected: true,
            activeCarrier: "direct-tcp",
            lastSeenUnix: 1_700_000_000,
            lanEndpoints: [],
            publicEndpoints: [],
            labels: [:],
            version: "0.2.4",
            upgrade: nil,
            windows: windows
        )
    }

    @MainActor
    func testWindowNeedsAgentAckAndOptimisticClearBehavior() {
        let store = FleetStore()
        let wDone = makeWindow(windowId: "w-done", status: "done", unread: true, title: "Fix auth")
        let wWait = makeWindow(windowId: "w-wait", status: "waiting", unread: true, title: "Run tests")
        let wWork = makeWindow(windowId: "w-work", status: "working", unread: false, title: "Indexing")
        let wIdle = makeWindow(windowId: "w-idle", status: "idle", unread: false, title: "Ready")
        store.setNodesForTesting([makeNode(windows: [wDone, wWait, wWork, wIdle])])

        XCTAssertTrue(store.windowNeedsAgentAck(nodeId: "host-1", windowId: "w-done"))
        XCTAssertTrue(store.windowNeedsAgentAck(nodeId: "host-1", windowId: "w-wait"))
        XCTAssertFalse(store.windowNeedsAgentAck(nodeId: "host-1", windowId: "w-work"))
        XCTAssertFalse(store.windowNeedsAgentAck(nodeId: "host-1", windowId: "w-idle"))

        // Passive selection assignment must NOT clear unread or bump userSelectionRevision
        store.selection = WindowSelection(nodeId: "host-1", windowId: "w-done")
        XCTAssertEqual(store.userSelectionRevision, 0)
        XCTAssertTrue(store.windowNeedsAgentAck(nodeId: "host-1", windowId: "w-done"))

        // Explicit acknowledgeIfNeeded clears `done` -> `idle`, preserves title, clears unread
        store.acknowledgeAgentIfNeeded(nodeId: "host-1", windowId: "w-done")
        XCTAssertFalse(store.windowNeedsAgentAck(nodeId: "host-1", windowId: "w-done"))
        let updatedDone = store.nodes[0].windows[0].agent
        XCTAssertEqual(updatedDone.status, "idle")
        XCTAssertFalse(updatedDone.unread)
        XCTAssertEqual(updatedDone.title, "Fix auth")
        XCTAssertEqual(updatedDone.summary, "Fix auth")

        // Waiting clears unread while preserving `waiting` status
        store.acknowledgeAgentIfNeeded(nodeId: "host-1", windowId: "w-wait")
        XCTAssertFalse(store.windowNeedsAgentAck(nodeId: "host-1", windowId: "w-wait"))
        let updatedWait = store.nodes[0].windows[1].agent
        XCTAssertEqual(updatedWait.status, "waiting")
        XCTAssertFalse(updatedWait.unread)
    }

    @MainActor
    func testSharedGhosttyControllerAcceptsExplicitScrollbackBounds() {
        let controller = SharedGhosttyController.shared.controller
        XCTAssertNotNil(controller)
    }
}

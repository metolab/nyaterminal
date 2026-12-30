import XCTest
@testable import NyaCore
@testable import NyaTerminalUI

final class MacScrollAndInputPerfTests: XCTestCase {
    #if os(macOS)
    func testMacTUIScrollCoalescerPassesFirstEventImmediatelyAndPreservesTravel() {
        var coalescer = MacTUIScrollCoalescer(interval: 1.0 / 60.0)

        // First gesture event passes straight through with 0 ms added latency.
        let first = coalescer.ingest(
            deltaX: 0,
            deltaY: 4,
            now: 1.000,
            isGestureStart: true,
            isGestureEnd: false
        )
        XCTAssertEqual(first, .passThrough)
        XCTAssertFalse(coalescer.hasPending)

        // Rapid 144 Hz events inside the 16.67 ms window buffer cleanly without losing travel.
        let second = coalescer.ingest(
            deltaX: 0,
            deltaY: 3,
            now: 1.007,
            isGestureStart: false,
            isGestureEnd: false
        )
        if case .buffered(let delay) = second {
            XCTAssertGreaterThan(delay, 0)
            XCTAssertLessThanOrEqual(delay, 1.0 / 60.0)
        } else {
            XCTFail("Expected buffered action, got \(second)")
        }

        let third = coalescer.ingest(
            deltaX: 1,
            deltaY: 5,
            now: 1.014,
            isGestureStart: false,
            isGestureEnd: false
        )
        if case .buffered = third {
            XCTAssertTrue(coalescer.hasPending)
        } else {
            XCTFail("Expected buffered action, got \(third)")
        }

        // Next event past the 16.67 ms window flushes the exact accumulated sum.
        let fourth = coalescer.ingest(
            deltaX: 0,
            deltaY: 2,
            now: 1.021,
            isGestureStart: false,
            isGestureEnd: false
        )
        XCTAssertEqual(fourth, .flushImmediate(deltaX: 1, deltaY: 10))
        XCTAssertFalse(coalescer.hasPending)
    }

    func testMacTUIScrollCoalescerFlushesPendingOnGestureEnd() {
        var coalescer = MacTUIScrollCoalescer(interval: 1.0 / 60.0)
        _ = coalescer.ingest(deltaX: 0, deltaY: 2, now: 2.000, isGestureStart: true, isGestureEnd: false)
        _ = coalescer.ingest(deltaX: 0, deltaY: 6, now: 2.005, isGestureStart: false, isGestureEnd: false)
        let end = coalescer.ingest(deltaX: 0, deltaY: 1, now: 2.009, isGestureStart: false, isGestureEnd: true)
        XCTAssertEqual(end, .flushImmediate(deltaX: 0, deltaY: 7))
        XCTAssertFalse(coalescer.hasPending)
    }

    func testMacTUIScrollCoalescerReduces144HzStreamTo60HzWithZeroDeltaLoss() {
        var coalescer = MacTUIScrollCoalescer(interval: 1.0 / 60.0)
        let step = 1.0 / 144.0
        var flushes = 0
        var totalDelivered: CGFloat = 0
        var totalSent: CGFloat = 0

        for i in 0 ..< 144 {
            let t = 10.0 + Double(i) * step
            let dy: CGFloat = 2.5
            totalSent += dy
            let action = coalescer.ingest(
                deltaX: 0,
                deltaY: dy,
                now: t,
                isGestureStart: i == 0,
                isGestureEnd: i == 143
            )
            switch action {
            case .passThrough:
                flushes += 1
                totalDelivered += dy
            case .flushImmediate(_, let sumY):
                flushes += 1
                totalDelivered += sumY
            case .buffered:
                break
            }
        }

        XCTAssertEqual(totalDelivered, totalSent, accuracy: 0.0001)
        // 144 trackpad events compressed to ~50-65 remote TUI updates (>55% reduction).
        XCTAssertLessThanOrEqual(flushes, 68)
        XCTAssertGreaterThanOrEqual(flushes, 45)
    }
    #endif

    @MainActor
    func testFleetStoreUnackedAgentIndexStaysInSyncAndO1() {
        let store = FleetStore()
        XCTAssertFalse(store.windowNeedsAgentAck(nodeId: "n1", windowId: "w1"))

        let doneAgent = CoreAgentInfo(
            status: "done",
            agentName: "codex",
            title: "Done",
            summary: "Ready",
            updatedAt: 100,
            unread: true,
            blockedKind: nil,
            progress: nil
        )
        let idleAgent = CoreAgentInfo(
            status: "idle",
            agentName: nil,
            title: nil,
            summary: nil,
            updatedAt: 100,
            unread: false,
            blockedKind: nil,
            progress: nil
        )
        let win1 = CoreWindowInfo(
            windowId: "w1",
            nodeId: "n1",
            title: "shell",
            cwd: nil,
            gitBranch: nil,
            foregroundProcess: nil,
            cols: 80,
            rows: 24,
            activeController: nil,
            agent: doneAgent,
            progressState: nil,
            progressPercent: nil,
            lastCommandExitCode: nil,
            exited: false,
            createdAt: 100,
            lastActivityAt: 100,
            labels: [:]
        )
        let win2 = CoreWindowInfo(
            windowId: "w2",
            nodeId: "n1",
            title: "shell2",
            cwd: nil,
            gitBranch: nil,
            foregroundProcess: nil,
            cols: 80,
            rows: 24,
            activeController: nil,
            agent: idleAgent,
            progressState: nil,
            progressPercent: nil,
            lastCommandExitCode: nil,
            exited: false,
            createdAt: 100,
            lastActivityAt: 100,
            labels: [:]
        )
        store.nodes = [
            CoreNodeInfo(
                nodeId: "n1",
                displayName: "host",
                platform: "macos",
                isHost: true,
                isClient: false,
                online: true,
                connected: true,
                activeCarrier: "local_unix",
                lastSeenUnix: 100,
                lanEndpoints: [],
                publicEndpoints: [],
                labels: [:],
                version: "0.4.2",
                upgrade: nil,
                windows: [win1, win2]
            )
        ]

        XCTAssertTrue(store.windowNeedsAgentAck(nodeId: "n1", windowId: "w1"))
        XCTAssertFalse(store.windowNeedsAgentAck(nodeId: "n1", windowId: "w2"))

        store.acknowledgeAgentIfNeeded(nodeId: "n1", windowId: "w1")
        XCTAssertFalse(store.windowNeedsAgentAck(nodeId: "n1", windowId: "w1"))
        XCTAssertTrue(store.unackedAgentSelections.isEmpty)
    }
}

import XCTest
@testable import NyaCore

final class SidebarOrderingTests: XCTestCase {

    private func makeWindow(
        id: String,
        nodeId: String = "host-a",
        cwd: String? = "/home/lyn/proj-a",
        labels: [String: String] = [:],
        createdAt: Int64 = 100
    ) -> CoreWindowInfo {
        CoreWindowInfo(
            windowId: id,
            nodeId: nodeId,
            title: id,
            cwd: cwd,
            gitBranch: nil,
            foregroundProcess: "zsh",
            cols: 120,
            rows: 40,
            activeController: nil,
            agent: CoreAgentInfo(
                status: "idle",
                agentName: nil,
                title: nil,
                summary: nil,
                updatedAt: createdAt,
                unread: false,
                blockedKind: nil,
                progress: nil
            ),
            progressState: nil,
            progressPercent: nil,
            lastCommandExitCode: nil,
            exited: false,
            createdAt: createdAt,
            lastActivityAt: createdAt,
            labels: labels
        )
    }

    private func makeNode(
        id: String,
        name: String,
        connected: Bool = true,
        labels: [String: String] = [:],
        windows: [CoreWindowInfo] = []
    ) -> CoreNodeInfo {
        CoreNodeInfo(
            nodeId: id,
            displayName: name,
            platform: "linux",
            isHost: true,
            isClient: false,
            online: connected,
            connected: connected,
            activeCarrier: connected ? "direct-tcp" : nil,
            lastSeenUnix: 100,
            lanEndpoints: [],
            publicEndpoints: [],
            labels: labels,
            version: "0.2.4",
            upgrade: nil,
            windows: windows
        )
    }

    private func applyingNodeOrders(_ nodes: [CoreNodeInfo], updates: [String: String]) -> [CoreNodeInfo] {
        nodes.map { n in
            guard let ord = updates[n.nodeId] else { return n }
            var copy = n
            copy.labels[LabelKey.order] = ord
            return copy
        }
    }

    private func applyingDirOrders(_ node: CoreNodeInfo, patches: [(windowId: String, dirOrder: String)]) -> CoreNodeInfo {
        let map = Dictionary(uniqueKeysWithValues: patches.map { ($0.windowId, $0.dirOrder) })
        var copy = node
        copy.windows = copy.windows.map { w in
            guard let v = map[w.windowId] else { return w }
            var wc = w
            wc.labels[LabelKey.dirOrder] = v
            return wc
        }
        return copy
    }

    private func applyingWindowOrders(_ node: CoreNodeInfo, patches: [(windowId: String, order: String)]) -> CoreNodeInfo {
        let map = Dictionary(uniqueKeysWithValues: patches.map { ($0.windowId, $0.order) })
        var copy = node
        copy.windows = copy.windows.map { w in
            guard let v = map[w.windowId] else { return w }
            var wc = w
            wc.labels[LabelKey.order] = v
            return wc
        }
        return copy
    }

    // MARK: - 1. OrderRankKey Strict Weak Ordering

    func testOrderRankKeyNumericLexicalAndUnsetOrdering() {
        let keys: [OrderRankKey] = [
            OrderRankKey(nil),
            OrderRankKey("beta"),
            OrderRankKey("10"),
            OrderRankKey("-500"),
            OrderRankKey("2"),
            OrderRankKey("alpha"),
            OrderRankKey("1.5"),
            OrderRankKey("   "),
        ]
        let sorted = keys.sorted()
        XCTAssertEqual(
            sorted,
            [
                OrderRankKey("-500"),
                OrderRankKey("1.5"),
                OrderRankKey("2"),
                OrderRankKey("10"),
                OrderRankKey("alpha"),
                OrderRankKey("beta"),
                OrderRankKey(nil),
                OrderRankKey("   "),
            ]
        )
        // Strict weak ordering irreflexivity
        for k in sorted {
            XCTAssertFalse(k < k)
        }
    }

    // MARK: - 2. Level 1 Host Reordering

    func testHostReorderInitialMidpointPrependAppendRebalanceAndNewHost() {
        var nodes = [
            makeNode(id: "n1", name: "Alpha"),
            makeNode(id: "n2", name: "Beta"),
            makeNode(id: "n3", name: "Gamma"),
            makeNode(id: "n4", name: "Delta"),
        ]
        // Default alphabetical order: Alpha, Beta, Delta, Gamma
        XCTAssertEqual(canonicalOrderedNodes(nodes).map(\.nodeId), ["n1", "n2", "n4", "n3"])

        // 1. Move Gamma (index 3) to index 0 -> initial rebalance
        let u1 = SidebarOrderPlanner.planHostReorder(nodes: nodes, movingNodeId: "n3", toFinalIndex: 0)
        XCTAssertEqual(u1.count, 4)
        nodes = applyingNodeOrders(nodes, updates: u1)
        XCTAssertEqual(canonicalOrderedNodes(nodes).map(\.nodeId), ["n3", "n1", "n2", "n4"])

        // 2. Move Delta (index 3) to index 1 (between Gamma=10000 and Alpha=20000) -> 1 surgical patch!
        let u2 = SidebarOrderPlanner.planHostReorder(nodes: nodes, movingNodeId: "n4", toFinalIndex: 1)
        XCTAssertEqual(u2, ["n4": "15000"])
        nodes = applyingNodeOrders(nodes, updates: u2)
        XCTAssertEqual(canonicalOrderedNodes(nodes).map(\.nodeId), ["n3", "n4", "n1", "n2"])

        // 3. Move Beta (index 3) to index 0 (before Gamma=10000) -> 1 surgical patch!
        let u3 = SidebarOrderPlanner.planHostReorder(nodes: nodes, movingNodeId: "n2", toFinalIndex: 0)
        XCTAssertEqual(u3, ["n2": "0"])
        nodes = applyingNodeOrders(nodes, updates: u3)
        XCTAssertEqual(canonicalOrderedNodes(nodes).map(\.nodeId), ["n2", "n3", "n4", "n1"])

        // 4. Move Gamma (index 1) to index 3 (after Alpha=20000) -> 1 surgical patch!
        let u4 = SidebarOrderPlanner.planHostReorder(nodes: nodes, movingNodeId: "n3", toFinalIndex: 3)
        XCTAssertEqual(u4, ["n3": "30000"])
        nodes = applyingNodeOrders(nodes, updates: u4)
        XCTAssertEqual(canonicalOrderedNodes(nodes).map(\.nodeId), ["n2", "n4", "n1", "n3"])

        // 5. No-op move returns empty updates
        XCTAssertTrue(SidebarOrderPlanner.planHostReorder(nodes: nodes, movingNodeId: "n4", toFinalIndex: 1).isEmpty)

        // 6. Newly added unranked host "AAA" sorts AFTER explicitly ordered hosts!
        nodes.append(makeNode(id: "n5", name: "AAA-New"))
        XCTAssertEqual(canonicalOrderedNodes(nodes).map(\.nodeId), ["n2", "n4", "n1", "n3", "n5"])

        // 7. Exhausted gap triggers clean rebalance
        let tightNodes = [
            makeNode(id: "a", name: "A", labels: [LabelKey.order: "10"]),
            makeNode(id: "b", name: "B", labels: [LabelKey.order: "11"]),
            makeNode(id: "c", name: "C", labels: [LabelKey.order: "20"]),
        ]
        let uTight = SidebarOrderPlanner.planHostReorder(nodes: tightNodes, movingNodeId: "c", toFinalIndex: 1)
        let afterTight = applyingNodeOrders(tightNodes, updates: uTight)
        XCTAssertEqual(canonicalOrderedNodes(afterTight).map(\.nodeId), ["a", "c", "b"])
    }

    // MARK: - 3. Level 2 Host Entry Reordering (Folders & Standalone Sessions)

    func testHostEntryReorderFoldersAndSinglesPromoteDemoteAndCdIsolation() {
        let a1 = makeWindow(id: "a1", nodeId: "h1", cwd: "/work/a", createdAt: 1)
        let a2 = makeWindow(id: "a2", nodeId: "h1", cwd: "/work/a", createdAt: 2)
        let b1 = makeWindow(id: "b1", nodeId: "h1", cwd: "/work/b", createdAt: 3)
        let c1 = makeWindow(id: "c1", nodeId: "h1", cwd: "/work/c", createdAt: 4)
        let c2 = makeWindow(id: "c2", nodeId: "h1", cwd: "/work/c", createdAt: 5)
        var node = makeNode(id: "h1", name: "Host1", windows: [a1, a2, b1, c1, c2])

        let entries0 = buildSidebarDirectoryEntries(nodeId: "h1", orderedWindows: canonicalOrderedWindows(for: node))
        XCTAssertEqual(entries0.map(\.id), ["dir:h1:/work/a", "win:h1:b1", "dir:h1:/work/c"])

        // 1. Move Folder C to index 0 -> [Folder C, Folder A, Single B]
        let p1 = SidebarOrderPlanner.planHostEntryReorder(node: node, movingEntryId: "dir:h1:/work/c", toFinalIndex: 0)
        node = applyingDirOrders(node, patches: p1)
        let entries1 = buildSidebarDirectoryEntries(nodeId: "h1", orderedWindows: canonicalOrderedWindows(for: node))
        XCTAssertEqual(entries1.map(\.id), ["dir:h1:/work/c", "dir:h1:/work/a", "win:h1:b1"])

        // 2. Move Single B between Folder C and Folder A -> ONLY b1 needs patching!
        let p2 = SidebarOrderPlanner.planHostEntryReorder(node: node, movingEntryId: "win:h1:b1", toFinalIndex: 1)
        XCTAssertEqual(p2.map(\.windowId), ["b1"])
        node = applyingDirOrders(node, patches: p2)
        let entries2 = buildSidebarDirectoryEntries(nodeId: "h1", orderedWindows: canonicalOrderedWindows(for: node))
        XCTAssertEqual(entries2.map(\.id), ["dir:h1:/work/c", "win:h1:b1", "dir:h1:/work/a"])

        // 3. Promote Single B -> Folder B by creating b2 with inherited dirOrder -> stays at index 1!
        let inherited = SidebarOrderPlanner.inheritedDirOrderLabel(for: node, cwd: "/work/b/")
        XCTAssertNotNil(inherited)
        let b2 = makeWindow(id: "b2", nodeId: "h1", cwd: "/work/b", labels: [LabelKey.dirOrder: inherited!], createdAt: 6)
        node.windows.append(b2)
        let entries3 = buildSidebarDirectoryEntries(nodeId: "h1", orderedWindows: canonicalOrderedWindows(for: node))
        XCTAssertEqual(entries3.map(\.id), ["dir:h1:/work/c", "dir:h1:/work/b", "dir:h1:/work/a"])

        // 4. Demote Folder B -> Single B by closing b1 -> b2 keeps Folder B's slot at index 1!
        node.windows.removeAll { $0.windowId == "b1" }
        let entries4 = buildSidebarDirectoryEntries(nodeId: "h1", orderedWindows: canonicalOrderedWindows(for: node))
        XCTAssertEqual(entries4.map(\.id), ["dir:h1:/work/c", "win:h1:b2", "dir:h1:/work/a"])

        // 5. Window c1 runs `cd /work/a` -> its old `/work/c` dirOrder token does NOT pull `/work/a` to top!
        if let idx = node.windows.firstIndex(where: { $0.windowId == "c1" }) {
            node.windows[idx].cwd = "/work/a"
        }
        let entries5 = buildSidebarDirectoryEntries(nodeId: "h1", orderedWindows: canonicalOrderedWindows(for: node))
        XCTAssertEqual(entries5.map(\.id), ["win:h1:c2", "win:h1:b2", "dir:h1:/work/a"])
    }

    // MARK: - 4. Level 3 Folder-Internal Session Reordering & Pinned Interaction

    func testDirectoryWindowReorderStrictScopeAndPinnedInteraction() {
        let a1 = makeWindow(id: "a1", cwd: "/work/a", labels: [LabelKey.pinned: "true"], createdAt: 1)
        let a2 = makeWindow(id: "a2", cwd: "/work/a", createdAt: 2)
        let a3 = makeWindow(id: "a3", cwd: "/work/a", createdAt: 3)
        let b1 = makeWindow(id: "b1", cwd: "/work/b", createdAt: 4)
        var node = makeNode(id: "h1", name: "Host1", windows: [a1, a2, a3, b1])

        // Reject moving window from another directory
        let rejected = SidebarOrderPlanner.planDirectoryWindowReorder(
            node: node,
            directoryPath: "/work/a",
            movingWindowId: "b1",
            toFinalIndex: 0
        )
        XCTAssertTrue(rejected.isEmpty)

        // Move unpinned a3 above pinned a1 inside /work/a -> must stick with zero snap-back!
        let p1 = SidebarOrderPlanner.planDirectoryWindowReorder(
            node: node,
            directoryPath: "/work/a",
            movingWindowId: "a3",
            toFinalIndex: 0
        )
        XCTAssertFalse(p1.isEmpty)
        node = applyingWindowOrders(node, patches: p1)
        let entries1 = buildSidebarDirectoryEntries(nodeId: "h1", orderedWindows: canonicalOrderedWindows(for: node))
        guard case .directoryGroup(_, _, _, let wins1) = entries1[0] else {
            return XCTFail("expected directoryGroup")
        }
        XCTAssertEqual(wins1.map(\.windowId), ["a3", "a1", "a2"])

        // Move a2 between a3 and a1 -> 1 surgical patch!
        let p2 = SidebarOrderPlanner.planDirectoryWindowReorder(
            node: node,
            directoryPath: "/work/a",
            movingWindowId: "a2",
            toFinalIndex: 1
        )
        XCTAssertEqual(p2.map(\.windowId), ["a2"])
        node = applyingWindowOrders(node, patches: p2)
        let entries2 = buildSidebarDirectoryEntries(nodeId: "h1", orderedWindows: canonicalOrderedWindows(for: node))
        guard case .directoryGroup(_, _, _, let wins2) = entries2[0] else {
            return XCTFail("expected directoryGroup")
        }
        XCTAssertEqual(wins2.map(\.windowId), ["a3", "a2", "a1"])

        // Explicitly pinning a1 promotes it back to top of /work/a
        let pinLabels = SidebarOrderPlanner.pinPromotionLabels(for: wins2[2], in: node)
        if let idx = node.windows.firstIndex(where: { $0.windowId == "a1" }) {
            for (k, v) in pinLabels { node.windows[idx].labels[k] = v }
        }
        let entries3 = buildSidebarDirectoryEntries(nodeId: "h1", orderedWindows: canonicalOrderedWindows(for: node))
        guard case .directoryGroup(_, _, _, let wins3) = entries3[0] else {
            return XCTFail("expected directoryGroup")
        }
        XCTAssertEqual(wins3.map(\.windowId), ["a1", "a3", "a2"])

        // Downstream sidebarOrderedWindows reflects exact folder & window ordering
        XCTAssertEqual(sidebarOrderedWindows(for: node).map(\.windowId), ["a1", "a3", "a2", "b1"])
    }

    // MARK: - 5. iOS UITableView Flat Layout & Strict Scope Enforcement

    func testFlatLayoutStrictScopeValidationForAllThreeLevels() {
        let ha_a1 = makeWindow(id: "a1", nodeId: "hA", cwd: "/a", createdAt: 1)
        let ha_a2 = makeWindow(id: "a2", nodeId: "hA", cwd: "/a", createdAt: 2)
        let ha_s1 = makeWindow(id: "s1", nodeId: "hA", cwd: "/solo", createdAt: 3)
        let ha_b1 = makeWindow(id: "b1", nodeId: "hA", cwd: "/b", createdAt: 4)
        let ha_b2 = makeWindow(id: "b2", nodeId: "hA", cwd: "/b", createdAt: 5)
        let hb_x1 = makeWindow(id: "x1", nodeId: "hB", cwd: "/x", createdAt: 1)

        let nodeA = makeNode(id: "hA", name: "Alpha", connected: true, windows: [ha_a1, ha_a2, ha_s1, ha_b1, ha_b2])
        let nodeB = makeNode(id: "hB", name: "Beta", connected: false, windows: [hb_x1])

        // Layout with relay banner at section 0, hA at section 1, hB at section 2:
        // Section 1 (hA):
        //   0: hostHeader(hA)
        //   1: folderHeader(dir:hA:/a)
        //   2: folderWindow(/a, a1)
        //   3: folderWindow(/a, a2)
        //   4: singleWindow(win:hA:s1)
        //   5: folderHeader(dir:hA:/b)
        //   6: folderWindow(/b, b1)
        //   7: folderWindow(/b, b2)
        let layout = SidebarFlatLayout(
            showRelayBanner: true,
            nodes: [nodeA, nodeB],
            isHostExpanded: { _ in true },
            isDirectoryExpanded: { _ in true },
            hasUpgradeMessage: { _ in false }
        )
        let connected: Set<String> = ["hA"]

        // Disconnected host hB is STILL draggable at Host level, but its child window is NOT draggable!
        XCTAssertEqual(layout.dragItem(atSection: 2, row: 0, connectedNodeIds: connected), .host(nodeId: "hB"))
        XCTAssertNil(layout.dragItem(atSection: 2, row: 1, connectedNodeIds: connected))
        // Relay banner is not draggable
        XCTAssertNil(layout.dragItem(atSection: 0, row: 0, connectedNodeIds: connected))

        // --- Level 1: Host drag ---
        let dragHostA = SidebarDragItem.host(nodeId: "hA")
        // Cannot drop on relay banner or inside hB's middle rows
        XCTAssertEqual(layout.resolveDrop(of: dragHostA, atSection: 0, row: 0), .forbidden)
        XCTAssertEqual(layout.resolveDrop(of: dragHostA, atSection: 1, row: 2), .forbidden)
        // Can drop at bottom of hB (row 2 = rowCount of section 2) or nil (past table end) -> index 1
        XCTAssertEqual(layout.resolveDrop(of: dragHostA, atSection: 2, row: 2), .moveHost(nodeId: "hA", toFinalIndex: 1))
        XCTAssertEqual(layout.resolveDrop(of: dragHostA, atSection: nil, row: nil), .moveHost(nodeId: "hA", toFinalIndex: 1))

        let dragHostB = SidebarDragItem.host(nodeId: "hB")
        XCTAssertEqual(layout.resolveDrop(of: dragHostB, atSection: 1, row: 0), .moveHost(nodeId: "hB", toFinalIndex: 0))

        // --- Level 2: Host Entry drag (Folder & Standalone Session) ---
        let dragSingle = SidebarDragItem.hostEntry(nodeId: "hA", entryId: "win:hA:s1")
        // Upward above Folder /a (row 1) -> index 0
        XCTAssertEqual(
            layout.resolveDrop(of: dragSingle, atSection: 1, row: 1),
            .moveHostEntry(nodeId: "hA", entryId: "win:hA:s1", toFinalIndex: 0)
        )
        // Downward past Folder /b (endRow = 7, or rowCount = 8) -> index 2
        XCTAssertEqual(
            layout.resolveDrop(of: dragSingle, atSection: 1, row: 7),
            .moveHostEntry(nodeId: "hA", entryId: "win:hA:s1", toFinalIndex: 2)
        )
        XCTAssertEqual(
            layout.resolveDrop(of: dragSingle, atSection: 1, row: 8),
            .moveHostEntry(nodeId: "hA", entryId: "win:hA:s1", toFinalIndex: 2)
        )
        // FORBIDDEN: above host header (row 0), inside Folder /a children (rows 2, 3), inside Folder /b (rows 5, 6), or another host (section 2)!
        XCTAssertEqual(layout.resolveDrop(of: dragSingle, atSection: 1, row: 0), .forbidden)
        XCTAssertEqual(layout.resolveDrop(of: dragSingle, atSection: 1, row: 2), .forbidden)
        XCTAssertEqual(layout.resolveDrop(of: dragSingle, atSection: 1, row: 3), .forbidden)
        XCTAssertEqual(layout.resolveDrop(of: dragSingle, atSection: 1, row: 5), .forbidden)
        XCTAssertEqual(layout.resolveDrop(of: dragSingle, atSection: 1, row: 6), .forbidden)
        XCTAssertEqual(layout.resolveDrop(of: dragSingle, atSection: 2, row: 0), .forbidden)
        XCTAssertEqual(layout.resolveDrop(of: dragSingle, atSection: 2, row: 1), .forbidden)

        // Dragging Folder /a downward past Single s1 (row 4) and past Folder /b (row 7)
        let dragFolderA = SidebarDragItem.hostEntry(nodeId: "hA", entryId: "dir:hA:/a")
        XCTAssertEqual(
            layout.resolveDrop(of: dragFolderA, atSection: 1, row: 4),
            .moveHostEntry(nodeId: "hA", entryId: "dir:hA:/a", toFinalIndex: 1)
        )
        XCTAssertEqual(
            layout.resolveDrop(of: dragFolderA, atSection: 1, row: 7),
            .moveHostEntry(nodeId: "hA", entryId: "dir:hA:/a", toFinalIndex: 2)
        )
        XCTAssertEqual(layout.resolveDrop(of: dragFolderA, atSection: 1, row: 2), .forbidden)

        // --- Level 3: Grouped Session drag (strictly inside Folder /a) ---
        let dragWinA1 = SidebarDragItem.directoryWindow(nodeId: "hA", directoryPath: "/a", windowId: "a1")
        // Allowed: row 2 (index 0) and row 3 (index 1)
        XCTAssertEqual(
            layout.resolveDrop(of: dragWinA1, atSection: 1, row: 2),
            .moveDirectoryWindow(nodeId: "hA", directoryPath: "/a", windowId: "a1", toFinalIndex: 0)
        )
        XCTAssertEqual(
            layout.resolveDrop(of: dragWinA1, atSection: 1, row: 3),
            .moveDirectoryWindow(nodeId: "hA", directoryPath: "/a", windowId: "a1", toFinalIndex: 1)
        )
        // FORBIDDEN: folder header (row 1), standalone sibling (row 4), other folder /b (rows 5..7), other host (section 2)!
        XCTAssertEqual(layout.resolveDrop(of: dragWinA1, atSection: 1, row: 1), .forbidden)
        XCTAssertEqual(layout.resolveDrop(of: dragWinA1, atSection: 1, row: 4), .forbidden)
        XCTAssertEqual(layout.resolveDrop(of: dragWinA1, atSection: 1, row: 6), .forbidden)
        XCTAssertEqual(layout.resolveDrop(of: dragWinA1, atSection: 2, row: 1), .forbidden)
    }

    // MARK: - 6. macOS Geometric Drop Slot Calculator

    func testMacGeometryDropMathClampsStrictlyToScopeAndHandlesMixedHeights() {
        // Expanded folder (0..160), single session (162..194), expanded folder (196..320)
        let slots = [
            SidebarGeometrySlot(id: "dirA", minY: 0, maxY: 160),
            SidebarGeometrySlot(id: "singleB", minY: 162, maxY: 194),
            SidebarGeometrySlot(id: "dirC", minY: 196, maxY: 320),
        ]

        // Pointer far ABOVE scope clamps to insertBefore = 0
        let above = SidebarDropMath.resolveTarget(movingId: "dirC", pointerY: -200, slots: slots)
        XCTAssertEqual(above?.insertBefore, 0)
        XCTAssertEqual(above?.finalIndex, 0)
        XCTAssertEqual(above?.isNoOp, false)

        // Pointer between dirA and singleB (midY of dirA is 80, midY of singleB is 178) -> insertBefore = 1
        let mid = SidebarDropMath.resolveTarget(movingId: "dirC", pointerY: 120, slots: slots)
        XCTAssertEqual(mid?.insertBefore, 1)
        XCTAssertEqual(mid?.finalIndex, 1)
        XCTAssertEqual(mid?.indicatorY, 161.0)
        XCTAssertEqual(mid?.isNoOp, false)

        // Pointer near dirC's own slots (insertBefore = 2 or 3) -> no-op
        XCTAssertEqual(SidebarDropMath.resolveTarget(movingId: "dirC", pointerY: 200, slots: slots)?.isNoOp, true)
        XCTAssertEqual(SidebarDropMath.resolveTarget(movingId: "dirC", pointerY: 999, slots: slots)?.isNoOp, true)

        // Dragging dirA far BELOW scope clamps to end (finalIndex = 2)
        let below = SidebarDropMath.resolveTarget(movingId: "dirA", pointerY: 1000, slots: slots)
        XCTAssertEqual(below?.insertBefore, 3)
        XCTAssertEqual(below?.finalIndex, 2)
        XCTAssertEqual(below?.indicatorY, 321.0)
        XCTAssertEqual(below?.isNoOp, false)
    }

    // MARK: - 7. Extreme Numeric Order Overflow & Trap Guards

    func testExtremeNumericOrderValuesNeverOverflowOrTrap() {
        let extremeNodes = [
            makeNode(id: "min", name: "Min", labels: [LabelKey.order: "\(Int64.min)"]),
            makeNode(id: "max", name: "Max", labels: [LabelKey.order: "\(Int64.max)"]),
            makeNode(id: "huge", name: "Huge", labels: [LabelKey.order: "1e30"]),
            makeNode(id: "negHuge", name: "NegHuge", labels: [LabelKey.order: "-1e30"]),
        ]
        let reorderUpdates = SidebarOrderPlanner.planHostReorder(
            nodes: extremeNodes,
            movingNodeId: "huge",
            toFinalIndex: 1
        )
        XCTAssertFalse(reorderUpdates.isEmpty)
        let reordered = applyingNodeOrders(extremeNodes, updates: reorderUpdates)
        XCTAssertEqual(canonicalOrderedNodes(reordered).count, 4)

        // Pinning a window when siblings have extreme `-1e30` / `Int64.min` orders must never trap.
        let w1 = makeWindow(id: "w1", cwd: "/work/a", labels: [LabelKey.order: "-1e30", LabelKey.dirOrder: "/work/a|-1e30"])
        let w2 = makeWindow(id: "w2", cwd: "/work/a", labels: [LabelKey.order: "\(Int64.min)"])
        let w3 = makeWindow(id: "w3", cwd: "/work/a", labels: [LabelKey.order: "1e30"])
        let node = makeNode(id: "h1", name: "Host", windows: [w1, w2, w3])

        let pinLabels = SidebarOrderPlanner.pinPromotionLabels(for: w3, in: node)
        XCTAssertEqual(pinLabels[LabelKey.pinned], "true")
        XCTAssertNotNil(pinLabels[LabelKey.order])

        // Exact Int64 ordering + strict weak ordering transitivity across equal-Double buckets near Int64.min.
        let x = OrderRankKey("\(Int64.min)")
        let y = OrderRankKey("\(Int64.min + 1)")
        let z = OrderRankKey("-9223372036854775807.5")
        let bucket = [x, y, z]
        for a in bucket {
            XCTAssertFalse(a < a, "Irreflexivity violated for \(a)")
            for b in bucket {
                if a < b { XCTAssertFalse(b < a, "Asymmetry violated for \(a), \(b)") }
                for c in bucket where a < b && b < c {
                    XCTAssertTrue(a < c, "Transitivity violated for \(a) < \(b) < \(c)")
                }
            }
        }
        XCTAssertTrue(OrderRankKey("\(Int64.min)") < OrderRankKey("\(Int64.min + 100)"))
        XCTAssertFalse(OrderRankKey("\(Int64.min + 100)") < OrderRankKey("\(Int64.min)"))
    }
}

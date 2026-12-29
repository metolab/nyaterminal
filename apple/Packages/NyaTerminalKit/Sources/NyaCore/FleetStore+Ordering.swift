import Foundation

extension FleetStore {
    // MARK: - Unified Sidebar Ordering, Expansion & Navigation

    public func isExpanded(_ nodeId: String) -> Bool {
        !collapsedMachines.contains(nodeId)
    }

    public func toggleExpanded(_ nodeId: String) {
        if collapsedMachines.contains(nodeId) {
            collapsedMachines.remove(nodeId)
        } else {
            collapsedMachines.insert(nodeId)
        }
    }

    public func isDirectoryExpanded(_ groupId: String) -> Bool {
        !collapsedDirectories.contains(groupId)
    }

    public func toggleDirectoryExpanded(_ groupId: String) {
        if collapsedDirectories.contains(groupId) {
            collapsedDirectories.remove(groupId)
        } else {
            collapsedDirectories.insert(groupId)
        }
    }

    public func sidebarDirectoryEntries(
        for node: CoreNodeInfo,
        filteredWindows: [CoreWindowInfo]? = nil
    ) -> [SidebarDirectoryEntry] {
        let wins = filteredWindows ?? orderedWindows(for: node)
        return buildSidebarDirectoryEntries(nodeId: node.nodeId, orderedWindows: wins)
    }

    public func orderedNodes() -> [CoreNodeInfo] {
        canonicalOrderedNodes(nodes)
    }

    public func orderedHostNodes() -> [CoreNodeInfo] {
        canonicalOrderedNodes(nodes.filter { $0.isHost })
    }

    public func orderedWindows(for node: CoreNodeInfo) -> [CoreWindowInfo] {
        canonicalOrderedWindows(for: node)
    }

    public func flatOrderedWindows() -> [WindowSelection] {
        orderedHostNodes().flatMap { node in
            sidebarOrderedWindows(for: node).map {
                WindowSelection(nodeId: node.nodeId, windowId: $0.windowId)
            }
        }
    }

    public func selectWindow(_ target: WindowSelection) {
        if agentSelection != nil {
            agentSelection = nil
        }
        if selection != target {
            selection = target
        }
        userSelectionRevision &+= 1
    }

    public func markUserSelectionInteraction() {
        userSelectionRevision &+= 1
    }

    public func selectAdjacentWindow(delta: Int) {
        let all = flatOrderedWindows()
        guard !all.isEmpty else { return }
        guard let current = selection, let idx = all.firstIndex(of: current) else {
            if let first = all.first {
                selectWindow(first)
            }
            return
        }
        let nextIdx = (idx + delta + all.count) % all.count
        selectWindow(all[nextIdx])
    }

    public func groupedNodes(searchQuery: String = "") -> [NodeGroupSection] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = orderedNodes().filter { node in
            if q.isEmpty { return true }
            if node.displayName.lowercased().contains(q) { return true }
            if (node.labels[LabelKey.group] ?? "").lowercased().contains(q) { return true }
            return node.windows.contains {
                displayTitle(for: $0).lowercased().contains(q)
                    || $0.title.lowercased().contains(q)
                    || ($0.cwd ?? "").lowercased().contains(q)
                    || ($0.labels[LabelKey.group] ?? "").lowercased().contains(q)
            }
        }

        var buckets: [String: [CoreNodeInfo]] = [:]
        for node in filtered {
            let group = node.labels[LabelKey.group]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = (group?.isEmpty == false) ? group! : "Machines"
            buckets[key, default: []].append(node)
        }

        return buckets.keys.sorted { lhs, rhs in
            lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
        }.map { key in
            NodeGroupSection(id: key, name: key, nodes: buckets[key] ?? [])
        }
    }

    public func groupedWindows(for node: CoreNodeInfo, searchQuery: String = "") -> [WindowGroupSection] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = orderedWindows(for: node).filter { w in
            if q.isEmpty { return true }
            return displayTitle(for: w).lowercased().contains(q)
                || w.title.lowercased().contains(q)
                || (w.cwd ?? "").lowercased().contains(q)
                || (w.foregroundProcess ?? "").lowercased().contains(q)
                || (w.labels[LabelKey.group] ?? "").lowercased().contains(q)
        }

        var buckets: [String: [CoreWindowInfo]] = [:]
        for w in filtered {
            let g = w.labels[LabelKey.group]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = (g?.isEmpty == false) ? g! : ""
            buckets[key, default: []].append(w)
        }

        return buckets.keys.sorted().map { key in
            WindowGroupSection(id: "\(node.nodeId)::\(key)", name: key, windows: buckets[key] ?? [])
        }
    }

    public func selectedNode() -> CoreNodeInfo? {
        if let asel = agentSelection,
           let node = nodes.first(where: { $0.nodeId == asel.nodeId }) {
            return node
        }
        guard let sel = selection else { return orderedHostNodes().first(where: { $0.connected }) }
        return nodes.first(where: { $0.nodeId == sel.nodeId })
    }

    public func selectedWindow() -> CoreWindowInfo? {
        guard let sel = selection else { return nil }
        return nodes
            .first(where: { $0.nodeId == sel.nodeId })?
            .windows.first(where: { $0.windowId == sel.windowId })
    }

    public func currentDirectoryWindowTarget() -> (nodeId: String, cwd: String?)? {
        if let agent = selectedAgentSession(),
           let node = nodes.first(where: { $0.nodeId == agent.nodeId }),
           node.connected {
            return (node.nodeId, agent.cwd.isEmpty ? nil : agent.cwd)
        }
        if let win = selectedWindow(),
           let node = nodes.first(where: { $0.nodeId == win.nodeId }),
           node.connected {
            let cwd = normalizedDirectoryKey(for: win)
            return (node.nodeId, cwd)
        }
        if let fallback = selectedNode(), fallback.connected {
            return (fallback.nodeId, nil)
        }
        if let firstConnected = orderedHostNodes().first(where: { $0.connected }) {
            return (firstConnected.nodeId, nil)
        }
        return nil
    }

    // MARK: - Windows, Labels & Agent

    public func createWindow(
        on nodeId: String,
        group: String? = nil,
        cwd: String? = nil,
        cols: UInt16 = 100,
        rows: UInt16 = 30
    ) async throws -> CoreWindowInfo {
        guard let client else {
            throw NSError(domain: "NyaCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Core unavailable"])
        }
        var labels: [String: String] = [:]
        if let g = group?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty {
            labels[LabelKey.group] = g
        }
        if let node = nodes.first(where: { $0.nodeId == nodeId }),
           let inheritedDirOrder = SidebarOrderPlanner.inheritedDirOrderLabel(for: node, cwd: cwd) {
            labels[LabelKey.dirOrder] = inheritedDirOrder
        }
        let safeCols = max(cols, 10)
        let safeRows = max(rows, 4)
        let win = try await client.createWindow(
            nodeId: nodeId,
            cols: safeCols,
            rows: safeRows,
            cwd: cwd,
            labels: labels
        )
        await refreshSnapshotNow()
        selectWindow(WindowSelection(nodeId: nodeId, windowId: win.windowId))
        return win
    }

    public func closeWindow(
        nodeId: String,
        windowId: String,
        claimFallback: Bool = true
    ) async throws {
        guard let client else { return }
        let closedWasSelected = (selection == WindowSelection(nodeId: nodeId, windowId: windowId))
        try await client.closeWindow(nodeId: nodeId, windowId: windowId)
        onAgentNotificationCleared?(nodeId, windowId)
        await refreshSnapshotNow()
        if claimFallback && closedWasSelected && selection != nil {
            markUserSelectionInteraction()
        }
    }

    public func patchWindowLabels(
        nodeId: String,
        windowId: String,
        set: [String: String],
        remove: [String] = []
    ) async throws {
        guard let client else { return }
        _ = try await client.patchWindowLabels(
            nodeId: nodeId,
            windowId: windowId,
            set: set,
            remove: remove
        )
        await refreshSnapshotNow()
    }

    public func patchNodeLabels(nodeId: String, set: [String: String], remove: [String] = []) async throws {
        guard let client else { return }
        try await client.patchNodeLabels(nodeId: nodeId, set: set, remove: remove)
        await refreshSnapshotNow()
    }

    // MARK: - Optimistic Label Overlays & Multi-Device Synced Reorder

    internal func mergePendingLabelOverrides(into incoming: [CoreNodeInfo]) -> [CoreNodeInfo] {
        guard !pendingNodeLabelOverrides.isEmpty || !pendingWindowLabelOverrides.isEmpty else {
            return incoming
        }
        let now = Date()
        pendingNodeLabelOverrides = pendingNodeLabelOverrides.filter { $0.value.expiresAt > now }
        pendingWindowLabelOverrides = pendingWindowLabelOverrides.filter { $0.value.expiresAt > now }
        guard !pendingNodeLabelOverrides.isEmpty || !pendingWindowLabelOverrides.isEmpty else {
            return incoming
        }

        var result = incoming
        for nIdx in result.indices {
            let nid = result[nIdx].nodeId
            if var overlay = pendingNodeLabelOverrides[nid] {
                var remaining: [String: String] = [:]
                for (k, v) in overlay.set {
                    if result[nIdx].labels[k] != v {
                        result[nIdx].labels[k] = v
                        remaining[k] = v
                    }
                }
                if remaining.isEmpty {
                    pendingNodeLabelOverrides.removeValue(forKey: nid)
                } else {
                    overlay.set = remaining
                    pendingNodeLabelOverrides[nid] = overlay
                }
            }

            if !pendingWindowLabelOverrides.isEmpty {
                for wIdx in result[nIdx].windows.indices {
                    let sel = WindowSelection(nodeId: nid, windowId: result[nIdx].windows[wIdx].windowId)
                    if var overlay = pendingWindowLabelOverrides[sel] {
                        var remaining: [String: String] = [:]
                        for (k, v) in overlay.set {
                            if result[nIdx].windows[wIdx].labels[k] != v {
                                result[nIdx].windows[wIdx].labels[k] = v
                                remaining[k] = v
                            }
                        }
                        if remaining.isEmpty {
                            pendingWindowLabelOverrides.removeValue(forKey: sel)
                        } else {
                            overlay.set = remaining
                            pendingWindowLabelOverrides[sel] = overlay
                        }
                    }
                }
            }
        }
        return result
    }

    private func applyOptimisticNodeLabels(_ updates: [String: [String: String]]) {
        guard !updates.isEmpty else { return }
        let expiry = Date().addingTimeInterval(4.0)
        for (nid, setMap) in updates {
            var merged = pendingNodeLabelOverrides[nid]?.set ?? [:]
            for (k, v) in setMap { merged[k] = v }
            pendingNodeLabelOverrides[nid] = PendingLabelOverlay(set: merged, expiresAt: expiry)
            if let idx = nodes.firstIndex(where: { $0.nodeId == nid }) {
                for (k, v) in setMap { nodes[idx].labels[k] = v }
            }
        }
    }

    private func applyOptimisticWindowLabels(nodeId: String, updates: [(windowId: String, set: [String: String])]) {
        guard !updates.isEmpty else { return }
        let expiry = Date().addingTimeInterval(4.0)
        let nIdx = nodes.firstIndex(where: { $0.nodeId == nodeId })
        for (wid, setMap) in updates {
            let sel = WindowSelection(nodeId: nodeId, windowId: wid)
            var merged = pendingWindowLabelOverrides[sel]?.set ?? [:]
            for (k, v) in setMap { merged[k] = v }
            pendingWindowLabelOverrides[sel] = PendingLabelOverlay(set: merged, expiresAt: expiry)
            if let nIdx, let wIdx = nodes[nIdx].windows.firstIndex(where: { $0.windowId == wid }) {
                for (k, v) in setMap { nodes[nIdx].windows[wIdx].labels[k] = v }
            }
        }
    }

    private func enqueueReorderWork(_ work: @escaping @MainActor () async -> Void) {
        let prev = reorderChainTask
        reorderChainTask = Task { @MainActor in
            await prev?.value
            await work()
        }
    }

    public func reorderHostNode(_ nodeId: String, toFinalIndex targetIndex: Int) {
        let updates = SidebarOrderPlanner.planHostReorder(
            nodes: nodes,
            movingNodeId: nodeId,
            toFinalIndex: targetIndex
        )
        guard !updates.isEmpty else { return }

        let overlayMap = Dictionary(uniqueKeysWithValues: updates.map { ($0.key, [LabelKey.order: $0.value]) })
        applyOptimisticNodeLabels(overlayMap)

        let orderedPatches = updates.sorted { OrderRankKey($0.value) < OrderRankKey($1.value) }
        enqueueReorderWork { [weak self] in
            guard let self, let client = self.client else { return }
            for (nid, rank) in orderedPatches {
                do {
                    try await client.patchNodeLabels(nodeId: nid, set: [LabelKey.order: rank], remove: [])
                } catch {
                    self.pendingNodeLabelOverrides.removeValue(forKey: nid)
                }
            }
            await self.refreshSnapshotNow()
        }
    }

    public func reorderHostEntry(nodeId: String, entryId: String, toFinalIndex targetIndex: Int) {
        guard let node = nodes.first(where: { $0.nodeId == nodeId }), node.connected else { return }
        let patches = SidebarOrderPlanner.planHostEntryReorder(
            node: node,
            movingEntryId: entryId,
            toFinalIndex: targetIndex
        )
        guard !patches.isEmpty else { return }

        applyOptimisticWindowLabels(
            nodeId: nodeId,
            updates: patches.map { (windowId: $0.windowId, set: [LabelKey.dirOrder: $0.dirOrder]) }
        )

        enqueueReorderWork { [weak self] in
            guard let self, let client = self.client else { return }
            for (wid, dirOrder) in patches {
                do {
                    _ = try await client.patchWindowLabels(
                        nodeId: nodeId,
                        windowId: wid,
                        set: [LabelKey.dirOrder: dirOrder],
                        remove: []
                    )
                } catch {
                    self.pendingWindowLabelOverrides.removeValue(
                        forKey: WindowSelection(nodeId: nodeId, windowId: wid)
                    )
                }
            }
            await self.refreshSnapshotNow()
        }
    }

    public func reorderWindowInDirectory(
        nodeId: String,
        directoryPath: String,
        windowId: String,
        toFinalIndex targetIndex: Int
    ) {
        guard let node = nodes.first(where: { $0.nodeId == nodeId }), node.connected else { return }
        let patches = SidebarOrderPlanner.planDirectoryWindowReorder(
            node: node,
            directoryPath: directoryPath,
            movingWindowId: windowId,
            toFinalIndex: targetIndex
        )
        guard !patches.isEmpty else { return }

        applyOptimisticWindowLabels(
            nodeId: nodeId,
            updates: patches.map { (windowId: $0.windowId, set: [LabelKey.order: $0.order]) }
        )

        enqueueReorderWork { [weak self] in
            guard let self, let client = self.client else { return }
            for (wid, order) in patches {
                do {
                    _ = try await client.patchWindowLabels(
                        nodeId: nodeId,
                        windowId: wid,
                        set: [LabelKey.order: order],
                        remove: []
                    )
                } catch {
                    self.pendingWindowLabelOverrides.removeValue(
                        forKey: WindowSelection(nodeId: nodeId, windowId: wid)
                    )
                }
            }
            await self.refreshSnapshotNow()
        }
    }

    public func toggleWindowPinned(nodeId: String, windowId: String) {
        guard let node = nodes.first(where: { $0.nodeId == nodeId }),
              let win = node.windows.first(where: { $0.windowId == windowId }) else { return }
        let currentlyPinned = win.labels[LabelKey.pinned] == "true"
        let setMap: [String: String] = currentlyPinned
            ? [LabelKey.pinned: "false"]
            : SidebarOrderPlanner.pinPromotionLabels(for: win, in: node)
        applyOptimisticWindowLabels(nodeId: nodeId, updates: [(windowId: windowId, set: setMap)])
        enqueueReorderWork { [weak self] in
            guard let self else { return }
            do {
                try await self.patchWindowLabels(nodeId: nodeId, windowId: windowId, set: setMap)
            } catch {
                self.pendingWindowLabelOverrides.removeValue(
                    forKey: WindowSelection(nodeId: nodeId, windowId: windowId)
                )
                await self.refreshSnapshotNow()
            }
        }
    }

    public func windowNeedsAgentAck(nodeId: String, windowId: String) -> Bool {
        guard let node = nodes.first(where: { $0.nodeId == nodeId }),
              let win = node.windows.first(where: { $0.windowId == windowId })
        else { return false }
        return win.agent.unread || win.agent.status == "done"
    }

    public func acknowledgeAgentIfNeeded(nodeId: String, windowId: String) {
        guard windowNeedsAgentAck(nodeId: nodeId, windowId: windowId) else { return }
        acknowledgeAgent(nodeId: nodeId, windowId: windowId)
    }

    public func acknowledgeAgent(nodeId: String, windowId: String) {
        if let nIdx = nodes.firstIndex(where: { $0.nodeId == nodeId }),
           let wIdx = nodes[nIdx].windows.firstIndex(where: { $0.windowId == windowId }) {
            let cur = nodes[nIdx].windows[wIdx].agent
            if cur.unread || cur.status == "done" {
                let nextStatus = (cur.status == "done") ? "idle" : cur.status
                let nextSummary = (cur.status == "done") ? cur.title : cur.summary
                nodes[nIdx].windows[wIdx].agent = CoreAgentInfo(
                    status: nextStatus,
                    agentName: cur.agentName,
                    title: cur.title,
                    summary: nextSummary,
                    updatedAt: cur.updatedAt,
                    unread: false,
                    blockedKind: cur.blockedKind,
                    progress: cur.progress
                )
            }
        }
        onAgentNotificationCleared?(nodeId, windowId)
        guard let client else { return }
        Task {
            try? await client.acknowledgeAgent(nodeId: nodeId, windowId: windowId)
        }
    }
}

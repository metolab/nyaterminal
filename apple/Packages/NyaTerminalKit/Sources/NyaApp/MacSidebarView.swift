#if os(macOS)
import AppKit
import NyaCore
import SwiftUI

private enum MacSidebarCoordSpace {
    static let content = "nyaterminal.macSidebar.content"
}

private struct SidebarFrameMapKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, rhs in rhs })
    }
}

private extension View {
    func trackSidebarFrame(_ key: String) -> some View {
        background(
            GeometryReader { geo in
                Color.clear.preference(
                    key: SidebarFrameMapKey.self,
                    value: [key: geo.frame(in: .named(MacSidebarCoordSpace.content))]
                )
            }
        )
    }
}

/// Manages macOS long-press drag-to-reorder state, strict scope clamping, floating preview pill,
/// insertion indicator, Escape/resign cancellation, haptic feedback, cursor, and edge auto-scroll.
@MainActor
@Observable
final class MacSidebarDragController {
    private(set) var activeItem: SidebarDragItem?
    private(set) var previewTitle: String = ""
    private(set) var previewIcon: String = "terminal"
    private(set) var previewBadge: String?
    private(set) var pointerY: CGFloat = 0
    private(set) var target: SidebarGeometryTarget?
    private(set) var scopeHighlightKey: String?
    private(set) var indicatorLeadingInset: CGFloat = 10

    @ObservationIgnored var frames: [String: CGRect] = [:]
    @ObservationIgnored weak var scrollView: NSScrollView?
    @ObservationIgnored private var cursorPushed: Bool = false
    @ObservationIgnored private var escapeMonitor: Any?
    @ObservationIgnored private var autoScrollTimer: Timer?
    @ObservationIgnored private var autoScrollVelocity: CGFloat = 0
    @ObservationIgnored private var suppressTapUntil: Date = .distantPast
    @ObservationIgnored private(set) var gestureCancelled: Bool = false
    @ObservationIgnored private var currentSlotResolver: ((SidebarDragItem) -> [SidebarGeometrySlot])?
    @ObservationIgnored private var onCommitAction: ((SidebarDragItem, Int) -> Void)?

    var isDragging: Bool { activeItem != nil }

    func configure(
        slotResolver: @escaping (SidebarDragItem) -> [SidebarGeometrySlot],
        onCommit: @escaping (SidebarDragItem, Int) -> Void
    ) {
        self.currentSlotResolver = slotResolver
        self.onCommitAction = onCommit
    }

    func consumeTapSuppression() -> Bool {
        if isDragging || Date() < suppressTapUntil {
            return true
        }
        return false
    }

    func resetGestureCancellation() {
        gestureCancelled = false
    }

    func beginDrag(
        item: SidebarDragItem,
        title: String,
        icon: String,
        badge: String?,
        initialPointerY: CGFloat?
    ) {
        guard !gestureCancelled else { return }
        guard let slots = currentSlotResolver?(item), slots.count >= 2 else { return }

        let fallbackY: CGFloat = {
            if let key = sourceFrameKey(for: item), let rect = frames[key] {
                return rect.midY
            }
            return slots.first.map { CGFloat($0.midY) } ?? 0
        }()

        activeItem = item
        previewTitle = title
        previewIcon = icon
        previewBadge = badge
        pointerY = initialPointerY ?? fallbackY
        suppressTapUntil = Date().addingTimeInterval(60)

        switch item {
        case .host:
            scopeHighlightKey = nil
            indicatorLeadingInset = 10
        case .hostEntry(let nodeId, _):
            scopeHighlightKey = "scope:host:\(nodeId)"
            indicatorLeadingInset = 22
        case .directoryWindow(let nodeId, let dirPath, _):
            scopeHighlightKey = "scope:dir:dir:\(nodeId):\(dirPath)"
            indicatorLeadingInset = 36
        }

        if !cursorPushed {
            NSCursor.closedHand.push()
            cursorPushed = true
        }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        installEscapeMonitor()
        recomputeTarget(for: item, pointerY: pointerY)
    }

    func updateDrag(pointerY newY: CGFloat) {
        guard let item = activeItem, !gestureCancelled else { return }
        pointerY = newY
        recomputeTarget(for: item, pointerY: newY)
        updateEdgeAutoScroll(pointerY: newY)
    }

    func commitDrag() {
        guard let item = activeItem else {
            resetGestureCancellation()
            return
        }
        let resolved = target
        teardownDrag(suppressTap: true)
        if let resolved, !resolved.isNoOp {
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
            onCommitAction?(item, resolved.finalIndex)
        }
    }

    func cancelDrag() {
        guard activeItem != nil else { return }
        gestureCancelled = true
        teardownDrag(suppressTap: true)
    }

    func isSourceDimmed(hostNodeId: String) -> Bool {
        if case .host(let nid) = activeItem, nid == hostNodeId { return true }
        return false
    }

    func isSourceDimmed(hostEntryId: String, nodeId: String) -> Bool {
        if case .hostEntry(let nid, let eid) = activeItem, nid == nodeId, eid == hostEntryId {
            return true
        }
        return false
    }

    func isSourceDimmed(directoryWindowId: String, nodeId: String, directoryPath: String) -> Bool {
        if case .directoryWindow(let nid, let path, let wid) = activeItem,
           nid == nodeId, path == directoryPath, wid == directoryWindowId {
            return true
        }
        return false
    }

    var clampedPreviewY: CGFloat {
        guard let item = activeItem, let slots = currentSlotResolver?(item),
              let first = slots.first, let last = slots.last else {
            return pointerY
        }
        let minY = CGFloat(first.minY)
        let maxY = CGFloat(last.maxY)
        // Soft rubber-band clamping outside the valid scope gives tactile boundary feedback.
        if pointerY < minY {
            return minY - min((minY - pointerY) * 0.18, 12)
        }
        if pointerY > maxY {
            return maxY + min((pointerY - maxY) * 0.18, 12)
        }
        return pointerY
    }

    var scopeHighlightRect: CGRect? {
        guard let key = scopeHighlightKey else { return nil }
        return frames[key]
    }

    private func movingId(for item: SidebarDragItem) -> String {
        switch item {
        case .host(let nodeId): return nodeId
        case .hostEntry(_, let entryId): return entryId
        case .directoryWindow(_, _, let windowId): return windowId
        }
    }

    private func sourceFrameKey(for item: SidebarDragItem) -> String? {
        switch item {
        case .host(let nodeId): return "header:host:\(nodeId)"
        case .hostEntry(_, let entryId): return "header:entry:\(entryId)"
        case .directoryWindow(let nodeId, _, let windowId): return "row:win:\(nodeId):\(windowId)"
        }
    }

    private func recomputeTarget(for item: SidebarDragItem, pointerY y: CGFloat) {
        guard let slots = currentSlotResolver?(item), slots.count >= 2 else {
            target = nil
            return
        }
        let prevIdx = target?.insertBefore
        let next = SidebarDropMath.resolveTarget(
            movingId: movingId(for: item),
            pointerY: Double(y),
            slots: slots
        )
        if prevIdx != next?.insertBefore, next != nil, prevIdx != nil {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        target = next
    }

    private func updateEdgeAutoScroll(pointerY y: CGFloat) {
        guard let scrollView, let docView = scrollView.documentView, docView.isFlipped else {
            stopAutoScroll()
            return
        }
        let visible = scrollView.contentView.bounds
        let edgeZone: CGFloat = 34
        let topDist = y - visible.minY
        let bottomDist = visible.maxY - y
        if topDist < edgeZone && visible.minY > 0 {
            let factor = max(0, min(1, (edgeZone - topDist) / edgeZone))
            autoScrollVelocity = -(2.0 + factor * 6.0)
            startAutoScrollIfNeeded()
        } else if bottomDist < edgeZone && visible.maxY < docView.bounds.height {
            let factor = max(0, min(1, (edgeZone - bottomDist) / edgeZone))
            autoScrollVelocity = 2.0 + factor * 6.0
            startAutoScrollIfNeeded()
        } else {
            stopAutoScroll()
        }
    }

    private func startAutoScrollIfNeeded() {
        guard autoScrollTimer == nil else { return }
        autoScrollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.stepAutoScroll()
            }
        }
    }

    private func stepAutoScroll() {
        guard let item = activeItem,
              let scrollView,
              let docView = scrollView.documentView,
              docView.isFlipped,
              autoScrollVelocity != 0 else {
            stopAutoScroll()
            return
        }
        let clip = scrollView.contentView
        let maxOriginY = max(0, docView.bounds.height - clip.bounds.height)
        let nextOriginY = min(max(0, clip.bounds.origin.y + autoScrollVelocity), maxOriginY)
        let delta = nextOriginY - clip.bounds.origin.y
        guard abs(delta) > 0.1 else {
            stopAutoScroll()
            return
        }
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: nextOriginY))
        scrollView.reflectScrolledClipView(clip)
        pointerY += delta
        recomputeTarget(for: item, pointerY: pointerY)
    }

    private func stopAutoScroll() {
        autoScrollTimer?.invalidate()
        autoScrollTimer = nil
        autoScrollVelocity = 0
    }

    private func installEscapeMonitor() {
        removeEscapeMonitor()
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 { // Escape
                Task { @MainActor [weak self] in
                    self?.cancelDrag()
                }
                return nil
            }
            return event
        }
    }

    private func removeEscapeMonitor() {
        if let monitor = escapeMonitor {
            NSEvent.removeMonitor(monitor)
            escapeMonitor = nil
        }
    }

    private func teardownDrag(suppressTap: Bool) {
        stopAutoScroll()
        removeEscapeMonitor()
        if cursorPushed {
            NSCursor.pop()
            cursorPushed = false
        }
        activeItem = nil
        target = nil
        scopeHighlightKey = nil
        if suppressTap {
            suppressTapUntil = Date().addingTimeInterval(0.18)
        }
    }
}

private struct MacScrollViewProbe: NSViewRepresentable {
    let onAttach: (NSScrollView) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { [weak view] in
            if let sv = view?.enclosingScrollView {
                onAttach(sv)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let sv = nsView.enclosingScrollView {
            onAttach(sv)
        }
    }
}

/// Dense macOS sidebar supporting long-press drag-to-reorder at all 3 hierarchy levels:
/// - Hosts (freely among hosts)
/// - Folders & Standalone Sessions (strictly within their parent host)
/// - Grouped Sessions (strictly within their parent folder)
struct MacSidebarView: View {
    @Bindable var store: FleetStore
    let hoverState: SidebarHoverState
    let onTriggerSettings: () -> Void
    let onCreateWindow: (String, String?) -> Void
    let onSelectWindow: (WindowSelection) -> Void
    let onCloseWindow: (WindowSelection) -> Void
    let onOpenDirectoryInFiles: (String, String) -> Void
    let onEditLabels: (LabelEditTarget) -> Void
    let onPickAndPushBinary: (String) -> Void
    let machineTooltip: (CoreNodeInfo) -> String
    let windowTooltip: (CoreWindowInfo) -> String

    @State private var drag = MacSidebarDragController()

    var body: some View {
        let nodes = store.orderedHostNodes()

        VStack(spacing: 0) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 1) {
                    if nodes.isEmpty {
                        Button(action: onTriggerSettings) {
                            Label("Connect Relay…", systemImage: "plus")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                    } else {
                        ForEach(Array(nodes.enumerated()), id: \.element.nodeId) { index, node in
                            macHostBlock(node: node, allHostsCount: nodes.count, isFirst: index == 0)
                        }
                    }
                }
                .padding(.top, 4)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(MacScrollViewProbe { sv in
                    if drag.scrollView !== sv {
                        drag.scrollView = sv
                    }
                })
                .overlay(alignment: .topLeading) {
                    dragOverlay
                }
                .coordinateSpace(name: MacSidebarCoordSpace.content)
                .onPreferenceChange(SidebarFrameMapKey.self) { nextFrames in
                    drag.frames = nextFrames
                }
            }
            .scrollIndicators(.automatic)
            .onHover { inside in
                if !inside { hoverState.clear() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                hoverState.clear()
                drag.cancelDrag()
            }
            .onAppear {
                wireDragController()
            }

            if let (upgNodeId, upgMsg) = activeSidebarUpgradeStatus {
                let upgNodeName = store.nodes.first(where: { $0.nodeId == upgNodeId })?.displayName ?? upgNodeId
                let stillBusy = store.nodes.first(where: { $0.nodeId == upgNodeId }).map { store.isNodeUpgrading($0) } ?? false
                Rectangle().fill(NyaTheme.hairline).frame(height: 1)
                HStack(spacing: 6) {
                    if stillBusy {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: upgMsg.hasPrefix("Failed") ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(upgMsg.hasPrefix("Failed") ? Color.red : Color.green)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(upgNodeName)
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                        Text(upgMsg)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 4)
                    if !stillBusy {
                        Button {
                            store.clearNodeUpgradeMessage(upgNodeId)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }

            if !store.relayURL.isEmpty, !store.relayConnected {
                Rectangle().fill(NyaTheme.hairline).frame(height: 1)
                Button(action: onTriggerSettings) {
                    HStack(spacing: 6) {
                        Circle().fill(Color.orange).frame(width: 6, height: 6)
                        Text(store.relayError == nil ? "Reconnecting…" : "Relay offline")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help(store.relayError ?? "Click to check Relay settings")
            }
        }
    }

    private func wireDragController() {
        drag.configure(
            slotResolver: { item in
                resolveGeometrySlots(for: item)
            },
            onCommit: { item, finalIndex in
                withAnimation(.snappy(duration: 0.2)) {
                    switch item {
                    case .host(let nodeId):
                        store.reorderHostNode(nodeId, toFinalIndex: finalIndex)
                    case .hostEntry(let nodeId, let entryId):
                        store.reorderHostEntry(nodeId: nodeId, entryId: entryId, toFinalIndex: finalIndex)
                    case .directoryWindow(let nodeId, let dirPath, let windowId):
                        store.reorderWindowInDirectory(
                            nodeId: nodeId,
                            directoryPath: dirPath,
                            windowId: windowId,
                            toFinalIndex: finalIndex
                        )
                    }
                }
            }
        )
    }

    private func resolveGeometrySlots(for item: SidebarDragItem) -> [SidebarGeometrySlot] {
        switch item {
        case .host:
            return store.orderedHostNodes().compactMap { node in
                guard let rect = drag.frames["block:host:\(node.nodeId)"] else { return nil }
                return SidebarGeometrySlot(id: node.nodeId, minY: Double(rect.minY), maxY: Double(rect.maxY))
            }

        case .hostEntry(let nodeId, _):
            guard let node = store.nodes.first(where: { $0.nodeId == nodeId }) else { return [] }
            let entries = store.sidebarDirectoryEntries(for: node)
            return entries.compactMap { entry in
                guard let rect = drag.frames["block:entry:\(entry.id)"] else { return nil }
                return SidebarGeometrySlot(id: entry.id, minY: Double(rect.minY), maxY: Double(rect.maxY))
            }

        case .directoryWindow(let nodeId, let dirPath, _):
            guard let node = store.nodes.first(where: { $0.nodeId == nodeId }) else { return [] }
            let entries = store.sidebarDirectoryEntries(for: node)
            guard let groupWins: [CoreWindowInfo] = entries.compactMap({ entry in
                if case .directoryGroup(_, let path, _, let wins) = entry, path == dirPath {
                    return wins
                }
                return nil
            }).first else {
                return []
            }
            return groupWins.compactMap { win in
                guard let rect = drag.frames["row:win:\(nodeId):\(win.windowId)"] else { return nil }
                return SidebarGeometrySlot(id: win.windowId, minY: Double(rect.minY), maxY: Double(rect.maxY))
            }
        }
    }

    @ViewBuilder
    private func macHostBlock(node: CoreNodeInfo, allHostsCount: Int, isFirst: Bool) -> some View {
        let wins = store.orderedWindows(for: node)
        let expanded = store.isExpanded(node.nodeId)
        let dimmed = drag.isSourceDimmed(hostNodeId: node.nodeId)

        VStack(alignment: .leading, spacing: 1) {
            MacMachineRowView(
                node: node,
                isExpanded: expanded,
                rolledUpAgent: expanded ? nil : highestPriorityDotColor(in: wins),
                isOutdated: store.isNodeOutdated(node),
                isUpgrading: store.isNodeUpgrading(node),
                tooltip: machineTooltip(node),
                hoverState: hoverState,
                isDraggingAny: drag.isDragging,
                onToggleExpand: {
                    guard !drag.consumeTapSuppression() else { return }
                    withAnimation(.snappy(duration: 0.16)) {
                        store.toggleExpanded(node.nodeId)
                    }
                },
                onNewWindow: { onCreateWindow(node.nodeId, nil) },
                onShowFiles: {
                    if let first = wins.first {
                        onSelectWindow(WindowSelection(nodeId: node.nodeId, windowId: first.windowId))
                        store.filesShown = true
                    } else {
                        store.fileJump = FileJumpRequest(nodeId: node.nodeId, path: "~")
                    }
                },
                onReload: { store.reloadNode(node.nodeId) },
                onEditLabels: { onEditLabels(.node(node)) },
                onUpgradePull: { force in
                    Task { await store.upgradeRemoteNodePull(node.nodeId, force: force) }
                },
                onUpgradePush: { force in
                    Task { await store.upgradeRemoteNodePush(node.nodeId, force: force) }
                },
                onUpgradePushFile: { onPickAndPushBinary(node.nodeId) },
                onCancelUpgrade: {
                    Task { await store.cancelRemoteNodeUpgrade(node.nodeId) }
                }
            )
            .trackSidebarFrame("header:host:\(node.nodeId)")
            .modifier(MacLongPressDragModifier(
                enabled: allHostsCount >= 2,
                drag: drag,
                hoverState: hoverState,
                item: .host(nodeId: node.nodeId),
                previewTitle: node.displayName,
                previewIcon: "desktopcomputer",
                previewBadge: wins.isEmpty ? nil : "\(wins.count)"
            ))

            if expanded {
                if wins.isEmpty && node.connected {
                    Button {
                        onCreateWindow(node.nodeId, nil)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "plus")
                                .font(.system(size: 10, weight: .medium))
                            Text("New Window")
                                .font(.callout)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.leading, 26)
                        .padding(.trailing, 14)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                } else {
                    let entries = store.sidebarDirectoryEntries(for: node, filteredWindows: wins)
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(entries) { entry in
                            macEntryBlock(
                                node: node,
                                entry: entry,
                                siblingEntryCount: entries.count
                            )
                        }
                    }
                    .trackSidebarFrame("scope:host:\(node.nodeId)")
                }
            }
        }
        .padding(.top, isFirst ? 0 : 6)
        .opacity(dimmed ? 0.35 : 1.0)
        .trackSidebarFrame("block:host:\(node.nodeId)")
    }

    @ViewBuilder
    private func macEntryBlock(
        node: CoreNodeInfo,
        entry: SidebarDirectoryEntry,
        siblingEntryCount: Int
    ) -> some View {
        let dimmed = drag.isSourceDimmed(hostEntryId: entry.id, nodeId: node.nodeId)
        let canDragEntry = node.connected && siblingEntryCount >= 2

        VStack(alignment: .leading, spacing: 1) {
            switch entry {
            case .single(let win):
                macWindowRow(node: node, win: win, groupedUnderDirectory: false)
                    .trackSidebarFrame("header:entry:\(entry.id)")
                    .modifier(MacLongPressDragModifier(
                        enabled: canDragEntry,
                        drag: drag,
                        hoverState: hoverState,
                        item: .hostEntry(nodeId: node.nodeId, entryId: entry.id),
                        previewTitle: directoryDisplayName(for: win),
                        previewIcon: "terminal",
                        previewBadge: sidebarBranch(for: win)
                    ))

            case .directoryGroup(let groupId, let dirPath, let displayName, let groupWins):
                let dirExpanded = store.isDirectoryExpanded(groupId)
                MacDirectoryGroupRowView(
                    groupId: groupId,
                    displayName: displayName,
                    path: dirPath,
                    count: groupWins.count,
                    isExpanded: dirExpanded,
                    connected: node.connected,
                    rolledUpDot: dirExpanded ? nil : highestPriorityDotColor(in: groupWins),
                    hoverState: hoverState,
                    isDraggingAny: drag.isDragging,
                    onToggleExpand: {
                        guard !drag.consumeTapSuppression() else { return }
                        withAnimation(.snappy(duration: 0.16)) {
                            store.toggleDirectoryExpanded(groupId)
                        }
                    },
                    onNewWindowInDir: { onCreateWindow(node.nodeId, dirPath) },
                    onShowFilesInDir: { onOpenDirectoryInFiles(node.nodeId, dirPath) }
                )
                .trackSidebarFrame("header:entry:\(entry.id)")
                .modifier(MacLongPressDragModifier(
                    enabled: canDragEntry,
                    drag: drag,
                    hoverState: hoverState,
                    item: .hostEntry(nodeId: node.nodeId, entryId: entry.id),
                    previewTitle: displayName,
                    previewIcon: "folder.fill",
                    previewBadge: "\(groupWins.count)"
                ))

                if dirExpanded {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(groupWins, id: \.windowId) { win in
                            let childDimmed = drag.isSourceDimmed(
                                directoryWindowId: win.windowId,
                                nodeId: node.nodeId,
                                directoryPath: dirPath
                            )
                            let lines = sidebarWindowLines(for: win, groupedUnderDirectory: true)
                            let previewLabel = lines.titleLine ?? lines.branchLine ?? lines.directoryLine ?? displayTitle(for: win)

                            macWindowRow(node: node, win: win, groupedUnderDirectory: true)
                                .opacity(childDimmed ? 0.35 : 1.0)
                                .trackSidebarFrame("row:win:\(node.nodeId):\(win.windowId)")
                                .modifier(MacLongPressDragModifier(
                                    enabled: node.connected && groupWins.count >= 2,
                                    drag: drag,
                                    hoverState: hoverState,
                                    item: .directoryWindow(
                                        nodeId: node.nodeId,
                                        directoryPath: dirPath,
                                        windowId: win.windowId
                                    ),
                                    previewTitle: previewLabel,
                                    previewIcon: "terminal",
                                    previewBadge: nil
                                ))
                        }
                    }
                    .trackSidebarFrame("scope:dir:\(groupId)")
                }
            }
        }
        .opacity(dimmed ? 0.35 : 1.0)
        .trackSidebarFrame("block:entry:\(entry.id)")
    }

    @ViewBuilder
    private func macWindowRow(
        node: CoreNodeInfo,
        win: CoreWindowInfo,
        groupedUnderDirectory: Bool
    ) -> some View {
        let sel = WindowSelection(nodeId: node.nodeId, windowId: win.windowId)
        MacWindowRowView(
            node: node,
            win: win,
            lines: sidebarWindowLines(for: win, groupedUnderDirectory: groupedUnderDirectory),
            isSelected: store.selection == sel,
            groupedUnderDirectory: groupedUnderDirectory,
            tooltip: windowTooltip(win),
            hoverState: hoverState,
            isDraggingAny: drag.isDragging,
            onSelect: {
                guard !drag.consumeTapSuppression() else { return }
                onSelectWindow(sel)
            },
            onRename: { onEditLabels(.window(win)) },
            onTogglePin: {
                store.toggleWindowPinned(nodeId: node.nodeId, windowId: win.windowId)
            },
            onShowFiles: {
                onSelectWindow(sel)
                store.filesShown = true
            },
            onNewWindowInDir: {
                onCreateWindow(node.nodeId, normalizedDirectoryKey(for: win))
            },
            onClose: {
                onCloseWindow(sel)
            }
        )
    }

    @ViewBuilder
    private var dragOverlay: some View {
        if drag.isDragging {
            ZStack(alignment: .topLeading) {
                // 1. Subtle rounded scope border showing the exact allowed drop container
                if let rect = drag.scopeHighlightRect, rect.width > 0, rect.height > 0 {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.32), lineWidth: 1)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.accentColor.opacity(0.035))
                        )
                        .frame(width: max(rect.width - 12, 0), height: rect.height + 4)
                        .offset(x: 6, y: rect.minY - 2)
                }

                // 2. Crisp accent insertion line at the exact drop slot inside the allowed scope
                if let target = drag.target, !target.isNoOp {
                    HStack(spacing: 0) {
                        Circle()
                            .strokeBorder(Color.accentColor, lineWidth: 1.75)
                            .background(Circle().fill(NyaTheme.terminalBackground))
                            .frame(width: 7, height: 7)
                        Rectangle()
                            .fill(Color.accentColor)
                            .frame(height: 2)
                    }
                    .padding(.leading, drag.indicatorLeadingInset)
                    .padding(.trailing, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .offset(y: CGFloat(target.indicatorY) - 3.5)
                }

                // 3. Floating lifted preview pill tracking pointer Y
                HStack(spacing: 6) {
                    Image(systemName: drag.previewIcon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(drag.previewTitle)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let badge = drag.previewBadge, !badge.isEmpty {
                        Spacer(minLength: 4)
                        Text(badge)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(.regularMaterial)
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.accentColor.opacity(0.45), lineWidth: 1)
                        )
                        .shadow(color: Color.black.opacity(0.24), radius: 8, y: 4)
                )
                .padding(.horizontal, 10)
                .offset(y: drag.clampedPreviewY - 15)
            }
            .allowsHitTesting(false)
            .animation(.easeOut(duration: 0.08), value: drag.target?.insertBefore)
        }
    }

    private var activeSidebarUpgradeStatus: (String, String)? {
        for node in store.orderedHostNodes() {
            if let msg = store.nodeUpgradeMessages[node.nodeId], !msg.isEmpty {
                return (node.nodeId, msg)
            }
        }
        return nil
    }

    private func highestPriorityDotColor(in wins: [CoreWindowInfo]) -> Color? {
        guard let st = highestPriorityDotState(in: wins) else { return nil }
        return sidebarDotColor(for: st)
    }
}

private struct MacLongPressDragModifier: ViewModifier {
    let enabled: Bool
    let drag: MacSidebarDragController
    let hoverState: SidebarHoverState
    let item: SidebarDragItem
    let previewTitle: String
    let previewIcon: String
    let previewBadge: String?

    @GestureState private var gestureAlive: Bool = false

    func body(content: Content) -> some View {
        if enabled {
            content
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.25, maximumDistance: 8)
                        .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named(MacSidebarCoordSpace.content)))
                        .updating($gestureAlive) { _, state, _ in
                            state = true
                        }
                        .onChanged { value in
                            switch value {
                            case .first(true):
                                break
                            case .second(true, let dragValue):
                                guard !drag.gestureCancelled else { return }
                                if !drag.isDragging {
                                    hoverState.clear()
                                    drag.beginDrag(
                                        item: item,
                                        title: previewTitle,
                                        icon: previewIcon,
                                        badge: previewBadge,
                                        initialPointerY: dragValue?.location.y
                                    )
                                }
                                if let dragValue {
                                    drag.updateDrag(pointerY: dragValue.location.y)
                                }
                            default:
                                break
                            }
                        }
                        .onEnded { value in
                            if case .second(true, _) = value {
                                drag.commitDrag()
                            } else if drag.isDragging {
                                drag.cancelDrag()
                            }
                            drag.resetGestureCancellation()
                        }
                )
                .onChange(of: gestureAlive) { wasAlive, nowAlive in
                    if wasAlive && !nowAlive {
                        // Safety net: if SwiftUI cancels the gesture mid-drag (without firing onEnded),
                        // clean up drag state & cursor on the next main-queue tick.
                        DispatchQueue.main.async {
                            if drag.activeItem == item {
                                drag.cancelDrag()
                                drag.resetGestureCancellation()
                            }
                        }
                    }
                }
        } else {
            content
        }
    }
}

// MARK: - Isolated Sidebar Row Subviews

private struct MacMachineRowView: View {
    let node: CoreNodeInfo
    let isExpanded: Bool
    let rolledUpAgent: Color?
    let isOutdated: Bool
    let isUpgrading: Bool
    let tooltip: String
    let hoverState: SidebarHoverState
    let isDraggingAny: Bool
    let onToggleExpand: () -> Void
    let onNewWindow: () -> Void
    let onShowFiles: () -> Void
    let onReload: () -> Void
    let onEditLabels: () -> Void
    let onUpgradePull: (Bool) -> Void
    let onUpgradePush: (Bool) -> Void
    let onUpgradePushFile: () -> Void
    let onCancelUpgrade: () -> Void

    private var rowKey: String { "node:\(node.nodeId)" }

    var body: some View {
        let isHovered = !isDraggingAny && hoverState.hoveredId == rowKey

        HStack(spacing: 4) {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 12, height: 14)

            Text(node.displayName)
                .font(.body.weight(.semibold))
                .foregroundStyle(node.online ? Color.primary : Color.secondary)
                .lineLimit(1)

            Spacer(minLength: 4)

            if isUpgrading {
                ProgressView()
                    .controlSize(.mini)
            } else if isOutdated {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
            } else if let agentColor = rolledUpAgent {
                Circle()
                    .fill(agentColor)
                    .frame(width: 6, height: 6)
            }

            if node.connected {
                Button(action: onNewWindow) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .opacity(isHovered ? 1 : 0)
                .allowsHitTesting(isHovered)
                .animation(.easeOut(duration: 0.12), value: isHovered)
                .help("New Window on \(node.displayName)")
            }

            machineStatusDot
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.06) : Color.clear)
                .animation(.easeOut(duration: 0.12), value: isHovered)
        )
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggleExpand)
        .onHover { hoverState.setHovered(rowKey, inside: $0) }
        .help(tooltip)
        .contextMenu {
            if node.connected {
                Button("New Window", action: onNewWindow)
                Button("Show Files", action: onShowFiles)
            }
            Button("Reload", action: onReload)
            if node.isHost && node.connected {
                Divider()
                if isUpgrading {
                    Button("Cancel Daemon Upgrade", role: .destructive, action: onCancelUpgrade)
                } else {
                    Menu("Upgrade Daemon") {
                        Button("Pull from GitHub Releases") { onUpgradePull(false) }
                        Button("Push from This Mac (E2EE)") { onUpgradePush(false) }
                        Button("Push Local Binary / Archive…", action: onUpgradePushFile)
                        Divider()
                        Button("Force Reinstall (Pull)") { onUpgradePull(true) }
                        Button("Force Push Release (E2EE)") { onUpgradePush(true) }
                    }
                }
            }
            Divider()
            Button("Edit Labels…", action: onEditLabels)
        }
    }

    @ViewBuilder
    private var machineStatusDot: some View {
        if node.connected {
            Circle()
                .fill(Color.green.opacity(0.9))
                .frame(width: 6.5, height: 6.5)
        } else if node.online {
            Circle()
                .fill(Color.orange)
                .frame(width: 6.5, height: 6.5)
        } else {
            Image(systemName: "minus.circle")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
    }
}

private struct MacDirectoryGroupRowView: View {
    let groupId: String
    let displayName: String
    let path: String
    let count: Int
    let isExpanded: Bool
    let connected: Bool
    let rolledUpDot: Color?
    let hoverState: SidebarHoverState
    let isDraggingAny: Bool
    let onToggleExpand: () -> Void
    let onNewWindowInDir: () -> Void
    let onShowFilesInDir: () -> Void

    var body: some View {
        let isHovered = !isDraggingAny && hoverState.hoveredId == groupId

        HStack(spacing: 4) {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 11, height: 14)

            Image(systemName: "folder")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)

            Text(displayName)
                .font(.body.weight(.medium))
                .foregroundStyle(Color.primary.opacity(0.88))
                .lineLimit(1)

            Spacer(minLength: 4)

            if let rolledUpDot {
                Circle()
                    .fill(rolledUpDot)
                    .frame(width: 6.5, height: 6.5)
            }

            if connected {
                Button(action: onNewWindowInDir) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .opacity(isHovered ? 1 : 0)
                .allowsHitTesting(isHovered)
                .animation(.easeOut(duration: 0.12), value: isHovered)
                .help("New Window in \(displayName)")
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, 8)
        .padding(.vertical, 3.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.06) : Color.clear)
                .animation(.easeOut(duration: 0.12), value: isHovered)
        )
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggleExpand)
        .onHover { hoverState.setHovered(groupId, inside: $0) }
        .help("\(compactDisplayPath(path) ?? path) (\(count))")
        .contextMenu {
            if connected {
                Button("New Window in \(displayName)", action: onNewWindowInDir)
                Button("Show Files", action: onShowFilesInDir)
            }
        }
    }
}

private struct MacWindowRowView: View {
    let node: CoreNodeInfo
    let win: CoreWindowInfo
    let lines: SidebarWindowLines
    let isSelected: Bool
    let groupedUnderDirectory: Bool
    let tooltip: String
    let hoverState: SidebarHoverState
    let isDraggingAny: Bool
    let onSelect: () -> Void
    let onRename: () -> Void
    let onTogglePin: () -> Void
    let onShowFiles: () -> Void
    let onNewWindowInDir: () -> Void
    let onClose: () -> Void

    private var rowKey: String { "win:\(node.nodeId):\(win.windowId)" }

    var body: some View {
        let isHovered = !isDraggingAny && hoverState.hoveredId == rowKey
        let isPinned = win.labels[LabelKey.pinned] == "true"
        let rowOpacity: Double = win.exited ? 0.50 : (node.connected ? 1.0 : 0.55)

        VStack(alignment: .leading, spacing: 1.5) {
            if let dirLine = lines.directoryLine {
                HStack(spacing: 0) {
                    stateLeadingDot(lines.dotState)
                        .frame(width: 15, alignment: .leading)

                    Text(dirLine)
                        .font(.body.weight(.medium))
                        .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.84))
                        .lineLimit(1)

                    if isPinned {
                        Spacer(minLength: 4)
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(.tertiary)
                    }
                }

                if let branch = lines.branchLine {
                    branchLabel(branch)
                        .padding(.leading, 15)
                }

                if let title = lines.titleLine {
                    Text(title)
                        .font(.subheadline)
                        .foregroundStyle(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.leading, 15)
                }
            } else if let branch = lines.branchLine {
                HStack(spacing: 0) {
                    stateLeadingDot(lines.dotState)
                        .frame(width: 15, alignment: .leading)

                    branchLabel(branch)

                    if isPinned {
                        Spacer(minLength: 4)
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(.tertiary)
                    }
                }

                if let title = lines.titleLine {
                    Text(title)
                        .font(.subheadline)
                        .foregroundStyle(isSelected ? AnyShapeStyle(Color.primary) : AnyShapeStyle(Color.primary.opacity(0.78)))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.leading, 15)
                }
            } else if let title = lines.titleLine {
                HStack(spacing: 0) {
                    stateLeadingDot(lines.dotState)
                        .frame(width: 15, alignment: .leading)

                    Text(title)
                        .font(.subheadline)
                        .foregroundStyle(isSelected ? AnyShapeStyle(Color.primary) : AnyShapeStyle(Color.primary.opacity(0.78)))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if isPinned {
                        Spacer(minLength: 4)
                        Image(systemName: "pin.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            if let bar = sidebarProgressSpec(for: win) {
                SidebarMicroProgressBar(spec: bar)
                    .padding(.leading, 15)
                    .padding(.top, 2)
            }
        }
        .padding(.leading, groupedUnderDirectory ? 32 : 20)
        .padding(.trailing, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(rowOpacity)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(isSelected ? 0.11 : (isHovered ? 0.06 : 0)))
                .animation(.easeOut(duration: 0.12), value: isHovered)
        )
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .onHover { hoverState.setHovered(rowKey, inside: $0) }
        .help(tooltip)
        .contextMenu {
            Button("Rename…", action: onRename)
            Button(isPinned ? "Unpin" : "Pin", action: onTogglePin)
            Button("Show Files", action: onShowFiles)
            if node.connected {
                Button("New Window in Directory", action: onNewWindowInDir)
            }
            Divider()
            Button("Close Window", role: .destructive, action: onClose)
        }
    }

    @ViewBuilder
    private func stateLeadingDot(_ state: SidebarAgentDotState) -> some View {
        Circle()
            .fill(sidebarDotColor(for: state))
            .frame(width: 7, height: 7)
    }

    @ViewBuilder
    private func branchLabel(_ branch: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 9, weight: .medium))
            Text(branch)
                .font(.caption.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .foregroundStyle(.secondary.opacity(0.85))
    }
}
#endif

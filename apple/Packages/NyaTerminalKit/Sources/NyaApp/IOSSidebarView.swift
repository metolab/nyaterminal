#if !os(macOS)
import NyaCore
import SwiftUI
import UIKit

/// Native UIKit `UITableView` sidebar backed by `UIHostingConfiguration` for dense SwiftUI rows,
/// providing authentic iOS long-press drag-to-reorder on BOTH iPhone and iPad alongside native
/// context menus, swipe actions, and pull-to-refresh.
///
/// Strict scope rules enforced by `SidebarFlatLayout`:
/// - Hosts reorder freely among hosts.
/// - Folders & standalone sessions reorder strictly within their parent host.
/// - Sessions inside a folder reorder strictly within that exact folder.
struct IOSSidebarView: View {
    @Bindable var store: FleetStore
    let onTriggerSettings: () -> Void
    let onSelectWindow: (WindowSelection) -> Void
    let onCloseWindow: (WindowSelection) -> Void
    let onCreateWindow: (String, String?) -> Void
    let onOpenDirectoryInFiles: (String, String) -> Void
    let onEditLabels: (LabelEditTarget) -> Void
    let onSelectAgentSession: (AgentSessionSelection) -> Void
    let onCloseAgentSession: (AgentSessionSelection) -> Void
    let onCreateAgentSession: (String, String?) -> Void

    init(
        store: FleetStore,
        onTriggerSettings: @escaping () -> Void,
        onSelectWindow: @escaping (WindowSelection) -> Void,
        onCloseWindow: @escaping (WindowSelection) -> Void,
        onCreateWindow: @escaping (String, String?) -> Void,
        onOpenDirectoryInFiles: @escaping (String, String) -> Void,
        onEditLabels: @escaping (LabelEditTarget) -> Void,
        onSelectAgentSession: @escaping (AgentSessionSelection) -> Void = { _ in },
        onCloseAgentSession: @escaping (AgentSessionSelection) -> Void = { _ in },
        onCreateAgentSession: @escaping (String, String?) -> Void = { _, _ in }
    ) {
        self.store = store
        self.onTriggerSettings = onTriggerSettings
        self.onSelectWindow = onSelectWindow
        self.onCloseWindow = onCloseWindow
        self.onCreateWindow = onCreateWindow
        self.onOpenDirectoryInFiles = onOpenDirectoryInFiles
        self.onEditLabels = onEditLabels
        self.onSelectAgentSession = onSelectAgentSession
        self.onCloseAgentSession = onCloseAgentSession
        self.onCreateAgentSession = onCreateAgentSession
    }

    var body: some View {
        let nodes = store.orderedHostNodes()
        let showRelayBanner = !store.relayURL.isEmpty && !store.relayConnected

        if nodes.isEmpty && !showRelayBanner {
            ContentUnavailableView {
                Label("No Machines", systemImage: "network")
            } description: {
                Text("Configure your self-hosted Relay server in Settings to connect.")
            } actions: {
                Button("Open Settings", action: onTriggerSettings)
                    .buttonStyle(.borderedProminent)
            }
        } else {
            IOSSidebarTableRepresentable(
                store: store,
                nodes: nodes,
                showRelayBanner: showRelayBanner,
                relayError: store.relayError,
                selection: store.selection,
                agentSelection: store.agentSelection,
                latestHostVersion: store.latestHostVersion,
                upgradeBusy: store.nodeUpgradeBusy,
                onTriggerSettings: onTriggerSettings,
                onSelectWindow: onSelectWindow,
                onCloseWindow: onCloseWindow,
                onCreateWindow: onCreateWindow,
                onOpenDirectoryInFiles: onOpenDirectoryInFiles,
                onEditLabels: onEditLabels,
                onSelectAgentSession: onSelectAgentSession,
                onCloseAgentSession: onCloseAgentSession,
                onCreateAgentSession: onCreateAgentSession
            )
            .ignoresSafeArea(.container, edges: .bottom)
        }
    }
}

private final class IOSDragItemBox: NSObject {
    let item: SidebarDragItem
    init(_ item: SidebarDragItem) {
        self.item = item
    }
}

private final class IOSSidebarTableView: UITableView {
    var onDidMoveToWindow: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            onDidMoveToWindow?()
        }
    }
}

private struct IOSSidebarTableRepresentable: UIViewRepresentable {
    let store: FleetStore
    let nodes: [CoreNodeInfo]
    let showRelayBanner: Bool
    let relayError: String?
    let selection: WindowSelection?
    let agentSelection: AgentSessionSelection?
    let latestHostVersion: String?
    let upgradeBusy: Set<String>
    let onTriggerSettings: () -> Void
    let onSelectWindow: (WindowSelection) -> Void
    let onCloseWindow: (WindowSelection) -> Void
    let onCreateWindow: (String, String?) -> Void
    let onOpenDirectoryInFiles: (String, String) -> Void
    let onEditLabels: (LabelEditTarget) -> Void
    let onSelectAgentSession: (AgentSessionSelection) -> Void
    let onCloseAgentSession: (AgentSessionSelection) -> Void
    let onCreateAgentSession: (String, String?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITableView {
        let tableView = IOSSidebarTableView(frame: .zero, style: .plain)
        tableView.backgroundColor = .clear
        tableView.separatorStyle = .none
        tableView.sectionHeaderTopPadding = 0
        tableView.sectionHeaderHeight = 0
        tableView.estimatedSectionHeaderHeight = 0
        tableView.sectionFooterHeight = 0
        tableView.estimatedSectionFooterHeight = 0
        tableView.estimatedRowHeight = 36
        tableView.rowHeight = UITableView.automaticDimension
        tableView.contentInset = UIEdgeInsets(top: 2, left: 0, bottom: 20, right: 0)
        // Explicitly enable drag-and-drop on BOTH iPhone and iPad (defaults to false on iPhone).
        tableView.dragInteractionEnabled = true
        tableView.delegate = context.coordinator
        tableView.dragDelegate = context.coordinator
        tableView.dropDelegate = context.coordinator

        let refreshControl = UIRefreshControl()
        refreshControl.addTarget(
            context.coordinator,
            action: #selector(Coordinator.handleRefresh(_:)),
            for: .valueChanged
        )
        tableView.refreshControl = refreshControl

        context.coordinator.attach(tableView: tableView)
        tableView.onDidMoveToWindow = { [weak coordinator = context.coordinator] in
            coordinator?.flushPendingInitialSyncIfNeeded()
        }
        context.coordinator.syncFromParent(self, animated: false)
        return tableView
    }

    func updateUIView(_ uiView: UITableView, context: Context) {
        context.coordinator.syncFromParent(self, animated: true)
    }

    @MainActor
    final class Coordinator: NSObject, UITableViewDelegate, UITableViewDragDelegate, UITableViewDropDelegate {
        private enum SectionID: Hashable {
            case relayBanner
            case host(String)
        }

        private enum TableRow: Hashable {
            case layout(SidebarFlatLayout.Row)
            case agentSession(nodeId: String, sessionId: String)
        }

        private var parent: IOSSidebarTableRepresentable
        private weak var tableView: UITableView?
        private var dataSource: UITableViewDiffableDataSource<SectionID, TableRow>?

        private var layout: SidebarFlatLayout
        private var nodeById: [String: CoreNodeInfo] = [:]
        private var orderedWindowsByNode: [String: [CoreWindowInfo]] = [:]
        private var orderedAgentSessionsByNode: [String: [CoreAgentSessionInfo]] = [:]
        private var windowBySel: [WindowSelection: CoreWindowInfo] = [:]
        private var agentSessionBySel: [AgentSessionSelection: CoreAgentSessionInfo] = [:]
        private var folderInfoByKey: [String: (displayName: String, windows: [CoreWindowInfo])] = [:]
        private var tableRowCountBySection: [Int: Int] = [:]
        private var rowFingerprints: [TableRow: Int] = [:]

        private var isDragActive: Bool = false
        private var isDropActive: Bool = false
        private var isDraggingOrDropping: Bool { isDragActive || isDropActive }
        private var deferredParentSync: IOSSidebarTableRepresentable?
        private var hasAppliedInitialSnapshot: Bool = false

        init(parent: IOSSidebarTableRepresentable) {
            self.parent = parent
            self.layout = SidebarFlatLayout(
                showRelayBanner: false,
                nodes: [],
                isHostExpanded: { _ in true },
                isDirectoryExpanded: { _ in true },
                hasUpgradeMessage: { _ in false }
            )
            super.init()
        }

        func attach(tableView: UITableView) {
            self.tableView = tableView
            tableView.register(UITableViewCell.self, forCellReuseIdentifier: "SidebarCell")

            let ds = UITableViewDiffableDataSource<SectionID, TableRow>(
                tableView: tableView
            ) { [weak self] tableView, indexPath, row in
                let cell = tableView.dequeueReusableCell(withIdentifier: "SidebarCell", for: indexPath)
                self?.configure(cell: cell, for: row, indexPath: indexPath)
                return cell
            }
            ds.defaultRowAnimation = .fade
            self.dataSource = ds
        }

        func syncFromParent(_ nextParent: IOSSidebarTableRepresentable, animated: Bool) {
            self.parent = nextParent
            if isDraggingOrDropping {
                deferredParentSync = nextParent
                return
            }
            // Avoid calling `dataSource.apply` before the table view is in a window (width 0),
            // which triggers UIKit's out-of-hierarchy layout warning and stale initial cell heights.
            if tableView?.window == nil, !hasAppliedInitialSnapshot {
                return
            }
            let shouldAnimate = animated && hasAppliedInitialSnapshot
            hasAppliedInitialSnapshot = true
            rebuildAndApply(animated: shouldAnimate)
        }

        func flushPendingInitialSyncIfNeeded() {
            guard !hasAppliedInitialSnapshot, tableView?.window != nil else { return }
            hasAppliedInitialSnapshot = true
            rebuildAndApply(animated: false)
        }

        private func rebuildAndApply(animated: Bool) {
            let store = parent.store
            let nodes = parent.nodes

            var nextNodeById: [String: CoreNodeInfo] = [:]
            var nextOrderedWindowsByNode: [String: [CoreWindowInfo]] = [:]
            var nextOrderedAgentSessionsByNode: [String: [CoreAgentSessionInfo]] = [:]
            var nextEntriesByNode: [String: [SidebarDirectoryEntry]] = [:]
            var nextWindowBySel: [WindowSelection: CoreWindowInfo] = [:]
            var nextAgentSessionBySel: [AgentSessionSelection: CoreAgentSessionInfo] = [:]
            var nextFolderInfo: [String: (String, [CoreWindowInfo])] = [:]

            for node in nodes {
                nextNodeById[node.nodeId] = node
                let wins = store.orderedWindows(for: node)
                nextOrderedWindowsByNode[node.nodeId] = wins
                for w in wins {
                    nextWindowBySel[WindowSelection(nodeId: node.nodeId, windowId: w.windowId)] = w
                }
                let agentSessions = store.orderedAgentSessions(for: node)
                nextOrderedAgentSessionsByNode[node.nodeId] = agentSessions
                for s in agentSessions {
                    nextAgentSessionBySel[AgentSessionSelection(nodeId: node.nodeId, sessionId: s.sessionId)] = s
                }
                let entries = store.sidebarDirectoryEntries(for: node, filteredWindows: wins)
                nextEntriesByNode[node.nodeId] = entries
                for entry in entries {
                    if case .directoryGroup(let gid, _, let displayName, let groupWins) = entry {
                        nextFolderInfo[gid] = (displayName, groupWins)
                    }
                }
            }

            let nextLayout = SidebarFlatLayout(
                showRelayBanner: parent.showRelayBanner,
                orderedHosts: nodes,
                entriesByNodeId: nextEntriesByNode,
                isHostExpanded: { store.isExpanded($0) },
                isDirectoryExpanded: { store.isDirectoryExpanded($0) },
                hasUpgradeMessage: { _ in false }
            )

            self.nodeById = nextNodeById
            self.orderedWindowsByNode = nextOrderedWindowsByNode
            self.orderedAgentSessionsByNode = nextOrderedAgentSessionsByNode
            self.windowBySel = nextWindowBySel
            self.agentSessionBySel = nextAgentSessionBySel
            self.folderInfoByKey = nextFolderInfo
            self.layout = nextLayout

            var snapshot = NSDiffableDataSourceSnapshot<SectionID, TableRow>()
            var nextFingerprints: [TableRow: Int] = [:]
            var changedExistingRows: [TableRow] = []
            var nextRowCounts: [Int: Int] = [:]

            for (secIdx, sec) in nextLayout.sections.enumerated() {
                let secId: SectionID = sec.nodeId.map(SectionID.host) ?? .relayBanner
                snapshot.appendSections([secId])

                let tableRows: [TableRow]
                if let nid = sec.nodeId,
                   store.isExpanded(nid),
                   let agentSessions = nextOrderedAgentSessionsByNode[nid],
                   !agentSessions.isEmpty
                {
                    let baseRows: [TableRow] = sec.rows.compactMap { row in
                        if case .hostEmptyPlaceholder = row {
                            return nil
                        }
                        return .layout(row)
                    }
                    let agentRows = agentSessions.map {
                        TableRow.agentSession(nodeId: nid, sessionId: $0.sessionId)
                    }
                    tableRows = baseRows + agentRows
                } else {
                    tableRows = sec.rows.map(TableRow.layout)
                }

                snapshot.appendItems(tableRows, toSection: secId)
                nextRowCounts[secIdx] = tableRows.count

                let hostGapAbove = sec.nodeId != nil && (secIdx - nextLayout.hostSectionOffset) > 0
                for row in tableRows {
                    let fp = computeFingerprint(for: row, hostGapAbove: hostGapAbove)
                    nextFingerprints[row] = fp
                    if let prev = rowFingerprints[row], prev != fp {
                        changedExistingRows.append(row)
                    }
                }
            }

            if !changedExistingRows.isEmpty {
                snapshot.reconfigureItems(changedExistingRows)
            }
            tableRowCountBySection = nextRowCounts
            rowFingerprints = nextFingerprints

            dataSource?.apply(snapshot, animatingDifferences: animated)
        }

        private func computeFingerprint(for row: TableRow, hostGapAbove: Bool) -> Int {
            var h = Hasher()
            let store = parent.store
            switch row {
            case .layout(let layoutRow):
                switch layoutRow {
                case .relayBanner:
                    h.combine(parent.relayError)
                case .hostHeader(let nid):
                    h.combine(hostGapAbove)
                    h.combine(store.isExpanded(nid))
                    if let n = nodeById[nid] {
                        h.combine(n.displayName)
                        h.combine(n.online)
                        h.combine(n.connected)
                        h.combine(store.isNodeOutdated(n))
                        h.combine(store.isNodeUpgrading(n))
                        let wins = orderedWindowsByNode[nid] ?? []
                        let agents = orderedAgentSessionsByNode[nid] ?? []
                        h.combine(highestPriorityDotState(windows: wins, agentSessions: agents))
                    }
                case .hostUpgradeStatus:
                    break
                case .hostEmptyPlaceholder(let nid):
                    if let n = nodeById[nid] {
                        h.combine(n.online)
                        h.combine(n.connected)
                    }
                case .folderHeader(let nid, let gid, _):
                    h.combine(store.isDirectoryExpanded(gid))
                    h.combine(nodeById[nid]?.connected)
                    if let info = folderInfoByKey[gid] {
                        h.combine(info.displayName)
                        h.combine(info.windows.count)
                        h.combine(highestPriorityDotState(in: info.windows))
                    }
                case .singleWindow(let nid, _, let wid):
                    let sel = WindowSelection(nodeId: nid, windowId: wid)
                    h.combine(parent.selection == sel)
                    h.combine(nodeById[nid]?.connected)
                    if let w = windowBySel[sel] {
                        combineWindowHash(&h, win: w, grouped: false)
                    }
                case .folderWindow(let nid, _, let wid):
                    let sel = WindowSelection(nodeId: nid, windowId: wid)
                    h.combine(parent.selection == sel)
                    h.combine(nodeById[nid]?.connected)
                    if let w = windowBySel[sel] {
                        combineWindowHash(&h, win: w, grouped: true)
                    }
                }
            case .agentSession(let nid, let sid):
                let sel = AgentSessionSelection(nodeId: nid, sessionId: sid)
                h.combine(parent.agentSelection == sel)
                h.combine(nodeById[nid]?.connected)
                if let s = agentSessionBySel[sel] {
                    h.combine(s.provider)
                    h.combine(s.title)
                    h.combine(s.cwd)
                    h.combine(s.agent.status)
                    h.combine(s.agent.unread)
                    h.combine(s.agent.title)
                    h.combine(s.activeSubagents)
                    h.combine(s.pendingInteractions)
                    h.combine(s.labels[LabelKey.name])
                    h.combine(s.labels[LabelKey.pinned])
                }
            }
            return h.finalize()
        }

        private func combineWindowHash(_ h: inout Hasher, win: CoreWindowInfo, grouped: Bool) {
            let lines = sidebarWindowLines(for: win, groupedUnderDirectory: grouped)
            h.combine(lines.directoryLine)
            h.combine(lines.branchLine)
            h.combine(lines.titleLine)
            h.combine(lines.dotState)
            h.combine(win.exited)
            h.combine(win.labels[LabelKey.pinned])
            h.combine(win.progressState)
            h.combine(win.progressPercent)
            h.combine(win.agent.progress)
        }

        private func configure(cell: UITableViewCell, for row: TableRow, indexPath: IndexPath) {
            cell.backgroundColor = .clear
            cell.selectionStyle = .none
            var bg = UIBackgroundConfiguration.clear()
            bg.backgroundColor = .clear
            cell.backgroundConfiguration = bg

            let store = parent.store
            let hostGapAbove = indexPath.section > layout.hostSectionOffset

            switch row {
            case .agentSession(let nid, let sid):
                configureAgentSessionCell(cell, nodeId: nid, sessionId: sid)
                return
            case .layout(let layoutRow):
                configureLayoutCell(cell, for: layoutRow, store: store, hostGapAbove: hostGapAbove)
            }
        }

        private func configureLayoutCell(
            _ cell: UITableViewCell,
            for row: SidebarFlatLayout.Row,
            store: FleetStore,
            hostGapAbove: Bool
        ) {
            switch row {
            case .relayBanner:
                cell.contentConfiguration = UIHostingConfiguration {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 7, height: 7)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(parent.relayError == nil ? "Reconnecting to Relay…" : "Relay Offline")
                                .font(.footnote.weight(.medium))
                            if let err = parent.relayError, !err.isEmpty {
                                Text(err)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        Spacer(minLength: 4)
                        Button("Retry") {
                            store.pokeConnectivity()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 10)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .margins(.all, EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 16))
                .minSize(height: 0)

            case .hostHeader(let nid):
                guard let node = nodeById[nid] else { return }
                let wins = orderedWindowsByNode[nid] ?? []
                let agentSessions = orderedAgentSessionsByNode[nid] ?? []
                let expanded = store.isExpanded(nid)
                let upgrading = store.isNodeUpgrading(node)
                let outdated = store.isNodeOutdated(node)
                let onCreateWindow = parent.onCreateWindow

                cell.contentConfiguration = UIHostingConfiguration {
                    HStack(spacing: 4) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 18, height: 24)

                        HStack(alignment: .top, spacing: 2) {
                            Text(node.displayName)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(node.online ? Color.primary : Color.secondary)
                                .lineLimit(1)
                            if outdated && !upgrading {
                                Circle()
                                    .fill(Color.orange)
                                    .frame(width: 5.5, height: 5.5)
                                    .padding(.top, 2)
                            }
                        }

                        Spacer(minLength: 4)

                        if upgrading {
                            ProgressView()
                                .controlSize(.mini)
                        } else if !expanded, let rolledDot = highestPriorityDotState(windows: wins, agentSessions: agentSessions) {
                            Circle()
                                .fill(sidebarDotColor(for: rolledDot))
                                .frame(width: 6.5, height: 6.5)
                        }

                        if node.connected {
                            Button {
                                onCreateWindow(node.nodeId, nil)
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("New Window on \(node.displayName)")
                        }

                        SidebarMachineStatusDot(connected: node.connected, online: node.online)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .margins(.all, EdgeInsets(top: hostGapAbove ? 12 : 4, leading: 12, bottom: 3, trailing: 16))
                .minSize(height: 0)

            case .hostUpgradeStatus:
                break

            case .hostEmptyPlaceholder(let nid):
                guard let node = nodeById[nid] else { return }
                let onCreateWindow = parent.onCreateWindow
                let onCreateAgentSession = parent.onCreateAgentSession
                cell.contentConfiguration = UIHostingConfiguration {
                    if node.connected {
                        HStack(spacing: 14) {
                            Button {
                                onCreateWindow(node.nodeId, nil)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "plus")
                                        .font(.system(size: 11, weight: .medium))
                                    Text("New Window")
                                        .font(.callout)
                                }
                            }
                            .buttonStyle(.plain)

                            Button {
                                onCreateAgentSession(node.nodeId, nil)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "sparkles")
                                        .font(.system(size: 11, weight: .medium))
                                    Text("New Agent")
                                        .font(.callout)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.leading, 24)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        HStack(spacing: 8) {
                            Text(node.online ? "Connecting…" : "Offline")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Reload") {
                                store.reloadNode(node.nodeId)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        .padding(.leading, 24)
                    }
                }
                .margins(.all, EdgeInsets(top: 3, leading: 12, bottom: 3, trailing: 16))
                .minSize(height: 0)

            case .folderHeader(let nid, let gid, let dirPath):
                guard let node = nodeById[nid],
                      let info = folderInfoByKey[gid] else { return }
                let dirExpanded = store.isDirectoryExpanded(gid)
                let onCreateWindow = parent.onCreateWindow

                cell.contentConfiguration = UIHostingConfiguration {
                    HStack(spacing: 5) {
                        Image(systemName: dirExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .frame(width: 14, height: 20)
                        Image(systemName: "folder")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(info.displayName)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(Color.primary.opacity(0.88))
                            .lineLimit(1)
                        Text("\(info.windows.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                        Spacer(minLength: 4)
                        if !dirExpanded, let dot = highestPriorityDotState(in: info.windows) {
                            Circle()
                                .fill(sidebarDotColor(for: dot))
                                .frame(width: 6.5, height: 6.5)
                        }
                        if node.connected {
                            Button {
                                onCreateWindow(node.nodeId, dirPath)
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("New Window in \(info.displayName)")
                        }
                    }
                    .padding(.leading, 22)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .margins(.all, EdgeInsets(top: 3, leading: 12, bottom: 3, trailing: 16))
                .minSize(height: 0)

            case .singleWindow(let nid, _, let wid):
                configureWindowCell(cell, nodeId: nid, windowId: wid, groupedUnderDirectory: false)

            case .folderWindow(let nid, _, let wid):
                configureWindowCell(cell, nodeId: nid, windowId: wid, groupedUnderDirectory: true)
            }
        }

        private func configureWindowCell(
            _ cell: UITableViewCell,
            nodeId: String,
            windowId: String,
            groupedUnderDirectory: Bool
        ) {
            let sel = WindowSelection(nodeId: nodeId, windowId: windowId)
            guard let node = nodeById[nodeId], let win = windowBySel[sel] else { return }
            let lines = sidebarWindowLines(for: win, groupedUnderDirectory: groupedUnderDirectory)
            let isPinned = win.labels[LabelKey.pinned] == "true"
            let isSelected = parent.selection == sel

            cell.contentConfiguration = UIHostingConfiguration {
                SidebarWindowRowContent(
                    lines: lines,
                    isSelected: isSelected,
                    isPinned: isPinned,
                    progressSpec: sidebarProgressSpec(for: win),
                    style: .iOS
                )
                .padding(.leading, groupedUnderDirectory ? 38 : 22)
                .padding(.vertical, 4)
                .padding(.trailing, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isSelected ? Color.primary.opacity(0.09) : Color.clear)
                )
                .opacity(win.exited ? 0.55 : (node.connected ? 1.0 : 0.6))
            }
            .margins(.all, EdgeInsets(top: 1, leading: 12, bottom: 1, trailing: 16))
            .minSize(height: 0)
        }

        private func configureAgentSessionCell(
            _ cell: UITableViewCell,
            nodeId: String,
            sessionId: String
        ) {
            let sel = AgentSessionSelection(nodeId: nodeId, sessionId: sessionId)
            guard let node = nodeById[nodeId], let session = agentSessionBySel[sel] else { return }
            let isSelected = parent.agentSelection == sel

            cell.contentConfiguration = UIHostingConfiguration {
                SidebarAgentSessionRowContent(
                    session: session,
                    isSelected: isSelected,
                    style: .iOS
                )
                .padding(.leading, 22)
                .padding(.vertical, 4)
                .padding(.trailing, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(isSelected ? Color.primary.opacity(0.09) : Color.clear)
                )
                .opacity(node.connected ? 1.0 : 0.6)
            }
            .margins(.all, EdgeInsets(top: 1, leading: 12, bottom: 1, trailing: 16))
            .minSize(height: 0)
        }

        // MARK: - Refresh Control

        @objc func handleRefresh(_ sender: UIRefreshControl) {
            let store = parent.store
            store.pokeConnectivity()
            Task { @MainActor in
                await store.refreshSnapshotNow()
                sender.endRefreshing()
            }
        }

        // MARK: - UITableViewDelegate (Tap Selection, Swipe Actions, Context Menus)

        func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
            tableView.deselectRow(at: indexPath, animated: true)
            guard let row = dataSource?.itemIdentifier(for: indexPath) else { return }
            switch row {
            case .layout(.hostHeader(let nid)):
                parent.store.toggleExpanded(nid)
                rebuildAndApply(animated: true)
            case .layout(.folderHeader(_, let gid, _)):
                parent.store.toggleDirectoryExpanded(gid)
                rebuildAndApply(animated: true)
            case .layout(.singleWindow(let nid, _, let wid)), .layout(.folderWindow(let nid, _, let wid)):
                parent.onSelectWindow(WindowSelection(nodeId: nid, windowId: wid))
            case .layout(.hostEmptyPlaceholder(let nid)):
                if nodeById[nid]?.connected == true {
                    parent.onCreateWindow(nid, nil)
                }
            case .agentSession(let nid, let sid):
                parent.onSelectAgentSession(AgentSessionSelection(nodeId: nid, sessionId: sid))
            case .layout(.relayBanner), .layout(.hostUpgradeStatus):
                break
            }
        }

        func tableView(
            _ tableView: UITableView,
            leadingSwipeActionsConfigurationForRowAt indexPath: IndexPath
        ) -> UISwipeActionsConfiguration? {
            guard let row = dataSource?.itemIdentifier(for: indexPath) else { return nil }
            if case .agentSession(let nid, let sid) = row {
                let sel = AgentSessionSelection(nodeId: nid, sessionId: sid)
                guard let node = nodeById[nid], node.connected,
                      let session = agentSessionBySel[sel] else { return nil }
                let filesAction = UIContextualAction(style: .normal, title: "Files") { [weak self] _, _, done in
                    self?.parent.onOpenDirectoryInFiles(nid, session.cwd.isEmpty ? "~" : session.cwd)
                    done(true)
                }
                filesAction.image = UIImage(systemName: "folder")
                filesAction.backgroundColor = .systemIndigo
                let config = UISwipeActionsConfiguration(actions: [filesAction])
                config.performsFirstActionWithFullSwipe = true
                return config
            }
            let nid: String
            let wid: String
            switch row {
            case .layout(.singleWindow(let n, _, let w)), .layout(.folderWindow(let n, _, let w)):
                nid = n; wid = w
            default:
                return nil
            }
            guard let node = nodeById[nid],
                  let win = windowBySel[WindowSelection(nodeId: nid, windowId: wid)] else { return nil }
            let isPinned = win.labels[LabelKey.pinned] == "true"

            var actions: [UIContextualAction] = []
            let pinAction = UIContextualAction(style: .normal, title: isPinned ? "Unpin" : "Pin") { [weak self] _, _, done in
                self?.parent.store.toggleWindowPinned(nodeId: nid, windowId: wid)
                done(true)
            }
            pinAction.image = UIImage(systemName: isPinned ? "pin.slash" : "pin")
            pinAction.backgroundColor = .systemOrange
            actions.append(pinAction)

            if node.connected {
                let filesAction = UIContextualAction(style: .normal, title: "Files") { [weak self] _, _, done in
                    self?.parent.onOpenDirectoryInFiles(nid, win.cwd ?? "~")
                    done(true)
                }
                filesAction.image = UIImage(systemName: "folder")
                filesAction.backgroundColor = .systemIndigo
                actions.append(filesAction)
            }

            let config = UISwipeActionsConfiguration(actions: actions)
            config.performsFirstActionWithFullSwipe = true
            return config
        }

        func tableView(
            _ tableView: UITableView,
            trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath
        ) -> UISwipeActionsConfiguration? {
            guard let row = dataSource?.itemIdentifier(for: indexPath) else { return nil }
            if case .agentSession(let nid, let sid) = row {
                let sel = AgentSessionSelection(nodeId: nid, sessionId: sid)
                let closeAction = UIContextualAction(style: .destructive, title: "Close") { [weak self] _, _, done in
                    self?.parent.onCloseAgentSession(sel)
                    done(true)
                }
                closeAction.image = UIImage(systemName: "xmark.circle")
                let config = UISwipeActionsConfiguration(actions: [closeAction])
                config.performsFirstActionWithFullSwipe = false
                return config
            }
            let nid: String
            let wid: String
            switch row {
            case .layout(.singleWindow(let n, _, let w)), .layout(.folderWindow(let n, _, let w)):
                nid = n; wid = w
            default:
                return nil
            }
            let sel = WindowSelection(nodeId: nid, windowId: wid)
            guard let win = windowBySel[sel] else { return nil }

            let closeAction = UIContextualAction(style: .destructive, title: "Close") { [weak self] _, _, done in
                self?.parent.onCloseWindow(sel)
                done(true)
            }
            closeAction.image = UIImage(systemName: "xmark.circle")

            let renameAction = UIContextualAction(style: .normal, title: "Rename") { [weak self] _, _, done in
                self?.parent.onEditLabels(.window(win))
                done(true)
            }
            renameAction.image = UIImage(systemName: "tag")
            renameAction.backgroundColor = .systemBlue

            let config = UISwipeActionsConfiguration(actions: [closeAction, renameAction])
            config.performsFirstActionWithFullSwipe = false
            return config
        }

        func tableView(
            _ tableView: UITableView,
            contextMenuConfigurationForRowAt indexPath: IndexPath,
            point: CGPoint
        ) -> UIContextMenuConfiguration? {
            guard let row = dataSource?.itemIdentifier(for: indexPath) else { return nil }
            let store = parent.store

            switch row {
            case .layout(.hostHeader(let nid)):
                guard let node = nodeById[nid] else { return nil }
                let upgrading = store.isNodeUpgrading(node)
                return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                    guard let self else { return nil }
                    var items: [UIMenuElement] = []
                    if node.connected {
                        items.append(UIAction(title: "New Window", image: UIImage(systemName: "plus")) { _ in
                            self.parent.onCreateWindow(node.nodeId, nil)
                        })
                        items.append(UIAction(title: "New Native Agent Session…", image: UIImage(systemName: "sparkles")) { _ in
                            self.parent.onCreateAgentSession(node.nodeId, nil)
                        })
                        items.append(UIAction(title: "Show Files", image: UIImage(systemName: "folder")) { _ in
                            self.parent.onOpenDirectoryInFiles(node.nodeId, "~")
                        })
                    }
                    if node.isHost && node.connected {
                        if upgrading {
                            items.append(UIAction(
                                title: SidebarHostUpgradeMenuLabels.cancelUpgrade,
                                image: UIImage(systemName: "xmark.circle"),
                                attributes: .destructive
                            ) { _ in
                                Task { await store.cancelRemoteNodeUpgrade(node.nodeId) }
                            })
                        } else {
                            items.append(UIAction(
                                title: SidebarHostUpgradeMenuLabels.updateDaemon,
                                image: UIImage(systemName: "arrow.up.circle")
                            ) { _ in
                                Task { await store.upgradeRemoteNode(node.nodeId) }
                            })
                            let advancedMenu = UIMenu(title: SidebarHostUpgradeMenuLabels.advancedTitle, image: UIImage(systemName: "ellipsis.circle"), children: [
                                UIAction(title: SidebarHostUpgradeMenuLabels.forceReinstall) { _ in
                                    Task { await store.upgradeRemoteNode(node.nodeId, force: true) }
                                },
                                UIAction(title: SidebarHostUpgradeMenuLabels.relayViaThisDevice) { _ in
                                    Task { await store.upgradeRemoteNodePush(node.nodeId) }
                                },
                            ])
                            items.append(advancedMenu)
                        }
                    }
                    items.append(UIAction(title: "Reload", image: UIImage(systemName: "arrow.clockwise")) { _ in
                        store.reloadNode(node.nodeId)
                    })
                    let editSection = UIMenu(options: .displayInline, children: [
                        UIAction(title: "Edit Labels…", image: UIImage(systemName: "tag")) { _ in
                            self.parent.onEditLabels(.node(node))
                        },
                    ])
                    items.append(editSection)
                    return UIMenu(children: items)
                }

            case .layout(.folderHeader(let nid, let gid, let dirPath)):
                guard let node = nodeById[nid], node.connected,
                      let info = folderInfoByKey[gid] else { return nil }
                return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                    guard let self else { return nil }
                    return UIMenu(children: [
                        UIAction(title: "New Window in \(info.displayName)", image: UIImage(systemName: "plus")) { _ in
                            self.parent.onCreateWindow(node.nodeId, dirPath)
                        },
                        UIAction(title: "New Native Agent Session…", image: UIImage(systemName: "sparkles")) { _ in
                            self.parent.onCreateAgentSession(node.nodeId, dirPath)
                        },
                        UIAction(title: "Show Files", image: UIImage(systemName: "folder")) { _ in
                            self.parent.onOpenDirectoryInFiles(node.nodeId, dirPath)
                        },
                    ])
                }

            case .layout(.singleWindow(let nid, _, let wid)), .layout(.folderWindow(let nid, _, let wid)):
                let sel = WindowSelection(nodeId: nid, windowId: wid)
                guard let node = nodeById[nid], let win = windowBySel[sel] else { return nil }
                let isPinned = win.labels[LabelKey.pinned] == "true"
                return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                    guard let self else { return nil }
                    var items: [UIMenuElement] = [
                        UIAction(title: "Rename / Edit Labels…", image: UIImage(systemName: "tag")) { _ in
                            self.parent.onEditLabels(.window(win))
                        },
                        UIAction(
                            title: isPinned ? "Unpin" : "Pin",
                            image: UIImage(systemName: isPinned ? "pin.slash" : "pin")
                        ) { _ in
                            store.toggleWindowPinned(nodeId: nid, windowId: wid)
                        },
                    ]
                    if node.connected {
                        items.append(UIAction(title: "Show Files", image: UIImage(systemName: "folder")) { _ in
                            self.parent.onOpenDirectoryInFiles(nid, win.cwd ?? "~")
                        })
                        items.append(UIAction(
                            title: "New Window in Directory",
                            image: UIImage(systemName: "plus.square.on.square")
                        ) { _ in
                            self.parent.onCreateWindow(nid, normalizedDirectoryKey(for: win))
                        })
                        items.append(UIAction(
                            title: "New Native Agent Session…",
                            image: UIImage(systemName: "sparkles")
                        ) { _ in
                            self.parent.onCreateAgentSession(nid, normalizedDirectoryKey(for: win))
                        })
                    }
                    let destructive = UIMenu(options: .displayInline, children: [
                        UIAction(
                            title: "Close Window",
                            image: UIImage(systemName: "xmark.circle"),
                            attributes: .destructive
                        ) { _ in
                            self.parent.onCloseWindow(sel)
                        },
                    ])
                    items.append(destructive)
                    return UIMenu(children: items)
                }

            case .agentSession(let nid, let sid):
                let sel = AgentSessionSelection(nodeId: nid, sessionId: sid)
                guard let node = nodeById[nid], let session = agentSessionBySel[sel] else { return nil }
                return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                    guard let self else { return nil }
                    var items: [UIMenuElement] = []
                    if node.connected {
                        items.append(UIAction(title: "Open Directory in Files", image: UIImage(systemName: "folder")) { _ in
                            self.parent.onOpenDirectoryInFiles(nid, session.cwd.isEmpty ? "~" : session.cwd)
                        })
                        items.append(UIAction(title: "New Native Agent Session…", image: UIImage(systemName: "sparkles")) { _ in
                            self.parent.onCreateAgentSession(nid, session.cwd.isEmpty ? nil : session.cwd)
                        })
                    }
                    let destructive = UIMenu(options: .displayInline, children: [
                        UIAction(
                            title: "Close Agent Session",
                            image: UIImage(systemName: "xmark.circle"),
                            attributes: .destructive
                        ) { _ in
                            self.parent.onCloseAgentSession(sel)
                        },
                    ])
                    items.append(destructive)
                    return UIMenu(children: items)
                }

            case .layout(.relayBanner), .layout(.hostUpgradeStatus), .layout(.hostEmptyPlaceholder):
                return nil
            }
        }

        // MARK: - UITableViewDragDelegate (Native iOS Long-Press Lift & Drag)

        func tableView(
            _ tableView: UITableView,
            itemsForBeginning session: UIDragSession,
            at indexPath: IndexPath
        ) -> [UIDragItem] {
            guard case .layout = dataSource?.itemIdentifier(for: indexPath) else {
                return []
            }
            let connectedIds = Set(nodeById.values.filter(\.connected).map(\.nodeId))
            guard let dragItemModel = layout.dragItem(
                atSection: indexPath.section,
                row: indexPath.row,
                connectedNodeIds: connectedIds
            ) else {
                return []
            }
            let provider = NSItemProvider(object: "nyaterminal.sidebar.drag" as NSString)
            let uiDragItem = UIDragItem(itemProvider: provider)
            uiDragItem.localObject = IOSDragItemBox(dragItemModel)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            return [uiDragItem]
        }

        func tableView(
            _ tableView: UITableView,
            dragPreviewParametersForRowAt indexPath: IndexPath
        ) -> UIDragPreviewParameters? {
            let params = UIDragPreviewParameters()
            if let cell = tableView.cellForRow(at: indexPath) {
                let inset = cell.bounds.insetBy(dx: 8, dy: 1)
                params.visiblePath = UIBezierPath(roundedRect: inset, cornerRadius: 10)
            }
            params.backgroundColor = .secondarySystemBackground
            return params
        }

        func tableView(_ tableView: UITableView, dragSessionWillBegin session: UIDragSession) {
            isDragActive = true
        }

        func tableView(_ tableView: UITableView, dragSessionDidEnd session: UIDragSession) {
            isDragActive = false
            finishDragIfIdle()
            DispatchQueue.main.async { [weak self] in
                self?.finishDragIfIdle()
            }
        }

        // MARK: - UITableViewDropDelegate (Strict Scope Validation & Commit)

        func tableView(_ tableView: UITableView, dropSessionDidEnter session: UIDropSession) {
            isDropActive = true
        }

        func tableView(_ tableView: UITableView, dropSessionDidExit session: UIDropSession) {
            isDropActive = false
            finishDragIfIdle()
        }

        func tableView(_ tableView: UITableView, canHandle session: UIDropSession) -> Bool {
            guard session.localDragSession != nil,
                  session.items.count == 1,
                  session.items.first?.localObject is IOSDragItemBox else {
                return false
            }
            return true
        }

        private func resolveTableDrop(
            of item: SidebarDragItem,
            at destination: IndexPath?
        ) -> SidebarFlatLayout.DropResolution {
            guard let dest = destination else {
                return layout.resolveDrop(of: item, atSection: nil, row: nil)
            }
            guard layout.sections.indices.contains(dest.section) else {
                return .forbidden
            }
            let layoutRowCount = layout.sections[dest.section].rows.count
            let totalRowCount = tableRowCountBySection[dest.section] ?? layoutRowCount

            if case .host = item {
                if dest.row == 0 {
                    return layout.resolveDrop(of: item, atSection: dest.section, row: 0)
                } else if dest.row >= totalRowCount {
                    return layout.resolveDrop(of: item, atSection: dest.section, row: layoutRowCount)
                } else {
                    return .forbidden
                }
            }
            if dest.row > layoutRowCount {
                return .forbidden
            }
            return layout.resolveDrop(of: item, atSection: dest.section, row: dest.row)
        }

        func tableView(
            _ tableView: UITableView,
            dropSessionDidUpdate session: UIDropSession,
            withDestinationIndexPath destinationIndexPath: IndexPath?
        ) -> UITableViewDropProposal {
            guard session.localDragSession != nil,
                  let box = session.items.first?.localObject as? IOSDragItemBox else {
                return UITableViewDropProposal(operation: .forbidden)
            }
            let resolution = resolveTableDrop(of: box.item, at: destinationIndexPath)
            if resolution == .forbidden {
                return UITableViewDropProposal(operation: .forbidden)
            }
            return UITableViewDropProposal(operation: .move, intent: .insertAtDestinationIndexPath)
        }

        func tableView(
            _ tableView: UITableView,
            performDropWith coordinator: UITableViewDropCoordinator
        ) {
            guard let item = coordinator.items.first,
                  let box = item.dragItem.localObject as? IOSDragItemBox else {
                return
            }
            let dest = coordinator.destinationIndexPath
            let resolution = resolveTableDrop(of: box.item, at: dest)
            guard resolution != .forbidden else { return }

            let store = parent.store
            switch resolution {
            case .forbidden:
                return
            case .moveHost(let nodeId, let finalIdx):
                store.reorderHostNode(nodeId, toFinalIndex: finalIdx)
            case .moveHostEntry(let nodeId, let entryId, let finalIdx):
                store.reorderHostEntry(nodeId: nodeId, entryId: entryId, toFinalIndex: finalIdx)
            case .moveDirectoryWindow(let nodeId, let dirPath, let windowId, let finalIdx):
                store.reorderWindowInDirectory(
                    nodeId: nodeId,
                    directoryPath: dirPath,
                    windowId: windowId,
                    toFinalIndex: finalIdx
                )
            }

            UISelectionFeedbackGenerator().selectionChanged()
            // Apply the optimistic store order immediately while keeping `isDraggingOrDropping`
            // synced cleanly until UIKit completes the drop animation and calls `dragSessionDidEnd`
            // / `dropSessionDidEnd`, preventing concurrent snapshot races during drop landing.
            deferredParentSync = nil
            let updatedParent = IOSSidebarTableRepresentable(
                store: store,
                nodes: store.orderedHostNodes(),
                showRelayBanner: !store.relayURL.isEmpty && !store.relayConnected,
                relayError: store.relayError,
                selection: store.selection,
                agentSelection: store.agentSelection,
                latestHostVersion: store.latestHostVersion,
                upgradeBusy: store.nodeUpgradeBusy,
                onTriggerSettings: parent.onTriggerSettings,
                onSelectWindow: parent.onSelectWindow,
                onCloseWindow: parent.onCloseWindow,
                onCreateWindow: parent.onCreateWindow,
                onOpenDirectoryInFiles: parent.onOpenDirectoryInFiles,
                onEditLabels: parent.onEditLabels,
                onSelectAgentSession: parent.onSelectAgentSession,
                onCloseAgentSession: parent.onCloseAgentSession,
                onCreateAgentSession: parent.onCreateAgentSession
            )
            self.parent = updatedParent
            rebuildAndApply(animated: true)

            if let droppedRow = findRow(for: box.item),
               let landingIndexPath = dataSource?.indexPath(for: droppedRow) {
                coordinator.drop(item.dragItem, toRowAt: landingIndexPath)
            }
            // Safety net: ensure deferred syncs flush on the next run-loop turn if UIKit already
            // cleared drag/drop state before `dragSessionDidEnd` fires.
            DispatchQueue.main.async { [weak self] in
                self?.finishDragIfIdle()
            }
        }

        private func findRow(for item: SidebarDragItem) -> TableRow? {
            for sec in layout.sections {
                for row in sec.rows {
                    switch (item, row) {
                    case let (.host(nid), .hostHeader(rnid)) where nid == rnid:
                        return .layout(row)
                    case let (.hostEntry(nid, eid), .singleWindow(rnid, reid, _)) where nid == rnid && eid == reid:
                        return .layout(row)
                    case let (.hostEntry(nid, eid), .folderHeader(rnid, reid, _)) where nid == rnid && eid == reid:
                        return .layout(row)
                    case let (.directoryWindow(nid, dir, wid), .folderWindow(rnid, rdir, rwid))
                        where nid == rnid && dir == rdir && wid == rwid:
                        return .layout(row)
                    default:
                        break
                    }
                }
            }
            return nil
        }

        func tableView(_ tableView: UITableView, dropSessionDidEnd session: UIDropSession) {
            isDropActive = false
            finishDragIfIdle()
            DispatchQueue.main.async { [weak self] in
                self?.finishDragIfIdle()
            }
        }

        private func finishDragIfIdle() {
            if let tableView, tableView.hasActiveDrag || tableView.hasActiveDrop {
                return
            }
            if !isDragActive && !isDropActive, let pending = deferredParentSync {
                deferredParentSync = nil
                self.parent = pending
                rebuildAndApply(animated: true)
            }
        }
    }
}
#endif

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
                upgradeMessages: store.nodeUpgradeMessages,
                upgradeBusy: store.nodeUpgradeBusy,
                onTriggerSettings: onTriggerSettings,
                onSelectWindow: onSelectWindow,
                onCloseWindow: onCloseWindow,
                onCreateWindow: onCreateWindow,
                onOpenDirectoryInFiles: onOpenDirectoryInFiles,
                onEditLabels: onEditLabels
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
    let upgradeMessages: [String: String]
    let upgradeBusy: Set<String>
    let onTriggerSettings: () -> Void
    let onSelectWindow: (WindowSelection) -> Void
    let onCloseWindow: (WindowSelection) -> Void
    let onCreateWindow: (String, String?) -> Void
    let onOpenDirectoryInFiles: (String, String) -> Void
    let onEditLabels: (LabelEditTarget) -> Void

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

        private var parent: IOSSidebarTableRepresentable
        private weak var tableView: UITableView?
        private var dataSource: UITableViewDiffableDataSource<SectionID, SidebarFlatLayout.Row>?

        private var layout: SidebarFlatLayout
        private var nodeById: [String: CoreNodeInfo] = [:]
        private var windowBySel: [WindowSelection: CoreWindowInfo] = [:]
        private var folderInfoByKey: [String: (displayName: String, windows: [CoreWindowInfo])] = [:]
        private var rowFingerprints: [SidebarFlatLayout.Row: Int] = [:]

        private var isDraggingOrDropping: Bool = false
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

            let ds = UITableViewDiffableDataSource<SectionID, SidebarFlatLayout.Row>(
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
            var nextWindowBySel: [WindowSelection: CoreWindowInfo] = [:]
            var nextFolderInfo: [String: (String, [CoreWindowInfo])] = [:]

            for node in nodes {
                nextNodeById[node.nodeId] = node
                let wins = store.orderedWindows(for: node)
                for w in wins {
                    nextWindowBySel[WindowSelection(nodeId: node.nodeId, windowId: w.windowId)] = w
                }
                let entries = store.sidebarDirectoryEntries(for: node, filteredWindows: wins)
                for entry in entries {
                    if case .directoryGroup(let gid, _, let displayName, let groupWins) = entry {
                        nextFolderInfo[gid] = (displayName, groupWins)
                    }
                }
            }

            let nextLayout = SidebarFlatLayout(
                showRelayBanner: parent.showRelayBanner,
                nodes: nodes,
                isHostExpanded: { store.isExpanded($0) },
                isDirectoryExpanded: { store.isDirectoryExpanded($0) },
                hasUpgradeMessage: { !(parent.upgradeMessages[$0]?.isEmpty ?? true) }
            )

            self.nodeById = nextNodeById
            self.windowBySel = nextWindowBySel
            self.folderInfoByKey = nextFolderInfo
            self.layout = nextLayout

            var snapshot = NSDiffableDataSourceSnapshot<SectionID, SidebarFlatLayout.Row>()
            var nextFingerprints: [SidebarFlatLayout.Row: Int] = [:]
            var changedExistingRows: [SidebarFlatLayout.Row] = []

            for (secIdx, sec) in nextLayout.sections.enumerated() {
                let secId: SectionID = sec.nodeId.map(SectionID.host) ?? .relayBanner
                snapshot.appendSections([secId])
                snapshot.appendItems(sec.rows, toSection: secId)

                let hostGapAbove = sec.nodeId != nil && (secIdx - nextLayout.hostSectionOffset) > 0
                for row in sec.rows {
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
            rowFingerprints = nextFingerprints

            dataSource?.apply(snapshot, animatingDifferences: animated)
        }

        private func computeFingerprint(for row: SidebarFlatLayout.Row, hostGapAbove: Bool) -> Int {
            var h = Hasher()
            let store = parent.store
            switch row {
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
                    let wins = store.orderedWindows(for: n)
                    h.combine(highestPriorityDotState(in: wins))
                }
            case .hostUpgradeStatus(let nid):
                h.combine(parent.upgradeMessages[nid])
                if let n = nodeById[nid] {
                    h.combine(store.isNodeUpgrading(n))
                }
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

        private func configure(cell: UITableViewCell, for row: SidebarFlatLayout.Row, indexPath: IndexPath) {
            cell.backgroundColor = .clear
            cell.selectionStyle = .none
            var bg = UIBackgroundConfiguration.clear()
            bg.backgroundColor = .clear
            cell.backgroundConfiguration = bg

            let store = parent.store
            let hostGapAbove = indexPath.section > layout.hostSectionOffset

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
                let wins = store.orderedWindows(for: node)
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

                        Text(node.displayName)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(node.online ? Color.primary : Color.secondary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        if upgrading {
                            ProgressView()
                                .controlSize(.mini)
                        } else if outdated {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.orange)
                        } else if !expanded, let rolledDot = highestPriorityDotState(in: wins) {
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

                        iosMachineStatusDot(node: node)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .margins(.all, EdgeInsets(top: hostGapAbove ? 12 : 4, leading: 12, bottom: 3, trailing: 16))
                .minSize(height: 0)

            case .hostUpgradeStatus(let nid):
                guard let msg = parent.upgradeMessages[nid], !msg.isEmpty else { return }
                let upgrading = nodeById[nid].map { store.isNodeUpgrading($0) } ?? false
                cell.contentConfiguration = UIHostingConfiguration {
                    HStack(spacing: 6) {
                        if upgrading {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: msg.hasPrefix("Failed") ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(msg.hasPrefix("Failed") ? Color.red : Color.green)
                        }
                        Text(msg)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        if !upgrading {
                            Button {
                                store.clearNodeUpgradeMessage(nid)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.leading, 24)
                }
                .margins(.all, EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 16))
                .minSize(height: 0)

            case .hostEmptyPlaceholder(let nid):
                guard let node = nodeById[nid] else { return }
                cell.contentConfiguration = UIHostingConfiguration {
                    if node.connected {
                        HStack(spacing: 6) {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .medium))
                            Text("New Window")
                                .font(.callout)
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
                VStack(alignment: .leading, spacing: 1.5) {
                    if let dirLine = lines.directoryLine {
                        HStack(spacing: 0) {
                            Circle()
                                .fill(sidebarDotColor(for: lines.dotState))
                                .frame(width: 7, height: 7)
                                .frame(width: 15, alignment: .leading)
                            Text(dirLine)
                                .font(.callout.weight(isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.86))
                                .lineLimit(1)
                            if isPinned {
                                Spacer(minLength: 4)
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        if let branch = lines.branchLine {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.triangle.branch")
                                    .font(.system(size: 9, weight: .medium))
                                Text(branch)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .foregroundStyle(.secondary.opacity(0.85))
                            .padding(.leading, 15)
                        }
                        if let title = lines.titleLine {
                            Text(title)
                                .font(.footnote)
                                .foregroundStyle(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .padding(.leading, 15)
                        }
                    } else if let branch = lines.branchLine {
                        HStack(spacing: 0) {
                            Circle()
                                .fill(sidebarDotColor(for: lines.dotState))
                                .frame(width: 7, height: 7)
                                .frame(width: 15, alignment: .leading)
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.triangle.branch")
                                    .font(.system(size: 9, weight: .medium))
                                Text(branch)
                                    .font(.caption.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .foregroundStyle(.secondary.opacity(0.85))
                            if isPinned {
                                Spacer(minLength: 4)
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        if let title = lines.titleLine {
                            Text(title)
                                .font(.footnote)
                                .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.80))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .padding(.leading, 15)
                        }
                    } else if let title = lines.titleLine {
                        HStack(spacing: 0) {
                            Circle()
                                .fill(sidebarDotColor(for: lines.dotState))
                                .frame(width: 7, height: 7)
                                .frame(width: 15, alignment: .leading)
                            Text(title)
                                .font(.footnote.weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.82))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            if isPinned {
                                Spacer(minLength: 4)
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                    if let bar = sidebarProgressSpec(for: win) {
                        SidebarMicroProgressBar(spec: bar)
                            .padding(.leading, 15)
                            .padding(.top, 1)
                    }
                }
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

        @ViewBuilder
        private func iosMachineStatusDot(node: CoreNodeInfo) -> some View {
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
            case .hostHeader(let nid):
                parent.store.toggleExpanded(nid)
                rebuildAndApply(animated: true)
            case .folderHeader(_, let gid, _):
                parent.store.toggleDirectoryExpanded(gid)
                rebuildAndApply(animated: true)
            case .singleWindow(let nid, _, let wid), .folderWindow(let nid, _, let wid):
                parent.onSelectWindow(WindowSelection(nodeId: nid, windowId: wid))
            case .hostEmptyPlaceholder(let nid):
                if nodeById[nid]?.connected == true {
                    parent.onCreateWindow(nid, nil)
                }
            case .relayBanner, .hostUpgradeStatus:
                break
            }
        }

        func tableView(
            _ tableView: UITableView,
            leadingSwipeActionsConfigurationForRowAt indexPath: IndexPath
        ) -> UISwipeActionsConfiguration? {
            guard let row = dataSource?.itemIdentifier(for: indexPath) else { return nil }
            let nid: String
            let wid: String
            switch row {
            case .singleWindow(let n, _, let w), .folderWindow(let n, _, let w):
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
            let nid: String
            let wid: String
            switch row {
            case .singleWindow(let n, _, let w), .folderWindow(let n, _, let w):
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
            case .hostHeader(let nid):
                guard let node = nodeById[nid] else { return nil }
                let upgrading = store.isNodeUpgrading(node)
                return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                    guard let self else { return nil }
                    var items: [UIMenuElement] = []
                    if node.connected {
                        items.append(UIAction(title: "New Window", image: UIImage(systemName: "plus")) { _ in
                            self.parent.onCreateWindow(node.nodeId, nil)
                        })
                        items.append(UIAction(title: "Show Files", image: UIImage(systemName: "folder")) { _ in
                            self.parent.onOpenDirectoryInFiles(node.nodeId, "~")
                        })
                    }
                    if node.isHost && node.connected {
                        if upgrading {
                            items.append(UIAction(
                                title: "Cancel Upgrade",
                                image: UIImage(systemName: "xmark.circle"),
                                attributes: .destructive
                            ) { _ in
                                Task { await store.cancelRemoteNodeUpgrade(node.nodeId) }
                            })
                        } else {
                            items.append(UIAction(
                                title: "Update Daemon",
                                image: UIImage(systemName: "arrow.up.circle")
                            ) { _ in
                                Task { await store.upgradeRemoteNode(node.nodeId) }
                            })
                            let advancedMenu = UIMenu(title: "Advanced Upgrade", image: UIImage(systemName: "ellipsis.circle"), children: [
                                UIAction(title: "Force Reinstall") { _ in
                                    Task { await store.upgradeRemoteNode(node.nodeId, force: true) }
                                },
                                UIAction(title: "Relay via This Device (E2EE)") { _ in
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

            case .folderHeader(let nid, let gid, let dirPath):
                guard let node = nodeById[nid], node.connected,
                      let info = folderInfoByKey[gid] else { return nil }
                return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                    guard let self else { return nil }
                    return UIMenu(children: [
                        UIAction(title: "New Window in \(info.displayName)", image: UIImage(systemName: "plus")) { _ in
                            self.parent.onCreateWindow(node.nodeId, dirPath)
                        },
                        UIAction(title: "Show Files", image: UIImage(systemName: "folder")) { _ in
                            self.parent.onOpenDirectoryInFiles(node.nodeId, dirPath)
                        },
                    ])
                }

            case .singleWindow(let nid, _, let wid), .folderWindow(let nid, _, let wid):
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

            case .relayBanner, .hostUpgradeStatus, .hostEmptyPlaceholder:
                return nil
            }
        }

        // MARK: - UITableViewDragDelegate (Native iOS Long-Press Lift & Drag)

        func tableView(
            _ tableView: UITableView,
            itemsForBeginning session: UIDragSession,
            at indexPath: IndexPath
        ) -> [UIDragItem] {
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
            isDraggingOrDropping = true
        }

        func tableView(_ tableView: UITableView, dragSessionDidEnd session: UIDragSession) {
            finishDragIfIdle()
        }

        // MARK: - UITableViewDropDelegate (Strict Scope Validation & Commit)

        func tableView(_ tableView: UITableView, canHandle session: UIDropSession) -> Bool {
            guard session.localDragSession != nil,
                  session.items.count == 1,
                  session.items.first?.localObject is IOSDragItemBox else {
                return false
            }
            return true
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
            let resolution = layout.resolveDrop(
                of: box.item,
                atSection: destinationIndexPath?.section,
                row: destinationIndexPath?.row
            )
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
            let resolution = layout.resolveDrop(
                of: box.item,
                atSection: dest?.section,
                row: dest?.row
            )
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
            isDraggingOrDropping = false
            deferredParentSync = nil
            // Immediately refresh our snapshot with the optimistic store order so the table animates smoothly.
            let updatedParent = IOSSidebarTableRepresentable(
                store: store,
                nodes: store.orderedHostNodes(),
                showRelayBanner: !store.relayURL.isEmpty && !store.relayConnected,
                relayError: store.relayError,
                selection: store.selection,
                upgradeMessages: store.nodeUpgradeMessages,
                upgradeBusy: store.nodeUpgradeBusy,
                onTriggerSettings: parent.onTriggerSettings,
                onSelectWindow: parent.onSelectWindow,
                onCloseWindow: parent.onCloseWindow,
                onCreateWindow: parent.onCreateWindow,
                onOpenDirectoryInFiles: parent.onOpenDirectoryInFiles,
                onEditLabels: parent.onEditLabels
            )
            self.parent = updatedParent
            rebuildAndApply(animated: true)

            if let droppedRow = findRow(for: box.item),
               let landingIndexPath = dataSource?.indexPath(for: droppedRow) {
                coordinator.drop(item.dragItem, toRowAt: landingIndexPath)
            }
        }

        private func findRow(for item: SidebarDragItem) -> SidebarFlatLayout.Row? {
            for sec in layout.sections {
                for row in sec.rows {
                    switch (item, row) {
                    case let (.host(nid), .hostHeader(rnid)) where nid == rnid:
                        return row
                    case let (.hostEntry(nid, eid), .singleWindow(rnid, reid, _)) where nid == rnid && eid == reid:
                        return row
                    case let (.hostEntry(nid, eid), .folderHeader(rnid, reid, _)) where nid == rnid && eid == reid:
                        return row
                    case let (.directoryWindow(nid, dir, wid), .folderWindow(rnid, rdir, rwid))
                        where nid == rnid && dir == rdir && wid == rwid:
                        return row
                    default:
                        break
                    }
                }
            }
            return nil
        }

        func tableView(_ tableView: UITableView, dropSessionDidEnd session: UIDropSession) {
            finishDragIfIdle()
        }

        private func finishDragIfIdle() {
            guard let tableView else { return }
            if !tableView.hasActiveDrag && !tableView.hasActiveDrop {
                isDraggingOrDropping = false
                if let pending = deferredParentSync {
                    deferredParentSync = nil
                    self.parent = pending
                    rebuildAndApply(animated: true)
                }
            }
        }
    }
}
#endif

import NyaCore
import NyaFilesUI
import NyaTerminalUI
import SwiftUI

#if canImport(AppKit)
import AppKit
#endif

/// Tracks live `GhosttyWindowSession` instances across the app so menu actions
/// (Paste File/Image, Focus, Hot Upgrade reattach) and automated verification
/// can interact directly with the active Metal terminal surface.
@MainActor
public final class AppSessionRegistry {
    public private(set) var sessions: [WindowSelection: GhosttyWindowSession] = [:]

    public init() {}

    public func session(
        for selection: WindowSelection,
        store: FleetStore,
        onOpenPath: @escaping (String, Int?) -> Void
    ) -> GhosttyWindowSession {
        if let existing = sessions[selection] {
            return existing
        }
        let created = GhosttyWindowSession(
            store: store,
            nodeId: selection.nodeId,
            windowId: selection.windowId,
            onOpenPath: onOpenPath
        )
        sessions[selection] = created
        return created
    }

    public func currentSession(for selection: WindowSelection?) -> GhosttyWindowSession? {
        guard let selection else { return nil }
        return sessions[selection]
    }

    public func setActiveSelection(_ activeSelection: WindowSelection?) {
        for (sel, sess) in sessions {
            sess.setActiveInUI(sel == activeSelection)
        }
    }

    public func activeViewportSize(for selection: WindowSelection?) -> (cols: UInt16, rows: UInt16)? {
        if let sel = selection, let size = sessions[sel]?.currentViewportSize {
            return size
        }
        return sessions.values.compactMap(\.currentViewportSize).first
    }

    public func detachAndRemove(_ selection: WindowSelection) {
        sessions.removeValue(forKey: selection)?.detach()
    }

    public func reattachAll(onNode nodeId: String) {
        for (sel, sess) in sessions where sel.nodeId == nodeId {
            sess.reattach()
        }
    }

    public func pruneDeadSessions(validSelections: Set<WindowSelection>) {
        let stale = sessions.keys.filter { !validSelections.contains($0) }
        for sel in stale {
            sessions.removeValue(forKey: sel)?.detach()
        }
    }
}

public struct NyaRootView: View {
    @Bindable var store: FleetStore
    public let registry: AppSessionRegistry
    private let onOpenSettings: (() -> Void)?

    @State private var activeSession: GhosttyWindowSession?
    @State private var fileWorkspace = FileWorkspaceStore()
    @State private var previewCoordinator: FilePreviewCoordinator
    @State private var showSettingsSheet: Bool = false
    @State private var showIOSFilesSheet: Bool = false
    @State private var labelEditorTarget: LabelEditTarget?
    @State private var hoverState = SidebarHoverState()
    @AppStorage("nyaterminal.v2.sidebarWidth") private var savedSidebarWidth: Double = 200
    @AppStorage("nyaterminal.v2.filesWidth") private var savedFilesWidth: Double = 360
    @State private var liveSidebarWidth: CGFloat = 200
    @State private var liveFilesWidth: CGFloat = 360

    @MainActor
    public init(
        store: FleetStore,
        registry: AppSessionRegistry? = nil,
        onOpenSettings: (() -> Void)? = nil
    ) {
        self.store = store
        self.registry = registry ?? AppSessionRegistry()
        self.onOpenSettings = onOpenSettings
        self._previewCoordinator = State(initialValue: FilePreviewCoordinator(store: store))
    }

    private func triggerSettings() {
        if let onOpenSettings {
            onOpenSettings()
        } else {
            showSettingsSheet = true
        }
    }

    private func syncActiveSession(for selection: WindowSelection?) {
        guard let sel = selection else {
            activeSession = nil
            registry.setActiveSelection(nil)
            return
        }
        let sess = registry.session(for: sel, store: store) { path, line in
            store.fileJump = FileJumpRequest(nodeId: sel.nodeId, path: path, line: line)
        }
        activeSession = sess
        registry.setActiveSelection(sel)
    }

    private func createWindowUsingActiveViewport(on nodeId: String, cwd: String? = nil) {
        let dims = registry.activeViewportSize(for: store.selection)
        let cols = dims?.cols ?? 100
        let rows = dims?.rows ?? 30
        Task { _ = try? await store.createWindow(on: nodeId, cwd: cwd, cols: cols, rows: rows) }
    }

    private func wireFileModelCallbacks(_ model: FileBrowserModel) {
        model.onRequestPreview = { [previewCoordinator] nodeId, siblings, row in
            previewCoordinator.open(nodeId: nodeId, siblings: siblings, selected: row)
        }
        model.onSelectionChangedForPreview = { [previewCoordinator] nodeId, siblings, row in
            previewCoordinator.followSelectionIfVisible(nodeId: nodeId, siblings: siblings, selected: row)
        }
        model.onInsertPathsInTerminal = { [registry, store] paths in
            guard let sel = store.selection, let sess = registry.currentSession(for: sel) else {
                model.clipboardService.copyPaths(paths)
                model.showToast("Copied path (no active terminal)")
                return
            }
            let escaped = paths.map(shellQuotePath).joined(separator: " ")
            sess.sendRawText(escaped)
            #if os(macOS)
            sess.focusTerminal()
            #else
            showIOSFilesSheet = false
            #endif
        }
    }

    private func syncFileWorkspace(overrideNodeId: String? = nil, overrideDirectory: String? = nil) {
        guard let nodeId = overrideNodeId ?? store.selectedNode()?.nodeId else { return }
        let windowId = (overrideNodeId == nil || overrideNodeId == store.selection?.nodeId)
            ? store.selection?.windowId
            : nil
        let defaultPath = overrideDirectory ?? store.selectedWindow()?.cwd ?? "~"
        let model = fileWorkspace.ensureModel(
            store: store,
            nodeId: nodeId,
            windowId: windowId,
            defaultPath: defaultPath
        )
        wireFileModelCallbacks(model)
        if let overrideDirectory {
            model.load(path: overrideDirectory, recordHistory: true)
        }
    }

    private func openDirectoryInFiles(nodeId: String, path: String) {
        syncFileWorkspace(overrideNodeId: nodeId, overrideDirectory: path)
        #if os(macOS)
        store.filesShown = true
        #else
        if previewCoordinator.isPresented {
            previewCoordinator.close()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                store.filesShown = true
                showIOSFilesSheet = true
            }
        } else {
            store.filesShown = true
            showIOSFilesSheet = true
        }
        #endif
    }

    private func handleFileJump(_ req: FileJumpRequest) {
        if req.line == nil && (req.path == "~" || req.path == "/") {
            openDirectoryInFiles(nodeId: req.nodeId, path: req.path)
            return
        }
        previewCoordinator.openFromTerminalLink(nodeId: req.nodeId, path: req.path, line: req.line)
    }

    private func focusActiveTerminal() {
        #if os(macOS)
        guard let sel = store.selection else { return }
        DispatchQueue.main.async {
            registry.currentSession(for: sel)?.focusTerminal()
        }
        #endif
    }

    public var body: some View {
        Group {
            #if os(macOS)
            macOSBody
            #else
            iOSBody
            #endif
        }
        .preferredColorScheme(store.preferences.appearance.swiftUIScheme)
        .sheet(isPresented: $showSettingsSheet) {
            SettingsWindowView(store: store)
                .preferredColorScheme(store.preferences.appearance.swiftUIScheme)
        }
        .sheet(isPresented: $store.showQuickSwitcher) {
            QuickSwitcherView(
                store: store,
                onOpenSettings: { triggerSettings() },
                onCreateWindow: { nodeId in createWindowUsingActiveViewport(on: nodeId) },
                onDismiss: { store.showQuickSwitcher = false }
            )
            .preferredColorScheme(store.preferences.appearance.swiftUIScheme)
        }
        .sheet(item: $labelEditorTarget) { target in
            LabelEditorSheet(store: store, target: target)
        }
        #if !os(macOS)
        .sheet(isPresented: $showIOSFilesSheet) {
            NavigationStack {
                if let model = fileWorkspace.activeModel {
                    FileBrowserView(model: model)
                        .navigationTitle("Files")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Done") { showIOSFilesSheet = false }
                            }
                        }
                } else {
                    ContentUnavailableView("No Machine Selected", systemImage: "folder")
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Done") { showIOSFilesSheet = false }
                            }
                        }
                }
            }
            .preferredColorScheme(store.preferences.appearance.swiftUIScheme)
            .sheet(isPresented: $previewCoordinator.isPresented) {
                UnifiedPreviewView(
                    session: previewCoordinator.session,
                    onClose: { previewCoordinator.close() }
                )
                .preferredColorScheme(store.preferences.appearance.swiftUIScheme)
            }
        }
        .sheet(isPresented: Binding(
            get: { previewCoordinator.isPresented && !showIOSFilesSheet },
            set: { next in if !next { previewCoordinator.close() } }
        )) {
            UnifiedPreviewView(
                session: previewCoordinator.session,
                onClose: { previewCoordinator.close() }
            )
            .preferredColorScheme(store.preferences.appearance.swiftUIScheme)
        }
        .onChange(of: showIOSFilesSheet) { _, open in
            if !open {
                if store.filesShown {
                    store.filesShown = false
                }
                fileWorkspace.persistActiveState()
            }
        }
        #endif
        .onAppear {
            liveSidebarWidth = CGFloat(savedSidebarWidth)
            liveFilesWidth = CGFloat(savedFilesWidth)
            BundledFonts.register()
            previewCoordinator.onOpenDirectory = { nodeId, path in
                openDirectoryInFiles(nodeId: nodeId, path: path)
            }
            store.onNodeReconnected = { [registry] nodeId in
                registry.reattachAll(onNode: nodeId)
            }
            SharedGhosttyController.shared.apply(store.preferences)
            store.start()
            syncActiveSession(for: store.selection)
            #if canImport(AppKit)
            DispatchQueue.main.async {
                FileTypes.prewarmCommonIcons()
            }
            #endif
        }
        .onChange(of: store.preferences.revision) { _, _ in
            SharedGhosttyController.shared.apply(store.preferences)
        }
        .onChange(of: store.flatOrderedWindows()) { _, valid in
            registry.pruneDeadSessions(validSelections: Set(valid))
            if let sel = store.selection, activeSession == nil {
                syncActiveSession(for: sel)
            }
        }
        .onChange(of: store.selection) { _, next in
            syncActiveSession(for: next)
            if let sel = next {
                store.acknowledgeAgent(nodeId: sel.nodeId, windowId: sel.windowId)
                if store.filesShown {
                    syncFileWorkspace()
                }
                focusActiveTerminal()
            }
        }
        .onChange(of: store.filesShown) { _, shown in
            if shown {
                syncFileWorkspace()
                #if !os(macOS)
                if !showIOSFilesSheet {
                    if previewCoordinator.isPresented {
                        previewCoordinator.close()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            showIOSFilesSheet = true
                        }
                    } else {
                        showIOSFilesSheet = true
                    }
                }
                #endif
            } else {
                #if !os(macOS)
                if showIOSFilesSheet {
                    showIOSFilesSheet = false
                }
                #endif
                fileWorkspace.persistActiveState()
                focusActiveTerminal()
            }
        }
        .onChange(of: store.showQuickSwitcher) { _, open in
            if !open { focusActiveTerminal() }
        }
        .onChange(of: labelEditorTarget?.id) { _, id in
            if id == nil { focusActiveTerminal() }
        }
        .onChange(of: store.fileJump?.id) { _, _ in
            guard let req = store.fileJump else { return }
            store.fileJump = nil
            handleFileJump(req)
        }
        .onChange(of: store.showRenameSheet) { _, shouldShow in
            guard shouldShow else { return }
            store.showRenameSheet = false
            if let win = store.selectedWindow() {
                labelEditorTarget = .window(win)
            } else if let node = store.selectedNode() {
                labelEditorTarget = .node(node)
            }
        }
    }

    // MARK: - Original NyaTerminal macOS Layout (Full-Bleed Terminal to Top Edge, No Header, No Tabs)

    #if os(macOS)
    private var macOSBody: some View {
        HStack(spacing: 0) {
            if store.sidebarShown {
                macSidebar
                    .frame(width: liveSidebarWidth)
                    .background(NyaTheme.terminalBackground.ignoresSafeArea())
                    .transition(.move(edge: .leading))
                ColumnResizeEdge(
                    width: $liveSidebarWidth,
                    range: 168...320,
                    growsRight: true,
                    onCommit: { savedSidebarWidth = Double($0) }
                )
                .ignoresSafeArea(.container, edges: [.top, .bottom])
            }

            terminalDetailArea
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if store.filesShown, let model = fileWorkspace.activeModel {
                ColumnResizeEdge(
                    width: $liveFilesWidth,
                    range: 240...560,
                    growsRight: false,
                    onCommit: { savedFilesWidth = Double($0) }
                )
                .ignoresSafeArea(.container, edges: [.top, .bottom])
                FileBrowserView(
                    model: model,
                    onTogglePreviewSpace: {
                        let siblings = model.singleSelection?.isDirectory == true
                            ? model.rows
                            : model.rows.filter { !$0.isDirectory }
                        previewCoordinator.toggleFromSpace(
                            nodeId: model.nodeId,
                            siblings: siblings,
                            selected: model.singleSelection
                        )
                    },
                    onClosePanel: {
                        store.filesShown = false
                    }
                )
                .frame(width: liveFilesWidth)
                .background(NyaTheme.terminalBackground.ignoresSafeArea())
            }
        }
        .background(NyaTheme.terminalBackground.ignoresSafeArea())
        .background(SeamlessWindowChrome())
        .modifier(ChromelessMacToolbar(
            showFilesToggle: store.selectedNode() != nil,
            filesOpen: store.filesShown,
            toggleFiles: {
                if !store.filesShown {
                    syncFileWorkspace()
                }
                store.filesShown.toggle()
            },
            moreMenu: { macMoreMenu }
        ))
    }

    private var macMoreMenu: some View {
        Menu {
            if let node = store.selectedNode() {
                Button("New Window") {
                    createWindowUsingActiveViewport(on: node.nodeId)
                }
                .disabled(!node.connected)
            }

            if let win = store.selectedWindow() {
                Button("Rename…") {
                    labelEditorTarget = .window(win)
                }
                Button(win.labels[LabelKey.pinned] == "true" ? "Unpin Window" : "Pin Window") {
                    let next = win.labels[LabelKey.pinned] == "true" ? "false" : "true"
                    Task {
                        try? await store.patchWindowLabels(
                            nodeId: win.nodeId,
                            windowId: win.windowId,
                            set: [LabelKey.pinned: next]
                        )
                    }
                }
            }

            Divider()

            Button("Go Anywhere…") {
                store.showQuickSwitcher = true
            }

            if let node = store.selectedNode() {
                Button("Reload \(node.displayName)") {
                    store.reloadNode(node.nodeId)
                }
            }

            Divider()

            if let node = store.selectedNode(), let carrier = node.activeCarrier {
                Text("\(node.displayName) · \(humanCarrier(carrier))")
            }

            Button("Settings…") {
                triggerSettings()
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuIndicator(.hidden)
        .help("More")
        .focusEffectDisabled()
    }

    /// Dense macOS source-list sidebar matching legacy NyaTerminal (`nyaSidebarList`):
    /// flat on `terminalBackground`, compact rows, native disclosure triangles, zero chrome noise.
    /// Individual rows are isolated subviews so hover updates never invalidate the main view tree.
    private var macSidebar: some View {
        let nodes = store.orderedHostNodes()
        return VStack(spacing: 0) {
            List {
                if nodes.isEmpty {
                    Button {
                        triggerSettings()
                    } label: {
                        Label("Connect Relay…", systemImage: "plus")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                } else {
                    ForEach(nodes, id: \.nodeId) { node in
                        let wins = store.orderedWindows(for: node)
                        let expanded = store.isExpanded(node.nodeId)
                        DisclosureGroup(isExpanded: expansionBinding(for: node.nodeId)) {
                            if wins.isEmpty && node.connected {
                                Button {
                                    createWindowUsingActiveViewport(on: node.nodeId)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: "plus")
                                            .font(.system(size: 10, weight: .medium))
                                        Text("New Window")
                                            .font(.callout)
                                    }
                                    .foregroundStyle(.secondary)
                                    .padding(.leading, -10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .focusEffectDisabled()
                            } else {
                                let entries = store.sidebarDirectoryEntries(for: node, filteredWindows: wins)
                                ForEach(entries) { entry in
                                    switch entry {
                                    case .single(let win):
                                        macWindowRow(node: node, win: win, groupedUnderDirectory: false)
                                    case .directoryGroup(let groupId, let dirPath, let displayName, let groupWins):
                                        let dirExpanded = store.isDirectoryExpanded(groupId)
                                        DisclosureGroup(isExpanded: directoryExpansionBinding(for: groupId)) {
                                            ForEach(groupWins, id: \.windowId) { win in
                                                macWindowRow(node: node, win: win, groupedUnderDirectory: true)
                                            }
                                        } label: {
                                            MacDirectoryGroupRowView(
                                                groupId: groupId,
                                                displayName: displayName,
                                                path: dirPath,
                                                count: groupWins.count,
                                                connected: node.connected,
                                                rolledUpDot: dirExpanded ? nil : highestPriorityDotColor(in: groupWins),
                                                hoverState: hoverState,
                                                onToggleExpand: { store.toggleDirectoryExpanded(groupId) },
                                                onNewWindowInDir: {
                                                    createWindowUsingActiveViewport(on: node.nodeId, cwd: dirPath)
                                                },
                                                onShowFilesInDir: {
                                                    openDirectoryInFiles(nodeId: node.nodeId, path: dirPath)
                                                }
                                            )
                                        }
                                    }
                                }
                            }
                        } label: {
                            MacMachineRowView(
                                node: node,
                                isExpanded: expanded,
                                rolledUpAgent: expanded ? nil : highestPriorityDotColor(in: wins),
                                isOutdated: store.isNodeOutdated(node),
                                isUpgrading: store.isNodeUpgrading(node),
                                tooltip: machineTooltip(node),
                                hoverState: hoverState,
                                onToggleExpand: { store.toggleExpanded(node.nodeId) },
                                onNewWindow: {
                                    createWindowUsingActiveViewport(on: node.nodeId)
                                },
                                onShowFiles: {
                                    if let first = wins.first {
                                        store.selection = WindowSelection(nodeId: node.nodeId, windowId: first.windowId)
                                        store.filesShown = true
                                    } else {
                                        store.fileJump = FileJumpRequest(nodeId: node.nodeId, path: "~")
                                    }
                                },
                                onReload: { store.reloadNode(node.nodeId) },
                                onEditLabels: { labelEditorTarget = .node(node) },
                                onUpgradePull: { force in
                                    Task { await store.upgradeRemoteNodePull(node.nodeId, force: force) }
                                },
                                onUpgradePush: { force in
                                    Task { await store.upgradeRemoteNodePush(node.nodeId, force: force) }
                                },
                                onUpgradePushFile: {
                                    pickAndPushBinaryFromSidebar(to: node.nodeId)
                                },
                                onCancelUpgrade: {
                                    Task { await store.cancelRemoteNodeUpgrade(node.nodeId) }
                                }
                            )
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .environment(\.sidebarRowSize, .small)
            .scrollContentBackground(.hidden)
            .onHover { inside in
                if !inside { hoverState.clear() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
                hoverState.clear()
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
                Button {
                    triggerSettings()
                } label: {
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

    private var activeSidebarUpgradeStatus: (String, String)? {
        for node in store.orderedHostNodes() {
            if let msg = store.nodeUpgradeMessages[node.nodeId], !msg.isEmpty {
                return (node.nodeId, msg)
            }
        }
        return nil
    }

    private func pickAndPushBinaryFromSidebar(to nodeId: String) {
        let panel = NSOpenPanel()
        panel.title = "Select nyaterminald binary or .tar.gz release archive"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                await store.upgradeRemoteNodePushFile(nodeId, fileURL: url, force: true)
            }
        }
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
            onSelect: {
                if store.selection == sel {
                    store.acknowledgeAgent(nodeId: sel.nodeId, windowId: sel.windowId)
                    focusActiveTerminal()
                } else {
                    store.selection = sel
                }
            },
            onRename: { labelEditorTarget = .window(win) },
            onTogglePin: {
                let next = win.labels[LabelKey.pinned] == "true" ? "false" : "true"
                Task {
                    try? await store.patchWindowLabels(
                        nodeId: node.nodeId,
                        windowId: win.windowId,
                        set: [LabelKey.pinned: next]
                    )
                }
            },
            onShowFiles: {
                store.selection = sel
                store.filesShown = true
            },
            onNewWindowInDir: {
                createWindowUsingActiveViewport(
                    on: node.nodeId,
                    cwd: normalizedDirectoryKey(for: win)
                )
            },
            onClose: {
                Task {
                    registry.detachAndRemove(sel)
                    try? await store.closeWindow(nodeId: node.nodeId, windowId: win.windowId)
                }
            }
        )
    }

    private func expansionBinding(for nodeId: String) -> Binding<Bool> {
        Binding(
            get: { store.isExpanded(nodeId) },
            set: { wantExpanded in
                if store.isExpanded(nodeId) != wantExpanded {
                    store.toggleExpanded(nodeId)
                }
            }
        )
    }

    private func directoryExpansionBinding(for groupId: String) -> Binding<Bool> {
        Binding(
            get: { store.isDirectoryExpanded(groupId) },
            set: { wantExpanded in
                if store.isDirectoryExpanded(groupId) != wantExpanded {
                    store.toggleDirectoryExpanded(groupId)
                }
            }
        )
    }

    private func highestPriorityDotColor(in wins: [CoreWindowInfo]) -> Color? {
        guard let st = highestPriorityDotState(in: wins) else { return nil }
        return sidebarDotColor(for: st)
    }

    /// Full-bleed terminal extending all the way up under the transparent toolbar (zero header!).
    @ViewBuilder
    private var terminalDetailArea: some View {
        if let sel = store.selection {
            let node = store.nodes.first(where: { $0.nodeId == sel.nodeId })
            let hasNotice = (node != nil && !(node?.connected ?? true))
            let session = (activeSession?.nodeId == sel.nodeId && activeSession?.windowId == sel.windowId)
                ? activeSession
                : registry.currentSession(for: sel)

            VStack(spacing: 0) {
                if let node, !node.connected {
                    HStack(spacing: 8) {
                        Circle().fill(Color.orange).frame(width: 7, height: 7)
                        Text("\(node.displayName) is disconnected")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Reconnect") {
                            store.reloadNode(node.nodeId)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial)
                }

                if let session {
                    NyaTerminalSurface(
                        session: session,
                        onCloseWindow: {
                            registry.detachAndRemove(sel)
                            Task { try? await store.closeWindow(nodeId: sel.nodeId, windowId: sel.windowId) }
                        },
                        onNewWindow: {
                            createWindowUsingActiveViewport(
                                on: sel.nodeId,
                                cwd: store.selectedWindow().flatMap(normalizedDirectoryKey(for:))
                            )
                        }
                    )
                    .id(sel)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea(.container, edges: hasNotice ? .bottom : [.top, .bottom])
                } else {
                    NyaTheme.terminalBackground
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea(.container, edges: [.top, .bottom])
                }
            }
        } else {
            emptyDetailView
        }
    }
    #endif

    // MARK: - iOS Layout (Legacy NyaTerminal Dense Tree + Top Logo)

    #if !os(macOS)
    private var iOSBody: some View {
        let nodes = store.orderedHostNodes()

        return NavigationSplitView {
            List(selection: $store.selection) {
                if !store.relayURL.isEmpty, !store.relayConnected {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 7, height: 7)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(store.relayError == nil ? "Reconnecting to Relay…" : "Relay Offline")
                                .font(.footnote.weight(.medium))
                            if let err = store.relayError, !err.isEmpty {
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
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 4, trailing: 16))
                }

                if nodes.isEmpty {
                    ContentUnavailableView {
                        Label("No Machines", systemImage: "network")
                    } description: {
                        Text("Configure your self-hosted Relay server in Settings to connect.")
                    } actions: {
                        Button("Open Settings") {
                            triggerSettings()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } else {
                    ForEach(Array(nodes.enumerated()), id: \.element.nodeId) { index, node in
                        iOSNodeRows(node, gapAbove: index > 0)
                    }
                }
            }
            .listStyle(.plain)
            .environment(\.defaultMinListRowHeight, 36)
            .navigationTitle(Brand.name)
            .navigationBarTitleDisplayMode(.inline)
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 340)
            .refreshable {
                store.pokeConnectivity()
                await store.refreshSnapshotNow()
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { triggerSettings() } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }
                ToolbarItem(placement: .principal) {
                    ViewThatFits(in: .horizontal) {
                        BrandLockup(height: 34, showsMark: false).padding(.horizontal, 8)
                        BrandLockup(height: 28, showsMark: false).padding(.horizontal, 8)
                        BrandLockup(height: 22, showsMark: false, showsProduct: false)
                    }
                    .accessibilityIdentifier("sidebar.logo")
                }
            }
        } detail: {
            if let sel = store.selection {
                iOSTerminalDetail(sel: sel)
            } else {
                emptyDetailView
                    .navigationTitle(Brand.name)
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
    }

    @ViewBuilder
    private func iOSTerminalDetail(sel: WindowSelection) -> some View {
        let node = store.nodes.first(where: { $0.nodeId == sel.nodeId })
        let win = store.selectedWindow()
        let title = win.map(displayTitle(for:)) ?? "Terminal"
        let branch = win.flatMap(sidebarBranch(for:))
        let dotState = win.map(sidebarDotState(for:)) ?? .idle
        let isPinned = win?.labels[LabelKey.pinned] == "true"
        let session = (activeSession?.nodeId == sel.nodeId && activeSession?.windowId == sel.windowId)
            ? activeSession
            : registry.currentSession(for: sel)

        VStack(spacing: 0) {
            if let node, !node.connected {
                HStack(spacing: 8) {
                    Circle().fill(Color.orange).frame(width: 7, height: 7)
                    Text("\(node.displayName) is \(node.online ? "reconnecting…" : "disconnected")")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("Reconnect") {
                        store.reloadNode(node.nodeId)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(.bar)
                Divider()
            }

            if let session {
                NyaTerminalSurface(
                    session: session,
                    showComposeBar: store.preferences.showIOSComposeBar,
                    onToggleComposeBar: {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            store.preferences.showIOSComposeBar.toggle()
                        }
                    },
                    onCloseWindow: {
                        registry.detachAndRemove(sel)
                        Task { try? await store.closeWindow(nodeId: sel.nodeId, windowId: sel.windowId) }
                    },
                    onNewWindow: {
                        createWindowUsingActiveViewport(
                            on: sel.nodeId,
                            cwd: win.flatMap(normalizedDirectoryKey(for:))
                        )
                    }
                )
                .id(sel)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ZStack {
                    NyaTheme.terminalBackground.ignoresSafeArea()
                    ProgressView()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(NyaTheme.terminalBackground.ignoresSafeArea(.container, edges: .bottom))
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .task(id: sel) {
            if activeSession?.nodeId != sel.nodeId || activeSession?.windowId != sel.windowId {
                syncActiveSession(for: sel)
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Menu {
                    Section {
                        if let path = compactDisplayPath(win?.cwd) {
                            Text(path)
                        }
                        if let node {
                            let carrier = node.activeCarrier.map(humanCarrier) ?? (node.online ? "Connecting…" : "Offline")
                            if let session, session.remoteCols > 0, session.remoteRows > 0 {
                                Text("\(node.displayName) · \(carrier) · \(session.remoteCols)×\(session.remoteRows)")
                            } else {
                                Text("\(node.displayName) · \(carrier)")
                            }
                        }
                    }

                    if let win {
                        Button {
                            labelEditorTarget = .window(win)
                        } label: {
                            Label("Rename / Edit Labels…", systemImage: "tag")
                        }
                        Button {
                            let next = isPinned ? "false" : "true"
                            Task {
                                try? await store.patchWindowLabels(
                                    nodeId: win.nodeId,
                                    windowId: win.windowId,
                                    set: [LabelKey.pinned: next]
                                )
                            }
                        } label: {
                            Label(isPinned ? "Unpin Window" : "Pin Window", systemImage: isPinned ? "pin.slash" : "pin")
                        }
                    }

                    if let session {
                        Button {
                            session.takeSizeControl()
                        } label: {
                            Label("Fit This Screen", systemImage: "arrow.up.left.and.arrow.down.right")
                        }
                    }

                    if node?.connected == true {
                        Button {
                            createWindowUsingActiveViewport(
                                on: sel.nodeId,
                                cwd: win.flatMap(normalizedDirectoryKey(for:))
                            )
                        } label: {
                            Label("New Window in Directory", systemImage: "plus.square.on.square")
                        }
                        Button {
                            openDirectoryInFiles(nodeId: sel.nodeId, path: win?.cwd ?? "~")
                        } label: {
                            Label("Show Files", systemImage: "folder")
                        }
                    }

                    Divider()

                    Button(role: .destructive) {
                        registry.detachAndRemove(sel)
                        Task { try? await store.closeWindow(nodeId: sel.nodeId, windowId: sel.windowId) }
                    } label: {
                        Label("Close Window", systemImage: "xmark.circle")
                    }
                } label: {
                    VStack(spacing: 1) {
                        HStack(spacing: 5) {
                            if dotState != .idle {
                                Circle()
                                    .fill(sidebarDotColor(for: dotState))
                                    .frame(width: 7, height: 7)
                            }
                            Text(title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        if let node {
                            if !node.connected {
                                Text("\(node.displayName) · \(node.online ? "Reconnecting…" : "Offline")")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                    .lineLimit(1)
                            } else if let branch {
                                Text("\(node.displayName) · \(branch)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            } else {
                                Text(node.displayName)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    openDirectoryInFiles(
                        nodeId: sel.nodeId,
                        path: win?.cwd ?? "~"
                    )
                } label: {
                    Image(systemName: "folder")
                }
                .accessibilityLabel("Files")

                Menu {
                    Button {
                        store.showQuickSwitcher = true
                    } label: {
                        Label("Go Anywhere…", systemImage: "magnifyingglass")
                    }

                    if node?.connected == true {
                        Button {
                            createWindowUsingActiveViewport(on: sel.nodeId)
                        } label: {
                            Label("New Window", systemImage: "plus")
                        }
                    }

                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            store.preferences.showIOSComposeBar.toggle()
                        }
                    } label: {
                        Label(
                            store.preferences.showIOSComposeBar ? "Hide Compose Bar" : "Show Compose Bar",
                            systemImage: store.preferences.showIOSComposeBar ? "rectangle.bottomthird.inset.filled" : "text.bubble"
                        )
                    }

                    Divider()

                    Menu {
                        Button {
                            store.preferences.changeFontSize(by: 1)
                        } label: {
                            Label("Larger Text", systemImage: "textformat.size.larger")
                        }
                        Button {
                            store.preferences.changeFontSize(by: -1)
                        } label: {
                            Label("Smaller Text", systemImage: "textformat.size.smaller")
                        }
                        Button {
                            store.preferences.resetFontSize()
                        } label: {
                            Label("Reset to Default", systemImage: "arrow.counterclockwise")
                        }
                    } label: {
                        Label("Text Size (\(Int(store.preferences.fontSize)) pt)", systemImage: "textformat.size")
                    }

                    if let session {
                        Button {
                            session.takeSizeControl()
                        } label: {
                            Label("Fit This Screen", systemImage: "arrow.up.left.and.arrow.down.right")
                        }
                    }

                    if let node {
                        Button {
                            store.reloadNode(node.nodeId)
                        } label: {
                            Label("Reload \(node.displayName)", systemImage: "arrow.clockwise")
                        }
                    }

                    Divider()

                    Button {
                        triggerSettings()
                    } label: {
                        Label("Settings…", systemImage: "gearshape")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("More Actions")
            }
        }
    }

    @ViewBuilder
    private func iOSNodeRows(_ node: CoreNodeInfo, gapAbove: Bool) -> some View {
        let wins = store.orderedWindows(for: node)
        let expanded = store.isExpanded(node.nodeId)
        let isRemoteHost = node.isHost
        let upgrading = store.isNodeUpgrading(node)
        let outdated = store.isNodeOutdated(node)
        let upgradeMsg = store.nodeUpgradeMessages[node.nodeId]

        HStack(spacing: 4) {
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 28)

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
                    createWindowUsingActiveViewport(on: node.nodeId)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("New Window on \(node.displayName)")
            }

            iOSMachineStatusDot(node: node)
        }
        .padding(.vertical, 1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.snappy) {
                store.toggleExpanded(node.nodeId)
            }
        }
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: gapAbove ? 12 : 4, leading: 12, bottom: 3, trailing: 16))
        .contextMenu {
            if node.connected {
                Button {
                    createWindowUsingActiveViewport(on: node.nodeId)
                } label: {
                    Label("New Window", systemImage: "plus")
                }
                Button {
                    openDirectoryInFiles(nodeId: node.nodeId, path: "~")
                } label: {
                    Label("Show Files", systemImage: "folder")
                }
            }
            if isRemoteHost && node.connected {
                if upgrading {
                    Button(role: .destructive) {
                        Task { await store.cancelRemoteNodeUpgrade(node.nodeId) }
                    } label: {
                        Label("Cancel Upgrade", systemImage: "xmark.circle")
                    }
                } else {
                    Menu("Upgrade Daemon") {
                        Button("Pull from GitHub Releases") {
                            Task { await store.upgradeRemoteNodePull(node.nodeId) }
                        }
                        Button("Push from This Device (E2EE)") {
                            Task { await store.upgradeRemoteNodePush(node.nodeId) }
                        }
                        Divider()
                        Button("Force Reinstall (Pull)") {
                            Task { await store.upgradeRemoteNodePull(node.nodeId, force: true) }
                        }
                    }
                }
            }
            Button {
                store.reloadNode(node.nodeId)
            } label: {
                Label("Reload", systemImage: "arrow.clockwise")
            }
            Divider()
            Button {
                labelEditorTarget = .node(node)
            } label: {
                Label("Edit Labels…", systemImage: "tag")
            }
        }

        if let upgradeMsg, !upgradeMsg.isEmpty {
            HStack(spacing: 6) {
                if upgrading {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: upgradeMsg.hasPrefix("Failed") ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(upgradeMsg.hasPrefix("Failed") ? Color.red : Color.green)
                }
                Text(upgradeMsg)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                if !upgrading {
                    Button {
                        store.clearNodeUpgradeMessage(node.nodeId)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(.leading, 24)
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 16))
        }

        if expanded {
            if wins.isEmpty {
                if node.connected {
                    Button {
                        createWindowUsingActiveViewport(on: node.nodeId)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .medium))
                            Text("New Window")
                                .font(.callout)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.leading, 24)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 3, leading: 12, bottom: 3, trailing: 16))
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
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 3, leading: 12, bottom: 3, trailing: 16))
                }
            } else {
                let entries = store.sidebarDirectoryEntries(for: node, filteredWindows: wins)
                ForEach(entries) { entry in
                    switch entry {
                    case .single(let win):
                        iOSWindowRow(node: node, win: win, groupedUnderDirectory: false)
                    case .directoryGroup(let groupId, let dirPath, let displayName, let groupWins):
                        let dirExpanded = store.isDirectoryExpanded(groupId)
                        HStack(spacing: 5) {
                            Image(systemName: dirExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .frame(width: 14, height: 22)
                            Image(systemName: "folder")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                            Text(displayName)
                                .font(.callout.weight(.medium))
                                .foregroundStyle(Color.primary.opacity(0.88))
                                .lineLimit(1)
                            Text("\(groupWins.count)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                            Spacer(minLength: 4)
                            if !dirExpanded, let dot = highestPriorityDotState(in: groupWins) {
                                Circle()
                                    .fill(sidebarDotColor(for: dot))
                                    .frame(width: 6.5, height: 6.5)
                            }
                            if node.connected {
                                Button {
                                    createWindowUsingActiveViewport(on: node.nodeId, cwd: dirPath)
                                } label: {
                                    Image(systemName: "plus")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 24, height: 24)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("New Window in \(displayName)")
                            }
                        }
                        .padding(.leading, 24)
                        .padding(.vertical, 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(.snappy) {
                                store.toggleDirectoryExpanded(groupId)
                            }
                        }
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 3, leading: 12, bottom: 3, trailing: 16))
                        .contextMenu {
                            if node.connected {
                                Button {
                                    createWindowUsingActiveViewport(on: node.nodeId, cwd: dirPath)
                                } label: {
                                    Label("New Window in \(displayName)", systemImage: "plus")
                                }
                                Button {
                                    openDirectoryInFiles(nodeId: node.nodeId, path: dirPath)
                                } label: {
                                    Label("Show Files", systemImage: "folder")
                                }
                            }
                        }

                        if dirExpanded {
                            ForEach(groupWins, id: \.windowId) { win in
                                iOSWindowRow(node: node, win: win, groupedUnderDirectory: true)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func iOSMachineStatusDot(node: CoreNodeInfo) -> some View {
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

    @ViewBuilder
    private func iOSWindowRow(
        node: CoreNodeInfo,
        win: CoreWindowInfo,
        groupedUnderDirectory: Bool
    ) -> some View {
        let sel = WindowSelection(nodeId: node.nodeId, windowId: win.windowId)
        let lines = sidebarWindowLines(for: win, groupedUnderDirectory: groupedUnderDirectory)
        let isPinned = win.labels[LabelKey.pinned] == "true"
        let isSelected = store.selection == sel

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
        .padding(.leading, groupedUnderDirectory ? 40 : 24)
        .padding(.vertical, 1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .opacity(win.exited ? 0.55 : (node.connected ? 1.0 : 0.6))
        .hoverEffect(.highlight)
        .tag(sel)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 3, leading: 12, bottom: 3, trailing: 16))
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                registry.detachAndRemove(sel)
                Task { try? await store.closeWindow(nodeId: node.nodeId, windowId: win.windowId) }
            } label: {
                Label("Close", systemImage: "xmark.circle")
            }
            Button {
                labelEditorTarget = .window(win)
            } label: {
                Label("Rename", systemImage: "tag")
            }
            .tint(.blue)
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                let next = isPinned ? "false" : "true"
                Task {
                    try? await store.patchWindowLabels(
                        nodeId: node.nodeId,
                        windowId: win.windowId,
                        set: [LabelKey.pinned: next]
                    )
                }
            } label: {
                Label(isPinned ? "Unpin" : "Pin", systemImage: isPinned ? "pin.slash" : "pin")
            }
            .tint(.orange)
            if node.connected {
                Button {
                    openDirectoryInFiles(nodeId: node.nodeId, path: win.cwd ?? "~")
                } label: {
                    Label("Files", systemImage: "folder")
                }
                .tint(.indigo)
            }
        }
        .contextMenu {
            Button {
                labelEditorTarget = .window(win)
            } label: {
                Label("Rename / Edit Labels…", systemImage: "tag")
            }
            Button {
                let next = isPinned ? "false" : "true"
                Task {
                    try? await store.patchWindowLabels(
                        nodeId: node.nodeId,
                        windowId: win.windowId,
                        set: [LabelKey.pinned: next]
                    )
                }
            } label: {
                Label(isPinned ? "Unpin" : "Pin", systemImage: isPinned ? "pin.slash" : "pin")
            }
            if node.connected {
                Button {
                    openDirectoryInFiles(nodeId: node.nodeId, path: win.cwd ?? "~")
                } label: {
                    Label("Show Files", systemImage: "folder")
                }
                Button {
                    createWindowUsingActiveViewport(
                        on: node.nodeId,
                        cwd: normalizedDirectoryKey(for: win)
                    )
                } label: {
                    Label("New Window in Directory", systemImage: "plus.square.on.square")
                }
            }
            Divider()
            Button(role: .destructive) {
                registry.detachAndRemove(sel)
                Task { try? await store.closeWindow(nodeId: node.nodeId, windowId: win.windowId) }
            } label: {
                Label("Close Window", systemImage: "xmark.circle")
            }
        }
    }
    #endif

    // MARK: - Shared Helpers

    private var emptyDetailView: some View {
        VStack(spacing: 14) {
            Image(systemName: "terminal")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.tertiary)
            Text("No Terminal Selected")
                .font(.headline)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                if let node = store.orderedHostNodes().first(where: { $0.connected }) {
                    Button("New Window") {
                        createWindowUsingActiveViewport(on: node.nodeId)
                    }
                    .buttonStyle(.borderedProminent)
                }
                if store.relayURL.isEmpty {
                    Button("Configure Relay…") {
                        triggerSettings()
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func windowTooltip(_ win: CoreWindowInfo) -> String {
        var parts: [String] = []
        let stateText: String = {
            switch sidebarDotState(for: win) {
            case .error: return "Error"
            case .waiting:
                if let kind = win.agent.blockedKind { return "Waiting (\(kind))" }
                return "Waiting"
            case .done: return "Done"
            case .working:
                if let pct = win.agent.progress ?? win.progressPercent {
                    return "Working (\(pct)%)"
                }
                return "Working"
            case .idle: return "Idle"
            }
        }()
        if let app = win.agent.agentName?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
            parts.append("\(app) · \(stateText)")
        } else if sidebarDotState(for: win) != .idle {
            parts.append(stateText)
        }
        if let summary = win.agent.summary?.trimmingCharacters(in: .whitespacesAndNewlines),
           !summary.isEmpty,
           summary != win.agent.title {
            parts.append(summary)
        }
        if let path = compactDisplayPath(win.cwd) {
            if let branch = sidebarBranch(for: win) {
                parts.append("\(path) (\(branch))")
            } else {
                parts.append(path)
            }
        }
        return parts.isEmpty ? displayTitle(for: win) : parts.joined(separator: "\n")
    }

    private func humanCarrier(_ carrier: String) -> String {
        switch carrier {
        case "direct-tcp": return "Direct"
        case "relay-wss": return "Relay (WSS)"
        default: return carrier
        }
    }

    private func machineTooltip(_ node: CoreNodeInfo) -> String {
        var parts: [String] = [node.displayName]
        if let ver = node.version, !ver.isEmpty {
            let norm = FleetStore.normalizeVersion(ver)
            if store.isNodeOutdated(node), let rec = store.recommendedDaemonVersion {
                parts.append("v\(norm) → v\(rec) available")
            } else {
                parts.append("v\(norm)")
            }
        }
        if let carrier = node.activeCarrier {
            parts.append("Connected (\(humanCarrier(carrier)))")
        } else {
            parts.append(node.online ? "Connecting…" : "Offline")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Isolated Sidebar Row Subviews (Zero Whole-Tree Re-Renders on Hover)

#if os(macOS)
private struct MacMachineRowView: View {
    let node: CoreNodeInfo
    let isExpanded: Bool
    let rolledUpAgent: Color?
    let isOutdated: Bool
    let isUpgrading: Bool
    let tooltip: String
    let hoverState: SidebarHoverState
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
        let isHovered = hoverState.hoveredId == rowKey

        HStack(spacing: 6) {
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
        .padding(.vertical, 1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggleExpand)
        .listRowBackground(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.06) : Color.clear)
                .padding(.horizontal, 10)
                .animation(.easeOut(duration: 0.12), value: isHovered)
        )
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
    let connected: Bool
    let rolledUpDot: Color?
    let hoverState: SidebarHoverState
    let onToggleExpand: () -> Void
    let onNewWindowInDir: () -> Void
    let onShowFilesInDir: () -> Void

    var body: some View {
        let isHovered = hoverState.hoveredId == groupId

        HStack(spacing: 5) {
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
        .padding(.vertical, 1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggleExpand)
        .listRowBackground(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.06) : Color.clear)
                .padding(.horizontal, 10)
                .animation(.easeOut(duration: 0.12), value: isHovered)
        )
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
    let onSelect: () -> Void
    let onRename: () -> Void
    let onTogglePin: () -> Void
    let onShowFiles: () -> Void
    let onNewWindowInDir: () -> Void
    let onClose: () -> Void

    private var rowKey: String { "win:\(node.nodeId):\(win.windowId)" }

    var body: some View {
        let isHovered = hoverState.hoveredId == rowKey
        let isPinned = win.labels[LabelKey.pinned] == "true"
        let rowOpacity: Double = win.exited ? 0.50 : (node.connected ? 1.0 : 0.55)

        VStack(alignment: .leading, spacing: 1.5) {
            if let dirLine = lines.directoryLine {
                // Single window in directory:
                // Line 1: [state dot] Directory name
                // Line 2 (optional): Git branch
                // Line 3: Conversation title (or terminal name)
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
                // Grouped under parent directory level (has branch):
                // Line 1: [state dot] Git branch
                // Line 2 (only if agent running): Conversation title (or terminal name)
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
                // Grouped under parent directory level (no branch, agent running):
                // Line 1: [state dot] Conversation title (or terminal name)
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
        .padding(.leading, groupedUnderDirectory ? -10 : -12)
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .opacity(rowOpacity)
        .listRowBackground(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(isSelected ? 0.11 : (isHovered ? 0.06 : 0)))
                .padding(.horizontal, 10)
                .animation(.easeOut(duration: 0.12), value: isHovered)
        )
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

// MARK: - Original NyaTerminal Chromeless Floating macOS Toolbar (No Sidebar Toggle Button)

private struct ChromelessMacToolbar<MoreMenu: View>: ViewModifier {
    let showFilesToggle: Bool
    let filesOpen: Bool
    let toggleFiles: () -> Void
    @ViewBuilder let moreMenu: () -> MoreMenu

    func body(content: Content) -> some View {
        let base = content
            .toolbarBackground(NyaTheme.terminalBackground, for: .windowToolbar)
            .toolbarBackground(.hidden, for: .windowToolbar)

        if #available(macOS 26.0, *) {
            base
                .toolbar(removing: .title)
                .toolbar {
                    ToolbarSpacer(.flexible)

                    ToolbarItemGroup(placement: .primaryAction) {
                        if showFilesToggle {
                            Button(action: toggleFiles) {
                                Image(systemName: filesOpen ? "folder.fill" : "folder")
                            }
                            .help(filesOpen ? "Hide Files (⌥⌘F)" : "Show Files (⌥⌘F)")
                            .focusEffectDisabled()
                        }
                        moreMenu()
                    }
                }
        } else if #available(macOS 15.0, *) {
            base
                .toolbar(removing: .title)
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        if showFilesToggle {
                            Button(action: toggleFiles) {
                                Image(systemName: filesOpen ? "folder.fill" : "folder")
                            }
                            .help(filesOpen ? "Hide Files (⌥⌘F)" : "Show Files (⌥⌘F)")
                            .focusEffectDisabled()
                        }
                        moreMenu()
                    }
                }
        } else {
            base
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        if showFilesToggle {
                            Button(action: toggleFiles) {
                                Image(systemName: filesOpen ? "folder.fill" : "folder")
                            }
                            .help(filesOpen ? "Hide Files (⌥⌘F)" : "Show Files (⌥⌘F)")
                            .focusEffectDisabled()
                        }
                        moreMenu()
                    }
                }
        }
    }
}
#endif

// MARK: - Cross-Platform Sidebar State Dot Color & Progress Indicator (OSC 9;4 & OSC 7501)

private func sidebarDotColor(for state: SidebarAgentDotState) -> Color {
    switch state {
    case .error: return .red
    case .waiting: return .orange
    case .done: return .green
    case .working: return .blue
    case .idle: return .secondary.opacity(0.38)
    }
}

private struct SidebarProgressSpec {
    let percent: Int?
    let color: Color
    let indeterminate: Bool
}

private func sidebarProgressSpec(for win: CoreWindowInfo) -> SidebarProgressSpec? {
    // Prefer explicit OSC 9;4 terminal progress when present; otherwise reflect OSC 7501 progress.
    if let state = win.progressState {
        let color: Color = switch state {
        case "error": .red
        case "paused": .orange
        default: .blue
        }
        return SidebarProgressSpec(
            percent: win.progressPercent.map(Int.init),
            color: color,
            indeterminate: state == "indeterminate"
        )
    }
    if let pct = win.agent.progress {
        let color: Color = win.agent.status == "waiting" ? .orange : .blue
        return SidebarProgressSpec(percent: Int(pct), color: color, indeterminate: false)
    }
    return nil
}

private struct SidebarMicroProgressBar: View {
    let spec: SidebarProgressSpec

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(spec.color.opacity(0.18))
                if spec.indeterminate {
                    Capsule()
                        .fill(spec.color.opacity(0.85))
                        .frame(width: max(geo.size.width * 0.35, 16))
                } else {
                    let frac = CGFloat(min(max(spec.percent ?? 0, 0), 100)) / 100.0
                    Capsule()
                        .fill(spec.color)
                        .frame(width: max(geo.size.width * frac, 2))
                }
            }
        }
        .frame(height: 2.5)
    }
}

// MARK: - Universal Labels & Rename Sheet

private enum LabelEditTarget: Identifiable {
    case node(CoreNodeInfo)
    case window(CoreWindowInfo)

    var id: String {
        switch self {
        case .node(let n): return "node:\(n.nodeId)"
        case .window(let w): return "win:\(w.nodeId):\(w.windowId)"
        }
    }

    var isWindow: Bool {
        if case .window = self { return true }
        return false
    }
}

private struct LabelEditorSheet: View {
    let store: FleetStore
    let target: LabelEditTarget
    @Environment(\.dismiss) private var dismiss

    @State private var customName: String
    @State private var groupName: String
    @State private var orderKey: String
    @State private var customKV: String
    private let initialCustomKeys: Set<String>
    @FocusState private var primaryFieldFocused: Bool

    init(store: FleetStore, target: LabelEditTarget) {
        self.store = store
        self.target = target
        let labels: [String: String]
        switch target {
        case .node(let n): labels = n.labels
        case .window(let w): labels = w.labels
        }
        _customName = State(initialValue: labels[LabelKey.name] ?? "")
        _groupName = State(initialValue: labels[LabelKey.group] ?? "")
        _orderKey = State(initialValue: labels[LabelKey.order] ?? "")
        let reserved: Set<String> = [
            LabelKey.name,
            LabelKey.group,
            LabelKey.order,
            LabelKey.pinned,
            LabelKey.gitBranch,
            LabelKey.agentTitle,
        ]
        let extraEntries = labels.filter { !reserved.contains($0.key) }
        self.initialCustomKeys = Set(extraEntries.keys)
        let extra = extraEntries
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "\n")
        _customKV = State(initialValue: extra)
    }

    var body: some View {
        NavigationStack {
            Form {
                if target.isWindow {
                    Section("Name") {
                        TextField("Custom name (blank uses shell title)", text: $customName)
                            .focused($primaryFieldFocused)
                            .onSubmit { save() }
                    }
                }
                Section("Labels") {
                    TextField("Group (optional)", text: $groupName)
                        .focused($primaryFieldFocused, equals: !target.isWindow)
                        .onSubmit { save() }
                    TextField("Sort order (optional)", text: $orderKey)
                        .onSubmit { save() }
                }
                Section("Custom Metadata (key=value)") {
                    TextEditor(text: $customKV)
                        .font(.caption.monospaced())
                        .frame(minHeight: 80)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(target.isWindow ? "Rename Window" : "Edit Machine")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .keyboardShortcut(.return, modifiers: .command)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 320)
        #endif
        .onAppear {
            primaryFieldFocused = true
        }
    }

    private func save() {
        var setMap: [String: String] = [:]
        var removeList: [String] = []

        if target.isWindow {
            let n = customName.trimmingCharacters(in: .whitespacesAndNewlines)
            if n.isEmpty { removeList.append(LabelKey.name) } else { setMap[LabelKey.name] = n }
        }

        let g = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
        if g.isEmpty { removeList.append(LabelKey.group) } else { setMap[LabelKey.group] = g }

        let o = orderKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if o.isEmpty { removeList.append(LabelKey.order) } else { setMap[LabelKey.order] = o }

        let reserved: Set<String> = [
            LabelKey.name,
            LabelKey.group,
            LabelKey.order,
            LabelKey.pinned,
            LabelKey.gitBranch,
            LabelKey.agentTitle,
        ]
        var nextCustomKeys: Set<String> = []
        for line in customKV.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let eq = t.firstIndex(of: "=") {
                let k = String(t[..<eq]).trimmingCharacters(in: .whitespaces)
                let v = String(t[t.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                if !k.isEmpty && !reserved.contains(k) {
                    setMap[k] = v
                    nextCustomKeys.insert(k)
                }
            }
        }
        for deletedKey in initialCustomKeys.subtracting(nextCustomKeys) {
            removeList.append(deletedKey)
        }

        Task {
            switch target {
            case .node(let n):
                try? await store.patchNodeLabels(nodeId: n.nodeId, set: setMap, remove: removeList)
            case .window(let w):
                try? await store.patchWindowLabels(
                    nodeId: w.nodeId,
                    windowId: w.windowId,
                    set: setMap,
                    remove: removeList
                )
            }
            await MainActor.run { dismiss() }
        }
    }
}

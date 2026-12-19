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
    @State private var iOSSearchQuery: String = ""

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
            return
        }
        let sess = registry.session(for: sel, store: store) { path, line in
            store.fileJump = FileJumpRequest(nodeId: sel.nodeId, path: path, line: line)
        }
        activeSession = sess
    }

    private func wireFileModelCallbacks(_ model: FileBrowserModel) {
        model.onRequestPreview = { [previewCoordinator] nodeId, siblings, row in
            previewCoordinator.open(nodeId: nodeId, siblings: siblings, selected: row)
        }
        model.onSelectionChangedForPreview = { [previewCoordinator] nodeId, siblings, row in
            previewCoordinator.followSelectionIfVisible(nodeId: nodeId, siblings: siblings, selected: row)
        }
        model.onInsertPathsInTerminal = { [registry, store] paths in
            guard let sel = store.selection, let sess = registry.currentSession(for: sel) else { return }
            let escaped = paths.map(shellQuotePath).joined(separator: " ")
            sess.sendRawText(escaped)
            #if os(macOS)
            sess.focusTerminal()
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
        showIOSFilesSheet = true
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
            NavigationStack {
                SettingsWindowView(store: store)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showSettingsSheet = false }
                                .keyboardShortcut(.cancelAction)
                        }
                    }
            }
        }
        .sheet(isPresented: $store.showQuickSwitcher) {
            QuickSwitcherView(
                store: store,
                onOpenSettings: { triggerSettings() },
                onDismiss: { store.showQuickSwitcher = false }
            )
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
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { showIOSFilesSheet = false }
                            }
                        }
                }
            }
            .sheet(isPresented: $previewCoordinator.isPresented) {
                UnifiedPreviewView(
                    session: previewCoordinator.session,
                    onClose: { previewCoordinator.close() }
                )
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
            } else {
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
                    Task { _ = try? await store.createWindow(on: node.nodeId) }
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
        let nodes = store.orderedNodes()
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
                                    Task { _ = try? await store.createWindow(on: node.nodeId) }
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
                                ForEach(wins, id: \.windowId) { win in
                                    let sel = WindowSelection(nodeId: node.nodeId, windowId: win.windowId)
                                    MacWindowRowView(
                                        node: node,
                                        win: win,
                                        isSelected: store.selection == sel,
                                        detail: secondaryDetailText(for: win),
                                        hoverState: hoverState,
                                        onSelect: {
                                            if store.selection == sel {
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
                                        onClose: {
                                            Task {
                                                registry.detachAndRemove(sel)
                                                try? await store.closeWindow(nodeId: node.nodeId, windowId: win.windowId)
                                            }
                                        }
                                    )
                                }
                            }
                        } label: {
                            MacMachineRowView(
                                node: node,
                                isExpanded: expanded,
                                rolledUpAgent: expanded ? nil : highestPriorityAgent(in: wins),
                                isOutdated: store.isNodeOutdated(node),
                                isUpgrading: store.isNodeUpgrading(node),
                                tooltip: machineTooltip(node),
                                hoverState: hoverState,
                                onToggleExpand: { store.toggleExpanded(node.nodeId) },
                                onNewWindow: {
                                    Task { _ = try? await store.createWindow(on: node.nodeId) }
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
                                onUpgradeLocal: {
                                    Task { try? await store.upgradeLocalDaemon() }
                                },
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
        for node in store.orderedNodes() {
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

    private func highestPriorityAgent(in wins: [CoreWindowInfo]) -> Color? {
        if wins.contains(where: { $0.agent.status == "error" }) { return .red }
        if wins.contains(where: { $0.agent.status == "waiting" }) { return .orange }
        if wins.contains(where: { $0.agent.status == "done" && $0.agent.unread }) { return .green }
        if wins.contains(where: { $0.agent.status == "working" || $0.progressState != nil }) { return .blue }
        return nil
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
                            Task { _ = try? await store.createWindow(on: sel.nodeId) }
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

    // MARK: - iOS Layout (NavigationSplitView)

    #if !os(macOS)
    private var iOSBody: some View {
        NavigationSplitView {
            List(selection: $store.selection) {
                ForEach(store.orderedNodes(), id: \.nodeId) { node in
                    iOSNodeBlock(node)
                }
            }
            .navigationTitle("NyaTerminal")
            .searchable(text: $iOSSearchQuery, prompt: "Filter machines & windows")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { triggerSettings() } label: {
                        Image(systemName: "gearshape")
                    }
                }
            }
        } detail: {
            if let sel = store.selection,
               let session = (activeSession?.nodeId == sel.nodeId && activeSession?.windowId == sel.windowId)
                ? activeSession
                : registry.currentSession(for: sel) {
                NyaTerminalSurface(
                    session: session,
                    onCloseWindow: {
                        registry.detachAndRemove(sel)
                        Task { try? await store.closeWindow(nodeId: sel.nodeId, windowId: sel.windowId) }
                    },
                    onNewWindow: {
                        Task { _ = try? await store.createWindow(on: sel.nodeId) }
                    }
                )
                .id(sel)
                .navigationTitle(store.selectedWindow().map(displayTitle(for:)) ?? "Terminal")
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        if let win = store.selectedWindow() {
                            Button {
                                labelEditorTarget = .window(win)
                            } label: {
                                Image(systemName: "tag")
                            }
                        }
                        Button {
                            openDirectoryInFiles(
                                nodeId: sel.nodeId,
                                path: store.selectedWindow()?.cwd ?? "~"
                            )
                        } label: {
                            Image(systemName: "folder")
                        }
                    }
                }
            } else {
                emptyDetailView
            }
        }
    }

    @ViewBuilder
    private func iOSNodeBlock(_ node: CoreNodeInfo) -> some View {
        let isLocal = node.nodeId == "local"
        let q = iOSSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let wins = store.orderedWindows(for: node).filter { w in
            q.isEmpty
                || node.displayName.lowercased().contains(q)
                || displayTitle(for: w).lowercased().contains(q)
                || (w.cwd ?? "").lowercased().contains(q)
        }

        if q.isEmpty || node.displayName.lowercased().contains(q) || !wins.isEmpty {
            let isRemoteHost = node.isHost && !isLocal
            let upgrading = store.isNodeUpgrading(node)
            let outdated = store.isNodeOutdated(node)

            HStack(spacing: 8) {
                if isLocal {
                    Image(systemName: "laptopcomputer")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(node.displayName).font(.subheadline.weight(.semibold))
                if let ver = node.version, !ver.isEmpty, isRemoteHost {
                    Text("v\(FleetStore.normalizeVersion(ver))")
                        .font(.caption2.monospaced())
                        .foregroundStyle(outdated ? .orange : .secondary)
                }
                Spacer()
                if upgrading {
                    ProgressView().controlSize(.mini)
                } else if outdated {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Circle()
                    .fill(node.connected ? Color.green : (node.online ? Color.orange : Color.gray.opacity(0.4)))
                    .frame(width: 7, height: 7)
                if node.connected {
                    Button {
                        Task { _ = try? await store.createWindow(on: node.nodeId) }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(.borderless)
                }
            }
            .contextMenu {
                if node.connected {
                    Button("New Window") {
                        Task { _ = try? await store.createWindow(on: node.nodeId) }
                    }
                }
                if isRemoteHost && node.connected {
                    if upgrading {
                        Button("Cancel Upgrade", role: .destructive) {
                            Task { await store.cancelRemoteNodeUpgrade(node.nodeId) }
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
                Button("Reload") {
                    store.reloadNode(node.nodeId)
                }
            }

            ForEach(wins, id: \.windowId) { win in
                let sel = WindowSelection(nodeId: node.nodeId, windowId: win.windowId)
                VStack(alignment: .leading, spacing: 3) {
                    Text(displayTitle(for: win)).font(.callout).lineLimit(1)
                    if let detail = secondaryDetailText(for: win) {
                        Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if let bar = sidebarProgressSpec(for: win) {
                        SidebarMicroProgressBar(spec: bar)
                    }
                }
                .padding(.leading, 14)
                .tag(sel)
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
                if let node = store.orderedNodes().first(where: { $0.connected }) {
                    Button("New Window") {
                        Task { _ = try? await store.createWindow(on: node.nodeId) }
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

    private func secondaryDetailText(for win: CoreWindowInfo) -> String? {
        switch store.preferences.sidebarDetail {
        case .agent:
            let hasAgent = win.agent.status != "idle"
                || (win.agent.agentName?.isEmpty == false)
                || (win.agent.summary?.isEmpty == false)
            if hasAgent {
                let name = win.agent.agentName?.trimmingCharacters(in: .whitespacesAndNewlines)
                let summary = win.agent.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
                let statusLabel: String = {
                    if win.agent.status == "waiting", let kind = win.agent.blockedKind {
                        switch kind {
                        case "permission": return "permission"
                        case "question": return "question"
                        case "auth": return "auth"
                        default: return "waiting"
                        }
                    }
                    if let pct = win.agent.progress {
                        return "\(win.agent.status) \(pct)%"
                    }
                    return win.agent.status
                }()

                let detailBody: String = {
                    if let summary, !summary.isEmpty {
                        if win.agent.status == "waiting", let kind = win.agent.blockedKind {
                            return "\(kind.capitalized): \(summary)"
                        }
                        if let pct = win.agent.progress {
                            return "\(summary) (\(pct)%)"
                        }
                        return summary
                    }
                    return statusLabel
                }()

                if let name, !name.isEmpty {
                    return "\(name) · \(detailBody)"
                }
                return detailBody
            }
            if let pState = win.progressState {
                switch pState {
                case "error":
                    return win.progressPercent.map { "Error · \($0)%" } ?? "Error"
                case "paused":
                    return win.progressPercent.map { "Paused · \($0)%" } ?? "Paused"
                case "indeterminate":
                    return "Running…"
                default:
                    return win.progressPercent.map { "Progress · \($0)%" } ?? "Running…"
                }
            }
            return nil
        case .cwd:
            return compactDisplayPath(win.cwd) ?? win.foregroundProcess
        case .process:
            return win.foregroundProcess ?? compactDisplayPath(win.cwd)
        case .none:
            return nil
        }
    }

    private func humanCarrier(_ carrier: String) -> String {
        switch carrier {
        case "local-unix": return "Local"
        case "direct-tcp": return "Direct"
        case "relay-wss": return "Relay (WSS)"
        default: return carrier
        }
    }

    private func machineTooltip(_ node: CoreNodeInfo) -> String {
        if node.nodeId == "local" {
            if let st = store.localDaemonStatus {
                return "\(node.displayName) · Local Mac (v\(st.version) · gen \(st.generation))"
            }
            return "\(node.displayName) · Local Mac"
        }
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
    let onUpgradeLocal: () -> Void
    let onUpgradePull: (Bool) -> Void
    let onUpgradePush: (Bool) -> Void
    let onUpgradePushFile: () -> Void
    let onCancelUpgrade: () -> Void

    private var rowKey: String { "node:\(node.nodeId)" }

    var body: some View {
        let isLocal = node.nodeId == "local"
        let isRemoteHost = node.isHost && !isLocal
        let isHovered = hoverState.hoveredId == rowKey

        HStack(spacing: 6) {
            if isLocal {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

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
            if isLocal && node.connected {
                Divider()
                Button("Hot Upgrade Local Daemon", action: onUpgradeLocal)
            } else if isRemoteHost && node.connected {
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

private struct MacWindowRowView: View {
    let node: CoreNodeInfo
    let win: CoreWindowInfo
    let isSelected: Bool
    let detail: String?
    let hoverState: SidebarHoverState
    let onSelect: () -> Void
    let onRename: () -> Void
    let onTogglePin: () -> Void
    let onShowFiles: () -> Void
    let onClose: () -> Void

    private var rowKey: String { "win:\(node.nodeId):\(win.windowId)" }

    var body: some View {
        let isHovered = hoverState.hoveredId == rowKey
        let isPinned = win.labels[LabelKey.pinned] == "true"
        let rowOpacity: Double = win.exited ? 0.50 : (node.connected ? 1.0 : 0.55)

        VStack(alignment: .leading, spacing: -2) {
            HStack(spacing: 0) {
                windowLeadingIndicator(win.agent, pinned: isPinned)
                    .frame(width: 16, alignment: .leading)

                Text(displayTitle(for: win))
                    .font(.body)
                    .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.76))
                    .lineLimit(1)
            }

            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.leading, 16)
            }

            if let bar = sidebarProgressSpec(for: win) {
                SidebarMicroProgressBar(spec: bar)
                    .padding(.leading, 16)
                    .padding(.top, 3)
            }
        }
        .padding(.leading, -12)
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
        .contextMenu {
            Button("Rename…", action: onRename)
            Button(isPinned ? "Unpin" : "Pin", action: onTogglePin)
            Button("Show Files", action: onShowFiles)
            Divider()
            Button("Close Window", role: .destructive, action: onClose)
        }
    }

    @ViewBuilder
    private func windowLeadingIndicator(_ agent: CoreAgentInfo, pinned: Bool) -> some View {
        switch agent.status {
        case "error":
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(.red)
        case "working":
            Image(systemName: "circle.fill")
                .font(.system(size: 7, weight: .semibold))
                .foregroundStyle(.blue)
        case "waiting":
            Image(systemName: "circle.fill")
                .font(.system(size: 7, weight: .semibold))
                .foregroundStyle(.orange)
        case "done" where agent.unread:
            Image(systemName: "circle.fill")
                .font(.system(size: 7, weight: .semibold))
                .foregroundStyle(.green)
        default:
            if pinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 7.5))
                    .foregroundStyle(.tertiary)
            } else {
                Image(systemName: "circle")
                    .font(.system(size: 6.5, weight: .medium))
                    .foregroundStyle(.secondary.opacity(0.45))
            }
        }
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

// MARK: - Cross-Platform Sidebar Progress Indicator (OSC 9;4 & OSC 7501)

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
        let reserved: Set<String> = [LabelKey.name, LabelKey.group, LabelKey.order, LabelKey.pinned]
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

        let reserved: Set<String> = [LabelKey.name, LabelKey.group, LabelKey.order, LabelKey.pinned]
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

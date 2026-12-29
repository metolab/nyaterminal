import NyaAgentUI
import NyaCore
import NyaFilesUI
import NyaTerminalUI
import SwiftUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Tracks live `GhosttyWindowSession` instances across the app with a bounded LRU cache
/// (default 10 on macOS, 4 on iOS) so menu actions (Paste File/Image, Focus, Hot Upgrade
/// reattach) can interact directly with recent Metal terminal surfaces without keeping
/// unbounded background PTY streams attached indefinitely.
@MainActor
public final class AppSessionRegistry {
    #if os(iOS)
    public nonisolated static let defaultMaxCachedSessions: Int = 4
    #else
    public nonisolated static let defaultMaxCachedSessions: Int = 10
    #endif

    public let maxCachedSessions: Int
    public private(set) var sessions: [WindowSelection: GhosttyWindowSession] = [:]
    /// Cached session keys ordered from least-recently-used (`first`) to most-recently-used (`last`).
    public private(set) var lruOrder: [WindowSelection] = []
    /// Inactive cached sessions on a reconnected node that deferred reattach until switched to.
    public private(set) var pendingReattachSelections: Set<WindowSelection> = []
    /// Tracks whether the app scene is actively in the foreground (on iOS, `scenePhase == .active`).
    /// When `false`, every cached session is forced to `isActiveInUI = false`.
    public private(set) var isAppForeground: Bool = true

    private var activeSelection: WindowSelection?
    /// Preserves unsent compose-bar drafts when an inactive session is evicted by the LRU cap.
    private var savedComposeDrafts: [WindowSelection: String] = [:]
    /// Internal test hook fired immediately after a session is evicted and detached by the LRU cap.
    internal var onEvictSession: ((WindowSelection, GhosttyWindowSession) -> Void)?
    /// Internal test hook fired when a session triggers an immediate reattach.
    internal var onReattachSession: ((WindowSelection) -> Void)?

    public init(maxCachedSessions: Int = AppSessionRegistry.defaultMaxCachedSessions) {
        self.maxCachedSessions = max(1, maxCachedSessions)
    }

    public func session(
        for selection: WindowSelection,
        store: FleetStore,
        onOpenPath: @escaping (String, Int?) -> Void
    ) -> GhosttyWindowSession {
        if let existing = sessions[selection] {
            touch(selection)
            return existing
        }
        // Evict before allocating the new Ghostty surface so peak live streams & Metal surfaces
        // stay strictly <= `maxCachedSessions`.
        evictExcess(targetCount: maxCachedSessions - 1, protecting: selection)

        let created = GhosttyWindowSession(
            store: store,
            nodeId: selection.nodeId,
            windowId: selection.windowId,
            initiallyActiveInUI: isAppForeground && selection == activeSelection,
            onOpenPath: onOpenPath
        )
        if let savedDraft = savedComposeDrafts.removeValue(forKey: selection) {
            created.composeDraft = savedDraft
        }
        sessions[selection] = created
        touch(selection)
        return created
    }

    public func currentSession(for selection: WindowSelection?) -> GhosttyWindowSession? {
        guard let selection else { return nil }
        return sessions[selection]
    }

    public func setAppForeground(_ foreground: Bool) {
        guard isAppForeground != foreground else { return }
        isAppForeground = foreground
        applyActiveUIState()
        if foreground {
            flushPendingReattachForActiveSelection()
        }
    }

    public func setActiveSelection(_ activeSelection: WindowSelection?) {
        self.activeSelection = activeSelection
        if let activeSelection, sessions[activeSelection] != nil {
            touch(activeSelection)
        }
        applyActiveUIState()
        if isAppForeground {
            flushPendingReattachForActiveSelection()
        }
    }

    private func applyActiveUIState() {
        for (sel, sess) in sessions {
            sess.setActiveInUI(isAppForeground && sel == activeSelection)
        }
    }

    private func flushPendingReattachForActiveSelection() {
        guard let active = activeSelection,
              pendingReattachSelections.remove(active) != nil,
              let sess = sessions[active]
        else { return }
        sess.reattach()
        onReattachSession?(active)
    }

    public func activeViewportSize(for selection: WindowSelection?) -> (cols: UInt16, rows: UInt16)? {
        if let sel = selection, let size = sessions[sel]?.currentViewportSize {
            return size
        }
        for sel in lruOrder.reversed() {
            if let size = sessions[sel]?.currentViewportSize {
                return size
            }
        }
        return nil
    }

    public func detachAndRemove(_ selection: WindowSelection) {
        if activeSelection == selection {
            activeSelection = nil
        }
        pendingReattachSelections.remove(selection)
        lruOrder.removeAll { $0 == selection }
        savedComposeDrafts.removeValue(forKey: selection)
        sessions.removeValue(forKey: selection)?.prepareForEviction()
    }

    /// Reattaches the active visible session on `nodeId` immediately and marks all other cached
    /// sessions on `nodeId` as pending lazy reattach (executed when switched back to), avoiding
    /// reconnect storms after brief network blips or daemon restarts.
    public func reattachAll(onNode nodeId: String) {
        for sel in lruOrder.reversed() where sel.nodeId == nodeId {
            if isAppForeground && sel == activeSelection {
                pendingReattachSelections.remove(sel)
                sessions[sel]?.reattach()
                onReattachSession?(sel)
            } else {
                pendingReattachSelections.insert(sel)
            }
        }
    }

    /// Evicts all inactive cached sessions under system memory pressure (iOS memory warnings).
    public func handleMemoryWarning() {
        evictExcess(targetCount: activeSelection != nil ? 1 : 0, protecting: activeSelection)
    }

    public func pruneDeadSessions(validSelections: Set<WindowSelection>) {
        let stale = sessions.keys.filter { !validSelections.contains($0) }
        for sel in stale {
            if activeSelection == sel {
                activeSelection = nil
            }
            pendingReattachSelections.remove(sel)
            lruOrder.removeAll { $0 == sel }
            sessions.removeValue(forKey: sel)?.prepareForEviction()
        }
        pendingReattachSelections = pendingReattachSelections.filter { validSelections.contains($0) }
        savedComposeDrafts = savedComposeDrafts.filter { validSelections.contains($0.key) }
    }

    private func touch(_ selection: WindowSelection) {
        if lruOrder.last == selection {
            return
        }
        if let idx = lruOrder.firstIndex(of: selection) {
            lruOrder.remove(at: idx)
        }
        lruOrder.append(selection)
    }

    private func evictExcess(targetCount: Int, protecting protectedSelection: WindowSelection?) {
        // Pass 1: Evict least-recently-used non-active sessions first.
        while sessions.count > targetCount {
            guard let victimIdx = lruOrder.firstIndex(where: { sel in
                sel != protectedSelection && sel != activeSelection
            }) else {
                break
            }
            let victim = lruOrder.remove(at: victimIdx)
            evictSession(for: victim)
        }

        // Pass 2: If still over budget (e.g. `maxCachedSessions == 1` while switching from a
        // previously active session to `protectedSelection`), evict the oldest non-protected entry.
        while sessions.count > targetCount {
            guard let victimIdx = lruOrder.firstIndex(where: { $0 != protectedSelection }) else {
                break
            }
            let victim = lruOrder.remove(at: victimIdx)
            evictSession(for: victim)
        }
    }

    private func evictSession(for selection: WindowSelection) {
        if activeSelection == selection {
            activeSelection = nil
        }
        pendingReattachSelections.remove(selection)
        guard let evicted = sessions.removeValue(forKey: selection) else { return }
        if !evicted.composeDraft.isEmpty {
            savedComposeDrafts[selection] = evicted.composeDraft
        }
        evicted.prepareForEviction()
        onEvictSession?(selection, evicted)
    }
}

struct NewSessionLaunchTarget: Identifiable {
    let id = UUID()
    let nodeId: String?
    let cwd: String?
    let mode: SessionLaunchMode
}

public struct NyaRootView: View {
    @Bindable var store: FleetStore
    public let registry: AppSessionRegistry
    private let onOpenSettings: (() -> Void)?

    @State private var activeSession: GhosttyWindowSession?
    @State private var agentRegistry = AgentSessionRegistry()
    @State private var newSessionPrompt: NewSessionLaunchTarget?
    @State private var agentLaunchError: String?
    @State private var lastHandledUserSelectionRevision: UInt64 = 0
    @State private var fileWorkspace = FileWorkspaceStore()
    @State private var previewCoordinator: FilePreviewCoordinator
    @State private var showSettingsSheet: Bool = false
    @State private var showIOSFilesSheet: Bool = false
    #if !os(macOS)
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var iosCompactColumn: NavigationSplitViewColumn = .sidebar
    #endif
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

    #if !os(macOS)
    private var isIOSTerminalDetailVisible: Bool {
        (horizontalSizeClass != .compact) || (iosCompactColumn == .detail)
    }
    #endif

    private func syncActiveSession(for selection: WindowSelection?, claimControl: Bool = false) {
        guard let sel = selection else {
            activeSession = nil
            registry.setActiveSelection(nil)
            return
        }
        let sess = registry.session(for: sel, store: store) { path, line in
            store.fileJump = FileJumpRequest(nodeId: sel.nodeId, path: path, line: line)
        }
        activeSession = sess
        #if os(macOS)
        registry.setActiveSelection(sel)
        #else
        registry.setActiveSelection(isIOSTerminalDetailVisible ? sel : nil)
        #endif
        if claimControl, registry.isAppForeground {
            sess.claimControl()
        }
    }

    private func createWindowUsingActiveViewport(on nodeId: String, cwd: String? = nil) {
        let dims = registry.activeViewportSize(for: store.selection)
        let cols = dims?.cols ?? 100
        let rows = dims?.rows ?? 30
        Task { _ = try? await store.createWindow(on: nodeId, cwd: cwd, cols: cols, rows: rows) }
    }

    private func inheritedDirectoryForNewSession(on nodeId: String?) -> String? {
        guard let nodeId else { return nil }
        if let agent = store.selectedAgentSession(),
           agent.nodeId == nodeId {
            let trimmed = agent.cwd.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        if let win = store.selectedWindow(),
           win.nodeId == nodeId,
           let dir = normalizedDirectoryKey(for: win) {
            return dir
        }
        if store.filesShown,
           let activeFiles = fileWorkspace.activeModel,
           activeFiles.nodeId == nodeId {
            let trimmed = activeFiles.currentPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }

    private func presentNewSessionLauncher(
        on nodeId: String?,
        cwd: String?,
        preferredMode: SessionLaunchMode? = nil
    ) {
        let resolvedNodeId = nodeId
            ?? store.selectedNode()?.nodeId
            ?? store.orderedHostNodes().first(where: { $0.connected })?.nodeId
        let trimmedExplicit = cwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCwd = (trimmedExplicit?.isEmpty == false)
            ? trimmedExplicit
            : inheritedDirectoryForNewSession(on: resolvedNodeId)
        let mode = preferredMode ?? store.preferences.defaultSessionLaunchMode
        #if !os(macOS)
        SoftwareKeyboard.dismiss()
        #endif
        newSessionPrompt = NewSessionLaunchTarget(
            nodeId: resolvedNodeId,
            cwd: resolvedCwd,
            mode: mode
        )
    }

    private func launchNativeAgentSession(
        on nodeId: String,
        provider: AgentProviderKind,
        cwd: String?,
        model: String?,
        mode: String?,
        effort: String?
    ) {
        Task { @MainActor in
            do {
                let info = try await store.createAgentSession(
                    on: nodeId,
                    provider: provider,
                    cwd: cwd,
                    model: model,
                    mode: mode,
                    effort: effort
                )
                let sel = AgentSessionSelection(nodeId: nodeId, sessionId: info.sessionId)
                _ = agentRegistry.controller(for: sel, store: store, initialInfo: info)
                store.selectAgentSession(sel)
                #if !os(macOS)
                iosCompactColumn = .detail
                #endif
            } catch {
                agentLaunchError = error.nyaDisplayMessage
            }
        }
    }

    private func closeAgentSession(_ sel: AgentSessionSelection) {
        agentRegistry.detachAndRemove(sel, store: store)
        Task { try? await store.closeAgentSession(nodeId: sel.nodeId, sessionId: sel.sessionId) }
    }

    private func wireFileModelCallbacks(_ model: FileBrowserModel) {
        model.onRequestPreview = { [previewCoordinator] nodeId, siblings, row in
            previewCoordinator.open(nodeId: nodeId, siblings: siblings, selected: row)
        }
        model.onSelectionChangedForPreview = { [previewCoordinator] nodeId, siblings, row in
            previewCoordinator.followSelectionIfVisible(nodeId: nodeId, siblings: siblings, selected: row)
        }
        model.onInsertPathsInTerminal = { [registry, agentRegistry, store] paths in
            let escaped = paths.map(shellQuotePath).joined(separator: " ")
            if let sel = store.selection, let sess = registry.currentSession(for: sel) {
                #if !os(macOS)
                iosCompactColumn = .detail
                registry.setActiveSelection(sel)
                #endif
                sess.pasteText(escaped)
                #if os(macOS)
                sess.focusTerminal()
                #else
                showIOSFilesSheet = false
                #endif
                return
            }
            if let asel = store.agentSelection, let ctrl = agentRegistry.currentController(for: asel) {
                if model.nodeId == asel.nodeId {
                    ctrl.attachHostPaths(paths, store: store)
                } else {
                    let refs = paths.map { p -> FileTransferRef in
                        let name = URL(fileURLWithPath: p).lastPathComponent
                        let row = model.rows.first(where: { $0.path == p })
                        return FileTransferRef(
                            nodeId: model.nodeId,
                            path: p,
                            name: name,
                            isDirectory: row?.isDirectory ?? false,
                            size: row?.size ?? 0
                        )
                    }
                    ctrl.ingestClipboardPayload(.nyaFiles(refs), store: store)
                }
                ctrl.requestComposerFocus()
                #if !os(macOS)
                iosCompactColumn = .detail
                showIOSFilesSheet = false
                #endif
                return
            }
            model.clipboardService.copyPaths(paths)
            model.showToast("Copied path (no active session)")
        }
    }

    private func syncFileWorkspace(overrideNodeId: String? = nil, overrideDirectory: String? = nil) {
        guard let nodeId = overrideNodeId ?? store.selectedNode()?.nodeId else { return }
        let windowId = (overrideNodeId == nil || overrideNodeId == store.selection?.nodeId)
            ? store.selection?.windowId
            : nil
        let agentCwd = store.selectedAgentSession().flatMap { $0.cwd.isEmpty ? nil : $0.cwd }
        let defaultPath = overrideDirectory ?? agentCwd ?? store.selectedWindow()?.cwd ?? "~"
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
        if let sel = store.selection {
            DispatchQueue.main.async {
                registry.currentSession(for: sel)?.focusTerminal()
            }
        } else if let asel = store.agentSelection {
            DispatchQueue.main.async {
                agentRegistry.controller(
                    for: asel,
                    store: store,
                    initialInfo: store.selectedAgentSession()
                ).requestComposerFocus()
            }
        }
        #endif
    }

    private func handleOnAppear() {
        liveSidebarWidth = CGFloat(savedSidebarWidth)
        liveFilesWidth = CGFloat(savedFilesWidth)
        BundledFonts.register()
        previewCoordinator.onOpenDirectory = { nodeId, path in
            openDirectoryInFiles(nodeId: nodeId, path: path)
        }
        store.onNodeReconnected = { [registry, agentRegistry, store] nodeId in
            registry.reattachAll(onNode: nodeId)
            agentRegistry.reattachAll(onNode: nodeId, store: store)
        }
        store.onOpenURLRequest = { [registry, store] nodeId, windowId, url in
            guard store.preferences.remoteOpenURL == .ask else { return }
            let sel = WindowSelection(nodeId: nodeId, windowId: windowId)
            guard store.selection == sel,
                  let session = registry.currentSession(for: sel),
                  session.isActiveInUI
            else { return }
            #if os(macOS)
            guard NSApp.isActive,
                  NSApp.keyWindow?.identifier == NyaTheme.mainWindowIdentifier,
                  !showSettingsSheet,
                  !store.showQuickSwitcher,
                  labelEditorTarget == nil,
                  newSessionPrompt == nil
            else { return }
            #else
            guard UIApplication.shared.applicationState == .active,
                  !showIOSFilesSheet,
                  !showSettingsSheet,
                  !store.showQuickSwitcher,
                  newSessionPrompt == nil
            else { return }
            #endif
            session.enqueueRemoteOpenURL(url)
        }
        SharedGhosttyController.shared.apply(store.preferences)
        #if !os(macOS)
        registry.setAppForeground(scenePhase == .active)
        if scenePhase == .background {
            store.setAppSuspended(true)
        }
        #endif
        store.start()
        syncActiveSession(for: store.selection)
        if let asel = store.agentSelection {
            _ = agentRegistry.controller(for: asel, store: store, initialInfo: store.selectedAgentSession())
        }
        #if canImport(AppKit)
        DispatchQueue.main.async {
            FileTypes.prewarmCommonIcons()
        }
        #endif
    }

    private func handleSelectionChange(_ next: WindowSelection?) {
        let shouldClaim = store.userSelectionRevision != lastHandledUserSelectionRevision
        if shouldClaim {
            lastHandledUserSelectionRevision = store.userSelectionRevision
        }
        #if !os(macOS)
        SoftwareKeyboard.dismiss()
        if next == nil && store.agentSelection == nil {
            iosCompactColumn = .sidebar
        } else if next != nil && shouldClaim {
            iosCompactColumn = .detail
        }
        #endif
        syncActiveSession(for: next, claimControl: shouldClaim)
        if let sel = next {
            if shouldClaim {
                store.acknowledgeAgent(nodeId: sel.nodeId, windowId: sel.windowId)
            }
            if store.filesShown {
                syncFileWorkspace()
            }
            focusActiveTerminal()
        }
    }

    private func handleAgentSelectionChange(_ next: AgentSessionSelection?) {
        let shouldClaim = store.userSelectionRevision != lastHandledUserSelectionRevision
        if shouldClaim {
            lastHandledUserSelectionRevision = store.userSelectionRevision
        }
        #if !os(macOS)
        SoftwareKeyboard.dismiss()
        if next == nil && store.selection == nil {
            iosCompactColumn = .sidebar
        } else if next != nil && shouldClaim {
            iosCompactColumn = .detail
        }
        #endif
        if let asel = next {
            registry.setActiveSelection(nil)
            _ = agentRegistry.controller(for: asel, store: store, initialInfo: store.selectedAgentSession())
            if shouldClaim {
                store.acknowledgeAgentSession(nodeId: asel.nodeId, sessionId: asel.sessionId)
            }
            if store.filesShown {
                syncFileWorkspace()
            }
            focusActiveTerminal()
        }
    }

    private func handleFilesShownChange(_ shown: Bool) {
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

    #if !os(macOS)
    private func handleIOSCompactColumnChange(_ column: NavigationSplitViewColumn) {
        if column == .sidebar {
            SoftwareKeyboard.dismiss()
        }
        if let sel = store.selection {
            let visible = isIOSTerminalDetailVisible
            registry.setActiveSelection(visible ? sel : nil)
            if visible {
                if activeSession?.nodeId != sel.nodeId || activeSession?.windowId != sel.windowId {
                    syncActiveSession(for: sel, claimControl: false)
                }
                store.acknowledgeAgentIfNeeded(nodeId: sel.nodeId, windowId: sel.windowId)
            }
        } else if let asel = store.agentSelection, isIOSTerminalDetailVisible {
            store.acknowledgeAgentSession(nodeId: asel.nodeId, sessionId: asel.sessionId)
        }
    }
    #endif

    public var body: some View {
        baseWithLifecycleHandlers
            .onChange(of: store.filesShown) { _, shown in
                handleFilesShownChange(shown)
            }
            .onChange(of: store.showQuickSwitcher) { _, open in
                #if !os(macOS)
                if open {
                    SoftwareKeyboard.dismiss()
                }
                #endif
                if !open { focusActiveTerminal() }
            }
            .onChange(of: labelEditorTarget?.id) { _, id in
                if id == nil { focusActiveTerminal() }
            }
            .onChange(of: newSessionPrompt?.id) { _, id in
                if id == nil { focusActiveTerminal() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .nyaOpenNewAgentSession)) { _ in
                let target = store.currentDirectoryWindowTarget()
                presentNewSessionLauncher(
                    on: target?.nodeId,
                    cwd: target?.cwd,
                    preferredMode: .nativeAgent
                )
            }
            .onReceive(NotificationCenter.default.publisher(for: .nyaDetachAgentSession)) { note in
                if let sel = note.object as? AgentSessionSelection {
                    agentRegistry.detachAndRemove(sel, store: store)
                }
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

    private var baseWithSheets: some View {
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
                onCreateAgentSession: { nodeId in
                    presentNewSessionLauncher(on: nodeId, cwd: nil, preferredMode: .nativeAgent)
                },
                onDismiss: { store.showQuickSwitcher = false }
            )
            .preferredColorScheme(store.preferences.appearance.swiftUIScheme)
        }
        .sheet(item: $newSessionPrompt) { target in
            NewSessionSheet(
                store: store,
                initialNodeId: target.nodeId,
                initialCwd: target.cwd,
                initialMode: target.mode,
                onCreateTerminal: { nodeId, cwd in
                    newSessionPrompt = nil
                    createWindowUsingActiveViewport(on: nodeId, cwd: cwd)
                },
                onCreateAgent: { nodeId, provider, cwd, model, mode, effort in
                    newSessionPrompt = nil
                    launchNativeAgentSession(
                        on: nodeId,
                        provider: provider,
                        cwd: cwd,
                        model: model,
                        mode: mode,
                        effort: effort
                    )
                }
            )
            .preferredColorScheme(store.preferences.appearance.swiftUIScheme)
        }
        .sheet(item: $labelEditorTarget) { target in
            LabelEditorSheet(store: store, target: target)
        }
        .alert(
            "Unable to Start Agent Session",
            isPresented: Binding(
                get: { agentLaunchError != nil },
                set: { if !$0 { agentLaunchError = nil } }
            ),
            presenting: agentLaunchError
        ) { _ in
            Button("OK", role: .cancel) { agentLaunchError = nil }
        } message: { message in
            Text(message)
        }
    }

    private var baseWithPlatformSheets: some View {
        #if !os(macOS)
        let standalonePreviewBinding = Binding<Bool>(
            get: { previewCoordinator.isPresented && !showIOSFilesSheet },
            set: { next in if !next { previewCoordinator.close() } }
        )
        return baseWithSheets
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
                .sheet(isPresented: $previewCoordinator.isPresented, onDismiss: {
                    previewCoordinator.close()
                }) {
                    UnifiedPreviewView(
                        session: previewCoordinator.session,
                        onClose: { previewCoordinator.close() }
                    )
                    .preferredColorScheme(store.preferences.appearance.swiftUIScheme)
                }
            }
            .sheet(isPresented: standalonePreviewBinding, onDismiss: {
                previewCoordinator.close()
            }) {
                UnifiedPreviewView(
                    session: previewCoordinator.session,
                    onClose: { previewCoordinator.close() }
                )
                .preferredColorScheme(store.preferences.appearance.swiftUIScheme)
            }
            .onChange(of: showIOSFilesSheet) { _, open in
                if open {
                    SoftwareKeyboard.dismiss()
                } else {
                    if store.filesShown {
                        store.filesShown = false
                    }
                    fileWorkspace.persistActiveState()
                }
            }
            .onChange(of: showSettingsSheet) { _, open in
                if open {
                    SoftwareKeyboard.dismiss()
                }
            }
        #else
        return baseWithSheets
        #endif
    }

    private var baseWithLifecycleHandlers: some View {
        baseWithPlatformSheets
            .onAppear(perform: handleOnAppear)
            .onChange(of: store.preferences.revision) { _, _ in
                SharedGhosttyController.shared.apply(store.preferences)
            }
            .onChange(of: store.flatOrderedWindows()) { _, valid in
                registry.pruneDeadSessions(validSelections: Set(valid))
                if let sel = store.selection, activeSession == nil {
                    syncActiveSession(for: sel)
                }
            }
            .onChange(of: store.nodes) { _, nextNodes in
                agentRegistry.pruneDeadSessions(using: nextNodes, store: store)
            }
            .onChange(of: store.selection) { _, next in
                handleSelectionChange(next)
            }
            .onChange(of: store.agentSelection) { _, next in
                handleAgentSelectionChange(next)
            }
            .onChange(of: store.userSelectionRevision) { _, rev in
                guard rev != lastHandledUserSelectionRevision else { return }
                lastHandledUserSelectionRevision = rev
                if let asel = store.agentSelection {
                    #if !os(macOS)
                    iosCompactColumn = .detail
                    #endif
                    store.acknowledgeAgentSession(nodeId: asel.nodeId, sessionId: asel.sessionId)
                    _ = agentRegistry.controller(for: asel, store: store, initialInfo: store.selectedAgentSession())
                    return
                }
                guard let sel = store.selection else { return }
                #if !os(macOS)
                iosCompactColumn = .detail
                #endif
                store.acknowledgeAgent(nodeId: sel.nodeId, windowId: sel.windowId)
                syncActiveSession(for: sel, claimControl: true)
                focusActiveTerminal()
            }
            #if os(macOS)
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                guard let win = note.object as? NSWindow,
                      win.identifier == NyaTheme.mainWindowIdentifier else { return }
                if !showSettingsSheet && !store.showQuickSwitcher && labelEditorTarget == nil && newSessionPrompt == nil {
                    activeSession?.claimControl()
                }
            }
            #else
            .onChange(of: iosCompactColumn) { _, column in
                handleIOSCompactColumnChange(column)
            }
            .onChange(of: horizontalSizeClass) { _, _ in
                if let sel = store.selection {
                    registry.setActiveSelection(isIOSTerminalDetailVisible ? sel : nil)
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                // Never auto-claim terminal control on `scenePhase == .active` (prevents Face ID
                // unlocks, brief App Switcher peeks, or Control Center dismissals from shrinking
                // desktop PTYs). Explicit user interactions (tapping terminal, focusing compose bar,
                // selecting a window) claim control immediately.
                registry.setAppForeground(newPhase == .active)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                registry.handleMemoryWarning()
            }
            #endif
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
            hostUpgradeState: SidebarHostUpgradeState.resolve(store: store, requireSidebarShown: true),
            onUpgradeAllHosts: {
                Task { await store.upgradeAllOutdatedHosts() }
            },
            showFilesToggle: store.selectedNode() != nil,
            filesOpen: store.filesShown,
            toggleFiles: {
                if !store.filesShown {
                    syncFileWorkspace()
                }
                store.filesShown.toggle()
            },
            newSessionMenu: { macNewSessionMenu },
            moreMenu: { macMoreMenu }
        ))
    }

    private var macNewSessionMenu: some View {
        let target = store.currentDirectoryWindowTarget()
        let defaultMode = store.preferences.defaultSessionLaunchMode
        return Menu {
            Button {
                if let target {
                    createWindowUsingActiveViewport(on: target.nodeId, cwd: target.cwd)
                }
            } label: {
                Label("New Terminal (TUI)", systemImage: "terminal")
            }
            .disabled(target == nil)

            Button {
                presentNewSessionLauncher(
                    on: target?.nodeId,
                    cwd: target?.cwd,
                    preferredMode: .nativeAgent
                )
            } label: {
                Label("New Native Agent…", systemImage: "sparkles")
            }
            .disabled(target == nil)

            Divider()

            Button {
                presentNewSessionLauncher(
                    on: target?.nodeId,
                    cwd: target?.cwd,
                    preferredMode: defaultMode
                )
            } label: {
                Label("New Session… (Mode: \(defaultMode.shortTitle))", systemImage: defaultMode.systemImage)
            }
            .disabled(target == nil)
        } label: {
            Image(systemName: "plus")
        }
        .menuIndicator(.hidden)
        .help("New Session (Default: \(defaultMode.title))")
        .focusEffectDisabled()
    }

    private var macMoreMenu: some View {
        Menu {
            if let node = store.selectedNode() {
                Button("New Terminal (TUI)") {
                    createWindowUsingActiveViewport(on: node.nodeId)
                }
                .disabled(!node.connected)

                Button("New Native Agent…") {
                    presentNewSessionLauncher(
                        on: node.nodeId,
                        cwd: store.currentDirectoryWindowTarget()?.cwd,
                        preferredMode: .nativeAgent
                    )
                }
                .disabled(!node.connected)
            }

            if let win = store.selectedWindow() {
                Button("Rename…") {
                    labelEditorTarget = .window(win)
                }
                Button(win.labels[LabelKey.pinned] == "true" ? "Unpin Window" : "Pin Window") {
                    store.toggleWindowPinned(nodeId: win.nodeId, windowId: win.windowId)
                }
            } else if let agent = store.selectedAgentSession() {
                Button("Close Agent Session") {
                    closeAgentSession(AgentSessionSelection(nodeId: agent.nodeId, sessionId: agent.sessionId))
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

    /// Dense macOS sidebar with long-press drag-to-reorder (hosts, folders, and sessions).
    private var macSidebar: some View {
        MacSidebarView(
            store: store,
            hoverState: hoverState,
            onTriggerSettings: { triggerSettings() },
            onCreateWindow: { nodeId, cwd in
                createWindowUsingActiveViewport(on: nodeId, cwd: cwd)
            },
            onSelectWindow: { sel in
                store.selectWindow(sel)
            },
            onCloseWindow: { sel in
                Task {
                    registry.detachAndRemove(sel)
                    try? await store.closeWindow(nodeId: sel.nodeId, windowId: sel.windowId)
                }
            },
            onSelectAgentSession: { sel in
                store.selectAgentSession(sel)
            },
            onCloseAgentSession: { sel in
                closeAgentSession(sel)
            },
            onCreateAgentSession: { nodeId, cwd in
                presentNewSessionLauncher(on: nodeId, cwd: cwd, preferredMode: .nativeAgent)
            },
            onOpenDirectoryInFiles: { nodeId, dirPath in
                openDirectoryInFiles(nodeId: nodeId, path: dirPath)
            },
            onEditLabels: { target in
                labelEditorTarget = target
            },
            onPickAndPushBinary: { nodeId in
                pickAndPushBinaryFromSidebar(to: nodeId)
            },
            machineTooltip: { machineTooltip($0) },
            windowTooltip: { windowTooltip($0) }
        )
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

    /// Full-bleed terminal or Native Agent surface.
    @ViewBuilder
    private var terminalDetailArea: some View {
        if let asel = store.agentSelection {
            let node = store.nodes.first(where: { $0.nodeId == asel.nodeId })
            let info = store.selectedAgentSession()
            let controller = agentRegistry.controller(for: asel, store: store, initialInfo: info, autoAttach: false)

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

                NyaAgentSurface(
                    controller: controller,
                    store: store,
                    onOpenFile: { path, line in
                        store.fileJump = FileJumpRequest(nodeId: asel.nodeId, path: path, line: line)
                    },
                    onCloseSession: {
                        closeAgentSession(asel)
                    },
                    onNewSession: {
                        presentNewSessionLauncher(
                            on: asel.nodeId,
                            cwd: info.flatMap { $0.cwd.isEmpty ? nil : $0.cwd },
                            preferredMode: .nativeAgent
                        )
                    }
                )
                .id(asel)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if let sel = store.selection {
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
        NavigationSplitView(preferredCompactColumn: $iosCompactColumn) {
            IOSSidebarView(
                store: store,
                onTriggerSettings: { triggerSettings() },
                onSelectWindow: { sel in
                    iosCompactColumn = .detail
                    store.selectWindow(sel)
                },
                onCloseWindow: { sel in
                    let detailVisible = isIOSTerminalDetailVisible
                    registry.detachAndRemove(sel)
                    Task {
                        try? await store.closeWindow(
                            nodeId: sel.nodeId,
                            windowId: sel.windowId,
                            claimFallback: detailVisible
                        )
                    }
                },
                onCreateWindow: { nodeId, cwd in
                    createWindowUsingActiveViewport(on: nodeId, cwd: cwd)
                },
                onOpenDirectoryInFiles: { nodeId, dirPath in
                    openDirectoryInFiles(nodeId: nodeId, path: dirPath)
                },
                onEditLabels: { target in
                    labelEditorTarget = target
                },
                onSelectAgentSession: { sel in
                    iosCompactColumn = .detail
                    store.selectAgentSession(sel)
                },
                onCloseAgentSession: { sel in
                    closeAgentSession(sel)
                },
                onCreateAgentSession: { nodeId, cwd in
                    presentNewSessionLauncher(on: nodeId, cwd: cwd, preferredMode: .nativeAgent)
                }
            )
            .navigationTitle(Brand.name)
            .navigationBarTitleDisplayMode(.inline)
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 340)
            .modifier(IOSSidebarToolbar(
                hostUpgradeState: SidebarHostUpgradeState.resolve(store: store, requireSidebarShown: false),
                hasConnectedNode: store.orderedHostNodes().contains(where: { $0.connected }),
                onTriggerSettings: { triggerSettings() },
                onUpgradeAllHosts: {
                    Task { await store.upgradeAllOutdatedHosts() }
                },
                onNewTerminal: {
                    if let target = store.currentDirectoryWindowTarget() {
                        createWindowUsingActiveViewport(on: target.nodeId, cwd: target.cwd)
                    }
                },
                onNewNativeAgent: {
                    let target = store.currentDirectoryWindowTarget()
                    presentNewSessionLauncher(on: target?.nodeId, cwd: target?.cwd, preferredMode: .nativeAgent)
                }
            ))
        } detail: {
            if let asel = store.agentSelection {
                iOSAgentDetail(sel: asel)
            } else if let sel = store.selection {
                iOSTerminalDetail(sel: sel)
            } else {
                emptyDetailView
                    .navigationTitle(Brand.name)
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
    }

    @ViewBuilder
    private func iOSAgentDetail(sel: AgentSessionSelection) -> some View {
        let node = store.nodes.first(where: { $0.nodeId == sel.nodeId })
        let info = store.selectedAgentSession()
        let controller = agentRegistry.controller(for: sel, store: store, initialInfo: info, autoAttach: false)
        let title = info.map(agentSessionDisplayTitle) ?? "Agent"
        let providerLabel = info?.providerKind.displayName ?? "Native Agent"
        let subtitle: String? = {
            guard let node else { return providerLabel }
            if !node.connected {
                return "\(node.displayName) · \(node.online ? "Reconnecting…" : "Offline")"
            }
            return "\(node.displayName) · \(providerLabel)"
        }()
        let cwdPath = info.flatMap { $0.cwd.isEmpty ? nil : $0.cwd }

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

            NyaAgentSurface(
                controller: controller,
                store: store,
                onOpenFile: { path, line in
                    store.fileJump = FileJumpRequest(nodeId: sel.nodeId, path: path, line: line)
                },
                onCloseSession: {
                    closeAgentSession(sel)
                },
                onNewSession: {
                    presentNewSessionLauncher(
                        on: sel.nodeId,
                        cwd: cwdPath,
                        preferredMode: .nativeAgent
                    )
                }
            )
            .id(sel)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(NyaTheme.terminalBackground.ignoresSafeArea())
        .navigationTitle(title)
        .nyaIOSSubtitle(subtitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    SoftwareKeyboard.dismiss()
                    openDirectoryInFiles(nodeId: sel.nodeId, path: cwdPath ?? "~")
                } label: {
                    Label("Files", systemImage: showIOSFilesSheet ? "folder.fill" : "folder")
                }
                .disabled(!(node?.connected ?? false))
                .accessibilityIdentifier("files.toggle")
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Section {
                        Button {
                            presentNewSessionLauncher(
                                on: sel.nodeId,
                                cwd: cwdPath,
                                preferredMode: .nativeAgent
                            )
                        } label: {
                            Label("New Native Agent…", systemImage: "sparkles")
                        }
                        .disabled(!(node?.connected ?? false))

                        Button {
                            createWindowUsingActiveViewport(on: sel.nodeId, cwd: cwdPath)
                        } label: {
                            Label("New Terminal (TUI)", systemImage: "terminal")
                        }
                        .disabled(!(node?.connected ?? false))

                        Button {
                            SoftwareKeyboard.dismiss()
                            store.showQuickSwitcher = true
                        } label: {
                            Label("Go Anywhere…", systemImage: "magnifyingglass")
                        }
                    }

                    Section {
                        Button {
                            SoftwareKeyboard.dismiss()
                            openDirectoryInFiles(nodeId: sel.nodeId, path: cwdPath ?? "~")
                        } label: {
                            Label("Show Files", systemImage: "folder")
                        }
                        .disabled(!(node?.connected ?? false))

                        Button {
                            store.reloadNode(sel.nodeId)
                        } label: {
                            Label("Reload \(node?.displayName ?? sel.nodeId)", systemImage: "arrow.clockwise")
                        }

                        Button {
                            SoftwareKeyboard.dismiss()
                            triggerSettings()
                        } label: {
                            Label("Settings…", systemImage: "gearshape")
                        }
                    }

                    Section {
                        Button(role: .destructive) {
                            closeAgentSession(sel)
                        } label: {
                            Label("Close Session", systemImage: "xmark")
                        }
                    }
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
                .accessibilityIdentifier("agent.more")
            }
        }
    }

    @ViewBuilder
    private func iOSTerminalDetail(sel: WindowSelection) -> some View {
        let node = store.nodes.first(where: { $0.nodeId == sel.nodeId })
        let win = store.selectedWindow()
        let title = win.map(displayTitle(for:)) ?? "Terminal"
        let subtitle: String? = {
            guard let node else { return nil }
            if !node.connected {
                return "\(node.displayName) · \(node.online ? "Reconnecting…" : "Offline")"
            }
            if let branch = win.flatMap(sidebarBranch(for:)) {
                return "\(node.displayName) · \(branch)"
            }
            return node.displayName
        }()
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
        .background(NyaTheme.terminalBackground.ignoresSafeArea())
        .navigationTitle(title)
        .nyaIOSSubtitle(subtitle)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: sel) {
            if activeSession?.nodeId != sel.nodeId || activeSession?.windowId != sel.windowId {
                syncActiveSession(for: sel)
            }
        }
        .toolbarTitleMenu {
            if let node {
                IOSTerminalTitleMenu(
                    choices: IOSTerminalTitleChoices(
                        node: node,
                        windows: store.orderedWindows(for: node),
                        selectedWindowId: sel.windowId
                    ),
                    onSelectWindow: { wid in
                        store.selectWindow(WindowSelection(nodeId: node.nodeId, windowId: wid))
                    },
                    onCreateWindow: {
                        createWindowUsingActiveViewport(
                            on: node.nodeId,
                            cwd: win.flatMap(normalizedDirectoryKey(for:))
                        )
                    }
                )
                .equatable()
            }
        }
        .toolbar {
            if horizontalSizeClass != .compact {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        SoftwareKeyboard.dismiss()
                        openDirectoryInFiles(nodeId: sel.nodeId, path: win?.cwd ?? "~")
                    } label: {
                        Label("Files", systemImage: showIOSFilesSheet ? "folder.fill" : "folder")
                    }
                    .accessibilityIdentifier("files.toggle")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                IOSTerminalMoreMenu(
                    spec: IOSTerminalMoreMenuSpec(
                        nodeId: sel.nodeId,
                        nodeName: node?.displayName ?? sel.nodeId,
                        nodeConnected: node?.connected ?? false,
                        windowId: sel.windowId,
                        windowLabel: win?.labels[LabelKey.name],
                        isPinned: isPinned,
                        hasDirectory: win.flatMap(normalizedDirectoryKey(for:)) != nil,
                        includeFilesInMenu: horizontalSizeClass == .compact
                    ),
                    onShowFiles: {
                        SoftwareKeyboard.dismiss()
                        openDirectoryInFiles(nodeId: sel.nodeId, path: win?.cwd ?? "~")
                    },
                    onNewWindowInDirectory: {
                        createWindowUsingActiveViewport(
                            on: sel.nodeId,
                            cwd: win.flatMap(normalizedDirectoryKey(for:))
                        )
                    },
                    onNewWindow: {
                        createWindowUsingActiveViewport(on: sel.nodeId)
                    },
                    onNewNativeAgent: {
                        presentNewSessionLauncher(
                            on: sel.nodeId,
                            cwd: win.flatMap(normalizedDirectoryKey(for:)),
                            preferredMode: .nativeAgent
                        )
                    },
                    onGoAnywhere: {
                        SoftwareKeyboard.dismiss()
                        store.showQuickSwitcher = true
                    },
                    onRename: {
                        if let win {
                            labelEditorTarget = .window(win)
                        }
                    },
                    onTogglePin: {
                        store.toggleWindowPinned(nodeId: sel.nodeId, windowId: sel.windowId)
                    },
                    onReloadNode: {
                        store.reloadNode(sel.nodeId)
                    },
                    onOpenSettings: {
                        SoftwareKeyboard.dismiss()
                        triggerSettings()
                    },
                    onCloseWindow: {
                        registry.detachAndRemove(sel)
                        Task { try? await store.closeWindow(nodeId: sel.nodeId, windowId: sel.windowId) }
                    }
                )
                .equatable()
            }
        }
    }

    #endif

    // MARK: - Shared Helpers

    private var emptyDetailView: some View {
        let defaultMode = store.preferences.defaultSessionLaunchMode
        return VStack(spacing: 14) {
            Image(systemName: defaultMode.systemImage)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.tertiary)
            Text("No Session Selected")
                .font(.headline)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                if let node = store.orderedHostNodes().first(where: { $0.connected }) {
                    if defaultMode == .nativeAgent {
                        Button {
                            presentNewSessionLauncher(on: node.nodeId, cwd: nil, preferredMode: .nativeAgent)
                        } label: {
                            Label("New Native Agent…", systemImage: "sparkles")
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            createWindowUsingActiveViewport(on: node.nodeId)
                        } label: {
                            Label("New Terminal (TUI)", systemImage: "terminal")
                        }
                        .buttonStyle(.bordered)
                    } else {
                        Button {
                            createWindowUsingActiveViewport(on: node.nodeId)
                        } label: {
                            Label("New Terminal (TUI)", systemImage: "terminal")
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            presentNewSessionLauncher(on: node.nodeId, cwd: nil, preferredMode: .nativeAgent)
                        } label: {
                            Label("New Native Agent…", systemImage: "sparkles")
                        }
                        .buttonStyle(.bordered)
                    }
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
            if store.isNodeOutdated(node), let rec = store.latestHostVersion {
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

// MARK: - Cross-Platform Sidebar Top-Bar Host Batch Upgrade State & Circular Icon Button

struct SidebarHostUpgradeState: Equatable, Sendable {
    let tooltip: String
    let isUpgrading: Bool
    let readyCount: Int
    let upgradingCount: Int

    @MainActor
    static func resolve(
        store: FleetStore,
        requireSidebarShown: Bool = true
    ) -> SidebarHostUpgradeState? {
        if requireSidebarShown, !store.sidebarShown { return nil }

        let outdatedOnline = store.outdatedOnlineHostNodes()
        let readyTargets = outdatedOnline.filter { !store.isNodeUpgrading($0) }
        let upgradingHosts = store.orderedHostNodes().filter { store.isNodeUpgrading($0) }
        let activeUpgradingCount = max(upgradingHosts.count, store.nodeUpgradeBusy.count)

        if store.isUpgradingAllHosts {
            let tooltip: String
            if upgradingHosts.count == 1, let host = upgradingHosts.first {
                tooltip = "Upgrading \(host.displayName)…"
            } else if activeUpgradingCount > 1 {
                tooltip = "Upgrading \(activeUpgradingCount) hosts…"
            } else {
                tooltip = "Upgrading hosts…"
            }
            return SidebarHostUpgradeState(
                tooltip: tooltip,
                isUpgrading: true,
                readyCount: readyTargets.count,
                upgradingCount: max(activeUpgradingCount, 1)
            )
        }

        guard store.isHostUpdateProtocolCompatible else { return nil }

        if !readyTargets.isEmpty {
            let versionSuffix = store.latestHostVersion.map { " to v\($0)" } ?? ""
            let tooltip: String
            if readyTargets.count == 1, let single = readyTargets.first {
                tooltip = "Update \(single.displayName)\(versionSuffix)"
            } else {
                tooltip = "Update all \(readyTargets.count) hosts\(versionSuffix)"
            }
            return SidebarHostUpgradeState(
                tooltip: tooltip,
                isUpgrading: false,
                readyCount: readyTargets.count,
                upgradingCount: activeUpgradingCount
            )
        }

        // All currently outdated online hosts are already mid-upgrade (e.g. triggered via Settings or context menu).
        if !outdatedOnline.isEmpty {
            let tooltip: String
            if outdatedOnline.count == 1, let host = outdatedOnline.first {
                tooltip = "Upgrading \(host.displayName)…"
            } else {
                tooltip = "Upgrading \(outdatedOnline.count) hosts…"
            }
            return SidebarHostUpgradeState(
                tooltip: tooltip,
                isUpgrading: true,
                readyCount: 0,
                upgradingCount: outdatedOnline.count
            )
        }

        return nil
    }
}

private struct OrangeIconToolbarButtonStyle: ButtonStyle {
    let hitSize: CGFloat
    let isUpgrading: Bool
    #if os(macOS)
    @State private var isHovered: Bool = false
    #endif

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isUpgrading ? Color.orange.opacity(0.8) : Color.orange)
            .frame(width: hitSize, height: hitSize)
            #if os(macOS)
            .background(
                Circle()
                    .fill(
                        configuration.isPressed
                            ? Color.orange.opacity(0.20)
                            : (isHovered && !isUpgrading ? Color.orange.opacity(0.12) : Color.clear)
                    )
            )
            #endif
            .contentShape(Circle())
            .opacity(configuration.isPressed && !isUpgrading ? 0.65 : 1.0)
            .scaleEffect(configuration.isPressed && !isUpgrading ? 0.92 : 1.0)
            #if os(macOS)
            .animation(.easeOut(duration: 0.12), value: isHovered)
            #endif
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
            #if os(macOS)
            .onHover { inside in
                isHovered = inside
            }
            #endif
    }
}

private struct HostUpgradeToolbarButton: View {
    let state: SidebarHostUpgradeState
    let hitSize: CGFloat
    let iconSize: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            if state.isUpgrading {
                ProgressView()
                    .controlSize(.mini)
                    .tint(.orange)
                    #if os(macOS)
                    .scaleEffect(0.82)
                    #endif
            } else {
                Image(systemName: "arrow.up.circle")
                    .font(.system(size: iconSize, weight: .medium))
            }
        }
        .buttonStyle(OrangeIconToolbarButtonStyle(hitSize: hitSize, isUpgrading: state.isUpgrading))
        .disabled(state.isUpgrading)
        #if os(macOS)
        .focusEffectDisabled()
        .help(state.tooltip)
        #endif
        .accessibilityLabel(state.tooltip)
        .accessibilityIdentifier("sidebar.upgradeHosts")
    }
}

#if os(macOS)
// MARK: - Original NyaTerminal Chromeless Floating macOS Toolbar (No Sidebar Toggle Button)

private struct ChromelessMacToolbar<NewSessionMenu: View, MoreMenu: View>: ViewModifier {
    let hostUpgradeState: SidebarHostUpgradeState?
    let onUpgradeAllHosts: () -> Void
    let showFilesToggle: Bool
    let filesOpen: Bool
    let toggleFiles: () -> Void
    @ViewBuilder let newSessionMenu: () -> NewSessionMenu
    @ViewBuilder let moreMenu: () -> MoreMenu

    func body(content: Content) -> some View {
        let base = content
            .toolbarBackground(NyaTheme.terminalBackground, for: .windowToolbar)
            .toolbarBackground(.hidden, for: .windowToolbar)

        if #available(macOS 26.0, *) {
            base
                .toolbar(removing: .title)
                .toolbar {
                    if let hostUpgradeState {
                        ToolbarItem(placement: .navigation) {
                            HostUpgradeToolbarButton(
                                state: hostUpgradeState,
                                hitSize: 22,
                                iconSize: 16,
                                action: onUpgradeAllHosts
                            )
                        }
                        .sharedBackgroundVisibility(.hidden)
                    }

                    ToolbarSpacer(.flexible)

                    ToolbarItemGroup(placement: .primaryAction) {
                        newSessionMenu()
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
                    if let hostUpgradeState {
                        ToolbarItem(placement: .navigation) {
                            HostUpgradeToolbarButton(
                                state: hostUpgradeState,
                                hitSize: 22,
                                iconSize: 16,
                                action: onUpgradeAllHosts
                            )
                        }
                    }

                    ToolbarItemGroup(placement: .primaryAction) {
                        newSessionMenu()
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
                    if let hostUpgradeState {
                        ToolbarItem(placement: .navigation) {
                            HostUpgradeToolbarButton(
                                state: hostUpgradeState,
                                hitSize: 22,
                                iconSize: 16,
                                action: onUpgradeAllHosts
                            )
                        }
                    }

                    ToolbarItemGroup(placement: .primaryAction) {
                        newSessionMenu()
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
#else
// MARK: - iOS Sidebar Navigation Bar (Settings + Host Batch Upgrade + Brand Logo + New Session Menu)

private struct IOSSidebarToolbar: ViewModifier {
    let hostUpgradeState: SidebarHostUpgradeState?
    let hasConnectedNode: Bool
    let onTriggerSettings: () -> Void
    let onUpgradeAllHosts: () -> Void
    let onNewTerminal: () -> Void
    let onNewNativeAgent: () -> Void

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onTriggerSettings) {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }
                if let hostUpgradeState {
                    ToolbarItem(placement: .topBarLeading) {
                        HostUpgradeToolbarButton(
                            state: hostUpgradeState,
                            hitSize: 28,
                            iconSize: 20,
                            action: onUpgradeAllHosts
                        )
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
                ToolbarItem(placement: .principal) {
                    brandLockup
                }
                ToolbarItem(placement: .topBarTrailing) {
                    newSessionMenu
                }
            }
        } else {
            content.toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onTriggerSettings) {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }
                if let hostUpgradeState {
                    ToolbarItem(placement: .topBarLeading) {
                        HostUpgradeToolbarButton(
                            state: hostUpgradeState,
                            hitSize: 28,
                            iconSize: 20,
                            action: onUpgradeAllHosts
                        )
                    }
                }
                ToolbarItem(placement: .principal) {
                    brandLockup
                }
                ToolbarItem(placement: .topBarTrailing) {
                    newSessionMenu
                }
            }
        }
    }

    private var newSessionMenu: some View {
        Menu {
            Button(action: onNewTerminal) {
                Label("New Terminal (TUI)", systemImage: "terminal")
            }
            .disabled(!hasConnectedNode)

            Button(action: onNewNativeAgent) {
                Label("New Native Agent…", systemImage: "sparkles")
            }
            .disabled(!hasConnectedNode)
        } label: {
            Image(systemName: "plus")
        }
        .disabled(!hasConnectedNode)
        .accessibilityLabel("New Session")
    }

    private var brandLockup: some View {
        ViewThatFits(in: .horizontal) {
            BrandLockup(height: 34, showsMark: false).padding(.horizontal, 8)
            BrandLockup(height: 28, showsMark: false).padding(.horizontal, 8)
            BrandLockup(height: 22, showsMark: false, showsProduct: false)
        }
        .accessibilityIdentifier("sidebar.logo")
    }
}

// MARK: - Legacy iOS Terminal Navigation Bar Menus & Subtitle (PhonePaneScreen Structure)

private extension View {
    @ViewBuilder
    func nyaIOSSubtitle(_ text: String?) -> some View {
        if #available(iOS 26.0, *), let text, !text.isEmpty {
            self.navigationSubtitle(text)
        } else {
            self
        }
    }
}

private struct IOSTerminalTitleChoices: Equatable {
    struct Item: Equatable {
        let id: String
        let title: String
        let detail: String?
        let isShown: Bool
    }

    let nodeName: String
    let items: [Item]
    let canCreate: Bool

    init(node: CoreNodeInfo, windows: [CoreWindowInfo], selectedWindowId: String) {
        self.nodeName = node.displayName
        self.canCreate = node.connected
        self.items = windows.map { win in
            Item(
                id: win.windowId,
                title: displayTitle(for: win),
                detail: Self.detail(for: win),
                isShown: win.windowId == selectedWindowId
            )
        }
    }

    private static func detail(for win: CoreWindowInfo) -> String? {
        var parts: [String] = []
        let dot = sidebarDotState(for: win)
        if let agent = win.agent.agentName?.trimmingCharacters(in: .whitespacesAndNewlines), !agent.isEmpty {
            parts.append(agent)
        }
        switch dot {
        case .working: parts.append("Working")
        case .waiting: parts.append("Waiting")
        case .done: parts.append("Done")
        case .error: parts.append("Error")
        case .idle: break
        }
        if let cwd = win.cwd, !cwd.isEmpty {
            let short = Self.shortPath(cwd)
            if parts.isEmpty {
                parts.append(short)
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func shortPath(_ path: String) -> String {
        let compact = compactDisplayPath(path) ?? path
        let parts = compact.split(separator: "/")
        return parts.count > 2 ? "…/" + parts.suffix(2).joined(separator: "/") : compact
    }
}

/// Equatable title dropdown menu (matching legacy `PaneTitleMenu`): switches between windows on
/// the current host or creates a new window without tearing down open menus on terminal updates.
private struct IOSTerminalTitleMenu: View, Equatable {
    let choices: IOSTerminalTitleChoices
    let onSelectWindow: (String) -> Void
    let onCreateWindow: () -> Void

    nonisolated static func == (lhs: IOSTerminalTitleMenu, rhs: IOSTerminalTitleMenu) -> Bool {
        lhs.choices == rhs.choices
    }

    var body: some View {
        Section(choices.nodeName) {
            ForEach(choices.items, id: \.id) { item in
                Toggle(isOn: chosen(item.isShown) { onSelectWindow(item.id) }) {
                    Text(verbatim: item.title)
                    if let detail = item.detail {
                        Text(verbatim: detail)
                    }
                }
            }
        }
        Section {
            Button(action: onCreateWindow) {
                Label("New Window", systemImage: "plus")
            }
            .disabled(!choices.canCreate)
        }
    }

    private func chosen(_ isShown: Bool, show: @escaping () -> Void) -> Binding<Bool> {
        Binding(get: { isShown }, set: { if $0, !isShown { show() } })
    }
}

private struct IOSTerminalMoreMenuSpec: Equatable {
    let nodeId: String
    let nodeName: String
    let nodeConnected: Bool
    let windowId: String
    let windowLabel: String?
    let isPinned: Bool
    let hasDirectory: Bool
    let includeFilesInMenu: Bool
}

/// Single "…" navigation bar menu matching legacy `PhonePaneMenu`, Equatable on stable action
/// state so live terminal titles never dismiss an open menu.
private struct IOSTerminalMoreMenu: View, Equatable {
    let spec: IOSTerminalMoreMenuSpec
    let onShowFiles: () -> Void
    let onNewWindowInDirectory: () -> Void
    let onNewWindow: () -> Void
    let onNewNativeAgent: () -> Void
    let onGoAnywhere: () -> Void
    let onRename: () -> Void
    let onTogglePin: () -> Void
    let onReloadNode: () -> Void
    let onOpenSettings: () -> Void
    let onCloseWindow: () -> Void

    nonisolated static func == (lhs: IOSTerminalMoreMenu, rhs: IOSTerminalMoreMenu) -> Bool {
        lhs.spec == rhs.spec
    }

    var body: some View {
        Menu {
            if spec.includeFilesInMenu {
                Section {
                    Button(action: onShowFiles) {
                        Label("Files", systemImage: "folder")
                    }
                    .disabled(!spec.nodeConnected)
                    .accessibilityIdentifier("files.toggle")
                }
            }

            Section {
                if spec.hasDirectory {
                    Button(action: onNewWindowInDirectory) {
                        Label("New Window in Directory", systemImage: "plus.square.on.square")
                    }
                    .disabled(!spec.nodeConnected)
                }
                Button(action: onNewWindow) {
                    Label("New Window", systemImage: "plus")
                }
                .disabled(!spec.nodeConnected)
                Button(action: onNewNativeAgent) {
                    Label("New Native Agent…", systemImage: "sparkles")
                }
                .disabled(!spec.nodeConnected)
                Button(action: onGoAnywhere) {
                    Label("Go Anywhere…", systemImage: "magnifyingglass")
                }
            }

            Section {
                Button(action: onRename) {
                    Label("Rename / Edit Labels…", systemImage: "tag")
                }
                Button(action: onTogglePin) {
                    Label(spec.isPinned ? "Unpin Window" : "Pin Window", systemImage: spec.isPinned ? "pin.slash" : "pin")
                }
                Button(action: onReloadNode) {
                    Label("Reload \(spec.nodeName)", systemImage: "arrow.clockwise")
                }
                Button(action: onOpenSettings) {
                    Label("Settings…", systemImage: "gearshape")
                }
            }

            Section {
                Button(role: .destructive, action: onCloseWindow) {
                    Label("Close Window", systemImage: "xmark")
                }
                .accessibilityIdentifier("pane.menu.close")
            }
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .accessibilityIdentifier("workspace.more")
    }
}
#endif

// MARK: - Cross-Platform Sidebar State Dot Color & Progress Indicator (OSC 9;4 & OSC 7501)

func sidebarDotColor(for state: SidebarAgentDotState) -> Color {
    switch state {
    case .error: return NyaTheme.agentError
    case .waiting: return NyaTheme.agentWaiting
    case .done: return NyaTheme.agentDone
    case .working: return NyaTheme.agentWorking
    case .idle: return .secondary.opacity(0.38)
    }
}

struct SidebarProgressSpec {
    let percent: Int?
    let color: Color
    let indeterminate: Bool
}

func sidebarProgressSpec(for win: CoreWindowInfo) -> SidebarProgressSpec? {
    // Prefer explicit OSC 9;4 terminal progress when present; otherwise reflect OSC 7501 progress.
    if let state = win.progressState {
        let color: Color = switch state {
        case "error": NyaTheme.agentError
        case "paused": NyaTheme.agentWaiting
        default: NyaTheme.agentWorking
        }
        return SidebarProgressSpec(
            percent: win.progressPercent.map(Int.init),
            color: color,
            indeterminate: state == "indeterminate"
        )
    }
    if let pct = win.agent.progress {
        let color: Color = win.agent.status == "waiting" ? NyaTheme.agentWaiting : NyaTheme.agentWorking
        return SidebarProgressSpec(percent: Int(pct), color: color, indeterminate: false)
    }
    return nil
}

struct SidebarMicroProgressBar: View {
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

enum LabelEditTarget: Identifiable {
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
            LabelKey.dirOrder,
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
            LabelKey.dirOrder,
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

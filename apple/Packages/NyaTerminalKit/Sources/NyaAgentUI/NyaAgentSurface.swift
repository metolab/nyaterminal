import Foundation
import NyaCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

/// Full-bleed high-contrast TUI-native agent viewport mounted inside NyaTerminal's terminal area.
/// Preserves the native macOS/iOS sidebar, iOS navigation bar, and `NyaFilesUI` file drawer untouched.
public struct NyaAgentSurface: View {
    public let controller: AgentSessionController
    public let store: FleetStore
    public let onOpenFile: (String, Int?) -> Void
    public let onCloseSession: () -> Void
    public let onNewSession: () -> Void

    @State private var showUsageDrawer: Bool
    @State private var isComposerFocused: Bool = false
    @State private var compactDockMode: AgentCompactDockMode
    @State private var savedCompactDockMode: AgentCompactDockMode
    @State private var isNarrowMacViewport: Bool = false
    @State private var isDropTargeted: Bool = false
    #if os(macOS)
    @State private var macFocusHandle = AgentMacComposerFocusHandle()
    #endif

    private let autoAttach: Bool
    private let compactOverride: Bool?

    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    public init(
        controller: AgentSessionController,
        store: FleetStore,
        onOpenFile: @escaping (String, Int?) -> Void,
        onCloseSession: @escaping () -> Void,
        onNewSession: @escaping () -> Void
    ) {
        self.controller = controller
        self.store = store
        self.onOpenFile = onOpenFile
        self.onCloseSession = onCloseSession
        self.onNewSession = onNewSession
        self.autoAttach = true
        self.compactOverride = nil
        _showUsageDrawer = State(initialValue: false)
        _compactDockMode = State(initialValue: .both)
        _savedCompactDockMode = State(initialValue: .both)
    }

    internal init(
        controller: AgentSessionController,
        store: FleetStore,
        initialShowUsageDrawer: Bool = false,
        initialCompactDockMode: AgentCompactDockMode = .both,
        compactOverride: Bool? = nil,
        autoAttach: Bool = false,
        onOpenFile: @escaping (String, Int?) -> Void = { _, _ in },
        onCloseSession: @escaping () -> Void = {},
        onNewSession: @escaping () -> Void = {}
    ) {
        self.controller = controller
        self.store = store
        self.onOpenFile = onOpenFile
        self.onCloseSession = onCloseSession
        self.onNewSession = onNewSession
        self.autoAttach = autoAttach
        self.compactOverride = compactOverride
        _showUsageDrawer = State(initialValue: initialShowUsageDrawer)
        _compactDockMode = State(initialValue: initialCompactDockMode)
        _savedCompactDockMode = State(initialValue: initialCompactDockMode)
    }

    private var isCompactViewport: Bool {
        if let compactOverride { return compactOverride }
        #if os(iOS)
        return horizontalSizeClass != .regular
        #else
        return isNarrowMacViewport
        #endif
    }

    private var shouldAutoCollapseCompactDock: Bool {
        isComposerFocused || showUsageDrawer || !controller.cachedPendingInteractions.isEmpty
    }

    public var body: some View {
        VStack(spacing: 0) {
            if let bannerText = errorOrClosedBanner {
                statusBanner(bannerText, isClosed: controller.cachedClosedReason != nil)
            }

            if controller.selectedNodeId != "root" {
                subagentReturnBar
            }

            AgentTimelineView(
                controller: controller,
                store: store,
                onOpenFile: onOpenFile
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            AgentBottomDockView(
                controller: controller,
                store: store,
                compactMode: $compactDockMode,
                onUserSelectMode: { chosen in
                    if chosen != .collapsed {
                        savedCompactDockMode = chosen
                        if isCompactViewport && showUsageDrawer {
                            showUsageDrawer = false
                        }
                    }
                }
            )

            if showUsageDrawer {
                AgentUsageSheet(
                    controller: controller,
                    store: store,
                    onDismiss: {
                        withAnimation(.easeOut(duration: 0.12)) {
                            showUsageDrawer = false
                        }
                        #if os(macOS)
                        macFocusHandle.focusComposerIfAllowed(allowOverridingList: false)
                        #endif
                    }
                )
            }

            if !controller.cachedPendingInteractions.isEmpty {
                AgentInteractionTray(
                    controller: controller,
                    store: store,
                    isComposerFocused: isComposerFocused,
                    onOpenFile: onOpenFile
                )
            }

            AgentComposerView(
                controller: controller,
                store: store,
                showUsageDrawer: $showUsageDrawer,
                macFocusHandle: {
                    #if os(macOS)
                    return macFocusHandle
                    #else
                    return nil
                    #endif
                }(),
                onOpenFile: onOpenFile,
                onFocusChange: { focused in
                    isComposerFocused = focused
                },
                onEscape: {
                    handleSurfaceEscape()
                },
                onNewSession: onNewSession,
                onCloseSession: onCloseSession
            )
            .zIndex(50)
        }
        .background(AgentTheme.canvasBackground)
        .overlay {
            if isDropTargeted {
                dropOverlay
            }
        }
        .onDrop(
            of: Self.surfaceDropTypes,
            isTargeted: $isDropTargeted
        ) { providers in
            handleSurfaceDrop(providers: providers)
        }
        #if os(macOS)
        .background(
            AgentMacSurfaceFocusBridge(
                focusHandle: macFocusHandle,
                hasPendingInteractions: { !controller.cachedPendingInteractions.isEmpty },
                canInterrupt: { controller.canInterruptCurrentNode && controller.canRetryInterrupt },
                onCtrlC: {
                    let target = controller.selectedNodeId == "root" ? nil : controller.selectedNodeId
                    controller.requestInterrupt(store: store, subagentNodeId: target)
                }
            )
        )
        #endif
        #if os(macOS)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        let narrow = geo.size.width > 0 && geo.size.width < 500
                        if isNarrowMacViewport != narrow { isNarrowMacViewport = narrow }
                    }
                    .onChange(of: geo.size.width) { _, width in
                        let narrow = width > 0 && width < 500
                        if isNarrowMacViewport != narrow { isNarrowMacViewport = narrow }
                    }
            }
        )
        #endif
        .environment(\.agentIsCompact, isCompactViewport)
        .onAppear {
            if isCompactViewport && shouldAutoCollapseCompactDock && compactDockMode != .collapsed {
                savedCompactDockMode = compactDockMode
                compactDockMode = .collapsed
            }
            #if os(macOS)
            if autoAttach {
                DispatchQueue.main.async {
                    macFocusHandle.focusComposerIfAllowed(allowOverridingList: false)
                }
            }
            #endif
        }
        .task(id: "\(controller.nodeId):\(controller.sessionId)") {
            if autoAttach {
                controller.attach(store: store)
                #if os(macOS)
                macFocusHandle.focusComposerIfAllowed(allowOverridingList: false)
                #endif
            }
        }
        .onChange(of: controller.cachedPendingInteractions.isEmpty) { wasEmpty, isNowEmpty in
            #if os(macOS)
            if !wasEmpty && isNowEmpty {
                macFocusHandle.focusComposerIfAllowed(allowOverridingList: false)
            }
            #endif
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            guard autoAttach,
                  let becomingKey = note.object as? NSWindow,
                  becomingKey === macFocusHandle.textView?.window else { return }
            macFocusHandle.focusComposerIfAllowed(allowOverridingList: false)
        }
        #endif
        .onChange(of: shouldAutoCollapseCompactDock) { _, shouldCollapse in
            guard isCompactViewport else { return }
            if shouldCollapse {
                if compactDockMode != .collapsed {
                    savedCompactDockMode = compactDockMode
                    withAnimation(.easeOut(duration: 0.12)) {
                        compactDockMode = .collapsed
                    }
                }
            } else if compactDockMode == .collapsed {
                withAnimation(.easeOut(duration: 0.12)) {
                    compactDockMode = savedCompactDockMode == .collapsed ? .both : savedCompactDockMode
                }
            }
        }
        #if os(macOS)
        // Strict single-owner Escape: when composer has focus, ONLY `TUIInputTextView.doCommand`
        // handles Escape (after checking CJK IME & slash menu), preventing double-fire!
        .onExitCommand {
            guard !isComposerFocused else { return }
            handleSurfaceEscape()
        }
        #endif
    }

    private func handleSurfaceEscape() {
        if showUsageDrawer {
            withAnimation(.easeOut(duration: 0.12)) {
                showUsageDrawer = false
            }
            #if os(macOS)
            macFocusHandle.focusComposerIfAllowed(allowOverridingList: false)
            #endif
            return
        }
        if controller.canInterruptCurrentNode && controller.canRetryInterrupt {
            let target = controller.selectedNodeId == "root" ? nil : controller.selectedNodeId
            controller.requestInterrupt(store: store, subagentNodeId: target)
            return
        }
        if controller.selectedNodeId != "root" {
            controller.selectedNodeId = "root"
            #if os(macOS)
            macFocusHandle.focusComposerIfAllowed(allowOverridingList: false)
            #endif
        }
    }

    // MARK: - Subagent Return Breadcrumb

    private var subagentReturnBar: some View {
        let selected = controller.selectedSubagent
        let isRunning = selected?.status == .running || selected?.status == .waiting
        let metaText: String = {
            guard let selected else { return "" }
            var parts = [selected.status.rawValue]
            if let usage = selected.usage {
                let tok = usage.totalTokens > 0 ? usage.totalTokens : (usage.inputTokens + usage.outputTokens)
                if tok > 0 { parts.append(AgentFormatters.tokens(tok)) }
            }
            return parts.joined(separator: " · ")
        }()

        let inset = AgentTheme.horizontalInset(isCompact: isCompactViewport)
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    controller.selectedNodeId = "root"
                } label: {
                    Text("← main")
                        .font(AgentTheme.mono(isCompactViewport ? 11.5 : 12, weight: .semibold))
                        .foregroundStyle(AgentTheme.accent)
                }
                .buttonStyle(.plain)

                Text("/")
                    .font(AgentTheme.mono(11.5))
                    .foregroundStyle(AgentTheme.fgMuted)

                Text(selected?.role ?? controller.selectedNodeId)
                    .font(AgentTheme.mono(isCompactViewport ? 11.5 : 12, weight: .semibold))
                    .foregroundStyle(AgentTheme.fg)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if !metaText.isEmpty {
                    Text(metaText)
                        .font(AgentTheme.mono(11))
                        .foregroundStyle(AgentTheme.fgDim)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if isRunning {
                    Button {
                        controller.requestInterrupt(store: store, subagentNodeId: controller.selectedNodeId)
                    } label: {
                        Text("stop")
                            .font(AgentTheme.mono(11, weight: .medium))
                            .foregroundStyle(AgentTheme.red)
                            .padding(.horizontal, isCompactViewport ? 8 : 6)
                            .padding(.vertical, isCompactViewport ? 3 : 1)
                            .overlay(
                                RoundedRectangle(cornerRadius: 3)
                                    .stroke(AgentTheme.red.opacity(0.5), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, inset)
            .padding(.vertical, 7)
            .background(AgentTheme.canvasBackground)

            Rectangle()
                .fill(AgentTheme.hairline)
                .frame(height: 1)
                .padding(.horizontal, inset)
        }
    }

    // MARK: - Error / Closed Banner

    private var errorOrClosedBanner: String? {
        if let reason = controller.cachedClosedReason, !reason.isEmpty {
            return reason
        }
        if let err = controller.actionError, !err.isEmpty {
            return err
        }
        if let streamErr = controller.cachedLastError, !streamErr.isEmpty {
            return streamErr
        }
        return nil
    }

    private func statusBanner(_ message: String, isClosed: Bool) -> some View {
        let tint: Color = isClosed ? AgentTheme.amber : AgentTheme.red
        return HStack(spacing: 8) {
            Text(isClosed ? "⚡" : "!")
                .font(AgentTheme.mono(12, weight: .bold))
                .foregroundStyle(tint)
            Text(message)
                .font(AgentTheme.mono(11.5))
                .foregroundStyle(AgentTheme.fg)
                .lineLimit(2)
            Spacer(minLength: 4)
            if isClosed {
                Button {
                    controller.reattach(store: store)
                } label: {
                    Text("reconnect")
                        .font(AgentTheme.mono(11, weight: .semibold))
                        .foregroundStyle(AgentTheme.accent)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .overlay(
                            RoundedRectangle(cornerRadius: 3)
                                .stroke(AgentTheme.accent.opacity(0.6), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    controller.actionError = nil
                    controller.state.lastError = nil
                } label: {
                    Text("✕")
                        .font(AgentTheme.mono(11, weight: .semibold))
                        .foregroundStyle(AgentTheme.fgDim)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, isCompactViewport ? 12 : 16)
        .padding(.vertical, 6)
        .background(tint.opacity(0.12))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(tint.opacity(0.35))
                .frame(height: 1)
        }
    }

    // MARK: - Surface Drag-and-Drop Overlay & Handler

    private static var surfaceDropTypes: [UTType] {
        var types: [UTType] = [
            .fileURL,
            .folder,
            .image,
            .png,
            .jpeg,
            .gif,
            .webP,
            .tiff,
            .heic,
            .data,
            .content,
            .item,
        ]
        if let nyaRefs = UTType("moe.lyn.nyaterminal.v2.file-refs") {
            types.insert(nyaRefs, at: 0)
        }
        return types
    }

    private var dropOverlay: some View {
        let inset = AgentTheme.horizontalInset(isCompact: isCompactViewport)
        return ZStack {
            AgentTheme.canvasBackground.opacity(0.72)
            VStack(spacing: 6) {
                Text("Drop files or images to attach")
                    .font(AgentTheme.mono(13, weight: .semibold))
                    .foregroundStyle(AgentTheme.fg)
                Text("Attached cleanly as Claude-style composer chips")
                    .font(AgentTheme.mono(11.5))
                    .foregroundStyle(AgentTheme.fgDim)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(AgentTheme.panelBackground, in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(AgentTheme.accent.opacity(0.75), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
            )
            .padding(inset)
        }
        .allowsHitTesting(false)
    }

    private func handleSurfaceDrop(providers: [NSItemProvider]) -> Bool {
        guard controller.cachedClosedReason == nil else { return false }

        #if os(macOS)
        // Fast path on macOS: inspect the live AppKit drag pasteboard first so internal drags
        // from NyaFilesUI (`NyaPasteboardType.fileRefs`) and Photos promises work with zero transfer.
        let dragPB = NSPasteboard(name: .drag)
        if let payload = store.fileClipboard.readPayload(
            from: dragPB,
            allowImageWhenPlainTextPresent: true
        ) {
            controller.ingestClipboardPayload(payload, store: store)
            controller.requestComposerFocus()
            return true
        }
        let promises = store.fileClipboard.readFilePromises(from: dragPB)
        if !promises.isEmpty {
            let clipboardSvc = store.fileClipboard
            Task { @MainActor in
                if let payload = await clipboardSvc.receiveFilePromises(promises), !payload.isEmpty {
                    controller.ingestClipboardPayload(payload, store: store)
                    controller.requestComposerFocus()
                }
            }
            return true
        }
        #endif

        guard !providers.isEmpty else { return false }
        var handled = false
        let batchTs = Int(Date().timeIntervalSince1970)

        for (idx, provider) in providers.enumerated() {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                #if os(iOS)
                provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { tempURL, _ in
                    guard let tempURL else { return }
                    let stagingDir = FileManager.default.temporaryDirectory
                        .appendingPathComponent("nya-drop-\(UUID().uuidString)", isDirectory: true)
                    try? FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                    let destURL = stagingDir.appendingPathComponent(tempURL.lastPathComponent)
                    do {
                        try FileManager.default.copyItem(at: tempURL, to: destURL)
                    } catch {
                        try? FileManager.default.removeItem(at: stagingDir)
                        return
                    }
                    Task { @MainActor in
                        controller.ingestClipboardPayload(.localURLs([destURL], cleanupDirectories: [stagingDir]), store: store)
                        controller.requestComposerFocus()
                    }
                }
                #else
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let url: URL? = {
                        if let u = item as? URL { return u }
                        if let data = item as? Data, let s = String(data: data, encoding: .utf8) {
                            return URL(string: s)
                        }
                        if let s = item as? String { return URL(string: s) }
                        return nil
                    }()
                    guard let url, url.isFileURL else { return }
                    Task { @MainActor in
                        controller.ingestClipboardPayload(.localURLs([url]), store: store)
                        controller.requestComposerFocus()
                    }
                }
                #endif
            } else if let passthrough = FileClipboardService.passthroughImageTypes.first(where: {
                provider.hasItemConformingToTypeIdentifier($0.type.identifier)
            }) {
                handled = true
                let ext = passthrough.fileExtension
                provider.loadDataRepresentation(forTypeIdentifier: passthrough.type.identifier) { data, _ in
                    guard let data, !data.isEmpty else { return }
                    let fileName = "drop-\(batchTs)-\(idx + 1).\(ext)"
                    Task { @MainActor in
                        controller.ingestClipboardPayload(.imageData(data, fileName: fileName), store: store)
                        controller.requestComposerFocus()
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                handled = true
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data, !data.isEmpty else { return }
                    // Transcode HEIC/TIFF/generic image bytes to PNG so MIME matches bytes strictly!
                    let pngData = AgentComposerItem.transcodeToPNG(data) ?? data
                    let fileName = "drop-\(batchTs)-\(idx + 1).png"
                    Task { @MainActor in
                        controller.ingestClipboardPayload(.imageData(pngData, fileName: fileName), store: store)
                        controller.requestComposerFocus()
                    }
                }
            }
        }
        return handled
    }
}

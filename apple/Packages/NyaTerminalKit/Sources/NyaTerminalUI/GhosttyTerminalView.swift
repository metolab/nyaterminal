import Foundation
import GhosttyTerminal
import NyaCore
import os
import SwiftUI

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Curated Light & Dark terminal palettes matching legacy NyaTerminal.
private struct NyaTerminalPalette {
    let background: String
    let foreground: String
    let cursor: String
    let selection: String
    let minimumContrast: Double
    let ansi: [String]

    static let light = NyaTerminalPalette(
        background: "FBFBFA",
        foreground: "1F2328",
        cursor: "1F6FEB",
        selection: "C8DAF8",
        minimumContrast: 3,
        ansi: [
            "#24292F", "#B3261E", "#2A7D2E", "#946100", "#0B5CAD", "#7A3E9D", "#0A7A8C", "#6E7781",
            "#57606A", "#D1242F", "#3A9A3F", "#B58105", "#1F6FEB", "#A347BA", "#118EA3", "#8C959F",
        ]
    )

    static let dark = NyaTerminalPalette(
        background: "1C1E22",
        foreground: "D8DADD",
        cursor: "D8DADD",
        selection: "3A4A63",
        minimumContrast: 3,
        ansi: [
            "#32363C", "#F0716B", "#7FC97F", "#E5C07B", "#6CB0F2", "#C792EA", "#6CCFD8", "#C9CDD2",
            "#5C6370", "#FF8A84", "#98DB98", "#F2D08A", "#8AC2F7", "#D6A8F0", "#8ADDE5", "#F2F3F4",
        ]
    )

    func makeConfiguration() -> TerminalConfiguration {
        TerminalConfiguration { b in
            b.withBackground(background)
            b.withForeground(foreground)
            b.withCursorColor(cursor)
            b.withSelectionBackground(selection)
            b.withMinimumContrast(minimumContrast)
            for (idx, color) in ansi.enumerated() {
                b.withPalette(idx, color: color)
            }
        }
    }
}

/// Shared Ghostty `TerminalController` managing Metal pipelines, bundled fonts, palettes,
/// live macOS `NSApp.appearance` sync, and live preference updates.
@MainActor
public final class SharedGhosttyController {
    public static let shared = SharedGhosttyController()

    public let controller: TerminalController
    private var activeSessions: [WeakSessionBox] = []
    private var hasAppliedInitialPrefs = false

    private struct WeakSessionBox {
        weak var value: GhosttyWindowSession?
    }

    private init() {
        // Register bundled programming & CJK fonts with CoreText BEFORE Ghostty loads its config.
        BundledFonts.register()

        // Keep font-family out of baseConfig because Ghostty appends repeated font-family entries;
        // `apply(_:)` sets the exact ordered [primary, cjk] font list cleanly.
        // Note: `super+v` is intentionally omitted here so `NyaMacTerminalView` can upload clipboard
        // screenshots & remote Finder files cleanly and delegate normal text paste to Ghostty's
        // `paste_from_clipboard` (preserving bracketed paste).
        let baseConfig = TerminalConfiguration(startingFrom: .default) { builder in
            builder.withCursorStyleBlink(false)
            builder.withWindowPaddingX(4)
            builder.withWindowPaddingY(2)
            // Native 120fps local GPU scrollback hydrated from nyaterminald on cold attach.
            builder.withCustom("scrollback-limit", "10000")
            builder.withCustom("link-previews", "true")
            builder.withCustom("keybind", "clear")
            builder.withCustom("keybind", "super+c=copy_to_clipboard")
            builder.withCustom("keybind", "super+a=select_all")
        }
        let theme = TerminalTheme(
            light: NyaTerminalPalette.light.makeConfiguration(),
            dark: NyaTerminalPalette.dark.makeConfiguration()
        )
        self.controller = TerminalController(configuration: baseConfig, theme: theme)
    }

    public func ensureApplied(_ preferences: AppPreferences) {
        if !hasAppliedInitialPrefs {
            apply(preferences)
        }
    }

    public func register(_ session: GhosttyWindowSession, preferences: AppPreferences) {
        activeSessions.removeAll { $0.value == nil }
        activeSessions.append(WeakSessionBox(value: session))
        apply(preferences)
    }

    public func apply(_ preferences: AppPreferences) {
        BundledFonts.register()
        hasAppliedInitialPrefs = true

        #if canImport(AppKit)
        switch preferences.appearance {
        case .system:
            if NSApp.appearance != nil { NSApp.appearance = nil }
        case .dark:
            let dark = NSAppearance(named: .darkAqua)
            if NSApp.appearance?.name != .darkAqua { NSApp.appearance = dark }
        case .light:
            let light = NSAppearance(named: .aqua)
            if NSApp.appearance?.name != .aqua { NSApp.appearance = light }
        }
        #endif

        let primary = BundledFonts.resolvedPrimaryFamily(preferences.fontFamily)
        let cjk = BundledFonts.resolvedCJKFamily(preferences.cjkFontFamily)

        let overrides = TerminalConfiguration { builder in
            builder.withCustom("macos-option-as-alt", preferences.optionKey.ghosttyValue)
            builder.withCustom("copy-on-select", preferences.copyOnSelect ? "clipboard" : "false")
            builder.withCustom("clipboard-read", preferences.clipboardRead.ghosttyValue)
            builder.withCustom("clipboard-write", preferences.clipboardWrite.ghosttyValue)
            builder.withFontSize(preferences.fontSize)
            builder.withFontFamily(primary)
            if let cjk, cjk != primary {
                builder.withFontFamily(cjk)
            }
        }
        controller.setTerminalConfiguration(overrides)
        activeSessions.removeAll { $0.value == nil }
        for box in activeSessions {
            box.value?.resetFontSizeToConfig()
        }
    }
}

#if canImport(AppKit)
/// macOS `TerminalView` subclass adding native file/image drag-and-drop (reusing `NyaCore`'s shared
/// `FileClipboardService` & `FileTransferService`), smart `⌘V` interception (uploading clipboard
/// screenshots/Finder files & handling in-app copied/dragged files while preserving bracketed text paste),
/// and deferred programmatic focus replay when attached to a window.
public final class NyaMacTerminalView: TerminalView {
    var onCanAcceptDrag: ((NSPasteboard) -> Bool)?
    var onDroppedPasteboard: ((NSPasteboard) -> Bool)?
    /// Returns `true` if clipboard contained files or image handled natively; `false` falls back to Ghostty text paste.
    var onSmartPaste: (() -> Bool)?

    private var pendingFocus = false

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([NyaPasteboardType.fileRefs, .fileURL, .png, .tiff])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func requestFocusWhenReady() {
        if window != nil {
            pendingFocus = false
            _ = acquireProgrammaticFocus()
        } else {
            pendingFocus = true
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil && pendingFocus {
            pendingFocus = false
            DispatchQueue.main.async { [weak self] in
                _ = self?.acquireProgrammaticFocus()
            }
        }
    }

    public override func magnify(with event: NSEvent) {
        // Terminal font size strictly follows Settings; ignore trackpad pinch-to-zoom gestures.
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown,
           window?.firstResponder === self {
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "v" {
                handleSmartPaste()
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    @objc public override func paste(_ sender: Any?) {
        handleSmartPaste()
    }

    private func handleSmartPaste() {
        if onSmartPaste?() == true {
            return
        }
        // Normal text paste → Ghostty's native `paste_from_clipboard` (preserves bracketed paste).
        performBindingAction("paste_from_clipboard")
    }

    public override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if onCanAcceptDrag?(sender.draggingPasteboard) == true {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    public override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if onCanAcceptDrag?(sender.draggingPasteboard) == true {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    public override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if onCanAcceptDrag?(sender.draggingPasteboard) == true {
            return true
        }
        return super.prepareForDragOperation(sender)
    }

    public override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if onDroppedPasteboard?(sender.draggingPasteboard) == true {
            return true
        }
        return super.performDragOperation(sender)
    }
}
#endif

/// Manages one live `libghostty` surface attached to a persistent `nyaterminald` window
/// via our zero-overhead C-ABI fast path.
@MainActor
public final class GhosttyWindowSession:
    NSObject,
    ObservableObject,
    TerminalSurfaceOpenURLDelegate,
    TerminalSurfaceHoverLinkDelegate,
    TerminalSurfaceClipboardConfirmationDelegate,
    TerminalSurfaceProgressReportDelegate
{
    public let nodeId: String
    public let windowId: String
    public let session: InMemoryTerminalSession
    #if canImport(AppKit)
    public let surfaceView: NyaMacTerminalView
    #elseif canImport(UIKit)
    public let surfaceView: NyaIOSTerminalView
    #else
    public let surfaceView: TerminalView
    #endif

    @Published public private(set) var remoteCols: UInt16 = 0
    @Published public private(set) var remoteRows: UInt16 = 0
    @Published public private(set) var activeController: String?
    @Published public private(set) var isClosed: Bool = false
    @Published public private(set) var lastExitCode: Int32?
    @Published public private(set) var dropStatusMessage: String?
    @Published public private(set) var dropErrorMessage: String?
    @Published public private(set) var attachErrorMessage: String?
    @Published public private(set) var hoveredURL: String?
    @Published public private(set) var pendingClipboardRequest: TerminalClipboardConfirmationRequest?
    @Published public private(set) var progressState: TerminalProgressState?
    @Published public private(set) var progressPercent: Int?
    @Published public private(set) var isDirectKeyboardActive: Bool = false

    private struct OwnershipGateState {
        var isConfirmedController: Bool = false
        var isActiveInUI: Bool = true
    }

    private weak var store: FleetStore?
    private var clipboardRequestQueue: [TerminalClipboardConfirmationRequest] = []
    private let fastPathBox = OSAllocatedUnfairLock<TerminalFastPathBridge?>(initialState: nil)
    private let streamTokenBox = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
    private let ownershipBox = OSAllocatedUnfairLock<OwnershipGateState>(initialState: OwnershipGateState())
    private var attachTask: Task<Void, Never>?
    private var initialAttachFallbackTask: Task<Void, Never>?
    private var attachGeneration: UInt64 = 0
    private var errorDismissTask: Task<Void, Never>?
    private var waitingForInitialViewport: Bool = false
    private var hasMeasuredViewport: Bool = false
    private var localCols: UInt16 = 0
    private var localRows: UInt16 = 0
    private var lastSentCols: UInt16 = 0
    private var lastSentRows: UInt16 = 0
    private var resizeDebounceTask: Task<Void, Never>?
    private var onOpenPath: ((String, Int?) -> Void)?
    private var isProbingLinkHover: Bool = false
    private var probedHoverURL: String?

    public init(
        store: FleetStore,
        nodeId: String,
        windowId: String,
        onOpenPath: ((String, Int?) -> Void)? = nil
    ) {
        self.store = store
        self.nodeId = nodeId
        self.windowId = windowId
        self.onOpenPath = onOpenPath

        let fpBox = self.fastPathBox
        let ownBox = self.ownershipBox
        let resizeRef = OSAllocatedUnfairLock<((UInt16, UInt16) -> Void)?>(initialState: nil)

        let memSession = InMemoryTerminalSession(
            write: { data in
                // Under strict Last-Input-Wins, only genuine user input may claim ownership.
                // Automatic terminal-emulator writeback (DA1/DA2/DSR/CPR/DECRQM/OSC color/
                // Kitty query replies/focus reports/passive mouse hover) is forwarded ONLY
                // when this surface is both visible and the confirmed active controller —
                // eliminating multi-device resize ping-pong and duplicate escape replies.
                if !TerminalInputClassifier.isGenuineUserInput(data) {
                    let allowed = ownBox.withLock { $0.isConfirmedController && $0.isActiveInUI }
                    guard allowed else { return }
                }
                fpBox.withLock { $0 }?.writeInput(data)
            },
            resize: { viewport in
                let cols = UInt16(clamping: viewport.columns)
                let rows = UInt16(clamping: viewport.rows)
                resizeRef.withLock { $0 }?(cols, rows)
            },
            suppressesPixelOnlyResizes: true
        )
        self.session = memSession

        #if canImport(AppKit)
        let view = NyaMacTerminalView(frame: .zero)
        #elseif canImport(UIKit)
        let view = NyaIOSTerminalView(frame: .zero)
        view.inputAccessoryItems = [
            .esc, .ctrl, .alt, .tab, .divider,
            .arrowLeft, .arrowUp, .arrowDown, .arrowRight, .divider,
            .symbol("|"), .symbol("/"), .symbol("~"), .symbol("-"), .divider,
            .paste,
        ]
        #else
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 760, height: 500))
        #endif
        SharedGhosttyController.shared.ensureApplied(store.preferences)
        view.controller = SharedGhosttyController.shared.controller
        // Leave `fontSize: nil` so every surface inherits `controller.configuredFontSize`
        // directly from Settings and updates automatically on every config reload.
        view.configuration = TerminalSurfaceOptions(
            backend: .inMemory(memSession)
        )
        self.surfaceView = view

        super.init()
        view.delegate = self

        #if canImport(AppKit)
        view.onCanAcceptDrag = { [weak self] pb in
            self?.store?.fileClipboard.hasPasteableFileOrImage(in: pb) ?? false
        }
        view.onDroppedPasteboard = { [weak self] pb in
            self?.handleDroppedPasteboard(pb) ?? false
        }
        view.onSmartPaste = { [weak self] in
            self?.tryHandleClipboardFileOrImage() ?? false
        }
        #elseif canImport(UIKit)
        view.onSmartPaste = { [weak self] in
            self?.tryHandleIOSClipboardImage() ?? false
        }
        view.onReadViewportLines = { [weak self] in
            self?.session.readViewportText()?.components(separatedBy: "\n") ?? []
        }
        view.onProbeLinkAtPoint = { [weak self] cell, grid, lines in
            self?.detectLinkAtCell(cell, grid: grid, viewportLines: lines)
        }
        view.onOpenDetectedLink = { [weak self] link in
            self?.terminalDidRequestOpenURL(
                link.url,
                kind: link.source == .ghostty ? .text : .unknown
            )
        }
        view.onDirectFocusChanged = { [weak self] active in
            self?.isDirectKeyboardActive = active
        }
        #endif

        resizeRef.withLock {
            $0 = { [weak self] cols, rows in
                Task { @MainActor [weak self] in
                    self?.handleLocalViewportResize(cols: cols, rows: rows)
                }
            }
        }

        // Wire Ghostty backpressure watermarks directly into Rust's pause-aware credit replenishment!
        memSession.setOutputBacklogHandler(highWater: 256 * 1024, lowWater: 64 * 1024) { backlogged in
            fpBox.withLock { $0 }?.setPaused(backlogged)
        }

        SharedGhosttyController.shared.register(self, preferences: store.preferences)
        scheduleInitialAttach()
    }

    public var isAttached: Bool {
        streamTokenBox.withLock { $0 != nil }
    }

    public var currentViewportSize: (cols: UInt16, rows: UInt16)? {
        guard hasMeasuredViewport, localCols >= 10, localRows >= 4 else { return nil }
        return (localCols, localRows)
    }

    public func setActiveInUI(_ active: Bool) {
        ownershipBox.withLock { $0.isActiveInUI = active }
    }

    public nonisolated static func controllerMatchesSelf(
        controller: String?,
        nodeId: String,
        localNodeId: String?
    ) -> Bool {
        guard let ctrl = controller, !ctrl.isEmpty else { return false }
        if let local = localNodeId, !local.isEmpty, ctrl == local {
            return true
        }
        return false
    }

    public var isOwnedByOther: Bool {
        guard let ctrl = activeController, !ctrl.isEmpty else { return false }
        return !Self.controllerMatchesSelf(
            controller: ctrl,
            nodeId: nodeId,
            localNodeId: store?.localNodeId
        )
    }

    public var isControlledByOther: Bool {
        guard isOwnedByOther, hasMeasuredViewport, remoteCols > 0, remoteRows > 0 else {
            return false
        }
        return remoteCols != localCols || remoteRows != localRows
    }

    public var controllerDisplayName: String {
        guard let ctrl = activeController, !ctrl.isEmpty else { return "Another device" }
        if let exact = store?.nodes.first(where: { $0.nodeId == ctrl }) {
            return exact.displayName
        }
        if let localRange = ctrl.range(of: "-local-") {
            let hostPrefix = String(ctrl[..<localRange.lowerBound])
            if let host = store?.nodes.first(where: { $0.nodeId == hostPrefix }) {
                return host.displayName
            }
        }
        return "Another device"
    }

    public func reattach() {
        detach()
        isClosed = false
        lastExitCode = nil
        attachErrorMessage = nil
        attach()
    }

    public func resetFontSizeToConfig() {
        surfaceView.performBindingAction("reset_font_size")
    }

    private func syncViewportBeforeUserInputIfNeeded() {
        // Ensure the daemon knows our exact latest viewport before taking Last-Input-Wins control.
        if hasMeasuredViewport,
           let token = streamTokenBox.withLock({ $0 }),
           (localCols != lastSentCols || localRows != lastSentRows) {
            resizeDebounceTask?.cancel()
            lastSentCols = localCols
            lastSentRows = localRows
            store?.resizeTerminal(streamToken: token, cols: localCols, rows: localRows, takeControl: false)
        }
    }

    public func sendRawText(_ text: String) {
        guard let data = text.data(using: .utf8), !data.isEmpty else { return }
        syncViewportBeforeUserInputIfNeeded()
        fastPathBox.withLock { $0 }?.writeInput(data)
    }

    /// Pastes text through Ghostty's text/paste path (`ghostty_surface_text`), preserving
    /// bracketed-paste framing (`ESC[200~ ... ESC[201~`) whenever the active terminal program
    /// (e.g. Claude Code, Codex, zsh, vim) has enabled DECSET `?2004`.
    /// Falls back to `sendRawText` only if the Ghostty surface is not yet realized.
    public func pasteText(_ text: String) {
        guard !text.isEmpty else { return }
        syncViewportBeforeUserInputIfNeeded()
        if !surfaceView.paste(text: text) {
            sendRawText(text)
        }
    }

    public func takeSizeControl() {
        guard let token = streamTokenBox.withLock({ $0 }) else { return }
        let targetCols = hasMeasuredViewport ? localCols : 100
        let targetRows = hasMeasuredViewport ? localRows : 30
        resizeDebounceTask?.cancel()
        lastSentCols = targetCols
        lastSentRows = targetRows
        store?.resizeTerminal(streamToken: token, cols: targetCols, rows: targetRows, takeControl: true)
    }

    public func focusTerminal() {
        #if canImport(AppKit)
        surfaceView.requestFocusWhenReady()
        #else
        _ = surfaceView.acquireProgrammaticFocus()
        #endif
    }

    public func viewportText() -> String? {
        session.waitForPendingOutput()
        return session.readViewportText()
    }

    private func showDropError(_ message: String) {
        dropErrorMessage = message
        errorDismissTask?.cancel()
        errorDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if !Task.isCancelled {
                self?.dropErrorMessage = nil
            }
        }
    }

    #if canImport(AppKit)
    /// Unified file/folder/image ingestion shared with the File Manager via `NyaCore`:
    /// - Same-node files copied/dragged from File Manager paste their escaped path with zero transfer!
    /// - Remote uploads, recursive folders, cross-host copies, and screenshots stream via `FileTransferService`.
    public func handleDroppedFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        ingestTerminalPayload(.localURLs(urls))
    }

    private func handleDroppedPasteboard(_ pasteboard: NSPasteboard) -> Bool {
        guard let store,
              let payload = store.fileClipboard.readPayload(
                  from: pasteboard,
                  allowImageWhenPlainTextPresent: true
              )
        else { return false }
        ingestTerminalPayload(payload)
        return true
    }

    /// Checks whether the clipboard holds NyaTerminal files, Finder file URLs, or an image (screenshot).
    /// Returns `true` if handled via shared `FileTransferService`, `false` if normal text should be pasted.
    private func tryHandleClipboardFileOrImage() -> Bool {
        guard let store,
              let payload = store.fileClipboard.readPayload(
                  from: .general,
                  allowImageWhenPlainTextPresent: false
              )
        else { return false }
        ingestTerminalPayload(payload)
        return true
    }

    /// Menu command (⇧⌘V): explicitly pastes clipboard files or image via shared `FileTransferService`,
    /// or delegates plain text to Ghostty's native bracketed paste.
    public func pasteClipboardFileOrImage() {
        if let store,
           let payload = store.fileClipboard.readPayload(
               from: .general,
               allowImageWhenPlainTextPresent: true
           ) {
            ingestTerminalPayload(payload)
            return
        }
        surfaceView.performBindingAction("paste_from_clipboard")
    }
    #elseif canImport(UIKit)
    /// Checks whether the iOS pasteboard holds an image (without plain text) using non-prompting
    /// `hasStrings`/`hasImages` flags first, uploading it to the target host and pasting the
    /// remote path via bracketed paste so remote TUI agents recognize it as an image attachment.
    private func tryHandleIOSClipboardImage() -> Bool {
        let pb = UIPasteboard.general
        guard !pb.hasStrings, pb.hasImages,
              let store,
              let payload = store.fileClipboard.readPayload(allowImageWhenPlainTextPresent: false)
        else { return false }
        ingestTerminalPayload(payload)
        return true
    }
    #endif

    private func ingestTerminalPayload(_ payload: ClipboardFilePayload) {
        guard let store else { return }
        let targetNode = nodeId

        // Instant zero-async fast path when all refs are already on this exact host (no transfer needed!).
        if case .nyaFiles(let refs) = payload, refs.allSatisfy({ $0.nodeId == targetNode }) {
            let escaped = refs.map { shellQuotePath($0.path) }.joined(separator: " ")
            pasteText(escaped)
            return
        }

        dropErrorMessage = nil
        switch payload {
        case .imageData:
            dropStatusMessage = "Uploading image…"
        default:
            let count = payload.itemCount
            dropStatusMessage = count == 1 ? "Transferring 1 item…" : "Transferring \(count) items…"
        }

        let transferSvc = store.fileTransfer
        Task { @MainActor [weak self] in
            do {
                let paths = try await transferSvc.ingestForTerminal(
                    payload: payload,
                    targetNodeId: targetNode
                )
                if !paths.isEmpty {
                    let escaped = paths.map(shellQuotePath).joined(separator: " ")
                    self?.pasteText(escaped)
                }
            } catch {
                self?.showDropError("Transfer failed — \(error.localizedDescription)")
            }
            self?.dropStatusMessage = nil
        }
    }

    private func scheduleInitialAttach() {
        if hasMeasuredViewport {
            attach()
            return
        }
        waitingForInitialViewport = true
        initialAttachFallbackTask?.cancel()
        initialAttachFallbackTask = Task { @MainActor [weak self] in
            // Wait briefly (120ms) for Ghostty's first real layout pass so we never send dummy
            // 100×30 dimensions on initial attach, while still supporting headless tests.
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self, !Task.isCancelled, self.waitingForInitialViewport else { return }
            self.waitingForInitialViewport = false
            self.attach()
        }
    }

    private func attach() {
        guard let store else { return }
        waitingForInitialViewport = false
        initialAttachFallbackTask?.cancel()
        initialAttachFallbackTask = nil
        attachGeneration &+= 1
        let gen = attachGeneration
        attachTask?.cancel()
        attachErrorMessage = nil
        ownershipBox.withLock { $0.isConfirmedController = false }

        let nid = nodeId
        let wid = windowId
        let attachCols = hasMeasuredViewport ? localCols : 100
        let attachRows = hasMeasuredViewport ? localRows : 30

        attachTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                // Always attach passively (`takeControl: false`): under Last-Input-Wins,
                // merely opening or reconnecting a terminal never steals ownership or size
                // from another active device.
                let token = try await store.attachTerminal(
                    nodeId: nid,
                    windowId: wid,
                    cols: attachCols,
                    rows: attachRows,
                    takeControl: false
                )
                // Guard against detach/reattach racing while `attachTerminal` was in flight!
                guard !Task.isCancelled, self.attachGeneration == gen else {
                    store.detachTerminal(streamToken: token)
                    return
                }

                self.streamTokenBox.withLock { $0 = token }
                self.lastSentCols = attachCols
                self.lastSentRows = attachRows

                let ghosttySession = self.session
                let ownBox = self.ownershipBox
                let bridge = TerminalFastPathBridge(
                    streamToken: token,
                    onBytes: { data, _, _ in
                        ghosttySession.receive(data)
                    },
                    onResize: { [weak self, weak store] c, r, ctrl in
                        // Update ownership synchronously on the pump thread BEFORE subsequent
                        // `onBytes` chunks are fed into Ghostty, preventing any race condition!
                        let isSelf = Self.controllerMatchesSelf(
                            controller: ctrl,
                            nodeId: nid,
                            localNodeId: store?.threadSafeLocalNodeId
                        )
                        ownBox.withLock { $0.isConfirmedController = isSelf }
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.remoteCols = c
                            self.remoteRows = r
                            self.activeController = ctrl
                        }
                    },
                    onClosed: { [weak self] code in
                        Task { @MainActor [weak self] in
                            self?.isClosed = true
                            self?.lastExitCode = code
                        }
                    }
                )
                self.fastPathBox.withLock { $0 = bridge }

                // If the real viewport layout settled while `attachTerminal` was in flight,
                // immediately report passive dimensions so the daemon has our exact size ready.
                if self.hasMeasuredViewport,
                   (self.localCols != attachCols || self.localRows != attachRows) {
                    self.lastSentCols = self.localCols
                    self.lastSentRows = self.localRows
                    store.resizeTerminal(
                        streamToken: token,
                        cols: self.localCols,
                        rows: self.localRows,
                        takeControl: false
                    )
                }

                store.acknowledgeAgent(nodeId: nid, windowId: wid)
            } catch {
                guard !Task.isCancelled, self.attachGeneration == gen else { return }
                self.attachErrorMessage = error.localizedDescription
            }
        }
    }

    private func handleLocalViewportResize(cols: UInt16, rows: UInt16) {
        guard cols >= 10, rows >= 4 else { return }
        localCols = cols
        localRows = rows
        hasMeasuredViewport = true

        if waitingForInitialViewport {
            waitingForInitialViewport = false
            initialAttachFallbackTask?.cancel()
            initialAttachFallbackTask = nil
            attach()
            return
        }

        resizeDebounceTask?.cancel()
        resizeDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 40_000_000)
            guard let self, !Task.isCancelled, let token = self.streamTokenBox.withLock({ $0 }) else { return }
            guard cols != self.lastSentCols || rows != self.lastSentRows else { return }
            self.lastSentCols = cols
            self.lastSentRows = rows
            // Always report passive dimensions (`takeControl: false`). The daemon updates our
            // subscriber dimensions without disturbing another controller, and resizes the PTY
            // immediately if THIS device already holds ownership.
            self.store?.resizeTerminal(streamToken: token, cols: cols, rows: rows, takeControl: false)
        }
    }

    public func detach() {
        waitingForInitialViewport = false
        initialAttachFallbackTask?.cancel()
        initialAttachFallbackTask = nil
        attachGeneration &+= 1
        attachTask?.cancel()
        attachTask = nil
        resizeDebounceTask?.cancel()
        resizeDebounceTask = nil
        errorDismissTask?.cancel()
        errorDismissTask = nil
        hoveredURL = nil
        ownershipBox.withLock { $0.isConfirmedController = false }
        denyAllClipboardRequests()

        let bridge = fastPathBox.withLock { val -> TerminalFastPathBridge? in
            let prev = val
            val = nil
            return prev
        }
        bridge?.invalidate()
        let token = streamTokenBox.withLock { val -> UInt64? in
            let prev = val
            val = nil
            return prev
        }
        if let token {
            store?.detachTerminal(streamToken: token)
        }
    }

    deinit {
        initialAttachFallbackTask?.cancel()
        attachTask?.cancel()
        resizeDebounceTask?.cancel()
        errorDismissTask?.cancel()
        let bridge = fastPathBox.withLock { val -> TerminalFastPathBridge? in
            let prev = val
            val = nil
            return prev
        }
        bridge?.invalidate()
        let token = streamTokenBox.withLock { val -> UInt64? in
            let prev = val
            val = nil
            return prev
        }
        if let token, let storeRef = store {
            Task { @MainActor in
                storeRef.detachTerminal(streamToken: token)
            }
        }
    }

    // MARK: - TerminalSurfaceHoverLinkDelegate (OSC 8 & URL hover preview)

    public func terminalDidUpdateHoverLink(_ url: String?) {
        let trimmed = url?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = (trimmed?.isEmpty == false) ? trimmed : nil
        if isProbingLinkHover {
            probedHoverURL = normalized
            return
        }
        hoveredURL = normalized
    }

    #if canImport(UIKit)
    private func detectLinkAtCell(
        _ cell: TerminalViewportCell,
        grid: TerminalViewportGridGeometry,
        viewportLines: [String]
    ) -> TerminalDetectedLink? {
        guard let surface = surfaceView.surface else { return nil }
        // Avoid injecting stray mouse-move reports into mouse-captured TUIs (vim/tmux/htop).
        if surface.isMouseCaptured {
            return TerminalLinkDetector.detect(
                atColumn: cell.column,
                row: cell.row,
                columns: grid.columns,
                rows: grid.rows,
                viewportLines: viewportLines,
                probeGhosttyCell: nil
            )
        }

        isProbingLinkHover = true
        probedHoverURL = nil
        let clearMods: TerminalInputModifiers = []
        let probeMods: TerminalInputModifiers = .super_
        defer {
            surface.sendMousePos(x: -1, y: -1, modifiers: clearMods)
            probedHoverURL = nil
            isProbingLinkHover = false
        }
        // Reset Ghostty's cached mouse position once before probing so the first cell is never skipped.
        surface.sendMousePos(x: -1, y: -1, modifiers: clearMods)

        return TerminalLinkDetector.detect(
            atColumn: cell.column,
            row: cell.row,
            columns: grid.columns,
            rows: grid.rows,
            viewportLines: viewportLines,
            probeGhosttyCell: { [weak self] col, row in
                guard let self, let surface = self.surfaceView.surface else { return nil }
                let center = grid.center(forColumn: col, row: row)
                surface.sendMousePos(x: Double(center.x), y: Double(center.y), modifiers: probeMods)
                return self.probedHoverURL
            }
        )
    }
    #endif

    // MARK: - TerminalSurfaceClipboardConfirmationDelegate (OSC 52 read/write & unsafe paste)

    public func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardConfirmationRequest) {
        if pendingClipboardRequest == nil {
            pendingClipboardRequest = request
        } else {
            clipboardRequestQueue.append(request)
        }
    }

    public func resolveClipboardConfirmation(allow: Bool) {
        guard let current = pendingClipboardRequest else { return }
        pendingClipboardRequest = clipboardRequestQueue.isEmpty ? nil : clipboardRequestQueue.removeFirst()
        current.respond(allow: allow)
    }

    private func denyAllClipboardRequests() {
        if let current = pendingClipboardRequest {
            pendingClipboardRequest = nil
            current.respond(allow: false)
        }
        let queued = clipboardRequestQueue
        clipboardRequestQueue.removeAll()
        for req in queued {
            req.respond(allow: false)
        }
    }

    // MARK: - TerminalSurfaceProgressReportDelegate (OSC 9;4 live progress bar)

    public func terminalDidReportProgress(state: TerminalProgressState, percent: Int?) {
        if state == .remove {
            progressState = nil
            progressPercent = nil
        } else {
            progressState = state
            progressPercent = percent
        }
    }

    // MARK: - TerminalSurfaceOpenURLDelegate

    public func terminalDidRequestOpenURL(_ url: String, kind: TerminalOpenURLKind) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mailto:") {
            let parsed = URL(string: trimmed)
                ?? trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:))
            if let parsed {
                #if canImport(AppKit)
                NSWorkspace.shared.open(parsed)
                #elseif canImport(UIKit)
                UIApplication.shared.open(parsed)
                #endif
                return
            }
        }
        let cwd = store?.nodes
            .first(where: { $0.nodeId == nodeId })?
            .windows.first(where: { $0.windowId == windowId })?
            .cwd
        let (path, line) = Self.parseFilePathAndLine(trimmed, relativeTo: cwd)
        onOpenPath?(path, line)
    }

    public static func parseFilePathAndLine(_ raw: String, relativeTo cwd: String?) -> (String, Int?) {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("file://") {
            if let parsed = URL(string: cleaned), !parsed.path.isEmpty {
                cleaned = parsed.path
            } else {
                cleaned = cleaned.replacingOccurrences(of: "file://", with: "")
                cleaned = cleaned.removingPercentEncoding ?? cleaned
            }
        }
        // Parse trailing `:line` or `:line:col` cleanly while preserving colons earlier in paths.
        var pathPart = cleaned
        var lineNum: Int?
        let parts = cleaned.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count >= 3, let col = Int(parts[parts.count - 1]), col >= 0,
           let line = Int(parts[parts.count - 2]), line > 0 {
            pathPart = parts.dropLast(2).joined(separator: ":")
            lineNum = line
        } else if parts.count >= 2, let line = Int(parts[parts.count - 1]), line > 0 {
            pathPart = parts.dropLast().joined(separator: ":")
            lineNum = line
        }
        if !pathPart.hasPrefix("/") && !pathPart.hasPrefix("~"), let cwd, !cwd.isEmpty {
            let normalized = pathPart.hasPrefix("./") ? String(pathPart.dropFirst(2)) : pathPart
            pathPart = URL(fileURLWithPath: cwd).appendingPathComponent(normalized).path
        }
        return (pathPart, lineNum)
    }
}

#if canImport(AppKit)
private struct GhosttyPlatformRepresentable: NSViewRepresentable {
    let view: NyaMacTerminalView

    func makeNSView(context: Context) -> NyaMacTerminalView {
        view
    }

    func updateNSView(_ nsView: NyaMacTerminalView, context: Context) {}
}
#elseif canImport(UIKit)
private struct GhosttyPlatformRepresentable: UIViewRepresentable {
    let view: NyaIOSTerminalView

    func makeUIView(context: Context) -> NyaIOSTerminalView {
        view
    }

    func updateUIView(_ uiView: NyaIOSTerminalView, context: Context) {}
}
#endif

/// Full-bleed terminal container combining the Metal `libghostty` view, bottom floating overlays
/// (multi-screen Active-Writer-Wins takeover, upload status/errors, exited/retry actions — never
/// colliding with traffic lights or top-right toolbar buttons), and iOS Compose Bar.
public struct NyaTerminalSurface: View {
    @ObservedObject private var session: GhosttyWindowSession
    private let onCloseWindow: (() -> Void)?
    private let onNewWindow: (() -> Void)?
    #if os(iOS)
    private let showComposeBar: Bool
    private let onToggleComposeBar: (() -> Void)?
    #endif

    public init(
        session: GhosttyWindowSession,
        showComposeBar: Bool = true,
        onToggleComposeBar: (() -> Void)? = nil,
        onCloseWindow: (() -> Void)? = nil,
        onNewWindow: (() -> Void)? = nil
    ) {
        self.session = session
        #if os(iOS)
        self.showComposeBar = showComposeBar
        self.onToggleComposeBar = onToggleComposeBar
        #endif
        self.onCloseWindow = onCloseWindow
        self.onNewWindow = onNewWindow
    }

    public var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                GhosttyPlatformRepresentable(view: session.surfaceView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if let pState = session.progressState {
                    VStack(spacing: 0) {
                        TerminalSurfaceProgressBar(state: pState, percent: session.progressPercent)
                        Spacer(minLength: 0)
                    }
                    .allowsHitTesting(false)
                }

                if let hoverURL = session.hoveredURL {
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                        HStack(spacing: 0) {
                            HStack(spacing: 5) {
                                Image(systemName: hoverURL.hasPrefix("http") ? "link" : "doc.text")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(hoverURL)
                                    .font(.caption2.monospaced())
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(.separator.opacity(0.35), lineWidth: 0.5)
                            )
                            Spacer(minLength: 0)
                        }
                    }
                    .padding(.leading, 10)
                    .padding(.bottom, session.isControlledByOther ? 46 : 8)
                    .allowsHitTesting(false)
                }

                VStack(spacing: 8) {
                    if let clipReq = session.pendingClipboardRequest {
                        ClipboardConfirmationCard(request: clipReq) { allowed in
                            session.resolveClipboardConfirmation(allow: allowed)
                        }
                    }

                    if let dropErr = session.dropErrorMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(dropErr)
                                .font(.caption)
                                .lineLimit(2)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.separator.opacity(0.35), lineWidth: 0.5))
                    } else if let dropMsg = session.dropStatusMessage {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(dropMsg).font(.caption)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.separator.opacity(0.35), lineWidth: 0.5))
                    }

                    if let attachErr = session.attachErrorMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "wifi.exclamationmark")
                                .foregroundStyle(.orange)
                            Text("Attach failed: \(attachErr)")
                                .font(.caption)
                                .lineLimit(1)
                            Button("Retry") {
                                session.reattach()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.separator.opacity(0.35), lineWidth: 0.5))
                    } else if session.isClosed {
                        HStack(spacing: 8) {
                            Text("Process exited (\(session.lastExitCode ?? 0))")
                                .font(.caption.monospaced())
                            if let onCloseWindow {
                                Button("Close", action: onCloseWindow)
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                            }
                            if let onNewWindow {
                                Button("New Window", action: onNewWindow)
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.mini)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.separator.opacity(0.35), lineWidth: 0.5))
                    } else if session.isControlledByOther {
                        HStack(spacing: 8) {
                            Image(systemName: "rectangle.on.rectangle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("\(session.controllerDisplayName) · \(session.remoteCols)×\(session.remoteRows)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Button {
                                session.takeSizeControl()
                            } label: {
                                #if os(iOS)
                                Text("Fit")
                                #else
                                Text("Fit This Screen")
                                #endif
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.separator.opacity(0.35), lineWidth: 0.5))
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .padding(.bottom, 12)
                .padding(.horizontal, 12)
                .animation(.easeOut(duration: 0.18), value: session.isControlledByOther)
            }

            #if os(iOS)
            if showComposeBar && !session.isDirectKeyboardActive {
                IOSComposeBar(
                    onSend: { text, withReturn in
                        session.sendRawText(withReturn ? text + "\r" : text)
                    },
                    onDirectKeyboard: {
                        session.focusTerminal()
                    },
                    onHideBar: onToggleComposeBar
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            #endif
        }
        #if os(iOS)
        .animation(.easeOut(duration: 0.16), value: session.isDirectKeyboardActive)
        #endif
        .onAppear {
            #if os(macOS)
            session.focusTerminal()
            #endif
        }
    }
}

private struct TerminalSurfaceProgressBar: View {
    let state: TerminalProgressState
    let percent: Int?

    private var tint: Color {
        switch state {
        case .set, .indeterminate: return .accentColor
        case .error: return .red
        case .pause: return .orange
        case .remove: return .clear
        }
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(tint.opacity(0.14))
                if state == .indeterminate {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { ctx in
                        let phase = ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                        let barWidth = max(geo.size.width * 0.28, 36)
                        let travel = geo.size.width + barWidth
                        Rectangle()
                            .fill(tint)
                            .frame(width: barWidth)
                            .offset(x: CGFloat(phase) * travel - barWidth)
                    }
                } else {
                    let frac = CGFloat(min(max(percent ?? 100, 0), 100)) / 100.0
                    Rectangle()
                        .fill(tint)
                        .frame(width: geo.size.width * frac)
                        .animation(.easeOut(duration: 0.15), value: frac)
                }
            }
        }
        .frame(height: 2.5)
        .clipped()
    }
}

private struct ClipboardConfirmationCard: View {
    let request: TerminalClipboardConfirmationRequest
    let onRespond: (Bool) -> Void

    private var titleText: String {
        switch request.kind {
        case .osc52Read:
            return "Terminal requested clipboard read (OSC 52)"
        case .osc52Write:
            return "Terminal requested clipboard copy (OSC 52)"
        case .paste:
            return "Confirm multiline clipboard paste"
        }
    }

    private var previewText: String {
        let cleaned = request.contents
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty { return "(empty)" }
        if cleaned.count <= 90 { return cleaned }
        return String(cleaned.prefix(90)) + "…"
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.on.clipboard")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(titleText)
                    .font(.caption.weight(.semibold))
                Text(previewText)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            Button("Deny") {
                onRespond(false)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            Button("Allow") {
                onRespond(true)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: 520)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.separator.opacity(0.45), lineWidth: 0.5)
        )
    }
}

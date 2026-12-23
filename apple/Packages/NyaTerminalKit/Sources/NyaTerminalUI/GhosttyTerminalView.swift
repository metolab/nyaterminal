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
    #if canImport(UIKit)
    public let heightHold = TerminalHeightHold()
    #endif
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
            // Ghostty's `scrollback-limit` is in bytes (default 10 MB); configure both byte and
            // line bounds explicitly so deep scrollback is preserved across fast resumes.
            builder.withCustom("scrollback-limit-bytes", "10000000")
            builder.withCustom("scrollback-limit-lines", "10000")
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
    /// Fires on direct mouse clicks inside this terminal surface.
    var onUserInteraction: (() -> Void)?
    /// Fires when the user scrolls the terminal viewport via mouse wheel or trackpad.
    var onUserScroll: (() -> Void)?

    private var pendingFocus = false

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // Remote sessions must upload files/images via FileTransferService rather than letting
        // AppTerminalView stage local macOS temp paths. Text and web URL drops still pass through.
        acceptsFileDrops = false
        registerForDraggedTypes(FileClipboardService.supportedDragTypes)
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

    public override func mouseDown(with event: NSEvent) {
        onUserInteraction?()
        super.mouseDown(with: event)
    }

    public override func rightMouseDown(with event: NSEvent) {
        onUserInteraction?()
        super.rightMouseDown(with: event)
    }

    public override func otherMouseDown(with event: NSEvent) {
        onUserInteraction?()
        super.otherMouseDown(with: event)
    }

    public override func scrollWheel(with event: NSEvent) {
        onUserScroll?()
        super.scrollWheel(with: event)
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
    TerminalSurfaceProgressReportDelegate,
    TerminalSurfaceScrollbarDelegate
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
    @Published public private(set) var pendingOpenURLRequest: RemoteOpenURLRequest?
    @Published public private(set) var progressState: TerminalProgressState?
    @Published public private(set) var progressPercent: Int?
    @Published public private(set) var isDirectKeyboardActive: Bool = false
    @Published public var composeDraft: String = ""
    @Published public private(set) var composeRequestCount: Int = 0

    public var sessionIdentifier: String { "\(nodeId):\(windowId)" }
    public var draftCanBeSent: Bool { TerminalCompose.hasText(composeDraft) }

    private struct OwnershipGateState {
        var isConfirmedController: Bool = false
        var isActiveInUI: Bool = true
    }

    private struct StreamResumeCursor {
        var epoch: UInt64
        var seq: UInt64
    }

    private weak var store: FleetStore?
    private var clipboardRequestQueue: [TerminalClipboardConfirmationRequest] = []
    private var openURLQueue = RemoteOpenURLQueue()
    private var openURLExpiryTask: Task<Void, Never>?
    private let fastPathBox = OSAllocatedUnfairLock<TerminalFastPathBridge?>(initialState: nil)
    private let streamTokenBox = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
    private let ownershipBox: OSAllocatedUnfairLock<OwnershipGateState>
    private let resumeCursorBox = OSAllocatedUnfairLock<StreamResumeCursor?>(initialState: nil)
    private let scrollPreservationBox = OSAllocatedUnfairLock<TerminalScrollPreservationState>(
        initialState: TerminalScrollPreservationState()
    )
    private var attachTask: Task<Void, Never>?
    private var initialAttachFallbackTask: Task<Void, Never>?
    private var snapshotScrollRestoreTask: Task<Void, Never>?
    private var attachGeneration: UInt64 = 0
    private var errorDismissTask: Task<Void, Never>?
    private var waitingForInitialViewport: Bool = false
    private var claimState = TerminalControlClaimState()
    private var resizeDebounceTask: Task<Void, Never>?
    private var onOpenPath: ((String, Int?) -> Void)?
    private var isProbingLinkHover: Bool = false
    private var probedHoverURL: String?

    public init(
        store: FleetStore,
        nodeId: String,
        windowId: String,
        initiallyActiveInUI: Bool = true,
        onOpenPath: ((String, Int?) -> Void)? = nil
    ) {
        self.store = store
        self.nodeId = nodeId
        self.windowId = windowId
        self.onOpenPath = onOpenPath
        self.ownershipBox = OSAllocatedUnfairLock<OwnershipGateState>(
            initialState: OwnershipGateState(
                isConfirmedController: false,
                isActiveInUI: initiallyActiveInUI
            )
        )
        self.claimState.setActiveInUI(initiallyActiveInUI)

        let fpBox = self.fastPathBox
        let ownBox = self.ownershipBox
        let scrollBox = self.scrollPreservationBox
        let resizeRef = OSAllocatedUnfairLock<((UInt16, UInt16) -> Void)?>(initialState: nil)
        let genuineInputRef = OSAllocatedUnfairLock<(() -> Void)?>(initialState: nil)

        let memSession = InMemoryTerminalSession(
            write: { data in
                let gate = ownBox.withLock { $0 }
                // Hard gate: offscreen / LRU-cached / backgrounded surfaces must NEVER emit
                // bytes to the remote PTY (neither automatic writebacks nor unexpected reports),
                // preventing inactive surfaces from ever stealing control or shrinking desktop PTYs.
                guard gate.isActiveInUI else { return }
                let isGenuine = TerminalInputClassifier.isGenuineUserInput(data)
                if !isGenuine {
                    guard gate.isConfirmedController else { return }
                } else {
                    scrollBox.withLock { $0.cancelPendingRestore() }
                    genuineInputRef.withLock { $0 }?()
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
        // Legacy iOS accessory items (paste + compose buttons are added outside the capsule by
        // `TerminalPasteBar` so Paste routes through our smart image-upload/bracketed-paste seam).
        view.inputAccessoryItems = [
            .esc, .ctrl, .alt, .tab, .divider,
            .arrowLeft, .arrowUp, .arrowDown, .arrowRight, .divider,
            .symbol("|"), .symbol("/"), .symbol("~"), .symbol("-"), .symbol("_"), .symbol("`"),
        ]
        view.heightHold = SharedGhosttyController.shared.heightHold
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
        view.onUserInteraction = { [weak self] in
            self?.handleDirectUserInteraction(claimsControl: true)
        }
        view.onUserScroll = { [weak self] in
            self?.handleDirectUserInteraction(claimsControl: false)
        }
        #elseif canImport(UIKit)
        view.onCanSmartPaste = { [weak self] in
            self?.canHandleIOSClipboardPaste(allowImageWhenPlainTextPresent: false) ?? false
        }
        view.onSmartPaste = { [weak self] in
            self?.tryHandleIOSClipboardPaste(allowImageWhenPlainTextPresent: false) ?? false
        }
        view.onForcePasteFileOrImage = { [weak self] in
            self?.pasteClipboardFileOrImage()
        }
        view.onUserInteraction = { [weak self] in
            self?.handleDirectUserInteraction(claimsControl: true)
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
        view.onRequestCompose = { [weak self] in
            self?.requestCompose()
        }
        #endif

        resizeRef.withLock {
            $0 = { [weak self] cols, rows in
                Task { @MainActor [weak self] in
                    self?.handleLocalViewportResize(cols: cols, rows: rows)
                }
            }
        }
        genuineInputRef.withLock {
            $0 = { [weak self] in
                Task { @MainActor [weak self] in
                    self?.snapshotScrollRestoreTask?.cancel()
                    self?.snapshotScrollRestoreTask = nil
                    self?.acknowledgeAgentIfNeeded()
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
        guard claimState.hasMeasuredViewport,
              claimState.localDims.cols >= 10,
              claimState.localDims.rows >= 4 else { return nil }
        return (claimState.localDims.cols, claimState.localDims.rows)
    }

    public var isActiveInUI: Bool {
        ownershipBox.withLock { $0.isActiveInUI }
    }

    public func setActiveInUI(_ active: Bool) {
        ownershipBox.withLock { $0.isActiveInUI = active }
        claimState.setActiveInUI(active)
        if !active {
            resizeDebounceTask?.cancel()
            resizeDebounceTask = nil
        }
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

    /// Marks this window's agent alert/done state as read only when it currently needs ack.
    public func acknowledgeAgentIfNeeded() {
        store?.acknowledgeAgentIfNeeded(nodeId: nodeId, windowId: windowId)
    }

    private func cancelPendingSnapshotScrollRestore() {
        snapshotScrollRestoreTask?.cancel()
        snapshotScrollRestoreTask = nil
        scrollPreservationBox.withLock { $0.cancelPendingRestore() }
    }

    private func handleDirectUserInteraction(claimsControl: Bool) {
        cancelPendingSnapshotScrollRestore()
        acknowledgeAgentIfNeeded()
        if claimsControl {
            claimControl()
        }
    }

    /// Claims multi-device terminal ownership and fits the remote PTY to this view's
    /// measured viewport on direct user interaction (click, tap, window switch, or return).
    public func claimControl() {
        let confirmed = ownershipBox.withLock { $0.isConfirmedController }
        let action = claimState.requestClaim(confirmedControllerOverride: confirmed)
        applyClaimAction(action)
    }

    private func applyClaimAction(_ action: TerminalControlClaimState.ClaimAction) {
        guard case .sendResize(let cols, let rows, let takeControl) = action,
              let token = streamTokenBox.withLock({ $0 })
        else { return }
        resizeDebounceTask?.cancel()
        store?.resizeTerminal(streamToken: token, cols: cols, rows: rows, takeControl: takeControl)
    }

    public func reattach(claimControl: Bool = false) {
        claimState.prepareReattach(explicitClaim: claimControl)
        detachInternal(resetClaimState: false, resetResumeState: false)
        isClosed = false
        lastExitCode = nil
        attachErrorMessage = nil
        attach()
    }

    public func resetFontSizeToConfig() {
        surfaceView.performBindingAction("reset_font_size")
    }

    private func syncViewportBeforeUserInputIfNeeded() {
        // Ensure the daemon knows our exact latest viewport before taking control on input.
        let action = claimState.syncBeforeUserInput()
        applyClaimAction(action)
    }

    public func sendRawData(_ data: Data) {
        guard !data.isEmpty else { return }
        cancelPendingSnapshotScrollRestore()
        acknowledgeAgentIfNeeded()
        syncViewportBeforeUserInputIfNeeded()
        fastPathBox.withLock { $0 }?.writeInput(data)
    }

    public func sendRawText(_ text: String) {
        guard let data = text.data(using: .utf8), !data.isEmpty else { return }
        sendRawData(data)
    }

    /// Pastes text through Ghostty's text/paste path (`ghostty_surface_text`), preserving
    /// bracketed-paste framing (`ESC[200~ ... ESC[201~`) whenever the active terminal program
    /// (e.g. Claude Code, Codex, zsh, vim) has enabled DECSET `?2004`.
    /// Falls back to `sendRawText` only if the Ghostty surface is not yet realized.
    public func pasteText(_ text: String) {
        guard !text.isEmpty else { return }
        cancelPendingSnapshotScrollRestore()
        acknowledgeAgentIfNeeded()
        syncViewportBeforeUserInputIfNeeded()
        if !surfaceView.paste(text: text) {
            sendRawText(text)
        }
    }

    /// Requests focus for the bottom iOS compose bar (invoked from accessory bar ✎ or ⇧⌘E).
    public func requestCompose() {
        composeRequestCount &+= 1
    }

    /// Explicitly grants direct keyboard focus to the terminal surface (invoked on iOS ONLY from
    /// the compose bar's `⌨` keyboard button or `⇧⌘E`).
    @discardableResult
    public func focusForTyping() -> Bool {
        #if canImport(AppKit)
        surfaceView.requestFocusWhenReady()
        return true
        #elseif canImport(UIKit)
        return surfaceView.focusForTyping()
        #else
        return surfaceView.acquireProgrammaticFocus()
        #endif
    }

    /// Sends the current `composeDraft` according to `TerminalCompose` rules and clears it once
    /// sent. Keeps the draft intact if the stream is not currently attached or the process exited.
    @discardableResult
    public func sendComposedDraft(pressingReturn: Bool) -> Bool {
        guard !isClosed, isAttached else {
            showDropError("Terminal is not connected")
            return false
        }
        guard let action = TerminalCompose.action(for: composeDraft) else { return false }
        switch action {
        case .keys(let text):
            sendRawText(text)
        case .paste(let text):
            pasteText(text)
        }
        composeDraft = ""
        if pressingReturn {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: TerminalCompose.returnDelay)
                guard let self, self.isAttached, !self.isClosed else { return }
                self.sendRawData(TerminalCompose.returnKey)
            }
        }
        return true
    }

    /// Sends one quick key from the compose bar's bottom key row straight to the terminal.
    public func sendComposeKey(_ key: TerminalComposeKey) {
        cancelPendingSnapshotScrollRestore()
        acknowledgeAgentIfNeeded()
        syncViewportBeforeUserInputIfNeeded()
        if !surfaceView.sendKey(key.keyPress) {
            sendRawData(key.bytes)
        }
    }

    public func focusTerminal() {
        #if canImport(AppKit)
        surfaceView.requestFocusWhenReady()
        #elseif canImport(UIKit)
        _ = surfaceView.focusForTyping()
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
        openURLExpiryTask?.cancel()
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
        guard let store else { return false }
        if let payload = store.fileClipboard.readPayload(
            from: pasteboard,
            allowImageWhenPlainTextPresent: true
        ) {
            ingestTerminalPayload(payload)
            return true
        }
        let promises = store.fileClipboard.readFilePromises(from: pasteboard)
        guard !promises.isEmpty else { return false }
        dropErrorMessage = nil
        dropStatusMessage = promises.count == 1
            ? "Preparing 1 item…"
            : "Preparing \(promises.count) items…"
        let clipboardSvc = store.fileClipboard
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let payload = await clipboardSvc.receiveFilePromises(promises) {
                self.ingestTerminalPayload(payload)
            } else {
                self.dropStatusMessage = nil
                self.showDropError("Could not read dropped files")
            }
        }
        return true
    }

    /// Checks whether the clipboard holds NyaTerminal files, Finder file URLs, or image(s).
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

    /// Menu command (⇧⌘V): explicitly pastes clipboard files or image(s) via shared `FileTransferService`,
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
    /// Zero-prompt check of whether the iOS pasteboard contains pasteable files or images.
    public func canHandleIOSClipboardPaste(
        allowImageWhenPlainTextPresent: Bool = false,
        pasteboard: UIPasteboard = .general
    ) -> Bool {
        store?.fileClipboard.hasPasteableFileOrImage(
            in: pasteboard,
            allowImageWhenPlainTextPresent: allowImageWhenPlainTextPresent
        ) ?? false
    }

    /// Synchronously kicks off async multi-file / multi-image loading from `UIPasteboard` while
    /// UIKit's iOS 16+ paste grant is active, uploading all items to the target host and delivering
    /// space-joined shell-quoted remote paths (default: bracketed paste into the terminal).
    @discardableResult
    public func tryHandleIOSClipboardPaste(
        allowImageWhenPlainTextPresent: Bool = false,
        pasteboard: UIPasteboard = .general,
        deliver: (@MainActor (String) -> Void)? = nil
    ) -> Bool {
        guard let store,
              let pending = store.fileClipboard.beginReadingPayload(
                  from: pasteboard,
                  allowImageWhenPlainTextPresent: allowImageWhenPlainTextPresent
              )
        else { return false }

        dropErrorMessage = nil
        dropStatusMessage = Self.statusMessage(
            itemCount: pending.inspection.itemCount,
            isAllImages: pending.inspection.isAllImages
        )

        Task { @MainActor [weak self] in
            guard let self else { return }
            if let payload = await pending.task.value, !payload.isEmpty {
                self.ingestTerminalPayload(payload, deliver: deliver)
            } else {
                self.dropStatusMessage = nil
                self.showDropError("Could not read clipboard items")
            }
        }
        return true
    }

    /// Hardware keyboard command (⇧⌘V): explicitly pastes clipboard files/images even when plain text
    /// is also present on the pasteboard, or delegates plain text to Ghostty's native bracketed paste.
    public func pasteClipboardFileOrImage() {
        if tryHandleIOSClipboardPaste(allowImageWhenPlainTextPresent: true) {
            return
        }
        surfaceView.paste(nil)
    }
    #endif

    private static func statusMessage(itemCount: Int, isAllImages: Bool) -> String {
        if isAllImages {
            return itemCount <= 1 ? "Uploading image…" : "Uploading \(itemCount) images…"
        }
        return itemCount <= 1 ? "Transferring 1 item…" : "Transferring \(itemCount) items…"
    }

    private func ingestTerminalPayload(
        _ payload: ClipboardFilePayload,
        deliver: (@MainActor (String) -> Void)? = nil
    ) {
        guard let store else {
            payload.cleanupStagingDirectories()
            return
        }
        let targetNode = nodeId

        // Instant zero-async fast path when all refs are already on this exact host (no transfer needed!).
        if case .nyaFiles(let refs) = payload, refs.allSatisfy({ $0.nodeId == targetNode }) {
            let escaped = refs.map { shellQuotePath($0.path) }.joined(separator: " ")
            if let deliver {
                deliver(escaped)
            } else {
                pasteText(escaped)
            }
            return
        }

        dropErrorMessage = nil
        dropStatusMessage = Self.statusMessage(
            itemCount: payload.itemCount,
            isAllImages: payload.isAllImages
        )

        let transferSvc = store.fileTransfer
        Task { @MainActor [weak self] in
            do {
                let paths = try await transferSvc.ingestForTerminal(
                    payload: payload,
                    targetNodeId: targetNode
                )
                if !paths.isEmpty {
                    let escaped = paths.map(shellQuotePath).joined(separator: " ")
                    if let deliver {
                        deliver(escaped)
                    } else {
                        self?.pasteText(escaped)
                    }
                }
            } catch {
                self?.showDropError("Transfer failed — \(error.localizedDescription)")
            }
            self?.dropStatusMessage = nil
        }
    }

    private func scheduleInitialAttach() {
        if claimState.hasMeasuredViewport {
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
        if store.isAppSuspended {
            store.deferReattach(nodeId: nodeId)
            return
        }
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
        let (attachCols, attachRows, shouldTakeControl) = claimState.beginAttach()
        let resumeCursor = resumeCursorBox.withLock { $0 }

        attachTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let token = try await store.attachTerminal(
                    nodeId: nid,
                    windowId: wid,
                    cols: attachCols,
                    rows: attachRows,
                    takeControl: shouldTakeControl,
                    resumeEpoch: resumeCursor?.epoch,
                    lastSeq: resumeCursor?.seq
                )
                // Guard against detach/reattach racing while `attachTerminal` was in flight!
                guard !Task.isCancelled, self.attachGeneration == gen else {
                    store.detachTerminal(streamToken: token)
                    return
                }

                self.streamTokenBox.withLock { $0 = token }

                let ghosttySession = self.session
                let ownBox = self.ownershipBox
                let cursorBox = self.resumeCursorBox
                let scrollBox = self.scrollPreservationBox
                let bridge = TerminalFastPathBridge(
                    streamToken: token,
                    onBytes: { [weak self] data, isSnapshot, _, epoch, seq in
                        let restoreGen = scrollBox.withLock {
                            $0.beginIncomingBytes(isSnapshot: isSnapshot)
                        }
                        if !data.isEmpty {
                            ghosttySession.receive(data)
                        }
                        if epoch > 0 {
                            cursorBox.withLock { $0 = StreamResumeCursor(epoch: epoch, seq: seq) }
                        }
                        if let restoreGen {
                            Task { @MainActor [weak self] in
                                self?.scheduleSnapshotScrollRestore(generation: restoreGen)
                            }
                        }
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
                            self.claimState.recordRemoteResize(
                                cols: c,
                                rows: r,
                                isSelfController: isSelf
                            )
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

                // If a user claim became pending or the real viewport settled while
                // `attachTerminal` was in flight, immediately apply the follow-up resize.
                let postAttachAction = self.claimState.completeAttach(
                    attachCols: attachCols,
                    attachRows: attachRows
                )
                self.applyClaimAction(postAttachAction)
            } catch {
                guard !Task.isCancelled, self.attachGeneration == gen else { return }
                self.attachErrorMessage = error.localizedDescription
            }
        }
    }

    private func scheduleSnapshotScrollRestore(generation: UInt64) {
        snapshotScrollRestoreTask?.cancel()
        snapshotScrollRestoreTask = Task { @MainActor [weak self] in
            guard let self else { return }
            _ = self.session.waitForPendingOutput()
            // Allow one tick/render cycle so Ghostty publishes the post-snapshot scrollbar geometry.
            try? await Task.sleep(for: .milliseconds(25))
            guard !Task.isCancelled else { return }
            let targetRow = self.scrollPreservationBox.withLock {
                $0.consumeRestoreTargetRow(forGeneration: generation)
            }
            if let targetRow {
                _ = self.surfaceView.scrollToRow(UInt(targetRow))
            }
        }
    }

    private func handleLocalViewportResize(cols: UInt16, rows: UInt16) {
        guard cols >= 10, rows >= 4 else { return }
        let immediateAction = claimState.recordLocalViewport(cols: cols, rows: rows)

        if waitingForInitialViewport {
            waitingForInitialViewport = false
            initialAttachFallbackTask?.cancel()
            initialAttachFallbackTask = nil
            attach()
            return
        }

        if immediateAction != .none {
            applyClaimAction(immediateAction)
            return
        }

        resizeDebounceTask?.cancel()
        resizeDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 40_000_000)
            guard let self, !Task.isCancelled else { return }
            // Report passive dimensions (`takeControl: false`). The daemon updates our
            // subscriber dimensions without disturbing another controller, and resizes the PTY
            // immediately if THIS device already holds ownership.
            let action = self.claimState.consumeDebouncedPassiveResize(cols: cols, rows: rows)
            self.applyClaimAction(action)
        }
    }

    public func detach() {
        detachInternal(resetClaimState: true, resetResumeState: true)
    }

    private func detachInternal(resetClaimState: Bool, resetResumeState: Bool) {
        waitingForInitialViewport = false
        initialAttachFallbackTask?.cancel()
        initialAttachFallbackTask = nil
        snapshotScrollRestoreTask?.cancel()
        snapshotScrollRestoreTask = nil
        attachGeneration &+= 1
        attachTask?.cancel()
        attachTask = nil
        resizeDebounceTask?.cancel()
        resizeDebounceTask = nil
        errorDismissTask?.cancel()
        openURLExpiryTask?.cancel()
        errorDismissTask = nil
        hoveredURL = nil
        ownershipBox.withLock { $0.isConfirmedController = false }
        if resetClaimState {
            claimState.resetOnDetach()
        }
        if resetResumeState {
            resumeCursorBox.withLock { $0 = nil }
            scrollPreservationBox.withLock { $0.reset() }
        }
        denyAllClipboardRequests()
        clearPendingOpenURLRequests()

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
        snapshotScrollRestoreTask?.cancel()
        attachTask?.cancel()
        resizeDebounceTask?.cancel()
        errorDismissTask?.cancel()
        openURLExpiryTask?.cancel()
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

    // MARK: - TerminalSurfaceScrollbarDelegate

    public func terminalDidUpdateScrollbar(_ scrollbar: TerminalScrollbar) {
        scrollPreservationBox.withLock {
            $0.recordScrollbar(
                total: scrollbar.total,
                offset: scrollbar.offset,
                len: scrollbar.len
            )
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

    // MARK: - Remote Open-URL Confirmation Queue (`$BROWSER` -> `nyaterminald open`)

    /// Enqueues a remote-initiated external HTTP(S) URL request for explicit user confirmation.
    /// Never auto-opens; silently drops requests when disabled, inactive, invalid, duplicate, or full.
    public func enqueueRemoteOpenURL(_ rawURL: String) {
        guard store?.preferences.remoteOpenURL == .ask else { return }
        guard isActiveInUI else { return }
        _ = openURLQueue.enqueue(rawURL)
        syncPendingOpenURLRequest()
    }

    public func resolveOpenURLRequest(action: RemoteOpenURLAction) {
        switch action {
        case .open:
            if let req = openURLQueue.consumeCurrent() {
                #if canImport(AppKit)
                NSWorkspace.shared.open(req.url)
                #elseif canImport(UIKit)
                UIApplication.shared.open(req.url)
                #endif
            }
        case .copy:
            if let req = openURLQueue.consumeCurrent() {
                #if canImport(AppKit)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(req.rawURL, forType: .string)
                #elseif canImport(UIKit)
                UIPasteboard.general.string = req.rawURL
                #endif
            }
        case .dismiss:
            openURLQueue.dismissCurrent()
        }
        syncPendingOpenURLRequest()
    }

    private func clearPendingOpenURLRequests() {
        openURLExpiryTask?.cancel()
        openURLExpiryTask = nil
        openURLQueue.clearAll()
        pendingOpenURLRequest = nil
    }

    private func syncPendingOpenURLRequest() {
        _ = openURLQueue.pruneExpired()
        let current = openURLQueue.current
        pendingOpenURLRequest = current
        openURLExpiryTask?.cancel()
        openURLExpiryTask = nil

        guard let current else { return }
        let remaining = max(0.05, current.expiresAt.timeIntervalSinceNow)
        openURLExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled else { return }
            self?.syncPendingOpenURLRequest()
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
#endif

/// Full-bleed terminal container combining the Metal `libghostty` view, bottom floating overlays
/// (upload status/errors, exited/retry actions, OSC 52 confirmation), and on iOS the legacy-style
/// `IOSComposeBar` paired with `TerminalHeightHold` so opening the keyboard or wrapping lines in
/// the compose box translates the terminal upward without ever resizing it.
public struct NyaTerminalSurface: View {
    @ObservedObject private var session: GhosttyWindowSession
    private let onCloseWindow: (() -> Void)?
    private let onNewWindow: (() -> Void)?
    #if canImport(UIKit)
    private let heightHold: TerminalHeightHold
    #endif

    #if canImport(UIKit)
    public init(
        session: GhosttyWindowSession,
        heightHold: TerminalHeightHold = SharedGhosttyController.shared.heightHold,
        onCloseWindow: (() -> Void)? = nil,
        onNewWindow: (() -> Void)? = nil
    ) {
        self.session = session
        self.heightHold = heightHold
        self.onCloseWindow = onCloseWindow
        self.onNewWindow = onNewWindow
    }
    #else
    public init(
        session: GhosttyWindowSession,
        onCloseWindow: (() -> Void)? = nil,
        onNewWindow: (() -> Void)? = nil
    ) {
        self.session = session
        self.onCloseWindow = onCloseWindow
        self.onNewWindow = onNewWindow
    }
    #endif

    private var hasBottomOverlay: Bool {
        session.pendingClipboardRequest != nil
            || session.pendingOpenURLRequest != nil
            || session.dropErrorMessage != nil
            || session.dropStatusMessage != nil
            || session.attachErrorMessage != nil
            || session.isClosed
    }

    public var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                #if canImport(UIKit)
                IOSTerminalHostView(view: session.surfaceView, hold: heightHold)
                    .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    .accessibilityIdentifier("terminal.surface.\(session.windowId)")
                #else
                GhosttyPlatformRepresentable(view: session.surfaceView)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                #endif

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
                    .padding(.bottom, 8)
                    .allowsHitTesting(false)
                }

                if hasBottomOverlay {
                    VStack(spacing: 8) {
                        if let clipReq = session.pendingClipboardRequest {
                            ClipboardConfirmationCard(request: clipReq) { allowed in
                                session.resolveClipboardConfirmation(allow: allowed)
                            }
                        }

                        if let urlReq = session.pendingOpenURLRequest {
                            OpenURLConfirmationCard(request: urlReq) { action in
                                session.resolveOpenURLRequest(action: action)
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
                                    session.reattach(claimControl: true)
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
                        }
                    }
                    .padding(.bottom, 12)
                    .padding(.horizontal, 12)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            #if canImport(UIKit)
            .clipped()
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("pane.surface.\(session.windowId)")
            #endif

            #if canImport(UIKit)
            IOSComposeBar(session: session, heightHold: heightHold)
            #endif
        }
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

    private static let workingTint: Color = {
        #if canImport(AppKit)
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return isDark
                ? NSColor(srgbRed: 0xF5 / 255.0, green: 0xB4 / 255.0, blue: 0x1E / 255.0, alpha: 1)
                : NSColor(srgbRed: 0xE5 / 255.0, green: 0x9A / 255.0, blue: 0x0A / 255.0, alpha: 1)
        })
        #elseif canImport(UIKit)
        Color(uiColor: UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0xF5 / 255.0, green: 0xB4 / 255.0, blue: 0x1E / 255.0, alpha: 1)
                : UIColor(red: 0xE5 / 255.0, green: 0x9A / 255.0, blue: 0x0A / 255.0, alpha: 1)
        })
        #else
        Color(red: 0xF5 / 255.0, green: 0xB4 / 255.0, blue: 0x1E / 255.0)
        #endif
    }()

    private var tint: Color {
        switch state {
        case .set, .indeterminate: return Self.workingTint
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

private struct OpenURLConfirmationCard: View {
    let request: RemoteOpenURLRequest
    let onAction: (RemoteOpenURLAction) -> Void

    var body: some View {
        #if os(macOS)
        HStack(spacing: 10) {
            headerContent
            Spacer(minLength: 6)
            actionButtons
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: 580)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(.separator.opacity(0.45), lineWidth: 0.5)
        )
        #else
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                headerContent
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                actionButtons
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: 520)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.separator.opacity(0.45), lineWidth: 0.5)
        )
        #endif
    }

    @ViewBuilder
    private var headerContent: some View {
        Image(systemName: "safari")
            .foregroundStyle(Color.accentColor)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text("Open link in browser?")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Text(request.displayHost)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Text(request.rawURL)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        Button("Dismiss") {
            onAction(.dismiss)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        Button("Copy") {
            onAction(.copy)
        }
        .buttonStyle(.bordered)
        .controlSize(.mini)
        Button("Open") {
            onAction(.open)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.mini)
    }
}

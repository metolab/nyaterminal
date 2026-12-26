import Foundation
import NyaCore
import Observation
import SwiftUI

import PDFKit
#if canImport(AppKit)
import AppKit
#endif

/// Cross-platform coordinator owning the single Unified Built-in Preview Session across the entire app:
/// - On **macOS**: Presents a dedicated floating/auxiliary `NSPanel` (`PreviewPanel`) that stays cleanly above
///   the main terminal window while NyaTerminal is active, drops to normal level when backgrounded (unless Pinned),
///   remembers its frame, handles all preview shortcuts cleanly, and integrates with `smartClose()` (`⌘W`).
/// - On **iOS**: Drives a single clean `.sheet(isPresented:)` presenting the exact same `UnifiedPreviewView`!
@MainActor
@Observable
public final class FilePreviewCoordinator {
    public let session: PreviewSession
    public var isPresented: Bool = false

    /// Called when a terminal path click resolves to a directory rather than a previewable file.
    @ObservationIgnored public var onOpenDirectory: ((String, String) -> Void)?
    @ObservationIgnored private var terminalLinkProbeTask: Task<Void, Never>?
    @ObservationIgnored private var openGeneration: UInt64 = 0

    #if canImport(AppKit)
    @ObservationIgnored private var windowController: MacPreviewWindowController?
    public static let previewWindowIdentifier = NSUserInterfaceItemIdentifier("moe.lyn.nyaterminal.v2.preview")
    #endif

    public init(store: FleetStore) {
        self.session = PreviewSession(store: store)
        self.session.onOpenDirectory = { [weak self] nodeId, path in
            self?.onOpenDirectory?(nodeId, path)
        }
    }

    public var isVisible: Bool {
        #if canImport(AppKit)
        return windowController?.isVisible ?? false
        #else
        return isPresented
        #endif
    }

    /// Opens a file selected inside `FileBrowserModel` alongside its directory siblings.
    public func open(nodeId: String, siblings: [FileRowItem], selected: FileRowItem) {
        terminalLinkProbeTask?.cancel()
        terminalLinkProbeTask = nil
        openGeneration &+= 1
        let items = siblings.map { PreviewItem(nodeId: nodeId, row: $0) }
        let target = PreviewItem(nodeId: nodeId, row: selected)
        session.open(items: items, selected: target, highlightLine: nil)
        presentWindow(makeKey: true)
    }

    /// Toggles the Unified Preview window when `Space` is pressed in the File Table.
    public func toggleFromSpace(nodeId: String, siblings: [FileRowItem], selected: FileRowItem?) {
        if isVisible {
            close()
            return
        }
        guard let selected else { return }
        open(nodeId: nodeId, siblings: siblings, selected: selected)
    }

    /// Smoothly updates the open preview popup when the user arrows up/down in the File Table.
    public func followSelectionIfVisible(nodeId: String, siblings: [FileRowItem], selected: FileRowItem?) {
        guard isVisible, let selected else { return }
        let items = siblings.map { PreviewItem(nodeId: nodeId, row: $0) }
        let target = PreviewItem(nodeId: nodeId, row: selected)
        session.followSelection(items: items, selected: target)
    }

    /// Unified entry point for terminal `file:line` / file-path link clicks!
    /// Opens files directly in the Unified Floating Preview (at the exact line if provided);
    /// if the clicked path is actually a directory, redirects cleanly to the Files panel.
    public func openFromTerminalLink(nodeId: String, path: String, line: Int?) {
        terminalLinkProbeTask?.cancel()
        terminalLinkProbeTask = nil
        openGeneration &+= 1
        let gen = openGeneration

        if line != nil {
            session.openPath(nodeId: nodeId, path: path, highlightLine: line)
            presentWindow(makeKey: true)
            return
        }

        // Check quickly if path is a directory when no line number was given; cancel cleanly on close/new open.
        let backend = session.backend
        terminalLinkProbeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let fileRead = try? await backend.readFileRange(nodeId: nodeId, path: path, offset: 0, length: 1)
            guard !Task.isCancelled, self.openGeneration == gen else { return }
            if fileRead == nil,
               let dirRes = try? await backend.listDir(nodeId: nodeId, path: path),
               !Task.isCancelled,
               self.openGeneration == gen,
               dirRes.exists {
                self.onOpenDirectory?(nodeId, dirRes.resolvedPath)
                return
            }
            guard !Task.isCancelled, self.openGeneration == gen else { return }
            self.session.openPath(nodeId: nodeId, path: path, highlightLine: nil)
            self.presentWindow(makeKey: true)
        }
    }

    public func close() {
        terminalLinkProbeTask?.cancel()
        terminalLinkProbeTask = nil
        openGeneration &+= 1
        session.cancelAll()
        isPresented = false
        #if canImport(AppKit)
        windowController?.closePanel()
        #endif
    }

    private func presentWindow(makeKey: Bool) {
        isPresented = true
        #if canImport(AppKit)
        if windowController == nil {
            windowController = MacPreviewWindowController(session: session) { [weak self] in
                self?.isPresented = false
                self?.session.cancelAll()
            }
        }
        windowController?.showPanel(makeKey: makeKey)
        #endif
    }
}

// MARK: - macOS Dedicated Floating Preview Panel Controller

#if canImport(AppKit)
@MainActor
private final class MacPreviewWindowController: NSObject, NSWindowDelegate {
    private let session: PreviewSession
    private let onClosed: () -> Void
    private var panel: PreviewFloatingPanel?
    private var activeObserver: NSObjectProtocol?
    private var resignObserver: NSObjectProtocol?
    private var willBeginSheetObserver: NSObjectProtocol?
    private var didEndSheetObserver: NSObjectProtocol?
    private var otherWindowSheetDepth: Int = 0

    private static let frameAutosaveName = NSWindow.FrameAutosaveName("moe.lyn.nyaterminal.v2.preview.frame")

    init(session: PreviewSession, onClosed: @escaping () -> Void) {
        self.session = session
        self.onClosed = onClosed
        super.init()
        installAppActivationObservers()
    }

    deinit {
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        if let willBeginSheetObserver { NotificationCenter.default.removeObserver(willBeginSheetObserver) }
        if let didEndSheetObserver { NotificationCenter.default.removeObserver(didEndSheetObserver) }
    }

    var isVisible: Bool {
        panel?.isVisible ?? false
    }

    func showPanel(makeKey: Bool) {
        let win = ensurePanel()
        updateWindowLevel()

        if !win.isVisible {
            if !win.setFrameUsingName(Self.frameAutosaveName) {
                centerPanelRelativeToMainWindow(win)
            }
        }
        if makeKey {
            win.makeKeyAndOrderFront(nil)
        } else {
            win.orderFront(nil)
        }
    }

    func closePanel() {
        panel?.orderOut(nil)
    }

    private func ensurePanel() -> PreviewFloatingPanel {
        if let existing = panel {
            return existing
        }

        let rect = NSRect(x: 0, y: 0, width: 920, height: 660)
        let win = PreviewFloatingPanel(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.identifier = FilePreviewCoordinator.previewWindowIdentifier
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.isMovableByWindowBackground = false
        win.hidesOnDeactivate = false
        win.isReleasedWhenClosed = false
        win.isOpaque = true
        win.minSize = NSSize(width: 580, height: 420)
        win.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        win.setFrameAutosaveName(Self.frameAutosaveName)
        win.delegate = self
        win.previewSession = session
        win.onRequestClose = { [weak self] in
            self?.closePanel()
            self?.onClosed()
        }
        applyAppearance(session.preferences.appearance, to: win)

        let root = MacPreviewPanelRootView(
            session: session,
            onClose: { [weak self] in
                self?.closePanel()
                self?.onClosed()
            },
            onTogglePin: { [weak self] in
                guard let self else { return }
                self.session.isPinned.toggle()
                self.updateWindowLevel()
            },
            onAppearanceChange: { [weak self, weak win] appearance in
                guard let self, let win else { return }
                self.applyAppearance(appearance, to: win)
            }
        )

        let hosting = NSHostingView(rootView: root)
        win.contentView = hosting
        self.panel = win
        return win
    }

    private func applyAppearance(_ pref: AppearanceMode, to win: NSWindow) {
        switch pref {
        case .dark:
            win.appearance = NSAppearance(named: .darkAqua)
            win.backgroundColor = NSColor(srgbRed: 0x1C / 255.0, green: 0x1E / 255.0, blue: 0x22 / 255.0, alpha: 1)
        case .light:
            win.appearance = NSAppearance(named: .aqua)
            win.backgroundColor = NSColor(srgbRed: 0xFB / 255.0, green: 0xFB / 255.0, blue: 0xFA / 255.0, alpha: 1)
        case .system:
            win.appearance = nil
            win.backgroundColor = .windowBackgroundColor
        }
    }

    private func centerPanelRelativeToMainWindow(_ win: NSWindow) {
        if let parent = NSApp.mainWindow ?? NSApp.keyWindow, parent !== win {
            let pf = parent.frame
            let w = win.frame.width
            let h = win.frame.height
            let origin = NSPoint(
                x: (pf.midX - w / 2).rounded(),
                y: (pf.midY - h / 2).rounded()
            )
            win.setFrameOrigin(origin)
        } else {
            win.center()
        }
    }

    private func updateWindowLevel() {
        guard let win = panel else { return }
        if session.isPinned {
            win.level = .floating
        } else if otherWindowSheetDepth > 0 {
            // Let modal sheets (e.g. Save/Open dialogs) on the main window stay cleanly above an unpinned preview.
            win.level = .normal
        } else {
            // Float smoothly over NyaTerminal's main window while app is active,
            // and drop to `.normal` when user switches to Finder/Safari so it never blocks other apps!
            win.level = NSApp.isActive ? .floating : .normal
        }
    }

    private func installAppActivationObservers() {
        let nc = NotificationCenter.default
        activeObserver = nc.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateWindowLevel()
            }
        }
        resignObserver = nc.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateWindowLevel()
            }
        }
        willBeginSheetObserver = nc.addObserver(
            forName: NSWindow.willBeginSheetNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let host = note.object as? NSWindow
            Task { @MainActor [weak self] in
                guard let self, let host, host !== self.panel else { return }
                self.otherWindowSheetDepth += 1
                self.updateWindowLevel()
            }
        }
        didEndSheetObserver = nc.addObserver(
            forName: NSWindow.didEndSheetNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let host = note.object as? NSWindow
            Task { @MainActor [weak self] in
                guard let self, let host, host !== self.panel else { return }
                self.otherWindowSheetDepth = max(0, self.otherWindowSheetDepth - 1)
                self.updateWindowLevel()
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        onClosed()
    }
}

/// Reactive SwiftUI root wrapper ensuring `PreviewFloatingPanel`'s `NSAppearance` and SwiftUI
/// `preferredColorScheme` stay 100% synced even when the user changes Appearance live in Settings.
private struct MacPreviewPanelRootView: View {
    @Bindable var session: PreviewSession
    let onClose: () -> Void
    let onTogglePin: () -> Void
    let onAppearanceChange: (AppearanceMode) -> Void

    var body: some View {
        UnifiedPreviewView(
            session: session,
            onClose: onClose,
            onTogglePin: onTogglePin
        )
        .preferredColorScheme(session.preferences.appearance.swiftUIScheme)
        .onAppear {
            onAppearanceChange(session.preferences.appearance)
        }
        .onChange(of: session.preferences.appearance) { _, next in
            onAppearanceChange(next)
        }
    }
}

/// Custom `NSPanel` routing unified preview keyboard shortcuts cleanly without conflicting with
/// `NSTextView` selection or the native `⌘F` Find bar.
private final class PreviewFloatingPanel: NSPanel {
    weak var previewSession: PreviewSession?
    var onRequestClose: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        guard attachedSheet == nil else { return }
        if let web = previewSession?.activeWebController {
            if web.isLightboxOpen {
                web.closeLightbox()
                return
            }
            if web.isFindBarVisible {
                web.dismissFind()
                return
            }
        }
        if let editor = findFirstDescendant(ofType: MacCodeEditorView.self),
           editor.dismissFindBarIfVisible() {
            return
        }
        onRequestClose?()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handlePreviewKeyDown(event) {
            return
        }
        super.sendEvent(event)
    }

    private func findFirstDescendant<T: NSView>(ofType type: T.Type) -> T? {
        func search(_ view: NSView) -> T? {
            if let match = view as? T { return match }
            for sub in view.subviews {
                if let found = search(sub) { return found }
            }
            return nil
        }
        guard let root = contentView else { return nil }
        return search(root)
    }

    private var isEditingTextInput: Bool {
        if let tv = firstResponder as? NSTextView, tv.isEditable {
            return true
        }
        return firstResponder is NSTextField
    }

    private func handlePreviewKeyDown(_ event: NSEvent) -> Bool {
        guard attachedSheet == nil, let session = previewSession else { return false }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()

        // Never hijack typing inside the Find bar or editable search fields (except Esc -> close Find bar, ⌘G/⇧⌘G -> Find Next/Prev, ⌘W -> close).
        if isEditingTextInput {
            if mods == .command && key == "w" {
                onRequestClose?()
                return true
            }
            if mods == .command && key == "g",
               let web = session.activeWebController, web.isFindBarVisible {
                web.performFind(backwards: false)
                return true
            }
            if mods == [.command, .shift] && key == "g",
               let web = session.activeWebController, web.isFindBarVisible {
                web.performFind(backwards: true)
                return true
            }
            if mods.isEmpty && event.keyCode == 53 {
                if let web = session.activeWebController, web.isFindBarVisible {
                    web.dismissFind()
                    return true
                }
                if let editor = findFirstDescendant(ofType: MacCodeEditorView.self),
                   editor.dismissFindBarIfVisible() {
                    return true
                }
            }
            return false
        }

        // Command shortcuts
        if mods == .command {
            switch key {
            case "w":
                onRequestClose?()
                return true
            case "f":
                if session.isShowingRenderedWebDocument {
                    session.webController.openFind()
                    return true
                }
                if case .pdf = session.contentState {
                    session.triggerFind()
                    return true
                }
                if let editor = findFirstDescendant(ofType: MacCodeEditorView.self) {
                    editor.openFindBar()
                    return true
                }
            case "g":
                if session.isShowingRenderedWebDocument,
                   let web = session.activeWebController, web.isFindBarVisible {
                    web.performFind(backwards: false)
                    return true
                }
            case "c":
                // If user selected text inside WebView, NSTextView, or PDFView, let the native view copy the selection!
                if session.isShowingRenderedWebDocument,
                   session.activeWebController?.hasTextSelection == true {
                    return false
                }
                if let tv = firstResponder as? NSTextView, tv.selectedRange().length > 0 {
                    return false
                }
                if let pdf = findFirstDescendant(ofType: PDFView.self),
                   let sel = pdf.currentSelection, !(sel.string?.isEmpty ?? true) {
                    return false
                }
                session.copyCurrentFile()
                return true
            case "m", "e":
                if case .text(let txt) = session.contentState, txt.supportsRenderedMode {
                    session.toggleDocumentMode()
                    return true
                }
            case "+", "=":
                if session.isShowingRenderedWebDocument {
                    session.webController.zoomIn()
                    return true
                }
                if case .image = session.contentState {
                    session.imageTransform.zoom(by: 1.25)
                    return true
                }
                if case .pdf = session.contentState, let pdf = findFirstDescendant(ofType: PDFView.self) {
                    pdf.zoomIn(nil)
                    return true
                }
            case "-":
                if session.isShowingRenderedWebDocument {
                    session.webController.zoomOut()
                    return true
                }
                if case .image = session.contentState {
                    session.imageTransform.zoom(by: 1.0 / 1.25)
                    return true
                }
                if case .pdf = session.contentState, let pdf = findFirstDescendant(ofType: PDFView.self) {
                    pdf.zoomOut(nil)
                    return true
                }
            case "0":
                if session.isShowingRenderedWebDocument {
                    session.webController.resetZoom()
                    return true
                }
                if case .image = session.contentState {
                    session.imageTransform.fitToWindow()
                    return true
                }
                if case .pdf = session.contentState, let pdf = findFirstDescendant(ofType: PDFView.self) {
                    pdf.autoScales = true
                    return true
                }
            case "1":
                if case .image = session.contentState {
                    session.imageTransform.setScale(1.0)
                    return true
                }
            case "l":
                if case .image = session.contentState {
                    session.imageTransform.rotateCounterClockwise()
                    return true
                }
            case "r":
                if session.isShowingRenderedWebDocument {
                    session.reloadCurrent()
                    return true
                }
                if case .image = session.contentState {
                    session.imageTransform.rotateClockwise()
                    return true
                }
            default:
                break
            }
        }

        if mods == [.command, .shift], key == "g",
           session.isShowingRenderedWebDocument,
           let web = session.activeWebController, web.isFindBarVisible {
            web.performFind(backwards: true)
            return true
        }

        if mods == [.command, .option], key == "c" {
            session.copyCurrentPath()
            return true
        }

        guard mods.isEmpty else { return false }

        // Escape -> dismiss lightbox / web find bar / code find bar first, otherwise close floating preview
        if event.keyCode == 53 {
            if let web = session.activeWebController {
                if web.isLightboxOpen {
                    web.closeLightbox()
                    return true
                }
                if web.isFindBarVisible {
                    web.dismissFind()
                    return true
                }
            }
            if let editor = findFirstDescendant(ofType: MacCodeEditorView.self),
               editor.dismissFindBarIfVisible() {
                return true
            }
            onRequestClose?()
            return true
        }

        // Never hijack printable/navigation keys while typing inside an HTML form input/textarea.
        if session.isShowingRenderedWebDocument,
           session.activeWebController?.isTextInputFocused == true {
            return false
        }

        // While the Markdown image/Mermaid lightbox is open, never close the whole panel or switch files underneath it!
        if session.isShowingRenderedWebDocument,
           let web = session.activeWebController,
           web.isLightboxOpen {
            if key == " " {
                web.closeLightbox()
                return true
            }
            if event.keyCode == 123 || event.keyCode == 124 {
                return true
            }
        }

        // Space -> Play/Pause when viewing video/audio (or focused HTML media control); otherwise close preview popup!
        if key == " " {
            if session.isShowingRenderedWebDocument,
               session.activeWebController?.isMediaControlFocused == true {
                return false
            }
            if case .media = session.contentState {
                NotificationCenter.default.post(name: .nyaPreviewToggleMediaPlayback, object: nil)
            } else {
                onRequestClose?()
            }
            return true
        }

        // Left / Right arrows -> Previous / Next sibling file
        if event.keyCode == 123 { // Left arrow
            if let tv = firstResponder as? NSTextView, tv.selectedRange().length > 0 { return false }
            if session.isShowingRenderedWebDocument, session.activeWebController?.hasTextSelection == true { return false }
            session.goPrevious()
            return true
        }
        if event.keyCode == 124 { // Right arrow
            if let tv = firstResponder as? NSTextView, tv.selectedRange().length > 0 { return false }
            if session.isShowingRenderedWebDocument, session.activeWebController?.hasTextSelection == true { return false }
            session.goNext()
            return true
        }

        // Single-key convenience shortcuts in Image / non-text modes
        if key == "i" {
            session.isInfoVisible.toggle()
            return true
        }

        if case .image = session.contentState {
            switch key {
            case "[":
                session.imageTransform.rotateCounterClockwise()
                return true
            case "]":
                session.imageTransform.rotateClockwise()
                return true
            case "+", "=":
                session.imageTransform.zoom(by: 1.25)
                return true
            case "-":
                session.imageTransform.zoom(by: 1.0 / 1.25)
                return true
            case "0":
                session.imageTransform.fitToWindow()
                return true
            case "1":
                session.imageTransform.setScale(1.0)
                return true
            default:
                break
            }
        }

        return false
    }
}
#endif

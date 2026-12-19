import Foundation
import NyaCore
import Observation
import SwiftUI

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
        if line != nil {
            session.openPath(nodeId: nodeId, path: path, highlightLine: line)
            presentWindow(makeKey: true)
            return
        }

        // Check quickly if path is a directory when no line number was given.
        let backend = session.backend
        Task { @MainActor [weak self] in
            guard let self else { return }
            if nodeId == "local" {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                    self.onOpenDirectory?(nodeId, path)
                    return
                }
            }
            // Probe readFileRange(length: 1) vs listDir if path has no extension
            let ext = (path as NSString).pathExtension
            if ext.isEmpty {
                if (try? await backend.readFileRange(nodeId: nodeId, path: path, offset: 0, length: 1)) == nil,
                   let dirRes = try? await backend.listDir(nodeId: nodeId, path: path),
                   dirRes.exists {
                    self.onOpenDirectory?(nodeId, dirRes.resolvedPath)
                    return
                }
            }
            self.session.openPath(nodeId: nodeId, path: path, highlightLine: nil)
            self.presentWindow(makeKey: true)
        }
    }

    public func close() {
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
        win.minSize = NSSize(width: 580, height: 420)
        win.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        win.setFrameAutosaveName(Self.frameAutosaveName)
        win.delegate = self
        win.previewSession = session
        win.onRequestClose = { [weak self] in
            self?.closePanel()
            self?.onClosed()
        }

        let root = UnifiedPreviewView(
            session: session,
            onClose: { [weak self] in
                self?.closePanel()
                self?.onClosed()
            },
            onTogglePin: { [weak self] in
                guard let self else { return }
                self.session.isPinned.toggle()
                self.updateWindowLevel()
            }
        )
        .preferredColorScheme(session.preferences.appearance.swiftUIScheme)

        let hosting = NSHostingView(rootView: root)
        win.contentView = hosting
        self.panel = win
        return win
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
    }

    func windowWillClose(_ notification: Notification) {
        onClosed()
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
        onRequestClose?()
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handlePreviewKeyDown(event) {
            return
        }
        super.sendEvent(event)
    }

    private var isEditingTextInput: Bool {
        if let tv = firstResponder as? NSTextView, tv.isEditable {
            return true
        }
        return firstResponder is NSTextField
    }

    private func handlePreviewKeyDown(_ event: NSEvent) -> Bool {
        guard let session = previewSession else { return false }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()

        // Never hijack typing inside the Find bar or editable search fields (except Esc / ⌘W).
        if isEditingTextInput {
            if mods == .command && key == "w" {
                onRequestClose?()
                return true
            }
            return false
        }

        // Command shortcuts
        if mods == .command {
            switch key {
            case "w":
                onRequestClose?()
                return true
            case "c":
                // If user selected text inside NSTextView, let NSTextView copy the selection!
                if let tv = firstResponder as? NSTextView, tv.selectedRange().length > 0 {
                    return false
                }
                session.copyCurrentFile()
                return true
            case "m", "e":
                if case .text(let txt) = session.contentState, txt.isMarkdown {
                    session.toggleMarkdownMode()
                    return true
                }
            case "+", "=":
                if case .image = session.contentState {
                    session.imageTransform.zoom(by: 1.25)
                    return true
                }
                if case .text = session.contentState {
                    session.adjustCodeFontSize(delta: 1)
                    return true
                }
            case "-":
                if case .image = session.contentState {
                    session.imageTransform.zoom(by: 1.0 / 1.25)
                    return true
                }
                if case .text = session.contentState {
                    session.adjustCodeFontSize(delta: -1)
                    return true
                }
            case "0":
                if case .image = session.contentState {
                    session.imageTransform.fitToWindow()
                    return true
                }
                if case .text = session.contentState {
                    session.resetCodeFontSize()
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
                if case .image = session.contentState {
                    session.imageTransform.rotateClockwise()
                    return true
                }
            default:
                break
            }
        }

        if mods == [.command, .option], key == "c" {
            session.copyCurrentPath()
            return true
        }

        guard mods.isEmpty else { return false }

        // Escape -> close floating preview
        if event.keyCode == 53 {
            onRequestClose?()
            return true
        }

        // Space -> Play/Pause when viewing video/audio; otherwise close preview popup!
        if key == " " {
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
            session.goPrevious()
            return true
        }
        if event.keyCode == 124 { // Right arrow
            if let tv = firstResponder as? NSTextView, tv.selectedRange().length > 0 { return false }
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

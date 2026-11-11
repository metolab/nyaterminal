import DesignSystem
import Foundation
import GhosttyTerminal
import os
import TerminalBackend

// The only file allowed to import GhosttyTerminal, see docs/ARCHITECTURE.md. Everything libghostty-shaped ends here. What is
// not the same on the two platforms is in `TerminalSurfaceView` at the bottom, the one thing here with `#if canImport`.

/// Makes surfaces, around the app's one `TerminalController`.
@MainActor
public final class GhosttyRendererFactory: TerminalRendererMaking {
    private let controller: TerminalController
    private var fontSize: Float?
    private var renderers: [WeakBox<GhosttyRenderer>] = []
    /// Applying a preference moves each surface's size, and that is not a person pinching one.
    private var isApplying = false

    public init(preferences: TerminalPreferences) {
        BundledFonts.register()
        controller = TerminalController(configuration: Self.configuration, theme: Self.theme)
        fontSize = preferences.fontSize
        controller.setTerminalConfiguration(Self.overrides(for: preferences))
    }

    public func makeRenderer(events: TerminalRendererEvents) -> any TerminalRendering {
        renderers.removeAll { $0.value == nil }
        let renderer = GhosttyRenderer(
            controller: controller, fontSize: fontSize, events: events,
            isApplying: { [weak self] in self?.isApplying ?? false }
        )
        renderers.append(WeakBox(renderer))
        return renderer
    }

    public func apply(_ preferences: TerminalPreferences) {
        isApplying = true
        defer { isApplying = false }
        fontSize = preferences.fontSize
        controller.setTerminalConfiguration(Self.overrides(for: preferences))
        for renderer in renderers.compactMap(\.value) { renderer.setFontSize(fontSize) }
    }

    /// What holds for every surface. Keys: `keybind = clear`, or libghostty's own bindings for ⌘D, ⌘T, ⌘W and the like would
    /// be asked before the app's menus. Copy stays. Paste does not, see `TerminalPaste`. Scrollback is on the server, so none
    /// here. Mouse hover links stay on.
    private static let configuration = TerminalConfiguration(startingFrom: .default) { builder in
        builder.withCursorStyleBlink(false)
        builder.withWindowPaddingX(4)
        builder.withWindowPaddingY(2)
        builder.withCustom("scrollback-limit", "0")
        builder.withCustom("keybind", "clear")
        builder.withCustom("keybind", "super+c=copy_to_clipboard")
        builder.withCustom("keybind", "super+a=select_all")
    }

    private static var theme: TerminalTheme {
        TerminalTheme(light: palette(TerminalPalette.light), dark: palette(TerminalPalette.dark))
    }

    private static func palette(_ palette: TerminalPalette) -> TerminalConfiguration {
        TerminalConfiguration { builder in
            builder.withBackground(palette.background)
            builder.withForeground(palette.foreground)
            builder.withCursorColor(palette.cursor)
            builder.withSelectionBackground(palette.selection)
            builder.withMinimumContrast(palette.minimumContrast)
            for (index, color) in palette.ansi.enumerated() { builder.withPalette(index, color: color) }
        }
    }

    private static func overrides(for preferences: TerminalPreferences) -> TerminalConfiguration {
        TerminalConfiguration { builder in
            builder.withCustom("macos-option-as-alt", preferences.optionKey.optionAsAlt)
            builder.withCustom("copy-on-select", preferences.copyOnSelect)
            // A list: the first family for every character it has, the next for the rest, then the system's own fallback.
            for family in [preferences.font.family, preferences.cjkFont.family] { builder.withFontFamily(family) }
        }
    }
}

/// `InMemoryTerminalSession` as `TerminalFeed`. It is safe from any thread, by its own documentation.
private struct GhosttyFeed: TerminalFeed {
    let session: InMemoryTerminalSession

    /// Bracketed paste is said to be on after every chunk, so that nothing the server sends can turn it off: see `TerminalPasteFence`.
    func receive(_ data: Data) {
        session.receive(data)
        session.receive(TerminalPasteFence.modeOn)
    }

    func setBacklogHandler(highWater: Int, lowWater: Int, _ handler: (@Sendable (Bool) -> Void)?) {
        session.setOutputBacklogHandler(highWater: highWater, lowWater: lowWater, handler)
    }
}

/// One surface and its session.
@MainActor
final class GhosttyRenderer: TerminalRendering, TerminalSurfaceOpenURLDelegate, TerminalSurfaceFontSizeDelegate {
    private let session: InMemoryTerminalSession
    private let view: TerminalSurfaceView
    private let events: TerminalRendererEvents
    private let isApplying: () -> Bool
    private var sawFirstFontSize = false

    var feed: any TerminalFeed { GhosttyFeed(session: session) }
    var platformView: NyaPlatformView { view }
    var fontSize: Float? { view.fontSize }

    init(
        controller: TerminalController, fontSize: Float?, events: TerminalRendererEvents,
        isApplying: @escaping () -> Bool
    ) {
        self.events = events
        self.isApplying = isApplying
        let box = OSAllocatedUnfairLock<TerminalSurfaceView?>(initialState: nil)
        session = InMemoryTerminalSession(
            write: TerminalPasteFence.writer(for: events),
            resize: { viewport in
                events.onGrid(TerminalGrid(columns: viewport.columns, rows: viewport.rows))
                Task { @MainActor in box.withLock { $0 }?.rows = Double(viewport.rows) }
            },
            suppressesPixelOnlyResizes: true
        )
        session.receive(TerminalPasteFence.modeOn)
        view = TerminalSurfaceView(frame: CGRect(x: 0, y: 0, width: 640, height: 400))
        box.withLock { $0 = view }
        view.events = events
        view.controller = controller
        view.delegate = self
        view.configuration = TerminalSurfaceOptions(backend: .inMemory(session), fontSize: fontSize)
    }

    @discardableResult
    func focus() -> Bool { view.takeFocus() }

    func focusForTyping() -> Bool { view.focusForTyping() }

    func setVisible(_ visible: Bool) { view.setSurfaceVisible(visible) }

    func setFontSize(_ points: Float?) {
        view.performBindingAction(points.map { "set_font_size:\($0)" } ?? "reset_font_size")
    }

    func viewportText() -> String? { session.readViewportText() }
    func waitUntilParsed() { session.waitForPendingOutput() }

    @discardableResult
    func typeText(_ text: String) -> Bool {
        for character in text {
            guard let press = TerminalKeyPress(typing: character), view.sendKey(press) else { return false }
        }
        return true
    }

    func terminalDidRequestOpenURL(_ url: String, kind: TerminalOpenURLKind) {
        switch TerminalLinks.classify(url) {
        case .web(let openable): events.onOpenURL(openable)
        case .path(let path): events.onOpenPath(path)
        case nil: break
        }
    }

    /// The first report is a new surface settling at its size. After that, unless the app itself moved it, it was a pinch.
    func terminalDidChangeFontSize(_ fontSize: Float) {
        defer { sawFirstFontSize = true }
        guard sawFirstFontSize, !isApplying() else { return }
        events.onFontSize(fontSize)
    }
}

// MARK: The view

#if canImport(UIKit)
import GameController
import UIKit

/// Over UIKit: gestures go to the server's scrollback, and pasting and drops go through the seam. Selection, the edit menu and
/// the software keyboard stay libghostty's, except that a tap never brings the keyboard.
final class TerminalSurfaceView: TerminalView {
    var events = TerminalRendererEvents()
    var rows: Double = 0
    private var wantsFocusInWindow = false
    private lazy var scroller = TerminalTouchScroller(view: self) { [weak self] delta in self?.scrolled(by: delta) }
    private lazy var clicker = TerminalTouchClicker(view: self) { [weak self] point in self?.tapped(at: point) }
    /// See `TerminalSurfaceResponder.swift`, with the rest of what this view does as a responder.
    lazy var pasteBar = TerminalPasteBar(
        paste: { [weak self] in self?.paste(nil) }, compose: { [weak self] in self?.events.onCompose() }
    )
    private lazy var keyboardReturn = KeyboardReturnWatch(view: self)
    private var dropTarget: TerminalDropTarget?

    override init(frame: CGRect) {
        super.init(frame: frame)
        inputAccessoryItems = [
            .esc, .ctrl, .alt, .tab, .divider, .arrowLeft, .arrowUp, .arrowDown, .arrowRight, .divider,
            .symbol("|"), .symbol("/"), .symbol("~"), .symbol("-"), .symbol("_"), .symbol("`")
        ]
        scroller.install()
        clicker.install()
        _ = keyboardReturn
        dropTarget = TerminalDropTarget(view: self) { [weak self] in self?.events ?? TerminalRendererEvents() }
    }

    /// After a tap's click. See `tapWithoutHardwareKeyboard` for one with no hardware keyboard.
    override func toggleSoftwareKeyboard() {
        let holds = keyboardReturn.holdsTap
        guard HardwareKeyboard.isAttached else { return tapWithoutHardwareKeyboard(puttingKeyboardAway: !holds) }
        if !holds { super.toggleSoftwareKeyboard() }
    }

    /// Selecting a pane takes the keyboard for one with a hardware keyboard. A software keyboard takes half the screen and
    /// resizes the pane, so that waits for a person to ask for it, from the input box.
    func takeFocus() -> Bool {
        guard HardwareKeyboard.isAttached else { return false }
        guard window != nil else {
            wantsFocusInWindow = true
            return false
        }
        return acquireProgrammaticFocus()
    }

    /// A person asked to type into the terminal, from the input box: the software keyboard comes with it.
    func focusForTyping() -> Bool { window != nil && acquireProgrammaticFocus() }

    /// A pane is selected before SwiftUI has put its surface in a window, and then asking had to wait.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, wantsFocusInWindow else { return }
        wantsFocusInWindow = false
        DispatchQueue.main.async { [weak self] in _ = self?.acquireProgrammaticFocus() }
    }

    /// libghostty's own scroll recognizers move a local scrollback that does not exist here. A pan with a selection up
    /// extends the selection, which is theirs. Ours is `scroller`.
    override func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        if scroller.owns(recognizer) { return selectionRegion == nil }
        if recognizer is UIPanGestureRecognizer, !clicker.owns(recognizer) {
            return selectionRegion != nil && super.gestureRecognizerShouldBegin(recognizer)
        }
        return super.gestureRecognizerShouldBegin(recognizer)
    }

    override func touchMenuItems(for context: TerminalTouchMenuContext) -> [UIMenuElement] {
        let link = linkUnder(context.sourcePoint)
        return TerminalTouchMenu.items(super.touchMenuItems(for: context), link: link, events: events) { [weak self] in
            self?.paste(nil)
        }
    }

    override func touchSelectionMenuItems(for context: TerminalTouchSelectionMenuContext) -> [UIMenuElement] {
        TerminalTouchMenu.items(super.touchSelectionMenuItems(for: context), link: nil, events: events) { [weak self] in
            self?.paste(nil)
        }
    }

    private func linkUnder(_ point: CGPoint) -> TerminalLink? {
        guard let cell = viewportCell(at: point) else { return nil }
        guard case .inMemory(let session) = configuration.backend else { return nil }
        return TerminalLinks.link(inScreen: session.readViewportText(), row: cell.row, column: cell.column)
    }

    private func scrolled(by delta: Double) {
        let rowHeight = rows > 0 ? bounds.height / rows : 17
        guard let (direction, lines) = scroller.accumulator.lines(forPoints: delta, rowHeight: rowHeight) else {
            return
        }
        events.onScroll(direction, lines, nil)
    }

    private func tapped(at point: CGPoint) {
        guard let cell = viewportCell(at: point) else { return }
        let tapped = TerminalCell(column: UInt16(clamping: cell.column), row: UInt16(clamping: cell.row))
        events.onPointer(TerminalPointerEvent(action: .press, button: .left, cell: tapped, modifiers: []))
        events.onPointer(TerminalPointerEvent(action: .release, button: .left, cell: tapped, modifiers: []))
    }
}
#elseif canImport(AppKit)
import AppKit

/// Over AppKit: the wheel goes to the server's scrollback, presses also go to the server for applications that track the
/// mouse, and pasting and drops go through the seam. Keys, selection and the input method stay libghostty's, but see `TerminalLeftPress`.
final class TerminalSurfaceView: TerminalView {
    var events = TerminalRendererEvents()
    var rows: Double = 0
    private var wantsFocusInWindow = false
    private var accumulator = ScrollAccumulator()
    private var lastDragCell: TerminalCell?
    private var rightPressIsLocal = false
    private var leftPress = TerminalLeftPress()

    func takeFocus() -> Bool {
        guard window != nil else {
            wantsFocusInWindow = true
            return false
        }
        return acquireProgrammaticFocus()
    }

    func focusForTyping() -> Bool { takeFocus() }

    /// A pane is selected before SwiftUI has put its surface in a window, and then asking had to wait.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, wantsFocusInWindow else { return }
        wantsFocusInWindow = false
        DispatchQueue.main.async { [weak self] in _ = self?.acquireProgrammaticFocus() }
    }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { events.onFocus() }
        return became
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = Double(event.scrollingDeltaY)
        let rowHeight = rows > 0 ? bounds.height / rows : 17
        let result = event.hasPreciseScrollingDeltas
            ? accumulator.lines(forPoints: delta, rowHeight: rowHeight)
            : ScrollAccumulator.lines(forNotches: delta)
        guard let (direction, lines) = result else { return }
        events.onScroll(direction, lines, cell(for: event))
    }

    override func mouseDown(with event: NSEvent) {
        switch leftPress.begin(event, cell: cell(for: event), hasSelection: selectionRegion != nil, events: events) {
        case .libghostty: super.mouseDown(with: event)
        case .program: window?.makeFirstResponder(self)
        case .programAfterClearing: super.mouseDown(with: event); super.mouseUp(with: event)
        }
        forward(.press, .left, event)
    }

    override func mouseUp(with event: NSEvent) {
        if leftPress.isLibghostty { super.mouseUp(with: event) }
        lastDragCell = nil
        forward(.release, .left, event)
    }

    override func mouseDragged(with event: NSEvent) {
        if leftPress.isLibghostty { super.mouseDragged(with: event) }
        guard let cell = cell(for: event), cell != lastDragCell else { return }
        lastDragCell = cell
        forward(.drag, .left, event)
    }

    /// A program asking for every motion (`?1003`) gets a move per cell entered. Not for libghostty's drags, which call this too.
    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard event.type == .mouseMoved, let cell = cell(for: event), cell != lastDragCell else { return }
        lastDragCell = cell
        forward(.move, .left, event)
    }

    override func otherMouseDown(with event: NSEvent) {
        super.otherMouseDown(with: event)
        forward(.press, .middle, event)
    }

    override func otherMouseUp(with event: NSEvent) {
        super.otherMouseUp(with: event)
        forward(.release, .middle, event)
    }

    /// A press on the selection is libghostty's, for its Copy menu, and asked before it handles the press. Anywhere else goes to
    /// the application, as with no selection at all: a drag in an application that tracks the mouse leaves one too.
    override func rightMouseDown(with event: NSEvent) {
        rightPressIsLocal = selectionContains(convert(event.locationInWindow, from: nil))
        super.rightMouseDown(with: event)
        if !rightPressIsLocal { forward(.press, .right, event) }
    }

    override func rightMouseUp(with event: NSEvent) {
        super.rightMouseUp(with: event)
        if !rightPressIsLocal { forward(.release, .right, event) }
        rightPressIsLocal = false
    }

    @IBAction override func paste(_ sender: Any?) { TerminalPasteRouter.pasteFromSystem(to: events) }

    /// A drop is a paste, see `TerminalDrop`. libghostty's own would type it, with a path on this Mac for a file.
    override func draggingEntered(_ drag: any NSDraggingInfo) -> NSDragOperation { TerminalDrop.operation(for: drag) }
    override func draggingUpdated(_ drag: any NSDraggingInfo) -> NSDragOperation { TerminalDrop.operation(for: drag) }
    override func performDragOperation(_ drag: any NSDraggingInfo) -> Bool { TerminalDrop.perform(drag, events) }

    /// Shift keeps a press local, as in any terminal, so that a selection is possible over an application that tracks the
    /// mouse. Command is for links.
    private func forward(_ action: TerminalMouseAction, _ button: TerminalMouseButton, _ event: NSEvent) {
        if let pointer = TerminalPointerEvent(action, button, event, cell: cell(for: event)) {
            events.onPointer(pointer)
        }
    }

    private func cell(for event: NSEvent) -> TerminalCell? {
        guard let cell = viewportCell(at: convert(event.locationInWindow, from: nil)) else { return nil }
        return TerminalCell(column: UInt16(clamping: cell.column), row: UInt16(clamping: cell.row))
    }
}
#endif

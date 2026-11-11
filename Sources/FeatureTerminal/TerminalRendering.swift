import DesignSystem
import Foundation
import TerminalBackend
import Transfers

/// The part of a renderer output goes through. Called off the main thread, and never blocks.
public protocol TerminalFeed: Sendable {
    /// Queues bytes for the parser.
    func receive(_ data: Data)
    /// Called with `true` at `highWater` unparsed bytes and with `false` back at `lowWater`, on any thread.
    func setBacklogHandler(highWater: Int, lowWater: Int, _ handler: (@Sendable (Bool) -> Void)?)
}

/// A pointer press in a pane, for applications that track the mouse.
public struct TerminalPointerEvent: Hashable, Sendable {
    public let action: TerminalMouseAction
    public let button: TerminalMouseButton
    public let cell: TerminalCell
    public let modifiers: TerminalMouseModifiers

    public init(
        action: TerminalMouseAction, button: TerminalMouseButton, cell: TerminalCell, modifiers: TerminalMouseModifiers
    ) {
        self.action = action
        self.button = button
        self.cell = cell
        self.modifiers = modifiers
    }
}

/// What a renderer reports. `onInput` and `onGrid` can come from any thread, the rest come on the main actor.
public struct TerminalRendererEvents: Sendable {
    /// Bytes a key press or the input method produced.
    public var onInput: @Sendable (Data) -> Void = { _ in }
    public var onGrid: @Sendable (TerminalGrid) -> Void = { _ in }
    public var onScroll: @MainActor @Sendable (TerminalScrollDirection, UInt16, TerminalCell?) -> Void = { _, _, _ in }
    public var onPointer: @MainActor @Sendable (TerminalPointerEvent) -> Void = { _ in }
    /// Asked at each left press: whether one with no Shift or Command makes no selection here, and goes to the program alone.
    public var programTakesPlainDrags: @MainActor @Sendable () -> Bool = { false }
    public var onPaste: @MainActor @Sendable (String) -> Void = { _ in }
    /// Files or an image were pasted, not text. They go to the machine first, see `TerminalPasteRouter`.
    public var onPasteAttachments: @MainActor @Sendable ([PasteAttachment]) -> Void = { _ in }
    public var onOpenURL: @MainActor @Sendable (URL) -> Void = { _ in }
    /// A path on the pane's machine was followed, to be shown in Files rather than opened.
    public var onOpenPath: @MainActor @Sendable (TerminalPathLink) -> Void = { _ in }
    /// The surface took keyboard focus, as when a person clicked on it.
    public var onFocus: @MainActor @Sendable () -> Void = {}
    /// A person asked for the pane without the keyboard: a tap on iOS, which brings none.
    public var onSelect: @MainActor @Sendable () -> Void = {}
    /// The surface gave keyboard focus up, to the input box or to nothing.
    public var onBlur: @MainActor @Sendable () -> Void = {}
    /// A person asked for the input box from the surface: its bar's button, or ⇧⌘E.
    public var onCompose: @MainActor @Sendable () -> Void = {}
    /// A pinch on the surface moved the font size.
    public var onFontSize: @MainActor @Sendable (Float) -> Void = { _ in }

    public init() {}
}

/// One terminal surface. `FeatureTerminal` knows libghostty only through this, and tests stand in for it.
@MainActor
public protocol TerminalRendering: AnyObject {
    var feed: any TerminalFeed { get }
    var platformView: NyaPlatformView { get }
    /// Asks for the keyboard. `false` if it cannot have it yet.
    @discardableResult func focus() -> Bool
    /// Takes the keyboard for typing straight into the terminal, a software keyboard included: a person asked for it. On iOS
    /// without a hardware keyboard `focus` brings none, and neither does a tap: this is the input box's ⌨.
    @discardableResult func focusForTyping() -> Bool
    /// Whether it should keep drawing. Parsing goes on either way.
    func setVisible(_ visible: Bool)
    func setFontSize(_ points: Float?)
    var fontSize: Float? { get }
    /// What the screen says now, one line per row.
    func viewportText() -> String?
    /// Blocks until what was received so far has been parsed. For tests.
    func waitUntilParsed()
    /// Types a key as a person would, for the accessory bar and tests. `false` if it has no such key.
    @discardableResult func typeText(_ text: String) -> Bool
}

public extension TerminalRendering {
    /// Where taking the keyboard needs nothing more than `focus`.
    @discardableResult func focusForTyping() -> Bool { focus() }
}

/// Makes surfaces. One per app, holding the one `TerminalController`.
@MainActor
public protocol TerminalRendererMaking: AnyObject {
    func makeRenderer(events: TerminalRendererEvents) -> any TerminalRendering
    /// The preferences changed, for existing surfaces and the next ones.
    func apply(_ preferences: TerminalPreferences)
}

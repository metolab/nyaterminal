import CoreGraphics
import Foundation
import ObjectiveC
import os
import SwiftUI

#if canImport(GameController)
import GameController
#endif

#if canImport(UIKit)
import UIKit
#endif

/// Computes where a held terminal view sits inside its container on iOS.
///
/// While the hold is off, the view fills the container and that resting size is remembered.
/// While the hold is on and the container becomes shorter at the same width (because the
/// software keyboard, the compose bar's key row, multiline compose growth, or the expanded
/// compose sheet took room), the view keeps its full resting height with ZERO PTY resize:
/// - When `cursorBottomY` is provided (from `UITextInput.caretRect(for: beginningOfDocument)`),
///   the view translates upward by only the minimum amount needed to keep the cursor visible
///   above `bounds.maxY` (`0...maxShift`), so prompts near the top of a fresh terminal are never
///   pushed off-screen.
/// - When `cursorBottomY` is `nil`, the view anchors at the container's bottom
///   (`y = bounds.maxY - kept.height`).
/// A width change (such as device rotation) or a container at least as tall fills normally.
public struct SteadyHeight: Sendable {
    public private(set) var kept: CGSize?

    public init() {}

    public mutating func seedKept(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        kept = size
    }

    public mutating func frame(
        in bounds: CGRect,
        holding: Bool,
        cursorBottomY: CGFloat? = nil
    ) -> CGRect {
        guard holding else {
            if bounds.width > 0, bounds.height > 0 {
                kept = bounds.size
            }
            return bounds
        }
        guard let kept, abs(kept.width - bounds.width) <= 0.5, kept.height > bounds.height else {
            return bounds
        }
        let maxShift = kept.height - bounds.height
        let shift: CGFloat
        if let cursorBottomY, cursorBottomY.isFinite, cursorBottomY > 0 {
            shift = min(max(0, cursorBottomY - bounds.height), maxShift)
        } else {
            shift = maxShift
        }
        return CGRect(
            x: bounds.minX,
            y: bounds.minY - shift,
            width: bounds.width,
            height: kept.height
        )
    }
}

/// Grace window when returning from the background while a terminal already had the keyboard:
/// a tap during the keyboard's return animation still clicks the terminal without immediately
/// dismissing the returning keyboard.
public struct KeyboardReturn: Sendable {
    public static let window = Duration.seconds(2)

    private var until: ContinuousClock.Instant?

    public init() {}

    public mutating func cameBack(hasKeyboard: Bool, at now: ContinuousClock.Instant) {
        until = hasKeyboard ? now + Self.window : nil
    }

    public func holdsTap(at now: ContinuousClock.Instant) -> Bool {
        guard let until else { return false }
        return now < until
    }
}

#if canImport(UIKit)
/// Reports whether an external hardware keyboard is attached on iOS.
public enum HardwareKeyboard {
    public static let isHiddenForTesting: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.environment["NYA_TEST_NO_HARDWARE_KEYBOARD"] != nil
        #else
        false
        #endif
    }()

    @MainActor
    public static var isAttached: Bool {
        !isHiddenForTesting && GCKeyboard.coalesced != nil
    }
}

/// Convenience helper for dismissing whichever responder holds the iOS software keyboard.
public enum SoftwareKeyboard {
    @MainActor
    public static func dismiss() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

/// Per-view observer for `KeyboardReturn` tied to its own window scene returning to the foreground.
@MainActor
final class KeyboardReturnWatch: NSObject {
    private weak var view: UIView?
    private var state = KeyboardReturn()

    init(view: UIView) {
        self.view = view
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(sceneComesBack(_:)),
            name: UIScene.willEnterForegroundNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func sceneComesBack(_ notification: Notification) {
        guard let view,
              let scene = notification.object as? UIScene,
              scene === view.window?.windowScene
        else { return }
        state.cameBack(hasKeyboard: view.isFirstResponder, at: .now)
    }

    var holdsTap: Bool {
        state.holdsTap(at: .now)
    }
}

/// Coordinates holding iOS terminal surface heights steady while the software keyboard or compose
/// box is active, so opening the keyboard, typing newlines, expanding the compose box, or toggling
/// between the compose box and direct terminal keyboard NEVER resizes the terminal PTY.
@MainActor
public final class TerminalHeightHold: NSObject {
    /// Minimum keyboard frame height treated as a full software keyboard (distinguishing an
    /// on-screen software keyboard from an iPad hardware-keyboard ~55pt shortcut bar).
    static let softwareKeyboardMinHeight: CGFloat = 120

    private struct FastPathCursorState: Sendable {
        var isOn: Bool = false
        var relayoutPending: Bool = false
    }

    private let isWanted: @MainActor () -> Bool
    private var keyboardIsUp = false
    private var softwareKeyboardVisible = false
    private var composeWriters: Set<AnyHashable> = []
    private var surfaceWriters: Set<AnyHashable> = []
    private var wasOn = false
    /// Shared resting container heights keyed by width (matched within `0.5pt` epsilon) so
    /// switching to a cached or brand-new session while `isOn == true` mounts at resting height
    /// instead of shrinking to the keyboard-reduced container height.
    private var keptHeightByWidth: [(width: CGFloat, height: CGFloat)] = []
    private let fastPathState = OSAllocatedUnfairLock(initialState: FastPathCursorState())
    private let containers = NSHashTable<UIView>.weakObjects()

    public init(isWanted: @escaping @MainActor () -> Bool = { !HardwareKeyboard.isAttached }) {
        self.isWanted = isWanted
        super.init()
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(keyboardWillShow(_:)),
            name: UIResponder.keyboardWillShowNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(keyboardWillChangeFrame(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(keyboardDidHide(_:)),
            name: UIResponder.keyboardDidHideNotification,
            object: nil
        )
        #if canImport(GameController)
        center.addObserver(
            self,
            selector: #selector(hardwareKeyboardChanged(_:)),
            name: .GCKeyboardDidConnect,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(hardwareKeyboardChanged(_:)),
            name: .GCKeyboardDidDisconnect,
            object: nil
        )
        #endif
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Whether hosted terminal surfaces should hold their resting height right now.
    ///
    /// - Compose box editing ALWAYS holds height (its expander, key row, and multiline growth are
    ///   transient while focused and collapse back to one line at rest).
    /// - An actual on-screen software keyboard holds height from `keyboardWillShow` until
    ///   `keyboardDidHide` finishes so the terminal never resizes during hide animation.
    /// - Direct terminal surface focus holds height whenever software keyboard mode applies
    ///   (`isWanted()`).
    public var isOn: Bool {
        !composeWriters.isEmpty
            || softwareKeyboardVisible
            || (isWanted() && (keyboardIsUp || !surfaceWriters.isEmpty))
    }

    /// Called before the compose text view becomes first responder so the terminal is already held
    /// before SwiftUI lays out the expanded key row or multiline height.
    public func beganCompose(_ writer: AnyHashable) {
        composeWriters.insert(writer)
        reconsider()
    }

    public func endedCompose(_ writer: AnyHashable) {
        composeWriters.remove(writer)
        reconsider()
    }

    /// Called before the terminal surface itself becomes first responder (via the ⌨ button).
    public func beganSurface(_ writer: AnyHashable) {
        surfaceWriters.insert(writer)
        reconsider()
    }

    public func endedSurface(_ writer: AnyHashable) {
        surfaceWriters.remove(writer)
        reconsider()
    }

    func watch(_ container: UIView) {
        containers.add(container)
    }

    func recordRestingSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        if let idx = keptHeightByWidth.firstIndex(where: { abs($0.width - size.width) <= 0.5 }) {
            keptHeightByWidth[idx] = (width: size.width, height: size.height)
        } else {
            keptHeightByWidth.append((width: size.width, height: size.height))
            if keptHeightByWidth.count > 16 {
                keptHeightByWidth.removeFirst()
            }
        }
    }

    public func keptHeight(forWidth width: CGFloat) -> CGFloat? {
        guard width > 0 else { return nil }
        return keptHeightByWidth.first(where: { abs($0.width - width) <= 0.5 })?.height
    }

    /// Lock-guarded, zero-allocation relayout hint safe to call from the C-ABI PTY pump thread:
    /// does zero heap allocations and zero MainActor dispatches when the hold is off or a relayout
    /// is already queued.
    public nonisolated func notifyCursorMayHaveMovedFromBackground() {
        let shouldDispatch = fastPathState.withLock { st -> Bool in
            guard st.isOn, !st.relayoutPending else { return false }
            st.relayoutPending = true
            return true
        }
        guard shouldDispatch else { return }
        DispatchQueue.main.async { [weak self] in
            self?.drainScheduledCursorRelayout()
        }
    }

    /// Coalesced relayout hint invoked on `@MainActor` when scrollbar state changes while active.
    public func notifyCursorMayHaveMoved() {
        let currentlyOn = isOn
        fastPathState.withLock { $0.isOn = currentlyOn }
        guard currentlyOn else { return }
        let shouldDispatch = fastPathState.withLock { st -> Bool in
            guard st.isOn, !st.relayoutPending else { return false }
            st.relayoutPending = true
            return true
        }
        guard shouldDispatch else { return }
        DispatchQueue.main.async { [weak self] in
            self?.drainScheduledCursorRelayout()
        }
    }

    private func drainScheduledCursorRelayout() {
        let stillOn = isOn
        fastPathState.withLock { st in
            st.isOn = stillOn
            st.relayoutPending = false
        }
        guard stillOn else { return }
        for container in containers.allObjects {
            container.setNeedsLayout()
        }
    }

    private func reconsider() {
        let holds = isOn
        fastPathState.withLock { st in
            st.isOn = holds
            if !holds {
                st.relayoutPending = false
            }
        }
        guard holds != wasOn else { return }
        wasOn = holds
        for container in containers.allObjects {
            container.setNeedsLayout()
        }
    }

    @objc private func keyboardWillShow(_ notification: Notification) {
        keyboardIsUp = true
        updateSoftwareKeyboardVisibility(from: notification)
        reconsider()
    }

    @objc private func keyboardWillChangeFrame(_ notification: Notification) {
        updateSoftwareKeyboardVisibility(from: notification)
        reconsider()
    }

    @objc private func keyboardDidHide(_ notification: Notification) {
        keyboardIsUp = false
        softwareKeyboardVisible = false
        reconsider()
    }

    @objc private func hardwareKeyboardChanged(_ notification: Notification) {
        reconsider()
    }

    private func resolveScreenHeight() -> CGFloat {
        let containerScenes = containers.allObjects.compactMap { $0.window?.windowScene }
        if let active = containerScenes.first(where: { $0.activationState == .foregroundActive }) {
            return active.screen.bounds.height
        }
        if let first = containerScenes.first {
            return first.screen.bounds.height
        }
        let connectedScenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let active = connectedScenes.first(where: { $0.activationState == .foregroundActive }) {
            return active.screen.bounds.height
        }
        if let first = connectedScenes.first {
            return first.screen.bounds.height
        }
        return UIScreen.main.bounds.height
    }

    private func updateSoftwareKeyboardVisibility(from notification: Notification) {
        guard let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else {
            return
        }
        let screenHeight = resolveScreenHeight()
        let visibleOverlap = max(0, screenHeight - endFrame.minY)
        let effectiveHeight = min(endFrame.height, visibleOverlap)
        if effectiveHeight > Self.softwareKeyboardMinHeight {
            keyboardIsUp = true
            softwareKeyboardVisible = true
        } else {
            // Includes both fully hidden (<= 1pt) and iPad hardware-keyboard ~55pt shortcut bars.
            softwareKeyboardVisible = false
            if effectiveHeight <= 1 {
                keyboardIsUp = false
            }
        }
    }
}

/// Hosts a long-lived `UIView` (such as `NyaIOSTerminalView`) inside SwiftUI with `TerminalHeightHold`
/// support and safe multi-container handoff when SwiftUI creates a new container before dismantling
/// the previous one.
struct IOSTerminalHostView: UIViewRepresentable {
    let view: UIView
    let hold: TerminalHeightHold?

    init(view: UIView, hold: TerminalHeightHold? = nil) {
        self.view = view
        self.hold = hold
    }

    func makeUIView(context: Context) -> IOSTerminalHostContainerView {
        let container = IOSTerminalHostContainerView(hold: hold)
        adopt(by: container)
        return container
    }

    func updateUIView(_ container: IOSTerminalHostContainerView, context: Context) {
        refresh(container)
    }

    static func dismantleUIView(_ container: IOSTerminalHostContainerView, coordinator: ()) {
        release(from: container)
    }

    @MainActor
    private func adopt(by container: IOSTerminalHostContainerView) {
        IOSHostContainers.of(view).add(container)
        IOSHostContainers.setHosted(view, by: container)
        Self.place(view, in: container)
    }

    @MainActor
    private func refresh(_ container: IOSTerminalHostContainerView) {
        let previous = IOSHostContainers.hosted(by: container)
        if previous !== view {
            if let previous {
                Self.release(previous, from: container)
            }
            adopt(by: container)
            return
        }
        guard IOSHostContainers.of(view).newest === container else { return }
        Self.place(view, in: container)
    }

    @MainActor
    private static func release(from container: IOSTerminalHostContainerView) {
        guard let view = IOSHostContainers.hosted(by: container) else { return }
        release(view, from: container)
    }

    @MainActor
    private static func release(_ view: UIView, from container: IOSTerminalHostContainerView) {
        let containers = IOSHostContainers.of(view)
        containers.remove(container)
        IOSHostContainers.setHosted(nil, by: container)
        if let next = containers.newest {
            place(view, in: next)
        } else if view.superview === container {
            view.removeFromSuperview()
        }
    }

    @MainActor
    private static func place(_ view: UIView, in container: IOSTerminalHostContainerView) {
        guard view.superview !== container else { return }
        let hadKeyboard = view.isFirstResponder
        view.removeFromSuperview()
        if container.hold != nil {
            // A held view is positioned strictly by `IOSTerminalHostContainerView.layoutSubviews`
            // via `SteadyHeight`, never auto-shrunk during placement.
            view.autoresizingMask = []
            if container.bounds.width > 0,
               view.frame == .zero || abs(view.frame.width - container.bounds.width) > 0.5
            {
                let initial = container.initialFrame(for: container.bounds)
                if !initial.isEmpty {
                    view.frame = initial
                    container.clipsToBounds = initial != container.bounds
                }
            }
            container.setNeedsLayout()
        } else {
            view.frame = container.bounds
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        }
        container.addSubview(view)
        if hadKeyboard {
            _ = view.becomeFirstResponder()
        }
    }
}

/// Container view that applies `SteadyHeight` during `layoutSubviews`, shifting the hosted terminal
/// upward out of its clipped top edge whenever `TerminalHeightHold.isOn` is true.
final class IOSTerminalHostContainerView: UIView {
    let hold: TerminalHeightHold?
    private(set) var steady = SteadyHeight()

    init(hold: TerminalHeightHold?) {
        self.hold = hold
        super.init(frame: .zero)
        hold?.watch(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    /// Explicitly attaches a hosted view for unit tests or programmatic hosting.
    func hostForTesting(_ view: UIView) {
        IOSHostContainers.of(view).add(self)
        IOSHostContainers.setHosted(view, by: self)
        view.removeFromSuperview()
        view.autoresizingMask = []
        if bounds.width > 0,
           view.frame == .zero || abs(view.frame.width - bounds.width) > 0.5
        {
            let initial = initialFrame(for: bounds)
            if !initial.isEmpty {
                view.frame = initial
                clipsToBounds = initial != bounds
            }
        }
        addSubview(view)
        setNeedsLayout()
    }

    func initialFrame(for bounds: CGRect) -> CGRect {
        guard let hold else { return bounds }
        if hold.isOn {
            seedSteadyFromSharedHoldIfNeeded(for: bounds)
        }
        let frame = steady.frame(in: bounds, holding: hold.isOn, cursorBottomY: nil)
        if !hold.isOn, bounds.width > 0, bounds.height > 0 {
            hold.recordRestingSize(bounds.size)
        }
        return frame
    }

    private func seedSteadyFromSharedHoldIfNeeded(
        for bounds: CGRect,
        fallbackViewSize: CGSize = .zero
    ) {
        guard let hold, bounds.width > 0 else { return }
        if let kept = steady.kept, abs(kept.width - bounds.width) <= 0.5 {
            return
        }
        if let sharedHeight = hold.keptHeight(forWidth: bounds.width), sharedHeight > 0 {
            steady.seedKept(CGSize(width: bounds.width, height: sharedHeight))
        } else if fallbackViewSize.width > 0,
                  fallbackViewSize.height > bounds.height,
                  abs(fallbackViewSize.width - bounds.width) <= 0.5
        {
            steady.seedKept(fallbackViewSize)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let hold,
              let view = IOSHostContainers.hosted(by: self),
              view.superview === self
        else { return }
        if hold.isOn {
            seedSteadyFromSharedHoldIfNeeded(for: bounds, fallbackViewSize: view.frame.size)
        }
        let cursorBottomY: CGFloat? = {
            guard hold.isOn, let textInput = view as? any UITextInput else { return nil }
            let caret = textInput.caretRect(for: textInput.beginningOfDocument)
            guard !caret.isNull, !caret.isInfinite, caret.height > 0, caret.minY > 0 else {
                return nil
            }
            // In Ghostty's `UITerminalView`, `imePoint().y` (surfaced as `caret.minY`) reports
            // the bottom Y coordinate of the active cursor cell in view points.
            return caret.minY
        }()
        let frame = steady.frame(in: bounds, holding: hold.isOn, cursorBottomY: cursorBottomY)
        if !hold.isOn, bounds.width > 0, bounds.height > 0 {
            hold.recordRestingSize(bounds.size)
        }
        if view.frame != frame {
            view.frame = frame
        }
        clipsToBounds = frame != bounds
    }
}

@MainActor
private final class IOSHostContainers {
    private var containers: [WeakContainer] = []
    private static let key = UnsafeRawPointer(UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1))
    private static let hostedKey = UnsafeRawPointer(UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1))

    private struct WeakContainer {
        weak var value: IOSTerminalHostContainerView?
    }

    private final class HostedBox {
        weak var view: UIView?
    }

    static func of(_ view: UIView) -> IOSHostContainers {
        if let existing = objc_getAssociatedObject(view, key) as? IOSHostContainers {
            return existing
        }
        let made = IOSHostContainers()
        objc_setAssociatedObject(view, key, made, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return made
    }

    var newest: IOSTerminalHostContainerView? {
        containers.last { $0.value != nil }?.value
    }

    static func hosted(by container: IOSTerminalHostContainerView) -> UIView? {
        (objc_getAssociatedObject(container, hostedKey) as? HostedBox)?.view
    }

    static func setHosted(_ view: UIView?, by container: IOSTerminalHostContainerView) {
        if let view {
            let box = HostedBox()
            box.view = view
            objc_setAssociatedObject(container, hostedKey, box, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        } else {
            objc_setAssociatedObject(container, hostedKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
    }

    func add(_ container: IOSTerminalHostContainerView) {
        remove(container)
        containers.append(WeakContainer(value: container))
    }

    func remove(_ container: IOSTerminalHostContainerView) {
        containers.removeAll { $0.value == nil || $0.value === container }
    }
}
#endif

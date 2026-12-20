import CoreGraphics
import Foundation
import ObjectiveC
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
/// compose sheet took room), the view keeps its full resting height anchored at the container's
/// bottom (`y = bounds.maxY - kept.height`) so its top translates out of sight while its bottom
/// rows stay visible right above the compose bar / keyboard — with ZERO PTY resize.
/// A width change (such as device rotation) or a container at least as tall fills normally.
public struct SteadyHeight: Sendable {
    public private(set) var kept: CGSize?

    public init() {}

    public mutating func frame(in bounds: CGRect, holding: Bool) -> CGRect {
        guard holding else {
            if bounds.width > 0, bounds.height > 0 {
                kept = bounds.size
            }
            return bounds
        }
        guard let kept, kept.width == bounds.width, kept.height > bounds.height else {
            return bounds
        }
        return CGRect(
            x: bounds.minX,
            y: bounds.maxY - kept.height,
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

    private let isWanted: @MainActor () -> Bool
    private var keyboardIsUp = false
    private var softwareKeyboardVisible = false
    private var composeWriters: Set<AnyHashable> = []
    private var surfaceWriters: Set<AnyHashable> = []
    private var wasOn = false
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
            selector: #selector(keyboardDidHide(_:)),
            name: UIResponder.keyboardDidHideNotification,
            object: nil
        )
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

    private func reconsider() {
        let holds = isOn
        guard holds != wasOn else { return }
        wasOn = holds
        for container in containers.allObjects {
            container.setNeedsLayout()
        }
    }

    @objc private func keyboardWillShow(_ notification: Notification) {
        keyboardIsUp = true
        if let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
           endFrame.height > Self.softwareKeyboardMinHeight {
            softwareKeyboardVisible = true
        }
        reconsider()
    }

    @objc private func keyboardDidHide(_ notification: Notification) {
        keyboardIsUp = false
        softwareKeyboardVisible = false
        reconsider()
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
            if view.frame == .zero, !container.bounds.isEmpty {
                view.frame = container.bounds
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
        addSubview(view)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let hold,
              let view = IOSHostContainers.hosted(by: self),
              view.superview === self
        else { return }
        let frame = steady.frame(in: bounds, holding: hold.isOn)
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

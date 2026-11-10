import Foundation

/// When an app comes back from the background, a surface that had the keyboard still has it, and the keyboard takes a moment to
/// return. A tap in that moment is not meant to put away a keyboard not yet in sight. Taken as usual, it would put away the one
/// on its way, and a person would see it show and go. So for a short while after coming back, a tap leaves the keyboard as it is,
/// and still reaches the terminal as a click.
struct KeyboardReturn {
    /// Long enough for the keyboard's animation and for someone reacting to the app's return with a tap. A tap later than this
    /// can only mean what it usually means, as the keyboard has been in plain sight. A wrong guess costs one more tap.
    static let window = Duration.seconds(2)

    private var until: ContinuousClock.Instant?

    mutating func cameBack(hasKeyboard: Bool, at now: ContinuousClock.Instant) {
        until = hasKeyboard ? now + Self.window : nil
    }

    /// Whether a tap at this time must not toggle the keyboard.
    func holdsTap(at now: ContinuousClock.Instant) -> Bool {
        guard let until else { return false }
        return now < until
    }
}

extension TerminalHub {
    /// Whether terminals keep their size while someone writes, on iOS with no hardware keyboard: one has no software keyboard to
    /// make room for, and its bar stays up for as long as a terminal has the keys, which would never give a held one its room back.
    @MainActor static var holdsHeight: Bool {
        #if canImport(UIKit)
        !HardwareKeyboard.isAttached
        #else
        false
        #endif
    }
}

#if canImport(UIKit)
import GameController
import UIKit

/// Whether a hardware keyboard is attached, which decides what a tap on the terminal does and whether the input box stands aside.
enum HardwareKeyboard {
    /// A Debug build under test can be told there is none (`NYA_TEST_NO_HARDWARE_KEYBOARD`): a simulator run by XCUITest has one,
    /// and the software keyboard's path could not be reached through real taps otherwise.
    static let isHiddenForTesting: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.environment["NYA_TEST_NO_HARDWARE_KEYBOARD"] != nil
        #else
        false
        #endif
    }()

    @MainActor static var isAttached: Bool { !isHiddenForTesting && GCKeyboard.coalesced != nil }
}

/// `KeyboardReturn` for one view, from its own scene coming back.
@MainActor
final class KeyboardReturnWatch: NSObject {
    private weak var view: UIView?
    private var state = KeyboardReturn()

    init(view: UIView) {
        self.view = view
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(sceneComesBack), name: UIScene.willEnterForegroundNotification, object: nil
        )
    }

    @objc private func sceneComesBack(_ notification: Notification) {
        guard let view, let scene = notification.object as? UIScene, scene === view.window?.windowScene else { return }
        state.cameBack(hasKeyboard: view.isFirstResponder, at: .now)
    }

    var holdsTap: Bool { state.holdsTap(at: .now) }
}
#endif

#if canImport(UIKit)
import UIKit

/// What the iOS surface does as a responder, which is UIKit's and not libghostty's, so it is here rather than in `GhosttySurface.swift`:
/// where the keyboard is, its key commands, the system's paste, and the bar above the software keyboard.
extension TerminalSurfaceView {
    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { events.onFocus() }
        return became
    }

    /// To the input box, or to nothing. The input box shows again where it stood aside for the terminal's keyboard.
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { events.onBlur() }
        return resigned
    }

    /// ⇧⌘E goes to the input box, as its own ⇧⌘E comes back here.
    override var keyCommands: [UIKeyCommand]? {
        let compose = UIKeyCommand(
            title: L10n.text("compose.switchToBox"), action: #selector(composeKeyCommand), input: "e",
            modifierFlags: [.command, .shift]
        )
        compose.wantsPriorityOverSystemBehavior = true
        return (super.keyCommands ?? []) + [compose]
    }

    @objc private func composeKeyCommand() {
        events.onCompose()
    }

    @IBAction override func paste(_ sender: Any?) {
        TerminalPasteRouter.pasteFromSystem(to: events)
    }

    /// libghostty's bar, with a paste button beside it that goes through the seam, and the input box's. Its own paste key cannot be
    /// redirected.
    override var inputAccessoryView: UIView? {
        guard let bar = super.inputAccessoryView else { return nil }
        return pasteBar.wrapping(bar)
    }
}
#endif

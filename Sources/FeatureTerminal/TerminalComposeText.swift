#if canImport(UIKit)
import DesignSystem
import SwiftUI
import UIKit

/// UIKit's text view, for what SwiftUI's field cannot set: smart quotes and dashes off, so that a command's `"` stays one, and key
/// commands for ⌘↩ and ⇧⌘E. No autocorrection or spelling, at the owner's request (2026-11-09): what is written here is often a
/// command, a path or a name the dictionary does not know. Capitals do not start a line by themselves either.
struct ComposeTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    @Binding var isComposing: Bool
    /// Lines it grows to before it scrolls. `nil` takes the height it is offered.
    let maxLines: Int?
    let accessibilityLabel: String
    /// Told while the box has the keys, so that the terminal above keeps its size as the box's row of keys and the keyboard come.
    let heightHold: HeightHold
    let onSend: () -> Void
    let onLeave: () -> Void

    static let insets = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ComposeUITextView {
        let view = ComposeUITextView()
        view.delegate = context.coordinator
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.textContainerInset = Self.insets
        view.textContainer.lineFragmentPadding = 0
        view.autocapitalizationType = .none
        view.autocorrectionType = .no
        view.spellCheckingType = .no
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.accessibilityIdentifier = "compose.field"
        view.text = text
        view.heightHold = heightHold
        return view
    }

    func updateUIView(_ view: ComposeUITextView, context: Context) {
        context.coordinator.parent = self
        view.accessibilityLabel = accessibilityLabel
        view.onSend = { context.coordinator.parent.onSend() }
        view.onLeave = { context.coordinator.parent.onLeave() }
        // Never under an input method's open composition, which the text view holds and the binding does not.
        if view.text != text, view.markedTextRange == nil { view.text = text }
        view.wantsFocus = isFocused
        if isFocused, !view.isFirstResponder {
            view.takeFocusSoon()
        } else if !isFocused, view.isFirstResponder {
            _ = view.resignFirstResponder()
        }
        // One line at rest shows the draft's start, so that a tap there puts the caret about where it looks.
        if !isFocused, !view.isFirstResponder, view.contentOffset != .zero {
            view.setContentOffset(.zero, animated: false)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ComposeUITextView, context: Context) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 280
        let content = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let line = (uiView.font ?? .preferredFont(forTextStyle: .body)).lineHeight
        let one = ceil(line + Self.insets.top + Self.insets.bottom)
        guard let maxLines else {
            let offered = proposal.height.flatMap { $0.isFinite ? $0 : nil }
            return CGSize(width: width, height: max(offered ?? content, one))
        }
        let most = ceil(line * CGFloat(maxLines) + Self.insets.top + Self.insets.bottom)
        return CGSize(width: width, height: min(max(content, one), most))
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ComposeTextView

        init(_ parent: ComposeTextView) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            // An open composition is not text yet: the binding gets it when the input method commits.
            let composing = textView.markedTextRange != nil
            if parent.isComposing != composing { parent.isComposing = composing }
            guard !composing else { return }
            parent.text = textView.text
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !parent.isFocused { parent.isFocused = true }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            parent.text = textView.text
            if parent.isComposing { parent.isComposing = false }
            if parent.isFocused { parent.isFocused = false }
        }
    }
}

final class ComposeUITextView: UITextView {
    var onSend: () -> Void = {}
    var onLeave: () -> Void = {}
    /// Whether the box should have the keyboard. Asked for before the view is in a window, it takes it on arrival.
    var wantsFocus = false
    var heightHold: HeightHold?
    private var writer: AnyHashable { ObjectIdentifier(self) }

    func takeFocusSoon() {
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.wantsFocus, !self.isFirstResponder, self.window != nil else { return }
            _ = self.becomeFirstResponder()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { heightHold?.ended(writer) }
        if wantsFocus { takeFocusSoon() }
    }

    /// The hold is told first, so that the row of keys coming with the focus does not shrink the terminal before it is held.
    override func becomeFirstResponder() -> Bool {
        heightHold?.began(writer)
        let became = super.becomeFirstResponder()
        if !became, !isFirstResponder { heightHold?.ended(writer) }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { heightHold?.ended(writer) }
        return resigned
    }

    /// ⌘↩ sends with Return, as Send does; ⇧⌘E gives the keyboard to the terminal, whose own ⇧⌘E comes back here.
    override var keyCommands: [UIKeyCommand]? {
        let send = UIKeyCommand(
            title: L10n.text("compose.sendAndReturn"), action: #selector(sendCommand), input: "\r",
            modifierFlags: .command
        )
        send.wantsPriorityOverSystemBehavior = true
        let leave = UIKeyCommand(
            title: L10n.text("compose.switchToTerminal"), action: #selector(leaveCommand), input: "e",
            modifierFlags: [.command, .shift]
        )
        leave.wantsPriorityOverSystemBehavior = true
        return (super.keyCommands ?? []) + [send, leave]
    }

    @objc private func sendCommand() { onSend() }
    @objc private func leaveCommand() { onLeave() }
}
#endif

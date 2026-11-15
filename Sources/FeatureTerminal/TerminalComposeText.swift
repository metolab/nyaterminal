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
    /// The box's corners, which the text view clips to itself. Its own clip is a rectangle, so a line scrolled to the edge and the
    /// scroll indicator showed in the corners, outside the rounded box that SwiftUI draws around it.
    static let cornerRadius: CGFloat = 19

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ComposeUITextView {
        let view = ComposeUITextView()
        view.delegate = context.coordinator
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.textContainerInset = Self.insets
        view.textContainer.lineFragmentPadding = 0
        view.layer.cornerRadius = Self.cornerRadius
        view.layer.cornerCurve = .continuous
        view.clipsToBounds = true
        view.showsHorizontalScrollIndicator = false
        // Off the border and clear of the corners, where the clip would cut the indicator's ends.
        view.verticalScrollIndicatorInsets = UIEdgeInsets(
            top: Self.cornerRadius / 2, left: 0, bottom: Self.cornerRadius / 2, right: 2
        )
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
        // Rounded up as the text view rounds its content size: 38.3 here against 39 there left every short draft scrolling by 0.7.
        let content = ceil(uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        let one = uiView.height(ofLines: 1, width: width)
        guard let maxLines else {
            let offered = proposal.height.flatMap { $0.isFinite ? $0 : nil }
            return CGSize(width: width, height: max(offered ?? content, one))
        }
        let most = uiView.height(ofLines: maxLines, width: width)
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
            (textView as? ComposeUITextView)?.textDidChange()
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
    /// Measures lines as this view lays them out.
    private let sizer = UITextView()
    private var laidOutHeight: CGFloat = 0
    private var caretWanted = false

    /// The height of so many lines here, measured as TextKit lays them out rather than from the font: a line of the body font is
    /// 22 pt laid out and 20.3 by its `lineHeight`, so six lines from the font showed five and a half, the top one cut.
    func height(ofLines lines: Int, width: CGFloat) -> CGFloat {
        sizer.font = font
        sizer.textContainerInset = textContainerInset
        sizer.textContainer.lineFragmentPadding = textContainer.lineFragmentPadding
        sizer.text = String(repeating: "\n", count: max(lines, 1) - 1)
        return ceil(sizer.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
    }

    /// After every change, an open composition's included. SwiftUI measures the box again, which it would otherwise do only as
    /// the binding changes, and the binding does not have a composition: the box stayed short and scrolled while one was open. The
    /// caret is kept in sight once the change is laid out.
    func textDidChange() {
        invalidateIntrinsicContentSize()
        caretWanted = true
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // A box that grew or shrank, by a line or by being pulled up or down, keeps its caret in sight as well.
        if bounds.height != laidOutHeight {
            laidOutHeight = bounds.height
            if isFirstResponder { caretWanted = true }
        }
        guard caretWanted else { return }
        caretWanted = false
        keepCaretInSight()
    }

    /// UIKit scrolls only as far as the caret, which left a last line on the box's bottom edge with its margin out of sight, as if
    /// it would not scroll to the end. The margin comes into sight with it.
    private func keepCaretInSight() {
        guard let end = selectedTextRange?.end else { return }
        let caret = caretRect(for: end)
        guard !caret.isNull, !caret.isInfinite else { return }
        scrollRectToVisible(caret.insetBy(dx: 0, dy: -textContainerInset.bottom), animated: false)
    }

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

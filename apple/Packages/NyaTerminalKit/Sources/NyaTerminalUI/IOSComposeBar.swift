#if canImport(UIKit)
import GameController
import SwiftUI
import UIKit

/// The input box under a terminal on iOS, matching legacy NyaTerminal's `TerminalComposeBar`:
///
/// - At rest, strictly one line tall (showing the draft's first line + `+N more` if multiline)
///   so leaving a draft never resizes the terminal above it.
/// - Tapping the field holds the terminal's height steady via `TerminalHeightHold` BEFORE the
///   keyboard, expander handle, multiline text growth, or bottom key row lay out, pushing the
///   terminal upward without changing its size.
/// - Tapping `⌨` hands the keyboard directly to the terminal itself; while the terminal owns a
///   software keyboard, this bar stands aside unless a hardware keyboard is attached.
/// - While focused, a row of quick terminal keys (`esc`, `⇧⇥`, `⌃C`, arrows, `↵`) sits under the
///   box and sends straight to the terminal.
public struct IOSComposeBar: View {
    private let session: GhosttyWindowSession
    @Bindable private var composeState: TerminalComposeState
    private let heightHold: TerminalHeightHold
    private let target: String?

    @State private var isFocused = false
    @State private var isExpanded = false
    /// An IME composition (`markedTextRange != nil`) is active: placeholder must stay hidden.
    @State private var isComposing = false
    /// Tracked via `GCKeyboard` notifications so disconnecting/connecting updates live.
    @State private var hasHardwareKeyboard = HardwareKeyboard.isAttached

    public init(
        session: GhosttyWindowSession,
        heightHold: TerminalHeightHold = SharedGhosttyController.shared.heightHold,
        target: String? = nil
    ) {
        self.session = session
        self._composeState = Bindable(wrappedValue: session.composeState)
        self.heightHold = heightHold
        self.target = target
    }

    public var body: some View {
        // Keep an outer stack mounted even when standing aside so `composeRequestCount` changes
        // from the terminal accessory bar (✎) or ⇧⌘E are always observed.
        VStack(spacing: 0) {
            if isFocused || !standsAside {
                bar
            }
        }
        .onChange(of: composeState.composeRequestCount) { _, _ in
            isFocused = true
        }
        .onChange(of: isFocused) { _, focused in
            if focused {
                session.acknowledgeAgentIfNeeded()
                session.claimControl()
            } else {
                isExpanded = false
            }
        }
        .onReceive(Self.keyboardConnects) { _ in
            hasHardwareKeyboard = !HardwareKeyboard.isHiddenForTesting
        }
        .onReceive(Self.keyboardDisconnects) { _ in
            hasHardwareKeyboard = false
        }
        .layoutPriority(isExpanded ? 1 : 0)
        .id(session.sessionIdentifier)
    }

    /// When the terminal has direct software-keyboard focus, stand aside so only the terminal's
    /// accessory bar sits above the keyboard.
    private var standsAside: Bool {
        composeState.isDirectKeyboardActive && !hasHardwareKeyboard
    }

    private var bar: some View {
        VStack(spacing: Self.spacingMedium) {
            if isFocused {
                expander
            }
            HStack(alignment: .bottom, spacing: Self.spacingMedium) {
                keyboardButton
                field
                sendButton
            }
            .frame(maxHeight: isExpanded ? .infinity : nil)
            if isFocused {
                keyRow
            }
        }
        .padding(.horizontal, Self.spacingMedium)
        .padding(.top, isFocused ? Self.spacingSmall : Self.spacingMedium)
        .padding(.bottom, Self.spacingMedium)
        .frame(maxHeight: isExpanded ? .infinity : nil, alignment: .top)
        .background(.bar, ignoresSafeAreaEdges: .bottom)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("compose.bar")
    }

    // MARK: - Subviews

    private var field: some View {
        ComposeTextView(
            text: $composeState.draft,
            isFocused: $isFocused,
            isComposing: $isComposing,
            composeState: composeState,
            maxLines: isExpanded ? nil : (isFocused ? Self.collapsedLines : 1),
            accessibilityLabel: placeholder,
            heightHold: heightHold,
            onSend: { send(pressingReturn: true) },
            onLeave: { switchToTerminalKeyboard() },
            onCanSmartPaste: {
                session.canHandleIOSClipboardPaste(allowImageWhenPlainTextPresent: false)
            },
            onSmartPaste: { insertAtCaret in
                session.tryHandleIOSClipboardPaste(allowImageWhenPlainTextPresent: false) { escapedPaths in
                    insertAtCaret(escapedPaths)
                }
            }
        )
        .frame(maxHeight: isExpanded ? .infinity : nil)
        .overlay(alignment: .topLeading) {
            if composeState.draft.isEmpty, !isComposing {
                Text(verbatim: placeholder)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, ComposeTextView.insets.left)
                    .padding(.vertical, ComposeTextView.insets.top)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .overlay {
            if !isFocused {
                collapsedDraft(composeState.draft)
            }
        }
        .background(Color(uiColor: .systemBackground), in: Self.fieldShape)
        .overlay {
            Self.fieldShape.strokeBorder(Color(uiColor: .separator), lineWidth: 1)
        }
    }

    /// Resting single-line draft preview overlaid on the text view (`allowsHitTesting(false)` so a
    /// tap lands straight on `ComposeUITextView`, triggering `heightHold.beganCompose` before growth).
    @ViewBuilder
    private func collapsedDraft(_ draft: String) -> some View {
        let shown = TerminalCompose.collapsed(draft)
        if !shown.first.isEmpty {
            HStack(spacing: Self.spacingSmall) {
                Text(verbatim: shown.first)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if shown.more > 0 {
                    Text(verbatim: "\(shown.more) more")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }
            }
            .padding(.horizontal, ComposeTextView.insets.left)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .systemBackground))
            .clipShape(Self.fieldShape)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private var placeholder: String {
        target.map { "To \($0)" } ?? "Type or dictate"
    }

    private var keyboardButton: some View {
        Button {
            switchToTerminalKeyboard()
        } label: {
            Image(systemName: "keyboard")
                .font(.body)
                .frame(width: Self.control, height: Self.control)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .accessibilityLabel(Text("Type in Terminal"))
        .accessibilityIdentifier("compose.keyboard")
    }

    /// Tap sends with Return; long press offers Send and Press Return or Insert Without Return.
    private var sendButton: some View {
        let canSend = composeState.canSend || isComposing
        return Menu {
            Button {
                send(pressingReturn: true)
            } label: {
                Label("Send and Press Return", systemImage: "return")
            }
            .accessibilityIdentifier("compose.send.return")

            Button {
                send(pressingReturn: false)
            } label: {
                Label("Insert Without Return", systemImage: "text.insert")
            }
            .accessibilityIdentifier("compose.send.insert")
        } label: {
            Image(systemName: "arrow.up")
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: Self.sendSide, height: Self.sendSide)
                .background(
                    Circle().fill(
                        canSend ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.secondary.opacity(0.4))
                    )
                )
                .frame(width: Self.control, height: Self.control)
                .contentShape(Rectangle())
        } primaryAction: {
            send(pressingReturn: true)
        }
        .disabled(!canSend)
        .accessibilityLabel(Text("Send"))
        .accessibilityIdentifier("compose.send")
    }

    /// Pulled up or tapped, expands the box to fill available space above the keyboard for long text.
    private var expander: some View {
        Button {
            isExpanded.toggle()
        } label: {
            Capsule()
                .fill(.secondary.opacity(0.5))
                .frame(width: 36, height: 5)
                .frame(maxWidth: .infinity, minHeight: 14)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            DragGesture(minimumDistance: 8).onEnded { drag in
                if drag.translation.height < -Self.pull { isExpanded = true }
                if drag.translation.height > Self.pull { isExpanded = false }
            }
        )
        .accessibilityLabel(Text(isExpanded ? "Collapse Input Box" : "Expand Input Box"))
        .accessibilityIdentifier("compose.expand")
    }

    private var keyRow: some View {
        HStack(spacing: Self.spacingSmall) {
            ForEach(TerminalComposeKey.allCases, id: \.self) { key in
                Button {
                    session.claimControl()
                    session.sendComposeKey(key)
                } label: {
                    ComposeKeyLabel(key: key)
                }
                .buttonStyle(ComposeKeyStyle())
                .accessibilityLabel(Text(ComposeKeyLabel.name(of: key)))
                .accessibilityIdentifier("compose.key.\(key.rawValue)")
            }
        }
    }

    // MARK: - Actions

    private func switchToTerminalKeyboard() {
        session.acknowledgeAgentIfNeeded()
        session.claimControl()
        _ = session.focusForTyping()
    }

    private func send(pressingReturn: Bool) {
        // Commit any open CJK/IME composition before reading and sending the draft.
        composeState.commitMarkedTextBeforeSend()
        isComposing = false
        session.claimControl()
        guard session.sendComposedDraft(pressingReturn: pressingReturn) else { return }
        composeState.clearTextViewImmediately()
        isExpanded = false
        // Dismiss software keyboard after send so the terminal gets its full screen back.
        // With a hardware keyboard attached, nothing is covering the terminal.
        if !hasHardwareKeyboard {
            isFocused = false
        }
    }

    private static let keyboardConnects = NotificationCenter.default.publisher(for: .GCKeyboardDidConnect)
    private static let keyboardDisconnects = NotificationCenter.default.publisher(for: .GCKeyboardDidDisconnect)
    private static let spacingSmall: CGFloat = 4
    private static let spacingMedium: CGFloat = 8
    static let collapsedLines = 6
    static let control: CGFloat = 44
    static let sendSide: CGFloat = 32
    static let fieldShape = RoundedRectangle(cornerRadius: ComposeTextView.cornerRadius, style: .continuous)
    static let pull: CGFloat = 24
}

// MARK: - Key Row Styling

private struct ComposeKeyLabel: View {
    let key: TerminalComposeKey

    var body: some View {
        Group {
            switch key {
            case .escape: Text(verbatim: "esc")
            case .backTab: Text(verbatim: "⇧⇥")
            case .interrupt: Text(verbatim: "⌃C")
            case .up: Image(systemName: "arrow.up")
            case .down: Image(systemName: "arrow.down")
            case .left: Image(systemName: "arrow.left")
            case .right: Image(systemName: "arrow.right")
            case .enter: Image(systemName: "return")
            }
        }
        .font(.callout)
        .lineLimit(1)
        .minimumScaleFactor(0.6)
    }

    static func name(of key: TerminalComposeKey) -> String {
        switch key {
        case .escape: return "Escape"
        case .backTab: return "Shift-Tab"
        case .interrupt: return "Control-C"
        case .up: return "Up Arrow"
        case .down: return "Down Arrow"
        case .left: return "Left Arrow"
        case .right: return "Right Arrow"
        case .enter: return "Return"
        }
    }
}

private struct ComposeKeyStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, minHeight: 36)
            .foregroundStyle(.primary)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.18 : 0.08))
            )
            .contentShape(Rectangle())
    }
}

// MARK: - UIKit Text View (ComposeTextView / ComposeUITextView)

/// UIKit `UITextView` wrapper matching legacy `TerminalComposeText.swift`:
/// - Smart quotes, smart dashes, autocorrection, spell checking, and autocapitalization disabled
///   so commands, paths, and identifiers are never mangled.
/// - Exact TextKit line-height measurement (`sizer`) so 1..6 whole lines fit without clipping.
/// - Tells `TerminalHeightHold` BEFORE becoming first responder so the terminal above never shrinks.
/// - `⌘↩` sends with Return; `⇧⌘E` switches focus directly to the terminal.
struct ComposeTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    @Binding var isComposing: Bool
    let composeState: TerminalComposeState
    let maxLines: Int?
    let accessibilityLabel: String
    let heightHold: TerminalHeightHold
    let onSend: () -> Void
    let onLeave: () -> Void
    let onCanSmartPaste: () -> Bool
    let onSmartPaste: (@escaping @MainActor (String) -> Void) -> Bool

    static let insets = UIEdgeInsets(top: 8, left: 14, bottom: 8, right: 14)
    static let cornerRadius: CGFloat = 19

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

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
        view.verticalScrollIndicatorInsets = UIEdgeInsets(
            top: Self.cornerRadius / 2,
            left: 0,
            bottom: Self.cornerRadius / 2,
            right: 2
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
        view.heightHold = heightHold
        composeState.onCommitMarkedText = { [weak view] in
            guard let view else { return nil }
            if view.markedTextRange != nil {
                view.unmarkText()
            }
            return view.text
        }
        composeState.onClearTextViewImmediately = { [weak view] in
            guard let view else { return }
            if view.markedTextRange != nil {
                view.unmarkText()
            }
            if view.text != "" {
                view.text = ""
                view.textDidChange()
            }
        }
        view.onSend = { context.coordinator.parent.onSend() }
        view.onLeave = { context.coordinator.parent.onLeave() }
        view.onCanSmartPaste = { context.coordinator.parent.onCanSmartPaste() }
        view.onSmartPaste = { [weak view] in
            context.coordinator.parent.onSmartPaste { insertedPaths in
                guard let view else {
                    let existing = context.coordinator.parent.text
                    context.coordinator.parent.text = ComposeUITextView.insertingPaths(
                        insertedPaths,
                        into: existing
                    )
                    return
                }
                view.insertPastedPaths(insertedPaths)
                context.coordinator.parent.text = view.text
            }
        }

        // Never clobber an open IME composition that only UIKit holds.
        if view.text != text, view.markedTextRange == nil {
            view.text = text
        }
        view.wantsFocus = isFocused
        if isFocused, !view.isFirstResponder {
            view.takeFocusSoon()
        } else if !isFocused, view.isFirstResponder {
            _ = view.resignFirstResponder()
        }
        if !isFocused, !view.isFirstResponder, view.contentOffset != .zero {
            view.setContentOffset(.zero, animated: false)
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: ComposeUITextView,
        context: Context
    ) -> CGSize? {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 280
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
            let composing = textView.markedTextRange != nil
            if parent.isComposing != composing {
                parent.isComposing = composing
            }
            (textView as? ComposeUITextView)?.textDidChange()
            guard !composing else { return }
            parent.text = textView.text
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !parent.isFocused {
                parent.isFocused = true
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            parent.text = textView.text
            if parent.isComposing {
                parent.isComposing = false
            }
            if parent.isFocused {
                parent.isFocused = false
            }
        }
    }
}

final class ComposeUITextView: UITextView {
    var onSend: () -> Void = {}
    var onLeave: () -> Void = {}
    var onCanSmartPaste: () -> Bool = { false }
    var onSmartPaste: () -> Bool = { false }
    var wantsFocus = false
    var heightHold: TerminalHeightHold?

    private var writer: AnyHashable { ObjectIdentifier(self) }
    private let sizer = UITextView()
    private var laidOutHeight: CGFloat = 0
    private var caretWanted = false

    func height(ofLines lines: Int, width: CGFloat) -> CGFloat {
        sizer.font = font
        sizer.textContainerInset = textContainerInset
        sizer.textContainer.lineFragmentPadding = textContainer.lineFragmentPadding
        sizer.text = String(repeating: "\n", count: max(lines, 1) - 1)
        return ceil(sizer.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
    }

    func textDidChange() {
        invalidateIntrinsicContentSize()
        caretWanted = true
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.height != laidOutHeight {
            laidOutHeight = bounds.height
            if isFirstResponder {
                caretWanted = true
            }
        }
        guard caretWanted else { return }
        caretWanted = false
        keepCaretInSight()
    }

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
        if window == nil {
            heightHold?.endedCompose(writer)
        }
        if wantsFocus {
            takeFocusSoon()
        }
    }

    /// Tell `heightHold` FIRST so the key row and multiline growth arriving with focus never
    /// shrink the terminal before its resting height is locked.
    override func becomeFirstResponder() -> Bool {
        heightHold?.beganCompose(writer)
        let became = super.becomeFirstResponder()
        if !became, !isFirstResponder {
            heightHold?.endedCompose(writer)
        }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            heightHold?.endedCompose(writer)
        }
        return resigned
    }

    override var keyCommands: [UIKeyCommand]? {
        let send = UIKeyCommand(
            title: "Send and Press Return",
            action: #selector(sendCommand),
            input: "\r",
            modifierFlags: .command
        )
        send.wantsPriorityOverSystemBehavior = true
        let leave = UIKeyCommand(
            title: "Type in Terminal",
            action: #selector(leaveCommand),
            input: "e",
            modifierFlags: [.command, .shift]
        )
        leave.wantsPriorityOverSystemBehavior = true
        return (super.keyCommands ?? []) + [send, leave]
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), onCanSmartPaste() {
            return true
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        // Commit any in-progress IME composition so pasted content never clobbers marked text.
        if markedTextRange != nil {
            unmarkText()
        }
        if onSmartPaste() {
            return
        }
        super.paste(sender)
    }

    /// Inserts space-separated remote paths at the current caret/selection with clean spacing.
    func insertPastedPaths(_ paths: String) {
        guard !paths.isEmpty else { return }
        if markedTextRange != nil {
            unmarkText()
        }
        let current = text ?? ""
        let nsCurrent = current as NSString
        let range = selectedRange
        let safeLoc = min(max(range.location, 0), nsCurrent.length)
        let safeLen = min(max(range.length, 0), nsCurrent.length - safeLoc)
        let safeRange = NSRange(location: safeLoc, length: safeLen)

        let prefixSpace: String
        if safeLoc > 0 {
            let prev = nsCurrent.substring(with: NSRange(location: safeLoc - 1, length: 1))
            prefixSpace = prev.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : " "
        } else {
            prefixSpace = ""
        }
        let suffixSpace: String
        let afterLoc = safeLoc + safeLen
        if afterLoc < nsCurrent.length {
            let next = nsCurrent.substring(with: NSRange(location: afterLoc, length: 1))
            suffixSpace = next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : " "
        } else {
            suffixSpace = ""
        }

        let insertion = prefixSpace + paths + suffixSpace
        let updated = nsCurrent.replacingCharacters(in: safeRange, with: insertion)
        text = updated
        let newCaret = safeLoc + (insertion as NSString).length
        selectedRange = NSRange(location: newCaret, length: 0)
        textDidChange()
    }

    static func insertingPaths(_ paths: String, into existing: String) -> String {
        guard !paths.isEmpty else { return existing }
        guard !existing.isEmpty else { return paths }
        let needsSpace = !existing.last!.isWhitespace
        return existing + (needsSpace ? " " : "") + paths
    }

    @objc private func sendCommand() {
        if markedTextRange != nil {
            unmarkText()
        }
        onSend()
    }
    @objc private func leaveCommand() { onLeave() }
}
#endif

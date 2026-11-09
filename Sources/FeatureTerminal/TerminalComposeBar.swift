#if canImport(UIKit)
import DesignSystem
import GameController
import SwiftUI
import UIKit

/// The input box under a pane's terminal on iOS: write or dictate there with the system's own editing, then send it to the pane
/// with Return after it, or without. The box's ⌨ gives the keyboard to the terminal itself, for keys and shortcuts, and a tap on
/// the terminal brings none; the box then stands aside, unless a hardware keyboard means there is no software keyboard to make
/// room for. While
/// the box has the keyboard, a row of keys under it goes straight to the terminal, for answering a menu or interrupting.
/// See "The input box" in docs/ARCHITECTURE.md.
public struct TerminalComposeBar: View {
    private let hub: TerminalHub
    private let context: TerminalPaneContext
    /// The pane's name, where the box sits under a tab of several panes and could be sending to any of them.
    private let target: String?
    @State private var isFocused = false
    @State private var isExpanded = false
    /// An input method's composition is open: the draft does not have it yet, and the placeholder must not show over it.
    @State private var isComposing = false
    /// With a hardware keyboard there is no software keyboard to make room for. Followed by the notifications, not by
    /// `GCKeyboard.coalesced`, which can still name a keyboard that is going.
    @State private var hasHardwareKeyboard = HardwareKeyboard.isAttached

    public init(hub: TerminalHub, context: TerminalPaneContext, target: String? = nil) {
        self.hub = hub
        self.context = context
        self.target = target
    }

    public var body: some View {
        let session = hub.session(for: context.key)
        // A stack that is there even when the bar is not, so that a request from the surface is still heard.
        VStack(spacing: 0) {
            if isFocused || !standsAside(session) {
                bar(session)
            }
        }
        .onChange(of: session.composeRequests) { isFocused = true }
        .onReceive(Self.keyboardConnects) { _ in hasHardwareKeyboard = !HardwareKeyboard.isHiddenForTesting }
        .onReceive(Self.keyboardDisconnects) { _ in hasHardwareKeyboard = false }
        .layoutPriority(isExpanded ? 1 : 0)
        // Another pane is another box, with its own draft.
        .id(context.key)
    }

    /// The terminal has the keyboard, and a software keyboard is up for it: the box would only take room from the terminal.
    private func standsAside(_ session: TerminalPaneSession) -> Bool {
        session.surfaceHasKeyboard && !hasHardwareKeyboard
    }

    private func bar(_ session: TerminalPaneSession) -> some View {
        @Bindable var session = session
        return VStack(spacing: Spacing.medium) {
            if isFocused { expander }
            HStack(alignment: .bottom, spacing: Spacing.medium) {
                keyboardButton(session)
                field(text: $session.draft)
                sendButton(session)
            }
            .frame(maxHeight: isExpanded ? .infinity : nil)
            if isFocused { keyRow(session) }
        }
        .padding(.horizontal, Spacing.medium)
        .padding(.top, isFocused ? Spacing.small : Spacing.medium)
        .padding(.bottom, Spacing.medium)
        .frame(maxHeight: isExpanded ? .infinity : nil, alignment: .top)
        .background(.bar, ignoresSafeAreaEdges: .bottom)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("compose.bar")
    }

    // MARK: Parts

    private func field(text: Binding<String>) -> some View {
        ComposeTextView(
            text: text, isFocused: $isFocused, isComposing: $isComposing,
            maxLines: isExpanded ? nil : Self.collapsedLines,
            accessibilityLabel: placeholder,
            onSend: { send(pressingReturn: true) },
            onLeave: { _ = hub.session(for: context.key).focusForTyping() }
        )
        .frame(maxHeight: isExpanded ? .infinity : nil)
        .overlay(alignment: .topLeading) {
            if text.wrappedValue.isEmpty, !isComposing {
                Text(verbatim: placeholder)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, ComposeTextView.insets.left)
                    .padding(.vertical, ComposeTextView.insets.top)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .background(Color(uiColor: .systemBackground), in: Self.fieldShape)
        .overlay { Self.fieldShape.strokeBorder(Color(uiColor: .separator), lineWidth: 1) }
    }

    private var placeholder: String {
        target.map { L10n.text("compose.placeholder.to \($0)") } ?? L10n.text("compose.placeholder")
    }

    private func keyboardButton(_ session: TerminalPaneSession) -> some View {
        Button {
            session.focusForTyping()
        } label: {
            Image(systemName: "keyboard")
                .font(.body)
                .frame(width: Self.control, height: Self.control)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .accessibilityLabel(Text(verbatim: L10n.text("compose.switchToTerminal")))
        .accessibilityIdentifier("compose.keyboard")
    }

    /// Send, which presses Return after the text. Held, it offers the text alone.
    private func sendButton(_ session: TerminalPaneSession) -> some View {
        let canSend = session.draftCanBeSent
        return Menu {
            Button {
                send(pressingReturn: true)
            } label: {
                Label { Text(verbatim: L10n.text("compose.sendAndReturn")) } icon: { Image(systemName: "return") }
            }
            .accessibilityIdentifier("compose.send.return")
            Button {
                send(pressingReturn: false)
            } label: {
                Label { Text(verbatim: L10n.text("compose.insert")) } icon: { Image(systemName: "text.insert") }
            }
            .accessibilityIdentifier("compose.send.insert")
        } label: {
            Image(systemName: "arrow.up")
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: Self.sendSide, height: Self.sendSide)
                .background(Circle().fill(canSend ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.secondary.opacity(0.4))))
                .frame(width: Self.control, height: Self.control)
                .contentShape(Rectangle())
        } primaryAction: {
            send(pressingReturn: true)
        }
        .disabled(!canSend)
        .accessibilityLabel(Text(verbatim: L10n.text("compose.send")))
        .accessibilityIdentifier("compose.send")
    }

    /// Pulled up, the box takes the room above it for a long text; pulled down, it is a few lines again. A tap does either.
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
        .simultaneousGesture(DragGesture(minimumDistance: 8).onEnded { drag in
            if drag.translation.height < -Self.pull { isExpanded = true }
            if drag.translation.height > Self.pull { isExpanded = false }
        })
        .accessibilityLabel(Text(verbatim: isExpanded ? L10n.text("compose.collapse") : L10n.text("compose.expand")))
        .accessibilityIdentifier("compose.expand")
    }

    private func keyRow(_ session: TerminalPaneSession) -> some View {
        HStack(spacing: Spacing.small) {
            ForEach(TerminalComposeKey.allCases, id: \.self) { key in
                Button {
                    session.send(key)
                } label: {
                    ComposeKeyLabel(key: key)
                }
                .buttonStyle(ComposeKeyStyle())
                .accessibilityLabel(Text(verbatim: ComposeKeyLabel.name(of: key)))
                .accessibilityIdentifier("compose.key.\(key.rawValue)")
            }
        }
    }

    private func send(pressingReturn: Bool) {
        guard hub.session(for: context.key).sendDraft(pressingReturn: pressingReturn) else { return }
        isExpanded = false
        // On a phone the keyboard goes, so that the terminal has its room back to show what the text started. With a hardware
        // keyboard nothing is in the way, and the next message is likelier than a look.
        if !hasHardwareKeyboard { isFocused = false }
    }

    private static let keyboardConnects = NotificationCenter.default.publisher(for: .GCKeyboardDidConnect)
    private static let keyboardDisconnects = NotificationCenter.default.publisher(for: .GCKeyboardDidDisconnect)
    static let collapsedLines = 6
    static let control: CGFloat = 44
    static let sendSide: CGFloat = 32
    static let fieldShape = RoundedRectangle(cornerRadius: 19, style: .continuous)
    static let pull: CGFloat = 24
}

/// A key of the row, as its own bar draws it: a word where the key has one, a symbol for the arrows and Return.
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
        case .escape: L10n.text("compose.key.escape")
        case .backTab: L10n.text("compose.key.backTab")
        case .interrupt: L10n.text("compose.key.interrupt")
        case .up: L10n.text("compose.key.up")
        case .down: L10n.text("compose.key.down")
        case .left: L10n.text("compose.key.left")
        case .right: L10n.text("compose.key.right")
        case .enter: L10n.text("compose.key.enter")
        }
    }
}

private struct ComposeKeyStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, minHeight: 36)
            .foregroundStyle(.primary)
            .background(
                RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.18 : 0.08))
            )
            .contentShape(Rectangle())
    }
}

// MARK: The text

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

    func takeFocusSoon() {
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.wantsFocus, !self.isFirstResponder, self.window != nil else { return }
            _ = self.becomeFirstResponder()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if wantsFocus { takeFocusSoon() }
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

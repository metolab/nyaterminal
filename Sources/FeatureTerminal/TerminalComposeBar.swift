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
        // Left, the box is one line again, pulled up or not: see `field`.
        .onChange(of: isFocused) { _, focused in if !focused { isExpanded = false } }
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
            maxLines: isExpanded ? nil : isFocused ? Self.collapsedLines : 1,
            accessibilityLabel: placeholder, heightHold: hub.heightHold,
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
        .overlay { if !isFocused { collapsedDraft(text.wrappedValue) } }
        .background(Color(uiColor: .systemBackground), in: Self.fieldShape)
        .overlay { Self.fieldShape.strokeBorder(Color(uiColor: .separator), lineWidth: 1) }
    }

    /// A draft while the box is not being written in: one line, its first, and how many more. The box keeps one height at rest,
    /// so a draft left in it never resizes the terminal (the owner's request, 2026-11-10). Only a picture over the text view: a tap
    /// goes through to it, so that it takes the keys itself and the terminal is held before the box grows.
    @ViewBuilder private func collapsedDraft(_ draft: String) -> some View {
        let shown = TerminalCompose.collapsed(draft)
        let more = String(shown.more)
        if !shown.first.isEmpty {
            HStack(spacing: Spacing.small) {
                Text(verbatim: shown.first)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if shown.more > 0 {
                    Text(verbatim: L10n.text("compose.collapsed.more \(more)"))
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
    static let fieldShape = RoundedRectangle(cornerRadius: ComposeTextView.cornerRadius, style: .continuous)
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
#endif

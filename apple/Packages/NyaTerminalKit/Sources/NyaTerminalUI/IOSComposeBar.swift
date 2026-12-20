#if os(iOS)
import SwiftUI
import UIKit

/// Commercial-grade iOS bottom compose bar for drafting, editing, or dictating commands before
/// sending to the terminal, with quick toggles for direct Ghostty typing, special keys, and
/// collapsible full-screen mode.
public struct IOSComposeBar: View {
    @State private var draft: String = ""
    @FocusState private var isFieldFocused: Bool

    let onSend: (String, Bool) -> Void
    let onDirectKeyboard: () -> Void
    let onUserInteraction: (() -> Void)?
    let onHideBar: (() -> Void)?

    public init(
        onSend: @escaping (String, Bool) -> Void,
        onDirectKeyboard: @escaping () -> Void,
        onUserInteraction: (() -> Void)? = nil,
        onHideBar: (() -> Void)? = nil
    ) {
        self.onSend = onSend
        self.onDirectKeyboard = onDirectKeyboard
        self.onUserInteraction = onUserInteraction
        self.onHideBar = onHideBar
    }

    private var hasDraft: Bool {
        !draft.isEmpty
    }

    public var body: some View {
        VStack(spacing: 0) {
            Divider()

            HStack(alignment: .bottom, spacing: 8) {
                Button {
                    isFieldFocused = false
                    haptic(.light)
                    onUserInteraction?()
                    onDirectKeyboard()
                } label: {
                    Image(systemName: "keyboard")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 36)
                        .background(Color(.secondarySystemFill), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Direct Terminal Keyboard")

                TextField("Command or dictate…", text: $draft, axis: .vertical)
                    .focused($isFieldFocused)
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(1...5)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.send)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .fill(Color(.secondarySystemFill))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(
                                isFieldFocused ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08),
                                lineWidth: 0.75
                            )
                    )
                    .onSubmit {
                        send(withReturn: true)
                    }
                    .onChange(of: isFieldFocused) { _, focused in
                        if focused {
                            onUserInteraction?()
                        }
                    }

                Menu {
                    Button {
                        send(withReturn: true)
                    } label: {
                        Label(hasDraft ? "Send with Return" : "Send Return", systemImage: "return")
                    }
                    if hasDraft {
                        Button {
                            send(withReturn: false)
                        } label: {
                            Label("Send without Return", systemImage: "arrow.right")
                        }
                    }
                    Divider()
                    Button {
                        haptic(.medium)
                        onSend("\u{0003}", false)
                    } label: {
                        Label("Ctrl+C (Interrupt)", systemImage: "stop.circle")
                    }
                    Button {
                        haptic(.light)
                        onSend("\u{001B}", false)
                    } label: {
                        Label("Escape", systemImage: "escape")
                    }
                    Button {
                        haptic(.light)
                        onSend("\t", false)
                    } label: {
                        Label("Tab", systemImage: "arrow.right.to.line")
                    }
                    Button {
                        haptic(.light)
                        onSend("\u{0004}", false)
                    } label: {
                        Label("Ctrl+D (EOF)", systemImage: "eject")
                    }
                    if let paste = UIPasteboard.general.string, !paste.isEmpty {
                        Divider()
                        Button {
                            draft += paste
                        } label: {
                            Label("Paste into Draft", systemImage: "doc.on.clipboard")
                        }
                    }
                    if let onHideBar {
                        Divider()
                        Button {
                            isFieldFocused = false
                            onHideBar()
                        } label: {
                            Label("Hide Compose Bar", systemImage: "chevron.down")
                        }
                    }
                } label: {
                    Image(systemName: hasDraft ? "arrow.up.circle.fill" : "return")
                        .font(hasDraft ? .system(size: 32) : .system(size: 16, weight: .semibold))
                        .foregroundStyle(hasDraft ? Color.accentColor : Color.secondary)
                        .frame(width: 36, height: 36)
                        .background(
                            hasDraft ? Color.clear : Color(.secondarySystemFill),
                            in: Circle()
                        )
                } primaryAction: {
                    send(withReturn: true)
                }
                .accessibilityLabel(hasDraft ? "Send Command" : "Send Return")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .background(.bar)
    }

    private func send(withReturn: Bool) {
        haptic(.light)
        let text = draft
        draft = ""
        onSend(text, withReturn)
    }

    private func haptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
}
#endif

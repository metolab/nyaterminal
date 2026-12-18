#if os(iOS)
import SwiftUI

/// iOS bottom compose bar for drafting/dictating commands cleanly before sending to the terminal,
/// plus quick toggle for direct hardware/software typing into Ghostty.
public struct IOSComposeBar: View {
    @State private var draft: String = ""
    let onSend: (String, Bool) -> Void
    let onDirectKeyboard: () -> Void

    public init(
        onSend: @escaping (String, Bool) -> Void,
        onDirectKeyboard: @escaping () -> Void
    ) {
        self.onSend = onSend
        self.onDirectKeyboard = onDirectKeyboard
    }

    public var body: some View {
        HStack(spacing: 8) {
            Button(action: onDirectKeyboard) {
                Image(systemName: "keyboard")
                    .font(.body)
            }
            .buttonStyle(.bordered)

            TextField("Type or dictate command…", text: $draft, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit {
                    send(withReturn: true)
                }

            Menu {
                Button("Send with Return") { send(withReturn: true) }
                Button("Send without Return") { send(withReturn: false) }
                Divider()
                Button("Send Ctrl+C") { onSend("\u{0003}", false) }
                Button("Send Escape") { onSend("\u{001B}", false) }
            } label: {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.title2)
            } primaryAction: {
                send(withReturn: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func send(withReturn: Bool) {
        let text = draft
        draft = ""
        onSend(text, withReturn)
    }
}
#endif

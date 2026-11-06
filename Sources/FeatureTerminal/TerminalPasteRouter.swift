import DesignSystem
import Foundation
import HostLink
import SwiftUI
import TerminalBackend
import Transfers

/// A paste of several lines, waiting for a person.
public struct PendingPaste: Hashable, Sendable, Identifiable {
    public let id = UUID()
    public let text: String
    public let lineCount: Int

    init(text: String) {
        self.text = TerminalPaste.sanitized(text)
        lineCount = TerminalPasteRules.lineCount(text)
    }
}

/// Files or an image on their way to a machine.
public enum PasteAttachmentActivity: Hashable, Sendable {
    case uploading(fraction: Double)
    case failed(String)
}

/// What a paste holds decides where it goes: text straight to the pane, files and images to the machine first.
enum TerminalPasteRouter {
    /// The one place the system's paste arrives, from both platforms' views.
    @MainActor
    static func pasteFromSystem(to events: TerminalRendererEvents) {
        route(Clipboard.content(), to: events)
    }

    /// Without touching the system's pasteboard, for tests.
    @MainActor
    static func route(_ content: ClipboardContent, to events: TerminalRendererEvents) {
        switch content {
        case .empty: break
        case .text(let text): events.onPaste(text)
        case .files(let urls): events.onPasteAttachments(urls.map(PasteAttachment.file))
        case .image(let data, let name): events.onPasteAttachments([.data(data, suggestedName: name)])
        }
    }
}

/// Why a paste was not sent.
public enum PasteRefusal: Error, Hashable, Sendable {
    /// The pane has no live stream. A paste would go nowhere, and is not kept for later, when it might mean something else.
    case notLive
}

public enum TerminalPasteRules {
    /// Whether any of it could run as a command the moment it lands: a line end anywhere, the last one included, as a program
    /// without bracketed paste takes it for Return, and this client cannot see which programs have it. Judged on what is sent,
    /// so after `TerminalPaste.sanitized`, which leaves line feed and carriage return as the only controls that can run a line.
    static func needsConfirmation(_ text: String) -> Bool {
        TerminalPaste.sanitized(text).unicodeScalars.contains { $0 == "\n" || $0 == "\r" }
    }

    /// Lines of what is sent. A line end at the very end does not start another.
    static func lineCount(_ text: String) -> Int {
        let lines = TerminalPaste.sanitized(text).replacingOccurrences(of: "\r\n", with: "\n")
            .split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r" }
        return lines.last?.isEmpty == true ? lines.count - 1 : lines.count
    }

    static func describe(_ error: any Error) -> String {
        if let failure = error as? PasteFailure { return describe(failure) }
        switch error {
        case PasteRefusal.notLive:
            return L10n.text("paste.failed.notLive")
        case TerminalPaste.Failure.tooLarge(let limit):
            return describe(PasteFailure.tooLarge(limit: UInt64(limit)))
        case HostLinkError.fileSystem(.permissionDenied, _):
            return L10n.text("paste.failed.permission")
        case HostLinkError.fileSystem(.noSpace, _):
            return L10n.text("paste.failed.space")
        case HostLinkError.disconnected, HostLinkError.networkUnreachable, HostLinkError.closed, HostLinkError.timedOut:
            return L10n.text("paste.failed.disconnected")
        default:
            return String(describing: error)
        }
    }

    private static func describe(_ failure: PasteFailure) -> String {
        switch failure {
        case .tooMany(let limit):
            let text = String(limit)
            return L10n.text("paste.failed.tooMany \(text)")
        case .tooLarge(let limit):
            let text = ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)
            return L10n.text("paste.failed.tooLarge \(text)")
        case .isDirectory(let name):
            return L10n.text("paste.failed.directory \(name)")
        case .unreadable(let name):
            return L10n.text("paste.failed.unreadable \(name)")
        case .unsafePath:
            return L10n.text("paste.failed.unsafePath")
        }
    }
}

/// Says that a paste is on its way, and how it went if it did not.
struct TerminalAttachmentOverlay: View {
    let session: TerminalPaneSession

    var body: some View {
        if let activity = session.attachmentActivity {
            HStack(spacing: Spacing.small) {
                content(activity)
                Button {
                    session.cancelAttachments()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text(verbatim: L10n.text("paste.dismiss")))
                .accessibilityIdentifier("terminal.paste.dismiss")
            }
            .padding(.horizontal, Spacing.medium)
            .padding(.vertical, Spacing.small)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Radius.small))
            .padding(Spacing.small)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
    }

    @ViewBuilder private func content(_ activity: PasteAttachmentActivity) -> some View {
        switch activity {
        case .uploading(let fraction):
            ProgressView(value: fraction).frame(width: 80)
            Text(verbatim: L10n.text("paste.uploading"))
                .font(Typeface.caption)
                .accessibilityIdentifier("terminal.paste.uploading")
        case .failed(let why):
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Palette.warning)
                .accessibilityHidden(true)
            Text(verbatim: why)
                .font(Typeface.caption)
                .lineLimit(2)
                .accessibilityIdentifier("terminal.paste.failed")
        }
    }
}

/// The question before a paste of several lines.
struct TerminalPasteConfirmation: ViewModifier {
    let session: TerminalPaneSession

    private var isAsking: Binding<Bool> {
        Binding(get: { session.pendingPaste != nil }, set: { if !$0 { session.cancelPendingPaste() } })
    }

    /// One line asks too, if it ends with a line end: that is Return to a program without bracketed paste.
    private var title: String {
        let count = session.pendingPaste?.lineCount ?? 0
        guard count > 1 else { return L10n.text("paste.confirm.runs") }
        let lines = String(count)
        return L10n.text("paste.confirm.title \(lines)")
    }

    func body(content: Content) -> some View {
        content.confirmationDialog(title, isPresented: isAsking, titleVisibility: .visible,
            presenting: session.pendingPaste) { pending in
            Button(L10n.text("paste.confirm.paste")) { session.confirmPendingPaste(pending) }
                .accessibilityIdentifier("terminal.paste.confirm")
            Button(L10n.text("paste.confirm.cancel"), role: .cancel) {}
        } message: { pending in
            Text(verbatim: String(pending.text.prefix(240)))
        }
    }
}

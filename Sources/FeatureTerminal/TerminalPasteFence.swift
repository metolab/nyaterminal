import Foundation
import os
import TerminalBackend

/// **The chokepoint for libghostty's paste.** Every byte a surface sends leaves through its session's one write callback, and this
/// stands there. The surface is told that bracketed paste is on (`modeOn`, fed with every chunk of output, as the server never
/// passes `?2004` through), so whatever path inside libghostty pastes, today's (a drop, the text system's `insertText` outside a
/// key press, dictation, a third-party keyboard's text with line ends) or a future one, its text arrives framed as
/// `ESC[200~ ... ESC[201~`. That frame is taken out here and the text handed to the app's own paste, which asks first and sends
/// one sanitized bracketed paste. A key press never encodes as `ESC[200~`, so keys pass untouched.
///
/// libghostty writes a paste as three writes, opening, text, closing, with escapes in the text already made spaces. One write
/// holding all three is handled too. Nothing of a paste ever goes out as keys: what is between the opening and a write that ends
/// with the closing is the paste, and a paste that never closes is dropped at `limit`.
struct TerminalPasteFence {
    enum Output: Hashable {
        case keys(Data)
        case paste(String)
    }

    /// What tells the surface that bracketed paste is on.
    static let modeOn = Data("\u{1b}[?2004h".utf8)
    private static let opening = Data("\u{1b}[200~".utf8)
    private static let closing = Data("\u{1b}[201~".utf8)

    private var collecting: Data?
    private let limit: Int

    init(limit: Int = TerminalCommand.maxInputBytes * 4) {
        self.limit = limit
    }

    mutating func take(_ data: Data) -> Output? {
        if var text = collecting {
            text.append(data)
            return finish(text)
        }
        guard data.starts(with: Self.opening) else { return .keys(data) }
        return finish(Data(data.dropFirst(Self.opening.count)))
    }

    private mutating func finish(_ text: Data) -> Output? {
        guard text.count <= limit + Self.closing.count else {
            collecting = nil
            return nil
        }
        guard text.count >= Self.closing.count, text.suffix(Self.closing.count).elementsEqual(Self.closing) else {
            collecting = text
            return nil
        }
        collecting = nil
        // libghostty encodes text as UTF-8. Bytes that are not are no paste at all, and certainly not keys.
        return .paste(String(bytes: text.dropLast(Self.closing.count), encoding: .utf8) ?? "")
    }

    /// A surface's write callback: keys to `onInput`, a paste to the app's paste, as the system's paste goes.
    static func writer(for events: TerminalRendererEvents) -> @Sendable (Data) -> Void {
        let fence = OSAllocatedUnfairLock(initialState: TerminalPasteFence())
        return { data in
            switch fence.withLock({ $0.take(data) }) {
            case .keys(let keys): events.onInput(keys)
            case .paste(let text) where !text.isEmpty:
                Task { @MainActor in TerminalPasteRouter.route(.text(text), to: events) }
            case .paste: break
            case nil: break
            }
        }
    }
}

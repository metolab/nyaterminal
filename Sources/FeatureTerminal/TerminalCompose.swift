import Foundation
import TerminalBackend

/// How the input box's text becomes what a pane is sent. Pure, for the tests. See "The input box" in docs/ARCHITECTURE.md.
///
/// A short line goes as if typed, so that a program reads it as keys: Claude Code takes a leading `/`, `!` or `@` for a command
/// only when typed, and a long typed burst for a paste. Anything with a line end or a tab, or longer, is one bracketed paste
/// through the same seam as every paste, where a line end is a line in the program's input and not Return. Return, when it is
/// wanted, is its own message after `TerminalLimits.composeReturnDelay`.
enum TerminalCompose {
    /// Longest text sent as keys. Collie, which drives agents in herdr panes from a phone, found 800 characters the point past
    /// which a bare send to Claude Code is better as a paste.
    static let typedLimit = 800

    /// Return, as the key sends it.
    static let returnKey = Data([0x0D])

    /// What the box holds, without the blank lines and spaces at either end that dictation and editing leave.
    static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether there is anything to send.
    static func hasText(_ text: String) -> Bool {
        !TerminalPaste.sanitized(trimmed(text)).isEmpty
    }

    /// What goes out for the text, before any Return. Nothing for text that is empty once trimmed and sanitized.
    static func commands(for text: String) throws -> [TerminalCommand] {
        let clean = TerminalPaste.sanitized(trimmed(text))
        guard !clean.isEmpty else { return [] }
        if isTypedAsKeys(clean) { return [.input(Data(clean.utf8))] }
        return [try TerminalPaste.command(for: clean)]
    }

    /// What the box shows of a draft while it is not being written in: its first line with anything on it, and how many more
    /// there are. The box is one line then, whatever the draft, so that the terminal above it keeps its size.
    static func collapsed(_ draft: String) -> (first: String, more: Int) {
        let lines = draft.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return (lines.first ?? "", max(0, lines.count - 1))
    }

    /// One line, no tab (Tab would complete in a shell), and short. Takes sanitized text.
    static func isTypedAsKeys(_ clean: String) -> Bool {
        clean.count <= typedLimit && !clean.unicodeScalars.contains { $0 == "\n" || $0 == "\r" || $0 == "\t" }
    }
}

/// Keys the input box's row sends to the terminal as they are, while the box keeps the keyboard. Normal-mode cursor keys, as
/// libghostty's own bar sends them: the server does not pass the application cursor mode through to this client.
public enum TerminalComposeKey: String, CaseIterable, Sendable {
    case escape, backTab, interrupt, up, down, left, right, enter

    public var bytes: Data {
        switch self {
        case .escape: Data([0x1B])
        case .backTab: Data("\u{1b}[Z".utf8)
        case .interrupt: Data([0x03])
        case .up: Data("\u{1b}[A".utf8)
        case .down: Data("\u{1b}[B".utf8)
        case .right: Data("\u{1b}[C".utf8)
        case .left: Data("\u{1b}[D".utf8)
        case .enter: TerminalCompose.returnKey
        }
    }
}

// MARK: The session's side

extension TerminalPaneSession {
    /// Whether the draft has anything to send.
    public var draftCanBeSent: Bool { TerminalCompose.hasText(draft) }

    /// Sends the draft, with Return after it or not, and empties the box once it went. No question first, as for a paste. A pane
    /// that is not live, or text too long for one message, keeps the draft and says why where a paste would.
    /// - Returns: whether it went.
    @discardableResult
    public func sendDraft(pressingReturn: Bool) -> Bool {
        guard sendComposed(draft, pressingReturn: pressingReturn) else { return false }
        draft = ""
        return true
    }

    /// The input box's text to the pane, see `TerminalCompose`.
    @discardableResult
    func sendComposed(_ text: String, pressingReturn: Bool) -> Bool {
        guard acceptsPaste else {
            refused(PasteRefusal.notLive)
            return false
        }
        let commands: [TerminalCommand]
        do {
            commands = try TerminalCompose.commands(for: text)
        } catch {
            refused(error)
            return false
        }
        guard !commands.isEmpty else { return false }
        for command in commands {
            guard router.sendInput(command) else {
                refused(PasteRefusal.notLive)
                return false
            }
        }
        if pressingReturn { pressReturnSoon() }
        return true
    }

    /// Return as its own message, a moment after the text, so that the program does not read the two as one burst. Goes nowhere
    /// if the pane stopped being live meanwhile.
    private func pressReturnSoon() {
        let delay = returnDelay
        let router = router
        Task {
            try? await Task.sleep(for: delay)
            router.sendInput(.input(TerminalCompose.returnKey))
        }
    }

    /// A key from the box's row, straight to the terminal.
    public func send(_ key: TerminalComposeKey) {
        sendInput(key.bytes)
    }
}

import Domain
import Foundation
import HostLink
import TerminalBackend

/// One pane's terminal on a tab's viewer: frames pulled from the viewer, and commands said as herdr's semantic input. Keys and
/// text go straight to the connection; what changes the viewer's mind (size, presence) goes through the viewer.
struct EndpointPaneTerminal: PaneTerminalStream {
    let viewer: EndpointTabViewer
    let session: EndpointSession
    let id: UUID
    let pane: PaneID

    func next() async throws -> TerminalRecord? {
        try await viewer.next(id)
    }

    func send(_ command: TerminalCommand) async throws {
        switch command {
        case .resize(let cols, let rows):
            await viewer.setGrid(id, EndpointGrid(cols: cols, rows: rows))
        case .presence(let presence):
            await viewer.setPresence(id, presence)
        case .release:
            await viewer.release(id)
        default:
            do {
                for event in Self.inputEvents(for: command) {
                    try await session.send(.paneInput(paneID: pane.rawValue, events: [event]))
                }
            } catch {
                throw EndpointTabViewer.streamFailure(error)
            }
        }
    }

    /// herdr's `MAX_INPUT_EVENT_BATCH`: one `pane_input` may come to no more events than this, and a scroll is one event per
    /// line. herdr closes the connection over a message past it (`pane_input_event_limit` in `src/server/client_transport.rs`),
    /// which is what the way back from thousands of lines up did before it went in parts.
    static let maxEventsPerMessage: UInt16 = 4096

    /// What herdr is told for a command, one message each. A scroll longer than one message may say goes as several that add up
    /// to it: herdr moves its history by each in one step, so the parts land where the whole would have.
    static func inputEvents(for command: TerminalCommand) -> [EndpointInputEvent] {
        guard let event = inputEvent(for: command) else { return [] }
        guard case .mouse(var mouse) = event, mouse.kind == .scrollUp || mouse.kind == .scrollDown,
            mouse.lines > maxEventsPerMessage
        else { return [event] }
        var parts: [EndpointInputEvent] = []
        var remaining = mouse.lines
        while remaining > 0 {
            mouse.lines = min(remaining, maxEventsPerMessage)
            parts.append(.mouse(mouse))
            remaining -= mouse.lines
        }
        return parts
    }

    func failureDetail() async -> String { "" }

    func close() async {
        await viewer.unsubscribe(id)
    }

    /// What herdr is told for a command. Keys arrive as the bytes libghostty encoded and go as text, which herdr writes as it is;
    /// a paste goes without its brackets, since herdr brackets it for a program that asked; the wheel and the mouse go in the
    /// pane's cells, and herdr decides whether they scroll its history or reach the program.
    static func inputEvent(for command: TerminalCommand) -> EndpointInputEvent? {
        switch command {
        case .input(let data):
            // Text, as herdr's input is: libghostty's keys are UTF-8, with Alt as an escape before the key. A byte that is not
            // UTF-8 cannot be said in it, and goes as U+FFFD rather than taking the rest of the input with it.
            guard !data.isEmpty, data.count <= TerminalCommand.maxInputBytes else { return nil }
            return .text(lossyText(data))
        case .paste(let data):
            guard data.count <= TerminalCommand.maxInputBytes, let text = String(bytes: data, encoding: .utf8) else {
                return nil
            }
            return .paste(unbracketed(text))
        case .scroll(let direction, _, .pageKey, _):
            // The key itself: herdr scrolls its history with it, or gives it to a program that owns page keys.
            return .key(EndpointKey(code: direction == .older ? .pageUp : .pageDown, modifiers: 0))
        case .scroll(let direction, let lines, _, let cell):
            return .mouse(EndpointMouse(
                kind: direction == .older ? .scrollUp : .scrollDown, column: cell?.column ?? 0, row: cell?.row ?? 0,
                lines: max(lines, 1)
            ))
        case .mouse(let action, let button, let cell, let modifiers):
            return .mouse(EndpointMouse(
                kind: mouseKind(action, button), column: cell.column, row: cell.row, modifiers: modifiers.rawValue
            ))
        case .resize, .presence, .release:
            return nil
        }
    }

    private static func mouseKind(_ action: TerminalMouseAction, _ button: TerminalMouseButton) -> EndpointMouse.Kind {
        let which: EndpointMouse.Button = switch button {
        case .left: .left
        case .right: .right
        case .middle: .middle
        }
        return switch action {
        case .press: .down(which)
        case .release: .up(which)
        case .drag: .drag(which)
        case .move: .moved
        }
    }

    /// UTF-8, with U+FFFD for each byte that is not.
    static func lossyText(_ data: Data) -> String {
        var scalars = String.UnicodeScalarView()
        var bytes = data.makeIterator()
        var decoder = UTF8()
        while true {
            switch decoder.decode(&bytes) {
            case .scalarValue(let scalar): scalars.append(scalar)
            case .error: scalars.append("\u{FFFD}")
            case .emptyInput: return String(scalars)
            }
        }
    }

    private static let opening = "\u{1b}[200~"
    private static let closing = "\u{1b}[201~"

    static func unbracketed(_ text: String) -> String {
        var text = Substring(text)
        if text.hasPrefix(opening) { text = text.dropFirst(opening.count) }
        if text.hasSuffix(closing) { text = text.dropLast(closing.count) }
        return String(text)
    }
}

/// A pane the session does not know: ends at once, as a control stream for a bad target does.
struct EndpointMissingPane: PaneTerminalStream {
    private let said = EndpointOnce()

    func next() async throws -> TerminalRecord? {
        await said.first() ? .closed(.targetNotFound) : nil
    }

    func send(_ command: TerminalCommand) async throws {}
    func failureDetail() async -> String { "" }
    func close() async {}
}

actor EndpointOnce {
    private var done = false

    func first() -> Bool {
        defer { done = true }
        return !done
    }
}

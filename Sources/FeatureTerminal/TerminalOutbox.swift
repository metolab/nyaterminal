import Foundation
import os
import TerminalBackend

/// What waits to be written: ordered, coalesced where order allows, and bounded. A plain value for the tests.
struct OutboxQueue {
    /// Merged keystrokes stay well under the server's limit for one message.
    private static let maxMergedInput = 64 * 1024

    let byteLimit: Int
    private(set) var commands: [TerminalCommand] = []
    private(set) var pendingBytes = 0
    /// Keystrokes that did not fit.
    private(set) var droppedInputBytes = 0

    init(byteLimit: Int) {
        self.byteLimit = byteLimit
    }

    mutating func add(_ command: TerminalCommand) {
        switch command {
        case .input(let data):
            addInput(data)
        case .paste(let data):
            guard pendingBytes + data.count <= byteLimit else {
                droppedInputBytes += data.count
                return
            }
            pendingBytes += data.count
            commands.append(command)
        case .resize, .presence:
            // Only the latest size, or the latest word on where the pane is, means anything.
            commands.removeAll { Self.isSameKind($0, as: command) }
            commands.append(command)
        case .scroll(let direction, let lines, let source, let cell):
            addScroll(direction, lines: lines, source: source, cell: cell)
        case .mouse(.drag, let button, _, _):
            if case .mouse(.drag, button, _, _)? = commands.last { commands.removeLast() }
            appendBounded(command)
        case .mouse, .release:
            appendBounded(command)
        }
    }

    private static func isSameKind(_ first: TerminalCommand, as second: TerminalCommand) -> Bool {
        switch (first, second) {
        case (.resize, .resize), (.presence, .presence): true
        default: false
        }
    }

    mutating func take() -> TerminalCommand? {
        guard !commands.isEmpty else { return nil }
        let first = commands.removeFirst()
        switch first {
        case .input(let data), .paste(let data): pendingBytes -= data.count
        default: break
        }
        return first
    }

    private mutating func addInput(_ data: Data) {
        guard !data.isEmpty else { return }
        guard pendingBytes + data.count <= byteLimit else {
            droppedInputBytes += data.count
            return
        }
        pendingBytes += data.count
        if case .input(let tail)? = commands.last, tail.count + data.count <= Self.maxMergedInput {
            commands[commands.count - 1] = .input(tail + data)
        } else {
            commands.append(.input(data))
        }
    }

    private mutating func addScroll(
        _ direction: TerminalScrollDirection, lines: UInt16, source: TerminalScrollSource, cell: TerminalCell?
    ) {
        if case .scroll(direction, let tail, source, _)? = commands.last, UInt32(tail) + UInt32(lines) <= UInt16.max {
            commands[commands.count - 1] = .scroll(direction, lines: tail + lines, source: source, cell: cell)
        } else {
            appendBounded(.scroll(direction, lines: lines, source: source, cell: cell))
        }
    }

    /// Small commands have a bound of their own: a stuck transport with a person scrolling must not grow this.
    private mutating func appendBounded(_ command: TerminalCommand) {
        if commands.count < 4096 { commands.append(command) }
    }
}

/// The queue between whoever produces commands, often on the main thread and always without waiting, and the one task
/// that writes them. Keystrokes never wait for the main actor on their way out.
final class TerminalOutbox: Sendable {
    private let queue: OSAllocatedUnfairLock<OutboxQueue>
    private let wake: AsyncStream<Void>.Continuation
    private let wakes: AsyncStream<Void>

    init(byteLimit: Int) {
        queue = OSAllocatedUnfairLock(initialState: OutboxQueue(byteLimit: byteLimit))
        (wakes, wake) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    }

    func add(_ command: TerminalCommand) {
        queue.withLock { $0.add(command) }
        wake.yield()
    }

    var droppedInputBytes: Int { queue.withLock(\.droppedInputBytes) }

    /// Hands each command to `write` in order, until cancelled or finished. There is one such loop.
    func drain(_ write: (TerminalCommand) async throws -> Void) async throws {
        var iterator = wakes.makeAsyncIterator()
        while true {
            while let command = queue.withLock({ $0.take() }) { try await write(command) }
            guard await iterator.next() != nil else { return }
            try Task.checkCancellation()
        }
    }

    /// Ends `drain` once it has written what is left.
    func finish() {
        wake.finish()
    }
}

/// Where the renderer's keystrokes go right now, if anywhere. Called from any thread, so keys do not wait for the main actor.
final class TerminalInputRouter: Sendable {
    private struct State {
        var outbox: TerminalOutbox?
        var acceptsInput = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func route(to outbox: TerminalOutbox?) {
        state.withLock { $0.outbox = outbox }
    }

    func setAcceptsInput(_ accepts: Bool) {
        state.withLock { $0.acceptsInput = accepts }
    }

    /// A pane that cannot take keys ignores them. It does not save them for later, when they might mean something else.
    /// - Returns: whether it went to a stream.
    @discardableResult
    func sendInput(_ command: TerminalCommand) -> Bool {
        guard let outbox = state.withLock({ $0.acceptsInput ? $0.outbox : nil }) else { return false }
        outbox.add(command)
        return true
    }

    /// For what belongs to the stream whatever the screen shows, such as its size.
    func sendControl(_ command: TerminalCommand) {
        state.withLock(\.outbox)?.add(command)
    }
}

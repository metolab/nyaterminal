import Domain
import Foundation
import HostLink
import MachineRuntime
import os
import TerminalBackend

/// What happens during an attach that the pane cares about. Rare by design: not one per frame.
enum TerminalAttachmentEvent: Sendable {
    case connected(BackendInfo)
    case firstFrame
    case scroll(PaneScroll)
    /// A program copied text with OSC 52, and the backend gave it to this device.
    case clipboard(String)
}

/// Who else wants to see each frame as it arrives, for measuring. Nobody, normally.
final class TerminalFrameObserver: Sendable {
    private let observer = OSAllocatedUnfairLock<(@Sendable (TerminalFrame) -> Void)?>(initialState: nil)
    private let pauses = OSAllocatedUnfairLock(initialState: 0)

    /// How many times reading stopped because the parser was behind.
    var backlogPauses: Int { pauses.withLock { $0 } }

    func notePause() {
        pauses.withLock { $0 += 1 }
    }

    func set(_ new: (@Sendable (TerminalFrame) -> Void)?) {
        observer.withLock { $0 = new }
    }

    func observe(_ frame: TerminalFrame) {
        observer.withLock { $0 }?(frame)
    }
}

/// One attach, start to end: opens the stream, moves frames to the renderer and commands to the server, and watches the
/// scroll position. `run` returns only when everything it started has ended and the channel has been closed.
struct TerminalAttachment: Sendable {
    let machine: MachineID
    let access: @Sendable (MachineID) async throws -> TerminalAccess
    let pane: PaneID
    let target: String
    let grid: TerminalGrid
    let feed: any TerminalFeed
    let outbox: TerminalOutbox
    let limits: TerminalLimits
    /// Gaps before this are put up with, see `TerminalLimits.gapResyncInterval`.
    let tolerateGapsUntil: ContinuousClock.Instant
    let onEvent: @Sendable (TerminalAttachmentEvent) async -> Void
    let frameObserver: TerminalFrameObserver

    func run() async -> TerminalEnd {
        let gate = BackpressureGate()
        let observer = frameObserver
        feed.setBacklogHandler(highWater: limits.backlogHighWater, lowWater: limits.backlogLowWater) { isBacklogged in
            gate.setShut(isBacklogged)
            if isBacklogged { observer.notePause() }
        }
        defer {
            feed.setBacklogHandler(highWater: limits.backlogHighWater, lowWater: limits.backlogLowWater, nil)
        }
        let stream: any PaneTerminalStream
        let access: TerminalAccess
        do {
            access = try await self.access(machine)
            // Always taking over: the stale controller is nearly always this client, after a lost connection. A person who lost a
            // terminal to someone else only gets here by pressing the button.
            stream = try await access.openTerminal(
                target, pane: pane, takeover: true, cols: grid.columns, rows: grid.rows
            )
        } catch {
            return TerminalEnd.from(error)
        }
        await onEvent(.connected(access.server))
        let end = await pump(stream, access: access, gate: gate)
        await stream.close()
        return end
    }

    private func pump(
        _ stream: any PaneTerminalStream, access: TerminalAccess, gate: BackpressureGate
    ) async -> TerminalEnd {
        await withTaskGroup(of: TerminalEnd?.self) { group in
            group.addTask { await readFrames(from: stream, gate: gate) }
            group.addTask {
                // A failed write says the same as the read that will fail with it, so only the reader decides.
                try? await outbox.drain { try await stream.send($0) }
                return nil
            }
            group.addTask {
                await watchScroll(access)
                return nil
            }
            defer { group.cancelAll() }
            while let result = await group.next() {
                if let end = result {
                    outbox.finish()
                    return end
                }
            }
            return .cancelled
        }
    }

    private func readFrames(from stream: any PaneTerminalStream, gate: BackpressureGate) async -> TerminalEnd {
        var seenFrame = false
        do {
            while true {
                try await gate.waitUntilOpen()
                guard let record = try await stream.next() else {
                    return .endOfStream(detail: await stream.failureDetail())
                }
                if let end = await handle(record, seenFrame: &seenFrame) { return end }
            }
        } catch {
            return TerminalEnd.from(error)
        }
    }

    /// What ends the attach, if this record does.
    private func handle(_ record: TerminalRecord, seenFrame: inout Bool) async -> TerminalEnd? {
        switch record {
        case .frame(let frame):
            #if DEBUG
            FrameLog.append(frame, pane: pane)
            #endif
            feed.receive(Self.bytes(of: frame))
            frameObserver.observe(frame)
            if !seenFrame {
                seenFrame = true
                await onEvent(.firstFrame)
            }
            return nil
        case .closed(let reason):
            return .closed(reason)
        case .gap:
            return ContinuousClock.now >= tolerateGapsUntil ? .gap : nil
        case .clipboard(let data):
            // Text only: OSC 52 is how a program copies, and what it copies is text. Anything else is not a copy.
            if let text = String(bytes: data, encoding: .utf8), !text.isEmpty { await onEvent(.clipboard(text)) }
            return nil
        }
    }

    /// Prepends a clear to a full frame. A full frame draws the whole grid, but nothing says that it erases what an older
    /// attach left in cells it does not mention, and a stale cell on screen would be a lie.
    static func bytes(of frame: TerminalFrame) -> Data {
        guard frame.full else { return frame.bytes }
        return Data("\u{1b}[?2026h\u{1b}[0m\u{1b}[H\u{1b}[2J".utf8) + frame.bytes
    }

    /// Where the scrollback is. If it cannot be watched, the position is unknown and the terminal works anyway.
    private func watchScroll(_ access: TerminalAccess) async {
        await access.watchScroll(of: pane) { await onEvent(.scroll($0)) }
    }
}

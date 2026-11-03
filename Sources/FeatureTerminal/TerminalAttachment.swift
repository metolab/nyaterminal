import Domain
import Foundation
import HerdrClient
import HostLink
import MachineRuntime
import os

/// What happens during an attach that the pane cares about. Rare by design: not one per frame.
enum TerminalAttachmentEvent: Sendable {
    case connected(HerdrServerInfo)
    case firstFrame
    case scroll(PaneScroll)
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

    /// Always with `--takeover`: the stale controller is nearly always this client, after a lost connection. A person
    /// who lost a terminal to someone else only gets here by pressing the button.
    private func command(_ access: TerminalAccess) -> RemoteCommand {
        access.command(TerminalStream.controlArguments(
            target: target, takeover: true, cols: grid.columns, rows: grid.rows
        ))
    }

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
        let stream: TerminalStream
        let access: TerminalAccess
        do {
            access = try await self.access(machine)
            stream = TerminalStream(stream: try await access.link.exec(command(access)))
        } catch {
            return TerminalEnd.from(error)
        }
        await onEvent(.connected(access.server))
        let end = await pump(stream, access: access, gate: gate)
        await stream.close()
        return end
    }

    private func pump(_ stream: TerminalStream, access: TerminalAccess, gate: BackpressureGate) async -> TerminalEnd {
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

    private func readFrames(from stream: TerminalStream, gate: BackpressureGate) async -> TerminalEnd {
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
        }
    }

    /// Prepends a clear to a full frame. A full frame draws the whole grid, but nothing says that it erases what an older
    /// attach left in cells it does not mention, and a stale cell on screen would be a lie.
    static func bytes(of frame: TerminalFrame) -> Data {
        guard frame.full else { return frame.bytes }
        return Data("\u{1b}[?2026h\u{1b}[0m\u{1b}[H\u{1b}[2J".utf8) + frame.bytes
    }

    /// Where the scrollback is. Pane-scoped, so one subscription per attach, which costs a socket and no session slot.
    /// If it fails, the position is unknown and the terminal works anyway.
    private func watchScroll(_ access: TerminalAccess) async {
        do {
            let subscription = try await access.client.subscribe(HerdrSubscription.scroll(of: pane))
            await withTaskCancellationHandler {
                if let current = try? await access.client.pane(pane).scroll { await onEvent(.scroll(current)) }
                while let event = try? await subscription.next(), !Task.isCancelled {
                    if case .paneScrollChanged(_, let scroll) = event { await onEvent(.scroll(scroll)) }
                }
            } onCancel: {
                Task { await subscription.close() }
            }
            await subscription.close()
        } catch {
            return
        }
    }
}

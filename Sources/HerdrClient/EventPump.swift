import Domain
import Foundation
import TerminalBackend

/// A level that stays raised until someone waits on it. Raising it twice before that is the same as once,
/// which is what coalesces refreshes.
actor SignalLatch {
    private var isRaised = false
    private var waiter: (id: UUID, continuation: CheckedContinuation<Void, Never>)?

    func raise() {
        if let waiter {
            self.waiter = nil
            waiter.continuation.resume()
        } else {
            isRaised = true
        }
    }

    /// Returns when raised, or on cancellation. Lowers it.
    func wait() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if isRaised || Task.isCancelled {
                    isRaised = false
                    continuation.resume()
                } else {
                    waiter = (id, continuation)
                }
            }
        } onCancel: {
            Task { await self.cancelWait(id) }
        }
    }

    private func cancelWait(_ id: UUID) {
        guard let waiter, waiter.id == id else { return }
        self.waiter = nil
        waiter.continuation.resume()
    }
}

/// What a connected machine has going on.
struct LiveSession: Sendable {
    let client: HerdrClient
    let refresh = SignalLatch()
    let paneSet = SignalLatch()
}

/// What the pump changes in the runtime.
protocol EventPumpSink: Actor {
    func ingest(_ event: HerdrEvent) async -> SessionEffect
    func paneIDs() -> [PaneID]
    func install(_ snapshot: SessionSnapshot) async
    func markRefreshFailing(_ isFailing: Bool) async
}

/// Runs for as long as a machine is connected. Returning means the server ended the event stream, and
/// throwing means something else failed. Either way all its tasks have ended by then.
struct EventPump {
    let session: LiveSession
    let events: HerdrEventSubscription
    let configuration: SessionTiming
    let sink: any EventPumpSink

    func run() async throws {
        await session.paneSet.raise()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await readLifecycle() }
            group.addTask { try await refreshLoop() }
            group.addTask { try await resyncTimer() }
            group.addTask { try await paneSubscriptions() }
            defer { group.cancelAll() }
            // The first to end decides, and only the lifecycle stream and failures end at all.
            try await group.next()
        }
    }

    private func readLifecycle() async throws {
        while let event = try await events.next() {
            try Task.checkCancellation()
            await handle(event)
        }
    }

    private func handle(_ event: HerdrEvent) async {
        let effect = await sink.ingest(event)
        if effect.contains(.needsResync) { await session.refresh.raise() }
        if effect.contains(.paneSetChanged) { await session.paneSet.raise() }
    }

    /// Re-reads the session after each burst. Failures are tolerated a few times, showing as stale.
    private func refreshLoop() async throws {
        var failures = 0
        while !Task.isCancelled {
            await session.refresh.wait()
            try await Task.sleep(for: configuration.refreshDebounce)
            do {
                let snapshot = try await session.client.snapshot()
                await sink.install(snapshot)
                failures = 0
                await session.paneSet.raise()
            } catch {
                try Task.checkCancellation()
                failures += 1
                await sink.markRefreshFailing(true)
                if failures >= configuration.maxRefreshFailures { throw error }
                try await Task.sleep(for: configuration.refreshRetryDelay)
                await session.refresh.raise()
            }
        }
    }

    private func resyncTimer() async throws {
        while !Task.isCancelled {
            try await Task.sleep(for: configuration.periodicResync)
            await session.refresh.raise()
        }
    }

    /// Keeps one subscription for the status of every pane. The list is fixed per connection, so a new
    /// one replaces it, opened before the old one closes. Whatever changes during the swap is caught by
    /// the re-read after it.
    private func paneSubscriptions() async throws {
        let holder = PaneSubscriptionHolder()
        do {
            try await maintainPaneSubscription(holder: holder)
            await holder.replace(with: nil)
        } catch {
            await holder.replace(with: nil)
            throw error
        }
    }

    private func maintainPaneSubscription(holder: PaneSubscriptionHolder) async throws {
        var subscribed = Set<PaneID>()
        var attempts = 0
        while !Task.isCancelled {
            await session.paneSet.wait()
            try await Task.sleep(for: configuration.paneSubscriptionDebounce)
            let panes = await sink.paneIDs()
            guard Set(panes) != subscribed else { continue }
            do {
                try await swapSubscription(to: panes, holder: holder)
                subscribed = Set(panes)
                attempts = 0
                await session.refresh.raise()
            } catch HerdrError.server(let code, _) where code == "pane_not_found" && attempts < 5 {
                // A pane closed between the list and the request, which rejects all of it. Look again.
                attempts += 1
                await session.refresh.raise()
                await session.paneSet.raise()
            } catch {
                // Not the connection's end: statuses still come with every re-read. Ending it here would only subscribe again
                // and wait again, round and round. A lost connection is the lifecycle stream's to report. Later, try again.
                try Task.checkCancellation()
                attempts = 0
                try await Task.sleep(for: configuration.periodicResync)
                await session.paneSet.raise()
            }
        }
    }

    private func swapSubscription(to panes: [PaneID], holder: PaneSubscriptionHolder) async throws {
        guard !panes.isEmpty else {
            await holder.replace(with: nil)
            return
        }
        let subscription = try await session.client.subscribe(HerdrSubscription.agentStatus(of: panes))
        let handle = self
        let reader = Task {
            // Its end is not a failure by itself: the lifecycle stream reports a lost connection.
            while let event = try? await subscription.next() {
                await handle.handle(event)
            }
        }
        await holder.replace(with: PaneSubscriptionHolder.Running(subscription: subscription, reader: reader))
    }
}

/// The current pane-scoped subscription, and the task reading it.
actor PaneSubscriptionHolder {
    struct Running {
        let subscription: HerdrEventSubscription
        let reader: Task<Void, Never>
    }

    private var running: Running?

    /// Waits for the previous subscription to be fully gone.
    func replace(with next: Running?) async {
        let previous = running
        running = next
        guard let previous else { return }
        previous.reader.cancel()
        await previous.subscription.close()
        await previous.reader.value
    }
}

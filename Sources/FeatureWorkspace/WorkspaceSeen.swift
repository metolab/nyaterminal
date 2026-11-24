import Domain
import Foundation
import Observation

/// A pane on one machine: pane ids are only unique on their server.
struct PaneReference: Hashable, Sendable {
    let machine: MachineID
    let pane: PaneID
}

/// What was seen here is told to herdr. See "Except what was seen" in `docs/ARCHITECTURE.md`.
extension WorkspaceModel {
    /// Runs `markShownTabSeen` now and again whenever anything it read changes: the fleet, the route, a choice of tab, the windows.
    /// Until `stop`.
    func followShownTab() {
        guard !followsShownTab else { return }
        followsShownTab = true
        track()
    }

    private func track() {
        guard followsShownTab else { return }
        withObservationTracking { markShownTabSeen() } onChange: { [weak self] in
            Task { @MainActor in self?.track() }
        }
    }

    /// Whether a person is looking at the tab now: a window in front shows it, with nothing over it. What is shown then is seen.
    public func isShowing(tab: TabID, on machine: MachineID) -> Bool {
        guard isLookedAt, nameEntry == nil, switcher == nil, let position else { return false }
        return position.machine.machine == machine && position.tab?.id == tab
    }

    /// herdr calls an agent that finished in a tab no herdr TUI showed `done`, and turns it `idle` when a TUI goes to that tab. A
    /// person who read it here should not have to: the shown tab is marked seen on the server, once for each finish in it.
    private func markShownTabSeen() {
        markedSeen = markedSeen.filter { isDone($0.key) }
        guard isLookedAt, nameEntry == nil, switcher == nil, let position, let tab = position.tab,
              position.machine.connection == .online, !position.machine.isStale,
              let session = position.machine.session else { return }
        let machine = position.machine.machine
        let unseen = session.panes(in: tab.id).filter { $0.agentStatus == .done }
            .map { PaneReference(machine: machine, pane: $0.id) }
            .filter { markedSeen[$0] == nil }
        guard !unseen.isEmpty else { return }
        seenRequests += 1
        let request = seenRequests
        for reference in unseen { markedSeen[reference] = request }
        let (fleet, delay) = (dependencies.fleet, dependencies.seenRetryDelay)
        Task { [weak self] in
            do {
                try await fleet.perform(.markTabSeen(tab.id), on: machine)
            } catch {
                // Nothing to show a person, who did nothing. A change after the delay tries again.
                try? await Task.sleep(for: delay)
                guard let self else { return }
                for reference in unseen where markedSeen[reference] == request { markedSeen[reference] = nil }
            }
        }
    }

    private func isDone(_ reference: PaneReference) -> Bool {
        fleet.machine(reference.machine)?.session?.pane(reference.pane)?.agentStatus == .done
    }
}

import Domain
import Fleet
import Foundation
import MachineRuntime
import Navigation
import Observation

/// What a person chose in Settings, on this device alone: notifications are a Mac's.
public enum NotificationSettingKeys {
    public static let finished = "notifications.finished"
    public static let blocked = "notifications.blocked"
}

public struct AgentNotifierDependencies {
    let updates: @Sendable () async -> AsyncStream<FleetSnapshot>
    let poster: any AgentNoticePosting
    /// Whether a person is looking at the tab now: the app in front, its window showing the tab, nothing over it.
    let isShown: @MainActor (MachineID, TabID) -> Bool
    /// How long a finish must hold before it is told: an agent that is back at work by then was not done.
    let settle: Duration
    let defaults: UserDefaults

    public init(
        updates: @escaping @Sendable () async -> AsyncStream<FleetSnapshot>, poster: any AgentNoticePosting,
        isShown: @escaping @MainActor (MachineID, TabID) -> Bool, settle: Duration = .milliseconds(1500),
        defaults: UserDefaults = .standard
    ) {
        self.updates = updates
        self.poster = poster
        self.isShown = isShown
        self.settle = settle
        self.defaults = defaults
    }
}

/// Tells the system when an agent finishes or waits for a person, on any machine, unless that tab is in front of the person.
/// What it said is taken back once it is no longer true. See "Agent notifications (Mac)" in docs/ARCHITECTURE.md.
@MainActor
@Observable
public final class AgentNotifier {
    public private(set) var permission: NoticePermission = .undecided
    /// Where a notice a person opened goes. The app sets it.
    @ObservationIgnored public var onOpen: (@MainActor (AppRoute) -> Void)?

    @ObservationIgnored private let dependencies: AgentNotifierDependencies
    @ObservationIgnored private var changes = AgentChanges()
    @ObservationIgnored private var latest = FleetSnapshot()
    @ObservationIgnored private var settling: [AgentKey: Task<Void, Never>] = [:]
    /// Agents with a notice out.
    @ObservationIgnored private var posted: Set<AgentKey> = []
    @ObservationIgnored private var follower: Task<Void, Never>?
    /// The last thing sent to the system. Each waits for the one before, so that a notice is never taken back before it is out.
    @ObservationIgnored private var delivery: Task<Void, Never>?

    public init(dependencies: AgentNotifierDependencies) {
        self.dependencies = dependencies
        dependencies.poster.onOpen = { [weak self] id, link in
            guard let self, let route = route(forNotice: id, link: link) else { return }
            onOpen?(route)
        }
    }

    public func start() {
        guard follower == nil else { return }
        let updates = dependencies.updates
        follower = Task { [weak self] in
            for await snapshot in await updates() { self?.receive(snapshot) }
        }
        Task { await refreshPermission() }
    }

    public func stop() {
        follower?.cancel()
        follower = nil
        for task in settling.values { task.cancel() }
        settling = [:]
    }

    /// Asks the system again, as a person may have changed it in System Settings.
    public func refreshPermission() async {
        permission = await dependencies.poster.permission()
    }

    /// The system's prompt, from Settings, before any agent has finished.
    public func askPermission() async {
        permission = await dependencies.poster.requestPermission()
    }

    /// Where a notice a person opened goes: the pane its agent is in now, or else the pane it was in.
    public func route(forNotice id: String, link: URL?) -> AppRoute? {
        for machine in latest.machines {
            let pane = machine.session?.panes.first { AgentKey(machine: machine.machine, pane: $0).noticeID == id }
            if let pane { return .pane(machine.machine, pane.id) }
        }
        return link.flatMap(AppRoute.init(url:))
    }

    /// Waits for everything sent to the system so far. For tests.
    func delivered() async {
        await delivery?.value
    }

    func receive(_ snapshot: FleetSnapshot) {
        guard snapshot.generation >= latest.generation else { return }
        latest = snapshot
        for change in changes.follow(snapshot) { handle(change) }
    }

    private func handle(_ change: AgentChange) {
        switch change {
        case .finished(let key):
            settling[key]?.cancel()
            let settle = dependencies.settle
            settling[key] = Task { [weak self] in
                try? await Task.sleep(for: settle)
                guard !Task.isCancelled else { return }
                self?.settled(key)
            }
        case .blocked(let key):
            stopSettling(key)
            notify(key, .blocked)
        case .over(let key):
            stopSettling(key)
            guard posted.remove(key) != nil else { return }
            deliver { await $0.withdraw([key.noticeID]) }
        }
    }

    private func stopSettling(_ key: AgentKey) {
        settling[key]?.cancel()
        settling[key] = nil
    }

    private func settled(_ key: AgentKey) {
        settling[key] = nil
        notify(key, .finished)
    }

    private func notify(_ key: AgentKey, _ kind: AgentNotice.Kind) {
        guard isOn(kind), let machine = latest.machine(key.machine), let session = machine.session,
              let pane = session.panes.first(where: { key.matches($0, on: key.machine) }),
              !dependencies.isShown(key.machine, pane.tabID) else { return }
        let notice = AgentNoticeText.notice(kind, id: key.noticeID, pane: pane, in: session, on: machine)
        posted.insert(key)
        deliver { [weak self] poster in
            // The system asks a person the first time there is something to show, not when the app starts.
            if await poster.permission() == .undecided {
                let answer = await poster.requestPermission()
                self?.permission = answer
            }
            await poster.post(notice)
        }
    }

    private func isOn(_ kind: AgentNotice.Kind) -> Bool {
        let key = kind == .finished ? NotificationSettingKeys.finished : NotificationSettingKeys.blocked
        return dependencies.defaults.object(forKey: key) as? Bool ?? true
    }

    private func deliver(_ work: @escaping @MainActor (any AgentNoticePosting) async -> Void) {
        let (previous, poster) = (delivery, dependencies.poster)
        delivery = Task {
            await previous?.value
            await work(poster)
        }
    }
}

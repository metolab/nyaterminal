import DesignSystem
import Domain
import Fleet
import Foundation
import MachineRuntime
import Observation
import TerminalBackend
import Transfers

/// All terminals in the app: who exists, who is on screen, and who gets a stream. See `AttachPlanner` for the last one.
///
/// Sessions outlive their views, so that flipping between tabs keeps a screen and its stream for a while. A pane going away
/// on the server ends its session, and so does its machine leaving the fleet.
@MainActor
@Observable
public final class TerminalHub {
    /// A hidden link to the app's way of opening things, set by whoever hosts the views.
    @ObservationIgnored public var openURL: @MainActor (URL) -> Void = { _ in }
    /// Where a path followed in a pane goes: that machine's Files, set by whoever has them.
    @ObservationIgnored public var openPath: @MainActor (TerminalPathRequest) -> Void = { _ in }
    /// A surface took the keyboard because a person clicked on it. Their selection should follow.
    @ObservationIgnored public var focusGained: @MainActor (TerminalPaneKey) -> Void = { _ in }
    /// Where a program's OSC 52 copy goes. Tests catch it here instead of on the pasteboard.
    @ObservationIgnored public var copyToClipboard: @MainActor (String) -> Void = { Clipboard.copy($0) }

    public let preferences: TerminalPreferences
    /// Keeps the terminals' size while someone writes on iOS: a keyboard or the input box pushes a terminal up rather than resizing
    /// it. See "The input box" in docs/ARCHITECTURE.md.
    @ObservationIgnored public let heightHold = HeightHold { TerminalHub.holdsHeight }
    /// How pasted files and images reach a machine. Without one, they are not offered.
    @ObservationIgnored public var pasteUploader: (any PasteUploading)?

    @ObservationIgnored private let fleet: any FleetControlling
    @ObservationIgnored private let renderers: any TerminalRendererMaking
    @ObservationIgnored private let limits: TerminalLimits
    @ObservationIgnored private var sessions: [TerminalPaneKey: TerminalPaneSession] = [:]
    @ObservationIgnored private var claims: [TerminalPaneKey: ClaimState] = [:]
    @ObservationIgnored private var machines: [MachineID: MachineView] = [:]
    @ObservationIgnored private var clock: UInt64 = 0
    @ObservationIgnored private var sceneIsActive = true
    @ObservationIgnored private var isLookedAt = true
    @ObservationIgnored private var isDark = false
    @ObservationIgnored private var follower: Task<Void, Never>?
    @ObservationIgnored private var graceTimers: [TerminalPaneKey: Task<Void, Never>] = [:]
    @ObservationIgnored private var retiring: [UUID: Task<Void, Never>] = [:]

    private struct ClaimState {
        /// Views of this pane on screen. SwiftUI may show a replacement before the view it replaces is gone, so one disappearing
        /// does not mean none is left.
        var views = 0
        var isVisible = false
        var isSelected = false
        var isWithinGrace = false
        var lastActive: UInt64 = 0
        var showsWholeTab = true
    }

    private struct MachineView {
        var online: Bool
        var epoch: UInt64
        var isLocal: Bool
    }

    public init(
        fleet: any FleetControlling, renderers: any TerminalRendererMaking, preferences: TerminalPreferences,
        limits: TerminalLimits = .standard
    ) {
        self.fleet = fleet
        self.renderers = renderers
        self.preferences = preferences
        self.limits = limits
        followPreferences()
    }

    /// What Settings or iCloud changes about every surface reaches the surfaces there are, wherever it was changed. The size is
    /// applied where it is set, see `setFontSize`.
    private func followPreferences() {
        withObservationTracking {
            _ = (preferences.font, preferences.cjkFont, preferences.optionKey, preferences.copiesOnSelect)
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.renderers.apply(self.preferences)
                self.followPreferences()
            }
        }
    }

    // MARK: Following the fleet

    public func start() {
        guard follower == nil else { return }
        let fleet = fleet
        follower = Task { [weak self] in
            for await snapshot in await fleet.updates() {
                self?.receive(snapshot)
            }
        }
    }

    /// Ends every stream and waits for all of it.
    public func stop() async {
        follower?.cancel()
        follower = nil
        for timer in graceTimers.values { timer.cancel() }
        graceTimers = [:]
        let all = Array(sessions.values)
        sessions = [:]
        claims = [:]
        for session in all { await session.close() }
        for task in Array(retiring.values) { await task.value }
    }

    private func receive(_ snapshot: FleetSnapshot) {
        machines = Dictionary(snapshot.machines.map {
            ($0.machine, MachineView(online: $0.connection == .online, epoch: $0.onlineEpoch, isLocal: $0.isLocal))
        }) { first, _ in first }
        for (key, session) in sessions {
            guard let machine = snapshot.machine(key.machine) else {
                retire(key)
                continue
            }
            session.machineChanged(online: machine.connection == .online, epoch: machine.onlineEpoch)
            session.machineIsLocal = machine.isLocal
            // While the machine is stale, a missing pane proves nothing.
            let isCurrent = machine.connection == .online && !machine.isStale
            if let pane = machine.session?.pane(key.pane) {
                session.update(pane: pane, isLive: machine.acceptsCommands)
            } else if isCurrent, machine.session != nil {
                retire(key)
            }
        }
        for machine in Set(sessions.keys.map(\.machine)) { replan(machine) }
    }

    private func retire(_ key: TerminalPaneKey) {
        guard let session = sessions.removeValue(forKey: key) else { return }
        claims[key] = nil
        graceTimers.removeValue(forKey: key)?.cancel()
        let token = UUID()
        retiring[token] = Task { [weak self] in
            await session.close()
            self?.retiring[token] = nil
        }
    }

    // MARK: What the views say

    /// The session for a pane, made on first sight.
    public func session(for key: TerminalPaneKey) -> TerminalPaneSession {
        if let session = sessions[key] { return session }
        let session = TerminalPaneSession(key: key, dependencies: makeDependencies())
        sessions[key] = session
        claims[key] = ClaimState()
        if let machine = machines[key.machine] {
            session.machineChanged(online: machine.online, epoch: machine.epoch)
            session.machineIsLocal = machine.isLocal
        }
        syncPresence(key)
        return session
    }

    private func makeDependencies() -> TerminalPaneSession.Dependencies {
        let fleet = fleet
        return TerminalPaneSession.Dependencies(
            access: { try await fleet.terminalAccess(for: $0) },
            makeRenderer: { [renderers] in renderers.makeRenderer(events: $0) },
            limits: limits,
            openURL: { [weak self] in self?.openURL($0) },
            openPath: { [weak self] in self?.openPath($0) },
            fontSizeChanged: { [weak self] in self?.setFontSize($0) },
            focusGained: { [weak self] in self?.surfaceTookFocus($0) },
            heightHold: heightHold,
            slotMayHaveChanged: { [weak self] in self?.replan($0.machine) },
            pasteUploader: pasteUploader,
            copy: { [weak self] in self?.copyToClipboard($0) }
        )
    }

    func paneAppeared(_ context: TerminalPaneContext) {
        let key = context.key
        graceTimers.removeValue(forKey: key)?.cancel()
        var claim = claims[key] ?? ClaimState()
        claim.views += 1
        claim.isVisible = true
        claim.isWithinGrace = false
        claim.isSelected = context.isSelected
        claim.showsWholeTab = context.showsWholeTab
        claim.lastActive = tick()
        claims[key] = claim
        sessions[key]?.update(pane: context.pane, isLive: context.isLive)
        syncPresence(key)
        replan(key.machine)
    }

    func paneDisappeared(_ key: TerminalPaneKey) {
        guard var claim = claims[key] else { return }
        claim.views = max(0, claim.views - 1)
        guard claim.views == 0 else {
            claims[key] = claim
            return
        }
        claim.isVisible = false
        claim.isSelected = false
        claim.isWithinGrace = true
        claim.lastActive = tick()
        claims[key] = claim
        syncPresence(key)
        replan(key.machine)
        let grace = limits.hiddenGrace
        graceTimers[key] = Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled else { return }
            self?.graceEnded(key)
        }
    }

    func contextChanged(_ context: TerminalPaneContext) {
        sessions[context.key]?.update(pane: context.pane, isLive: context.isLive)
        claims[context.key]?.showsWholeTab = context.showsWholeTab
        defer { syncPresence(context.key) }
        guard claims[context.key]?.isSelected != context.isSelected else { return }
        claims[context.key]?.isSelected = context.isSelected
        if context.isSelected { claims[context.key]?.lastActive = tick() }
        replan(context.machine)
    }

    /// Only for a pane that was not the selected one already, as when a person clicks on a neighbor. The selection moving
    /// to a pane also focuses it, and this must not then go round again.
    private func surfaceTookFocus(_ key: TerminalPaneKey) {
        guard claims[key]?.isSelected != true else { return }
        focusGained(key)
    }

    private func graceEnded(_ key: TerminalPaneKey) {
        graceTimers[key] = nil
        claims[key]?.isWithinGrace = false
        replan(key.machine)
    }

    /// A person asked for this pane: it goes ahead of the others on screen, and whatever held it back is forgotten.
    public func reattach(_ key: TerminalPaneKey) {
        claims[key]?.lastActive = tick()
        sessions[key]?.reattach()
        replan(key.machine)
    }

    /// Background on iOS: streams go, since the system would cut them anyway and they hold session slots. Foreground brings
    /// back what is on screen, over the same rules as any reattach.
    public func setSceneActive(_ active: Bool) {
        guard active != sceneIsActive else { return }
        sceneIsActive = active
        for key in sessions.keys { syncPresence(key) }
        for machine in Set(sessions.keys.map(\.machine)) { replan(machine) }
    }

    private func tick() -> UInt64 {
        clock += 1
        return clock
    }

    // MARK: Planning

    private func replan(_ machine: MachineID) {
        let keys = sessions.keys.filter { $0.machine == machine }
        let attached: Set<TerminalPaneKey> = sceneIsActive
            ? AttachPlanner.plan(keys.compactMap(claim(for:)), limit: limits.maxAttachedPerMachine) : []
        for key in keys {
            sessions[key]?.setPlanned(attached.contains(key), isVisible: claims[key]?.isVisible ?? false)
        }
        evictSurfaces()
    }

    private func claim(for key: TerminalPaneKey) -> AttachClaim? {
        guard let state = claims[key], sessions[key]?.claimsSlot == true else { return nil }
        return AttachClaim(
            key: key, isSelected: state.isSelected, isVisible: state.isVisible, isWithinGrace: state.isWithinGrace,
            lastActive: state.lastActive
        )
    }

    /// The surfaces of panes that have been off screen longest go first. A later look at one reattaches and gets a full
    /// frame, so nothing is lost but a moment.
    private func evictSurfaces() {
        let idle = sessions.values
            .filter { $0.hasRenderer && !$0.hasStream && claims[$0.key]?.isVisible != true }
            .sorted { (claims[$0.key]?.lastActive ?? 0) < (claims[$1.key]?.lastActive ?? 0) }
        for session in idle.dropLast(max(limits.maxRetainedSurfaces, 0)) { session.dropRenderer() }
    }

    // MARK: Font size

    /// libghostty's own size when nothing is set: 13 points on a Mac, 12 elsewhere.
    static let platformFontSize: Float = PlatformTraits.isMac ? 13 : 12

    /// The size terminals are drawn at: the one set on this device, or else what a surface uses by default.
    public var fontSize: Float {
        preferences.fontSize ?? sessions.values.compactMap(\.currentFontSize).first ?? Self.platformFontSize
    }

    /// Sets the size on this device. It is kept in the app's data directory, which does not sync.
    public func setFontSize(_ points: Float) {
        preferences.fontSize = points
        renderers.apply(preferences)
    }

    public func changeFontSize(by step: Float) {
        setFontSize(fontSize + step)
    }

    public func resetFontSize() {
        preferences.fontSize = nil
        renderers.apply(preferences)
    }

    public func applyPreferences() {
        renderers.apply(preferences)
    }

    // MARK: Reading, for tests and automation

    public var sessionCount: Int { sessions.count }

    public var attachedCount: Int { sessions.values.filter(\.hasStream).count }

    public func existingSession(for key: TerminalPaneKey) -> TerminalPaneSession? { sessions[key] }
}

// MARK: Presence

extension TerminalHub {
    /// Whether a window is in front with nothing over its detail, which is a person reading what it shows. A backend that follows
    /// the device in front gives this one the panes' geometry and colours while it is, and counts what finishes there as seen.
    public func setLookedAt(_ lookedAt: Bool) {
        guard lookedAt != isLookedAt else { return }
        isLookedAt = lookedAt
        for key in sessions.keys { syncPresence(key) }
    }

    /// The system's light or dark, which the surfaces follow by themselves. What the panes are drawn in is told to the server.
    public func setDark(_ dark: Bool) {
        guard dark != isDark else { return }
        isDark = dark
        for key in sessions.keys { syncPresence(key) }
    }

    fileprivate func syncPresence(_ key: TerminalPaneKey) {
        guard let session = sessions[key], let claim = claims[key] else { return }
        session.setPresence(TerminalPresence(
            isVisible: claim.isVisible, isSelected: claim.isSelected,
            isLookedAt: claim.isVisible && isLookedAt && sceneIsActive, showsWholeTab: claim.showsWholeTab,
            colors: (isDark ? TerminalPalette.dark : TerminalPalette.light).colors(isDark: isDark)
        ))
    }
}

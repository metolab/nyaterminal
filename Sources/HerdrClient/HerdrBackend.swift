import Domain
import Foundation
import HostLink
import TerminalBackend

/// herdr, through its JSON API, with terminals over its endpoint protocol where the server has it and one control stream per
/// pane where not. See docs/BACKENDS.md.
public struct HerdrBackend: TerminalBackend {
    /// How panes' terminals reach herdr.
    public enum Terminals: Sendable, Hashable {
        /// herdr's own client protocol, one connection per tab shown, where the server offers generation 1 (0.9.0 on).
        case endpointWhereAvailable
        /// `terminal session control`, one per pane: what every version has.
        case controlStreams
    }

    /// Bounds on what the API may take and send. Tests shrink these.
    public var limits: HerdrLimits
    public var terminals: Terminals

    public init(limits: HerdrLimits = .standard, terminals: Terminals = .endpointWhereAvailable) {
        self.limits = limits
        self.terminals = terminals
    }

    public var kind: BackendKind { .herdr }

    public func machine(
        for host: Domain.Host, timing: SessionTiming, continuing shown: SessionSnapshot?
    ) -> any BackendMachine {
        HerdrMachine(host: host, timing: timing, limits: limits, terminals: terminals, continuing: shown)
    }
}

/// One machine's herdr, across its connections: the session as herdr says it, and what this client shows over it.
///
/// Reconciling happens here: events apply at once, and the snapshot that follows is the truth. See "Reconciling" in
/// docs/ARCHITECTURE.md.
actor HerdrMachine: BackendMachine, EventPumpSink {
    let host: Domain.Host
    let timing: SessionTiming
    let limits: HerdrLimits
    let terminals: HerdrBackend.Terminals
    /// The session as herdr says it, which what is shown has `unseen` over.
    private var raw: SessionSnapshot?
    /// What was last shown: before herdr's first snapshot, the one a reload carried over.
    private var shown: SessionSnapshot?
    private var unseen = UnseenFinishes()
    private var location: HerdrLocation?
    private var sink: (any BackendSink)?
    private var generation: UInt64 = 0

    init(
        host: Domain.Host, timing: SessionTiming, limits: HerdrLimits, terminals: HerdrBackend.Terminals,
        continuing shown: SessionSnapshot?
    ) {
        self.host = host
        self.timing = timing
        self.limits = limits
        self.terminals = terminals
        self.shown = shown
    }

    // MARK: Connecting

    func connect(over link: any HostLink, sink: any BackendSink) async throws -> any BackendConnection {
        self.sink = sink
        let connector = MachineConnector(host: host, link: link, timing: timing, limits: limits)
        let connected = try await connector.connect(
            onLocated: { [weak self] location in await self?.located(location) },
            onReady: { await sink.reached($0.backendInfo) }
        )
        return HerdrConnection(
            machine: self, client: connected.client, events: connected.events, server: connected.server,
            herdrPath: location?.herdrPath, session: host.herdrSession
        )
    }

    private func located(_ location: HerdrLocation) async {
        self.location = location
        await sink?.located(location.backendLocation)
    }

    nonisolated func classify(_ error: any Error) -> MachineFailure {
        FailureClassifier.classify(error)
    }

    // MARK: The session

    func ingest(_ event: HerdrEvent) async -> SessionEffect {
        guard var session = raw else { return [.needsResync] }
        let effect = SessionReconciler.apply(event, to: &session)
        if effect.contains(.changed) { await publish(adopt(session), synced: false) }
        return effect
    }

    func paneIDs() -> [PaneID] {
        raw?.panes.map(\.id) ?? []
    }

    /// A tab's split tree, as herdr last said.
    func layout(of tab: TabID) -> TabLayout? {
        raw?.layout(of: tab)
    }

    /// Which tab a pane is in, as herdr last said.
    func whereabouts(of pane: PaneID) -> EndpointPaneWhereabouts {
        guard let session = raw, let found = session.pane(pane) else { return .gone }
        return .inTab(found.tabID, panesInTab: session.panes(in: found.tabID).count)
    }

    func install(_ snapshot: SessionSnapshot) async {
        await install(snapshot, resetRevisions: false)
    }

    /// `resetRevisions` is for a new connection, where the server may have restarted and counts from 0.
    func install(_ snapshot: SessionSnapshot, resetRevisions: Bool) async {
        await publish(adopt(resetRevisions ? snapshot : SessionReconciler.merge(snapshot, over: raw)), synced: true)
    }

    func markRefreshFailing(_ isFailing: Bool) async {
        await sink?.refreshFailing(isFailing)
    }

    /// Takes `session` as herdr's, and gives what to show of it.
    private func adopt(_ session: SessionSnapshot) -> SessionSnapshot {
        // Before the first snapshot, the one a reload carried over: what it has over herdr's is only ever `done`.
        unseen.follow(from: raw ?? shown, to: session)
        raw = session
        return unseen.shown(on: session)
    }

    private func publish(_ session: SessionSnapshot, synced: Bool) async {
        generation += 1
        shown = session
        await sink?.sessionChanged(session, synced: synced, generation: generation)
    }

    // MARK: Commands

    func perform(
        _ operation: WorkspaceOperation, client: HerdrClient, live: LiveSession
    ) async throws -> WorkspaceOperationOutcome {
        if case .markTabSeen(let tab) = operation, await markSeenHere(tab) { return WorkspaceOperationOutcome() }
        let outcome = try await operation.run(on: client)
        do {
            await install(try await client.snapshot())
        } catch {
            // The change is done, and the session's events will say so. It only looks old for now.
            await live.refresh.raise()
        }
        await live.paneSet.raise()
        return outcome
    }

    /// Lets go of the tab's finishes kept here, and says whether that was all: then herdr has nothing to be told, and a TUI on that
    /// server is not moved.
    private func markSeenHere(_ tab: TabID) async -> Bool {
        guard let raw else { return false }
        unseen.forget(tab: tab, in: raw)
        await publish(unseen.shown(on: raw), synced: false)
        return !raw.panes(in: tab).contains { $0.agentStatus == .done }
    }

    // MARK: The server's lifetime

    func startServer(over link: any HostLink) async {
        guard let path = location?.herdrPath else { return }
        let command = HerdrServerControl.startCommand(herdrPath: path, session: host.herdrSession)
        _ = try? await HerdrServerControl.output(
            of: command, on: link, limit: timing.serverStartTimeout, label: "starting the server"
        )
    }

    func handOffServer(over link: any HostLink) async throws {
        guard let path = location?.herdrPath else { throw MachineCommandError.notApplicable }
        let command = HerdrServerControl.liveHandoffCommand(herdrPath: path, session: host.herdrSession)
        let output = try await HerdrServerControl.output(
            of: command, on: link, limit: timing.handoffTimeout, label: "the handoff"
        )
        let text = String(bytes: output, encoding: .utf8) ?? ""
        guard text.contains("live handoff complete") else { throw MachineCommandError.handoffFailed(text) }
    }

    func binaryVersion(over link: any HostLink) async -> String? {
        guard let path = location?.herdrPath else { return nil }
        return await askVersion(of: path, on: link)?.description
    }

    func update(over link: any HostLink) async throws -> BackendUpdateOutcome {
        guard let path = location?.herdrPath else { throw MachineCommandError.notApplicable }
        let output = try await HerdrServerControl.output(
            of: HerdrServerControl.updateCommand(herdrPath: path), on: link, limit: timing.updateTimeout,
            label: "herdr update", maxBytes: HerdrServerControl.updateOutputLimit
        )
        let (said, status) = HerdrServerControl.splitExitStatus(String(bytes: output, encoding: .utf8) ?? "")
        guard status == 0 else { throw MachineCommandError.updateFailed(said) }
        return BackendUpdateOutcome(version: await askVersion(of: path, on: link)?.description, output: said)
    }

    /// What `herdr --version` says the binary at `path` is. `nil` if it cannot be asked or does not say.
    private func askVersion(of path: String, on link: any HostLink) async -> HerdrVersion? {
        let command = HerdrEndpoint.command(herdrPath: path, session: nil, ["--version"])
        let output = try? await HerdrServerControl.output(
            of: command, on: link, limit: timing.versionTimeout, label: "herdr --version"
        )
        return output.flatMap { String(bytes: $0, encoding: .utf8) }.flatMap(HerdrVersion.init)
    }
}

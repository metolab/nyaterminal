import Domain
import Foundation
import HostLink
import TerminalBackend

/// One connection to a machine's herdr server: its API, and the lifecycle events it subscribed to before anything read the session.
struct HerdrConnection: BackendConnection {
    let machine: HerdrMachine
    let client: HerdrClient
    let events: HerdrEventSubscription
    let server: HerdrServerInfo
    /// `nil` if no binary was found: the API answers, and no terminal can be started.
    let herdrPath: String?
    let session: String?
    let live: LiveSession
    /// The tabs shown over herdr's endpoint, when terminals go that way.
    let viewers: EndpointViewers?

    init(
        machine: HerdrMachine, client: HerdrClient, events: HerdrEventSubscription, server: HerdrServerInfo,
        herdrPath: String?, session: String?
    ) {
        self.machine = machine
        self.client = client
        self.events = events
        self.server = server
        self.herdrPath = herdrPath
        self.session = session
        live = LiveSession(client: client)
        viewers = machine.terminals == .endpointWhereAvailable && server.hasEndpoint
            ? EndpointViewers(
                link: client.link, transport: EndpointTransport(api: client.endpoint),
                fallback: herdrPath.map { HerdrTerminalOpener(link: client.link, herdrPath: $0, session: session) },
                layout: { [machine] in await machine.layout(of: $0) },
                whereabouts: { [machine] in await machine.whereabouts(of: $0) }
            )
            : nil
    }

    func start() async throws {
        await machine.install(try await client.snapshot(), resetRevisions: true)
    }

    func follow() async throws {
        try await EventPump(session: live, events: events, configuration: machine.timing, sink: machine).run()
    }

    func perform(_ operation: WorkspaceOperation) async throws -> WorkspaceOperationOutcome {
        try await machine.perform(operation, client: client, live: live)
    }

    func terminalAccess(machine id: MachineID) throws -> TerminalAccess {
        guard let path = herdrPath else { throw MachineCommandError.backendBinaryMissing }
        guard let viewers else {
            return client.terminalAccess(machine: id, server: server, herdrPath: path, session: session)
        }
        // herdr gives a program's OSC 52 to the endpoint client in front, so copies arrive.
        let info = server.backendInfo.adding(capability: BackendInfo.programCopiesCapability)
        return TerminalAccess(
            machine: id, link: client.link, server: info, opener: viewers,
            scroll: HerdrScrollWatcher(client: client),
            command: { [session] in HerdrEndpoint.command(herdrPath: path, session: session, $0) }
        )
    }

    func close() async {
        await viewers?.close()
        await events.close()
    }
}

extension HerdrClient {
    /// Terminals on this client's machine: control streams of the binary at `herdrPath` for `session`, and scroll positions from this
    /// API.
    public func terminalAccess(
        machine: MachineID, server: HerdrServerInfo, herdrPath: String, session: String?
    ) -> TerminalAccess {
        TerminalAccess(
            machine: machine, link: link, server: server.backendInfo,
            opener: HerdrTerminalOpener(link: link, herdrPath: herdrPath, session: session),
            scroll: HerdrScrollWatcher(client: self),
            command: { HerdrEndpoint.command(herdrPath: herdrPath, session: session, $0) }
        )
    }
}

/// Where a pane's scrollback is, from herdr's pane-scoped events.
struct HerdrScrollWatcher: PaneScrollWatching {
    let client: HerdrClient

    /// One subscription per pane, which costs a socket and no session slot.
    func watchScroll(of pane: PaneID, _ changed: @escaping @Sendable (PaneScroll) async -> Void) async {
        do {
            let subscription = try await client.subscribe(HerdrSubscription.scroll(of: pane))
            await withTaskCancellationHandler {
                if let current = try? await client.pane(pane).scroll { await changed(current) }
                while let event = try? await subscription.next(), !Task.isCancelled {
                    if case .paneScrollChanged(_, let scroll) = event { await changed(scroll) }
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

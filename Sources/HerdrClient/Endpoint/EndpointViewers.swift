import Domain
import Foundation
import HostLink
import TerminalBackend

/// How this client reaches herdr's client socket: beside the API's own, as herdr derives it, or through
/// `herdr remote-client-bridge` where the API goes through its bridge too.
enum EndpointTransport: Sendable, Hashable {
    case socket(RemotePath)
    case bridge(herdrPath: String, session: String?)

    init(api: HerdrEndpoint) {
        switch api.transport {
        case .socket(let path): self = .socket(Self.clientSocket(beside: path))
        case .bridge(let herdrPath): self = .bridge(herdrPath: herdrPath, session: api.session)
        }
    }

    /// `…/herdr.sock` is `…/herdr-client.sock`: `derive_client_socket_from_api_socket` in herdr.
    static func clientSocket(beside api: RemotePath) -> RemotePath {
        var bytes = api.bytes
        let suffix = Array(".sock".utf8)
        if bytes.count >= suffix.count, Array(bytes.suffix(suffix.count)) == suffix { bytes.removeLast(suffix.count) }
        return RemotePath(bytes: bytes + Array("-client.sock".utf8))
    }

    func open(on link: any HostLink) async throws -> any ByteStream {
        switch self {
        case .socket(let path):
            return try await link.openSocket(path)
        case .bridge(let herdrPath, let session):
            let command = HerdrEndpoint.command(herdrPath: herdrPath, session: session, ["remote-client-bridge"])
            return try await link.exec(command)
        }
    }
}

/// The viewers of one connection to a machine's herdr: one for each tab some pane is shown from. Opens panes' terminals on them.
/// Closed with the connection, which ends every terminal on it.
actor EndpointViewers: PaneTerminalOpening {
    private let link: any HostLink
    private let transport: EndpointTransport
    private let whereabouts: @Sendable (PaneID) async -> EndpointPaneWhereabouts
    private let layout: @Sendable (TabID) async -> TabLayout?
    private let handshakeTimeout: Duration
    /// Where terminals go if this server's endpoint cannot be reached at all: its control streams.
    private let fallback: (any PaneTerminalOpening)?
    private var viewers: [TabID: EndpointTabViewer] = [:]
    private var isClosed = false
    /// Once the endpoint refused, for this connection: a server that advertises it and cannot be spoken to that way.
    private var endpointRefused = false

    init(
        link: any HostLink, transport: EndpointTransport, handshakeTimeout: Duration = .seconds(15),
        fallback: (any PaneTerminalOpening)? = nil,
        layout: @escaping @Sendable (TabID) async -> TabLayout? = { _ in nil },
        whereabouts: @escaping @Sendable (PaneID) async -> EndpointPaneWhereabouts
    ) {
        self.layout = layout
        self.link = link
        self.transport = transport
        self.handshakeTimeout = handshakeTimeout
        self.fallback = fallback
        self.whereabouts = whereabouts
    }

    nonisolated func openTerminal(
        _ target: String, pane: PaneID, takeover: Bool, cols: UInt16, rows: UInt16
    ) async throws -> any PaneTerminalStream {
        if let fallback = await refusedFallback() {
            return try await fallback.openTerminal(target, pane: pane, takeover: takeover, cols: cols, rows: rows)
        }
        guard case .inTab(let tab, _) = await whereabouts(pane) else { return EndpointMissingPane() }
        let grid = EndpointGrid(cols: cols, rows: rows)
        while true {
            let viewer = try await viewer(for: tab)
            do {
                let (id, session) = try await viewer.subscribe(pane: pane, grid: grid)
                return EndpointPaneTerminal(viewer: viewer, session: session, id: id, pane: pane)
            } catch {
                if await viewer.wasRetired {
                    // It closed for having no pane left just as this one came. A new one, then.
                    await forget(viewer)
                } else if let fallback = await refused(by: error) {
                    return try await fallback.openTerminal(
                        target, pane: pane, takeover: takeover, cols: cols, rows: rows
                    )
                } else {
                    throw error
                }
            }
        }
    }

    private func refusedFallback() -> (any PaneTerminalOpening)? {
        endpointRefused ? fallback : nil
    }

    /// The control streams, if `error` says the endpoint cannot be spoken to on this server, rather than that the link went: a
    /// bridge that does not exist, a handshake the server turned down, a reply that is not the protocol.
    private func refused(by error: any Error) -> (any PaneTerminalOpening)? {
        guard let fallback, let failure = error as? TerminalStreamFailure else { return nil }
        switch failure {
        case .protocolError, .endOfStream:
            endpointRefused = true
            return fallback
        case .link, .cancelled:
            return nil
        }
    }

    private func viewer(for tab: TabID) throws -> EndpointTabViewer {
        guard !isClosed else { throw TerminalStreamFailure.link(.closed) }
        if let viewer = viewers[tab] { return viewer }
        let (link, transport, timeout) = (link, transport, handshakeTimeout)
        let context = EndpointViewerContext(
            open: { hello in
                let stream = try await transport.open(on: link)
                return try await EndpointSession.open(stream: stream, hello: hello, timeout: timeout)
            },
            whereabouts: whereabouts,
            layout: layout,
            ended: { [weak self] viewer in await self?.forget(viewer) }
        )
        let viewer = EndpointTabViewer(tab: tab, context: context)
        viewers[tab] = viewer
        return viewer
    }

    private func forget(_ viewer: EndpointTabViewer) {
        if viewers[viewer.tab] === viewer { viewers[viewer.tab] = nil }
    }

    /// Ends every viewer, and so every terminal opened here.
    func close() async {
        isClosed = true
        let open = viewers.values
        viewers = [:]
        for viewer in open { await viewer.end(.link(.closed)) }
    }
}

import Domain
import Foundation
import HostLink

/// Typed calls to one machine's herdr. Holds no state and no reconnect policy: each call opens its own
/// stream, because the server answers one request per connection.
public struct HerdrClient: Sendable {
    public let link: any HostLink
    public let endpoint: HerdrEndpoint
    public let limits: HerdrLimits

    public init(link: any HostLink, endpoint: HerdrEndpoint, limits: HerdrLimits = .standard) {
        self.link = link
        self.endpoint = endpoint
        self.limits = limits
    }

    // MARK: Requests

    public func ping() async throws -> HerdrServerInfo {
        try await send(.ping, as: WirePong.self).domain
    }

    public func snapshot() async throws -> SessionSnapshot {
        try await send(.snapshot, as: WireSnapshotResult.self).snapshot.domain
    }

    public func exportLayout(tab: TabID) async throws -> LayoutTree {
        try await send(.exportLayout(tab: tab), as: WireLayoutExportResult.self).layout.root.domain()
    }

    public func pane(_ id: PaneID) async throws -> Pane {
        try await send(.getPane(id), as: WirePaneResult.self).pane.domain
    }

    public func createWorkspace(
        label: String?, cwd: String? = nil, environment: [String: String] = [:]
    ) async throws -> CreatedWorkspace {
        let reply = try await send(
            .createWorkspace(label: label, cwd: cwd, environment: environment), as: WireWorkspaceCreated.self
        )
        return CreatedWorkspace(
            workspace: reply.workspace.domain, tab: reply.tab.domain, rootPane: reply.rootPane.domain
        )
    }

    public func renameWorkspace(_ id: WorkspaceID, label: String) async throws {
        _ = try await send(.renameWorkspace(id, label: label), as: WireAnyResult.self)
    }

    public func moveWorkspace(_ id: WorkspaceID, toIndex index: Int) async throws {
        _ = try await send(.moveWorkspace(id, toIndex: index), as: WireAnyResult.self)
    }

    public func closeWorkspace(_ id: WorkspaceID) async throws {
        _ = try await send(.closeWorkspace(id), as: WireAnyResult.self)
    }

    public func createTab(
        in workspace: WorkspaceID, label: String?, cwd: String? = nil, environment: [String: String] = [:]
    ) async throws -> CreatedTab {
        let reply = try await send(
            .createTab(in: workspace, label: label, cwd: cwd, environment: environment), as: WireTabCreated.self
        )
        return CreatedTab(tab: reply.tab.domain, rootPane: reply.rootPane.domain)
    }

    public func renameTab(_ id: TabID, label: String) async throws {
        _ = try await send(.renameTab(id, label: label), as: WireAnyResult.self)
    }

    public func moveTab(_ id: TabID, toIndex index: Int) async throws {
        _ = try await send(.moveTab(id, toIndex: index), as: WireAnyResult.self)
    }

    public func closeTab(_ id: TabID) async throws {
        _ = try await send(.closeTab(id), as: WireAnyResult.self)
    }

    public func focusTab(_ id: TabID) async throws {
        _ = try await send(.focusTab(id), as: WireAnyResult.self)
    }

    public func splitPane(
        _ id: PaneID, direction: SplitDirection, cwd: String? = nil, environment: [String: String] = [:]
    ) async throws -> Pane {
        let request = HerdrRequest.splitPane(id, direction: direction, cwd: cwd, environment: environment)
        return try await send(request, as: WirePaneResult.self).pane.domain
    }

    public func closePane(_ id: PaneID) async throws {
        _ = try await send(.closePane(id), as: WireAnyResult.self)
    }

    public func renamePane(_ id: PaneID, label: String?) async throws {
        _ = try await send(.renamePane(id, label: label), as: WireAnyResult.self)
    }

    /// Does nothing and says so with `false` if they cannot be swapped, such as panes in different tabs.
    @discardableResult
    public func swapPanes(_ source: PaneID, with target: PaneID) async throws -> Bool {
        try await send(.swapPanes(source, with: target), as: WirePaneSwapResult.self).swap?.changed ?? false
    }

    // MARK: Events

    /// Opens a stream and waits for the server's ack. Close the result when done with it.
    public func subscribe(_ subscriptions: [HerdrSubscription]) async throws -> HerdrEventSubscription {
        let id = Self.nextID()
        let line = try Self.encode(.subscribe(subscriptions), id: id)
        do {
            let stream = try await openStream()
            let reader = NDJSONReader(stream: stream, maxLineBytes: limits.maxEventBytes)
            do {
                try await withHerdrDeadline(limits.subscribeTimeout, label: "events.subscribe") {
                    try await stream.write(line)
                    guard let reply = try await reader.nextLine() else {
                        throw HerdrError.connectionClosed(detail: await Self.stderrText(stream))
                    }
                    _ = try Self.decodeReply(reply, id: id, as: WireAnyResult.self)
                }
                return HerdrEventSubscription(stream: stream, reader: reader)
            } catch {
                await stream.close()
                throw error
            }
        } catch {
            throw HerdrError.from(error)
        }
    }

    // MARK: Plumbing

    /// One request on its own stream. `Result` decides how the reply is read.
    func send<Result: Decodable & Sendable>(_ request: HerdrRequest, as type: Result.Type) async throws -> Result {
        let id = Self.nextID()
        let line = try Self.encode(request, id: id)
        do {
            return try await withHerdrDeadline(limits.requestTimeout, label: request.method) {
                let stream = try await openStream()
                do {
                    let reply = try await exchange(line: line, on: stream)
                    await stream.close()
                    return try Self.decodeReply(reply, id: id, as: type)
                } catch {
                    await stream.close()
                    throw error
                }
            }
        } catch {
            throw HerdrError.from(error)
        }
    }

    private func exchange(line: Data, on stream: any ByteStream) async throws -> Data {
        try await stream.write(line)
        let reader = NDJSONReader(stream: stream, maxLineBytes: limits.maxResponseBytes)
        guard let reply = try await reader.nextLine() else {
            throw HerdrError.connectionClosed(detail: await Self.stderrText(stream))
        }
        return reply
    }

    private func openStream() async throws -> any ByteStream {
        switch endpoint.transport {
        case .socket(let path):
            guard path.isAbsolute else { throw HerdrError.invalidEndpoint("socket path \(path) is not absolute") }
            return try await link.openSocket(path)
        case .bridge(let herdrPath):
            let command = HerdrEndpoint.command(herdrPath: herdrPath, session: endpoint.session, ["remote-api-bridge"])
            return try await link.exec(command)
        }
    }

    private static func stderrText(_ stream: any ByteStream) async -> String {
        String(bytes: await stream.stderrTail().suffix(500), encoding: .utf8) ?? ""
    }

    private static func nextID() -> String {
        "nya-" + String(UInt32.random(in: 0...UInt32.max), radix: 16)
    }

    static func encode(_ request: HerdrRequest, id: String) throws -> Data {
        struct Line: Encodable {
            let id: String
            let method: String
            let params: [String: HerdrParam]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(Line(id: id, method: request.method, params: request.params))
        data.append(UInt8(ascii: "\n"))
        return data
    }

    /// A request that failed to parse is answered with an empty id, so that counts as ours.
    static func decodeReply<Result: Decodable>(_ line: Data, id: String, as type: Result.Type) throws -> Result {
        let envelope: WireEnvelope<Result>
        do {
            envelope = try JSONDecoder.herdr.decode(WireEnvelope<Result>.self, from: line)
        } catch {
            throw HerdrError.malformed("cannot read the reply: \(error)")
        }
        if let error = envelope.error {
            throw HerdrError.server(code: error.code, message: error.message ?? "")
        }
        guard let replyID = envelope.id, replyID == id else {
            throw HerdrError.malformed("the reply is for another request: \(envelope.id ?? "no id")")
        }
        guard let result = envelope.result else { throw HerdrError.malformed("the reply has no result") }
        return result
    }
}

public struct CreatedWorkspace: Hashable, Sendable {
    public let workspace: Workspace
    public let tab: WorkspaceTab
    public let rootPane: Pane
}

public struct CreatedTab: Hashable, Sendable {
    public let tab: WorkspaceTab
    public let rootPane: Pane
}

/// A running `events.subscribe`. Reads must not overlap. `close` ends a pending read.
public struct HerdrEventSubscription: Sendable {
    private let stream: any ByteStream
    private let reader: NDJSONReader

    init(stream: any ByteStream, reader: NDJSONReader) {
        self.stream = stream
        self.reader = reader
    }

    /// The next event, or `nil` when the server closed the stream. On server stop that comes with no
    /// final record. An unreadable line is returned as `.undecodable`, and only an oversized one throws.
    public func next() async throws -> HerdrEvent? {
        do {
            guard let line = try await reader.nextLine() else { return nil }
            return HerdrEvent.decode(line: line)
        } catch {
            throw HerdrError.from(error)
        }
    }

    public func close() async {
        await stream.close()
    }
}

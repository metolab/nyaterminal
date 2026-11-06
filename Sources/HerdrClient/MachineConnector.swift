import Domain
import Foundation
import HostLink
import TerminalBackend

/// A machine that answered, with its events flowing.
struct ConnectedMachine: Sendable {
    let client: HerdrClient
    let events: HerdrEventSubscription
    let server: HerdrServerInfo
}

/// One attempt at getting from nothing to a subscribed event stream.
///
/// Subscribes before anything reads the snapshot, because what happens in between must not be lost.
struct MachineConnector {
    let host: Domain.Host
    let link: any HostLink
    let timing: SessionTiming
    let limits: HerdrLimits

    func connect(
        onLocated: @Sendable (HerdrLocation) async -> Void,
        onReady: @Sendable (HerdrServerInfo) async -> Void
    ) async throws -> ConnectedMachine {
        let session = host.herdrSession
        let location = try await HerdrLocation.locate(session: session, on: link, timeout: timing.locateTimeout)
        await onLocated(location)
        let (client, server) = try await reach(location: location, session: session)
        try Self.checkVersion(server)
        await onReady(server)
        let events = try await client.subscribe(HerdrSubscription.lifecycle)
        return ConnectedMachine(client: client, events: events, server: server)
    }

    /// `direct-streamlocal` first. If a server refuses it while the socket exists, `remote-api-bridge`.
    private func reach(location: HerdrLocation, session: String?) async throws -> (HerdrClient, HerdrServerInfo) {
        let direct = client(.socket(location.socketPath), session: session)
        do {
            return (direct, try await direct.ping())
        } catch HerdrError.link(.channelRefused(let detail)) {
            guard location.socketExists else {
                throw location.herdrPath == nil ? MachineFailure.backendMissing : MachineFailure.serverNotRunning
            }
            return try await reachByBridge(location: location, session: session, refusal: detail)
        }
    }

    private func reachByBridge(
        location: HerdrLocation, session: String?, refusal: String
    ) async throws -> (HerdrClient, HerdrServerInfo) {
        guard let path = location.herdrPath, await bridgeExists(herdrPath: path, session: session) else {
            throw MachineFailure.socketUnavailable(refusal)
        }
        let bridged = client(.bridge(herdrPath: path), session: session)
        do {
            return (bridged, try await bridged.ping())
        } catch HerdrError.connectionClosed {
            // The bridge starts, and has no server to reach: the socket file was left behind.
            throw MachineFailure.serverNotRunning
        }
    }

    private func bridgeExists(herdrPath: String, session: String?) async -> Bool {
        let command = HerdrEndpoint.command(herdrPath: herdrPath, session: session, ["remote-api-bridge", "--check"])
        guard let stream = try? await link.exec(command) else { return false }
        let output = try? await stream.readToEnd(limit: 4096)
        await stream.close()
        return output.flatMap { String(bytes: $0, encoding: .utf8) }?.contains("herdr-api-bridge-v1") ?? false
    }

    private func client(_ transport: HerdrEndpoint.Transport, session: String?) -> HerdrClient {
        HerdrClient(
            link: link, endpoint: HerdrEndpoint(transport: transport, session: session), limits: limits
        )
    }

    private static func checkVersion(_ server: HerdrServerInfo) throws {
        guard server.version != nil else {
            throw MachineFailure.incompatible("the server reports the version \"\(server.versionText)\"")
        }
        guard server.isSupported else {
            throw MachineFailure.backendTooOld(
                found: server.versionText, minimum: HerdrVersion.minimumSupported.description
            )
        }
    }
}

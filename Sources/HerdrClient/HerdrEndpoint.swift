import Foundation
import HostLink

/// Where a machine's herdr API is reached.
public struct HerdrEndpoint: Hashable, Sendable {
    public enum Transport: Hashable, Sendable {
        /// `direct-streamlocal` or a local Unix socket. The path must be absolute: a relative one fails
        /// with the same error as a missing socket.
        case socket(RemotePath)
        /// `herdr remote-api-bridge` over exec, for servers that refuse streamlocal. One process per
        /// request, like a socket connection. Exists from 0.9.1.
        case bridge(herdrPath: String)
    }

    public let transport: Transport
    public let session: String?

    public init(transport: Transport, session: String?) {
        self.transport = transport
        self.session = session
    }

    /// `herdr [--session NAME] ARGUMENTS...`. `--session` must come before the subcommand.
    public static func command(herdrPath: String, session: String?, _ arguments: [String]) -> RemoteCommand {
        RemoteCommand(arguments: Self.arguments(herdrPath: herdrPath, session: session, arguments))
    }

    /// The same as words, for a script to run.
    public static func arguments(herdrPath: String, session: String?, _ arguments: [String]) -> [String] {
        [herdrPath] + (session.map { ["--session", $0] } ?? []) + arguments
    }
}

/// How much a machine may send and how long it may take.
public struct HerdrLimits: Hashable, Sendable {
    /// One reply. A snapshot of a very busy session stays far below this.
    public var maxResponseBytes = 16 * 1024 * 1024
    /// One event. `workspace_moved` carries every workspace, so this is not tiny.
    public var maxEventBytes = 2 * 1024 * 1024
    /// herdr gives its own app 5 seconds to answer, plus what the link adds.
    public var requestTimeout: Duration = .seconds(15)
    /// A pane-scoped subscription probes each pane before its ack.
    public var subscribeTimeout: Duration = .seconds(30)

    public init() {}

    public static let standard = HerdrLimits()
}

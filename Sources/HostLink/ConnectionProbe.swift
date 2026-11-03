import Foundation

/// The steps of proving a host's settings work, in order.
public enum ConnectionStage: String, CaseIterable, Hashable, Sendable {
    /// The stages a machine reached without a network has.
    public static let local: [ConnectionStage] = [.openSession, .locateHerdr]

    /// Reaching the address, through the proxy if there is one.
    case dial
    /// SSH version and key exchange.
    case handshake
    /// Checking the server's key against the known hosts.
    case hostKey
    /// Logging in.
    case authenticate
    /// Running a command, and reading the remote home.
    case openSession
    /// Looking for herdr. A host without it is still reachable, so this cannot fail the test.
    case locateHerdr
}

/// What a finished probe found.
public struct ConnectionProbeReport: Hashable, Sendable {
    public let home: String
    /// `nil` if herdr was not found in the usual places.
    public let herdrPath: String?
    public let herdrVersion: String?

    public init(home: String, herdrPath: String?, herdrVersion: String?) {
        self.home = home
        self.herdrPath = herdrPath
        self.herdrVersion = herdrVersion
    }
}

/// Progress of a probe. A stage that started has passed once the next one starts, or at `.finished`.
/// `.failed` always belongs to the last stage started.
public enum ConnectionProbeEvent: Hashable, Sendable {
    case started(ConnectionStage)
    case finished(ConnectionProbeReport)
    case failed(HostLinkError)
}

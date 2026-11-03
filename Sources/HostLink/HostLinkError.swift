import Foundation

/// A host key, as it can be shown to the user.
public struct HostKeyDescription: Hashable, Sendable {
    public let algorithm: String
    /// `SHA256:` followed by unpadded base64, the same as `ssh-keygen -l`.
    public let fingerprint: String

    public init(algorithm: String, fingerprint: String) {
        self.algorithm = algorithm
        self.fingerprint = fingerprint
    }
}

public enum FileSystemFailure: Hashable, Sendable {
    case notFound, permissionDenied, alreadyExists, notEmpty, notADirectory, noSpace, unsupported, other
}

/// Why a host link operation failed. The cases are what a caller decides on: `authenticationFailed`
/// and the host key cases need the user, the network cases are retried.
public enum HostLinkError: Error, Hashable, Sendable {
    case authenticationFailed(String)
    case hostKeyUnknown(HostKeyDescription)
    case hostKeyChanged(expected: String, presented: HostKeyDescription)
    /// DNS failed, the connection was refused, or no route.
    case networkUnreachable(String)
    /// An operation ran out of time, the connection may still be fine.
    case timedOut(String)
    /// The SOCKS5 proxy is unreachable, refused the credentials, or could not reach the host.
    case proxyFailure(String)
    /// The server refused to open a stream: no such socket, forwarding disabled, too many sessions.
    case channelRefused(String)
    /// The connection is gone. Whatever was on it has ended.
    case disconnected(String)
    case cancelled
    /// The stream was closed on this side.
    case closed
    case fileSystem(FileSystemFailure, path: String)
    /// The host's settings cannot work as they are, such as a missing key or secret.
    case configuration(String)
    /// The server did something unexpected, or a command failed.
    case protocolFailure(String)
}

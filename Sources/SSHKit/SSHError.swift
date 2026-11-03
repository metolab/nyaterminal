import Foundation

/// A server's host key, as presented during the handshake.
public struct SSHHostKey: Hashable, Sendable {
    public let host: String
    public let port: UInt16
    /// The negotiated algorithm, such as `ssh-ed25519`.
    public let algorithm: String
    /// `SHA256:` followed by unpadded base64, the same as `ssh-keygen -l`.
    public let fingerprint: String

    public init(host: String, port: UInt16, algorithm: String, fingerprint: String) {
        self.host = host
        self.port = port
        self.algorithm = algorithm
        self.fingerprint = fingerprint
    }
}

public enum SOCKS5Failure: Hashable, Sendable {
    case unreachable(String)
    case authenticationRequired
    case authenticationRejected
    /// RFC 1928 reply code from a CONNECT, such as 5 for connection refused.
    case connectRejected(code: UInt8)
    case malformedReply(String)
    case timedOut
}

public enum ChannelRefusal: Hashable, Sendable {
    case administrativelyProhibited
    case connectFailed
    case unknownChannelType
    case resourceShortage
    /// The server opened the channel but refused the exec or subsystem request.
    case requestDenied
    case other
}

public enum DisconnectReason: Hashable, Sendable {
    /// The peer closed the connection, or the socket failed.
    case peerClosed
    /// Nothing came back for the configured keepalive bound.
    case keepaliveTimeout
    /// The connection was closed on this side.
    case local
}

/// Everything `SSHKit` throws. The cases let a caller tell apart what it must react to differently.
public enum SSHError: Error, Hashable, Sendable {
    case networkUnreachable(String)
    case connectTimedOut(String)
    case proxyFailure(SOCKS5Failure)
    case hostKeyUnknown(SSHHostKey)
    case hostKeyChanged(expectedFingerprint: String, presented: SSHHostKey)
    case authenticationFailed(String)
    /// libssh2 could not use the private key at all: a malformed key or a wrong passphrase.
    case invalidPrivateKey(String)
    case channelRefused(ChannelRefusal, String)
    case disconnected(DisconnectReason, String)
    case cancelled
    /// The stream or client was closed on this side.
    case closed
    /// An operation ran out of time.
    case timedOut(String)
    /// The handshake failed, for instance because no algorithm is shared, or the peer misbehaved.
    case protocolFailure(code: Int32, String)
    case sftp(SFTPStatus, path: String)
}

/// A status from the SFTP server, for the path that was being worked on.
public enum SFTPStatus: Hashable, Sendable {
    case noSuchFile
    case permissionDenied
    case failure
    case badMessage
    case connectionLost
    case unsupported
    case invalidHandle
    case alreadyExists
    case noSpace
    case directoryNotEmpty
    case notADirectory
    case other(UInt)

    private static let byCode: [UInt: SFTPStatus] = [
        2: .noSuchFile, 10: .noSuchFile, 3: .permissionDenied, 12: .permissionDenied, 4: .failure,
        5: .badMessage, 6: .connectionLost, 7: .connectionLost, 8: .unsupported, 9: .invalidHandle,
        11: .alreadyExists, 14: .noSpace, 15: .noSpace, 18: .directoryNotEmpty, 19: .notADirectory
    ]

    init(rawCode: UInt) {
        self = Self.byCode[rawCode] ?? .other(rawCode)
    }
}

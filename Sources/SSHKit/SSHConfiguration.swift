import Foundation

/// Credentials for one connection attempt. They stay in memory only as long as this value lives,
/// and printing the value never reveals them.
public enum SSHAuthentication: Sendable, CustomStringConvertible {
    /// An OpenSSH or PEM private key, in memory. libssh2 derives the public half.
    case privateKey(pem: Data, passphrase: String?)
    /// Plain password. Falls back to keyboard-interactive if the server only offers that.
    case password(String)
    /// Answers the server's prompts. Runs on the connection's own thread and must not wait on anything.
    case keyboardInteractive(@Sendable (SSHAuthPrompts) -> [String])

    public var description: String {
        switch self {
        case .privateKey: "privateKey(<redacted>)"
        case .password: "password(<redacted>)"
        case .keyboardInteractive: "keyboardInteractive"
        }
    }
}

/// One round of keyboard-interactive prompts.
public struct SSHAuthPrompts: Sendable {
    public let name: String
    public let instruction: String
    public let prompts: [String]
}

/// When to probe a quiet connection, and how many unanswered probes mean it is dead.
public struct SSHKeepalive: Hashable, Sendable {
    public var interval: Duration
    public var maxMissed: Int

    /// No probes, and a silent peer is never detected.
    public static let off = SSHKeepalive(interval: .zero, maxMissed: 0)

    /// `interval` is at least 2 seconds, and `maxMissed` at least 1, so that a healthy peer always
    /// gets a probe and time to answer it before being declared dead.
    public init(interval: Duration, maxMissed: Int) {
        self.interval = interval == .zero ? .zero : max(interval, .seconds(2))
        self.maxMissed = interval == .zero ? 0 : max(1, maxMissed)
    }

    /// A silent peer is reported dead this long after the last bytes from it.
    public var detectionBound: Duration { interval * (maxMissed + 1) }

    public var isEnabled: Bool { interval > .zero }
}

/// Algorithm preference lists, strongest first. libssh2's defaults still offer legacy algorithms
/// and pick ECDSA host keys ahead of Ed25519, so these are always set explicitly.
public struct SSHAlgorithms: Hashable, Sendable {
    public var keyExchange: String
    public var hostKey: String
    public var cipher: String
    public var mac: String
    public var signature: String

    /// No SHA-1, CBC, DSA or group1. The strict KEX marker that closes Terrapin (CVE-2023-48795)
    /// is added by libssh2 whatever the list says.
    public static let modern = SSHAlgorithms(
        keyExchange: "curve25519-sha256,curve25519-sha256@libssh.org,ecdh-sha2-nistp256,ecdh-sha2-nistp384,"
            + "ecdh-sha2-nistp521,diffie-hellman-group18-sha512,diffie-hellman-group16-sha512,"
            + "diffie-hellman-group-exchange-sha256,diffie-hellman-group14-sha256",
        hostKey: "ssh-ed25519,ecdsa-sha2-nistp256,ecdsa-sha2-nistp384,ecdsa-sha2-nistp521,rsa-sha2-512,rsa-sha2-256",
        cipher: "chacha20-poly1305@openssh.com,aes256-gcm@openssh.com,aes128-gcm@openssh.com,"
            + "aes256-ctr,aes192-ctr,aes128-ctr",
        mac: "hmac-sha2-256-etm@openssh.com,hmac-sha2-512-etm@openssh.com,hmac-sha2-256,hmac-sha2-512",
        signature: "ssh-ed25519,ecdsa-sha2-nistp256,ecdsa-sha2-nistp384,ecdsa-sha2-nistp521,rsa-sha2-512,rsa-sha2-256"
    )

    public init(keyExchange: String, hostKey: String, cipher: String, mac: String, signature: String) {
        self.keyExchange = keyExchange
        self.hostKey = hostKey
        self.cipher = cipher
        self.mac = mac
        self.signature = signature
    }
}

/// What the handshake settled on.
public struct SSHNegotiatedAlgorithms: Hashable, Sendable {
    public let keyExchange: String
    public let hostKey: String
    public let cipherClientToServer: String
    public let cipherServerToClient: String
    public let macClientToServer: String
    public let macServerToClient: String
    public let compressionClientToServer: String
    public let compressionServerToClient: String
}

/// Decides whether a presented host key is acceptable. Throw `SSHError.hostKeyUnknown` or
/// `.hostKeyChanged` to refuse it. The connection does not authenticate until this returns.
public protocol SSHHostKeyVerifier: Sendable {
    func verify(_ key: SSHHostKey) async throws
}

/// Everything needed to open one connection.
public struct SSHConfiguration: Sendable {
    public var host: String
    public var port: UInt16
    public var user: String
    public var authentication: SSHAuthentication
    public var hostKeyVerifier: any SSHHostKeyVerifier
    public var dialer: any SocketDialer
    public var keepalive: SSHKeepalive
    public var compression: Bool
    public var algorithms: SSHAlgorithms
    /// Covers dialing, including any proxy.
    public var connectTimeout: Duration
    /// Covers the handshake, and then authentication again.
    public var handshakeTimeout: Duration
    /// Covers opening a channel or an SFTP session.
    public var channelOpenTimeout: Duration
    /// The receive window per channel. Memory held for a stalled reader is bounded by about this
    /// plus `inboundBufferLimit`.
    public var channelWindow: UInt32
    /// Bytes per stream decoded and waiting for its reader.
    public var inboundBufferLimit: Int

    public init(
        host: String,
        port: UInt16 = 22,
        user: String,
        authentication: SSHAuthentication,
        hostKeyVerifier: any SSHHostKeyVerifier,
        dialer: any SocketDialer = DirectDialer(),
        keepalive: SSHKeepalive = SSHKeepalive(interval: .seconds(15), maxMissed: 2),
        compression: Bool = false
    ) {
        self.host = host
        self.port = port
        self.user = user
        self.authentication = authentication
        self.hostKeyVerifier = hostKeyVerifier
        self.dialer = dialer
        self.keepalive = keepalive
        self.compression = compression
        self.algorithms = .modern
        self.connectTimeout = .seconds(15)
        self.handshakeTimeout = .seconds(20)
        self.channelOpenTimeout = .seconds(30)
        self.channelWindow = 1024 * 1024
        self.inboundBufferLimit = 256 * 1024
    }
}

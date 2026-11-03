import Darwin
import Foundation

/// Connects through a SOCKS5 proxy, with no authentication or username and password.
public struct Socks5Dialer: SocketDialer {
    public struct Credentials: Sendable, CustomStringConvertible {
        public let username: String
        public let password: String

        public init(username: String, password: String) {
            self.username = username
            self.password = password
        }

        public var description: String { "Credentials(\(username), <redacted>)" }
    }

    public var proxyHost: String
    public var proxyPort: UInt16
    public var credentials: Credentials?
    public var proxyDialer: DirectDialer

    public init(proxyHost: String, proxyPort: UInt16, credentials: Credentials? = nil) {
        self.proxyHost = proxyHost
        self.proxyPort = proxyPort
        self.credentials = credentials
        self.proxyDialer = DirectDialer()
    }

    public func dial(host: String, port: UInt16, timeout: Duration) async throws -> ConnectedSocket {
        let socket = try await dialProxy(timeout: timeout)
        guard let fd = socket.take() else { throw SSHError.proxyFailure(.unreachable("no socket")) }
        let credentials = credentials
        do {
            try await runBlockingDial { signal in
                let dialIO = DialIO(fd: fd, deadline: PollDeadline(after: timeout), signal: signal)
                try Socks5Handshake(dialIO: dialIO, credentials: credentials).run(host: host, port: port)
            }
        } catch {
            Darwin.close(fd)
            throw error
        }
        return ConnectedSocket(fd: fd)
    }

    private func dialProxy(timeout: Duration) async throws -> ConnectedSocket {
        do {
            return try await proxyDialer.dial(host: proxyHost, port: proxyPort, timeout: timeout)
        } catch SSHError.networkUnreachable(let message) {
            throw SSHError.proxyFailure(.unreachable(message))
        } catch SSHError.connectTimedOut {
            throw SSHError.proxyFailure(.timedOut)
        }
    }
}

private struct Socks5Handshake {
    let dialIO: DialIO
    let credentials: Socks5Dialer.Credentials?

    func run(host: String, port: UInt16) throws {
        do {
            try negotiate()
            try connect(host: host, port: port)
        } catch let failure as DialIO.Failure {
            throw Self.mapped(failure)
        }
    }

    private func negotiate() throws {
        try dialIO.writeAll(Socks5Codec.greeting(hasCredentials: credentials != nil))
        let choice = try dialIO.readExactly(2)
        guard choice[0] == Socks5Codec.version else {
            throw SSHError.proxyFailure(.malformedReply("not a SOCKS5 server"))
        }
        switch choice[1] {
        case Socks5Codec.methodNone:
            return
        case Socks5Codec.methodPassword:
            try authenticate()
        default:
            throw SSHError.proxyFailure(.authenticationRequired)
        }
    }

    private func authenticate() throws {
        guard let credentials else { throw SSHError.proxyFailure(.authenticationRequired) }
        try dialIO.writeAll(Socks5Codec.passwordRequest(username: credentials.username, password: credentials.password))
        let reply = try dialIO.readExactly(2)
        guard reply[1] == 0 else { throw SSHError.proxyFailure(.authenticationRejected) }
    }

    private func connect(host: String, port: UInt16) throws {
        try dialIO.writeAll(Socks5Codec.connectRequest(host: host, port: port))
        let header = try dialIO.readExactly(4)
        let remainder = try Socks5Codec.replyRemainder(header: header) { try dialIO.readExactly(1)[0] }
        _ = try dialIO.readExactly(remainder)
    }

    private static func mapped(_ failure: DialIO.Failure) -> SSHError {
        switch failure {
        case .timedOut: .proxyFailure(.timedOut)
        case .cancelled: .cancelled
        case .closed: .proxyFailure(.malformedReply("proxy closed the connection"))
        case .socket(let code): .proxyFailure(.unreachable(posixMessage(code)))
        }
    }
}

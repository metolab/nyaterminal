import HostLink
import SSHKit

extension HostLinkError {
    /// What a caller of the seam sees of a transport failure.
    init(ssh error: SSHError) {
        switch error {
        case .networkUnreachable(let message): self = .networkUnreachable(message)
        case .connectTimedOut(let message): self = .networkUnreachable("timed out: \(message)")
        case .proxyFailure(let failure): self = .proxyFailure(Self.describe(failure))
        case .channelRefused(_, let message): self = .channelRefused(message)
        case .disconnected(_, let message): self = .disconnected(message)
        case .cancelled: self = .cancelled
        case .closed: self = .closed
        case .timedOut(let message): self = .timedOut(message)
        case .sftp(let status, let path): self = .fileSystem(Self.fileFailure(status), path: path)
        default: self = Self.identityFailure(error)
        }
    }

    /// Failures about who is who, which need the user, and the rest.
    private static func identityFailure(_ error: SSHError) -> HostLinkError {
        switch error {
        case .hostKeyUnknown(let key):
            .hostKeyUnknown(describe(key))
        case .hostKeyChanged(let expected, let presented):
            .hostKeyChanged(expected: expected, presented: describe(presented))
        case .authenticationFailed(let message):
            .authenticationFailed(message)
        case .invalidPrivateKey(let message):
            .configuration("the private key cannot be used: \(message)")
        case .protocolFailure(_, let message):
            .protocolFailure(message)
        default:
            .protocolFailure("\(error)")
        }
    }

    /// Anything thrown below the seam, as the seam's error type.
    static func from(_ error: any Error) -> HostLinkError {
        switch error {
        case let error as HostLinkError: error
        case let error as SSHError: HostLinkError(ssh: error)
        case is CancellationError: .cancelled
        default: .protocolFailure("\(error)")
        }
    }

    private static func describe(_ key: SSHHostKey) -> HostKeyDescription {
        HostKeyDescription(algorithm: key.algorithm, fingerprint: key.fingerprint)
    }

    private static func describe(_ failure: SOCKS5Failure) -> String {
        switch failure {
        case .unreachable(let message): "the proxy is unreachable: \(message)"
        case .authenticationRequired: "the proxy requires credentials"
        case .authenticationRejected: "the proxy rejected the credentials"
        case .connectRejected(let code): "the proxy could not reach the host, reply code \(code)"
        case .malformedReply(let message): "bad reply from the proxy: \(message)"
        case .timedOut: "the proxy timed out"
        }
    }

    private static func fileFailure(_ status: SFTPStatus) -> FileSystemFailure {
        switch status {
        case .noSuchFile: .notFound
        case .permissionDenied: .permissionDenied
        case .alreadyExists: .alreadyExists
        case .directoryNotEmpty: .notEmpty
        case .notADirectory: .notADirectory
        case .noSpace: .noSpace
        case .unsupported: .unsupported
        default: .other
        }
    }
}

/// Runs `body`, and rethrows anything as `HostLinkError`.
func mappingErrors<Value>(_ body: () async throws -> Value) async throws(HostLinkError) -> Value {
    do {
        return try await body()
    } catch {
        throw HostLinkError.from(error)
    }
}

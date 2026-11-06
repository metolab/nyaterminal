import Foundation
import HerdrClient
import HostLink

/// Turns what went wrong into what the machine's state should say.
enum FailureClassifier {
    static func classify(_ error: any Error) -> MachineFailure {
        switch error {
        case let failure as MachineFailure: failure
        case let error as HerdrError: classify(herdr: error)
        case let error as HostLinkError: classify(link: error)
        case is CancellationError: .disconnected("cancelled")
        default: .protocolError("\(error)")
        }
    }

    private static func classify(herdr error: HerdrError) -> MachineFailure {
        switch error {
        case .server(let code, let message): .serverError(code: code, message: message)
        case .malformed(let detail): .protocolError(detail)
        case .responseTooLarge(let limit): .protocolError("a record went over \(limit) bytes")
        case .connectionClosed(let detail): .disconnected(detail)
        case .timedOut(let detail): .timedOut(detail)
        case .link(let error): classify(link: error)
        case .unsupported(let detail): .incompatible(detail)
        case .invalidEndpoint(let detail): .configuration(detail)
        case .cancelled: .disconnected("cancelled")
        }
    }

    private static func classify(link error: HostLinkError) -> MachineFailure {
        switch error {
        case .hostKeyUnknown(let key): .hostKeyUnknown(key)
        case .hostKeyChanged(let expected, let presented): .hostKeyChanged(expected: expected, presented: presented)
        case .authenticationFailed(let detail): .authenticationFailed(detail)
        case .configuration(let detail): .configuration(detail)
        default: classify(transient: error)
        }
    }

    private static func classify(transient error: HostLinkError) -> MachineFailure {
        switch error {
        case .networkUnreachable(let detail): .network(detail)
        case .proxyFailure(let detail): .proxy(detail)
        case .timedOut(let detail): .timedOut(detail)
        case .channelRefused(let detail): .socketUnavailable(detail)
        case .disconnected(let detail): .disconnected(detail)
        case .cancelled: .disconnected("cancelled")
        case .closed: .disconnected("closed")
        case .fileSystem(_, let path): .protocolError(path)
        case .protocolFailure(let detail): .protocolError(detail)
        default: .protocolError("\(error)")
        }
    }
}

extension MachineFailure: Error {}

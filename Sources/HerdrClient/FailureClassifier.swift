import Foundation
import HostLink
import TerminalBackend

/// Turns what went wrong with herdr into what the machine's state should say.
enum FailureClassifier {
    static func classify(_ error: any Error) -> MachineFailure {
        switch error {
        case let failure as MachineFailure: failure
        case let error as HerdrError: classify(herdr: error)
        case let error as HostLinkError: MachineFailure.from(link: error)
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
        case .link(let error): MachineFailure.from(link: error)
        case .unsupported(let detail): .incompatible(detail)
        case .invalidEndpoint(let detail): .configuration(detail)
        case .cancelled: .disconnected("cancelled")
        }
    }
}

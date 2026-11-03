import Foundation
import HerdrClient
import HostLink
import MachineRuntime

/// How one attach ended.
enum TerminalEnd: Hashable, Sendable {
    case closed(TerminalCloseReason)
    /// The process or channel ended with no `terminal.closed`.
    case endOfStream(detail: String)
    case link(HostLinkError)
    /// A line past its bound, or a stream that cannot go on for some other reason of its own.
    case protocolError(String)
    /// Part of the picture was lost, and a new attach gets a full frame.
    case gap
    case machineNotConnected
    case herdrMissing
    case cancelled

    static func from(_ error: any Error) -> TerminalEnd {
        switch error {
        case MachineCommandError.notConnected: return .machineNotConnected
        case MachineCommandError.herdrBinaryMissing: return .herdrMissing
        case is CancellationError: return .cancelled
        case let herdr as HerdrError: return from(herdr: herdr)
        case let link as HostLinkError: return from(herdr: .link(link))
        // `FleetError.noSuchMachine` and `.notApplicable` land here, and mean the same to a terminal.
        default: return .machineNotConnected
        }
    }

    private static func from(herdr: HerdrError) -> TerminalEnd {
        switch herdr {
        case .link(.cancelled), .cancelled: return .cancelled
        case .link(let link): return .link(link)
        case .responseTooLarge(let limit): return .protocolError("a record went past \(limit) bytes")
        case .malformed(let text), .timedOut(let text), .unsupported(let text), .invalidEndpoint(let text):
            return .protocolError(text)
        case .connectionClosed(let detail): return .endOfStream(detail: detail)
        case .server(let code, let message): return .protocolError("\(code): \(message)")
        }
    }
}

/// What to do after an attach ended.
enum ReattachDecision: Hashable, Sendable {
    case retry(after: Duration, status: TerminalPaneStatus)
    /// Nothing can work until the machine has been away and come back. No timer: these paths must not spin.
    case waitForMachine(TerminalPaneStatus)
    /// Stays like this until a person says otherwise.
    case hold(TerminalPaneStatus)
}

/// The reconnect rules, all in one table. The two that matter most: a lost terminal is never fought over, and a pane
/// or server that is gone is never polled.
struct ReattachPolicy {
    let limits: TerminalLimits

    /// - Parameter attempt: how many attaches in a row have ended with no frame, this one included.
    func decide(_ end: TerminalEnd, attempt: Int, machineOnline: Bool) -> ReattachDecision {
        switch end {
        case .closed(let reason):
            return decide(reason, attempt: attempt, machineOnline: machineOnline)
        case .machineNotConnected, .cancelled:
            return .waitForMachine(.offline)
        case .herdrMissing:
            return .hold(.failed(L10n.text("failure.herdrMissing")))
        case .gap:
            return .retry(after: .zero, status: .reconnecting(attempt: attempt))
        case .link(.channelRefused(let detail)):
            return transient(detail, attempt: attempt, machineOnline: machineOnline, waiting: .waitingForSlot)
        case .link(let error):
            return linkFailure(error, attempt: attempt, machineOnline: machineOnline)
        case .protocolError(let text), .endOfStream(let text):
            return transient(text, attempt: attempt, machineOnline: machineOnline)
        }
    }

    private func decide(_ reason: TerminalCloseReason, attempt: Int, machineOnline: Bool) -> ReattachDecision {
        switch reason {
        case .takenOver, .alreadyControlled:
            return .hold(.takenOver)
        case .targetNotFound, .terminalNotFound:
            return .hold(.paneClosed)
        case .terminalExited:
            return .hold(.processExited)
        case .serverShuttingDown:
            return .waitForMachine(.serverStopped)
        case .detached:
            return transient("detached", attempt: attempt, machineOnline: machineOnline)
        case .other(let text):
            return transient(text, attempt: attempt, machineOnline: machineOnline)
        }
    }

    private func linkFailure(_ error: HostLinkError, attempt: Int, machineOnline: Bool) -> ReattachDecision {
        switch error {
        case .authenticationFailed, .hostKeyUnknown, .hostKeyChanged, .configuration:
            // The runtime sees the same thing and puts the machine in `attention`. A person answers there.
            return .waitForMachine(.offline)
        default:
            return transient("\(error)", attempt: attempt, machineOnline: machineOnline)
        }
    }

    private func transient(
        _ detail: String, attempt: Int, machineOnline: Bool, waiting: TerminalPaneStatus? = nil
    ) -> ReattachDecision {
        guard machineOnline else { return .waitForMachine(.offline) }
        guard attempt < limits.maxReattachAttempts else {
            return .hold(.failed(detail.isEmpty ? L10n.text("failure.gaveUp") : detail))
        }
        return .retry(after: limits.backoff.delay(attempt: attempt), status: waiting ?? .reconnecting(attempt: attempt))
    }
}

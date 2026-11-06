import Foundation
import HostLink

/// Why a machine is not online. Decides what the UI says, and whether it retries by itself.
public enum MachineFailure: Hashable, Sendable {
    case hostKeyUnknown(HostKeyDescription)
    case hostKeyChanged(expected: String, presented: HostKeyDescription)
    case authenticationFailed(String)
    /// A missing key or secret: the host's settings cannot work as they are.
    case configuration(String)
    /// No program of the backend was found on the machine.
    case backendMissing
    case backendTooOld(found: String, minimum: String)
    /// The server does something this client cannot work with.
    case incompatible(String)
    /// The backend is installed, and nothing answers where this session's server listens.
    case serverNotRunning
    /// The server's socket is there, the link refuses to reach it, and the backend has no other way in.
    case socketUnavailable(String)
    case network(String)
    case proxy(String)
    case timedOut(String)
    case disconnected(String)
    case serverError(code: String, message: String)
    case protocolError(String)

    /// SSH itself cannot log in, so nothing else on this machine can either, whatever it is that wants to.
    public var blocksLogin: Bool {
        switch self {
        case .hostKeyUnknown, .hostKeyChanged, .authenticationFailed, .configuration: true
        default: false
        }
    }

    /// True if trying again cannot help until a person does something.
    public var needsPerson: Bool {
        switch self {
        case .hostKeyUnknown, .hostKeyChanged, .authenticationFailed, .configuration,
             .backendMissing, .backendTooOld, .incompatible:
            true
        case .serverNotRunning, .socketUnavailable, .network, .proxy, .timedOut, .disconnected,
             .serverError, .protocolError:
            false
        }
    }
}

extension MachineFailure: Error {}

extension MachineFailure {
    /// What a link's own failure means for the machine. A backend classifies its errors, and hands the link's here.
    public static func from(link error: HostLinkError) -> MachineFailure {
        switch error {
        case .hostKeyUnknown(let key): .hostKeyUnknown(key)
        case .hostKeyChanged(let expected, let presented): .hostKeyChanged(expected: expected, presented: presented)
        case .authenticationFailed(let detail): .authenticationFailed(detail)
        case .configuration(let detail): .configuration(detail)
        default: from(transient: error)
        }
    }

    private static func from(transient error: HostLinkError) -> MachineFailure {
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

public enum MachineCommandError: Error, Hashable, Sendable {
    case notConnected
    /// Not something this state allows.
    case notApplicable
    /// The server answers, and no binary was found to start terminals with.
    case backendBinaryMissing
    /// A host key or a login stands in the way, which only a person can do something about.
    case needsPerson
    /// The handoff did not say it was done. What it said instead.
    case handoffFailed(String)
    /// The update ended with a failure. What it said.
    case updateFailed(String)
}

/// An error from a backend that has something to say to a person: the server's own words, or that it gave up waiting. Anything else
/// is shown as it describes itself.
public protocol BackendErrorDescribing: Error {
    /// What the server said went wrong, to show as it is.
    var serverMessage: String? { get }
    /// It gave up waiting for an answer.
    var isTimeout: Bool { get }
}

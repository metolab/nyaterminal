import Domain
import Foundation
import HostLink

/// What a connection failure means, in the user's language. The server's or library's own words stay
/// as a detail, since those are what a person debugging this needs.
public struct ConnectionFailureText: Hashable, Sendable {
    public let summary: String
    public let advice: String?
    public let detail: String?

    private init(_ summary: String, advice: String? = nil, detail: String? = nil) {
        self.summary = summary
        self.advice = advice
        self.detail = detail
    }

    public init(_ error: HostLinkError) {
        switch error {
        case .authenticationFailed(let detail):
            self.init(L10n.text("failure.auth"), advice: L10n.text("failure.auth.advice"), detail: detail)
        case .hostKeyUnknown:
            self.init(L10n.text("failure.hostKeyUnknown"), advice: L10n.text("failure.hostKeyUnknown.advice"))
        case .hostKeyChanged:
            self.init(L10n.text("failure.hostKeyChanged"), advice: L10n.text("failure.hostKeyChanged.advice"))
        case .networkUnreachable(let detail):
            self.init(L10n.text("failure.network"), advice: L10n.text("failure.network.advice"), detail: detail)
        case .timedOut(let detail):
            self.init(L10n.text("failure.timeout"), advice: L10n.text("failure.network.advice"), detail: detail)
        case .proxyFailure(let detail):
            self.init(L10n.text("failure.proxy"), advice: L10n.text("failure.proxy.advice"), detail: detail)
        case .configuration(let detail):
            self.init(
                L10n.text("failure.configuration"), advice: L10n.text("failure.configuration.advice"), detail: detail
            )
        default:
            self = Self.sessionFailure(error)
        }
    }

    private static func sessionFailure(_ error: HostLinkError) -> ConnectionFailureText {
        switch error {
        case .channelRefused(let detail):
            ConnectionFailureText(
                L10n.text("failure.channel"), advice: L10n.text("failure.channel.advice"), detail: detail
            )
        case .disconnected(let detail):
            ConnectionFailureText(L10n.text("failure.disconnected"), detail: detail)
        case .protocolFailure(let detail):
            ConnectionFailureText(L10n.text("failure.protocol"), detail: detail)
        case .fileSystem(_, let path):
            ConnectionFailureText(L10n.text("failure.protocol"), detail: path)
        case .cancelled, .closed:
            ConnectionFailureText(L10n.text("failure.cancelled"))
        default:
            ConnectionFailureText(L10n.text("failure.protocol"))
        }
    }
}

extension ConnectionStage {
    var title: String {
        switch self {
        case .dial: L10n.text("stage.dial")
        case .handshake: L10n.text("stage.handshake")
        case .hostKey: L10n.text("stage.hostKey")
        case .authenticate: L10n.text("stage.authenticate")
        case .openSession: L10n.text("stage.openSession")
        case .locateHerdr: L10n.text("stage.locateHerdr")
        }
    }
}

extension HostFieldIssue {
    var message: String {
        switch self {
        case .required: return L10n.text("issue.required")
        case .duplicateName: return L10n.text("issue.duplicateName")
        case .tooLong(let limit):
            let limitText = String(limit)
            return L10n.text("issue.tooLong \(limitText)")
        case .invalidAddress: return L10n.text("issue.invalidAddress")
        case .invalidPort: return L10n.text("issue.invalidPort")
        case .invalidUser: return L10n.text("issue.invalidUser")
        case .keyMissing: return L10n.text("issue.keyMissing")
        case .invalidSession: return L10n.text("issue.invalidSession")
        case .passwordNeedsUser: return L10n.text("issue.passwordNeedsUser")
        case .notAbsolutePath: return L10n.text("issue.notAbsolutePath")
        case .outOfRange(let low, let high):
            let lowText = String(low)
            let highText = String(high)
            return L10n.text("issue.outOfRange \(lowText) \(highText)")
        }
    }
}

extension Domain.Host {
    /// `user@address`, with the port if it is not the default, as a row's subtitle.
    var connectionSummary: String {
        if isLocal { return L10n.text("row.local.summary") }
        let target = address.contains(":") ? "[\(address)]" : address
        return port == 22 ? "\(user)@\(target)" : "\(user)@\(target):\(port)"
    }
}

/// A failure the UI shows until dismissed.
public struct HostsAlert: Hashable, Identifiable, Sendable {
    public let title: String
    public let message: String

    public var id: String { title + message }
}

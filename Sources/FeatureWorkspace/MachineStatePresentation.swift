import DesignSystem
import Domain
import Foundation
import HostLink
import MachineRuntime
import SwiftUI
import TerminalBackend

/// What a failure means, in the user's language. The machine's own words stay as a detail.
struct MachineFailureText: Hashable {
    let summary: String
    let advice: String?
    let detail: String?

    init(_ failure: MachineFailure) {
        switch failure {
        case .hostKeyUnknown, .hostKeyChanged, .authenticationFailed, .configuration:
            self = Self.identity(failure)
        case .backendMissing, .backendTooOld, .incompatible, .serverNotRunning, .socketUnavailable:
            self = Self.herdr(failure)
        default:
            self = Self.transient(failure)
        }
    }

    private init(_ summary: String, advice: String? = nil, detail: String? = nil) {
        self.summary = summary
        self.advice = advice
        self.detail = detail?.isEmpty == true ? nil : detail
    }

    private static func identity(_ failure: MachineFailure) -> MachineFailureText {
        switch failure {
        case .hostKeyUnknown(let key):
            MachineFailureText(
                L10n.text("failure.hostKeyUnknown"), advice: L10n.text("failure.hostKey.advice"),
                detail: key.fingerprint
            )
        case .hostKeyChanged(_, let presented):
            MachineFailureText(
                L10n.text("failure.hostKeyChanged"), advice: L10n.text("failure.hostKey.advice"),
                detail: presented.fingerprint
            )
        case .authenticationFailed(let detail):
            MachineFailureText(L10n.text("failure.auth"), advice: L10n.text("failure.settings.advice"), detail: detail)
        case .configuration(let detail):
            MachineFailureText(
                L10n.text("failure.configuration"), advice: L10n.text("failure.settings.advice"), detail: detail
            )
        default:
            MachineFailureText(L10n.text("failure.protocol"))
        }
    }

    private static func herdr(_ failure: MachineFailure) -> MachineFailureText {
        switch failure {
        case .backendMissing:
            return MachineFailureText(
                L10n.text("failure.herdrMissing"), advice: L10n.text("failure.herdrMissing.advice")
            )
        case .backendTooOld(let found, let minimum):
            return MachineFailureText(
                L10n.text("failure.herdrTooOld \(found) \(minimum)"), advice: L10n.text("failure.herdrTooOld.advice")
            )
        case .incompatible(let detail):
            return MachineFailureText(L10n.text("failure.incompatible"), detail: detail)
        case .serverNotRunning:
            return MachineFailureText(
                L10n.text("failure.serverNotRunning"), advice: L10n.text("failure.serverNotRunning.advice")
            )
        case .socketUnavailable(let detail):
            return MachineFailureText(
                L10n.text("failure.socket"), advice: L10n.text("failure.socket.advice"), detail: detail
            )
        default:
            return MachineFailureText(L10n.text("failure.protocol"))
        }
    }

    private static func transient(_ failure: MachineFailure) -> MachineFailureText {
        switch failure {
        case .network(let detail): MachineFailureText(L10n.text("failure.network"), detail: detail)
        case .proxy(let detail): MachineFailureText(L10n.text("failure.proxy"), detail: detail)
        case .timedOut(let detail): MachineFailureText(L10n.text("failure.timeout"), detail: detail)
        case .disconnected(let detail): MachineFailureText(L10n.text("failure.disconnected"), detail: detail)
        case .serverError(let code, let message):
            MachineFailureText(L10n.text("failure.protocol"), detail: "\(code): \(message)")
        case .protocolError(let detail): MachineFailureText(L10n.text("failure.protocol"), detail: detail)
        default: MachineFailureText(L10n.text("failure.protocol"))
        }
    }
}

extension MachineSnapshot {
    /// One line, for a row. Says as much as fits.
    var stateLine: String {
        switch connection {
        case .offline: return L10n.text("state.offline")
        case .connecting: return L10n.text("state.connecting")
        case .syncing: return L10n.text("state.syncing")
        case .online:
            return refreshIsFailing ? L10n.text("state.refreshing") : L10n.text("state.online")
        case .backoff(let info): return MachineFailureText(info.failure).summary
        case .attention(let failure): return MachineFailureText(failure).summary
        }
    }

    /// For identifiers in tests, which should not depend on the language.
    var stateIdentifier: String {
        switch connection {
        case .offline: "offline"
        case .connecting: "connecting"
        case .syncing: "syncing"
        case .online: "online"
        case .backoff: "backoff"
        case .attention: "attention"
        }
    }
}

extension AgentStatus {
    var title: String {
        switch self {
        case .idle: L10n.text("agent.idle")
        case .working: L10n.text("agent.working")
        case .blocked: L10n.text("agent.blocked")
        case .done: L10n.text("agent.done")
        case .unknown: L10n.text("agent.unknown")
        }
    }
}

/// The colour of a state, everywhere one is shown: herdr's choice in the system's own colours, green idle, orange working, red
/// waiting, teal done.
extension AgentStatus {
    var color: Color {
        switch self {
        case .idle: .green
        case .working: .orange
        case .blocked: .red
        case .done: .teal
        case .unknown: .secondary
        }
    }
}

/// An agent's state at a glance. It is decoration: rows put the meaning in their accessibility value.
struct AgentStatusGlyph: View {
    let status: AgentStatus

    var body: some View {
        Group {
            switch status {
            case .working: ProgressView().controlSize(.mini)
            case .blocked: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(status.color)
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(status.color)
            case .idle: Image(systemName: "circle").foregroundStyle(Palette.inactive.opacity(0.5))
            case .unknown: Color.clear.frame(width: 0)
            }
        }
        .font(Typeface.caption)
        .accessibilityHidden(true)
    }
}

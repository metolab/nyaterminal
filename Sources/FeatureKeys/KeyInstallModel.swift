import Domain
import Foundation
import HostLink
import Observation
import Vault

/// The install sheet: pick a host, say how to log in, and add the key to its `authorized_keys`.
@MainActor
@Observable
public final class KeyInstallModel: Identifiable {
    public enum CredentialKind: String, CaseIterable, Hashable, Sendable {
        case hostSettings, otherKey, oneTimePassword
    }

    public enum Status: Hashable, Sendable {
        case idle, working
        case succeeded(KeyInstallOutcome)
        case failed(HostLinkError)
    }

    public struct Decision: Hashable, Identifiable, Sendable {
        public let host: String
        public let port: UInt16
        public let presented: HostKeyDescription
        /// Set when it differs from the fingerprint on record.
        public let expectedFingerprint: String?

        public var id: String { presented.fingerprint }
        public var target: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
    }

    public nonisolated let id = UUID()
    public let key: KeyMetadata
    public var hostID: MachineID?
    public var credentialKind = CredentialKind.hostSettings
    public var otherKeyID: UUID?
    /// Cleared after each attempt that is not waiting on a host key. Never stored.
    public var oneTimePassword = ""
    public private(set) var status = Status.idle
    public var decision: Decision?
    public private(set) var missingInput = false
    @ObservationIgnored private weak var keys: KeysModel?

    init(key: KeyMetadata, keys: KeysModel) {
        self.key = key
        self.keys = keys
        hostID = keys.hosts.first?.id
    }

    public var hosts: [Domain.Host] { keys?.hosts ?? [] }
    /// Keys that could log in: any other than the one being installed.
    public var otherKeys: [KeyMetadata] { (keys?.keys ?? []).filter { $0.id != key.id } }
    public var isWorking: Bool { status == .working }

    private var host: Domain.Host? { hosts.first { $0.id == hostID } }

    private func credential() -> KeyInstallCredential? {
        switch credentialKind {
        case .hostSettings:
            return .hostSettings
        case .otherKey:
            return otherKeyID.map(KeyInstallCredential.key)
        case .oneTimePassword:
            return oneTimePassword.isEmpty ? nil : .oneTimePassword(oneTimePassword)
        }
    }

    public func install() async {
        guard !isWorking, let installer = keys?.dependencies.installer else { return }
        guard let host, let credential = credential() else {
            missingInput = true
            return
        }
        missingInput = false
        status = .working
        decision = nil
        do {
            let outcome = try await installer.install(
                publicKeyLine: key.publicKeyLine, on: host, using: credential
            )
            status = .succeeded(outcome)
            oneTimePassword = ""
        } catch {
            handle((error as? HostLinkError) ?? .protocolFailure(String(describing: error)), host: host)
        }
    }

    private func handle(_ error: HostLinkError, host: Domain.Host) {
        status = .failed(error)
        switch error {
        case .hostKeyUnknown(let presented):
            decision = Decision(host: host.address, port: host.port, presented: presented, expectedFingerprint: nil)
        case .hostKeyChanged(let expected, let presented):
            decision = Decision(
                host: host.address, port: host.port, presented: presented, expectedFingerprint: expected
            )
        default:
            oneTimePassword = ""
        }
    }

    /// The user accepted the key in `decision`: remember it, and try again.
    public func acceptDecision() async {
        guard let decision, let knownHosts = keys?.dependencies.knownHosts else { return }
        self.decision = nil
        do {
            try await knownHosts.trust(KnownHost(
                host: decision.host, port: decision.port,
                algorithm: decision.presented.algorithm, fingerprint: decision.presented.fingerprint
            ))
            await install()
        } catch {
            status = .failed(.protocolFailure(String(describing: error)))
        }
    }

    public func rejectDecision() {
        decision = nil
        oneTimePassword = ""
    }

    public func close() {
        oneTimePassword = ""
        keys?.installForm = nil
    }
}

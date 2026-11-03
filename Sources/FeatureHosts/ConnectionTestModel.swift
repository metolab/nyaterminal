import DesignSystem
import Domain
import Foundation
import HostLink
import Observation
import Vault

/// Runs a connection probe. The app wires this to `ConnectionProbe` over SSH, tests to a fake.
public protocol HostConnectionTesting: Sendable {
    /// Ends with `.finished` or `.failed`, or without either if the iteration is cancelled.
    func probe(host: Domain.Host, temporarySecrets: [String: Data]) -> AsyncStream<ConnectionProbeEvent>
}

/// A server key the user must decide on before the connection can go on.
public struct HostKeyDecision: Hashable, Identifiable, Sendable {
    public enum Kind: Hashable, Sendable {
        case firstConnection
        case changed(expectedFingerprint: String)
    }

    public let kind: Kind
    public let host: String
    public let port: UInt16
    public let presented: HostKeyDescription

    public var id: String { "\(host):\(port) \(presented.fingerprint)" }
    public var target: String { Self.target(host: host, port: port) }

    static func target(host: String, port: UInt16) -> String {
        host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }
}

/// One stage's line in the test's list.
public struct ConnectionStageState: Hashable, Identifiable, Sendable {
    public let stage: ConnectionStage
    public var status: StepStatus
    public var detail: String?

    public var id: ConnectionStage { stage }
}

/// One connection test: where each stage stands, and any decision it is waiting for.
@MainActor
@Observable
public final class ConnectionTestModel {
    public enum Outcome: Hashable, Sendable {
        case idle
        case running
        case passed(ConnectionProbeReport)
        case failed(HostLinkError)
    }

    public private(set) var stages = ConnectionTestModel.pendingStages()
    public private(set) var outcome = Outcome.idle
    @ObservationIgnored var onPassed: (@MainActor () -> Void)?
    /// Set while a host key waits for the user. Accepting it runs the test again.
    public var decision: HostKeyDecision?
    /// A failure of the store while trusting a key.
    public private(set) var trustFailure: String?

    @ObservationIgnored private let tester: any HostConnectionTesting
    @ObservationIgnored private let knownHosts: KnownHostsStore
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var lastSubject: (host: Domain.Host, secrets: [String: Data])?

    public init(tester: any HostConnectionTesting, knownHosts: KnownHostsStore) {
        self.tester = tester
        self.knownHosts = knownHosts
    }

    public var isRunning: Bool { outcome == .running }

    private static func pendingStages(for host: Domain.Host? = nil) -> [ConnectionStageState] {
        (host?.isLocal == true ? ConnectionStage.local : ConnectionStage.allCases).map {
            ConnectionStageState(stage: $0, status: .pending, detail: nil)
        }
    }

    /// Starts over with these settings. A test already running is cancelled.
    public func start(host: Domain.Host, temporarySecrets: [String: Data] = [:]) {
        task?.cancel()
        lastSubject = (host, temporarySecrets)
        stages = Self.pendingStages(for: host)
        outcome = .running
        decision = nil
        trustFailure = nil
        let stream = tester.probe(host: host, temporarySecrets: temporarySecrets)
        task = Task { [weak self] in
            for await event in stream {
                guard let self, !Task.isCancelled else { return }
                self.apply(event, host: host)
            }
        }
    }

    public func cancel() {
        task?.cancel()
        task = nil
        if isRunning { reset() }
    }

    public func reset() {
        stages = Self.pendingStages()
        outcome = .idle
        decision = nil
    }

    /// Waits until the running test has ended.
    public func waitUntilFinished() async {
        await task?.value
    }

    /// The user accepted the key in `decision`: remember it, and try again.
    public func acceptDecision() async {
        guard let decision, let subject = lastSubject else { return }
        self.decision = nil
        do {
            try await knownHosts.trust(KnownHost(
                host: decision.host, port: decision.port,
                algorithm: decision.presented.algorithm, fingerprint: decision.presented.fingerprint
            ))
            start(host: subject.host, temporarySecrets: subject.secrets)
        } catch {
            trustFailure = String(describing: error)
        }
    }

    /// The user refused the key. Nothing is stored, and the test stays failed.
    public func rejectDecision() {
        decision = nil
    }

    private func apply(_ event: ConnectionProbeEvent, host: Domain.Host) {
        switch event {
        case .started(let stage):
            passStagesBefore(stage)
            setStage(stage, status: .running, detail: nil)
        case .finished(let report):
            finish(report)
        case .failed(let error):
            fail(error, host: host)
        }
    }

    private func passStagesBefore(_ stage: ConnectionStage) {
        for index in stages.indices where stages[index].status == .running && stages[index].stage != stage {
            stages[index].status = .passed
        }
        // A stage may be skipped over when a probe reports coarsely. It still passed.
        guard let position = stages.firstIndex(where: { $0.stage == stage }) else { return }
        for index in stages.indices where index < position && stages[index].status == .pending {
            stages[index].status = .passed
        }
    }

    private func setStage(_ stage: ConnectionStage, status: StepStatus, detail: String?) {
        guard let index = stages.firstIndex(where: { $0.stage == stage }) else { return }
        stages[index].status = status
        stages[index].detail = detail
    }

    private func finish(_ report: ConnectionProbeReport) {
        passStagesBefore(.locateHerdr)
        if let path = report.herdrPath {
            let found = [report.herdrVersion, path].compactMap { $0 }.joined(separator: " · ")
            setStage(.locateHerdr, status: .passed, detail: found)
        } else {
            setStage(.locateHerdr, status: .warning, detail: L10n.text("test.herdr.notFound"))
        }
        outcome = .passed(report)
        onPassed?()
    }

    private func fail(_ error: HostLinkError, host: Domain.Host) {
        if case .cancelled = error { reset(); return }
        for index in stages.indices {
            if stages[index].status == .running {
                stages[index].status = .failed
                stages[index].detail = ConnectionFailureText(error).summary
            } else if stages[index].status == .pending {
                stages[index].status = .skipped
            }
        }
        // A failure before anything was reported belongs to the first stage.
        if !stages.contains(where: { $0.status == .failed }) {
            stages[0].status = .failed
            stages[0].detail = ConnectionFailureText(error).summary
        }
        outcome = .failed(error)
        decision = Self.decision(for: error, host: host)
    }

    private static func decision(for error: HostLinkError, host: Domain.Host) -> HostKeyDecision? {
        switch error {
        case .hostKeyUnknown(let presented):
            HostKeyDecision(kind: .firstConnection, host: host.address, port: host.port, presented: presented)
        case .hostKeyChanged(let expected, let presented):
            HostKeyDecision(
                kind: .changed(expectedFingerprint: expected), host: host.address, port: host.port, presented: presented
            )
        default:
            nil
        }
    }
}

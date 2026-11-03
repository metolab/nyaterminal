import DesignSystem
import Domain
import FeatureHosts
import Foundation
import HostLink
import Testing
import Vault

@Suite(.timeLimit(.minutes(1))) @MainActor struct ConnectionTestModelTests {
    private let host = Domain.Host(name: "box", address: "box.example", port: 2222, user: "me", auth: .password(secretID: "s"))
    private let presented = HostKeyDescription(algorithm: "ssh-ed25519", fingerprint: "SHA256:new")
    private let report = ConnectionProbeReport(home: "/home/me", herdrPath: "/bin/herdr", herdrVersion: "herdr 0.9.0")
    private let store = KnownHostsStore(store: InMemorySecretStore())

    private func run(
        _ scripts: [[ConnectionProbeEvent]], secrets: [String: Data] = [:]
    ) async -> (ConnectionTestModel, ScriptedTester) {
        let tester = ScriptedTester(scripts)
        let model = ConnectionTestModel(tester: tester, knownHosts: store)
        model.start(host: host, temporarySecrets: secrets)
        await model.waitUntilFinished()
        return (model, tester)
    }

    private func status(_ model: ConnectionTestModel, _ stage: ConnectionStage) -> StepStatus? {
        model.stages.first { $0.stage == stage }?.status
    }

    @Test func allStagesPassInOrder() async {
        let (model, _) = await run([ConnectionProbeEvent.upTo(.locateHerdr) + [.finished(report)]])
        #expect(model.stages.map(\.status) == Array(repeating: .passed, count: ConnectionStage.allCases.count))
        #expect(model.outcome == .passed(report))
        #expect(model.stages.last?.detail?.contains("0.9.0") == true)
        #expect(model.decision == nil)
    }

    @Test func aMissingHerdrIsAWarningAndStillPasses() async {
        let found = ConnectionProbeReport(home: "/h", herdrPath: nil, herdrVersion: nil)
        let (model, _) = await run([ConnectionProbeEvent.upTo(.locateHerdr) + [.finished(found)]])
        #expect(status(model, .locateHerdr) == .warning)
        #expect(model.outcome == .passed(found))
    }

    @Test func aFailureMarksItsStageAndSkipsTheRest() async {
        let error = HostLinkError.authenticationFailed("publickey denied")
        let (model, _) = await run([ConnectionProbeEvent.upTo(.authenticate) + [.failed(error)]])
        #expect(status(model, .hostKey) == .passed)
        #expect(status(model, .authenticate) == .failed)
        #expect(status(model, .openSession) == .skipped)
        #expect(model.outcome == .failed(error))
    }

    @Test func aFailureBeforeAnyStageLandsOnTheFirst() async {
        let error = HostLinkError.configuration("no key")
        let (model, _) = await run([[.failed(error)]])
        #expect(status(model, .dial) == .failed)
    }

    @Test func anUnknownKeyAsksThenTrustsAndRunsAgain() async throws {
        let (model, tester) = await run([
            ConnectionProbeEvent.upTo(.hostKey) + [.failed(.hostKeyUnknown(presented))],
            ConnectionProbeEvent.upTo(.locateHerdr) + [.finished(report)],
        ], secrets: ["s": Data("typed".utf8)])
        let decision = try #require(model.decision)
        #expect(decision.kind == .firstConnection)
        #expect(decision.target == "box.example:2222")
        #expect(try await store.record(host: "box.example", port: 2222) == nil)

        await model.acceptDecision()
        await model.waitUntilFinished()
        #expect(model.outcome == .passed(report))
        let record = try #require(try await store.record(host: "box.example", port: 2222))
        #expect(record.fingerprint == "SHA256:new")
        #expect(record.algorithm == "ssh-ed25519")
        #expect(await tester.calls.count == 2)
        #expect(await tester.calls.last?.secrets == ["s": Data("typed".utf8)])
    }

    @Test func rejectingStoresNothing() async throws {
        let (model, tester) = await run([
            ConnectionProbeEvent.upTo(.hostKey) + [.failed(.hostKeyUnknown(presented))],
        ])
        model.rejectDecision()
        #expect(model.decision == nil)
        #expect(try await store.all().isEmpty)
        #expect(await tester.calls.count == 1)
        #expect(model.outcome == .failed(.hostKeyUnknown(presented)))
    }

    @Test func aChangedKeyShowsBothAndReplacesOnlyWhenAccepted() async throws {
        try await store.trust(KnownHost(host: "box.example", port: 2222, algorithm: "ssh-ed25519", fingerprint: "SHA256:old"))
        let (model, _) = await run([
            ConnectionProbeEvent.upTo(.hostKey) + [.failed(.hostKeyChanged(expected: "SHA256:old", presented: presented))],
            ConnectionProbeEvent.upTo(.locateHerdr) + [.finished(report)],
        ])
        let decision = try #require(model.decision)
        #expect(decision.kind == .changed(expectedFingerprint: "SHA256:old"))
        #expect(try await store.record(host: "box.example", port: 2222)?.fingerprint == "SHA256:old")
        await model.acceptDecision()
        await model.waitUntilFinished()
        #expect(try await store.record(host: "box.example", port: 2222)?.fingerprint == "SHA256:new")
    }

    @Test func cancelResets() async {
        let tester = ScriptedTester([])
        let model = ConnectionTestModel(tester: tester, knownHosts: store)
        model.start(host: host)
        #expect(model.isRunning)
        model.cancel()
        #expect(model.outcome == .idle)
    }

    @Test func aFormTestUsesTypedSecretsWithoutSaving() async throws {
        let harness = await HostsHarness(scripts: [ConnectionProbeEvent.upTo(.locateHerdr) + [.finished(report)]])
        harness.model.beginAdd()
        let form = try #require(harness.model.form)
        harness.fill(form)
        form.draft.authKind = .password
        form.draft.password = "typed"
        form.startTest()
        await form.test.waitUntilFinished()
        #expect(form.test.outcome == .passed(report))
        let call = try #require(await harness.tester.calls.first)
        #expect(call.secrets.values.contains(Data("typed".utf8)))
        #expect(await harness.secrets.accounts(withPrefix: "").isEmpty)
        #expect(harness.catalog.hosts.isEmpty)
    }

    @Test func aFormWithProblemsDoesNotTest() async throws {
        let harness = await HostsHarness()
        harness.model.beginAdd()
        let form = try #require(harness.model.form)
        form.startTest()
        #expect(form.visibleIssue(.name) == .required)
        #expect(form.test.outcome == .idle)
        #expect(await harness.tester.calls.isEmpty)
    }
}

import Domain
import Fleet
import Foundation
import MachineRuntime
import TerminalBackend
import Testing

/// The runtime and the fleet on a backend that is not herdr: what they do is theirs, whatever runs on the machine.
@Suite(.timeLimit(.minutes(1))) struct BackendSeamTests {
    private func runtime(
        _ script: FakeBackendScript, configuration: RuntimeConfiguration = quickConfiguration().runtime
    ) -> MachineRuntime {
        MachineRuntime(
            host: testHost(), backend: FakeBackend(script: script), links: NoLinkFactory(), configuration: configuration
        )
    }

    private func session(_ label: String) -> SessionSnapshot {
        SessionSnapshot(workspaces: [Workspace(id: WorkspaceID("w1"), label: label)])
    }

    @Test func aMachineGoesOnlineWithWhatItsBackendSays() async throws {
        let script = FakeBackendScript()
        await script.setSession(session("first"))
        await script.holdStart(true)
        let runtime = runtime(script)
        await runtime.start()
        try await eventually("syncing, once the backend was reached") { await runtime.snapshot.connection == .syncing }
        #expect(await runtime.snapshot.server?.kind == FakeBackendScript.kind)
        #expect(await runtime.snapshot.session == nil)
        await script.holdStart(false)
        try await eventually("online") { await runtime.snapshot.connection == .online }
        let snapshot = await runtime.snapshot
        #expect(snapshot.session?.workspaces.first?.label == "first")
        #expect(snapshot.server?.kind == FakeBackendScript.kind)
        #expect(snapshot.location?.binaryPath == "/opt/fake/bin/fake")
        #expect(snapshot.lastSynced != nil)
        await runtime.stop()
    }

    @Test func aSessionThatArrivesLateDoesNotReplaceANewerOne() async throws {
        let script = FakeBackendScript()
        let runtime = runtime(script)
        await runtime.start()
        try await eventually("online") { await runtime.snapshot.connection == .online }
        await script.publish(session("newer"), generation: 10)
        await script.publish(session("older"), generation: 5)
        #expect(await runtime.snapshot.session?.workspaces.first?.label == "newer")
        await script.publish(session("newest"), generation: 11)
        #expect(await runtime.snapshot.session?.workspaces.first?.label == "newest")
        await runtime.stop()
    }

    @Test func aFailureThatNeedsAPersonWaitsForOne() async throws {
        let script = FakeBackendScript()
        await script.failNextConnects([.authenticationFailed("denied")])
        let runtime = runtime(script)
        await runtime.start()
        try await eventually("attention") { await runtime.snapshot.connection == .attention(.authenticationFailed("denied")) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await script.connects == 1, "a login that failed is not tried again by itself")
        await runtime.retry()
        try await eventually("online after the retry") { await runtime.snapshot.connection == .online }
        await runtime.stop()
    }

    @Test func aPassingFailureBacksOffAndComesBack() async throws {
        let script = FakeBackendScript()
        await script.failNextConnects([.network("unreachable"), .timedOut("slow")])
        var configuration = quickConfiguration().runtime
        // Long enough to be seen, short enough for a test.
        configuration.backoffPolicy = BackoffPolicy(base: .milliseconds(300), maximum: .milliseconds(300), jitter: 0)
        let runtime = runtime(script, configuration: configuration)
        await runtime.start()
        try await eventually("backing off after the first failure") {
            if case .backoff(let info) = await runtime.snapshot.connection { return info.failure == .network("unreachable") }
            return false
        }
        try await eventually("online") { await runtime.snapshot.connection == .online }
        #expect(await script.connects == 3)
        await runtime.stop()
    }

    @Test func operationsGoToTheBackendOnlyWhileOnline() async throws {
        let script = FakeBackendScript()
        let runtime = runtime(script)
        await #expect(throws: MachineCommandError.notConnected) { try await runtime.perform(.closeTab(TabID("t1"))) }
        await runtime.start()
        try await eventually("online") { await runtime.snapshot.connection == .online }
        let outcome = try await runtime.perform(.createWorkspace(label: "new"))
        #expect(outcome.workspace == WorkspaceID("made"))
        #expect(await script.performed == [.createWorkspace(label: "new")])
        await runtime.stop()
    }

    @Test func aConnectionThatEndsIsClosedAndMadeAgain() async throws {
        let script = FakeBackendScript()
        await script.setSession(session("kept"))
        let runtime = runtime(script)
        await runtime.start()
        try await eventually("online") { await runtime.snapshot.connection == .online }
        let epoch = await runtime.snapshot.onlineEpoch
        await script.endFollow()
        try await eventually("online again") {
            let snapshot = await runtime.snapshot
            return snapshot.connection == .online && snapshot.onlineEpoch > epoch
        }
        #expect(await script.closes == 1)
        #expect(await script.connects == 2)
        #expect(await runtime.snapshot.session?.workspaces.first?.label == "kept")
        await runtime.stop()
        #expect(await script.closes == 2, "stopping closes the connection it had")
    }

    @Test func aServerIsStartedThroughTheBackend() async throws {
        let script = FakeBackendScript()
        await script.failNextConnects([.serverNotRunning])
        let runtime = runtime(script)
        await runtime.start()
        try await eventually("no server") {
            if case .backoff(let info) = await runtime.snapshot.connection { return info.failure == .serverNotRunning }
            return false
        }
        try await runtime.startServer()
        #expect(await script.serverStarts == 1)
        try await eventually("online") { await runtime.snapshot.connection == .online }
        await runtime.stop()
    }

    @Test func theFleetRunsMachinesOnTheBackendItIsGiven() async throws {
        let script = FakeBackendScript()
        await script.setSession(session("fleet"))
        let (hosts, input) = AsyncStream.makeStream(of: [Domain.Host].self)
        let fleet = Fleet(
            hosts: hosts, backend: FakeBackend(script: script), links: NoLinkFactory(),
            configuration: quickConfiguration().runtime
        )
        await fleet.start()
        let host = testHost()
        input.yield([host])
        try await eventually("the machine online") {
            await fleet.snapshot.machine(host.id)?.connection == .online
        }
        #expect(await fleet.snapshot.machine(host.id)?.session?.workspaces.first?.label == "fleet")
        input.finish()
        await fleet.stop()
    }
}

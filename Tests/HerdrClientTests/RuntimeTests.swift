import Domain
import Foundation
@testable import HerdrClient
import HostLink
import MachineRuntime
import TerminalBackend
import Testing

@Suite(.timeLimit(.minutes(1))) struct RuntimeConnectionTests {
    @Test func connectsSubscribesFirstThenReadsTheSnapshot() async throws {
        let harness = try RuntimeHarness()
        await harness.start()
        try await harness.untilOnline()
        let snapshot = await harness.runtime.snapshot
        #expect(snapshot.session?.workspaces.isEmpty == false)
        #expect(snapshot.server?.versionText == "0.9.0")
        #expect(snapshot.lastSynced != nil)
        #expect(!snapshot.isStale)
        let methods = await harness.server.methods()
        let subscribe = try #require(methods.firstIndex(of: "events.subscribe"))
        let read = try #require(methods.firstIndex(of: "session.snapshot"))
        #expect(methods.first == "ping")
        #expect(subscribe < read, "events must flow before the snapshot, or what happens between is lost")
        let states = await harness.log.states
        #expect(states.contains(.syncing))
        await harness.stop()
    }

    @Test func socketPathIsAbsoluteAndForTheHostsSession() async throws {
        let harness = try RuntimeHarness()
        await harness.start()
        try await harness.untilOnline()
        let sockets = await harness.server.socketsOpened
        #expect(sockets.allSatisfy { $0 == "/home/fake/.config/herdr/sessions/nyatest/herdr.sock" })
        let execs = await harness.server.execs
        #expect(execs.first?.contains("'nyatest'") == true)
        await harness.stop()
    }

    @Test func subscribesToEveryPanesStatusAndReplacesItWhenPanesChange() async throws {
        let server = try FakeHerdr()
        await server.set { $0.snapshotResult = snapshotJSON(workspaces: ["w1"], panesPerWorkspace: 2) }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.untilOnline()
        try await eventually("the first pane subscription") { await server.paneSubscriptions == [["w1:p1", "w1:p2"]] }

        await server.set { $0.snapshotResult = snapshotJSON(workspaces: ["w1"], panesPerWorkspace: 3) }
        await server.push(#"{"event":"pane_created","data":{"type":"pane_created","pane":{"pane_id":"w1:p3","workspace_id":"w1","tab_id":"w1:t1","agent_status":"unknown"}}}"#)
        try await eventually("the replacement") { await server.paneSubscriptions == [["w1:p1", "w1:p2", "w1:p3"]] }
        // The old one is gone, so only two event streams remain open.
        try await eventually("the old one to close") { await server.openStreams == 2 }

        await server.set { $0.snapshotResult = snapshotJSON(workspaces: []) }
        await server.push(#"{"event":"workspace_closed","data":{"type":"workspace_closed","workspace_id":"w1"}}"#)
        try await eventually("no pane subscription for no panes") { await server.paneSubscriptions.isEmpty }
        await harness.stop()
    }

    @Test func paneClosingDuringTheSubscribeIsRetried() async throws {
        let server = try FakeHerdr()
        await server.set {
            $0.snapshotResult = snapshotJSON(panesPerWorkspace: 2)
            // The first pane-scoped request is rejected, as one bad entry rejects them all.
            $0.queuedReplies["events.subscribe"] = [
                .result(#"{"type":"subscription_started"}"#),
                .error(code: "pane_not_found", message: "pane w1:p2 not found")
            ]
        }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.untilOnline()
        try await eventually("the retried subscription") { await server.paneSubscriptions == [["w1:p1", "w1:p2"]] }
        #expect(await harness.runtime.snapshot.connection == .online)
        await harness.stop()
    }

    @Test func eventsApplyAtOnceAndAreThenConfirmedByAResync() async throws {
        let server = try FakeHerdr()
        await server.set { $0.snapshotResult = snapshotJSON() }
        var configuration = quickConfiguration()
        configuration.refreshDebounce = .milliseconds(150)
        let harness = try RuntimeHarness(server: server, configuration: configuration)
        await harness.start()
        try await harness.untilOnline()
        let before = await server.count(of: "session.snapshot")
        await server.push(#"{"event":"workspace_renamed","data":{"type":"workspace_renamed","workspace_id":"w1","label":"fast"}}"#)
        try await harness.until("the event to apply") { $0.session?.workspaces.first?.label == "fast" }
        #expect(await server.count(of: "session.snapshot") == before, "the event shows before any re-read")
        try await eventually("the resync") { await server.count(of: "session.snapshot") == before + 1 }
        // The server's word is final.
        try await harness.until("the snapshot to win") { $0.session?.workspaces.first?.label == "w1" }
        await harness.stop()
    }

    @Test func aBurstOfEventsIsOneResync() async throws {
        let server = try FakeHerdr()
        await server.set { $0.snapshotResult = snapshotJSON() }
        var configuration = quickConfiguration()
        configuration.refreshDebounce = .milliseconds(200)
        let harness = try RuntimeHarness(server: server, configuration: configuration)
        await harness.start()
        try await harness.untilOnline()
        try await eventually("settling") { await server.paneSubscriptions.count == 1 }
        try await Task.sleep(for: .milliseconds(300))
        let before = await server.count(of: "session.snapshot")
        for index in 0..<30 {
            await server.push(#"{"event":"workspace_renamed","data":{"type":"workspace_renamed","workspace_id":"w1","label":"\#(index)"}}"#)
        }
        try await Task.sleep(for: .milliseconds(600))
        let reads = await server.count(of: "session.snapshot") - before
        #expect(reads >= 1 && reads <= 2, "30 events took \(reads) reads")
        await harness.stop()
    }

    @Test func statusFromThePaneSubscriptionReachesThePaneAndAgent() async throws {
        let harness = try RuntimeHarness()
        await harness.start()
        try await harness.untilOnline()
        let session = try #require(await harness.runtime.snapshot.session)
        let agent = try #require(session.agents.first)
        try await eventually("the pane subscription") { await harness.server.paneSubscriptions.count == 1 }
        let working = #"{"event":"pane.agent_status_changed","data":{"pane_id":"\#(agent.paneID)","workspace_id":"\#(agent.workspaceID)","agent_status":"blocked","agent":"cursor"}}"#
        // Keep the re-read from overwriting this in the test: the fixture still says otherwise.
        await harness.server.set { $0.replies["session.snapshot"] = .hang }
        await harness.server.pushToPaneSubscribers(working)
        try await harness.until("the status") { snapshot in
            snapshot.session?.pane(agent.paneID)?.agentStatus == .blocked
                && snapshot.session?.agent(onPane: agent.paneID)?.status == .blocked
        }
        await harness.stop()
    }

    @Test func eventForAPaneNobodyKnowsIsAGap() async throws {
        let server = try FakeHerdr()
        await server.set { $0.snapshotResult = snapshotJSON() }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.untilOnline()
        try await Task.sleep(for: .milliseconds(50))
        let before = await server.count(of: "session.snapshot")
        await server.push(#"{"event":"tab_renamed","data":{"type":"tab_renamed","tab_id":"w9:t9","workspace_id":"w9","label":"x"}}"#)
        try await eventually("the resync") { await server.count(of: "session.snapshot") > before }
        await harness.stop()
    }

    @Test func malformedEventIsAGapAndNotADisconnect() async throws {
        let server = try FakeHerdr()
        await server.set { $0.snapshotResult = snapshotJSON() }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.untilOnline()
        try await Task.sleep(for: .milliseconds(50))
        let before = await server.count(of: "session.snapshot")
        await server.push("}{ this is not json")
        await server.push(#"{"event":"pane_closed","data":{}}"#)
        await server.push(#"{"event":"from_the_future","data":{"x":1}}"#)
        try await eventually("the resync") { await server.count(of: "session.snapshot") > before }
        #expect(await harness.runtime.snapshot.connection == .online)
        #expect(await server.lifecycleSubscribers == 1, "still the same stream")
        await harness.stop()
    }

    @Test func aPeriodicResyncCatchesWhatEventsDoNotSay() async throws {
        let server = try FakeHerdr()
        await server.set { $0.snapshotResult = snapshotJSON() }
        var configuration = quickConfiguration()
        configuration.periodicResync = .milliseconds(50)
        let harness = try RuntimeHarness(server: server, configuration: configuration)
        await harness.start()
        try await harness.untilOnline()
        await server.set { $0.snapshotResult = snapshotJSON(workspaces: ["w1", "w2"]) }
        try await harness.until("the silent change") { $0.session?.workspaces.count == 2 }
        await harness.stop()
    }

    @Test func oversizedEventReconnectsWithinItsBound() async throws {
        let server = try FakeHerdr()
        await server.set { $0.snapshotResult = snapshotJSON() }
        var configuration = quickConfiguration()
        configuration.limits.maxEventBytes = 256
        let harness = try RuntimeHarness(server: server, configuration: configuration)
        await harness.start()
        try await harness.untilOnline()
        await server.push(Data(repeating: 0x61, count: 2048))
        try await eventually("a backoff") { await harness.log.contains { $0.isBackoff } }
        try await harness.untilOnline("the reconnect")
        await harness.stop()
    }
}

@Suite(.timeLimit(.minutes(1))) struct RuntimeReconnectTests {
    @Test func killedConnectionBacksOffShowsStaleAndResyncs() async throws {
        let server = try FakeHerdr()
        await server.set { $0.snapshotResult = snapshotJSON(workspaces: ["w1"]) }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.untilOnline()

        // Down and staying down for now.
        await server.set { $0.linkFailure = .networkUnreachable("no route") }
        await server.killConnection()
        try await harness.until("the backoff") { $0.connection.isBackoff }
        let during = await harness.runtime.snapshot
        #expect(during.isStale, "the old session is shown as old")
        #expect(during.session?.workspaces.map(\.label) == ["w1"], "and is kept")
        #expect(!during.acceptsCommands)
        await #expect(throws: MachineCommandError.notConnected) {
            try await harness.runtime.perform(.closeWorkspace(WorkspaceID("w1")))
        }

        // Back, with something new on the server.
        await server.set {
            $0.snapshotResult = snapshotJSON(workspaces: ["w1", "w2"])
            $0.linkFailure = nil
        }
        try await harness.untilOnline("the reconnect")
        try await harness.until("the resync") { $0.session?.workspaces.count == 2 }
        #expect(await harness.runtime.snapshot.isStale == false)
        #expect(await server.lifecycleSubscribers == 1, "a new subscription, and only one")
        await harness.stop()
    }

    @Test func serverStopIsSeenAsEndOfFile() async throws {
        let server = try FakeHerdr()
        await server.set { $0.snapshotResult = snapshotJSON() }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.untilOnline()
        await server.set {
            $0.socketFailure = .channelRefused("connect failed")
            $0.locateOutput = "home=/h\nconfig=/h/.config/herdr\nsocket=/h/.config/herdr/sessions/nyatest/herdr.sock\nherdr=/h/.local/bin/herdr\n"
        }
        await server.stopServer()
        try await harness.until("the server to be reported down") { $0.connection.failure == .serverNotRunning }
        await harness.stop()
    }

    @Test func backoffGrowsAndIsBounded() {
        let policy = BackoffPolicy(base: .seconds(1), maximum: .seconds(30), jitter: 0.2) { 0 }
        #expect(policy.delay(attempt: 1) == .seconds(1))
        #expect(policy.delay(attempt: 2) == .seconds(2))
        #expect(policy.delay(attempt: 5) == .seconds(16))
        #expect(policy.delay(attempt: 6) == .seconds(30))
        #expect(policy.delay(attempt: 500) == .seconds(30))
        let jittered = BackoffPolicy(base: .seconds(1), maximum: .seconds(30), jitter: 0.2) { 1 }
        #expect(jittered.delay(attempt: 1) == .milliseconds(1200))
        #expect(jittered.delay(attempt: 6) == .seconds(30), "jitter never goes past the maximum")
        #expect(BackoffPolicy.standard.delay(attempt: 1) >= .seconds(1))
    }

    @Test func manyFailuresKeepRetryingAndTheAttemptCountGrows() async throws {
        let server = try FakeHerdr()
        await server.set { $0.linkFailure = .networkUnreachable("no route") }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.until("the fifth attempt") {
            if case .backoff(let info) = $0.connection { return info.attempt >= 5 }
            return false
        }
        await server.set { $0.linkFailure = nil }
        try await harness.untilOnline("the recovery")
        await harness.stop()
    }

    /// The backoff here is long and moved on by hand, so each state stays until the test has seen it. With the quick
    /// configuration, attempt 1 after a comeback lasted 10 ms, and a busy machine could poll right past it.
    @Test func aComebackStartsTheCountAgain() async throws {
        let server = try FakeHerdr()
        await server.set { $0.linkFailure = .networkUnreachable("no route") }
        var configuration = quickConfiguration()
        configuration.backoffPolicy = BackoffPolicy(base: .seconds(300), maximum: .seconds(300), jitter: 0)
        let harness = try RuntimeHarness(server: server, configuration: configuration)
        await harness.start()
        for attempt in 1...3 {
            try await harness.until("attempt \(attempt)") { $0.connection.backoffAttempt == attempt }
            if attempt < 3 { await harness.runtime.retryIfBackingOff() }
        }
        await server.set { $0.linkFailure = nil }
        await harness.runtime.retryIfBackingOff()
        try await harness.untilOnline("the recovery")
        await server.set { $0.linkFailure = .networkUnreachable("no route") }
        await server.killConnection()
        try await harness.until("the first backoff after the comeback") { $0.connection.isBackoff }
        #expect(await harness.runtime.snapshot.connection.backoffAttempt == 1, "counting starts again after a comeback")
        await harness.stop()
    }

    @Test func retryCutsABackoffShort() async throws {
        let server = try FakeHerdr()
        await server.set { $0.linkFailure = .networkUnreachable("no route") }
        var configuration = quickConfiguration()
        configuration.backoffPolicy = BackoffPolicy(base: .seconds(300), maximum: .seconds(300), jitter: 0)
        let harness = try RuntimeHarness(server: server, configuration: configuration)
        await harness.start()
        try await harness.until("the backoff") { $0.connection.isBackoff }
        await server.set { $0.linkFailure = nil }
        await harness.runtime.retryIfBackingOff()
        try await harness.untilOnline()
        await harness.stop()
    }

    @Test func refreshFailuresShowStaleThenCountAsALostConnection() async throws {
        let server = try FakeHerdr()
        await server.set { $0.snapshotResult = snapshotJSON() }
        var configuration = quickConfiguration()
        configuration.refreshRetryDelay = .milliseconds(100)
        configuration.limits.requestTimeout = .milliseconds(100)
        let harness = try RuntimeHarness(server: server, configuration: configuration)
        await harness.start()
        try await harness.untilOnline()
        await server.set { $0.replies["session.snapshot"] = .hang }
        await server.push(#"{"event":"worktree_created","data":{}}"#)
        try await harness.until("the refresh to fail") { $0.refreshIsFailing }
        let during = await harness.runtime.snapshot
        #expect(during.isStale, "connected, and still not sure of what it shows")
        try await eventually("the reconnect attempt") { await harness.log.contains { $0.isBackoff } }
        await server.set { $0.replies["session.snapshot"] = nil }
        try await harness.untilOnline("the recovery")
        try await harness.until("fresh data") { !$0.isStale }
        await harness.stop()
    }

    @Test func malformedSnapshotBacksOffInsteadOfCrashing() async throws {
        let server = try FakeHerdr()
        await server.set { $0.replies["session.snapshot"] = .raw(Data("garbage\n".utf8)) }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.until("the backoff") {
            if case .protocolError = $0.connection.failure { return true }
            return false
        }
        await server.set { $0.replies["session.snapshot"] = nil }
        try await harness.untilOnline("recovery")
        await harness.stop()
    }
}

@Suite(.timeLimit(.minutes(1))) struct RuntimeAttentionTests {
    private static let key = HostKeyDescription(algorithm: "ssh-ed25519", fingerprint: "SHA256:abc")

    @Test(arguments: [
        (HostLinkError.hostKeyUnknown(key), MachineFailure.hostKeyUnknown(key)),
        (.hostKeyChanged(expected: "SHA256:old", presented: key), .hostKeyChanged(expected: "SHA256:old", presented: key)),
        (.authenticationFailed("denied"), .authenticationFailed("denied")),
        (.configuration("no key"), .configuration("no key"))
    ])
    func identityProblemsWaitForAPerson(error: HostLinkError, expected: MachineFailure) async throws {
        let server = try FakeHerdr()
        await server.set { $0.linkFailure = error }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.until("attention") { $0.connection == .attention(expected) }
        let attempts = await server.connectAttempts
        try await Task.sleep(for: .milliseconds(200))
        #expect(await server.connectAttempts == attempts, "it must not keep knocking")
        await harness.runtime.retryIfBackingOff()
        try await Task.sleep(for: .milliseconds(50))
        #expect(await server.connectAttempts == attempts, "a network change is not an answer")

        await server.set { $0.linkFailure = nil }
        await harness.runtime.retry()
        try await harness.untilOnline("the retry by a person")
        await harness.stop()
    }

    @Test func missingHerdrAndMissingServerAreDifferent() async throws {
        let nothing = try FakeHerdr()
        await nothing.set {
            $0.socketFailure = .channelRefused("connect failed")
            $0.locateOutput = "home=/h\nconfig=/h/.config/herdr\nsocket=/h/.config/herdr/herdr.sock\n"
        }
        let first = try RuntimeHarness(server: nothing)
        await first.start()
        try await first.until("attention") { $0.connection == .attention(.backendMissing) }
        await first.stop()

        let notRunning = try FakeHerdr()
        await notRunning.set {
            $0.socketFailure = .channelRefused("connect failed")
            $0.locateOutput = "home=/h\nconfig=/h/.config/herdr\nsocket=/h/.config/herdr/herdr.sock\nherdr=/h/bin/herdr\nversion=herdr 0.9.0\n"
        }
        let second = try RuntimeHarness(server: notRunning)
        await second.start()
        try await second.until("the report") { $0.connection.failure == .serverNotRunning }
        #expect(await second.runtime.snapshot.location?.binaryPath == "/h/bin/herdr")
        await second.stop()
    }

    @Test func startingTheServerRunsItDetachedInTheSessionThenConnects() async throws {
        let server = try FakeHerdr()
        await server.set {
            $0.socketFailure = .channelRefused("connect failed")
            $0.locateOutput = "home=/h\nconfig=/h/.config/herdr\nsocket=/h/.config/herdr/sessions/nyatest/herdr.sock\nherdr=/h/bin/herdr\n"
        }
        var configuration = quickConfiguration()
        configuration.backoffPolicy = BackoffPolicy(base: .seconds(300), maximum: .seconds(300), jitter: 0)
        let harness = try RuntimeHarness(server: server, configuration: configuration)
        await harness.start()
        try await harness.until("the report") { $0.connection.failure == .serverNotRunning }
        await server.set { $0.socketFailure = nil }
        try await harness.runtime.startServer()
        try await harness.untilOnline()
        let command = try #require(await server.execs.first { $0.contains("'server'") })
        #expect(command.contains("'/h/bin/herdr' '--session' 'nyatest' 'server'"))
        await harness.stop()
    }

    /// A handoff that never answers used to hold the Restart button for ever, and a second press started a second one.
    @Test func aHandoffIsBoundedAndOneAtATime() async throws {
        let server = try FakeHerdr()
        await server.set { $0.hangExecs = "live-handoff" }
        var configuration = quickConfiguration()
        configuration.handoffTimeout = .milliseconds(600)
        let harness = try RuntimeHarness(server: server, configuration: configuration)
        await harness.start()
        try await harness.untilOnline()
        let first = Task { try await harness.runtime.handOffServer() }
        try await eventually("the handoff to start") { await server.execs.contains { $0.contains("live-handoff") } }
        await #expect(throws: MachineCommandError.notApplicable) { try await harness.runtime.handOffServer() }
        #expect(await server.execs.filter { $0.contains("live-handoff") }.count == 1)
        let started = ContinuousClock.now
        await #expect(throws: HerdrError.self) { try await first.value }
        #expect(ContinuousClock.now - started < .seconds(5))
        try await eventually("the stream closed") { await server.openStreamCount(containing: "live-handoff") == 0 }
        await harness.stop()
    }

    @Test func startingTheServerIsRefusedWhileItIsRunning() async throws {
        let harness = try RuntimeHarness()
        await harness.start()
        try await harness.untilOnline()
        await #expect(throws: MachineCommandError.notApplicable) { try await harness.runtime.startServer() }
        #expect(await harness.server.execs.contains { $0.contains("'server'") } == false)
        await harness.stop()
    }

    @Test func olderThanTheMinimumIsAttentionAndUnreadableIsToo() async throws {
        let old = try FakeHerdr()
        await old.set { $0.pingVersion = "0.8.1" }
        let first = try RuntimeHarness(server: old)
        await first.start()
        try await first.until("too old") { $0.connection == .attention(.backendTooOld(found: "0.8.1", minimum: "0.9.0")) }
        #expect(await old.count(of: "events.subscribe") == 0)
        await first.stop()

        let odd = try FakeHerdr()
        await odd.set { $0.pingVersion = "banana" }
        let second = try RuntimeHarness(server: odd)
        await second.start()
        try await second.until("incompatible") {
            if case .attention(.incompatible) = $0.connection { return true }
            return false
        }
        await second.stop()
    }

    @Test func newerServersAreFine() async throws {
        let server = try FakeHerdr()
        await server.set { $0.pingVersion = "3.0.0" }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.untilOnline()
        await harness.stop()
    }

    @Test func refusedStreamlocalFallsBackToTheBridge() async throws {
        let server = try FakeHerdr()
        await server.set {
            $0.socketFailure = .channelRefused("administratively prohibited")
            $0.bridgeSupported = true
        }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.untilOnline()
        let execs = await server.execs
        #expect(execs.contains { $0.contains("'remote-api-bridge' '--check'") })
        #expect(execs.filter { $0.hasSuffix("'remote-api-bridge'") }.count >= 3, "ping, subscribe, snapshot")
        await harness.stop()
    }

    @Test func refusedStreamlocalWithoutABridgeIsReported() async throws {
        let server = try FakeHerdr()
        await server.set { $0.socketFailure = .channelRefused("administratively prohibited") }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.until("the report") { $0.connection.failure == .socketUnavailable("administratively prohibited") }
        #expect(await server.socketsOpened.isEmpty)
        await harness.stop()
    }
}

@Suite(.timeLimit(.minutes(1))) struct RuntimeCancellationTests {
    private func expectNothingLeft(_ harness: RuntimeHarness) async {
        #expect(await harness.server.openStreams == 0, "a stream outlived the runtime")
        #expect(await harness.closes.count == 1, "the link must be closed exactly once")
        #expect(await harness.runtime.snapshot.connection == .offline)
    }

    @Test func stoppingWhileOnlineClosesEverything() async throws {
        let harness = try RuntimeHarness()
        await harness.start()
        try await harness.untilOnline()
        try await eventually { await harness.server.paneSubscriptions.count == 1 }
        await harness.stop()
        await expectNothingLeft(harness)
    }

    @Test func stoppingDuringAHungLocateEnds() async throws {
        let server = try FakeHerdr()
        await server.set { $0.hangLocate = true }
        var configuration = quickConfiguration()
        configuration.locateTimeout = .seconds(300)
        let harness = try RuntimeHarness(server: server, configuration: configuration)
        await harness.start()
        try await eventually { await server.openStreams == 1 }
        await harness.stop()
        await expectNothingLeft(harness)
    }

    @Test func stoppingDuringAHungSnapshotEnds() async throws {
        let server = try FakeHerdr()
        await server.set { $0.replies["session.snapshot"] = .hang }
        var configuration = quickConfiguration()
        configuration.limits.requestTimeout = .seconds(300)
        let harness = try RuntimeHarness(server: server, configuration: configuration)
        await harness.start()
        try await eventually { await server.count(of: "session.snapshot") == 1 }
        await harness.stop()
        await expectNothingLeft(harness)
    }

    /// The pane-scoped subscription is about statuses, which every re-read brings too. One that is never answered used to end the
    /// whole connection at its bound, and the next connection subscribed and waited again.
    @Test func aPaneSubscriptionNeverAnsweredLeavesTheConnectionUp() async throws {
        let server = try FakeHerdr()
        await server.set {
            $0.queuedReplies["events.subscribe"] = [.result(#"{"type":"subscription_started"}"#), .hang, .hang, .hang]
        }
        var configuration = quickConfiguration()
        configuration.limits.subscribeTimeout = .milliseconds(200)
        let harness = try RuntimeHarness(server: server, configuration: configuration)
        await harness.start()
        try await harness.untilOnline()
        try await eventually { await server.count(of: "events.subscribe") >= 2 }
        let attempts = await server.connectAttempts
        try await Task.sleep(for: .milliseconds(800))
        #expect(await harness.runtime.snapshot.connection == .online)
        #expect(await server.connectAttempts == attempts, "no new connection")
        await harness.stop()
    }

    @Test func stoppingDuringAHungSubscribeEnds() async throws {
        let server = try FakeHerdr()
        await server.set { $0.replies["events.subscribe"] = .hang }
        var configuration = quickConfiguration()
        configuration.limits.subscribeTimeout = .seconds(300)
        let harness = try RuntimeHarness(server: server, configuration: configuration)
        await harness.start()
        try await eventually { await server.count(of: "events.subscribe") == 1 }
        await harness.stop()
        await expectNothingLeft(harness)
    }

    @Test func stoppingDuringABackoffEndsAtOnce() async throws {
        let server = try FakeHerdr()
        await server.set { $0.linkFailure = .networkUnreachable("no") }
        var configuration = quickConfiguration()
        configuration.backoffPolicy = BackoffPolicy(base: .seconds(300), maximum: .seconds(300), jitter: 0)
        let harness = try RuntimeHarness(server: server, configuration: configuration)
        await harness.start()
        try await harness.until("the backoff") { $0.connection.isBackoff }
        let started = ContinuousClock.now
        await harness.stop()
        #expect(ContinuousClock.now - started < .seconds(5))
        await expectNothingLeft(harness)
    }

    @Test func stoppingDuringAttentionEndsAtOnce() async throws {
        let server = try FakeHerdr()
        await server.set { $0.linkFailure = .authenticationFailed("no") }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.until("attention") { $0.connection == .attention(.authenticationFailed("no")) }
        await harness.stop()
        await expectNothingLeft(harness)
    }

    @Test func aStoppedRuntimeStaysStopped() async throws {
        let harness = try RuntimeHarness()
        await harness.runtime.stop()
        await harness.runtime.start()
        await harness.runtime.retry()
        try await Task.sleep(for: .milliseconds(50))
        #expect(await harness.server.connectAttempts == 0)
        var count = 0
        for await _ in await harness.runtime.updates() { count += 1 }
        #expect(count == 1, "updates after stop give the last state and end")
    }

    @Test func repeatedReconnectsDoNotAccumulateStreams() async throws {
        let server = try FakeHerdr()
        await server.set { $0.snapshotResult = snapshotJSON(panesPerWorkspace: 2) }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        for round in 0..<10 {
            try await harness.untilOnline("round \(round)")
            try await eventually("both subscriptions, round \(round)") {
                let panes = await server.paneSubscriptions.count
                let lifecycle = await server.lifecycleSubscribers
                return panes == 1 && lifecycle == 1
            }
            await server.killConnection()
            try await harness.until("going down, round \(round)") { $0.connection != .online }
        }
        try await harness.untilOnline()
        try await eventually("settling") { await server.openStreams <= 2 }
        await harness.stop()
        await expectNothingLeft(harness)
    }
}

@Suite(.timeLimit(.minutes(1))) struct RuntimeCommandTests {
    @Test func operationsSendTheRightFieldsAndRefreshBeforeReturning() async throws {
        let server = try FakeHerdr()
        await server.set { $0.snapshotResult = snapshotJSON() }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.untilOnline()
        let created = try fixture("pane.split.json")
        let flat = try JSONSerialization.jsonObject(with: created) as? [String: Any]
        let result = String(decoding: try JSONSerialization.data(withJSONObject: flat?["result"] ?? [:]), as: UTF8.self)
        await server.set {
            $0.replies["pane.split"] = .result(result)
            $0.snapshotResult = snapshotJSON(panesPerWorkspace: 2)
        }
        let outcome = try await harness.runtime.perform(.splitPane(PaneID("w1:p1"), .right))
        #expect(outcome.pane == PaneID("wA:p2"))
        #expect(await harness.runtime.snapshot.session?.panes.count == 2, "fresh when the call returns")
        let request = try #require(await server.requests(for: "pane.split").last)
        #expect(request.params["target_pane_id"]?.string == "w1:p1")
        #expect(request.params["direction"]?.string == "right")
        #expect(request.params["pane_id"] == nil)
        await harness.stop()
    }

    @Test func aServerRefusalReachesTheCallerAndChangesNothing() async throws {
        let server = try FakeHerdr()
        await server.set {
            $0.snapshotResult = snapshotJSON()
            $0.replies["tab.close"] = .error(code: "tab_not_found", message: "gone")
        }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.untilOnline()
        await #expect(throws: HerdrError.server(code: "tab_not_found", message: "gone")) {
            try await harness.runtime.perform(.closeTab(TabID("w1:t9")))
        }
        #expect(await harness.runtime.snapshot.connection == .online)
        await harness.stop()
    }

    /// herdr takes a finish in its active tab as seen while no TUI says otherwise, so it would be `idle` here, with nothing to show
    /// that it finished. It is `done` here instead, with its tab and workspace, until marked seen, which herdr is not told of.
    @Test func aFinishInHerdrsActiveTabIsDoneHereUntilSeenHere() async throws {
        let server = try FakeHerdr()
        await server.set { $0.snapshotResult = snapshotJSON(workspaces: ["w1", "w2"], status: "working", focused: "w1") }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.untilOnline()
        try await eventually("the pane subscription") { await server.paneSubscriptions.count == 1 }
        await server.set { $0.snapshotResult = snapshotJSON(workspaces: ["w1", "w2"], status: "idle", focused: "w1") }
        for workspace in ["w1", "w2"] {
            await server.pushToPaneSubscribers(#"{"event":"pane.agent_status_changed","data":{"pane_id":"\#(workspace):p1","workspace_id":"\#(workspace)","agent_status":"idle"}}"#)
        }
        let (active, behind) = (PaneID("w1:p1"), PaneID("w2:p1"))
        try await harness.until("the finish in the active tab to be done") { snapshot in
            snapshot.session?.pane(active)?.agentStatus == .done && snapshot.session?.tab(TabID("w1:t1"))?.agentStatus == .done
                && snapshot.session?.workspace(WorkspaceID("w1"))?.agentStatus == .done
                && snapshot.session?.pane(behind)?.agentStatus == .idle
                // The summaries move with the re-read that follows: herdr's elsewhere stays idle.
                && snapshot.session?.workspace(WorkspaceID("w2"))?.agentStatus == .idle
        }
        try await harness.runtime.perform(.markTabSeen(TabID("w1:t1")))
        let session = await harness.runtime.snapshot.session
        #expect(session?.pane(active)?.agentStatus == .idle)
        #expect(session?.workspace(WorkspaceID("w1"))?.agentStatus == .idle)
        #expect(await server.requests(for: "tab.focus").isEmpty, "herdr had it seen already, and a TUI must not move")
        await harness.stop()
    }

    @Test func aTabWithHerdrsOwnDoneIsStillToldWhenSeen() async throws {
        let server = try FakeHerdr()
        await server.set { $0.snapshotResult = snapshotJSON(status: "done", focused: "w1") }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.untilOnline()
        try await harness.runtime.perform(.markTabSeen(TabID("w1:t1")))
        #expect(await server.requests(for: "tab.focus").count == 1)
        await harness.stop()
    }

    @Test func terminalAccessIsThereOnlyWhileOnline() async throws {
        let server = try FakeHerdr()
        await server.set { $0.snapshotResult = snapshotJSON() }
        let harness = try RuntimeHarness(server: server)
        await #expect(throws: MachineCommandError.notConnected) { _ = try await harness.runtime.terminalAccess() }
        await harness.start()
        try await harness.untilOnline()
        let access = try await harness.runtime.terminalAccess()
        #expect(!access.server.supportsTerminalMouse)
        #expect(access.command(["terminal", "session", "control", "w1:p1"]).commandLine
            == "'/home/fake/.local/bin/herdr' '--session' 'nyatest' 'terminal' 'session' 'control' 'w1:p1'")
        await harness.stop()
    }
}

@Suite struct ReconcilerTests {
    @Test func theRecordedEventsReplayToASaneSession() throws {
        var session = SessionSnapshot()
        var resyncs = 0
        for line in try fixtureLines("events.ndjson") {
            if SessionReconciler.apply(HerdrEvent.decode(line: line), to: &session).contains(.needsResync) { resyncs += 1 }
        }
        #expect(resyncs > 0)
        #expect(session.workspaces.map(\.label) == ["fixture-renamed"])
        #expect(session.tabs.map(\.label) == ["first"], "second was closed")
        let pane = try #require(session.pane(PaneID("wA:p1")))
        #expect(pane.agent == "cursor")
        #expect(pane.scroll?.viewportRows == 24)
        #expect(session.layout(of: TabID("wA:t1"))?.panes.count == 2)
    }

    @Test func closingAWorkspaceTakesEverythingInItAlong() async throws {
        var session = try await HerdrClient(
            link: FakeLink(server: FakeHerdr()),
            endpoint: HerdrEndpoint(transport: .socket(RemotePath("/h")), session: nil)
        ).snapshot()
        let agent = try #require(session.agents.first)
        let effect = SessionReconciler.apply(.workspaceClosed(agent.workspaceID), to: &session)
        #expect(effect.contains(.paneSetChanged))
        #expect(session.workspace(agent.workspaceID) == nil)
        #expect(session.tabs(in: agent.workspaceID).isEmpty)
        #expect(session.agent(onPane: agent.paneID) == nil)
        #expect(session.pane(agent.paneID) == nil)
    }

    @Test func aChattyPaneUpdateNeedsNoResyncUnlessItsStatusMoved() {
        let workspace = WorkspaceID("w1")
        let tab = TabID("w1:t1")
        var session = SessionSnapshot(panes: [Pane(id: PaneID("p"), workspaceID: workspace, tabID: tab, agentStatus: .idle)])
        var update = Pane(id: PaneID("p"), workspaceID: workspace, tabID: tab, title: "new", agentStatus: .idle)
        #expect(SessionReconciler.apply(.paneUpdated(update), to: &session) == .changed)
        update.agentStatus = .working
        #expect(SessionReconciler.apply(.paneUpdated(update), to: &session).contains(.needsResync))
    }

    /// A pane shows the name an integration reported for its agent, and keeps herdr's id for code that asks which agent it is.
    @Test func aReportedAgentNameIsShownAndHerdrsIDKept() throws {
        let created = #"{"event":"pane_created","data":{"pane":{"pane_id":"w1:p1","workspace_id":"w1","tab_id":"w1:t1","agent":"claude","display_agent":"Claude","agent_status":"idle"}}}"#
        var session = SessionSnapshot()
        _ = SessionReconciler.apply(HerdrEvent.decode(line: Data(created.utf8)), to: &session)
        var pane = try #require(session.pane(PaneID("w1:p1")))
        #expect(pane.agent == "claude")
        #expect(pane.agentName == "Claude")
        let status = HerdrEvent.paneAgentStatusChanged(
            PaneID("w1:p1"), status: .working, agent: "claude", displayAgent: nil, title: nil
        )
        _ = SessionReconciler.apply(status, to: &session)
        pane = try #require(session.pane(PaneID("w1:p1")))
        #expect(pane.agent == "claude" && pane.agentName == "Claude", "a status change without a name keeps the reported one")
    }

    @Test func aSnapshotOlderThanAPaneUpdateDoesNotTakeItBack() {
        let workspace = WorkspaceID("w1")
        let tab = TabID("w1:t1")
        let newer = Pane(id: PaneID("p"), workspaceID: workspace, tabID: tab, title: "new", revision: 9)
        let older = Pane(id: PaneID("p"), workspaceID: workspace, tabID: tab, title: "old", revision: 8)
        let merged = SessionReconciler.merge(SessionSnapshot(panes: [older]), over: SessionSnapshot(panes: [newer]))
        #expect(merged.panes.first?.title == "new")
    }

    @Test func undecodableAsksForAResyncAndUnknownDoesNot() {
        var session = SessionSnapshot()
        #expect(SessionReconciler.apply(.undecodable("x"), to: &session) == .needsResync)
        #expect(SessionReconciler.apply(.unknown("x"), to: &session) == [])
    }
}

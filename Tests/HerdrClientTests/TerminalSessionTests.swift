import DesignSystem
import Domain
@testable import FeatureTerminal
import Fleet
import Foundation
@testable import HerdrClient
import HostLink
import MachineRuntime
import os
import TerminalBackend
import Testing

// `TerminalHub` and sessions with a fake stream and a fake renderer: frames in, commands out, and what happens at each kind of
// ending. The same behavior against real herdr and real surfaces is in `Tests/SSHKitTests/TerminalE2ETests.swift`.

/// Control streams on demand, each scripted by the test.
actor FakeControlHost {
    private(set) var commands: [String] = []
    private(set) var streams: [FakeStream] = []
    var hangExec = false
    var execFailure: HostLinkError?
    /// Called with each new stream.
    var autoFrame = true
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func set(hang: Bool = false, failure: HostLinkError? = nil, autoFrame: Bool = true) {
        hangExec = hang
        execFailure = failure
        self.autoFrame = autoFrame
    }

    func opened(_ command: String) async throws -> FakeStream {
        commands.append(command)
        if let execFailure { throw execFailure }
        if hangExec {
            try await Task.sleep(for: .seconds(600))
            throw HostLinkError.cancelled
        }
        let stream = FakeStream(server: nil)
        streams.append(stream)
        if autoFrame { await stream.feed(Self.frame(seq: 1, full: true, text: "hello")) }
        return stream
    }

    static func frame(seq: UInt64, full: Bool = false, text: String = "x") -> Data {
        let bytes = Data(text.utf8).base64EncodedString()
        return Data(
            #"{"type":"terminal.frame","seq":\#(seq),"encoding":"ansi","width":80,"height":24,"full":\#(full),"bytes":"\#(bytes)"}"#.utf8
        ) + Data("\n".utf8)
    }

    static func closed(_ reason: String) -> Data {
        Data(#"{"type":"terminal.closed","reason":"\#(reason)"}"#.utf8) + Data("\n".utf8)
    }

    var openCount: Int {
        get async {
            var count = 0
            for stream in streams where await !stream.isClosed { count += 1 }
            return count
        }
    }
}

struct FakeControlLink: HostLink {
    let host: FakeControlHost
    let rpc: FakeHerdr

    func openSocket(_ path: RemotePath) async throws -> any ByteStream { try await FakeLink(server: rpc).openSocket(path) }
    func exec(_ command: RemoteCommand) async throws -> any ByteStream { try await host.opened(command.commandLine) }
    func fileSystem() async throws -> any RemoteFileSystem { throw HostLinkError.channelRefused("no") }
}

/// A fleet of one machine, whose state the test sets.
actor FakeTerminalFleet: FleetControlling {
    private var current: FleetSnapshot
    private var observers: [AsyncStream<FleetSnapshot>.Continuation] = []
    let machine: MachineID
    let link: FakeControlLink
    var accessFailure: (any Error)?
    var serverVersion = "0.9.3"
    /// As herdr's endpoint says: a program's OSC 52 reaches this device.
    var copiesArrive = false

    init(machine: MachineID, link: FakeControlLink, panes: [Pane]) {
        self.machine = machine
        self.link = link
        var snapshot = MachineSnapshot(machine: machine, name: "box", session: "nyatest")
        snapshot.connection = .online
        snapshot.onlineEpoch = 1
        snapshot.session = Self.session(panes)
        current = FleetSnapshot(machines: [snapshot], generation: 1)
    }

    static func session(_ panes: [Pane]) -> SessionSnapshot {
        SessionSnapshot(panes: panes)
    }

    func setAccessFailure(_ failure: (any Error)?) { accessFailure = failure }
    func useOldServer() { serverVersion = "0.9.0" }
    func letCopiesArrive() { copiesArrive = true }

    func change(_ body: @Sendable (inout MachineSnapshot) -> Void) {
        var machine = current.machines[0]
        body(&machine)
        current = FleetSnapshot(machines: [machine], generation: current.generation + 1)
        for observer in observers { observer.yield(current) }
    }

    func updates() async -> AsyncStream<FleetSnapshot> {
        let (stream, continuation) = AsyncStream.makeStream(of: FleetSnapshot.self, bufferingPolicy: .bufferingNewest(1))
        continuation.yield(current)
        observers.append(continuation)
        return stream
    }

    func currentSnapshot() async -> FleetSnapshot { current }
    func retry(_ machine: MachineID) async {}
    func retryBackingOff() async {}
    func perform(_ operation: WorkspaceOperation, on machine: MachineID) async throws -> WorkspaceOperationOutcome {
        WorkspaceOperationOutcome()
    }

    func startServer(on machine: MachineID) async throws {}

    func terminalAccess(for machine: MachineID) async throws -> TerminalAccess {
        if let accessFailure { throw accessFailure }
        let client = HerdrClient(
            link: link,
            endpoint: HerdrEndpoint(transport: .socket(RemotePath("/h/.config/herdr/sessions/nyatest/herdr.sock")), session: "nyatest")
        )
        let server = HerdrServerInfo(versionText: serverVersion, protocolVersion: 22)
        guard copiesArrive else {
            return client.terminalAccess(machine: machine, server: server, herdrPath: "/bin/herdr", session: "nyatest")
        }
        return TerminalAccess(
            machine: machine, link: link, server: server.backendInfo.adding(capability: BackendInfo.programCopiesCapability),
            opener: HerdrTerminalOpener(link: link, herdrPath: "/bin/herdr", session: "nyatest"),
            scroll: HerdrScrollWatcher(client: client),
            command: { HerdrEndpoint.command(herdrPath: "/bin/herdr", session: "nyatest", $0) }
        )
    }
}

final class FakeFeed: TerminalFeed, Sendable {
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var received = Data()
        var handler: (@Sendable (Bool) -> Void)?
    }

    var received: Data { state.withLock(\.received) }
    var hasHandler: Bool { state.withLock { $0.handler != nil } }

    func receive(_ data: Data) {
        state.withLock { $0.received.append(data) }
    }

    func setBacklogHandler(highWater: Int, lowWater: Int, _ handler: (@Sendable (Bool) -> Void)?) {
        state.withLock { $0.handler = handler }
    }

    func backlog(_ isBacklogged: Bool) {
        state.withLock(\.handler)?(isBacklogged)
    }
}

@MainActor
final class FakeRenderer: TerminalRendering {
    let fake = FakeFeed()
    let events: TerminalRendererEvents
    var feed: any TerminalFeed { fake }
    let platformView = NyaPlatformView()
    var fontSize: Float? = 13
    var visible = true
    private(set) var focusCount = 0

    init(events: TerminalRendererEvents) {
        self.events = events
    }

    func focus() -> Bool {
        focusCount += 1
        return true
    }

    func setVisible(_ visible: Bool) { self.visible = visible }
    func setFontSize(_ points: Float?) { fontSize = points }
    func viewportText() -> String? { String(decoding: fake.received, as: UTF8.self) }
    func waitUntilParsed() {}
    func typeText(_ text: String) -> Bool { false }
}

@MainActor
final class FakeRenderers: TerminalRendererMaking {
    private(set) var made: [FakeRenderer] = []
    private(set) var applied = 0

    func makeRenderer(events: TerminalRendererEvents) -> any TerminalRendering {
        let renderer = FakeRenderer(events: events)
        made.append(renderer)
        return renderer
    }

    func apply(_ preferences: TerminalPreferences) { applied += 1 }
}

/// A hub over fakes, with timings short enough to watch them end.
@MainActor
struct TerminalRig {
    let machine = MachineID()
    let host = FakeControlHost()
    let rpc: FakeHerdr
    let renderers = FakeRenderers()
    let fleet: FakeTerminalFleet
    let hub: TerminalHub
    let panes: [Pane]

    init(panes count: Int = 1, configure: (inout TerminalLimits) -> Void = { _ in }) async throws {
        let panes = (1...count).map { index in
            Pane(
                id: PaneID("w1:p\(index)"), terminalID: TerminalID(rawValue: "term_\(index)"), workspaceID: WorkspaceID("w1"),
                tabID: TabID("w1:t1")
            )
        }
        self.panes = panes
        rpc = try FakeHerdr()
        fleet = FakeTerminalFleet(machine: machine, link: FakeControlLink(host: host, rpc: rpc), panes: panes)
        var limits = TerminalLimits()
        limits.resizeDebounce = .milliseconds(5)
        limits.backoff = BackoffPolicy(base: .milliseconds(10), maximum: .milliseconds(40), jitter: 0)
        limits.maxReattachAttempts = 4
        limits.hiddenGrace = .milliseconds(40)
        limits.releaseTimeout = .milliseconds(100)
        configure(&limits)
        hub = TerminalHub(fleet: fleet, renderers: renderers, preferences: TerminalPreferences(directory: nil), limits: limits)
        hub.start()
        // The fleet's first snapshot reaches the hub before anything is shown.
        try await Task.sleep(for: .milliseconds(5))
    }

    func key(_ index: Int = 0) -> TerminalPaneKey { TerminalPaneKey(machine: machine, pane: panes[index].id) }

    func context(_ index: Int = 0, selected: Bool = true) -> TerminalPaneContext {
        TerminalPaneContext(machine: machine, pane: panes[index], isSelected: selected, isLive: true)
    }

    /// As `TerminalPaneView` does when it appears, and the surface then reports its size.
    func show(_ index: Int = 0, selected: Bool = true, grid: TerminalGrid = TerminalGrid(columns: 80, rows: 24)) -> FakeRenderer? {
        let session = hub.session(for: key(index))
        let renderer = session.ensureRenderer() as? FakeRenderer
        hub.paneAppeared(context(index, selected: selected))
        renderer?.events.onGrid(grid)
        return renderer
    }

    func hide(_ index: Int = 0) { hub.paneDisappeared(key(index)) }

    func session(_ index: Int = 0) -> TerminalPaneSession { hub.session(for: key(index)) }

    func waitForStatus(_ status: TerminalPaneStatus, pane: Int = 0) async throws {
        let session = session(pane)
        try await eventually("status \(status)") { await MainActor.run { session.status == status } }
    }

    func stream(_ index: Int) async -> FakeStream { await host.streams[index] }

    func written(on stream: FakeStream) async -> [String] { await stream.writtenLines }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct TerminalSessionTests {
    @Test func aShownPaneAttachesWithTakeoverAtItsSizeAndGoesLive() async throws {
        let rig = try await TerminalRig()
        let renderer = rig.show(grid: TerminalGrid(columns: 100, rows: 30))
        try await rig.waitForStatus(.live)
        let command = try #require(await rig.host.commands.first)
        #expect(command.contains("'--session' 'nyatest'"))
        #expect(command.contains("'terminal' 'session' 'control' 'term_1' '--takeover' '--cols' '100' '--rows' '30'"))
        // The first frame is full, so whatever an older attach left is cleared in front of it.
        let received = String(decoding: try #require(renderer).fake.received, as: UTF8.self)
        #expect(received.hasPrefix("\u{1b}[?2026h\u{1b}[0m\u{1b}[H\u{1b}[2J"))
        #expect(received.hasSuffix("hello"))
        await rig.hub.stop()
    }

    @Test func incrementalFramesAreFedAsTheyAre() async throws {
        let rig = try await TerminalRig()
        let renderer = try #require(rig.show())
        try await rig.waitForStatus(.live)
        let stream = await rig.stream(0)
        let before = renderer.fake.received.count
        await stream.feed(FakeControlHost.frame(seq: 2, text: "next"))
        try await eventually("the frame") { await MainActor.run { renderer.fake.received.count == before + 4 } }
        await rig.hub.stop()
    }

    @Test func keysGoOutAsTheyArePressedAndNotWhileUnattached() async throws {
        let rig = try await TerminalRig()
        let renderer = try #require(rig.show())
        renderer.events.onInput(Data("before".utf8))
        try await rig.waitForStatus(.live)
        renderer.events.onInput(Data("ls\r".utf8))
        let stream = await rig.stream(0)
        try await eventually("the input") { await stream.writtenLines.contains { $0.contains("terminal.input") && $0.contains("ls") } }
        #expect(await !stream.writtenLines.contains { $0.contains("before") })
        await rig.hub.stop()
    }

    @Test func aStaleMachineTakesNoInput() async throws {
        let rig = try await TerminalRig()
        let renderer = try #require(rig.show())
        try await rig.waitForStatus(.live)
        rig.hub.contextChanged(TerminalPaneContext(machine: rig.machine, pane: rig.panes[0], isSelected: true, isLive: false))
        renderer.events.onInput(Data("stale".utf8))
        try await Task.sleep(for: .milliseconds(30))
        let stream = await rig.stream(0)
        #expect(await !stream.writtenLines.contains { $0.contains("stale") })
        await rig.hub.stop()
    }

    @Test func resizeIsDebouncedAndOnlySentWhenDifferent() async throws {
        let rig = try await TerminalRig()
        let renderer = try #require(rig.show())
        try await rig.waitForStatus(.live)
        for width in 81...100 { renderer.events.onGrid(TerminalGrid(columns: UInt16(width), rows: 24)) }
        renderer.events.onGrid(TerminalGrid(columns: 100, rows: 24))
        let stream = await rig.stream(0)
        try await eventually("the resize") { await stream.writtenLines.contains { $0.contains("terminal.resize") } }
        try await Task.sleep(for: .milliseconds(50))
        let resizes = await stream.writtenLines.filter { $0.contains("terminal.resize") }
        #expect(resizes.count == 1 && resizes[0].contains("100"), "\(resizes)")
        await rig.hub.stop()
    }

    @Test func takenOverStopsAndNothingRetriesUntilAPersonSays() async throws {
        let rig = try await TerminalRig()
        _ = rig.show()
        try await rig.waitForStatus(.live)
        await rig.stream(0).feed(FakeControlHost.closed("terminal attach taken over"))
        try await rig.waitForStatus(.takenOver)
        try await Task.sleep(for: .milliseconds(150))
        #expect(await rig.host.commands.count == 1)
        // A machine coming back is no invitation.
        await rig.fleet.change { $0.connection = .backoff(BackoffInfo(failure: .disconnected("x"), attempt: 1, retryAt: Date())) }
        await rig.fleet.change {
            $0.connection = .online
            $0.onlineEpoch += 1
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await rig.host.commands.count == 1)
        #expect(rig.session().status == .takenOver)
        rig.hub.reattach(rig.key())
        try await rig.waitForStatus(.live)
        #expect(await rig.host.commands.count == 2)
        await rig.hub.stop()
    }

    @Test func aClosedPaneAndAnExitedShellStop() async throws {
        for (reason, status) in [
            ("terminal attach ended: terminal term_1 not found", TerminalPaneStatus.paneClosed),
            ("terminal session control failed: terminal target term_1 not found", .paneClosed),
            ("terminal term_1 exited", .processExited)
        ] {
            let rig = try await TerminalRig()
            _ = rig.show()
            try await rig.waitForStatus(.live)
            await rig.stream(0).feed(FakeControlHost.closed(reason))
            try await rig.waitForStatus(status)
            try await Task.sleep(for: .milliseconds(80))
            #expect(await rig.host.commands.count == 1, "\(reason) must not retry")
            #expect(rig.session().hasStream == false)
            await rig.hub.stop()
        }
    }

    @Test func aStoppedServerWaitsForTheMachineWithoutPolling() async throws {
        let rig = try await TerminalRig()
        _ = rig.show()
        try await rig.waitForStatus(.live)
        await rig.stream(0).feed(FakeControlHost.closed("server is shutting down"))
        try await rig.waitForStatus(.serverStopped)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await rig.host.commands.count == 1)
        // Even with the machine still saying online, which it does for a moment.
        await rig.fleet.change { $0.connection = .connecting(attempt: 1) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(rig.session().status == .serverStopped)
        await rig.fleet.change {
            $0.connection = .online
            $0.onlineEpoch += 1
        }
        try await rig.waitForStatus(.live)
        #expect(await rig.host.commands.count == 2)
        await rig.hub.stop()
    }

    @Test func aComebackTooQuickToSeeIsStillSeen() async throws {
        let rig = try await TerminalRig()
        _ = rig.show()
        try await rig.waitForStatus(.live)
        await rig.stream(0).feed(FakeControlHost.closed("server is shutting down"))
        try await rig.waitForStatus(.serverStopped)
        // No snapshot ever showed it offline. The epoch says it was.
        await rig.fleet.change { $0.onlineEpoch += 1 }
        try await rig.waitForStatus(.live)
        await rig.hub.stop()
    }

    /// The machine came back before the stream's end was read, as a Local machine's server stop and start can in milliseconds. The
    /// pane waited for an online count after the new one, which never came, and stayed "server stopped" on a live machine.
    @Test func aComebackSeenBeforeTheEndIsNotWaitedForAgain() async throws {
        let rig = try await TerminalRig()
        _ = rig.show()
        try await rig.waitForStatus(.live)
        await rig.fleet.change { $0.onlineEpoch += 1 }
        try await Task.sleep(for: .milliseconds(30))
        await rig.stream(0).feed(FakeControlHost.closed("server is shutting down"))
        try await eventually("a second attach") { await rig.host.commands.count == 2 }
        try await rig.waitForStatus(.live)
        await rig.hub.stop()
    }

    @Test func aLostConnectionReattachesWithTakeover() async throws {
        let rig = try await TerminalRig()
        _ = rig.show()
        try await rig.waitForStatus(.live)
        await rig.stream(0).finish(failure: .disconnected("cut"))
        try await eventually("a second attach") { await rig.host.commands.count == 2 }
        try await rig.waitForStatus(.live)
        let last = try #require(await rig.host.commands.last)
        #expect(last.contains("'--takeover'"))
        await rig.hub.stop()
    }

    @Test func aMachineThatIsGoneMeansWaitingNotPolling() async throws {
        let rig = try await TerminalRig()
        _ = rig.show()
        try await rig.waitForStatus(.live)
        await rig.fleet.change { $0.connection = .backoff(BackoffInfo(failure: .disconnected("x"), attempt: 1, retryAt: Date())) }
        await rig.stream(0).finish(failure: .disconnected("cut"))
        try await rig.waitForStatus(.offline)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await rig.host.commands.count == 1)
        await rig.fleet.change {
            $0.connection = .online
            $0.onlineEpoch += 1
        }
        try await rig.waitForStatus(.live)
        await rig.hub.stop()
    }

    @Test func repeatedFailuresAreBoundedAndThenWaitForAPerson() async throws {
        let rig = try await TerminalRig()
        await rig.host.set(failure: .disconnected("no"))
        _ = rig.show()
        try await eventually("giving up") {
            await MainActor.run {
                if case .failed = rig.session().status { return true }
                return false
            }
        }
        let tries = await rig.host.commands.count
        #expect(tries == 4, "maxReattachAttempts")
        try await Task.sleep(for: .milliseconds(120))
        #expect(await rig.host.commands.count == tries, "and then it stays stopped")
        await rig.host.set()
        rig.hub.reattach(rig.key())
        try await rig.waitForStatus(.live)
        await rig.hub.stop()
    }

    @Test func aMissingBinaryIsSaidOnceAndNotRetried() async throws {
        let rig = try await TerminalRig()
        await rig.fleet.setAccessFailure(MachineCommandError.backendBinaryMissing)
        _ = rig.show()
        try await eventually("the failure") {
            await MainActor.run {
                if case .failed = rig.session().status { return true }
                return false
            }
        }
        #expect(await rig.host.commands.isEmpty)
        await rig.hub.stop()
    }

    @Test func aGapReattachesForAFullFrameAndNotInALoop() async throws {
        let rig = try await TerminalRig { $0.gapResyncInterval = .seconds(60) }
        _ = rig.show()
        try await rig.waitForStatus(.live)
        await rig.stream(0).feed(Data("garbage line\n".utf8))
        try await eventually("the resync") { await rig.host.commands.count == 2 }
        try await rig.waitForStatus(.live)
        // Within the interval another is put up with.
        await rig.stream(1).feed(Data("more garbage\n".utf8))
        try await Task.sleep(for: .milliseconds(80))
        #expect(await rig.host.commands.count == 2)
        #expect(rig.session().status == .live)
        await rig.hub.stop()
    }

    @Test func anOversizedLineIsAFailureThatReattaches() async throws {
        let rig = try await TerminalRig()
        _ = rig.show()
        try await rig.waitForStatus(.live)
        await rig.stream(0).feed(Data(repeating: UInt8(ascii: "x"), count: TerminalStream.maxLineBytes + 10))
        try await eventually("the reattach") { await rig.host.commands.count == 2 }
        await rig.hub.stop()
    }

    @Test func backpressureStopsReadingAndResumesAndHoldsNothing() async throws {
        let rig = try await TerminalRig()
        let renderer = try #require(rig.show())
        try await rig.waitForStatus(.live)
        let before = renderer.fake.received.count
        // The reader is waiting for its next record, so one more can arrive after the gate shuts.
        renderer.fake.backlog(true)
        let stream = await rig.stream(0)
        await stream.feed(FakeControlHost.frame(seq: 2, text: "A"))
        try await eventually("the frame in flight") { await MainActor.run { renderer.fake.received.count == before + 1 } }
        for seq in UInt64(3)..<203 { await stream.feed(FakeControlHost.frame(seq: seq, text: "B")) }
        try await Task.sleep(for: .milliseconds(60))
        #expect(renderer.fake.received.count == before + 1, "nothing is read while shut")
        renderer.fake.backlog(false)
        try await eventually("the rest") { await MainActor.run { renderer.fake.received.count == before + 201 } }
        await rig.hub.stop()
    }

    @Test func stoppingWhileBackloggedDoesNotHang() async throws {
        let rig = try await TerminalRig()
        let renderer = try #require(rig.show())
        try await rig.waitForStatus(.live)
        renderer.fake.backlog(true)
        await rig.stream(0).feed(FakeControlHost.frame(seq: 2))
        try await Task.sleep(for: .milliseconds(20))
        await rig.hub.stop()
        #expect(await rig.host.openCount == 0)
    }

    @Test func pasteGoesOutAsOneMessage() async throws {
        let rig = try await TerminalRig()
        _ = rig.show()
        try await rig.waitForStatus(.live)
        try rig.session().pasteText("a\nb")
        let stream = await rig.stream(0)
        try await eventually("the paste") { await stream.writtenLines.contains { $0.contains("[200~") } }
        let line = try #require(await stream.writtenLines.first { $0.contains("[200~") })
        #expect(line.contains("[201~"))
        await rig.hub.stop()
    }

    @Test func mouseOnlyWhereTheServerHasIt() async throws {
        let rig = try await TerminalRig()
        let renderer = try #require(rig.show())
        try await rig.waitForStatus(.live)
        renderer.events.onPointer(TerminalPointerEvent(
            action: .press, button: .left, cell: TerminalCell(column: 1, row: 1), modifiers: []
        ))
        let stream = await rig.stream(0)
        try await eventually("the mouse") { await stream.writtenLines.contains { $0.contains("terminal.mouse") } }
        await rig.hub.stop()
    }

    @Test func noMouseOnAnOldServer() async throws {
        let rig = try await TerminalRig()
        await rig.fleet.useOldServer()
        let renderer = try #require(rig.show())
        try await rig.waitForStatus(.live)
        try await Task.sleep(for: .milliseconds(20))
        renderer.events.onPointer(TerminalPointerEvent(
            action: .press, button: .left, cell: TerminalCell(column: 1, row: 1), modifiers: []
        ))
        rig.session().sendInput(Data("sentinel".utf8))
        let stream = await rig.stream(0)
        try await eventually("what came after") { await stream.writtenLines.contains { $0.contains("sentinel") } }
        #expect(await !stream.writtenLines.contains { $0.contains("terminal.mouse") })
        await rig.hub.stop()
    }

    /// The bug a person met: a server without `terminal.mouse` ignored every click, and nothing said so. A press says it once per
    /// attach, naming the server's version and the first with the mouse, and goes away by itself.
    @Test func aClickThatCannotArriveIsSaidOnce() async throws {
        let rig = try await TerminalRig { $0.mouseNoticeDuration = .milliseconds(300) }
        await rig.fleet.useOldServer()
        let renderer = try #require(rig.show())
        try await rig.waitForStatus(.live)
        let gate = rig.session().mouse
        #expect(gate.notice == nil, "nothing is said before a click")
        let press = TerminalPointerEvent(action: .press, button: .left, cell: TerminalCell(column: 1, row: 1), modifiers: [])
        renderer.events.onPointer(TerminalPointerEvent(
            action: .drag, button: .left, cell: TerminalCell(column: 2, row: 1), modifiers: []
        ))
        #expect(gate.notice == nil, "only a press speaks")
        renderer.events.onPointer(press)
        #expect(gate.notice == TerminalMouseNotice(serverVersion: "0.9.0", minimumVersion: "0.9.2"))
        try await eventually("the notice to go by itself") { await MainActor.run { gate.notice == nil } }
        renderer.events.onPointer(press)
        #expect(gate.notice == nil, "once per attach")
        await rig.hub.stop()
    }

    /// Claude Code on this Mac selects and copies by itself, so a plain drag there is its alone. On another machine, or for another
    /// program, the surface keeps its own selection.
    @Test func onlyClaudeCodeOnThisMacTakesPlainDrags() async throws {
        let rig = try await TerminalRig()
        let renderer = try #require(rig.show())
        try await rig.waitForStatus(.live)
        let takes = renderer.events.programTakesPlainDrags
        #expect(!takes(), "a shell on another machine")
        await rig.fleet.change { $0.isLocal = true }
        try await eventually("the hub to see this Mac") { await MainActor.run { rig.session().machineIsLocal } }
        #expect(!takes(), "a shell on this Mac")
        let claude = Self.claude(rig.panes[0])
        await rig.fleet.change { $0.session = FakeTerminalFleet.session([claude]) }
        try await eventually("Claude Code on this Mac") { await MainActor.run { takes() } }
        let named = { var pane = claude; pane.agentDisplayName = "Claude"; return pane }()
        await rig.fleet.change { $0.session = FakeTerminalFleet.session([named]) }
        try await eventually("the name an integration reported") {
            await MainActor.run { rig.session().pane?.agentDisplayName == "Claude" }
        }
        #expect(takes(), "Claude Code under the name an integration reported for it")
        await rig.fleet.change { $0.isLocal = false }
        try await eventually("Claude Code on another machine") { await MainActor.run { !takes() } }
        await rig.hub.stop()
    }

    /// Over a connection that hands on a program's copies, as herdr's endpoint does, Claude Code on another machine copies by
    /// itself too, and a plain drag is its alone there.
    @Test func claudeCodeElsewhereTakesPlainDragsWhereItsCopiesArrive() async throws {
        let rig = try await TerminalRig()
        await rig.fleet.letCopiesArrive()
        let claude = Self.claude(rig.panes[0])
        await rig.fleet.change { $0.session = FakeTerminalFleet.session([claude]) }
        let renderer = try #require(rig.show())
        try await rig.waitForStatus(.live)
        #expect(!rig.session().machineIsLocal)
        try await eventually("Claude Code over SSH") { await MainActor.run { renderer.events.programTakesPlainDrags() } }
        await rig.hub.stop()
    }

    /// Where a press cannot reach the program, a drag that skipped the surface would do nothing at all.
    @Test func noPlainDragsForAProgramThePressCannotReach() async throws {
        let rig = try await TerminalRig()
        await rig.fleet.useOldServer()
        let claude = Self.claude(rig.panes[0])
        await rig.fleet.change {
            $0.isLocal = true
            $0.session = FakeTerminalFleet.session([claude])
        }
        let renderer = try #require(rig.show())
        try await rig.waitForStatus(.live)
        #expect(rig.session().machineIsLocal && rig.session().pane?.agent == "claude")
        #expect(!renderer.events.programTakesPlainDrags())
        await rig.hub.stop()
    }

    private static func claude(_ pane: Pane) -> Pane {
        var pane = pane
        pane.agent = "claude"
        return pane
    }

    /// A server with the mouse never shows the notice.
    @Test func aServerWithTheMouseSaysNothing() async throws {
        let rig = try await TerminalRig()
        let renderer = try #require(rig.show())
        try await rig.waitForStatus(.live)
        renderer.events.onPointer(TerminalPointerEvent(
            action: .press, button: .left, cell: TerminalCell(column: 1, row: 1), modifiers: []
        ))
        #expect(rig.session().mouse.notice == nil)
        await rig.hub.stop()
    }
}

@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct TerminalHubTests {
    /// SwiftUI may show a pane's replacement view before the view it replaces disappears. The pane is still on screen, and must not
    /// be parked for it: a Mac workspace whose only pane never went live, after the restructure.
    @Test func aReplacementViewKeepsThePaneOnScreen() async throws {
        let rig = try await TerminalRig()
        _ = rig.show()
        try await rig.waitForStatus(.live)
        _ = rig.show()
        rig.hide()
        try await Task.sleep(for: .milliseconds(200))
        #expect(rig.session().status == .live, "the pane was parked while a view of it was on screen")
        #expect(rig.session().hasStream)
        rig.hide()
        try await rig.waitForStatus(.parked)
        await rig.hub.stop()
    }

    @Test func theLimitHoldsAndTheRestSayWhy() async throws {
        let rig = try await TerminalRig(panes: 5) { $0.maxAttachedPerMachine = 3 }
        for index in 0..<5 { _ = rig.show(index, selected: index == 0) }
        try await eventually("three streams") { await rig.host.commands.count == 3 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await rig.host.commands.count == 3)
        #expect(rig.hub.attachedCount == 3)
        let statuses = (0..<5).map { rig.session($0).status }
        #expect(statuses.filter { $0 == .waitingForSlot }.count == 2, "\(statuses)")
        #expect(rig.session(0).status != .waitingForSlot, "the selected one goes first")
        await rig.hub.stop()
    }

    @Test func aPersonCanChooseAPaneOverTheLimit() async throws {
        let rig = try await TerminalRig(panes: 3) { $0.maxAttachedPerMachine = 2 }
        for index in 0..<3 { _ = rig.show(index, selected: false) }
        let waiting = try #require((0..<3).first { rig.session($0).status == .waitingForSlot })
        rig.hub.reattach(rig.key(waiting))
        try await rig.waitForStatus(.live, pane: waiting)
        try await eventually("the limit to hold again") { await MainActor.run { rig.hub.attachedCount == 2 } }
        await rig.hub.stop()
    }

    @Test func hidingFreesASlotForWhoeverWaits() async throws {
        let rig = try await TerminalRig(panes: 3) { $0.maxAttachedPerMachine = 2 }
        for index in 0..<3 { _ = rig.show(index, selected: index == 0) }
        let waiting = try #require((0..<3).first { rig.session($0).status == .waitingForSlot })
        let visible = (0..<3).first { $0 != waiting && $0 != 0 } ?? 0
        rig.hide(visible)
        try await rig.waitForStatus(.live, pane: waiting)
        await rig.hub.stop()
    }

    @Test func aHiddenPaneKeepsItsStreamForAWhileThenParks() async throws {
        let rig = try await TerminalRig { $0.hiddenGrace = .milliseconds(80) }
        _ = rig.show()
        try await rig.waitForStatus(.live)
        rig.hide()
        try await Task.sleep(for: .milliseconds(20))
        #expect(rig.session().hasStream, "within the grace period")
        let stream = await rig.stream(0)
        try await eventually("the release") { await stream.writtenLines.contains { $0.contains("terminal.release") } }
        await stream.feed(FakeControlHost.closed("detached"))
        try await rig.waitForStatus(.parked)
        try await eventually("the channel closed") { await stream.isClosed }
        await rig.hub.stop()
    }

    @Test func comingBackWithinGraceDoesNotReattach() async throws {
        let rig = try await TerminalRig { $0.hiddenGrace = .milliseconds(200) }
        _ = rig.show()
        try await rig.waitForStatus(.live)
        rig.hide()
        try await Task.sleep(for: .milliseconds(20))
        _ = rig.show()
        try await Task.sleep(for: .milliseconds(250))
        #expect(await rig.host.commands.count == 1)
        #expect(rig.session().status == .live)
        await rig.hub.stop()
    }

    @Test func aServerThatIgnoresReleaseIsClosedAnyway() async throws {
        let rig = try await TerminalRig {
            $0.hiddenGrace = .milliseconds(10)
            $0.releaseTimeout = .milliseconds(30)
        }
        _ = rig.show()
        try await rig.waitForStatus(.live)
        rig.hide()
        let stream = await rig.stream(0)
        try await eventually("the channel closed") { await stream.isClosed }
        try await rig.waitForStatus(.parked)
        await rig.hub.stop()
    }

    @Test func backgroundReleasesEverythingAndForegroundBringsBackWhatIsOnScreen() async throws {
        let rig = try await TerminalRig()
        _ = rig.show()
        try await rig.waitForStatus(.live)
        rig.hub.setSceneActive(false)
        let stream = await rig.stream(0)
        try await eventually("the release") { await stream.writtenLines.contains { $0.contains("terminal.release") } }
        await stream.feed(FakeControlHost.closed("detached"))
        try await eventually("no stream") { await MainActor.run { rig.session().hasStream == false } }
        rig.hub.setSceneActive(true)
        try await rig.waitForStatus(.live)
        #expect(await rig.host.commands.count == 2)
        await rig.hub.stop()
    }

    @Test func aPaneGoneFromTheSessionEndsItsSession() async throws {
        let rig = try await TerminalRig()
        _ = rig.show()
        try await rig.waitForStatus(.live)
        await rig.fleet.change { $0.session = FakeTerminalFleet.session([]) }
        try await eventually("the session gone") { await MainActor.run { rig.hub.sessionCount == 0 } }
        try await eventually("its channel closed") { await rig.host.openCount == 0 }
        await rig.hub.stop()
    }

    @Test func whileStaleAMissingPaneProvesNothing() async throws {
        let rig = try await TerminalRig()
        _ = rig.show()
        try await rig.waitForStatus(.live)
        await rig.fleet.change {
            $0.connection = .connecting(attempt: 1)
            $0.session = FakeTerminalFleet.session([])
        }
        try await Task.sleep(for: .milliseconds(40))
        #expect(rig.hub.sessionCount == 1)
        await rig.hub.stop()
    }

    @Test func anotherTerminalBehindThePaneMeansANewAttach() async throws {
        let rig = try await TerminalRig()
        _ = rig.show()
        try await rig.waitForStatus(.live)
        var changed = rig.panes[0]
        changed.terminalID = TerminalID(rawValue: "term_new")
        let moved = changed
        await rig.fleet.change { $0.session = FakeTerminalFleet.session([moved]) }
        try await eventually("the new attach") { await rig.host.commands.count == 2 }
        #expect(await rig.host.commands.last?.contains("term_new") == true)
        await rig.hub.stop()
    }

    @Test func stoppingEndsEverythingEvenAHungExec() async throws {
        let rig = try await TerminalRig(panes: 2) { $0.releaseTimeout = .milliseconds(30) }
        _ = rig.show(0)
        try await rig.waitForStatus(.live)
        await rig.host.set(hang: true)
        _ = rig.show(1, selected: false)
        try await eventually("the hung exec") { await rig.host.commands.count == 2 }
        await rig.hub.stop()
        #expect(await rig.host.openCount == 0)
        #expect(rig.hub.sessionCount == 0)
    }

    @Test func aPinchChangesThePreferenceAndEverySurface() async throws {
        let rig = try await TerminalRig()
        let renderer = try #require(rig.show())
        renderer.events.onFontSize(20)
        #expect(rig.hub.preferences.fontSize == 20)
        #expect(rig.renderers.applied == 1)
        rig.hub.changeFontSize(by: 2)
        #expect(rig.hub.preferences.fontSize == 22)
        rig.hub.resetFontSize()
        #expect(rig.hub.preferences.fontSize == nil)
        await rig.hub.stop()
    }

    @Test func clickingANeighborMovesTheSelectionButSelectingDoesNotComeBackRound() async throws {
        let rig = try await TerminalRig(panes: 2)
        let gained = Recorder<PaneID>()
        rig.hub.focusGained = { key in Task { await gained.add(key.pane) } }
        let first = try #require(rig.show(0, selected: true))
        let second = try #require(rig.show(1, selected: false))
        first.events.onFocus()
        second.events.onFocus()
        try await Task.sleep(for: .milliseconds(20))
        #expect(await gained.items == [rig.panes[1].id])
        await rig.hub.stop()
    }

    @Test func oldSurfacesGoWhenTooManyAreKept() async throws {
        let rig = try await TerminalRig(panes: 4) {
            $0.maxRetainedSurfaces = 1
            $0.hiddenGrace = .milliseconds(5)
            $0.releaseTimeout = .milliseconds(10)
        }
        for index in 0..<4 { _ = rig.show(index, selected: false) }
        for index in 0..<4 { rig.hide(index) }
        try await eventually("all parked and evicted") {
            await MainActor.run { (0..<4).filter { rig.session($0).hasRenderer }.count <= 1 }
        }
        // The surface comes back when wanted.
        _ = rig.show(0)
        #expect(rig.session(0).hasRenderer)
        await rig.hub.stop()
    }
}

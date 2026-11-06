import Domain
import Fleet
import Foundation
import HostLink
import MachineRuntime
import Testing

/// Gives each host its own fake server, so that machines can fail separately.
actor FleetLinks: MachineLinkFactory {
    private var servers: [MachineID: FakeHerdr] = [:]
    private(set) var made: [MachineID] = []
    private(set) var closed: [MachineID] = []
    /// A machine whose link takes forever to appear.
    var stuck: Set<MachineID> = []

    func server(for id: MachineID) throws -> FakeHerdr {
        if let server = servers[id] { return server }
        let server = try FakeHerdr()
        servers[id] = server
        return server
    }

    func makeLink(for host: Domain.Host) async -> MachineLinkHandle {
        made.append(host.id)
        // A failure here would be a bug in the test.
        let server = servers[host.id] ?? (try? FakeHerdr())
        guard let server else { return MachineLinkHandle(link: NoLink()) {} }
        servers[host.id] = server
        let id = host.id
        return MachineLinkHandle(link: FakeLink(server: server)) { [weak self] in await self?.noteClosed(id) }
    }

    private func noteClosed(_ id: MachineID) { closed.append(id) }
}

private struct NoLink: HostLink {
    func openSocket(_ path: RemotePath) async throws -> any ByteStream { throw HostLinkError.closed }
    func exec(_ command: RemoteCommand) async throws -> any ByteStream { throw HostLinkError.closed }
    func fileSystem() async throws -> any RemoteFileSystem { throw HostLinkError.closed }
}

private struct FleetHarness {
    let links = FleetLinks()
    let fleet: Fleet
    let hostInput: AsyncStream<[Domain.Host]>.Continuation

    init(configuration: TestConfiguration = quickConfiguration()) {
        let (stream, continuation) = AsyncStream.makeStream(of: [Domain.Host].self)
        hostInput = continuation
        fleet = Fleet(hosts: stream, backend: configuration.backend, links: links, configuration: configuration.runtime)
    }

    func until(_ what: String, _ condition: @Sendable (FleetSnapshot) -> Bool) async throws {
        try await eventually(what) { condition(await fleet.snapshot) }
    }

    func stop() async {
        hostInput.finish()
        await fleet.stop()
    }
}

@Suite(.timeLimit(.minutes(1))) struct FleetTests {
    @Test func followsTheHostList() async throws {
        let harness = FleetHarness()
        await harness.fleet.start()
        let first = testHost(name: "a")
        let second = testHost(name: "b")
        harness.hostInput.yield([first, second])
        try await harness.until("both online") { $0.onlineCount == 2 }
        #expect(await harness.fleet.snapshot.machines.map(\.name) == ["a", "b"])

        harness.hostInput.yield([second])
        try await harness.until("the removal") { $0.machines.map(\.name) == ["b"] }
        try await eventually("its link to close") { await harness.links.closed == [first.id] }
        await harness.stop()
    }

    /// A Local machine's snapshot says so, from the host, as its name: the terminal gives Claude Code its drags only there.
    @Test func aLocalHostsMachineSaysItIsLocal() async throws {
        let harness = FleetHarness()
        await harness.fleet.start()
        let local = Domain.Host.local(name: "this Mac", herdrSession: "nyatest")
        let remote = testHost(name: "b")
        harness.hostInput.yield([local, remote])
        try await harness.until("both listed") { $0.machines.count == 2 }
        let machines = await harness.fleet.snapshot.machines
        #expect(machines.map(\.isLocal) == [true, false])
        await harness.stop()
    }

    @Test func aDisabledHostIsListedOfflineAndNotConnected() async throws {
        let harness = FleetHarness()
        await harness.fleet.start()
        var host = testHost(name: "a")
        harness.hostInput.yield([host])
        try await harness.until("online") { $0.onlineCount == 1 }
        host.enabled = false
        harness.hostInput.yield([host])
        try await harness.until("offline") { $0.machines.first?.connection == .offline }
        #expect(await harness.fleet.snapshot.machines.first?.session == nil)
        let hostID = host.id
        try await eventually { await harness.links.closed == [hostID] }
        host.enabled = true
        harness.hostInput.yield([host])
        try await harness.until("online again") { $0.onlineCount == 1 }
        await harness.stop()
    }

    @Test func aNewNameKeepsTheConnectionAndNewSettingsDoNot() async throws {
        let harness = FleetHarness()
        await harness.fleet.start()
        var host = testHost(name: "a")
        harness.hostInput.yield([host])
        try await harness.until("online") { $0.onlineCount == 1 }
        host.name = "renamed"
        harness.hostInput.yield([host])
        try await harness.until("the new name") { $0.machines.first?.name == "renamed" }
        #expect(await harness.links.made.count == 1)
        host.herdrSession = "other"
        harness.hostInput.yield([host])
        try await eventually("a new link") { await harness.links.made.count == 2 }
        try await eventually("the old link to close") { await harness.links.closed.count == 1 }
        try await harness.until("online") { $0.machines.first?.connection == .online }
        await harness.stop()
    }

    /// A pane waits for an online count after the one it saw. A new runtime counting from 0 came back to that same count, and the
    /// pane waited for ever.
    @Test func newSettingsKeepCountingComebacks() async throws {
        let harness = FleetHarness()
        await harness.fleet.start()
        var host = testHost(name: "a")
        harness.hostInput.yield([host])
        try await harness.until("online") { $0.onlineCount == 1 }
        let before = try #require(await harness.fleet.snapshot.machines.first?.onlineEpoch)
        host.port += 1
        harness.hostInput.yield([host])
        try await eventually("a new link") { await harness.links.made.count == 2 }
        try await harness.until("online again") { $0.machines.first?.connection == .online }
        let after = try #require(await harness.fleet.snapshot.machines.first?.onlineEpoch)
        #expect(after > before, "\(before) then \(after)")
        #expect(await harness.fleet.snapshot.machines.first?.session != nil, "a fresh session, not the old one carried over")
        await harness.stop()
    }

    /// A reload keeps the last session on screen, stale, until the new runtime's first update. The fleet once published the machine
    /// with no session in between, and the workspace on screen dropped out for a moment.
    @Test func aReloadNeverShowsTheMachineWithoutItsSession() async throws {
        let harness = FleetHarness()
        await harness.fleet.start()
        let host = testHost(name: "a")
        harness.hostInput.yield([host])
        try await harness.until("online with a session") { $0.machines.first?.session != nil && $0.onlineCount == 1 }
        let before = try #require(await harness.fleet.snapshot.machines.first)
        // What the fleet says the moment the reload is done, before the new runtime has said anything.
        await harness.fleet.reload(host.id)
        let during = try #require(await harness.fleet.snapshot.machines.first)
        #expect(during.session == before.session, "published without its session during the reload")
        #expect(during.isStale && during.onlineEpoch == before.onlineEpoch)
        try await harness.until("online again") { $0.machines.first?.connection == .online }
        await harness.stop()
    }

    @Test func machinesFailIndependentlyAtTheSameTime() async throws {
        let harness = FleetHarness()
        let good = testHost(name: "good")
        let flaky = testHost(name: "flaky")
        let denied = testHost(name: "denied")
        let unreachable = testHost(name: "unreachable")
        let hung = testHost(name: "hung")
        let servers = [
            good.id: try await harness.links.server(for: good.id),
            flaky.id: try await harness.links.server(for: flaky.id),
            denied.id: try await harness.links.server(for: denied.id),
            unreachable.id: try await harness.links.server(for: unreachable.id),
            hung.id: try await harness.links.server(for: hung.id)
        ]
        await servers[denied.id]?.set { $0.linkFailure = .authenticationFailed("no") }
        await servers[unreachable.id]?.set { $0.linkFailure = .networkUnreachable("no route") }
        await servers[hung.id]?.set { $0.hangLocate = true }
        await harness.fleet.start()
        harness.hostInput.yield([good, flaky, denied, unreachable, hung])

        try await harness.until("good and flaky online") { $0.onlineCount == 2 }
        // The hung machine holds no one up: it is still working on its first attempt.
        try await harness.until("the bad ones to say why") {
            $0.machine(denied.id)?.connection == .attention(.authenticationFailed("no"))
                && $0.machine(unreachable.id)?.connection.failure == .network("no route")
        }
        #expect(await harness.fleet.snapshot.machine(hung.id)?.connection.isWorking == true)
        #expect(await harness.fleet.snapshot.onlineCount == 2)

        await servers[flaky.id]?.killConnection()
        await servers[flaky.id]?.set { $0.linkFailure = .networkUnreachable("flaky") }
        try await harness.until("flaky to go down") { $0.machine(flaky.id)?.connection.isBackoff == true }
        let flakyDown = await harness.fleet.snapshot
        #expect(flakyDown.machine(good.id)?.connection == .online, "the good one never noticed")
        #expect(flakyDown.machine(flaky.id)?.isStale == true)
        #expect(flakyDown.machine(good.id)?.isStale == false)
        await servers[good.id]?.set { $0.replies["workspace.close"] = .error(code: "x", message: "y") }
        await #expect(throws: (any Error).self) {
            try await harness.fleet.perform(.closeWorkspace(WorkspaceID("w")), on: good.id)
        }
        #expect(await servers[flaky.id]?.requests(for: "workspace.close").isEmpty == true, "commands go to their machine")

        await servers[flaky.id]?.set { $0.linkFailure = nil }
        try await harness.until("flaky to return") { $0.machine(flaky.id)?.connection == .online }
        await harness.stop()
        for server in servers.values { #expect(await server.openStreams == 0) }
    }

    @Test func manyMachinesConnectAtOnceAndAStopWaitsForAll() async throws {
        let harness = FleetHarness()
        let hosts = (0..<20).map { testHost(name: "m\($0)") }
        await harness.fleet.start()
        harness.hostInput.yield(hosts)
        try await harness.until("all online") { $0.onlineCount == 20 }
        await harness.stop()
        #expect(await harness.links.closed.count == 20)
    }

    @Test func retryGoesToOneMachine() async throws {
        let harness = FleetHarness()
        let first = testHost(name: "a")
        let second = testHost(name: "b")
        for host in [first, second] {
            try await harness.links.server(for: host.id).set { $0.linkFailure = .authenticationFailed("no") }
        }
        await harness.fleet.start()
        harness.hostInput.yield([first, second])
        try await harness.until("both waiting") { $0.machines.count == 2 && $0.machines.allSatisfy { $0.connection.failure != nil } }
        try await harness.links.server(for: first.id).set { $0.linkFailure = nil }
        try await harness.links.server(for: second.id).set { $0.linkFailure = nil }
        await harness.fleet.retry(first.id)
        try await harness.until("the first online") { $0.machine(first.id)?.connection == .online }
        let other = await harness.fleet.snapshot.machine(second.id)?.connection
        #expect(other?.failure != nil, "\(String(describing: other))")
        await harness.stop()
    }

    @Test func commandsForUnknownMachinesAreRefused() async throws {
        let harness = FleetHarness()
        await #expect(throws: FleetError.noSuchMachine) {
            try await harness.fleet.perform(.closeTab(TabID("t")), on: MachineID())
        }
        await harness.stop()
    }
}

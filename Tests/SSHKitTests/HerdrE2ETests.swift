import Darwin
import Domain
import Fleet
import Foundation
import HerdrClient
import HostLink
import MachineRuntime
import SSHHostLink
import TerminalBackend
import Testing
import Vault

// The whole stack against real herdr servers, over real SSH, with the same link the app uses.
//
// Local: a fixture sshd whose sessions have `$HOME` in the fixture, so `herdr --session nyatest` there has its
// config, socket and shells in a throwaway directory and cannot see the real default session. Runs if a herdr
// binary exists, at `NYA_HERDR` or `~/.local/bin/herdr`.
//
// lyn: only when `NYA_E2E_HOST` is set, and only with session `nyatest` and /tmp/nyatest. See docs/TESTING.md.



private func waitFor(
    _ what: String, within limit: Duration = .seconds(30), _ condition: @Sendable () async -> Bool
) async throws {
    let start = ContinuousClock.now
    while ContinuousClock.now - start < limit {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(50))
    }
    throw HostLinkError.timedOut("timed out waiting for \(what)")
}

/// A vault with one key, and the machines' link factory.
private struct E2EVault {
    let secrets = InMemorySecretStore()
    let keys: KeyVault
    let knownHosts: KnownHostsStore

    init() {
        keys = KeyVault(store: secrets)
        knownHosts = KnownHostsStore(store: secrets)
    }

    func importKey(_ path: URL) async throws -> UUID {
        try await keys.importKey(name: UUID().uuidString, pem: Data(contentsOf: path)).id
    }

    func trust(_ failure: HostKeyDescription, host: Domain.Host) async throws {
        try await knownHosts.trust(KnownHost(
            host: host.address, port: host.port, algorithm: failure.algorithm, fingerprint: failure.fingerprint
        ))
    }

    var factory: E2ELinks { E2ELinks(vault: self) }
}

/// The same construction as `AppComposition`'s factory.
private struct E2ELinks: MachineLinkFactory {
    let vault: E2EVault

    func makeLink(for host: Domain.Host) async -> MachineLinkHandle {
        let link = SSHHostLink.forMachineRuntime(
            host: host, keys: vault.keys, secrets: vault.secrets, knownHosts: vault.knownHosts
        )
        return MachineLinkHandle(link: link) { await link.close() }
    }
}

private func e2eConfiguration() -> RuntimeConfiguration {
    var configuration = RuntimeConfiguration()
    configuration.backoffPolicy = BackoffPolicy(base: .milliseconds(500), maximum: .seconds(3))
    // Long, so that a test seeing a change proves the events delivered it.
    configuration.periodicResync = .seconds(600)
    return configuration
}

/// One fixture sshd with a throwaway home holding a link to the local binary.
private final class LocalHerdrMachine: Sendable {
    let fixture: SshdFixture
    let vault = E2EVault()
    let host: Domain.Host

    init(name: String, session: String? = "nyatest", options: SshdFixture.Options = .init()) async throws {
        fixture = try SshdFixture(options: options)
        let bin = fixture.home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: bin.appendingPathComponent("herdr"), withDestinationURL: URL(fileURLWithPath: localHerdr)
        )
        let key = try await vault.importKey(fixture.userKeyPath)
        host = Domain.Host(
            name: name, address: "127.0.0.1", port: fixture.port, user: fixture.user, auth: .privateKey(keyID: key),
            herdrSession: session
        )
    }

    /// Stops the server through its own binary, with the fixture's home, whatever state the test left.
    func stopServer() {
        // `-i`, as the tests may run in a herdr pane, whose HERDR_* variables name the real session.
        _ = try? Shell.run("/usr/bin/env", [
            "-i", "HOME=\(fixture.home.path)", localHerdr, "--session", host.herdrSession ?? "nyatest", "server", "stop"
        ], timeout: 15)
    }

    func trustHostKey() async throws {
        try await vault.knownHosts.trust(KnownHost(
            host: host.address, port: host.port, algorithm: "ssh-ed25519", fingerprint: try fixture.hostFingerprint()
        ))
    }
}

/// What the scenario talks to, so that it runs the same on both kinds of machine.
private struct Scenario {
    let host: Domain.Host
    let vault: E2EVault
    let runtime: MachineRuntime
    /// Separate from the runtime's, as another client of the same server would be.
    let outside: SSHHostLink

    init(host: Domain.Host, vault: E2EVault) {
        self.host = host
        self.vault = vault
        runtime = MachineRuntime(host: host, backend: HerdrBackend(), links: vault.factory, configuration: e2eConfiguration())
        outside = SSHHostLink.forMachineRuntime(
            host: host, keys: vault.keys, secrets: vault.secrets, knownHosts: vault.knownHosts
        )
    }

    var snapshot: MachineSnapshot { get async { await runtime.snapshot } }
    var session: SessionSnapshot? { get async { await runtime.snapshot.session } }

    func until(_ what: String, within limit: Duration = .seconds(30), _ condition: @Sendable (MachineSnapshot) -> Bool) async throws {
        do {
            try await waitFor(what, within: limit) { condition(await runtime.snapshot) }
        } catch {
            let state = await runtime.snapshot.connection
            Issue.record("while waiting for \(what), the machine was \(state)")
            throw error
        }
    }

    /// A client outside of the runtime, to see what the server itself says.
    func serverTruth() async throws -> HerdrClient {
        let path = try #require(await snapshot.location?.serverAddress)
        return HerdrClient(link: outside, endpoint: HerdrEndpoint(transport: .socket(RemotePath(path)), session: host.herdrSession))
    }

    /// Reports the first state, then trust, then starts the server if asked to and connects.
    func connectFromNothing() async throws {
        await runtime.start()
        try await until("the unknown key to be reported") {
            if case .attention(.hostKeyUnknown) = $0.connection { return true }
            return false
        }
        guard case .attention(.hostKeyUnknown(let presented)) = await snapshot.connection else { return }
        #expect(try await vault.knownHosts.record(host: host.address, port: host.port) == nil, "nothing was trusted")
        try await vault.trust(presented, host: host)
        await runtime.retry()
        try await until("the machine to say there is no server") { $0.connection.failureForE2E == .serverNotRunning }
        #expect(await session == nil)
        #expect(await snapshot.location?.serverAddress?.hasPrefix("/") == true)
        try await runtime.startServer()
        try await until("online", within: .seconds(45)) { $0.connection == .online }
    }

    /// The workspace, tab and pane operations, each checked against the server's own answer.
    func structure() async throws {
        let truth = try await serverTruth()
        let first = try await runtime.perform(.createWorkspace(label: "e2e-one"))
        let firstWorkspace = try #require(first.workspace)
        let firstPane = try #require(first.pane)
        let second = try await runtime.perform(.createWorkspace(label: "e2e-two"))
        let secondWorkspace = try #require(second.workspace)
        #expect(await session?.workspace(firstWorkspace)?.label == "e2e-one", "there when perform returns")
        #expect(try await truth.snapshot().workspace(secondWorkspace)?.label == "e2e-two")

        try await runtime.perform(.renameWorkspace(firstWorkspace, label: "e2e-renamed"))
        #expect(try await truth.snapshot().workspace(firstWorkspace)?.label == "e2e-renamed")

        let tab = try await runtime.perform(.createTab(firstWorkspace, label: "tab-a"))
        let tabID = try #require(tab.tab)
        try await runtime.perform(.renameTab(tabID, label: "tab-renamed"))
        #expect(try await truth.snapshot().tab(tabID)?.label == "tab-renamed")
        #expect(try await truth.snapshot().tabs(in: firstWorkspace).count == 2)

        try await reorder(first: firstWorkspace, second: secondWorkspace, tab: tabID, truth: truth)
        try await splitTargetsTheNamedPane(pane: firstPane, workspace: firstWorkspace, other: secondWorkspace, truth: truth)

        try await runtime.perform(.closeTab(tabID))
        #expect(try await truth.snapshot().tab(tabID) == nil)
        try await runtime.perform(.closeWorkspace(secondWorkspace))
        #expect(try await truth.snapshot().workspace(secondWorkspace) == nil)
        #expect(await session?.workspace(secondWorkspace) == nil)
    }

    private func reorder(first: WorkspaceID, second: WorkspaceID, tab: TabID, truth: HerdrClient) async throws {
        let before = try await truth.snapshot().workspaces.map(\.id)
        let target = try #require(before.firstIndex(of: first))
        try await runtime.perform(.moveWorkspace(second, toIndex: target))
        let after = try await truth.snapshot().workspaces.map(\.id)
        #expect(try #require(after.firstIndex(of: second)) < #require(after.firstIndex(of: first)))
        #expect(await session?.workspaces.map(\.id) == after, "the client has the server's order")

        try await runtime.perform(.moveTab(tab, toIndex: 0))
        let tabs = try await truth.snapshot().tabs(in: first).map(\.id)
        #expect(tabs.first == tab)
        #expect(await session?.tabs(in: first).map(\.id) == tabs)
    }

    /// The M0 bug: with the wrong field name, herdr splits the *focused* pane, with no error.
    private func splitTargetsTheNamedPane(
        pane: PaneID, workspace: WorkspaceID, other: WorkspaceID, truth: HerdrClient
    ) async throws {
        let before = try await truth.snapshot()
        let targetTab = try #require(before.pane(pane)?.tabID)
        let outcome = try await runtime.perform(.splitPane(pane, .down))
        let created = try #require(outcome.pane)
        let after = try await truth.snapshot()
        #expect(after.pane(created)?.tabID == targetTab, "the new pane is beside the one that was named")
        #expect(after.panes(in: targetTab).count == before.panes(in: targetTab).count + 1)
        for tab in after.tabs where tab.id != targetTab {
            #expect(after.panes(in: tab.id).count == before.panes(in: tab.id).count, "another tab did not grow")
        }
        let tree = try await truth.exportLayout(tab: targetTab)
        #expect(tree.paneIDs.contains(created) && tree.paneIDs.contains(pane))
        #expect(await session?.layout(of: targetTab)?.panes.count == after.panes(in: targetTab).count)
        // The pane subscription follows.
        try await runtime.perform(.closePane(created))
        #expect(try await truth.snapshot().pane(created) == nil)
        #expect(await session?.pane(created) == nil)
    }

    /// A change made by someone else arrives by event alone: the periodic re-read is 10 minutes away here.
    func eventsCarryOutsideChanges() async throws {
        let truth = try await serverTruth()
        let workspace = try #require(await session?.workspaces.first?.id)
        let label = "outside-\(UUID().uuidString.prefix(4))"
        try await truth.renameWorkspace(workspace, label: label)
        try await until("the rename to arrive", within: .seconds(10)) { $0.session?.workspace(workspace)?.label == label }
        let created = try await truth.createWorkspace(label: "outside-new")
        try await until("the new workspace to arrive", within: .seconds(10)) { $0.session?.workspace(created.workspace.id) != nil }
        try await truth.closeWorkspace(created.workspace.id)
        try await until("it to go", within: .seconds(10)) { $0.session?.workspace(created.workspace.id) == nil }
    }

    /// Ends this machine's SSH connection the way a dropped network would, and sees the machine come back with
    /// what changed meanwhile.
    func survivesALostConnection(cut: () async throws -> Void) async throws {
        let truth = try await serverTruth()
        let workspace = try #require(await session?.workspaces.first?.id)
        try await cut()
        try await until("the loss to be noticed", within: .seconds(60)) { $0.connection != .online }
        #expect(await snapshot.isStale)
        #expect(await session != nil, "what was known stays")
        let label = "while-down-\(UUID().uuidString.prefix(4))"
        try await truth.renameWorkspace(workspace, label: label)
        try await until("the reconnect", within: .seconds(60)) { $0.connection == .online }
        try await until("the resync") { $0.session?.workspace(workspace)?.label == label && !$0.isStale }
    }

    /// `server stop`: end of file on the stream, and the machine says so.
    func serverStop() async throws {
        let path = try #require(await snapshot.location?.binaryPath)
        let command = HerdrEndpoint.command(herdrPath: path, session: host.herdrSession, ["server", "stop"])
        let stream = try await outside.exec(command)
        _ = try await stream.readToEnd()
        await stream.close()
        try await until("the server to be reported down") { $0.connection.failureForE2E == .serverNotRunning }
        #expect(await snapshot.isStale)
    }
}

extension MachineConnectionState {
    fileprivate var failureForE2E: MachineFailure? {
        switch self {
        case .backoff(let info): info.failure
        case .attention(let failure): failure
        default: nil
        }
    }
}

@Suite(.serialized, .timeLimit(.minutes(5)), .enabled(if: SshdFixture.isAvailable && hasLocalHerdr))
struct LocalHerdrE2ETests {
    @Test func theWholeScenarioOnALocalServer() async throws {
        let machine = try await LocalHerdrMachine(name: "local")
        defer { machine.stopServer() }
        let scenario = Scenario(host: machine.host, vault: machine.vault)
        try await scenario.connectFromNothing()
        try await scenario.structure()
        try await scenario.eventsCarryOutsideChanges()
        try await scenario.survivesALostConnection {
            // The sessions die with the connection. The listener stays, so the machine can come back.
            let sessions = SshdFixture.descendants(of: try #require(machine.fixture.pid))
            sessions.forEach { Darwin.kill($0, SIGKILL) }
        }
        try await scenario.serverStop()
        await scenario.outside.close()
        await scenario.runtime.stop()
    }

    /// An agent's status report reaches the client by the pane-scoped subscription, in seconds. One that finishes in a tab that is not
    /// the active one is `done`, and `markTabSeen` makes it `idle`, which is what looking at it here does. One that finishes in
    /// herdr's active tab herdr calls `idle`, taking it as seen, and it is `done` here until marked seen, which herdr is not told.
    @Test func agentReportsArriveByEvent() async throws {
        let machine = try await LocalHerdrMachine(name: "reports")
        defer { machine.stopServer() }
        try await machine.trustHostKey()
        let scenario = Scenario(host: machine.host, vault: machine.vault)
        await scenario.runtime.start()
        try await scenario.until("no server") { $0.connection.failureForE2E == .serverNotRunning }
        try await scenario.runtime.startServer()
        try await scenario.until("online", within: .seconds(45)) { $0.connection == .online }
        let outcome = try await scenario.runtime.perform(.createWorkspace(label: "reports"))
        let pane = try #require(outcome.pane)
        let path = try #require(await scenario.snapshot.location?.binaryPath)
        let run = { (arguments: [String]) in
            let stream = try await scenario.outside.exec(HerdrEndpoint.command(
                herdrPath: path, session: "nyatest", arguments
            ))
            _ = try await stream.readToEnd()
            await stream.close()
        }
        let report = { (pane: PaneID, state: String) in
            try await run(["pane", "report-agent", pane.rawValue, "--source", "e2e", "--agent", "fixture-agent", "--state", state])
        }
        // A report on a pane at a shell prompt does not stand, so give it something in the foreground.
        try await run(["pane", "run", pane.rawValue, "sleep 600"])
        try await Task.sleep(for: .seconds(1))
        for (state, expected) in [("blocked", AgentStatus.blocked), ("working", .working), ("idle", .done)] {
            try await report(pane, state)
            let start = ContinuousClock.now
            try await scenario.until("the pane to be \(state)", within: .seconds(25)) {
                $0.session?.pane(pane)?.agentStatus == expected
                    && $0.session?.agent(onPane: pane)?.status == expected
            }
            print("report \(state) took \(ContinuousClock.now - start)")
        }

        let (workspace, activeTab) = (try #require(outcome.workspace), try #require(outcome.tab))
        #expect(await scenario.snapshot.session?.focusedTab == activeTab, "the finish above was in herdr's active tab")
        try await scenario.runtime.perform(.markTabSeen(activeTab))
        #expect(await scenario.snapshot.session?.pane(pane)?.agentStatus == .idle, "seen here")
        let created = try await scenario.runtime.perform(.createTab(workspace, label: "behind"))
        let (behindTab, behind) = (try #require(created.tab), try #require(created.pane))
        #expect(await scenario.snapshot.session?.tab(behindTab)?.isFocused == false, "created without focus")
        try await run(["pane", "run", behind.rawValue, "sleep 600"])
        try await Task.sleep(for: .seconds(1))
        try await report(behind, "working")
        try await scenario.until("the agent behind to work", within: .seconds(25)) {
            $0.session?.pane(behind)?.agentStatus == .working
        }
        try await report(behind, "idle")
        try await scenario.until("an unseen finish to be done", within: .seconds(25)) {
            $0.session?.pane(behind)?.agentStatus == .done && $0.session?.workspace(workspace)?.agentStatus == .done
        }
        try await scenario.runtime.perform(.markTabSeen(behindTab))
        try await scenario.until("a seen one to be idle", within: .seconds(25)) {
            $0.session?.pane(behind)?.agentStatus == .idle && $0.session?.workspace(workspace)?.agentStatus != .done
        }
        await scenario.runtime.stop()
        await scenario.outside.close()
    }

    @Test func aPlainHostLinkForTheRuntimeRefusesUnknownKeys() async throws {
        let machine = try await LocalHerdrMachine(name: "strict")
        let link = SSHHostLink.forMachineRuntime(
            host: machine.host, keys: machine.vault.keys, secrets: machine.vault.secrets,
            knownHosts: machine.vault.knownHosts
        )
        await #expect {
            _ = try await link.exec(RemoteCommand(loginShellLine: "true"))
        } throws: { error in
            if case HostLinkError.hostKeyUnknown = error { return true }
            return false
        }
        let record = try await machine.vault.knownHosts.record(host: machine.host.address, port: machine.host.port)
        #expect(record == nil, "trust on first use would have stored the key")
        await link.close()
    }

    @Test func aChangedKeyIsAttentionAndNothingIsSent() async throws {
        let machine = try await LocalHerdrMachine(name: "changed")
        try await machine.vault.knownHosts.trust(KnownHost(
            host: machine.host.address, port: machine.host.port, algorithm: "ssh-ed25519",
            fingerprint: "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        ))
        let scenario = Scenario(host: machine.host, vault: machine.vault)
        await scenario.runtime.start()
        try await scenario.until("the warning") {
            if case .attention(.hostKeyChanged) = $0.connection { return true }
            return false
        }
        await scenario.runtime.stop()
        await scenario.outside.close()
    }

    @Test func refusedStreamlocalFallsBackToTheBridgeOnRealHerdr() async throws {
        let version = try Shell.run(localHerdr, ["--version"], timeout: 10)
        guard let parsed = HerdrVersion(version), parsed >= HerdrVersion(major: 0, minor: 9, patch: 1) else { return }
        var options = SshdFixture.Options()
        options.allowStreamLocalForwarding = false
        let machine = try await LocalHerdrMachine(name: "bridged", options: options)
        defer { machine.stopServer() }
        try await machine.trustHostKey()
        // Started outside of the app, since without a socket it cannot tell why streamlocal is refused.
        let start = SSHHostLink.forMachineRuntime(
            host: machine.host, keys: machine.vault.keys, secrets: machine.vault.secrets,
            knownHosts: machine.vault.knownHosts
        )
        let command = "(trap '' HUP; exec \"$HOME/.local/bin/herdr\" --session nyatest server >/dev/null 2>&1 </dev/null) & sleep 2"
        let stream = try await start.exec(RemoteCommand(loginShellLine: command))
        _ = try await stream.readToEnd()
        await stream.close()

        let scenario = Scenario(host: machine.host, vault: machine.vault)
        await scenario.runtime.start()
        try await scenario.until("online over the bridge") { $0.connection == .online }
        let outcome = try await scenario.runtime.perform(.createWorkspace(label: "bridged"))
        let workspace = try #require(outcome.workspace)
        #expect(await scenario.session?.workspace(workspace)?.label == "bridged")
        // Events flow over the bridge too.
        try await scenario.runtime.perform(.renameWorkspace(workspace, label: "bridged-2"))
        try await scenario.until("the rename") { $0.session?.workspace(workspace)?.label == "bridged-2" }
        await scenario.runtime.stop()
        await scenario.outside.close()
        await start.close()
    }

    /// Several machines at once through `Fleet`, as the app runs them.
    @Test func severalMachinesFailIndependently() async throws {
        let first = try await LocalHerdrMachine(name: "first")
        let second = try await LocalHerdrMachine(name: "second")
        defer {
            first.stopServer()
            second.stopServer()
        }
        // All in one vault, as in the app.
        let vault = E2EVault()
        let firstHost = try await rehome(first, in: vault)
        let secondHost = try await rehome(second, in: vault)
        let closedPort = try TestSockets.freePort()
        let keyID = try await vault.importKey(first.fixture.userKeyPath)
        let unreachable = Domain.Host(
            name: "unreachable", address: "127.0.0.1", port: closedPort, user: "nobody", auth: .privateKey(keyID: keyID)
        )
        let deniedHost = Domain.Host(
            name: "denied", address: "127.0.0.1", port: second.fixture.port, user: "no-such-user-here",
            auth: .privateKey(keyID: keyID), herdrSession: "nyatest"
        )
        let strangerKey = Domain.Host(
            name: "stranger", address: "localhost", port: first.fixture.port, user: first.fixture.user,
            auth: .privateKey(keyID: keyID), herdrSession: "nyatest"
        )

        let (hostStream, hostInput) = AsyncStream.makeStream(of: [Domain.Host].self)
        let fleet = Fleet(hosts: hostStream, backend: HerdrBackend(), links: vault.factory, configuration: e2eConfiguration())
        await fleet.start()
        hostInput.yield([firstHost, secondHost, unreachable, deniedHost, strangerKey])
        try await startServers(fleet: fleet, hosts: [firstHost, secondHost])

        try await waitFor("the others to settle") {
            let snapshot = await fleet.snapshot
            let isUnreachable = snapshot.machine(unreachable.id)?.connection.failureForE2E?.isNetwork ?? false
            let isDenied = snapshot.machine(deniedHost.id)?.connection.failureForE2E?.isAuthentication == true
            let isStranger = snapshot.machine(strangerKey.id)?.connection.failureForE2E?.isHostKey == true
            return isUnreachable && isDenied && isStranger
        }
        let settled = await fleet.snapshot
        #expect(settled.onlineCount == 2, "the bad ones took nothing from the good ones")

        // One machine vanishes, and the other carries on.
        _ = try await fleet.perform(.createWorkspace(label: "on-second"), on: secondHost.id)
        first.fixture.kill()
        try await waitFor("the first to go", within: .seconds(60)) {
            await fleet.snapshot.machine(firstHost.id)?.connection != .online
        }
        let afterKill = await fleet.snapshot
        #expect(afterKill.machine(secondHost.id)?.connection == .online)
        #expect(afterKill.machine(firstHost.id)?.isStale == true)
        let created = try await fleet.perform(.createWorkspace(label: "still-works"), on: secondHost.id)
        let session = await fleet.snapshot.machine(secondHost.id)?.session
        #expect(session?.workspace(try #require(created.workspace)) != nil)

        hostInput.finish()
        await fleet.stop()
    }

    private func rehome(_ machine: LocalHerdrMachine, in vault: E2EVault) async throws -> Domain.Host {
        var host = machine.host
        host.auth = .privateKey(keyID: try await vault.importKey(machine.fixture.userKeyPath))
        try await vault.knownHosts.trust(KnownHost(
            host: host.address, port: host.port, algorithm: "ssh-ed25519", fingerprint: try machine.fixture.hostFingerprint()
        ))
        return host
    }

    private func startServers(fleet: Fleet, hosts: [Domain.Host]) async throws {
        for host in hosts {
            try await waitFor("\(host.name) to say there is no server") {
                await fleet.snapshot.machine(host.id)?.connection.failureForE2E == .serverNotRunning
            }
            try await fleet.startServer(on: host.id)
            try await waitFor("\(host.name) to go online", within: .seconds(45)) {
                await fleet.snapshot.machine(host.id)?.connection == .online
            }
        }
    }
}

extension MachineFailure {
    fileprivate var isNetwork: Bool {
        if case .network = self { return true }
        return false
    }

    fileprivate var isAuthentication: Bool {
        if case .authenticationFailed = self { return true }
        return false
    }

    fileprivate var isHostKey: Bool {
        if case .hostKeyUnknown = self { return true }
        return false
    }
}

/// lyn, only `nyatest`. The default session gets read-only calls, whose results must not change.
@Suite(.serialized, .timeLimit(.minutes(8)), .enabled(if: ProcessInfo.processInfo.environment["NYA_E2E_HOST"] != nil))
struct RemoteHerdrE2ETests {
    private let labDirectory = "/tmp/nyatest/agent"

    private func makeHost(vault: E2EVault) async throws -> Domain.Host {
        let environment = ProcessInfo.processInfo.environment
        let keyPath = try #require(environment["NYA_E2E_KEY_PATH"])
        let key = try await vault.importKey(URL(fileURLWithPath: (keyPath as NSString).expandingTildeInPath))
        return Domain.Host(
            name: "lyn", address: try #require(environment["NYA_E2E_HOST"]),
            port: UInt16(environment["NYA_E2E_PORT"] ?? "22") ?? 22, user: try #require(environment["NYA_E2E_USER"]),
            auth: .privateKey(keyID: key), herdrSession: "nyatest"
        )
    }

    private func run(_ command: String, on link: SSHHostLink) async throws -> String {
        let stream = try await link.exec(RemoteCommand(loginShellLine: command))
        let output = try await stream.readToEnd()
        await stream.close()
        return String(decoding: output, as: UTF8.self)
    }

    /// Read-only: what the default session holds, to prove that it holds the same afterwards.
    private func defaultSessionFingerprint(on link: SSHHostLink, home: String) async throws -> String {
        let socket = RemotePath("\(home)/.config/herdr/herdr.sock")
        let client = HerdrClient(link: link, endpoint: HerdrEndpoint(transport: .socket(socket), session: nil))
        let snapshot = try await client.snapshot()
        let ids = snapshot.workspaces.map(\.id.rawValue) + snapshot.tabs.map(\.id.rawValue) + snapshot.panes.map(\.id.rawValue)
        return ids.sorted().joined(separator: ",")
    }

    /// Exact paths only. `herdr server stop` for nyatest, then this session's files.
    private func cleanUp(on link: SSHHostLink, home: String, projectDirectory: String) async throws {
        let digest = try await run("printf %s \(RemoteCommand.quoted(projectDirectory)) | md5sum | cut -d' ' -f1", on: link)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let project = "tmp-nyatest-" + URL(fileURLWithPath: projectDirectory).lastPathComponent
        let chats = digest.isEmpty ? "" : "\(home)/.cursor/chats/\(digest)"
        _ = try await run(
            """
            "$HOME/.local/bin/herdr" --session nyatest server stop >/dev/null 2>&1; sleep 1
            rm -rf /tmp/nyatest "$HOME/.config/herdr/sessions/nyatest" "$HOME/.cursor/projects/\(project)" \(chats)
            rmdir "$HOME/.config/herdr/sessions" 2>/dev/null; true
            """,
            on: link
        )
    }

    @Test func theWholeScenarioOnLyn() async throws {
        let vault = E2EVault()
        let host = try await makeHost(vault: vault)
        let scenario = Scenario(host: host, vault: vault)
        let outside = SSHHostLink.forMachineRuntime(host: host, keys: vault.keys, secrets: vault.secrets, knownHosts: vault.knownHosts)
        // Learns the key the way a person accepting it would, by looking at what the machine presents.
        await scenario.runtime.start()
        try await scenario.until("the unknown key to be reported") {
            if case .attention(.hostKeyUnknown) = $0.connection { return true }
            return false
        }
        guard case .attention(.hostKeyUnknown(let presented)) = await scenario.snapshot.connection else { return }
        try await vault.trust(presented, host: host)
        let home = try await run(#"printf %s "$HOME""#, on: outside)
        let before = try await defaultSessionFingerprint(on: outside, home: home)
        let existing = try await run(#"ls "$HOME/.config/herdr/sessions" 2>/dev/null; ls /tmp/nyatest 2>/dev/null"#, on: outside)
        #expect(!existing.contains("nyatest"), "a previous run left session nyatest behind: \(existing)")
        do {
            await scenario.runtime.retry()
            try await scenario.until("the machine to say there is no server") { $0.connection.failureForE2E == .serverNotRunning }
            try await scenario.runtime.startServer()
            try await scenario.until("online", within: .seconds(45)) { $0.connection == .online }
            #expect(await scenario.snapshot.server?.supportsTerminalMouse == false, "0.9.0 has none")
            try await scenario.structure()
            try await scenario.eventsCarryOutsideChanges()
            try await agentStatus(scenario: scenario, outside: outside)
            try await scenario.survivesALostConnection {
                // The runtime's own connection, by the exact PID its own exec reports. No other process on lyn.
                try await cutRuntimeConnection(scenario: scenario)
            }
            try await scenario.serverStop()
        } catch {
            Issue.record("scenario failed: \(error)")
        }
        await scenario.runtime.stop()
        try await cleanUp(on: outside, home: home, projectDirectory: labDirectory)
        #expect(try await defaultSessionFingerprint(on: outside, home: home) == before, "the default session changed")
        await scenario.outside.close()
        await outside.close()
    }

    /// Fleet with lyn, a local server and a machine nothing answers on, all at once. Only lyn's session `nyatest` is used.
    @Test func severalMachinesIncludingLyn() async throws {
        guard hasLocalHerdr else { return }
        let vault = E2EVault()
        let lyn = try await makeHost(vault: vault)
        let outside = SSHHostLink.forMachineRuntime(host: lyn, keys: vault.keys, secrets: vault.secrets, knownHosts: vault.knownHosts)
        let local = try await LocalHerdrMachine(name: "local")
        defer { local.stopServer() }
        var rehomed = local.host
        rehomed.auth = .privateKey(keyID: try await vault.importKey(local.fixture.userKeyPath))
        let localHost = rehomed
        try await vault.knownHosts.trust(KnownHost(
            host: localHost.address, port: localHost.port, algorithm: "ssh-ed25519",
            fingerprint: try local.fixture.hostFingerprint()
        ))
        let keyID = try await vault.importKey(local.fixture.userKeyPath)
        let unreachable = Domain.Host(
            name: "unreachable", address: "127.0.0.1", port: try TestSockets.freePort(), user: "nobody",
            auth: .privateKey(keyID: keyID)
        )
        let (hosts, input) = AsyncStream.makeStream(of: [Domain.Host].self)
        let fleet = Fleet(hosts: hosts, backend: HerdrBackend(), links: vault.factory, configuration: e2eConfiguration())
        await fleet.start()
        input.yield([lyn, localHost, unreachable])
        // Each machine's first answer is about its own state, whatever the others are doing.
        try await waitFor("lyn's key to be reported") {
            if case .attention(.hostKeyUnknown) = await fleet.snapshot.machine(lyn.id)?.connection { return true }
            return false
        }
        guard case .attention(.hostKeyUnknown(let presented)) = await fleet.snapshot.machine(lyn.id)?.connection else { return }
        try await vault.trust(presented, host: lyn)
        await fleet.retry(lyn.id)
        let home = try await run(#"printf %s "$HOME""#, on: outside)
        let before = try await defaultSessionFingerprint(on: outside, home: home)
        do {
            for host in [lyn, localHost] {
                try await waitFor("\(host.name) to say there is no server") {
                    await fleet.snapshot.machine(host.id)?.connection.failureForE2E == .serverNotRunning
                }
                try await fleet.startServer(on: host.id)
                try await waitFor("\(host.name) to go online", within: .seconds(45)) {
                    await fleet.snapshot.machine(host.id)?.connection == .online
                }
            }
            let settled = await fleet.snapshot
            #expect(settled.machine(unreachable.id)?.connection.failureForE2E?.isNetwork == true)
            local.fixture.kill()
            try await waitFor("the local one to go", within: .seconds(60)) {
                await fleet.snapshot.machine(localHost.id)?.connection != .online
            }
            #expect(await fleet.snapshot.machine(lyn.id)?.connection == .online, "lyn did not notice")
            let created = try await fleet.perform(.createWorkspace(label: "fleet"), on: lyn.id)
            let session = await fleet.snapshot.machine(lyn.id)?.session
            #expect(session?.workspace(try #require(created.workspace)) != nil)
        } catch {
            Issue.record("scenario failed: \(error)")
        }
        input.finish()
        await fleet.stop()
        try await cleanUp(on: outside, home: home, projectDirectory: labDirectory)
        #expect(try await defaultSessionFingerprint(on: outside, home: home) == before, "the default session changed")
        await outside.close()
    }

    /// Runs on the runtime's link, so it is that link's SSH process that goes. It is the parent of this exec, started by this test.
    private func cutRuntimeConnection(scenario: Scenario) async throws {
        let access = try await scenario.runtime.terminalAccess()
        let stream = try await access.link.exec(RemoteCommand(loginShellLine: "kill -TERM $PPID"))
        _ = try? await stream.readToEnd()
        await stream.close()
    }

    /// A harmless prompt in /tmp/nyatest. Status reaches the app by the pane-scoped subscription.
    private func agentStatus(scenario: Scenario, outside: SSHHostLink) async throws {
        _ = try await run("mkdir -p \(labDirectory)", on: outside)
        let truth = try await scenario.serverTruth()
        let created = try await truth.createWorkspace(label: "agent", cwd: labDirectory)
        let pane = created.rootPane.id
        let herdr = "\"$HOME/.local/bin/herdr\" --session nyatest"
        _ = try await run("\(herdr) pane run \(pane.rawValue) 'cd \(labDirectory) && /root/.local/bin/cursor-agent'", on: outside)
        try await scenario.until("the agent to be detected", within: .seconds(120)) {
            $0.session?.agent(onPane: pane) != nil
        }
        // It draws slowly on this machine, and takes queued keys only once it has. Answer its trust question.
        let deadline = ContinuousClock.now + .seconds(120)
        while ContinuousClock.now < deadline {
            let screen = try await run("\(herdr) pane read \(pane.rawValue) --source visible", on: outside)
            if screen.contains("Trust this workspace") { _ = try await run("\(herdr) pane send-keys \(pane.rawValue) a", on: outside) }
            if screen.contains("Plan, search") { break }
            try await Task.sleep(for: .seconds(3))
        }
        _ = try await run("\(herdr) pane send-text \(pane.rawValue) 'Reply with exactly the word: nyatest. Do not run any tools.'", on: outside)
        _ = try await run("\(herdr) pane send-keys \(pane.rawValue) enter", on: outside)
        try await scenario.until("the agent to work", within: .seconds(120)) {
            $0.session?.pane(pane)?.agentStatus == .working
        }
        let list = await scenario.session?.agents.first { $0.paneID == pane }
        #expect(list?.status == .working)
        try await scenario.until("the agent to finish", within: .seconds(180)) {
            let status = $0.session?.pane(pane)?.agentStatus
            return status == .done || status == .idle
        }
        try await scenario.until("the rollup to follow", within: .seconds(20)) { snapshot in
            let session = snapshot.session
            return session?.workspace(created.workspace.id)?.agentStatus == session?.pane(pane)?.agentStatus
        }
        try await scenario.runtime.perform(.closeWorkspace(created.workspace.id))
    }
}

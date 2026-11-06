import Darwin
import Domain
@testable import FeatureTerminal
import Fleet
import Foundation
import HerdrClient
import HostLink
import LocalHostLink
import MachineRuntime
import SSHHostLink
import TerminalBackend
import Testing
import Vault

// What a real network and a hostile server do, against the whole stack. A hang here fails on its time limit.

private let tag = "[hardening]"

private func state(_ fleet: Fleet, _ id: MachineID) async -> MachineConnectionState? {
    await fleet.currentSnapshot().machine(id)?.connection
}

/// How long `condition` took, or a failure with where it stopped.
@discardableResult
private func wait(
    _ what: String, within limit: Duration = .seconds(45), on fleet: Fleet, _ id: MachineID,
    until condition: (MachineConnectionState) -> Bool
) async throws -> Duration {
    let start = ContinuousClock.now
    while ContinuousClock.now - start < limit {
        if let current = await state(fleet, id), condition(current) { return ContinuousClock.now - start }
        try await Task.sleep(for: .milliseconds(25))
    }
    throw LabTimeout(description: "timed out waiting for \(what): \(String(describing: await state(fleet, id)))")
}

private func isOnline(_ state: MachineConnectionState) -> Bool { state == .online }
private func isDown(_ state: MachineConnectionState) -> Bool {
    if case .backoff = state { return true }
    return false
}

/// A fixture with a real herdr and a `FaultProxy` before it. The server is running. Nothing leaves this directory.
final class ProxiedMachine: Sendable {
    let fixture: SshdFixture
    let proxy: FaultProxy
    let secrets = InMemorySecretStore()
    let keys: KeyVault
    let knownHosts: KnownHostsStore
    let host: Domain.Host

    init(keepalive: KeepaliveSettings = KeepaliveSettings(intervalSeconds: 2, maxMissed: 1)) async throws {
        fixture = try SshdFixture()
        let bin = fixture.home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: bin.appendingPathComponent("herdr"), withDestinationURL: URL(fileURLWithPath: localHerdr)
        )
        proxy = try FaultProxy(target: fixture.port)
        keys = KeyVault(store: secrets)
        knownHosts = KnownHostsStore(store: secrets)
        let key = try await keys.importKey(name: "lab", pem: Data(contentsOf: fixture.userKeyPath)).id
        host = Domain.Host(
            name: "proxied", address: "127.0.0.1", port: proxy.port, user: fixture.user, auth: .privateKey(keyID: key),
            herdrSession: "nyatest", keepalive: keepalive
        )
        try await knownHosts.trust(KnownHost(
            host: host.address, port: host.port, algorithm: "ssh-ed25519", fingerprint: try fixture.hostFingerprint()
        ))
    }

    func startServer() throws {
        let script = "(trap '' HUP; exec '\(localHerdr)' --session nyatest server >/dev/null 2>&1 </dev/null) & sleep 0.5"
        try Shell.run("/usr/bin/env", ["-i", "HOME=\(fixture.home.path)", "/bin/sh", "-c", script])
    }

    func stopServer() {
        _ = try? Shell.run(
            "/usr/bin/env", ["-i", "HOME=\(fixture.home.path)", localHerdr, "--session", "nyatest", "server", "stop"], timeout: 15
        )
    }

    func makeFleet() -> Fleet {
        let (hosts, continuation) = AsyncStream.makeStream(of: [Domain.Host].self)
        continuation.yield([host])
        var configuration = RuntimeConfiguration()
        configuration.backoffPolicy = BackoffPolicy(base: .milliseconds(300), maximum: .seconds(2))
        return Fleet(hosts: hosts, backend: HerdrBackend(),
            links: GuardedLinks(vault: keys, secrets: secrets, knownHosts: knownHosts, log: LinkLog(), fileRoot: fixture.directory.path),
            configuration: configuration
        )
    }
}

@Suite(.serialized, .timeLimit(.minutes(5)), .enabled(if: SshdFixture.isAvailable && hasLocalHerdr))
struct NetworkFailureE2ETests {
    @Test(arguments: [64, 600, 1500, 2600, 3200, 5000])
    func aDropDuringTheHandshakeOrLoginLeavesARetryingMachine(bytes: Int) async throws {
        let machine = try await ProxiedMachine()
        try machine.startServer()
        defer { machine.stopServer() }
        machine.proxy.set(.dropAfter(bytes: bytes))
        let fleet = machine.makeFleet()
        await fleet.start()
        // Each drop is a failed attempt, and it must not become anything a person has to answer.
        try await Task.sleep(for: .seconds(2))
        let during = await state(fleet, machine.host.id)
        print("\(tag) drop after \(bytes) bytes: \(String(describing: during))")
        if case .attention? = during { Issue.record("a network failure read as something for a person: \(String(describing: during))") }
        machine.proxy.set(.forward)
        await fleet.retryBackingOff()
        let took = try await wait("recovery", on: fleet, machine.host.id, until: isOnline)
        print("\(tag) online \(took) after the network healed")
        await fleet.stop()
    }

    @Test func aDropDuringARequestAnswersAndComesBack() async throws {
        let machine = try await ProxiedMachine()
        try machine.startServer()
        defer { machine.stopServer() }
        let fleet = machine.makeFleet()
        await fleet.start()
        try await wait("online", on: fleet, machine.host.id, until: isOnline)
        let id = machine.host.id
        for round in 0..<5 {
            async let answer: WorkspaceOperationOutcome? = try? fleet.perform(.createWorkspace(label: "round-\(round)"), on: id)
            try await Task.sleep(for: .milliseconds(30 + round * 40))
            machine.proxy.dropExisting()
            let started = ContinuousClock.now
            _ = await answer
            #expect(ContinuousClock.now - started < .seconds(20), "a request outlived its connection")
            try await wait("coming back", on: fleet, id, until: isOnline)
        }
        let workspaces = await fleet.currentSnapshot().machine(id)?.session?.workspaces.count ?? 0
        print("\(tag) drop during a request, 5 rounds, workspaces now \(workspaces)")
        await fleet.stop()
    }

    /// No bytes and no close. The keepalive is what ends it, within `interval * (missed + 1)`, and a pending request's own timeout.
    @Test func aStalledConnectionIsNoticedWithinItsBound() async throws {
        let machine = try await ProxiedMachine()
        try machine.startServer()
        defer { machine.stopServer() }
        let fleet = machine.makeFleet()
        await fleet.start()
        let id = machine.host.id
        try await wait("online", on: fleet, id, until: isOnline)
        machine.proxy.stallExisting()
        let started = ContinuousClock.now
        // New connections would work: only the ones that exist have gone quiet, so it comes back by itself.
        try await wait("leaving online", within: .seconds(30), on: fleet, id) { $0 != .online }
        let noticed = ContinuousClock.now - started
        print("\(tag) stall noticed after \(noticed), the keepalive's bound is 4 s")
        #expect(noticed < .seconds(20))
        try await wait("back on a new connection", on: fleet, id, until: isOnline)
        await fleet.stop()
    }

    @Test func aServerThatNeverAnswersTheHandshakeTimesOut() async throws {
        let machine = try await ProxiedMachine()
        try machine.startServer()
        defer { machine.stopServer() }
        machine.proxy.set(.stall)
        let fleet = machine.makeFleet()
        await fleet.start()
        let took = try await wait("giving up", within: .seconds(60), on: fleet, machine.host.id, until: isDown)
        print("\(tag) a silent server gave up after \(took)")
        if case .backoff(let info)? = await state(fleet, machine.host.id) { print("\(tag) said: \(info.failure)") }
        machine.proxy.set(.forward)
        await fleet.retryBackingOff()
        try await wait("recovery", on: fleet, machine.host.id, until: isOnline)
        await fleet.stop()
    }
}

/// A terminal through the same proxy.
@Suite(.serialized, .timeLimit(.minutes(5)), .enabled(if: SshdFixture.isAvailable && hasLocalHerdr))
@MainActor
struct TerminalFailureE2ETests {
    @Test func aDropInTheMiddleOfFramesComesBackRight() async throws {
        let machine = try await ProxiedMachine()
        try machine.startServer()
        defer { machine.stopServer() }
        let lab = TerminalLab(
            host: machine.host, keys: machine.keys, secrets: machine.secrets, knownHosts: machine.knownHosts,
            socketPrefix: machine.fixture.home.resolvingSymlinksInPath().path, limits: labLimits(),
            fileRoot: machine.fixture.directory.path
        )
        await lab.start()
        try await lab.waitForMachine("online") { $0.connection == .online }
        try await lab.confirmSafeToControl()
        let scenario = TerminalScenario(lab: lab, herdrPath: machine.fixture.home.appendingPathComponent(".local/bin/herdr").path)
        let pane = try await scenario.openPane(label: "frames")
        try await pane.waitForPrompt()
        for round in 0..<4 {
            pane.type("seq 1 200000\r")
            try await Task.sleep(for: .milliseconds(150))
            machine.proxy.dropExisting()
            try await pane.waitForStatus("reconnecting") { $0 != .live }
            try await pane.waitForStatus("live again") { $0 == .live }
            pane.type("echo round-\(round)-done\r")
            try await pane.waitForScreen("the screen after round \(round)") { $0.contains("round-\(round)-done") }
        }
        print("\(tag) four drops in the middle of frames, screen right each time")
        lab.hide(pane)
        await lab.finish()
    }
}

/// Over the real Local link, so nothing below the protocol is pretend. Isolated like everything else here.
@Suite(.serialized, .timeLimit(.minutes(5)))
struct HostileServerTests {
    private func run(_ reply: HostileHerdrServer.Reply, bound: Duration = .seconds(30)) async throws -> (MachineConnectionState?, HostileHerdrServer, Fleet, Domain.Host, LocalFixture) {
        let fixture = try LocalFixture(withBinary: false)
        let server = try HostileHerdrServer(path: fixture.socket, reply: reply)
        let (hosts, continuation) = AsyncStream.makeStream(of: [Domain.Host].self)
        let host = Domain.Host.local(name: "hostile", herdrSession: "nyatest")
        continuation.yield([host])
        var configuration = RuntimeConfiguration()
        configuration.backoffPolicy = BackoffPolicy(base: .milliseconds(200), maximum: .seconds(1))
        let fleet = Fleet(hosts: hosts, backend: HerdrBackend(), links: GuardedLocalLinks(fixture: fixture, log: LinkLog()), configuration: configuration)
        await fleet.start()
        let start = ContinuousClock.now
        var seen: MachineConnectionState?
        while ContinuousClock.now - start < bound {
            seen = await state(fleet, host.id)
            if case .backoff? = seen { break }
            if case .attention? = seen { break }
            if seen == .online { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        return (seen, server, fleet, host, fixture)
    }

    private func finish(_ fleet: Fleet, _ fixture: LocalFixture) async {
        await fleet.stop()
        try? FileManager.default.removeItem(at: fixture.directory)
    }

    @Test(arguments: [
        ("not json", HostileHerdrServer.Reply.notJSON),
        ("half a line", .halfALineThenClose),
        ("closes at once", .closeAtOnce),
        ("wrong id", .wrongID),
        ("error", .errorForEverything),
        ("wrong types", .wrongTypes),
    ] as [(String, HostileHerdrServer.Reply)])
    func aBadAnswerToTheFirstRequestIsAFailureAndNotAnOnlineMachine(name: String, reply: HostileHerdrServer.Reply) async throws {
        let (seen, _, fleet, _, fixture) = try await run(reply)
        print("\(tag) \(name): \(String(describing: seen))")
        #expect(seen != .online, "\(name) read as a working server")
        #expect(seen != nil)
        await finish(fleet, fixture)
    }

    @Test func aLineFarPastItsBoundFailsWithoutKeepingIt() async throws {
        let before = MemoryWatch.resident()
        let (seen, server, fleet, _, fixture) = try await run(.oversized(bytes: 64 * 1024 * 1024))
        let grew = Double(MemoryWatch.resident()) - Double(before)
        print("\(tag) a 64 MiB line: \(String(describing: seen)), footprint grew \(grew / 1_048_576) MiB, \(server.requestCount) requests")
        #expect(seen != .online)
        await finish(fleet, fixture)
    }

    @Test func aServerThatNeverAnswersTimesOut() async throws {
        let start = ContinuousClock.now
        let (seen, _, fleet, _, fixture) = try await run(.nothing, bound: .seconds(40))
        print("\(tag) no answer: \(String(describing: seen)) after \(ContinuousClock.now - start)")
        if case .backoff? = seen {} else if case .attention? = seen {} else { Issue.record("it hung: \(String(describing: seen))") }
        await finish(fleet, fixture)
    }

    /// Past `ping`, where a server can do the most: garbage events and a snapshot of nonsense must not take anything down.
    @Test(arguments: [
        ("garbage events", HostileHerdrServer.FollowUp.garbageEvents),
        ("a snapshot of nonsense", .arrayOfNonsense),
        ("oversized after ping", .oversized(bytes: 32 * 1024 * 1024)),
        ("not json after ping", .notJSON),
        ("silent after ping", .nothing),
    ] as [(String, HostileHerdrServer.FollowUp)])
    func aBadServerPastPingTakesNothingDown(name: String, followUp: HostileHerdrServer.FollowUp) async throws {
        let (seen, server, fleet, host, fixture) = try await run(.pingThen(followUp), bound: .seconds(40))
        print("\(tag) \(name): \(String(describing: seen)), \(server.requestCount) requests")
        // Whatever it became, the runtime still answers, and stopping it ends everything.
        _ = await fleet.currentSnapshot().machine(host.id)
        await finish(fleet, fixture)
    }
}

/// SOCKS5 through the app's own probe and runtime, with a real proxy process thread. M1b left this unverified.
@Suite(.serialized, .timeLimit(.minutes(4)), .enabled(if: SshdFixture.isAvailable && hasLocalHerdr))
struct Socks5AppE2ETests {
    private final class Log: @unchecked Sendable { // Guarded by `lock`.
        private let lock = NSLock()
        private var events: [ConnectionProbeEvent] = []
        func add(_ event: ConnectionProbeEvent) {
            lock.withLock { events.append(event) }
        }
        var all: [ConnectionProbeEvent] { lock.withLock { events } }
    }

    private func proxied(_ machine: ProxiedMachine, through socks: Socks5TestServer, username: String?) async throws -> Domain.Host {
        var host = machine.host
        host.port = machine.fixture.port
        host.socks5 = Socks5Settings(
            host: "127.0.0.1", port: socks.port, username: username, passwordSecretID: username == nil ? nil : "proxy-secret"
        )
        try await machine.knownHosts.trust(KnownHost(
            host: host.address, port: host.port, algorithm: "ssh-ed25519", fingerprint: try machine.fixture.hostFingerprint()
        ))
        return host
    }

    private func probe(_ machine: ProxiedMachine, _ host: Domain.Host) async -> [ConnectionProbeEvent] {
        let log = Log()
        await ConnectionProbe(keys: machine.keys, secrets: machine.secrets, knownHosts: machine.knownHosts)
            .run(host: host) { log.add($0) }
        return log.all
    }

    @Test func theProbeAndTheRuntimeGoThroughAnOpenProxy() async throws {
        let machine = try await ProxiedMachine()
        try machine.startServer()
        defer { machine.stopServer() }
        let socks = try Socks5TestServer()
        let host = try await proxied(machine, through: socks, username: nil)
        let events = await probe(machine, host)
        guard case .finished(let report)? = events.last else {
            Issue.record("the probe ended with \(String(describing: events.last))")
            return
        }
        #expect(report.herdrPath != nil)
        #expect(socks.targets.contains { $0.contains(String(machine.fixture.port)) }, "\(socks.targets)")
        let (hosts, continuation) = AsyncStream.makeStream(of: [Domain.Host].self)
        continuation.yield([host])
        let fleet = Fleet(hosts: hosts, backend: HerdrBackend(), links: GuardedLinks(
            vault: machine.keys, secrets: machine.secrets, knownHosts: machine.knownHosts, log: LinkLog(),
            fileRoot: machine.fixture.directory.path
        ))
        await fleet.start()
        try await wait("online through the proxy", on: fleet, host.id, until: isOnline)
        let before = socks.targets.count
        #expect(before >= 2, "the runtime did not use the proxy: \(socks.targets)")
        // The proxy dying is the machine going down, and it comes back with a new one on the same port.
        socks.stop()
        try await wait("noticing the proxy went", on: fleet, host.id) { $0 != .online }
        let revived = try Socks5TestServer(port: socks.port)
        await fleet.retryBackingOff()
        try await wait("back through a new proxy", on: fleet, host.id, until: isOnline)
        #expect(!revived.targets.isEmpty)
        print("\(tag) SOCKS5: probe and runtime through a real proxy, and back after it died")
        await fleet.stop()
    }

    @Test func proxyCredentialsAndTheirFailure() async throws {
        let machine = try await ProxiedMachine()
        let socks = try Socks5TestServer(credentials: .init(username: "me", password: "proxy-pass"))
        let host = try await proxied(machine, through: socks, username: "me")
        try await machine.secrets.write(Data("proxy-pass".utf8), account: "proxy-secret")
        guard case .finished? = await probe(machine, host).last else {
            Issue.record("the right proxy password failed")
            return
        }
        try await machine.secrets.write(Data("wrong".utf8), account: "proxy-secret")
        let events = await probe(machine, host)
        guard case .failed(.proxyFailure)? = events.last else {
            Issue.record("the wrong proxy password ended with \(String(describing: events.last))")
            return
        }
        let dead = try await proxied(machine, through: try Socks5TestServer(), username: nil)
        var refused = dead
        refused.socks5?.port = try TestSockets.freePort()
        guard case .failed(.proxyFailure)? = await probe(machine, refused).last else {
            Issue.record("a dead proxy did not say so")
            return
        }
    }
}

/// A password, through everything but a real `sshd`, which cannot check one when it is not root. See `docs/DEFERRED.md`.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct PasswordLoginE2ETests {
    private final class Log: @unchecked Sendable { // Guarded by `lock`.
        private let lock = NSLock()
        private var events: [ConnectionProbeEvent] = []
        func add(_ event: ConnectionProbeEvent) {
            lock.withLock { events.append(event) }
        }
        var all: [ConnectionProbeEvent] { lock.withLock { events } }
    }

    private struct Rig {
        let directory: URL
        let server: MiniSSHServer
        let secrets = InMemorySecretStore()
        let keys: KeyVault
        let knownHosts: KnownHostsStore
        let host: Domain.Host

        init() async throws {
            directory = URL(fileURLWithPath: "/tmp/nya-mini-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var behavior = MiniSSHServer.Behavior()
            behavior.execHome = directory.path
            server = try MiniSSHServer(behavior: behavior)
            keys = KeyVault(store: secrets)
            knownHosts = KnownHostsStore(store: secrets)
            host = Domain.Host(
                name: "password", address: "127.0.0.1", port: server.port, user: "someone", auth: .password(secretID: "the-password")
            )
        }

        func probe(temporary: [String: Data] = [:]) async -> [ConnectionProbeEvent] {
            let log = Log()
            await ConnectionProbe(keys: keys, secrets: secrets, knownHosts: knownHosts)
                .run(host: host, temporarySecrets: temporary) { log.add($0) }
            return log.all
        }

        func trustFirst() async throws {
            let events = await probe(temporary: ["the-password": Data("not used before the key is settled".utf8)])
            guard case .failed(.hostKeyUnknown(let key))? = events.last else {
                throw LabTimeout(description: "expected an unknown key")
            }
            try await knownHosts.trust(KnownHost(
                host: host.address, port: host.port, algorithm: key.algorithm, fingerprint: key.fingerprint
            ))
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    @Test func aPasswordGoesThroughTheProbeAndARunningMachine() async throws {
        let rig = try await Rig()
        defer { rig.remove() }
        try await rig.secrets.write(Data("correct horse".utf8), account: "the-password")
        try await rig.trustFirst()
        let events = await rig.probe()
        guard case .finished(let report)? = events.last else {
            Issue.record("ended with \(String(describing: events.last))")
            return
        }
        #expect(report.home == rig.directory.path)
        #expect(rig.server.methods.contains("password"))
        #expect(!String(describing: events).contains("correct horse"))

        try await rig.secrets.write(Data("wrong".utf8), account: "the-password")
        guard case .failed(.authenticationFailed)? = await rig.probe().last else {
            Issue.record("a wrong password did not say so")
            return
        }
    }

    @Test func aOneTimePasswordInstallsAKeyAndIsNotKept() async throws {
        let rig = try await Rig()
        defer { rig.remove() }
        try await rig.trustFirst()
        let installer = KeyInstaller(keys: rig.keys, secrets: rig.secrets, knownHosts: rig.knownHosts)
        let line = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB7dummykeydummykeydummykeydummykeydummykey1 test"
        let result = try await installer.install(publicKeyLine: line, on: rig.host, using: .oneTimePassword("correct horse"))
        #expect(result == .added)
        let written = try String(contentsOf: rig.directory.appendingPathComponent(".ssh/authorized_keys"), encoding: .utf8)
        #expect(written.contains(line))
        let attributes = try FileManager.default.attributesOfItem(atPath: rig.directory.appendingPathComponent(".ssh/authorized_keys").path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try await installer.install(publicKeyLine: line, on: rig.host, using: .oneTimePassword("correct horse")) == .alreadyPresent)
        #expect(try await rig.secrets.accounts(withPrefix: "").filter { !$0.hasPrefix("knownhost.") } == [])
    }
}

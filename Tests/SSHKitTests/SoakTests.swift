import AppKit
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
import Testing
import Transfers
import Vault

// Hours in small: several machines, some of them going wrong on purpose, with terminals, events and transfers, watched for growth.
// `scripts/soak.sh` runs it. Not part of `check.sh`: it takes as long as it is told to. See docs/TESTING.md.

private let minutes = Double(ProcessInfo.processInfo.environment["NYA_SOAK_MINUTES"] ?? "") ?? 0
private let tag = "[soak]"

/// The whole process, once a minute.
private struct Sample {
    let minute: Double
    let footprintMiB: Double
    let threads: Int
    let descriptors: Int
    let controlStreams: Int
    let fixtureProcesses: Int

    static func take(minute: Double, controlStreams: Int, fixtureProcesses: Int) -> Sample {
        Sample(
            minute: minute, footprintMiB: Double(MemoryWatch.resident()) / 1_048_576, threads: threadCount(),
            descriptors: descriptorCount(), controlStreams: controlStreams, fixtureProcesses: fixtureProcesses
        )
    }

    private static func threadCount() -> Int {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return -1 }
        vm_deallocate(
            mach_task_self_, vm_address_t(bitPattern: list), vm_size_t(Int(count) * MemoryLayout<thread_act_t>.stride)
        )
        return Int(count)
    }

    private static func descriptorCount() -> Int {
        // With no buffer this answers the size of the table, which only ever grows, and not what is open.
        let capacity = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        guard capacity > 0 else { return -1 }
        var entries = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(capacity) / MemoryLayout<proc_fdinfo>.stride)
        let used = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, &entries, capacity)
        return used > 0 ? Int(used) / MemoryLayout<proc_fdinfo>.stride : -1
    }

    var line: String {
        String(
            format: "%6.1f min  footprint %7.1f MiB  threads %4d  fds %4d  control streams %3d  fixture processes %3d",
            minute, footprintMiB, threads, descriptors, controlStreams, fixtureProcesses
        )
    }
}

private struct SoakLinks: MachineLinkFactory {
    let makers: [MachineID: @Sendable () -> MachineLinkHandle]

    func makeLink(for host: Domain.Host) async -> MachineLinkHandle {
        makers[host.id]?() ?? MachineLinkHandle(link: GuardedLink(
            inner: LocalHostLink(options: LocalHostLinkOptions(home: "/tmp/nya-none", inherited: [:])), log: LinkLog(), fileRoot: "/tmp/nya-none"
        )) {}
    }
}

/// One machine that is meant to work, and where its files may go.
@MainActor
private final class SoakMachine {
    let host: Domain.Host
    let root: String
    let isLight: Bool
    var pane: LabPane?
    var ticksSeen = 0
    var transfersDone = 0
    var transfersFailed = 0
    var workspacesMade = 0
    var failures: [String] = []

    init(host: Domain.Host, root: String, isLight: Bool = false) {
        self.host = host
        self.root = root
        self.isLight = isLight
    }
}

/// The lyn side, from a separate connection: what must be the same at the end, and tidying up.
private struct LynGuard {
    static let notOurs = ["3903", "930658", "2297181"]
    let outside: SSHHostLink
    let host: Domain.Host

    func run(_ command: String) async throws -> String {
        let stream = try await outside.exec(RemoteCommand(loginShellLine: command))
        let output = try await stream.readToEnd()
        await stream.close()
        return String(decoding: output, as: UTF8.self)
    }

    func defaultSessionIDs() async throws -> String {
        let home = try await outside.home().value
        let client = HerdrClient(
            link: outside, endpoint: HerdrEndpoint(transport: .socket(RemotePath("\(home)/.config/herdr/herdr.sock")), session: nil)
        )
        let snapshot = try await client.snapshot()
        return (snapshot.workspaces.map(\.id.rawValue) + snapshot.tabs.map(\.id.rawValue) + snapshot.panes.map(\.id.rawValue))
            .sorted().joined(separator: ",")
    }

    func alive() async throws -> [String] {
        try await run("for p in \(Self.notOurs.joined(separator: " ")); do kill -0 $p 2>/dev/null && echo $p; done; true")
            .split(separator: "\n").map(String.init)
    }

    func start() async throws {
        let leftover = try await run(#"[ -e "$HOME/.config/herdr/sessions/nyatest/herdr.sock" ] || [ -e /tmp/nyatest ]; echo $?"#)
        try #require(leftover.hasPrefix("1"), "a leftover nyatest session or /tmp/nyatest on lyn")
        _ = try await run(
            #"mkdir -p /tmp/nyatest; (trap '' HUP; exec "$HOME/.local/bin/herdr" --session nyatest server >/dev/null 2>&1 </dev/null) & sleep 1"#
        )
    }

    func cleanUp() async throws {
        _ = try await run(#"""
        "$HOME/.local/bin/herdr" --session nyatest server stop >/dev/null 2>&1; sleep 1
        rm -rf /tmp/nyatest "$HOME/.config/herdr/sessions/nyatest"
        rmdir "$HOME/.config/herdr/sessions" 2>/dev/null; true
        """#)
    }
}

@Suite(.serialized, .timeLimit(.minutes(120)), .enabled(if: minutes > 0))
@MainActor
struct SoakTests {
    @Test func manyMachinesForAWhile() async throws {
        _ = NSApplicationBootstrap.run
        let fixtureA = try await ProxiedMachine(keepalive: .standard)
        let fixtureB = try await ProxiedMachine(keepalive: .standard)
        let flapping = try await ProxiedMachine()
        try fixtureA.startServer()
        try fixtureB.startServer()
        try flapping.startServer()
        let local = try LocalFixture()
        defer {
            fixtureA.stopServer()
            fixtureB.stopServer()
            flapping.stopServer()
            local.remove()
        }
        let log = LinkLog()
        var makers: [MachineID: @Sendable () -> MachineLinkHandle] = [:]
        func addSSH(_ host: Domain.Host, keys: KeyVault, secrets: any SecretStore, knownHosts: KnownHostsStore, root: String) {
            makers[host.id] = {
                let link = SSHHostLink.forMachineRuntime(host: host, keys: keys, secrets: secrets, knownHosts: knownHosts)
                return MachineLinkHandle(link: GuardedLink(inner: link, log: log, fileRoot: root)) { await link.close() }
            }
        }
        var hosts: [Domain.Host] = []
        var machines: [SoakMachine] = []
        for (name, machine) in [("a", fixtureA), ("b", fixtureB), ("flapping", flapping)] {
            var host = machine.host
            host.name = name
            let root = machine.fixture.directory.appendingPathComponent("files").path
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            addSSH(host, keys: machine.keys, secrets: machine.secrets, knownHosts: machine.knownHosts, root: root)
            hosts.append(host)
            machines.append(SoakMachine(host: host, root: root))
        }
        let localHost = Domain.Host.local(name: "local", herdrSession: "nyatest")
        let localRoot = local.home + "/files"
        try FileManager.default.createDirectory(atPath: localRoot, withIntermediateDirectories: true)
        makers[localHost.id] = {
            let link = local.makeLink()
            return MachineLinkHandle(link: GuardedLink(inner: link, log: log, fileRoot: localRoot)) { await link.close() }
        }
        hosts.append(localHost)
        machines.append(SoakMachine(host: localHost, root: localRoot))

        // One that nothing listens on, the whole time.
        let unreachablePort = try TestSockets.freePort()
        let secrets = InMemorySecretStore()
        let keys = KeyVault(store: secrets)
        let knownHosts = KnownHostsStore(store: secrets)
        let unreachable = Domain.Host(
            name: "unreachable", address: "127.0.0.1", port: unreachablePort, user: "nobody",
            auth: .privateKey(keyID: try await keys.importKey(name: "a", pem: Data(contentsOf: fixtureA.fixture.userKeyPath)).id),
            herdrSession: "nyatest"
        )
        addSSH(unreachable, keys: keys, secrets: secrets, knownHosts: knownHosts, root: "/tmp/nya-none")
        hosts.append(unreachable)

        let lyn = try await prepareLyn(keys: keys, secrets: secrets, knownHosts: knownHosts)
        if let lyn {
            addSSH(lyn.host, keys: keys, secrets: secrets, knownHosts: knownHosts, root: "/tmp/nyatest")
            hosts.append(lyn.host)
            machines.append(SoakMachine(host: lyn.host, root: "/tmp/nyatest", isLight: true))
        }
        let lynIDs = try await lyn?.defaultSessionIDs()
        let lynAlive = try await lyn?.alive()

        let (stream, continuation) = AsyncStream.makeStream(of: [Domain.Host].self)
        continuation.yield(hosts)
        var configuration = RuntimeConfiguration()
        configuration.backoffPolicy = BackoffPolicy(base: .seconds(1), maximum: .seconds(10))
        let fleet = Fleet(hosts: stream, backend: HerdrBackend(), links: SoakLinks(makers: makers), configuration: configuration)
        let preferences = TerminalPreferences(directory: nil)
        let hub = TerminalHub(fleet: fleet, renderers: GhosttyRendererFactory(preferences: preferences), preferences: preferences, limits: labLimits())
        await fleet.start()
        hub.start()

        let runner = SoakRunner(fleet: fleet, hub: hub, machines: machines, flapping: flapping, unreachable: unreachable.id, local: localHost.id)
        let fixtures = [fixtureA, fixtureB, flapping].map(\.fixture)
        let samples = try await runner.run(minutes: minutes, log: log, fixtures: fixtures)

        for machine in machines { machine.pane?.close() }
        await hub.stop()
        await fleet.stop()
        #expect(await log.refused == [], "something tried to leave its session or root")
        #expect(await log.openCount == 0, "control streams left open")

        report(samples, machines: machines)
        if let lyn {
            #expect(try await lyn.defaultSessionIDs() == lynIDs, "the default session on lyn changed")
            #expect(try await lyn.alive() == lynAlive, "a process that is not ours on lyn went away")
            try await lyn.cleanUp()
            await lyn.outside.close()
        }
    }

    private func prepareLyn(keys: KeyVault, secrets: any SecretStore, knownHosts: KnownHostsStore) async throws -> LynGuard? {
        let environment = ProcessInfo.processInfo.environment
        guard let address = environment["NYA_E2E_HOST"], let keyPath = environment["NYA_E2E_KEY_PATH"],
              let user = environment["NYA_E2E_USER"] else { return nil }
        let pem = try Data(contentsOf: URL(fileURLWithPath: (keyPath as NSString).expandingTildeInPath))
        let host = Domain.Host(
            name: "lyn", address: address, port: UInt16(environment["NYA_E2E_PORT"] ?? "22") ?? 22, user: user,
            auth: .privateKey(keyID: try await keys.importKey(name: "lyn", pem: pem).id), herdrSession: "nyatest"
        )
        let outside = SSHHostLink.forMachineRuntime(host: host, keys: keys, secrets: secrets, knownHosts: knownHosts)
        do {
            _ = try await outside.home()
        } catch HostLinkError.hostKeyUnknown(let presented) {
            try await knownHosts.trust(KnownHost(
                host: host.address, port: host.port, algorithm: presented.algorithm, fingerprint: presented.fingerprint
            ))
        }
        let guarded = LynGuard(outside: outside, host: host)
        try await guarded.start()
        return guarded
    }

    /// From after the warm-up, since caches fill and pools settle in the first minutes.
    private func report(_ samples: [Sample], machines: [SoakMachine]) {
        for machine in machines {
            print("\(tag) \(machine.host.name): ticks seen \(machine.ticksSeen), transfers \(machine.transfersDone) ok \(machine.transfersFailed) failed, workspaces \(machine.workspacesMade), notes \(machine.failures.prefix(5))")
        }
        guard let first = samples.first(where: { $0.minute >= 5 }) ?? samples.first, let last = samples.last else { return }
        let peak = samples.map(\.footprintMiB).max() ?? 0
        print("\(tag) from \(first.minute) to \(last.minute) min: footprint \(first.footprintMiB) to \(last.footprintMiB) MiB, peak \(peak); threads \(first.threads) to \(last.threads); fds \(first.descriptors) to \(last.descriptors); control streams \(first.controlStreams) to \(last.controlStreams); fixture processes \(first.fixtureProcesses) to \(last.fixtureProcesses)")
        #expect(last.descriptors <= first.descriptors + 10, "descriptors grew")
        #expect(last.threads <= first.threads + 10, "threads grew")
        #expect(last.footprintMiB <= first.footprintMiB + 64, "memory grew")
        #expect(last.fixtureProcesses <= first.fixtureProcesses + 6, "processes on the fixtures grew")
    }
}

/// `TerminalLab` does this for its own runs.
private enum NSApplicationBootstrap {
    @MainActor static let run: Void = {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
    }()
}

/// Footprint every 250 ms against what the run was doing, and the first real peak as `vmmap` sees it: a once-a-minute sample cannot say.
private final class PhaseWatch: @unchecked Sendable { // `lock` guards the mutable fields.
    private let lock = NSLock()
    private var phase = "idle"
    private var peaks: [String: Double] = [:]
    private var lows: [String: Double] = [:]
    private var task: Task<Void, Never>?
    private var dumped = 0

    func enter(_ name: String) { lock.withLock { phase = name } }

    func start() {
        let started = ContinuousClock.now
        task = Task.detached { [self] in
            while !Task.isCancelled {
                let now = Double(MemoryWatch.resident()) / 1_048_576
                let (name, baseline) = lock.withLock { () -> (String, Double) in
                    peaks[phase] = max(peaks[phase] ?? 0, now)
                    lows[phase] = min(lows[phase] ?? .infinity, now)
                    return (phase, lows["idle"] ?? now)
                }
                if ContinuousClock.now - started > .seconds(240), now > baseline + 80 { dump(now, name) }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    /// At most two, as this holds the process for a moment.
    private func dump(_ now: Double, _ name: String) {
        guard let directory = ProcessInfo.processInfo.environment["NYA_SOAK_DUMPS"] else { return }
        let index = lock.withLock { () -> Int in
            dumped += 1
            return dumped
        }
        guard index <= 2 else { return }
        print("\(tag) peak \(now) MiB in phase \(name), dump \(index)")
        let text = (try? Shell.run("/usr/bin/vmmap", ["--summary", String(getpid())], timeout: 60)) ?? "vmmap failed"
        try? text.write(toFile: "\(directory)/vmmap-\(index).txt", atomically: true, encoding: .utf8)
    }

    func report() {
        task?.cancel()
        let lines = lock.withLock { peaks.keys.sorted().map { "\($0): \(lows[$0] ?? 0) to \(peaks[$0] ?? 0)" } }
        print("\(tag) footprint by phase, MiB: \(lines.joined(separator: "; "))")
    }
}

@MainActor
private final class SoakRunner {
    let fleet: Fleet
    let hub: TerminalHub
    let machines: [SoakMachine]
    let flapping: ProxiedMachine
    let unreachable: MachineID
    let local: MachineID
    private let work: URL
    /// What the run is doing, for reading a footprint peak against.
    private let phases = PhaseWatch()

    init(fleet: Fleet, hub: TerminalHub, machines: [SoakMachine], flapping: ProxiedMachine, unreachable: MachineID, local: MachineID) {
        self.fleet = fleet
        self.hub = hub
        self.machines = machines
        self.flapping = flapping
        self.unreachable = unreachable
        self.local = local
        work = URL(fileURLWithPath: "/tmp/nya-soak-\(UUID().uuidString.prefix(8))")
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: work)
    }

    private func online(_ id: MachineID) async -> Bool {
        await fleet.currentSnapshot().machine(id)?.connection == .online
    }

    func run(minutes: Double, log: LinkLog, fixtures: [SshdFixture]) async throws -> [Sample] {
        try await bringUp()
        phases.start()
        defer { phases.report() }
        let start = ContinuousClock.now
        let length = Duration.seconds(minutes * 60)
        var samples: [Sample] = []
        var tick = 0
        var nextSample = start
        var nextFlap = start + .seconds(45)
        var flapEnds: ContinuousClock.Instant?
        while ContinuousClock.now - start < length {
            tick += 1
            typeTick(tick)
            if tick % 12 == 0 { await minutelyWork(tick: tick) }
            phases.enter("idle")
            let now = ContinuousClock.now
            if flapEnds == nil, now >= nextFlap {
                flapping.proxy.dropExisting()
                flapping.proxy.set(.stall)
                flapEnds = now + .seconds(20)
            } else if let ends = flapEnds, now >= ends {
                flapping.proxy.set(.forward)
                flapEnds = nil
                nextFlap = now + .seconds(45)
            }
            if now >= nextSample {
                let processes = fixtures.compactMap(\.pid).reduce(0) { $0 + SshdFixture.descendants(of: $1).count }
                let sample = Sample.take(
                    minute: (now - start) / .seconds(60), controlStreams: await log.openCount, fixtureProcesses: processes
                )
                samples.append(sample)
                print("\(tag) \(sample.line)  \(await statesLine())")
                nextSample = now + .seconds(60)
            }
            try await Task.sleep(for: .seconds(5))
        }
        flapping.proxy.set(.forward)
        await finalChecks()
        return samples
    }

    private func statesLine() async -> String {
        let snapshot = await fleet.currentSnapshot()
        return snapshot.machines.map { machine in
            let word: String = switch machine.connection {
            case .online: "up"
            case .backoff: "backoff"
            case .attention: "attention"
            default: "busy"
            }
            return "\(machine.name)=\(word)"
        }.joined(separator: " ")
    }

    private func bringUp() async throws {
        for machine in machines {
            for _ in 0..<600 where !(await online(machine.host.id)) {
                if machine.host.id == local, case .backoff(let info)? = await fleet.currentSnapshot().machine(local)?.connection,
                   info.failure == .serverNotRunning {
                    try? await fleet.startServer(on: local)
                }
                // A first connection to a fixture needs its key on record, which `ProxiedMachine` did.
                try await Task.sleep(for: .milliseconds(100))
            }
            try #require(await online(machine.host.id), "\(machine.host.name) did not come up")
            let outcome = try await fleet.perform(.createWorkspace(label: "soak"), on: machine.host.id)
            let id = try #require(outcome.pane)
            let pane = try #require(await fleet.currentSnapshot().machine(machine.host.id)?.session?.pane(id))
            machine.pane = LabPane(hub: hub, machine: machine.host.id, pane: pane, size: CGSize(width: 800, height: 480))
        }
    }

    private func typeTick(_ tick: Int) {
        for machine in machines {
            guard let pane = machine.pane, pane.session.status == .live else { continue }
            if pane.screen.contains("tick-\(tick - 1)-") { machine.ticksSeen += 1 }
            pane.type("echo tick-\(tick)-$((\(tick)*2))\r")
        }
    }

    private func minutelyWork(tick: Int) async {
        for machine in machines where await online(machine.host.id) {
            phases.enter("workspace churn")
            await workspaceChurn(machine, tick: tick)
            phases.enter("transfer")
            await transferRoundTrip(machine, tick: tick)
            phases.enter("flood")
            if !machine.isLight, machine.pane?.session.status == .live {
                machine.pane?.type("seq 1 20000\r")
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Events, for the runtime and alerts to follow. Only ever things this run made.
    private func workspaceChurn(_ machine: SoakMachine, tick: Int) async {
        do {
            let made = try await fleet.perform(.createWorkspace(label: "churn-\(tick)"), on: machine.host.id)
            if let workspace = made.workspace {
                try await fleet.perform(.closeWorkspace(workspace), on: machine.host.id)
            }
            machine.workspacesMade += 1
        } catch {
            machine.failures.append("churn: \(error)")
        }
    }

    private func transferRoundTrip(_ machine: SoakMachine, tick: Int) async {
        let provider = SoakFiles(fleet: fleet, root: machine.root)
        let center = TransferCenter(provider: provider)
        let name = "soak-\(tick).bin"
        let file = work.appendingPathComponent(name)
        let down = work.appendingPathComponent("down-\(machine.host.name)-\(tick)")
        do {
            try Data(repeating: UInt8(tick & 0xFF), count: machine.isLight ? 64 * 1024 : 2 * 1024 * 1024).write(to: file)
            try FileManager.default.createDirectory(at: down, withIntermediateDirectories: true)
            let up = await center.enqueue(.upload(local: file, toDirectory: RemotePath(machine.root), policy: .overwrite), on: machine.host.id)
            await center.waitForAll(on: machine.host.id)
            let back = await center.enqueue(
                .download(remote: RemotePath(machine.root).appending(name), toDirectory: down, policy: .overwrite), on: machine.host.id
            )
            await center.waitForAll(on: machine.host.id)
            let upState = await center.record(up, on: machine.host.id)?.state
            let backState = await center.record(back, on: machine.host.id)?.state
            let same = (try? Data(contentsOf: down.appendingPathComponent(name))) == (try? Data(contentsOf: file))
            if upState == .finished, backState == .finished, same {
                machine.transfersDone += 1
            } else {
                machine.transfersFailed += 1
                machine.failures.append("transfer: \(String(describing: upState)) \(String(describing: backState)) same \(same)")
            }
            let files = try await provider.fileSystem(for: machine.host.id)
            try? await files.removeFile(RemotePath(machine.root).appending(name))
        } catch {
            machine.transfersFailed += 1
            machine.failures.append("transfer: \(error)")
        }
        try? FileManager.default.removeItem(at: file)
        try? FileManager.default.removeItem(at: down)
    }

    private func finalChecks() async {
        await fleet.retryBackingOff()
        for machine in machines {
            for _ in 0..<600 where !(await online(machine.host.id)) {
                try? await Task.sleep(for: .milliseconds(100))
            }
            #expect(await online(machine.host.id), "\(machine.host.name) is not up at the end")
            #expect(machine.ticksSeen > 0, "\(machine.host.name) never echoed")
        }
        let state = await fleet.currentSnapshot().machine(unreachable)?.connection
        #expect(state != .online)
    }
}

private struct SoakFiles: FileSystemProviding {
    let fleet: Fleet
    let root: String

    func fileSystem(for machine: MachineID) async throws -> any RemoteFileSystem {
        try await fleet.fileSystem(for: machine)
    }
}

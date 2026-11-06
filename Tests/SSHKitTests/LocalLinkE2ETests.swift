import Darwin
import Domain
@testable import FeatureTerminal
import Fleet
import Foundation
import HerdrClient
import HostLink
import LocalHostLink
import MachineRuntime
import Testing
import Transfers

// The same stack as over SSH, on a real local herdr, in an isolated home and session `nyatest`. See `LocalFixture`.

@MainActor
func withLocalLinkLab(
    limit: Int = 6, terminals: HerdrBackend.Terminals = .controlStreams,
    _ body: (TerminalScenario, LocalFixture) async throws -> Void
) async throws {
    let fixture = try LocalFixture()
    defer { fixture.remove() }
    let host = Domain.Host.local(name: "local", herdrSession: "nyatest")
    let log = LinkLog()
    let outsideLink = fixture.makeLink()
    let lab = TerminalLab(
        host: host, log: log, links: GuardedLocalLinks(fixture: fixture, log: log),
        outside: GuardedLink(inner: outsideLink, log: LinkLog(), fileRoot: fixture.home),
        outsideClose: { await outsideLink.close() }, socketPrefix: fixture.home, limits: labLimits(limit: limit),
        terminals: terminals
    )
    await lab.start()
    try await lab.waitForMachine("no server yet") {
        if case .backoff(let info) = $0.connection, case .serverNotRunning = info.failure { return true }
        return false
    }
    let runtime = try #require(await lab.fleet.runtime(for: lab.machine))
    try await runtime.startServer()
    try await lab.waitForMachine("online") { $0.connection == .online }
    do {
        try await lab.confirmSafeToControl()
        try await body(TerminalScenario(lab: lab, herdrPath: fixture.binary), fixture)
    } catch {
        Issue.record("scenario failed: \(error)")
    }
    await lab.finish()
}

@Suite(.serialized, .timeLimit(.minutes(6)), .enabled(if: hasLocalHerdr))
@MainActor
struct LocalLinkE2ETests {
    @Test func terminalsSnapshotAndEvents() async throws {
        try await withLocalLinkLab { scenario, _ in
            try await scenario.shellEcho()
            try await scenario.wideCharacters()
            try await scenario.vim()
            let report = try await scenario.latency()
            print("[local-e2e] latency: \(report)")
            try await scenario.resize()
            try await scenario.splits()
            try await scenario.scrollback()
            try await scenario.renameAndSwap()
            try await scenario.mouse(serverHasIt: await scenario.lab.snapshot()?.server?.supportsTerminalMouse ?? true)
        }
    }

    @Test func aFloodAndATakeover() async throws {
        try await withLocalLinkLab { scenario, _ in
            try await scenario.flood()
            try await scenario.takeover()
            try await scenario.paneCloses()
        }
    }

    /// This Mac's own herdr over its endpoint, as the Local machine has it by default.
    @Test func overTheEndpoint() async throws {
        try await withLocalLinkLab(terminals: .endpointWhereAvailable) { scenario, _ in
            try await scenario.shellEcho()
            try await scenario.wideCharacters()
            let report = try await scenario.latency()
            print("[local-e2e] endpoint latency: \(report)")
            try await scenario.endpointSplits()
            try await scenario.endpointClipboard()
            try await scenario.endpointPaneCloses()
            try await scenario.endpointServerRestart()
        }
    }

    @Test func reconnectAfterAServerRestart() async throws {
        try await withLocalLinkLab { scenario, _ in
            try await scenario.serverRestart()
        }
    }

    /// What a pane does when its server goes without a word. M3 saw one stay `live` across a restart, and did not say why.
    @Test func aPaneAcrossAServerCrash() async throws {
        try await withLocalLinkLab { scenario, fixture in
            let lab = scenario.lab
            let pane = try await scenario.openPane(label: "crash")
            try await pane.waitForPrompt()
            let server = try fixture.serverPID()
            let start = ContinuousClock.now
            var timeline: [(Duration, TerminalPaneStatus)] = [(.zero, pane.session.status)]
            Darwin.kill(server, SIGKILL)
            while ContinuousClock.now - start < .seconds(20) {
                if timeline.last?.1 != pane.session.status {
                    timeline.append((ContinuousClock.now - start, pane.session.status))
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            print("[local-e2e] after SIGKILL of the server: \(timeline)")
            #expect(pane.session.status != .live, "a pane stayed live with its server gone")
            let runtime = try #require(await lab.fleet.runtime(for: lab.machine))
            try await lab.waitForMachine("no server") {
                if case .backoff(let info) = $0.connection, case .serverNotRunning = info.failure { return true }
                return false
            }
            try await runtime.startServer()
            try await lab.waitForMachine("back") { $0.connection == .online }
            try await Task.sleep(for: .seconds(3))
            let known = await lab.snapshot()?.session?.pane(pane.key.pane) != nil
            print("[local-e2e] after a crash and a restart, the old pane is \(pane.session.status), still on the server: \(known)")
            lab.hide(pane)
        }
    }

    /// The other way to lose a server, with the timeline that says what `live` afterwards means.
    @Test func aPaneAcrossACleanServerRestart() async throws {
        try await withLocalLinkLab { scenario, fixture in
            let lab = scenario.lab
            let pane = try await scenario.openPane(label: "clean")
            try await pane.waitForPrompt()
            pane.type("echo before-the-restart\r")
            try await pane.waitForScreen("the echo") { $0.contains("before-the-restart") }
            let start = ContinuousClock.now
            var timeline: [(Duration, TerminalPaneStatus)] = [(.zero, pane.session.status)]
            fixture.stopServer()
            let runtime = try #require(await lab.fleet.runtime(for: lab.machine))
            try await lab.waitForMachine("no server") {
                if case .backoff(let info) = $0.connection, case .serverNotRunning = info.failure { return true }
                return false
            }
            try await runtime.startServer()
            while ContinuousClock.now - start < .seconds(15) {
                if timeline.last?.1 != pane.session.status {
                    timeline.append((ContinuousClock.now - start, pane.session.status))
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            print("[local-e2e] clean restart: \(timeline)")
            #expect(timeline.contains { $0.1 == .serverStopped }, "it never said the server had stopped")
            let known = await lab.snapshot()?.session?.pane(pane.key.pane) != nil
            print("[local-e2e] the same pane id on the new server: \(known), status \(pane.session.status)")
            if known {
                // `live` again, on purpose: the server restored the pane under its old id, and this is a new attach to it.
                try await pane.waitForStatus("live") { $0 == .live }
                pane.type("echo after-the-restart\r")
                try await pane.waitForScreen("a working terminal") { $0.contains("after-the-restart") }
            }
            lab.hide(pane)
        }
    }

    @Test func pasteAFileAndAnAlert() async throws {
        let local = URL(fileURLWithPath: "/tmp/nya-local-paste-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: local) }
        try await withLocalLinkLab { scenario, fixture in
            let pane = PaneScenario(lab: scenario.lab, scenario: scenario, root: fixture.home + "/files")
            try await pane.pasteFilesIntoAPane(local: local)
        }
    }

    /// A server gone without a word: no socket answers, and the machine says so instead of pretending.
    @Test func noServerAndNoBinaryAreSaidHonestly() async throws {
        let fixture = try LocalFixture(withBinary: false)
        defer { fixture.remove() }
        let log = LinkLog()
        let (hosts, continuation) = AsyncStream.makeStream(of: [Domain.Host].self)
        let host = Domain.Host.local(name: "local", herdrSession: "nyatest")
        continuation.yield([host])
        let fleet = Fleet(hosts: hosts, backend: HerdrBackend(), links: GuardedLocalLinks(fixture: fixture, log: log))
        await fleet.start()
        var state: MachineConnectionState?
        for _ in 0..<200 {
            state = await fleet.currentSnapshot().machine(host.id)?.connection
            if case .attention = state { break }
            if case .backoff = state { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let found = FileManager.default.isExecutableFile(atPath: "/usr/local/bin/herdr")
            || FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/herdr")
        if !found {
            guard case .attention(.backendMissing)? = state else {
                Issue.record("expected herdr missing, got \(String(describing: state))")
                await fleet.stop()
                return
            }
        }
        // A machine with no herdr still has files.
        let fileSystem = try await fleet.fileSystem(for: host.id)
        #expect(try await fileSystem.home().value == fixture.home)
        await #expect(throws: HostLinkError.self) { _ = try await fileSystem.list(RemotePath("/etc")) }
        await fleet.stop()
    }
}

/// The locator itself, over a Local link, on a home with nothing in it but what each case puts there.
@Suite(.timeLimit(.minutes(1)))
struct LocalLocatorTests {
    private func locate(_ fixture: LocalFixture, herdrPath: String? = nil) async throws -> HerdrLocation {
        let link = LocalHostLink(options: LocalHostLinkOptions(home: fixture.home, herdrPath: herdrPath, inherited: [:]))
        let location = try await HerdrLocation.locate(session: "nyatest", on: link, timeout: .seconds(15))
        await link.close()
        return location
    }

    @Test func aBinaryInTheUsualPlaceIsFoundWithoutAnyPATHFromThisProcess() async throws {
        let fixture = try LocalFixture()
        defer { fixture.remove() }
        let location = try await locate(fixture)
        #expect(location.herdrPath == fixture.binary)
        #expect(location.herdrVersion?.hasPrefix("herdr") == true)
        #expect(location.socketPath.value == fixture.socket)
        #expect(!location.socketExists)
    }

    @Test func aBinaryAPersonNamedIsTheOnlyOneUsed() async throws {
        let fixture = try LocalFixture()
        defer { fixture.remove() }
        let elsewhere = fixture.home + "/elsewhere-herdr"
        try FileManager.default.createSymbolicLink(atPath: elsewhere, withDestinationPath: localHerdr)
        #expect(try await locate(fixture, herdrPath: elsewhere).herdrPath == elsewhere)
        // Named and not there says so, rather than quietly running the one in `.local/bin`.
        #expect(try await locate(fixture, herdrPath: fixture.home + "/gone").herdrPath == nil)
    }
}

/// The memory bound on a Local transfer, in a process of its own: `check.sh` runs this filter alone with `NYA_MEMORY_SOLO` set, since
/// footprint is the whole process's, and in the full run other suites' bursts are in the number.
@Suite(.serialized, .timeLimit(.minutes(4)), .enabled(if: ProcessInfo.processInfo.environment["NYA_MEMORY_SOLO"] != nil))
@MainActor
struct LocalFilesMemoryTests {
    @Test func aBigTransferDoesNotGrowMemory() async throws {
        let fixture = try LocalFixture(withBinary: false)
        defer { fixture.remove() }
        let link = fixture.makeLink()
        let shell = fixture.makeLink()
        let root = fixture.home + "/files"
        let rig = FilesRig(link: link, shell: shell, root: root, cut: {}, sha256Command: "shasum -a 256")
        try await rig.run("mkdir -p \(RemoteCommand.quoted(root))")
        let local = URL(fileURLWithPath: "/tmp/nya-local-files-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: local) }
        try await FilesScenario(rig: rig, local: local).bigRoundTrip(megabytes: 200, memoryBound: 64)
        await link.close()
        await shell.close()
    }
}

/// `FilesScenario` runs on what `HostLink` promises, so it runs here as it does over SFTP.
@Suite(.serialized, .timeLimit(.minutes(6)))
@MainActor
struct LocalFilesE2ETests {
    private func withRig(_ body: (FilesScenario, LocalFixture) async throws -> Void) async throws {
        let fixture = try LocalFixture(withBinary: false)
        defer { fixture.remove() }
        let link = fixture.makeLink()
        let shell = fixture.makeLink()
        let root = fixture.home + "/files"
        let rig = FilesRig(link: link, shell: shell, root: root, cut: {}, sha256Command: "shasum -a 256", chunkDelay: .milliseconds(20))
        try await rig.run("mkdir -p \(RemoteCommand.quoted(root))")
        let local = URL(fileURLWithPath: "/tmp/nya-local-files-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: local) }
        try await body(FilesScenario(rig: rig, local: local), fixture)
        await link.close()
        await shell.close()
    }

    /// Its memory bound is `LocalFilesMemoryTests`: footprint is the whole process's, and here other suites run beside it.
    @Test func transfers() async throws {
        try await withRig { scenario, _ in
            try await scenario.bigRoundTrip(megabytes: 40, memoryBound: nil)
            try await scenario.cancelMidTransfer()
            try await scenario.conflictsOnARealServer()
        }
    }

    @Test func treesAndHostileNames() async throws {
        try await withRig { scenario, _ in
            try await scenario.directoryRoundTrip(files: 40)
            try await scenario.hostileNames()
            #expect(try await scenario.permissionDenied())
        }
    }

    @Test func theGuardHoldsOnALocalFileSystem() async throws {
        let fixture = try LocalFixture(withBinary: false)
        defer { fixture.remove() }
        let log = LinkLog()
        let guarded = GuardedLink(inner: fixture.makeLink(), log: log, fileRoot: fixture.home)
        await #expect(throws: (any Error).self) { _ = try await guarded.openSocket(RemotePath("/Users/x/.config/herdr/herdr.sock")) }
        await #expect(throws: (any Error).self) { _ = try await guarded.exec(RemoteCommand(loginShellLine: "herdr server stop")) }
        let files = try await guarded.fileSystem()
        await #expect(throws: (any Error).self) { _ = try await files.list(RemotePath(LocalEnvironment.accountHome())) }
    }
}

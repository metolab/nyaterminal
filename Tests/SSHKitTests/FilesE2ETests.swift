import AppKit
import Darwin
import Domain
@testable import FeatureFiles
@testable import FeatureTerminal
import Fleet
import Foundation
import HerdrClient
import HostLink
import MachineRuntime
import SSHHostLink
import TerminalBackend
import Testing
import Transfers
import Vault

// See docs/TESTING.md. Run on the fixture whenever this runs, and on lyn with `NYA_E2E_HOST` set and only under /tmp/nyatest.

private func temporaryLocal() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("nya-files-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// A fixture's sshd, one host link for files and another to check them from. Nothing here runs herdr.
@MainActor
private func withFixtureRig(_ body: (FilesScenario, SshdFixture) async throws -> Void) async throws {
    let fixture = try SshdFixture()
    let secrets = InMemorySecretStore()
    let keys = KeyVault(store: secrets)
    let knownHosts = KnownHostsStore(store: secrets)
    let key = try await keys.importKey(name: "lab", pem: Data(contentsOf: fixture.userKeyPath)).id
    let host = Domain.Host(
        name: "local", address: "127.0.0.1", port: fixture.port, user: fixture.user, auth: .privateKey(keyID: key)
    )
    try await knownHosts.trust(KnownHost(
        host: host.address, port: host.port, algorithm: "ssh-ed25519", fingerprint: try fixture.hostFingerprint()
    ))
    let link = SSHHostLink.forMachineRuntime(host: host, keys: keys, secrets: secrets, knownHosts: knownHosts)
    let shell = SSHHostLink.forMachineRuntime(host: host, keys: keys, secrets: secrets, knownHosts: knownHosts)
    let root = fixture.directory.appendingPathComponent("files").path
    let rig = FilesRig(link: link, shell: shell, root: root, cut: {
        // The sessions die with their connections, and the listener stays so that they can come back.
        let pid = try #require(fixture.pid)
        SshdFixture.descendants(of: pid).forEach { Darwin.kill($0, SIGKILL) }
    }, sha256Command: "shasum -a 256")
    try await rig.run("mkdir -p \(RemoteCommand.quoted(root))")
    let local = try temporaryLocal()
    defer { try? FileManager.default.removeItem(at: local) }
    try await body(FilesScenario(rig: rig, local: local), fixture)
    await link.close()
    await shell.close()
}

/// The bound on memory, for a transfer over SSH. `scripts/check.sh` runs this in a process of its own, as `NYA_MEMORY_SOLO`: a footprint
/// is the whole process's, and in the full run other suites' bursts are in the number.
@Suite(
    .serialized, .timeLimit(.minutes(4)),
    .enabled(if: SshdFixture.isAvailable && ProcessInfo.processInfo.environment["NYA_MEMORY_SOLO"] != nil)
)
@MainActor
struct FixtureFilesMemoryTests {
    @Test func aBigTransferDoesNotGrowMemory() async throws {
        try await withFixtureRig { scenario, _ in try await scenario.bigRoundTrip(megabytes: 200, memoryBound: 64) }
    }
}

@Suite(.serialized, .timeLimit(.minutes(10)), .enabled(if: SshdFixture.isAvailable))
@MainActor
struct FixtureFilesE2ETests {
    @Test func bigFiles() async throws {
        try await withFixtureRig { scenario, _ in try await scenario.bigRoundTrip(memoryBound: nil) }
    }

    @Test func cancellingAndConflicts() async throws {
        try await withFixtureRig { scenario, _ in
            try await scenario.cancelMidTransfer()
            try await scenario.conflictsOnARealServer()
        }
    }

    @Test func killedConnections() async throws {
        try await withFixtureRig { scenario, _ in try await scenario.connectionKilled() }
    }

    @Test func treesAndHostileNames() async throws {
        try await withFixtureRig { scenario, _ in
            try await scenario.directoryRoundTrip()
            try await scenario.hostileNames()
            #expect(try await scenario.permissionDenied(), "the fixture is not root, so this must have been tried")
            print("[files-e2e] names that are not UTF-8 on this file system: \(try await scenario.nonTextNames())")
        }
    }

    @Test func aBigDirectoryInTheBrowser() async throws {
        try await withFixtureRig { scenario, _ in
            let (directory, _) = try await scenario.bigDirectory()
            try await scenario.aListingDoesNotHoldUpOthers(directory)
            try await browse(directory, rig: scenario.rig, expecting: 12_000)
        }
    }

    /// A machine with no herdr at all, a real one, still has files, through the runtime's own link.
    @Test func filesNeedNoHerdr() async throws {
        let fixture = try SshdFixture()
        let secrets = InMemorySecretStore()
        let keys = KeyVault(store: secrets)
        let knownHosts = KnownHostsStore(store: secrets)
        let key = try await keys.importKey(name: "lab", pem: Data(contentsOf: fixture.userKeyPath)).id
        let host = Domain.Host(
            name: "local", address: "127.0.0.1", port: fixture.port, user: fixture.user, auth: .privateKey(keyID: key),
            herdrSession: "nyatest"
        )
        let (hosts, continuation) = AsyncStream.makeStream(of: [Domain.Host].self)
        continuation.yield([host])
        let fleet = Fleet(hosts: hosts, backend: HerdrBackend(), links: GuardedLinks(
            vault: keys, secrets: secrets, knownHosts: knownHosts, log: LinkLog(), fileRoot: fixture.directory.path
        ))
        await fleet.start()
        // Not trusted yet: a person has to say, and until then the machine's files are refused without a login attempt.
        for _ in 0..<400 {
            if case .attention(.hostKeyUnknown)? = await fleet.currentSnapshot().machine(host.id)?.connection { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        await #expect(throws: MachineCommandError.needsPerson) { _ = try await fleet.fileSystem(for: host.id) }
        try await knownHosts.trust(KnownHost(
            host: host.address, port: host.port, algorithm: "ssh-ed25519", fingerprint: try fixture.hostFingerprint()
        ))
        await fleet.retry(host.id)
        var state: MachineConnectionState?
        for _ in 0..<400 {
            state = await fleet.currentSnapshot().machine(host.id)?.connection
            if case .attention(.backendMissing)? = state { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard case .attention(.backendMissing)? = state else {
            Issue.record("expected no herdr, got \(String(describing: state))")
            await fleet.stop()
            return
        }
        await #expect(throws: (any Error).self) { _ = try await fleet.terminalAccess(for: host.id) }
        let fileSystem = try await fleet.fileSystem(for: host.id)
        let root = fixture.directory.path
        let writer = try await fileSystem.openWrite(RemotePath(root + "/hello"), mode: .createNew, permissions: 0o644)
        try await writer.write(Data("hi".utf8))
        try await writer.finish()
        #expect(try await fileSystem.stat(RemotePath(root + "/hello")).size == 2)
        await #expect(throws: HostLinkError.self) { _ = try await fileSystem.list(RemotePath("/etc")) }
        await fleet.stop()
    }

    @Test func theGuardRefusesEverythingOutsideItsRoot() async throws {
        try await withFixtureRig { scenario, _ in
            let guarded = try await scenario.rig.fileSystem(for: scenario.rig.machine)
            let outside = [
                "/etc/hosts", "/", "/tmp", scenario.rig.root + "/../x", scenario.rig.root + "-other", "relative",
                scenario.rig.root + "/./x",
            ]
            for path in outside {
                await #expect(throws: HostLinkError.self, "\(path)") { try await guarded.removeFile(RemotePath(path)) }
                await #expect(throws: HostLinkError.self, "\(path)") { try await guarded.removeDirectory(RemotePath(path)) }
                await #expect(throws: HostLinkError.self, "\(path)") {
                    try await guarded.rename(RemotePath(scenario.rig.root + "/a"), to: RemotePath(path), overwrite: true)
                }
            }
        }
    }
}

/// The browser's real model on a real listing, with the main actor watched.
@MainActor
private func browse(_ directory: RemotePath, rig: FilesRig, expecting count: Int) async throws {
    let center = TransferCenter(provider: rig)
    let model = FileBrowserModel(machine: rig.machine, dependencies: FilesDependencies(
        fileSystems: rig, transfers: center, downloads: FileManager.default.temporaryDirectory
    ))
    var longest: Duration = .zero
    let ticker = Task { @MainActor in
        var last = ContinuousClock.now
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(5))
            longest = max(longest, ContinuousClock.now - last)
            last = .now
        }
    }
    let start = ContinuousClock.now
    model.load(directory)
    while model.path == nil, model.failure == nil, ContinuousClock.now - start < .seconds(120) {
        try await Task.sleep(for: .milliseconds(10))
    }
    let took = ContinuousClock.now - start
    ticker.cancel()
    #expect(model.failure == nil, "\(String(describing: model.failure))")
    #expect(model.rows.count == count)
    #expect(model.rows.first?.name == "entry-1", "numeric order: \(model.rows.prefix(3).map(\.name))")
    print("[files-e2e] browser with \(count) entries ready in \(took), longest main actor gap \(longest)")
    // Only a number for the report: other tests share the main actor in a parallel run. `aBigDirectoryIsArrangedOffTheMainActor` is the check.
}

/// Pastes on real panes.
@MainActor
struct PaneScenario {
    let lab: TerminalLab
    let scenario: TerminalScenario
    let root: String

    private struct Files: FileSystemProviding {
        let fleet: Fleet
        func fileSystem(for machine: MachineID) async throws -> any RemoteFileSystem {
            try await fleet.fileSystem(for: machine)
        }
    }

    /// A real shell: types the start of a command, pastes, and runs it. What arrives is what the shell got.
    func pasteFilesIntoAPane(local: URL) async throws {
        var limits = PasteLimits()
        limits.directory = root + "/pasted"
        // The uploader looks only as far up as it has to, and the guard does not let it look at /tmp.
        let made = try await lab.outside.exec(RemoteCommand(loginShellLine: "mkdir -p \(RemoteCommand.quoted(root))"))
        _ = try await made.readToEnd()
        await made.close()
        let uploader = PasteUploader(provider: Files(fleet: lab.fleet), limits: limits)
        lab.hub.pasteUploader = uploader
        let pane = try await scenario.openPane(label: "paste")
        try await pane.waitForPrompt()
        let hostile = local.appendingPathComponent("it's a $(touch pwned) `x`.png")
        try Data(repeating: 0xAB, count: 12_345).write(to: hostile)
        pane.type("ls -l ")
        try await Task.sleep(for: .milliseconds(300))
        pane.session.pasteAttachmentsForTesting([.file(hostile)])
        try await pane.waitForScreen("the path in the command line", within: .seconds(60)) {
            $0.contains("/pasted/nya-") && $0.contains(".png")
        }
        pane.type("\r")
        try await pane.waitForScreen("ls on the path") { $0.contains("12345") && $0.contains("-rw-------") }
        print("[files-e2e] pasted a file, the shell got:\n\(pane.screen)")
        #expect(pane.session.attachmentActivity == nil)
        // An image, as a screenshot would be, into a program that reads a line.
        pane.type("clear; cat -v\r")
        try await Task.sleep(for: .milliseconds(500))
        pane.session.pasteAttachmentsForTesting([.data(Data("not really a png".utf8), suggestedName: "pasted-image.png")])
        try await pane.waitForScreen("the image's path") { $0.contains("-pasted-image.png") }
        pane.type("\r\u{4}")
        try await pane.waitForPrompt()
        try await scenario.finishWorkspace(of: pane)
        lab.hub.pasteUploader = nil
    }
}

@Suite(.serialized, .timeLimit(.minutes(6)), .enabled(if: SshdFixture.isAvailable && hasLocalHerdr))
@MainActor
struct FixturePaneE2ETests {
    @Test func pasteAFileAndAnImage() async throws {
        let local = try temporaryLocal()
        defer { try? FileManager.default.removeItem(at: local) }
        try await withLocalLab { scenario, fixture in
            let pane = PaneScenario(lab: scenario.lab, scenario: scenario, root: fixture.directory.path + "/files")
            try await pane.pasteFilesIntoAPane(local: local)
        }
    }
}

/// lyn: only `nyatest`, only /tmp/nyatest, and what it kills it started. See docs/TESTING.md.
@Suite(.serialized, .timeLimit(.minutes(25)), .enabled(if: ProcessInfo.processInfo.environment["NYA_E2E_HOST"] != nil))
@MainActor
struct LynFilesE2ETests {
    private static let root = "/tmp/nyatest"
    private static let notOurs: Set<String> = ["3903", "930658", "2297181"]

    private struct Setup {
        let host: Domain.Host
        let keys: KeyVault
        let secrets: any SecretStore
        let knownHosts: KnownHostsStore
        let outside: SSHHostLink
    }

    private func setUp() async throws -> Setup {
        let environment = ProcessInfo.processInfo.environment
        let secrets = InMemorySecretStore()
        let keys = KeyVault(store: secrets)
        let knownHosts = KnownHostsStore(store: secrets)
        let keyPath = try #require(environment["NYA_E2E_KEY_PATH"])
        let pem = try Data(contentsOf: URL(fileURLWithPath: (keyPath as NSString).expandingTildeInPath))
        let host = Domain.Host(
            name: "lyn", address: try #require(environment["NYA_E2E_HOST"]),
            port: UInt16(environment["NYA_E2E_PORT"] ?? "22") ?? 22, user: try #require(environment["NYA_E2E_USER"]),
            auth: .privateKey(keyID: try await keys.importKey(name: "lab", pem: pem).id), herdrSession: "nyatest"
        )
        let outside = SSHHostLink.forMachineRuntime(host: host, keys: keys, secrets: secrets, knownHosts: knownHosts)
        do {
            _ = try await outside.home()
        } catch HostLinkError.hostKeyUnknown(let presented) {
            try await knownHosts.trust(KnownHost(
                host: host.address, port: host.port, algorithm: presented.algorithm, fingerprint: presented.fingerprint
            ))
        }
        return Setup(host: host, keys: keys, secrets: secrets, knownHosts: knownHosts, outside: outside)
    }

    private func run(_ command: String, on link: any HostLink) async throws -> String {
        let stream = try await link.exec(RemoteCommand(loginShellLine: command))
        let output = try await stream.readToEnd()
        await stream.close()
        return String(decoding: output, as: UTF8.self)
    }

    /// The session behind the one `sftp-server` holding a file open under /tmp/nyatest: nothing else works there, so that process is ours.
    /// Only that one is signalled, by its exact PID, and never one of the three that are not ours.
    private func killOurSFTPSession(on link: any HostLink) async throws {
        let script = """
        for p in $(pgrep -x sftp-server); do \
        if ls -l /proc/$p/fd 2>/dev/null | grep -qF ' /tmp/nyatest/'; then ps -o ppid= -p $p; fi; \
        done
        """
        let parents = try await run(script, on: link).split(whereSeparator: \.isWhitespace).map(String.init)
        try #require(parents.count == 1, "expected one sftp-server of ours, found \(parents)")
        let pid = try #require(parents.first)
        try #require(Int(pid) != nil && !Self.notOurs.contains(pid), "refusing to signal \(pid)")
        print("[files-e2e] killing our own SFTP session on lyn, sshd pid \(pid)")
        _ = try await run("kill -TERM \(pid)", on: link)
    }

    /// One size, for comparing with what `ssh` does on the same link at the same moment. Only with `NYA_SPEED_TEST` set.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NYA_SPEED_TEST"] != nil))
    func uploadSpeedOnLyn() async throws {
        let setup = try await setUp()
        let link = SSHHostLink.forMachineRuntime(
            host: setup.host, keys: setup.keys, secrets: setup.secrets, knownHosts: setup.knownHosts
        )
        let outside = setup.outside
        let local = try temporaryLocal()
        defer { try? FileManager.default.removeItem(at: local) }
        let rig = FilesRig(link: link, shell: outside, root: Self.root, cut: {}, sha256Command: "sha256sum")
        try await rig.run("mkdir -p \(Self.root)")
        try await FilesScenario(rig: rig, local: local).bigRoundTrip(megabytes: Int(ProcessInfo.processInfo.environment["NYA_SPEED_MB"] ?? "") ?? 50)
        await link.close()
        _ = try await run("rm -rf \(Self.root)", on: outside)
        await outside.close()
    }

    @Test func filesOnLyn() async throws {
        let setup = try await setUp()
        let free = try await run("df -m /tmp | tail -1", on: setup.outside)
        print("[files-e2e] lyn /tmp before: \(free)")
        let leftover = try await run("ls -A \(Self.root) 2>/dev/null; true", on: setup.outside)
        try #require(leftover.isEmpty, "something is left in \(Self.root): \(leftover)")
        let link = SSHHostLink.forMachineRuntime(
            host: setup.host, keys: setup.keys, secrets: setup.secrets, knownHosts: setup.knownHosts
        )
        let outside = setup.outside
        let notOursBefore = try await run("for p in 3903 930658 2297181; do kill -0 $p 2>/dev/null && echo $p; done; true", on: outside)
        let root = Self.root
        let local = try temporaryLocal()
        defer { try? FileManager.default.removeItem(at: local) }
        let rig = FilesRig(link: link, shell: outside, root: root, cut: { [self] in
            try await killOurSFTPSession(on: outside)
        }, sha256Command: "sha256sum")
        do {
            try await rig.run("mkdir -p \(root)")
            let scenario = FilesScenario(rig: rig, local: local)
            try await scenario.bigRoundTrip()
            let terminalConnections = await link.connectionCount
            #expect(terminalConnections <= 1, "SFTP is on a connection of its own, and it held \(terminalConnections) others")
            #expect(await link.hasFileSystemConnection)
            try await scenario.cancelMidTransfer()
            try await scenario.conflictsOnARealServer()
            try await scenario.connectionKilled()
            try await scenario.directoryRoundTrip()
            try await scenario.hostileNames()
            let denied = try await scenario.permissionDenied()
            print("[files-e2e] permission denied on lyn tried: \(denied)")
            #expect(try await scenario.nonTextNames(), "tmpfs on lyn takes such a name")
            let (directory, _) = try await scenario.bigDirectory()
            try await scenario.aListingDoesNotHoldUpOthers(directory)
            try await browse(directory, rig: rig, expecting: 12_000)
        } catch {
            Issue.record("scenario failed: \(error)")
        }
        await link.close()
        _ = try await run("chattr -i \(root)/denied/locked 2>/dev/null; rm -rf \(root)", on: outside)
        #expect(try await run("ls -A \(root) 2>/dev/null; true", on: outside).isEmpty)
        #expect(try await run("for p in 3903 930658 2297181; do kill -0 $p 2>/dev/null && echo $p; done; true", on: outside) == notOursBefore)
        print("[files-e2e] lyn /tmp after: \(try await run("df -m /tmp | tail -1", on: outside))")
        await outside.close()
    }

    @Test func pasteOnLyn() async throws {
        let setup = try await setUp()
        let outside = setup.outside
        let local = try temporaryLocal()
        defer { try? FileManager.default.removeItem(at: local) }
        let leftover = try await run(#"ls "$HOME/.config/herdr/sessions" 2>/dev/null; ls /tmp/nyatest 2>/dev/null; true"#, on: outside)
        try #require(!leftover.contains("nyatest"), "a previous run left session nyatest behind: \(leftover)")
        let home = try await run(#"printf %s "$HOME""#, on: outside)
        let before = try await defaultIDs(on: outside, home: home)
        let notOursBefore = try await run("for p in 3903 930658 2297181; do kill -0 $p 2>/dev/null && echo $p; done; true", on: outside)
        let lab = TerminalLab(
            host: setup.host, keys: setup.keys, secrets: setup.secrets, knownHosts: setup.knownHosts, socketPrefix: nil,
            limits: labLimits(limit: 12, backlogHighWater: nil)
        )
        await lab.start()
        let agentDirectory = "/tmp/nyatest/agent"
        do {
            try await lab.waitForMachine("no server yet") {
                if case .backoff(let info) = $0.connection, case .serverNotRunning = info.failure { return true }
                return false
            }
            try await #require(await lab.fleet.runtime(for: lab.machine)).startServer()
            try await lab.waitForMachine("online") { $0.connection == .online }
            let scenario = TerminalScenario(lab: lab, herdrPath: "/root/.local/bin/herdr", utf8Locale: "C.UTF-8")
            let panes = PaneScenario(lab: lab, scenario: scenario, root: "/tmp/nyatest")
            try await panes.pasteFilesIntoAPane(local: local)
        } catch {
            Issue.record("scenario failed: \(error)")
        }
        await lab.finish()
        let digest = try await run("printf %s \(RemoteCommand.quoted(agentDirectory)) | md5sum | cut -d' ' -f1", on: outside)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let chats = digest.isEmpty ? "" : "\"$HOME/.cursor/chats/\(digest)\""
        _ = try await run(
            """
            "$HOME/.local/bin/herdr" --session nyatest server stop >/dev/null 2>&1; sleep 1
            rm -rf /tmp/nyatest "$HOME/.config/herdr/sessions/nyatest" "$HOME/.cursor/projects/tmp-nyatest-agent" \(chats)
            rmdir "$HOME/.config/herdr/sessions" 2>/dev/null; true
            """,
            on: outside
        )
        #expect(try await defaultIDs(on: outside, home: home) == before, "the default session changed")
        #expect(try await run("for p in 3903 930658 2297181; do kill -0 $p 2>/dev/null && echo $p; done; true", on: outside) == notOursBefore)
        let remaining = try await run("pgrep -fa 'session nyatest|sessions/nyatest' | grep -v pgrep; ls /tmp/nyatest 2>/dev/null; true", on: outside)
        #expect(!remaining.contains("herdr"), "left behind: \(remaining)")
        print("[files-e2e] left on lyn: \(remaining.isEmpty ? "nothing" : remaining)")
        await outside.close()
    }

    private func defaultIDs(on link: any HostLink, home: String) async throws -> String {
        let socket = RemotePath("\(home)/.config/herdr/herdr.sock")
        let client = HerdrClient(link: link, endpoint: HerdrEndpoint(transport: .socket(socket), session: nil))
        let snapshot = try await client.snapshot()
        let ids = snapshot.workspaces.map(\.id.rawValue) + snapshot.tabs.map(\.id.rawValue) + snapshot.panes.map(\.id.rawValue)
        return ids.sorted().joined(separator: ",")
    }
}

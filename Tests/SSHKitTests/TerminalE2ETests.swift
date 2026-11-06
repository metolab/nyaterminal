import Darwin
import Domain
@testable import FeatureTerminal
import Fleet
import Foundation
import HerdrClient
import HostLink
import MachineRuntime
import SSHHostLink
import Testing
import Vault

// Real terminals against real herdr. Each scenario is in `TerminalE2EScenario`. Print lines tagged `[terminal-e2e]` are what the
// phase's report quotes. See docs/TESTING.md.

let localHerdr = ProcessInfo.processInfo.environment["NYA_HERDR"]
    ?? (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/herdr")

let hasLocalHerdr = FileManager.default.isExecutableFile(atPath: localHerdr)

/// Short enough that a test can watch it end, long enough to matter.
func labLimits(limit: Int = 6, backlogHighWater: Int? = nil, grace: Duration = .seconds(2)) -> TerminalLimits {
    var limits = TerminalLimits()
    limits.maxAttachedPerMachine = limit
    limits.hiddenGrace = grace
    if let backlogHighWater {
        limits.backlogHighWater = backlogHighWater
        limits.backlogLowWater = backlogHighWater / 4
    }
    return limits
}

/// A fixture sshd with a throwaway `$HOME`, so that `herdr --session nyatest` there has all of its files inside it. The
/// fixture's sessions do not inherit this process's `HERDR_*`: sshd starts them with a clean environment.
@MainActor
func withLocalLab(
    limit: Int = 6, backlogHighWater: Int? = nil, terminals: HerdrBackend.Terminals = .controlStreams,
    grace: Duration = .seconds(2), _ body: (TerminalScenario, SshdFixture) async throws -> Void
) async throws {
    let fixture = try SshdFixture()
    let bin = fixture.home.appendingPathComponent(".local/bin")
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
        at: bin.appendingPathComponent("herdr"), withDestinationURL: URL(fileURLWithPath: localHerdr)
    )
    let secrets = InMemorySecretStore()
    let keys = KeyVault(store: secrets)
    let knownHosts = KnownHostsStore(store: secrets)
    let key = try await keys.importKey(name: "lab", pem: Data(contentsOf: fixture.userKeyPath)).id
    let host = Domain.Host(
        name: "local", address: "127.0.0.1", port: fixture.port, user: fixture.user, auth: .privateKey(keyID: key),
        herdrSession: "nyatest"
    )
    try await knownHosts.trust(KnownHost(
        host: host.address, port: host.port, algorithm: "ssh-ed25519", fingerprint: try fixture.hostFingerprint()
    ))
    let lab = TerminalLab(
        host: host, keys: keys, secrets: secrets, knownHosts: knownHosts,
        socketPrefix: fixture.home.resolvingSymlinksInPath().path,
        limits: labLimits(limit: limit, backlogHighWater: backlogHighWater, grace: grace),
        fileRoot: fixture.directory.path, terminals: terminals
    )
    defer {
        // `-i`, as this may run in a herdr pane, whose HERDR_* variables name the real session.
        _ = try? Shell.run("/usr/bin/env", ["-i", "HOME=\(fixture.home.path)", localHerdr, "--session", "nyatest", "server", "stop"], timeout: 15)
    }
    await lab.start()
    try await lab.waitForMachine("no server yet") {
        if case .backoff(let info) = $0.connection, case .serverNotRunning = info.failure { return true }
        return false
    }
    let runtime = try #require(await lab.fleet.runtime(for: lab.machine))
    try await runtime.startServer()
    try await lab.waitForMachine("online") { $0.connection == .online }
    do {
        try await body(TerminalScenario(lab: lab, herdrPath: bin.appendingPathComponent("herdr").path), fixture)
    } catch {
        Issue.record("scenario failed: \(error)")
    }
    await lab.finish()
}

@Suite(.serialized, .timeLimit(.minutes(6)), .enabled(if: SshdFixture.isAvailable && hasLocalHerdr))
@MainActor
struct LocalTerminalE2ETests {
    @Test func textAndPrograms() async throws {
        try await withLocalLab { scenario, _ in
            try await scenario.shellEcho()
            try await scenario.wideCharacters()
            try await scenario.vim()
            try await scenario.htop()
            let report = try await scenario.latency()
            print("[terminal-e2e] local latency: \(report)")
        }
    }

    @Test func sizeAndScrollback() async throws {
        try await withLocalLab { scenario, _ in
            try await scenario.resize()
            try await scenario.splits()
            try await scenario.scrollback()
        }
    }

    @Test func volume() async throws {
        try await withLocalLab { scenario, _ in
            try await scenario.flood()
        }
    }

    /// The server coalesces so well that a real parser is rarely behind. With a mark this low, reading does stop and start,
    /// and the screen must still end up right.
    @Test func volumeWithBackpressure() async throws {
        try await withLocalLab(backlogHighWater: 1024) { scenario, _ in
            try await scenario.flood()
        }
    }

    @Test func managementAndMouse() async throws {
        try await withLocalLab { scenario, _ in
            try await scenario.renameAndSwap()
            try await scenario.mouse(serverHasIt: await scenario.lab.snapshot()?.server?.supportsTerminalMouse ?? true)
        }
    }

    @Test func losingThings() async throws {
        try await withLocalLab { scenario, fixture in
            try await scenario.reattachAfterLostConnection {
                // The sessions die with the connection. The listener stays, so the machine can come back.
                let pid = try #require(fixture.pid)
                SshdFixture.descendants(of: pid).forEach { Darwin.kill($0, SIGKILL) }
            }
            try await scenario.takeover()
            try await scenario.paneCloses()
            try await scenario.serverRestart()
        }
    }

    /// Reload, then a restart that takes up an updated herdr: `NYA_HERDR` is what the server starts on, and `NYA_HERDR_UPDATE` the
    /// newer binary, as in the owner's case (0.9.1 running, 0.9.3 installed). Without it the restart is onto the same binary.
    @Test func reloadAndRestartAfterAnUpdate() async throws {
        try await withLocalLab { scenario, _ in
            try await scenario.reload()
            let newer = ProcessInfo.processInfo.environment["NYA_HERDR_UPDATE"]
            try await scenario.restartAfterAnUpdate(update: newer.map { binary in
                { try updateFixtureHerdr(at: scenario.herdrPath, to: binary) }
            })
        }
    }

    @Test func moreThanTheLimit() async throws {
        try await withLocalLab(limit: 10) { scenario, _ in
            try await scenario.attachCap(limit: 10)
            try await scenario.offScreen(grace: .seconds(2))
        }
    }
}

/// lyn, only ever session `nyatest`, and files only under /tmp/nyatest. The default session gets read-only calls, whose results
/// must not change. Nothing on the machine is signalled but what this test started, by exact PID. See docs/TESTING.md.
@Suite(.serialized, .timeLimit(.minutes(15)), .enabled(if: ProcessInfo.processInfo.environment["NYA_E2E_HOST"] != nil))
@MainActor
struct RemoteTerminalE2ETests {
    private static let notOurs = ["3903", "930658", "2297181"]

    private func run(_ command: String, on link: SSHHostLink) async throws -> String {
        let stream = try await link.exec(RemoteCommand(loginShellLine: command))
        let output = try await stream.readToEnd()
        await stream.close()
        return String(decoding: output, as: UTF8.self)
    }

    private func defaultSessionFingerprint(on link: SSHHostLink, home: String) async throws -> String {
        let socket = RemotePath("\(home)/.config/herdr/herdr.sock")
        let client = HerdrClient(link: link, endpoint: HerdrEndpoint(transport: .socket(socket), session: nil))
        let snapshot = try await client.snapshot()
        let ids = snapshot.workspaces.map(\.id.rawValue) + snapshot.tabs.map(\.id.rawValue) + snapshot.panes.map(\.id.rawValue)
        return ids.sorted().joined(separator: ",")
    }

    private func alive(_ pids: [String], on link: SSHHostLink) async throws -> [String] {
        let list = pids.joined(separator: " ")
        return try await run("for p in \(list); do kill -0 $p 2>/dev/null && echo $p; done; true", on: link)
            .split(separator: "\n").map(String.init)
    }

    private func cleanUp(on link: SSHHostLink, directory: String) async throws {
        let digest = try await run("printf %s \(RemoteCommand.quoted(directory)) | md5sum | cut -d' ' -f1", on: link)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let project = "tmp-nyatest-" + URL(fileURLWithPath: directory).lastPathComponent
        let chats = digest.isEmpty ? "" : "\"$HOME/.cursor/chats/\(digest)\""
        _ = try await run(
            """
            "$HOME/.local/bin/herdr" --session nyatest server stop >/dev/null 2>&1; sleep 1
            rm -rf /tmp/nyatest "$HOME/.config/herdr/sessions/nyatest" "$HOME/.cursor/projects/\(project)" \(chats)
            rmdir "$HOME/.config/herdr/sessions" 2>/dev/null; true
            """,
            on: link
        )
    }

    @Test func realProgramsOnLyn() async throws {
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
        let lab = TerminalLab(
            host: host, keys: keys, secrets: secrets, knownHosts: knownHosts, socketPrefix: nil,
            limits: labLimits(limit: 12, backlogHighWater: nil)
        )
        await lab.start()
        // Learns the key the way a person accepting it would.
        try await lab.waitForMachine("the unknown key") {
            if case .attention(.hostKeyUnknown) = $0.connection { return true }
            return false
        }
        guard case .attention(.hostKeyUnknown(let presented))? = await lab.snapshot()?.connection else { return }
        try await knownHosts.trust(KnownHost(
            host: host.address, port: host.port, algorithm: presented.algorithm, fingerprint: presented.fingerprint
        ))
        let outside = SSHHostLink.forMachineRuntime(host: host, keys: keys, secrets: secrets, knownHosts: knownHosts)
        let home = try await run(#"printf %s "$HOME""#, on: outside)
        let before = try await defaultSessionFingerprint(on: outside, home: home)
        let leftover = try await run(#"ls "$HOME/.config/herdr/sessions" 2>/dev/null; ls /tmp/nyatest 2>/dev/null; true"#, on: outside)
        try #require(!leftover.contains("nyatest"), "a previous run left session nyatest behind: \(leftover)")
        let notOursBefore = try await alive(Self.notOurs, on: outside)
        let agentDirectory = "/tmp/nyatest/agent"
        do {
            await lab.fleet.retry(lab.machine)
            try await lab.waitForMachine("no server yet") {
                if case .backoff(let info) = $0.connection, case .serverNotRunning = info.failure { return true }
                return false
            }
            try await #require(await lab.fleet.runtime(for: lab.machine)).startServer()
            try await lab.waitForMachine("online") { $0.connection == .online }
            #expect(await lab.snapshot()?.server?.supportsTerminalMouse == false, "lyn runs 0.9.0")
            let scenario = TerminalScenario(lab: lab, herdrPath: "/root/.local/bin/herdr", utf8Locale: "C.UTF-8")
            try await scenario.shellEcho()
            try await scenario.wideCharacters()
            try await scenario.vim()
            try await scenario.htop()
            print("[terminal-e2e] lyn latency: \(try await scenario.latency())")
            try await scenario.flood()
            try await scenario.resize()
            try await scenario.splits()
            try await scenario.scrollback()
            try await scenario.renameAndSwap()
            try await scenario.mouse(serverHasIt: false)
            // Session nyatest only: the lab's link refuses any other session's command, and a live handoff is one.
            try await scenario.reload()
            try await scenario.restartAfterAnUpdate(update: nil)
            try await scenario.reattachAfterLostConnection {
                // The connection a control stream is on, by the PID of its own exec's sshd. Nothing else on the machine.
                let access = try await lab.fleet.terminalAccess(for: lab.machine)
                let stream = try await access.link.exec(RemoteCommand(loginShellLine: "kill -TERM $PPID"))
                _ = try? await stream.readToEnd()
                await stream.close()
            }
            try await scenario.takeover()
            try await scenario.paneCloses()
            try await scenario.attachCap(limit: 12)
            try await scenario.offScreen(grace: .seconds(2))
            try await scenario.cursorAgent(directory: agentDirectory)
            try await scenario.serverRestart()
        } catch {
            Issue.record("scenario failed: \(error)")
        }
        await lab.finish()
        try await cleanUp(on: outside, directory: agentDirectory)
        #expect(try await defaultSessionFingerprint(on: outside, home: home) == before, "the default session changed")
        #expect(try await alive(Self.notOurs, on: outside) == notOursBefore, "something that is not ours went away")
        let remaining = try await run("pgrep -fa 'session nyatest|sessions/nyatest' | grep -v pgrep; ls /tmp/nyatest 2>/dev/null; true", on: outside)
        #expect(!remaining.contains("herdr"), "left behind: \(remaining)")
        print("[terminal-e2e] left on lyn: \(remaining.isEmpty ? "nothing" : remaining)")
        await outside.close()
    }
}

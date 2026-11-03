import Darwin
import Foundation
@testable import HerdrClient
@testable import HostLink
@testable import MachineRuntime
@testable import SSHHostLink
import Testing

/// sshd runs an exec's command line with the account's login shell. Every command line the product makes goes through each shell on this
/// Mac here, exactly as it is sent. fish is not installed, see "Remote commands" in docs/ARCHITECTURE.md for why its reading is the same.
/// Serialized: each case waits for a shell on a thread of the cooperative pool, and thirty at once starved every other suite.
@Suite(.serialized, .timeLimit(.minutes(3))) struct LoginShellTests {
    static let shells = ["/bin/sh", "/bin/bash", "/bin/zsh", "/bin/csh", "/bin/tcsh"]
        .filter { FileManager.default.isExecutableFile(atPath: $0) }

    private let home: URL

    init() throws {
        home = URL(fileURLWithPath: "/tmp/nya-shell-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    /// As sshd does it: the shell, `-c`, the line. Nothing of this process's environment.
    private func run(_ shell: String, _ command: RemoteCommand, input: Data? = nil, environment: [String] = []) throws -> String {
        let base = ["-i", "HOME=\(home.path)", "PATH=/usr/bin:/bin:/usr/sbin:/sbin", "SHELL=\(shell)"]
        return try Shell.run("/usr/bin/env", base + environment + [shell, "-c", command.commandLine], input: input, timeout: 20)
    }

    private static let hostile = [
        "a b", "it's", #"back\slash"#, #"end\"#, "!bang !! !$", "$HOME", "*", "semi;colon", "~", "`x`", #""dq""#, "tab\tx",
        "line\nbreak", "trailing\n", "", "日本語", "%s%d", "'", #"\'"#, "#comment",
    ]

    @Test(arguments: shells)
    func everyWordArrivesAsItIs(shell: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let echo = #"for a do printf '[%s]' "$a"; done"#
        for words in [Self.hostile, Self.hostile.filter(RemoteCommand.isQuotableEverywhere)] {
            let output = try run(shell, .script(echo, name: "echo", arguments: words))
            #expect(output == words.map { "[\($0)]" }.joined(), "\(shell): \(RemoteCommand.script(echo, name: "echo", arguments: words))")
        }
    }

    @Test(arguments: shells)
    func locatingHerdrReadsTheSameEverywhere(shell: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let bin = home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let fake = bin.appendingPathComponent("herdr")
        try "#!/bin/sh\necho 'herdr 9.9.9'\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let command = RemoteCommand.script(HerdrLocation.script, name: "herdr-locate", arguments: ["nya test's"])
        let location = try HerdrLocation.parse(output: try run(shell, command, environment: ["NYA_LOCATE_NO_LOGIN_SHELL=1"]))
        #expect(location.home.value == home.path)
        #expect(location.socketPath.value == home.path + "/.config/herdr/sessions/nya test's/herdr.sock")
        #expect(location.herdrPath == fake.path)
        #expect(location.herdrVersion == "herdr 9.9.9")
    }

    /// The server starts in a session of its own, with the words it was given, whatever the shell.
    @Test(arguments: shells)
    func startingAServerDetachesIt(shell: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let report = home.appendingPathComponent("report")
        let fake = home.appendingPathComponent("fake herdr")
        try """
            #!/bin/sh
            printf '%s|' "$@" > '\(report.path).part'
            echo >> '\(report.path).part'
            ps -o pgid= -p $$ | tr -d ' ' >> '\(report.path).part'
            echo $$ >> '\(report.path).part'
            mv '\(report.path).part' '\(report.path)'
            """.write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        _ = try run(shell, HerdrServerControl.startCommand(herdrPath: fake.path, session: "nya!test"))
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: report.path), Date() < deadline { usleep(20_000) }
        let lines = try String(contentsOf: report, encoding: .utf8).split(separator: "\n").map(String.init)
        try #require(lines.count == 3, "\(lines)")
        #expect(lines[0] == "--session|nya!test|server|")
        #expect(lines[1] == lines[2], "its own process group, so a signal to the exec's group does not reach it")
    }

    @Test(arguments: shells)
    func aHandoffReportsBothStreams(shell: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let fake = home.appendingPathComponent("herdr")
        try "#!/bin/sh\necho \"args $*\"\necho 'live handoff complete' >&2\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let output = try run(shell, HerdrServerControl.liveHandoffCommand(herdrPath: fake.path, session: "nyatest"))
        #expect(output.contains("args --session nyatest server live-handoff --import-exe \(fake.path)"))
        #expect(output.contains("live handoff complete"))
    }

    @Test(arguments: shells)
    func anUpdateSaysItsStatusLast(shell: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let fake = home.appendingPathComponent("herdr")
        try "#!/bin/sh\necho \"args $*\"\necho 'no network' >&2\nexit 3\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let output = try run(shell, HerdrServerControl.updateCommand(herdrPath: fake.path))
        #expect(output.contains("args update\n"))
        #expect(output.contains("no network"))
        #expect(output.hasSuffix("nya-exit 3\n"))
    }

    /// The connection test finds herdr whatever the login shell: it was a line for that shell, and fish and csh refused its loop.
    @Test(arguments: shells)
    func theConnectionTestFindsHerdrEverywhere(shell: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let bin = home.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let fake = bin.appendingPathComponent("herdr")
        try "#!/bin/sh\necho 'herdr 9.9.9'\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        #expect(try run(shell, ConnectionProbe.homeCommand) == home.path)
        let found = try run(shell, ConnectionProbe.locateCommand).split(separator: "\n").map(String.init)
        #expect(found == [fake.path, "herdr 9.9.9"], "\(shell): \(found)")
    }

    /// A branch, a detached head, and a directory that is no repository, which says nothing.
    @Test(arguments: shells)
    func gitBranchesAreReadEverywhere(shell: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let repo = home.appendingPathComponent("a repo")
        let plain = home.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        _ = try Shell.run("/usr/bin/env", ["-i", "HOME=\(home.path)", "PATH=/usr/bin:/bin", "/usr/bin/git", "init", "-q",
            "-b", "feat/robot_live", repo.path], timeout: 20)
        let command = RemoteCommand.script(MachineRuntime.branchScript, name: "nya-git-branch",
            arguments: [repo.path, plain.path])
        let output = try run(shell, command)
        #expect(MachineRuntime.branches(from: output, asked: [repo.path, plain.path]) == [repo.path: "feat/robot_live"],
            "\(shell): \(output)")
    }

    @Test(arguments: shells)
    func installingAKeyWorksEverywhere(shell: String) throws {
        defer { try? FileManager.default.removeItem(at: home) }
        let line = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOv0dummykeyforthetestonly0000000000000000 it's me"
        let command = RemoteCommand.script(AuthorizedKeys.script, name: "nya-authorized-keys")
        #expect(try run(shell, command, input: Data((line + "\n").utf8)).hasSuffix("added\n"))
        #expect(try run(shell, command, input: Data((line + "\n").utf8)).hasSuffix("present\n"))
        let written = try String(contentsOf: home.appendingPathComponent(".ssh/authorized_keys"), encoding: .utf8)
        #expect(written == line + "\n")
    }

    /// No product command line has a line break, which csh refuses inside quotes.
    @Test func productCommandsAreOneLine() {
        defer { try? FileManager.default.removeItem(at: home) }
        let commands = [
            RemoteCommand.script(HerdrLocation.script, name: "herdr-locate", arguments: ["nyatest"]),
            HerdrServerControl.startCommand(herdrPath: "/h", session: "nyatest"),
            HerdrServerControl.liveHandoffCommand(herdrPath: "/h", session: "nyatest"),
            HerdrServerControl.updateCommand(herdrPath: "/h"),
            RemoteCommand.script(MachineRuntime.branchScript, name: "nya-git-branch", arguments: ["/a"]),
            ConnectionProbe.homeCommand,
            ConnectionProbe.locateCommand,
            RemoteCommand.script(AuthorizedKeys.script, name: "nya-authorized-keys"),
        ]
        for command in commands {
            #expect(!command.commandLine.contains("\n"))
            #expect(command.commandLine.hasPrefix("'sh' '-c' "), "readable, not octal: \(command)")
        }
    }
}

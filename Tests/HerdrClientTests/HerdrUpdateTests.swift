import Domain
import Foundation
@testable import HerdrClient
import HostLink
@testable import MachineRuntime
import TerminalBackend
import Testing

/// `herdr update` on a machine, against the fake server: never a real binary, which would update itself.
@Suite(.timeLimit(.minutes(1))) struct HerdrUpdateTests {
    @Test func anUpdateRunsTheMachinesBinaryAndAsksItsVersionAfter() async throws {
        let server = try FakeHerdr()
        await server.set {
            $0.execOutputs = ["herdr-update": "Downloading 0.9.5\nInstalled\nnya-exit 0\n", "'--version'": "herdr 0.9.5\n"]
        }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.untilOnline()
        let outcome = try await harness.runtime.updateBackend()
        #expect(outcome.version == "0.9.5")
        #expect(outcome.output == "Downloading 0.9.5\nInstalled")
        let command = try #require(await server.execs.first { $0.contains("herdr-update") })
        #expect(command.hasSuffix("/herdr' 'update'"))
        #expect(!command.contains("--session"), "the binary is the machine's, whichever session runs")
        #expect(!command.contains("--handoff"), "a restart of the machine's own session follows, if wanted")
        await harness.stop()
    }

    @Test func aFailedUpdateSaysWhatHerdrSaid() async throws {
        let server = try FakeHerdr()
        await server.set { $0.execOutputs = ["herdr-update": "error: could not reach the release server\nnya-exit 1\n"] }
        let harness = try RuntimeHarness(server: server)
        await harness.start()
        try await harness.untilOnline()
        await #expect(throws: MachineCommandError.updateFailed("error: could not reach the release server")) {
            try await harness.runtime.updateBackend()
        }
        await harness.stop()
    }

    @Test func anUpdateIsOneAtATime() async throws {
        let server = try FakeHerdr()
        await server.set { $0.hangExecs = "herdr-update" }
        var configuration = quickConfiguration()
        configuration.updateTimeout = .milliseconds(600)
        let harness = try RuntimeHarness(server: server, configuration: configuration)
        await harness.start()
        try await harness.untilOnline()
        let first = Task { try await harness.runtime.updateBackend() }
        try await eventually("the update to start") { await server.execs.contains { $0.contains("herdr-update") } }
        await #expect(throws: MachineCommandError.notApplicable) { try await harness.runtime.updateBackend() }
        await #expect(throws: HerdrError.self) { try await first.value }
        await harness.stop()
    }

    @Test func theStatusLineIsTakenOff() {
        #expect(HerdrServerControl.splitExitStatus("a\nb\nnya-exit 0\n") == ("a\nb", 0))
        #expect(HerdrServerControl.splitExitStatus("nya-exit 2") == ("", 2))
        let cut = HerdrServerControl.splitExitStatus("half a line")
        #expect(cut.said == "half a line" && cut.status == nil, "no status: cut off, which is not a success")
    }
}

/// What the sidebar's branches are read from.
@Suite struct GitBranchParsingTests {
    @Test func onlyDirectoriesAskedAboutCount() {
        let text = "/w/a\tmain\n/w/b\tfeat/x\n/not/asked\tevil\nno tab here\n/w/c\t\n"
        #expect(MachineRuntime.branches(from: text, asked: ["/w/a", "/w/b", "/w/c"]) == ["/w/a": "main", "/w/b": "feat/x"])
    }

    @Test func aDirectoryWithATabInItsNameIsReadByItsLastTab() {
        #expect(MachineRuntime.branches(from: "/w/odd\tname\tdev\n", asked: ["/w/odd\tname"]) == ["/w/odd\tname": "dev"])
    }
}

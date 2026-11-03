import Domain
@testable import FeatureTerminal
import Fleet
import Foundation
import HerdrClient
import MachineRuntime
import Testing

/// Reload and restart, for after herdr on a machine was updated. The same on a fixture and on lyn's `nyatest`.
extension TerminalScenario {
    /// A new connection from nothing: the machine comes back on a new online count, and the pane attaches again and takes input.
    func reload() async throws {
        let pane = try await openPane(label: "reload")
        pane.type("clear; echo before-reload\r")
        try await pane.waitForScreen("the marker") { $0.contains("before-reload") }
        let epoch = await lab.snapshot()?.onlineEpoch ?? 0
        await lab.fleet.reload(lab.machine)
        try await lab.waitForMachine("online again, on a new connection") {
            $0.connection == .online && $0.onlineEpoch != epoch
        }
        try await pane.waitForStatus("the pane live again") { $0 == .live }
        pane.type("echo after-reload\r")
        try await pane.waitForScreen("input after the reload") { $0.contains("\nafter-reload") }
        try await finishWorkspace(of: pane)
    }

    /// The owner's case: herdr was updated on the machine, and its server still runs the old one. Restarting hands the panes over:
    /// afterwards the server is the new binary's version, and the program in the pane is the same one, so what is typed into `cat`
    /// comes back twice. A new shell would say "command not found" instead.
    ///
    /// - Parameter update: makes the machine's `herdr` the newer binary and returns its version, before the restart. `nil` restarts
    ///   onto the same binary.
    func restartAfterAnUpdate(update: (() throws -> String)?) async throws {
        let pane = try await openPane(label: "handoff")
        pane.type("clear; cat\r")
        try await Task.sleep(for: .milliseconds(700))
        let before = await lab.snapshot()?.server?.versionText ?? ""
        let expected = try update?() ?? before
        print("[terminal-e2e] restart: server \(before), binary \(expected)")
        try await lab.fleet.restartServer(on: lab.machine)
        try await lab.waitForMachine("online after the handoff, on \(expected)") {
            $0.connection == .online && $0.server?.versionText == expected
        }
        try await pane.waitForStatus("the pane live again", within: .seconds(45)) { $0 == .live }
        pane.type("survived\r")
        try await pane.waitForScreen("the same cat, which echoes") { $0.contains("survived\nsurvived") }
        pane.type("\u{3}")
        try await Task.sleep(for: .milliseconds(500))
        try await finishWorkspace(of: pane)
    }
}

/// Points a fixture's `herdr` symlink at another binary, as an update would replace it, and says what that binary's version is.
func updateFixtureHerdr(at link: String, to binary: String) throws -> String {
    try FileManager.default.removeItem(atPath: link)
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: binary)
    let said = try Shell.run("/usr/bin/env", ["-i", "HOME=/nonexistent", binary, "--version"], timeout: 15)
    return try #require(HerdrVersion(said)).description
}

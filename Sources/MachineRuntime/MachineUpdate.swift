import Foundation
import HerdrClient

/// What `herdr update` did on a machine.
public struct HerdrUpdateOutcome: Hashable, Sendable {
    /// What the binary says it is now, if it could be asked.
    public let version: String?
    /// What `herdr update` said, for showing when it is not what was hoped.
    public let output: String

    public init(version: String?, output: String) {
        self.version = version
        self.output = output
    }
}

extension MachineRuntime {
    /// What `herdr update` may print, download progress included. Past it the read fails as too long, and an update that may already
    /// have replaced the binary would read as failed: the 64 KiB a short command gets is not enough for progress lines.
    static let updateOutputLimit = 4 * 1024 * 1024

    /// Updates herdr on the machine with its own `herdr update`. The running server keeps its version until it is restarted, which
    /// `handOffServer` does without ending programs. Only at a person's request, after a confirmation, and one server command at a time.
    /// A machine whose server is not running can be updated too, as long as the binary was found.
    public func updateHerdr() async throws -> HerdrUpdateOutcome {
        guard let path = current.location?.herdrPath, let link = linkHandle?.link, !serverCommandRunning else {
            throw MachineCommandError.notApplicable
        }
        serverCommandRunning = true
        defer { serverCommandRunning = false }
        let output = try await HerdrServerControl.output(
            of: HerdrServerControl.updateCommand(herdrPath: path), on: link, limit: configuration.updateTimeout,
            label: "herdr update", maxBytes: Self.updateOutputLimit
        )
        let (said, status) = Self.splitExitStatus(String(bytes: output, encoding: .utf8) ?? "")
        guard status == 0 else { throw MachineCommandError.updateFailed(said) }
        return HerdrUpdateOutcome(version: await askVersion(of: path, on: link)?.description, output: said)
    }

    /// What the command said, and the status the script added at its end. No status line means it was cut off.
    nonisolated static func splitExitStatus(_ text: String) -> (said: String, status: Int?) {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while lines.last?.isEmpty == true { lines.removeLast() }
        guard let last = lines.last, last.hasPrefix("nya-exit ") else {
            return (text.trimmingCharacters(in: .whitespacesAndNewlines), nil)
        }
        lines.removeLast()
        let said = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (said, Int(last.dropFirst("nya-exit ".count)))
    }
}

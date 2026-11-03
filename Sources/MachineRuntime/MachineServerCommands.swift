import Foundation
import HerdrClient
import HostLink

/// The commands a person gives a machine's herdr server: start it, hand it over to a newer binary, and ask the binary what it is.
extension MachineRuntime {
    /// Starts this session's herdr server on the machine. Only ever at a person's request, and only after
    /// `serverNotRunning` said that it is not up. The machine then tries to connect again, whether the start command reported success
    /// or not: whether a server came up is what that attempt finds out.
    public func startServer() async throws {
        guard case .backoff(let info) = current.connection, case .serverNotRunning = info.failure,
            let path = current.location?.herdrPath, let link = linkHandle?.link, !serverCommandRunning else {
            throw MachineCommandError.notApplicable
        }
        serverCommandRunning = true
        defer { serverCommandRunning = false }
        let command = HerdrServerControl.startCommand(herdrPath: path, session: host.herdrSession)
        _ = try? await HerdrServerControl.output(
            of: command, on: link, limit: configuration.serverStartTimeout, label: "starting the server"
        )
        retry()
    }

    /// Hands the server's live panes to a new server started from the binary found on the machine, `herdr server live-handoff`: how a
    /// running server takes up a newer herdr. Programs in panes keep running, as observed from 0.9.1 to 0.9.3. A plain stop and start
    /// restores the panes under their ids with new shells, and ends the programs. Only at a person's request, after a confirmation.
    public func handOffServer() async throws {
        guard current.connection == .online, let path = current.location?.herdrPath, let link = linkHandle?.link,
            !serverCommandRunning else {
            throw MachineCommandError.notApplicable
        }
        serverCommandRunning = true
        defer { serverCommandRunning = false }
        let command = HerdrServerControl.liveHandoffCommand(herdrPath: path, session: host.herdrSession)
        let output = try await HerdrServerControl.output(
            of: command, on: link, limit: configuration.handoffTimeout, label: "the handoff"
        )
        let text = String(bytes: output, encoding: .utf8) ?? ""
        guard text.contains("live handoff complete") else { throw MachineCommandError.handoffFailed(text) }
    }

    /// What the binary on the machine says it is, which the running server may not be: a server started before an update keeps its
    /// version until it is restarted. `nil` if it cannot be asked.
    public func binaryVersion() async -> String? {
        guard current.connection == .online, let path = current.location?.herdrPath, let link = linkHandle?.link else {
            return nil
        }
        return await askVersion(of: path, on: link)?.description
    }

    /// What `herdr --version` says the binary at `path` is. `nil` if it cannot be asked or does not say.
    func askVersion(of path: String, on link: any HostLink) async -> HerdrVersion? {
        let command = HerdrEndpoint.command(herdrPath: path, session: nil, ["--version"])
        let output = try? await HerdrServerControl.output(
            of: command, on: link, limit: configuration.versionTimeout, label: "herdr --version"
        )
        return output.flatMap { String(bytes: $0, encoding: .utf8) }.flatMap(HerdrVersion.init)
    }
}

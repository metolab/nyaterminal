import Foundation
import HostLink
import TerminalBackend

/// The commands a person gives a machine's server: start it, hand it over to a newer binary, update the binary, and ask it what it
/// is. The runtime decides when each may run; the backend knows how.
extension MachineRuntime {
    /// Starts this session's server on the machine. Only ever at a person's request, and only after `serverNotRunning` said that it is
    /// not up. The machine then tries to connect again, whether the start command reported success or not: whether a server came up
    /// is what that attempt finds out.
    public func startServer() async throws {
        guard case .backoff(let info) = current.connection, case .serverNotRunning = info.failure,
            current.location?.binaryPath != nil, let link = linkHandle?.link, !serverCommandRunning else {
            throw MachineCommandError.notApplicable
        }
        serverCommandRunning = true
        defer { serverCommandRunning = false }
        await backend.startServer(over: link)
        retry()
    }

    /// Hands the server's live terminals to a new server started from the binary found on the machine: how a running server takes up
    /// a newer version, with programs in panes still running. Only at a person's request, after a confirmation.
    public func handOffServer() async throws {
        guard current.connection == .online, current.location?.binaryPath != nil, let link = linkHandle?.link,
            !serverCommandRunning else {
            throw MachineCommandError.notApplicable
        }
        serverCommandRunning = true
        defer { serverCommandRunning = false }
        try await backend.handOffServer(over: link)
    }

    /// What the binary on the machine says it is, which the running server may not be: a server started before an update keeps its
    /// version until it is restarted. `nil` if it cannot be asked.
    public func binaryVersion() async -> String? {
        guard current.connection == .online, current.location?.binaryPath != nil, let link = linkHandle?.link else {
            return nil
        }
        return await backend.binaryVersion(over: link)
    }

    /// Updates the backend's binary on the machine. The running server keeps its version until it is restarted, which
    /// `handOffServer` does without ending programs. Only at a person's request, after a confirmation, and one server command at a time.
    /// A machine whose server is not running can be updated too, as long as the binary was found.
    public func updateBackend() async throws -> BackendUpdateOutcome {
        guard current.location?.binaryPath != nil, let link = linkHandle?.link, !serverCommandRunning else {
            throw MachineCommandError.notApplicable
        }
        serverCommandRunning = true
        defer { serverCommandRunning = false }
        return try await backend.update(over: link)
    }
}

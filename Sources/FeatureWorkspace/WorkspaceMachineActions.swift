import Domain
import Foundation
import MachineRuntime
import TerminalBackend

/// Reloading a machine, and restarting its herdr server, for after herdr on it was updated.
extension WorkspaceModel {
    /// A new connection from nothing: discovery finds the binary again, `ping` reads the server's version, and terminals attach again.
    public func reload(_ machine: MachineID) {
        let fleet = dependencies.fleet
        binaryVersions[machine] = nil
        Task { await fleet.reload(machine) }
    }

    /// The machine the window shows, if any.
    public func reloadCurrentMachine() {
        if let machine = position?.machine { reload(machine.machine) }
    }

    public var canReload: Bool { position != nil }

    /// Asks first: see `confirmRestart`.
    public func requestRestart(_ machine: MachineID) {
        pendingRestart = machine
    }

    /// `herdr server live-handoff`, then a reload. Programs in panes keep running, as the confirmation says.
    public func confirmRestart(_ machine: MachineID) async {
        pendingRestart = nil
        do {
            try await dependencies.fleet.restartServer(on: machine)
            binaryVersions[machine] = nil
        } catch MachineCommandError.notApplicable {
            // A second press while the first one runs. The machine does one at a time.
        } catch {
            alert = WorkspaceAlert(title: L10n.text("alert.restartFailed"), message: Self.describe(error))
        }
    }

    /// Asks first: see `confirmUpdate`.
    public func requestUpdate(_ machine: MachineID) {
        pendingUpdate = machine
    }

    /// `herdr update` on the machine, then what came of it. A newer binary than the running server is offered a restart, which keeps
    /// programs running; one already up to date says so.
    public func confirmUpdate(_ machine: MachineID) async {
        pendingUpdate = nil
        guard !updatingBackend.contains(machine) else { return }
        updatingBackend.insert(machine)
        defer { updatingBackend.remove(machine) }
        let before = binaryVersions[machine]
        do {
            let outcome = try await dependencies.fleet.updateBackend(on: machine)
            let after = outcome.version.flatMap(BackendVersion.init)
            if let after { binaryVersions[machine] = after }
            reportUpdate(on: machine, before: before, after: after)
        } catch MachineCommandError.notApplicable {
            // Another server command is running on the machine. It does one at a time.
        } catch {
            alert = WorkspaceAlert(title: L10n.text("alert.updateFailed"), message: Self.describe(error))
        }
    }

    private func reportUpdate(on machine: MachineID, before: BackendVersion?, after: BackendVersion?) {
        guard let snapshot = fleet.machine(machine) else { return }
        if serverIsBehind(snapshot) != nil {
            // The restart's own confirmation says which version it would start.
            pendingRestart = machine
        } else if let after, before == nil || before == after {
            let version = after.description
            alert = WorkspaceAlert(title: L10n.text("alert.upToDate \(version)"), message: "")
        } else if let after {
            let version = after.description
            alert = WorkspaceAlert(title: L10n.text("alert.updated \(version)"), message: "")
        }
    }

    /// Asks the machine what its binary is, once per connection.
    func refreshBinaryVersion(of machine: MachineID) async {
        guard let text = await dependencies.fleet.binaryVersion(of: machine) else { return }
        binaryVersions[machine] = BackendVersion(text)
    }

    /// The binary is newer than the server that runs: the server has not been restarted since herdr was updated.
    public func serverIsBehind(_ snapshot: MachineSnapshot) -> BackendVersion? {
        guard let binary = binaryVersions[snapshot.machine], let running = snapshot.server?.version else { return nil }
        return binary > running ? binary : nil
    }
}

import Domain
import Foundation
import HostCatalog
import HostLink
import Navigation
import Observation
import Vault

/// What the hosts feature needs from the rest of the app.
public struct HostsDependencies: Sendable {
    public let catalog: HostCatalog
    public let selection: SelectionStore
    public let keys: KeyVault
    public let secrets: any SecretStore
    public let knownHosts: KnownHostsStore
    public let tester: any HostConnectionTesting
    /// A Mac can have a Local machine. Decided by the one target that knows, `AppComposition`.
    public let supportsLocalMachine: Bool

    public init(
        catalog: HostCatalog,
        selection: SelectionStore,
        keys: KeyVault,
        secrets: any SecretStore,
        knownHosts: KnownHostsStore,
        tester: any HostConnectionTesting,
        supportsLocalMachine: Bool = false
    ) {
        self.catalog = catalog
        self.selection = selection
        self.keys = keys
        self.secrets = secrets
        self.knownHosts = knownHosts
        self.tester = tester
        self.supportsLocalMachine = supportsLocalMachine
    }
}

/// Where the hosts feature's sheets show: the main window, where a machine is added, or Settings, where hosts are kept.
public enum HostsSurface: Sendable {
    case window, settings
}

/// The host list and everything started from it.
@MainActor
@Observable
public final class HostsModel {
    public let catalog: HostCatalog
    public let selection: SelectionStore
    public private(set) var keys: [KeyMetadata] = []
    /// The add or edit sheet's model, while it is up.
    public var form: HostFormModel?
    /// Which window the form and its alerts belong to.
    public private(set) var formSurface: HostsSurface = .settings
    /// The host waiting for its delete confirmation.
    public var pendingDeletion: Domain.Host?
    public var alert: HostsAlert?
    /// Called when a host's connection test passes, maybe having just accepted its key.
    @ObservationIgnored public var onConnectionTestPassed: (@MainActor (MachineID) -> Void)?
    /// Called when the form saved a host, with where the form was.
    @ObservationIgnored public var onSaved: (@MainActor (MachineID, HostsSurface) -> Void)?

    @ObservationIgnored private let dependencies: HostsDependencies
    @ObservationIgnored private let maintenance: HostMaintenance
    @ObservationIgnored private var tests: [MachineID: ConnectionTestModel] = [:]

    public init(dependencies: HostsDependencies) {
        self.dependencies = dependencies
        catalog = dependencies.catalog
        selection = dependencies.selection
        maintenance = HostMaintenance(secrets: dependencies.secrets, knownHosts: dependencies.knownHosts)
    }

    public var selectedHost: Domain.Host? {
        selection.selectedMachine.flatMap(catalog.host(id:))
    }

    /// Run once after the catalog has loaded. A crash or failed cleanup can leave secrets behind, but
    /// after a recovery they may belong to hosts that can still be restored, so they stay.
    public func start() async {
        await refreshKeys()
        guard catalog.loadState == .loaded, catalog.recovery == nil else { return }
        if await catalog.hasPreservedFiles() { return }
        try? await maintenance.sweepOrphans(hosts: catalog.hosts)
    }

    public func refreshKeys() async {
        do {
            keys = try await dependencies.keys.keys()
        } catch {
            alert = HostsAlert(title: L10n.text("alert.keysUnavailable"), message: String(describing: error))
        }
    }

    public func beginAdd(on surface: HostsSurface = .settings) {
        formSurface = surface
        form = makeForm(editing: nil)
    }

    public func beginEdit(_ host: Domain.Host) {
        formSurface = .settings
        form = makeForm(editing: host)
    }

    private func makeForm(editing host: Domain.Host?) -> HostFormModel {
        Task { await refreshKeys() }
        return HostFormModel(editing: host, hosts: self, dependencies: dependencies, maintenance: maintenance)
    }

    func formDidFinish(saved host: Domain.Host?) {
        form = nil
        guard let host else { return }
        tests[host.id]?.reset()
        // Settings shows what was saved there. A machine added from the main window is shown by that window.
        if formSurface == .settings { selection.route = .host(host.id) }
        onSaved?(host.id, formSurface)
    }

    func install(keys updated: [KeyMetadata]) {
        keys = updated
    }

    /// Asks for confirmation through `pendingDeletion`.
    public func requestDelete(_ host: Domain.Host) {
        pendingDeletion = host
    }

    /// Deletes the host, then its secrets and known-host entry. A failed cleanup is reported: the
    /// secrets it leaves are found by the sweep on the next launch.
    public func confirmDelete() async {
        guard let host = pendingDeletion else { return }
        await delete(host)
    }

    /// The dialog's button calls this with its host, since dismissing the dialog clears `pendingDeletion`
    /// before the button's task runs.
    public func delete(_ host: Domain.Host) async {
        pendingDeletion = nil
        tests[host.id]?.cancel()
        tests[host.id] = nil
        do {
            try await catalog.delete(id: host.id)
        } catch {
            alert = HostsAlert(title: L10n.text("alert.deleteFailed"), message: String(describing: error))
            return
        }
        selection.clear(ifSelected: .host(host.id))
        do {
            try await maintenance.cleanUp(deleted: host, remaining: catalog.hosts)
        } catch {
            alert = HostsAlert(title: L10n.text("alert.cleanupFailed"), message: String(describing: error))
        }
    }

    /// The test for a saved host. It stays, so the result is still there when coming back.
    public func connectionTest(for id: MachineID) -> ConnectionTestModel {
        if let test = tests[id] { return test }
        let test = ConnectionTestModel(tester: dependencies.tester, knownHosts: dependencies.knownHosts)
        test.onPassed = { [weak self] in self?.onConnectionTestPassed?(id) }
        tests[id] = test
        return test
    }

    public func startTest(_ host: Domain.Host) {
        connectionTest(for: host.id).start(host: host)
    }

    /// The result to show next to a host: `nil` until it has been tested.
    public func lastOutcome(for id: MachineID) -> ConnectionTestModel.Outcome? {
        tests[id]?.outcome
    }

    public func keyName(for host: Domain.Host) -> String? {
        guard case .privateKey(let id) = host.auth else { return nil }
        return keys.first { $0.id == id }?.name
    }

    /// The trusted key on record for a host's target.
    public func knownHost(for host: Domain.Host) async -> KnownHost? {
        try? await dependencies.knownHosts.record(host: host.address, port: host.port)
    }

    /// Whether a host's key has gone from the vault.
    public func isKeyMissing(_ host: Domain.Host) -> Bool {
        guard case .privateKey(let id) = host.auth else { return false }
        return !keys.contains { $0.id == id }
    }
}

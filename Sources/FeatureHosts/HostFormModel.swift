import Domain
import Foundation
import HostCatalog
import Observation
import Vault

/// The add and edit form. Saving writes secrets first and the host second, so a saved host never
/// refers to a secret that was not stored.
@MainActor
@Observable
public final class HostFormModel: Identifiable {
    public nonisolated let id = UUID()
    public var draft: HostDraft
    public let isNew: Bool
    public private(set) var attemptedSave = false
    public private(set) var isSaving = false
    public private(set) var isGeneratingKey = false
    public var failure: String?
    /// Saving would take a machine out of iCloud, and so off the other devices: asked first, once.
    public var asksToKeepOnDevice = false
    public let test: ConnectionTestModel

    @ObservationIgnored private let machineID: MachineID
    @ObservationIgnored private let original: Domain.Host?
    @ObservationIgnored private let dependencies: HostsDependencies
    @ObservationIgnored private let maintenance: HostMaintenance
    @ObservationIgnored private weak var hosts: HostsModel?
    @ObservationIgnored private var keepOnDeviceConfirmed = false

    init(
        editing host: Domain.Host?,
        hosts: HostsModel,
        dependencies: HostsDependencies,
        maintenance: HostMaintenance
    ) {
        draft = host.map(HostDraft.init(host:)) ?? HostDraft()
        isNew = host == nil
        original = host
        machineID = host?.id ?? MachineID()
        self.hosts = hosts
        self.dependencies = dependencies
        self.maintenance = maintenance
        test = ConnectionTestModel(tester: dependencies.tester, knownHosts: dependencies.knownHosts)
    }

    public var availableKeys: [KeyMetadata] { hosts?.keys ?? [] }

    /// Only when adding, and only on a Mac. A machine does not change into another one.
    public var canChooseKind: Bool { isNew && dependencies.supportsLocalMachine }

    private var context: HostValidationContext {
        HostValidationContext(
            otherHosts: dependencies.catalog.hosts.filter { $0.id != machineID },
            knownKeyIDs: Set(availableKeys.map(\.id))
        )
    }

    /// Current problems, whether or not they are shown yet.
    public var issues: [HostField: HostFieldIssue] {
        draft.issues(in: context, editing: machineID)
    }

    /// The problem to show on a field. Nothing is flagged before the first attempt to save or test.
    public func visibleIssue(_ field: HostField) -> HostFieldIssue? {
        attemptedSave ? issues[field] : nil
    }

    /// Saves and closes. On a problem, the form stays up and shows it.
    public func save() async {
        attemptedSave = true
        guard let host = draft.makeHost(id: machineID, context: context), !isSaving else { return }
        if original?.syncsToCloud == true, !host.syncsToCloud, !keepOnDeviceConfirmed {
            asksToKeepOnDevice = true
            return
        }
        isSaving = true
        defer { isSaving = false }
        test.cancel()
        let typed = draft.typedSecrets(id: machineID)
        do {
            let undo = try await storeSecrets(typed)
            do {
                try await dependencies.catalog.upsert(host)
            } catch {
                await undo.run(on: dependencies.secrets)
                throw error
            }
        } catch {
            failure = String(describing: error)
            return
        }
        await finishSave(host)
    }

    /// The answer to `asksToKeepOnDevice`: save it as this device's only.
    public func confirmKeepOnDevice() async {
        keepOnDeviceConfirmed = true
        await save()
    }

    private func finishSave(_ host: Domain.Host) async {
        if let original {
            let others = dependencies.catalog.hosts.filter { $0.id != host.id }
            try? await maintenance.cleanUp(replaced: original, with: host, remaining: others)
        }
        hosts?.formDidFinish(saved: host)
    }

    private func storeSecrets(_ typed: [String: Data]) async throws -> SecretsUndo {
        var undo = SecretsUndo()
        do {
            for (account, secret) in typed {
                undo.previous[account] = .some(try await dependencies.secrets.read(account: account))
                try await dependencies.secrets.write(secret, account: account)
            }
        } catch {
            await undo.run(on: dependencies.secrets)
            throw error
        }
        return undo
    }

    public func cancel() {
        test.cancel()
        hosts?.formDidFinish(saved: nil)
    }

    /// Tests what the form says right now, without saving. A password typed here is used in memory only.
    public func startTest() {
        attemptedSave = true
        guard let host = draft.makeHost(id: machineID, context: context) else { return }
        test.start(host: host, temporarySecrets: draft.typedSecrets(id: machineID))
    }

    /// Generates a key for this host, and selects it. The form's other content stays.
    public func generateKey() async {
        guard !isGeneratingKey else { return }
        isGeneratingKey = true
        defer { isGeneratingKey = false }
        let base = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostName = base.isEmpty ? draft.address.trimmingCharacters(in: .whitespaces) : base
        let name = hostName.isEmpty ? L10n.text("form.key.generatedName") : hostName
        do {
            let key = try await dependencies.keys.generateEd25519(name: name)
            await hosts?.refreshKeys()
            draft.keyID = key.id
        } catch {
            failure = String(describing: error)
        }
    }

    /// The public key of the selected key, for the hint after generating one.
    public var selectedPublicKey: String? {
        availableKeys.first { $0.id == draft.keyID }?.publicKeyLine
    }
}

/// How to put secrets back if a save fails halfway.
private struct SecretsUndo {
    /// What each account held. An inner `nil` means it did not exist.
    var previous: [String: Data?] = [:]

    func run(on store: any SecretStore) async {
        for (account, value) in previous {
            if let value {
                try? await store.write(value, account: account)
            } else {
                try? await store.delete(account: account)
            }
        }
    }
}

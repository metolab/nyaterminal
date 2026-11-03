import Domain
import Foundation
import HostCatalog
import HostLink
import Navigation
import Observation
import Vault

/// How a key reaches a host. The app wires this to `KeyInstaller` over SSH, tests to a fake.
public protocol PublicKeyInstalling: Sendable {
    /// - Throws: `HostLinkError`. An unknown or changed host key is refused, for the user to decide on.
    func install(
        publicKeyLine: String, on host: Domain.Host, using credential: KeyInstallCredential
    ) async throws -> KeyInstallOutcome
}

public enum KeyInstallCredential: Sendable, CustomStringConvertible {
    case hostSettings
    case key(UUID)
    /// Held for this attempt only, and never stored.
    case oneTimePassword(String)

    public var description: String {
        switch self {
        case .hostSettings: "hostSettings"
        case .key(let id): "key(\(id))"
        case .oneTimePassword: "oneTimePassword(<redacted>)"
        }
    }
}

public enum KeyInstallOutcome: Hashable, Sendable {
    case added, alreadyPresent
    /// There, on a line with options that limit it. Nothing was changed.
    case presentWithOptions
}

/// What the keys feature needs from the rest of the app.
public struct KeysDependencies: Sendable {
    public let vault: KeyVault
    public let catalog: HostCatalog
    public let selection: SelectionStore
    public let knownHosts: KnownHostsStore
    public let installer: any PublicKeyInstalling

    public init(
        vault: KeyVault,
        catalog: HostCatalog,
        selection: SelectionStore,
        knownHosts: KnownHostsStore,
        installer: any PublicKeyInstalling
    ) {
        self.vault = vault
        self.catalog = catalog
        self.selection = selection
        self.knownHosts = knownHosts
        self.installer = installer
    }
}

public struct KeysAlert: Hashable, Identifiable, Sendable {
    public let title: String
    public let message: String

    public var id: String { title + message }
}

public enum KeyNameIssue: Hashable, Sendable {
    case required, duplicate, tooLong
}

/// The key list and everything started from it.
@MainActor
@Observable
public final class KeysModel {
    public static let nameLimit = 64

    public let selection: SelectionStore
    public private(set) var keys: [KeyMetadata] = []
    public var generateForm: KeyGenerateModel?
    public var importForm: KeyImportModel?
    public var installForm: KeyInstallModel?
    public var renameForm: KeyRenameModel?
    /// The key waiting for its delete confirmation.
    public var pendingDeletion: KeyMetadata?
    public var alert: KeysAlert?

    @ObservationIgnored let dependencies: KeysDependencies
    /// Tells the rest of the app that the set of keys changed.
    @ObservationIgnored public var onKeysChanged: (@MainActor () async -> Void)?

    public init(dependencies: KeysDependencies) {
        self.dependencies = dependencies
        selection = dependencies.selection
    }

    public var selectedKey: KeyMetadata? {
        selection.selectedKey.flatMap { id in keys.first { $0.id == id } }
    }

    public func refresh() async {
        do {
            keys = try await dependencies.vault.keys()
        } catch {
            alert = KeysAlert(title: L10n.text("alert.keysUnavailable"), message: String(describing: error))
        }
    }

    func didChangeKeys(select key: KeyMetadata? = nil) async {
        await refresh()
        if let key { selection.route = .key(key.id) }
        await onKeysChanged?()
    }

    public func beginGenerate() {
        generateForm = KeyGenerateModel(keys: self)
    }

    public func beginImport() {
        importForm = KeyImportModel(keys: self)
    }

    public func beginRename(_ key: KeyMetadata) {
        renameForm = KeyRenameModel(key: key, keys: self)
    }

    public func beginInstall(_ key: KeyMetadata) {
        installForm = KeyInstallModel(key: key, keys: self)
    }

    func nameIssue(_ name: String, excluding id: UUID? = nil) -> KeyNameIssue? {
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return .required }
        if value.count > Self.nameLimit { return .tooLong }
        let taken = keys.contains {
            $0.id != id && $0.name.compare(value, options: .caseInsensitive) == .orderedSame
        }
        return taken ? .duplicate : nil
    }

    /// Hosts that stop working if this key goes away.
    public func hostsUsing(_ key: KeyMetadata) -> [Domain.Host] {
        dependencies.catalog.hosts(usingKey: key.id)
    }

    public var hosts: [Domain.Host] { dependencies.catalog.hosts }

    public func requestDelete(_ key: KeyMetadata) {
        pendingDeletion = key
    }

    /// Deletes the key. Hosts using it stay, and show that the key is missing.
    public func confirmDelete() async {
        guard let key = pendingDeletion else { return }
        await delete(key)
    }

    /// The dialog's button calls this with its key, since dismissing the dialog clears `pendingDeletion`
    /// before the button's task runs.
    public func delete(_ key: KeyMetadata) async {
        pendingDeletion = nil
        do {
            try await dependencies.vault.delete(id: key.id)
            selection.clear(ifSelected: .key(key.id))
            await didChangeKeys()
        } catch {
            alert = KeysAlert(title: L10n.text("alert.deleteFailed"), message: String(describing: error))
        }
    }
}

/// The generate sheet.
@MainActor
@Observable
public final class KeyGenerateModel: Identifiable {
    public nonisolated let id = UUID()
    public var name = ""
    public private(set) var attempted = false
    public private(set) var isWorking = false
    public private(set) var failure: String?
    @ObservationIgnored private weak var keys: KeysModel?

    init(keys: KeysModel) {
        self.keys = keys
    }

    public var issue: KeyNameIssue? {
        attempted ? keys?.nameIssue(name) : nil
    }

    public func generate() async {
        attempted = true
        guard let keys, keys.nameIssue(name) == nil, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = try await keys.dependencies.vault.generateEd25519(name: value)
            await keys.didChangeKeys(select: key)
            keys.generateForm = nil
        } catch {
            failure = String(describing: error)
        }
    }

    public func cancel() {
        keys?.generateForm = nil
    }
}

/// The rename sheet.
@MainActor
@Observable
public final class KeyRenameModel: Identifiable {
    public nonisolated let id = UUID()
    public var name: String
    public private(set) var attempted = false
    public private(set) var failure: String?
    private let key: KeyMetadata
    @ObservationIgnored private weak var keys: KeysModel?

    init(key: KeyMetadata, keys: KeysModel) {
        self.key = key
        self.keys = keys
        name = key.name
    }

    public var issue: KeyNameIssue? {
        attempted ? keys?.nameIssue(name, excluding: key.id) : nil
    }

    public func save() async {
        attempted = true
        guard let keys, keys.nameIssue(name, excluding: key.id) == nil else { return }
        do {
            let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
            try await keys.dependencies.vault.rename(id: key.id, to: value)
            await keys.didChangeKeys()
            keys.renameForm = nil
        } catch {
            failure = String(describing: error)
        }
    }

    public func cancel() {
        keys?.renameForm = nil
    }
}

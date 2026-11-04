import CloudSync
import Foundation
import HostCatalog
import Observation
import Vault

/// Whether this run may use iCloud at all.
enum CloudGate {
    static let containerIdentifier = "iCloud.moe.lyn.nyaterminal"

    /// A build signed with the iCloud entitlement, and not a scripted run, whose data must stay its own. The check scripts build
    /// unsigned, and CloudKit stops a process without the entitlement the moment it is touched.
    static var isOpen: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment[TestHookEnvironment.dataDirectory] != nil { return false }
        #endif
        return CodeSignature.has("com.apple.developer.icloud-container-identifiers")
    }
}

/// Where this device's own sync choices are kept. `syncsSecrets` is also mirrored to the account, see `SyncedPreferences`.
enum CloudSettingKeys {
    static let enabled = "cloud.enabled"
    static let syncsSecrets = "cloud.syncsSecrets"
}

/// iCloud sync as Settings shows it: on or off on this device, whether keys and passwords go too, and how it is doing.
@MainActor
@Observable
public final class CloudSyncController {
    /// `false` for a build that cannot use iCloud, which shows sync as unavailable rather than off.
    public let isAvailable: Bool
    public private(set) var status = CloudStatus.off
    /// How many machines, keys and host keys are in iCloud as they are here, and how many wait. `nil` while sync is off.
    public private(set) var summary: SyncSummary?

    public var isEnabled: Bool {
        didSet {
            defaults.set(isEnabled, forKey: CloudSettingKeys.enabled)
            Task { await applyEnabled() }
        }
    }

    /// For the whole account: turning it on or off on one device does on the others too.
    public var syncsSecrets: Bool {
        didSet {
            defaults.set(syncsSecrets, forKey: CloudSettingKeys.syncsSecrets)
            let (coordinator, syncs) = (coordinator, syncsSecrets)
            Task { await coordinator.setSyncsSecrets(syncs) }
        }
    }

    @ObservationIgnored let coordinator: SyncCoordinator
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let directory: URL
    @ObservationIgnored private var follower: Task<Void, Never>?
    @ObservationIgnored private var started = false
    @ObservationIgnored var preferences: SyncedPreferences?

    init(catalog: HostCatalog, secrets: ObservedSecretStore, directory: URL, defaults: UserDefaults = .standard) {
        isAvailable = CloudGate.isOpen
        self.defaults = defaults
        self.directory = directory
        isEnabled = defaults.object(forKey: CloudSettingKeys.enabled) as? Bool ?? true
        syncsSecrets = defaults.bool(forKey: CloudSettingKeys.syncsSecrets)
        coordinator = SyncCoordinator(catalog: catalog, secrets: secrets, directory: directory)
    }

    /// Follows local changes from now on, and connects if sync is on. Once, after the catalog has loaded.
    func start(onEvent: @escaping @MainActor (SyncEvent) async -> Void) async {
        guard !started else { return }
        started = true
        let events = coordinator.events
        follower = Task { [weak self] in
            for await event in events {
                if case .status(let status) = event { self?.status = status }
                await onEvent(event)
                // Counts follow each step of a sync, and keys arriving or merging.
                switch event {
                case .status, .keysChanged: await self?.refreshSummary()
                case .knownHostsChanged: break
                }
            }
        }
        await coordinator.start()
        await coordinator.setSyncsSecrets(syncsSecrets)
        await applyEnabled()
    }

    /// Foreground and wake: pushes can be missed while away.
    func syncNow() {
        guard started, isAvailable, isEnabled else { return }
        let coordinator = coordinator
        Task { await coordinator.syncNow() }
    }

    /// Settings' Sync Now: fetches and sends at once, settings included, and shows it working until it is done.
    func syncByHand() {
        guard started, isAvailable, isEnabled, !isSyncing else { return }
        status = .syncing
        preferences?.synchronize()
        let coordinator = coordinator
        Task { [weak self] in
            await coordinator.syncNow()
            // The engine's own events say how it went. A fetch with nothing new can end without one.
            if self?.isSyncing == true { self?.status = .upToDate(Date()) }
        }
    }

    func refreshSummary() async {
        summary = isEnabled ? await coordinator.summary() : nil
    }

    public var isSyncing: Bool {
        if case .syncing = status { return true }
        return false
    }

    /// Whether the app should ask the system for CloudKit's pushes.
    public var wantsPushes: Bool { isAvailable && isEnabled }

    private func applyEnabled() async {
        guard started else { return }
        if isAvailable, isEnabled {
            preferences?.start()
            let transport = CloudKitTransport(containerIdentifier: CloudGate.containerIdentifier, directory: directory)
            await coordinator.connect(transport)
        } else {
            preferences?.stop()
            await coordinator.disconnect()
        }
        await refreshSummary()
    }
}

import Foundation
import Network
import Observation
import os

#if os(macOS)
import AppKit
import SystemConfiguration
#elseif canImport(UIKit)
import UIKit
#endif

private enum FleetCoreEvent: @unchecked Sendable {
    case changed
    case alert(CoreAgentAlert)
    case relay(connected: Bool, carrier: String?, error: String?)
    case reconnected(String)
    case openURL(nodeId: String, windowId: String, url: String)
}

private struct NetworkPathFingerprint: Equatable, Sendable {
    let status: NWPath.Status
    let usesWifi: Bool
    let usesCellular: Bool
    let usesWired: Bool
    let isExpensive: Bool
    let isConstrained: Bool

    init(_ path: NWPath) {
        self.status = path.status
        self.usesWifi = path.usesInterfaceType(.wifi)
        self.usesCellular = path.usesInterfaceType(.cellular)
        self.usesWired = path.usesInterfaceType(.wiredEthernet)
        self.isExpensive = path.isExpensive
        self.isConstrained = path.isConstrained
    }
}

@MainActor
@Observable
public final class FleetStore {
    public let preferences = AppPreferences()
    public let transfers = TransferQueue()

    @ObservationIgnored public private(set) var fileBackend: any FileBackendProtocol
    @ObservationIgnored public private(set) var fileMaterializer: FileMaterializer
    @ObservationIgnored public private(set) var fileTransfer: FileTransferService
    @ObservationIgnored public private(set) var fileClipboard: FileClipboardService

    public private(set) var dataDirectory: URL
    public private(set) var localNodeId: String = ""
    @ObservationIgnored private let localNodeIdLock = OSAllocatedUnfairLock<String>(initialState: "")
    public nonisolated var threadSafeLocalNodeId: String {
        localNodeIdLock.withLock { $0 }
    }
    public private(set) var fingerprint: String = ""
    public private(set) var relayConnected: Bool = false
    public private(set) var relayCarrier: String?
    public internal(set) var relayError: String?
    public internal(set) var nodes: [CoreNodeInfo] = []
    public internal(set) var lastAlert: CoreAgentAlert?
    public internal(set) var pendingEnrollment: CoreEnrollmentTicket?
    public internal(set) var enrollmentStatus: String?
    public private(set) var appVersion: String = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.4.0"
    public private(set) var protocolVersion: UInt16 = 4
    public internal(set) var relayVersionInfo: CoreRelayVersionInfo?
    public internal(set) var hostChannelManifest: CoreHostChannelManifest?
    public internal(set) var hostManifestError: String?
    public internal(set) var nodeUpgradeBusy: Set<String> = []
    public internal(set) var isUpgradingAllHosts: Bool = false
    public internal(set) var nodeUpgradeMessages: [String: String] = [:]
    public internal(set) var isAppSuspended: Bool = false

    public var relayURL: String {
        didSet {
            guard relayURL != oldValue else { return }
            if !ephemeralEnvConfig {
                UserDefaults.standard.set(relayURL, forKey: Self.relayURLKey)
            }
        }
    }
    public var allowInsecureTLS: Bool {
        didSet {
            guard allowInsecureTLS != oldValue else { return }
            if !ephemeralEnvConfig {
                UserDefaults.standard.set(allowInsecureTLS, forKey: Self.insecureKey)
            }
        }
    }
    public var relayPinnedCertSHA256: String {
        didSet {
            guard relayPinnedCertSHA256 != oldValue else { return }
            if !ephemeralEnvConfig {
                UserDefaults.standard.set(relayPinnedCertSHA256, forKey: Self.pinnedCertKey)
            }
        }
    }
    public var relayCustomCAPem: String {
        didSet {
            guard relayCustomCAPem != oldValue else { return }
            if !ephemeralEnvConfig {
                UserDefaults.standard.set(relayCustomCAPem, forKey: Self.customCAKey)
            }
        }
    }
    public var updateSourceMode: UpdateSourceMode {
        didSet {
            guard updateSourceMode != oldValue else { return }
            if !ephemeralEnvConfig {
                UserDefaults.standard.set(updateSourceMode.rawValue, forKey: Self.updateSourceKey)
            }
            onUpdateSourceChanged?()
            refreshHostChannelManifest()
        }
    }
    public var customUpdateMirrorURL: String {
        didSet {
            guard customUpdateMirrorURL != oldValue else { return }
            if !ephemeralEnvConfig {
                UserDefaults.standard.set(customUpdateMirrorURL, forKey: Self.updateCustomURLKey)
            }
            if updateSourceMode == .custom {
                onUpdateSourceChanged?()
            }
        }
    }
    public var updateChannel: UpdateChannelMode {
        didSet {
            guard updateChannel != oldValue else { return }
            if !ephemeralEnvConfig {
                UserDefaults.standard.set(updateChannel.rawValue, forKey: Self.updateChannelKey)
            }
            refreshHostChannelManifest()
        }
    }
    public var onUpdateSourceChanged: (() -> Void)?

    public var effectiveUpdateSourceString: String {
        switch updateSourceMode {
        case .auto:
            return "auto"
        case .github:
            return "github"
        case .cnb:
            return "cnb"
        case .custom:
            let trimmed = customUpdateMirrorURL.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "auto" : trimmed
        }
    }

    internal var effectivePinnedCertSHA256: String? {
        let trimmed = relayPinnedCertSHA256.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    internal var effectiveCustomCAPem: String? {
        let trimmed = relayCustomCAPem.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public var selection: WindowSelection?
    public var agentSelection: AgentSessionSelection?
    public internal(set) var agentProvidersByNode: [String: [CoreProviderAvailability]] = [:]
    /// Monotonically increments on every explicit user-driven window selection / switch.
    public internal(set) var userSelectionRevision: UInt64 = 0
    public var autoSelectFirstWindow: Bool = {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom != .phone
        #else
        return true
        #endif
    }()
    public var sidebarShown: Bool = true
    public var filesShown: Bool = false
    public var fileJump: FileJumpRequest?
    public var showQuickSwitcher: Bool = false
    public var showRenameSheet: Bool = false
    public var onAgentNotification: ((CoreAgentAlert) -> Void)?
    public var onAgentNotificationCleared: ((String, String) -> Void)?
    public var onNodeReconnected: ((String) -> Void)?
    public var onOpenURLRequest: ((String, String, String) -> Void)?

    internal var collapsedMachines: Set<String> = []
    internal var collapsedDirectories: Set<String> = []

    internal struct PendingLabelOverlay {
        var set: [String: String]
        var expiresAt: Date
    }

    @ObservationIgnored internal var pendingNodeLabelOverrides: [String: PendingLabelOverlay] = [:]
    @ObservationIgnored internal var pendingWindowLabelOverrides: [WindowSelection: PendingLabelOverlay] = [:]
    @ObservationIgnored internal var reorderChainTask: Task<Void, Never>?

    private static let relayURLKey = "nyaterminal.v2.relay_url"
    private static let insecureKey = "nyaterminal.v2.insecure_tls"
    private static let pinnedCertKey = "nyaterminal.v4.relay_pinned_cert_sha256"
    private static let customCAKey = "nyaterminal.v4.relay_custom_ca_pem"
    private static let updateSourceKey = "nyaterminal.v3.update_source"
    private static let updateCustomURLKey = "nyaterminal.v3.update_custom_url"
    private static let updateChannelKey = "nyaterminal.v3.update_channel"

    /// Cached non-blocking computer display name (avoids `Host.current().localizedName` DNS stall).
    public nonisolated static let localMachineDisplayName: String = {
        #if os(macOS)
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?,
           !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        return ProcessInfo.processInfo.hostName.split(separator: ".").first.map(String.init) ?? "This Mac"
        #else
        return "This Device"
        #endif
    }()

    @ObservationIgnored private let ephemeralEnvConfig: Bool
    @ObservationIgnored private let localSocketPath: String?
    @ObservationIgnored internal let client: NyaTerminalClient?
    @ObservationIgnored private var hasStarted: Bool = false
    @ObservationIgnored private var activeRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var refreshPending: Bool = false
    @ObservationIgnored private var lastAppliedSnapshotVersion: UInt64 = 0
    @ObservationIgnored private var eventConsumerTask: Task<Void, Never>?
    @ObservationIgnored private var eventContinuation: AsyncStream<FleetCoreEvent>.Continuation?
    @ObservationIgnored internal var pollTask: Task<Void, Never>?
    @ObservationIgnored internal var manifestTask: Task<Void, Never>?
    @ObservationIgnored internal var manifestGeneration: UInt64 = 0
    @ObservationIgnored internal var snapshotObservers: [UUID: () -> Void] = [:]
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var lastPathFingerprint: NetworkPathFingerprint?
    @ObservationIgnored private var pathDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var lastPokeAt: Date = .distantPast
    @ObservationIgnored private var pendingReattachNodeIds: Set<String> = []
    @ObservationIgnored private var pendingDeferredSelection: (selection: WindowSelection, expiresAt: Date)?
    #if os(macOS)
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    #endif

    public init() {
        let env = ProcessInfo.processInfo.environment
        let hasEnvDataDir = env["NYATERMINAL_DATA_DIR"] != nil
        let rawLocalSock = env["NYATERMINAL_LOCAL_SOCKET"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.localSocketPath = (rawLocalSock?.isEmpty == false) ? rawLocalSock : nil
        self.ephemeralEnvConfig = hasEnvDataDir || env["NYATERMINAL_RELAY_URL"] != nil || self.localSocketPath != nil

        if let customRelay = env["NYATERMINAL_RELAY_URL"] {
            self.relayURL = customRelay
        } else {
            self.relayURL = UserDefaults.standard.string(forKey: Self.relayURLKey) ?? ""
        }
        if let customInsecure = env["NYATERMINAL_INSECURE_TLS"] {
            self.allowInsecureTLS = (customInsecure == "1" || customInsecure.lowercased() == "true")
        } else {
            self.allowInsecureTLS = UserDefaults.standard.bool(forKey: Self.insecureKey)
        }
        if let customPin = env["NYATERMINAL_PINNED_CERT_SHA256"] {
            self.relayPinnedCertSHA256 = customPin
        } else {
            self.relayPinnedCertSHA256 = self.ephemeralEnvConfig
                ? ""
                : (UserDefaults.standard.string(forKey: Self.pinnedCertKey) ?? "")
        }
        if let customCA = env["NYATERMINAL_CUSTOM_CA_PEM"] {
            self.relayCustomCAPem = customCA
        } else {
            self.relayCustomCAPem = self.ephemeralEnvConfig
                ? ""
                : (UserDefaults.standard.string(forKey: Self.customCAKey) ?? "")
        }

        let savedSourceRaw = UserDefaults.standard.string(forKey: Self.updateSourceKey) ?? UpdateSourceMode.auto.rawValue
        self.updateSourceMode = UpdateSourceMode(rawValue: savedSourceRaw) ?? .auto
        self.customUpdateMirrorURL = UserDefaults.standard.string(forKey: Self.updateCustomURLKey) ?? ""
        let savedChannelRaw = UserDefaults.standard.string(forKey: Self.updateChannelKey) ?? UpdateChannelMode.stable.rawValue
        self.updateChannel = UpdateChannelMode(rawValue: savedChannelRaw) ?? .stable

        let dataDir: URL
        if let dirStr = env["NYATERMINAL_DATA_DIR"], !dirStr.isEmpty {
            dataDir = URL(fileURLWithPath: dirStr, isDirectory: true)
            try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        } else {
            dataDir = Self.defaultDataDirectory()
        }
        self.dataDirectory = dataDir

        let resolvedAppVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "0.4.0"
        self.appVersion = resolvedAppVersion

        let createdClient: NyaTerminalClient?
        do {
            let core = try NyaTerminalClient(dataDir: dataDir.path, clientVersion: resolvedAppVersion)
            createdClient = core
            self.client = core
            let nid = core.nodeId()
            self.localNodeId = nid
            self.localNodeIdLock.withLock { $0 = nid }
            self.fingerprint = core.fingerprint()
            self.protocolVersion = core.protocolVersion()
        } catch {
            createdClient = nil
            self.client = nil
            self.relayError = "Core init failed: \(error.nyaDisplayMessage)"
        }

        let backend = FleetFileBackend(client: createdClient, transfers: transfers)
        let materializer = FileMaterializer(backend: backend)
        let transferSvc = FileTransferService(backend: backend, materializer: materializer)
        let clipboardSvc = FileClipboardService(materializer: materializer)
        self.fileBackend = backend
        self.fileMaterializer = materializer
        self.fileTransfer = transferSvc
        self.fileClipboard = clipboardSvc

        if let core = createdClient {
            core.setLogCallback(callback: RustCoreLogBridge())

            let (stream, continuation) = AsyncStream<FleetCoreEvent>.makeStream()
            self.eventContinuation = continuation
            self.eventConsumerTask = Task { @MainActor [weak self] in
                for await event in stream {
                    guard let self else { break }
                    self.handleCoreEvent(event)
                }
            }

            let bridge = CallbackAdapter(continuation: continuation)
            core.subscribeEvents(callback: bridge)
        }
    }

    deinit {
        eventContinuation?.finish()
        eventConsumerTask?.cancel()
        activeRefreshTask?.cancel()
        pollTask?.cancel()
        manifestTask?.cancel()
        reorderChainTask?.cancel()
        pathDebounceTask?.cancel()
        pathMonitor?.cancel()
        #if os(macOS)
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        #endif
        client?.setLogCallback(callback: nil)
        client?.shutdown()
    }

    public func start() {
        guard !hasStarted else {
            refreshSnapshot()
            return
        }
        hasStarted = true

        #if os(macOS)
        startSleepWakeObserver()
        #endif
        startNetworkPathMonitor()

        if let sockPath = localSocketPath, let client {
            let displayName = Self.localMachineDisplayName
            Task { @MainActor [weak self] in
                do {
                    _ = try await client.connectLocalUnix(socketPath: sockPath, displayName: displayName)
                    self?.refreshSnapshot()
                } catch {
                    self?.relayError = "Local daemon connect failed: \(error.nyaDisplayMessage)"
                }
            }
        }
        if !relayURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            connectRelay()
        }
        refreshSnapshot()
    }

    /// Exports recent Rust core ring-buffer diagnostic logs (up to 2,000 entries).
    public func exportCoreLogs() -> String {
        client?.exportCoreLogs() ?? ""
    }

    /// Suspends or resumes background reconnects and stream writes (used on iOS when entering or
    /// leaving `.background`). Synchronously updates Rust's lock-free suspend flag first, pokes
    /// connectivity on resume, and immediately reattaches only already-connected deferred nodes
    /// (keeping disconnected nodes queued until `onNodeReconnected` fires).
    public func setAppSuspended(_ suspended: Bool) {
        guard isAppSuspended != suspended else { return }
        isAppSuspended = suspended
        client?.setSuspended(suspended: suspended)
        if !suspended {
            lastPokeAt = .distantPast
            pokeConnectivity()
            let pending = pendingReattachNodeIds
            if !pending.isEmpty {
                let connectedIds = Set(nodes.filter(\.connected).map(\.nodeId))
                let readyNow = pending.intersection(connectedIds)
                if !readyNow.isEmpty {
                    pendingReattachNodeIds.subtract(readyNow)
                    for nodeId in readyNow {
                        onNodeReconnected?(nodeId)
                    }
                }
            }
        }
    }

    /// Defers passive reattach for `nodeId` until the app leaves `.background`.
    public func deferReattach(nodeId: String) {
        pendingReattachNodeIds.insert(nodeId)
    }

    /// Triggers an immediate connectivity check & keepalive probe in Rust (after macOS wake or
    /// network path change). Throttled to avoid redundant storms and suppressed while suspended.
    public func pokeConnectivity() {
        guard !isAppSuspended else { return }
        let now = Date()
        guard now.timeIntervalSince(lastPokeAt) > 1.0 else { return }
        lastPokeAt = now
        guard let client else { return }
        Task {
            await client.pokeConnectivity()
        }
    }

    // MARK: - Ordered Event Processing & Single-Flight Monotonic Snapshot Refresh

    private func handleCoreEvent(_ event: FleetCoreEvent) {
        switch event {
        case .changed:
            refreshSnapshot()
        case .alert(let alert):
            lastAlert = alert
            onAgentNotification?(alert)
            refreshSnapshot()
        case .relay(let connected, let carrier, let err):
            let becameConnected = !relayConnected && connected
            if relayConnected != connected { relayConnected = connected }
            if relayCarrier != carrier { relayCarrier = carrier }
            if relayError != err { relayError = err }
            if becameConnected {
                refreshRelayVersionInfo()
            }
            refreshSnapshot()
        case .reconnected(let nodeId):
            refreshSnapshot()
            if isAppSuspended {
                pendingReattachNodeIds.insert(nodeId)
            } else {
                pendingReattachNodeIds.remove(nodeId)
                onNodeReconnected?(nodeId)
            }
        case .openURL(let nodeId, let windowId, let url):
            onOpenURLRequest?(nodeId, windowId, url)
        }
    }

    /// Schedules a coalesced off-main snapshot fetch from Rust and applies only monotonically newer snapshots.
    public func refreshSnapshot() {
        guard client != nil else { return }
        if activeRefreshTask != nil {
            refreshPending = true
            return
        }
        startSingleFlightRefresh()
    }

    /// Awaits a fresh snapshot immediately while strictly maintaining the single-flight invariant
    /// (never running two `client.snapshot()` RPCs concurrently).
    public func refreshSnapshotNow() async {
        guard client != nil else { return }
        if let existing = activeRefreshTask {
            refreshPending = true
            await existing.value
            if let followUp = activeRefreshTask {
                await followUp.value
            }
            return
        }
        startSingleFlightRefresh()
        await activeRefreshTask?.value
    }

    /// Selects `target` immediately if present in `nodes`; otherwise buffers it for up to `ttl`
    /// seconds without allocating a session for an unknown window, applying it as soon as the
    /// target window arrives in a snapshot (e.g. cold-launch notification tap or deep link).
    public func selectWindowOrDefer(_ target: WindowSelection, ttl: TimeInterval = 15) {
        let winExists = nodes.contains { n in
            n.nodeId == target.nodeId && n.windows.contains { $0.windowId == target.windowId }
        }
        if winExists {
            pendingDeferredSelection = nil
            selectWindow(target)
            return
        }
        let agentExists = nodes.contains { n in
            n.nodeId == target.nodeId && n.agentSessions.contains { $0.sessionId == target.windowId }
        }
        if agentExists {
            pendingDeferredSelection = nil
            selectAgentSession(AgentSessionSelection(nodeId: target.nodeId, sessionId: target.windowId))
        } else {
            pendingDeferredSelection = (target, Date().addingTimeInterval(max(1, ttl)))
        }
    }

    private func startSingleFlightRefresh() {
        refreshPending = false
        activeRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performSnapshotRefresh()
            self.activeRefreshTask = nil
            if self.refreshPending {
                self.startSingleFlightRefresh()
            }
        }
    }

    private func performSnapshotRefresh() async {
        guard let client else { return }
        let snap = await client.snapshot()
        applySnapshot(snap)
    }

    internal func setNodesForTesting(_ nodes: [CoreNodeInfo]) {
        self.nodes = nodes
    }

    internal func setHostUpdateStateForTesting(
        manifest: CoreHostChannelManifest?,
        busyNodeIds: Set<String> = [],
        isUpgradingAll: Bool = false
    ) {
        self.hostChannelManifest = manifest
        self.nodeUpgradeBusy = busyNodeIds
        self.isUpgradingAllHosts = isUpgradingAll
    }

    internal func applySnapshot(_ snap: CoreFleetSnapshot) {
        // Monotonic snapshot version guard: ignore out-of-order older snapshots.
        if snap.snapshotVersion > 0 && snap.snapshotVersion < lastAppliedSnapshotVersion {
            return
        }
        if snap.snapshotVersion > 0 {
            lastAppliedSnapshotVersion = snap.snapshotVersion
        }

        let previousNodes = self.nodes
        if self.localNodeId != snap.localNodeId {
            self.localNodeId = snap.localNodeId
            self.localNodeIdLock.withLock { $0 = snap.localNodeId }
        }
        if self.relayConnected != snap.relayConnected { self.relayConnected = snap.relayConnected }
        if self.relayCarrier != snap.relayCarrier { self.relayCarrier = snap.relayCarrier }

        let mergedNodes = mergePendingLabelOverrides(into: snap.nodes)
        if self.nodes != mergedNodes { self.nodes = mergedNodes }

        // Flush any deferred reattach nodes that became connected in this snapshot while awake.
        if !isAppSuspended && !pendingReattachNodeIds.isEmpty {
            let connectedIds = Set(mergedNodes.filter(\.connected).map(\.nodeId))
            let newlyConnected = pendingReattachNodeIds.intersection(connectedIds)
            if !newlyConnected.isEmpty {
                pendingReattachNodeIds.subtract(newlyConnected)
                for nid in newlyConnected {
                    onNodeReconnected?(nid)
                }
            }
        }

        if let onCleared = onAgentNotificationCleared, !previousNodes.isEmpty {
            var nextBySel: [WindowSelection: CoreWindowInfo] = [:]
            for node in mergedNodes {
                for win in node.windows {
                    nextBySel[WindowSelection(nodeId: node.nodeId, windowId: win.windowId)] = win
                }
            }
            for prevNode in previousNodes {
                for prevWin in prevNode.windows {
                    let wasAlertable = prevWin.agent.unread
                        || prevWin.agent.status == "done"
                        || prevWin.agent.status == "waiting"
                        || prevWin.agent.status == "error"
                    guard wasAlertable else { continue }
                    let sel = WindowSelection(nodeId: prevNode.nodeId, windowId: prevWin.windowId)
                    guard let nextWin = nextBySel[sel] else {
                        onCleared(sel.nodeId, sel.windowId)
                        continue
                    }
                    let cleared = !nextWin.agent.unread
                        && (prevWin.agent.unread
                            || nextWin.agent.status == "idle"
                            || nextWin.agent.status == "working")
                    if cleared {
                        onCleared(sel.nodeId, sel.windowId)
                    }
                }
            }
        }

        if let deferred = pendingDeferredSelection {
            if Date() >= deferred.expiresAt {
                pendingDeferredSelection = nil
            } else {
                let target = deferred.selection
                let winExists = nodes.contains { n in
                    n.nodeId == target.nodeId && n.windows.contains { $0.windowId == target.windowId }
                }
                let agentExists = nodes.contains { n in
                    n.nodeId == target.nodeId && n.agentSessions.contains { $0.sessionId == target.windowId }
                }
                if winExists {
                    pendingDeferredSelection = nil
                    selectWindow(target)
                } else if agentExists {
                    pendingDeferredSelection = nil
                    selectAgentSession(AgentSessionSelection(nodeId: target.nodeId, sessionId: target.windowId))
                }
            }
        }

        if let asel = agentSelection {
            let exists = nodes.contains { n in
                n.nodeId == asel.nodeId && n.agentSessions.contains { $0.sessionId == asel.sessionId }
            }
            if !exists {
                agentSelection = nil
                if let fallback = orderedHostNodes().first(where: { !$0.agentSessions.isEmpty })?.agentSessions.first {
                    agentSelection = AgentSessionSelection(nodeId: fallback.nodeId, sessionId: fallback.sessionId)
                } else if autoSelectFirstWindow, let first = flatOrderedWindows().first {
                    selection = first
                }
            }
        }

        if let sel = selection {
            let exists = nodes.contains { n in
                n.nodeId == sel.nodeId && n.windows.contains { $0.windowId == sel.windowId }
            }
            if !exists {
                selection = resolveSelectionAfterWindowRemoved(
                    closed: sel,
                    previousNodes: previousNodes,
                    nextNodes: nodes
                )
            }
        } else if agentSelection == nil, autoSelectFirstWindow {
            if let first = flatOrderedWindows().first {
                selection = first
            } else if let firstAgent = orderedHostNodes().first(where: { !$0.agentSessions.isEmpty })?.agentSessions.first {
                agentSelection = AgentSessionSelection(nodeId: firstAgent.nodeId, sessionId: firstAgent.sessionId)
            }
        }

        let observers = Array(snapshotObservers.values)
        for notify in observers {
            notify()
        }
    }

    // MARK: - Sleep/Wake & Debounced Network Path Recovery

    #if os(macOS)
    private func startSleepWakeObserver() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pokeConnectivity()
            }
        }
    }
    #endif

    private func startNetworkPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let fp = NetworkPathFingerprint(path)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let prev = self.lastPathFingerprint
                self.lastPathFingerprint = fp
                // Trailing 300ms debounce on real path transitions (Wi-Fi <-> cellular, VPN up, etc.).
                guard prev != nil, prev != fp, fp.status == .satisfied, !self.isAppSuspended else {
                    return
                }
                self.pathDebounceTask?.cancel()
                self.pathDebounceTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    guard let self, !Task.isCancelled, !self.isAppSuspended else { return }
                    self.pokeConnectivity()
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "moe.lyn.nyaterminal.v2.netmon", qos: .utility))
        self.pathMonitor = monitor
    }

    // MARK: - Terminal Stream Attachment

    public func attachTerminal(
        nodeId: String,
        windowId: String,
        cols: UInt16,
        rows: UInt16,
        takeControl: Bool,
        resumeEpoch: UInt64? = nil,
        lastSeq: UInt64? = nil
    ) async throws -> UInt64 {
        guard let client else {
            throw NSError(domain: "NyaCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Core unavailable"])
        }
        return try await client.attachTerminal(
            nodeId: nodeId,
            windowId: windowId,
            cols: cols,
            rows: rows,
            takeControl: takeControl,
            resumeEpoch: resumeEpoch,
            lastSeq: lastSeq
        )
    }

    public func detachTerminal(streamToken: UInt64) {
        guard let client else { return }
        Task {
            await client.detachTerminal(streamToken: streamToken)
        }
    }

    public func resizeTerminal(streamToken: UInt64, cols: UInt16, rows: UInt16, takeControl: Bool) {
        guard let client else { return }
        Task {
            try? await client.resizeTerminal(
                streamToken: streamToken,
                cols: cols,
                rows: rows,
                takeControl: takeControl
            )
        }
    }

    private static func defaultDataDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("NyaTerminalNext", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

private final class CallbackAdapter: FleetEventCallback, @unchecked Sendable {
    private let continuation: AsyncStream<FleetCoreEvent>.Continuation

    init(continuation: AsyncStream<FleetCoreEvent>.Continuation) {
        self.continuation = continuation
    }

    func onFleetChanged() {
        continuation.yield(.changed)
    }

    func onAgentAlert(alert: CoreAgentAlert) {
        continuation.yield(.alert(alert))
    }

    func onRelayStatus(connected: Bool, carrier: String?, error: String?) {
        continuation.yield(.relay(connected: connected, carrier: carrier, error: error))
    }

    func onNodeReconnected(nodeId: String) {
        continuation.yield(.reconnected(nodeId))
    }

    func onOpenUrl(nodeId: String, windowId: String, url: String) {
        continuation.yield(.openURL(nodeId: nodeId, windowId: windowId, url: url))
    }
}

private final class RustCoreLogBridge: CoreLogCallback, @unchecked Sendable {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "moe.lyn.nyaterminal.v2",
        category: "rust-core"
    )

    func onLog(level: String, target: String, message: String) {
        switch level {
        case "ERROR":
            Self.logger.error("[\(target, privacy: .public)] \(message, privacy: .public)")
        case "WARN":
            Self.logger.warning("[\(target, privacy: .public)] \(message, privacy: .public)")
        case "DEBUG":
            Self.logger.debug("[\(target, privacy: .public)] \(message, privacy: .public)")
        default:
            Self.logger.info("[\(target, privacy: .public)] \(message, privacy: .public)")
        }
    }
}

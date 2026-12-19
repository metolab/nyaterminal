import Foundation
import Network
import Observation

#if os(macOS)
import AppKit
import SystemConfiguration
#elseif canImport(UIKit)
import UIKit
#endif

public enum LabelKey {
    public static let name = "nyaterminal.name"
    public static let group = "nyaterminal.group"
    public static let order = "nyaterminal.order"
    public static let color = "nyaterminal.color"
    public static let pinned = "nyaterminal.pinned"
}

public func displayTitle(for window: CoreWindowInfo) -> String {
    if let custom = window.labels[LabelKey.name]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !custom.isEmpty {
        return custom
    }
    let cleaned = stripTitleDecorations(window.title)
    if !cleaned.isEmpty && !isShellDefaultTitle(cleaned) {
        return cleaned
    }
    if let cwd = window.cwd, let folder = folderDisplayName(from: cwd) {
        return folder
    }
    if let extracted = extractFolderFromShellTitle(cleaned) {
        return extracted
    }
    return cleaned.isEmpty ? "Terminal" : cleaned
}

/// Strips animated CLI/Agent spinner prefixes (Braille dots, stars, bullets) so titles stay calm.
private func stripTitleDecorations(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    let spinnerChars: Set<Character> = ["✳", "✶", "✢", "✽", "✻", "◐", "◑", "◒", "◓", "·", "•"]
    var scalars = trimmed[...]
    while let first = scalars.first {
        let isBraille = first.unicodeScalars.allSatisfy { (0x2800...0x28FF).contains($0.value) }
        if isBraille || spinnerChars.contains(first) || first.isWhitespace {
            scalars = scalars.dropFirst()
        } else {
            break
        }
    }
    return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Detects shell-default prompt titles like `user@host:~/Code/app`, `~/Code/app`, `/path/to/dir`,
/// or bare shell names (`zsh`, `bash`, `fish`) so we can show a clean folder basename instead.
private func isShellDefaultTitle(_ title: String) -> Bool {
    let lower = title.lowercased()
    let shells: Set<String> = ["zsh", "-zsh", "bash", "-bash", "fish", "-fish", "sh", "-sh", "dash", "tcsh", "csh"]
    if shells.contains(lower) { return true }
    if title == "~" || title.hasPrefix("~/") || title.hasPrefix("/") { return true }
    // Standard `user@host:path` prompt title (e.g. `lyn@Mac:~/Code/nyaterminal` or `root@lyn: /root`)
    if let atIdx = title.firstIndex(of: "@"),
       let colonIdx = title[atIdx...].firstIndex(of: ":") {
        let hostPart = title[title.index(after: atIdx)..<colonIdx]
        let pathPart = title[title.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
        if !hostPart.isEmpty && !hostPart.contains(" ")
            && (pathPart == "~" || pathPart.hasPrefix("~/") || pathPart.hasPrefix("/")) {
            return true
        }
    }
    return false
}

private func extractFolderFromShellTitle(_ title: String) -> String? {
    if let atIdx = title.firstIndex(of: "@"),
       let colonIdx = title[atIdx...].firstIndex(of: ":") {
        let pathPart = title[title.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
        return folderDisplayName(from: pathPart)
    }
    if title == "~" || title.hasPrefix("~/") || title.hasPrefix("/") {
        return folderDisplayName(from: title)
    }
    return nil
}

private func folderDisplayName(from rawPath: String) -> String? {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if trimmed == "~" || trimmed == "/root" { return "~" }
    #if os(macOS)
    let home = NSHomeDirectory()
    if trimmed == home { return "~" }
    #endif
    // `/Users/<name>` or `/home/<name>` alone → `~`
    for prefix in ["/Users/", "/home/"] where trimmed.hasPrefix(prefix) {
        let rest = trimmed.dropFirst(prefix.count).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !rest.isEmpty && !rest.contains("/") {
            return "~"
        }
    }
    let stripped = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    if stripped.isEmpty { return "/" }
    return stripped.split(separator: "/").last.map(String.init)
}

public struct WindowSelection: Hashable, Sendable {
    public let nodeId: String
    public let windowId: String

    public init(nodeId: String, windowId: String) {
        self.nodeId = nodeId
        self.windowId = windowId
    }
}

public struct FileJumpRequest: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let nodeId: String
    public let path: String
    public let line: Int?

    public init(nodeId: String, path: String, line: Int? = nil) {
        self.nodeId = nodeId
        self.path = path
        self.line = line
    }
}

public struct NodeGroupSection: Identifiable {
    public let id: String
    public let name: String
    public let nodes: [CoreNodeInfo]
}

public struct WindowGroupSection: Identifiable {
    public let id: String
    public let name: String
    public let windows: [CoreWindowInfo]
}

public func shellQuotePath(_ path: String) -> String {
    if path.isEmpty { return "''" }
    let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "/._-:+@"))
    if path.unicodeScalars.allSatisfy({ safe.contains($0) }) {
        return path
    }
    return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

private struct UncheckedSendableBox<T>: @unchecked Sendable {
    let value: T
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
    public private(set) var fingerprint: String = ""
    public private(set) var relayConnected: Bool = false
    public private(set) var relayCarrier: String?
    public private(set) var relayError: String?
    public private(set) var nodes: [CoreNodeInfo] = []
    public private(set) var lastAlert: CoreAgentAlert?
    public private(set) var pendingEnrollment: CoreEnrollmentTicket?
    public private(set) var enrollmentStatus: String?
    public private(set) var localSocketPath: String?
    public private(set) var localDaemonStatus: CoreLocalDaemonStatus?
    public private(set) var appVersion: String = ""
    public private(set) var relayVersionInfo: CoreRelayVersionInfo?
    public private(set) var latestReleaseTag: String?
    public private(set) var nodeUpgradeBusy: Set<String> = []
    public private(set) var nodeUpgradeMessages: [String: String] = [:]

    public var relayURL: String {
        didSet {
            if !ephemeralEnvConfig {
                UserDefaults.standard.set(relayURL, forKey: Self.relayURLKey)
            }
        }
    }
    public var allowInsecureTLS: Bool {
        didSet {
            if !ephemeralEnvConfig {
                UserDefaults.standard.set(allowInsecureTLS, forKey: Self.insecureKey)
            }
        }
    }
    public var upgradeMirrorURL: String {
        didSet {
            if !ephemeralEnvConfig {
                UserDefaults.standard.set(upgradeMirrorURL, forKey: Self.upgradeMirrorKey)
            }
        }
    }

    public var selection: WindowSelection?
    public var sidebarShown: Bool = true
    public var filesShown: Bool = false
    public var fileJump: FileJumpRequest?
    public var showQuickSwitcher: Bool = false
    public var showRenameSheet: Bool = false
    public var onAgentNotification: ((CoreAgentAlert) -> Void)?
    public var onNodeReconnected: ((String) -> Void)?

    /// Tracks collapsed machines in sidebar (expanded by default).
    private var collapsedMachines: Set<String> = []

    private static let relayURLKey = "nyaterminal.v2.relay_url"
    private static let insecureKey = "nyaterminal.v2.insecure_tls"
    private static let upgradeMirrorKey = "nyaterminal.v2.upgrade_mirror"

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

    /// Dedicated concurrent queue for blocking UniFFI `rt.block_on` calls so Swift's cooperative
    /// concurrency thread pool is never starved.
    @ObservationIgnored private let ffiQueue = DispatchQueue(
        label: "moe.lyn.nyaterminal.v2.ffi",
        qos: .userInitiated,
        attributes: .concurrent
    )
    @ObservationIgnored private let ephemeralEnvConfig: Bool
    @ObservationIgnored private let client: NyaTerminalClient?
    @ObservationIgnored private var hasStarted: Bool = false
    @ObservationIgnored private var refreshInFlight: Bool = false
    @ObservationIgnored private var refreshPending: Bool = false
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var lastPathStatus: NWPath.Status?
    @ObservationIgnored private var lastPokeAt: Date = .distantPast
    #if os(macOS)
    @ObservationIgnored private var managedDaemonProcess: Process?
    @ObservationIgnored private var localDaemonTask: Task<Void, Never>?
    @ObservationIgnored private var wakeObserver: NSObjectProtocol?
    #endif

    public init() {
        let env = ProcessInfo.processInfo.environment
        let hasEnvDataDir = env["NYATERMINAL_DATA_DIR"] != nil
        self.ephemeralEnvConfig = hasEnvDataDir || env["NYATERMINAL_RELAY_URL"] != nil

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
        self.upgradeMirrorURL = UserDefaults.standard.string(forKey: Self.upgradeMirrorKey) ?? ""

        let dataDir: URL
        if let dirStr = env["NYATERMINAL_DATA_DIR"], !dirStr.isEmpty {
            dataDir = URL(fileURLWithPath: dirStr, isDirectory: true)
            try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        } else {
            dataDir = Self.defaultDataDirectory()
        }
        self.dataDirectory = dataDir

        let createdClient: NyaTerminalClient?
        do {
            let core = try NyaTerminalClient(dataDir: dataDir.path)
            createdClient = core
            self.client = core
            self.localNodeId = core.nodeId()
            self.fingerprint = core.fingerprint()
            self.appVersion = core.appVersion()
        } catch {
            createdClient = nil
            self.client = nil
            self.relayError = "Core init failed: \(error.localizedDescription)"
        }

        let backend = FleetFileBackend(client: createdClient, ffiQueue: ffiQueue, transfers: transfers)
        let materializer = FileMaterializer(backend: backend)
        let transferSvc = FileTransferService(backend: backend, materializer: materializer)
        let clipboardSvc = FileClipboardService(materializer: materializer)
        self.fileBackend = backend
        self.fileMaterializer = materializer
        self.fileTransfer = transferSvc
        self.fileClipboard = clipboardSvc

        if let core = createdClient {
            let bridge = CallbackAdapter { [weak self] in
                Task { @MainActor in self?.refreshSnapshot() }
            } onAlert: { [weak self] alert in
                Task { @MainActor in
                    self?.lastAlert = alert
                    self?.onAgentNotification?(alert)
                    self?.refreshSnapshot()
                }
            } onRelay: { [weak self] connected, carrier, err in
                Task { @MainActor in
                    guard let self else { return }
                    let becameConnected = !self.relayConnected && connected
                    if self.relayConnected != connected { self.relayConnected = connected }
                    if self.relayCarrier != carrier { self.relayCarrier = carrier }
                    if self.relayError != err { self.relayError = err }
                    if becameConnected {
                        self.refreshRelayVersionInfo()
                    }
                    self.refreshSnapshot()
                }
            } onReconnected: { [weak self] nodeId in
                Task { @MainActor in
                    guard let self else { return }
                    self.refreshSnapshot()
                    #if os(macOS)
                    if nodeId == "local" {
                        self.refreshLocalDaemonStatus()
                    }
                    #endif
                    self.onNodeReconnected?(nodeId)
                }
            }
            core.subscribeEvents(callback: bridge)
        }
    }

    public func start() {
        guard !hasStarted else {
            refreshSnapshot()
            return
        }
        hasStarted = true

        #if os(macOS)
        connectOrStartLocalDaemon()
        startSleepWakeObserver()
        #endif
        startNetworkPathMonitor()

        if !relayURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            connectRelay()
        }
        refreshSnapshot()
    }

    /// Triggers an immediate connectivity check & keepalive probe in Rust (after macOS wake or
    /// network path change). Throttled to avoid redundant storms.
    public func pokeConnectivity() {
        let now = Date()
        guard now.timeIntervalSince(lastPokeAt) > 1.0 else { return }
        lastPokeAt = now
        guard let client else { return }
        let box = UncheckedSendableBox(value: client)
        ffiQueue.async {
            box.value.pokeConnectivity()
        }
    }

    /// Schedules a coalesced off-main snapshot fetch from Rust and applies only changed state.
    public func refreshSnapshot() {
        guard client != nil else { return }
        if refreshInFlight {
            refreshPending = true
            return
        }
        refreshInFlight = true
        refreshPending = false
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performSnapshotRefresh()
            self.refreshInFlight = false
            if self.refreshPending {
                self.refreshSnapshot()
            }
        }
    }

    /// Awaits a fresh snapshot immediately (used after user-initiated mutations like create/close/rename).
    public func refreshSnapshotNow() async {
        await performSnapshotRefresh()
    }

    private func performSnapshotRefresh() async {
        guard let client else { return }
        let box = UncheckedSendableBox(value: client)
        let snapBox: UncheckedSendableBox<CoreFleetSnapshot> = await runFFI {
            UncheckedSendableBox(value: box.value.snapshot())
        }
        applySnapshot(snapBox.value)
    }

    private func applySnapshot(_ snap: CoreFleetSnapshot) {
        if self.localNodeId != snap.localNodeId { self.localNodeId = snap.localNodeId }
        if self.relayConnected != snap.relayConnected { self.relayConnected = snap.relayConnected }
        if self.relayCarrier != snap.relayCarrier { self.relayCarrier = snap.relayCarrier }
        if self.nodes != snap.nodes { self.nodes = snap.nodes }

        if let sel = selection {
            let exists = nodes.contains { n in
                n.nodeId == sel.nodeId && n.windows.contains { $0.windowId == sel.windowId }
            }
            if !exists {
                selection = flatOrderedWindows().first
            }
        } else if let first = flatOrderedWindows().first {
            selection = first
        }
    }

    private nonisolated func runFFI<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { cont in
            ffiQueue.async {
                cont.resume(returning: work())
            }
        }
    }

    private nonisolated func runFFIThrowing<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            ffiQueue.async {
                do {
                    cont.resume(returning: try work())
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Sleep/Wake & Network Path Recovery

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
            let status = path.status
            Task { @MainActor [weak self] in
                guard let self else { return }
                let prev = self.lastPathStatus
                self.lastPathStatus = status
                if prev != nil && status == .satisfied {
                    self.pokeConnectivity()
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "moe.lyn.nyaterminal.v2.netmon", qos: .utility))
        self.pathMonitor = monitor
    }

    // MARK: - Unified Sidebar Ordering, Expansion & Navigation

    public func isExpanded(_ nodeId: String) -> Bool {
        !collapsedMachines.contains(nodeId)
    }

    public func toggleExpanded(_ nodeId: String) {
        if collapsedMachines.contains(nodeId) {
            collapsedMachines.remove(nodeId)
        } else {
            collapsedMachines.insert(nodeId)
        }
    }

    /// Single source of truth for machine ordering across Sidebar, `⌘[`/`⌘]`, and Quick Switcher:
    /// Local Mac first, then explicit `nyaterminal.order` label, then display name.
    public func orderedNodes() -> [CoreNodeInfo] {
        nodes.sorted { a, b in
            if a.nodeId == "local" { return true }
            if b.nodeId == "local" { return false }
            let oa = a.labels[LabelKey.order] ?? ""
            let ob = b.labels[LabelKey.order] ?? ""
            if oa != ob { return oa < ob }
            return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
        }
    }

    /// Single source of truth for window ordering under a machine:
    /// pinned first, then `nyaterminal.order`, then creation timestamp.
    public func orderedWindows(for node: CoreNodeInfo) -> [CoreWindowInfo] {
        node.windows.sorted { a, b in
            let pa = (a.labels[LabelKey.pinned] == "true") ? 0 : 1
            let pb = (b.labels[LabelKey.pinned] == "true") ? 0 : 1
            if pa != pb { return pa < pb }
            let oa = a.labels[LabelKey.order] ?? ""
            let ob = b.labels[LabelKey.order] ?? ""
            if oa != ob { return oa < ob }
            return a.createdAt < b.createdAt
        }
    }

    public func flatOrderedWindows() -> [WindowSelection] {
        var out: [WindowSelection] = []
        for node in orderedNodes() {
            for w in orderedWindows(for: node) {
                out.append(WindowSelection(nodeId: node.nodeId, windowId: w.windowId))
            }
        }
        return out
    }

    public func selectAdjacentWindow(delta: Int) {
        let all = flatOrderedWindows()
        guard !all.isEmpty else { return }
        guard let current = selection, let idx = all.firstIndex(of: current) else {
            selection = all.first
            return
        }
        let nextIdx = (idx + delta + all.count) % all.count
        selection = all[nextIdx]
    }

    // MARK: - Label-based Grouping (retained for API compatibility)

    public func groupedNodes(searchQuery: String = "") -> [NodeGroupSection] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = orderedNodes().filter { node in
            if q.isEmpty { return true }
            if node.displayName.lowercased().contains(q) { return true }
            if (node.labels[LabelKey.group] ?? "").lowercased().contains(q) { return true }
            return node.windows.contains {
                displayTitle(for: $0).lowercased().contains(q)
                    || $0.title.lowercased().contains(q)
                    || ($0.cwd ?? "").lowercased().contains(q)
                    || ($0.labels[LabelKey.group] ?? "").lowercased().contains(q)
            }
        }

        var buckets: [String: [CoreNodeInfo]] = [:]
        for node in filtered {
            let group = node.labels[LabelKey.group]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = (group?.isEmpty == false) ? group! : "Machines"
            buckets[key, default: []].append(node)
        }

        return buckets.keys.sorted { lhs, rhs in
            if lhs == "Local" { return true }
            if rhs == "Local" { return false }
            return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
        }.map { key in
            NodeGroupSection(id: key, name: key, nodes: buckets[key] ?? [])
        }
    }

    public func groupedWindows(for node: CoreNodeInfo, searchQuery: String = "") -> [WindowGroupSection] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = orderedWindows(for: node).filter { w in
            if q.isEmpty { return true }
            return displayTitle(for: w).lowercased().contains(q)
                || w.title.lowercased().contains(q)
                || (w.cwd ?? "").lowercased().contains(q)
                || (w.foregroundProcess ?? "").lowercased().contains(q)
                || (w.labels[LabelKey.group] ?? "").lowercased().contains(q)
        }

        var buckets: [String: [CoreWindowInfo]] = [:]
        for w in filtered {
            let g = w.labels[LabelKey.group]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = (g?.isEmpty == false) ? g! : ""
            buckets[key, default: []].append(w)
        }

        return buckets.keys.sorted().map { key in
            WindowGroupSection(id: "\(node.nodeId)::\(key)", name: key, windows: buckets[key] ?? [])
        }
    }

    public func selectedNode() -> CoreNodeInfo? {
        guard let sel = selection else { return orderedNodes().first(where: { $0.connected }) }
        return nodes.first(where: { $0.nodeId == sel.nodeId })
    }

    public func selectedWindow() -> CoreWindowInfo? {
        guard let sel = selection else { return nil }
        return nodes
            .first(where: { $0.nodeId == sel.nodeId })?
            .windows.first(where: { $0.windowId == sel.windowId })
    }

    // MARK: - Relay & Passkey Enrollment

    public func connectRelay() {
        let trimmed = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let client else { return }
        relayError = nil
        let insecure = allowInsecureTLS
        let box = UncheckedSendableBox(value: client)
        ffiQueue.async {
            box.value.connectRelay(relayUrl: trimmed, insecure: insecure)
        }
    }

    public func reloadNode(_ nodeId: String) {
        if nodeId == "local" {
            #if os(macOS)
            connectOrStartLocalDaemon(notifyReconnect: true)
            #endif
            return
        }
        guard let client else { return }
        let box = UncheckedSendableBox(value: client)
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await self.runFFIThrowing {
                try box.value.reloadNode(nodeId: nodeId)
            }
            await self.refreshSnapshotNow()
        }
    }

    public func startEnrollment(displayName: String) async throws -> CoreEnrollmentTicket {
        guard let client else {
            throw NSError(domain: "NyaCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "Core unavailable"])
        }
        let url = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let insecure = allowInsecureTLS
        let box = UncheckedSendableBox(value: client)
        let ticketBox: UncheckedSendableBox<CoreEnrollmentTicket> = try await runFFIThrowing {
            UncheckedSendableBox(value: try box.value.startEnrollment(
                relayUrl: url,
                displayName: displayName,
                insecure: insecure
            ))
        }
        let ticket = ticketBox.value
        self.pendingEnrollment = ticket
        self.enrollmentStatus = "pending"
        beginPollingEnrollment(url: url, enrollmentId: ticket.enrollmentId, insecure: insecure)
        return ticket
    }

    private func beginPollingEnrollment(url: String, enrollmentId: String, insecure: Bool) {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            guard let self, let client = self.client else { return }
            let box = UncheckedSendableBox(value: client)
            for _ in 0..<180 {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                do {
                    let status = try await self.runFFIThrowing {
                        try box.value.pollEnrollment(relayUrl: url, enrollmentId: enrollmentId, insecure: insecure)
                    }
                    self.enrollmentStatus = status
                    if status == "approved" {
                        self.pendingEnrollment = nil
                        self.connectRelay()
                        return
                    } else if status == "rejected" || status == "expired" {
                        self.pendingEnrollment = nil
                        return
                    }
                } catch {
                    continue
                }
            }
        }
    }

    // MARK: - Windows, Labels & Agent

    public func createWindow(on nodeId: String, group: String? = nil, cwd: String? = nil) async throws -> CoreWindowInfo {
        guard let client else { throw NSError(domain: "NyaCore", code: 1) }
        var labels: [String: String] = [:]
        if let g = group?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty {
            labels[LabelKey.group] = g
        }
        let box = UncheckedSendableBox(value: client)
        let labelsCopy = labels
        let winBox: UncheckedSendableBox<CoreWindowInfo> = try await runFFIThrowing {
            UncheckedSendableBox(value: try box.value.createWindow(
                nodeId: nodeId,
                cols: 100,
                rows: 30,
                cwd: cwd,
                labels: labelsCopy
            ))
        }
        let win = winBox.value
        await refreshSnapshotNow()
        selection = WindowSelection(nodeId: nodeId, windowId: win.windowId)
        return win
    }

    public func closeWindow(nodeId: String, windowId: String) async throws {
        guard let client else { return }
        let box = UncheckedSendableBox(value: client)
        try await runFFIThrowing {
            try box.value.closeWindow(nodeId: nodeId, windowId: windowId)
        }
        await refreshSnapshotNow()
    }

    public func patchWindowLabels(
        nodeId: String,
        windowId: String,
        set: [String: String],
        remove: [String] = []
    ) async throws {
        guard let client else { return }
        let box = UncheckedSendableBox(value: client)
        _ = try await runFFIThrowing {
            UncheckedSendableBox(value: try box.value.patchWindowLabels(
                nodeId: nodeId,
                windowId: windowId,
                set: set,
                remove: remove
            ))
        }
        await refreshSnapshotNow()
    }

    public func patchNodeLabels(nodeId: String, set: [String: String], remove: [String] = []) async throws {
        guard let client else { return }
        let box = UncheckedSendableBox(value: client)
        try await runFFIThrowing {
            try box.value.patchNodeLabels(nodeId: nodeId, set: set, remove: remove)
        }
        await refreshSnapshotNow()
    }

    public func acknowledgeAgent(nodeId: String, windowId: String) {
        guard let client else { return }
        let box = UncheckedSendableBox(value: client)
        ffiQueue.async {
            try? box.value.acknowledgeAgent(nodeId: nodeId, windowId: windowId)
        }
    }

    // MARK: - Terminal Stream Attachment

    public func attachTerminal(
        nodeId: String,
        windowId: String,
        cols: UInt16,
        rows: UInt16,
        takeControl: Bool
    ) async throws -> UInt64 {
        guard let client else { throw NSError(domain: "NyaCore", code: 1) }
        let box = UncheckedSendableBox(value: client)
        return try await runFFIThrowing {
            try box.value.attachTerminal(
                nodeId: nodeId,
                windowId: windowId,
                cols: cols,
                rows: rows,
                takeControl: takeControl
            )
        }
    }

    public func detachTerminal(streamToken: UInt64) {
        guard let client else { return }
        let box = UncheckedSendableBox(value: client)
        ffiQueue.async {
            box.value.detachTerminal(streamToken: streamToken)
        }
    }

    public func resizeTerminal(streamToken: UInt64, cols: UInt16, rows: UInt16, takeControl: Bool) {
        guard let client else { return }
        let box = UncheckedSendableBox(value: client)
        ffiQueue.async {
            try? box.value.resizeTerminal(streamToken: streamToken, cols: cols, rows: rows, takeControl: takeControl)
        }
    }

    // MARK: - File RPC & Transfer Queue

    public func listDir(nodeId: String, path: String) async throws -> CoreListDirResult {
        try await fileBackend.listDir(nodeId: nodeId, path: path)
    }

    public func readFileRange(
        nodeId: String,
        path: String,
        offset: UInt64 = 0,
        length: UInt32 = 262_144
    ) async throws -> CoreReadFileResult {
        try await fileBackend.readFileRange(nodeId: nodeId, path: path, offset: offset, length: length)
    }

    public func uploadFile(
        nodeId: String,
        localPath: String,
        remotePath: String,
        policy: String = "rename"
    ) async throws -> CoreUploadResult {
        try await fileBackend.uploadFile(
            nodeId: nodeId,
            localPath: localPath,
            remotePath: remotePath,
            policy: policy
        )
    }

    public func uploadBytes(
        nodeId: String,
        data: Data,
        fileName: String,
        remotePath: String,
        policy: String = "rename"
    ) async throws -> CoreUploadResult {
        try await fileBackend.uploadBytes(
            nodeId: nodeId,
            data: data,
            fileName: fileName,
            remotePath: remotePath,
            policy: policy
        )
    }

    public func downloadFile(
        nodeId: String,
        remotePath: String,
        localPath: String,
        trackTransfer: Bool = true
    ) async throws -> UInt64 {
        try await fileBackend.downloadFile(
            nodeId: nodeId,
            remotePath: remotePath,
            localPath: localPath,
            trackTransfer: trackTransfer
        )
    }

    // MARK: - macOS Local nyaterminald Host & Hot Upgrade

    #if os(macOS)
    public func connectOrStartLocalDaemon(notifyReconnect: Bool = false) {
        guard let client else { return }
        if localDaemonTask != nil { return }

        let env = ProcessInfo.processInfo.environment
        let explicitSock = env["NYATERMINAL_LOCAL_SOCKET"]

        // Keep default local socket path short for macOS SUN_LEN (104 bytes)
        let shortDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".nyaterminal")
        try? FileManager.default.createDirectory(at: shortDir, withIntermediateDirectories: true)
        let defaultSock = shortDir.appendingPathComponent("nyaterminald.sock").path
        let sockPath = explicitSock ?? defaultSock
        let daemonConfigDir = ephemeralEnvConfig
            ? dataDirectory.appendingPathComponent("local-daemon", isDirectory: true)
            : shortDir
        let listenAddr = ephemeralEnvConfig ? "127.0.0.1:0" : "0.0.0.0:7740"
        try? FileManager.default.createDirectory(at: daemonConfigDir, withIntermediateDirectories: true)

        let displayName = Self.localMachineDisplayName
        let box = UncheckedSendableBox(value: client)

        localDaemonTask = Task { @MainActor [weak self] in
            defer { self?.localDaemonTask = nil }
            guard let self else { return }

            let bundledBin = Self.findLocalDaemonBinary()
            let bundledVer = self.appVersion

            let connectedExisting = await self.runFFI {
                FileManager.default.fileExists(atPath: sockPath)
                    && (try? box.value.connectLocal(socketPath: sockPath, displayName: displayName)) != nil
            }
            if connectedExisting {
                self.localSocketPath = sockPath
                await self.refreshSnapshotNow()
                self.refreshLocalDaemonStatus()
                if notifyReconnect {
                    self.onNodeReconnected?("local")
                }
                return
            }

            // If an existing local daemon is alive on the Unix socket (e.g. an older v0.2.1
            // daemon whose client wire format differs from this v0.2.2+ App), automatically
            // trigger a zero-downtime `execve` hot upgrade to the bundled `nyaterminald` binary
            // so all live local terminal windows are preserved instead of disappearing!
            if FileManager.default.fileExists(atPath: sockPath), let daemonBin = bundledBin {
                let liveStatusBox: UncheckedSendableBox<CoreLocalDaemonStatus?> = await self.runFFI {
                    UncheckedSendableBox(value: try? box.value.localDaemonStatus(socketPath: sockPath))
                }
                if let liveStatus = liveStatusBox.value {
                    self.localSocketPath = sockPath
                    self.localDaemonStatus = liveStatus
                    let needsHotUpgrade = !bundledVer.isEmpty
                        && Self.normalizeVersion(liveStatus.version) != Self.normalizeVersion(bundledVer)
                    if needsHotUpgrade || !connectedExisting {
                        let triggered: Bool = await self.runFFI {
                            (try? box.value.upgradeLocalDaemon(
                                socketPath: sockPath,
                                binaryPath: daemonBin.path
                            )) != nil
                        }
                        if triggered {
                            for _ in 0..<30 {
                                try? await Task.sleep(nanoseconds: 120_000_000)
                                let ok = await self.runFFI {
                                    (try? box.value.connectLocal(
                                        socketPath: sockPath,
                                        displayName: displayName
                                    )) != nil
                                }
                                if ok {
                                    self.localSocketPath = sockPath
                                    await self.refreshSnapshotNow()
                                    self.refreshLocalDaemonStatus()
                                    self.onNodeReconnected?("local")
                                    return
                                }
                            }
                        }
                    }
                }
            }

            if let daemonBin = bundledBin {
                if self.managedDaemonProcess?.isRunning != true {
                    let proc = Process()
                    proc.executableURL = daemonBin
                    proc.arguments = [
                        "--config-dir", daemonConfigDir.path,
                        "serve",
                        "--socket", sockPath,
                        "--listen", listenAddr,
                    ]
                    // Detach stdio so child daemon never holds app pipes open or stalls on SIGPIPE
                    proc.standardInput = FileHandle.nullDevice
                    proc.standardOutput = FileHandle.nullDevice
                    proc.standardError = FileHandle.nullDevice
                    try? proc.run()
                    self.managedDaemonProcess = proc
                }

                for _ in 0..<30 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    let ok = await self.runFFI {
                        FileManager.default.fileExists(atPath: sockPath)
                            && (try? box.value.connectLocal(socketPath: sockPath, displayName: displayName)) != nil
                    }
                    if ok {
                        self.localSocketPath = sockPath
                        await self.refreshSnapshotNow()
                        self.refreshLocalDaemonStatus()
                        if notifyReconnect {
                            self.onNodeReconnected?("local")
                        }
                        return
                    }
                }
            }
        }
    }

    public func refreshLocalDaemonStatus() {
        guard let client, let sock = localSocketPath else { return }
        let box = UncheckedSendableBox(value: client)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let stBox: UncheckedSendableBox<CoreLocalDaemonStatus?> = await self.runFFI {
                UncheckedSendableBox(value: try? box.value.localDaemonStatus(socketPath: sock))
            }
            if let st = stBox.value, self.localDaemonStatus != st {
                self.localDaemonStatus = st
            }
        }
    }

    public func upgradeLocalDaemon() async throws {
        guard let client, let sock = localSocketPath else {
            throw NSError(domain: "NyaCore", code: 2, userInfo: [NSLocalizedDescriptionKey: "Local nyaterminald not connected"])
        }
        let binPath = Self.findLocalDaemonBinary()?.path
        let displayName = Self.localMachineDisplayName
        let box = UncheckedSendableBox(value: client)

        try await runFFIThrowing {
            try box.value.upgradeLocalDaemon(socketPath: sock, binaryPath: binPath)
        }
        // Reconnect seamlessly after execv (~150ms)
        for _ in 0..<25 {
            try? await Task.sleep(nanoseconds: 120_000_000)
            let stBox: UncheckedSendableBox<CoreLocalDaemonStatus?> = await runFFI {
                UncheckedSendableBox(value: try? box.value.localDaemonStatus(socketPath: sock))
            }
            if let st = stBox.value {
                self.localDaemonStatus = st
                _ = await runFFI {
                    try? box.value.connectLocal(socketPath: sock, displayName: displayName)
                }
                await self.refreshSnapshotNow()
                self.onNodeReconnected?("local")
                return
            }
        }
    }

    private nonisolated static func findLocalDaemonBinary() -> URL? {
        if let envBin = ProcessInfo.processInfo.environment["NYATERMINALD_BIN"],
           FileManager.default.isExecutableFile(atPath: envBin) {
            return URL(fileURLWithPath: envBin)
        }
        if let bundled = Bundle.main.url(forAuxiliaryExecutable: "nyaterminald") {
            return bundled
        }
        let candidates = [
            "/usr/local/bin/nyaterminald",
            "/opt/homebrew/bin/nyaterminald",
            NSHomeDirectory() + "/.local/bin/nyaterminald",
            NSHomeDirectory() + "/.cargo/bin/nyaterminald",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }
    #endif

    // MARK: - Remote Daemon Upgrade (Mode 3 Pull & Mode 2 Client E2EE Push)

    public nonisolated static func normalizeVersion(_ raw: String?) -> String {
        guard let raw else { return "" }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
    }

    public nonisolated static func compareSemVer(_ a: String, _ b: String) -> ComparisonResult? {
        func parse(_ raw: String) -> (Int, Int, Int, String?)? {
            let norm = normalizeVersion(raw)
            guard !norm.isEmpty else { return nil }
            let coreAndPre = norm.split(separator: "+", maxSplits: 1).first.map(String.init) ?? norm
            let preParts = coreAndPre.split(separator: "-", maxSplits: 1)
            let nums = preParts[0].split(separator: ".").compactMap { Int($0) }
            guard nums.count == 3 else { return nil }
            let pre = preParts.count > 1 ? String(preParts[1]) : nil
            return (nums[0], nums[1], nums[2], pre)
        }
        guard let va = parse(a), let vb = parse(b) else { return nil }
        if va.0 != vb.0 { return va.0 < vb.0 ? .orderedAscending : .orderedDescending }
        if va.1 != vb.1 { return va.1 < vb.1 ? .orderedAscending : .orderedDescending }
        if va.2 != vb.2 { return va.2 < vb.2 ? .orderedAscending : .orderedDescending }
        switch (va.3, vb.3) {
        case (nil, nil): return .orderedSame
        case (nil, .some): return .orderedDescending
        case (.some, nil): return .orderedAscending
        case let (.some(pa), .some(pb)):
            if pa == pb { return .orderedSame }
            return pa < pb ? .orderedAscending : .orderedDescending
        }
    }

    public var recommendedDaemonVersion: String? {
        var best: String?
        func consider(_ raw: String?) {
            let norm = Self.normalizeVersion(raw)
            guard !norm.isEmpty, norm.lowercased() != "latest" else { return }
            if let cur = best {
                if Self.compareSemVer(norm, cur) == .orderedDescending {
                    best = norm
                }
            } else {
                best = norm
            }
        }
        consider(relayVersionInfo?.recommendedDaemonVersion)
        consider(latestReleaseTag)
        consider(appVersion)
        return best
    }

    public func isNodeOutdated(_ node: CoreNodeInfo) -> Bool {
        guard node.isHost, node.nodeId != "local" else { return false }
        guard let target = recommendedDaemonVersion else { return false }
        guard let cur = node.version, !Self.normalizeVersion(cur).isEmpty else { return false }
        return Self.compareSemVer(cur, target) == .orderedAscending
    }

    public func isNodeUpgrading(_ node: CoreNodeInfo) -> Bool {
        if nodeUpgradeBusy.contains(node.nodeId) { return true }
        guard let stage = node.upgrade?.stage else { return false }
        return !["idle", "failed", "cancelled"].contains(stage)
    }

    public func outdatedOnlineHostNodes() -> [CoreNodeInfo] {
        orderedNodes().filter { node in
            node.isHost && node.nodeId != "local" && node.connected && isNodeOutdated(node)
        }
    }

    public func refreshRelayVersionInfo() {
        guard let client else { return }
        let url = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return }
        let insecure = allowInsecureTLS
        let box = UncheckedSendableBox(value: client)
        Task { @MainActor [weak self] in
            guard let self else { return }
            let infoBox: UncheckedSendableBox<CoreRelayVersionInfo?> = await self.runFFI {
                UncheckedSendableBox(value: try? box.value.fetchRelayVersion(relayUrl: url, insecure: insecure))
            }
            if let info = infoBox.value {
                self.relayVersionInfo = info
                let mirror = self.upgradeMirrorURL.trimmingCharacters(in: .whitespacesAndNewlines)
                let tagBox: UncheckedSendableBox<String?> = await self.runFFI {
                    UncheckedSendableBox(value: try? box.value.resolveLatestReleaseTag(
                        githubRepo: info.githubRepo,
                        mirror: mirror.isEmpty ? nil : mirror,
                        insecure: insecure
                    ))
                }
                if let tag = tagBox.value {
                    self.latestReleaseTag = tag
                }
            }
        }
    }

    /// Mode 3: Direct GitHub Releases / mirror pull triggered over E2EE.
    public func upgradeRemoteNodePull(
        _ nodeId: String,
        targetVersion: String? = nil,
        force: Bool = false
    ) async {
        await performRemoteNodeUpgrade(nodeId: nodeId, mode: .pull(targetVersion: targetVersion, force: force))
    }

    /// Mode 2: Downloads matching release archive on this Client and pushes over E2EE.
    public func upgradeRemoteNodePush(
        _ nodeId: String,
        targetVersion: String? = nil,
        force: Bool = false
    ) async {
        await performRemoteNodeUpgrade(nodeId: nodeId, mode: .pushRelease(targetVersion: targetVersion, force: force))
    }

    /// Mode 2: Pushes a user-selected local binary or `.tar.gz` archive over E2EE.
    public func upgradeRemoteNodePushFile(
        _ nodeId: String,
        fileURL: URL,
        force: Bool = true
    ) async {
        await performRemoteNodeUpgrade(nodeId: nodeId, mode: .pushFile(url: fileURL, force: force))
    }

    public func cancelRemoteNodeUpgrade(_ nodeId: String) async {
        guard let client else { return }
        let box = UncheckedSendableBox(value: client)
        _ = await runFFI {
            try? box.value.cancelRemoteUpgrade(nodeId: nodeId)
        }
        await refreshSnapshotNow()
    }

    public func clearNodeUpgradeMessage(_ nodeId: String) {
        nodeUpgradeMessages.removeValue(forKey: nodeId)
    }

    public func upgradeAllOutdatedHosts(push: Bool) async {
        let targets = outdatedOnlineHostNodes()
        for node in targets {
            if push {
                await upgradeRemoteNodePush(node.nodeId)
            } else {
                await upgradeRemoteNodePull(node.nodeId)
            }
        }
    }

    private enum RemoteUpgradeMode {
        case pull(targetVersion: String?, force: Bool)
        case pushRelease(targetVersion: String?, force: Bool)
        case pushFile(url: URL, force: Bool)
    }

    private func performRemoteNodeUpgrade(nodeId: String, mode: RemoteUpgradeMode) async {
        guard let client else { return }
        guard !nodeUpgradeBusy.contains(nodeId) else { return }
        nodeUpgradeBusy.insert(nodeId)
        defer { nodeUpgradeBusy.remove(nodeId) }

        let box = UncheckedSendableBox(value: client)
        let mirrorRaw = upgradeMirrorURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let mirror: String? = mirrorRaw.isEmpty ? nil : mirrorRaw
        let relay = relayURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let relayOpt: String? = relay.isEmpty ? nil : relay
        let insecure = allowInsecureTLS
        let repoOpt = relayVersionInfo?.githubRepo
        let baseOpt = relayVersionInfo?.downloadBaseUrl

        let beforeInfoBox: UncheckedSendableBox<CoreHostRuntimeInfo?> = await runFFI {
            UncheckedSendableBox(value: try? box.value.getHostInfo(nodeId: nodeId))
        }
        let beforeGen = beforeInfoBox.value?.generation ?? 0
        let beforeVer = beforeInfoBox.value?.version ?? nodes.first(where: { $0.nodeId == nodeId })?.version ?? ""

        let jobId: String
        do {
            switch mode {
            case let .pull(targetVersion, force):
                nodeUpgradeMessages[nodeId] = "Starting pull upgrade…"
                jobId = try await runFFIThrowing {
                    try box.value.upgradeRemoteDaemonPull(
                        nodeId: nodeId,
                        targetVersion: targetVersion,
                        relayUrl: relayOpt,
                        githubRepo: repoOpt,
                        downloadBaseUrl: baseOpt,
                        mirror: mirror,
                        insecure: insecure,
                        force: force
                    )
                }
            case let .pushRelease(targetVersion, force):
                nodeUpgradeMessages[nodeId] = "Downloading release on client & pushing via E2EE…"
                jobId = try await runFFIThrowing {
                    try box.value.upgradeRemoteDaemonPushRelease(
                        nodeId: nodeId,
                        targetVersion: targetVersion,
                        relayUrl: relayOpt,
                        githubRepo: repoOpt,
                        downloadBaseUrl: baseOpt,
                        mirror: mirror,
                        insecure: insecure,
                        force: force
                    )
                }
            case let .pushFile(url, force):
                let isArchive = url.path.lowercased().hasSuffix(".tar.gz")
                    || url.path.lowercased().hasSuffix(".tgz")
                nodeUpgradeMessages[nodeId] = "Pushing \(url.lastPathComponent) over E2EE…"
                jobId = try await runFFIThrowing {
                    try box.value.upgradeRemoteDaemonPushFile(
                        nodeId: nodeId,
                        localPath: url.path,
                        isArchive: isArchive,
                        targetVersion: nil,
                        force: force
                    )
                }
            }
        } catch {
            nodeUpgradeMessages[nodeId] = "Failed: \(error.localizedDescription)"
            return
        }

        // Monitor upgrade progress until Handoff/Failed/Cancelled, then confirm reconnected daemon.
        let deadline = Date().addingTimeInterval(180)
        var sawHandoff = false
        var handoffAt: Date?
        var lastPostHandoffProbe: Date = .distantPast
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 350_000_000)
            await refreshSnapshotNow()
            if let curNode = nodes.first(where: { $0.nodeId == nodeId }) {
                if let upg = curNode.upgrade, upg.jobId == jobId {
                    switch upg.stage {
                    case "failed":
                        nodeUpgradeMessages[nodeId] = "Failed: \(upg.error ?? "upgrade failed")"
                        return
                    case "cancelled":
                        nodeUpgradeMessages[nodeId] = "Cancelled"
                        return
                    case "handoff":
                        if !sawHandoff {
                            sawHandoff = true
                            handoffAt = Date()
                        }
                        nodeUpgradeMessages[nodeId] = "Switching daemon in-place (zero downtime)…"
                    case "downloading":
                        if let total = upg.totalBytes, total > 0 {
                            let pct = Int((Double(upg.downloadedBytes) / Double(total)) * 100.0)
                            nodeUpgradeMessages[nodeId] = "Downloading \(pct)%…"
                        } else {
                            nodeUpgradeMessages[nodeId] = upg.message ?? "Downloading…"
                        }
                    default:
                        if let msg = upg.message, !msg.isEmpty {
                            nodeUpgradeMessages[nodeId] = msg
                        }
                    }
                } else if sawHandoff && curNode.connected {
                    // `upgrade` state was cleared upon reconnection!
                    let newVer = Self.normalizeVersion(curNode.version)
                    let oldVer = Self.normalizeVersion(beforeVer)
                    if !newVer.isEmpty && !oldVer.isEmpty && newVer != oldVer {
                        nodeUpgradeMessages[nodeId] = "Upgraded v\(oldVer) → v\(newVer)"
                        onNodeReconnected?(nodeId)
                        return
                    }
                }
            }

            if sawHandoff,
               let startedHandoff = handoffAt,
               Date().timeIntervalSince(startedHandoff) >= 0.8,
               Date().timeIntervalSince(lastPostHandoffProbe) >= 1.0 {
                lastPostHandoffProbe = Date()
                let afterBox: UncheckedSendableBox<CoreHostRuntimeInfo?> = await runFFI {
                    UncheckedSendableBox(value: try? box.value.getHostInfo(nodeId: nodeId))
                }
                if let after = afterBox.value,
                   after.generation > beforeGen || Self.normalizeVersion(after.version) != Self.normalizeVersion(beforeVer) {
                    let fromText = beforeVer.isEmpty ? "" : "v\(Self.normalizeVersion(beforeVer)) → "
                    nodeUpgradeMessages[nodeId] = "Upgraded \(fromText)v\(after.version) (gen \(after.generation))"
                    await refreshSnapshotNow()
                    onNodeReconnected?(nodeId)
                    return
                }
            }
        }
        nodeUpgradeMessages[nodeId] = "Timed out waiting for daemon upgrade confirmation"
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
    let onChanged: () -> Void
    let onAlert: (CoreAgentAlert) -> Void
    let onRelay: (Bool, String?, String?) -> Void
    let onReconnected: (String) -> Void

    init(
        onChanged: @escaping () -> Void,
        onAlert: @escaping (CoreAgentAlert) -> Void,
        onRelay: @escaping (Bool, String?, String?) -> Void,
        onReconnected: @escaping (String) -> Void
    ) {
        self.onChanged = onChanged
        self.onAlert = onAlert
        self.onRelay = onRelay
        self.onReconnected = onReconnected
    }

    func onFleetChanged() { onChanged() }
    func onAgentAlert(alert: CoreAgentAlert) { onAlert(alert) }
    func onRelayStatus(connected: Bool, carrier: String?, error: String?) {
        onRelay(connected, carrier, error)
    }
    func onNodeReconnected(nodeId: String) {
        onReconnected(nodeId)
    }
}

/// Non-isolated, thread-safe `FileBackendProtocol` adapter over `NyaTerminalClient` + `TransferQueue`.
/// Executes Rust FFI strictly on `ffiQueue` (or caller's background thread for blocking calls) and updates
/// `TransferQueue` asynchronously on `@MainActor`, preventing any MainActor deadlock during AppKit pasteboard callbacks.
private final class FleetFileBackend: FileBackendProtocol, @unchecked Sendable {
    private let client: NyaTerminalClient?
    private let ffiQueue: DispatchQueue
    private let transfers: TransferQueue

    init(client: NyaTerminalClient?, ffiQueue: DispatchQueue, transfers: TransferQueue) {
        self.client = client
        self.ffiQueue = ffiQueue
        self.transfers = transfers
    }

    private func runFFIThrowing<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            ffiQueue.async {
                do {
                    cont.resume(returning: try work())
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    func listDir(nodeId: String, path: String) async throws -> CoreListDirResult {
        guard let client else { throw FileInfraError.backendUnavailable }
        let box = UncheckedSendableBox(value: client)
        return try await runFFIThrowing {
            try box.value.listDir(nodeId: nodeId, path: path)
        }
    }

    func readFileRange(nodeId: String, path: String, offset: UInt64, length: UInt32) async throws -> CoreReadFileResult {
        guard let client else { throw FileInfraError.backendUnavailable }
        let box = UncheckedSendableBox(value: client)
        return try await runFFIThrowing {
            try box.value.readFileRange(nodeId: nodeId, path: path, offset: offset, length: length)
        }
    }

    func uploadFile(
        nodeId: String,
        localPath: String,
        remotePath: String,
        policy: String
    ) async throws -> CoreUploadResult {
        guard let client else { throw FileInfraError.backendUnavailable }
        let name = URL(fileURLWithPath: localPath).lastPathComponent
        let txId = await MainActor.run {
            transfers.begin(nodeId: nodeId, fileName: name, remotePath: remotePath, direction: .upload)
        }
        let box = UncheckedSendableBox(value: client)
        do {
            let res = try await runFFIThrowing {
                try box.value.uploadFile(
                    nodeId: nodeId,
                    localPath: localPath,
                    remotePath: remotePath,
                    policy: policy
                )
            }
            await MainActor.run { transfers.complete(id: txId, bytes: res.bytesWritten) }
            return res
        } catch {
            let msg = error.localizedDescription
            await MainActor.run { transfers.fail(id: txId, error: msg) }
            throw error
        }
    }

    func uploadBytes(
        nodeId: String,
        data: Data,
        fileName: String,
        remotePath: String,
        policy: String
    ) async throws -> CoreUploadResult {
        guard let client else { throw FileInfraError.backendUnavailable }
        let txId = await MainActor.run {
            transfers.begin(nodeId: nodeId, fileName: fileName, remotePath: remotePath, direction: .upload)
        }
        let box = UncheckedSendableBox(value: client)
        do {
            let res = try await runFFIThrowing {
                try box.value.uploadBytes(
                    nodeId: nodeId,
                    data: data,
                    remotePath: remotePath,
                    policy: policy
                )
            }
            await MainActor.run { transfers.complete(id: txId, bytes: res.bytesWritten) }
            return res
        } catch {
            let msg = error.localizedDescription
            await MainActor.run { transfers.fail(id: txId, error: msg) }
            throw error
        }
    }

    func downloadFile(
        nodeId: String,
        remotePath: String,
        localPath: String,
        trackTransfer: Bool
    ) async throws -> UInt64 {
        guard let client else { throw FileInfraError.backendUnavailable }
        let name = URL(fileURLWithPath: remotePath).lastPathComponent
        let txId: UUID? = trackTransfer
            ? await MainActor.run {
                transfers.begin(nodeId: nodeId, fileName: name, remotePath: remotePath, direction: .download)
            }
            : nil
        let box = UncheckedSendableBox(value: client)
        do {
            let n = try await runFFIThrowing {
                try box.value.downloadFile(nodeId: nodeId, remotePath: remotePath, localPath: localPath)
            }
            if let txId {
                await MainActor.run { transfers.complete(id: txId, bytes: n) }
            }
            return n
        } catch {
            if let txId {
                let msg = error.localizedDescription
                await MainActor.run { transfers.fail(id: txId, error: msg) }
            }
            throw error
        }
    }

    func listDirBlocking(nodeId: String, path: String) throws -> CoreListDirResult {
        guard let client else { throw FileInfraError.backendUnavailable }
        return try client.listDir(nodeId: nodeId, path: path)
    }

    func downloadFileBlocking(
        nodeId: String,
        remotePath: String,
        localPath: String,
        trackTransfer: Bool
    ) throws -> UInt64 {
        guard let client else { throw FileInfraError.backendUnavailable }
        let name = URL(fileURLWithPath: remotePath).lastPathComponent
        let txId = trackTransfer ? UUID() : nil
        if let txId {
            let q = transfers
            Task { @MainActor in
                q.begin(id: txId, nodeId: nodeId, fileName: name, remotePath: remotePath, direction: .download)
            }
        }
        do {
            let n = try client.downloadFile(nodeId: nodeId, remotePath: remotePath, localPath: localPath)
            if let txId {
                let q = transfers
                Task { @MainActor in q.complete(id: txId, bytes: n) }
            }
            return n
        } catch {
            if let txId {
                let q = transfers
                let msg = error.localizedDescription
                Task { @MainActor in q.fail(id: txId, error: msg) }
            }
            throw error
        }
    }
}

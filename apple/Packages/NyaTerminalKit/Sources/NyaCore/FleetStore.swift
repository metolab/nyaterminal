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

public enum LabelKey {
    public static let name = "nyaterminal.name"
    public static let group = "nyaterminal.group"
    public static let order = "nyaterminal.order"
    public static let color = "nyaterminal.color"
    public static let pinned = "nyaterminal.pinned"
    public static let gitBranch = "nyaterminal.git_branch"
    public static let agentTitle = "nyaterminal.agent_title"
}

/// Visual state mapped to the colored leading dot on sidebar window rows.
public enum SidebarAgentDotState: Equatable, Sendable {
    case error
    case waiting
    case done
    case working
    case idle
}

/// Resolved 1-to-3 line sidebar presentation for a single terminal window.
/// - Single window in a directory (`groupedUnderDirectory == false`):
///   Line 1 = `directoryLine` (directory name)
///   Line 2 = `branchLine` (git branch, omitted when nil)
///   Line 3 = `titleLine` (only shown when an agent / OSC status is active: conversation title if present, else terminal name)
/// - Multiple windows in the same directory (`groupedUnderDirectory == true`):
///   Parent group shows the directory name; each child shows the remaining lines (`branchLine?`, `titleLine?`).
///   If zero lines would be displayed (no branch and no active agent), falls back to showing the directory name.
public struct SidebarWindowLines: Equatable, Sendable {
    public let directoryLine: String?
    public let branchLine: String?
    public let titleLine: String?
    public let dotState: SidebarAgentDotState

    public init(
        directoryLine: String?,
        branchLine: String?,
        titleLine: String?,
        dotState: SidebarAgentDotState
    ) {
        self.directoryLine = directoryLine
        self.branchLine = branchLine
        self.titleLine = titleLine
        self.dotState = dotState
    }
}

/// Sidebar entry under a machine node: either a standalone window (only 1 window in its directory)
/// or a collapsible directory hierarchy group (2+ windows sharing the same directory).
public enum SidebarDirectoryEntry: Identifiable, Equatable {
    case single(CoreWindowInfo)
    case directoryGroup(id: String, path: String, displayName: String, windows: [CoreWindowInfo])

    public var id: String {
        switch self {
        case .single(let w):
            return "win:\(w.nodeId):\(w.windowId)"
        case .directoryGroup(let id, _, _, _):
            return id
        }
    }
}

/// Maps agent / progress state to the leading indicator dot state.
/// `done` is only shown while `unread == true`; once switched to / acknowledged it disappears back to `.idle`.
public func sidebarDotState(for window: CoreWindowInfo) -> SidebarAgentDotState {
    switch window.agent.status {
    case "error":
        return .error
    case "waiting":
        return .waiting
    case "done":
        return window.agent.unread ? .done : .idle
    case "working":
        return .working
    default:
        if let pState = window.progressState {
            switch pState {
            case "error": return .error
            case "paused": return .waiting
            default: return .working
            }
        }
        return .idle
    }
}

/// Highest-priority non-idle dot state across a set of windows (for collapsed machine/directory badges).
public func highestPriorityDotState(in windows: [CoreWindowInfo]) -> SidebarAgentDotState? {
    var best: SidebarAgentDotState?
    for w in windows {
        let st = sidebarDotState(for: w)
        switch st {
        case .error:
            return .error
        case .waiting:
            best = .waiting
        case .done:
            if best != .waiting { best = .done }
        case .working:
            if best == nil { best = .working }
        case .idle:
            break
        }
    }
    return best
}

/// Normalized directory path key used to group windows sharing the same directory on a machine.
public func normalizedDirectoryKey(for window: CoreWindowInfo) -> String? {
    if let raw = window.cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
        return normalizeDirectoryPath(raw)
    }
    if let extracted = extractPathFromShellTitle(stripTitleDecorations(window.title)) {
        return normalizeDirectoryPath(extracted)
    }
    return nil
}

/// Short directory display name for Line 1 (or parent directory hierarchy header).
public func directoryDisplayName(for window: CoreWindowInfo) -> String {
    if let raw = window.cwd, let folder = folderDisplayName(from: raw) {
        return folder
    }
    let cleaned = stripTitleDecorations(window.title)
    if let extracted = extractFolderFromShellTitle(cleaned) {
        return extracted
    }
    return displayTitle(for: window)
}

/// Active Git branch name for the window's directory, if inside a Git repository.
public func sidebarBranch(for window: CoreWindowInfo) -> String? {
    if let b = window.gitBranch?.trimmingCharacters(in: .whitespacesAndNewlines), !b.isEmpty {
        return b
    }
    if let b = window.labels[LabelKey.gitBranch]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !b.isEmpty {
        return b
    }
    return nil
}

/// Conversation title (OSC 7501 `title`) if available, otherwise the terminal name
/// (custom window rename -> cleaned terminal title -> foreground process basename -> `"Terminal"`).
public func sidebarConversationOrTerminalTitle(for window: CoreWindowInfo) -> String {
    if let conv = window.agent.title?.trimmingCharacters(in: .whitespacesAndNewlines),
       !conv.isEmpty {
        return conv
    }
    if let conv = window.labels[LabelKey.agentTitle]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !conv.isEmpty {
        return conv
    }
    if let custom = window.labels[LabelKey.name]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !custom.isEmpty {
        return custom
    }
    let cleaned = stripTitleDecorations(window.title)
    if !cleaned.isEmpty {
        return cleaned
    }
    if let proc = window.foregroundProcess?.trimmingCharacters(in: .whitespacesAndNewlines),
       !proc.isEmpty,
       let firstTok = proc.split(whereSeparator: \.isWhitespace).first {
        let base = URL(fileURLWithPath: String(firstTok)).lastPathComponent
        let trimmed = base.hasPrefix("-") ? String(base.dropFirst()) : base
        if !trimmed.isEmpty {
            return trimmed
        }
    }
    return "Terminal"
}

/// Returns `true` when the window has an active agent / OSC status report.
public func sidebarHasActiveAgent(for window: CoreWindowInfo) -> Bool {
    if window.agent.status != "idle" {
        return true
    }
    if let name = window.agent.agentName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
        return true
    }
    if let title = window.agent.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
        return true
    }
    if let labelTitle = window.labels[LabelKey.agentTitle]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !labelTitle.isEmpty {
        return true
    }
    if let summary = window.agent.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
        return true
    }
    return false
}

/// Computes the exact lines and dot state to render for a window row in the sidebar.
/// Line 3 (`titleLine`) is only shown when an agent / OSC report is active; if all lines
/// would be empty (e.g. grouped child without git branch or agent), falls back to directory name.
public func sidebarWindowLines(
    for window: CoreWindowInfo,
    groupedUnderDirectory: Bool
) -> SidebarWindowLines {
    let dirName = directoryDisplayName(for: window)
    var dirLine: String? = groupedUnderDirectory ? nil : dirName
    let branchLine = sidebarBranch(for: window)
    let titleLine: String? = sidebarHasActiveAgent(for: window)
        ? sidebarConversationOrTerminalTitle(for: window)
        : nil

    if dirLine == nil && branchLine == nil && titleLine == nil {
        dirLine = dirName
    }

    return SidebarWindowLines(
        directoryLine: dirLine,
        branchLine: branchLine,
        titleLine: titleLine,
        dotState: sidebarDotState(for: window)
    )
}

/// Groups an already-ordered list of windows on a node by directory:
/// - 1 window in a directory → `.single(win)`
/// - 2+ windows in the same directory → `.directoryGroup(...)`
public func buildSidebarDirectoryEntries(
    nodeId: String,
    orderedWindows: [CoreWindowInfo]
) -> [SidebarDirectoryEntry] {
    struct Slot {
        let key: String?
        var windows: [CoreWindowInfo]
    }
    var slots: [Slot] = []
    var indexByKey: [String: Int] = [:]

    for win in orderedWindows {
        if let key = normalizedDirectoryKey(for: win) {
            if let idx = indexByKey[key] {
                slots[idx].windows.append(win)
            } else {
                indexByKey[key] = slots.count
                slots.append(Slot(key: key, windows: [win]))
            }
        } else {
            slots.append(Slot(key: nil, windows: [win]))
        }
    }

    return slots.compactMap { slot in
        guard let first = slot.windows.first else { return nil }
        if slot.windows.count == 1 || slot.key == nil {
            return .single(first)
        }
        let path = slot.key!
        return .directoryGroup(
            id: "dir:\(nodeId):\(path)",
            path: path,
            displayName: directoryDisplayName(for: first),
            windows: slot.windows
        )
    }
}

/// Canonical machine ordering shared by Sidebar, `⌘[`/`⌘]`, Quick Switcher, and close-window fallback.
public func canonicalOrderedNodes(_ nodes: [CoreNodeInfo]) -> [CoreNodeInfo] {
    nodes.sorted { a, b in
        if a.nodeId == "local" { return true }
        if b.nodeId == "local" { return false }
        let oa = a.labels[LabelKey.order] ?? ""
        let ob = b.labels[LabelKey.order] ?? ""
        if oa != ob { return oa < ob }
        return a.displayName.localizedCaseInsensitiveCompare(b.displayName) == .orderedAscending
    }
}

/// Canonical window ordering under a machine (pinned first, then `nyaterminal.order`, then creation time).
public func canonicalOrderedWindows(for node: CoreNodeInfo) -> [CoreWindowInfo] {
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

/// Visual sidebar order of windows under a single machine (matching directory-grouped presentation).
public func sidebarOrderedWindows(for node: CoreNodeInfo) -> [CoreWindowInfo] {
    buildSidebarDirectoryEntries(
        nodeId: node.nodeId,
        orderedWindows: canonicalOrderedWindows(for: node)
    ).flatMap { entry -> [CoreWindowInfo] in
        switch entry {
        case .single(let w): return [w]
        case .directoryGroup(_, _, _, let wins): return wins
        }
    }
}

/// Resolves which window to select after `closed` is removed:
/// 1. Same machine & same directory: previous surviving window in that directory (or next if closed was first).
/// 2. Same machine (any directory): previous surviving window on that machine (or next if closed was first).
/// 3. Across all machines: previous surviving window in sidebar order (or next if closed was first).
public func resolveSelectionAfterWindowRemoved(
    closed: WindowSelection,
    previousNodes: [CoreNodeInfo],
    nextNodes: [CoreNodeInfo]
) -> WindowSelection? {
    let surviving = Set(
        nextNodes.flatMap { node in
            node.windows.map { WindowSelection(nodeId: node.nodeId, windowId: $0.windowId) }
        }
    )
    if surviving.isEmpty { return nil }

    func pickPreviousOrNext(in list: [WindowSelection]) -> WindowSelection? {
        guard let idx = list.firstIndex(of: closed) else { return nil }
        // Prefer the previous surviving window first
        if idx > 0 {
            for i in stride(from: idx - 1, through: 0, by: -1) {
                if surviving.contains(list[i]) {
                    return list[i]
                }
            }
        }
        // Otherwise fall back to the next surviving window in the same scope
        if idx + 1 < list.count {
            for i in (idx + 1)..<list.count {
                if surviving.contains(list[i]) {
                    return list[i]
                }
            }
        }
        return nil
    }

    // 1. Same machine + same directory
    if let prevNode = previousNodes.first(where: { $0.nodeId == closed.nodeId }) {
        let prevNodeWins = sidebarOrderedWindows(for: prevNode)
        if let closedWin = prevNodeWins.first(where: { $0.windowId == closed.windowId }),
           let dirKey = normalizedDirectoryKey(for: closedWin) {
            let sameDirSels = prevNodeWins
                .filter { normalizedDirectoryKey(for: $0) == dirKey }
                .map { WindowSelection(nodeId: prevNode.nodeId, windowId: $0.windowId) }
            if let hit = pickPreviousOrNext(in: sameDirSels) {
                return hit
            }
        }

        // 2. Same machine (any directory)
        let sameMachineSels = prevNodeWins.map {
            WindowSelection(nodeId: prevNode.nodeId, windowId: $0.windowId)
        }
        if let hit = pickPreviousOrNext(in: sameMachineSels) {
            return hit
        }
    }

    // 3. Cross-machine: previous surviving window in overall sidebar order
    let prevFlat: [WindowSelection] = canonicalOrderedNodes(previousNodes).flatMap { node in
        sidebarOrderedWindows(for: node).map {
            WindowSelection(nodeId: node.nodeId, windowId: $0.windowId)
        }
    }
    if let hit = pickPreviousOrNext(in: prevFlat) {
        return hit
    }

    // 4. Final fallback: first surviving window in canonical sidebar order
    return canonicalOrderedNodes(nextNodes)
        .flatMap { node in
            sidebarOrderedWindows(for: node).map {
                WindowSelection(nodeId: node.nodeId, windowId: $0.windowId)
            }
        }
        .first
}

private func normalizeDirectoryPath(_ raw: String) -> String {
    if raw == "/" || raw == "~" { return raw }
    var s = raw
    while s.count > 1 && s.hasSuffix("/") {
        s.removeLast()
    }
    return s
}

private func extractPathFromShellTitle(_ title: String) -> String? {
    if let atIdx = title.firstIndex(of: "@"),
       let colonIdx = title[atIdx...].firstIndex(of: ":") {
        let pathPart = title[title.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
        if pathPart == "~" || pathPart.hasPrefix("~/") || pathPart.hasPrefix("/") {
            return pathPart
        }
    }
    if title == "~" || title.hasPrefix("~/") || title.hasPrefix("/") {
        return title
    }
    return nil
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
    @ObservationIgnored private let localNodeIdLock = OSAllocatedUnfairLock<String>(initialState: "")
    public nonisolated var threadSafeLocalNodeId: String {
        localNodeIdLock.withLock { $0 }
    }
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
    public var onNodeReconnected: ((String) -> Void)?

    /// Tracks collapsed machines in sidebar (expanded by default).
    private var collapsedMachines: Set<String> = []
    /// Tracks collapsed multi-window directory groups in sidebar (expanded by default).
    private var collapsedDirectories: Set<String> = []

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
            let nid = core.nodeId()
            self.localNodeId = nid
            self.localNodeIdLock.withLock { $0 = nid }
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
        let previousNodes = self.nodes
        if self.localNodeId != snap.localNodeId {
            self.localNodeId = snap.localNodeId
            self.localNodeIdLock.withLock { $0 = snap.localNodeId }
        }
        if self.relayConnected != snap.relayConnected { self.relayConnected = snap.relayConnected }
        if self.relayCarrier != snap.relayCarrier { self.relayCarrier = snap.relayCarrier }
        if self.nodes != snap.nodes { self.nodes = snap.nodes }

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
        } else if autoSelectFirstWindow, let first = flatOrderedWindows().first {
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

    public func isDirectoryExpanded(_ groupId: String) -> Bool {
        !collapsedDirectories.contains(groupId)
    }

    public func toggleDirectoryExpanded(_ groupId: String) {
        if collapsedDirectories.contains(groupId) {
            collapsedDirectories.remove(groupId)
        } else {
            collapsedDirectories.insert(groupId)
        }
    }

    /// Sidebar directory-grouped entries for a node (1 window in dir -> flat single row;
    /// 2+ windows in same dir -> collapsible directory level).
    public func sidebarDirectoryEntries(
        for node: CoreNodeInfo,
        filteredWindows: [CoreWindowInfo]? = nil
    ) -> [SidebarDirectoryEntry] {
        let wins = filteredWindows ?? orderedWindows(for: node)
        return buildSidebarDirectoryEntries(nodeId: node.nodeId, orderedWindows: wins)
    }

    /// Single source of truth for machine ordering across Settings:
    /// Local Mac first, then explicit `nyaterminal.order` label, then display name.
    public func orderedNodes() -> [CoreNodeInfo] {
        canonicalOrderedNodes(nodes)
    }

    /// Host machines capable of running persistent terminal windows (excludes client-only devices
    /// such as iPhones/iPads from the terminal sidebar and Quick Switcher).
    public func orderedHostNodes() -> [CoreNodeInfo] {
        canonicalOrderedNodes(nodes.filter { $0.isHost || $0.nodeId == "local" })
    }

    /// Single source of truth for window ordering under a machine:
    /// pinned first, then `nyaterminal.order`, then creation timestamp.
    public func orderedWindows(for node: CoreNodeInfo) -> [CoreWindowInfo] {
        canonicalOrderedWindows(for: node)
    }

    public func flatOrderedWindows() -> [WindowSelection] {
        orderedHostNodes().flatMap { node in
            sidebarOrderedWindows(for: node).map {
                WindowSelection(nodeId: node.nodeId, windowId: $0.windowId)
            }
        }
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
        guard let sel = selection else { return orderedHostNodes().first(where: { $0.connected }) }
        return nodes.first(where: { $0.nodeId == sel.nodeId })
    }

    public func selectedWindow() -> CoreWindowInfo? {
        guard let sel = selection else { return nil }
        return nodes
            .first(where: { $0.nodeId == sel.nodeId })?
            .windows.first(where: { $0.windowId == sel.windowId })
    }

    /// Resolves `(nodeId, cwd)` for creating a new window in the currently active window's directory (`⌘T`).
    public func currentDirectoryWindowTarget() -> (nodeId: String, cwd: String?)? {
        if let win = selectedWindow(),
           let node = nodes.first(where: { $0.nodeId == win.nodeId }),
           node.connected {
            let cwd = normalizedDirectoryKey(for: win)
            return (node.nodeId, cwd)
        }
        if let fallback = selectedNode(), fallback.connected {
            return (fallback.nodeId, nil)
        }
        if let firstConnected = orderedHostNodes().first(where: { $0.connected }) {
            return (firstConnected.nodeId, nil)
        }
        return nil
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

    public func createWindow(
        on nodeId: String,
        group: String? = nil,
        cwd: String? = nil,
        cols: UInt16 = 100,
        rows: UInt16 = 30
    ) async throws -> CoreWindowInfo {
        guard let client else { throw NSError(domain: "NyaCore", code: 1) }
        var labels: [String: String] = [:]
        if let g = group?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty {
            labels[LabelKey.group] = g
        }
        let box = UncheckedSendableBox(value: client)
        let labelsCopy = labels
        let safeCols = max(cols, 10)
        let safeRows = max(rows, 4)
        let winBox: UncheckedSendableBox<CoreWindowInfo> = try await runFFIThrowing {
            UncheckedSendableBox(value: try box.value.createWindow(
                nodeId: nodeId,
                cols: safeCols,
                rows: safeRows,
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
        // Optimistically clear `unread` and transition `done` -> `idle` immediately on MainActor
        // so switching to a finished window makes the green done indicator disappear with zero lag.
        if let nIdx = nodes.firstIndex(where: { $0.nodeId == nodeId }),
           let wIdx = nodes[nIdx].windows.firstIndex(where: { $0.windowId == windowId }) {
            let cur = nodes[nIdx].windows[wIdx].agent
            if cur.unread || cur.status == "done" {
                let nextStatus = (cur.status == "done") ? "idle" : cur.status
                let nextSummary = (cur.status == "done") ? cur.title : cur.summary
                nodes[nIdx].windows[wIdx].agent = CoreAgentInfo(
                    status: nextStatus,
                    agentName: cur.agentName,
                    title: cur.title,
                    summary: nextSummary,
                    updatedAt: cur.updatedAt,
                    unread: false,
                    blockedKind: cur.blockedKind,
                    progress: cur.progress
                )
            }
        }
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

            // If an existing local daemon is alive on the Unix socket and differs in version
            // from the bundled `nyaterminald`, automatically trigger a zero-downtime `execve`
            // hot upgrade so all live local terminal windows are preserved.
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
                        githubRepo: repoOpt,
                        downloadBaseUrl: baseOpt,
                        mirror: mirror,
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

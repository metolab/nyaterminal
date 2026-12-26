import Foundation

public enum LabelKey {
    public static let name = "nyaterminal.name"
    public static let group = "nyaterminal.group"
    public static let order = "nyaterminal.order"
    public static let dirOrder = "nyaterminal.dir_order"
    public static let color = "nyaterminal.color"
    public static let pinned = "nyaterminal.pinned"
    public static let gitBranch = "nyaterminal.git_branch"
    public static let agentTitle = "nyaterminal.agent_title"
}

extension Error {
    /// Human-readable error message unwrapping UniFFI `CoreError.Message(let msg)` cleanly
    /// instead of displaying raw Swift enum diagnostics like `NyaCore.CoreError error 0`.
    public var nyaDisplayMessage: String {
        if let coreErr = self as? CoreError {
            switch coreErr {
            case .Message(let message):
                return message
            }
        }
        return localizedDescription
    }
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

/// Conversation title (OSC 7501 `title`) if available, otherwise the raw terminal title.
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
    let rawTitle = window.title.trimmingCharacters(in: .whitespacesAndNewlines)
    if !rawTitle.isEmpty {
        return rawTitle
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

private let knownAgentForegroundBins: [String] = [
    "claude",
    "codex",
    "cursor-agent",
    "aider",
    "opencode",
    "gemini",
    "goose",
    "pi",
    "agy",
    "antigravity",
]

private let knownInterpreterForegroundBins: Set<String> = [
    "node", "nodejs", "bun", "deno", "python", "python3", "uv", "npx", "tsx", "env",
]

private func isKnownAgentForegroundProcess(_ procCmdline: String?) -> Bool {
    guard let raw = procCmdline?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
        return false
    }
    let tokens = raw.split(whereSeparator: \.isWhitespace).map(String.init)
    guard let first = tokens.first else { return false }
    let bin = URL(fileURLWithPath: first).lastPathComponent.lowercased()

    if bin == "cursor" {
        if let sub = tokens.dropFirst().first(where: { !$0.hasPrefix("-") }),
           sub.lowercased() == "agent" {
            return true
        }
    }

    let isInterpreter = knownInterpreterForegroundBins.contains(bin)
    var candidates: [String] = [bin]
    if isInterpreter || bin == "agent" {
        for tok in tokens.dropFirst().filter({ !$0.hasPrefix("-") }).prefix(3) {
            let comps = URL(fileURLWithPath: tok).pathComponents.map { $0.lowercased() }
            if comps.contains(where: { $0 == "cursor-agent" || $0.hasPrefix("cursor-agent-") }) {
                return true
            }
            if isInterpreter {
                candidates.append(URL(fileURLWithPath: tok).lastPathComponent.lowercased())
            }
        }
    }

    for cand in candidates {
        for needle in knownAgentForegroundBins {
            if cand == needle || cand.hasPrefix("\(needle)-") || cand.hasSuffix("-\(needle)") {
                return true
            }
        }
    }
    return false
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
    if isKnownAgentForegroundProcess(window.foregroundProcess) {
        return true
    }
    return false
}

/// Computes the exact lines and dot state to render for a window row in the sidebar.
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

/// Groups an already-ordered list of windows on a node by directory.
public func buildSidebarDirectoryEntries(
    nodeId: String,
    orderedWindows: [CoreWindowInfo]
) -> [SidebarDirectoryEntry] {
    struct Slot {
        let key: String?
        let defaultIndex: Int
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
                slots.append(Slot(key: key, defaultIndex: slots.count, windows: [win]))
            }
        } else {
            slots.append(Slot(key: nil, defaultIndex: slots.count, windows: [win]))
        }
    }

    let sortedSlots = slots.sorted { a, b in
        let ra = a.windows.map(effectiveDirOrderRank(for:)).min() ?? .unset
        let rb = b.windows.map(effectiveDirOrderRank(for:)).min() ?? .unset
        if ra != rb { return ra < rb }
        return a.defaultIndex < b.defaultIndex
    }

    return sortedSlots.compactMap { slot in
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
        let oa = OrderRankKey(a.labels[LabelKey.order])
        let ob = OrderRankKey(b.labels[LabelKey.order])
        if oa != ob { return oa < ob }
        let cmp = a.displayName.localizedCaseInsensitiveCompare(b.displayName)
        if cmp != .orderedSame { return cmp == .orderedAscending }
        return a.nodeId < b.nodeId
    }
}

/// Canonical window ordering under a machine (explicit `nyaterminal.order`, then pinned, then creation time).
public func canonicalOrderedWindows(for node: CoreNodeInfo) -> [CoreWindowInfo] {
    node.windows.sorted { a, b in
        let oa = OrderRankKey(a.labels[LabelKey.order])
        let ob = OrderRankKey(b.labels[LabelKey.order])
        if oa != ob { return oa < ob }
        let pa = (a.labels[LabelKey.pinned] == "true") ? 0 : 1
        let pb = (b.labels[LabelKey.pinned] == "true") ? 0 : 1
        if pa != pb { return pa < pb }
        if a.createdAt != b.createdAt { return a.createdAt < b.createdAt }
        return a.windowId < b.windowId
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

/// Resolves which window to select after `closed` is removed.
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
        if idx > 0 {
            for i in stride(from: idx - 1, through: 0, by: -1) {
                if surviving.contains(list[i]) {
                    return list[i]
                }
            }
        }
        if idx + 1 < list.count {
            for i in (idx + 1)..<list.count {
                if surviving.contains(list[i]) {
                    return list[i]
                }
            }
        }
        return nil
    }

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

        let sameMachineSels = prevNodeWins.map {
            WindowSelection(nodeId: prevNode.nodeId, windowId: $0.windowId)
        }
        if let hit = pickPreviousOrNext(in: sameMachineSels) {
            return hit
        }
    }

    let prevFlat: [WindowSelection] = canonicalOrderedNodes(previousNodes).flatMap { node in
        sidebarOrderedWindows(for: node).map {
            WindowSelection(nodeId: node.nodeId, windowId: $0.windowId)
        }
    }
    if let hit = pickPreviousOrNext(in: prevFlat) {
        return hit
    }

    return canonicalOrderedNodes(nextNodes)
        .flatMap { node in
            sidebarOrderedWindows(for: node).map {
                WindowSelection(nodeId: node.nodeId, windowId: $0.windowId)
            }
        }
        .first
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

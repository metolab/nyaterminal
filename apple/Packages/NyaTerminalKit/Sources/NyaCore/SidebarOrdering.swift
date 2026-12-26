import Foundation

/// Strict weak-ordering key parsed from an optional `nyaterminal.order` or `nyaterminal.dir_order` rank.
/// - `.numeric`: finite numbers (e.g. `"-10000"`, `"10000"`, `"15000"`, `"1.5"`) sort numerically first.
/// - `.lexical`: non-empty non-numeric legacy strings sort lexicographically after numbers.
/// - `.unset`: nil/empty sorts last so newly created hosts/windows appear after explicitly ordered items.
public enum OrderRankKey: Comparable, Hashable, Sendable {
    case numeric(Double, raw: String)
    case lexical(String)
    case unset

    public init(_ raw: String?) {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            self = .unset
            return
        }
        if let value = Double(trimmed), value.isFinite {
            self = .numeric(value, raw: trimmed)
        } else {
            self = .lexical(trimmed)
        }
    }

    public var rawRankString: String? {
        switch self {
        case let .numeric(_, raw): return raw
        case let .lexical(raw): return raw
        case .unset: return nil
        }
    }

    public var int64Value: Int64? {
        guard case let .numeric(_, raw) = self else { return nil }
        return Int64(raw)
    }

    public static func < (lhs: OrderRankKey, rhs: OrderRankKey) -> Bool {
        switch (lhs, rhs) {
        case let (.numeric(a, ra), .numeric(b, rb)):
            // Strict total order on `(Double, isNonInt64, Int64, raw)`:
            // Since Double(Int64) is monotonically non-decreasing, comparing `a != b` first and
            // partitioning exact Int64 ranks before non-Int64 floats within equal-Double buckets
            // guarantees strict weak ordering (no 3-cycles near Int64.min / Int64.max).
            if a != b { return a < b }
            switch (Int64(ra), Int64(rb)) {
            case let (.some(ia), .some(ib)) where ia != ib:
                return ia < ib
            case (.some, nil):
                return true
            case (nil, .some):
                return false
            default:
                return ra < rb
            }
        case (.numeric, .lexical), (.numeric, .unset), (.lexical, .unset):
            return true
        case let (.lexical(a), .lexical(b)):
            return a < b
        default:
            return false
        }
    }
}

/// Deterministic 64-bit FNV-1a hex digest over UTF-8 bytes (stable across platforms and launches).
public func fnv1a64Hex(_ input: String) -> String {
    var hash: UInt64 = 0xcbf29ce484222325
    for byte in input.utf8 {
        hash ^= UInt64(byte)
        hash = hash &* 0x100000001b3
    }
    return String(format: "%016llx", hash)
}

/// Scope token binding a `nyaterminal.dir_order` value to a specific normalized directory path
/// (or to the window itself when `cwd` is unknown). If a shell `cd`s to another directory,
/// the mismatched scope token causes the stale `dir_order` to be ignored cleanly.
public func stableDirectoryScopeToken(for window: CoreWindowInfo) -> String {
    if let dirKey = normalizedDirectoryKey(for: window) {
        return stableDirectoryScopeToken(forNormalizedDirectoryPath: dirKey)
    }
    return "w:\(window.windowId)"
}

public func stableDirectoryScopeToken(forNormalizedDirectoryPath normalizedPath: String) -> String {
    "d:\(fnv1a64Hex(normalizedPath))"
}

public func encodeDirOrderLabel(rank: String, scopeToken: String) -> String {
    "\(rank)@\(scopeToken)"
}

/// Extracts the rank portion of `nyaterminal.dir_order` if and only if its scope token matches
/// `expectedScopeToken` (or if the label has no `@scope` suffix).
public func parseDirOrderRankString(from raw: String?, expectedScopeToken: String) -> String? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmed.isEmpty else {
        return nil
    }
    if let atIdx = trimmed.firstIndex(of: "@") {
        let rankPart = String(trimmed[..<atIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        let tokenPart = String(trimmed[trimmed.index(after: atIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rankPart.isEmpty, tokenPart == expectedScopeToken else { return nil }
        return rankPart
    }
    return trimmed
}

/// Effective Level-2 (`nyaterminal.dir_order`) rank key for a window in its current directory.
public func effectiveDirOrderRank(for window: CoreWindowInfo) -> OrderRankKey {
    let token = stableDirectoryScopeToken(for: window)
    let rankStr = parseDirOrderRankString(from: window.labels[LabelKey.dirOrder], expectedScopeToken: token)
    return OrderRankKey(rankStr)
}

/// Identifies a draggable item in the macOS / iOS sidebar and encodes its allowed sort scope:
/// - `.host`: reordered among all hosts
/// - `.hostEntry`: folder or standalone session reordered strictly within its parent host
/// - `.directoryWindow`: session inside a folder reordered strictly within that exact folder
public enum SidebarDragItem: Equatable, Hashable, Sendable {
    case host(nodeId: String)
    case hostEntry(nodeId: String, entryId: String)
    case directoryWindow(nodeId: String, directoryPath: String, windowId: String)
}

/// Pure, platform-agnostic planner for minimal-patch multi-device sidebar reordering.
public enum SidebarOrderPlanner {
    public static let rankStep: Int64 = 10_000

    /// Converts an "insert before slot `insertBefore` (in `0...count`)" drop position into
    /// the item's final 0-based index (in `0..<count`) after moving from `sourceIndex`.
    public static func finalIndex(movingFrom sourceIndex: Int, insertBefore: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let clampedInsert = min(max(insertBefore, 0), count)
        let adjusted = clampedInsert > sourceIndex ? clampedInsert - 1 : clampedInsert
        return min(max(adjusted, 0), count - 1)
    }

    /// Computes minimal rank string updates (`id -> newRankString`) to move `movingId` to `toFinalIndex`.
    /// Uses 1-item midpoint/offset updates whenever all non-moving siblings already have strictly
    /// increasing `Int64` ranks with sufficient gap; otherwise performs a clean evenly-spaced rebalance.
    public static func computeRankUpdates(
        orderedIds: [String],
        existingRankStrings: [String: String?],
        movingId: String,
        toFinalIndex: Int
    ) -> [String: String] {
        guard orderedIds.count >= 2,
              let fromIndex = orderedIds.firstIndex(of: movingId) else {
            return [:]
        }
        let targetIndex = min(max(toFinalIndex, 0), orderedIds.count - 1)
        if targetIndex == fromIndex {
            return [:]
        }

        var reordered = orderedIds
        reordered.remove(at: fromIndex)
        reordered.insert(movingId, at: targetIndex)

        // Check if every non-moving sibling already has strictly increasing integer ranks.
        var nonMovingStrictlyIncreasing = true
        var lastInt: Int64? = nil
        var parsedInts: [String: Int64] = [:]
        for id in reordered where id != movingId {
            guard let raw = existingRankStrings[id] ?? nil,
                  let trimmed = Optional(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let val = Int64(trimmed) else {
                nonMovingStrictlyIncreasing = false
                break
            }
            if let prev = lastInt, val <= prev {
                nonMovingStrictlyIncreasing = false
                break
            }
            parsedInts[id] = val
            lastInt = val
        }

        if nonMovingStrictlyIncreasing {
            let prevRank: Int64? = targetIndex > 0 ? parsedInts[reordered[targetIndex - 1]] : nil
            let nextRank: Int64? = targetIndex + 1 < reordered.count ? parsedInts[reordered[targetIndex + 1]] : nil

            if prevRank == nil, let next = nextRank, next > Int64.min + rankStep {
                return [movingId: String(next - rankStep)]
            }
            if let prev = prevRank, nextRank == nil, prev < Int64.max - rankStep {
                return [movingId: String(prev + rankStep)]
            }
            if let prev = prevRank, let next = nextRank, prev < next {
                // Overflow-free unsigned distance across the entire Int64.min...Int64.max range
                // (avoids Swift signed subtraction trap when prev < 0 and next > 0).
                let dist = UInt64(bitPattern: next &- prev)
                if dist >= 2 {
                    let mid = Int64(bitPattern: UInt64(bitPattern: prev) &+ (dist / 2))
                    return [movingId: String(mid)]
                }
            }
        }

        // Clean full rebalance with `rankStep` spacing; emit only changed entries.
        var updates: [String: String] = [:]
        for (idx, id) in reordered.enumerated() {
            let targetRank = String(Int64(idx + 1) * rankStep)
            let existing = (existingRankStrings[id] ?? nil)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if existing != targetRank {
                updates[id] = targetRank
            }
        }
        return updates
    }

    /// Plans Level-1 host order patches (`nodeId -> nyaterminal.order`).
    public static func planHostReorder(
        nodes: [CoreNodeInfo],
        movingNodeId: String,
        toFinalIndex: Int
    ) -> [String: String] {
        let hosts = canonicalOrderedNodes(nodes.filter { $0.isHost })
        let ids = hosts.map(\.nodeId)
        let ranks = Dictionary(uniqueKeysWithValues: hosts.map { ($0.nodeId, $0.labels[LabelKey.order]) })
        return computeRankUpdates(
            orderedIds: ids,
            existingRankStrings: ranks,
            movingId: movingNodeId,
            toFinalIndex: toFinalIndex
        )
    }

    /// Plans Level-2 top-level entry (folder / standalone session) order patches strictly within `node`.
    /// Returns `(windowId, encodedDirOrder)` pairs to write to `LabelKey.dirOrder`.
    public static func planHostEntryReorder(
        node: CoreNodeInfo,
        movingEntryId: String,
        toFinalIndex: Int
    ) -> [(windowId: String, dirOrder: String)] {
        let entries = buildSidebarDirectoryEntries(
            nodeId: node.nodeId,
            orderedWindows: canonicalOrderedWindows(for: node)
        )
        let ids = entries.map(\.id)
        var existingRanks: [String: String?] = [:]
        var scopeByEntryId: [String: String] = [:]
        var windowsByEntryId: [String: [CoreWindowInfo]] = [:]

        for entry in entries {
            let wins: [CoreWindowInfo]
            let token: String
            switch entry {
            case .single(let w):
                wins = [w]
                token = stableDirectoryScopeToken(for: w)
            case .directoryGroup(_, let path, _, let groupWins):
                wins = groupWins
                token = stableDirectoryScopeToken(forNormalizedDirectoryPath: path)
            }
            windowsByEntryId[entry.id] = wins
            scopeByEntryId[entry.id] = token
            let bestKey = wins.map(effectiveDirOrderRank(for:)).min() ?? .unset
            existingRanks[entry.id] = bestKey.rawRankString
        }

        let rankUpdates = computeRankUpdates(
            orderedIds: ids,
            existingRankStrings: existingRanks,
            movingId: movingEntryId,
            toFinalIndex: toFinalIndex
        )
        guard !rankUpdates.isEmpty else { return [] }

        var patches: [(windowId: String, dirOrder: String)] = []
        for entry in entries {
            guard let token = scopeByEntryId[entry.id],
                  let wins = windowsByEntryId[entry.id] else { continue }
            guard let finalRank = rankUpdates[entry.id] ?? existingRanks[entry.id] ?? nil else { continue }
            let encoded = encodeDirOrderLabel(rank: finalRank, scopeToken: token)
            for w in wins {
                if w.labels[LabelKey.dirOrder] != encoded {
                    patches.append((windowId: w.windowId, dirOrder: encoded))
                }
            }
        }
        return patches
    }

    /// Plans Level-3 session order patches strictly within a single directory group on `node`.
    /// Rejects moves if `movingWindowId` does not belong to `directoryPath`.
    public static func planDirectoryWindowReorder(
        node: CoreNodeInfo,
        directoryPath: String,
        movingWindowId: String,
        toFinalIndex: Int
    ) -> [(windowId: String, order: String)] {
        let entries = buildSidebarDirectoryEntries(
            nodeId: node.nodeId,
            orderedWindows: canonicalOrderedWindows(for: node)
        )
        guard let groupWins: [CoreWindowInfo] = entries.compactMap({ entry in
            if case .directoryGroup(_, let path, _, let wins) = entry, path == directoryPath {
                return wins
            }
            return nil
        }).first else {
            return []
        }
        guard groupWins.contains(where: { $0.windowId == movingWindowId }) else {
            return []
        }
        let ids = groupWins.map(\.windowId)
        let ranks = Dictionary(uniqueKeysWithValues: groupWins.map { ($0.windowId, $0.labels[LabelKey.order]) })
        let updates = computeRankUpdates(
            orderedIds: ids,
            existingRankStrings: ranks,
            movingId: movingWindowId,
            toFinalIndex: toFinalIndex
        )
        return groupWins.compactMap { win in
            updates[win.windowId].map { (windowId: win.windowId, order: $0) }
        }
    }

    /// Resolves `nyaterminal.dir_order` to inherit when creating a new window inside an already-ordered directory.
    public static func inheritedDirOrderLabel(for node: CoreNodeInfo, cwd: String?) -> String? {
        guard let raw = cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let norm: String = {
            if raw == "/" || raw == "~" { return raw }
            var s = raw
            while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
            return s
        }()
        let siblings = node.windows.filter { normalizedDirectoryKey(for: $0) == norm }
        guard !siblings.isEmpty else { return nil }
        let best = siblings.map(effectiveDirOrderRank(for:)).min() ?? .unset
        guard let rankStr = best.rawRankString else { return nil }
        return encodeDirOrderLabel(
            rank: rankStr,
            scopeToken: stableDirectoryScopeToken(forNormalizedDirectoryPath: norm)
        )
    }

    /// Computes labels to set when explicitly pinning a window (`pinned = "true"`), ensuring it
    /// promotes to the top of its folder (or host if standalone) even when siblings already carry explicit ranks.
    public static func pinPromotionLabels(for window: CoreWindowInfo, in node: CoreNodeInfo) -> [String: String] {
        var result: [String: String] = [LabelKey.pinned: "true"]
        let entries = buildSidebarDirectoryEntries(
            nodeId: node.nodeId,
            orderedWindows: canonicalOrderedWindows(for: node)
        )

        for entry in entries {
            switch entry {
            case .directoryGroup(_, _, _, let groupWins) where groupWins.contains(where: { $0.windowId == window.windowId }):
                let others = groupWins.filter { $0.windowId != window.windowId }
                let otherMin = others.map { OrderRankKey($0.labels[LabelKey.order]) }.min() ?? .unset
                let currentKey = OrderRankKey(window.labels[LabelKey.order])
                if case let .numeric(minVal, _) = otherMin, !(currentKey < otherMin) {
                    if let promoted = Self.safeDecrementRank(from: minVal) {
                        result[LabelKey.order] = promoted
                    }
                }
                return result

            case .single(let w) where w.windowId == window.windowId:
                let otherMin = entries
                    .filter { $0.id != entry.id }
                    .compactMap { other -> OrderRankKey? in
                        switch other {
                        case .single(let ow): return effectiveDirOrderRank(for: ow)
                        case .directoryGroup(_, _, _, let ows): return ows.map(effectiveDirOrderRank(for:)).min()
                        }
                    }
                    .min() ?? .unset
                let currentKey = effectiveDirOrderRank(for: window)
                if case let .numeric(minVal, _) = otherMin, !(currentKey < otherMin) {
                    if let promoted = Self.safeDecrementRank(from: minVal) {
                        result[LabelKey.dirOrder] = encodeDirOrderLabel(
                            rank: promoted,
                            scopeToken: stableDirectoryScopeToken(for: window)
                        )
                    }
                }
                return result

            default:
                continue
            }
        }
        return result
    }

    /// Safely computes a strictly smaller rank string than `minVal` without trapping on extreme
    /// finite Doubles (`1e30`, `-1e30`, `Int64.min`, etc.).
    private static func safeDecrementRank(from minVal: Double) -> String? {
        guard minVal.isFinite else { return nil }
        let floored = floor(minVal)
        // Stay comfortably within Int64 representable range (IEEE 754 Double loses precision past 2^53).
        let safeMin = Double(Int64.min / 2)
        let safeMax = Double(Int64.max / 2)
        if floored >= safeMin && floored <= safeMax {
            let base = Int64(floored)
            if base > Int64.min + rankStep {
                return String(base - rankStep)
            }
        }
        // Extreme positive Double (e.g. 1e30): rank 0 sorts strictly before it.
        if floored > safeMax {
            return "0"
        }
        // Extreme negative Double: fall back to a strictly smaller Double string if representable.
        let shifted = floored - Double(rankStep)
        if shifted.isFinite && shifted < minVal {
            return String(shifted)
        }
        let scaled = floored * 2.0
        if scaled.isFinite && scaled < minVal {
            return String(scaled)
        }
        return nil
    }
}

/// Platform-agnostic flat tree model & strict scope validator for hierarchical sidebar drag-and-drop.
/// Used directly by iOS `UITableView` drag/drop delegates and verified exhaustively by unit tests.
public struct SidebarFlatLayout: Equatable, Sendable {
    public enum Row: Equatable, Hashable, Sendable {
        case relayBanner
        case hostHeader(nodeId: String)
        case hostUpgradeStatus(nodeId: String)
        case hostEmptyPlaceholder(nodeId: String)
        case singleWindow(nodeId: String, entryId: String, windowId: String)
        case folderHeader(nodeId: String, entryId: String, directoryPath: String)
        case folderWindow(nodeId: String, directoryPath: String, windowId: String)
    }

    public struct Section: Equatable, Sendable {
        public let nodeId: String? // nil for top relay banner section
        public let rows: [Row]

        public init(nodeId: String?, rows: [Row]) {
            self.nodeId = nodeId
            self.rows = rows
        }
    }

    public enum DropResolution: Equatable, Sendable {
        case forbidden
        case moveHost(nodeId: String, toFinalIndex: Int)
        case moveHostEntry(nodeId: String, entryId: String, toFinalIndex: Int)
        case moveDirectoryWindow(nodeId: String, directoryPath: String, windowId: String, toFinalIndex: Int)
    }

    public let hostNodeIds: [String]
    public let sections: [Section]
    public let hostSectionOffset: Int

    public init(
        showRelayBanner: Bool,
        nodes: [CoreNodeInfo],
        isHostExpanded: (String) -> Bool,
        isDirectoryExpanded: (String) -> Bool,
        hasUpgradeMessage: (String) -> Bool
    ) {
        let hosts = canonicalOrderedNodes(nodes.filter { $0.isHost })
        var entriesByNodeId: [String: [SidebarDirectoryEntry]] = [:]
        for node in hosts where isHostExpanded(node.nodeId) {
            let wins = canonicalOrderedWindows(for: node)
            entriesByNodeId[node.nodeId] = buildSidebarDirectoryEntries(nodeId: node.nodeId, orderedWindows: wins)
        }
        self.init(
            showRelayBanner: showRelayBanner,
            orderedHosts: hosts,
            entriesByNodeId: entriesByNodeId,
            isHostExpanded: isHostExpanded,
            isDirectoryExpanded: isDirectoryExpanded,
            hasUpgradeMessage: hasUpgradeMessage
        )
    }

    /// Precomputed initializer eliminating redundant sorting/grouping when callers already built
    /// ordered host lists and directory entries for the current snapshot.
    public init(
        showRelayBanner: Bool,
        orderedHosts: [CoreNodeInfo],
        entriesByNodeId: [String: [SidebarDirectoryEntry]],
        isHostExpanded: (String) -> Bool,
        isDirectoryExpanded: (String) -> Bool,
        hasUpgradeMessage: (String) -> Bool
    ) {
        self.hostNodeIds = orderedHosts.map(\.nodeId)
        var built: [Section] = []
        if showRelayBanner {
            built.append(Section(nodeId: nil, rows: [.relayBanner]))
            self.hostSectionOffset = 1
        } else {
            self.hostSectionOffset = 0
        }

        for node in orderedHosts {
            var rows: [Row] = [.hostHeader(nodeId: node.nodeId)]
            if hasUpgradeMessage(node.nodeId) {
                rows.append(.hostUpgradeStatus(nodeId: node.nodeId))
            }
            if isHostExpanded(node.nodeId) {
                let entries = entriesByNodeId[node.nodeId] ?? []
                if entries.isEmpty {
                    rows.append(.hostEmptyPlaceholder(nodeId: node.nodeId))
                } else {
                    for entry in entries {
                        switch entry {
                        case .single(let win):
                            rows.append(.singleWindow(nodeId: node.nodeId, entryId: entry.id, windowId: win.windowId))
                        case .directoryGroup(let groupId, let dirPath, _, let groupWins):
                            rows.append(.folderHeader(nodeId: node.nodeId, entryId: groupId, directoryPath: dirPath))
                            if isDirectoryExpanded(groupId) {
                                for win in groupWins {
                                    rows.append(.folderWindow(nodeId: node.nodeId, directoryPath: dirPath, windowId: win.windowId))
                                }
                            }
                        }
                    }
                }
            }
            built.append(Section(nodeId: node.nodeId, rows: rows))
        }
        self.sections = built
    }

    /// Returns the draggable item for a row, enforcing that hosts need 2+ hosts, host entries need
    /// a connected host with 2+ entries, and directory windows need a connected host with 2+ siblings.
    public func dragItem(
        atSection section: Int,
        row: Int,
        connectedNodeIds: Set<String>
    ) -> SidebarDragItem? {
        guard sections.indices.contains(section),
              sections[section].rows.indices.contains(row) else { return nil }
        switch sections[section].rows[row] {
        case .hostHeader(let nodeId):
            return hostNodeIds.count >= 2 ? .host(nodeId: nodeId) : nil
        case .singleWindow(let nodeId, let entryId, _):
            guard connectedNodeIds.contains(nodeId) else { return nil }
            return topLevelEntries(inSection: section).count >= 2
                ? .hostEntry(nodeId: nodeId, entryId: entryId)
                : nil
        case .folderHeader(let nodeId, let entryId, _):
            guard connectedNodeIds.contains(nodeId) else { return nil }
            return topLevelEntries(inSection: section).count >= 2
                ? .hostEntry(nodeId: nodeId, entryId: entryId)
                : nil
        case .folderWindow(let nodeId, let dirPath, let windowId):
            guard connectedNodeIds.contains(nodeId) else { return nil }
            return folderWindowRows(inSection: section, directoryPath: dirPath).count >= 2
                ? .directoryWindow(nodeId: nodeId, directoryPath: dirPath, windowId: windowId)
                : nil
        case .relayBanner, .hostUpgradeStatus, .hostEmptyPlaceholder:
            return nil
        }
    }

    /// Validates and resolves a `UITableView` `.move` drop of `item` at `(section, row)`
    /// (or `nil` when dropped past the very end of the table).
    /// Accounts for UIKit's exact same-section vs cross-section `destinationIndexPath` semantics and
    /// strictly enforces:
    /// - Hosts can only drop at Host boundaries.
    /// - Folders / Standalone Sessions can only drop at top-level entry boundaries inside their own Host.
    /// - Grouped Sessions can only drop within their exact parent Folder.
    public func resolveDrop(
        of item: SidebarDragItem,
        atSection targetSection: Int?,
        row targetRow: Int?
    ) -> DropResolution {
        switch item {
        case .host(let nodeId):
            guard let sourceHostIdx = hostNodeIds.firstIndex(of: nodeId),
                  hostNodeIds.count >= 2 else {
                return .forbidden
            }
            guard let sec = targetSection, let r = targetRow else {
                return .moveHost(nodeId: nodeId, toFinalIndex: hostNodeIds.count - 1)
            }
            guard sec >= hostSectionOffset, sec < sections.count else {
                return .forbidden
            }
            let targetHostIdx = sec - hostSectionOffset
            let rowCount = sections[sec].rows.count
            if targetHostIdx == sourceHostIdx {
                return r == 0 ? .moveHost(nodeId: nodeId, toFinalIndex: sourceHostIdx) : .forbidden
            }
            let insertBeforeHost: Int
            if r == 0 {
                insertBeforeHost = targetHostIdx
            } else if r >= rowCount {
                insertBeforeHost = targetHostIdx + 1
            } else {
                return .forbidden
            }
            let finalIdx = SidebarOrderPlanner.finalIndex(
                movingFrom: sourceHostIdx,
                insertBefore: insertBeforeHost,
                count: hostNodeIds.count
            )
            return .moveHost(nodeId: nodeId, toFinalIndex: finalIdx)

        case .hostEntry(let nodeId, let entryId):
            guard let sec = targetSection, let r = targetRow,
                  sections.indices.contains(sec),
                  sections[sec].nodeId == nodeId else {
                return .forbidden
            }
            let entries = topLevelEntryRanges(inSection: sec)
            guard entries.count >= 2,
                  let sourceIdx = entries.firstIndex(where: { $0.entryId == entryId }) else {
                return .forbidden
            }
            let rowCount = sections[sec].rows.count
            // Same-section UITableView `.move`:
            // - Moving upward (`j < sourceIdx`): gap before entry `j` is at `entries[j].startRow`.
            // - Staying on self (`j == sourceIdx`): `entries[sourceIdx].startRow`.
            // - Moving downward (`j > sourceIdx`): after removing `sourceRow`, the gap immediately
            //   after entry `j` is at `entries[j].endRow` (and also `rowCount` for the final entry).
            for (j, info) in entries.enumerated() {
                if j < sourceIdx && r == info.startRow {
                    return .moveHostEntry(nodeId: nodeId, entryId: entryId, toFinalIndex: j)
                }
                if j == sourceIdx && r == info.startRow {
                    return .moveHostEntry(nodeId: nodeId, entryId: entryId, toFinalIndex: sourceIdx)
                }
                if j > sourceIdx && (r == info.endRow || (j == entries.count - 1 && r == rowCount)) {
                    return .moveHostEntry(nodeId: nodeId, entryId: entryId, toFinalIndex: j)
                }
            }
            return .forbidden

        case .directoryWindow(let nodeId, let dirPath, let windowId):
            guard let sec = targetSection, let r = targetRow,
                  sections.indices.contains(sec),
                  sections[sec].nodeId == nodeId else {
                return .forbidden
            }
            let winRows = folderWindowRows(inSection: sec, directoryPath: dirPath)
            guard winRows.count >= 2,
                  winRows.contains(where: { $0.windowId == windowId }),
                  let firstRow = winRows.first?.row,
                  let lastRow = winRows.last?.row else {
                return .forbidden
            }
            let rowCount = sections[sec].rows.count
            // Same-section UITableView `.move`: `r` is the final row in `firstRow...lastRow`
            // (also accept `rowCount` when this folder is at the very end of the section).
            let clampedRow: Int
            if r >= firstRow && r <= lastRow {
                clampedRow = r
            } else if lastRow == rowCount - 1 && r == rowCount {
                clampedRow = lastRow
            } else {
                return .forbidden
            }
            return .moveDirectoryWindow(
                nodeId: nodeId,
                directoryPath: dirPath,
                windowId: windowId,
                toFinalIndex: clampedRow - firstRow
            )
        }
    }

    private func topLevelEntries(inSection section: Int) -> [(entryId: String, row: Int)] {
        topLevelEntryRanges(inSection: section).map { ($0.entryId, $0.startRow) }
    }

    private func topLevelEntryRanges(inSection section: Int) -> [(entryId: String, startRow: Int, endRow: Int)] {
        guard sections.indices.contains(section) else { return [] }
        let rows = sections[section].rows
        var out: [(entryId: String, startRow: Int, endRow: Int)] = []
        var i = 0
        while i < rows.count {
            switch rows[i] {
            case .singleWindow(_, let entryId, _):
                out.append((entryId: entryId, startRow: i, endRow: i))
                i += 1
            case .folderHeader(_, let entryId, let dirPath):
                let start = i
                var end = i
                var j = i + 1
                while j < rows.count {
                    if case .folderWindow(_, let p, _) = rows[j], p == dirPath {
                        end = j
                        j += 1
                    } else {
                        break
                    }
                }
                out.append((entryId: entryId, startRow: start, endRow: end))
                i = end + 1
            default:
                i += 1
            }
        }
        return out
    }

    private func folderWindowRows(inSection section: Int, directoryPath: String) -> [(windowId: String, row: Int)] {
        guard sections.indices.contains(section) else { return [] }
        var out: [(String, Int)] = []
        for (idx, r) in sections[section].rows.enumerated() {
            if case .folderWindow(_, let path, let winId) = r, path == directoryPath {
                out.append((winId, idx))
            }
        }
        return out
    }
}

/// Pure geometric slot calculator used by macOS long-press drag reordering to resolve pointer Y
/// against an ordered list of sibling block frames within the active scope.
public struct SidebarGeometrySlot: Equatable, Sendable {
    public let id: String
    public let minY: Double
    public let maxY: Double

    public var midY: Double { (minY + maxY) * 0.5 }

    public init(id: String, minY: Double, maxY: Double) {
        self.id = id
        self.minY = minY
        self.maxY = maxY
    }
}

public struct SidebarGeometryTarget: Equatable, Sendable {
    public let insertBefore: Int
    public let finalIndex: Int
    public let indicatorY: Double
    public let isNoOp: Bool

    public init(insertBefore: Int, finalIndex: Int, indicatorY: Double, isNoOp: Bool) {
        self.insertBefore = insertBefore
        self.finalIndex = finalIndex
        self.indicatorY = indicatorY
        self.isNoOp = isNoOp
    }
}

public enum SidebarDropMath {
    /// Resolves `pointerY` strictly within `slots` (all siblings in the active drag scope).
    /// Any `pointerY` above the scope clamps to `insertBefore = 0`; below clamps to `slots.count`.
    public static func resolveTarget(
        movingId: String,
        pointerY: Double,
        slots: [SidebarGeometrySlot]
    ) -> SidebarGeometryTarget? {
        guard slots.count >= 2,
              let sourceIndex = slots.firstIndex(where: { $0.id == movingId }) else {
            return nil
        }

        var insertBefore = slots.count
        for (idx, slot) in slots.enumerated() {
            if pointerY < slot.midY {
                insertBefore = idx
                break
            }
        }

        let indicatorY: Double
        if insertBefore == 0 {
            indicatorY = slots[0].minY - 1.0
        } else if insertBefore >= slots.count {
            indicatorY = slots[slots.count - 1].maxY + 1.0
        } else {
            indicatorY = (slots[insertBefore - 1].maxY + slots[insertBefore].minY) * 0.5
        }

        let finalIdx = SidebarOrderPlanner.finalIndex(
            movingFrom: sourceIndex,
            insertBefore: insertBefore,
            count: slots.count
        )
        return SidebarGeometryTarget(
            insertBefore: insertBefore,
            finalIndex: finalIdx,
            indicatorY: indicatorY,
            isNoOp: finalIdx == sourceIndex
        )
    }
}

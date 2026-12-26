import Foundation
import NyaCore
import Observation
import os

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

public enum FileSortKey: String, CaseIterable, Sendable {
    case name
    case modified
    case size
}

public struct FileSort: Equatable, Sendable {
    public var key: FileSortKey = .name
    public var ascending: Bool = true

    public init(key: FileSortKey = .name, ascending: Bool = true) {
        self.key = key
        self.ascending = ascending
    }
}

public struct FileBreadcrumb: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let path: String

    public init(id: String, title: String, path: String) {
        self.id = id
        self.title = title
        self.path = path
    }
}

/// Precomputed, display-ready file entry.
/// All display strings (`sizeText`, `modifiedText`, `kindText`, `permissionsText`) and `category`
/// are computed ONCE off the main thread when a directory loads, making `NSTableView` cell binding `O(1)`.
public struct FileRowItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let lowercaseName: String
    public let path: String
    public let iconKind: FileIconKind
    public let category: FileCategory
    public let size: UInt64
    public let modifiedUnix: Int64
    public let modified: Date?
    public let mode: UInt32
    public let symlinkTarget: String?

    public let sizeText: String
    public let modifiedText: String
    public let kindText: String
    public let permissionsText: String

    public var isDirectory: Bool { iconKind == .folder }

    public init(entry: CoreFileEntry, referenceNow: Date = Date()) {
        let iconKind = FileIconKind(coreKind: entry.kind)
        let isDir = iconKind == .folder
        let modDate = entry.modifiedUnix > 0
            ? Date(timeIntervalSince1970: TimeInterval(entry.modifiedUnix))
            : nil

        self.id = entry.path
        self.name = entry.name
        self.lowercaseName = entry.name.lowercased()
        self.path = entry.path
        self.iconKind = iconKind
        self.category = FileClassification.classify(name: entry.name, isDirectory: isDir)
        self.size = entry.size
        self.modifiedUnix = entry.modifiedUnix
        self.modified = modDate
        self.mode = entry.mode
        self.symlinkTarget = entry.symlinkTarget

        self.sizeText = FileMetadataFormatter.formatSize(entry.size, isDirectory: isDir)
        self.modifiedText = FileMetadataFormatter.formatCompactDate(modDate, referenceNow: referenceNow)
        self.kindText = FileTypes.kindText(of: entry.name, kind: iconKind)
        self.permissionsText = FileTypes.formatPermissions(entry.mode, kind: iconKind)
    }

    public func transferRef(nodeId: String) -> FileTransferRef {
        FileTransferRef(
            nodeId: nodeId,
            path: path,
            name: name,
            isDirectory: isDirectory,
            size: size,
            modifiedUnix: modifiedUnix
        )
    }
}

/// In-memory LRU directory cache supporting stale-while-revalidate instant navigation and zero-flicker
/// panel toggles / terminal tab switches.
public final class FileDirectoryCache: @unchecked Sendable {
    public struct CachedListing: Sendable {
        public let resolvedPath: String
        public let exists: Bool
        public let truncated: Bool
        public let entries: [FileRowItem]
        public let sortedBy: FileSort?
        public let fetchedAt: Date

        public init(
            resolvedPath: String,
            exists: Bool,
            truncated: Bool = false,
            entries: [FileRowItem],
            sortedBy: FileSort? = nil,
            fetchedAt: Date
        ) {
            self.resolvedPath = resolvedPath
            self.exists = exists
            self.truncated = truncated
            self.entries = entries
            self.sortedBy = sortedBy
            self.fetchedAt = fetchedAt
        }
    }

    private struct Key: Hashable {
        let nodeId: String
        let path: String
    }

    private struct Storage {
        var map: [Key: CachedListing] = [:]
        var order: [Key] = []
        var totalRowCount: Int = 0
    }

    private let maxEntries: Int
    private let maxTotalRows: Int
    private let lock = OSAllocatedUnfairLock<Storage>(initialState: Storage())

    public init(maxEntries: Int = 64, maxTotalRows: Int = 100_000) {
        self.maxEntries = max(8, maxEntries)
        self.maxTotalRows = max(10_000, maxTotalRows)
    }

    public func get(nodeId: String, path: String) -> CachedListing? {
        let key = Key(nodeId: nodeId, path: normalize(path))
        return lock.withLock { st in
            guard let item = st.map[key] else { return nil }
            if let idx = st.order.firstIndex(of: key) {
                st.order.remove(at: idx)
                st.order.append(key)
            }
            return item
        }
    }

    public func put(nodeId: String, requestedPath: String, listing: CachedListing) {
        let keys = Set([
            Key(nodeId: nodeId, path: normalize(requestedPath)),
            Key(nodeId: nodeId, path: normalize(listing.resolvedPath)),
        ])
        lock.withLock { st in
            for key in keys {
                if let prev = st.map[key] {
                    st.totalRowCount = max(0, st.totalRowCount - prev.entries.count)
                }
                st.map[key] = listing
                st.totalRowCount += listing.entries.count
                if let idx = st.order.firstIndex(of: key) {
                    st.order.remove(at: idx)
                }
                st.order.append(key)
            }
            while st.order.count > maxEntries || (st.order.count > 1 && st.totalRowCount > maxTotalRows) {
                let oldest = st.order.removeFirst()
                if let removed = st.map.removeValue(forKey: oldest) {
                    st.totalRowCount = max(0, st.totalRowCount - removed.entries.count)
                }
            }
        }
    }

    public func invalidate(nodeId: String, path: String? = nil) {
        lock.withLock { st in
            if let path {
                let target = normalize(path)
                let key = Key(nodeId: nodeId, path: target)
                if let removed = st.map.removeValue(forKey: key) {
                    st.totalRowCount = max(0, st.totalRowCount - removed.entries.count)
                }
                st.order.removeAll { $0 == key }
            } else {
                st.order.removeAll { $0.nodeId == nodeId }
                st.map = st.map.filter { $0.key.nodeId != nodeId }
                st.totalRowCount = st.map.values.reduce(0) { $0 + $1.entries.count }
            }
        }
    }

    private func normalize(_ raw: String) -> String {
        FileTransferService.normalizePath(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// High-performance, Quick-Look-free File Browser view model.
///
/// Key performance improvements over the legacy implementation:
/// - **Stale-while-revalidate `FileDirectoryCache`**: reopening the Files drawer or switching tabs renders
///   cached rows in <1ms, then refreshes silently in the background.
/// - **Off-main-thread entry conversion & sorting**: prevents main-thread hitches on large folders.
/// - **`rowsVersion: UInt64`**: lets `NSTableView` diff in `O(1)` instead of copying & comparing `[FileRowItem]`.
/// - **Unified infrastructure**: clipboard copy/paste, drag-in/out, and preview all route through `NyaCore`
///   (`FileMaterializer`, `FileTransferService`, `FileClipboardService`) and our Unified Floating Preview!
@MainActor
@Observable
public final class FileBrowserModel {
    public let backend: any FileBackendProtocol
    public let materializer: FileMaterializer
    public let transferService: FileTransferService
    public let clipboardService: FileClipboardService
    public let preferences: AppPreferences
    public let transfers: TransferQueue
    public let directoryCache: FileDirectoryCache

    public private(set) var nodeId: String
    public var currentPath: String
    public private(set) var resolvedPath: String
    public private(set) var exists: Bool = true
    public private(set) var isTruncated: Bool = false
    public private(set) var rawEntries: [FileRowItem] = []
    public private(set) var rows: [FileRowItem] = []
    public private(set) var rowsVersion: UInt64 = 0
    public private(set) var loading: Bool = false
    public internal(set) var busyMessage: String?
    public var errorMessage: String?
    public var toastMessage: String?

    public var sort = FileSort() {
        didSet {
            if sort != oldValue {
                scheduleRecomputeRows(sortChanged: true)
            }
        }
    }
    public var filterQuery: String = "" {
        didSet {
            if filterQuery != oldValue {
                scheduleRecomputeRows(sortChanged: false, debounceFilter: true)
            }
        }
    }
    public var showFilterBar: Bool = false {
        didSet {
            if !showFilterBar && !filterQuery.isEmpty {
                filterQuery = ""
            }
        }
    }
    public var selection: Set<String> = []
    /// Incremented to return keyboard focus smoothly to the AppKit file table (e.g. after dismissing Filter / Go-to-Path).
    public var focusTableToken: UInt64 = 0

    public func requestTableFocus() {
        focusTableToken &+= 1
    }

    /// Callbacks wired by the hosting workspace (`RootView` / `FileBrowserView`).
    @ObservationIgnored public var onRequestPreview: ((String, [FileRowItem], FileRowItem) -> Void)?
    @ObservationIgnored public var onSelectionChangedForPreview: ((String, [FileRowItem], FileRowItem?) -> Void)?
    @ObservationIgnored public var onInsertPathsInTerminal: (([String]) -> Void)?

    // Back / Forward navigation stack
    public private(set) var backStack: [String] = []
    public private(set) var forwardStack: [String] = []

    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration: UInt64 = 0
    @ObservationIgnored private var sortTask: Task<Void, Never>?
    @ObservationIgnored private var sortGeneration: UInt64 = 0
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var lastShowHidden: Bool
    /// Cached sorted array matching `cachedSortKey`, decoupling fast O(N) filter typing from O(N log N) ICU sorting.
    @ObservationIgnored private var cachedSortedEntries: [FileRowItem] = []
    @ObservationIgnored private var cachedSortKey: FileSort?
    /// O(1) lookup table for `singleSelection` / `selectedRows` (avoids scanning thousands of rows on arrow keys).
    @ObservationIgnored private var rowById: [String: FileRowItem] = [:]
    /// Pre-filtered non-directory siblings updated only when `rows` changes (avoids full-array copy on every arrow keypress).
    @ObservationIgnored private var cachedPreviewableRows: [FileRowItem] = []

    public convenience init(
        store: FleetStore,
        nodeId: String,
        initialPath: String,
        directoryCache: FileDirectoryCache = FileDirectoryCache()
    ) {
        self.init(
            backend: store.fileBackend,
            materializer: store.fileMaterializer,
            transferService: store.fileTransfer,
            clipboardService: store.fileClipboard,
            preferences: store.preferences,
            transfers: store.transfers,
            nodeId: nodeId,
            initialPath: initialPath,
            directoryCache: directoryCache
        )
    }

    public init(
        backend: any FileBackendProtocol,
        materializer: FileMaterializer,
        transferService: FileTransferService,
        clipboardService: FileClipboardService,
        preferences: AppPreferences,
        transfers: TransferQueue,
        nodeId: String,
        initialPath: String,
        directoryCache: FileDirectoryCache = FileDirectoryCache()
    ) {
        self.backend = backend
        self.materializer = materializer
        self.transferService = transferService
        self.clipboardService = clipboardService
        self.preferences = preferences
        self.transfers = transfers
        self.nodeId = nodeId
        self.currentPath = initialPath
        self.resolvedPath = initialPath
        self.directoryCache = directoryCache
        self.lastShowHidden = preferences.showHiddenFiles
    }

    deinit {
        loadTask?.cancel()
        sortTask?.cancel()
        toastTask?.cancel()
    }

    // MARK: - Context Switching (Reuses Single NSTableView Across Windows!)

    public struct SavedState: Sendable {
        public let path: String
        public let selection: Set<String>
        public let filterQuery: String
        public let backStack: [String]
        public let forwardStack: [String]
    }

    public func captureState() -> SavedState {
        SavedState(
            path: resolvedPath,
            selection: selection,
            filterQuery: filterQuery,
            backStack: backStack,
            forwardStack: forwardStack
        )
    }

    /// Rebinds this model to a new `(nodeId, path)` in place so the mounted `NSTableView` is reused
    /// with zero destruction/recreation overhead!
    public func switchContext(nodeId nextNodeId: String, saved: SavedState?, defaultPath: String) {
        let targetPath = saved?.path ?? defaultPath
        if self.nodeId == nextNodeId && self.resolvedPath == targetPath && !rawEntries.isEmpty {
            // Same node & folder already loaded — do a silent background refresh only.
            load(path: targetPath, recordHistory: false, preferCache: true, silentRefresh: true)
            return
        }

        let nodeChanged = (self.nodeId != nextNodeId)
        self.nodeId = nextNodeId
        self.selection = saved?.selection ?? []
        self.filterQuery = saved?.filterQuery ?? ""
        self.showFilterBar = !self.filterQuery.isEmpty
        self.backStack = saved?.backStack ?? []
        self.forwardStack = saved?.forwardStack ?? []
        self.errorMessage = nil

        // On node switch without an immediately renderable cache hit, immediately clear stale rows
        // from the prior node (including when a large cached directory requires an async re-sort)
        // so users can never see or act on node A's paths under node B's context.
        if nodeChanged {
            var needsAsyncOrFetch = true
            if let cached = directoryCache.get(nodeId: nextNodeId, path: targetPath),
               cached.sortedBy == sort || cached.entries.count < 400 {
                needsAsyncOrFetch = false
            }
            if needsAsyncOrFetch {
                sortTask?.cancel()
                sortGeneration &+= 1
                self.resolvedPath = targetPath
                self.currentPath = targetPath
                self.exists = true
                self.isTruncated = false
                self.rawEntries = []
                self.cachedSortedEntries = []
                self.cachedSortKey = nil
                self.applyComputedRowsSync([])
            }
        }

        load(path: targetPath, recordHistory: false, preferCache: true, silentRefresh: false)
    }

    // MARK: - Preferences & Derived Properties

    public var showHidden: Bool {
        get { preferences.showHiddenFiles }
        set {
            if preferences.showHiddenFiles != newValue {
                preferences.showHiddenFiles = newValue
            }
            if lastShowHidden != newValue {
                lastShowHidden = newValue
                scheduleRecomputeRows(sortChanged: false)
            }
        }
    }

    public func syncPreferencesIfNeeded() {
        let hidden = preferences.showHiddenFiles
        if hidden != lastShowHidden {
            lastShowHidden = hidden
            scheduleRecomputeRows(sortChanged: false)
        }
    }

    public var canGoBack: Bool { !backStack.isEmpty }
    public var canGoForward: Bool { !forwardStack.isEmpty }
    public var isAtRoot: Bool { resolvedPath == "/" }

    public var selectedRows: [FileRowItem] {
        guard !selection.isEmpty else { return [] }
        if selection.count == 1, let id = selection.first, let item = rowById[id] {
            return [item]
        }
        return rows.filter { selection.contains($0.id) }
    }

    public var singleSelection: FileRowItem? {
        guard selection.count == 1, let firstId = selection.first else { return nil }
        return rowById[firstId]
    }

    public var statusSummary: String {
        if let busyMessage {
            return busyMessage
        }
        let total = rows.count
        let sel = selectedRows
        if sel.isEmpty {
            return total == 1 ? "1 item" : "\(total) items"
        }
        let fileBytes = sel.filter { !$0.isDirectory }.reduce(UInt64(0)) { $0 + $1.size }
        if fileBytes > 0 {
            let formatted = FileMetadataFormatter.formatSize(fileBytes, isDirectory: false)
            return "\(sel.count) of \(total) selected · \(formatted)"
        }
        return "\(sel.count) of \(total) selected"
    }

    public var breadcrumbs: [FileBreadcrumb] {
        let p = resolvedPath
        guard p.hasPrefix("/") else {
            return [FileBreadcrumb(id: p, title: p, path: p)]
        }
        var out: [FileBreadcrumb] = [FileBreadcrumb(id: "/", title: "/", path: "/")]
        let parts = p.split(separator: "/").map(String.init)
        var acc = ""
        for part in parts {
            acc += "/" + part
            out.append(FileBreadcrumb(id: acc, title: part, path: acc))
        }
        return out
    }

    // MARK: - Directory Loading (Stale-While-Revalidate + Off-Main-Thread Processing)

    public func load(
        path: String,
        recordHistory: Bool = true,
        preferCache: Bool = true,
        silentRefresh: Bool = false
    ) {
        let previousResolved = resolvedPath
        if recordHistory && !previousResolved.isEmpty && previousResolved != path {
            if backStack.last != previousResolved {
                backStack.append(previousResolved)
                if backStack.count > 50 { backStack.removeFirst() }
            }
            forwardStack.removeAll()
        }

        loadGeneration &+= 1
        let gen = loadGeneration
        loadTask?.cancel()
        sortTask?.cancel()
        sortGeneration &+= 1
        errorMessage = nil

        let nid = nodeId
        let target = path

        // 1. Instant cache hit (0ms first-frame render; reuses pre-sorted array when sort matches!)
        var usedCache = false
        if preferCache, let cached = directoryCache.get(nodeId: nid, path: target) {
            usedCache = true
            self.resolvedPath = cached.resolvedPath
            self.currentPath = cached.resolvedPath
            self.exists = cached.exists
            self.isTruncated = cached.truncated
            self.rawEntries = cached.entries
            if cached.sortedBy == sort {
                self.cachedSortedEntries = cached.entries
                self.cachedSortKey = sort
                self.applyComputedRowsSync(Self.filterOnly(
                    sortedEntries: cached.entries,
                    showHidden: preferences.showHiddenFiles,
                    filterQuery: filterQuery
                ))
            } else if cached.entries.count < 400 {
                let sortedAll = Self.sortOnly(entries: cached.entries, sort: sort)
                self.cachedSortedEntries = sortedAll
                self.cachedSortKey = sort
                self.applyComputedRowsSync(Self.filterOnly(
                    sortedEntries: sortedAll,
                    showHidden: preferences.showHiddenFiles,
                    filterQuery: filterQuery
                ))
            } else {
                // Large cached directory with a different sort: sort off-main-thread.
                self.cachedSortedEntries = []
                self.cachedSortKey = nil
                self.scheduleRecomputeRows(sortChanged: true)
            }
            self.loading = false
        } else if !silentRefresh {
            self.loading = true
        }

        let showHiddenSnap = preferences.showHiddenFiles
        let filterSnap = filterQuery
        let sortSnap = sort
        let backendRef = backend
        let cacheRef = directoryCache

        // 2. Async refresh + off-main-thread entry construction & sorting
        loadTask = Task { [weak self] in
            do {
                let res = try await backendRef.listDir(nodeId: nid, path: target)
                try Task.checkCancellation()

                // Process metadata & sort off the main thread so 10,000+ entries never drop a frame.
                let processed: (sortedAll: [FileRowItem], visible: [FileRowItem]) = await Task.detached(priority: .userInitiated) {
                    let now = Date()
                    let items = res.entries.map { FileRowItem(entry: $0, referenceNow: now) }
                    let sortedAll = Self.sortOnly(entries: items, sort: sortSnap)
                    let visible = Self.filterOnly(
                        sortedEntries: sortedAll,
                        showHidden: showHiddenSnap,
                        filterQuery: filterSnap
                    )
                    return (sortedAll, visible)
                }.value

                try Task.checkCancellation()

                let listing = FileDirectoryCache.CachedListing(
                    resolvedPath: res.resolvedPath,
                    exists: res.exists,
                    truncated: res.truncated,
                    entries: processed.sortedAll,
                    sortedBy: sortSnap,
                    fetchedAt: Date()
                )
                cacheRef.put(nodeId: nid, requestedPath: target, listing: listing)

                await MainActor.run { [weak self] in
                    guard let self, self.loadGeneration == gen, self.nodeId == nid else { return }
                    self.resolvedPath = res.resolvedPath
                    self.currentPath = res.resolvedPath
                    self.exists = res.exists
                    self.isTruncated = listing.truncated
                    self.rawEntries = processed.sortedAll
                    self.cachedSortedEntries = processed.sortedAll
                    self.cachedSortKey = sortSnap
                    // Re-apply with current filter/sort if user changed them while fetch was in flight.
                    if self.preferences.showHiddenFiles == showHiddenSnap
                        && self.filterQuery == filterSnap
                        && self.sort == sortSnap {
                        self.applyComputedRowsSync(processed.visible)
                    } else {
                        self.scheduleRecomputeRows(sortChanged: self.sort != sortSnap)
                    }
                    let validIds = Set(processed.sortedAll.map(\.id))
                    let prunedSelection = self.selection.intersection(validIds)
                    if prunedSelection != self.selection {
                        self.selection = prunedSelection
                    }
                    self.loading = false
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run { [weak self] in
                    guard let self, self.loadGeneration == gen, self.nodeId == nid else { return }
                    if !usedCache {
                        self.errorMessage = error.localizedDescription
                    }
                    self.loading = false
                }
            }
        }
    }

    private func scheduleRecomputeRows(sortChanged: Bool = true, debounceFilter: Bool = false) {
        lastShowHidden = preferences.showHiddenFiles
        let showDots = preferences.showHiddenFiles
        let query = filterQuery
        let sortSpec = sort

        // Fast path when sort hasn't changed and we already have `cachedSortedEntries`: O(N) filter only!
        if !sortChanged, cachedSortKey == sortSpec {
            let sortedBase = cachedSortedEntries
            if sortedBase.count < 400 {
                sortTask?.cancel()
                applyComputedRowsSync(Self.filterOnly(sortedEntries: sortedBase, showHidden: showDots, filterQuery: query))
                return
            }
            sortGeneration &+= 1
            let gen = sortGeneration
            sortTask?.cancel()
            sortTask = Task { [weak self] in
                if debounceFilter {
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    guard !Task.isCancelled else { return }
                }
                let filtered = await Task.detached(priority: .userInitiated) {
                    Self.filterOnly(sortedEntries: sortedBase, showHidden: showDots, filterQuery: query)
                }.value
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.sortGeneration == gen else { return }
                    self.applyComputedRowsSync(filtered)
                }
            }
            return
        }

        let entries = rawEntries
        // Fast synchronous path for normal directories (< 400 entries) so UI feels instant with zero async hop.
        if entries.count < 400 {
            sortTask?.cancel()
            let sortedAll = Self.sortOnly(entries: entries, sort: sortSpec)
            cachedSortedEntries = sortedAll
            cachedSortKey = sortSpec
            let computed = Self.filterOnly(sortedEntries: sortedAll, showHidden: showDots, filterQuery: query)
            applyComputedRowsSync(computed)
            return
        }

        sortGeneration &+= 1
        let gen = sortGeneration
        sortTask?.cancel()
        sortTask = Task { [weak self] in
            let (sortedAll, visible) = await Task.detached(priority: .userInitiated) {
                let sorted = Self.sortOnly(entries: entries, sort: sortSpec)
                let filtered = Self.filterOnly(sortedEntries: sorted, showHidden: showDots, filterQuery: query)
                return (sorted, filtered)
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.sortGeneration == gen else { return }
                self.cachedSortedEntries = sortedAll
                self.cachedSortKey = sortSpec
                self.applyComputedRowsSync(visible)
            }
        }
    }

    private func applyComputedRowsSync(_ nextRows: [FileRowItem]) {
        rows = nextRows
        rowById = Dictionary(nextRows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        cachedPreviewableRows = nextRows.filter { !$0.isDirectory }
        rowsVersion &+= 1
    }

    nonisolated static func sortOnly(
        entries: [FileRowItem],
        sort: FileSort
    ) -> [FileRowItem] {
        entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory
            }
            let cmp: ComparisonResult
            switch sort.key {
            case .name:
                cmp = lhs.name.localizedStandardCompare(rhs.name)
            case .size:
                if lhs.size == rhs.size {
                    cmp = lhs.name.localizedStandardCompare(rhs.name)
                } else {
                    cmp = lhs.size < rhs.size ? .orderedAscending : .orderedDescending
                }
            case .modified:
                if lhs.modifiedUnix == rhs.modifiedUnix {
                    cmp = lhs.name.localizedStandardCompare(rhs.name)
                } else {
                    cmp = lhs.modifiedUnix < rhs.modifiedUnix ? .orderedAscending : .orderedDescending
                }
            }
            return sort.ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
        }
    }

    nonisolated static func filterOnly(
        sortedEntries: [FileRowItem],
        showHidden: Bool,
        filterQuery: String
    ) -> [FileRowItem] {
        let trimmedQuery = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if showHidden && trimmedQuery.isEmpty {
            return sortedEntries
        }
        return sortedEntries.filter { item in
            if !showHidden && item.name.hasPrefix(".") { return false }
            if !trimmedQuery.isEmpty && !item.lowercaseName.contains(trimmedQuery) { return false }
            return true
        }
    }

    nonisolated static func filterAndSort(
        entries: [FileRowItem],
        showHidden: Bool,
        filterQuery: String,
        sort: FileSort
    ) -> [FileRowItem] {
        let sorted = sortOnly(entries: entries, sort: sort)
        return filterOnly(sortedEntries: sorted, showHidden: showHidden, filterQuery: filterQuery)
    }

    // MARK: - Navigation

    public func refresh() {
        directoryCache.invalidate(nodeId: nodeId, path: resolvedPath)
        load(path: resolvedPath, recordHistory: false, preferCache: false, silentRefresh: false)
    }

    /// Async refresh for iOS `.refreshable` so the pull-to-refresh spinner stays active until load completes.
    public func refreshAndWait() async {
        refresh()
        if let task = loadTask {
            await task.value
        }
    }

    public func goHome() {
        load(path: "~", recordHistory: true)
    }

    public func goUp() {
        guard !isAtRoot else { return }
        let parent = PreviewItem.lexicalParentDirectory(of: resolvedPath)
        load(path: parent.isEmpty ? "/" : parent, recordHistory: true)
    }

    public func goBack() {
        guard let prev = backStack.popLast() else { return }
        forwardStack.append(resolvedPath)
        load(path: prev, recordHistory: false)
    }

    public func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(resolvedPath)
        load(path: next, recordHistory: false)
    }

    public func go(to crumb: FileBreadcrumb) {
        load(path: crumb.path, recordHistory: true)
    }

    public func goToPath(_ rawPath: String) {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        load(path: trimmed, recordHistory: true)
    }

    // MARK: - Unified Open & Preview

    public func open(_ row: FileRowItem) {
        if row.isDirectory {
            filterQuery = ""
            showFilterBar = false
            load(path: row.path, recordHistory: true)
        } else {
            preview(row)
        }
    }

    public func preview(_ row: FileRowItem) {
        onRequestPreview?(nodeId, cachedPreviewableRows, row)
    }

    public func previewSelection() {
        guard let row = singleSelection else { return }
        if row.isDirectory {
            // Allow inspecting folder info in unified preview when Space is pressed on a folder.
            onRequestPreview?(nodeId, rows, row)
        } else {
            preview(row)
        }
    }

    public func notifySelectionChangedForPreview() {
        onSelectionChangedForPreview?(nodeId, cachedPreviewableRows, singleSelection)
    }

    // MARK: - Unified Clipboard (⌘C / ⌥⌘C / ⌘V) & Drag-and-Drop

    public func copySelectedFiles() {
        copyFiles(selectedRows)
    }

    public func copyFiles(_ targets: [FileRowItem]) {
        guard !targets.isEmpty else { return }
        #if canImport(AppKit)
        let refs = targets.map { $0.transferRef(nodeId: nodeId) }
        clipboardService.copyFiles(refs)
        let countText = targets.count == 1 ? targets[0].name : "\(targets.count) items"
        showToast("Copied \(countText)")
        #else
        copyPaths(targets)
        #endif
    }

    public func copySelectedPaths() {
        copyPaths(selectedRows)
    }

    public func copyPaths(_ targets: [FileRowItem]) {
        guard !targets.isEmpty else { return }
        clipboardService.copyPaths(targets.map(\.path))
        let countText = targets.count == 1 ? "path" : "\(targets.count) paths"
        showToast("Copied \(countText)")
    }

    #if canImport(AppKit)
    public func canPasteFromClipboard(from pasteboard: NSPasteboard = .general) -> Bool {
        clipboardService.hasPasteableFileOrImage(in: pasteboard)
    }

    public func pasteClipboardActionTitle(from pasteboard: NSPasteboard = .general) -> String {
        "Paste"
    }

    public func pasteFromClipboard(intoDirectory overrideDir: String? = nil, from pasteboard: NSPasteboard = .general) {
        let targetDir = overrideDir ?? resolvedPath
        guard let payload = clipboardService.readPayload(from: pasteboard, allowImageWhenPlainTextPresent: true) else {
            return
        }
        ingestPayload(payload, intoDirectory: targetDir, verb: "Pasting")
    }
    #elseif canImport(UIKit)
    public func canPasteFromClipboard(from pasteboard: UIPasteboard = .general) -> Bool {
        clipboardService.hasPasteableFileOrImage(in: pasteboard, allowImageWhenPlainTextPresent: true)
    }

    public func pasteClipboardActionTitle(from pasteboard: UIPasteboard = .general) -> String {
        clipboardService.inspect(pasteboard: pasteboard).pasteActionTitle
    }

    public func pasteFromClipboard(intoDirectory overrideDir: String? = nil, from pasteboard: UIPasteboard = .general) {
        let targetDir = overrideDir ?? resolvedPath
        guard let pending = clipboardService.beginReadingPayload(
            from: pasteboard,
            allowImageWhenPlainTextPresent: true
        ) else {
            return
        }
        let count = pending.inspection.itemCount
        busyMessage = count <= 1 ? "Pasting 1 item…" : "Pasting \(count) items…"
        errorMessage = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let payload = await pending.task.value, !payload.isEmpty {
                self.ingestPayload(payload, intoDirectory: targetDir, verb: "Pasting")
            } else {
                self.busyMessage = nil
                self.errorMessage = "Could not read clipboard items"
            }
        }
    }
    #else
    public func canPasteFromClipboard() -> Bool { false }
    public func pasteClipboardActionTitle() -> String { "Paste" }
    public func pasteFromClipboard(intoDirectory overrideDir: String? = nil) {}
    #endif

    public func handleDrop(payload: ClipboardFilePayload, intoDirectory overrideDir: String? = nil) {
        ingestPayload(payload, intoDirectory: overrideDir ?? resolvedPath, verb: "Uploading")
    }

    #if canImport(AppKit)
    public func handleFilePromisesDrop(_ receivers: [NSFilePromiseReceiver], intoDirectory overrideDir: String? = nil) {
        guard !receivers.isEmpty else { return }
        let targetDir = overrideDir ?? resolvedPath
        let count = receivers.count
        busyMessage = count == 1 ? "Preparing 1 item…" : "Preparing \(count) items…"
        errorMessage = nil
        let clipboard = clipboardService
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let payload = await clipboard.receiveFilePromises(receivers), !payload.isEmpty {
                self.ingestPayload(payload, intoDirectory: targetDir, verb: "Uploading")
            } else {
                self.busyMessage = nil
                self.errorMessage = "Could not read dropped files"
            }
        }
    }
    #endif

    public func upload(localURLs: [URL], intoDirectory overrideDir: String? = nil) {
        guard !localURLs.isEmpty else { return }
        ingestPayload(.localURLs(localURLs), intoDirectory: overrideDir ?? resolvedPath, verb: "Uploading")
    }

    private func ingestPayload(_ payload: ClipboardFilePayload, intoDirectory targetDir: String, verb: String) {
        let count = payload.itemCount
        let targetNode = nodeId
        let svc = transferService
        let cacheRef = directoryCache
        busyMessage = count == 1 ? "\(verb) 1 item…" : "\(verb) \(count) items…"
        errorMessage = nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let createdPaths = try await svc.pasteIntoDirectory(
                    payload: payload,
                    targetNodeId: targetNode,
                    targetDirectory: targetDir
                )
                cacheRef.invalidate(nodeId: targetNode, path: targetDir)
                self.busyMessage = nil

                let summary = createdPaths.count == 1
                    ? URL(fileURLWithPath: createdPaths[0]).lastPathComponent
                    : "\(createdPaths.count) items"
                let pastVerb = (verb == "Pasting") ? "Pasted" : "Uploaded"
                self.showToast("\(pastVerb) \(summary)")

                if self.nodeId == targetNode && self.resolvedPath == targetDir {
                    self.selection = Set(createdPaths)
                    self.load(path: targetDir, recordHistory: false, preferCache: false, silentRefresh: true)
                }
            } catch {
                self.busyMessage = nil
                self.errorMessage = error.localizedDescription
            }
        }
    }

    public func download(rows targets: [FileRowItem], to directory: URL) {
        guard !targets.isEmpty else { return }
        let refs = targets.map { $0.transferRef(nodeId: nodeId) }
        let svc = transferService
        busyMessage = refs.count == 1 ? "Downloading \(refs[0].name)…" : "Downloading \(refs.count) items…"
        errorMessage = nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let saved = try await svc.downloadItems(refs, to: directory)
                self.busyMessage = nil
                let label = saved.count == 1 ? saved[0].lastPathComponent : "\(saved.count) items"
                self.showToast("Saved \(label)")
            } catch {
                self.busyMessage = nil
                self.errorMessage = "Download failed: \(error.localizedDescription)"
            }
        }
    }

    public func insertPathsInTerminal(_ targets: [FileRowItem]) {
        guard !targets.isEmpty else { return }
        onInsertPathsInTerminal?(targets.map(\.path))
    }

    public func showToast(_ message: String) {
        toastMessage = message
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled, self?.toastMessage == message {
                self?.toastMessage = nil
            }
        }
    }
}

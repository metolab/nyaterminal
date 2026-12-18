import Foundation
import NyaCore
import Observation
import os

public enum FileSortKey: String, CaseIterable, Sendable {
    case name
    case modified
    case size
}

public struct FileSort: Equatable, Sendable {
    public var key: FileSortKey = .name
    public var ascending: Bool = true
}

public struct FileBreadcrumb: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let path: String
}

public struct FileRowItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let path: String
    public let iconKind: FileIconKind
    public let size: UInt64
    public let modified: Date?
    public let mode: UInt32
    public let symlinkTarget: String?

    public var isDirectory: Bool { iconKind == .folder }

    public var sizeText: String {
        guard !isDirectory else { return "--" }
        return ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file)
    }

    public var kindText: String {
        FileTypes.kindText(of: name, kind: iconKind)
    }

    public var permissionsText: String {
        FileTypes.formatPermissions(mode, kind: iconKind)
    }

    public init(entry: CoreFileEntry) {
        self.id = entry.path
        self.name = entry.name
        self.path = entry.path
        self.iconKind = FileIconKind(coreKind: entry.kind)
        self.size = entry.size
        self.modified = entry.modifiedUnix > 0 ? Date(timeIntervalSince1970: TimeInterval(entry.modifiedUnix)) : nil
        self.mode = entry.mode
        self.symlinkTarget = entry.symlinkTarget
    }
}

public struct CodePreviewDocument: Identifiable {
    public let id = UUID()
    public let path: String
    public let ext: String
    public let lines: [String]
    public let totalSize: UInt64
    public let truncated: Bool
    public let highlightLine: Int?
}

/// Manages macOS `QLPreviewPanel` / iOS `quickLookPreview` state for both local and remote files.
/// Local files preview directly with zero copy; remote files stream into a private `0700` temp cache
/// without polluting the Transfers drawer and are cleaned up on cancellation, dismissal, and `deinit`.
@MainActor
@Observable
public final class FileQuickLookController {
    public enum State: Equatable {
        case fetching(name: String)
        case ready(URL, isTemp: Bool)
        case icon(FileRowItem)
        case failed(String)
    }

    public enum Shown: Equatable {
        case file(URL, FileRowItem)
        case icon(FileRowItem)

        public var row: FileRowItem {
            switch self {
            case .file(_, let r), .icon(let r): return r
            }
        }
    }

    public static let sizeLimit: UInt64 = 64 * 1024 * 1024

    public private(set) var state: State?
    public private(set) var subject: FileRowItem?
    private var previous: Shown?

    @ObservationIgnored private let store: FleetStore
    @ObservationIgnored private let nodeId: String
    @ObservationIgnored private let cacheRoot: URL
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var token: UUID?
    @ObservationIgnored private let tempFolders = OSAllocatedUnfairLock<(pending: URL?, shown: URL?)>(
        initialState: (nil, nil)
    )

    public init(store: FleetStore, nodeId: String) {
        self.store = store
        self.nodeId = nodeId
        self.cacheRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("nyaterminal-quicklook", isDirectory: true)
    }

    deinit {
        task?.cancel()
        let folders = tempFolders.withLock { st -> (URL?, URL?) in
            let old = st
            st = (nil, nil)
            return old
        }
        if let p = folders.0 { try? FileManager.default.removeItem(at: p) }
        if let s = folders.1 { try? FileManager.default.removeItem(at: s) }
    }

    public var iosPreviewURL: URL? {
        if case .ready(let url, _) = state { return url }
        return nil
    }

    public var shown: Shown? {
        switch state {
        case .ready(let url, _):
            return subject.map { .file(url, $0) }
        case .icon(let row):
            return .icon(row)
        case .failed:
            // Show the inline failure bar instead of popping up a misleading 512px icon preview!
            return nil
        case .fetching:
            return previous
        case nil:
            return nil
        }
    }

    public func begin(_ row: FileRowItem) {
        let currentShown = shown
        stopFetch()
        subject = row

        guard !row.isDirectory else {
            settle(.icon(row), tempFolder: nil)
            return
        }

        // Fast zero-copy Quick Look for local Mac files!
        if nodeId == "local", FileManager.default.fileExists(atPath: row.path) {
            settle(.ready(URL(fileURLWithPath: row.path), isTemp: false), tempFolder: nil)
            return
        }

        guard row.size <= Self.sizeLimit else {
            let limit = ByteCountFormatter.string(fromByteCount: Int64(Self.sizeLimit), countStyle: .file)
            settle(.failed("Too large for Quick Look (limit \(limit))"), tempFolder: nil)
            return
        }

        let folder = cacheRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let safeName = row.name.replacingOccurrences(of: "/", with: "_")
        let target = folder.appendingPathComponent(safeName.isEmpty ? "preview" : safeName)
        tempFolders.withLock { $0.pending = folder }
        previous = currentShown
        state = .fetching(name: row.name)

        let reqToken = UUID()
        token = reqToken
        let storeRef = store
        let nid = nodeId
        let remotePath = row.path

        task = Task { @MainActor [weak self] in
            do {
                try FileManager.default.createDirectory(
                    at: folder,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                _ = try await storeRef.downloadFile(
                    nodeId: nid,
                    remotePath: remotePath,
                    localPath: target.path,
                    trackTransfer: false
                )
                try Task.checkCancellation()
                self?.finish(.ready(target, isTemp: true), token: reqToken)
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: folder)
                return
            } catch {
                try? FileManager.default.removeItem(at: folder)
                self?.finish(.failed(error.localizedDescription), token: reqToken)
            }
        }
    }

    public func end() {
        stopFetch()
        let oldShown = tempFolders.withLock { st -> URL? in
            let s = st.shown
            st.shown = nil
            return s
        }
        remove(oldShown)
        previous = nil
        state = nil
        subject = nil
    }

    private func finish(_ next: State, token: UUID) {
        guard self.token == token else { return }
        self.token = nil
        task = nil
        let folder = tempFolders.withLock { st -> URL? in
            let p = st.pending
            st.pending = nil
            return p
        }
        if case .ready = next {
            settle(next, tempFolder: folder)
        } else {
            remove(folder)
            settle(next, tempFolder: nil)
        }
    }

    private func settle(_ next: State, tempFolder: URL?) {
        let oldShown = tempFolders.withLock { st -> URL? in
            let old = st.shown
            st.shown = tempFolder
            return old
        }
        if let oldShown, oldShown != tempFolder {
            remove(oldShown)
        }
        previous = nil
        state = next
    }

    private func stopFetch() {
        task?.cancel()
        task = nil
        token = nil
        let oldPending = tempFolders.withLock { st -> URL? in
            let p = st.pending
            st.pending = nil
            return p
        }
        remove(oldPending)
    }

    private func remove(_ folder: URL?) {
        if let folder {
            try? FileManager.default.removeItem(at: folder)
        }
    }
}

@MainActor
@Observable
public final class FileBrowserModel {
    public let store: FleetStore
    public let nodeId: String
    public let quickLook: FileQuickLookController

    public var currentPath: String
    public private(set) var resolvedPath: String
    public private(set) var exists: Bool = true
    public private(set) var rawEntries: [FileRowItem] = []
    public private(set) var rows: [FileRowItem] = []
    public private(set) var loading: Bool = false
    public var errorMessage: String?
    public var statusBanner: String?

    public var sort = FileSort() {
        didSet {
            if sort != oldValue {
                recomputeRows()
            }
        }
    }
    public var selection: Set<String> = []
    public var codePreview: CodePreviewDocument?

    public var activeTables: Int = 0

    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration: UInt64 = 0
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var previewGeneration: UInt64 = 0
    @ObservationIgnored private var lastShowHidden: Bool

    public init(store: FleetStore, nodeId: String, initialPath: String) {
        self.store = store
        self.nodeId = nodeId
        self.currentPath = initialPath
        self.resolvedPath = initialPath
        self.lastShowHidden = store.preferences.showHiddenFiles
        self.quickLook = FileQuickLookController(store: store, nodeId: nodeId)
    }

    deinit {
        loadTask?.cancel()
        previewTask?.cancel()
    }

    public var showHidden: Bool {
        get { store.preferences.showHiddenFiles }
        set {
            if store.preferences.showHiddenFiles != newValue {
                store.preferences.showHiddenFiles = newValue
            }
            if lastShowHidden != newValue {
                lastShowHidden = newValue
                recomputeRows()
            }
        }
    }

    /// Recomputes cached `rows` if `showHiddenFiles` changed externally (e.g. from Settings).
    public func syncPreferencesIfNeeded() {
        let hidden = store.preferences.showHiddenFiles
        if hidden != lastShowHidden {
            lastShowHidden = hidden
            recomputeRows()
        }
    }

    private func recomputeRows() {
        let showDots = store.preferences.showHiddenFiles
        lastShowHidden = showDots
        let filtered = showDots ? rawEntries : rawEntries.filter { !$0.name.hasPrefix(".") }
        rows = filtered.sorted { lhs, rhs in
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
                let ld = lhs.modified ?? .distantPast
                let rd = rhs.modified ?? .distantPast
                if ld == rd {
                    cmp = lhs.name.localizedStandardCompare(rhs.name)
                } else {
                    cmp = ld < rd ? .orderedAscending : .orderedDescending
                }
            }
            return sort.ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
        }
    }

    public var selectedRows: [FileRowItem] {
        rows.filter { selection.contains($0.id) }
    }

    public var singleSelection: FileRowItem? {
        let sel = selectedRows
        return sel.count == 1 ? sel.first : nil
    }

    public var isAtRoot: Bool {
        resolvedPath == "/"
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

    public func load(path: String) {
        loadGeneration &+= 1
        let gen = loadGeneration
        loadTask?.cancel()
        loading = true
        errorMessage = nil
        let target = path

        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let res = try await self.store.listDir(nodeId: self.nodeId, path: target)
                guard !Task.isCancelled, self.loadGeneration == gen else { return }
                self.resolvedPath = res.resolvedPath
                self.currentPath = res.resolvedPath
                self.exists = res.exists
                self.rawEntries = res.entries.map(FileRowItem.init(entry:))
                self.recomputeRows()
                let valid = Set(self.rawEntries.map(\.id))
                self.selection = self.selection.intersection(valid)
                self.loading = false
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.loadGeneration == gen else { return }
                self.errorMessage = error.localizedDescription
                self.loading = false
            }
        }
    }

    public func refresh() {
        load(path: resolvedPath)
    }

    public func goHome() {
        quickLook.end()
        load(path: "~")
    }

    public func goUp() {
        guard !isAtRoot else { return }
        quickLook.end()
        let parent = URL(fileURLWithPath: resolvedPath).deletingLastPathComponent().path
        load(path: parent.isEmpty ? "/" : parent)
    }

    public func go(to crumb: FileBreadcrumb) {
        quickLook.end()
        load(path: crumb.path)
    }

    public func open(_ row: FileRowItem) {
        if row.isDirectory {
            quickLook.end()
            load(path: row.path)
        } else if FileTypes.isLikelyTextFile(name: row.name, kind: row.iconKind) {
            quickLook.end()
            openCodePreview(path: row.path, line: nil)
        } else {
            // Non-text media/PDF/archive files preview natively via Quick Look!
            beginQuickLook(row, foldersToo: false)
        }
    }

    public func toggleQuickLook(foldersToo: Bool = false) {
        if quickLook.state != nil {
            quickLook.end()
        } else if let row = singleSelection, foldersToo || !row.isDirectory {
            quickLook.begin(row)
        }
    }

    public func beginQuickLook(_ row: FileRowItem, foldersToo: Bool = true) {
        guard foldersToo || !row.isDirectory else { return }
        quickLook.begin(row)
    }

    public func quickLookFollowsSelection(foldersToo: Bool = false) {
        guard quickLook.state != nil else { return }
        guard let row = singleSelection, foldersToo || !row.isDirectory else {
            quickLook.end()
            return
        }
        if row.path != quickLook.subject?.path {
            quickLook.begin(row)
        }
    }

    public func openCodePreview(path: String, line: Int?) {
        previewGeneration &+= 1
        let gen = previewGeneration
        previewTask?.cancel()

        previewTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let res = try await self.store.readFileRange(nodeId: self.nodeId, path: path)
                guard !Task.isCancelled, self.previewGeneration == gen else { return }
                let text = String(data: res.data, encoding: .utf8) ?? "<binary file (\(res.totalSize) bytes)>"
                let lines = text.components(separatedBy: .newlines)
                let ext = URL(fileURLWithPath: res.path).pathExtension
                self.codePreview = CodePreviewDocument(
                    path: res.path,
                    ext: ext,
                    lines: lines,
                    totalSize: res.totalSize,
                    truncated: !res.eof,
                    highlightLine: line
                )
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.previewGeneration == gen else { return }
                self.errorMessage = error.localizedDescription
            }
        }
    }

    public func upload(localURLs: [URL]) {
        guard !localURLs.isEmpty else { return }
        let folder = resolvedPath
        Task { @MainActor [weak self] in
            guard let self else { return }
            var uploadedCount = 0
            for url in localURLs {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let remotePath = URL(fileURLWithPath: folder)
                    .appendingPathComponent(url.lastPathComponent).path
                do {
                    _ = try await self.store.uploadFile(
                        nodeId: self.nodeId,
                        localPath: url.path,
                        remotePath: remotePath,
                        policy: "rename"
                    )
                    uploadedCount += 1
                } catch {
                    self.errorMessage = "Upload failed: \(error.localizedDescription)"
                }
            }
            if uploadedCount > 0 {
                self.load(path: folder)
            }
        }
    }

    public func download(rows targets: [FileRowItem], to directory: URL) {
        let files = targets.filter { !$0.isDirectory }
        guard !files.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            for row in files {
                let dest = directory.appendingPathComponent(row.name)
                do {
                    _ = try await self.store.downloadFile(
                        nodeId: self.nodeId,
                        remotePath: row.path,
                        localPath: dest.path
                    )
                } catch {
                    self.errorMessage = "Download failed: \(error.localizedDescription)"
                }
            }
        }
    }
}

import Domain
import Foundation
import HostLink
import Observation
import Transfers

/// What the files feature needs. Tests hand it a fake file system. The last two are Debug-only ways past a system picker.
public struct FilesDependencies: Sendable {
    public let fileSystems: any FileSystemProviding
    public let transfers: TransferCenter
    /// Where a download goes when nobody chooses: on iOS, the app's documents. A Mac always asks, so `nil` there. Nothing makes it
    /// until a download goes there.
    public let downloads: URL?
    public let directoryLimit: Int
    public let testUploadFile: URL?
    public let testDownloadDirectory: URL?
    /// Where Quick Look's copies go while shown. Private to the app, and emptied as each preview closes.
    public let quickLookCache: URL

    public init(
        fileSystems: any FileSystemProviding, transfers: TransferCenter, downloads: URL?, directoryLimit: Int = 100_000,
        testUploadFile: URL? = nil, testDownloadDirectory: URL? = nil,
        quickLookCache: URL = FileManager.default.temporaryDirectory.appendingPathComponent("nyaterminal-quicklook")
    ) {
        self.quickLookCache = quickLookCache
        self.fileSystems = fileSystems
        self.transfers = transfers
        self.downloads = downloads
        self.directoryLimit = directoryLimit
        self.testUploadFile = testUploadFile
        self.testDownloadDirectory = testDownloadDirectory
    }
}

/// One machine's browser: where it is, what is there, and what was asked of it. Nothing here blocks the main actor: listing is on the
/// connection, and sorting is on another thread.
@MainActor
@Observable
public final class FileBrowserModel {
    public let machine: MachineID
    public private(set) var path: RemotePath?
    public private(set) var rows: [FileRow] = []
    public private(set) var isLoading = false
    public private(set) var failure: FileBrowserFailure?
    public private(set) var isTruncated = false
    /// The total before hidden files were left out.
    public private(set) var entryCount = 0
    public private(set) var home: RemotePath?

    public var sort = FileSort() {
        didSet { if sort != oldValue { rearrange() } }
    }

    public var showHidden = false {
        didSet { if showHidden != oldValue { rearrange() } }
    }

    public var selection: Set<String> = []
    /// A dialog's subject.
    public var nameEntry: FileNameEntry?
    public var pendingDelete: PendingFileDelete?
    public var actionFailure: FileBrowserFailure?
    public var preview: FilePreviewModel?
    public var conflictPolicy: ConflictPolicy = .ask
    /// Space on a file: the system's Quick Look, fetched first.
    public let quickLook: FileQuickLook

    @ObservationIgnored let dependencies: FilesDependencies
    @ObservationIgnored private var entries: [RemoteDirectoryEntry] = []
    @ObservationIgnored private var loadToken = UUID()
    @ObservationIgnored private var loadTask: Task<Void, Never>?

    public init(machine: MachineID, dependencies: FilesDependencies) {
        self.machine = machine
        self.dependencies = dependencies
        let fileSystems = dependencies.fileSystems
        quickLook = FileQuickLook(
            cacheRoot: dependencies.quickLookCache.appendingPathComponent(
                machine.rawValue.uuidString, isDirectory: true
            )
        ) {
            try await fileSystems.fileSystem(for: machine)
        }
    }

    public var breadcrumbs: [Breadcrumb] { path.map(FileListing.breadcrumbs) ?? [] }

    /// Something to show: a listing, or why there is none. Until then the browser is a spinner under its header.
    public var hasSomethingToShow: Bool { failure != nil || (path != nil && !isLoading) }

    public func permissionsText(_ row: FileRow) -> String { FileListing.permissionsText(row.permissions) }

    private func fileSystem() async throws -> any RemoteFileSystem {
        try await dependencies.fileSystems.fileSystem(for: machine)
    }

    // MARK: Going places

    /// Starts from where it was asked to, or stays where it is, or goes home.
    public func start(at requested: String?) {
        if let requested, requested != path?.value {
            load(RemotePath(requested))
        } else if path == nil, !isLoading {
            goHome()
        }
    }

    public func goHome() {
        isLoading = true
        failure = nil
        let token = beginLoad()
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let fileSystem = try await self.fileSystem()
                let home = try await fileSystem.home()
                guard token == self.loadToken else { return }
                self.home = home
                self.load(home)
            } catch {
                guard token == self.loadToken else { return }
                self.isLoading = false
                self.failure = FileBrowserFailure(error, path: "~")
            }
        }
    }

    public func open(_ row: FileRow) {
        switch row.type {
        case .directory: load(row.path)
        case .symlink: followLink(row)
        default: show(row)
        }
    }

    /// Text and images in the app's own preview; documents, PDFs, audio and video, which it cannot draw, in the system's Quick Look.
    private func show(_ row: FileRow) {
        if FilePreviewModel.isForQuickLook(row.name) {
            beginQuickLook(row)
        } else {
            beginPreview(row)
        }
    }

    /// A symlink is what is behind it. Whether that is a directory only the machine knows, and it may be gone. It counts as a load,
    /// so that going somewhere else meanwhile wins over an answer that comes after.
    private func followLink(_ row: FileRow) {
        let token = beginLoad()
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let target = try await self.fileSystem().stat(row.path)
                guard token == self.loadToken, !Task.isCancelled else { return }
                if target.type == .directory {
                    self.load(row.path)
                } else {
                    self.isLoading = false
                    self.show(row)
                }
            } catch {
                guard token == self.loadToken, !Task.isCancelled else { return }
                self.isLoading = false
                self.actionFailure = FileBrowserFailure(error, path: row.path.value)
            }
        }
    }

    public func go(to crumb: Breadcrumb) {
        load(crumb.path)
    }

    public func goUp() {
        guard let path, path.value != "/" else { return }
        load(path.parent)
    }

    public func reload() {
        if let path {
            load(path, keepingSelection: true)
        } else {
            goHome()
        }
    }

    public func load(_ target: RemotePath, keepingSelection: Bool = false) {
        let token = beginLoad()
        isLoading = true
        failure = nil
        if !keepingSelection { selection = [] }
        let limit = dependencies.directoryLimit
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let fileSystem = try await self.fileSystem()
                if self.home == nil { self.home = try? await fileSystem.home() }
                let listing = try await fileSystem.list(target, limit: limit)
                guard token == self.loadToken else { return }
                await self.show(listing, at: target, token: token)
                StaleParts.sweep(listing.entries, in: target, on: fileSystem)
            } catch {
                guard token == self.loadToken, !Task.isCancelled else { return }
                self.isLoading = false
                self.failure = FileBrowserFailure(error, path: target.value)
            }
        }
    }

    private func beginLoad() -> UUID {
        let token = UUID()
        loadToken = token
        loadTask?.cancel()
        return token
    }

    private func show(_ listing: RemoteDirectoryListing, at target: RemotePath, token: UUID) async {
        entries = listing.entries
        isTruncated = listing.isTruncated
        entryCount = listing.entries.count
        let arranged = await Self.arrange(listing.entries, in: target, sort: sort, showHidden: showHidden)
        guard token == loadToken else { return }
        path = target
        rows = arranged
        isLoading = false
        selection = selection.intersection(arranged.map(\.id))
    }

    private func rearrange() {
        guard let path else { return }
        let (entries, sort, showHidden) = (entries, sort, showHidden)
        let token = loadToken
        Task { [weak self] in
            let arranged = await Self.arrange(entries, in: path, sort: sort, showHidden: showHidden)
            guard let self, token == self.loadToken, self.sort == sort, self.showHidden == showHidden else { return }
            self.rows = arranged
        }
    }

    nonisolated static func arrange(
        _ entries: [RemoteDirectoryEntry], in path: RemotePath, sort: FileSort, showHidden: Bool
    ) async -> [FileRow] {
        await Task.detached(priority: .userInitiated) {
            FileListing.rows(from: entries, in: path, sort: sort, showHidden: showHidden)
        }.value
    }

    public var selectedRows: [FileRow] { rows.filter { selection.contains($0.id) } }

    // MARK: Changing things

    public func beginNewFolder() {
        nameEntry = FileNameEntry(purpose: .newFolder, text: "")
    }

    public func beginRename(_ row: FileRow) {
        nameEntry = FileNameEntry(purpose: .rename(row), text: row.name)
    }

    public func commit(_ entry: FileNameEntry) async {
        nameEntry = nil
        guard FileListing.nameIssue(entry.text) == nil, let path else { return }
        await act(on: path.value) { fileSystem in
            switch entry.purpose {
            case .newFolder:
                try await fileSystem.makeDirectory(path.appending(entry.text), permissions: 0o755)
            case .rename(let row):
                guard entry.text != row.name else { return }
                try await fileSystem.rename(row.path, to: path.appending(entry.text), overwrite: false)
            }
        }
    }

    public func requestDelete(_ rows: [FileRow]) {
        guard !rows.isEmpty else { return }
        pendingDelete = PendingFileDelete(rows: rows)
    }

    /// The dialog passes its value, since dismissing it clears `pendingDelete` first.
    public func confirmDelete(_ target: PendingFileDelete) async {
        pendingDelete = nil
        await act(on: target.rows.first?.path.value ?? "") { fileSystem in
            for row in target.rows { try await RemoteTree.remove(row.path, on: fileSystem) }
        }
    }

    private func act(on path: String, _ body: @Sendable (any RemoteFileSystem) async throws -> Void) async {
        do {
            let fileSystem = try await fileSystem()
            try await body(fileSystem)
        } catch {
            actionFailure = FileBrowserFailure(error, path: path)
        }
        reload()
    }

    // MARK: Transfers

    public func upload(_ urls: [URL]) async {
        guard let path else { return }
        for url in urls {
            await dependencies.transfers.enqueue(
                .upload(local: url, toDirectory: path, policy: conflictPolicy), on: machine
            )
        }
    }

    /// To where this app keeps downloads, which exists from the first time it is needed, and not before.
    public func downloadToAppFolder(_ rows: [FileRow], _ directory: URL) async {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            actionFailure = FileBrowserFailure(error, path: directory.path)
            return
        }
        await download(rows, to: directory)
    }

    public func download(_ rows: [FileRow], to directory: URL) async {
        for row in rows {
            await dependencies.transfers.enqueue(
                .download(remote: row.path, toDirectory: directory, policy: conflictPolicy), on: machine
            )
        }
    }

    public func beginPreview(_ row: FileRow) {
        preview = FilePreviewModel(row: row, provider: dependencies.fileSystems, machine: machine)
    }
}

/// Asking for a name.
public struct FileNameEntry: Hashable, Sendable, Identifiable {
    public enum Purpose: Hashable, Sendable {
        case newFolder
        case rename(FileRow)
    }

    public let id = UUID()
    public let purpose: Purpose
    public var text: String

    public var issue: NameIssue? { FileListing.nameIssue(text) }
}

public struct PendingFileDelete: Hashable, Sendable, Identifiable {
    public let id = UUID()
    public let rows: [FileRow]
}

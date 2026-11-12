import Domain
import Foundation
import HostLink
import Observation
import Transfers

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
    /// A followed path that was not there, said above the nearest folder that is until the browser goes elsewhere.
    public var revealMiss: FileRevealMiss?
    /// The row a followed path selected, to be brought into view. The view clears it once it has.
    public var scrollTarget: FileScrollTarget?
    /// Space on a file: the system's Quick Look, fetched first.
    public let quickLook: FileQuickLook

    @ObservationIgnored let dependencies: FilesDependencies
    @ObservationIgnored private var entries: [RemoteDirectoryEntry] = []
    @ObservationIgnored private var loadToken = UUID()
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// The load a followed path is under, until it has shown where it went.
    @ObservationIgnored private var revealToken: UUID?
    /// A row to select once the listing being loaded is shown: the folder just come up out of, or a name just made or changed.
    @ObservationIgnored var selectAfterLoad: RemotePath?
    /// How many Mac lists show this browser, and with it Quick Look's panel. When the last goes and none takes its place, the look
    /// ends with it.
    @ObservationIgnored var lists = 0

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

    func fileSystem() async throws -> any RemoteFileSystem {
        try await dependencies.fileSystems.fileSystem(for: machine)
    }

    // MARK: Going places

    /// Starts from where it was asked to, or stays where it is, or goes home. Not while a followed path is on its way: a click
    /// that followed one in another pane also selected that pane, and its directory would come right after.
    public func start(at requested: String?) {
        if let revealToken, revealToken == loadToken { return }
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

    /// To the enclosing folder, with the one come out of selected, as the Finder's ⌘↑ does.
    public func goUp() {
        guard let path, path.value != "/" else { return }
        load(path.parent)
        selectAfterLoad = path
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
        revealMiss = nil
        selectAfterLoad = nil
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
        if let wanted = selectAfterLoad, let row = arranged.first(where: { $0.path == wanted }) {
            selection = [row.id]
            scrollTarget = FileScrollTarget(rowID: row.id)
        }
        selectAfterLoad = nil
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

    // MARK: A path followed in a terminal

    /// Goes to a path a program wrote: to its folder with it selected, and text or an image open at once, at its line for text.
    /// A path that is not there goes to the nearest folder that is, and says so. Only ever a listing and a preview, which run
    /// nothing, so the terminal's untrusted output can ask for it.
    public func reveal(_ target: FileReveal) {
        let token = beginLoad()
        revealToken = token
        isLoading = true
        failure = nil
        selection = []
        let limit = dependencies.directoryLimit
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let fileSystem = try await self.fileSystem()
                let home: RemotePath
                if let known = self.home { home = known } else { home = try await fileSystem.home() }
                guard token == self.loadToken else { return }
                self.home = home
                let wanted = target.resolved(home: home)
                let found = try await Self.nearest(wanted, on: fileSystem)
                let directory = found.attributes.type == .directory ? found.path : found.path.parent
                let listing = try await fileSystem.list(directory, limit: limit)
                guard token == self.loadToken else { return }
                await self.show(listing, at: directory, token: token)
                guard token == self.loadToken else { return }
                self.revealToken = nil
                self.finishReveal(target, wanted: wanted, found: found)
            } catch {
                guard token == self.loadToken, !Task.isCancelled else { return }
                self.revealToken = nil
                self.isLoading = false
                self.failure = FileBrowserFailure(error, path: target.path)
            }
        }
    }

    public func beginPreview(_ row: FileRow) {
        preview = FilePreviewModel(row: row, provider: dependencies.fileSystems, machine: machine, line: nil)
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

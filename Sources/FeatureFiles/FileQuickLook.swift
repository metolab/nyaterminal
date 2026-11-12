import DesignSystem
import Domain
import Foundation
import HostLink
import Observation
import Transfers

/// The system's Quick Look for a file on a machine. The file is fetched first, into a cache private to the app, one at a time and
/// bounded, and removed when the preview closes, or when the next one has replaced it.
@MainActor
@Observable
public final class FileQuickLook {
    public enum State: Equatable {
        case fetching(name: String, fraction: Double)
        case ready(URL)
        /// Nothing to fetch: a folder, or what is not a file. A Mac's panel shows its icon, as the Finder's does a folder's.
        case icon(FileRow)
        case failed(String)
    }

    /// What a Mac's panel shows: the fetched copy of a file, or the icon of what has none to show.
    public enum Shown: Equatable {
        case file(URL, FileRow)
        case icon(FileRow)

        public var row: FileRow {
            switch self {
            case .file(_, let row), .icon(let row): row
            }
        }
    }

    /// A file is fetched whole before the system can show it, so a big one would be a long wait and that much disk.
    public nonisolated static let sizeLimit: UInt64 = 64 * 1024 * 1024

    public private(set) var state: State?
    /// The row being fetched or shown.
    public private(set) var subject: FileRow?
    /// What was shown when the file now coming down was asked for. It stays up meanwhile, so that moving through a list with the
    /// panel up does not close the panel between one file and the next.
    private var previous: Shown?

    @ObservationIgnored private let fileSystem: @Sendable () async throws -> any RemoteFileSystem
    @ObservationIgnored private let cacheRoot: URL
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The fetch's own folder, until it is done.
    @ObservationIgnored private var folder: URL?
    /// The folder of the copy on show: the one `.ready` has, or `previous`'s while the next comes down.
    @ObservationIgnored private var shownFolder: URL?
    /// The current fetch's. One that was ended, or replaced by a newer one, says nothing about the preview showing now.
    @ObservationIgnored private var token: UUID?

    init(cacheRoot: URL, fileSystem: @escaping @Sendable () async throws -> any RemoteFileSystem) {
        self.cacheRoot = cacheRoot
        self.fileSystem = fileSystem
    }

    /// The file being shown, for iOS's `quickLookPreview`.
    public var url: URL? {
        if case .ready(let url) = state { return url }
        return nil
    }

    /// What a Mac's panel shows now: while a file comes down, what it showed before, if anything.
    public var shown: Shown? {
        switch state {
        case .ready(let url): subject.map { .file(url, $0) }
        case .icon(let row): .icon(row)
        case .failed: subject.map { .icon($0) }
        case .fetching: previous
        case nil: nil
        }
    }

    func begin(_ row: FileRow) {
        let showing = shown
        stopFetch()
        subject = row
        guard row.type == .file || row.type == .symlink else {
            settle(.icon(row), copy: nil)
            return
        }
        guard let size = row.size, size <= Self.sizeLimit else {
            let limit = ByteCountFormatter.string(fromByteCount: Int64(Self.sizeLimit), countStyle: .file)
            settle(.failed(L10n.text("files.quickLook.tooLarge \(limit)")), copy: nil)
            return
        }
        let folder = cacheRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        // A name that cannot be a file here was refused when listed. What is left can still hold control characters, made safe.
        let target = folder.appendingPathComponent(SafeName.localName(forRemote: row.displayName) ?? "preview")
        self.folder = folder
        previous = showing
        state = .fetching(name: row.displayName, fraction: 0)
        let (fileSystem, path, token) = (fileSystem, row.path, UUID())
        self.token = token
        task = Task { [weak self] in
            do {
                try await Self.fetch(path, size: size, to: target, from: fileSystem) { fraction in
                    Task { @MainActor in self?.progressed(fraction, token: token) }
                }
                try Task.checkCancellation()
                self?.finished(.ready(target), token: token)
            } catch where error is CancellationError || (error as? HostLinkError) == .cancelled {
                return
            } catch {
                self?.finished(.failed(String(describing: error)), token: token)
            }
        }
    }

    private func finished(_ next: State, token: UUID) {
        guard self.token == token else { return }
        self.token = nil
        task = nil
        let fetched = folder
        folder = nil
        if case .ready = next {
            settle(next, copy: fetched)
        } else {
            remove(fetched)
            settle(next, copy: nil)
        }
    }

    /// Where a look comes to rest, with the copy it shows, if any. The one shown before goes.
    private func settle(_ next: State, copy: URL?) {
        if let shownFolder, shownFolder != copy { remove(shownFolder) }
        shownFolder = copy
        previous = nil
        state = next
    }

    /// Ends the preview, or the fetch, and removes what was fetched.
    public func end() {
        stopFetch()
        remove(shownFolder)
        shownFolder = nil
        previous = nil
        state = nil
        subject = nil
    }

    /// A fetch that will not be shown, and its folder.
    private func stopFetch() {
        task?.cancel()
        task = nil
        token = nil
        remove(folder)
        folder = nil
    }

    private func remove(_ folder: URL?) {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private func progressed(_ fraction: Double, token: UUID) {
        guard self.token == token, case .fetching(let name, _) = state else { return }
        state = .fetching(name: name, fraction: fraction)
    }

    private nonisolated static func fetch(
        _ path: RemotePath, size: UInt64, to target: URL, from fileSystem: () async throws -> any RemoteFileSystem,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let folder = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let made = FileManager.default.createFile(
            atPath: target.path, contents: nil, attributes: [.posixPermissions: 0o600]
        )
        guard made else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: target)
        defer { try? handle.close() }
        let reader = try await fileSystem().openRead(path, offset: 0)
        var written: UInt64 = 0
        do {
            while let chunk = try await reader.read() {
                try Task.checkCancellation()
                written += UInt64(chunk.count)
                // The size it had when listed is the bound: a file that grows past it is not fetched on.
                guard written <= sizeLimit else { throw CocoaError(.fileReadTooLarge) }
                try handle.write(contentsOf: chunk)
                progress(size > 0 ? min(1, Double(written) / Double(size)) : 1)
            }
        } catch {
            await reader.close()
            throw error
        }
        await reader.close()
    }
}

/// The keys of a focused file list: Space looks, and Space again stops looking; on a Mac ⌘↓ opens, on iOS Return does.
extension FileBrowserModel {
    private var singleSelection: FileRow? {
        let rows = selectedRows
        return rows.count == 1 ? rows.first : nil
    }

    /// Space: the selected file in Quick Look, or the look ended if one is up or on its way. On iOS a folder has nothing to look
    /// at. A Mac's panel shows one by its icon, as the Finder's does (`foldersToo`).
    public func toggleQuickLook(foldersToo: Bool = false) {
        if quickLook.state != nil {
            quickLook.end()
        } else if let row = singleSelection, foldersToo || !row.isDirectory {
            quickLook.begin(row)
        }
    }

    /// From a row's menu, where there is no selection to speak of, as on iOS.
    public func beginQuickLook(_ row: FileRow) {
        guard !row.isDirectory else { return }
        quickLook.begin(row)
    }

    /// While a look is up or on its way, the selection moving moves it, to the next row, or ends it if what is selected now is not
    /// one row. A big file left behind stops coming down. With `foldersToo`, a Mac's, a folder is looked at by its icon and the
    /// panel stays up, as in the Finder; on iOS it ends the look.
    public func quickLookFollowsSelection(foldersToo: Bool = false) {
        guard quickLook.state != nil else { return }
        guard let row = singleSelection, foldersToo || !row.isDirectory else { return quickLook.end() }
        if row.path != quickLook.subject?.path { quickLook.begin(row) }
    }

    /// The selected folder opened, or the selected file previewed, as a double click would: Return on iOS, ⌘↓ or ⌘O on a Mac.
    public func openSelection() {
        if let row = singleSelection { open(row) }
    }
}

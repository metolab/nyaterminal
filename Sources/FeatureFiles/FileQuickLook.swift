import DesignSystem
import Domain
import Foundation
import HostLink
import Observation
import Transfers

/// The system's Quick Look for a file on a machine. The file is fetched first, into a cache private to the app, one at a time and
/// bounded, and removed when the preview closes.
@MainActor
@Observable
public final class FileQuickLook {
    public enum State: Equatable {
        case fetching(name: String, fraction: Double)
        case ready(URL)
        case failed(String)
    }

    /// A file is fetched whole before the system can show it, so a big one would be a long wait and that much disk.
    public nonisolated static let sizeLimit: UInt64 = 64 * 1024 * 1024

    public private(set) var state: State?
    /// The file being fetched or shown.
    public private(set) var subject: RemotePath?

    @ObservationIgnored private let fileSystem: @Sendable () async throws -> any RemoteFileSystem
    @ObservationIgnored private let cacheRoot: URL
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var folder: URL?
    /// The current fetch's. One that was ended, or replaced by a newer one, says nothing about the preview showing now.
    @ObservationIgnored private var token: UUID?

    init(cacheRoot: URL, fileSystem: @escaping @Sendable () async throws -> any RemoteFileSystem) {
        self.cacheRoot = cacheRoot
        self.fileSystem = fileSystem
    }

    /// The file being shown, for `quickLookPreview`.
    public var url: URL? {
        if case .ready(let url) = state { return url }
        return nil
    }

    func begin(_ row: FileRow) {
        end()
        guard let size = row.size, size <= Self.sizeLimit else {
            let limit = ByteCountFormatter.string(fromByteCount: Int64(Self.sizeLimit), countStyle: .file)
            state = .failed(L10n.text("files.quickLook.tooLarge \(limit)"))
            return
        }
        let folder = cacheRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        // A name that cannot be a file here was refused when listed. What is left can still hold control characters, made safe.
        let target = folder.appendingPathComponent(SafeName.localName(forRemote: row.displayName) ?? "preview")
        self.folder = folder
        subject = row.path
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
        state = next
    }

    /// Ends the preview, or the fetch, and removes what was fetched.
    public func end() {
        task?.cancel()
        task = nil
        token = nil
        state = nil
        subject = nil
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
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

/// The keys of a focused file list: Return opens, Space looks.
extension FileBrowserModel {
    private var singleSelection: FileRow? {
        let rows = selectedRows
        return rows.count == 1 ? rows.first : nil
    }

    /// Space: the selected file in Quick Look, or the preview closed if it is up. A folder has nothing to look at.
    public func toggleQuickLook() {
        if quickLook.state != nil {
            quickLook.end()
        } else if let row = singleSelection, !row.isDirectory {
            quickLook.begin(row)
        }
    }

    /// From a row's menu, where there is no selection to speak of, as on iOS.
    public func beginQuickLook(_ row: FileRow) {
        guard !row.isDirectory else { return }
        quickLook.begin(row)
    }

    /// While a look is up or on its way, the selection moving moves it, to the next file, or ends it if what is selected now is not
    /// one file. A big file left behind stops coming down.
    public func quickLookFollowsSelection() {
        guard quickLook.state != nil else { return }
        guard let row = singleSelection, !row.isDirectory else { return quickLook.end() }
        if row.path != quickLook.subject { quickLook.begin(row) }
    }

    /// Return: the selected folder opened, or the selected file previewed, as a double click would.
    public func openSelection() {
        if let row = singleSelection { open(row) }
    }
}

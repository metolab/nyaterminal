import Foundation
import HostLink
import Transfers

/// Making folders, renaming and deleting, each followed by a fresh listing.
extension FileBrowserModel {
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
}

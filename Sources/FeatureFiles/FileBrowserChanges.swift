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
        // What was made or renamed is selected once it is listed, as the Finder selects it.
        await act(on: path.value, selecting: path.appending(entry.text)) { fileSystem in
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

    private func act(
        on path: String, selecting: RemotePath? = nil, _ body: @Sendable (any RemoteFileSystem) async throws -> Void
    ) async {
        var done = false
        do {
            let fileSystem = try await fileSystem()
            try await body(fileSystem)
            done = true
        } catch {
            actionFailure = FileBrowserFailure(error, path: path)
        }
        reload()
        // After the reload, whose start forgets any row to select.
        if done { selectAfterLoad = selecting }
    }
}

import Foundation
import Transfers

/// What goes to and from the machine, through the app's transfers.
extension FileBrowserModel {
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
}

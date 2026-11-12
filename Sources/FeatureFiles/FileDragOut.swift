import Domain
import Foundation
import Transfers
import UniformTypeIdentifiers

/// A row dragged out of the app, to the Finder or to another app. The file comes down when it is dropped, through the same temporary
/// name and queue as any other download, into a directory that the system is told it may take it from. The system copies the file
/// when it likes, so that directory cannot go right away: making the next one sweeps those over an hour old (`LocalStaging`). On iOS
/// an item provider; a Mac's table drags a file promise (`FileDragPromise`), which ends in the same download.
@MainActor
enum FileDragOut {
    static func provider(for row: FileRow, model: FileBrowserModel) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = row.displayName
        let (machine, transfers) = (model.machine, model.dependencies.transfers)
        let type = row.isDirectory ? UTType.folder.identifier : UTType.data.identifier
        provider.registerFileRepresentation(forTypeIdentifier: type, fileOptions: [], visibility: .all) { completion in
            Task {
                do {
                    completion(try await stage(row, machine: machine, transfers: transfers), false, nil)
                } catch {
                    completion(nil, false, error)
                }
            }
            return nil
        }
        return provider
    }

    /// The row downloaded into a directory of its own, where it can be taken from.
    nonisolated static func stage(_ row: FileRow, machine: MachineID, transfers: TransferCenter) async throws -> URL {
        let directory = try LocalStaging.dragOut.makeDirectory()
        let request = TransferRequest.download(remote: row.path, toDirectory: directory, policy: .overwrite)
        let id = await transfers.enqueue(request, on: machine)
        for await records in await transfers.updates() {
            guard let record = records.first(where: { $0.id == id }), record.state.isFinal else { continue }
            guard record.state == .finished, let local = SafeName.localName(forRemote: row.name) else { break }
            return directory.appendingPathComponent(local)
        }
        throw CocoaError(.fileReadUnknown)
    }
}

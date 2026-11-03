import Domain
import Foundation
import Transfers
import UniformTypeIdentifiers

/// A row dragged out of the app, to the Finder or to another app. The file comes down when it is dropped, through the same temporary
/// name and queue as any other download, into a directory that the system is told it may take it from. The system copies the file
/// when it likes, so that directory cannot go right away: making the next one sweeps those over an hour old (`LocalStaging`).
@MainActor
enum FileDragOut {
    static func provider(for row: FileRow, model: FileBrowserModel) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = row.displayName
        let (machine, transfers) = (model.machine, model.dependencies.transfers)
        let remote = row.path
        let type = row.isDirectory ? UTType.folder.identifier : UTType.data.identifier
        provider.registerFileRepresentation(forTypeIdentifier: type, fileOptions: [], visibility: .all) { completion in
            Task {
                do {
                    let directory = try LocalStaging.dragOut.makeDirectory()
                    let id = await transfers.enqueue(
                        .download(remote: remote, toDirectory: directory, policy: .overwrite), on: machine
                    )
                    let result = await waitForResult(id, machine: machine, transfers: transfers, name: row.name,
                        directory: directory)
                    completion(result, false, result == nil ? CocoaError(.fileReadUnknown) : nil)
                } catch {
                    completion(nil, false, error)
                }
            }
            return nil
        }
        return provider
    }

    private static func waitForResult(
        _ id: TransferID, machine: MachineID, transfers: TransferCenter, name: String, directory: URL
    ) async -> URL? {
        for await records in await transfers.updates() {
            guard let record = records.first(where: { $0.id == id }), record.state.isFinal else { continue }
            guard record.state == .finished, let local = SafeName.localName(forRemote: name) else { return nil }
            return directory.appendingPathComponent(local)
        }
        return nil
    }
}

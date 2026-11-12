#if canImport(AppKit)
import AppKit
import Domain
import os
import Transfers
import UniformTypeIdentifiers

/// A row dragged out of a Mac's table, as the Finder drags a file: a promise, which wherever it is dropped asks to have written to
/// a place it names. The row comes down as any drag's does (`FileDragOut.stage`) and is moved there. Each row of a selection is
/// one promise, so a selection drags as one.
final class FileDragPromise: NSFilePromiseProvider, NSFilePromiseProviderDelegate {
    private let row: FileRow
    private let machine: MachineID
    private let transfers: TransferCenter
    /// Its own: writing waits for the download, which the main queue must not.
    private let queue = OperationQueue()

    @MainActor init(row: FileRow, model: FileBrowserModel) {
        self.row = row
        machine = model.machine
        transfers = model.dependencies.transfers
        super.init()
        fileType = row.isDirectory ? UTType.folder.identifier : UTType.data.identifier
        delegate = self
    }

    @MainActor func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        SafeName.localName(forRemote: row.name) ?? "file"
    }

    @MainActor func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue {
        queue
    }

    func filePromiseProvider(
        _ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void
    ) {
        let staged = OSAllocatedUnfairLock<Result<URL, any Error>?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        let (row, machine, transfers) = (row, machine, transfers)
        Task {
            let result: Result<URL, any Error>
            do {
                result = .success(try await FileDragOut.stage(row, machine: machine, transfers: transfers))
            } catch {
                result = .failure(error)
            }
            staged.withLock { $0 = result }
            done.signal()
        }
        done.wait()
        do {
            guard let local = try staged.withLock({ $0 })?.get() else { throw CocoaError(.fileReadUnknown) }
            try FileManager.default.moveItem(at: local, to: url)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }
}
#endif

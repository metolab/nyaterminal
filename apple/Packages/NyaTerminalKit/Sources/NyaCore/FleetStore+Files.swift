import Foundation

extension FleetStore {
    // MARK: - File RPC & Transfer Queue Convenience

    public func listDir(nodeId: String, path: String) async throws -> CoreListDirResult {
        try await fileBackend.listDir(nodeId: nodeId, path: path)
    }

    public func readFileRange(
        nodeId: String,
        path: String,
        offset: UInt64 = 0,
        length: UInt32 = 262_144,
        confinedRoot: String? = nil
    ) async throws -> CoreReadFileResult {
        try await fileBackend.readFileRange(
            nodeId: nodeId,
            path: path,
            offset: offset,
            length: length,
            confinedRoot: confinedRoot
        )
    }

    public func createDir(nodeId: String, path: String) async throws {
        try await fileBackend.createDir(nodeId: nodeId, path: path)
    }

    public func uploadFile(
        nodeId: String,
        localPath: String,
        remotePath: String,
        policy: String = "rename"
    ) async throws -> CoreUploadResult {
        try await fileBackend.uploadFile(
            nodeId: nodeId,
            localPath: localPath,
            remotePath: remotePath,
            policy: policy
        )
    }

    public func uploadBytes(
        nodeId: String,
        data: Data,
        fileName: String,
        remotePath: String,
        policy: String = "rename"
    ) async throws -> CoreUploadResult {
        try await fileBackend.uploadBytes(
            nodeId: nodeId,
            data: data,
            fileName: fileName,
            remotePath: remotePath,
            policy: policy
        )
    }

    public func downloadFile(
        nodeId: String,
        remotePath: String,
        localPath: String,
        trackTransfer: Bool = true
    ) async throws -> UInt64 {
        try await fileBackend.downloadFile(
            nodeId: nodeId,
            remotePath: remotePath,
            localPath: localPath,
            trackTransfer: trackTransfer
        )
    }
}

/// Non-isolated, thread-safe `FileBackendProtocol` adapter over native async UniFFI `NyaTerminalClient`
/// + `TransferQueue`. Uses Rust's native async methods without blocking GCD/Swift threads, while
/// routing `listDirBlocking`/`downloadFileBlocking` (used by AppKit pasteboard callbacks) to Rust's
/// dedicated blocking helpers.
internal final class FleetFileBackend: FileBackendProtocol, @unchecked Sendable {
    private let client: NyaTerminalClient?
    private let transfers: TransferQueue

    init(client: NyaTerminalClient?, transfers: TransferQueue) {
        self.client = client
        self.transfers = transfers
    }

    func listDir(nodeId: String, path: String) async throws -> CoreListDirResult {
        guard let client else { throw FileInfraError.backendUnavailable }
        return try await client.listDir(nodeId: nodeId, path: path)
    }

    func readFileRange(
        nodeId: String,
        path: String,
        offset: UInt64,
        length: UInt32,
        confinedRoot: String?
    ) async throws -> CoreReadFileResult {
        guard let client else { throw FileInfraError.backendUnavailable }
        return try await client.readFileRange(
            nodeId: nodeId,
            path: path,
            offset: offset,
            length: length,
            confinedRoot: confinedRoot
        )
    }

    func readFileRange(
        nodeId: String,
        path: String,
        offset: UInt64,
        length: UInt32
    ) async throws -> CoreReadFileResult {
        try await readFileRange(
            nodeId: nodeId,
            path: path,
            offset: offset,
            length: length,
            confinedRoot: nil
        )
    }

    func createDir(nodeId: String, path: String) async throws {
        guard let client else { throw FileInfraError.backendUnavailable }
        try await client.createDir(nodeId: nodeId, path: path)
    }

    func uploadFile(
        nodeId: String,
        localPath: String,
        remotePath: String,
        policy: String
    ) async throws -> CoreUploadResult {
        guard let client else { throw FileInfraError.backendUnavailable }
        let name = URL(fileURLWithPath: localPath).lastPathComponent
        let txId = await MainActor.run {
            transfers.begin(nodeId: nodeId, fileName: name, remotePath: remotePath, direction: .upload)
        }
        do {
            let res = try await client.uploadFile(
                nodeId: nodeId,
                localPath: localPath,
                remotePath: remotePath,
                policy: policy
            )
            await MainActor.run { transfers.complete(id: txId, bytes: res.bytesWritten) }
            return res
        } catch {
            let msg = error.nyaDisplayMessage
            await MainActor.run { transfers.fail(id: txId, error: msg) }
            throw error
        }
    }

    func uploadBytes(
        nodeId: String,
        data: Data,
        fileName: String,
        remotePath: String,
        policy: String
    ) async throws -> CoreUploadResult {
        guard let client else { throw FileInfraError.backendUnavailable }
        let txId = await MainActor.run {
            transfers.begin(nodeId: nodeId, fileName: fileName, remotePath: remotePath, direction: .upload)
        }
        do {
            let res = try await client.uploadBytes(
                nodeId: nodeId,
                data: data,
                remotePath: remotePath,
                policy: policy
            )
            await MainActor.run { transfers.complete(id: txId, bytes: res.bytesWritten) }
            return res
        } catch {
            let msg = error.nyaDisplayMessage
            await MainActor.run { transfers.fail(id: txId, error: msg) }
            throw error
        }
    }

    func downloadFile(
        nodeId: String,
        remotePath: String,
        localPath: String,
        trackTransfer: Bool
    ) async throws -> UInt64 {
        guard let client else { throw FileInfraError.backendUnavailable }
        let name = URL(fileURLWithPath: remotePath).lastPathComponent
        let txId: UUID? = trackTransfer
            ? await MainActor.run {
                transfers.begin(nodeId: nodeId, fileName: name, remotePath: remotePath, direction: .download)
            }
            : nil
        do {
            let n = try await client.downloadFile(
                nodeId: nodeId,
                remotePath: remotePath,
                localPath: localPath
            )
            if let txId {
                await MainActor.run { transfers.complete(id: txId, bytes: n) }
            }
            return n
        } catch {
            if let txId {
                let msg = error.nyaDisplayMessage
                await MainActor.run { transfers.fail(id: txId, error: msg) }
            }
            throw error
        }
    }

    func listDirBlocking(nodeId: String, path: String) throws -> CoreListDirResult {
        guard let client else { throw FileInfraError.backendUnavailable }
        return try client.listDirBlocking(nodeId: nodeId, path: path)
    }

    func downloadFileBlocking(
        nodeId: String,
        remotePath: String,
        localPath: String,
        trackTransfer: Bool
    ) throws -> UInt64 {
        guard let client else { throw FileInfraError.backendUnavailable }
        let name = URL(fileURLWithPath: remotePath).lastPathComponent
        let txId = trackTransfer ? UUID() : nil
        if let txId {
            let q = transfers
            Task { @MainActor in
                q.begin(id: txId, nodeId: nodeId, fileName: name, remotePath: remotePath, direction: .download)
            }
        }
        do {
            let n = try client.downloadFileBlocking(
                nodeId: nodeId,
                remotePath: remotePath,
                localPath: localPath
            )
            if let txId {
                let q = transfers
                Task { @MainActor in q.complete(id: txId, bytes: n) }
            }
            return n
        } catch {
            if let txId {
                let q = transfers
                let msg = error.nyaDisplayMessage
                Task { @MainActor in q.fail(id: txId, error: msg) }
            }
            throw error
        }
    }
}

import os
import Foundation
import HostLink
import SSHKit

/// Tracks whether the SFTP connection is in use, to know when it can close.
final class SFTPUsage: Sendable {
    private struct State {
        var active = 0
        var lastUsed = ContinuousClock.now
    }

    private let state = LockIsolated(State())

    func begin() {
        state.withLock { $0.active += 1 }
    }

    func end() {
        state.withLock {
            $0.active -= 1
            $0.lastUsed = .now
        }
    }

    func touch() {
        state.withLock { $0.lastUsed = .now }
    }

    func isIdle(for duration: Duration) -> Bool {
        state.withLock { $0.active == 0 && ContinuousClock.now - $0.lastUsed >= duration }
    }
}

/// A small lock-protected box, since `Mutex` needs a newer OS than the deployment target.
final class LockIsolated<Value: Sendable>: Sendable {
    private let lock: OSAllocatedUnfairLock<Value>

    init(_ value: Value) {
        lock = OSAllocatedUnfairLock(uncheckedState: value)
    }

    func withLock<Result: Sendable>(_ body: @Sendable (inout Value) -> Result) -> Result {
        lock.withLock(body)
    }
}

/// `RemoteFileSystem` over the pool's dedicated SFTP connection. Each call gets the current client,
/// so after a disconnect, or after its subsystem ended, the next call reconnects.
struct SSHRemoteFileSystem: RemoteFileSystem {
    let pool: ConnectionPool
    /// The client of the last call made through this, which is the one to give up on if that call stopped answering.
    private let lastClient = LockIsolated<SFTPClient?>(nil)

    init(pool: ConnectionPool) {
        self.pool = pool
    }

    private func client() async throws -> (client: SFTPClient, lease: SFTPLease) {
        let (client, lease) = try await pool.sftpClient()
        lastClient.withLock { $0 = client }
        return (client, lease)
    }

    /// A call past its bound means a subsystem that stopped answering: its connection goes, and with it what queued behind.
    private func perform<Value>(_ body: (SFTPClient) async throws -> Value) async throws -> Value {
        try await mappingErrors {
            let (client, lease) = try await client()
            defer { lease.end() }
            do {
                return try await body(client)
            } catch SSHError.timedOut(let label) {
                await pool.abandonSFTP(client)
                throw SSHError.timedOut(label)
            }
        }
    }

    /// A call past its deadline stays at the head of the subsystem's queue, and every call after it would wait behind it: the
    /// connection is given up, as `perform` does. Opening a file is not a `perform`, as its handle outlives the call.
    private func abandonIfTimedOut(_ client: SFTPClient, _ error: any Error) async {
        if case SSHError.timedOut = error { await pool.abandonSFTP(client) }
    }

    func home() async throws -> RemotePath {
        RemotePath(bytes: try await perform { try await $0.realPath(SFTPPath(".")) }.bytes)
    }

    func list(_ path: RemotePath) async throws -> [RemoteDirectoryEntry] {
        try await perform { client in
            try await client.list(path.sftp).map {
                RemoteDirectoryEntry(rawName: $0.rawName, attributes: RemoteFileAttributes($0.attributes))
            }
        }
    }

    func list(_ path: RemotePath, limit: Int) async throws -> RemoteDirectoryListing {
        try await perform { client in
            let listing = try await client.list(path.sftp, limit: limit)
            return RemoteDirectoryListing(
                entries: listing.entries.map {
                    RemoteDirectoryEntry(rawName: $0.rawName, attributes: RemoteFileAttributes($0.attributes))
                },
                isTruncated: listing.isTruncated
            )
        }
    }

    func stat(_ path: RemotePath) async throws -> RemoteFileAttributes {
        RemoteFileAttributes(try await perform { try await $0.stat(path.sftp) })
    }

    func lstat(_ path: RemotePath) async throws -> RemoteFileAttributes {
        RemoteFileAttributes(try await perform { try await $0.lstat(path.sftp) })
    }

    func openRead(_ path: RemotePath, offset: UInt64) async throws -> any RemoteFileReader {
        try await mappingErrors {
            let (client, lease) = try await client()
            do {
                return PooledFileReader(reader: try await client.openRead(path.sftp, offset: offset), lease: lease)
            } catch {
                await abandonIfTimedOut(client, error)
                lease.end()
                throw error
            }
        }
    }

    func openWrite(
        _ path: RemotePath, mode: RemoteWriteMode, permissions: UInt32
    ) async throws -> any RemoteFileWriter {
        try await mappingErrors {
            let (client, lease) = try await client()
            let (sftpMode, offset): (SFTPWriteMode, UInt64) = switch mode {
            case .truncate: (.truncate, 0)
            case .createNew: (.createNew, 0)
            case .append: (.append, 0)
            case .resume(let offset): (.existing, offset)
            }
            do {
                let writer = try await client.openWrite(path.sftp, mode: sftpMode, permissions: permissions,
                    offset: offset)
                return PooledFileWriter(writer: writer, lease: lease)
            } catch {
                await abandonIfTimedOut(client, error)
                lease.end()
                throw error
            }
        }
    }

    func makeDirectory(_ path: RemotePath, permissions: UInt32) async throws {
        try await perform { try await $0.makeDirectory(path.sftp, permissions: permissions) }
    }

    func rename(_ source: RemotePath, to target: RemotePath, overwrite: Bool) async throws {
        try await perform { try await $0.rename(source.sftp, to: target.sftp, overwrite: overwrite) }
    }

    func setPermissions(_ path: RemotePath, permissions: UInt32) async throws {
        try await perform { try await $0.setPermissions(path.sftp, permissions: permissions) }
    }

    func removeFile(_ path: RemotePath) async throws {
        try await perform { try await $0.removeFile(path.sftp) }
    }

    func removeDirectory(_ path: RemotePath) async throws {
        try await perform { try await $0.removeDirectory(path.sftp) }
    }

    func abandonConnection() async {
        guard let client = lastClient.withLock({ $0 }) else { return }
        await pool.abandonSFTP(client)
    }
}

/// Marks the SFTP connection in use for as long as a call runs or a file is open. Begun by the pool as it hands the client out.
final class SFTPLease: Sendable {
    private let usage: SFTPUsage
    private let ended = LockIsolated(false)

    init(_ usage: SFTPUsage) {
        self.usage = usage
        usage.begin()
    }

    func end() {
        let first = ended.withLock { ended in
            defer { ended = true }
            return !ended
        }
        if first { usage.end() }
    }

    deinit {
        end()
    }
}

private struct PooledFileReader: RemoteFileReader {
    let reader: SFTPFileReader
    let lease: SFTPLease

    func read() async throws -> Data? {
        try await mappingErrors { try await reader.read() }
    }

    func close() async {
        await reader.close()
        lease.end()
    }
}

private struct PooledFileWriter: RemoteFileWriter {
    let writer: SFTPFileWriter
    let lease: SFTPLease

    func write(_ data: Data) async throws {
        try await mappingErrors { try await writer.write(data) }
    }

    func finish() async throws {
        defer { lease.end() }
        try await mappingErrors { try await writer.finish() }
    }

    func close() async {
        await writer.close()
        lease.end()
    }
}

extension RemoteFileAttributes {
    init(_ source: SFTPAttributes) {
        let type: RemoteFileType = switch source.kind {
        case .file: .file
        case .directory: .directory
        case .symlink: .symlink
        case .other, .unknown: .other
        }
        self.init(
            type: type,
            size: source.size,
            permissions: source.permissions,
            modified: source.modified.map { Date(timeIntervalSince1970: TimeInterval($0)) },
            accessed: source.accessed.map { Date(timeIntervalSince1970: TimeInterval($0)) },
            uid: source.uid,
            gid: source.gid
        )
    }
}

private extension RemotePath {
    var sftp: SFTPPath { SFTPPath(bytes: bytes) }
}

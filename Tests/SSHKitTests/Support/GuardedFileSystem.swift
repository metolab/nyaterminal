import Foundation
import HostLink

/// A file system that refuses every path outside the given roots, before it reaches the server. Everything that writes, renames or
/// deletes on a real machine in a test goes through this, so a bug in a test or in the code under test fails it instead of destroying
/// something on `lyn`. A refusal goes to the log, and `TerminalLab.finish` fails on any.
struct GuardedFileSystem: RemoteFileSystem {
    let inner: any RemoteFileSystem
    let roots: [String]
    let log: LinkLog?

    private func allowed(_ path: RemotePath) async throws {
        let parts = path.value.split(separator: "/", omittingEmptySubsequences: true)
        let isUnder = roots.contains { root in
            // macOS has /tmp as a link to /private/tmp, and the server may say either.
            [root, "/private" + root].contains { path.value == $0 || path.value.hasPrefix($0 + "/") }
        }
        if path.isAbsolute, isUnder, !parts.contains(".."), !parts.contains(".") { return }
        await log?.refuse("file system: \(path.value)")
        throw HostLinkError.protocolFailure("refused a path outside the test's directory: \(path.value)")
    }

    func home() async throws -> RemotePath { try await inner.home() }

    func abandonConnection() async { await inner.abandonConnection() }

    func list(_ path: RemotePath) async throws -> [RemoteDirectoryEntry] {
        try await allowed(path)
        return try await inner.list(path)
    }

    func list(_ path: RemotePath, limit: Int) async throws -> RemoteDirectoryListing {
        try await allowed(path)
        return try await inner.list(path, limit: limit)
    }

    func stat(_ path: RemotePath) async throws -> RemoteFileAttributes {
        try await allowed(path)
        return try await inner.stat(path)
    }

    func lstat(_ path: RemotePath) async throws -> RemoteFileAttributes {
        try await allowed(path)
        return try await inner.lstat(path)
    }

    func openRead(_ path: RemotePath, offset: UInt64) async throws -> any RemoteFileReader {
        try await allowed(path)
        return try await inner.openRead(path, offset: offset)
    }

    func openWrite(_ path: RemotePath, mode: RemoteWriteMode, permissions: UInt32) async throws -> any RemoteFileWriter {
        try await allowed(path)
        return try await inner.openWrite(path, mode: mode, permissions: permissions)
    }

    func makeDirectory(_ path: RemotePath, permissions: UInt32) async throws {
        try await allowed(path)
        try await inner.makeDirectory(path, permissions: permissions)
    }

    func rename(_ source: RemotePath, to target: RemotePath, overwrite: Bool) async throws {
        try await allowed(source)
        try await allowed(target)
        try await inner.rename(source, to: target, overwrite: overwrite)
    }

    func setPermissions(_ path: RemotePath, permissions: UInt32) async throws {
        try await allowed(path)
        try await inner.setPermissions(path, permissions: permissions)
    }

    func removeFile(_ path: RemotePath) async throws {
        try await allowed(path)
        try await inner.removeFile(path)
    }

    func removeDirectory(_ path: RemotePath) async throws {
        try await allowed(path)
        try await inner.removeDirectory(path)
    }
}

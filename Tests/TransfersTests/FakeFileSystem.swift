import Domain
import Foundation
import HostLink
@testable import Transfers

/// A remote file system in memory, with the failures a real one has. A "connection" ends when `disconnect` runs: everything open on
/// it fails from then on, and the next `fileSystem` call gets a new one, unless the machine is said to be down.
final class FakeRemote: FileSystemProviding, @unchecked Sendable {
    struct Node {
        var data = Data()
        var type: RemoteFileType = .file
        var permissions: UInt32 = 0o644
        var modified = Date(timeIntervalSince1970: 1_700_000_000)
    }

    private let lock = NSLock()
    private var nodes: [String: Node] = ["/": Node(type: .directory, permissions: 0o755), "/home": Node(type: .directory)]
    private var generation = 0
    private var isDown = false
    private var failures: [@Sendable (String, String) -> HostLinkError?] = []
    /// After this many more written bytes, the connection dies.
    private var dieAfterBytes: Int?
    private(set) var connectionsMade = 0
    private(set) var operations: [String] = []
    private(set) var denied: Set<String> = []
    var delayPerChunk: Duration?
    /// After this many more bytes, reads and writes wait until `release`, so that a test can act in the middle of a transfer. Without
    /// this it raced the transfer, and now and then the transfer won.
    private var stallAfterBytes: Int?
    private var isStalled = false
    /// Giving up the connection does not help: every new one stalls too.
    private var stallsForever = false
    /// How many times a caller gave up a connection that stopped answering.
    private(set) var abandons = 0

    func locked<Value>(_ body: () throws -> Value) rethrows -> Value {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: Setting it up

    func addFile(_ path: String, _ data: Data, permissions: UInt32 = 0o644) {
        locked { nodes[path] = Node(data: data, permissions: permissions) }
    }

    func addDirectory(_ path: String, permissions: UInt32 = 0o755) {
        locked { nodes[path] = Node(type: .directory, permissions: permissions) }
    }

    /// Linux reports a symlink's own bits as 0777.
    func addSymlink(_ path: String, permissions: UInt32 = 0o777) {
        locked { nodes[path] = Node(type: .symlink, permissions: permissions) }
    }

    func addSpecial(_ path: String) {
        locked { nodes[path] = Node(type: .other) }
    }

    func deny(_ path: String) {
        _ = locked { denied.insert(path) }
    }

    func node(_ path: String) -> Node? {
        locked { nodes[path] }
    }

    func touch(_ path: String, data: Data? = nil) {
        locked {
            nodes[path]?.modified = Date()
            if let data { nodes[path]?.data = data }
        }
    }

    var paths: [String] {
        locked { nodes.keys.sorted() }
    }

    /// Everything open dies now. New connections work, unless `isDown`.
    func disconnect() {
        locked { generation += 1 }
    }

    func setDown(_ down: Bool) {
        locked {
            isDown = down
            if down { generation += 1 }
        }
    }

    func stallAfter(bytes: Int) {
        locked { stallAfterBytes = bytes }
    }

    func release() {
        locked {
            isStalled = false
            stallAfterBytes = nil
        }
    }

    /// Has the transfer reached the stall?
    var hasStalled: Bool { locked { isStalled || stallsForever } }

    func stallForever() {
        locked { stallsForever = true }
    }

    /// As a real connection does when it is ended: what was stuck on it fails, and the next one is new.
    func abandon() {
        locked {
            abandons += 1
            isStalled = false
            generation += 1
        }
    }

    /// Waits while stalled. A cancelled transfer ends here, as it would on a slow link.
    func waitWhileStalled() async throws {
        while hasStalled { try await Task.sleep(for: .milliseconds(1)) }
    }

    func dieAfter(bytes: Int) {
        locked { dieAfterBytes = bytes }
    }

    /// Each call's name and path go through this first.
    func failWhen(_ rule: @escaping @Sendable (String, String) -> HostLinkError?) {
        locked { failures.append(rule) }
    }

    func clearFailures() {
        locked { failures = [] }
    }

    // MARK: The provider

    func fileSystem(for machine: MachineID) async throws -> any RemoteFileSystem {
        try locked {
            guard !isDown else { throw HostLinkError.networkUnreachable("down") }
            connectionsMade += 1
            return FakeFileSystem(remote: self, generation: generation)
        }
    }

    // MARK: What the file system calls

    func check(_ generation: Int, _ name: String, _ path: String) throws {
        let rules = try locked {
            operations.append("\(name) \(path)")
            guard generation == self.generation else { throw HostLinkError.disconnected("connection died") }
            if denied.contains(path) { throw HostLinkError.fileSystem(.permissionDenied, path: path) }
            return failures
        }
        // Outside the lock, as a rule may change the file system.
        for rule in rules {
            if let error = rule(name, path) { throw error }
        }
    }

    func countWritten(_ count: Int) {
        locked {
            if let left = stallAfterBytes {
                if left - count <= 0 {
                    stallAfterBytes = nil
                    isStalled = true
                } else {
                    stallAfterBytes = left - count
                }
            }
            guard let left = dieAfterBytes else { return }
            if left - count <= 0 {
                dieAfterBytes = nil
                generation += 1
            } else {
                dieAfterBytes = left - count
            }
        }
    }

    func update(_ body: (inout [String: Node]) throws -> Void) rethrows {
        try locked { try body(&nodes) }
    }
}

struct FakeFileSystem: RemoteFileSystem {
    let remote: FakeRemote
    let generation: Int

    func abandonConnection() async { remote.abandon() }

    func home() async throws -> RemotePath {
        try remote.check(generation, "home", "")
        return RemotePath("/home")
    }

    func list(_ path: RemotePath) async throws -> [RemoteDirectoryEntry] {
        try remote.check(generation, "list", path.value)
        return try remote.locked {
            guard let node = remote.nodeUnlocked(path.value) else { throw HostLinkError.fileSystem(.notFound, path: path.value) }
            guard node.type == .directory else { throw HostLinkError.fileSystem(.notADirectory, path: path.value) }
            return remote.childrenUnlocked(of: path.value)
        }
    }

    func stat(_ path: RemotePath) async throws -> RemoteFileAttributes {
        try remote.check(generation, "stat", path.value)
        return try attributes(path)
    }

    func lstat(_ path: RemotePath) async throws -> RemoteFileAttributes {
        try remote.check(generation, "lstat", path.value)
        return try attributes(path)
    }

    private func attributes(_ path: RemotePath) throws -> RemoteFileAttributes {
        guard let node = remote.node(path.value) else { throw HostLinkError.fileSystem(.notFound, path: path.value) }
        return RemoteFileAttributes(
            type: node.type, size: UInt64(node.data.count), permissions: node.permissions, modified: node.modified
        )
    }

    func openRead(_ path: RemotePath, offset: UInt64) async throws -> any RemoteFileReader {
        try remote.check(generation, "openRead", path.value)
        guard remote.node(path.value) != nil else { throw HostLinkError.fileSystem(.notFound, path: path.value) }
        return FakeReader(remote: remote, generation: generation, path: path.value, offset: Int(offset))
    }

    func openWrite(_ path: RemotePath, mode: RemoteWriteMode, permissions: UInt32) async throws -> any RemoteFileWriter {
        try remote.check(generation, "openWrite", path.value)
        var offset = 0
        try remote.update { nodes in
            switch mode {
            case .createNew:
                guard nodes[path.value] == nil else { throw HostLinkError.fileSystem(.alreadyExists, path: path.value) }
                nodes[path.value] = FakeRemote.Node(permissions: permissions)
            case .truncate:
                nodes[path.value] = FakeRemote.Node(permissions: permissions)
            case .append:
                offset = nodes[path.value]?.data.count ?? 0
            case .resume(let at):
                guard nodes[path.value] != nil else { throw HostLinkError.fileSystem(.notFound, path: path.value) }
                offset = Int(at)
            }
        }
        return FakeWriter(remote: remote, generation: generation, path: path.value, offset: LockedInt(offset))
    }

    func makeDirectory(_ path: RemotePath, permissions: UInt32) async throws {
        try remote.check(generation, "mkdir", path.value)
        try remote.update { nodes in
            guard nodes[path.value] == nil else { throw HostLinkError.fileSystem(.alreadyExists, path: path.value) }
            nodes[path.value] = FakeRemote.Node(type: .directory, permissions: permissions)
        }
    }

    func rename(_ source: RemotePath, to target: RemotePath, overwrite: Bool) async throws {
        try remote.check(generation, "rename", source.value)
        try remote.update { nodes in
            guard let node = nodes[source.value] else { throw HostLinkError.fileSystem(.notFound, path: source.value) }
            // As OpenSSH does: it only says "failure" for an existing target.
            if nodes[target.value] != nil, !overwrite { throw HostLinkError.fileSystem(.other, path: source.value) }
            nodes[source.value] = nil
            nodes[target.value] = node
        }
    }

    func setPermissions(_ path: RemotePath, permissions: UInt32) async throws {
        try remote.check(generation, "chmod", path.value)
        try remote.update { nodes in
            guard nodes[path.value] != nil else { throw HostLinkError.fileSystem(.notFound, path: path.value) }
            nodes[path.value]?.permissions = permissions
        }
    }

    func removeFile(_ path: RemotePath) async throws {
        try remote.check(generation, "unlink", path.value)
        try remote.update { nodes in
            guard nodes[path.value] != nil else { throw HostLinkError.fileSystem(.notFound, path: path.value) }
            nodes[path.value] = nil
        }
    }

    func removeDirectory(_ path: RemotePath) async throws {
        try remote.check(generation, "rmdir", path.value)
        try remote.update { nodes in
            guard nodes[path.value]?.type == .directory else { throw HostLinkError.fileSystem(.notFound, path: path.value) }
            let prefix = path.value + "/"
            guard !nodes.keys.contains(where: { $0.hasPrefix(prefix) }) else {
                throw HostLinkError.fileSystem(.notEmpty, path: path.value)
            }
            nodes[path.value] = nil
        }
    }
}

extension FakeRemote {
    func nodeUnlocked(_ path: String) -> Node? { nodes[path] }

    func childrenUnlocked(of directory: String) -> [RemoteDirectoryEntry] {
        let prefix = directory.hasSuffix("/") ? directory : directory + "/"
        return nodes.compactMap { path, node -> RemoteDirectoryEntry? in
            guard path.hasPrefix(prefix), path != prefix else { return nil }
            let name = String(path.dropFirst(prefix.count))
            guard !name.contains("/") else { return nil }
            return RemoteDirectoryEntry(name: name, attributes: RemoteFileAttributes(
                type: node.type, size: UInt64(node.data.count), permissions: node.permissions, modified: node.modified
            ))
        }
    }

    /// A directory listing with whatever a hostile server might say in it.
    func hostileEntries(_ names: [String], in directory: String) {
        failWhen { _, _ in nil }
        update { nodes in
            for name in names { nodes[directory + "/" + name] = Node(data: Data("evil".utf8)) }
        }
    }
}

final class LockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int

    init(_ value: Int) {
        self.value = value
    }

    func advance(by count: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let old = value
        value += count
        return old
    }
}

struct FakeReader: RemoteFileReader {
    let remote: FakeRemote
    let generation: Int
    let path: String
    let position: LockedInt

    init(remote: FakeRemote, generation: Int, path: String, offset: Int) {
        self.remote = remote
        self.generation = generation
        self.path = path
        position = LockedInt(offset)
    }

    func read() async throws -> Data? {
        if let delay = remote.delayPerChunk { try await Task.sleep(for: delay) }
        try await remote.waitWhileStalled()
        try remote.check(generation, "read", path)
        let chunk = 64 * 1024
        let offset = position.advance(by: chunk)
        let data = remote.node(path)?.data ?? Data()
        guard offset < data.count else { return nil }
        let slice = data[offset..<min(offset + chunk, data.count)]
        remote.countWritten(slice.count)
        return Data(slice)
    }

    func close() async {}
}

struct FakeWriter: RemoteFileWriter {
    let remote: FakeRemote
    let generation: Int
    let path: String
    let offset: LockedInt

    func write(_ data: Data) async throws {
        if let delay = remote.delayPerChunk { try await Task.sleep(for: delay) }
        try await remote.waitWhileStalled()
        try remote.check(generation, "write", path)
        let at = offset.advance(by: data.count)
        remote.update { nodes in
            var node = nodes[path] ?? FakeRemote.Node()
            if node.data.count < at + data.count { node.data.count = at + data.count }
            node.data.replaceSubrange(at..<at + data.count, with: data)
            nodes[path] = node
        }
        remote.countWritten(data.count)
    }

    func finish() async throws {
        try remote.check(generation, "finish", path)
    }

    func close() async {}
}

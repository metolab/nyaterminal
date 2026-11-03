import Foundation
import HostLink

/// One file to move. `components` is where it goes under the job's destination, and each has been through `SafeName`.
struct PlannedFile: Hashable, Sendable {
    /// For showing, and the local path of an upload.
    let source: String
    /// The path of a download, which need not be text.
    var remoteSource: RemotePath { remote ?? RemotePath(source) }
    private var remote: RemotePath?
    let components: [String]
    let size: UInt64?
    let permissions: UInt32?
    /// As the plan saw it. A download checks only on a retry.
    var modified: Date?

    init(source: String, components: [String], size: UInt64?, permissions: UInt32?) {
        self.source = source
        self.components = components
        self.size = size
        self.permissions = permissions
    }

    init(remote: RemotePath, components: [String], attributes: RemoteFileAttributes) {
        source = remote.value
        self.remote = remote
        self.components = components
        size = attributes.size
        permissions = attributes.permissions
        modified = attributes.modified
    }
}

/// What a job will do, worked out before any of it is done: so that there is a total to show, and a loop cannot run forever.
struct TransferPlan: Hashable, Sendable {
    /// Parents come before their children.
    var directories: [[String]] = []
    var files: [PlannedFile] = []
    var notes: [TransferNote] = []
    var entryCount = 0

    var totalBytes: UInt64 { files.reduce(0) { $0 + ($1.size ?? 0) } }
}

/// Goes through a remote tree, one directory at a time and in the order of a stack, so that it holds paths and not contents.
/// Symlinks inside it are not followed, so a loop is not possible, and the depth has a limit anyway. A symlink that was itself
/// chosen is followed once: that is a person pointing at what is behind it.
struct RemotePlanner {
    let fileSystem: any RemoteFileSystem
    let limits: TransferLimits
    /// A big tree can take minutes to walk, with no bytes moving and every answer coming.
    var answered: @Sendable () async -> Void = {}

    func plan(source: RemotePath) async throws -> TransferPlan {
        var plan = TransferPlan()
        guard let name = SafeName.localName(forRemote: source.lastComponent) else {
            throw TransferFailure.refusedName(source.lastComponent)
        }
        var attributes = try await fileSystem.lstat(source)
        if attributes.type == .symlink { attributes = try await fileSystem.stat(source) }
        switch attributes.type {
        case .file:
            plan.files.append(PlannedFile(remote: source, components: [name], attributes: attributes))
        case .directory:
            plan.directories.append([name])
            try await walk(source, components: [name], into: &plan)
        default:
            throw TransferFailure.other("not a file or a directory: \(source.value)")
        }
        return plan
    }

    private func walk(_ root: RemotePath, components: [String], into plan: inout TransferPlan) async throws {
        var stack: [(path: RemotePath, components: [String])] = [(root, components)]
        while let next = stack.popLast() {
            try Task.checkCancellation()
            let entries = try await entries(of: next.path, into: &plan)
            await answered()
            for entry in entries {
                plan.entryCount += 1
                guard plan.entryCount <= limits.maxEntries else {
                    throw TransferFailure.tooManyEntries(limit: limits.maxEntries)
                }
                if let child = try await visit(entry, parent: next, into: &plan) { stack.append(child) }
            }
        }
    }

    /// A directory that went away or cannot be read costs that directory and not the job, unless it is where the job began,
    /// or the connection, which the caller deals with.
    private func entries(of path: RemotePath, into plan: inout TransferPlan) async throws -> [RemoteDirectoryEntry] {
        do {
            return try await fileSystem.list(path)
        } catch HostLinkError.fileSystem(let kind, _) where kind == .permissionDenied || kind == .notFound {
            guard plan.entryCount > 0 else { throw HostLinkError.fileSystem(kind, path: path.value) }
            plan.notes.append(TransferNote(path: path.value, reason: .unreadable))
            return []
        }
    }

    private func visit(
        _ entry: RemoteDirectoryEntry, parent: (path: RemotePath, components: [String]), into plan: inout TransferPlan
    ) async throws -> (path: RemotePath, components: [String])? {
        guard let name = SafeName.localName(forRemote: entry.name) else {
            plan.notes.append(TransferNote(path: SafeName.display(entry.name), reason: .refusedName))
            return nil
        }
        let path = parent.path.appending(entry)
        let components = parent.components + [name]
        // A listing's attributes can be empty, and the kind must not be guessed.
        let attributes = entry.attributes.type == .other && entry.attributes.permissions == nil
            ? try await fileSystem.lstat(path) : entry.attributes
        switch attributes.type {
        case .file:
            plan.files.append(PlannedFile(remote: path, components: components, attributes: attributes))
        case .directory:
            guard components.count < limits.maxDepth else {
                plan.notes.append(TransferNote(path: path.value, reason: .unreadable))
                return nil
            }
            plan.directories.append(components)
            return (path, components)
        case .symlink:
            plan.notes.append(TransferNote(path: path.value, reason: .symlink))
        case .other:
            plan.notes.append(TransferNote(path: path.value, reason: .specialFile))
        }
        return nil
    }
}

/// The same for a local tree. Local names cannot hold a slash, and are checked anyway.
struct LocalPlanner {
    let limits: TransferLimits

    func plan(source: URL) throws -> TransferPlan {
        var plan = TransferPlan()
        let name = source.lastPathComponent
        guard SafeName.isSingleComponent(name) else { throw TransferFailure.refusedName(name) }
        guard let attributes = try LocalFiles.attributes(of: source.path, following: true) else {
            throw LocalFileFailure(code: ENOENT, path: source.path)
        }
        switch attributes.kind {
        case .file:
            plan.files.append(PlannedFile(
                source: source.path, components: [name], size: attributes.size, permissions: attributes.permissions
            ))
        case .directory:
            plan.directories.append([name])
            try walk(source.path, components: [name], into: &plan)
        default:
            throw TransferFailure.other("not a file or a directory: \(source.path)")
        }
        return plan
    }

    private func walk(_ root: String, components: [String], into plan: inout TransferPlan) throws {
        var stack: [(path: String, components: [String])] = [(root, components)]
        while let next = stack.popLast() {
            try Task.checkCancellation()
            for name in try LocalFiles.names(in: next.path) {
                plan.entryCount += 1
                guard plan.entryCount <= limits.maxEntries else {
                    throw TransferFailure.tooManyEntries(limit: limits.maxEntries)
                }
                let path = (next.path as NSString).appendingPathComponent(name)
                if let child = try visit(name: name, path: path, parent: next.components,
                    into: &plan) { stack.append(child) }
            }
        }
    }

    private func visit(
        name: String, path: String, parent: [String], into plan: inout TransferPlan
    ) throws -> (path: String, components: [String])? {
        guard SafeName.isSingleComponent(name), let attributes = try LocalFiles.attributes(of: path) else {
            plan.notes.append(TransferNote(path: path, reason: .refusedName))
            return nil
        }
        let components = parent + [name]
        switch attributes.kind {
        case .file:
            plan.files.append(PlannedFile(
                source: path, components: components, size: attributes.size, permissions: attributes.permissions
            ))
        case .directory where components.count < limits.maxDepth:
            plan.directories.append(components)
            return (path, components)
        case .directory:
            plan.notes.append(TransferNote(path: path, reason: .unreadable))
        case .symlink:
            plan.notes.append(TransferNote(path: path, reason: .symlink))
        case .other:
            plan.notes.append(TransferNote(path: path, reason: .specialFile))
        }
        return nil
    }
}

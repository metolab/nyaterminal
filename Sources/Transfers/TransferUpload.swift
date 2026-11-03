import Foundation
import HostLink

/// The uploading half of a job.
extension TransferJob {
    func runUpload(_ plan: TransferPlan, directory: RemotePath) async throws {
        await begin(plan)
        var blocked: [[String]] = []
        // Nothing can be in a directory this job has just made, and the rename would catch it if something were. So no need to look.
        var fresh = Set<[String]>()
        for components in plan.directories {
            guard !blocked.contains(where: { components.starts(with: $0) }) else { continue }
            let path = Self.path(of: components, under: directory)
            switch try await ensureRemoteDirectory(path) {
            case .made:
                fresh.insert(components)
            case .wasThere:
                break
            case .inTheWay:
                blocked.append(components)
                await addNote(path.value, .targetNotDirectory)
            }
        }
        for file in plan.files {
            try Task.checkCancellation()
            if blocked.contains(where: { file.components.starts(with: $0) }) {
                await skipCounted(file)
                continue
            }
            let source = file.source
            do {
                try await upload(file, under: directory, isFresh: fresh.contains(Array(file.components.dropLast())))
            } catch let failure as LocalFileFailure where failure.code == ENOENT && plan.files.count > 1 {
                await addNote(source, .unreadable)
                await skipCounted(file)
            }
        }
    }

    private static func path(of components: [String], under directory: RemotePath) -> RemotePath {
        components.reduce(directory) { $0.appending($1) }
    }

    private enum DirectoryOutcome {
        case made, wasThere, inTheWay
    }

    /// Going over a directory that is there is how a folder merges. Making it first costs one round trip for a new one, where looking
    /// first would cost two. A failure says "failure" on OpenSSH whatever the reason, so a look decides what it meant.
    private func ensureRemoteDirectory(_ path: RemotePath) async throws -> DirectoryOutcome {
        try await retrying(path: path.value) { fileSystem in
            do {
                try await fileSystem.makeDirectory(path, permissions: 0o755)
                return .made
            } catch HostLinkError.fileSystem(let kind, _) where kind == .alreadyExists || kind == .other {
                let attributes = try await fileSystem.lstat(path)
                return attributes.type == .directory ? .wasThere : .inTheWay
            }
        }
    }

    private func upload(_ file: PlannedFile, under root: RemotePath, isFresh: Bool) async throws {
        guard let name = file.components.last else { return }
        let directory = Self.path(of: Array(file.components.dropLast()), under: root)
        let target = directory.appending(name)
        let existing = isFresh ? nil : try await existingTarget(target)
        var decision: ConflictDecision?
        if let existing {
            guard let answer = try await resolve(TransferConflict(
                target: target.value, targetIsDirectory: existing.type == .directory, targetSize: existing.size
            )) else {
                await addNote(target.value, .skippedExisting)
                await skipCounted(file)
                return
            }
            decision = answer
        }
        let temporary = directory.appending(SafeName.temporaryName())
        // Replacing a file keeps its permissions, as `cp` does. Anything else has the source's, without setuid: a symlink's own
        // bits are 0777 on Linux, and say nothing about what should be written in its place.
        let inherited = existing?.type == .file ? existing?.permissions : nil
        let permissions = decision == .overwrite ? inherited ?? file.permissions : file.permissions
        do {
            try await send(file, to: temporary, permissions: (permissions ?? 0o644) & 0o777)
            let result = try await commitRemote(temporary, name: name, directory: directory, decision: decision)
            await finishFile(result: result?.value)
            if result == nil { await addNote(target.value, .skippedExisting) }
        } catch {
            await removeRemote(temporary)
            throw error
        }
    }

    private func existingTarget(_ path: RemotePath) async throws -> RemoteFileAttributes? {
        try await retrying(path: path.value) { fileSystem in
            do {
                return try await fileSystem.lstat(path)
            } catch HostLinkError.fileSystem(.notFound, _) {
                return nil
            }
        }
    }

    /// Fills the temporary file. After a lost connection it goes on from what the server acknowledged, as long as the local file
    /// is the same size and time. Nothing else is trusted: a dead connection's server may still be writing what it had queued.
    private func send(_ file: PlannedFile, to temporary: RemotePath, permissions: UInt32) async throws {
        let state = SendState()
        try await retrying(path: file.source) { fileSystem in
            try await self.sendAttempt(file, temporary: temporary, fileSystem: fileSystem, state: state)
            try await fileSystem.setPermissions(temporary, permissions: permissions)
        }
    }

    private func sendAttempt(
        _ file: PlannedFile, temporary: RemotePath, fileSystem: any RemoteFileSystem, state: SendState
    ) async throws {
        guard let source = try LocalFiles.attributes(of: file.source, following: true) else {
            throw LocalFileFailure(code: ENOENT, path: file.source)
        }
        if await state.sourceChanged(to: source), await state.acknowledged > 0 {
            await rewound(await state.acknowledged)
            await state.restart()
        }
        let mode = try await openMode(temporary: temporary, fileSystem: fileSystem, state: state)
        let writer = try await fileSystem.openWrite(temporary, mode: mode, permissions: 0o600)
        await state.markCreated()
        let reader = try LocalReader(path: file.source, offset: await state.acknowledged, chunkSize: limits.chunkSize)
        do {
            while let chunk = try reader.read() {
                try await writer.write(chunk)
                await state.advance(chunk.count)
                await moved(chunk.count)
                await madeProgressAfterReconnect()
            }
            try await writer.finish()
        } catch {
            await ignoringCancellation { await writer.close() }
            throw error
        }
        // Every byte of a first try was acknowledged at its own offset in a file made for it, so asking is only news after a retry.
        if await state.hasResumed { try await verify(temporary, fileSystem: fileSystem, state: state) }
    }

    private func openMode(
        temporary: RemotePath, fileSystem: any RemoteFileSystem, state: SendState
    ) async throws -> RemoteWriteMode {
        guard await state.isCreated else { return .createNew }
        await state.markResumed()
        do {
            let size = try await fileSystem.lstat(temporary).size ?? 0
            let offset = min(size, await state.acknowledged)
            let lost = await state.acknowledged - offset
            if lost > 0 {
                await rewound(lost)
                await state.rewind(to: offset)
            }
            return .resume(offset: offset)
        } catch HostLinkError.fileSystem(.notFound, _) {
            await rewound(await state.acknowledged)
            await state.restart()
            return .createNew
        }
    }

    /// The server's word on what it has, before anything takes the target's name.
    private func verify(_ temporary: RemotePath, fileSystem: any RemoteFileSystem, state: SendState) async throws {
        let size = try await fileSystem.lstat(temporary).size
        let sent = await state.acknowledged
        guard let size, size != sent else { return }
        // A stale server that had more queued wrote the same bytes, past the end of what this run sent. Cut it down by starting
        // over: there is no truncating to a size through this seam, and the case is rare.
        await rewound(sent)
        await state.restart()
        try await fileSystem.removeFile(temporary)
        await state.forgetCreated()
        throw HostLinkError.disconnected("size mismatch on \(temporary.value)")
    }

    /// Makes the temporary file the target. SFTP's plain rename fails if the target exists, which is what keeps "keep both" and
    /// a first upload from replacing anything. Its failure says only "failure", so a look decides what it meant.
    private func commitRemote(
        _ temporary: RemotePath, name: String, directory: RemotePath, decision: ConflictDecision?
    ) async throws -> RemotePath? {
        let target = directory.appending(name)
        var decision = decision
        while true {
            switch decision {
            case .overwrite?:
                try await rename(temporary, to: target, overwrite: true)
                return target
            case .keepBoth?:
                return try await keepBothRemotely(temporary, name: name, directory: directory)
            case .skip?:
                await removeRemote(temporary)
                return nil
            case nil:
                if try await renameIfFree(temporary, to: target) { return target }
                let existing = try await existingTarget(target)
                decision = try await resolve(TransferConflict(
                    target: target.value, targetIsDirectory: existing?.type == .directory, targetSize: existing?.size
                )) ?? .skip
            }
        }
    }

    private func keepBothRemotely(
        _ temporary: RemotePath, name: String, directory: RemotePath
    ) async throws -> RemotePath {
        for number in 1...9999 {
            let target = directory.appending(SafeName.numbered(name, number))
            if try await renameIfFree(temporary, to: target) { return target }
        }
        throw TransferFailure.targetExists(name)
    }

    private func renameIfFree(_ temporary: RemotePath, to target: RemotePath) async throws -> Bool {
        do {
            try await rename(temporary, to: target, overwrite: false)
            return true
        } catch HostLinkError.fileSystem(let kind, _) where kind == .alreadyExists || kind == .other {
            guard try await existingTarget(target) != nil else {
                throw HostLinkError.fileSystem(kind, path: target.value)
            }
            return false
        }
    }

    /// A rename whose answer was lost in a disconnect may have happened: then the source is gone and the target is there.
    private func rename(_ temporary: RemotePath, to target: RemotePath, overwrite: Bool) async throws {
        let state = RenameState()
        try await retrying(path: target.value) { fileSystem in
            let isRetry = await state.markTried()
            do {
                try await fileSystem.rename(temporary, to: target, overwrite: overwrite)
            } catch HostLinkError.fileSystem(.notFound, _) where isRetry {
                _ = try await fileSystem.lstat(target)
            } catch HostLinkError.fileSystem(.permissionDenied, _) {
                // The server names the source, which is a temporary name nobody has heard of.
                throw HostLinkError.fileSystem(.permissionDenied, path: target.value)
            }
        }
    }
}

private actor RenameState {
    private var tries = 0

    /// Whether this is not the first.
    func markTried() -> Bool {
        tries += 1
        return tries > 1
    }
}

/// What an upload got to, across tries.
private actor SendState {
    private(set) var acknowledged: UInt64 = 0
    private(set) var isCreated = false
    private(set) var hasResumed = false
    private var source: LocalAttributes?

    func sourceChanged(to attributes: LocalAttributes) -> Bool {
        defer { source = attributes }
        guard let source else { return false }
        return source.size != attributes.size || source.modified != attributes.modified
    }

    func restart() { acknowledged = 0 }
    func rewind(to offset: UInt64) { acknowledged = offset }
    func markCreated() { isCreated = true }
    func markResumed() { hasResumed = true }
    func forgetCreated() { isCreated = false }
    func advance(_ count: Int) { acknowledged += UInt64(count) }
}

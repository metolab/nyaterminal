import Foundation
import HostLink

/// The downloading half of a job.
extension TransferJob {
    func runDownload(_ plan: TransferPlan, destination: LocalDestination) async throws {
        StaleParts.sweepLocal(in: destination.root.path)
        await begin(plan)
        for directory in plan.directories {
            do {
                _ = try destination.directory(for: directory)
            } catch TransferFailure.targetExists(let path) {
                await addNote(path, .targetNotDirectory)
            }
        }
        for file in plan.files {
            try Task.checkCancellation()
            do {
                try await download(file, destination: destination)
            } catch TransferFailure.targetExists(let path) {
                await addNote(path, .targetNotDirectory)
                await skipCounted(file)
            } catch HostLinkError.fileSystem(let kind, let path) where (kind == .notFound || kind == .permissionDenied)
                && plan.files.count > 1 {
                // One file that went away, or that nobody may read, does not end the rest.
                await addNote(path.isEmpty ? file.source : path, .unreadable)
                await skipCounted(file)
            }
        }
    }

    private func download(_ file: PlannedFile, destination: LocalDestination) async throws {
        guard let name = file.components.last else { return }
        let directory = try destination.directory(for: Array(file.components.dropLast()))
        let target = (directory as NSString).appendingPathComponent(name)
        var decision: ConflictDecision?
        if let existing = try LocalFiles.attributes(of: target) {
            let conflict = TransferConflict(
                target: target, targetIsDirectory: existing.kind == .directory, targetSize: existing.size
            )
            guard let answer = try await resolve(conflict) else {
                await addNote(target, .skippedExisting)
                await skipCounted(file)
                return
            }
            decision = answer
        }
        let temporary = (directory as NSString).appendingPathComponent(SafeName.temporaryName())
        do {
            try await fetch(file, to: temporary)
            let result = try await commitLocal(temporary, name: name, directory: directory, decision: decision)
            await finishFile(result: result)
            if result == nil { await addNote(target, .skippedExisting) }
        } catch {
            LocalFiles.remove(temporary)
            throw error
        }
    }

    /// Fills the temporary file. On a lost connection it goes on from what is on disk, as long as the source is the same file:
    /// the same size and time as when this began. Otherwise it starts over, since the bytes so far belong to another version.
    private func fetch(_ file: PlannedFile, to temporary: String) async throws {
        let progress = FetchState()
        try await retrying(path: file.source) { fileSystem in
            try await self.fetchAttempt(file, temporary: temporary, fileSystem: fileSystem, state: progress)
        }
        let permissions = (file.permissions ?? 0o644) & 0o755
        try LocalFiles.setPermissions(temporary, permissions)
    }

    private func fetchAttempt(
        _ file: PlannedFile, temporary: String, fileSystem: any RemoteFileSystem, state: FetchState
    ) async throws {
        // The plan has just looked, unless this is a retry after something went wrong, when the file may have changed since.
        var current = await state.source(planned: file)
        if current == nil { current = try await fileSystem.stat(file.remoteSource) }
        guard let current else { return }
        if await state.sourceChanged(to: current), await state.offset > 0 {
            await rewound(await state.offset)
            await state.restart()
        }
        let offset = await state.offset
        let writer = await state.isCreated
            ? try LocalWriter(resuming: temporary, offset: offset) : try LocalWriter(creating: temporary)
        await state.markCreated()
        let reader = try await fileSystem.openRead(file.remoteSource, offset: offset)
        do {
            while let chunk = try await reader.read() {
                try writer.write(chunk)
                await state.advance(chunk.count)
                await moved(chunk.count)
                await madeProgressAfterReconnect()
            }
        } catch {
            await ignoringCancellation { await reader.close() }
            throw error
        }
        await ignoringCancellation { await reader.close() }
        // A short read is a connection or a file changing under it, and the next try will tell which.
        if let size = current.size, await state.offset < size {
            throw HostLinkError.disconnected("short read of \(file.source)")
        }
        try writer.sync()
    }

    /// Makes the temporary file the target. The name may have been taken while this was running, so the question can come up
    /// again here, and "do not replace" is the kernel's to enforce.
    private func commitLocal(
        _ temporary: String, name: String, directory: String, decision: ConflictDecision?
    ) async throws -> String? {
        let target = (directory as NSString).appendingPathComponent(name)
        var decision = decision
        while true {
            switch decision {
            case .overwrite?:
                // Replacing a file keeps its permissions, as `cp` does, without setuid. A symlink's or a directory's say nothing.
                if let replaced = try? LocalFiles.attributes(of: target), replaced.kind == .file {
                    try LocalFiles.setPermissions(temporary, replaced.permissions & 0o777)
                }
                try LocalFiles.renameReplacingTarget(temporary, to: target)
                return target
            case .keepBoth?:
                return try keepBothLocally(temporary, name: name, directory: directory)
            case .skip?:
                LocalFiles.remove(temporary)
                return nil
            case nil:
                do {
                    try LocalFiles.renameKeepingTarget(temporary, to: target)
                    return target
                } catch let failure as LocalFileFailure where failure.code == EEXIST {
                    let existing = try LocalFiles.attributes(of: target)
                    let conflict = TransferConflict(
                        target: target, targetIsDirectory: existing?.kind == .directory, targetSize: existing?.size
                    )
                    decision = try await resolve(conflict) ?? .skip
                }
            }
        }
    }

    private func keepBothLocally(_ temporary: String, name: String, directory: String) throws -> String {
        for number in 1...9999 {
            let target = (directory as NSString).appendingPathComponent(SafeName.numbered(name, number))
            do {
                try LocalFiles.renameKeepingTarget(temporary, to: target)
                return target
            } catch let failure as LocalFileFailure where failure.code == EEXIST {
                continue
            }
        }
        throw TransferFailure.targetExists(name)
    }
}

/// What a download got to, across tries.
private actor FetchState {
    private(set) var offset: UInt64 = 0
    private(set) var isCreated = false
    private var source: (size: UInt64?, modified: Date?)?
    private var isFirstLook = true

    /// What the plan saw, the first time, if it saw all that matters.
    func source(planned file: PlannedFile) -> RemoteFileAttributes? {
        defer { isFirstLook = false }
        guard isFirstLook, let size = file.size, let modified = file.modified else { return nil }
        return RemoteFileAttributes(type: .file, size: size, modified: modified)
    }

    /// Remembers the first answer, and says whether a later one differs.
    func sourceChanged(to attributes: RemoteFileAttributes) -> Bool {
        guard let source else {
            self.source = (attributes.size, attributes.modified)
            return false
        }
        self.source = (attributes.size, attributes.modified)
        return source.size != attributes.size || source.modified != attributes.modified
    }

    func restart() { offset = 0 }
    func markCreated() { isCreated = true }
    func advance(_ count: Int) { offset += UInt64(count) }
}

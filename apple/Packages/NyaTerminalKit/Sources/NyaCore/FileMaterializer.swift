import CryptoKit
import Foundation
import os

/// Unified on-demand file materialization & content-addressed LRU disk cache.
///
/// Design invariants:
/// - **Local files (`nodeId == "local"`)**: Zero-copy direct `URL(fileURLWithPath:)` when present on disk.
/// - **Remote files**: Downloaded atomically into `<cacheRoot>/<sha256(node|path|mtime|size)>/<originalName>`
///   so Finder paste, drag-out, preview, and cross-node transfer preserve the exact filename and share one cache.
/// - **Coalescing**: Concurrent callers requesting the same `(nodeId, path, mtime, size)` share a single in-flight transfer.
/// - **No `@MainActor` dependency**: Safe to invoke via `materializeBlocking(...)` inside AppKit's synchronous
///   `NSPasteboardItemDataProvider.pasteboard(_:item:provideDataForType:)` without risking a main-thread deadlock.
public final class FileMaterializer: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var cacheRoot: URL
        public var maxCacheBytes: UInt64
        public var maxDirectoryFiles: Int
        public var maxDirectoryBytes: UInt64

        public init(
            cacheRoot: URL? = nil,
            maxCacheBytes: UInt64 = 512 * 1024 * 1024,
            maxDirectoryFiles: Int = 500,
            maxDirectoryBytes: UInt64 = 256 * 1024 * 1024
        ) {
            if let cacheRoot {
                self.cacheRoot = cacheRoot
            } else {
                let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                    ?? FileManager.default.temporaryDirectory
                self.cacheRoot = base
                    .appendingPathComponent("NyaTerminalNext", isDirectory: true)
                    .appendingPathComponent("FileCache", isDirectory: true)
            }
            self.maxCacheBytes = maxCacheBytes
            self.maxDirectoryFiles = maxDirectoryFiles
            self.maxDirectoryBytes = maxDirectoryBytes
        }
    }

    private final class InFlightState: @unchecked Sendable {
        var waiters: [(Result<URL, Error>) -> Void] = []
    }

    private let backend: any FileBackendProtocol
    public let config: Configuration
    private let workQueue = DispatchQueue(
        label: "moe.lyn.nyaterminal.v2.materializer",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let maintenanceQueue = DispatchQueue(
        label: "moe.lyn.nyaterminal.v2.materializer.evict",
        qos: .utility
    )
    private let inFlightLock = OSAllocatedUnfairLock<[String: InFlightState]>(initialState: [:])

    public init(backend: any FileBackendProtocol, config: Configuration = Configuration()) {
        self.backend = backend
        self.config = config
    }

    // MARK: - Cache Lookup

    /// Deterministic cache key invalidated whenever `modifiedUnix` or `size` changes on the host.
    public func cacheKey(for ref: FileTransferRef) -> String {
        let raw = "\(ref.nodeId)|\(ref.path)|\(ref.isDirectory ? "d" : "f")|\(ref.modifiedUnix)|\(ref.size)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Returns a ready-to-use local `URL` immediately if the item is local or already materialized in cache.
    public func cachedURL(for ref: FileTransferRef) -> URL? {
        if ref.isLocal, FileManager.default.fileExists(atPath: ref.path) {
            return URL(fileURLWithPath: ref.path, isDirectory: ref.isDirectory)
        }
        let target = materializedTargetURL(for: ref)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir),
           isDir.boolValue == ref.isDirectory {
            touch(target.deletingLastPathComponent())
            return target
        }
        return nil
    }

    /// Async materialization used by Unified Preview, cross-node transfers, and drag-out promises.
    public func materialize(_ ref: FileTransferRef, trackTransfer: Bool = false) async throws -> URL {
        if let hit = cachedURL(for: ref) {
            return hit
        }
        return try await withCheckedThrowingContinuation { cont in
            startOrJoin(ref: ref, trackTransfer: trackTransfer) { result in
                cont.resume(with: result)
            }
        }
    }

    /// Synchronous blocking materialization safe to call from ANY thread (including main thread inside
    /// `NSPasteboardItemDataProvider`), executing all I/O on background threads with zero `@MainActor` hops.
    public func materializeBlocking(
        _ ref: FileTransferRef,
        trackTransfer: Bool = true,
        timeout: TimeInterval = 120
    ) throws -> URL {
        if let hit = cachedURL(for: ref) {
            return hit
        }

        let sem = DispatchSemaphore(value: 0)
        let resultLock = OSAllocatedUnfairLock<Result<URL, Error>?>(initialState: nil)

        startOrJoin(ref: ref, trackTransfer: trackTransfer) { result in
            resultLock.withLock { $0 = result }
            sem.signal()
        }

        let waitResult = sem.wait(timeout: .now() + timeout)
        if waitResult == .timedOut {
            throw FileInfraError.operationTimedOut("Timed out downloading \(ref.name)")
        }
        guard let finalResult = resultLock.withLock({ $0 }) else {
            throw FileInfraError.operationTimedOut("Download cancelled for \(ref.name)")
        }
        return try finalResult.get()
    }

    /// Fire-and-forget warm-up used when prefetching sibling preview images or multi-file clipboard batches.
    public func prefetch(_ ref: FileTransferRef, trackTransfer: Bool = false) {
        if cachedURL(for: ref) != nil { return }
        startOrJoin(ref: ref, trackTransfer: trackTransfer) { _ in }
    }

    /// Evicts oldest cache entries on a background queue if total disk usage exceeds `config.maxCacheBytes`.
    public func scheduleEvictionIfNeeded() {
        let root = config.cacheRoot
        let budget = config.maxCacheBytes
        maintenanceQueue.async {
            Self.evictLRU(in: root, maxBytes: budget)
        }
    }

    /// Clears the entire remote materialization disk cache.
    public func clearCache() {
        try? FileManager.default.removeItem(at: config.cacheRoot)
    }

    // MARK: - Internal Coalesced Execution

    private func materializedTargetURL(for ref: FileTransferRef) -> URL {
        let key = cacheKey(for: ref)
        let bucket = config.cacheRoot.appendingPathComponent(key, isDirectory: true)
        let safeName = sanitizeFilename(ref.name)
        return bucket.appendingPathComponent(safeName, isDirectory: ref.isDirectory)
    }

    private func sanitizeFilename(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let replaced = trimmed.replacingOccurrences(of: "/", with: "_")
        if replaced.isEmpty || replaced == "." || replaced == ".." {
            return "file"
        }
        return replaced
    }

    private func startOrJoin(
        ref: FileTransferRef,
        trackTransfer: Bool,
        completion: @escaping @Sendable (Result<URL, Error>) -> Void
    ) {
        let key = cacheKey(for: ref)
        let shouldStart: Bool = inFlightLock.withLock { map in
            if let existing = map[key] {
                existing.waiters.append(completion)
                return false
            }
            let state = InFlightState()
            state.waiters.append(completion)
            map[key] = state
            return true
        }

        guard shouldStart else { return }

        workQueue.async { [weak self] in
            guard let self else {
                completion(.failure(FileInfraError.backendUnavailable))
                return
            }
            let outcome: Result<URL, Error>
            do {
                let url = try self.performDownloadBlocking(ref: ref, trackTransfer: trackTransfer)
                outcome = .success(url)
                self.scheduleEvictionIfNeeded()
            } catch {
                outcome = .failure(error)
            }

            let waiters: [(Result<URL, Error>) -> Void] = self.inFlightLock.withLock { map in
                let state = map.removeValue(forKey: key)
                return state?.waiters ?? []
            }
            for waiter in waiters {
                waiter(outcome)
            }
        }
    }

    private func performDownloadBlocking(ref: FileTransferRef, trackTransfer: Bool) throws -> URL {
        if ref.isLocal {
            guard FileManager.default.fileExists(atPath: ref.path) else {
                throw FileInfraError.fileNotFound(ref.path)
            }
            return URL(fileURLWithPath: ref.path, isDirectory: ref.isDirectory)
        }

        let target = materializedTargetURL(for: ref)
        let bucket = target.deletingLastPathComponent()
        let fm = FileManager.default

        var isDir: ObjCBool = false
        if fm.fileExists(atPath: target.path, isDirectory: &isDir), isDir.boolValue == ref.isDirectory {
            touch(bucket)
            return target
        }

        try fm.createDirectory(
            at: config.cacheRoot,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let stagingRoot = config.cacheRoot.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(
            at: stagingRoot,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? fm.removeItem(at: stagingRoot) }

        let stagedTarget = stagingRoot.appendingPathComponent(target.lastPathComponent, isDirectory: ref.isDirectory)

        if ref.isDirectory {
            var fileCount = 0
            var totalBytes: UInt64 = 0
            try downloadDirectoryRecursive(
                nodeId: ref.nodeId,
                remoteDir: ref.path,
                localDir: stagedTarget,
                trackTransfer: trackTransfer,
                fileCount: &fileCount,
                totalBytes: &totalBytes
            )
        } else {
            _ = try backend.downloadFileBlocking(
                nodeId: ref.nodeId,
                remotePath: ref.path,
                localPath: stagedTarget.path,
                trackTransfer: trackTransfer
            )
        }

        // Move staged folder atomically into its content-addressed bucket.
        if fm.fileExists(atPath: bucket.path) {
            try? fm.removeItem(at: bucket)
        }
        try fm.moveItem(at: stagingRoot, to: bucket)
        touch(bucket)
        return target
    }

    private func downloadDirectoryRecursive(
        nodeId: String,
        remoteDir: String,
        localDir: URL,
        trackTransfer: Bool,
        fileCount: inout Int,
        totalBytes: inout UInt64
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: localDir, withIntermediateDirectories: true)

        let listing = try backend.listDirBlocking(nodeId: nodeId, path: remoteDir)
        for entry in listing.entries {
            let safeName = sanitizeFilename(entry.name)
            let childLocal = localDir.appendingPathComponent(safeName, isDirectory: entry.kind == "directory")

            if entry.kind == "directory" {
                try downloadDirectoryRecursive(
                    nodeId: nodeId,
                    remoteDir: entry.path,
                    localDir: childLocal,
                    trackTransfer: trackTransfer,
                    fileCount: &fileCount,
                    totalBytes: &totalBytes
                )
            } else if entry.kind == "file" {
                fileCount += 1
                if fileCount > config.maxDirectoryFiles {
                    throw FileInfraError.transferLimitExceeded(
                        "Folder exceeds \(config.maxDirectoryFiles)-file copy/drag limit"
                    )
                }
                totalBytes += entry.size
                if totalBytes > config.maxDirectoryBytes {
                    let limit = ByteCountFormatter.string(
                        fromByteCount: Int64(clamping: config.maxDirectoryBytes),
                        countStyle: .file
                    )
                    throw FileInfraError.transferLimitExceeded(
                        "Folder exceeds \(limit) copy/drag limit"
                    )
                }
                _ = try backend.downloadFileBlocking(
                    nodeId: nodeId,
                    remotePath: entry.path,
                    localPath: childLocal.path,
                    trackTransfer: trackTransfer
                )
            }
        }
    }

    private func touch(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    private static func evictLRU(in root: URL, maxBytes: UInt64) {
        let fm = FileManager.default
        guard let buckets = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: []
        ) else { return }

        struct BucketInfo {
            let url: URL
            let modified: Date
            let bytes: UInt64
        }

        var entries: [BucketInfo] = []
        var total: UInt64 = 0

        for bucket in buckets {
            if bucket.lastPathComponent.hasPrefix(".staging-") { continue }
            let mdate = (try? bucket.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            let size = directorySize(bucket)
            total += size
            entries.append(BucketInfo(url: bucket, modified: mdate, bytes: size))
        }

        guard total > maxBytes else { return }
        let targetBudget = (maxBytes * 4) / 5
        entries.sort { $0.modified < $1.modified }

        for entry in entries {
            guard total > targetBudget else { break }
            try? fm.removeItem(at: entry.url)
            total = total > entry.bytes ? (total - entry.bytes) : 0
        }
    }

    private static func directorySize(_ url: URL) -> UInt64 {
        let fm = FileManager.default
        var total: UInt64 = 0
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: []
        ) else { return 0 }
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               values.isRegularFile == true,
               let size = values.fileSize {
                total += UInt64(max(0, size))
            }
        }
        return total
    }
}

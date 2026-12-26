import CryptoKit
import Foundation
import os

/// Unified on-demand file materialization & content-addressed LRU disk cache.
///
/// Design invariants:
/// - **Remote files**: Downloaded atomically into `<cacheRoot>/<sha256(node|path|mtime|size)>/<originalName>`
///   so Finder paste, drag-out, preview, and cross-node transfer preserve the exact filename and share one cache.
/// - **No stale directory caching**: Directories are materialized fresh into unique staging/buckets so nested
///   edits on remote hosts never silently serve stale copies.
/// - **Bounded concurrency & active pin leases**: Concurrent downloads are capped at 4 (`OperationQueue`),
///   and pinned buckets are skipped by LRU eviction while actively open in Preview or mid-paste.
/// - **Coalescing**: Concurrent callers requesting the same `(nodeId, path, mtime, size)` share a single
///   in-flight transfer; deinit cleanly fails ALL waiting continuations (never stranding waiters #2..N).
/// - **No `@MainActor` dependency**: Safe to invoke via `materializeBlocking(...)` inside AppKit's synchronous
///   `NSPasteboardItemDataProvider.pasteboard(_:item:provideDataForType:)` without risking a main-thread deadlock.
public final class FileMaterializer: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var cacheRoot: URL
        public var maxCacheBytes: UInt64
        public var maxDirectoryFiles: Int
        public var maxDirectoryBytes: UInt64
        public var maxDirectoryDepth: Int

        public init(
            cacheRoot: URL? = nil,
            maxCacheBytes: UInt64 = 512 * 1024 * 1024,
            maxDirectoryFiles: Int = 500,
            maxDirectoryBytes: UInt64 = 256 * 1024 * 1024,
            maxDirectoryDepth: Int = 32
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
            self.maxDirectoryDepth = maxDirectoryDepth
        }
    }

    private final class InFlightState: @unchecked Sendable {
        var waiters: [UUID: (Result<URL, Error>) -> Void] = [:]
        var cancelled: Bool = false
    }

    private let backend: any FileBackendProtocol
    public let config: Configuration
    private let workQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "moe.lyn.nyaterminal.v2.materializer"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = 4
        return q
    }()
    private let maintenanceQueue = DispatchQueue(
        label: "moe.lyn.nyaterminal.v2.materializer.evict",
        qos: .utility
    )
    private let inFlightLock = OSAllocatedUnfairLock<[String: InFlightState]>(initialState: [:])
    private let pinnedBucketsLock = OSAllocatedUnfairLock<[String: Int]>(initialState: [:])

    public init(backend: any FileBackendProtocol, config: Configuration = Configuration()) {
        self.backend = backend
        self.config = config
        scheduleStartupStagingCleanup()
    }

    deinit {
        workQueue.cancelAllOperations()
        let pendingWaiters: [(Result<URL, Error>) -> Void] = inFlightLock.withLock { map in
            var all: [(Result<URL, Error>) -> Void] = []
            for state in map.values {
                state.cancelled = true
                all.append(contentsOf: state.waiters.values)
                state.waiters.removeAll()
            }
            map.removeAll()
            return all
        }
        for waiter in pendingWaiters {
            waiter(.failure(FileInfraError.backendUnavailable))
        }
    }

    // MARK: - Pin Leases (Prevent LRU Eviction of Actively Used Files)

    /// Pins the cache bucket containing `url` so background LRU eviction skips it until `unpin(url:)`.
    public func pin(url: URL) {
        guard let bucket = bucketName(for: url) else { return }
        pinnedBucketsLock.withLock { $0[bucket, default: 0] += 1 }
    }

    /// Releases a pin lease previously acquired via `pin(url:)`.
    public func unpin(url: URL) {
        guard let bucket = bucketName(for: url) else { return }
        pinnedBucketsLock.withLock { map in
            guard let count = map[bucket] else { return }
            if count <= 1 {
                map.removeValue(forKey: bucket)
            } else {
                map[bucket] = count - 1
            }
        }
    }

    private func bucketName(for url: URL) -> String? {
        let rootPath = config.cacheRoot.standardizedFileURL.path
        let parent = url.standardizedFileURL.deletingLastPathComponent()
        guard parent.deletingLastPathComponent().path == rootPath else { return nil }
        return parent.lastPathComponent
    }

    // MARK: - Cache Lookup

    /// Deterministic cache key invalidated whenever `modifiedUnix` or `size` changes on the host.
    public func cacheKey(for ref: FileTransferRef) -> String {
        let raw = "\(ref.nodeId)|\(ref.path)|\(ref.isDirectory ? "d" : "f")|\(ref.modifiedUnix)|\(ref.size)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Returns a ready-to-use local `URL` immediately if the regular file is already materialized in cache.
    /// Directories are never served from long-lived cache because remote subtree mutations do not update
    /// parent directory mtimes recursively.
    public func cachedURL(for ref: FileTransferRef) -> URL? {
        guard !ref.isDirectory else { return nil }
        let target = materializedTargetURL(for: ref)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: target.path, isDirectory: &isDir),
           !isDir.boolValue {
            touch(target.deletingLastPathComponent())
            return target
        }
        return nil
    }

    /// Removes any cached copy of `ref` so the next `materialize` fetches fresh bytes from the host.
    /// Skips deletion if the bucket currently holds an active pin lease.
    public func invalidate(for ref: FileTransferRef) {
        guard !ref.isDirectory else { return }
        let target = materializedTargetURL(for: ref)
        if let bucket = bucketName(for: target) {
            let isPinned = pinnedBucketsLock.withLock { ($0[bucket] ?? 0) > 0 }
            if isPinned { return }
        }
        try? FileManager.default.removeItem(at: target.deletingLastPathComponent())
    }

    /// Async materialization used by Unified Preview, cross-node transfers, and drag-out promises.
    /// Supports per-caller cancellation without blocking on remaining work.
    public func materialize(
        _ ref: FileTransferRef,
        trackTransfer: Bool = false,
        forceRefresh: Bool = false
    ) async throws -> URL {
        try Task.checkCancellation()
        if forceRefresh {
            invalidate(for: ref)
        } else if let hit = cachedURL(for: ref) {
            return hit
        }

        let waiterId = UUID()
        let key = cacheKey(for: ref)
        let resumedLock = OSAllocatedUnfairLock<Bool>(initialState: false)
        let contLock = OSAllocatedUnfairLock<CheckedContinuation<URL, Error>?>(initialState: nil)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
                let alreadyCancelled: Bool = resumedLock.withLock { done in
                    if done || Task.isCancelled {
                        done = true
                        return true
                    }
                    contLock.withLock { $0 = cont }
                    return false
                }
                if alreadyCancelled {
                    cont.resume(throwing: CancellationError())
                    return
                }

                startOrJoin(ref: ref, key: key, waiterId: waiterId, trackTransfer: trackTransfer) { result in
                    let shouldResume = resumedLock.withLock { done -> Bool in
                        if done { return false }
                        done = true
                        return true
                    }
                    guard shouldResume else { return }
                    let stored = contLock.withLock { c -> CheckedContinuation<URL, Error>? in
                        let prev = c
                        c = nil
                        return prev
                    }
                    stored?.resume(with: result)
                }
            }
        } onCancel: {
            inFlightLock.withLock { map in
                guard let state = map[key] else { return }
                state.waiters.removeValue(forKey: waiterId)
                if state.waiters.isEmpty {
                    state.cancelled = true
                }
            }
            let shouldFail = resumedLock.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            guard shouldFail else { return }
            let stored = contLock.withLock { c -> CheckedContinuation<URL, Error>? in
                let prev = c
                c = nil
                return prev
            }
            stored?.resume(throwing: CancellationError())
        }
    }

    /// Synchronous blocking materialization safe to call from ANY thread (including main thread inside
    /// `NSPasteboardItemDataProvider`), executing all I/O on background threads with zero `@MainActor` hops.
    public func materializeBlocking(
        _ ref: FileTransferRef,
        trackTransfer: Bool = true,
        timeout: TimeInterval = 30
    ) throws -> URL {
        if let hit = cachedURL(for: ref) {
            return hit
        }

        let waiterId = UUID()
        let key = cacheKey(for: ref)
        let sem = DispatchSemaphore(value: 0)
        let resultLock = OSAllocatedUnfairLock<Result<URL, Error>?>(initialState: nil)

        startOrJoin(ref: ref, key: key, waiterId: waiterId, trackTransfer: trackTransfer) { result in
            resultLock.withLock { $0 = result }
            sem.signal()
        }

        let waitResult = sem.wait(timeout: .now() + timeout)
        if waitResult == .timedOut {
            inFlightLock.withLock { map in
                guard let state = map[key] else { return }
                state.waiters.removeValue(forKey: waiterId)
                if state.waiters.isEmpty {
                    state.cancelled = true
                }
            }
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
        startOrJoin(ref: ref, key: cacheKey(for: ref), waiterId: UUID(), trackTransfer: trackTransfer) { _ in }
    }

    /// Evicts oldest unpinned cache entries on a background queue if total disk usage exceeds `config.maxCacheBytes`.
    public func scheduleEvictionIfNeeded() {
        let root = config.cacheRoot
        let budget = config.maxCacheBytes
        let pinnedSnapshot = pinnedBucketsLock.withLock { Set($0.keys) }
        maintenanceQueue.async {
            Self.evictLRU(in: root, maxBytes: budget, pinnedBuckets: pinnedSnapshot)
        }
    }

    /// Clears the entire remote materialization disk cache.
    public func clearCache() {
        try? FileManager.default.removeItem(at: config.cacheRoot)
    }

    private func scheduleStartupStagingCleanup() {
        let root = config.cacheRoot
        maintenanceQueue.async {
            let fm = FileManager.default
            guard let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: nil,
                options: []
            ) else { return }
            for item in items where item.lastPathComponent.hasPrefix(".staging-") {
                try? fm.removeItem(at: item)
            }
        }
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
            .replacingOccurrences(of: "\0", with: "_")
        if replaced.isEmpty || replaced == "." || replaced == ".." {
            return "file"
        }
        return replaced
    }

    private func startOrJoin(
        ref: FileTransferRef,
        key: String,
        waiterId: UUID,
        trackTransfer: Bool,
        completion: @escaping @Sendable (Result<URL, Error>) -> Void
    ) {
        let startedState: InFlightState? = inFlightLock.withLock { map in
            if let existing = map[key], !existing.cancelled {
                existing.waiters[waiterId] = completion
                return nil
            }
            let state = InFlightState()
            state.waiters[waiterId] = completion
            map[key] = state
            return state
        }

        guard let state = startedState else { return }

        let lockRef = inFlightLock
        workQueue.addOperation { [weak self] in
            guard let self else {
                let waiters: [(Result<URL, Error>) -> Void] = lockRef.withLock { map in
                    if map[key] === state {
                        map.removeValue(forKey: key)
                    }
                    let all = Array(state.waiters.values)
                    state.waiters.removeAll()
                    return all
                }
                for w in waiters {
                    w(.failure(FileInfraError.backendUnavailable))
                }
                return
            }

            let isCancelledCheck: () -> Bool = {
                lockRef.withLock { _ in state.cancelled }
            }

            let outcome: Result<URL, Error>
            do {
                let url = try self.performDownloadBlocking(
                    ref: ref,
                    trackTransfer: trackTransfer,
                    isCancelled: isCancelledCheck
                )
                outcome = .success(url)
                self.scheduleEvictionIfNeeded()
            } catch {
                outcome = .failure(error)
            }

            let waiters: [(Result<URL, Error>) -> Void] = lockRef.withLock { map in
                if map[key] === state {
                    map.removeValue(forKey: key)
                }
                let all = Array(state.waiters.values)
                state.waiters.removeAll()
                return all
            }
            for waiter in waiters {
                waiter(outcome)
            }
        }
    }

    private func performDownloadBlocking(
        ref: FileTransferRef,
        trackTransfer: Bool,
        isCancelled: () -> Bool
    ) throws -> URL {
        if isCancelled() {
            throw CancellationError()
        }
        let fm = FileManager.default

        // Directories always materialize into a unique per-download bucket so concurrent callers
        // holding a pin lease on an earlier directory copy are never clobbered in-place.
        let target: URL
        let bucket: URL
        if ref.isDirectory {
            let safeName = materializedTargetURL(for: ref).lastPathComponent
            bucket = config.cacheRoot.appendingPathComponent("dir-\(UUID().uuidString)", isDirectory: true)
            target = bucket.appendingPathComponent(safeName, isDirectory: true)
        } else {
            target = materializedTargetURL(for: ref)
            bucket = target.deletingLastPathComponent()
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: target.path, isDirectory: &isDir), !isDir.boolValue {
                touch(bucket)
                return target
            }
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
                depth: 0,
                isCancelled: isCancelled,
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

        if isCancelled() {
            throw CancellationError()
        }

        // Move staged folder atomically into its target bucket. For regular files, if an active
        // pin lease holds the existing identical content-addressed bucket, reuse it safely.
        if !ref.isDirectory, fm.fileExists(atPath: bucket.path) {
            let isPinned = pinnedBucketsLock.withLock { ($0[bucket.lastPathComponent] ?? 0) > 0 }
            if !isPinned {
                _ = try fm.replaceItemAt(bucket, withItemAt: stagingRoot)
            }
        } else {
            try fm.moveItem(at: stagingRoot, to: bucket)
        }
        touch(bucket)
        return target
    }

    private func downloadDirectoryRecursive(
        nodeId: String,
        remoteDir: String,
        localDir: URL,
        trackTransfer: Bool,
        depth: Int,
        isCancelled: () -> Bool,
        fileCount: inout Int,
        totalBytes: inout UInt64
    ) throws {
        if isCancelled() {
            throw CancellationError()
        }
        if depth > config.maxDirectoryDepth {
            throw FileInfraError.transferLimitExceeded(
                "Folder exceeds maximum nesting depth (\(config.maxDirectoryDepth))"
            )
        }
        let fm = FileManager.default
        try fm.createDirectory(at: localDir, withIntermediateDirectories: true)

        let listing = try backend.listDirBlocking(nodeId: nodeId, path: remoteDir)
        for entry in listing.entries {
            if isCancelled() {
                throw CancellationError()
            }
            let safeName = sanitizeFilename(entry.name)
            let childLocal = localDir.appendingPathComponent(safeName, isDirectory: entry.kind == "directory")

            if entry.kind == "directory" {
                try downloadDirectoryRecursive(
                    nodeId: nodeId,
                    remoteDir: entry.path,
                    localDir: childLocal,
                    trackTransfer: trackTransfer,
                    depth: depth + 1,
                    isCancelled: isCancelled,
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

    private static func evictLRU(in root: URL, maxBytes: UInt64, pinnedBuckets: Set<String>) {
        let fm = FileManager.default
        guard let buckets = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: []
        ) else { return }

        struct BucketInfo {
            let name: String
            let url: URL
            let modified: Date
            let bytes: UInt64
        }

        var entries: [BucketInfo] = []
        var total: UInt64 = 0

        for bucket in buckets {
            let name = bucket.lastPathComponent
            if name.hasPrefix(".staging-") { continue }
            let mdate = (try? bucket.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            let size = directorySize(bucket)
            total += size
            entries.append(BucketInfo(name: name, url: bucket, modified: mdate, bytes: size))
        }

        guard total > maxBytes else { return }
        let targetBudget = (maxBytes * 4) / 5
        entries.sort { $0.modified < $1.modified }

        for entry in entries {
            guard total > targetBudget else { break }
            if pinnedBuckets.contains(entry.name) { continue }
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

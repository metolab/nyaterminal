import Foundation
import NyaCore
import os

/// Thread-safe, aligned byte-range block cache backed by `FileBackendProtocol.readFileRange`.
/// Features per-waiter continuation coalescing with immediate cancellation propagation,
/// coalesced total-size probing, short-read completion loops, optional `confinedRoot` propagation,
/// and bounded LRU eviction.
/// Shared by both `RemoteAVAssetResourceLoader` (native video/audio player) and
/// `RemoteFileSchemeHandler` (WebKit `<video>`/`<audio>` HTTP 206 Partial Content streaming).
public final class RemoteByteRangeCache: @unchecked Sendable {
    public let backend: any FileBackendProtocol
    public let nodeId: String
    public let remotePath: String
    public let confinedRoot: String?
    public let chunkSize: UInt64
    public let maxCachedChunks: Int

    #if os(iOS)
    public static let defaultMaxCachedChunks: Int = 24
    #else
    public static let defaultMaxCachedChunks: Int = 64
    #endif

    private final class InFlightEntry<Value: Sendable>: @unchecked Sendable {
        var task: Task<Void, Never>?
        /// Waiter IDs registered for this fetch (both parked and not-yet-parked).
        var pendingWaiters: Set<UUID> = []
        /// Waiter IDs cancelled before `withCheckedThrowingContinuation` parked them.
        var earlyCancelledWaiters: Set<UUID> = []
        /// Parked continuations awaiting completion or individual cancellation.
        var continuations: [UUID: CheckedContinuation<Value, Error>] = [:]
        /// Terminal result once completed, failed, cancelled, or invalidated.
        var result: Result<Value, Error>?
    }

    private struct State {
        var chunks: [UInt64: Data] = [:]
        var lruOrder: [UInt64] = []
        var inFlight: [UInt64: InFlightEntry<Data>] = [:]
        var inFlightSizeProbe: InFlightEntry<UInt64>?
        var resolvedTotalSize: UInt64
        var hasResolvedTotalSize: Bool
        var invalidated: Bool = false
    }

    private let stateLock: OSAllocatedUnfairLock<State>

    public init(
        backend: any FileBackendProtocol,
        nodeId: String,
        remotePath: String,
        confinedRoot: String? = nil,
        knownTotalSize: UInt64 = 0,
        chunkSize: UInt64 = 512 * 1024,
        maxCachedChunks: Int = RemoteByteRangeCache.defaultMaxCachedChunks
    ) {
        self.backend = backend
        self.nodeId = nodeId
        self.remotePath = remotePath
        self.confinedRoot = confinedRoot
        self.chunkSize = max(4096, chunkSize)
        self.maxCachedChunks = max(2, maxCachedChunks)
        self.stateLock = OSAllocatedUnfairLock(
            initialState: State(
                resolvedTotalSize: knownTotalSize,
                hasResolvedTotalSize: knownTotalSize > 0
            )
        )
    }

    public var cachedTotalSize: UInt64 {
        stateLock.withLock { $0.resolvedTotalSize }
    }

    public func invalidate() {
        let (blockTasks, blockConts, sizeTask, sizeConts): (
            [Task<Void, Never>],
            [CheckedContinuation<Data, Error>],
            Task<Void, Never>?,
            [CheckedContinuation<UInt64, Error>]
        ) = stateLock.withLock { st in
            st.invalidated = true
            var bTasks: [Task<Void, Never>] = []
            var bConts: [CheckedContinuation<Data, Error>] = []
            for entry in st.inFlight.values {
                entry.result = .failure(CancellationError())
                bConts.append(contentsOf: entry.continuations.values)
                entry.continuations.removeAll()
                entry.pendingWaiters.removeAll()
                if let t = entry.task { bTasks.append(t) }
            }
            st.inFlight.removeAll()

            var sTask: Task<Void, Never>?
            var sConts: [CheckedContinuation<UInt64, Error>] = []
            if let probe = st.inFlightSizeProbe {
                probe.result = .failure(CancellationError())
                sConts.append(contentsOf: probe.continuations.values)
                probe.continuations.removeAll()
                probe.pendingWaiters.removeAll()
                sTask = probe.task
                st.inFlightSizeProbe = nil
            }

            st.chunks.removeAll()
            st.lruOrder.removeAll()
            return (bTasks, bConts, sTask, sConts)
        }

        sizeTask?.cancel()
        for t in blockTasks {
            t.cancel()
        }
        for c in sizeConts {
            c.resume(throwing: CancellationError())
        }
        for c in blockConts {
            c.resume(throwing: CancellationError())
        }
    }

    /// Resolves total remote file size once, coalescing concurrent callers and propagating cancellation
    /// immediately to the cancelled caller (and cancelling the underlying RPC only once all waiters cancel).
    public func resolveTotalSize() async throws -> UInt64 {
        try Task.checkCancellation()
        let waiterId = UUID()
        enum ProbeLookup {
            case hit(UInt64)
            case cancelled
            case awaitEntry(InFlightEntry<UInt64>)
        }

        let lookup: ProbeLookup = stateLock.withLock { st in
            if st.invalidated {
                return .cancelled
            }
            if st.hasResolvedTotalSize {
                return .hit(st.resolvedTotalSize)
            }
            if let existing = st.inFlightSizeProbe {
                existing.pendingWaiters.insert(waiterId)
                return .awaitEntry(existing)
            }
            let entry = InFlightEntry<UInt64>()
            entry.pendingWaiters.insert(waiterId)
            st.inFlightSizeProbe = entry
            entry.task = Task<Void, Never> { [backend, nodeId, remotePath, confinedRoot, chunkSize] in
                do {
                    try Task.checkCancellation()
                    let probe = try await backend.readFileRange(
                        nodeId: nodeId,
                        path: remotePath,
                        offset: 0,
                        length: UInt32(min(chunkSize, 64 * 1024)),
                        confinedRoot: confinedRoot
                    )
                    self.completeSizeProbe(entry: entry, probe: probe, outcome: .success(probe.totalSize))
                } catch {
                    self.completeSizeProbe(entry: entry, probe: nil, outcome: .failure(error))
                }
            }
            return .awaitEntry(entry)
        }

        switch lookup {
        case .hit(let size):
            return size
        case .cancelled:
            throw CancellationError()
        case .awaitEntry(let entry):
            return try await awaitCoalescedEntry(entry, waiterId: waiterId) { st in
                if st.inFlightSizeProbe === entry {
                    st.inFlightSizeProbe = nil
                }
            }
        }
    }

    private func completeSizeProbe(
        entry: InFlightEntry<UInt64>,
        probe: CoreReadFileResult?,
        outcome: Result<UInt64, Error>
    ) {
        let waiters: [CheckedContinuation<UInt64, Error>] = stateLock.withLock { st in
            if st.inFlightSizeProbe === entry {
                st.inFlightSizeProbe = nil
            }
            if let probe, !st.invalidated {
                if probe.totalSize > 0 || probe.eof {
                    st.resolvedTotalSize = probe.totalSize
                    st.hasResolvedTotalSize = true
                }
                if probe.eof && (!probe.data.isEmpty || probe.totalSize == 0) {
                    st.chunks[0] = probe.data
                    st.lruOrder.removeAll { $0 == 0 }
                    st.lruOrder.append(0)
                    while st.lruOrder.count > maxCachedChunks {
                        let evicted = st.lruOrder.removeFirst()
                        st.chunks.removeValue(forKey: evicted)
                    }
                }
            }
            guard entry.result == nil else { return [] }
            entry.result = outcome
            let conts = Array(entry.continuations.values)
            entry.continuations.removeAll()
            entry.pendingWaiters.removeAll()
            entry.earlyCancelledWaiters.removeAll()
            return conts
        }
        for c in waiters {
            c.resume(with: outcome)
        }
    }

    /// Fetches a single aligned chunk, coalescing concurrent callers for the same block,
    /// propagating cancellation immediately per waiter (and cancelling the RPC only when all waiters
    /// cancel), and looping through short reads.
    public func fetchAlignedBlock(blockIndex: UInt64) async throws -> Data {
        try Task.checkCancellation()
        let waiterId = UUID()
        enum Lookup {
            case hit(Data)
            case cancelled
            case awaitEntry(InFlightEntry<Data>)
        }

        let lookup: Lookup = stateLock.withLock { st in
            if st.invalidated {
                return .cancelled
            }
            if let data = st.chunks[blockIndex] {
                if let idx = st.lruOrder.firstIndex(of: blockIndex) {
                    st.lruOrder.remove(at: idx)
                    st.lruOrder.append(blockIndex)
                }
                return .hit(data)
            }
            if let existing = st.inFlight[blockIndex] {
                existing.pendingWaiters.insert(waiterId)
                return .awaitEntry(existing)
            }
            let entry = InFlightEntry<Data>()
            entry.pendingWaiters.insert(waiterId)
            st.inFlight[blockIndex] = entry
            entry.task = Task<Void, Never> { [backend, nodeId, remotePath, confinedRoot, chunkSize] in
                do {
                    let blockStart = blockIndex * chunkSize
                    var assembled = Data()
                    var offset = blockStart
                    var remaining = chunkSize
                    var latestTotal: UInt64 = 0
                    var sawEOF = false

                    while remaining > 0 {
                        try Task.checkCancellation()
                        let res = try await backend.readFileRange(
                            nodeId: nodeId,
                            path: remotePath,
                            offset: offset,
                            length: UInt32(min(remaining, UInt64(UInt32.max))),
                            confinedRoot: confinedRoot
                        )
                        latestTotal = max(latestTotal, res.totalSize)
                        sawEOF = sawEOF || res.eof
                        if res.data.isEmpty { break }
                        if assembled.isEmpty {
                            assembled.reserveCapacity(
                                Int(min(chunkSize, max(UInt64(res.data.count), res.totalSize > blockStart ? res.totalSize - blockStart : 0)))
                            )
                        }
                        assembled.append(res.data)
                        let got = UInt64(res.data.count)
                        offset += got
                        if res.eof || got >= remaining || (res.totalSize > 0 && offset >= res.totalSize) {
                            break
                        }
                        remaining -= got
                    }

                    // Only cache non-empty blocks or genuine 0-byte EOF at block 0 (never cache transient empty reads).
                    let cacheable = !assembled.isEmpty || (blockStart == 0 && sawEOF && latestTotal == 0)
                    self.completeBlockFetch(
                        blockIndex: blockIndex,
                        entry: entry,
                        outcome: .success(assembled),
                        totalSize: latestTotal,
                        cacheable: cacheable
                    )
                } catch {
                    self.completeBlockFetch(
                        blockIndex: blockIndex,
                        entry: entry,
                        outcome: .failure(error),
                        totalSize: 0,
                        cacheable: false
                    )
                }
            }
            return .awaitEntry(entry)
        }

        switch lookup {
        case .hit(let data):
            return data
        case .cancelled:
            throw CancellationError()
        case .awaitEntry(let entry):
            return try await awaitCoalescedEntry(entry, waiterId: waiterId) { st in
                if st.inFlight[blockIndex] === entry {
                    st.inFlight.removeValue(forKey: blockIndex)
                }
            }
        }
    }

    private func awaitCoalescedEntry<Value: Sendable>(
        _ entry: InFlightEntry<Value>,
        waiterId: UUID,
        detachOnAllCancelled: @escaping @Sendable (inout State) -> Void
    ) async throws -> Value {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Value, Error>) in
                let immediate: Result<Value, Error>? = stateLock.withLock { st in
                    if entry.earlyCancelledWaiters.remove(waiterId) != nil {
                        return .failure(CancellationError())
                    }
                    if let finished = entry.result {
                        entry.pendingWaiters.remove(waiterId)
                        return finished
                    }
                    if st.invalidated {
                        entry.pendingWaiters.remove(waiterId)
                        return .failure(CancellationError())
                    }
                    entry.continuations[waiterId] = cont
                    return nil
                }
                if let immediate {
                    cont.resume(with: immediate)
                }
            }
        } onCancel: {
            let (contToFail, taskToCancel): (CheckedContinuation<Value, Error>?, Task<Void, Never>?) = stateLock.withLock { st in
                guard entry.pendingWaiters.remove(waiterId) != nil else {
                    return (nil, nil)
                }
                let parked = entry.continuations.removeValue(forKey: waiterId)
                if parked == nil {
                    entry.earlyCancelledWaiters.insert(waiterId)
                }
                if entry.pendingWaiters.isEmpty && entry.result == nil {
                    detachOnAllCancelled(&st)
                    entry.result = .failure(CancellationError())
                    return (parked, entry.task)
                }
                return (parked, nil)
            }
            contToFail?.resume(throwing: CancellationError())
            taskToCancel?.cancel()
        }
    }

    private func completeBlockFetch(
        blockIndex: UInt64,
        entry: InFlightEntry<Data>,
        outcome: Result<Data, Error>,
        totalSize: UInt64,
        cacheable: Bool
    ) {
        let waiters: [CheckedContinuation<Data, Error>] = stateLock.withLock { st in
            if st.inFlight[blockIndex] === entry {
                st.inFlight.removeValue(forKey: blockIndex)
            }
            if case .success(let data) = outcome {
                if totalSize > 0 || (cacheable && !st.hasResolvedTotalSize) {
                    st.resolvedTotalSize = totalSize
                    st.hasResolvedTotalSize = true
                }
                if !st.invalidated && cacheable {
                    st.chunks[blockIndex] = data
                    if let idx = st.lruOrder.firstIndex(of: blockIndex) {
                        st.lruOrder.remove(at: idx)
                    }
                    st.lruOrder.append(blockIndex)
                    while st.lruOrder.count > maxCachedChunks {
                        let evicted = st.lruOrder.removeFirst()
                        st.chunks.removeValue(forKey: evicted)
                    }
                }
            }
            guard entry.result == nil else { return [] }
            entry.result = outcome
            let conts = Array(entry.continuations.values)
            entry.continuations.removeAll()
            entry.pendingWaiters.removeAll()
            entry.earlyCancelledWaiters.removeAll()
            return conts
        }
        for c in waiters {
            c.resume(with: outcome)
        }
    }

    /// Reads the inclusive byte range `[start, endInclusive]` cleanly across aligned cached chunks.
    public func readRange(start: UInt64, endInclusive: UInt64) async throws -> (data: Data, totalSize: UInt64) {
        let total = try await resolveTotalSize()
        guard total > 0, start < total, start <= endInclusive else {
            return (Data(), total)
        }
        let clampedEnd = min(endInclusive, total - 1)
        let targetLen = Int(clamping: (clampedEnd - start) + 1)
        var result = Data()
        result.reserveCapacity(targetLen)

        var cursor = start
        let endExclusive = clampedEnd + 1
        while cursor < endExclusive {
            try Task.checkCancellation()
            let blockIndex = cursor / chunkSize
            let blockStart = blockIndex * chunkSize
            let block = try await fetchAlignedBlock(blockIndex: blockIndex)
            if block.isEmpty { break }

            let offsetInBlock = Int(cursor - blockStart)
            guard offsetInBlock < block.count else { break }
            let take = Int(min(endExclusive - cursor, UInt64(block.count - offsetInBlock)))
            guard take > 0 else { break }
            result.append(block[offsetInBlock..<(offsetInBlock + take)])
            cursor += UInt64(take)
        }
        let finalTotal = max(total, cachedTotalSize)
        return (result, finalTotal)
    }
}

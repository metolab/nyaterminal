import Foundation
import NyaCore
import os

/// Thread-safe, aligned byte-range block cache backed by `FileBackendProtocol.readFileRange`.
/// Features in-flight block coalescing, short-read completion loops, and bounded LRU eviction.
/// Shared by both `RemoteAVAssetResourceLoader` (native video/audio player) and
/// `RemoteFileSchemeHandler` (WebKit `<video>`/`<audio>` HTTP 206 Partial Content streaming).
public final class RemoteByteRangeCache: @unchecked Sendable {
    public let backend: any FileBackendProtocol
    public let nodeId: String
    public let remotePath: String
    public let chunkSize: UInt64
    public let maxCachedChunks: Int

    private struct State {
        var chunks: [UInt64: Data] = [:]
        var lruOrder: [UInt64] = []
        var inFlight: [UInt64: Task<Data, Error>] = [:]
        var resolvedTotalSize: UInt64
        var hasResolvedTotalSize: Bool
        var invalidated: Bool = false
    }

    private let stateLock: OSAllocatedUnfairLock<State>

    public init(
        backend: any FileBackendProtocol,
        nodeId: String,
        remotePath: String,
        knownTotalSize: UInt64 = 0,
        chunkSize: UInt64 = 512 * 1024,
        maxCachedChunks: Int = 64
    ) {
        self.backend = backend
        self.nodeId = nodeId
        self.remotePath = remotePath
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
        let tasksToCancel: [Task<Data, Error>] = stateLock.withLock { st in
            st.invalidated = true
            let tasks = Array(st.inFlight.values)
            st.inFlight.removeAll()
            st.chunks.removeAll()
            st.lruOrder.removeAll()
            return tasks
        }
        for t in tasksToCancel {
            t.cancel()
        }
    }

    /// Resolves total remote file size once (handling 0-byte files without repeated backend probes).
    public func resolveTotalSize() async throws -> UInt64 {
        let cached: UInt64? = stateLock.withLock { st in
            st.hasResolvedTotalSize ? st.resolvedTotalSize : nil
        }
        if let cached { return cached }

        let probe = try await backend.readFileRange(
            nodeId: nodeId,
            path: remotePath,
            offset: 0,
            length: UInt32(min(chunkSize, 64 * 1024))
        )
        stateLock.withLock { st in
            st.resolvedTotalSize = probe.totalSize
            st.hasResolvedTotalSize = true
            if !st.invalidated && probe.eof {
                st.chunks[0] = probe.data
                st.lruOrder.removeAll { $0 == 0 }
                st.lruOrder.append(0)
            }
        }
        return probe.totalSize
    }

    /// Fetches a single aligned chunk, coalescing concurrent callers for the same block and
    /// looping through any short reads until the full chunk or EOF is reached.
    public func fetchAlignedBlock(blockIndex: UInt64) async throws -> Data {
        enum Lookup {
            case hit(Data)
            case join(Task<Data, Error>)
            case start(Task<Data, Error>)
        }

        let lookup: Lookup = stateLock.withLock { st in
            if let data = st.chunks[blockIndex] {
                if let idx = st.lruOrder.firstIndex(of: blockIndex) {
                    st.lruOrder.remove(at: idx)
                    st.lruOrder.append(blockIndex)
                }
                return .hit(data)
            }
            if let existing = st.inFlight[blockIndex] {
                return .join(existing)
            }
            let fetchTask = Task<Data, Error> { [backend, nodeId, remotePath, chunkSize] in
                let blockStart = blockIndex * chunkSize
                var assembled = Data()
                var offset = blockStart
                var remaining = chunkSize
                var latestTotal: UInt64 = 0

                while remaining > 0 {
                    try Task.checkCancellation()
                    let res = try await backend.readFileRange(
                        nodeId: nodeId,
                        path: remotePath,
                        offset: offset,
                        length: UInt32(min(remaining, UInt64(UInt32.max)))
                    )
                    latestTotal = max(latestTotal, res.totalSize)
                    if res.data.isEmpty { break }
                    if assembled.isEmpty {
                        assembled.reserveCapacity(Int(min(chunkSize, max(UInt64(res.data.count), res.totalSize > blockStart ? res.totalSize - blockStart : 0))))
                    }
                    assembled.append(res.data)
                    let got = UInt64(res.data.count)
                    offset += got
                    if res.eof || got >= remaining || (res.totalSize > 0 && offset >= res.totalSize) {
                        break
                    }
                    remaining -= got
                }

                // Store totalSize + chunk atomically before returning.
                self.finishBlockFetch(blockIndex: blockIndex, data: assembled, totalSize: latestTotal)
                return assembled
            }
            st.inFlight[blockIndex] = fetchTask
            return .start(fetchTask)
        }

        switch lookup {
        case .hit(let data):
            return data
        case .join(let task), .start(let task):
            do {
                return try await task.value
            } catch {
                stateLock.withLock { st in
                    if st.inFlight[blockIndex] == task {
                        st.inFlight.removeValue(forKey: blockIndex)
                    }
                }
                throw error
            }
        }
    }

    private func finishBlockFetch(blockIndex: UInt64, data: Data, totalSize: UInt64) {
        stateLock.withLock { st in
            st.inFlight.removeValue(forKey: blockIndex)
            if totalSize > 0 || !st.hasResolvedTotalSize {
                st.resolvedTotalSize = totalSize
                st.hasResolvedTotalSize = true
            }
            guard !st.invalidated else { return }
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

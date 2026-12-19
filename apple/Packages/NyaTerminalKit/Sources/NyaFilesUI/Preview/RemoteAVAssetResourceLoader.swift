import AVFoundation
import Foundation
import NyaCore
import os
import UniformTypeIdentifiers

/// On-demand byte-range `AVAssetResourceLoaderDelegate` backed by `FileBackendProtocol.readFileRange`.
/// Allows remote video and audio files (even hundreds of MBs) to begin playing and scrubbing immediately
/// over E2EE WSS/Direct without downloading the entire file first!
public final class RemoteAVAssetResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    public static let customScheme = "nyaterminal-stream"

    private let backend: any FileBackendProtocol
    private let nodeId: String
    private let remotePath: String
    private let contentTypeIdentifier: String
    private let knownTotalSize: UInt64

    /// Aligned 512 KB chunk cache (capped at 32 MB) so moov-atom probes and seek-backs avoid redundant RPCs.
    private let chunkSize: UInt64 = 512 * 1024
    private let maxCachedChunks = 64

    private struct CacheState {
        var chunks: [UInt64: Data] = [:]
        var lruOrder: [UInt64] = []
        var resolvedTotalSize: UInt64
        var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
        var invalidated: Bool = false
    }

    private let stateLock: OSAllocatedUnfairLock<CacheState>
    public let loaderQueue = DispatchQueue(label: "moe.lyn.nyaterminal.v2.avloader", qos: .userInitiated)

    public init(
        backend: any FileBackendProtocol,
        nodeId: String,
        remotePath: String,
        fileName: String,
        totalSize: UInt64
    ) {
        self.backend = backend
        self.nodeId = nodeId
        self.remotePath = remotePath
        self.knownTotalSize = totalSize
        self.contentTypeIdentifier = FileClassification.utType(for: fileName, isDirectory: false).identifier
        self.stateLock = OSAllocatedUnfairLock(initialState: CacheState(resolvedTotalSize: totalSize))
        super.init()
    }

    public func makeAsset() -> AVURLAsset {
        var comps = URLComponents()
        comps.scheme = Self.customScheme
        comps.host = "remote"
        comps.path = remotePath.hasPrefix("/") ? remotePath : "/" + remotePath
        let url = comps.url ?? URL(string: "\(Self.customScheme)://remote/media")!
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: loaderQueue)
        return asset
    }

    public func invalidate() {
        let tasksToCancel: [Task<Void, Never>] = stateLock.withLock { st in
            st.invalidated = true
            let all = Array(st.tasks.values)
            st.tasks.removeAll()
            st.chunks.removeAll()
            st.lruOrder.removeAll()
            return all
        }
        for t in tasksToCancel {
            t.cancel()
        }
    }

    deinit {
        invalidate()
    }

    // MARK: - AVAssetResourceLoaderDelegate

    public func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        let isInvalid = stateLock.withLock { $0.invalidated }
        if isInvalid { return false }

        let reqKey = ObjectIdentifier(loadingRequest)
        let task = Task { [weak self] in
            guard let self else { return }
            await self.fulfill(loadingRequest)
            self.stateLock.withLock { _ = $0.tasks.removeValue(forKey: reqKey) }
        }
        stateLock.withLock { $0.tasks[reqKey] = task }
        return true
    }

    public func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let reqKey = ObjectIdentifier(loadingRequest)
        let task = stateLock.withLock { $0.tasks.removeValue(forKey: reqKey) }
        task?.cancel()
    }

    // MARK: - Range Fulfillment

    private func fulfill(_ loadingRequest: AVAssetResourceLoadingRequest) async {
        do {
            // Fill content info if requested
            if let infoReq = loadingRequest.contentInformationRequest {
                var size = stateLock.withLock { $0.resolvedTotalSize }
                if size == 0 {
                    let probe = try await backend.readFileRange(nodeId: nodeId, path: remotePath, offset: 0, length: 1)
                    let probedSize = probe.totalSize
                    size = probedSize
                    stateLock.withLock { $0.resolvedTotalSize = probedSize }
                }
                infoReq.contentType = contentTypeIdentifier
                infoReq.contentLength = Int64(clamping: size)
                infoReq.isByteRangeAccessSupported = true
            }

            guard let dataReq = loadingRequest.dataRequest else {
                loadingRequest.finishLoading()
                return
            }

            let totalSize = stateLock.withLock { $0.resolvedTotalSize }
            var currentOffset = UInt64(max(0, dataReq.currentOffset))
            let endOffset: UInt64
            if dataReq.requestsAllDataToEndOfResource {
                endOffset = totalSize
            } else {
                let reqEnd = UInt64(max(0, dataReq.requestedOffset)) + UInt64(max(0, dataReq.requestedLength))
                endOffset = totalSize > 0 ? min(reqEnd, totalSize) : reqEnd
            }

            while currentOffset < endOffset {
                if Task.isCancelled || loadingRequest.isCancelled {
                    return
                }
                let blockIndex = currentOffset / chunkSize
                let blockStart = blockIndex * chunkSize
                let blockData = try await fetchAlignedBlock(blockIndex: blockIndex, blockStart: blockStart)
                if Task.isCancelled || loadingRequest.isCancelled {
                    return
                }
                if blockData.isEmpty { break }

                let offsetInBlock = Int(currentOffset - blockStart)
                guard offsetInBlock < blockData.count else { break }
                let remainingNeeded = Int(min(endOffset - currentOffset, UInt64(blockData.count - offsetInBlock)))
                guard remainingNeeded > 0 else { break }

                let slice = blockData[offsetInBlock..<(offsetInBlock + remainingNeeded)]
                dataReq.respond(with: Data(slice))
                currentOffset += UInt64(remainingNeeded)
            }

            if !loadingRequest.isCancelled {
                loadingRequest.finishLoading()
            }
        } catch is CancellationError {
            return
        } catch {
            if !loadingRequest.isCancelled {
                loadingRequest.finishLoading(with: error)
            }
        }
    }

    private func fetchAlignedBlock(blockIndex: UInt64, blockStart: UInt64) async throws -> Data {
        if let cached = stateLock.withLock({ st -> Data? in
            guard let data = st.chunks[blockIndex] else { return nil }
            if let idx = st.lruOrder.firstIndex(of: blockIndex) {
                st.lruOrder.remove(at: idx)
                st.lruOrder.append(blockIndex)
            }
            return data
        }) {
            return cached
        }

        let res = try await backend.readFileRange(
            nodeId: nodeId,
            path: remotePath,
            offset: blockStart,
            length: UInt32(chunkSize)
        )
        let data = res.data
        stateLock.withLock { st in
            if res.totalSize > 0 {
                st.resolvedTotalSize = res.totalSize
            }
            if !st.invalidated {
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
        return data
    }
}

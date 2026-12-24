import AVFoundation
import Foundation
import NyaCore
import os
import UniformTypeIdentifiers

/// On-demand byte-range `AVAssetResourceLoaderDelegate` backed by `RemoteByteRangeCache`.
/// Allows remote video and audio files (even hundreds of MBs) to begin playing and scrubbing immediately
/// over E2EE WSS/Direct without downloading the entire file first.
public final class RemoteAVAssetResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    public static let customScheme = "nyaterminal-stream"

    private let rangeCache: RemoteByteRangeCache
    private let remotePath: String
    private let contentTypeIdentifier: String

    private final class RequestEntry: @unchecked Sendable {
        var task: Task<Void, Never>?
        var cancelled: Bool = false
    }

    private struct TaskState {
        var entries: [ObjectIdentifier: RequestEntry] = [:]
        var invalidated: Bool = false
    }

    private let stateLock = OSAllocatedUnfairLock<TaskState>(initialState: TaskState())
    public let loaderQueue = DispatchQueue(label: "moe.lyn.nyaterminal.v2.avloader", qos: .userInitiated)

    public init(
        backend: any FileBackendProtocol,
        nodeId: String,
        remotePath: String,
        fileName: String,
        totalSize: UInt64
    ) {
        self.rangeCache = RemoteByteRangeCache(
            backend: backend,
            nodeId: nodeId,
            remotePath: remotePath,
            knownTotalSize: totalSize
        )
        self.remotePath = remotePath
        self.contentTypeIdentifier = FileClassification.utType(for: fileName, isDirectory: false).identifier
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
            let all = st.entries.values.compactMap { entry -> Task<Void, Never>? in
                entry.cancelled = true
                return entry.task
            }
            st.entries.removeAll()
            return all
        }
        rangeCache.invalidate()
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
        let reqKey = ObjectIdentifier(loadingRequest)
        let entry = RequestEntry()
        let accepted: Bool = stateLock.withLock { st in
            guard !st.invalidated else { return false }
            st.entries[reqKey] = entry
            return true
        }
        guard accepted else { return false }

        let task = Task { [weak self] in
            guard let self else { return }
            await self.fulfill(loadingRequest, entry: entry)
            self.stateLock.withLock { _ = $0.entries.removeValue(forKey: reqKey) }
        }
        let shouldCancelNow: Bool = stateLock.withLock { st in
            if st.invalidated || entry.cancelled {
                st.entries.removeValue(forKey: reqKey)
                return true
            }
            entry.task = task
            return false
        }
        if shouldCancelNow {
            task.cancel()
        }
        return true
    }

    public func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let reqKey = ObjectIdentifier(loadingRequest)
        let task: Task<Void, Never>? = stateLock.withLock { st in
            guard let entry = st.entries.removeValue(forKey: reqKey) else { return nil }
            entry.cancelled = true
            return entry.task
        }
        task?.cancel()
    }

    // MARK: - Range Fulfillment

    private func isRequestCancelled(_ loadingRequest: AVAssetResourceLoadingRequest, entry: RequestEntry) -> Bool {
        if Task.isCancelled || loadingRequest.isCancelled { return true }
        return stateLock.withLock { $0.invalidated || entry.cancelled }
    }

    private func onLoaderQueue(_ work: @escaping () -> Void) async {
        await withCheckedContinuation { cont in
            loaderQueue.async {
                work()
                cont.resume()
            }
        }
    }

    private func fulfill(_ loadingRequest: AVAssetResourceLoadingRequest, entry: RequestEntry) async {
        do {
            let totalSize = try await rangeCache.resolveTotalSize()
            if isRequestCancelled(loadingRequest, entry: entry) { return }

            if loadingRequest.contentInformationRequest != nil {
                let cti = contentTypeIdentifier
                await onLoaderQueue {
                    guard !self.isRequestCancelled(loadingRequest, entry: entry) else { return }
                    if let infoReq = loadingRequest.contentInformationRequest {
                        infoReq.contentType = cti
                        infoReq.contentLength = Int64(clamping: totalSize)
                        infoReq.isByteRangeAccessSupported = true
                    }
                }
            }

            guard let dataReq = loadingRequest.dataRequest else {
                await onLoaderQueue {
                    guard !self.isRequestCancelled(loadingRequest, entry: entry) else { return }
                    loadingRequest.finishLoading()
                }
                return
            }

            var currentOffset = UInt64(max(0, dataReq.currentOffset))
            let endOffset: UInt64
            if dataReq.requestsAllDataToEndOfResource {
                endOffset = totalSize
            } else {
                let reqEnd = UInt64(max(0, dataReq.requestedOffset)) + UInt64(max(0, dataReq.requestedLength))
                endOffset = totalSize > 0 ? min(reqEnd, totalSize) : reqEnd
            }

            let chunkSize = rangeCache.chunkSize
            while currentOffset < endOffset {
                if isRequestCancelled(loadingRequest, entry: entry) { return }
                let blockIndex = currentOffset / chunkSize
                let blockStart = blockIndex * chunkSize
                let blockData = try await rangeCache.fetchAlignedBlock(blockIndex: blockIndex)
                if isRequestCancelled(loadingRequest, entry: entry) { return }
                if blockData.isEmpty { break }

                let offsetInBlock = Int(currentOffset - blockStart)
                guard offsetInBlock < blockData.count else { break }
                let remainingNeeded = Int(min(endOffset - currentOffset, UInt64(blockData.count - offsetInBlock)))
                guard remainingNeeded > 0 else { break }

                let slice = Data(blockData[offsetInBlock..<(offsetInBlock + remainingNeeded)])
                await onLoaderQueue {
                    guard !self.isRequestCancelled(loadingRequest, entry: entry) else { return }
                    dataReq.respond(with: slice)
                }
                currentOffset += UInt64(remainingNeeded)
            }

            await onLoaderQueue {
                guard !self.isRequestCancelled(loadingRequest, entry: entry) else { return }
                loadingRequest.finishLoading()
            }
        } catch is CancellationError {
            return
        } catch {
            await onLoaderQueue {
                guard !self.isRequestCancelled(loadingRequest, entry: entry) else { return }
                loadingRequest.finishLoading(with: error)
            }
        }
    }
}

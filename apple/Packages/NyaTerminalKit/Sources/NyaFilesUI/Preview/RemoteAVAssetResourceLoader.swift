import AVFoundation
import Foundation
import NyaCore
import os
import UniformTypeIdentifiers

/// On-demand byte-range `AVAssetResourceLoaderDelegate` backed by `RemoteByteRangeCache`.
/// Allows remote video and audio files (even hundreds of MBs) to begin playing and scrubbing immediately
/// over E2EE WSS/Direct without downloading the entire file first, while gating background fetches
/// via AVFoundation playback-buffer backpressure rather than prematurely terminating requests.
public final class RemoteAVAssetResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    public static let customScheme = "nyaterminal-stream"

    private let rangeCache: RemoteByteRangeCache
    private let remotePath: String
    private let contentTypeIdentifier: String

    private final class RequestEntry: @unchecked Sendable {
        var task: Task<Void, Never>?
        var cancelled: Bool = false
        var activeWaiterId: UUID?
    }

    private struct TaskState {
        var entries: [ObjectIdentifier: RequestEntry] = [:]
        var invalidated: Bool = false
        var fetchAllowed: Bool = true
        var backpressureWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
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

    /// Updates backpressure gate based on `AVPlayerItem.isPlaybackBufferFull` / playback state.
    /// When `false`, long open-ended loading requests pause after their current bounded window instead
    /// of calling `finishLoading()` early (which would truncate playback in AVFoundation).
    public func setFetchAllowed(_ allowed: Bool) {
        let toResume: [CheckedContinuation<Void, Error>] = stateLock.withLock { st in
            st.fetchAllowed = allowed
            guard allowed, !st.invalidated else { return [] }
            let list = Array(st.backpressureWaiters.values)
            st.backpressureWaiters.removeAll()
            for entry in st.entries.values {
                entry.activeWaiterId = nil
            }
            return list
        }
        for cont in toResume {
            cont.resume()
        }
    }

    public func invalidate() {
        let (tasksToCancel, waitersToFail): ([Task<Void, Never>], [CheckedContinuation<Void, Error>]) = stateLock.withLock { st in
            st.invalidated = true
            let all = st.entries.values.compactMap { entry -> Task<Void, Never>? in
                entry.cancelled = true
                entry.activeWaiterId = nil
                return entry.task
            }
            st.entries.removeAll()
            let waiters = Array(st.backpressureWaiters.values)
            st.backpressureWaiters.removeAll()
            return (all, waiters)
        }
        rangeCache.invalidate()
        for cont in waitersToFail {
            cont.resume(throwing: CancellationError())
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
        let (task, waiter): (Task<Void, Never>?, CheckedContinuation<Void, Error>?) = stateLock.withLock { st in
            guard let entry = st.entries.removeValue(forKey: reqKey) else { return (nil, nil) }
            entry.cancelled = true
            let cont = entry.activeWaiterId.flatMap { st.backpressureWaiters.removeValue(forKey: $0) }
            entry.activeWaiterId = nil
            return (entry.task, cont)
        }
        waiter?.resume(throwing: CancellationError())
        task?.cancel()
    }

    // MARK: - Range Fulfillment

    private func isRequestCancelled(_ loadingRequest: AVAssetResourceLoadingRequest, entry: RequestEntry) -> Bool {
        if Task.isCancelled || loadingRequest.isCancelled { return true }
        return stateLock.withLock { $0.invalidated || entry.cancelled }
    }

    private func waitForFetchPermission(_ loadingRequest: AVAssetResourceLoadingRequest, entry: RequestEntry) async throws {
        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                enum Action {
                    case resume
                    case fail
                    case parked
                }
                let action: Action = stateLock.withLock { st in
                    if st.invalidated || entry.cancelled || Task.isCancelled || loadingRequest.isCancelled {
                        return .fail
                    }
                    if st.fetchAllowed {
                        return .resume
                    }
                    st.backpressureWaiters[waiterId] = cont
                    entry.activeWaiterId = waiterId
                    return .parked
                }
                switch action {
                case .resume:
                    cont.resume()
                case .fail:
                    cont.resume(throwing: CancellationError())
                case .parked:
                    break
                }
            }
        } onCancel: {
            let cont: CheckedContinuation<Void, Error>? = stateLock.withLock { st in
                if entry.activeWaiterId == waiterId {
                    entry.activeWaiterId = nil
                }
                return st.backpressureWaiters.removeValue(forKey: waiterId)
            }
            cont?.resume(throwing: CancellationError())
        }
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

            #if os(iOS)
            let maxBytesPerWindow: UInt64 = 4 * 1024 * 1024
            #else
            let maxBytesPerWindow: UInt64 = 8 * 1024 * 1024
            #endif

            var currentOffset = UInt64(max(0, dataReq.currentOffset))
            let endOffset: UInt64
            if dataReq.requestsAllDataToEndOfResource {
                endOffset = totalSize
            } else {
                let reqEnd = UInt64(max(0, dataReq.requestedOffset)) + UInt64(max(0, dataReq.requestedLength))
                endOffset = totalSize > 0 ? min(reqEnd, totalSize) : reqEnd
            }

            let chunkSize = rangeCache.chunkSize
            var bytesDeliveredInWindow: UInt64 = 0

            while currentOffset < endOffset {
                if isRequestCancelled(loadingRequest, entry: entry) { return }

                // True backpressure: once a bounded prefetch window has been pushed to AVFoundation,
                // suspend cleanly if the playback buffer is full rather than calling finishLoading()
                // early (which would signal premature EOF to AVPlayer).
                if bytesDeliveredInWindow >= maxBytesPerWindow {
                    try await waitForFetchPermission(loadingRequest, entry: entry)
                    if isRequestCancelled(loadingRequest, entry: entry) { return }
                    bytesDeliveredInWindow = 0
                }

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
                bytesDeliveredInWindow += UInt64(remainingNeeded)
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

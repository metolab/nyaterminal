import Foundation
import NyaCore
import Observation

/// Holds the single persistent `FileBrowserModel` + per-window saved navigation state + shared
/// `FileDirectoryCache` so toggling the Files drawer (`⌥⌘F`) or switching terminal windows NEVER
/// tears down `NSTableView` or causes frame-drop stutters!
@MainActor
@Observable
public final class FileWorkspaceStore {
    public let directoryCache = FileDirectoryCache(maxEntries: 96)
    public private(set) var activeModel: FileBrowserModel?

    @ObservationIgnored private var savedByKey: [String: FileBrowserModel.SavedState] = [:]
    @ObservationIgnored private var activeKey: String?

    public init() {}

    /// Ensures the persistent `FileBrowserModel` exists and switches it instantaneously to the
    /// active `(nodeId, windowId)` context without recreating AppKit views.
    @discardableResult
    public func ensureModel(
        store: FleetStore,
        nodeId: String,
        windowId: String?,
        defaultPath: String
    ) -> FileBrowserModel {
        let key = "\(nodeId)::\(windowId ?? "_node_")"

        if let model = activeModel {
            if activeKey != key {
                if let prevKey = activeKey {
                    savedByKey[prevKey] = model.captureState()
                }
                activeKey = key
                model.switchContext(
                    nodeId: nodeId,
                    saved: savedByKey[key],
                    defaultPath: defaultPath
                )
            }
            return model
        }

        #if canImport(AppKit)
        FileTypes.prewarmCommonIcons()
        #endif

        let created = FileBrowserModel(
            store: store,
            nodeId: nodeId,
            initialPath: savedByKey[key]?.path ?? defaultPath,
            directoryCache: directoryCache
        )
        activeModel = created
        activeKey = key
        created.load(path: created.currentPath, recordHistory: false, preferCache: true, silentRefresh: false)
        return created
    }

    /// Jumps the persistent Files panel directly to a specific directory on `nodeId`
    /// (e.g. when clicking a folder path in the terminal).
    public func navigate(
        store: FleetStore,
        nodeId: String,
        windowId: String?,
        toDirectory path: String
    ) {
        let model = ensureModel(store: store, nodeId: nodeId, windowId: windowId, defaultPath: path)
        model.load(path: path, recordHistory: true)
    }

    /// Snapshots current folder state when the Files drawer is hidden so reopening restores instantly.
    public func persistActiveState() {
        if let key = activeKey, let model = activeModel {
            savedByKey[key] = model.captureState()
        }
    }
}

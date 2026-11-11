import Domain
import Foundation
import HostLink
import Transfers

/// What the files feature needs. Tests hand it a fake file system. The last two are Debug-only ways past a system picker.
public struct FilesDependencies: Sendable {
    public let fileSystems: any FileSystemProviding
    public let transfers: TransferCenter
    /// Where a download goes when nobody chooses: on iOS, the app's documents. A Mac always asks, so `nil` there. Nothing makes it
    /// until a download goes there.
    public let downloads: URL?
    public let directoryLimit: Int
    public let testUploadFile: URL?
    public let testDownloadDirectory: URL?
    /// Where Quick Look's copies go while shown. Private to the app, and emptied as each preview closes.
    public let quickLookCache: URL

    public init(
        fileSystems: any FileSystemProviding, transfers: TransferCenter, downloads: URL?, directoryLimit: Int = 100_000,
        testUploadFile: URL? = nil, testDownloadDirectory: URL? = nil,
        quickLookCache: URL = FileManager.default.temporaryDirectory.appendingPathComponent("nyaterminal-quicklook")
    ) {
        self.quickLookCache = quickLookCache
        self.fileSystems = fileSystems
        self.transfers = transfers
        self.downloads = downloads
        self.directoryLimit = directoryLimit
        self.testUploadFile = testUploadFile
        self.testDownloadDirectory = testDownloadDirectory
    }
}

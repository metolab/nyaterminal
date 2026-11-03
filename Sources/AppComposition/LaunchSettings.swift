import FeatureFiles
import Foundation
import HostLink
import Navigation
import Transfers

/// Where this run of the app keeps its data.
struct LaunchSettings {
    var dataDirectory: URL

    static func current() -> LaunchSettings {
        #if DEBUG
        if let override = ProcessInfo.processInfo.environment[TestHookEnvironment.dataDirectory] {
            return LaunchSettings(dataDirectory: URL(fileURLWithPath: override))
        }
        #endif
        return LaunchSettings(dataDirectory: standardDirectory())
    }

    /// Application Support. Debug builds keep their own directory, because their secrets are in a
    /// different store and a shared host list would refer to secrets that are not there.
    private static func standardDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #if DEBUG
        return base.appendingPathComponent("nyaterminal-development", isDirectory: true)
        #else
        return base.appendingPathComponent("nyaterminal", isDirectory: true)
        #endif
    }

    /// Debug runs under a test get pretend pickers, as a system picker cannot be driven. See `docs/DEFERRED.md`.
    static func filesDependencies(
        _ fileSystems: any FileSystemProviding, _ transfers: TransferCenter, launch: LaunchSettings
    ) -> FilesDependencies {
        let downloads = downloadsDirectory(launch: launch)
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        return FilesDependencies(
            fileSystems: fileSystems, transfers: transfers, downloads: downloads,
            testUploadFile: environment[TestHookEnvironment.uploadFile].map { URL(fileURLWithPath: $0) },
            testDownloadDirectory: environment[TestHookEnvironment.downloadDirectory].map { URL(fileURLWithPath: $0) }
        )
        #else
        return FilesDependencies(fileSystems: fileSystems, transfers: transfers, downloads: downloads)
        #endif
    }

    /// Where a download goes when nobody chooses, worked out and not made: starting the app touches nothing outside its own data.
    /// A Mac asks each time with the system's folder picker, so it has none, and `~/Documents` stays out of it: it is protected,
    /// and asking for it can raise a prompt. On iOS it is the app's own `Documents`, which is what the Files app shows.
    static func downloadsDirectory(launch: LaunchSettings) -> URL? {
        #if DEBUG
        if ProcessInfo.processInfo.environment[TestHookEnvironment.dataDirectory] != nil {
            return launch.dataDirectory.appendingPathComponent("Downloads", isDirectory: true)
        }
        #endif
        guard !LocalMachine.isSupported else { return nil }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? launch.dataDirectory
        return documents.appendingPathComponent("Downloads", isDirectory: true)
    }
}

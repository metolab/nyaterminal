import Foundation
import HostLink

/// Removes temporary files that a crash or a lost connection left behind. Transfers do not survive quitting, so what is old in a
/// directory is nobody's any more. A transfer that is running writes to its file, so the age is from its last write, and a day is far
/// longer than any wait for a connection. Only the exact names this app makes, only regular files, only in the directory looked at.
public enum StaleParts {
    public static let age: TimeInterval = 24 * 60 * 60

    public static func stale(in entries: [RemoteDirectoryEntry], now: Date = Date()) -> [RemoteDirectoryEntry] {
        entries.filter { entry in
            guard SafeName.isTemporaryName(entry.name), entry.attributes.type == .file,
                  let modified = entry.attributes.modified else { return false }
            return now.timeIntervalSince(modified) > age
        }
    }

    /// Best effort and in the background: a listing is not held up, and a failure means nothing.
    public static func sweep(
        _ entries: [RemoteDirectoryEntry], in directory: RemotePath, on fileSystem: any RemoteFileSystem
    ) {
        let doomed = stale(in: entries)
        guard !doomed.isEmpty else { return }
        Task.detached(priority: .utility) {
            for entry in doomed { try? await fileSystem.removeFile(directory.appending(entry)) }
        }
    }

    /// The same for a folder downloads go to.
    static func sweepLocal(in directory: String, now: Date = Date()) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return }
        for name in names where SafeName.isTemporaryName(name) {
            let path = (directory as NSString).appendingPathComponent(name)
            guard let attributes = try? LocalFiles.attributes(of: path), attributes.kind == .file,
                  now.timeIntervalSince1970 - attributes.modified > age else { continue }
            unlink(path)
        }
    }
}

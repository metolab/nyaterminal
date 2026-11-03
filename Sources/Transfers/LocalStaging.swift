import Darwin
import Foundation

/// Directories in the system's temporary directory for a file on its way somewhere else: a row dragged out of Files, a file dropped
/// onto a terminal. Each is `nyaterminal-<kind>-<UUID>`. Making one sweeps that kind's older than `keepFor`, so that one nobody could
/// remove (the system may still be copying a dragged file when its drag ends) goes eventually. Nothing else is ever touched: only
/// that exact name pattern, only real directories, never through a symlink.
public struct LocalStaging: Sendable {
    public let kind: String
    public let keepFor: TimeInterval
    private let root: URL

    public init(kind: String, keepFor: TimeInterval, root: URL = FileManager.default.temporaryDirectory) {
        self.kind = kind
        self.keepFor = keepFor
        self.root = root
    }

    public static let dragOut = LocalStaging(kind: "drag", keepFor: 3600)
    public static let drop = LocalStaging(kind: "drop", keepFor: 24 * 3600)

    private var prefix: String { "nyaterminal-\(kind)-" }

    /// A new, empty directory, private to this user, after sweeping old ones.
    public func makeDirectory(now: Date = Date()) throws -> URL {
        sweep(now: now)
        let directory = root.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        return directory
    }

    /// Removes this kind's directories last changed more than `keepFor` ago. Best effort.
    public func sweep(now: Date = Date()) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for name in names where isOurs(name) {
            let path = root.appendingPathComponent(name).path
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
            let changed = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
            if now.timeIntervalSince(changed) > keepFor { try? FileManager.default.removeItem(atPath: path) }
        }
    }

    /// Removes the staging directory a file was put in, if it is one of this kind's. Anything else is left alone.
    public func discard(_ file: URL) {
        let directory = file.deletingLastPathComponent()
        guard directory.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
            isOurs(directory.lastPathComponent) else { return }
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    func isOurs(_ name: String) -> Bool {
        name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
    }
}

public extension LocalStaging {
    /// The staging directories of those of them that are files staged here. Pasted files from anywhere else stay.
    func discard(_ items: [PasteAttachment]) {
        for case .file(let url) in items { discard(url) }
    }
}

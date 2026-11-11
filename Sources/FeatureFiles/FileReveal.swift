import Foundation
import HostLink
import Transfers

/// A path to find, as a program in a terminal wrote it: absolute, from `~`, or relative to `directory`, where the program was.
/// A line to show it at, for text.
public struct FileReveal: Hashable, Sendable {
    public let path: String
    public let directory: String?
    public let line: Int?

    public init(path: String, directory: String?, line: Int? = nil) {
        self.path = path
        self.directory = directory
        self.line = line
    }

    /// Where it is on the machine. A relative path with no directory to go by is from home, as the machine's own would be for a
    /// login. `.` and `..` are taken out by their names, as a shell's `cd` does, so that the path bar reads as a place.
    func resolved(home: RemotePath) -> RemotePath {
        var path = RemotePath(self.path)
        if !path.isAbsolute, !self.path.hasPrefix("~"), let directory, directory.hasPrefix("/") {
            path = RemotePath(directory).appending(self.path)
        }
        path = path.resolved(home: home)
        if !path.isAbsolute { path = home.appending(self.path) }
        return Self.normalized(path)
    }

    static func normalized(_ path: RemotePath) -> RemotePath {
        var kept: [RemotePath] = []
        for component in path.components {
            switch component.value {
            case ".": continue
            case "..": if !kept.isEmpty { kept.removeLast() }
            default: kept.append(component)
            }
        }
        return kept.reduce(RemotePath("/")) { $0.appending(bytes: $1.bytes) }
    }
}

/// A followed path that was not there: what was asked for, and in full what was looked for. The browser shows the nearest folder
/// that is.
public struct FileRevealMiss: Hashable, Sendable {
    public let asked: String
    public let lookedFor: String
}

/// A row to bring into view once, after a followed path selected it.
public struct FileScrollTarget: Hashable, Sendable {
    public let rowID: String
    public let id = UUID()
}

/// What a followed path found: itself, or the nearest folder above it.
struct FoundPath: Sendable {
    let path: RemotePath
    let attributes: RemoteFileAttributes
}

extension FileBrowserModel {
    /// Selects what was found and opens it, or says it was not there. Run once the listing of its folder is shown.
    func finishReveal(_ target: FileReveal, wanted: RemotePath, found: FoundPath) {
        guard found.path == wanted else {
            revealMiss = FileRevealMiss(asked: target.path, lookedFor: wanted.value)
            return
        }
        guard found.attributes.type != .directory else { return }
        // A hidden file is not among the rows, and is still what was asked for.
        let attributes = found.attributes
        let row = rows.first { $0.path == wanted } ?? FileRow(
            name: wanted.lastComponent, displayName: SafeName.display(wanted.lastComponent), path: wanted,
            type: attributes.type, size: attributes.size, permissions: attributes.permissions,
            modified: attributes.modified
        )
        if rows.contains(row) {
            selection = [row.id]
            scrollTarget = FileScrollTarget(rowID: row.id)
        }
        // What only Quick Look shows is fetched whole first, which a click on a name should not start.
        if attributes.type == .file, !FilePreviewModel.isForQuickLook(row.name) {
            let provider = dependencies.fileSystems
            preview = FilePreviewModel(row: row, provider: provider, machine: machine, line: target.line)
        }
    }

    /// The path, or the nearest folder above it that can be seen. Anything else that goes wrong is the browser's failure.
    nonisolated static func nearest(_ path: RemotePath, on fileSystem: any RemoteFileSystem) async throws -> FoundPath {
        var candidate = path
        while true {
            do {
                return FoundPath(path: candidate, attributes: try await fileSystem.stat(candidate))
            } catch HostLinkError.fileSystem(let failure, let place) {
                let parent = candidate.parent
                guard [.notFound, .notADirectory, .permissionDenied].contains(failure), parent != candidate else {
                    throw HostLinkError.fileSystem(failure, path: place)
                }
                candidate = parent
            }
        }
    }
}

private extension RemotePath {
    func appending(bytes component: [UInt8]) -> RemotePath {
        RemotePath(bytes: (bytes.last == UInt8(ascii: "/") ? bytes : bytes + [UInt8(ascii: "/")]) + component)
    }
}

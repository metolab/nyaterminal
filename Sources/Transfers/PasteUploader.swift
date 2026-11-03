import Domain
import Foundation
import HostLink

/// One thing pasted into a pane: a file on this device, or bytes such as a screenshot.
public enum PasteAttachment: Hashable, Sendable {
    case file(URL)
    case data(Data, suggestedName: String)

    var name: String {
        switch self {
        case .file(let url): url.lastPathComponent
        case .data(_, let name): name
        }
    }
}

/// Where pasted things go on a machine, and how long they stay. See "Decisions from phase M4" in docs/ARCHITECTURE.md.
public struct PasteLimits: Sendable {
    /// Absolute, or under the home directory. Not `/tmp`: it is shared with everyone on a machine, and names there can be guessed.
    public var directory = "~/.cache/nyaterminal/paste"
    public var maxItems = 16
    public var maxTotalBytes: UInt64 = 512 * 1024 * 1024
    /// Older files in that directory are removed at the next paste.
    public var keepFor: TimeInterval = 7 * 24 * 3600
    /// And past this many, the oldest.
    public var keepCount = 100
    /// A `.part` left by a paste that never finished, as when the app was quit during one, goes after this. One being written by
    /// another paste, from this device or another, is younger.
    public var partKeepFor: TimeInterval = 24 * 3600

    public init() {}
}

public enum PasteFailure: Error, Hashable, Sendable {
    case tooMany(limit: Int)
    case tooLarge(limit: UInt64)
    /// A folder belongs in Files, where it can be looked at.
    case isDirectory(String)
    case unreadable(String)
    /// The directory's path cannot go through a paste, as it has a control character in it.
    case unsafePath(String)
}

/// Puts what was pasted on a machine, and says where.
public protocol PasteUploading: Sendable {
    /// The remote paths, in order. `progress` gets a fraction from 0 to 1.
    func upload(
        _ items: [PasteAttachment], to machine: MachineID, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [RemotePath]
}

public struct PasteUploader: PasteUploading {
    private let provider: any FileSystemProviding
    private let limits: PasteLimits
    private let transfers: TransferLimits

    public init(
        provider: any FileSystemProviding, limits: PasteLimits = PasteLimits(), transfers: TransferLimits = .standard
    ) {
        self.provider = provider
        self.limits = limits
        self.transfers = transfers
    }

    public func upload(
        _ items: [PasteAttachment], to machine: MachineID, progress: @escaping @Sendable (Double) -> Void
    ) async throws -> [RemotePath] {
        guard items.count <= limits.maxItems else { throw PasteFailure.tooMany(limit: limits.maxItems) }
        let total = try totalSize(of: items)
        let fileSystem = try await provider.fileSystem(for: machine)
        let counter = PasteCounter(total: total, report: progress)
        // As a transfer is: a connection that stays up while nothing moves must not leave a paste uploading for ever.
        let limit = transfers.stallTimeout
        return try await ProgressBound.run(on: fileSystem, limit: limit, activity: counter.reading) { fileSystem in
            let directory = try await prepareDirectory(on: fileSystem)
            await counter.touch()
            var paths: [RemotePath] = []
            for item in items {
                try Task.checkCancellation()
                let target = directory.appending(PasteNaming.uniqueName(for: item.name))
                try await send(item, to: target, on: fileSystem, counter: counter)
                await counter.touch()
                paths.append(target)
            }
            await sweep(directory, on: fileSystem, keeping: Set(paths))
            return paths
        }
    }

    private func totalSize(of items: [PasteAttachment]) throws -> UInt64 {
        var total: UInt64 = 0
        for item in items {
            switch item {
            case .data(let data, _):
                total += UInt64(data.count)
            case .file(let url):
                let didAccess = url.startAccessingSecurityScopedResource()
                defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
                guard let attributes = try LocalFiles.attributes(of: url.path, following: true) else {
                    throw PasteFailure.unreadable(url.lastPathComponent)
                }
                guard attributes.kind == .file else { throw PasteFailure.isDirectory(url.lastPathComponent) }
                total += attributes.size
            }
        }
        guard total <= limits.maxTotalBytes else { throw PasteFailure.tooLarge(limit: limits.maxTotalBytes) }
        return total
    }

    /// What is missing is made, each level with `0700`, so that nobody else on the machine can read or even list what was pasted. It
    /// goes up only as far as it needs to, so it looks at nothing above what exists.
    private func prepareDirectory(on fileSystem: any RemoteFileSystem) async throws -> RemotePath {
        let path = limits.directory.hasPrefix("/")
            ? RemotePath(limits.directory) : RemotePath(limits.directory).resolved(home: try await fileSystem.home())
        guard !SafeName.hasControlCharacters(path.value) else {
            throw PasteFailure.unsafePath(SafeName.display(path.value))
        }
        var missing: [RemotePath] = []
        var current = path
        while current.value != "/" {
            do {
                let attributes = try await fileSystem.stat(current)
                guard attributes.type == .directory else { throw PasteFailure.unsafePath(current.value) }
                break
            } catch HostLinkError.fileSystem(.notFound, _) {
                missing.append(current)
                current = current.parent
            }
        }
        for directory in missing.reversed() { try await fileSystem.makeDirectory(directory, permissions: 0o700) }
        return path
    }

    private func send(
        _ item: PasteAttachment, to target: RemotePath, on fileSystem: any RemoteFileSystem, counter: PasteCounter
    ) async throws {
        let temporary = target.addingSuffix(".part")
        let writer = try await fileSystem.openWrite(temporary, mode: .createNew, permissions: 0o600)
        do {
            switch item {
            case .data(let data, _):
                try await writer.write(data)
                await counter.add(data.count)
            case .file(let url):
                try await sendFile(url, writer: writer, counter: counter)
            }
            try await writer.finish()
            try await fileSystem.rename(temporary, to: target, overwrite: false)
        } catch {
            await ignoringCancellation {
                await writer.close()
                try? await fileSystem.removeFile(temporary)
            }
            throw error
        }
    }

    private func sendFile(_ url: URL, writer: any RemoteFileWriter, counter: PasteCounter) async throws {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        let reader = try LocalReader(path: url.path, offset: 0, chunkSize: transfers.chunkSize)
        while let chunk = try reader.read() {
            try await writer.write(chunk)
            await counter.add(chunk.count)
        }
    }

    /// Best effort: a paste that worked must not fail because of a file from last week. It only ever removes what this made,
    /// judged by the name, in this one directory, and never a directory or what a symlink points at.
    private func sweep(_ directory: RemotePath, on fileSystem: any RemoteFileSystem, keeping: Set<RemotePath>) async {
        guard let entries = try? await fileSystem.list(directory) else { return }
        let now = Date()
        let parts = entries.filter { entry in
            PasteNaming.isOursUnfinished(entry.name) && entry.attributes.type == .file
                && now.timeIntervalSince(entry.attributes.modified ?? .distantPast) > limits.partKeepFor
        }
        for part in parts { try? await fileSystem.removeFile(directory.appending(part)) }
        let files = entries
            .filter { PasteNaming.isOurs($0.name) && $0.attributes.type == .file
                && !keeping.contains(directory.appending($0)) }
        let doomed = PasteNaming.expired(files, now: now, keepFor: limits.keepFor,
            keepCount: limits.keepCount - keeping.count)
        for name in doomed { try? await fileSystem.removeFile(directory.appending(name)) }
    }
}

private actor PasteCounter {
    private let total: UInt64
    private let report: @Sendable (Double) -> Void
    private var done: UInt64 = 0
    /// Goes up whenever bytes moved or a call was answered, for `ProgressBound`.
    private(set) var activity: UInt64 = 0

    init(total: UInt64, report: @escaping @Sendable (Double) -> Void) {
        self.total = total
        self.report = report
    }

    func touch() {
        activity &+= 1
    }

    /// `activity`, for `ProgressBound`.
    nonisolated var reading: @Sendable () async -> UInt64 { { await self.activity } }

    func add(_ count: Int) {
        activity &+= 1
        done += UInt64(count)
        if total > 0 { report(min(Double(done) / Double(total), 1)) }
    }
}

/// The names of pasted files, and how they age.
public enum PasteNaming {
    private static let prefix = "nya-"

    /// `nya-<8 hex>-<name>`, in characters that need no explaining to a shell or to a program reading the path. The extension
    /// stays, since agents go by it. Everything else about a hostile name is gone by here.
    public static func uniqueName(
        for original: String, tag: String = String(UUID().uuidString.prefix(8)).lowercased()
    ) -> String {
        "\(prefix)\(tag)-\(cleaned(original))"
    }

    private static func cleaned(_ original: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        let last = (original as NSString).lastPathComponent
        let mapped = last.precomposedStringWithCanonicalMapping.unicodeScalars
            .map { allowed.contains($0) ? String($0) : "_" }.joined()
        let trimmed = mapped.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !trimmed.isEmpty else { return "pasted" }
        let ext = (trimmed as NSString).pathExtension
        let stem = (trimmed as NSString).deletingPathExtension
        let room = 96 - min(ext.utf8.count, 16)
        var short = ""
        for character in stem {
            guard short.utf8.count + character.utf8.count <= room else { break }
            short.append(character)
        }
        return ext.isEmpty || ext.utf8.count > 16 ? short : "\(short).\(ext)"
    }

    static func isOurs(_ name: String) -> Bool {
        name.hasPrefix(prefix) && !name.hasSuffix(".part") && name.dropFirst(prefix.count + 8).first == "-"
    }

    /// One of ours that was being written: `nya-<8 hex>-<name>.part`.
    static func isOursUnfinished(_ name: String) -> Bool {
        name.hasSuffix(".part") && isOurs(String(name.dropLast(".part".count)))
    }

    /// Past its age, or past the count with the oldest going first.
    static func expired(
        _ files: [RemoteDirectoryEntry], now: Date, keepFor: TimeInterval, keepCount: Int
    ) -> [String] {
        let oldestFirst = files.sorted {
            ($0.attributes.modified ?? .distantPast) < ($1.attributes.modified ?? .distantPast)
        }
        let surplus = max(oldestFirst.count - max(keepCount, 0), 0)
        return oldestFirst.enumerated().filter { index, entry in
            index < surplus || now.timeIntervalSince(entry.attributes.modified ?? .distantPast) > keepFor
        }
        .map(\.element.name)
    }
}

/// What goes into a pane for a path.
public enum ShellWord {
    /// One shell word for this path. Plain if it can be, so that it reads well in an agent's prompt, and single-quoted otherwise.
    /// A control character cannot be quoted in a way that survives a paste, so that is refused.
    public static func quoted(_ path: String) throws -> String {
        guard !SafeName.hasControlCharacters(path) else { throw PasteFailure.unsafePath(SafeName.display(path)) }
        let plain = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./:=@%+,-")
        if !path.isEmpty, !path.hasPrefix("-"), !path.hasPrefix("~"),
            path.unicodeScalars.allSatisfy(plain.contains) { return path }
        return RemoteCommand.quoted(path)
    }

    /// Paths for one paste, separated by a space, and with one after them so that what comes next is a new word.
    public static func insertion(for paths: [RemotePath]) throws -> String {
        try paths.map { try quoted($0.value) }.joined(separator: " ") + " "
    }
}

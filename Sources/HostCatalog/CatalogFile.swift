import Darwin
import Domain
import Foundation

public enum CatalogFileError: Error, Hashable, Sendable {
    /// Written by a newer version of the app. It is left alone, and nothing is saved over it.
    case newerSchema(found: Int, supported: Int)
    case noMigration(from: Int)
    case notADocument
    case unreadable(String)
    case writeFailed(String)
}

/// Why the catalog did not load cleanly. Shown to the user until dismissed. The damaged file is kept.
public struct CatalogRecovery: Hashable, Sendable {
    public enum Kind: Hashable, Sendable {
        /// The whole file was unreadable, and the hosts came from the last good copy.
        case restoredFromBackup
        /// The whole file was unreadable and there was no good copy.
        case startedEmpty
        /// Some entries were unreadable, the rest were kept.
        case droppedEntries(count: Int)
    }

    public let kind: Kind
    /// A copy of the file exactly as it was found.
    public let preservedFile: URL

    public init(kind: Kind, preservedFile: URL) {
        self.kind = kind
        self.preservedFile = preservedFile
    }
}

struct CatalogLoadResult: Sendable {
    var hosts: [Domain.Host]
    var recovery: CatalogRecovery?
    var isFirstRun = false
}

/// Reads and writes the host list in one directory:
///
/// - `hosts.json`, the catalog. Replaced atomically, after a flush to disk.
/// - `hosts.backup.json`, the previous good catalog.
/// - `hosts.corrupt-<date>[-n].json`, each file that could not be read, exactly as found. Never
///   deleted by the app.
struct CatalogFile: Sendable {
    static let versionKey = "schemaVersion"
    static let hostsKey = "hosts"
    static let corruptPrefix = "hosts.corrupt-"

    let directory: URL
    let schema: CatalogSchema

    var fileURL: URL { directory.appendingPathComponent("hosts.json") }
    var backupURL: URL { directory.appendingPathComponent("hosts.backup.json") }

    func load() throws -> CatalogLoadResult {
        guard let data = try? Data(contentsOf: fileURL) else {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                throw CatalogFileError.unreadable(fileURL.path)
            }
            return try loadWithoutMainFile()
        }
        return try decode(data)
    }

    /// No main file: a first launch, unless a backup says otherwise. A crash cannot cause this, since
    /// the main file is only ever replaced by rename.
    private func loadWithoutMainFile() throws -> CatalogLoadResult {
        guard FileManager.default.fileExists(atPath: backupURL.path) else {
            return CatalogLoadResult(hosts: [], recovery: nil, isFirstRun: true)
        }
        let preserved = try preserve(try Data(contentsOf: backupURL))
        let restored = (try? decodeStrict(try Data(contentsOf: backupURL))) ?? []
        return CatalogLoadResult(
            hosts: restored,
            recovery: CatalogRecovery(
                kind: restored.isEmpty ? .startedEmpty : .restoredFromBackup, preservedFile: preserved
            )
        )
    }

    private func decode(_ data: Data) throws -> CatalogLoadResult {
        do {
            let (hosts, dropped) = try decodeTolerant(data)
            guard dropped > 0 else { return CatalogLoadResult(hosts: hosts, recovery: nil) }
            let preserved = try preserve(data)
            return CatalogLoadResult(
                hosts: hosts,
                recovery: CatalogRecovery(kind: .droppedEntries(count: dropped), preservedFile: preserved)
            )
        } catch let error as CatalogFileError {
            if case .newerSchema = error { throw error }
            return try recoverFromDamage(data)
        } catch {
            return try recoverFromDamage(data)
        }
    }

    private func recoverFromDamage(_ data: Data) throws -> CatalogLoadResult {
        let preserved = try preserve(data)
        if let backup = try? Data(contentsOf: backupURL), let hosts = try? decodeStrict(backup) {
            return CatalogLoadResult(
                hosts: hosts, recovery: CatalogRecovery(kind: .restoredFromBackup, preservedFile: preserved)
            )
        }
        return CatalogLoadResult(hosts: [], recovery: CatalogRecovery(kind: .startedEmpty, preservedFile: preserved))
    }

    private func decodeStrict(_ data: Data) throws -> [Domain.Host] {
        let (hosts, dropped) = try decodeTolerant(data)
        if dropped > 0 { throw CatalogFileError.notADocument }
        return hosts
    }

    /// Hosts that decode, and how many did not. Throws only if the document as a whole is unusable.
    private func decodeTolerant(_ data: Data) throws -> ([Domain.Host], Int) {
        guard var document = try JSONSerialization.jsonObject(with: data) as? CatalogJSON,
              let version = document[Self.versionKey] as? Int else {
            throw CatalogFileError.notADocument
        }
        guard version <= schema.current else {
            throw CatalogFileError.newerSchema(found: version, supported: schema.current)
        }
        try schema.migrate(&document, from: version)
        guard let entries = document[Self.hostsKey] as? [Any] else { throw CatalogFileError.notADocument }
        var hosts: [Domain.Host] = []
        var seen = Set<MachineID>()
        var dropped = 0
        for entry in entries {
            guard let host = decodeEntry(entry) else {
                dropped += 1
                continue
            }
            // A file edited by hand or merged can name a machine twice. The first stands: everything after keys by id.
            if seen.insert(host.id).inserted { hosts.append(host) }
        }
        return (hosts, dropped)
    }

    private func decodeEntry(_ entry: Any) -> Domain.Host? {
        guard JSONSerialization.isValidJSONObject(entry),
              let data = try? JSONSerialization.data(withJSONObject: entry) else { return nil }
        return try? JSONDecoder().decode(Domain.Host.self, from: data)
    }

    func save(_ hosts: [Domain.Host]) throws {
        try prepareDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let hostData = try encoder.encode(hosts)
        guard let hostList = try JSONSerialization.jsonObject(with: hostData) as? [Any] else {
            throw CatalogFileError.notADocument
        }
        let document: CatalogJSON = [Self.versionKey: schema.current, Self.hostsKey: hostList]
        let data = try JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys])
        if let current = try? Data(contentsOf: fileURL), (try? decodeStrict(current)) != nil {
            try writeAtomically(current, to: backupURL)
        }
        try writeAtomically(data, to: fileURL)
    }

    /// Files holding damaged catalogs. While any exists, secrets that look orphaned may still belong
    /// to hosts the user can restore.
    func preservedFiles() -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasPrefix(Self.corruptPrefix) }.sorted().map(directory.appendingPathComponent)
    }

    private func preserve(_ data: Data) throws -> URL {
        try prepareDirectory()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withFullTime, .withTimeZone]
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "")
        var url = directory.appendingPathComponent("\(Self.corruptPrefix)\(stamp).json")
        var attempt = 1
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(Self.corruptPrefix)\(stamp)-\(attempt).json")
            attempt += 1
        }
        try writeAtomically(data, to: url)
        return url
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// A temporary file in the same directory, flushed, then renamed over the target. Either the old
    /// or the new content survives a crash, never a mixture.
    private func writeAtomically(_ data: Data, to url: URL) throws {
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw CatalogFileError.writeFailed(String(cString: strerror(errno))) }
        defer { unlink(temporary.path) }
        do {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            throw CatalogFileError.writeFailed(error.localizedDescription)
        }
        guard rename(temporary.path, url.path) == 0 else {
            throw CatalogFileError.writeFailed(String(cString: strerror(errno)))
        }
        flushDirectory()
    }

    private func flushDirectory() {
        let descriptor = open(directory.path, O_RDONLY)
        guard descriptor >= 0 else { return }
        fsync(descriptor)
        close(descriptor)
    }
}

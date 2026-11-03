#if DEBUG
import Darwin
import Foundation

/// DEVELOPMENT ONLY. NOT SECURE. Keeps secrets in a plain, unencrypted JSON file with 0600 permissions.
///
/// It exists so that a local Debug build never causes a Keychain, password or TCC prompt, whatever
/// the build's signature. It is compiled only into Debug builds, so a Release build cannot fall back
/// to it. `scripts/check.sh` verifies that from the Release binaries. See `docs/DEFERRED.md`.
public actor DevelopmentFileSecretStore: SecretStore {
    public enum StoreError: Error, Hashable, Sendable {
        /// The file exists but cannot be understood. It is left as it is, and nothing is written.
        case unreadableFile(String)
        case writeFailed(String)
    }

    private let file: URL
    private var cache: [String: Data]?

    public init(directory: URL) {
        file = directory.appendingPathComponent("development-secrets.json")
    }

    public func read(account: String) throws -> Data? {
        try loaded()[account]
    }

    public func write(_ secret: Data, account: String) throws {
        var updated = try loaded()
        updated[account] = secret
        try persist(updated)
    }

    public func delete(account: String) throws {
        var updated = try loaded()
        guard updated.removeValue(forKey: account) != nil else { return }
        try persist(updated)
    }

    public func accounts(withPrefix prefix: String) throws -> [String] {
        try loaded().keys.filter { $0.hasPrefix(prefix) }.sorted()
    }

    private func loaded() throws -> [String: Data] {
        if let cache { return cache }
        guard FileManager.default.fileExists(atPath: file.path) else {
            cache = [:]
            return [:]
        }
        do {
            let decoded = try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: file))
            cache = decoded
            return decoded
        } catch {
            throw StoreError.unreadableFile(file.path)
        }
    }

    private func persist(_ secrets: [String: Data]) throws {
        let directory = file.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            let temporary = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
            defer { unlink(temporary.path) }
            let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard descriptor >= 0 else { throw StoreError.writeFailed(String(cString: strerror(errno))) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: try JSONEncoder().encode(secrets))
            try handle.close()
            guard rename(temporary.path, file.path) == 0 else {
                throw StoreError.writeFailed(String(cString: strerror(errno)))
            }
            cache = secrets
        } catch let error as StoreError {
            throw error
        } catch {
            throw StoreError.writeFailed(error.localizedDescription)
        }
    }
}
#endif

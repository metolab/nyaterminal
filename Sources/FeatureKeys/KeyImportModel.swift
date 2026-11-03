import Foundation
import Observation
import Vault

/// The import sheet: a key from a file or pasted text, and a passphrase if it needs one.
@MainActor
@Observable
public final class KeyImportModel: Identifiable {
    /// Far above any real OpenSSH key, and small enough not to load a wrong file by accident.
    public static let sizeLimit = 256 * 1024

    public enum Problem: Hashable, Sendable {
        case emptyKey
        case fileTooLarge
        case fileUnreadable(String)
        case rejected(KeyImportError)
        case storeFailed(String)
    }

    public nonisolated let id = UUID()
    public var name = ""
    public var keyText = ""
    public var passphrase = ""
    /// Set once the key turned out to be encrypted.
    public private(set) var needsPassphrase = false
    public private(set) var problem: Problem?
    public private(set) var attempted = false
    public private(set) var isWorking = false
    @ObservationIgnored private weak var keys: KeysModel?

    init(keys: KeysModel) {
        self.keys = keys
    }

    public var nameIssue: KeyNameIssue? {
        attempted ? keys?.nameIssue(name) : nil
    }

    /// Reads a key the user picked. Its name becomes the default for the key's.
    public func load(from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= Self.sizeLimit else { problem = .fileTooLarge; return }
            let data = try Data(contentsOf: url)
            guard let text = String(bytes: data, encoding: .utf8) else {
                problem = .rejected(.unsupportedFormat("not text"))
                return
            }
            keyText = text
            problem = nil
            needsPassphrase = false
            passphrase = ""
            if name.isEmpty { name = url.deletingPathExtension().lastPathComponent }
        } catch {
            problem = .fileUnreadable(error.localizedDescription)
        }
    }

    public func importKey() async {
        attempted = true
        guard let keys, !isWorking else { return }
        guard keys.nameIssue(name) == nil else { return }
        let text = keyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { problem = .emptyKey; return }
        isWorking = true
        defer { isWorking = false }
        problem = nil
        do {
            let key = try await keys.dependencies.vault.importKey(
                name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                pem: Data((text + "\n").utf8),
                passphrase: passphrase.isEmpty ? nil : passphrase
            )
            clearSensitive()
            await keys.didChangeKeys(select: key)
            keys.importForm = nil
        } catch let error as KeyImportError {
            if error == .passphraseRequired || error == .wrongPassphrase { needsPassphrase = true }
            problem = .rejected(error)
        } catch {
            problem = .storeFailed(String(describing: error))
        }
    }

    public func cancel() {
        clearSensitive()
        keys?.importForm = nil
    }

    private func clearSensitive() {
        keyText = ""
        passphrase = ""
    }
}

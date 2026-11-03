import Foundation
import Testing

/// Drives the system's `ssh-keygen`, the reference these tests compare against.
struct Keygen {
    let directory: URL

    static var isAvailable: Bool { FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh-keygen") }

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("nya-keygen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }

    @discardableResult
    func run(_ arguments: [String]) throws -> String {
        try BoundedProcess.run("/usr/bin/ssh-keygen", arguments)
    }

    /// Generates a key file, returning its path. `extra` are more ssh-keygen arguments.
    func generate(type: String, bits: Int? = nil, passphrase: String = "", comment: String = "test", extra: [String] = []) throws -> URL {
        let path = directory.appendingPathComponent("key-\(UUID().uuidString)")
        var arguments = ["-q", "-t", type, "-N", passphrase, "-C", comment, "-f", path.path]
        if let bits { arguments += ["-b", String(bits)] }
        try run(arguments + extra)
        return path
    }

    func fingerprint(of path: URL) throws -> String {
        let line = try run(["-l", "-E", "sha256", "-f", path.path])
        return String(line.split(separator: " ")[1])
    }

    func publicLine(of path: URL) throws -> String {
        try String(contentsOf: path.appendingPathExtension("pub"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

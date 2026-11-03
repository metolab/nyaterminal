import Darwin
import Domain
import Fleet
import Foundation
import HostLink
import LocalHostLink
import MachineRuntime
import Testing

// LocalHostLink raises the stakes: a Local machine's defaults point at the person's real local server. Everything here has its own
// `HOME`, `--session nyatest` and `env -i`, and every link goes through `GuardedLink`. Nothing here may ever open the real socket.

/// A throwaway home for a Local link. `sun_path` is short, so it lives near the root.
final class LocalFixture: Sendable {
    let directory: URL
    var home: String { directory.path }
    var binary: String { home + "/.local/bin/herdr" }

    init(withBinary: Bool = true) throws {
        directory = URL(fileURLWithPath: "/tmp/nya-local-\(UUID().uuidString.prefix(8))")
        let bin = directory.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        if withBinary {
            try FileManager.default.createSymbolicLink(
                atPath: binary, withDestinationPath: localHerdr
            )
        }
        try Self.assertIsolated(home: home, realHome: LocalEnvironment.accountHome())
    }

    /// The fixture's own guard. If this ever fails, the run must stop before anything starts.
    static func assertIsolated(home: String, realHome: String) throws {
        try #require(home.hasPrefix("/tmp/nya-local-"), "not an isolated home: \(home)")
        try #require(!home.hasPrefix(realHome), "inside the real home: \(home)")
    }

    var options: LocalHostLinkOptions {
        // Nothing of this process's environment: a test may run in a herdr pane. `inherited` is what a child could get.
        LocalHostLinkOptions(home: home, inherited: ["LANG": "en_US.UTF-8"])
    }

    func makeLink() -> LocalHostLink {
        LocalHostLink(options: options)
    }

    var socket: String { home + "/.config/herdr/sessions/nyatest/herdr.sock" }

    /// From outside the link, with a clean environment, always `--session nyatest`. Stops whatever is still running.
    func stopServer() {
        _ = try? Shell.run("/usr/bin/env", ["-i", "HOME=\(home)", localHerdr, "--session", "nyatest", "server", "stop"], timeout: 15)
    }

    /// The server of this fixture and no other: `ps` shows a process's environment, and only this one has this `HOME`. Exactly one, or
    /// it throws, so that no test can signal anything else.
    func serverPID() throws -> pid_t {
        let listing = try Shell.run("/bin/ps", ["-axEww", "-o", "pid=,command="], timeout: 10)
        let found = listing.split(separator: "\n").filter { line in
            line.split(separator: " ").contains("HOME=\(home)"[...]) && line.contains("--session nyatest server")
        }
        guard found.count == 1, let first = found.first?.split(separator: " ").first, let pid = pid_t(first) else {
            throw ShellFailure(status: -1, output: "\(found.count) servers with HOME=\(home)")
        }
        return pid
    }

    func remove() {
        stopServer()
        try? FileManager.default.removeItem(at: directory)
    }
}

/// `GuardedLink` around a real Local link, for the runtime.
struct GuardedLocalLinks: MachineLinkFactory {
    let fixture: LocalFixture
    let log: LinkLog

    func makeLink(for host: Domain.Host) async -> MachineLinkHandle {
        let link = fixture.makeLink()
        return MachineLinkHandle(link: GuardedLink(inner: link, log: log, fileRoot: fixture.home)) { await link.close() }
    }
}

/// A file system that takes its time over each chunk, and is otherwise the one inside.
struct PacedFileSystem: RemoteFileSystem {
    let inner: any RemoteFileSystem
    let delay: Duration

    func home() async throws -> RemotePath { try await inner.home() }
    func abandonConnection() async { await inner.abandonConnection() }
    func list(_ path: RemotePath) async throws -> [RemoteDirectoryEntry] { try await inner.list(path) }
    func list(_ path: RemotePath, limit: Int) async throws -> RemoteDirectoryListing { try await inner.list(path, limit: limit) }
    func stat(_ path: RemotePath) async throws -> RemoteFileAttributes { try await inner.stat(path) }
    func lstat(_ path: RemotePath) async throws -> RemoteFileAttributes { try await inner.lstat(path) }
    func openRead(_ path: RemotePath, offset: UInt64) async throws -> any RemoteFileReader {
        PacedReader(inner: try await inner.openRead(path, offset: offset), delay: delay)
    }
    func openWrite(_ path: RemotePath, mode: RemoteWriteMode, permissions: UInt32) async throws -> any RemoteFileWriter {
        PacedWriter(inner: try await inner.openWrite(path, mode: mode, permissions: permissions), delay: delay)
    }
    func makeDirectory(_ path: RemotePath, permissions: UInt32) async throws { try await inner.makeDirectory(path, permissions: permissions) }
    func rename(_ source: RemotePath, to target: RemotePath, overwrite: Bool) async throws {
        try await inner.rename(source, to: target, overwrite: overwrite)
    }
    func setPermissions(_ path: RemotePath, permissions: UInt32) async throws { try await inner.setPermissions(path, permissions: permissions) }
    func removeFile(_ path: RemotePath) async throws { try await inner.removeFile(path) }
    func removeDirectory(_ path: RemotePath) async throws { try await inner.removeDirectory(path) }
}

private struct PacedReader: RemoteFileReader {
    let inner: any RemoteFileReader
    let delay: Duration

    func read() async throws -> Data? {
        try await Task.sleep(for: delay)
        return try await inner.read()
    }

    func close() async { await inner.close() }
}

private struct PacedWriter: RemoteFileWriter {
    let inner: any RemoteFileWriter
    let delay: Duration

    func write(_ data: Data) async throws {
        try await Task.sleep(for: delay)
        try await inner.write(data)
    }

    func finish() async throws { try await inner.finish() }
    func close() async { await inner.close() }
}

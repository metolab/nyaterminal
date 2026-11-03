import Darwin
import Foundation
@testable import SSHKit

/// An unprivileged `sshd` on a high loopback port with throwaway keys, one per test.
///
/// `$HOME` inside its sessions is the fixture's directory, so nothing here can touch the real home,
/// and `authorized_keys` lives there too, which is what lets key installation tests log in afterwards.
final class SshdFixture: @unchecked Sendable {
    static var isAvailable: Bool {
        let tools = ["/usr/sbin/sshd", "/usr/bin/ssh-keygen", "/usr/libexec/sftp-server"]
        return tools.allSatisfy { FileManager.default.isExecutableFile(atPath: $0) }
    }

    struct Options {
        var maxSessions: Int?
        var extraConfig: [String] = []
        var userKeyType = "ed25519"
        var hasSFTP = true
        var allowStreamLocalForwarding = true
    }

    let directory: URL
    let home: URL
    private(set) var port: UInt16 = 0
    private var sshdPID: pid_t?
    var pid: pid_t? { sshdPID }
    /// One per launch, each ending its launch's sshd if this process dies first.
    private var watchdogs: [pid_t] = []
    private let options: Options
    let hostKeyPath: URL
    let userKeyPath: URL
    let user = NSUserName()

    init(options: Options = Options()) throws {
        self.options = options
        // sun_path is short and sshd also cares about path lengths, so stay near the root.
        directory = URL(fileURLWithPath: "/tmp/nya-sshd-\(UUID().uuidString.prefix(8))")
        home = directory.appendingPathComponent("home")
        hostKeyPath = directory.appendingPathComponent("hostkey")
        userKeyPath = directory.appendingPathComponent("userkey")
        let sshDirectory = home.appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(at: sshDirectory, withIntermediateDirectories: true)
        try keygen(path: hostKeyPath, type: "ed25519")
        try keygen(path: userKeyPath, type: options.userKeyType)
        try addAuthorizedKey(fromPublicKeyFile: userKeyPath.appendingPathExtension("pub"))
        try start()
    }

    deinit {
        stop()
        keepLogIfAsked()
        try? FileManager.default.removeItem(at: directory)
    }

    /// `NYA_SSHD_LOG_DIR` keeps each fixture's sshd log, named by its port, for finding out why a connection failed in a full run.
    private func keepLogIfAsked() {
        guard let kept = ProcessInfo.processInfo.environment["NYA_SSHD_LOG_DIR"] else { return }
        let target = URL(fileURLWithPath: kept).appendingPathComponent("sshd-\(port)-\(directory.lastPathComponent).log")
        try? FileManager.default.copyItem(at: logPath, to: target)
    }

    var authorizedKeysPath: URL { home.appendingPathComponent(".ssh/authorized_keys") }

    private func keygen(path: URL, type: String, passphrase: String = "") throws {
        try Shell.run("/usr/bin/ssh-keygen", ["-q", "-t", type, "-N", passphrase, "-f", path.path, "-C", "fixture"])
    }

    func makeKey(type: String, passphrase: String = "", rounds: Int = 2, authorize: Bool = true) throws -> URL {
        let path = directory.appendingPathComponent("key-\(UUID().uuidString.prefix(6))")
        try Shell.run("/usr/bin/ssh-keygen", [
            "-q", "-t", type, "-N", passphrase, "-f", path.path, "-C", "made", "-a", String(rounds),
        ])
        if authorize { try addAuthorizedKey(fromPublicKeyFile: path.appendingPathExtension("pub")) }
        return path
    }

    func addAuthorizedKey(fromPublicKeyFile file: URL) throws {
        try addAuthorizedKey(line: try String(contentsOf: file, encoding: .utf8))
    }

    func addAuthorizedKey(line: String) throws {
        let handle = FileHandle(forUpdatingAtPath: authorizedKeysPath.path)
        if let handle {
            defer { try? handle.close() }
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: Data((line.hasSuffix("\n") ? line : line + "\n").utf8))
        } else {
            try (line.hasSuffix("\n") ? line : line + "\n").write(to: authorizedKeysPath, atomically: true, encoding: .utf8)
        }
    }

    func writeConfig() throws -> URL {
        var lines = [
            "Port \(port)", "ListenAddress 127.0.0.1", "HostKey \(hostKeyPath.path)", "PidFile none",
            "AuthorizedKeysFile \(authorizedKeysPath.path)", "StrictModes no", "UsePAM no",
            "PasswordAuthentication no", "KbdInteractiveAuthentication no", "PubkeyAuthentication yes",
            "AllowStreamLocalForwarding \(options.allowStreamLocalForwarding ? "yes" : "no")",
            "SetEnv HOME=\(home.path)", "LogLevel DEBUG3", "MaxStartups 100:30:200", "UseDNS no",
        ]
        if options.hasSFTP { lines.append("Subsystem sftp /usr/libexec/sftp-server") }
        if let maxSessions = options.maxSessions { lines.append("MaxSessions \(maxSessions)") }
        lines += options.extraConfig
        let config = directory.appendingPathComponent("sshd_config")
        try (lines.joined(separator: "\n") + "\n").write(to: config, atomically: true, encoding: .utf8)
        return config
    }

    /// Starts on a fresh port, retrying because a free port can be taken before sshd binds it.
    func start() throws {
        var lastError: (any Error)?
        for _ in 0..<5 {
            port = try TestSockets.freePort()
            do {
                try launch()
                return
            } catch {
                lastError = error
                stop()
            }
        }
        throw lastError ?? ShellFailure(status: -1, output: "sshd did not start")
    }

    /// Starts again on the same port, after a `kill`.
    func restartOnSamePort() throws {
        try launch()
    }

    /// Listening is read from sshd's own log and not from a connection: anything can answer on a port, such as another test's server
    /// that took it after this fixture let go of it, and a test would then talk to that.
    private func launch() throws {
        let config = try writeConfig()
        let listening = "Server listening on 127.0.0.1 port \(port)"
        let before = logText.components(separatedBy: listening).count
        let pid = try BoundedProcess.spawn("/usr/sbin/sshd", ["-D", "-f", config.path, "-E", logPath.path], ownGroup: true)
        sshdPID = pid
        watchdogs.append(try Self.startWatchdog(parent: getpid(), group: pid))
        let start = Date()
        while Date().timeIntervalSince(start) < 10 {
            if let status = BoundedProcess.exitStatus(of: pid) {
                sshdPID = nil
                throw ShellFailure(status: status, output: logText)
            }
            if logText.components(separatedBy: listening).count > before { return }
            usleep(10_000)
        }
        throw ShellFailure(status: -1, output: "sshd is not listening")
    }

    var logPath: URL { directory.appendingPathComponent("sshd.log") }
    var logText: String { (try? String(contentsOf: logPath, encoding: .utf8)) ?? "" }

    /// Kills sshd and all its sessions with SIGKILL, as abruptly as a machine going away. Only
    /// processes below the fixture's own sshd are touched. The wait is bounded, so that teardown
    /// can never hold a cooperative thread for long.
    func kill() {
        guard let pid = sshdPID else { return }
        sshdPID = nil
        // Parents first. If a session's shell died first, its sshd could still send a clean EOF and
        // exit status, which is not what a vanishing machine looks like.
        let descendants = Self.descendants(of: pid)
        Darwin.kill(pid, SIGKILL)
        descendants.forEach { Darwin.kill($0, SIGKILL) }
        BoundedProcess.reap(pid, timeout: 3)
    }

    func stop() {
        // Its own first, by their exact pids, so that none is left to act on a group whose number could be someone else's later.
        for watchdog in watchdogs {
            Darwin.kill(watchdog, SIGKILL)
            BoundedProcess.reap(watchdog, timeout: 3)
        }
        watchdogs = []
        kill()
    }

    /// A test process that crashes runs no teardown, and its sshds lived on: 131 of them after one SIGPIPE. sshd and the per-connection
    /// sshds it forks are in a group of their own, and this small shell ends that group once `parent` is gone. It ends by itself when
    /// the group does, so that it never signals a group whose number has been given to something else.
    static func startWatchdog(parent: pid_t, group: pid_t) throws -> pid_t {
        let script = """
            while kill -0 "$1" 2>/dev/null && kill -0 -- "-$2" 2>/dev/null; do sleep 1; done
            kill -0 "$1" 2>/dev/null || kill -KILL -- "-$2" 2>/dev/null
            exit 0
            """
        return try BoundedProcess.spawn("/bin/sh", ["-c", script, "nya-fixture-watchdog", String(parent), String(group)])
    }

    /// Stops the listener only. Sessions keep running, as they do on a real sshd.
    func stopListener() {
        guard let pid = sshdPID else { return }
        sshdPID = nil
        Darwin.kill(pid, SIGKILL)
        BoundedProcess.reap(pid, timeout: 3)
    }

    static func descendants(of pid: pid_t) -> [pid_t] {
        guard let output = try? Shell.run("/usr/bin/pgrep", ["-P", String(pid)], timeout: 5) else { return [] }
        let children = output.split(separator: "\n").compactMap { pid_t($0) }
        return children + children.flatMap { descendants(of: $0) }
    }

    // MARK: Configurations for tests

    /// The fixture's own host key fingerprint, as ssh-keygen prints it.
    func hostFingerprint() throws -> String {
        let line = try Shell.run("/usr/bin/ssh-keygen", ["-l", "-E", "sha256", "-f", hostKeyPath.path])
        return String(line.split(separator: " ")[1])
    }

    func configuration(
        key: URL? = nil,
        passphrase: String? = nil,
        verifier: any SSHHostKeyVerifier = AcceptAnyHostKey(),
        dialer: any SocketDialer = DirectDialer(),
        keepalive: SSHKeepalive = SSHKeepalive(interval: .seconds(15), maxMissed: 2)
    ) throws -> SSHConfiguration {
        let pem = try Data(contentsOf: key ?? userKeyPath)
        var configuration = SSHConfiguration(
            host: "127.0.0.1", port: port, user: user,
            authentication: .privateKey(pem: pem, passphrase: passphrase),
            hostKeyVerifier: verifier, dialer: dialer, keepalive: keepalive
        )
        configuration.connectTimeout = .seconds(10)
        return configuration
    }

    func connect() async throws -> SSHConnection {
        try await SSHConnection.connect(try configuration())
    }
}

struct AcceptAnyHostKey: SSHHostKeyVerifier {
    func verify(_ key: SSHHostKey) async throws {}
}

struct ShellFailure: Error, CustomStringConvertible {
    let status: Int32
    let output: String
    var description: String { "status \(status): \(output.suffix(2000))" }
}

enum Shell {
    @discardableResult
    static func run(_ tool: String, _ arguments: [String], input: Data? = nil, timeout: TimeInterval = 30) throws -> String {
        do {
            return try BoundedProcess.run(tool, arguments, input: input, timeout: timeout)
        } catch let failure as BoundedProcess.Failure {
            throw ShellFailure(status: failure.status, output: failure.output)
        }
    }
}

enum TestSockets {
    static func freePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = loopback(port: 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        guard bound == 0 else { throw ShellFailure(status: errno, output: "bind") }
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(fd, $0, &length) }
        }
        return UInt16(bigEndian: address.sin_port)
    }

    static func loopback(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        return address
    }

    static func connectTo(port: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var enabled: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        var address = loopback(port: port)
        let code = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if code != 0 {
            close(fd)
            return nil
        }
        return fd
    }

    static func canConnect(port: UInt16) -> Bool {
        guard let fd = connectTo(port: port) else { return false }
        close(fd)
        return true
    }

    static func listen(port: UInt16 = 0) throws -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var enabled: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &enabled, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        var address = loopback(port: port)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        guard bound == 0, Darwin.listen(fd, 128) == 0 else {
            close(fd)
            throw ShellFailure(status: errno, output: "listen")
        }
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(fd, $0, &length) }
        }
        return (fd, UInt16(bigEndian: address.sin_port))
    }
}
